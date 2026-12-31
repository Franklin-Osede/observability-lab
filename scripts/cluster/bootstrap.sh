#!/usr/bin/env bash
# obs-lab bootstrap (SPEC-001 FR-009 to FR-012). T11a, T11d: phase prepare.
#
# Usage: bootstrap.sh prepare [VM...]   VMs default to obs-cp obs-w1 obs-w2;
#                                       always prepared in that order
#
# Each VM goes through steps P1, P2, P3, P6, P7, P8. Before every mutating step the prepare
# barrier runs again (lab_guard_bootstrap prepare VM); a refused barrier means
# no write for that step. Each step reads the VM's state first (read-only) and
# changes only what is absent or partial; state this lab did not produce stops
# the run without repair. The first failure stops the run: VMs after it are not
# touched, VMs before it stay as they are.
#   P1 files    transfer + OBS_NODE_INSTALL (node script, containerd, unit,
#               runc, the five Kubernetes .deb files into /var/lib/obs-lab,
#               root, SHA-256 checked)
#   P2 runtime  containerd, runc, unit, config        (node: runtime)
#   P3 kernel   modules and sysctls                   (node: kernel)
#   P6 packages the five from their files: SHA-256 of the root copies, control
#               fields, a new empty apt archive directory, simulated install
#               and download check, then the install with downloads disabled,
#               holds, versions (node: install)
# P4 (apt repository) and P5 (candidates) were removed by amendment A4 (T11d):
# the VMs get no Kubernetes repository and no signing key. The numbers of the
# other steps are kept, so earlier evidence still reads the same.
#   P7 cni      read-only coverage check              (node: cni)
#   P8 report   read-only record, printed with the prefix "VM: P8: "
#               so the run's output carries it  (node: report)
# Nothing here contacts a Kubernetes API.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"

die() { echo "bootstrap: $*" >&2; exit 1; }
say() { echo "bootstrap: $*"; }
trap 'obs_lock_release || true' EXIT

pkgs() {
	PKGS=("kubeadm=$OBS_PKG_KUBEADM" "kubelet=$OBS_PKG_KUBELET" "kubectl=$OBS_PKG_KUBECTL"
		"cri-tools=$OBS_PKG_CRI_TOOLS" "kubernetes-cni=$OBS_PKG_KUBERNETES_CNI")
	# The same five with the SHA-256 of their files, for the state and the
	# install (A4): ownership is decided on the exact file (review SF1).
	PKGF=("${PKGS[0]}=$OBS_PKG_KUBEADM_SHA256" "${PKGS[1]}=$OBS_PKG_KUBELET_SHA256" "${PKGS[2]}=$OBS_PKG_KUBECTL_SHA256"
		"${PKGS[3]}=$OBS_PKG_CRI_TOOLS_SHA256" "${PKGS[4]}=$OBS_PKG_KUBERNETES_CNI_SHA256")
}

# stop_foreign VM WHAT: state this lab did not produce; never repaired. A
# cleanup is named only when the VM passes the delete barrier now.
stop_foreign() {
	local vm=$1
	shift
	echo "bootstrap: $vm: REFUSED: $*: not repaired" >&2
	if lab_guard_bootstrap delete "$vm" 2>/dev/null; then
		echo "bootstrap: possible cleanup, each step with its own approval: scripts/cluster/vms.sh delete-own $vm, then scripts/cluster/vms.sh create $vm" >&2
	else
		echo "bootstrap: no cleanup suggested: $vm does not pass the delete barrier" >&2
	fi
	exit 4
}

barrier() { lab_guard_bootstrap prepare "$1" || die "$1: barrier refused: $2 not run, nothing changed by it"; }

