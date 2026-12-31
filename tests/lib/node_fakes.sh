#!/usr/bin/env bash
# Fake tools for the node side of phase prepare (SPEC-001 T11a, T11d). Source it,
# then `node_fakes DIR` writes the fakes into DIR, and `node_root_init ROOT`
# prepares one fake VM root. The node script and the fixed commands of
# scripts/lib/obsvm.sh run with PATH=DIR:/usr/bin:/bin and OBS_NODE_ROOT=ROOT.
# Every tool the node side uses is faked here, so a real apt, dpkg or
# systemctl is never reached. State lives under ROOT/fake. Calls are logged to
# $FAKE_NODE_LOG ("tool args").
#
# Failure injection (environment):
#   FAKE_SWAP=1                 swapon reports an active swap
#   FAKE_SIM_VERSION=name=ver   the simulation installs name at ver
#   FAKE_SIM_OMIT=name          the simulation leaves name out
#   FAKE_SIM_EXTRA=name         the simulation also installs name (from Ubuntu)
#   FAKE_SIM_UPGRADE=name       the simulation also upgrades name (from Ubuntu)
#   FAKE_SIM_REMOVE=name        the simulation also removes name
#   FAKE_SIM_FAIL=1             the simulation exits 100
#   FAKE_SIM_LIST_INSTALLED=1   the simulation also lists installed packages
#   FAKE_SIM_CONF=name=ver      the simulation also configures name at ver
#   FAKE_URIS=name              --print-uris lists a download of name
#   FAKE_URI_LOCAL=uri          --print-uris also lists this URI (a local file)
#   FAKE_URI_PREFIX=text        --print-uris lists the given files as textPATH
#                               (default "file:")
#   FAKE_URIS_EMPTY=1           --print-uris lists nothing on stdout
#   FAKE_URIS_LINE=text         --print-uris prints this line last on stdout
#                               (@FILE@ in it: the path of the first file given)
#   FAKE_URIS_STDERR=text       --print-uris prints this line on stderr
#   FAKE_URIS_EXIT=N            --print-uris exits N, its output unchanged
#   FAKE_NEEDS_DOWNLOAD=name    the real install needs name from the network:
#                               with --no-download it stops before any change
#                               (exit 100); without it, it fetches name
#                               (Get: line, ROOT/fake/fetched) and installs it
#   FAKE_APT_IGNORES_NO_DOWNLOAD=1  with FAKE_NEEDS_DOWNLOAD: fetches anyway
#   FAKE_APT_PARTIAL=N          apt-get install installs the first N, exits 100
#   FAKE_INSTALL_DRIFT=name=ver apt-get install records name at ver
#   FAKE_DPKG_AUDIT=1           dpkg --audit reports an unfinished package
#   FAKE_DPKG_AUDIT_EXIT=N      dpkg --audit exits N (its report, if any, kept)
#   FAKE_DPKG_QUERY_FAIL=name   dpkg-query -W name fails with exit 2 (an error,
#                               not "unknown package", which is exit 1)
#   FAKE_SHOWHOLD_FAIL=1        apt-mark showhold exits 1
#   FAKE_DPKG_LIST_FAIL=1       dpkg-query -W FORMAT (the list of every
#                               package) fails with exit 2
#   FAKE_GET_LOCAL=1            apt-get install prints "Get:N FILE ..." for
#                               each file it installs (a local acquisition)
#   FAKE_GET_LINE=text          apt-get install prints this line (any source)
#   FAKE_CNI_MISSING=plugin     kubernetes-cni lacks /opt/cni/bin/plugin
#   FAKE_CNI_FLANNEL=1          kubernetes-cni ships /opt/cni/bin/flannel
#   FAKE_CNI_BINDIR=dir         containerd config default names this CNI dir
#   FAKE_INSTALL_CORRUPT=name   install(1) corrupts the copy of a file named name
#   FAKE_SHOW_FAIL=1            systemctl show exits 1
#   FAKE_KUBELET_ACTIVE=state   systemctl show reports kubelet in this state
#   FAKE_CONTAINERD_START=N     systemctl show reports this start time
#   FAKE_PGREP_BUSY=name        pgrep finds a process of this name
#   FAKE_PGREP_EXIT=N           pgrep finds nothing and exits N (default 1)
#   FAKE_HOLD_IGNORE=name       apt-mark hold exits 0 but does not hold name
#
# apt's archive directory (real apt 2.8.3 behavior, read in its source, not
# run): Dir::Cache::Archives (-o), default ROOT/var/cache/apt/archives. When
# given with -o, the fake requires its partial/ directory to exist: that is the
# setup this lab chose (prepare.sh creates it), not a shown property of real
# apt, which prepares and locks its own directories. For each file given, an
# archive of the same file name and the same size in that directory is used
# in its place. The SHA-256 of the file each package was installed from is
# recorded in ROOT/fake/dpkg-src/<name>.
#
# Not modeled: dependency order, unpacked but unconfigured packages (an
# interrupted install leaves whole packages installed or absent), maintainer
# scripts, the _apt sandbox and its permissions, the exact text of real apt
# messages. The line formats (Inst, Conf, quoted URIs, Get:) follow apt 2.8.3's
# source; they are not checked against a real apt run. apt-get exits 2 unless
# LC_ALL=C, the locale prepare.sh sets for the apt output it parses.

