#!/usr/bin/env bash
# Tests for scripts/cluster/vms.sh and lab_guard_bootstrap create|delete
# (SPEC-001 T10a: FR-008, FR-010, FR-012; AC-001-11, AC-001-13, AC-001-15).
# Stateful fake multipass on a closed PATH: the real multipass is unreachable.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
# shellcheck source=tests/lib/pins_fixture.sh
source "$ROOT/tests/lib/pins_fixture.sh"
lab_fixture "$WORK/root"
pins_fixture

# Fake multipass. One directory per VM under $FAKE_MP with files: state,
# cpus, mem, disk (bytes), ip, ci (cloud-init status), marker (content, may be
# absent), userdata (copy of the cloud-init file given to launch).
# Failure injection (value = VM name unless noted):
#   FAKE_LIST_FAIL=1  FAKE_LIST_RAW=<json>  FAKE_LAUNCH_FAIL  FAKE_LAUNCH_EXIT_AFTER
#   FAKE_CI_FAIL (cloud-init error, no marker)  FAKE_WRONG_SIZE  FAKE_PUBLIC_IP
#   FAKE_EXEC_FAIL (marker read fails)  FAKE_DELETE_FAIL=1
#   FAKE_MARKER_WRONG (cloud-init done, marker of another installation)
#   FAKE_CI_RC (cloud-init prints "status: done" but exec exits 1)
#   FAKE_RACE="<n>:<action>:<vm>" at the n-th list: action foreign|own|stop|remove
cat >"$WORK/bin/multipass" <<'FAKE'
#!/usr/bin/env bash
echo "multipass $*" >>"$FAKE_LOG"
M=$FAKE_MP
race() {
	local n; n=$(($(cat "$M/.lists" 2>/dev/null || echo 0) + 1)); echo "$n" >"$M/.lists"
	[[ -n "${FAKE_RACE:-}" ]] || return 0
	IFS=: read -r at action vm <<<"$FAKE_RACE"
	[[ "$n" == "$at" ]] || return 0
	case $action in
		foreign) mkdir -p "$M/$vm"; echo Running >"$M/$vm/state"; echo done >"$M/$vm/ci"; echo "obs-lab $vm intruder" >"$M/$vm/marker"
			echo 2 >"$M/$vm/cpus"; echo 4080218931 >"$M/$vm/mem"; echo 20401094656 >"$M/$vm/disk"; echo 192.168.64.99 >"$M/$vm/ip" ;;
		own) mkdir -p "$M/$vm"; echo Running >"$M/$vm/state"; echo done >"$M/$vm/ci"
			echo "obs-lab $vm $(cat "$OBS_LAB_STATE_DIR/install-token")" >"$M/$vm/marker"
			echo 2 >"$M/$vm/cpus"; echo 4080218931 >"$M/$vm/mem"; echo 20830474240 >"$M/$vm/disk"; echo 192.168.64.98 >"$M/$vm/ip" ;;
		stop) echo Stopped >"$M/$vm/state" ;;
		remove) rm -rf "${M:?}/$vm" ;;
	esac
}
case $1 in
list)
	race
	[[ -n "${FAKE_LIST_FAIL:-}" ]] && exit 1
	[[ -n "${FAKE_LIST_RAW:-}" ]] && { printf '%s\n' "$FAKE_LIST_RAW"; exit 0; }
	items=""
	for d in "$M"/*/; do
		[[ -d $d ]] || continue
		n=$(basename "$d"); [[ -n "$items" ]] && items+=","
		items+="{\"name\":\"$n\",\"state\":\"$(cat "$d/state")\",\"ipv4\":[\"$(cat "$d/ip" 2>/dev/null)\"],\"release\":\"24.04 LTS\"}"
	done
	printf '{"list":[%s]}\n' "$items" ;;
info)
	d=$M/$2; [[ -d $d ]] || exit 2
	printf '{"errors":[],"info":{"%s":{"state":"%s","cpu_count":"%s","memory":{"total":%s,"used":1},"disks":{"sda1":{"total":"%s","used":"1"}},"ipv4":["%s"]}}}\n' \
		"$2" "$(cat "$d/state")" "$(cat "$d/cpus")" "$(cat "$d/mem")" "$(cat "$d/disk")" "$(cat "$d/ip")" ;;
launch)
	shift; img=$1; shift; name="" cpus="" mem="" disk="" ci=""
	while (($#)); do
		case $1 in --name) name=$2 ;; --cpus) cpus=$2 ;; --memory) mem=$2 ;; --disk) disk=$2 ;; --cloud-init) ci=$2 ;; esac
		shift 2
	done
	[[ $img == file://* && -f ${img#file://} ]] || exit 1
	[[ "$name" == "${FAKE_LAUNCH_FAIL:-}" ]] && exit 1
	d=$M/$name; mkdir -p "$d"; echo Running >"$d/state"
	[[ "$name" == "${FAKE_WRONG_SIZE:-}" ]] && cpus=1
	echo "$cpus" >"$d/cpus"
	echo $(( ${mem%G} * 1073741824 * 95 / 100 )) >"$d/mem"
	echo $(( ${disk%G} * 1073741824 * 97 / 100 )) >"$d/disk"
	if [[ "$name" == "${FAKE_PUBLIC_IP:-}" ]]; then echo 34.1.2.3 >"$d/ip"; else echo "192.168.64.$((10 + $(ls "$M" | wc -l)))" >"$d/ip"; fi
	cp "$ci" "$d/userdata"
	if [[ "$name" == "${FAKE_CI_FAIL:-}" ]]; then echo error >"$d/ci"
	else
		echo done >"$d/ci"
		awk '/path: \/etc\/obs-lab\/install-id/ {f=1} f && /content: \|/ {getline; sub(/^ +/, ""); print; exit}' "$ci" >"$d/marker"
		[[ "$name" == "${FAKE_MARKER_WRONG:-}" ]] && echo "obs-lab $name not-this-installation" >"$d/marker"
	fi
	[[ "$name" == "${FAKE_LAUNCH_EXIT_AFTER:-}" ]] && exit 1
	exit 0 ;;
exec)
	n=$2; d=$M/$n; shift 3
	[[ -d $d && $(cat "$d/state") == Running ]] || exit 2
	if [[ $1 == sudo && $2 == sh ]]; then
		[[ "$n" == "${FAKE_EXEC_FAIL:-}" ]] && exit 255
		[[ -f $d/marker ]] || exit 3
		echo "$(shasum -a 256 "$d/marker" | awk '{print $1}')  /etc/obs-lab/install-id"; exit 0
	fi
	case "$*" in
		"timeout 900 cloud-init status --wait" | "cloud-init status")
			[[ "$n" == "${FAKE_CI_RC:-}" ]] && { echo "status: done"; exit 1; }
			echo "status: $(cat "$d/ci")"
			# Like cloud-init: --wait exits 0 only when done; a plain status
			# exits 0 while running and 1 only on error.
			if [[ $* == *--wait ]]; then [[ $(cat "$d/ci") == done ]]; else [[ $(cat "$d/ci") != error ]]; fi ;;
		*) echo "fake multipass: unexpected exec: $*" >&2; exit 1 ;;
	esac ;;
delete)
	[[ $2 == --purge ]] || exit 1
	shift 2
	[[ -n "${FAKE_DELETE_FAIL:-}" ]] && exit 1
	for n in "$@"; do rm -rf "${M:?}/$n"; done
	[[ -n "${FAKE_DELETE_EXTRA:-}" ]] && rm -rf "${M:?}/$FAKE_DELETE_EXTRA"
	exit 0 ;;
*) echo "fake multipass: unexpected: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WORK/bin/multipass"
for t in jq bash; do ln -s "$(command -v "$t")" "$WORK/bin/$t"; done
SAFE_PATH="$WORK/bin:/usr/bin:/bin"
export FAKE_LOG="$WORK/calls.log" FAKE_MP="$WORK/mp" OBS_LAB_STATE_DIR="$WORK/state"
ALL_OUT="$WORK/all-output.txt"
: >"$ALL_OUT"; : >"$WORK/all-calls.log"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; failc=$((failc + 1)); }
check() { if [[ "$2" == yes ]]; then ok "$1"; else no "$1 (rc=$rc): $out"; fi; }

if [[ "$(PATH="$SAFE_PATH" command -v multipass)" == "$WORK/bin/multipass" ]]; then ok "closed PATH: only the fake multipass is reachable"
else no "closed PATH"; exit 1; fi

# ---- helpers
other_vms() { local n; for n in controlplane node01 node02 other-vm; do mkdir -p "$FAKE_MP/$n"; echo Running >"$FAKE_MP/$n/state"; echo 192.168.252.9 >"$FAKE_MP/$n/ip"; done; }
reset() {
	if [[ -f "$OBS_LAB_STATE_DIR/install-token" ]]; then cat "$OBS_LAB_STATE_DIR/install-token" >>"$WORK/tokens"; echo >>"$WORK/tokens"; fi
	rm -rf "$FAKE_MP" "$OBS_LAB_STATE_DIR"; mkdir -p "$FAKE_MP"; other_vms; : >"$FAKE_LOG"
}
token() { cat "$OBS_LAB_STATE_DIR/install-token"; }
make_token() { mkdir -p "$OBS_LAB_STATE_DIR"; (umask 077; printf '%064d' 42 | tr 0 a >"$OBS_LAB_STATE_DIR/install-token"); }
# mkvm NAME MARKER(own|other-name|foreign|none) [STATE]: a VM with pinned sizes.
mkvm() {
	local n=$1 d="$FAKE_MP/$1" g=4 disk=20
	[[ $n == w1 ]] && { g=3; disk=15; }
	mkdir -p "$d"; echo "${3:-Running}" >"$d/state"; echo "done" >"$d/ci"; echo 2 >"$d/cpus"
	echo $((g * 1073741824 * 95 / 100)) >"$d/mem"; echo $((disk * 1073741824 * 97 / 100)) >"$d/disk"
	echo "192.168.64.$((20 + ${#n}))" >"$d/ip"
	case $2 in
		own) echo "obs-lab $n $(token)" >"$d/marker" ;;
		foreign) echo "obs-lab $n someone-else" >"$d/marker" ;;
		none) ;;
		*) echo "obs-lab $2 $(token)" >"$d/marker" ;;
	esac
}
ENVF="$WORK/lab.env"
printf '%s\n' "$FIX_ENV" >"$ENVF"
run() { # [env VAR=..] -- args ; stdin from $STDIN (default empty)
	rc=0
	out="$(env PATH="$SAFE_PATH" LAB_ENV_FILE="$ENVF" TMPDIR="$WORK/tmp" "$@" <<<"${STDIN:-}" 2>&1)" || rc=$?
	printf '%s\n' "$out" >>"$ALL_OUT"; cat "$FAKE_LOG" >>"$WORK/all-calls.log"
}
vms() { run bash "$ROOT/scripts/cluster/vms.sh" "$@"; }
mkdir -p "$WORK/tmp"
mutating() { grep -cE '^multipass (launch|delete)' "$FAKE_LOG" || true; }
launched() { sed -nE 's/^multipass launch .* --name ([^ ]+) .*/\1/p' "$FAKE_LOG" | xargs; }
calls() { wc -l <"$FAKE_LOG" | tr -d ' '; }

