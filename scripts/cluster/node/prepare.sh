#!/usr/bin/env bash
# Node side of phase `prepare` (SPEC-001 T11a, FR-009 to FR-012). Runs inside
# an obs VM as root, only through OBS_NODE_RUN (scripts/lib/obsvm.sh), which
# checks this file's SHA-256 first. The host runs the prepare barrier before
# every mutating subcommand and decides from the read-only state-* answers.
#
#   state-runtime  CVER RVER UNIT_SHA                     read-only
#   runtime        CVER RVER UNIT_SHA TARBALL RUNC UNIT   P2
#   state-kernel                                          read-only
#   kernel                                                P3
#   state-apt-repo REPO KEY_SHA PKG=VER...                read-only
#   apt-repo       REPO KEY_SHA KEYFILE PKG=VER...        P4 (apt-get update)
#   candidates     REPO PKG=VER...                        P5, read-only
#   state-packages PKG=VER...                             read-only
#   install        REPO PKG=VER...                        P6
#   cni                                                   P7, read-only
#   report         PKG=VER...                             P8, read-only
#
# state-* print one line "state: healthy|absent|partial|foreign: detail" and
# exit 0. Exit codes otherwise: 0 done, 1 error, 4 refused (state this lab
# did not produce, nothing changed by this step), 5 FAIL (verification after
# a change). OBS_NODE_ROOT prefixes every path: empty in a VM, a fake root in
# tests.
set -euo pipefail

R="${OBS_NODE_ROOT:-}"
STAGE="$R/var/lib/obs-lab/stage"
LOGDIR="$R/var/lib/obs-lab/log"
CONTAINERD="$R/usr/local/bin/containerd"
RUNC="$R/usr/local/sbin/runc"
UNIT="$R/etc/systemd/system/containerd.service"
CONFIG="$R/etc/containerd/config.toml"
CONFIG_HEADER="# obs-lab: containerd config (SPEC-001 T11a)"
MODULES="$R/etc/modules-load.d/obs-lab.conf"
SYSCTL="$R/etc/sysctl.d/99-obs-lab.conf"
KEYRING_VM=/etc/apt/keyrings/obs-lab-kubernetes.asc
KEYRING="$R$KEYRING_VM"
SOURCES="$R/etc/apt/sources.list.d/obs-lab-kubernetes.list"
PREFS="$R/etc/apt/preferences.d/obs-lab-kubernetes"
LISTS="$R/var/lib/apt/lists"
# The CNI plugins kubernetes-cni must provide: Q1 of T10b, G3a run 10
# (evidence/dev/2026-12-10-spec-001-t10b-metadata-3.txt). flannel itself comes
# from the pinned flannel CNI image. A new flannel or containerd pin needs
# this list reviewed.
CNI_REQUIRED="bridge host-local loopback portmap"
MODULES_CONTENT=$'overlay\nbr_netfilter'
SYSCTL_KEYS="net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward"
SYSCTL_CONTENT=$'net.bridge.bridge-nf-call-iptables = 1\nnet.bridge.bridge-nf-call-ip6tables = 1\nnet.ipv4.ip_forward = 1'