node_fakes() {
	local d=$1
	mkdir -p "$d"
	ln -sf "$(command -v bash)" "$d/bash"

	cat >"$d/sha256sum" <<'FAKE'
#!/bin/sh
# like GNU sha256sum on stdin: "<hex>  -"
shasum -a 256 | awk '{print $1 "  -"}'
FAKE

	cat >"$d/install" <<'FAKE'
#!/bin/bash
# install(1) without ownership changes (tests are not root).
echo "install $*" >>"$FAKE_NODE_LOG"
args=()
while (($#)); do
	case $1 in -o | -g) shift 2 ;; *) args+=("$1"); shift ;; esac
done
/usr/bin/install "${args[@]}" || exit $?
last="${args[${#args[@]}-1]}"
if [[ -n "${FAKE_INSTALL_CORRUPT:-}" && $(basename "$last") == "$FAKE_INSTALL_CORRUPT" && -f $last ]]; then
	echo corrupted >>"$last"
fi
FAKE

	cat >"$d/uname" <<'FAKE'
#!/bin/sh
echo "${FAKE_KERNEL:-6.8.0-90-generic}"
FAKE

	cat >"$d/swapon" <<'FAKE'
#!/bin/sh
[ -n "${FAKE_SWAP:-}" ] && echo "/swap.img file 2G 0B -2"
exit 0
FAKE

	cat >"$d/modprobe" <<'FAKE'
#!/bin/sh
echo "modprobe $*" >>"$FAKE_NODE_LOG"
mkdir -p "$OBS_NODE_ROOT/sys/module/$1"
FAKE

	cat >"$d/sysctl" <<'FAKE'
#!/bin/bash
S=$OBS_NODE_ROOT/fake/sysctl
case $1 in
	-n) cat "$S/$2" 2>/dev/null || exit 255 ;;
	--system)
		echo "sysctl --system" >>"$FAKE_NODE_LOG"
		for f in "$OBS_NODE_ROOT"/etc/sysctl.d/*.conf; do
			[[ -f $f ]] || continue
			while IFS='=' read -r k v; do
				k="$(echo $k)" v="$(echo $v)"
				[[ -n $k && $k != \#* ]] && echo "$v" >"$S/$k"
			done <"$f"
		done ;;
	*) exit 2 ;;
esac
FAKE

	cat >"$d/systemctl" <<'FAKE'
#!/bin/bash
S=$OBS_NODE_ROOT/fake/systemd
case $1 in
	daemon-reload) echo "systemctl daemon-reload" >>"$FAKE_NODE_LOG" ;;
	enable)
		echo "systemctl $*" >>"$FAKE_NODE_LOG"
		[[ $2 == --now && $3 == containerd && -x $OBS_NODE_ROOT/usr/local/bin/containerd && -f $OBS_NODE_ROOT/etc/systemd/system/containerd.service ]] || exit 1
		echo "enabled active" >"$S/containerd" ;;
	show)
		# systemctl show -p PROPERTY... UNIT: exits 0 for an unknown unit too.
		[[ -n "${FAKE_SHOW_FAIL:-}" ]] && { echo "Failed to connect to bus" >&2; exit 1; }
		u=${!#}
		if [[ $u == containerd && -f $S/containerd ]]; then printf '%s\n' LoadState=loaded ActiveState=active MainPID=712 "ExecMainStartTimestampMonotonic=${FAKE_CONTAINERD_START:-1000}"
		elif [[ $u == kubelet && -f $OBS_NODE_ROOT/fake/dpkg/kubelet ]]; then printf '%s\n' LoadState=loaded "ActiveState=${FAKE_KUBELET_ACTIVE:-inactive}" SubState=dead UnitFileState=enabled
		else printf '%s\n' LoadState=not-found ActiveState=inactive SubState=dead UnitFileState=; fi ;;
	is-enabled) [[ "$(cat "$S/${3:-x}" 2>/dev/null)" == enabled* ]] ;;
	is-active) [[ "$(cat "$S/${3:-x}" 2>/dev/null)" == *active ]] ;;
	*) exit 2 ;;
esac
FAKE

	cat >"$d/dpkg-query" <<'FAKE'
#!/bin/bash
# dpkg-query -W -f=FORMAT [NAME]; db: $OBS_NODE_ROOT/fake/dpkg/<name> = "status version"
D=$OBS_NODE_ROOT/fake/dpkg
[[ $1 == -W ]] || exit 2
fmt=${2#-f=}
if (($# == 3)); then
	[[ $3 == "${FAKE_DPKG_QUERY_FAIL:-}" ]] && { echo "dpkg-query: error: cannot read the status database" >&2; exit 2; }
	[[ -f $D/$3 ]] || exit 1
	read -r st ver <"$D/$3"
	out=${fmt//'${db:Status-Status}'/$st}; out=${out//'${Version}'/$ver}; out=${out//'${Package}'/$3}
	printf '%b' "$out"
else
	[[ -n "${FAKE_DPKG_LIST_FAIL:-}" ]] && { echo "dpkg-query: error: cannot read the status database" >&2; exit 2; }
	for f in "$D"/*; do
		[[ -f $f ]] || continue
		read -r st ver <"$f"; n=$(basename "$f")
		out=${fmt//'${Package}'/$n}; out=${out//'${Version}'/$ver}; out=${out//'${db:Status-Status}'/$st}
		printf '%b' "$out"
	done
fi
FAKE

	cat >"$d/dpkg" <<'FAKE'
#!/bin/bash
D=$OBS_NODE_ROOT/fake/dpkg
case $1 in
	--audit)
		[[ -n "${FAKE_DPKG_AUDIT:-}" ]] && echo "The following packages are only half configured: kubelet"
		[[ -n "${FAKE_DPKG_AUDIT_EXIT:-}" ]] && { echo "dpkg: error: cannot read the status database" >&2; exit "$FAKE_DPKG_AUDIT_EXIT"; }
		exit 0 ;;
	-L)
		case $2 in
			kubelet|kubeadm|kubectl|cri-tools)
				[[ -f $D/$2 ]] || exit 1
				echo "/usr/bin/$2"
				echo "/usr/share/doc/$2/copyright"
				exit 0 ;;
		esac
		[[ $2 == kubernetes-cni && -f $D/kubernetes-cni ]] || exit 1
		echo /opt/cni/bin
		for p in bandwidth bridge dhcp host-local loopback portmap ptp tuning; do
			[[ $p == "${FAKE_CNI_MISSING:-}" ]] || echo "/opt/cni/bin/$p"
		done
		[[ -n "${FAKE_CNI_FLANNEL:-}" ]] && echo /opt/cni/bin/flannel
		exit 0 ;;
	--version) echo "Debian 'dpkg' package management program (fake)" ;;
	*) exit 2 ;;
esac
FAKE

	cat >"$d/pgrep" <<'FAKE'
#!/bin/sh
# pgrep: exit 1 nothing matches, 0 with a list, 2 or 3 on an error.
[ -n "${FAKE_PGREP_BUSY:-}" ] && { echo "4242 $FAKE_PGREP_BUSY"; exit 0; }
exit "${FAKE_PGREP_EXIT:-1}"
FAKE

	cat >"$d/apt-mark" <<'FAKE'
#!/bin/bash
H=$OBS_NODE_ROOT/fake/holds
touch "$H"
case $1 in
	hold) echo "apt-mark $*" >>"$FAKE_NODE_LOG"; shift; for n in "$@"; do [[ $n == "${FAKE_HOLD_IGNORE:-}" ]] && continue; grep -qx "$n" "$H" || echo "$n" >>"$H"; done ;;
	showhold) [[ -n "${FAKE_SHOWHOLD_FAIL:-}" ]] && exit 1; sort "$H" ;;
	*) exit 2 ;;
esac
FAKE

	# The VMs have no Kubernetes repository since T11d: apt-cache is not used.
	cat >"$d/apt-cache" <<'FAKE'
#!/bin/sh
echo "apt-cache $*" >>"$FAKE_NODE_LOG"
exit 2
FAKE

	cat >"$d/dpkg-deb" <<'FAKE'
#!/bin/bash
# dpkg-deb --field FILE FIELD: a fixture .deb is a text file of "Field: value" lines.
echo "dpkg-deb $*" >>"$FAKE_NODE_LOG"
[[ $1 == --field && -f $2 ]] || exit 2
v="$(sed -n "s/^$3: //p" "$2" | head -n 1)"
[[ -n $v ]] || exit 2
echo "$v"
FAKE

	cat >"$d/apt-get" <<'FAKE'
#!/bin/bash
# apt-get install [-s | --print-uris] FILE...: installs fixture .deb files
# into ROOT/fake/dpkg. Anything else (update, a package by name) exits 2.
F=$OBS_NODE_ROOT/fake
[[ $# -eq 1 && $1 == --version ]] && { echo "apt 2.8.3 (fake)"; exit 0; }
echo "apt-get $*" >>"$FAKE_NODE_LOG"
[[ ${LC_ALL:-} == C ]] || { echo "E: fake apt-get: LC_ALL is '${LC_ALL:-}', not C"; exit 2; }
files=() sim="" uris="" nodl="" sub="" cache="$OBS_NODE_ROOT/var/cache/apt/archives" ocache=""
while (($#)); do
	case $1 in
		-o) [[ $2 == Dir::Cache::Archives=* ]] && cache=${2#*=} ocache=1; shift 2 ;;
		-s) sim=1; shift ;;
		--print-uris) uris=1; shift ;;
		--no-download) nodl=1; shift ;;
		-y | -qq | --no-install-recommends) shift ;;
		install) sub=install; shift ;;
		/*) files+=("$1"); shift ;;
		*) echo "E: fake apt-get: unexpected argument $1"; exit 2 ;;
	esac
done
[[ $sub == install && ${#files[@]} -gt 0 ]] || exit 2
[[ -z $ocache || -d ${cache%/}/partial ]] || { echo "E: Archives directory ${cache%/}/partial is missing. - Acquire (2: No such file or directory)"; exit 100; }
field() { sed -n "s/^$2: //p" "$1" | head -n 1; }
# src FILE: the file apt takes for FILE: a same-name, same-size archive in
# the archive directory wins.
src() {
	local c="${cache%/}/$(basename "$1")"
	if [[ -f $c && "$(wc -c <"$c")" == "$(wc -c <"$1")" ]]; then echo "$c"; else echo "$1"; fi
}
if [[ -n $uris ]]; then
	[[ -n "${FAKE_URIS_STDERR:-}" ]] && echo "$FAKE_URIS_STDERR" >&2
	[[ -n "${FAKE_URIS_EMPTY:-}" ]] || for f in "${files[@]}"; do echo "'${FAKE_URI_PREFIX-file:}$f' $(basename "$f") $(wc -c <"$f" | tr -d ' ') SHA256:$(shasum -a 256 "$f" | awk '{print $1}')"; done
	[[ -n "${FAKE_URIS:-}" ]] && echo "'http://ports.ubuntu.com/ubuntu-ports/pool/main/x/$FAKE_URIS/${FAKE_URIS}_1.0_arm64.deb' ${FAKE_URIS}_1.0_arm64.deb 1000 SHA256:00"
	[[ -n "${FAKE_URI_LOCAL:-}" ]] && echo "'$FAKE_URI_LOCAL' $(basename "$FAKE_URI_LOCAL") 1000 SHA256:00"
	[[ -n "${FAKE_URIS_LINE:-}" ]] && printf '%s\n' "${FAKE_URIS_LINE//@FILE@/${files[0]}}"
	exit "${FAKE_URIS_EXIT:-0}"
fi
if [[ -n $sim ]]; then
	[[ -n "${FAKE_SIM_FAIL:-}" ]] && { echo "E: Unable to correct problems"; exit 100; }
	conf=()
	for f in "${files[@]}"; do
		s="$(src "$f")"
		n="$(field "$s" Package)" v="$(field "$s" Version)"
		[[ ${FAKE_SIM_VERSION:-} == "$n="* ]] && v=${FAKE_SIM_VERSION#*=}
		[[ $n == "${FAKE_SIM_OMIT:-}" ]] && continue
		inst=""; [[ "$(cat "$F/dpkg/$n" 2>/dev/null)" == "installed $v" ]] && inst=1
		[[ -z "${FAKE_SIM_LIST_INSTALLED:-}" && -n $inst ]] && continue
		echo "Inst $n ($v local-deb [arm64])"
		[[ -n $inst ]] || conf+=("Conf $n ($v local-deb [arm64])")
	done
	[[ -n "${FAKE_SIM_EXTRA:-}" ]] && echo "Inst $FAKE_SIM_EXTRA (1.0-1 Ubuntu:24.04/noble [arm64])"
	[[ -n "${FAKE_SIM_UPGRADE:-}" ]] && echo "Inst $FAKE_SIM_UPGRADE [1.0-1] (1.0-2 Ubuntu:24.04/noble-updates [arm64])"
	[[ -n "${FAKE_SIM_REMOVE:-}" ]] && echo "Remv $FAKE_SIM_REMOVE [1.0-1]"
	printf '%s\n' ${conf[@]+"${conf[@]}"}
	[[ -n "${FAKE_SIM_CONF:-}" ]] && echo "Conf ${FAKE_SIM_CONF%%=*} (${FAKE_SIM_CONF#*=} Ubuntu:24.04/noble [arm64])"
	exit 0
fi
if [[ -n "${FAKE_NEEDS_DOWNLOAD:-}" ]]; then
	if [[ -n $nodl && -z "${FAKE_APT_IGNORES_NO_DOWNLOAD:-}" ]]; then
		echo "E: Can't find a source to download version '1.0-1' of '$FAKE_NEEDS_DOWNLOAD:arm64'"
		exit 100
	fi
	echo "Get:1 http://ports.ubuntu.com/ubuntu-ports noble/main arm64 $FAKE_NEEDS_DOWNLOAD arm64 1.0-1 [1 kB]"
	echo "$FAKE_NEEDS_DOWNLOAD" >>"$F/fetched"
	echo "installed 1.0-1" >"$F/dpkg/$FAKE_NEEDS_DOWNLOAD"
fi
[[ -n "${FAKE_GET_LINE:-}" ]] && echo "$FAKE_GET_LINE"
i=0 g=0
mkdir -p "$F/dpkg-src"
for f in "${files[@]}"; do
	s="$(src "$f")"
	n="$(field "$s" Package)" v="$(field "$s" Version)"
	[[ "$(cat "$F/dpkg/$n" 2>/dev/null)" == "installed $v" ]] && continue
	[[ -n "${FAKE_APT_PARTIAL:-}" ]] && ((i >= FAKE_APT_PARTIAL)) && { echo "E: Sub-process returned an error code"; exit 100; }
	[[ ${FAKE_INSTALL_DRIFT:-} == "$n="* ]] && v=${FAKE_INSTALL_DRIFT#*=}
	[[ -n "${FAKE_GET_LOCAL:-}" ]] && { g=$((g + 1)); echo "Get:$g $f $n arm64 $v [1 kB]"; }
	echo "Unpacking $n ($v) ..."
	echo "installed $v" >"$F/dpkg/$n"
	shasum -a 256 "$s" | awk '{print $1}' >"$F/dpkg-src/$n"
	i=$((i + 1))
done
FAKE
	# Skip links: "$d/bash" points at the system bash, and GNU chmod would
	# follow it to a root-owned file and fail.
	for f in "$d"/*; do [[ -L $f ]] || chmod +x "$f"; done
}

# node_root_init ROOT: an empty fake VM root.
node_root_init() {
	local r=$1 k
	mkdir -p "$r/fake/dpkg" "$r/fake/systemd" "$r/fake/sysctl" "$r/sys/fs/cgroup" "$r/home/ubuntu" "$r/var/lib"
	: >"$r/sys/fs/cgroup/cgroup.controllers"
	for k in net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward; do echo 0 >"$r/fake/sysctl/$k"; done
}

# node_artifacts DIR CVER RVER: a containerd tarball and a runc binary whose
# fake programs report these versions. Sets NODE_TARBALL and NODE_RUNC.
node_artifacts() {
	local d=$1 cver=$2 rver=$3
	mkdir -p "$d/tree/bin"
	cat >"$d/tree/bin/containerd" <<FAKE
#!/bin/bash
case \$1 in
	--version) echo "containerd github.com/containerd/containerd/v2 v$cver fixture" ;;
	config)
		case \$2 in
			default) printf '%s\n' "version = 3" "[plugins.'io.containerd.cri.v1.runtime'.cni]" "  bin_dirs = ['\${FAKE_CNI_BINDIR:-/opt/cni/bin}']" \
				"  use_internal_loopback = false" "[plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.runc.options]" "  SystemdCgroup = false" ;;
			dump) cat "\$OBS_NODE_ROOT/etc/containerd/config.toml" ;;
		esac ;;
esac
FAKE
	printf '#!/bin/sh\necho fixture shim\n' >"$d/tree/bin/containerd-shim-runc-v2"
	printf '#!/bin/sh\necho fixture ctr\n' >"$d/tree/bin/ctr"
	chmod +x "$d/tree/bin/"*
	tar -C "$d/tree" -czf "$d/containerd.tar.gz" bin
	printf '#!/bin/sh\necho "runc version %s"\necho "commit: fixture"\n' "$rver" >"$d/runc.arm64"
	chmod +x "$d/runc.arm64"
	export NODE_TARBALL="$d/containerd.tar.gz" NODE_RUNC="$d/runc.arm64"
}

# node_deb FILE NAME VERSION [ARCH]: a fixture .deb (control fields as text).
node_deb() {
	mkdir -p "$(dirname "$1")"
	printf 'Package: %s\nVersion: %s\nArchitecture: %s\nDescription: fixture\n' "$2" "$3" "${4:-arm64}" >"$1"
}