# ---------------------------------------------------------------- create
reset; vms create
check "fresh create: three launches in order, verified" "$([[ $rc -eq 0 && "$(launched)" == "cp w1 w2" && $out == *"OK: cp w1 w2 created"* ]] && echo yes)"
IMG="$(sed -n 's/^OBS_IMAGE_SHA256=//p' "$PIN_DEF")"
check "  launch uses the pinned image file and the pinned sizes" \
	"$(grep -q "^multipass launch file://$LAB_ROOT/bin/cache/$IMG/ubuntu-24.04-server-cloudimg-arm64.img --name w1 --cpus 2 --memory 3G --disk 15G --cloud-init " "$FAKE_LOG" &&
		grep -q -- "--name cp --cpus 2 --memory 4G --disk 20G" "$FAKE_LOG" && grep -q -- "--name w2 --cpus 2 --memory 4G --disk 20G" "$FAKE_LOG" && echo yes)"
check "  install token created once, mode 0600" "$([[ -n "$(find "$OBS_LAB_STATE_DIR/install-token" -perm 600)" && "$(token)" =~ ^[0-9a-f]{64}$ ]] && echo yes)"
check "  intent entries written before each launch" "$([[ $(grep -c ' launch ' "$OBS_LAB_STATE_DIR/intents.log") -eq 3 ]] && echo yes)"
# shellcheck disable=SC2016 # the template text is matched literally
check "  cloud-init: name-bound marker, 0600, timers disabled, kernel held, no upgrades" \
	"$(U="$FAKE_MP/w1/userdata"; grep -qx "      obs-lab w1 $(token)" "$U" && grep -q "permissions: '0600'" "$U" && grep -q 'apt-daily-upgrade.timer' "$U" &&
		grep -q 'apt-mark hold "linux-image-$(uname -r)"' "$U" && grep -q '^package_upgrade: false' "$U" && echo yes)"
