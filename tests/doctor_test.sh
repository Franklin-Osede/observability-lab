#!/usr/bin/env bash
# Tests for scripts/doctor.sh (SPEC-001 AC-001-10, FR-002, FR-013). Fake
# kubectl and multipass on a closed PATH (fakes, tool stubs, /usr/bin, /bin),
# so the real multipass and kubectl are unreachable: never touches a real
# cluster or VM.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/nomp"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
lab_fixture "$WORK/root"

cat >"$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "kubectl $*" >>"$FAKE_LOG"
args="$*"
case "$args" in
	*" config get-contexts -o name") echo lab ;;
	*".contexts[?"*) echo lab-cluster ;;
	*".clusters[?"*) echo "https://192.168.64.2:6443" ;;
	*" get nodes -o jsonpath="*"conditions"*)
		[[ -n "${FAKE_STATUS_FAIL:-}" ]] && exit 1
		printf '%b' "${FAKE_STATUS-cp True arm64 2 4005000Ki\nw1 True arm64 2 3001000Ki\nw2 True arm64 2 4005000Ki\n}" ;;
	*" get nodes -o jsonpath="*) printf 'cp \nw1 \nw2 \n' ;;
	*) echo "fake kubectl: unexpected: $args" >&2; exit 1 ;;
esac
FAKE
cat >"$WORK/bin/multipass" <<'FAKE'
#!/usr/bin/env bash
echo "multipass $*" >>"$FAKE_LOG"
[[ "$*" == "exec w1 -- stat -fc %T /sys/fs/cgroup" ]] || { echo "fake multipass: unexpected: $*" >&2; exit 1; }
[[ -n "${FAKE_MP_FAIL:-}" ]] && exit 1
printf '%s\n' "${FAKE_CGROUP-cgroup2fs}"
FAKE
for t in go git make jq curl helm k6 docker shellcheck; do printf '#!/bin/sh\nexit 0\n' >"$WORK/bin/$t"; done
chmod +x "$WORK/bin/"*
# Link bash after the chmod: chmod follows the link, and a system bash is
# owned by root (on Linux, /usr/bin/bash), so chmod through it would fail.
ln -s "$BASH" "$WORK/bin/bash"
# A second tool dir without multipass, for the "not installed" case.
for f in "$WORK/bin/"*; do [[ "$(basename "$f")" == multipass ]] || ln -s "$f" "$WORK/nomp/"; done
SAFE_PATH="$WORK/bin:/usr/bin:/bin"
NOMP_PATH="$WORK/nomp:/usr/bin:/bin"
export FAKE_LOG="$WORK/calls.log"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; failc=$((failc + 1)); }

# The closed PATH must not reach the real tools.
if [[ "$(PATH="$SAFE_PATH" command -v multipass)" == "$WORK/bin/multipass" &&
	"$(PATH="$SAFE_PATH" command -v kubectl)" == "$WORK/bin/kubectl" &&
	-z "$(PATH="$NOMP_PATH" command -v multipass || true)" ]]; then
	ok "closed PATH: only fake kubectl and multipass are reachable"
else
	no "closed PATH reaches a real tool"; exit 1
fi

# doc NAME EXPECT-RC ENV-CONTENT ARGS [VAR=value...]: runs doctor.sh, sets $out.
#   ENV-CONTENT "-" = no lab.env. ARGS "" = none.
doc() {
	local name="$1" want="$2" envc="$3" args="$4"; shift 4
	local envf="$WORK/lab.env"
	if [[ "$envc" == "-" ]]; then rm -f "$envf"; else printf '%s\n' "$envc" >"$envf"; fi
	: >"$FAKE_LOG"
	rc=0
	# shellcheck disable=SC2086 # ARGS is empty or one word
	out="$(env PATH="$SAFE_PATH" "$@" LAB_ENV_FILE="$envf" bash "$ROOT/scripts/doctor.sh" $args 2>&1)" || rc=$?
	if [[ $rc -eq $want ]]; then ok "$name (exit $rc)"; else no "$name: exit $rc, expected $want: $out"; fi
}
# check NAME CONDITION-RESULT
check() { if [[ "$2" == yes ]]; then ok "$1"; else no "$1: $out"; fi; }

GOOD="$FIX_ENV"

doc "all checks pass" 0 "$GOOD" ""
check "  all good: no [FAIL], cgroup v2 reported" "$([[ $out != *"[FAIL]"* && $out == *"w1 uses cgroup v2"* ]] && echo yes)"
check "  all good: every kubectl call pins --kubeconfig and --context" \
	"$(grep -q '^kubectl ' "$FAKE_LOG" && ! grep '^kubectl ' "$FAKE_LOG" | grep -vq -- "^kubectl $FIX_PIN " && echo yes)"
