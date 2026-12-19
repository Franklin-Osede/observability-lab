#!/usr/bin/env bash
# Fake tools for the node side of phase prepare (SPEC-001 T11a). Source it,
# then `node_fakes DIR` writes the fakes into DIR, and `node_root_init ROOT`
# prepares one fake VM root. The node script and the fixed commands of
# scripts/lib/obsvm.sh run with PATH=DIR:/usr/bin:/bin and OBS_NODE_ROOT=ROOT.
# Every tool the node side uses is faked here, so a real apt, dpkg or
# systemctl is never reached. State lives under ROOT/fake. Calls are logged to
# $FAKE_NODE_LOG ("tool args").
#
# Failure injection (environment):
#   FAKE_SWAP=1                 swapon reports an active swap
#   FAKE_APT_UPDATE_FAIL=1      apt-get update exits 100, index not written
#   FAKE_CANDIDATE=name=ver     apt-cache policy shows this candidate
#   FAKE_POLICY_PAD_MIB=N       apt-cache policy writes N MiB after the Candidate line
#   FAKE_NOT_LISTED=name        the version table lists name from another URL
#   FAKE_SIM_VERSION=name=ver   the simulation installs name at ver
#   FAKE_SIM_K8S_EXTRA=name     the simulation also brings name from pkgs.k8s.io
#   FAKE_APT_PARTIAL=N          apt-get install installs the first N, exits 100
#   FAKE_INSTALL_DRIFT=name=ver apt-get install installs name at ver (index moved)
#   FAKE_GET_EXTRA=name         apt-get install also fetches name from pkgs.k8s.io
#   FAKE_DPKG_AUDIT=1           dpkg --audit reports an unfinished package
#   FAKE_CNI_MISSING=plugin     kubernetes-cni lacks /opt/cni/bin/plugin
#   FAKE_CNI_FLANNEL=1          kubernetes-cni ships /opt/cni/bin/flannel
#   FAKE_CNI_BINDIR=dir         containerd config default names this CNI dir
#   FAKE_INSTALL_CORRUPT=name   install(1) corrupts the copy of a file named name
#   FAKE_HOLD_IGNORE=name       apt-mark hold exits 0 but does not hold name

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
	[[ -f $D/$3 ]] || exit 1
	read -r st ver <"$D/$3"
	out=${fmt//'${db:Status-Status}'/$st}; out=${out//'${Version}'/$ver}; out=${out//'${Package}'/$3}
	printf '%b' "$out"
else
	for f in "$D"/*; do
		[[ -f $f ]] || continue
		read -r st ver <"$f"; n=$(basename "$f")
		out=${fmt//'${Package}'/$n}; out=${out//'${Version}'/$ver}
		printf '%b' "$out"
	done
fi
FAKE

	cat >"$d/dpkg" <<'FAKE'
#!/bin/bash
D=$OBS_NODE_ROOT/fake/dpkg
case $1 in
	--audit) [[ -n "${FAKE_DPKG_AUDIT:-}" ]] && echo "The following packages are only half configured: kubelet"; exit 0 ;;
	-L)
		[[ $2 == kubernetes-cni && -f $D/kubernetes-cni ]] || exit 1
		echo /opt/cni/bin
		for p in bandwidth bridge dhcp host-local loopback portmap ptp tuning; do
			[[ $p == "${FAKE_CNI_MISSING:-}" ]] || echo "/opt/cni/bin/$p"
		done
		[[ -n "${FAKE_CNI_FLANNEL:-}" ]] && echo /opt/cni/bin/flannel
		exit 0 ;;
	*) exit 2 ;;
esac
FAKE

	cat >"$d/apt-mark" <<'FAKE'
#!/bin/bash
H=$OBS_NODE_ROOT/fake/holds
touch "$H"
case $1 in
	hold) echo "apt-mark $*" >>"$FAKE_NODE_LOG"; shift; for n in "$@"; do [[ $n == "${FAKE_HOLD_IGNORE:-}" ]] && continue; grep -qx "$n" "$H" || echo "$n" >>"$H"; done ;;
	showhold) sort "$H" ;;
	*) exit 2 ;;
esac
FAKE

	cat >"$d/apt-cache" <<'FAKE'
#!/bin/bash
# apt-cache policy NAME. Repository: $OBS_NODE_ROOT/fake/repo ("name version"),
# visible only after apt-get update wrote the index.
F=$OBS_NODE_ROOT/fake
[[ $1 == policy ]] || exit 2
n=$2
url="$(awk '{print $3}' "$OBS_NODE_ROOT/etc/apt/sources.list.d/obs-lab-kubernetes.list" 2>/dev/null)"
url=${url%/}
vers=""
[[ -f $F/index-written ]] && vers="$(awk -v n="$n" '$1 == n {print $2}' "$F/repo" | xargs)"
cand=""
pin="$(awk -v n="$n" '$1 == "Package:" {p = $2} $1 == "Pin:" && p == n {print $3}' "$OBS_NODE_ROOT/etc/apt/preferences.d/obs-lab-kubernetes" 2>/dev/null)"
for v in $vers; do cand=$v; done
[[ -n $pin && " $vers " == *" $pin "* ]] && cand=$pin
[[ ${FAKE_CANDIDATE:-} == "$n="* ]] && cand=${FAKE_CANDIDATE#*=}
inst="(none)"
[[ -f $F/dpkg/$n ]] && inst="$(awk '{print $2}' "$F/dpkg/$n")"
echo "$n:"
echo "  Installed: $inst"
echo "  Candidate: ${cand:-(none)}"
# Padding far beyond a pipe buffer on Linux and macOS: a reader that stops at
# the Candidate line makes a write fail every time. Written with the printf
# builtin, no inner pipe: with SIGPIPE at its default the write kills this
# script (141); with SIGPIPE ignored it fails and the script exits 141.
if [[ -n ${FAKE_POLICY_PAD_MIB:-} ]]; then
	printf -v pad '%-63s\n' '     pad' # one 64-byte line
	for _ in 1 2 3 4 5 6 7 8 9 10; do pad+=$pad; done # 1024 lines, 64 KiB
	for ((i = 0; i < FAKE_POLICY_PAD_MIB * 16; i++)); do printf '%s' "$pad" || exit 141; done
fi
echo "  Version table:"
for v in $vers; do
	echo "     $v 500"
	if [[ $n == "${FAKE_NOT_LISTED:-}" ]]; then echo "        500 https://mirror.example/deb  Packages"
	else echo "        500 $url  Packages"; fi
done
FAKE

	cat >"$d/apt-get" <<'FAKE'
#!/bin/bash
F=$OBS_NODE_ROOT/fake
echo "apt-get $*" >>"$FAKE_NODE_LOG"
args=() sim=""
while (($#)); do
	case $1 in
		-o) shift 2 ;;
		-s) sim=1; shift ;;
		-y | --no-install-recommends | --error-on=any) shift ;;
		*) args+=("$1"); shift ;;
	esac
done
case ${args[0]} in
update)
	[[ -n "${FAKE_APT_UPDATE_FAIL:-}" ]] && { echo "E: Failed to fetch"; exit 100; }
	url="$(awk '{print $3}' "$OBS_NODE_ROOT/etc/apt/sources.list.d/obs-lab-kubernetes.list" 2>/dev/null)" || exit 100
	u=${url#https://}
	mkdir -p "$OBS_NODE_ROOT/var/lib/apt/lists"
	cp "$F/repo" "$OBS_NODE_ROOT/var/lib/apt/lists/${u//\//_}Packages"
	touch "$F/index-written" ;;
install)
	i=0
	for p in "${args[@]:1}"; do
		n=${p%%=*} v=${p#*=}
		if [[ -n $sim ]]; then
			[[ ${FAKE_SIM_VERSION:-} == "$n="* ]] && v=${FAKE_SIM_VERSION#*=}
			[[ "$(cat "$F/dpkg/$n" 2>/dev/null)" == "installed $v" ]] && continue
			echo "Inst $n ($v isv:kubernetes:core:stable:v1.37:pkgs.k8s.io [arm64])"
			continue
		fi
		[[ -n "${FAKE_APT_PARTIAL:-}" ]] && ((i >= FAKE_APT_PARTIAL)) && { echo "E: Sub-process returned an error code"; exit 100; }
		[[ ${FAKE_INSTALL_DRIFT:-} == "$n="* ]] && v=${FAKE_INSTALL_DRIFT#*=}
		echo "Get:$((i + 1)) https://pkgs.k8s.io/core:/stable:/v1.37/deb  $n $v [1 kB]"
		echo "installed $v" >"$F/dpkg/$n"
		i=$((i + 1))
	done
	if [[ -n $sim ]]; then
		echo "Inst conntrack (1:1.4.8-1ubuntu1 Ubuntu:24.04/noble [arm64])"
		[[ -n "${FAKE_SIM_K8S_EXTRA:-}" ]] && echo "Inst $FAKE_SIM_K8S_EXTRA (9.9.9-1.1 isv:kubernetes:core:stable:v1.37:pkgs.k8s.io [arm64])"
		exit 0
	fi
	if [[ -n "${FAKE_GET_EXTRA:-}" ]]; then
		echo "Get:9 https://pkgs.k8s.io/core:/stable:/v1.37/deb  $FAKE_GET_EXTRA 9.9.9-1.1 [1 kB]"
		echo "installed 9.9.9-1.1" >"$F/dpkg/$FAKE_GET_EXTRA"
	fi ;;
*) exit 2 ;;
esac
FAKE
	# Skip links: "$d/bash" points at the system bash, and GNU chmod would
	# follow it to a root-owned file and fail.
	for f in "$d"/*; do [[ -L $f ]] || chmod +x "$f"; done
}

# node_root_init ROOT: an empty fake VM root with the pinned repository content.
# REPO lines: the five pinned versions of the fixture plus a newer kubeadm.
node_root_init() {
	local r=$1 k
	mkdir -p "$r/fake/dpkg" "$r/fake/systemd" "$r/fake/sysctl" "$r/sys/fs/cgroup" "$r/home/ubuntu" "$r/var/lib"
	: >"$r/sys/fs/cgroup/cgroup.controllers"
	for k in net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward; do echo 0 >"$r/fake/sysctl/$k"; done
	printf '%s\n' "kubeadm 1.37.2-1.1" "kubeadm 1.37.3-1.1" "kubelet 1.37.2-1.1" "kubectl 1.37.2-1.1" \
		"cri-tools 1.37.0-1.1" "kubernetes-cni 1.7.1-1.1" >"$r/fake/repo"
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