# shellcheck disable=SC2016 # the template text is matched literally
check "  cloud-init: the metapackage loop names exactly the six kernel metapackages (generic and virtual)" \
	"$(U="$FAKE_MP/w1/userdata"; l="$(grep -F 'apt-mark hold "linux-image-$(uname -r)"' "$U")"; loop="$(printf '%s' "$l" | sed -n 's/.*for p in \([^;]*\); do.*/\1/p')"
		ok=yes; for p in linux-image-generic linux-generic linux-headers-generic linux-image-virtual linux-virtual linux-headers-virtual; do [[ " $loop " == *" $p "* ]] || ok=""; done
		[[ -n $ok && $(wc -w <<<"$loop" | tr -d ' ') == 6 ]] && echo yes)"
# The hold command of the rendered user data, run by sh with fake uname,
# dpkg-query, dpkg and apt-mark. dpkg states: linux-image-generic removed with
# its configuration files kept (config-files; dpkg -s still exits 0 for it, as
# the real one does), linux-generic unknown, the other four installed.
CIB="$WORK/ci-bin"; mkdir -p "$CIB"
cat >"$CIB/uname" <<'FAKE'
#!/bin/sh
[ "$1" = -r ] && echo 6.8.0-147-generic
FAKE
cat >"$CIB/apt-mark" <<'FAKE'
#!/bin/sh
echo "apt-mark $*" >>"$CI_LOG"
FAKE
cat >"$CIB/dpkg-query" <<'FAKE'
#!/bin/sh
# usage here: dpkg-query -W -f=<format> <package>
[ "$1" = -W ] || exit 2
case $3 in
	linux-image-generic) word=config-files; full="deinstall ok config-files" ;;
	linux-headers-generic | linux-image-virtual | linux-virtual | linux-headers-virtual) word=installed; full="install ok installed" ;;
	*) echo "dpkg-query: no packages found matching $3" >&2; exit 1 ;;
