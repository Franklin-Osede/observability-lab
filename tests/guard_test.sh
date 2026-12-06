#!/usr/bin/env bash
# Safety tests for scripts/lib/guard.sh and scripts/lib/cluster-def.sh
# (SPEC-001 AC-001-9). Fake kubectl and multipass on PATH, so it never touches
# a real cluster or VM.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
lab_fixture "$WORK/root"
KC="$FIX_KUBECONFIG"

# Fake kubectl driven by env vars: FAKE_CONTEXTS, FAKE_SERVER, FAKE_NODES
# (lines "name providerID"). Fake multipass only records. Both log every call.
cat >"$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "kubectl $*" >>"$FAKE_LOG"
args="$*"
case "$args" in
	*" config get-contexts -o name") printf '%s\n' $FAKE_CONTEXTS; [[ -z "${FAKE_FAIL_CONTEXTS:-}" ]] ;;
	*".contexts[?"*) echo "lab-cluster"; [[ -z "${FAKE_FAIL_CTX_VIEW:-}" ]] ;;
	*".clusters[?"*) echo "$FAKE_SERVER"; [[ -z "${FAKE_FAIL_SRV_VIEW:-}" ]] ;;
	*" get nodes "*) [[ -n "${FAKE_FAIL_NODES:-}" ]] && exit 1; printf "%b" "$FAKE_NODES" ;;
	*) echo "fake kubectl: unexpected: $args" >&2; exit 1 ;;
esac
FAKE
cat >"$WORK/bin/multipass" <<'FAKE'
#!/usr/bin/env bash
echo "multipass $*" >>"$FAKE_LOG"
FAKE
chmod +x "$WORK/bin/kubectl" "$WORK/bin/multipass"
export PATH="$WORK/bin:$PATH" FAKE_LOG="$WORK/calls.log"
: >"$FAKE_LOG"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; failc=$((failc + 1)); }

# [MSG=text] run_case NAME EXPECT ENV-CONTENT [VAR=value...]
#   MSG, if set, must appear in the output: the case was refused by its own rule.
#   EXPECT: ok | refuse | refuse0 (refused with zero kubectl or multipass calls)
#   ENV-CONTENT "-" means no lab.env. Extra VAR=value are passed with env.
run_case() {
	local name="$1" expect="$2" envc="$3"; shift 3
	local envf="$WORK/lab.env" before after
	if [[ "$envc" == "-" ]]; then rm -f "$envf"; else printf '%s\n' "$envc" >"$envf"; fi
	before=$(wc -l <"$FAKE_LOG")
	local out rc=0
	out="$(env FAKE_CONTEXTS="lab other" FAKE_SERVER="https://192.168.64.2:6443" \
		FAKE_NODES='cp \nw1 \nw2 \n' "$@" LAB_ENV_FILE="$envf" \
		bash -c "source '$ROOT/scripts/lib/guard.sh' && lab_guard" 2>&1)" || rc=$?
	after=$(wc -l <"$FAKE_LOG")
	if [[ -n "${MSG:-}" && "$out" != *"$MSG"* ]]; then
		no "$name (expected message '$MSG'): $out"; return
	fi
	case "$expect" in
		ok) [[ $rc -eq 0 ]] && { ok "$name"; return; } ;;
		refuse) [[ $rc -ne 0 ]] && { ok "$name"; return; } ;;
		refuse0) [[ $rc -ne 0 && $before -eq $after ]] && { ok "$name"; return; } ;;
	esac
	no "$name (rc=$rc, calls=$((after - before))): $out"
}

# mkdef NAME CONTENT: a fixture root whose cluster definition is CONTENT.
mkdef() {
	mkdir -p "$WORK/defs/$1/cluster"
	printf '%s\n' "$2" >"$WORK/defs/$1/cluster/obs-cluster.env"
	echo "$WORK/defs/$1"
}
DEF_OK='OBS_CONTEXT=lab
OBS_CONTROL_PLANE=cp
OBS_WORKLOAD_NODE=w1
OBS_PLATFORM_NODE=w2'

GOOD="$FIX_ENV"
# env_with VAR=value: GOOD with one variable replaced (or removed if no "=").
env_with() {
	local var="${1%%=*}"
	grep -v "^$var=" <<<"$GOOD"
	[[ "$1" == *=* ]] && echo "$1"
	return 0
}

