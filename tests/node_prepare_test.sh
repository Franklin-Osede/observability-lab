#!/usr/bin/env bash
# Tests for the node side of phase prepare (SPEC-001 T11a): the fixed commands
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
REPO=https://pkgs.k8s.io/core:/stable:/v1.37/deb/
printf 'fixture unit\n' >"$WORK/containerd.service"
printf 'fixture key\n' >"$WORK/Release.key"
USHA="$(sha "$WORK/containerd.service")" KSHA="$(sha "$WORK/Release.key")"
NSHA="$(sha "$NODE")"

if [[ "$(PATH="$NB:/usr/bin:/bin" command -v apt-get)" == "$NB/apt-get" && "$(PATH="$NB:/usr/bin:/bin" command -v systemctl)" == "$NB/systemctl" ]]; then
	ok "closed node PATH: the fakes shadow apt-get and systemctl"
else no "closed node PATH"; exit 1; fi

# ------------------------------------------------------------ fixed commands
fresh
stage "$NODE" prepare.sh; stage "$WORK/Release.key" Release.key
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab bin prepare.sh "$NSHA" stage Release.key "$KSHA"
check "node-check on an empty root: both missing" "$([[ $rc -eq 0 && $out == $'missing bin/prepare.sh\nmissing stage/Release.key' ]] && echo yes)"
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage Release.key "$KSHA"
check "node-install: copies into /var/lib/obs-lab, mode 0700, root copies verified" \
	"$([[ $rc -eq 0 && "$(sha "$R/var/lib/obs-lab/bin/prepare.sh")" == "$NSHA" && -n "$(find "$R/var/lib/obs-lab/stage/Release.key" -perm 700)" && -n "$(find "$R/var/lib/obs-lab" -maxdepth 0 -perm 700)" ]] && echo yes)"
check "  the user transfer stage is removed after the install" "$([[ ! -e $R/home/ubuntu/obs-lab-stage ]] && echo yes)"
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab bin prepare.sh "$NSHA" stage Release.key "$KSHA"
check "node-check after the install: both ok" "$([[ $out == $'ok bin/prepare.sh\nok stage/Release.key' ]] && echo yes)"
: >"$FAKE_NODE_LOG"
stage "$WORK/Release.key" Release.key
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab stage Release.key "$KSHA"
check "node-install: a root copy with the right hash is kept, not copied again" "$([[ $rc -eq 0 && -z "$(nlog)" ]] && echo yes)"

fresh
mkdir -p "$R/var/lib/obs-lab/bin" "$R/var/lib/obs-lab/stage"; echo other >"$R/var/lib/obs-lab/stage/Release.key"
stage "$NODE" prepare.sh; stage "$WORK/Release.key" Release.key
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage Release.key "$KSHA"
check "node-install: a root copy with another hash stops (exit 4), not overwritten" \
	"$([[ $rc -eq 4 && "$(cat "$R/var/lib/obs-lab/stage/Release.key")" == other ]] && echo yes)"
check "  the copy made earlier in this attempt is removed; existing directories kept" \
	"$([[ ! -e $R/var/lib/obs-lab/bin/prepare.sh && -d $R/var/lib/obs-lab/bin ]] && echo yes)"
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab stage Release.key "$KSHA"
check "node-check: another hash is a mismatch" "$([[ $out == "mismatch stage/Release.key" ]] && echo yes)"