# node_state VM SUB ARGS: runs a read-only state-* subcommand; sets ST_CLASS, ST_DETAIL.
node_state() {
	local vm=$1 out rc=0
	shift
	out="$(obs_exec "$vm" prepare.sh "$@")" || rc=$?
	((rc == 0)) || die "$vm: $1 failed (exit $rc)"
	[[ "$out" =~ ^state:\ (healthy|absent|partial|foreign):\ (.*)$ ]] || die "$vm: $1: unexpected answer"
	ST_CLASS=${BASH_REMATCH[1]} ST_DETAIL=${BASH_REMATCH[2]}
}

# node_change VM STEP SUB ARGS: a mutating subcommand; exit 4 means refused.
node_change() {
	local vm=$1 step=$2 rc=0
	shift 2
	obs_exec "$vm" prepare.sh "$@" || rc=$?
	((rc == 0)) && return 0
	((rc == 4)) && stop_foreign "$vm" "$step"
	die "$vm: $step failed (exit $rc): stopping; a rerun reads the state again"
}

# ---------------------------------------------------------------- P1 files
NF_DIR=() NF_NAME=() NF_SHA=() NF_SRC=()
node_files() {
	local p f sv
	NF_DIR=(bin) NF_NAME=(prepare.sh) NF_SRC=("$OBS_NODE_CODE_DIR/prepare.sh")
	NF_SHA=("$(lab_sha256_file "$OBS_NODE_CODE_DIR/prepare.sh")")
	for p in OBS_CONTAINERD OBS_CONTAINERD_UNIT OBS_RUNC OBS_PKG_KUBEADM OBS_PKG_KUBELET OBS_PKG_KUBECTL OBS_PKG_CRI_TOOLS OBS_PKG_KUBERNETES_CNI; do
		f="$(lab_cache_path "$p")" || die "$p: no cache path"
		sv="${p}_SHA256"
		[[ "$(basename "$f")" =~ ^[A-Za-z0-9._-]+$ ]] || die "$p: unexpected file name"
		NF_DIR+=(stage) NF_NAME+=("$(basename "$f")") NF_SHA+=("${!sv}") NF_SRC+=("$f")
	done
}

step_files() {
	local vm=$1 i out args=() missing=() line
	barrier "$vm" "P1 files"
	for i in "${!NF_NAME[@]}"; do args+=("${NF_DIR[i]}" "${NF_NAME[i]}" "${NF_SHA[i]}"); done
	out="$(obs_node_check "$vm" "${args[@]}")" || die "$vm: P1: cannot read the installed files"
	for i in "${!NF_NAME[@]}"; do
		line="$(grep -E "^(ok|missing|mismatch|unsafe) ${NF_DIR[i]}/${NF_NAME[i]}$" <<<"$out" || true)"
		case "${line%% *}" in
			ok) ;;
			missing) missing+=("$i") ;;
			mismatch) stop_foreign "$vm" "P1 files: /var/lib/obs-lab/${NF_DIR[i]}/${NF_NAME[i]} has unexpected content" ;;
			unsafe) stop_foreign "$vm" "P1 files: /var/lib/obs-lab/${NF_DIR[i]}/${NF_NAME[i]} or a directory above it is not owned by root or is writable by others" ;;
			*) die "$vm: P1: no answer for ${NF_DIR[i]}/${NF_NAME[i]}" ;;
		esac
	done
	if ((${#missing[@]} == 0)); then
		say "$vm: P1 files: healthy, no change"
		return 0
	fi
	args=()
	for i in "${missing[@]}"; do
		multipass transfer --parents "${NF_SRC[i]}" "$vm:$OBS_NODE_STAGE/${NF_NAME[i]}" ||
			die "$vm: P1: transfer of ${NF_NAME[i]} failed: nothing installed"
		args+=("${NF_DIR[i]}" "${NF_NAME[i]}" "${NF_SHA[i]}")
	done
	local rc=0
	obs_node_install "$vm" "${args[@]}" || rc=$?
	((rc == 4)) && stop_foreign "$vm" "P1 files"
	((rc == 0)) || die "$vm: P1: install of the files failed (exit $rc); what this attempt created was removed"
	out="$(obs_node_check "$vm" "${args[@]}")" || die "$vm: P1: cannot read the installed files"
	[[ "$(grep -c '^ok ' <<<"$out")" == "${#missing[@]}" ]] || die "$vm: P1: files not verified after the install"
	say "$vm: P1 files: installed and verified: ${#missing[@]} file(s)"
}

# ------------------------------------------------------------ P2, P3 steps
# generic_step VM STEP STATE-ARGS -- CHANGE-ARGS
generic_step() {
	local vm=$1 step=$2 sargs=() cargs=()
	shift 2
	while (($#)) && [[ $1 != -- ]]; do sargs+=("$1"); shift; done
	shift
	cargs=("$@")
	barrier "$vm" "$step"
	node_state "$vm" "${sargs[@]}"
	case $ST_CLASS in
		healthy) say "$vm: $step: healthy, no change"; return 0 ;;
		foreign) stop_foreign "$vm" "$step: $ST_DETAIL" ;;
	esac
	say "$vm: $step: $ST_CLASS ($ST_DETAIL): applying"
	node_change "$vm" "$step" "${cargs[@]}"
}

# ------------------------------------------------------------- P6 packages
step_packages() {
	local vm=$1 rc=0
	barrier "$vm" "P6 packages"
	node_state "$vm" state-packages "${PKGF[@]}"
	case $ST_CLASS in
		healthy) say "$vm: P6 packages: healthy, no change"; return 0 ;;
		foreign) stop_foreign "$vm" "P6 packages: $ST_DETAIL" ;;
	esac
	say "$vm: P6 packages: $ST_CLASS ($ST_DETAIL): installing from the pinned files"
	# The node checks the files and the simulated install before apt installs
	# anything; a refusal there (exit 4) means apt-get install was not run.
	obs_exec "$vm" prepare.sh install "${PKGF[@]}" || rc=$?
	((rc == 0)) && return 0
	((rc == 4)) && die "$vm: P6 packages refused before the install: apt-get install not run"
	die "$vm: P6 packages failed (exit $rc): stopping; a rerun reads the state again"
}