# ---- existing behaviour (adapted to the new fixture)
run_case "accepts the lab cluster"                  ok     "$GOOD"
run_case "accepts loopback API server"              ok     "$GOOD" FAKE_SERVER="https://127.0.0.1:6443"
run_case "accepts 10.x API server"                  ok     "$GOOD" FAKE_SERVER="https://10.1.2.3:6443"
run_case "accepts explicitly allowed hostname"      ok     "$GOOD
LAB_ALLOWED_API_HOST=lab.local" FAKE_SERVER="https://lab.local:6443"
MSG="no " run_case "refuses without lab.env"                  refuse0 "-"
MSG="LAB_KUBE_CONTEXT is not set" run_case "refuses without LAB_KUBE_CONTEXT"         refuse0 "$(env_with LAB_KUBE_CONTEXT)"
MSG="LAB_EXPECTED_NODES is not set" run_case "refuses without LAB_EXPECTED_NODES"       refuse0 "$(env_with LAB_EXPECTED_NODES)"
run_case "refuses unknown context"                  refuse "$GOOD" FAKE_CONTEXTS="prod staging"
run_case "refuses public API server"                refuse "$GOOD" FAKE_SERVER="https://34.120.1.1:443"
run_case "refuses non-allowed hostname"             refuse "$GOOD" FAKE_SERVER="https://prod.example.com"
run_case "refuses 172.32 (outside RFC1918)"         refuse "$GOOD" FAKE_SERVER="https://172.32.0.1:6443"
run_case "refuses cloud providerID"                 refuse "$GOOD" FAKE_NODES='cp \nw1 aws:///eu-west-1a/i-0abc\nw2 \n'
run_case "refuses extra node"                       refuse "$GOOD" FAKE_NODES='cp \nw1 \nw2 \nw3 \n'
run_case "refuses missing node"                     refuse "$GOOD" FAKE_NODES='cp \nw1 \n'
run_case "refuses when node list fails"             refuse "$GOOD" FAKE_FAIL_NODES=1
MSG="is not a private/loopback address" run_case "LAB_ALLOWED_API_HOST from the environment is ignored" refuse "$GOOD" \
	LAB_ALLOWED_API_HOST=lab.local FAKE_SERVER="https://lab.local:6443"

# ---- a failed config read stops the guard before any API call, even when
# it printed a plausible value (fakes print the good value, then exit 1)
api_calls() { grep -c ' get nodes ' "$FAKE_LOG" || true; }
for f in FAKE_FAIL_CONTEXTS:"cannot read contexts" FAKE_FAIL_CTX_VIEW:"cannot read the cluster of context" FAKE_FAIL_SRV_VIEW:"cannot read the API server"; do
	n0=$(api_calls)
	MSG="${f#*:}" run_case "config read fails (${f%%:*}), plausible output: refused" refuse "$GOOD" "${f%%:*}=1"
	if [[ $(api_calls) -eq $n0 ]]; then ok "  ${f%%:*}: zero API calls"; else no "  ${f%%:*}: the guard reached get nodes"; fi
done

# ---- stale configuration (AC-001-9 a-c, roles): refused before any call
OLD_FAKE=(FAKE_CONTEXTS="multipass-lab" FAKE_NODES='controlplane \nnode01 \nnode02 \n')
MSG="LAB_KUBE_CONTEXT='multipass-lab'" run_case "(a) complete old configuration with a working multipass-lab context" refuse0 "$FIX_OLD_ENV" "${OLD_FAKE[@]}"
MSG="LAB_EXPECTED_NODES=[controlplane node01 node02]" run_case "(b) obs context with the old node list"  refuse0 "$(env_with 'LAB_EXPECTED_NODES="controlplane node01 node02"')"
MSG="LAB_KUBE_CONTEXT='multipass-lab'" run_case "(c) old context with the obs node list"  refuse0 "$(env_with LAB_KUBE_CONTEXT=multipass-lab)" "${OLD_FAKE[@]}"
MSG="LAB_EXPECTED_NODES=[cp w1]" run_case "obs nodes, one name missing"             refuse0 "$(env_with 'LAB_EXPECTED_NODES="cp w1"')"
MSG="LAB_EXPECTED_NODES=[cp node01 w1 w2]" run_case "obs nodes plus an old name"              refuse0 "$(env_with 'LAB_EXPECTED_NODES="cp w1 w2 node01"')"
MSG="LAB_WORKLOAD_NODE='node01'" run_case "workload role node01, rest obs"          refuse0 "$(env_with LAB_WORKLOAD_NODE=node01)"
MSG="LAB_PLATFORM_NODE='node02'" run_case "platform role node02, rest obs"          refuse0 "$(env_with LAB_PLATFORM_NODE=node02)"
MSG="LAB_WORKLOAD_NODE='w2'" run_case "workload and platform roles swapped"     refuse0 "$(env_with LAB_WORKLOAD_NODE=w2 | grep -v '^LAB_PLATFORM_NODE=';echo LAB_PLATFORM_NODE=w1)"
MSG="LAB_WORKLOAD_NODE=''" run_case "workload role missing"                   refuse0 "$(env_with LAB_WORKLOAD_NODE)"
MSG="LAB_PLATFORM_NODE=''" run_case "platform role missing"                   refuse0 "$(env_with LAB_PLATFORM_NODE)"
MSG="LAB_WORKLOAD_NODE=''" run_case "workload role exported, missing in lab.env" refuse0 "$(env_with LAB_WORKLOAD_NODE)" LAB_WORKLOAD_NODE=w1