fresh
stage "$NODE" prepare.sh; stage "$WORK/Release.key" Release.key
nrun FAKE_INSTALL_CORRUPT=Release.key -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage Release.key "$KSHA"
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
stage "$NODE" prepare.sh; stage "$WORK/Release.key" Release.key
mkdir -p "$R/var/lib/obs-lab"; chmod 0777 "$R/var/lib/obs-lab"
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab bin prepare.sh "$NSHA" stage Release.key "$KSHA"
check "node-check: /var/lib/obs-lab writable by others: unsafe, before any copy" "$([[ $rc -eq 0 && $out == $'unsafe bin/prepare.sh\nunsafe stage/Release.key' ]] && echo yes)"
: >"$FAKE_NODE_LOG"
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage Release.key "$KSHA"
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
stage "$NODE" prepare.sh; stage "$WORK/Release.key" Release.key
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab bin prepare.sh "$NSHA" stage Release.key "$KSHA"
chmod 0666 "$R/var/lib/obs-lab/stage/Release.key"
nrun -- bash -c "$OBS_NODE_CHECK" obs-lab stage Release.key "$KSHA"
check "node-check: a root copy with the right hash but writable by others: unsafe, not ok" "$([[ $out == "unsafe stage/Release.key" ]] && echo yes)"
stage "$WORK/Release.key" Release.key; : >"$FAKE_NODE_LOG"
nrun -- bash -c "$OBS_NODE_INSTALL" obs-lab stage Release.key "$KSHA"
check "node-install: reuse of a right-hash copy writable by others: refused (exit 4), not reused" "$([[ $rc -eq 4 && $out == *"not reused"* && -z "$(nlog)" ]] && echo yes)"
chmod 0700 "$R/var/lib/obs-lab/stage/Release.key"; chmod 0757 "$R/var/lib/obs-lab/bin"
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
setup_stage() { # the four data files in the root stage, as P1 leaves them
	mkdir -p "$R/var/lib/obs-lab/stage"
	cp "$NODE_TARBALL" "$R/var/lib/obs-lab/stage/containerd-2.2.1-linux-arm64.tar.gz"
	cp "$NODE_RUNC" "$R/var/lib/obs-lab/stage/runc.arm64"
	cp "$WORK/containerd.service" "$R/var/lib/obs-lab/stage/containerd.service"
	cp "$WORK/Release.key" "$R/var/lib/obs-lab/stage/Release.key"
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

# -------------------------------------------------------------- P4 apt repo
fresh; setup_stage
node state-apt-repo "$REPO" "$KSHA" "${PKGS[@]}"
check "state-apt-repo on a fresh VM: absent" "$([[ $out == "state: absent: key sources preferences index" ]] && echo yes)"
node FAKE_APT_UPDATE_FAIL=1 apt-repo "$REPO" "$KSHA" Release.key "${PKGS[@]}"
check "apt-repo with a failing update: fails; files written, index missing" "$([[ $rc -ne 0 && -f $R/etc/apt/sources.list.d/obs-lab-kubernetes.list ]] && echo yes)"
node state-apt-repo "$REPO" "$KSHA" "${PKGS[@]}"
check "  state after it: partial, only the index missing" "$([[ $out == "state: partial: missing: index" ]] && echo yes)"
: >"$FAKE_NODE_LOG"
node apt-repo "$REPO" "$KSHA" Release.key "${PKGS[@]}"
check "apt-repo rerun: updates again, healthy" "$([[ $rc -eq 0 && $(nlog) == *"apt-get update --error-on=any"* ]] && echo yes)"
check "  the source names the pinned key with signed-by, flat repository" \
	"$([[ "$(cat "$R/etc/apt/sources.list.d/obs-lab-kubernetes.list")" == "deb [signed-by=/etc/apt/keyrings/obs-lab-kubernetes.asc] $REPO /" && "$(sha "$R/etc/apt/keyrings/obs-lab-kubernetes.asc")" == "$KSHA" ]] && echo yes)"
check "  preferences: one stanza per pinned package, version pin, priority 1001" \
	"$([[ "$(grep -c '^Pin-Priority: 1001$' "$R/etc/apt/preferences.d/obs-lab-kubernetes")" == 5 ]] && grep -qx 'Pin: version 1.37.0-1.1' "$R/etc/apt/preferences.d/obs-lab-kubernetes" && echo yes)"
fresh; setup_stage; mkdir -p "$R/etc/apt/keyrings"; echo other-key >"$R/etc/apt/keyrings/obs-lab-kubernetes.asc"
node apt-repo "$REPO" "$KSHA" Release.key "${PKGS[@]}"
check "apt-repo: a keyring that is not the pinned key is refused (exit 4), no update" "$([[ $rc -eq 4 && $(nlog) != *"apt-get update"* ]] && echo yes)"

# ------------------------------------------------------- P5 candidates, P6
ready() { fresh; setup_stage; node apt-repo "$REPO" "$KSHA" Release.key "${PKGS[@]}"; : >"$FAKE_NODE_LOG"; }
ready
node candidates "$REPO" "${PKGS[@]}"
check "candidates: the preferences make the pins the candidates (a newer kubeadm is in the index)" "$([[ $rc -eq 0 && $out == "candidates: OK"* ]] && echo yes)"
check "  an unpinned Ubuntu dependency in the plan is accepted" "$([[ $rc -eq 0 ]] && echo yes)"
check "  candidates is read-only: only a simulation (-s) is run" "$([[ "$(grep -c '^apt-get' "$FAKE_NODE_LOG")" == 1 && $(nlog) == *"apt-get install -s --no-install-recommends"* ]] && echo yes)"
node FAKE_CANDIDATE=kubeadm=1.37.3-1.1 candidates "$REPO" "${PKGS[@]}"
check "candidates: a candidate different from the pin is refused (exit 4)" "$([[ $rc -eq 4 && $out == *"candidate of kubeadm is '1.37.3-1.1', pinned 1.37.2-1.1"* ]] && echo yes)"
node FAKE_CANDIDATE=cri-tools=1.36.0-1.1 candidates "$REPO" "${PKGS[@]}"
check "candidates: a cri-tools candidate different from the pin is refused" "$([[ $rc -eq 4 && $out == *"candidate of cri-tools"* ]] && echo yes)"
node FAKE_CANDIDATE=kubernetes-cni=1.8.0-1.1 candidates "$REPO" "${PKGS[@]}"
check "candidates: a kubernetes-cni candidate different from the pin is refused" "$([[ $rc -eq 4 && $out == *"candidate of kubernetes-cni"* ]] && echo yes)"
node FAKE_POLICY_PAD_MIB=8 candidates "$REPO" "${PKGS[@]}"
check "candidates: 8 MiB of policy output after the Candidate line is read to the end (no SIGPIPE), OK" "$([[ $rc -eq 0 && $out == "candidates: OK"* ]] && echo yes)"
node FAKE_POLICY_PAD_MIB=8 FAKE_CANDIDATE=kubernetes-cni=1.8.0-1.1 candidates "$REPO" "${PKGS[@]}"
check "candidates: with 8 MiB of policy output a kubernetes-cni candidate off the pin is refused (exit 4)" "$([[ $rc -eq 4 && $out == *"candidate of kubernetes-cni is '1.8.0-1.1'"* ]] && echo yes)"
node FAKE_NOT_LISTED=kubelet candidates "$REPO" "${PKGS[@]}"
check "candidates: a pinned version not listed from the pinned repository is refused" "$([[ $rc -eq 4 && $out == *"kubelet 1.37.2-1.1 is not listed from"* ]] && echo yes)"
node FAKE_SIM_VERSION=kubectl=1.37.3-1.1 candidates "$REPO" "${PKGS[@]}"
check "candidates: a simulated install at another version is refused" "$([[ $rc -eq 4 && $out == *"simulated install of kubectl is 1.37.3-1.1"* ]] && echo yes)"
node FAKE_SIM_K8S_EXTRA=kube-extra candidates "$REPO" "${PKGS[@]}"
check "candidates: an unpinned package from pkgs.k8s.io in the plan is refused" "$([[ $rc -eq 4 && $out == *"brings kube-extra from pkgs.k8s.io"* ]] && echo yes)"
fresh; setup_stage
node candidates "$REPO" "${PKGS[@]}"
check "candidates before the repository is set up: refused (no candidate)" "$([[ $rc -eq 4 ]] && echo yes)"

ready
node state-packages "${PKGS[@]}"
check "state-packages on a fresh VM: absent" "$([[ $out == "state: absent:"* ]] && echo yes)"
node install "$REPO" "${PKGS[@]}"
check "install: the five at their pins and held" "$([[ $rc -eq 0 && "$(sort "$R/fake/holds" | xargs)" == "cri-tools kubeadm kubectl kubelet kubernetes-cni" ]] && echo yes)"
check "  apt-get install: five exact versions, --no-install-recommends, apt lock timeout" \
	"$(grep -qx "apt-get -o DPkg::Lock::Timeout=300 install -y --no-install-recommends ${PKGS[*]}" "$FAKE_NODE_LOG" && echo yes)"
node state-packages "${PKGS[@]}"
check "state-packages after it: healthy" "$([[ $out == "state: healthy: nothing to do" ]] && echo yes)"

ready
node FAKE_APT_PARTIAL=2 install "$REPO" "${PKGS[@]}"
check "install interrupted after two packages: fails" "$([[ $rc -ne 0 ]] && echo yes)"
node state-packages "${PKGS[@]}"
check "  state after it: partial (two installed, not yet held; three missing)" "$([[ $out == "state: partial: missing: hold:kubeadm hold:kubelet kubectl cri-tools kubernetes-cni" ]] && echo yes)"
node install "$REPO" "${PKGS[@]}"
check "install rerun: completes, all five held" "$([[ $rc -eq 0 && "$(wc -l <"$R/fake/holds" | tr -d ' ')" == 5 ]] && echo yes)"

ready
node FAKE_INSTALL_DRIFT=kubelet=1.37.3-1.1 install "$REPO" "${PKGS[@]}"
check "install: the index moved and apt fetched another kubelet version: FAIL (exit 5)" "$([[ $rc -eq 5 && $out == *"fetched kubelet from pkgs.k8s.io at another version"* ]] && echo yes)"
ready
node FAKE_GET_EXTRA=kube-extra install "$REPO" "${PKGS[@]}"
check "install: an unpinned package fetched from pkgs.k8s.io: FAIL (exit 5)" "$([[ $rc -eq 5 && $out == *"not pinned"* ]] && echo yes)"

ready
node FAKE_HOLD_IGNORE=kubelet install "$REPO" "${PKGS[@]}"
check "install: a hold that did not take: FAIL (exit 5) in the check after the install" "$([[ $rc -eq 5 && $out == *"packages after the install: partial"*"hold:kubelet"* ]] && echo yes)"
ready; echo "installed 1.36.0-1.1" >"$R/fake/dpkg/kubelet"
node state-packages "${PKGS[@]}"
check "state-packages: kubelet installed at another version is foreign" "$([[ $out == "state: foreign: kubelet installed at 1.36.0-1.1, pinned 1.37.2-1.1" ]] && echo yes)"
node install "$REPO" "${PKGS[@]}"
check "install refuses another installed version (exit 4) without calling apt-get" "$([[ $rc -eq 4 && $(nlog) != *"apt-get"* ]] && echo yes)"
ready; echo "installed 1.7.1-1.1" >"$R/fake/dpkg/kubernetes-cni"
node state-packages "${PKGS[@]}"
check "state-packages: one installed at its pin and not held is partial" "$([[ $out == *"partial"*"hold:kubernetes-cni"* ]] && echo yes)"
ready
node FAKE_DPKG_AUDIT=1 state-packages "${PKGS[@]}"
check "state-packages: unfinished dpkg work is foreign" "$([[ $out == *"foreign: dpkg --audit"* ]] && echo yes)"

# ------------------------------------------------------------- P7 and P8
full() { ready; node runtime "${RTC[@]}"; node kernel; node install "$REPO" "${PKGS[@]}"; : >"$FAKE_NODE_LOG"; }
full
node cni
check "cni: required plugins present, no flannel from the package, containerd uses /opt/cni/bin" "$([[ $rc -eq 0 && $out == "cni: [bridge host-local loopback portmap]"* ]] && echo yes)"
check "  cni is read-only" "$([[ -z "$(nlog)" ]] && echo yes)"
node FAKE_CNI_MISSING=portmap cni
check "cni: a missing required plugin is refused" "$([[ $rc -eq 4 && $out == *"no /opt/cni/bin/portmap"* ]] && echo yes)"
node FAKE_CNI_FLANNEL=1 cni
check "cni: a flannel binary from the package is refused" "$([[ $rc -eq 4 && $out == *"ships /opt/cni/bin/flannel"* ]] && echo yes)"
ready; node FAKE_CNI_BINDIR=/usr/lib/cni runtime "${RTC[@]}"; node install "$REPO" "${PKGS[@]}"
node cni
check "cni: containerd with another CNI directory is refused" "$([[ $rc -eq 4 && $out == *"not exactly /opt/cni/bin"* ]] && echo yes)"
full
node report "${PKGS[@]}"
check "report: kernel, versions, holds, cgroup v2, package list (read-only)" \
	"$([[ $rc -eq 0 && $out == *"containerd: v2.2.1"* && $out == *"runc: 1.3.0"* && $out == *"package kubeadm: installed 1.37.2-1.1"* && $out == *"cgroup: v2"* && $out == *"installed packages:"* && -z "$(nlog)" ]] && echo yes)"

node bogus
check "unknown subcommand: refused" "$([[ $rc -ne 0 && $out == *"unknown subcommand"* ]] && echo yes)"
node install "$REPO" 'kubeadm=1.37.2-1.1;touch /tmp/x'
check "a package argument that is not PKG=VERSION is refused" "$([[ $rc -ne 0 && $out == *"not PKG=VERSION"* ]] && echo yes)"

echo "node-prepare tests: $pass passed, $failc failed"
((failc == 0))