esac
case $2 in
	'-f=${db:Status-Status}') printf '%s' "$word" ;;
	'-f=${Status}') printf '%s' "$full" ;;
	*) exit 2 ;;
esac
FAKE
cat >"$CIB/dpkg" <<'FAKE'
#!/bin/sh
# dpkg -s exits 0 for every package dpkg knows, config-files included.
[ "$1" = -s ] || exit 2
case $2 in linux-image-generic | linux-headers-generic | linux-image-virtual | linux-virtual | linux-headers-virtual) exit 0 ;; esac
exit 1
FAKE
chmod +x "$CIB"/*
CI_LOG="$WORK/ci-holds.log"; : >"$CI_LOG"
ci_cmd="$(sed -n "s/^  - \[sh, -c, '\(.*\)'\]\$/\1/p" "$FAKE_MP/w1/userdata")"
ci_cmd="${ci_cmd//\'\'/\'}"
ci_rc=0; CI_LOG="$CI_LOG" PATH="$CIB:/usr/bin:/bin" sh -c "$ci_cmd" >/dev/null 2>&1 || ci_rc=$?
ci_want="apt-mark hold linux-image-6.8.0-147-generic linux-modules-6.8.0-147-generic
apt-mark hold linux-headers-generic
apt-mark hold linux-image-virtual
apt-mark hold linux-virtual
apt-mark hold linux-headers-virtual"
check "  cloud-init hold command run: running kernel and the four installed metapackages held, exit 0" \
	"$([[ -n $ci_cmd && $ci_rc -eq 0 && "$(cat "$CI_LOG")" == "$ci_want" ]] && echo yes)"
check "  cloud-init hold command run: config-files linux-image-generic and unknown linux-generic not held" \
	"$([[ -n $ci_cmd && -s $CI_LOG ]] && ! grep -Eq 'hold linux-(image-)?generic$' "$CI_LOG" && echo yes)"
check "  rendered cloud-init files removed, lock released" "$([[ -z "$(ls -A "$WORK/tmp")" && ! -e "$OBS_LAB_STATE_DIR/lock" ]] && echo yes)"
: >"$FAKE_LOG"; vms create
check "repeated create on a healthy state: zero mutating calls" "$([[ $rc -eq 0 && $(mutating) -eq 0 && $out == *"nothing to do"* ]] && echo yes)"
vms status
check "status on a healthy state: exit 0, three owned and healthy" "$([[ $rc -eq 0 && $(grep -c 'owned, healthy' <<<"$out") -eq 3 ]] && echo yes)"

# Bootstrap identity without a kubeconfig file (blocking 1 of the review).
reset
printf '%s\n' "$(grep -v '^LAB_KUBECONFIG=' <<<"$FIX_ENV")" "LAB_KUBECONFIG=$WORK/not-yet-published.yaml" >"$ENVF"
vms create
check "create works before the kubeconfig exists (target identity only)" "$([[ $rc -eq 0 && "$(launched)" == "cp w1 w2" ]] && echo yes)"
printf '%s\n' "$FIX_ENV" >"$ENVF"

# ---- refusals before any multipass call
for c in create status "delete-own w1"; do
	reset; printf '%s\n' "$FIX_OLD_ENV" >"$ENVF"
	# shellcheck disable=SC2086 # c holds a subcommand and its arguments
	STDIN="delete w1" vms $c
	check "break-fix lab.env, $c: zero multipass calls, no state directory created" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"stale configuration"* && ! -e "$OBS_LAB_STATE_DIR" ]] && echo yes)"
done
printf '%s\n' "$FIX_ENV" >"$ENVF"
cp "$PIN_DEF" "$WORK/def.good"
reset; pins_set OBS_KERNEL; vms create
check "create with a pin missing: zero multipass calls, no install token created" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"missing key OBS_KERNEL"* && ! -e "$OBS_LAB_STATE_DIR/install-token" ]] && echo yes)"
cp "$WORK/def.good" "$PIN_DEF"
reset; f="$(ls "$LAB_ROOT"/bin/cache/*/ubuntu-24.04-server-cloudimg-arm64.img)"; mv "$f" "$f.away"; vms create
check "create with the cached image missing: zero multipass calls" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"OBS_IMAGE: cached file missing"* ]] && echo yes)"
mv "$f.away" "$f"
reset; f="$(ls "$LAB_ROOT"/bin/cache/*/kubelet_1.37.2-1.1_arm64.deb)"; mv "$f" "$f.away"; vms create
check "create with a cached Kubernetes package missing (A4): zero multipass calls" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"OBS_PKG_KUBELET: cached file missing"* ]] && echo yes)"
mv "$f.away" "$f"
reset; mkdir -p "$OBS_LAB_STATE_DIR/lock"; echo other-run >"$OBS_LAB_STATE_DIR/lock/run-id"; vms create
check "leftover lock: refused, zero calls, lock kept, run ID shown" \
	"$([[ $rc -ne 0 && $(calls) -eq 0 && -d "$OBS_LAB_STATE_DIR/lock" && $out == *"run other-run"* ]] && echo yes)"