die() { echo "prepare.sh: $*" >&2; exit 1; }
refuse() { echo "prepare.sh: REFUSED: $*" >&2; exit 4; }
fail() { echo "prepare.sh: FAIL: $*" >&2; exit 5; }
sha() { sha256sum <"$1" | cut -d' ' -f1; }
# same FILE CONTENT: a regular file (not a link) whose content is CONTENT.
same() { [[ -f $1 && ! -L $1 && "$(cat "$1")" == "$2" ]]; }
exists() { [[ -e $1 || -L $1 ]]; }
write_file() { # FILE MODE CONTENT
	mkdir -p "$(dirname "$1")"
	printf '%s\n' "$3" >"$1.obs-lab.tmp"
	chmod "$2" "$1.obs-lab.tmp"
	mv "$1.obs-lab.tmp" "$1"
}
# classify: sets CLASS from TODO (missing pieces, out of ALL) and BAD.
classify() { # ALL-COUNT
	if ((${#BAD[@]} > 0)); then CLASS=foreign DETAIL="${BAD[*]}"
	elif ((${#TODO[@]} == 0)); then CLASS=healthy DETAIL="nothing to do"
	elif ((${#TODO[@]} == $1)); then CLASS=absent DETAIL="${TODO[*]}"
	else CLASS=partial DETAIL="missing: ${TODO[*]}"; fi
}
emit() { echo "state: $CLASS: $DETAIL"; }

# check_pkgs PKG=VER...: each a package name and an exact version.
check_pkgs() {
	local p
	(($# > 0)) || die "no packages given"
	for p in "$@"; do
		[[ $p =~ ^[a-z0-9][a-z0-9.+-]*=[0-9][A-Za-z0-9.+~:-]*$ ]] || die "not PKG=VERSION: $p"
	done
}
check_repo() { [[ $1 =~ ^https://[a-z0-9.-]+/[A-Za-z0-9:/._-]*/$ ]] || die "not a repository URL: $1"; }
repo_host() { local h="${1#https://}"; echo "${h%%/*}"; }

# ------------------------------------------------------------------ runtime
containerd_version() { "$CONTAINERD" --version 2>/dev/null | awk 'NR == 1 {print $3}'; }
runc_version() { "$RUNC" --version 2>/dev/null | awk 'NR == 1 && $1 == "runc" && $2 == "version" {print $3}'; }

runtime_state() { # CVER RVER UNIT_SHA
	TODO=() BAD=()
	local v
	if exists "$CONTAINERD"; then
		v="$(containerd_version || true)"
		[[ "$v" == "v$1" ]] || BAD+=("containerd '${v:-unreadable}', pinned v$1")
	else TODO+=(containerd); fi
	if exists "$RUNC"; then
		v="$(runc_version || true)"
		[[ "$v" == "$2" ]] || BAD+=("runc '${v:-unreadable}', pinned $2")
	else TODO+=(runc); fi
	if exists "$UNIT"; then
		[[ -f $UNIT && ! -L $UNIT && "$(sha "$UNIT")" == "$3" ]] || BAD+=("containerd.service is not the pinned unit")
	else TODO+=(unit); fi
	if exists "$CONFIG"; then
		[[ -f $CONFIG && ! -L $CONFIG && "$(head -n 1 "$CONFIG")" == "$CONFIG_HEADER" ]] ||
			BAD+=("$CONFIG was not written by this lab")
	else TODO+=(config); fi
	systemctl is-enabled --quiet containerd 2>/dev/null && systemctl is-active --quiet containerd 2>/dev/null || TODO+=(service)
	classify 5
}

runtime() { # CVER RVER UNIT_SHA TARBALL RUNC UNIT
	(($# == 6)) || die "runtime: six arguments"
	runtime_state "$1" "$2" "$3"
	[[ $CLASS == foreign ]] && refuse "runtime: $DETAIL"
	local t
	for t in "${TODO[@]}"; do
		case $t in
			containerd)
				mkdir -p "$R/usr/local"
				tar -C "$R/usr/local" -xzf "$STAGE/$4" bin ;;
			runc) mkdir -p "$(dirname "$RUNC")"; install -m 0755 "$STAGE/$5" "$RUNC" ;;
			unit) mkdir -p "$(dirname "$UNIT")"; install -m 0644 "$STAGE/$6" "$UNIT" ;;
			config)
				local def
				def="$("$CONTAINERD" config default)" || die "containerd config default failed"
				[[ "$(grep -c 'SystemdCgroup = false' <<<"$def")" == 1 ]] ||
					die "containerd default config: expected exactly one 'SystemdCgroup = false'"
				write_file "$CONFIG" 0644 "$CONFIG_HEADER"$'\n'"${def/SystemdCgroup = false/SystemdCgroup = true}" ;;
			service) ;;
		esac
	done
	systemctl daemon-reload
	systemctl enable --now containerd
	runtime_state "$1" "$2" "$3"
	[[ $CLASS == healthy ]] || fail "runtime after the change: $CLASS: $DETAIL"
	echo "runtime: containerd v$1, runc $2, unit, config (SystemdCgroup = true), service active"
}

# ------------------------------------------------------------------- kernel
kernel_state() {
	TODO=() BAD=()
	local k m
	[[ -z "$(swapon --show --noheadings 2>/dev/null)" ]] || BAD+=("swap is active")
	if exists "$MODULES"; then same "$MODULES" "$MODULES_CONTENT" || BAD+=("$MODULES has other content"); else TODO+=(modules-file); fi
	if exists "$SYSCTL"; then same "$SYSCTL" "$SYSCTL_CONTENT" || BAD+=("$SYSCTL has other content"); else TODO+=(sysctl-file); fi
	for m in overlay br_netfilter; do
		[[ -d "$R/sys/module/$m" ]] || { TODO+=(modules-loaded); break; }
	done
	for k in $SYSCTL_KEYS; do
		[[ "$(sysctl -n "$k" 2>/dev/null)" == 1 ]] || { TODO+=(sysctl-live); break; }
	done
	classify 4
}

kernel() {
	kernel_state
	[[ $CLASS == foreign ]] && refuse "kernel: $DETAIL"
	exists "$MODULES" || write_file "$MODULES" 0644 "$MODULES_CONTENT"
	exists "$SYSCTL" || write_file "$SYSCTL" 0644 "$SYSCTL_CONTENT"
	modprobe overlay
	modprobe br_netfilter
	sysctl --system >/dev/null
	kernel_state
	[[ $CLASS == healthy ]] || fail "kernel after the change: $CLASS: $DETAIL"
	echo "kernel: overlay and br_netfilter loaded; $SYSCTL_KEYS = 1"
}

# ---------------------------------------------------------------- apt repo
sources_content() { echo "deb [signed-by=$KEYRING_VM] $1 /"; }
prefs_content() { # PKG=VER...
	local p first=yes
	for p in "$@"; do
		[[ $first == yes ]] || echo
		first=no
		printf 'Package: %s\nPin: version %s\nPin-Priority: 1001\n' "${p%%=*}" "${p#*=}"
	done
}
# The flat repository's package index, as apt names it under /var/lib/apt/lists.
repo_index() { local u="${1#https://}"; echo "$LISTS/${u//\//_}Packages"; }

apt_repo_state() { # REPO KEY_SHA PKG=VER...
	local repo=$1 ksha=$2
	shift 2
	TODO=() BAD=()
	if exists "$KEYRING"; then
		[[ -f $KEYRING && ! -L $KEYRING && "$(sha "$KEYRING")" == "$ksha" ]] || BAD+=("$KEYRING_VM is not the pinned key")
	else TODO+=(key); fi
	if exists "$SOURCES"; then same "$SOURCES" "$(sources_content "$repo")" || BAD+=("$SOURCES has other content"); else TODO+=(sources); fi
	if exists "$PREFS"; then same "$PREFS" "$(prefs_content "$@")" || BAD+=("$PREFS has other content"); else TODO+=(preferences); fi
	[[ -f "$(repo_index "$repo")" ]] || TODO+=(index)
	classify 4
}

apt_repo() { # REPO KEY_SHA KEYFILE PKG=VER...
	local repo=$1 ksha=$2 keyfile=$3
	shift 3
	check_repo "$repo"
	check_pkgs "$@"
	apt_repo_state "$repo" "$ksha" "$@"
	[[ $CLASS == foreign ]] && refuse "apt repository: $DETAIL"
	if ! exists "$KEYRING"; then
		[[ "$(sha "$STAGE/$keyfile")" == "$ksha" ]] || die "staged key does not match its pin"
		mkdir -p "$(dirname "$KEYRING")"
		install -m 0644 "$STAGE/$keyfile" "$KEYRING"
	fi
	exists "$SOURCES" || write_file "$SOURCES" 0644 "$(sources_content "$repo")"
	exists "$PREFS" || write_file "$PREFS" 0644 "$(prefs_content "$@")"
	apt-get update --error-on=any
	apt_repo_state "$repo" "$ksha" "$@"
	[[ $CLASS == healthy ]] || fail "apt repository after the change: $CLASS: $DETAIL"
	echo "apt repository: $repo with the pinned key; preferences for $#; index updated"
}

# --------------------------------------------------------------- candidates
# The version table of `apt-cache policy PKG` lists VER from REPO.
listed_from() { # PKG VER REPO
	apt-cache policy "$1" | awk -v v="$2" -v repo="${3%/}" '
		/^  Version table:/ { t = 1; next }
		t && /^ (\*\*\*| {3}) [^ ]/ { cur = ($1 == "***") ? $2 : $1; next }
		t && cur == v && index($0, repo) { found = 1 }
		END { exit !found }'
}

candidates() { # REPO PKG=VER...
	local repo=$1 p name ver cand host sim line
	shift
	check_repo "$repo"
	check_pkgs "$@"
	host="$(repo_host "$repo")"
	for p in "$@"; do
		name=${p%%=*} ver=${p#*=}
		cand="$(apt-cache policy "$name" | awk '/^  Candidate:/ && !n++ {print $2}')"
		[[ "$cand" == "$ver" ]] || refuse "candidate of $name is '${cand:-none}', pinned $ver"
		listed_from "$name" "$ver" "$repo" || refuse "$name $ver is not listed from $repo"
	done
	sim="$(apt-get install -s --no-install-recommends "$@")" || refuse "simulated install failed"
	while IFS= read -r line; do
		[[ $line == Inst\ * ]] || continue
		name="$(awk '{print $2}' <<<"$line")"
		ver="$(sed -nE 's/^Inst [^ ]+ (\[[^]]*\] )?\(([^ ]+) .*/\2/p' <<<"$line")"
		local pinned=""
		for p in "$@"; do [[ ${p%%=*} == "$name" ]] && pinned=${p#*=}; done
		if [[ -n $pinned ]]; then
			[[ "$ver" == "$pinned" ]] || refuse "simulated install of $name is $ver, pinned $pinned"
		elif [[ $line == *"$host"* ]]; then
			refuse "simulated install brings $name from $host, which is not pinned"
		fi
	done <<<"$sim"
	echo "candidates: OK ($# packages at their pins; nothing else from $host)"
}

# ----------------------------------------------------------------- packages
packages_state() { # PKG=VER...
	TODO=() BAD=()
	local p name ver st holds
	[[ -z "$(dpkg --audit 2>/dev/null)" ]] || BAD+=("dpkg --audit reports unfinished packages")
	holds=" $(apt-mark showhold 2>/dev/null | xargs) "
	for p in "$@"; do
		name=${p%%=*} ver=${p#*=}
		st="$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$name" 2>/dev/null || true)"
		if [[ $st == "installed $ver" ]]; then
			[[ $holds == *" $name "* ]] || TODO+=("hold:$name")
		elif [[ $st == installed\ * ]]; then
			BAD+=("$name installed at ${st#installed }, pinned $ver")
		else
			TODO+=("$name")
		fi
	done
	classify "$#"
	# absent means none of the packages is installed; a missing hold alone is partial.
	[[ $CLASS == absent && " ${TODO[*]} " == *" hold:"* ]] && CLASS=partial DETAIL="missing: ${TODO[*]}"
	return 0
}

install_pkgs() { # REPO PKG=VER...
	local repo=$1 host log rc=0 line p name found
	shift
	check_repo "$repo"
	check_pkgs "$@"
	host="$(repo_host "$repo")"
	packages_state "$@"
	[[ $CLASS == foreign ]] && refuse "packages: $DETAIL"
	mkdir -p "$LOGDIR"
	log="$LOGDIR/install-$(date -u +%Y%m%dT%H%M%SZ).log"
	DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends "$@" >"$log" 2>&1 || rc=$?
	cat "$log"
	((rc == 0)) || die "apt-get install exit $rc"
	# Transaction evidence: every package fetched from the repository is one of
	# the pinned ones, at its pin.
	while IFS= read -r line; do
		[[ $line == Get:* && $line == *"$host"* ]] || continue
		found=""
		for p in "$@"; do
			name=${p%%=*}
			if [[ " $line " == *" $name "* ]]; then
				found=$name
				[[ " $line " == *" ${p#*=} "* ]] || fail "fetched $name from $host at another version: $line"
			fi
		done
		[[ -n $found ]] || fail "fetched a package from $host that is not pinned: $line"
	done <"$log"
	apt-mark hold "${@%%=*}" >/dev/null
	packages_state "$@"
	[[ $CLASS == healthy ]] || fail "packages after the install: $CLASS: $DETAIL"
	echo "packages: $* installed and held"
}

# ---------------------------------------------------------------------- cni
cni() {
	local files p dump
	files="$(dpkg -L kubernetes-cni 2>/dev/null)" || refuse "kubernetes-cni is not installed"
	for p in $CNI_REQUIRED; do
		grep -qx "/opt/cni/bin/$p" <<<"$files" || refuse "kubernetes-cni has no /opt/cni/bin/$p"
	done
	! grep -qx /opt/cni/bin/flannel <<<"$files" || refuse "kubernetes-cni ships /opt/cni/bin/flannel"
	dump="$("$CONTAINERD" config dump)" || refuse "containerd config dump failed"
	grep -Eq "^[[:space:]]*bin_dirs = \[['\"]/opt/cni/bin['\"]\]$" <<<"$dump" ||
		refuse "containerd's effective CNI binary directory is not exactly /opt/cni/bin"
	grep -Eq '^[[:space:]]*use_internal_loopback = false$' <<<"$dump" ||
		refuse "containerd does not take loopback from the binary"
	echo "cni: [$CNI_REQUIRED] in kubernetes-cni; no flannel binary from the package; containerd uses /opt/cni/bin and the loopback binary"
}

# ------------------------------------------------------------------- report
report() { # PKG=VER...
	local p
	echo "kernel: $(uname -r)"
	echo "containerd: $(containerd_version || true)"
	echo "runc: $(runc_version || true)"
	for p in "$@"; do
		echo "package ${p%%=*}: $(dpkg-query -W -f='${db:Status-Status} ${Version}' "${p%%=*}" 2>/dev/null || echo absent)"
	done
	echo "holds: $(apt-mark showhold 2>/dev/null | xargs)"
	if [[ -f "$R/sys/fs/cgroup/cgroup.controllers" ]]; then echo "cgroup: v2"; else echo "cgroup: not v2"; fi
	echo "installed packages:"
	dpkg-query -W -f='${Package} ${Version}\n' 2>/dev/null
}

cmd="${1:-}"
shift || true
case $cmd in
	state-runtime) (($# == 3)) || die "state-runtime: three arguments"; runtime_state "$@"; emit ;;
	runtime) runtime "$@" ;;
	state-kernel) kernel_state; emit ;;
	kernel) kernel ;;
	state-apt-repo) (($# >= 3)) || die "state-apt-repo: REPO KEY_SHA PKG=VER..."; check_repo "$1"; check_pkgs "${@:3}"; apt_repo_state "$@"; emit ;;
	apt-repo) (($# >= 4)) || die "apt-repo: REPO KEY_SHA KEYFILE PKG=VER..."; apt_repo "$@" ;;
	candidates) (($# >= 2)) || die "candidates: REPO PKG=VER..."; candidates "$@" ;;
	state-packages) check_pkgs "$@"; packages_state "$@"; emit ;;
	install) (($# >= 2)) || die "install: REPO PKG=VER..."; install_pkgs "$@" ;;
	cni) cni ;;
	report) report "$@" ;;
	*) die "unknown subcommand '$cmd'" ;;
esac
