#!/usr/bin/env bash
# Read-only environment check (SPEC-001 FR-001, FR-002, FR-004).
# Never modifies the cluster. Exit code 1 if a required check fails.
set -uo pipefail
# shellcheck source=scripts/lib/guard.sh
source "$(dirname "$0")/lib/guard.sh"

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
	warn "no lab.env yet: cluster checks skipped (cp lab.env.example lab.env)"
	exit "$fail"
fi
if ! lab_guard; then
	bad "lab guard refused"
	exit 1
fi
ok "lab guard passed"

notready="$(labctl get nodes --no-headers 2>/dev/null | awk '$2 != "Ready" {print $1}' | xargs)"
if [[ -z "$notready" ]]; then ok "all nodes Ready"; else bad "nodes not Ready: $notready"; fi

nodes="$(labctl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')"
for role in LAB_WORKLOAD_NODE LAB_PLATFORM_NODE; do
	n="${!role:-}"
	if [[ -z "$n" ]]; then bad "$role not set in lab.env"
	elif grep -qxF "$n" <<<"$nodes"; then ok "$role=$n exists"
	else bad "$role=$n is not a cluster node"; fi
done
if [[ -n "${LAB_WORKLOAD_NODE:-}" && "${LAB_WORKLOAD_NODE:-}" == "${LAB_PLATFORM_NODE:-}" ]]; then
	bad "workload and platform node must differ (constitution V: separate planes)"
fi

while read -r name arch cpu mem; do
	[[ -n "$name" ]] && ok "node $name arch=$arch cpu=$cpu memory=$mem"
done < <(labctl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.nodeInfo.architecture}{" "}{.status.capacity.cpu}{" "}{.status.capacity.memory}{"\n"}{end}')

if command -v multipass >/dev/null 2>&1 && [[ -n "${LAB_WORKLOAD_NODE:-}" ]]; then
	fs="$(multipass exec "$LAB_WORKLOAD_NODE" -- stat -fc %T /sys/fs/cgroup 2>/dev/null || true)"
	case "$fs" in
		cgroup2fs) ok "$LAB_WORKLOAD_NODE uses cgroup v2 (cpu.max / cpu.stat available)" ;;
		"") warn "could not read cgroup version on $LAB_WORKLOAD_NODE via multipass" ;;
		*) warn "$LAB_WORKLOAD_NODE cgroup fs is '$fs' (v1): EP01 commands differ" ;;
	esac
fi

exit "$fail"