reset; mkdir -p "$OBS_LAB_STATE_DIR/lock"; echo other-run >"$OBS_LAB_STATE_DIR/lock/run-id"; STDIN="delete w1" vms delete-own w1
check "leftover lock blocks delete-own too" "$([[ $rc -ne 0 && $(calls) -eq 0 && -d "$OBS_LAB_STATE_DIR/lock" ]] && echo yes)"

# ---- inventory
reset; FAKE_LIST_FAIL=1 vms create
check "inventory fails: failure, not 'absent'; zero mutating calls" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"treated as a failure, not as absent"* ]] && echo yes)"
for raw in '{"list":[{"name":"w1","state":"Running"}]} {"list":[]}' '{"list":null}' '{"list":{}}' '{"list":[{"state":"Running"}]}' '{"list":[{"name":"cp","state":"Running"},{"name":"cp","state":"Stopped"}]}' 'not json' \
	'{"list":[{"name":"w1","state":""}]}' '{"list":[{"name":"","state":"Running"}]}'; do
	reset; FAKE_LIST_RAW="$raw" vms create
	check "inventory $raw: failure, zero mutating calls" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"not a valid list"* ]] && echo yes)"
done

# ---- classification of existing VMs
reset; make_token; mkvm w1 foreign; vms create
check "foreign VM named w1: refused before any launch, named" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"w1 is foreign"* ]] && echo yes)"
reset; make_token; mkvm w1 cp; vms create
check "w1 carrying cp's marker (copied disk): foreign" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"w1 is foreign"* ]] && echo yes)"
reset; make_token; mkvm w1 own; FAKE_EXEC_FAIL=w1 vms create
check "marker read fails: unverifiable, not unmarked; zero mutating calls" \
	"$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"w1 ownership cannot be verified: marker read failed"* && $out != *"no installation marker"* ]] && echo yes)"
reset; make_token; mkvm w2 own Stopped; vms create
check "stopped VM: refused, ownership not verified, no start command printed" \
	"$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"w2 is not running"* && $out != *"multipass start"* ]] && echo yes)"
reset; make_token; mkvm cp none; vms create
check "unmarked VM without an intent entry: refused, says no intent exists" \
	"$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"no intent entry exists"* && $out == *"multipass delete --purge cp"* ]] && echo yes)"
