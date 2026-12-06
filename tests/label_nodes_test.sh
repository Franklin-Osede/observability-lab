#!/usr/bin/env bash
# Tests for scripts/label-nodes.sh (SPEC-001 T6). Uses a fake kubectl that
# keeps node labels and resourceVersions in files, so it never touches a real
# cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
lab_fixture "$WORK/root"

# Fake kubectl. Per node N in $FAKE_STATE:
#   N.label  present = lab.io/pool key exists (content = value, may be empty)
#   N.rv     resourceVersion, bumped by every change
# Like the real kubectl: --resource-version must match or the call fails
# (conflict); without --overwrite an existing *different* value fails, the
# same value succeeds without change.
# Failure injection:
#   FAKE_GET_FAIL=<node>       reading that node fails
#   FAKE_DRYRUN_FAIL=<node>    server-side dry run for that node fails
#   FAKE_LABEL_FAIL=<node>     the real write for that node fails
#   FAKE_RACE=<node>=<value>   right after that node's dry run, "another
#                              process" sets the label and bumps the rv
cat >"$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >>"$FAKE_LOG"
args="$*"
node="" kv="" rv="" dry=""
prev=""
for a in "$@"; do
	[[ "$prev" == node ]] && node=$a
	case $a in
		lab.io/pool=* | lab.io/pool-) kv=$a ;;
		--resource-version=*) rv=${a#--resource-version=} ;;
		--dry-run=server) dry=1 ;;
	esac
	prev=$a
done
s="$FAKE_STATE/$node"
bump() { echo $(($(cat "$s.rv") + 1)) >"$s.rv"; }
case "$args" in
	*" config get-contexts -o name") echo lab ;;
	*".contexts[?"*) echo lab-cluster ;;
	*".clusters[?"*) echo "https://192.168.64.2:6443" ;;
	*"get nodes -o jsonpath"*) printf 'cp \nw1 \nw2 \n' ;;
	*" get node "*" -o json")
		[[ "$node" == "${FAKE_GET_FAIL:-}" ]] && exit 1
		labels='"kubernetes.io/hostname":"'"$node"'"'
		[[ -e "$s.label" ]] && labels+=',"lab.io/pool":"'"$(cat "$s.label")"'"'
		printf '{"metadata":{"name":"%s","resourceVersion":"%s","labels":{%s}}}\n' "$node" "$(cat "$s.rv")" "$labels" ;;
	*" label node "*)
		if [[ -n "$rv" && "$rv" != "$(cat "$s.rv")" ]]; then echo "conflict: object has been modified" >&2; exit 1; fi
		if [[ -n "$dry" ]]; then
			[[ "$node" == "${FAKE_DRYRUN_FAIL:-}" ]] && exit 1
			if [[ "${FAKE_RACE:-}" == "$node="* ]]; then printf '%s' "${FAKE_RACE#*=}" >"$s.label"; bump; fi
			exit 0
		fi
		[[ "$node" == "${FAKE_LABEL_FAIL:-}" ]] && exit 1
		if [[ "$kv" == "lab.io/pool-" ]]; then rm -f "$s.label"; bump; exit 0; fi
		val=${kv#lab.io/pool=}
		if [[ -e "$s.label" ]]; then
			[[ "$(cat "$s.label")" == "$val" ]] && exit 0     # same value: success, no change
			echo "already has a value, --overwrite is false" >&2; exit 1
		fi
		printf '%s' "$val" >"$s.label"; bump ;;
	*) echo "fake kubectl: unexpected: $args" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WORK/bin/kubectl"
export PATH="$WORK/bin:$PATH" FAKE_LOG="$WORK/calls.log" FAKE_STATE="$WORK/state"

GOOD="$FIX_ENV"
BAD_CONTEXT="${FIX_ENV/LAB_KUBE_CONTEXT=lab/LAB_KUBE_CONTEXT=other}"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
bad() { echo "FAIL  $1"; failc=$((failc + 1)); }

