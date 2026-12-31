#!/usr/bin/env bash
# Lab safety guard (SPEC-001 FR-003, FR-013, constitution VI).
#
# Source this file and call `lab_guard` before any command that talks to the
# cluster. It is read-only: it never modifies the cluster. It refuses unless:
#   local checks, before any kubectl or multipass call:
#   1. lab.env exists and defines LAB_KUBE_CONTEXT and LAB_EXPECTED_NODES;
#   2. cluster/obs-cluster.env (version controlled) parses;
#   3. lab.env matches it: context, exact node list, workload and platform
#      roles (a stale lab.env for another cluster is refused here);
#   4. LAB_KUBECONFIG is an absolute path that resolves to a regular,
#      readable file (a symlink is followed once; the resolved path is used);
#   then, with --kubeconfig and --context pinned on every call:
#   5. that context exists in that kubeconfig;
#   6. its API server is a loopback/private IP (or the explicitly allowed host);
#   7. no node carries a cloud providerID (aws, gce, azure, ...);
#   8. the cluster's node names are exactly LAB_EXPECTED_NODES.
# After it passes, use `labctl` instead of `kubectl` (or `labctl_stream` for
# watches and port-forwards): both pin the kubeconfig file and the context, so
# neither the current context nor an exported KUBECONFIG can redirect them.

LAB_ROOT="${LAB_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
LAB_ENV_FILE="${LAB_ENV_FILE:-$LAB_ROOT/lab.env}"
LAB_CLUSTER_DEF_FILE="$LAB_ROOT/cluster/obs-cluster.env"
LAB_KUBECONFIG_FILE=""

# shellcheck source=scripts/lib/cluster-def.sh
source "$(dirname "${BASH_SOURCE[0]}")/cluster-def.sh"
# shellcheck source=scripts/lib/pins.sh
source "$(dirname "${BASH_SOURCE[0]}")/pins.sh"
# shellcheck source=scripts/lib/obsvm.sh
source "$(dirname "${BASH_SOURCE[0]}")/obsvm.sh"

lab_die() {
	echo "lab-guard: REFUSED: $*" >&2
	return 1
}

# lab.env is the only source of these: values inherited from the environment
# are discarded first, so an exported variable cannot complete a stale file.
LAB_ENV_VARS=(LAB_KUBE_CONTEXT LAB_EXPECTED_NODES LAB_WORKLOAD_NODE LAB_PLATFORM_NODE LAB_KUBECONFIG LAB_ALLOWED_API_HOST)

lab_load_env() {
	unset "${LAB_ENV_VARS[@]}"
	[[ -f "$LAB_ENV_FILE" ]] || { lab_die "no $LAB_ENV_FILE (copy lab.env.example and edit it)"; return 1; }
	# shellcheck source=/dev/null
	source "$LAB_ENV_FILE"
	[[ -n "${LAB_KUBE_CONTEXT:-}" ]] || { lab_die "LAB_KUBE_CONTEXT is not set in $LAB_ENV_FILE"; return 1; }
	[[ -n "${LAB_EXPECTED_NODES:-}" ]] || { lab_die "LAB_EXPECTED_NODES is not set in $LAB_ENV_FILE"; return 1; }
}

lab_sorted_words() { tr ' ' '\n' <<<"$1" | awk 'NF' | sort | xargs; }

