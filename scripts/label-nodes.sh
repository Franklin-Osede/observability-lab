#!/usr/bin/env bash
# Label the lab's node roles (SPEC-001 T6, FR-004, FR-006):
#   LAB_WORKLOAD_NODE -> lab.io/pool=workload
#   LAB_PLATFORM_NODE -> lab.io/pool=platform
#
# Usage: label-nodes.sh            add the missing labels
#        label-nodes.sh --undo N…  remove lab.io/pool from the named role nodes
#                                  (prints by a failed run; guarded like the rest)
#
# Idempotent and conservative:
#   1. Validate everything before writing anything: lab guard, then read each
#      node as JSON and check whether the lab.io/pool key is present (an empty
#      value counts as present). A label with the expected value is kept; any
#      other value, including "", stops the run before any change. Every write
#      is dry-run on the server first.
#   2. Writes are conditional on the resourceVersion read in step 1
#      (--resource-version), and never use --overwrite. If anything changed the
#      node in between, including another process adding the same label, the
#      API server rejects the write, so a successful write means this run added
#      the label.
#   3. If a write fails, report which labels this run added and print an undo
#      command limited to those. A label that existed before the run is never
#      offered for removal.
set -euo pipefail
# shellcheck source=scripts/lib/guard.sh
source "$(dirname "$0")/lib/guard.sh"

KEY=lab.io/pool

die() {
	echo "label-nodes: $*" >&2
	exit 1
}

# read_node NODE: sets node_present (true|false), node_value, node_rv.
read_node() {
	local json
	json=$(labctl get node "$1" -o json) || return 1
	node_present=$(jq -r --arg k "$KEY" '(.metadata.labels // {}) | has($k)' <<<"$json") || return 1
	node_value=$(jq -r --arg k "$KEY" '.metadata.labels[$k] // ""' <<<"$json") || return 1
	node_rv=$(jq -r '.metadata.resourceVersion // ""' <<<"$json") || return 1
	[[ -n "$node_rv" ]] || return 1
}

# want_for NODE: prints the expected value for a role node, or fails.
want_for() {
	case "$1" in
		"$LAB_WORKLOAD_NODE") echo workload ;;
		"$LAB_PLATFORM_NODE") echo platform ;;
		*) return 1 ;;
	esac
}

lab_guard || die "lab guard refused: nothing changed"
[[ -n "${LAB_WORKLOAD_NODE:-}" && -n "${LAB_PLATFORM_NODE:-}" ]] ||
	die "LAB_WORKLOAD_NODE and LAB_PLATFORM_NODE must be set in lab.env: nothing changed"
[[ "$LAB_WORKLOAD_NODE" != "$LAB_PLATFORM_NODE" ]] ||
	die "workload and platform node must differ (constitution V): nothing changed"

# ---------------------------------------------------------------- undo mode
if [[ "${1:-}" == "--undo" ]]; then
	shift
	(($# > 0)) || die "--undo needs at least one node: nothing changed"
	undo_nodes=() undo_rvs=()
	for node in "$@"; do # validate all before removing any
		want=$(want_for "$node") || die "$node is not a role node in lab.env: nothing changed"
		read_node "$node" || die "cannot read node $node: nothing changed"
		if [[ "$node_present" != true ]]; then
			echo "label-nodes: $node has no $KEY: nothing to remove"
			continue
		fi
		[[ "$node_value" == "$want" ]] ||
			die "$node has $KEY='$node_value', not '$want': refusing to remove, nothing changed"
		undo_nodes+=("$node") undo_rvs+=("$node_rv")
	done
	for i in "${!undo_nodes[@]}"; do
		labctl label node "${undo_nodes[$i]}" "$KEY-" --resource-version="${undo_rvs[$i]}" >/dev/null ||
			die "failed to remove $KEY from ${undo_nodes[$i]} (node changed or API error); removed so far: ${undo_nodes[*]:0:$i}"
		echo "label-nodes: removed $KEY from ${undo_nodes[$i]}"
	done
	echo "label-nodes: undo done (removed: ${undo_nodes[*]:-none})"
	exit 0
fi
[[ $# -eq 0 ]] || die "unknown arguments: $*"

# ---------------------------------------------------------------- add mode
nodes=("$LAB_WORKLOAD_NODE" "$LAB_PLATFORM_NODE")
add_nodes=() add_wants=() add_rvs=()

# Phase 1: read both nodes.
for node in "${nodes[@]}"; do
	want=$(want_for "$node")
	read_node "$node" || die "cannot read node $node: nothing changed"
	if [[ "$node_present" == true ]]; then
		[[ "$node_value" == "$want" ]] ||
			die "$node has $KEY='$node_value', expected '$want': refusing to overwrite, nothing changed"
		echo "label-nodes: $node already has $KEY=$want: kept"
	else
		add_nodes+=("$node") add_wants+=("$want") add_rvs+=("$node_rv")
	fi
done

if ((${#add_nodes[@]} == 0)); then
	echo "label-nodes: added by this run: none"
	echo "label-nodes: OK, nothing to do"
	exit 0
fi

# Phase 2: server-side dry run of every write before the first real write.
for i in "${!add_nodes[@]}"; do
	labctl label node "${add_nodes[$i]}" "$KEY=${add_wants[$i]}" \
		--resource-version="${add_rvs[$i]}" --dry-run=server >/dev/null ||
		die "server-side dry run failed for ${add_nodes[$i]} $KEY=${add_wants[$i]}: nothing changed"
	echo "label-nodes: dry run ok: ${add_nodes[$i]} $KEY=${add_wants[$i]}"
done

# Phase 3: conditional writes. Success proves the node was unchanged since
# phase 1, when the key was absent, so the label is ours.
added=()
for i in "${!add_nodes[@]}"; do
	node=${add_nodes[$i]}
	if labctl label node "$node" "$KEY=${add_wants[$i]}" --resource-version="${add_rvs[$i]}" >/dev/null; then
		added+=("$node")
		echo "label-nodes: added $node $KEY=${add_wants[$i]}"
	else
		echo "label-nodes: FAILED to add $node $KEY=${add_wants[$i]} (node changed since it was read, or API error)" >&2
		echo "label-nodes: added by this run: ${added[*]:-none}" >&2
		if ((${#added[@]} > 0)); then
			echo "label-nodes: to undo only what this run added (runs the lab guard again):" >&2
			echo "  $0 --undo ${added[*]}" >&2
		else
			echo "label-nodes: nothing to undo" >&2
		fi
		exit 1
	fi
done
echo "label-nodes: added by this run: ${added[*]}"

# Phase 4: verify the end state of both nodes.
for node in "${nodes[@]}"; do
	want=$(want_for "$node")
	read_node "$node" || die "cannot verify $node"
	[[ "$node_present" == true && "$node_value" == "$want" ]] ||
		die "verification failed: $node has '$node_value', expected $want"
done
echo "label-nodes: OK ($LAB_WORKLOAD_NODE: $KEY=workload, $LAB_PLATFORM_NODE: $KEY=platform)"