check "  all good: cgroup is read on the workload node only" \
	"$([[ "$(grep '^multipass ' "$FAKE_LOG")" == "multipass exec w1 -- stat -fc %T /sys/fs/cgroup" ]] && echo yes)"
doc "all checks pass with --require-cluster" 0 "$GOOD" --require-cluster

# ---- lab.env missing
doc "no lab.env, default mode: skipped with a warning" 0 "-" ""
check "  default mode: warning, no cluster call" "$([[ $out == *"[warn] no lab.env"* && ! -s "$FAKE_LOG" ]] && echo yes)"
doc "no lab.env, --require-cluster: failure" 1 "-" --require-cluster
check "  --require-cluster: [FAIL], no cluster call" "$([[ $out == *"[FAIL] no lab.env"* && ! -s "$FAKE_LOG" ]] && echo yes)"
doc "unknown argument" 2 "$GOOD" --bogus

# ---- guard refusals: nothing else runs
doc "complete old configuration: guard refuses" 1 "$FIX_OLD_ENV" ""
check "  old configuration: zero kubectl and multipass calls" "$([[ ! -s "$FAKE_LOG" ]] && echo yes)"
doc "workload role node01, rest obs: guard refuses" 1 "${GOOD/LAB_WORKLOAD_NODE=w1/LAB_WORKLOAD_NODE=node01}" ""
check "  node01 role: zero kubectl and multipass calls" "$([[ ! -s "$FAKE_LOG" ]] && echo yes)"

# ---- node status: readiness, architecture, capacity for all expected nodes
doc "status query fails" 1 "$GOOD" "" FAKE_STATUS_FAIL=1
check "  query failure is reported, no node reported Ready" "$([[ $out == *"[FAIL] cannot read node status"* && $out != *"[ok]   node "* ]] && echo yes)"
doc "status query succeeds with an empty answer" 1 "$GOOD" "" FAKE_STATUS=""
check "  empty answer: every node reported missing" "$([[ $(grep -c 'no status returned' <<<"$out") -eq 3 ]] && echo yes)"
doc "a node is absent from the answer" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 True arm64 2 3001000Ki\n'
check "  absent node named" "$([[ $out == *"node w2: no status returned"* ]] && echo yes)"
doc "a node is NotReady" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 False arm64 2 3001000Ki\nw2 True arm64 2 4005000Ki\n'
doc "a node has Ready=Unknown" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 Unknown arm64 2 3001000Ki\nw2 True arm64 2 4005000Ki\n'
doc "a node has no Ready condition" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1  arm64 2 3001000Ki\nw2 True arm64 2 4005000Ki\n'
doc "a node is amd64" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 True amd64 2 3001000Ki\nw2 True arm64 2 4005000Ki\n'
check "  amd64 reported" "$([[ $out == *"node w1 arch='amd64', expected arm64"* ]] && echo yes)"
doc "architecture missing (data incomplete)" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 True\nw2 True arm64 2 4005000Ki\n'
doc "capacity: cpu 0" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 0 4005000Ki\nw1 True arm64 2 3001000Ki\nw2 True arm64 2 4005000Ki\n'
doc "capacity: cpu not a number" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 two 4005000Ki\nw1 True arm64 2 3001000Ki\nw2 True arm64 2 4005000Ki\n'
doc "capacity: memory missing" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 True arm64 2\nw2 True arm64 2 4005000Ki\n'
doc "capacity: memory zero" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 True arm64 2 0Ki\nw2 True arm64 2 4005000Ki\n'
doc "capacity: memory with a bad unit" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 True arm64 2 3001000Xi\nw2 True arm64 2 4005000Ki\n'
doc "capacity: extra field" 1 "$GOOD" "" FAKE_STATUS='cp True arm64 2 4005000Ki\nw1 True arm64 2 3001000Ki x\nw2 True arm64 2 4005000Ki\n'

# ---- cgroup v2 on the workload node
doc "cgroup v1 (tmpfs)" 1 "$GOOD" "" FAKE_CGROUP=tmpfs
doc "multipass exec fails" 1 "$GOOD" "" FAKE_MP_FAIL=1
doc "multipass exec returns nothing" 1 "$GOOD" "" FAKE_CGROUP=""
doc "multipass not installed" 1 "$GOOD" "" PATH="$NOMP_PATH"
check "  not installed: reported as a failure" "$([[ $out == *"[FAIL] multipass not found"* ]] && echo yes)"

# ---- doctor is read-only
doc "all good (read-only check)" 0 "$GOOD" ""
if grep -Eq '(^| )(apply|create|delete|patch|replace|edit|label|annotate|scale|set|cordon|drain|taint) ' "$FAKE_LOG"; then
	no "doctor issued a mutating kubectl command"
else
	ok "doctor only issues read-only kubectl commands"
fi

echo "doctor tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