# setup W1 W2: initial lab.io/pool per node. "-" = key absent, anything else
# (including the empty string) = key present with that value.
setup() {
	rm -rf "$FAKE_STATE"; mkdir -p "$FAKE_STATE"; : >"$FAKE_LOG"
	local n v
	for n in w1 w2; do
		echo 100 >"$FAKE_STATE/$n.rv"
		if [[ $n == w1 ]]; then v=$1; else v=$2; fi
		[[ "$v" == "-" ]] || printf '%s' "$v" >"$FAKE_STATE/$n.label"
	done
}
lbl() { if [[ -e "$FAKE_STATE/$1.label" ]]; then printf '"%s"' "$(cat "$FAKE_STATE/$1.label")"; else printf -- -; fi; }
state() { echo "w1=$(lbl w1) w2=$(lbl w2)"; }
writes() { (grep ' label node ' "$FAKE_LOG" || true) | (grep -vc -- '--dry-run' || true); }
dryruns() { grep -c -- '--dry-run=server' "$FAKE_LOG" || true; }
# run env-file-content [args...]: sets $out and $rc; extra env via FAKE_* prefixes
run() {
	local envc="$1"; shift
	printf '%s\n' "$envc" >"$WORK/lab.env"
	rc=0
	out="$(LAB_ENV_FILE="$WORK/lab.env" bash "$ROOT/scripts/label-nodes.sh" "$@" 2>&1)" || rc=$?
}
expect() { # name description "yes" when the condition held
	if [[ "$3" == yes ]]; then ok "$1"; else bad "$1 ($2) rc=$rc state=[$(state)] out: $out"; fi
}

# ---------------------------------------------------------------- add mode
setup - -
run "$GOOD"
expect "adds both labels on an unlabelled lab" "rc 0, both set" \
	"$([[ $rc -eq 0 && "$(state)" == 'w1="workload" w2="platform"' && $out == *"added by this run: w1 w2"* ]] && echo yes)"
first_write=$( (grep -n ' label node ' "$FAKE_LOG" || true) | (grep -v -- '--dry-run' || true) | head -1 | cut -d: -f1)
last_dry=$( (grep -n -- '--dry-run=server' "$FAKE_LOG" || true) | tail -1 | cut -d: -f1)
expect "both dry runs happen before the first write" "order" \
	"$([[ $(dryruns) -eq 2 && -n $last_dry && -n $first_write && $last_dry -lt $first_write ]] && echo yes)"
expect "writes never use --overwrite" "no --overwrite" "$(! grep -q -- --overwrite "$FAKE_LOG" && echo yes)"
expect "every write and dry run is conditional on the resourceVersion read" "all 4 carry --resource-version=100" \
	"$([[ $(grep -c ' label node ' "$FAKE_LOG") -eq 4 && $(grep ' label node ' "$FAKE_LOG" | grep -c -- '--resource-version=100') -eq 4 ]] && echo yes)"

: >"$FAKE_LOG"
run "$GOOD"
expect "second run is a no-op (idempotent)" "rc 0, no writes, no dry runs" \
	"$([[ $rc -eq 0 && $(writes) -eq 0 && $(dryruns) -eq 0 && $out == *"added by this run: none"* ]] && echo yes)"

setup workload -
run "$GOOD"
expect "keeps a correct existing label, adds only the missing one" "only w2 written" \
	"$([[ $rc -eq 0 && $(writes) -eq 1 && "$(state)" == 'w1="workload" w2="platform"' && $out == *"added by this run: w2"* && $out == *"w1 already has lab.io/pool=workload: kept"* ]] && echo yes)"

setup - workload
run "$GOOD"
expect "wrong value on one node: stops before writing to either" "no writes, no dry runs" \
	"$([[ $rc -ne 0 && $(writes) -eq 0 && $(dryruns) -eq 0 && "$(state)" == 'w1=- w2="workload"' && $out == *"refusing to overwrite, nothing changed"* ]] && echo yes)"

setup platform -
run "$GOOD"
expect "wrong value on the first node: stops, second untouched" "no writes" \
	"$([[ $rc -ne 0 && $(writes) -eq 0 && "$(state)" == 'w1="platform" w2=-' ]] && echo yes)"

setup - ""
run "$GOOD"
expect "empty-valued label counts as existing: stops before writing" "no writes, no dry runs" \
	"$([[ $rc -ne 0 && $(writes) -eq 0 && $(dryruns) -eq 0 && "$(state)" == 'w1=- w2=""' && $out == *"w2 has lab.io/pool='', expected 'platform'"* ]] && echo yes)"

setup "" -
run "$GOOD"
expect "empty-valued label on the first node: stops, second untouched" "no writes" \
	"$([[ $rc -ne 0 && $(writes) -eq 0 && "$(state)" == 'w1="" w2=-' ]] && echo yes)"