reset; make_token; mkvm cp own; echo 1 >"$FAKE_MP/cp/cpus"; vms create
check "owned VM with a wrong size on a retry: not healthy, nothing launched" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"cp is owned, not healthy: cpus 1"* ]] && echo yes)"
reset; make_token; mkvm cp own; echo running >"$FAKE_MP/cp/ci"; vms create
check "owned VM with cloud-init not done on a retry: not healthy, nothing launched" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"cloud-init not done"* ]] && echo yes)"
reset; make_token; mkvm cp own; FAKE_CI_RC="cp" vms create
check "owned VM, cloud-init says done but exec exits 1 on a retry: not healthy, nothing launched" \
	"$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"cp is owned, not healthy: cloud-init not done (exit 1"* ]] && echo yes)"
reset; make_token; mkvm cp own; vms create
check "owned healthy cp: only w1 and w2 launched" "$([[ $rc -eq 0 && "$(launched)" == "w1 w2" ]] && echo yes)"

# ---- create with names (T13a): only those are launched
reset; vms create w1
check "create w1: only w1 launched and verified; cp and w2 stay absent" \
	"$([[ $rc -eq 0 && "$(launched)" == w1 && $out == *"OK: w1 created"* && ! -e $FAKE_MP/cp && ! -e $FAKE_MP/w2 ]] && echo yes)"
check "  one intent entry, for w1" "$([[ "$(awk '{print $3, $4}' "$OBS_LAB_STATE_DIR/intents.log")" == "launch w1" ]] && echo yes)"
: >"$FAKE_LOG"; vms create w1
check "  repeated: zero mutating calls, says w1 is owned and healthy" "$([[ $rc -eq 0 && $(mutating) -eq 0 && $out == *"owned and healthy: w1: nothing to do"* ]] && echo yes)"
reset; vms create "cp w1"
check "create: two names in one argument refused before calls or state creation" 	"$([[ $rc -ne 0 && $(calls) -eq 0 && ! -e "$OBS_LAB_STATE_DIR" ]] && echo yes)"
reset; vms create w2 cp
check "create w2 cp: those two, in the fixed order" "$([[ $rc -eq 0 && "$(launched)" == "cp w2" && ! -e $FAKE_MP/w1 ]] && echo yes)"
for c in "node01|'node01' is not one of" "w1 node01|'node01' is not one of" "w1 w1|named twice" "|'' is not one of"; do
	read -ra names <<<"${c%%|*}"; ((${#names[@]} > 0)) || names=("")
	reset; vms create "${names[@]}"
	check "create '${c%%|*}': refused, zero multipass calls, no state directory" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"${c#*|}"* && ! -e "$OBS_LAB_STATE_DIR" ]] && echo yes)"
done
for c in "foreign Running|cp is foreign" "none Running|cp has no installation marker" "own Stopped|cp is not running"; do
	read -r marker state <<<"${c%%|*}"
	reset; make_token; mkvm cp "$marker" "$state"; vms create w1
	check "create w1 while cp is unusable ($marker, $state): refused, nothing launched" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"${c#*|}"* ]] && echo yes)"
done
reset; make_token; mkvm cp own; echo 1 >"$FAKE_MP/cp/cpus"; vms create w1
check "create w1 while cp is owned but not healthy: refused, nothing launched" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"cp is owned, not healthy"* ]] && echo yes)"
reset; FAKE_RACE="2:own:w1" vms create w1
check "create w1, w1 appears before its launch: not launched over it" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"w1 not launched"* ]] && echo yes)"

# ---- launch outcomes
reset; FAKE_CI_RC=w1 vms create
check "launch: cloud-init says done but exec exits 1: fails naming w1, w2 not launched" \
	"$([[ $rc -ne 0 && "$(launched)" == "cp w1" && $out == *"w1: launched (exit 0) but not healthy: cloud-init not done (exit 1"* ]] && echo yes)"
reset; FAKE_CI_FAIL=w1 vms create
check "launch succeeded, marker missing: fails naming w1, w2 not launched" \
	"$([[ $rc -ne 0 && "$(launched)" == "cp w1" && $out == *"w1: launched"* && $out == *"no installation marker"* ]] && echo yes)"
: >"$FAKE_LOG"; vms create
check "  retry: refuses adoption, zero mutating calls, intent entry reported, manual resolution printed" \
	"$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"an intent entry exists"* && $out == *"This tool takes neither action"* ]] && echo yes)"
: >"$FAKE_LOG"; STDIN="delete w1" vms delete-own w1
check "  retry: delete-own of the unmarked VM refused, zero mutating calls" "$([[ $rc -ne 0 && $(mutating) -eq 0 ]] && echo yes)"
reset; FAKE_LAUNCH_FAIL="cp" vms create
check "launch fails before creating the VM: stops, nothing more launched" "$([[ $rc -ne 0 && "$(launched)" == "cp" && $out == *"VM not created"* ]] && echo yes)"
reset; FAKE_WRONG_SIZE="cp" vms create
check "wrong effective size after launch: fails naming cp, no further launch" "$([[ $rc -ne 0 && "$(launched)" == "cp" && $out == *"cpus 1, expected 2"* ]] && echo yes)"
reset; FAKE_PUBLIC_IP=w2 vms create
check "public IPv4 after launch: fails naming w2" "$([[ $rc -ne 0 && $out == *"w2: launched"* && $out == *"is not private"* ]] && echo yes)"
reset; FAKE_LAUNCH_EXIT_AFTER="cp" vms create
check "launch exits non-zero but the VM is healthy: still a failure, nothing more launched" "$([[ $rc -ne 0 && "$(launched)" == "cp" ]] && echo yes)"
reset; FAKE_MARKER_WRONG=w1 vms create
check "launched VM healthy but with another installation's marker: fails naming w1, w2 not launched" \
	"$([[ $rc -ne 0 && "$(launched)" == "cp w1" && $out == *"w1: launched (exit 0) but w1 is foreign"* ]] && echo yes)"
reset; FAKE_RACE="2:own:cp" vms create
check "target becomes owned and healthy before its launch: not launched over it" \
	"$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"cp is no longer absent"* ]] && echo yes)"
reset; FAKE_RACE="2:foreign:cp" vms create
check "target changes between classification and launch: stop before the launch" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"cp not launched"* ]] && echo yes)"

