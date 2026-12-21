#!/usr/bin/env bash
# Tests for the node side of phase prepare (SPEC-001 T11a, T11d): the fixed commands
# OBS_NODE_CHECK, OBS_NODE_INSTALL and OBS_NODE_RUN of scripts/lib/obsvm.sh,
# and scripts/cluster/node/prepare.sh. Everything runs under a fake VM root
# (OBS_NODE_ROOT) with fake apt, dpkg, systemctl, sysctl, modprobe, swapon,
# install and sha256sum (tests/lib/node_fakes.sh). No root, no network.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
umask 022 # the safe-path checks refuse group- or other-writable fixtures
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# shellcheck source=tests/lib/node_fakes.sh
source "$ROOT/tests/lib/node_fakes.sh"
NB="$WORK/nodebin"
node_fakes "$NB"
COPYFILE_DISABLE=1 node_artifacts "$WORK/art" 2.2.1 1.3.0
export FAKE_NODE_LOG="$WORK/node.log"
NODE="$ROOT/scripts/cluster/node/prepare.sh"
# The constants, as the host has them.
# shellcheck source=scripts/lib/obsvm.sh
source "$ROOT/scripts/lib/obsvm.sh"
[[ -n "${OBS_NODE_CHECK:-}" && -n "${OBS_NODE_INSTALL:-}" && -n "${OBS_NODE_RUN:-}" ]] || { echo "FAIL  cannot read the node constants"; exit 1; }

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; failc=$((failc + 1)); }
check() { if [[ "$2" == yes ]]; then ok "$1"; else no "$1 (rc=$rc): $out"; fi; }