# lab_check_env_matches_definition: local only, no external command that can
# reach a cluster or a VM.
lab_check_env_matches_definition() {
	lab_read_cluster_def "$LAB_CLUSTER_DEF_FILE" || return 1
	local stale="lab.env does not match cluster/obs-cluster.env (stale configuration?)"
	if [[ "$LAB_KUBE_CONTEXT" != "$OBS_CONTEXT" ]]; then
		lab_die "$stale: LAB_KUBE_CONTEXT='$LAB_KUBE_CONTEXT', expected '$OBS_CONTEXT'"
		return 1
	fi
	local want got
	want="$(lab_sorted_words "$OBS_CONTROL_PLANE $OBS_WORKLOAD_NODE $OBS_PLATFORM_NODE")"
	got="$(lab_sorted_words "$LAB_EXPECTED_NODES")"
	if [[ "$got" != "$want" ]]; then
		lab_die "$stale: LAB_EXPECTED_NODES=[$got], expected [$want]"
		return 1
	fi
	if [[ "${LAB_WORKLOAD_NODE:-}" != "$OBS_WORKLOAD_NODE" ]]; then
		lab_die "$stale: LAB_WORKLOAD_NODE='${LAB_WORKLOAD_NODE:-}', expected '$OBS_WORKLOAD_NODE'"
		return 1
	fi
	if [[ "${LAB_PLATFORM_NODE:-}" != "$OBS_PLATFORM_NODE" ]]; then
		lab_die "$stale: LAB_PLATFORM_NODE='${LAB_PLATFORM_NODE:-}', expected '$OBS_PLATFORM_NODE'"
		return 1
	fi
}