# ---- health limits on a retry (memory and disk: 85 % to 100 % of the pinned size)
for c in "mem 2000000000 memory" "mem 4400000000 memory" "disk 15000000000 disk" "disk 21500000000 disk"; do
	read -r file bytes word <<<"$c"
	reset; make_token; mkvm cp own; echo "$bytes" >"$FAKE_MP/cp/$file"; vms create
	check "owned cp with $word $bytes bytes (pinned 4G/20G): not healthy, nothing launched" \
		"$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"cp is owned, not healthy: $word $bytes"* ]] && echo yes)"
done
reset; make_token; chmod 644 "$OBS_LAB_STATE_DIR/install-token"; vms create
check "install token with mode 0644: refused, zero mutating calls" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"wrong permissions"* ]] && echo yes)"

# ---- the barrier on its own (vms.sh also checks these first; the barrier
# must refuse by itself, for any other caller)
barrier() { run bash -c "source '$ROOT/scripts/lib/guard.sh' && lab_guard_bootstrap $*"; }
reset; make_token; printf '%s\n' "$FIX_OLD_ENV" >"$ENVF"; barrier create
check "barrier create alone, break-fix lab.env: refused, zero calls" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"stale configuration"* ]] && echo yes)"
barrier delete w1
check "barrier delete alone, break-fix lab.env: refused, zero calls" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"stale configuration"* ]] && echo yes)"
printf '%s\n' "$FIX_ENV" >"$ENVF"
reset; make_token; pins_set OBS_KERNEL; barrier create
check "barrier create alone, pin missing: refused, zero calls" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"missing key OBS_KERNEL"* ]] && echo yes)"
cp "$WORK/def.good" "$PIN_DEF"
reset; make_token; barrier delete node01
check "barrier delete alone, non-obs name: refused, zero calls" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"is not one of"* ]] && echo yes)"
classify_raw() { run bash -c "source '$ROOT/scripts/lib/guard.sh' && OBS_TOKEN=x OBS_INVENTORY='$1' && obs_classify $2 && echo \"class=\$OBS_CLASS\""; }
classify_raw '{"list":[{"name":"w1","state":""}]}' w1
check "classify alone: a row for w1 with an empty state is unverifiable, not absent" "$([[ $out == *"class=unverifiable"* ]] && echo yes)"
classify_raw '{"list":[{"name":"cp","state":"Running"}]}' w1
check "classify alone: no row for w1 is absent" "$([[ $out == *"class=absent"* ]] && echo yes)"
reset; make_token; barrier create; barrier_rc=$rc
barrier bogus
check "barrier: create on an empty lab passes; unknown phase refused" "$([[ $barrier_rc -eq 0 && $rc -ne 0 && $out == *"unknown phase"* ]] && echo yes)"

# ---------------------------------------------------------------- delete-own
setup_cluster() { reset; make_token; mkvm cp own; mkvm w1 own; mkvm w2 own; : >"$FAKE_LOG"; }
setup_cluster; STDIN="delete w1 w2" vms delete-own w1 w2
check "delete-own: exactly 'delete --purge w1 w2', others unchanged" \
	"$([[ $rc -eq 0 && "$(grep -E '^multipass delete' "$FAKE_LOG")" == "multipass delete --purge w1 w2" && -d "$FAKE_MP/cp" && -d "$FAKE_MP/node01" && $out == *"other VMs unchanged"* ]] && echo yes)"
