#!/usr/bin/env bash
# Node side of phase `prepare` (SPEC-001 T11a, T11d, FR-009 to FR-012). Runs inside
# an obs VM as root, only through OBS_NODE_RUN (scripts/lib/obsvm.sh), which
# checks this file's SHA-256 first. The host runs the prepare barrier before
# every mutating subcommand and decides from the read-only state-* answers.
#
#   state-runtime  CVER RVER UNIT_SHA                     read-only
#   runtime        CVER RVER UNIT_SHA TARBALL RUNC UNIT   P2
#   state-kernel                                          read-only
#   kernel                                                P3
#   state-packages PKG=VER...                             read-only
#   install        PKG=VER=SHA256...                      P6 (from the files)
#   cni                                                   P7, read-only
#   report         PKG=VER...                             P8, read-only
#
# state-* print one line "state: healthy|absent|partial|foreign: detail" and
# exit 0, or exit 1 with no state line when a tool they read fails (the state
# is then unknown). Exit codes otherwise: 0 done, 1 error, 4 refused (state this lab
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
# Amendment A4: the five Kubernetes packages come from their pinned .deb files
# in the root stage, named as the index names them; no repository, no key.
ARCH=arm64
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
# check_debs PKG=VER=SHA256...: a package name, an exact version, a SHA-256.
check_debs() {
	local p
	(($# > 0)) || die "no packages given"
	for p in "$@"; do
		[[ $p =~ ^[a-z0-9][a-z0-9.+-]*=[0-9][A-Za-z0-9.+~-]*=[0-9a-f]{64}$ ]] || die "not PKG=VERSION=SHA256: $p"
	done
}
# deb_file PKG=VER=SHA256: the root-owned copy of that package file.
deb_file() { local nv=${1%=*}; echo "$STAGE/${nv%%=*}_${nv#*=}_${ARCH}.deb"; }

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

# ----------------------------------------------------------------- packages
# Each P6 install attempt writes one log under LOGDIR. Its first line,
# "obs-lab: files: PKG=VER=SHA256...", names the checked files apt was given;
# the rest is apt's output, written as apt runs, so it survives an
# interruption. A line matching GET_RE means apt fetched from the network.
GET_RE='^Get:[0-9]+ [a-z]+://'
install_logs() { compgen -G "$LOGDIR/install-*.log" || true; }

# packages_state PKG=VER...: TODO, BAD and CLASS of the five packages.
# A package tool that fails (as opposed to answering "not installed") stops
# here with exit 1: the state is unknown, so nothing is decided from it.
packages_state() { # PKG=VER...
	TODO=() BAD=()
	local p name ver st holds audit arc=0 qrc logs=() files=" " fetched
	audit="$(dpkg --audit 2>/dev/null)" || arc=$?
	if [[ -n $audit ]]; then BAD+=("dpkg --audit reports unfinished packages")
	elif ((arc != 0)); then die "dpkg --audit failed (exit $arc) and reported nothing: package state unknown"; fi
	holds="$(apt-mark showhold 2>/dev/null)" || die "apt-mark showhold failed: holds unknown"
	holds=" $(xargs <<<"$holds") "
	mapfile -t logs < <(install_logs)
	if ((${#logs[@]} > 0)); then
		# A fetch seen by an earlier attempt is never forgotten by a retry.
		fetched="$(grep -lE "$GET_RE" "${logs[@]}" | head -n 1 || true)"
		[[ -z $fetched ]] || BAD+=("an earlier install fetched a package from the network (${fetched#"$R"})")
		files=" $(sed -n 's/^obs-lab: files: //p' "${logs[@]}" | xargs) "
	fi
	for p in "$@"; do
		name=${p%%=*} ver=${p#*=} qrc=0
		# dpkg-query exits 1 for a package it does not know, 2 on an error.
		st="$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$name" 2>/dev/null)" || qrc=$?
		((qrc <= 1)) || die "dpkg-query failed for $name (exit $qrc): package state unknown"
		if [[ $st == "installed $ver" ]]; then
			# At its pin, but only an install by this lab (its log names
			# this file) counts as ours; anything else is not repaired.
			if [[ $files != *" $name=$ver="* ]]; then BAD+=("$name is installed at its pin, but no install of it by this lab is recorded")
			elif [[ $holds != *" $name "* ]]; then TODO+=("hold:$name"); fi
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

# check_files PKG=VER=SHA256...: each root-owned copy is a regular file with
# its pinned SHA-256, and its control fields name the pinned package, version
# and architecture. Read-only; a difference refuses before apt runs.
check_files() {
	local p f nv name ver field got
	for p in "$@"; do
		f="$(deb_file "$p")" nv=${p%=*}
		name=${nv%%=*} ver=${nv#*=}
		[[ -f $f && ! -L $f ]] || refuse "$name: ${f#"$R"} is missing or not a regular file"
		[[ "$(sha "$f")" == "${p##*=}" ]] || refuse "$name: the root-owned copy ${f#"$R"} does not match its pinned SHA-256"
		for field in "Package=$name" "Version=$ver" "Architecture=$ARCH"; do
			got="$(dpkg-deb --field "$f" "${field%%=*}")" || refuse "$name: cannot read the control field ${field%%=*}"
			[[ "$got" == "${field#*=}" ]] || refuse "$name: control field ${field%%=*} is '$got', pinned '${field#*=}'"
		done
	done
}

# new_archives: a new, empty, root-owned directory for apt's package archives
# (with the partial/ directory apt requires), used by the simulation, the
# download check and the install of one attempt. apt reuses an archive already
# in its archive directory when name, version, architecture and size match,
# without comparing it with the file it was given (apt 2.8.3 source,
# pkgAcqArchive); in a new empty directory there is none, so the file apt
# installs can only be the checked one. Sets APT_ARCHIVES (apt options).
new_archives() {
	local base="$R/var/lib/obs-lab/apt-archives" d
	[[ -d $base ]] || mkdir -m 0700 "$base"
	d="$base/$(date -u +%Y%m%dT%H%M%SZ)-$$"
	mkdir -m 0700 "$d" || die "cannot create a new apt archive directory ${d#"$R"}"
	mkdir -m 0700 "$d/partial"
	APT_ARCHIVES=(-o "Dir::Cache::Archives=$d/")
}

# pin_of NAME PKG=VER=SHA256...: the pinned version of NAME, or nothing.
pin_of() {
	local n=$1 p nv
	shift
	for p in "$@"; do nv=${p%=*}; [[ ${nv%%=*} == "$n" ]] && { echo "${nv#*=}"; return 0; }; done
	return 0
}

# check_plan MISSING -- PKG=VER=SHA256...: the simulated install of the files
# installs exactly the packages in MISSING (those not installed yet), each at
# its pin, configures only those, and changes nothing else: no other package,
# no upgrade, no removal, no other configuration, no download. Read-only
# (apt-get -s and --print-uris), with the archive directory of the attempt.
check_plan() {
	local missing=() files=() p want line name ver planned=() sim uris
	while [[ $1 != -- ]]; do missing+=("$1"); shift; done
	shift
	for p in "$@"; do files+=("$(deb_file "$p")"); done
	sim="$(apt-get "${APT_ARCHIVES[@]}" install -s --no-download --no-install-recommends "${files[@]}" 2>&1)" || refuse "simulated install failed: $(tail -n 1 <<<"$sim")"
	while IFS= read -r line; do
		case $line in
			Inst\ *)
				name="$(awk '{print $2}' <<<"$line")"
				[[ $line =~ ^Inst\ [^\ ]+\ \[ ]] && refuse "simulated install upgrades $name"
				ver="$(sed -nE 's/^Inst [^ ]+ \(([^ ]+) .*/\1/p' <<<"$line")"
				want="$(pin_of "$name" "$@")"
				[[ -n $want ]] || refuse "simulated install adds $name, which is not one of the pinned packages"
				[[ "$ver" == "$want" ]] || refuse "simulated install of $name is ${ver:-unreadable}, pinned $want"
				planned+=("$name") ;;
			Conf\ *)
				# Configuring is part of installing; only the packages
				# being installed, at their pins, may be configured.
				name="$(awk '{print $2}' <<<"$line")"
				ver="$(sed -nE 's/^Conf [^ ]+ \(([^ ]+) .*/\1/p' <<<"$line")"
				[[ " ${missing[*]} " == *" $name "* ]] || refuse "simulated install configures $name, which is not one of the packages to install"
				want="$(pin_of "$name" "$@")"
				[[ "$ver" == "$want" ]] || refuse "simulated configuration of $name is ${ver:-unreadable}, pinned $want" ;;
			Remv\ * | Purg\ *) refuse "simulated install removes $(awk '{print $2}' <<<"$line")" ;;
		esac
	done <<<"$sim"
	[[ "$(printf '%s\n' ${planned[@]+"${planned[@]}"} | sort | xargs)" == "$(printf '%s\n' "${missing[@]}" | sort | xargs)" ]] ||
		refuse "simulated install [${planned[*]-}] is not exactly the packages not installed yet [${missing[*]}]"
	# Nothing may be fetched: every URI apt would download is refused. apt
	# lists a local file with a quoted file: URI; those are allowed.
	uris="$(apt-get "${APT_ARCHIVES[@]}" install --print-uris -qq --no-install-recommends "${files[@]}" 2>&1)" || refuse "download check failed: $(tail -n 1 <<<"$uris")"
	line="$(grep -E "^'" <<<"$uris" | grep -vE "^'file:" | head -n 1 || true)"
	[[ -z $line ]] || refuse "the install would download: $line"
}

install_debs() { # PKG=VER=SHA256...
	local p pv=() missing=() files=() log rc=0
	check_debs "$@"
	for p in "$@"; do pv+=("${p%=*}"); done
	packages_state "${pv[@]}"
	[[ $CLASS == foreign ]] && refuse "packages: $DETAIL"
	# On a retry only the packages not installed yet are expected in the plan.
	for p in "${TODO[@]}"; do [[ $p == hold:* ]] || missing+=("$p"); done
	if ((${#missing[@]} > 0)); then
		check_files "$@"
		new_archives
		check_plan "${missing[@]}" -- "$@"
		for p in "$@"; do files+=("$(deb_file "$p")"); done
		mkdir -p "$LOGDIR"
		log="$LOGDIR/install-$(date -u +%Y%m%dT%H%M%SZ)-$$.log"
		[[ ! -e $log ]] || die "install log ${log#"$R"} exists already"
		echo "obs-lab: files: $*" >"$log"
		# Downloads disabled: a package apt would have to fetch makes the
		# install fail. This does not make the install equal the simulation.
		DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 "${APT_ARCHIVES[@]}" install -y --no-download --no-install-recommends "${files[@]}" >>"$log" 2>&1 || rc=$?
		cat "$log"
		# Checked whatever apt's exit code; the log stays, so a retry refuses too.
		! grep -Eq "$GET_RE" "$log" || fail "apt-get fetched a package: $(grep -E "$GET_RE" "$log" | head -n 1)"
		((rc == 0)) || die "apt-get install exit $rc: the packages step is not done"
	fi
	apt-mark hold "${pv[@]%%=*}" >/dev/null
	packages_state "${pv[@]}"
	[[ $CLASS == healthy ]] || fail "packages after the install: $CLASS: $DETAIL"
	if ((${#missing[@]} > 0)); then
		echo "packages: installed this run from the checked files: ${missing[*]}; all five at their pins and held"
	else
		echo "packages: nothing installed this run; the five are at their pins, installed by an earlier attempt of this step (its log names the files), and now held"
	fi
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
	state-packages) check_pkgs "$@"; packages_state "$@"; emit ;;
	install) install_debs "$@" ;;
	cni) cni ;;
	report) report "$@" ;;
	*) die "unknown subcommand '$cmd'" ;;
esac