R=""
fresh() { # new fake VM root
	R="$WORK/root.$RANDOM$RANDOM"
	node_root_init "$R"
	: >"$FAKE_NODE_LOG"
}
# nrun [VAR=value...] -- ARGS: runs ARGS in the node environment.
nrun() {
	local envs=()
	while (($#)) && [[ $1 != -- ]]; do envs+=("$1"); shift; done
	shift
	rc=0
	out="$(env PATH="$NB:/usr/bin:/bin" OBS_NODE_ROOT="$R" OBS_NODE_UID="$(id -u)" ${envs[@]+"${envs[@]}"} "$@" 2>&1)" || rc=$?
}
# node [FAKE_X=value...] SUBCOMMAND ARGS: runs prepare.sh in the node environment.
node() { local e=(); while (($#)) && [[ $1 =~ ^FAKE_[A-Z0-9_]+= ]]; do e+=("$1"); shift; done; nrun ${e[@]+"${e[@]}"} -- bash "$NODE" "$@"; }
sha() { shasum -a 256 "$1" | awk '{print $1}'; }
stage() { mkdir -p "$R/home/ubuntu/obs-lab-stage"; cp "$1" "$R/home/ubuntu/obs-lab-stage/$2"; }
nlog() { cat "$FAKE_NODE_LOG"; }

PKGS=(kubeadm=1.37.2-1.1 kubelet=1.37.2-1.1 kubectl=1.37.2-1.1 cri-tools=1.37.0-1.1 kubernetes-cni=1.7.1-1.1)
# The five fixture .deb files (amendment A4) and PKGF: PKG=VER=SHA256 for install.
PKGF=()
for p in "${PKGS[@]}"; do
	node_deb "$WORK/debs/${p%%=*}_${p#*=}_arm64.deb" "${p%%=*}" "${p#*=}"
	PKGF+=("$p=$(sha "$WORK/debs/${p%%=*}_${p#*=}_arm64.deb")")
done
printf 'fixture unit\n' >"$WORK/containerd.service"
printf 'fixture data\n' >"$WORK/data.bin"
USHA="$(sha "$WORK/containerd.service")" DSHA="$(sha "$WORK/data.bin")"
NSHA="$(sha "$NODE")"

if [[ "$(PATH="$NB:/usr/bin:/bin" command -v apt-get)" == "$NB/apt-get" && "$(PATH="$NB:/usr/bin:/bin" command -v systemctl)" == "$NB/systemctl" ]]; then
	ok "closed node PATH: the fakes shadow apt-get and systemctl"
else no "closed node PATH"; exit 1; fi

# ------------------------------------------------------------ fixed commands
fresh
stage "$NODE" prepare.sh; stage "$WORK/data.bin" data.bin
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab bin prepare.sh "$NSHA" stage data.bin "$DSHA"
check "node-check on an empty root: both missing" "$([[ $rc -eq 0 && $out == $'missing bin/prepare.sh\nmissing stage/data.bin' ]] && echo yes)"
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage data.bin "$DSHA"
check "node-install: copies into /var/lib/obs-lab, mode 0700, root copies verified" \
	"$([[ $rc -eq 0 && "$(sha "$R/var/lib/obs-lab/bin/prepare.sh")" == "$NSHA" && -n "$(find "$R/var/lib/obs-lab/stage/data.bin" -perm 700)" && -n "$(find "$R/var/lib/obs-lab" -maxdepth 0 -perm 700)" ]] && echo yes)"
check "  the user transfer stage is removed after the install" "$([[ ! -e $R/home/ubuntu/obs-lab-stage ]] && echo yes)"
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab bin prepare.sh "$NSHA" stage data.bin "$DSHA"
check "node-check after the install: both ok" "$([[ $out == $'ok bin/prepare.sh\nok stage/data.bin' ]] && echo yes)"
: >"$FAKE_NODE_LOG"
stage "$WORK/data.bin" data.bin
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab stage data.bin "$DSHA"
check "node-install: a root copy with the right hash is kept, not copied again" "$([[ $rc -eq 0 && -z "$(nlog)" ]] && echo yes)"

fresh
mkdir -p "$R/var/lib/obs-lab/bin" "$R/var/lib/obs-lab/stage"; echo other >"$R/var/lib/obs-lab/stage/data.bin"
stage "$NODE" prepare.sh; stage "$WORK/data.bin" data.bin
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage data.bin "$DSHA"
check "node-install: a root copy with another hash stops (exit 4), not overwritten" \
	"$([[ $rc -eq 4 && "$(cat "$R/var/lib/obs-lab/stage/data.bin")" == other ]] && echo yes)"
check "  the copy made earlier in this attempt is removed; existing directories kept" \
	"$([[ ! -e $R/var/lib/obs-lab/bin/prepare.sh && -d $R/var/lib/obs-lab/bin ]] && echo yes)"
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab stage data.bin "$DSHA"
check "node-check: another hash is a mismatch" "$([[ $out == "mismatch stage/data.bin" ]] && echo yes)"

fresh
stage "$NODE" prepare.sh; stage "$WORK/data.bin" data.bin
nrun FAKE_INSTALL_CORRUPT=data.bin -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage data.bin "$DSHA"
check "node-install: a root copy that does not hash to its pin fails (exit 3)" "$([[ $rc -eq 3 && $out == *"SHA-256 of the root copy does not match"* ]] && echo yes)"
check "  everything this attempt created is removed (files and the new directories)" "$([[ ! -e $R/var/lib/obs-lab ]] && echo yes)"

fresh
mkdir -p "$R/var/lib/obs-lab"; ln -s /tmp "$R/var/lib/obs-lab/bin"
stage "$NODE" prepare.sh
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA"
check "node-install: a link in place of a directory is refused (exit 4)" "$([[ $rc -eq 4 && ! -e /tmp/prepare.sh ]] && echo yes)"

# Ownership and mode (review 2026-12-18): a path ubuntu could write lets a
# file change between its hash check and its use, so every path from / down
# to the file must be owned by root and not writable by group or others.
fresh
stage "$NODE" prepare.sh; stage "$WORK/data.bin" data.bin
mkdir -p "$R/var/lib/obs-lab"; chmod 0777 "$R/var/lib/obs-lab"
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab bin prepare.sh "$NSHA" stage data.bin "$DSHA"
check "node-check: /var/lib/obs-lab writable by others: unsafe, before any copy" "$([[ $rc -eq 0 && $out == $'unsafe bin/prepare.sh\nunsafe stage/data.bin' ]] && echo yes)"
: >"$FAKE_NODE_LOG"
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage data.bin "$DSHA"
check "node-install: /var/lib/obs-lab writable by others: refused (exit 4), nothing copied" \
	"$([[ $rc -eq 4 && $out == *"writable by others: nothing copied"* && ! -e $R/var/lib/obs-lab/bin && -z "$(nlog)" && -e $R/home/ubuntu/obs-lab-stage/prepare.sh ]] && echo yes)"
fresh
stage "$NODE" prepare.sh
chmod 0775 "$R/var/lib"
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA"
check "node-install: /var/lib writable by group: refused (exit 4), /var/lib/obs-lab not created" "$([[ $rc -eq 4 && ! -e $R/var/lib/obs-lab ]] && echo yes)"
fresh
stage "$NODE" prepare.sh
nrun OBS_NODE_UID=99999 -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA"
check "node-install: directories not owned by the expected owner (root in a VM): refused (exit 4)" "$([[ $rc -eq 4 && ! -e $R/var/lib/obs-lab ]] && echo yes)"
fresh
stage "$NODE" prepare.sh; stage "$WORK/data.bin" data.bin
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage data.bin "$DSHA"
chmod 0666 "$R/var/lib/obs-lab/stage/data.bin"
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab stage data.bin "$DSHA"
check "node-check: a root copy with the right hash but writable by others: unsafe, not ok" "$([[ $out == "unsafe stage/data.bin" ]] && echo yes)"
stage "$WORK/data.bin" data.bin; : >"$FAKE_NODE_LOG"
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab stage data.bin "$DSHA"
check "node-install: reuse of a right-hash copy writable by others: refused (exit 4), not reused" "$([[ $rc -eq 4 && $out == *"not reused"* && -z "$(nlog)" ]] && echo yes)"
chmod 0700 "$R/var/lib/obs-lab/stage/data.bin"; chmod 0757 "$R/var/lib/obs-lab/bin"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "node-run: bin directory writable by others: refused (exit 3), not run (no state line)" "$([[ $rc -eq 3 && $out == *"writable by others: not run"* && $out != *"state:"* ]] && echo yes)"
chmod 0700 "$R/var/lib/obs-lab/bin"; chmod 0646 "$R/var/lib/obs-lab/bin/prepare.sh"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "node-run: the script writable by others, right hash: refused (exit 3), not run" "$([[ $rc -eq 3 && $out == *"not run"* && $out != *"state:"* ]] && echo yes)"
chmod 0700 "$R/var/lib/obs-lab/bin/prepare.sh"; chmod 0777 "$R/var"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "node-run: /var writable by others: refused (exit 3), not run" "$([[ $rc -eq 3 && $out == *"not run"* ]] && echo yes)"
chmod 0755 "$R/var"
nrun OBS_NODE_UID=99999 -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "node-run: not owned by the expected owner: refused (exit 3), not run" "$([[ $rc -eq 3 && $out == *"not run"* ]] && echo yes)"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
: >"$FAKE_NODE_LOG"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "  control: the same root copy with a safe chain runs (prints its state line)" "$([[ $rc -ne 3 && $out == *"state:"* ]] && echo yes)"

fresh
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "node-run: script not installed: exit 3" "$([[ $rc -eq 3 && $out == *"not installed"* ]] && echo yes)"
mkdir -p "$R/var/lib/obs-lab/bin"; cp "$NODE" "$R/var/lib/obs-lab/bin/prepare.sh"; echo "echo TAMPERED" >>"$R/var/lib/obs-lab/bin/prepare.sh"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "node-run: root copy with another hash: exit 3, not run" "$([[ $rc -eq 3 && $out != *TAMPERED* && $out == *"does not match"* ]] && echo yes)"
rm "$R/var/lib/obs-lab/bin/prepare.sh"; cp "$NODE" "$R/var/lib/obs-lab/elsewhere.sh"; ln -s "$R/var/lib/obs-lab/elsewhere.sh" "$R/var/lib/obs-lab/bin/prepare.sh"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "node-run: a link in place of the root copy is refused (exit 3), even to a matching file" "$([[ $rc -eq 3 && $out == *"not installed"* ]] && echo yes)"
rm "$R/var/lib/obs-lab/bin/prepare.sh"
cp "$NODE" "$R/var/lib/obs-lab/bin/prepare.sh"
mkdir -p "$R/home/ubuntu/obs-lab-stage"; printf 'echo FROM-USER-STAGE\n' >"$R/home/ubuntu/obs-lab-stage/prepare.sh"
: >"$FAKE_NODE_LOG"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" prepare.sh state-kernel
check "node-run: runs the verified root copy, never the user stage" "$([[ $rc -eq 0 && $out == "state: absent:"* && $out != *FROM-USER-STAGE* ]] && echo yes)"
check "  node-run copies or installs nothing" "$([[ -z "$(nlog)" ]] && echo yes)"
cp "$NODE" "$R/var/lib/obs-lab/prepare.sh"
nrun -- bash -c "$OBS_NODE_RUN" obs-lab "$NSHA" ../prepare.sh state-kernel
check "node-run: a script name with a path is refused (exit 3), even when it points to a matching file" "$([[ $rc -eq 3 && $out == *"bad script name"* ]] && echo yes)"

# --------------------------------------------------------------- P2 runtime
setup_stage() { # the data files in the root stage, as P1 leaves them
	mkdir -p "$R/var/lib/obs-lab/stage"
	cp "$NODE_TARBALL" "$R/var/lib/obs-lab/stage/containerd-2.2.1-linux-arm64.tar.gz"
	cp "$NODE_RUNC" "$R/var/lib/obs-lab/stage/runc.arm64"
	cp "$WORK/containerd.service" "$R/var/lib/obs-lab/stage/containerd.service"
	cp "$WORK/debs/"*.deb "$R/var/lib/obs-lab/stage/"
}
RT=(2.2.1 1.3.0 "$USHA")
RTC=("${RT[@]}" containerd-2.2.1-linux-arm64.tar.gz runc.arm64 containerd.service)
fresh; setup_stage
node state-runtime "${RT[@]}"
check "state-runtime on a fresh VM: absent" "$([[ $out == "state: absent: containerd runc unit config service" ]] && echo yes)"
node runtime "${RTC[@]}"
check "runtime: containerd and runc at the pins, unit, service active" "$([[ $rc -eq 0 && $out == *"runtime: containerd v2.2.1, runc 1.3.0"* ]] && echo yes)"
check "  config.toml: lab header and SystemdCgroup = true, no false left" \
	"$([[ "$(head -n 1 "$R/etc/containerd/config.toml")" == "# obs-lab: containerd config (SPEC-001 T11a)" ]] && grep -q 'SystemdCgroup = true' "$R/etc/containerd/config.toml" && ! grep -q 'SystemdCgroup = false' "$R/etc/containerd/config.toml" && echo yes)"
node state-runtime "${RT[@]}"
check "state-runtime after it: healthy" "$([[ $out == "state: healthy: nothing to do" ]] && echo yes)"

fresh; setup_stage
node runtime "${RTC[@]}"; rm "$R/usr/local/sbin/runc"; : >"$FAKE_NODE_LOG"
node state-runtime "${RT[@]}"
check "state-runtime with runc missing: partial" "$([[ $out == "state: partial: missing: runc" ]] && echo yes)"
node runtime "${RTC[@]}"
check "runtime resumes: installs runc only" "$([[ $rc -eq 0 && "$(grep -c '^install ' "$FAKE_NODE_LOG")" == 1 && $(nlog) == *"runc.arm64"* ]] && echo yes)"

fresh; setup_stage
mkdir -p "$R/usr/local/bin"; printf '#!/bin/sh\necho "containerd x v2.1.0 y"\n' >"$R/usr/local/bin/containerd"; chmod +x "$R/usr/local/bin/containerd"
node state-runtime "${RT[@]}"
check "state-runtime with containerd at another version: foreign" "$([[ $out == "state: foreign: containerd 'v2.1.0', pinned v2.2.1" ]] && echo yes)"
node runtime "${RTC[@]}"
check "runtime refuses another version (exit 4) and changes nothing" "$([[ $rc -eq 4 && -z "$(nlog)" && ! -e $R/usr/local/sbin/runc ]] && echo yes)"

fresh; setup_stage
mkdir -p "$R/etc/containerd"; echo "version = 3" >"$R/etc/containerd/config.toml"
node state-runtime "${RT[@]}"
check "state-runtime: a config.toml this lab did not write is foreign" "$([[ $out == "state: foreign:"*"not written by this lab"* ]] && echo yes)"

# ---------------------------------------------------------------- P3 kernel
fresh
node state-kernel
check "state-kernel on a fresh VM: absent" "$([[ $out == "state: absent:"* ]] && echo yes)"
node kernel
check "kernel: modules loaded and the three sysctls set to 1" \
	"$([[ $rc -eq 0 && -d $R/sys/module/br_netfilter && -d $R/sys/module/overlay && "$(cat "$R/fake/sysctl/net.ipv4.ip_forward")" == 1 && "$(cat "$R/fake/sysctl/net.bridge.bridge-nf-call-iptables")" == 1 ]] && echo yes)"
node state-kernel
check "state-kernel after it: healthy" "$([[ $out == "state: healthy: nothing to do" ]] && echo yes)"
fresh
node FAKE_SWAP=1 state-kernel
check "state-kernel with swap active: foreign" "$([[ $out == "state: foreign: swap is active" ]] && echo yes)"
node FAKE_SWAP=1 kernel
check "kernel refuses with swap active (exit 4), writes nothing" "$([[ $rc -eq 4 && ! -e $R/etc/sysctl.d/99-obs-lab.conf && -z "$(nlog)" ]] && echo yes)"
fresh; mkdir -p "$R/etc/sysctl.d"; echo "net.ipv4.ip_forward = 0" >"$R/etc/sysctl.d/99-obs-lab.conf"
node kernel
check "kernel: a sysctl file with other content is refused (exit 4), not rewritten" "$([[ $rc -eq 4 && "$(cat "$R/etc/sysctl.d/99-obs-lab.conf")" == "net.ipv4.ip_forward = 0" ]] && echo yes)"

# ------------------------------------------- P6 packages from files (A4)
ST="$R/var/lib/obs-lab/stage"
ready() { fresh; setup_stage; ST="$R/var/lib/obs-lab/stage"; : >"$FAKE_NODE_LOG"; }
no_apt() { ! grep -q '^apt-get' "$FAKE_NODE_LOG"; }
# apt_installs: number of real (not simulated, not --print-uris) apt-get install calls
apt_installs() { grep -E '^apt-get .*install' "$FAKE_NODE_LOG" | grep -vcE ' -s | --print-uris ' || true; }
ready
node state-packages "${PKGS[@]}"
check "state-packages on a fresh VM: absent" "$([[ $out == "state: absent:"* ]] && echo yes)"
node install "${PKGF[@]}"
check "install: the five at their pins and held" "$([[ $rc -eq 0 && "$(sort "$R/fake/holds" | xargs)" == "cri-tools kubeadm kubectl kubelet kubernetes-cni" && $out == *"installed from the pinned files and held"* ]] && echo yes)"
FILES="$(for p in "${PKGS[@]}"; do printf '%s ' "$ST/${p%%=*}_${p#*=}_arm64.deb"; done)"
FILES=${FILES% }
check "  the real install: one command, the five files, --no-download, --no-install-recommends, lock timeout" \
	"$(grep -qx "apt-get -o DPkg::Lock::Timeout=300 install -y --no-download --no-install-recommends $FILES" "$FAKE_NODE_LOG" && [[ $(apt_installs) -eq 1 ]] && echo yes)"
check "  before it: a simulation of the same five files" "$(grep -qx "apt-get install -s --no-download --no-install-recommends $FILES" "$FAKE_NODE_LOG" && echo yes)"
check "  before it: a download check of the same five files" "$(grep -qx "apt-get install --print-uris -qq --no-install-recommends $FILES" "$FAKE_NODE_LOG" && echo yes)"
check "  order: control fields, simulation, download check, install, hold" \
	"$(awk '/^dpkg-deb/ && !d {d = NR} / -s / && !s {s = NR} /--print-uris/ && !u {u = NR} /install -y/ && !i {i = NR} /^apt-mark hold/ && !h {h = NR} END { exit !(d && d < s && s < u && u < i && i < h) }' "$FAKE_NODE_LOG" && echo yes)"
check "  every control field read: package, version, architecture of each file" "$([[ "$(grep -c '^dpkg-deb --field' "$FAKE_NODE_LOG")" == 15 ]] && echo yes)"
check "  no repository, key or preferences written; apt-cache and apt-get update never called" \
	"$([[ ! -e $R/etc/apt ]] && ! grep -qE '^apt-cache|^apt-get update' "$FAKE_NODE_LOG" && echo yes)"
check "  signature verification never disabled (no --allow-unauthenticated, trusted=yes, AllowUnauthenticated)" \
	"$(! grep -qiE 'allow-unauthenticated|trusted=yes|AllowUnauthenticated|allow-insecure' "$FAKE_NODE_LOG" && echo yes)"
node state-packages "${PKGS[@]}"
check "state-packages after it: healthy" "$([[ $out == "state: healthy: nothing to do" ]] && echo yes)"

# The root-owned copies (one case per file).
for p in "${PKGS[@]}"; do
	n=${p%%=*}
	ready; echo x >>"$ST/${n}_${p#*=}_arm64.deb"
	node install "${PKGF[@]}"
	check "install: root copy of $n with another SHA-256: refused (exit 4) before apt runs" \
		"$([[ $rc -eq 4 && $out == *"$n: the root-owned copy"*"does not match its pinned SHA-256"* ]] && no_apt && echo yes)"
done
ready; rm "$ST/kubelet_1.37.2-1.1_arm64.deb"
node install "${PKGF[@]}"
check "install: a root copy missing: refused before apt runs" "$([[ $rc -eq 4 && $out == *"kubelet:"*"missing or not a regular file"* ]] && no_apt && echo yes)"
ready; mv "$ST/kubectl_1.37.2-1.1_arm64.deb" "$ST/elsewhere"; ln -s "$ST/elsewhere" "$ST/kubectl_1.37.2-1.1_arm64.deb"
node install "${PKGF[@]}"
check "install: a link in place of a root copy (to the right content): refused before apt runs" "$([[ $rc -eq 4 && $out == *"kubectl:"*"not a regular file"* ]] && no_apt && echo yes)"

# Control fields: a file whose hash is pinned but whose fields differ.
field_case() { # NAME FIELD VALUE: re-pins that file after changing one field
	local n=$1 f i q=()
	ready
	for i in "${!PKGS[@]}"; do
		f="$ST/${PKGS[i]%%=*}_${PKGS[i]#*=}_arm64.deb"
		if [[ ${PKGS[i]%%=*} == "$n" ]]; then
			perl -pi -e "s/^$2: .*/$2: $3/" "$f"
			q+=("${PKGS[i]}=$(sha "$f")")
		else q+=("${PKGF[i]}"); fi
	done
	node install "${q[@]}"
}
field_case kubeadm Package kubeadm-other
check "install: control field Package differs from the pin: refused before the simulation" \
	"$([[ $rc -eq 4 && $out == *"kubeadm: control field Package is 'kubeadm-other', pinned 'kubeadm'"* ]] && no_apt && echo yes)"
field_case cri-tools Version 1.37.1-1.1
check "install: control field Version differs from the pin: refused before the simulation" \
	"$([[ $rc -eq 4 && $out == *"cri-tools: control field Version is '1.37.1-1.1', pinned '1.37.0-1.1'"* ]] && no_apt && echo yes)"
field_case kubernetes-cni Architecture amd64
check "install: control field Architecture differs: refused before the simulation" \
	"$([[ $rc -eq 4 && $out == *"kubernetes-cni: control field Architecture is 'amd64', pinned 'arm64'"* ]] && no_apt && echo yes)"

# The simulated install. Each refusal: no real install.
sim_case() { # DESCRIPTION EXPECTED-TEXT FAKE_X=value...
	local d=$1 text=$2
	shift 2
	ready; node "$@" install "${PKGF[@]}"
	check "install: simulation $d: refused (exit 4), apt-get install not run" \
		"$([[ $rc -eq 4 && $out == *"$text"* && $(apt_installs) -eq 0 && -z "$(ls "$R/fake/dpkg")" ]] && echo yes)"
}
sim_case "omits kubelet" "is not exactly the packages not installed yet" FAKE_SIM_OMIT=kubelet
sim_case "shows another kubectl version" "simulated install of kubectl is 1.37.3-1.1, pinned 1.37.2-1.1" FAKE_SIM_VERSION=kubectl=1.37.3-1.1
sim_case "adds another package" "simulated install adds conntrack" FAKE_SIM_EXTRA=conntrack
sim_case "upgrades another package" "simulated install upgrades util-linux" FAKE_SIM_UPGRADE=util-linux
sim_case "removes a package" "simulated install removes mount" FAKE_SIM_REMOVE=mount
sim_case "fails" "simulated install failed" FAKE_SIM_FAIL=1
sim_case "is clean, but the install would download a package" "the install would download: 'http://ports.ubuntu.com" FAKE_URIS=libc6

# The real install with downloads disabled.
ready; node FAKE_NEEDS_DOWNLOAD=libc6 install "${PKGF[@]}"
check "install: simulation clean but the install needs a download: fails, nothing fetched, not reported done" \
	"$([[ $rc -ne 0 && $rc -ne 4 && $out == *"the packages step is not done"* && ! -e $R/fake/fetched && $out != *"installed from the pinned files"* && ! -s $R/fake/holds ]] && echo yes)"
check "  that failed attempt ran the real install once, with --no-download" "$([[ $(apt_installs) -eq 1 ]] && grep -E 'install -y' "$FAKE_NODE_LOG" | grep -q -- '--no-download' && echo yes)"
# Third layer: an apt that fetched anyway is caught in the install log.
ready; node FAKE_NEEDS_DOWNLOAD=libc6 FAKE_APT_IGNORES_NO_DOWNLOAD=1 install "${PKGF[@]}"
check "install: a package fetched despite --no-download: FAIL (exit 5), not reported done, nothing held" \
	"$([[ $rc -eq 5 && $out == *"apt-get fetched a package: Get:1 http://ports.ubuntu.com"* && ! -s $R/fake/holds ]] && echo yes)"

# Retry after an interruption (AC-001-15): the simulation then lists only the
# packages not installed yet.
ready
node FAKE_APT_PARTIAL=2 install "${PKGF[@]}"
check "install interrupted after two packages: fails" "$([[ $rc -ne 0 && $rc -ne 4 ]] && echo yes)"
node state-packages "${PKGS[@]}"
check "  state after it: partial (two installed, not yet held; three missing)" "$([[ $out == "state: partial: missing: hold:kubeadm hold:kubelet kubectl cri-tools kubernetes-cni" ]] && echo yes)"
: >"$FAKE_NODE_LOG"
node install "${PKGF[@]}"
check "install rerun: completes, all five held" "$([[ $rc -eq 0 && "$(wc -l <"$R/fake/holds" | tr -d ' ')" == 5 ]] && echo yes)"
check "  the rerun accepted a simulation of exactly the three missing ones" "$([[ $out == *"Unpacking kubectl"* && $out != *"Unpacking kubeadm"* ]] && echo yes)"
ready; echo "installed 1.37.2-1.1" >"$R/fake/dpkg/kubeadm"
node FAKE_SIM_LIST_INSTALLED=1 install "${PKGF[@]}"
check "retry: the simulation also lists kubeadm, which is installed: refused, apt-get install not run" \
	"$([[ $rc -eq 4 && $out == *"is not exactly the packages not installed yet"* && $(apt_installs) -eq 0 ]] && echo yes)"
ready; for p in "${PKGS[@]}"; do echo "installed ${p#*=}" >"$R/fake/dpkg/${p%%=*}"; done
node install "${PKGF[@]}"
check "retry with the five installed but not held: holds only, no apt-get call" "$([[ $rc -eq 0 && "$(wc -l <"$R/fake/holds" | tr -d ' ')" == 5 ]] && no_apt && echo yes)"

# Versions and holds after the install.
ready
node FAKE_INSTALL_DRIFT=kubelet=1.37.3-1.1 install "${PKGF[@]}"
check "install: kubelet recorded at another version after the install: FAIL (exit 5)" "$([[ $rc -eq 5 && $out == *"packages after the install: foreign"*"kubelet installed at 1.37.3-1.1"* ]] && echo yes)"
ready
node FAKE_HOLD_IGNORE=kubelet install "${PKGF[@]}"
check "install: a hold that did not take: FAIL (exit 5) in the check after the install" "$([[ $rc -eq 5 && $out == *"packages after the install: partial"*"hold:kubelet"* ]] && echo yes)"
ready; echo "installed 1.36.0-1.1" >"$R/fake/dpkg/kubelet"
node state-packages "${PKGS[@]}"
check "state-packages: kubelet installed at another version is foreign" "$([[ $out == "state: foreign: kubelet installed at 1.36.0-1.1, pinned 1.37.2-1.1" ]] && echo yes)"
node install "${PKGF[@]}"
check "install refuses another installed version (exit 4) without calling apt-get" "$([[ $rc -eq 4 && $(nlog) != *"apt-get"* ]] && echo yes)"
ready; echo "installed 1.7.1-1.1" >"$R/fake/dpkg/kubernetes-cni"
node state-packages "${PKGS[@]}"
check "state-packages: one installed at its pin and not held is partial" "$([[ $out == *"partial"*"hold:kubernetes-cni"* ]] && echo yes)"
ready
node FAKE_DPKG_AUDIT=1 state-packages "${PKGS[@]}"
check "state-packages: unfinished dpkg work is foreign" "$([[ $out == *"foreign: dpkg --audit"* ]] && echo yes)"
node install 'kubeadm=1.37.2-1.1'
check "install: an argument without a SHA-256 is refused" "$([[ $rc -ne 0 && $out == *"not PKG=VERSION=SHA256"* ]] && echo yes)"

# ------------------------------------------------------------- P7 and P8
full() { ready; node runtime "${RTC[@]}"; node kernel; node install "${PKGF[@]}"; : >"$FAKE_NODE_LOG"; }
full
node cni
check "cni: required plugins present, no flannel from the package, containerd uses /opt/cni/bin" "$([[ $rc -eq 0 && $out == "cni: [bridge host-local loopback portmap]"* ]] && echo yes)"
check "  cni is read-only" "$([[ -z "$(nlog)" ]] && echo yes)"
node FAKE_CNI_MISSING=portmap cni
check "cni: a missing required plugin is refused" "$([[ $rc -eq 4 && $out == *"no /opt/cni/bin/portmap"* ]] && echo yes)"
node FAKE_CNI_FLANNEL=1 cni
check "cni: a flannel binary from the package is refused" "$([[ $rc -eq 4 && $out == *"ships /opt/cni/bin/flannel"* ]] && echo yes)"
ready; node FAKE_CNI_BINDIR=/usr/lib/cni runtime "${RTC[@]}"; node install "${PKGF[@]}"
node cni
check "cni: containerd with another CNI directory is refused" "$([[ $rc -eq 4 && $out == *"not exactly /opt/cni/bin"* ]] && echo yes)"
full
node report "${PKGS[@]}"
check "report: kernel, versions, holds, cgroup v2, package list (read-only)" \
	"$([[ $rc -eq 0 && $out == *"containerd: v2.2.1"* && $out == *"runc: 1.3.0"* && $out == *"package kubeadm: installed 1.37.2-1.1"* && $out == *"cgroup: v2"* && $out == *"installed packages:"* && -z "$(nlog)" ]] && echo yes)"

node bogus
check "unknown subcommand: refused" "$([[ $rc -ne 0 && $out == *"unknown subcommand"* ]] && echo yes)"
node install 'kubeadm=1.37.2-1.1;touch /tmp/x'
check "a package argument that is not PKG=VERSION=SHA256 is refused" "$([[ $rc -ne 0 && $out == *"not PKG=VERSION=SHA256"* ]] && echo yes)"
node state-packages 'kubeadm=1.37.2-1.1;touch /tmp/x'
check "state-packages: an argument that is not PKG=VERSION is refused" "$([[ $rc -ne 0 && $out == *"not PKG=VERSION"* ]] && echo yes)"

echo "node-prepare tests: $pass passed, $failc failed"
((failc == 0))