# ---- LAB_KUBECONFIG (AC-001-9 d)
mkdir -p "$WORK/kdir"
ln -s "$KC" "$WORK/root/link-ok"
ln -s "$WORK/root/absent" "$WORK/root/link-broken"
ln -s "$WORK/root/loop-b" "$WORK/root/loop-a"
ln -s "$WORK/root/loop-a" "$WORK/root/loop-b"
MSG="LAB_KUBECONFIG is not set" run_case "LAB_KUBECONFIG unset"                    refuse0 "$(env_with LAB_KUBECONFIG)"
MSG="LAB_KUBECONFIG is not set" run_case "LAB_KUBECONFIG only exported, not in lab.env" refuse0 "$(env_with LAB_KUBECONFIG)" LAB_KUBECONFIG="$KC"
MSG="is not an absolute path" run_case "LAB_KUBECONFIG relative"                 refuse0 "$(env_with LAB_KUBECONFIG=root/kubeconfig)"
MSG="does not resolve to a readable regular file" run_case "LAB_KUBECONFIG missing file"             refuse0 "$(env_with LAB_KUBECONFIG="$WORK/root/absent")"
MSG="does not resolve to a readable regular file" run_case "LAB_KUBECONFIG is a directory"           refuse0 "$(env_with LAB_KUBECONFIG="$WORK/kdir")"
MSG="does not resolve to a readable regular file" run_case "LAB_KUBECONFIG broken symlink"           refuse0 "$(env_with LAB_KUBECONFIG="$WORK/root/link-broken")"
# A chain of 21 links ending at the real file: resolution is bounded at 20
# hops, so the path is still a link and is refused (kubectl would otherwise
# follow it itself and the resolved path would not be the one in use).
prev="$KC"
for i in $(seq 1 21); do ln -s "$prev" "$WORK/root/chain-$i"; prev="$WORK/root/chain-$i"; done
MSG="does not resolve to a readable regular file" run_case "LAB_KUBECONFIG chain of 21 symlinks" refuse0 "$(env_with LAB_KUBECONFIG="$prev")"
MSG="does not resolve to a readable regular file" run_case "LAB_KUBECONFIG symlink loop"             refuse0 "$(env_with LAB_KUBECONFIG="$WORK/root/loop-a")"
: >"$WORK/link.log"
FAKE_LOG="$WORK/link.log" run_case "LAB_KUBECONFIG valid symlink: accepted" ok "$(env_with LAB_KUBECONFIG="$WORK/root/link-ok")"
if [[ -s "$WORK/link.log" ]] && ! grep -vq -- "^kubectl --kubeconfig $KC --context lab " "$WORK/link.log"; then
	ok "valid symlink: every call uses the resolved target, not the link"
else
	no "valid symlink: a call did not use the resolved target: $(cat "$WORK/link.log")"
fi
: >"$WORK/kenv.log"
FAKE_LOG="$WORK/kenv.log" run_case "exported KUBECONFIG pointing elsewhere: accepted" ok "$GOOD" KUBECONFIG="$WORK/elsewhere.yaml"
if [[ -s "$WORK/kenv.log" ]] && ! grep -vq -- "^kubectl --kubeconfig $KC --context lab " "$WORK/kenv.log"; then
	ok "exported KUBECONFIG: every call still pins --kubeconfig LAB_KUBECONFIG"
else
	no "exported KUBECONFIG: a call did not pin the lab kubeconfig: $(cat "$WORK/kenv.log")"
fi

# ---- cluster definition parser: refused before any call
MARK="$WORK/marker"
run_case "definition: comments and blank lines accepted" ok "$GOOD" LAB_ROOT="$(mkdef blank "# c