setup - -
FAKE_GET_FAIL=w2 run "$GOOD"
expect "cannot read a node: nothing changed" "no writes" \
	"$([[ $rc -ne 0 && $(writes) -eq 0 && "$(state)" == 'w1=- w2=-' ]] && echo yes)"

setup - -
FAKE_DRYRUN_FAIL=w2 run "$GOOD"
expect "second dry run fails: no write to either node" "no writes" \
	"$([[ $rc -ne 0 && $(writes) -eq 0 && "$(state)" == 'w1=- w2=-' && $out == *"dry run failed for w2"* ]] && echo yes)"

setup - -
FAKE_LABEL_FAIL=w2 run "$GOOD"
expect "second write fails: reports the partial change" "w1 added, reported" \
	"$([[ $rc -ne 0 && "$(state)" == 'w1="workload" w2=-' && $out == *"FAILED to add w2"* && $out == *"added by this run: w1"* ]] && echo yes)"
expect "partial failure: undo covers only what this run added, via the guarded script" "--undo w1" \
	"$([[ $out == *"label-nodes.sh --undo w1"* && $out != *"--undo w1 w2"* && $out != *"lab.io/pool-"* ]] && echo yes)"

setup workload -
FAKE_LABEL_FAIL=w2 run "$GOOD"
expect "pre-existing correct label is never offered for undo" "nothing to undo" \
	"$([[ $rc -ne 0 && "$(state)" == 'w1="workload" w2=-' && $out == *"added by this run: none"* && $out == *"nothing to undo"* && $out != *"--undo"* ]] && echo yes)"

setup - -
FAKE_LABEL_FAIL=w1 run "$GOOD"
expect "first write fails: second is not attempted" "1 write attempt" \
	"$([[ $rc -ne 0 && $(writes) -eq 1 && "$(state)" == 'w1=- w2=-' && $out == *"nothing to undo"* ]] && echo yes)"

# Another process adds the same value between our read and our write. An
# unconditional write would succeed and the run would claim the label.
setup - -
FAKE_RACE=w2=platform run "$GOOD"
expect "concurrent same-value label: write rejected, not claimed as ours" "w2 not in added, not offered for undo" \
	"$([[ $rc -ne 0 && "$(state)" == 'w1="workload" w2="platform"' && $out == *"FAILED to add w2"* && $out == *"added by this run: w1"* && $out == *"--undo w1"* && $out != *"--undo w1 w2"* ]] && echo yes)"

setup - -
FAKE_RACE=w1=workload run "$GOOD"
expect "concurrent label on the first node: nothing claimed, nothing to undo" "added none" \
	"$([[ $rc -ne 0 && $(writes) -eq 1 && "$(state)" == 'w1="workload" w2=-' && $out == *"added by this run: none"* && $out == *"nothing to undo"* ]] && echo yes)"

setup - -
run "$BAD_CONTEXT"
expect "guard refusal: no node is read or labelled" "no node calls" \
	"$([[ $rc -ne 0 ]] && ! grep -Eq " (get|label) node " "$FAKE_LOG" && echo yes)"

setup - -
run "${FIX_ENV/LAB_PLATFORM_NODE=w2/LAB_PLATFORM_NODE=w1}"
expect "same workload and platform node: refused" "no label calls" \
	"$([[ $rc -ne 0 ]] && ! grep -q " label node " "$FAKE_LOG" && echo yes)"

setup - -
run "$(grep -v '^LAB_PLATFORM_NODE=' <<<"$FIX_ENV")"
expect "missing platform node in lab.env: refused" "no label calls" \
	"$([[ $rc -ne 0 ]] && ! grep -q " label node " "$FAKE_LOG" && echo yes)"

setup - -
run "$FIX_OLD_ENV"
expect "complete old configuration (multipass-lab, node01/node02): zero kubectl calls" "AC-001-9" \
	"$([[ $rc -ne 0 && ! -s "$FAKE_LOG" && $out == *"stale configuration"* ]] && echo yes)"