# lab_resolve_kubeconfig: sets LAB_KUBECONFIG_FILE to the resolved path of
# LAB_KUBECONFIG. Symlinks are followed (bounded); the result must be a
# regular, readable file. Local only.
lab_resolve_kubeconfig() {
	LAB_KUBECONFIG_FILE=""
	local p="${LAB_KUBECONFIG:-}" t dir i
	[[ -n "$p" ]] || { lab_die "LAB_KUBECONFIG is not set in $LAB_ENV_FILE"; return 1; }
	[[ "$p" == /* ]] || { lab_die "LAB_KUBECONFIG='$p' is not an absolute path"; return 1; }
	for ((i = 0; i < 20 && ${#p} > 0; i++)); do
		[[ -L "$p" ]] || break
		t="$(readlink "$p")" || { lab_die "LAB_KUBECONFIG: cannot read link $p"; return 1; }
		[[ "$t" == /* ]] || t="$(dirname "$p")/$t"
		p="$t"
	done
	if [[ -L "$p" || ! -f "$p" || ! -r "$p" ]]; then
		lab_die "LAB_KUBECONFIG='$LAB_KUBECONFIG' does not resolve to a readable regular file"
		return 1
	fi
	dir="$(cd -P "$(dirname "$p")" && pwd -P)" || { lab_die "LAB_KUBECONFIG: cannot resolve $p"; return 1; }
	LAB_KUBECONFIG_FILE="$dir/$(basename "$p")"
}

# lab_is_private_host HOST: true for loopback and RFC 1918 IPv4 literals.
lab_is_private_host() {
	local h="$1" a b
	[[ "$h" == "localhost" || "$h" == "::1" ]] && return 0
	[[ "$h" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
	a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
	((a == 127 || a == 10)) && return 0
	((a == 172 && b >= 16 && b <= 31)) && return 0
	((a == 192 && b == 168)) && return 0
	return 1
}

# lab_kubectl: every kubectl call of the guard and its helpers goes through here.
lab_kubectl() {
	[[ -n "$LAB_KUBECONFIG_FILE" ]] || { lab_die "kubeconfig not resolved: run lab_guard first"; return 1; }
	kubectl --kubeconfig "$LAB_KUBECONFIG_FILE" --context "$LAB_KUBE_CONTEXT" "$@"
}

labctl() {
	lab_kubectl --request-timeout=10s "$@"
}

# labctl_stream: like labctl without --request-timeout, for watches (rollout
# status) and port-forwards, which bound their own duration.
labctl_stream() {
	lab_kubectl "$@"
}

# lab_check_target_identity: lab.env loads and matches the definition
# (context, nodes, roles). Local only. Used by normal and bootstrap mode; it
# does not read LAB_KUBECONFIG, which does not exist before T11 publishes it.
lab_check_target_identity() {
	lab_load_env || return 1
	lab_check_env_matches_definition
}

lab_guard() {
	LAB_KUBECONFIG_FILE=""
	lab_check_target_identity || return 1
	lab_resolve_kubeconfig || return 1

	# Each config read is checked on its own exit code: the guard is called as
	# `lab_guard || ...`, where set -e does not apply, and a failed read may
	# still print a plausible value.
	local contexts cluster server host
	if ! contexts="$(lab_kubectl config get-contexts -o name 2>/dev/null)"; then
		lab_die "cannot read contexts from $LAB_KUBECONFIG_FILE"
		return 1
	fi
	if ! grep -qxF "$LAB_KUBE_CONTEXT" <<<"$contexts"; then
		lab_die "context '$LAB_KUBE_CONTEXT' not found in $LAB_KUBECONFIG_FILE"
		return 1
	fi
	if ! cluster="$(lab_kubectl config view -o jsonpath="{.contexts[?(@.name==\"$LAB_KUBE_CONTEXT\")].context.cluster}")"; then
		lab_die "cannot read the cluster of context '$LAB_KUBE_CONTEXT' from $LAB_KUBECONFIG_FILE"
		return 1
	fi
	if ! server="$(lab_kubectl config view -o jsonpath="{.clusters[?(@.name==\"$cluster\")].cluster.server}")"; then
		lab_die "cannot read the API server of cluster '$cluster' from $LAB_KUBECONFIG_FILE"
		return 1
	fi
	host="${server#*://}"
	host="${host%%/*}"
	if [[ "$host" == \[*\]* ]]; then host="${host#[}"; host="${host%%]*}"; else host="${host%%:*}"; fi
	if [[ -z "$host" ]]; then
		lab_die "cannot read API server for context '$LAB_KUBE_CONTEXT'"
		return 1
	fi
	if ! lab_is_private_host "$host" && [[ "$host" != "${LAB_ALLOWED_API_HOST:-}" ]]; then
		lab_die "API server '$host' is not a private/loopback address (set LAB_ALLOWED_API_HOST to allow it explicitly)"
		return 1
	fi

	local nodes
	if ! nodes="$(labctl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.providerID}{"\n"}{end}')"; then
		lab_die "cannot list nodes with context '$LAB_KUBE_CONTEXT'"
		return 1
	fi
	if grep -Eq ' (aws|gce|azure|digitalocean|linode|oci|ibm|alicloud|hcloud|vsphere)://' <<<"$nodes"; then
		lab_die "a node has a cloud providerID; this is not the local lab"
		return 1
	fi

	local actual expected
	actual="$(awk 'NF{print $1}' <<<"$nodes" | sort | xargs)"
	expected="$(lab_sorted_words "$LAB_EXPECTED_NODES")"
	if [[ "$actual" != "$expected" ]]; then
		lab_die "cluster nodes [$actual] do not match LAB_EXPECTED_NODES [$expected]"
		return 1
	fi

	echo "lab-guard: OK (context=$LAB_KUBE_CONTEXT api=$host nodes=[$actual])" >&2
}

# ---------------------------------------------------------------- bootstrap
# lab_guard_bootstrap PHASE [ARGS] (SPEC-001 FR-010). Used by provisioning
# before the three nodes exist and, for delete, always. Never contacts a
# Kubernetes API and never reads LAB_KUBECONFIG. Phases in T10a:
#   create [VM]   target identity; host closure; inventory; each obs VM is
#                 absent or owned and healthy. Sets OBS_TO_LAUNCH (absent VMs).
#                 With VM: that VM must still be absent (re-check before launch).
#   delete VM...  target identity; names are literal obs names, once each;
#                 install token present; inventory; each named VM is owned and
#                 has a private IPv4. Pins and cached files are not required.
# Phase in T11a:
#   prepare VM    target identity; host closure (the pins this phase uses);
#                 install token; inventory; VM is one literal obs name, owned,
#                 Running, cloud-init done, sizes as pinned, private IPv4 read
#                 now; its running kernel (uname -r) equals OBS_KERNEL. Run
#                 before every mutating step of prepare, not once per run.
# Callers hold the lock (obs_lock_acquire) around the barrier and the mutation.

lab_bootstrap_die() {
	echo "lab-guard-bootstrap: REFUSED: $*" >&2
	return 1
}

# lab_check_obs_names VM...: non-empty, literal obs names, each once. Local.
lab_check_obs_names() {
	local n seen=" " names
	(($# > 0)) || { lab_bootstrap_die "no VM named"; return 1; }
	names=" $(obs_names) "
	for n in "$@"; do
		obs_size_prefix "$n" >/dev/null || { lab_bootstrap_die "'$n' is not one of:$names"; return 1; }
		[[ "$seen" != *" $n "* ]] || { lab_bootstrap_die "'$n' is named twice"; return 1; }
		seen+="$n "
	done
}

lab_guard_bootstrap() {
	local phase="${1:-}" vm
	shift || true
	case "$phase" in
		create)
			lab_check_target_identity || return 1
			lab_check_host_closure || return 1
			obs_token_load || { lab_bootstrap_die "no valid install token in $(obs_state_display)"; return 1; }
			obs_inventory || return 1
			OBS_TO_LAUNCH=()
			for vm in $(obs_names); do
				obs_classify "$vm"
				case "$OBS_CLASS" in
					absent) OBS_TO_LAUNCH+=("$vm") ;;
					owned)
						obs_health "$vm" || { lab_bootstrap_die "$vm is owned, not healthy: $OBS_DETAIL"; return 1; } ;;
					*) lab_bootstrap_die "$(obs_explain "$vm")"; return 1 ;;
				esac
			done
			if (($# > 0)); then
				[[ " ${OBS_TO_LAUNCH[*]} " == *" $1 "* ]] ||
					{ lab_bootstrap_die "$1 is no longer absent: target changed, not launched"; return 1; }
			fi
			;;
		delete)
			lab_check_target_identity || return 1
			lab_check_obs_names "$@" || return 1
			obs_token_load || { lab_bootstrap_die "no valid install token in $(obs_state_display): ownership cannot be proven"; return 1; }
			obs_inventory || return 1
			local info
			for vm in "$@"; do
				obs_classify "$vm"
				if [[ "$OBS_CLASS" != owned ]]; then
					[[ "$OBS_CLASS" == absent ]] && { lab_bootstrap_die "$vm does not exist"; return 1; }
					lab_bootstrap_die "$(obs_explain "$vm")"
					return 1
				fi
				info="$(obs_vm_info "$vm")" || { lab_bootstrap_die "$vm: multipass info failed"; return 1; }
				obs_check_ip "$vm" "$info" || { lab_bootstrap_die "$vm: IPv4 '${OBS_IP:-none}' is not private"; return 1; }
			done
			;;
		prepare)
			(($# == 1)) || { lab_bootstrap_die "prepare takes one VM"; return 1; }
			vm=$1
			lab_check_target_identity || return 1
			lab_check_obs_names "$vm" || return 1
			lab_check_host_closure || return 1
			obs_token_load || { lab_bootstrap_die "no valid install token in $(obs_state_display)"; return 1; }
			obs_inventory || return 1
			obs_classify "$vm"
			if [[ "$OBS_CLASS" != owned ]]; then
				[[ "$OBS_CLASS" == absent ]] && { lab_bootstrap_die "$vm does not exist"; return 1; }
				lab_bootstrap_die "$(obs_explain "$vm")"
				return 1
			fi
			obs_health "$vm" || { lab_bootstrap_die "$vm is owned, not healthy: $OBS_DETAIL"; return 1; }
			local kernel rc=0
			kernel="$(multipass exec "$vm" -- uname -r 2>/dev/null)" || rc=$?
			((rc == 0)) || { lab_bootstrap_die "$vm: cannot read the running kernel (exit $rc)"; return 1; }
			[[ "$kernel" == "$OBS_KERNEL" ]] ||
				{ lab_bootstrap_die "$vm runs kernel '$kernel', pinned $OBS_KERNEL"; return 1; }
			;;
		*) lab_bootstrap_die "unknown phase '$phase' (create, prepare, delete)"; return 1 ;;
	esac
	echo "lab-guard-bootstrap: OK ($phase)" >&2
}
