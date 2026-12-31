#!/usr/bin/env bash
# obs-lab VM lifecycle (SPEC-001 FR-007, FR-008, FR-010, FR-012).
#
# Usage: vms.sh create [VM...]      launch the absent obs VMs from the pinned
#                                   image; with names, only those. All three
#                                   are classified and must be usable either way
#        vms.sh status              read-only: classification, health, IPv4
#        vms.sh delete-own VM...    delete named obs VMs this installation owns;
#                                   reads the confirmation "delete VM..." on stdin
#
# Only obs-cp, obs-w1 and obs-w2 (cluster/obs-cluster.env) are ever passed to
# multipass. Never --all, never `multipass purge`, never stop, start, restart,
# recover, snapshot or restore. Order for every run: target identity (local),
# then lock, then pins (create), then inventory and classification, all before
# the first mutating call; the barrier is evaluated again right before each
# launch and right before the delete.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"

LAUNCH_TIMEOUT=900
work=""

die() { echo "vms: $*" >&2; exit 1; }
say() { echo "vms: $*"; }
cleanup() {
	[[ -n "$work" ]] && rm -rf "$work"
	obs_lock_release || true
}
trap cleanup EXIT

cmd="${1:-}"
shift || true

case "$cmd" in
# ------------------------------------------------------------------ create
create)
	lab_check_target_identity || die "nothing changed"
	(($# == 0)) || lab_check_obs_names "$@" || die "nothing changed"
	obs_state_init || die "nothing changed"
	obs_lock_acquire || die "nothing changed"
	# Pins before any multipass call (a missing pin or cached file: zero calls).
	lab_check_host_closure || die "host closure failed: nothing changed"
	obs_token_ensure || die "nothing changed"
	lab_guard_bootstrap create || die "nothing changed"
	# The barrier recomputes OBS_TO_LAUNCH before each launch: keep the plan.
	plan=()
	for vm in ${OBS_TO_LAUNCH[@]+"${OBS_TO_LAUNCH[@]}"}; do
		if (($# == 0)) || [[ " $* " == *" $vm "* ]]; then plan+=("$vm"); fi
	done
	if ((${#plan[@]} == 0)); then
		if (($# == 0)); then say "all three obs VMs are owned and healthy: nothing to do"
		else say "owned and healthy: $*: nothing to do"; fi
		exit 0
	fi
	say "to launch: ${plan[*]}"
	image="$(lab_cache_path OBS_IMAGE)"
	work="$(mktemp -d)"
	chmod 700 "$work"
	for vm in "${plan[@]}"; do
		lab_guard_bootstrap create "$vm" || die "$vm not launched"
		p="$(obs_size_prefix "$vm")"
		cpus="OBS_${p}_CPUS" mem="OBS_${p}_MEMORY" disk="OBS_${p}_DISK"
		ci="$work/$vm.yaml"
		obs_render_cloud_init "$vm" "$ci" || die "cannot render cloud-init for $vm: nothing launched"
		obs_intent launch "$vm"
		rc=0
		multipass launch "file://$image" --name "$vm" --cpus "${!cpus}" --memory "${!mem}" --disk "${!disk}" \
			--cloud-init "$ci" --timeout "$LAUNCH_TIMEOUT" || rc=$?
		rm -f "$ci"
		# Verify whatever the exit code was.
		obs_inventory || die "$vm: launch exit $rc; inventory unreadable afterwards: stopping"
		obs_inv_has "$vm" || die "$vm: launch failed (exit $rc), VM not created: stopping"
		if ! obs_health "$vm" wait; then
			why="$OBS_DETAIL"
			obs_classify "$vm"
			[[ "$OBS_CLASS" == owned ]] || why="$why; $(obs_explain "$vm")"
			die "$vm: launched (exit $rc) but not healthy: $why: stopping, nothing more launched"
		fi
		obs_classify "$vm"
		[[ "$OBS_CLASS" == owned ]] ||
			die "$vm: launched (exit $rc) but $(obs_explain "$vm"): stopping, nothing more launched"
		((rc == 0)) || die "$vm: launch reported exit $rc although the VM is healthy: stopping"
		say "$vm: launched and verified (owned, cloud-init done, ${!cpus} CPUs, ${!mem}, ${!disk}, IPv4 $OBS_IP)"
	done
	say "OK: ${plan[*]} created"
	;;
# ------------------------------------------------------------------ status
status)
	(($# == 0)) || die "status takes no arguments"
	lab_check_target_identity || die "refused"
	lab_read_cluster_def "$LAB_CLUSTER_DEF_FILE" definition sizes || die "refused"
	obs_token_load || true
	obs_inventory || die "status unknown"
	bad=0
	for vm in $(obs_names); do
		obs_classify "$vm"
		if [[ "$OBS_CLASS" == owned ]]; then
			if obs_health "$vm"; then
				say "$vm: owned, healthy, IPv4 $OBS_IP"
			else
				say "$vm: owned, not healthy: $OBS_DETAIL"; bad=1
			fi
		elif [[ "$OBS_CLASS" == absent ]]; then
			say "$vm: absent"; bad=1
		else
			say "$vm: $OBS_CLASS: $(obs_explain "$vm")"; bad=1
		fi
	done
	exit "$bad"
	;;
# ------------------------------------------------------------------ delete-own
delete-own)
	lab_check_target_identity || die "nothing deleted"
	lab_check_obs_names "$@" || die "nothing deleted"
	obs_state_init || die "nothing deleted"
	obs_lock_acquire || die "nothing deleted"
	lab_guard_bootstrap delete "$@" || die "nothing deleted"
	want="delete $*"
	echo "vms: to delete permanently: $*. Type exactly: $want" >&2
	answer=""
	IFS= read -r answer || true
	[[ "$answer" == "$want" ]] || die "confirmation did not match: nothing deleted"
	# The targets are checked again after the confirmation.
	lab_guard_bootstrap delete "$@" || die "targets changed after the confirmation: nothing deleted"
	others_before="$(obs_inv_others)"
	for vm in "$@"; do obs_intent delete "$vm"; done
	rc=0
	multipass delete --purge "$@" || rc=$?
	obs_inventory || die "delete exit $rc; inventory unreadable afterwards"
	fails=0
	for vm in "$@"; do
		if obs_inv_has "$vm"; then echo "vms: $vm still exists" >&2; fails=1; fi
	done
	[[ "$(obs_inv_others)" == "$others_before" ]] || { echo "vms: other VMs changed during the delete" >&2; fails=1; }
	((rc == 0 && fails == 0)) || die "delete exit $rc: verification failed"
	say "OK: deleted $*; other VMs unchanged"
	;;
*)
	die "usage: vms.sh create [VM...] | status | delete-own VM..."
	;;
esac
