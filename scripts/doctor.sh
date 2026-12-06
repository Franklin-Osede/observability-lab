#!/usr/bin/env bash
# Read-only environment check (SPEC-001 FR-001, FR-002, FR-004, FR-013).
# Never modifies the cluster. Exit code 1 if a required check fails.
#
# Usage: doctor.sh                    tools; cluster checks if lab.env exists
#        doctor.sh --require-cluster  tools and cluster checks; a missing
#                                     lab.env is a failure (make doctor-lab)
set -uo pipefail
# shellcheck source=scripts/lib/guard.sh
source "$(dirname "$0")/lib/guard.sh"

require_cluster=no
case "${1:-}" in
	"") ;;
	--require-cluster) require_cluster=yes ;;
	*) echo "usage: doctor.sh [--require-cluster]" >&2; exit 2 ;;
esac

fail=0
ok()   { printf '  [ok]   %s\n' "$*"; }
warn() { printf '  [warn] %s\n' "$*"; }
bad()  { printf '  [FAIL] %s\n' "$*"; fail=1; }

echo "Tools (required now)"
for t in go git make jq curl kubectl; do
	if command -v "$t" >/dev/null 2>&1; then ok "$t"; else bad "$t not found"; fi
done
echo "Tools (needed by later specs)"
for t in multipass helm k6 docker shellcheck; do
	if command -v "$t" >/dev/null 2>&1; then ok "$t"; else warn "$t not found"; fi
done

echo "Lab cluster (read-only)"
if [[ ! -f "$LAB_ENV_FILE" ]]; then
	if [[ "$require_cluster" == yes ]]; then
		bad "no lab.env: cluster checks were requested (cp lab.env.example lab.env)"
	else
		warn "no lab.env yet: cluster checks skipped (cp lab.env.example lab.env; make doctor-lab requires them)"
	fi
	exit "$fail"
fi
if ! lab_guard; then
	bad "lab guard refused"
	exit 1
fi
ok "lab guard passed"

# One read gives readiness, architecture and capacity for every node. A failed
# query, an empty answer or a missing node is a failure, never a pass.
if ! info="$(labctl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.conditions[?(@.type=="Ready")].status}{" "}{.status.nodeInfo.architecture}{" "}{.status.capacity.cpu}{" "}{.status.capacity.memory}{"\n"}{end}')"; then
	bad "cannot read node status (readiness, architecture, capacity)"
	info=""
fi
for node in $LAB_EXPECTED_NODES; do
	line="$(awk -v n="$node" '$1 == n' <<<"$info")"
	if [[ -z "$line" ]]; then
		bad "node $node: no status returned"
		continue
	fi
	read -r _ ready arch cpu mem extra <<<"$line"
	if [[ "$ready" == True ]]; then ok "node $node Ready"; else bad "node $node Ready='${ready:-}', expected True"; fi
	if [[ "$arch" == arm64 ]]; then ok "node $node arch=arm64"; else bad "node $node arch='${arch:-}', expected arm64"; fi
	if [[ "$cpu" =~ ^[1-9][0-9]*$ && "$mem" =~ ^[1-9][0-9]*(Ki|Mi|Gi)?$ && -z "${extra:-}" ]]; then
		ok "node $node capacity cpu=$cpu memory=$mem"
	else
		bad "node $node capacity cpu='${cpu:-}' memory='${mem:-}' is not a valid positive quantity"
	fi
done

# cgroup v2 on the workload node (EP01 reads cpu.max / cpu.stat). The guard has
# already checked that LAB_WORKLOAD_NODE is the definition's workload node.
if ! command -v multipass >/dev/null 2>&1; then
	bad "multipass not found: cannot check cgroup version on $LAB_WORKLOAD_NODE"
elif ! fs="$(multipass exec "$LAB_WORKLOAD_NODE" -- stat -fc %T /sys/fs/cgroup 2>/dev/null)"; then
	bad "cannot read cgroup version on $LAB_WORKLOAD_NODE via multipass"
elif [[ "$fs" == cgroup2fs ]]; then
	ok "$LAB_WORKLOAD_NODE uses cgroup v2 (cpu.max / cpu.stat available)"
else
	bad "$LAB_WORKLOAD_NODE cgroup fs is '$fs', expected cgroup2fs (cgroup v2)"
fi

exit "$fail"