$DEF_OK

# end")"
MSG="missing or unreadable" run_case "definition: missing file"        refuse0 "$GOOD" LAB_ROOT="$WORK/defs/none"
MSG="unknown key OBS_EXTRA" run_case "definition: unknown key"         refuse0 "$GOOD" LAB_ROOT="$(mkdef unknown "$DEF_OK
OBS_EXTRA=x")"
MSG="duplicate key OBS_CONTEXT" run_case "definition: duplicate key"       refuse0 "$GOOD" LAB_ROOT="$(mkdef dup "$DEF_OK
OBS_CONTEXT=lab")"
MSG="missing key OBS_PLATFORM_NODE" run_case "definition: missing key"         refuse0 "$GOOD" LAB_ROOT="$(mkdef missing "$(grep -v PLATFORM <<<"$DEF_OK")")" LAB_PLATFORM_NODE=w2 OBS_PLATFORM_NODE=w2
MSG="is not KEY=value" run_case "definition: quoted value"        refuse0 "$GOOD" LAB_ROOT="$(mkdef quoted "${DEF_OK/OBS_CONTEXT=lab/OBS_CONTEXT=\"lab\"}")"
MSG="is not KEY=value" run_case "definition: command substitution" refuse0 "$GOOD" LAB_ROOT="$(mkdef subst "$DEF_OK
OBS_CONTEXT=\$(touch $MARK)")"
MSG="is not KEY=value" run_case "definition: backticks"           refuse0 "$GOOD" LAB_ROOT="$(mkdef bt "${DEF_OK/OBS_CONTEXT=lab/OBS_CONTEXT=\`touch $MARK\`}")"
MSG="is not KEY=value" run_case "definition: space in value"      refuse0 "$GOOD" LAB_ROOT="$(mkdef space "${DEF_OK/OBS_CONTEXT=lab/OBS_CONTEXT=lab x}")"
MSG="OBS_CONTEXT: not a valid name" run_case "definition: uppercase value"     refuse0 "$GOOD" LAB_ROOT="$(mkdef upper "${DEF_OK/OBS_CONTEXT=lab/OBS_CONTEXT=Lab}")"
MSG="is not KEY=value" run_case "definition: indented line"       refuse0 "$GOOD" LAB_ROOT="$(mkdef indent "${DEF_OK/OBS_CONTEXT=lab/ OBS_CONTEXT=lab}")"
MSG="is not KEY=value" run_case "definition: other line"          refuse0 "$GOOD" LAB_ROOT="$(mkdef other "$DEF_OK
export OBS_CONTEXT")"
MSG="three different names" run_case "definition: two roles same name" refuse0 "$(env_with LAB_PLATFORM_NODE=w1)" LAB_ROOT="$(mkdef same "${DEF_OK/OBS_PLATFORM_NODE=w2/OBS_PLATFORM_NODE=w1}")"
MSG="three different names" run_case "definition: control plane same as workload" refuse0 "$(env_with 'LAB_EXPECTED_NODES="w1 w1 w2"')" LAB_ROOT="$(mkdef samecp "${DEF_OK/OBS_CONTROL_PLANE=cp/OBS_CONTROL_PLANE=w1}")"
if [[ ! -e "$MARK" ]]; then ok "definition: no value was evaluated (marker absent)"; else no "definition: a value was evaluated"; fi

# ---- call log invariants over every case above
if grep -q '^multipass ' "$FAKE_LOG"; then no "the guard called multipass"; else ok "the guard never calls multipass"; fi
if grep -Eq '(^| )(apply|create|delete|patch|replace|edit|label|annotate|scale|set|cordon|drain|taint) ' "$FAKE_LOG"; then
	no "guard issued a mutating kubectl command: $(grep -E '(apply|create|delete|patch)' "$FAKE_LOG")"
else
	ok "guard only issues read-only kubectl commands"
fi
if [[ $(grep -c ' config ' "$FAKE_LOG") -gt 0 && $(grep -c ' get nodes ' "$FAKE_LOG") -gt 0 ]] &&
	! grep -vq -- "^kubectl --kubeconfig $KC --context lab " "$FAKE_LOG"; then
	ok "every call, config reads included, pins --kubeconfig LAB_KUBECONFIG and --context"
else
	no "a call did not pin --kubeconfig and --context: $(grep -v -- "^kubectl --kubeconfig $KC --context lab " "$FAKE_LOG" | head -3)"
fi

echo "guard tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