# AC-001-9 (b), (c), (d) from the make label-nodes entry point: zero calls.
mkdir -p "$WORK/kdir"
ln -s "$WORK/root/absent" "$WORK/root/link-broken"
no_kc="$(grep -v '^LAB_KUBECONFIG=' <<<"$FIX_ENV")"
for c in \
	"(b) obs context with the old node list|LAB_EXPECTED_NODES=[controlplane node01 node02]|${FIX_ENV/LAB_EXPECTED_NODES=\"cp w1 w2\"/LAB_EXPECTED_NODES=\"controlplane node01 node02\"}" \
	"(c) old context with the obs node list|LAB_KUBE_CONTEXT='multipass-lab'|${FIX_ENV/LAB_KUBE_CONTEXT=lab/LAB_KUBE_CONTEXT=multipass-lab}" \
	"(d) LAB_KUBECONFIG unset|LAB_KUBECONFIG is not set|$no_kc" \
	"(d) LAB_KUBECONFIG missing file|does not resolve to a readable regular file|$no_kc
LAB_KUBECONFIG=$WORK/root/absent" \
	"(d) LAB_KUBECONFIG is a directory|does not resolve to a readable regular file|$no_kc
LAB_KUBECONFIG=$WORK/kdir" \
	"(d) LAB_KUBECONFIG broken symlink|does not resolve to a readable regular file|$no_kc
LAB_KUBECONFIG=$WORK/root/link-broken"; do
	IFS='|' read -r cname cmsg cenv <<<"$c"
	cenv="${c#*|*|}"
	setup - -
	run "$cenv"
	expect "$cname: refused with zero kubectl calls" "AC-001-9" \
		"$([[ $rc -ne 0 && ! -s "$FAKE_LOG" && $out == *"$cmsg"* ]] && echo yes)"
done

setup - -
run "${FIX_ENV/LAB_WORKLOAD_NODE=w1/LAB_WORKLOAD_NODE=node01}"
expect "workload role node01 with the rest of the obs configuration: zero kubectl calls" "role check" \
	"$([[ $rc -ne 0 && ! -s "$FAKE_LOG" ]] && echo yes)"

# ---------------------------------------------------------------- undo mode
setup - -
FAKE_LABEL_FAIL=w2 run "$GOOD"
undo_line=$(grep -- '--undo' <<<"$out" || true)
read -ra undo_nodes <<<"${undo_line#*--undo}"
: >"$FAKE_LOG"
run "$GOOD" --undo "${undo_nodes[@]}"
expect "printed undo command restores the pre-run state" "w1 removed, w2 untouched" \
	"$([[ $rc -eq 0 && "${undo_nodes[*]}" == w1 && "$(state)" == 'w1=- w2=-' ]] && echo yes)"
expect "undo is conditional on the resourceVersion it read" "--resource-version on removal" \
	"$(grep ' label node w1 lab.io/pool- ' "$FAKE_LOG" | grep -q -- '--resource-version=' && echo yes)"

setup workload platform
run "$BAD_CONTEXT" --undo w1
expect "undo runs the guard: refusal means no node call" "no node calls" \
	"$([[ $rc -ne 0 && "$(state)" == 'w1="workload" w2="platform"' ]] && ! grep -Eq " (get|label) node " "$FAKE_LOG" && echo yes)"

setup workload platform
run "$GOOD" --undo cp
expect "undo refuses a node that is not a role node" "no label calls" \
	"$([[ $rc -ne 0 ]] && ! grep -q " label node " "$FAKE_LOG" && echo yes)"

setup workload ""
run "$GOOD" --undo w1 w2
expect "undo validates all nodes before removing any" "w2 mismatch: w1 kept" \
	"$([[ $rc -ne 0 && "$(state)" == 'w1="workload" w2=""' && $out == *"refusing to remove, nothing changed"* ]] && ! grep -q " label node " "$FAKE_LOG" && echo yes)"

setup - platform
run "$GOOD" --undo w1
expect "undo with no label present: nothing removed" "rc 0, no writes" \
	"$([[ $rc -eq 0 && $(writes) -eq 0 && "$(state)" == 'w1=- w2="platform"' && $out == *"nothing to remove"* ]] && echo yes)"

# ---------------------------------------------------------------- invariants
setup - -
run "$GOOD"
expect "every node call pins --context" "context pinned" \
	"$(! grep -E " (get|label) node " "$FAKE_LOG" | grep -vq -- "--context lab " && echo yes)"
expect "every kubectl call pins --kubeconfig and --context" "AC-001-9" \
	"$([[ -s "$FAKE_LOG" ]] && ! grep -vq -- "^$FIX_PIN " "$FAKE_LOG" && echo yes)"
expect "add mode never removes or annotates labels" "no removal" \
	"$(! grep -Eq "lab\.io/pool-|annotate|delete" "$FAKE_LOG" && echo yes)"

echo "label-nodes tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