setup_cluster; STDIN="delete w2 w1" vms delete-own w1 w2
check "delete-own: confirmation in another order: nothing deleted" "$([[ $rc -ne 0 && $(mutating) -eq 0 ]] && echo yes)"
setup_cluster; STDIN="" vms delete-own w1
check "delete-own: no confirmation: nothing deleted" "$([[ $rc -ne 0 && $(mutating) -eq 0 ]] && echo yes)"
setup_cluster; STDIN="delete node01" vms delete-own node01
check "delete-own: non-obs name: refused before any call" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"'node01' is not one of"* ]] && echo yes)"
setup_cluster; STDIN="delete w1 w1" vms delete-own w1 w1
check "delete-own: name given twice: refused before any call" "$([[ $rc -ne 0 && $(calls) -eq 0 && $out == *"named twice"* ]] && echo yes)"
setup_cluster; vms delete-own
check "delete-own: no names: refused before any call" "$([[ $rc -ne 0 && $(calls) -eq 0 ]] && echo yes)"
setup_cluster; mkvm w1 foreign; : >"$FAKE_LOG"; STDIN="delete w1" vms delete-own w1
check "delete-own: foreign target refused" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"w1 is foreign"* ]] && echo yes)"
setup_cluster; echo Stopped >"$FAKE_MP/w1/state"; STDIN="delete w1" vms delete-own w1
check "delete-own: stopped target refused" "$([[ $rc -ne 0 && $(mutating) -eq 0 ]] && echo yes)"
setup_cluster; echo 34.1.2.3 >"$FAKE_MP/w1/ip"; STDIN="delete w1" vms delete-own w1
check "delete-own: public IPv4 refused" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"is not private"* ]] && echo yes)"
setup_cluster; FAKE_RACE="2:stop:w1" STDIN="delete w1" vms delete-own w1
check "delete-own: target changes after the confirmation: nothing deleted" "$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"targets changed after the confirmation"* ]] && echo yes)"
setup_cluster; rm "$OBS_LAB_STATE_DIR/install-token"; STDIN="delete w1" vms delete-own w1
check "delete-own: no install token: ownership unprovable, refused" "$([[ $rc -ne 0 && $(mutating) -eq 0 ]] && echo yes)"
setup_cluster; FAKE_DELETE_EXTRA=other-vm STDIN="delete w1" vms delete-own w1
check "delete-own: another VM disappears during the delete: reported as failure" "$([[ $rc -ne 0 && $out == *"other VMs changed"* ]] && echo yes)"
setup_cluster; FAKE_DELETE_FAIL=1 STDIN="delete w1" vms delete-own w1
check "delete-own: multipass delete fails: reported as failure" "$([[ $rc -ne 0 && $out == *"w1 still exists"* ]] && echo yes)"
setup_cluster; cp "$PIN_DEF" "$WORK/def.good"; pins_set OBS_RUNC_URL; f="$(ls "$LAB_ROOT"/bin/cache/*/ubuntu-*.img)"; mv "$f" "$f.away"
STDIN="delete cp w1 w2" vms delete-own cp w1 w2
check "delete-own works without pins or cached files (partial installation)" "$([[ $rc -eq 0 && "$(grep -E '^multipass delete' "$FAKE_LOG")" == "multipass delete --purge cp w1 w2" ]] && echo yes)"
cp "$WORK/def.good" "$PIN_DEF"; mv "$f.away" "$f"
setup_cluster; printf '%s\n' "$(grep -v '^LAB_KUBECONFIG=' <<<"$FIX_ENV")" >"$ENVF"; STDIN="delete w2" vms delete-own w2
check "delete-own on a complete cluster uses the delete barrier, no kubeconfig needed" "$([[ $rc -eq 0 && $out == *"lab-guard-bootstrap: OK (delete)"* ]] && echo yes)"
printf '%s\n' "$FIX_ENV" >"$ENVF"

# ---- status
reset; make_token; mkvm cp own; mkvm w1 foreign; vms status
check "status: read-only, reports absent and foreign, exit 1" \
	"$([[ $rc -ne 0 && $(mutating) -eq 0 && $out == *"w1: foreign"* && $out == *"w2: absent"* && ! -e "$OBS_LAB_STATE_DIR/lock" ]] && echo yes)"
reset; mkvm cp none; vms status
check "status never creates the install token" "$([[ ! -e "$OBS_LAB_STATE_DIR/install-token" ]] && echo yes)"
vms bogus
check "unknown subcommand: refused" "$([[ $rc -ne 0 ]] && echo yes)"

# ---------------------------------------------------------------- invariants
L="$WORK/all-calls.log"
check "no multipass call ever names a non-obs VM" "$(! grep -Eq ' (controlplane|node01|node02|other-vm)( |$)' "$L" && echo yes)"
check "never --all, purge, stop, start, restart, recover, suspend, snapshot or restore" \
	"$(! grep -Eq -- '--all|^multipass (purge|stop|start|restart|recover|suspend|snapshot|restore)' "$L" && echo yes)"
check "only list, info, exec, launch and delete --purge are used" "$(! grep -Evq '^multipass (list --format json|info [a-z0-9]+ --format json|exec |launch file://|delete --purge )' "$L" && echo yes)"
reset
printf '%064d\n' 42 | tr 0 a >>"$WORK/tokens"
check "no install token (all $(grep -c . "$WORK/tokens") used in this run) appears in output or in the call log" \
	"$([[ -s "$WORK/tokens" ]] && ! grep -qFf <(grep . "$WORK/tokens") "$ALL_OUT" "$L" && echo yes)"

echo "vms tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
