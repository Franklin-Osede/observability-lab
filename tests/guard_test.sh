#!/usr/bin/env bash
# Safety tests for scripts/lib/guard.sh (SPEC-001 AC-009).
# Uses a fake kubectl on PATH, so it never touches a real cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"

# Fake kubectl driven by env vars: FAKE_CONTEXTS, FAKE_SERVER, FAKE_NODES
# (lines "name providerID"). It also records every invocation.
cat >"$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_LOG"
args="$*"
case "$args" in
	"config get-contexts -o name") printf '%s\n' $FAKE_CONTEXTS ;;
	*".contexts[?"*) echo "lab-cluster" ;;
	*".clusters[?"*) echo "$FAKE_SERVER" ;;
	*"get nodes"*) [[ -n "${FAKE_FAIL_NODES:-}" ]] && exit 1; printf "%b" "$FAKE_NODES" ;;
	*) echo "fake kubectl: unexpected: $args" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WORK/bin/kubectl"
export PATH="$WORK/bin:$PATH" FAKE_LOG="$WORK/calls.log"

pass=0 failc=0
run_case() { # name expect(ok|refuse) env-file-content [VAR=value...]
	local name="$1" expect="$2" envc="$3"; shift 3
	local envf="$WORK/lab.env"
	if [[ "$envc" == "-" ]]; then rm -f "$envf"; else printf '%s\n' "$envc" >"$envf"; fi
	local out rc=0
	out="$(env FAKE_CONTEXTS="lab other" FAKE_SERVER="https://192.168.64.2:6443" \
		FAKE_NODES='cp \nw1 \nw2 \n' "$@" LAB_ENV_FILE="$envf" \
		bash -c "source '$ROOT/scripts/lib/guard.sh' && lab_guard" 2>&1)" || rc=$?
	if [[ "$expect" == ok && $rc -eq 0 ]] || [[ "$expect" == refuse && $rc -ne 0 ]]; then
		echo "PASS  $name"; pass=$((pass + 1))
	else
		echo "FAIL  $name (rc=$rc): $out"; failc=$((failc + 1))
	fi
}

GOOD='LAB_KUBE_CONTEXT=lab
LAB_EXPECTED_NODES="w2 cp w1"'

run_case "accepts the lab cluster"                  ok     "$GOOD"
run_case "accepts loopback API server"              ok     "$GOOD" FAKE_SERVER="https://127.0.0.1:6443"
run_case "accepts 10.x API server"                  ok     "$GOOD" FAKE_SERVER="https://10.1.2.3:6443"
run_case "accepts explicitly allowed hostname"      ok     "$GOOD
LAB_ALLOWED_API_HOST=lab.local" FAKE_SERVER="https://lab.local:6443"
run_case "refuses without lab.env"                  refuse "-"
run_case "refuses without LAB_KUBE_CONTEXT"         refuse 'LAB_EXPECTED_NODES="cp w1 w2"'
run_case "refuses without LAB_EXPECTED_NODES"       refuse 'LAB_KUBE_CONTEXT=lab'
run_case "refuses unknown context"                  refuse "$GOOD" FAKE_CONTEXTS="prod staging"
run_case "refuses public API server"                refuse "$GOOD" FAKE_SERVER="https://34.120.1.1:443"
run_case "refuses non-allowed hostname"             refuse "$GOOD" FAKE_SERVER="https://prod.example.com"
run_case "refuses 172.32 (outside RFC1918)"         refuse "$GOOD" FAKE_SERVER="https://172.32.0.1:6443"
run_case "refuses cloud providerID"                 refuse "$GOOD" FAKE_NODES='cp \nw1 aws:///eu-west-1a/i-0abc\nw2 \n'
run_case "refuses extra node"                       refuse "$GOOD" FAKE_NODES='cp \nw1 \nw2 \nw3 \n'
run_case "refuses missing node"                     refuse "$GOOD" FAKE_NODES='cp \nw1 \n'
run_case "refuses when node list fails"             refuse "$GOOD" FAKE_FAIL_NODES=1

# The guard must be read-only: no mutating verbs ever reach kubectl.
if grep -Eq '(^| )(apply|create|delete|patch|replace|edit|label|annotate|scale|set|cordon|drain|taint) ' "$FAKE_LOG"; then
	echo "FAIL  guard issued a mutating kubectl command:"; grep -E '(apply|create|delete|patch)' "$FAKE_LOG"; failc=$((failc + 1))
else
	echo "PASS  guard only issues read-only kubectl commands"; pass=$((pass + 1))
fi
# Every cluster call must pin the context explicitly.
if grep 'get nodes' "$FAKE_LOG" | grep -vq -- '--context lab'; then
	echo "FAIL  a cluster call did not pin --context"; failc=$((failc + 1))
else
	echo "PASS  cluster calls pin --context"; pass=$((pass + 1))
fi

echo "guard tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