prepare_vm() {
	local vm=$1 rc=0
	say "$vm: prepare"
	step_files "$vm"
	generic_step "$vm" "P2 runtime" state-runtime "$OBS_CONTAINERD_VERSION" "$OBS_RUNC_VERSION" "$OBS_CONTAINERD_UNIT_SHA256" -- \
		runtime "$OBS_CONTAINERD_VERSION" "$OBS_RUNC_VERSION" "$OBS_CONTAINERD_UNIT_SHA256" \
		"${NF_NAME[1]}" "${NF_NAME[3]}" "${NF_NAME[2]}"
	generic_step "$vm" "P3 kernel" state-kernel -- kernel
	step_packages "$vm"
	obs_exec "$vm" prepare.sh cni || rc=$?
	((rc == 0)) || die "$vm: P7 cni check failed (exit $rc)"
	local report line
	report="$(obs_exec "$vm" prepare.sh report "${PKGS[@]}")" || die "$vm: P8 report failed"
	while IFS= read -r line; do say "$vm: P8: $line"; done <<<"$report"
	say "$vm: prepared"
}

cmd="${1:-}"
shift || true
case $cmd in
	prepare)
		lab_check_target_identity || die "nothing changed"
		targets=()
		if (($# > 0)); then
			lab_check_obs_names "$@" || die "nothing changed"
			for vm in $(obs_names); do [[ " $* " == *" $vm "* ]] && targets+=("$vm"); done
		else
			read -ra targets <<<"$(obs_names)"
		fi
		obs_state_init || die "nothing changed"
		obs_lock_acquire || die "nothing changed"
		lab_check_host_closure || die "host closure failed: nothing changed"
		pkgs
		node_files
		for vm in "${targets[@]}"; do prepare_vm "$vm"; done
		say "OK: prepared ${targets[*]}"
		;;
	*) die "usage: bootstrap.sh prepare [VM...]" ;;
esac
