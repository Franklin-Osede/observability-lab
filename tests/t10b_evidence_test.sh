#!/usr/bin/env bash
# shellcheck disable=SC2016 # bash -c scripts are single-quoted on purpose
# Tests for scripts/cluster/t10b-evidence.sh (SPEC-001 T10b, plan v7 section
# 6): every row of the closing outcome table, noclobber evidence names, and
# for each failure that the next phase refuses the run: G3b (the real
# resolver, zero requests) and the entry check G4 will use (rp_verify_run).
# Fake resolver (T10B_RESOLVER), fake tail and mv where a step must fail.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || { chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; }' EXIT
mkdir -p "$WORK/bin" "$WORK/bin-tail" "$WORK/bin-mv"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
# shellcheck source=tests/lib/t10b_fixture.sh
source "$ROOT/tests/lib/t10b_fixture.sh"
t10b_fakes "$WORK/bin"
for t in jq bash; do ln -s "$(command -v "$t")" "$WORK/bin/$t"; done
lab_fixture "$WORK/root"
printf '%s\n' OBS_CONTEXT=lab OBS_CONTROL_PLANE=cp OBS_WORKLOAD_NODE=w1 OBS_PLATFORM_NODE=w2 OBS_CP_CPUS=2 OBS_CP_MEMORY=4G \
	OBS_CP_DISK=20G OBS_W1_CPUS=2 OBS_W1_MEMORY=3G OBS_W1_DISK=15G OBS_W2_CPUS=2 OBS_W2_MEMORY=4G OBS_W2_DISK=20G \
	OBS_POD_CIDR=10.244.0.0/16 >"$LAB_ROOT/cluster/obs-cluster.env"
mkdir -p "$LAB_ROOT/bin/cache"
SAFE_PATH="$WORK/bin:/usr/bin:/bin"
export FAKE_LOG="$WORK/calls.log" FAKE_ROUTES="$WORK/routes" FAKE_STDIN_LOG="$WORK/stdin.log"
: >"$FAKE_ROUTES"
TODAY="$(date +%Y-%m-%d)"

# Fake resolver: writes a plausible run (one staged file, manifest, evidence
# blocks, marker.pending) according to FAKE_MODE.
cat >"$WORK/fake-resolver.sh" <<'FAKE'
#!/usr/bin/env bash
phase=$1; shift
while (($#)); do case $1 in --evidence) ev=$2; shift ;; --run-id) id=$2; shift ;; esac; shift; done
d="$LAB_ROOT/bin/t10b/$id"
mkdir -p "$d"
echo "staged" >"$d/a.txt"
echo "META_X=1" >"$d/metadata.env"
(cd "$d" && shasum -a 256 a.txt metadata.env) >"$d/stage-manifest.sha256"
m=$(shasum -a 256 "$d/stage-manifest.sha256" | awk '{print $1}')
printf '%s\n' "run-id: $id" "--- BEFORE STATE" "--- END BEFORE STATE" "--- AFTER STATE" "--- END AFTER STATE" "RESULT: CHECKS VERIFIED (1 checks; marker pending)" >>"$LAB_ROOT/$ev"
case ${FAKE_MODE:-ok} in
	fail) printf 'RESULT: FAIL at R7: test\n' >>"$LAB_ROOT/$ev"; exit 3 ;;
	nomarker) exit 0 ;;
	badm) m=0000000000000000000000000000000000000000000000000000000000000000 ;;
	manlink) mv "$d/stage-manifest.sha256" "$d.manifest" && ln -s "$d.manifest" "$d/stage-manifest.sha256" ;;
esac
printf 'run-id: %s\nmanifest-sha256: %s\nevidence: %s\n' "$id" "$m" "$ev" >"$d/marker.pending"
[[ ${FAKE_MODE:-ok} == readonly ]] && chmod 444 "$LAB_ROOT/$ev"
exit 0
FAKE
printf '#!/bin/sh\necho "something else"\n' >"$WORK/bin-tail/tail"
printf '#!/bin/sh\nfor a; do last=$a; done\ncase $last in *run.ok) exit 1 ;; esac\nexec /bin/mv "$@"\n' >"$WORK/bin-mv/mv"
chmod +x "$WORK/fake-resolver.sh" "$WORK/bin-tail/tail" "$WORK/bin-mv/mv"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1 (rc=$rc): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"; failc=$((failc + 1)); }
check() { if [[ "$2" == yes ]]; then ok "$1"; else no "$1"; fi; }

# wrap [PATH-PREFIX]: the wrapper with the fake resolver; sets rc, out, EV, RD.
wrap() {
	rc=0
	out="$(env PATH="${1:+$1:}$SAFE_PATH" T10B_RESOLVER="$WORK/fake-resolver.sh" bash "$ROOT/scripts/cluster/t10b-evidence.sh" metadata 2>&1)" || rc=$?
	EV="$LAB_ROOT/$(printf '%s\n' "$out" | sed -n 's/^t10b-evidence: evidence: \([^;]*\);.*/\1/p')"
	RD="$LAB_ROOT/bin/t10b/$(printf '%s\n' "$out" | sed -n 's/^t10b-evidence: evidence: .*; run: //p')"
}
# next_refuses: G3b (real resolver) refuses the run before any request, and
# the entry check (rp_verify_run, also used by G4) refuses it.
next_refuses() {
	local id r2=0 o2 v=0
	id="$(basename "$RD")"
	chmod u+w "$EV" 2>/dev/null || true
	: >"$FAKE_LOG"
	o2="$(env PATH="$SAFE_PATH" bash "$ROOT/scripts/cluster/t10b-evidence.sh" artifacts --run "$id" --k8s-key-sha256 "$(printf '%064d' 0)" 2>&1)" || r2=$?
	[[ $r2 -ne 0 && ! -s $FAKE_LOG && $o2 == *"RESULT: FAIL at R53b"* ]] || return 1
	env PATH="$SAFE_PATH" bash -c 'source "$1/scripts/lib/guard.sh"; source "$1/scripts/lib/resolve-core.sh"; RP_TMP="$(mktemp -d)"; (rp_verify_run "$2")' _ "$ROOT" "$RD" >/dev/null 2>&1 || v=$?
	[[ $v -ne 0 ]]
}
verify_ok() { env PATH="$SAFE_PATH" bash -c 'source "$1/scripts/lib/guard.sh"; source "$1/scripts/lib/resolve-core.sh"; RP_TMP="$(mktemp -d)"; rp_verify_run "$2"' _ "$ROOT" "$RD" >/dev/null 2>&1; }
last_line() { tail -n 1 "$EV"; }

FAKE_MODE=ok wrap
check "all succeed: exit 0, run.ok published, marker.pending gone, evidence ends with resolver-exit: 0" \
	"$([[ $rc -eq 0 && -f $RD/run.ok && ! -e $RD/marker.pending && $(last_line) == "resolver-exit: 0" ]] && echo yes)"
check "  the run passes the entry check of the next phase" "$(verify_ok && echo yes)"
check "  evidence file name: <date>-spec-001-t10b-metadata.txt" "$([[ $EV == */evidence/dev/$TODAY-spec-001-t10b-metadata.txt ]] && echo yes)"

FAKE_MODE=ok wrap
check "noclobber: an existing evidence file is never reused (-2), the old one unchanged" \
	"$([[ $rc -eq 0 && $EV == *"$TODAY-spec-001-t10b-metadata-2.txt" && $(grep -c '^resolver-exit:' "$LAB_ROOT/evidence/dev/$TODAY-spec-001-t10b-metadata.txt") == 1 ]] && echo yes)"
FAKE_MODE=ok wrap
check "noclobber: next free suffix (-3)" "$([[ $EV == *"$TODAY-spec-001-t10b-metadata-3.txt" ]] && echo yes)"

FAKE_MODE=fail wrap
check "resolver fails (rc 3): exit 3, no run.ok, no marker.pending, evidence ends with resolver-exit: 3" \
	"$([[ $rc -eq 3 && ! -e $RD/run.ok && ! -e $RD/marker.pending && $(last_line) == "resolver-exit: 3" ]] && echo yes)"
check "  next phase refuses (G3b before any request; entry check)" "$(next_refuses && echo yes)"

FAKE_MODE="readonly" wrap
check "append of resolver-exit fails: exit 70, no run.ok, no marker.pending, no resolver-exit line" \
	"$([[ $rc -eq 70 && ! -e $RD/run.ok && ! -e $RD/marker.pending ]] && ! grep -q '^resolver-exit:' "$EV" && echo yes)"
check "  next phase refuses" "$(next_refuses && echo yes)"

FAKE_MODE=ok wrap "$WORK/bin-tail"
check "append succeeds, re-read differs: exit 71, no run.ok" "$([[ $rc -eq 71 && ! -e $RD/run.ok && ! -e $RD/marker.pending ]] && echo yes)"
check "  next phase refuses (evidence ends with resolver-exit: 0 but no run.ok)" "$([[ $(last_line) == "resolver-exit: 0" ]] && next_refuses && echo yes)"

FAKE_MODE=nomarker wrap
check "marker.pending missing: exit 72, no run.ok, 'marker: NOT published' appended" \
	"$([[ $rc -eq 72 && ! -e $RD/run.ok && $(last_line) == "marker: NOT published"* ]] && echo yes)"
check "  next phase refuses" "$(next_refuses && echo yes)"

FAKE_MODE=badm wrap
check "M in marker.pending differs from stage-manifest.sha256: exit 72, no run.ok, marker removed" \
	"$([[ $rc -eq 72 && ! -e $RD/run.ok && ! -e $RD/marker.pending && $(last_line) == "marker: NOT published"* ]] && echo yes)"
check "  next phase refuses" "$(next_refuses && echo yes)"

FAKE_MODE=manlink wrap
check "stage-manifest.sha256 is a symlink (M matches its target): exit 72, no run.ok, marker removed" \
	"$([[ $rc -eq 72 && ! -e $RD/run.ok && ! -e $RD/marker.pending && $(last_line) == "marker: NOT published"* ]] && echo yes)"
check "  next phase refuses" "$(next_refuses && echo yes)"

FAKE_MODE=ok wrap "$WORK/bin-mv"
check "publication mv fails: exit 73, no run.ok, no marker.pending" \
	"$([[ $rc -eq 73 && ! -e $RD/run.ok && ! -e $RD/marker.pending && $(last_line) == "marker: NOT published"* ]] && echo yes)"
check "  next phase refuses" "$(next_refuses && echo yes)"

FAKE_MODE=ok wrap
mv "$RD/run.ok" "$RD/marker.pending"
check "stale marker.pending without run.ok: next phase refuses" "$(next_refuses && echo yes)"

rc=0
out="$(env PATH="$SAFE_PATH" bash "$ROOT/scripts/cluster/t10b-evidence.sh" bogus 2>&1)" || rc=$?
check "unknown phase: refused, no evidence file created" "$([[ $rc -eq 2 && -z $(find "$LAB_ROOT/evidence" -name '*bogus*') ]] && echo yes)"

# ---- make: the G3b recipe passes RUN to the wrapper as one literal argument
# A copy of the real Makefile with a fake wrapper that records its argv (one
# NUL-terminated argument each). No network, no resolver.
MK="$WORK/mk"
mkdir -p "$MK/scripts/cluster" "$WORK/marks"
cp "$ROOT/Makefile" "$MK/Makefile"
cat >"$MK/scripts/cluster/t10b-evidence.sh" <<'FAKE'
#!/usr/bin/env bash
printf '%s\0' "$@" >"$(dirname "$0")/../../argv"
FAKE
chmod +x "$MK/scripts/cluster/t10b-evidence.sh"
MKENV=(env -u RUN -u K8S_KEY_SHA256 -u UBUNTU_RELEASE -u FLANNEL_VERSION -u FLANNEL_MANIFEST_SHA256 -u REGISTRY_REDIRECT_HOST
	-u MAKEFLAGS -u MAKELEVEL)
# g3b [VAR=value...]: runs the target; rc, out. The argv file and every marker
# are removed first, so a marker found after a case was made by that case.
g3b() { rm -f "$MK/argv"; find "$WORK/marks" -mindepth 1 -delete; rc=0; out="$("${MKENV[@]}" "$@" 2>&1)" || rc=$?; }
mk_g3b() { g3b make -s --no-print-directory -C "$MK" cluster-resolve-pins-artifacts "$@"; }
# argv_is ARG...: the wrapper was called with exactly these arguments
argv_is() {
	[[ -f "$MK/argv" ]] || return 1
	local -a got=()
	while IFS= read -r -d '' a; do got+=("$a"); done <"$MK/argv"
	[[ ${#got[@]} -eq $# ]] || return 1
	local i=0
	for a in "$@"; do [[ "${got[i]}" == "$a" ]] || return 1; i=$((i + 1)); done
}
G3A_ID=20261212T164848Z-metadata-1a2b3c

mk_g3b RUN="$G3A_ID"
check "make G3b, RUN=<G3a run>: exit 0, wrapper gets exactly: artifacts --run <id>" \
	"$([[ $rc -eq 0 ]] && argv_is artifacts --run "$G3A_ID" && echo yes)"
mk_g3b
check "make G3b, RUN unset: exit 2, message, wrapper not called" \
	"$([[ $rc -eq 2 && "$out" == *"RUN=<G3a run id> is required"* && ! -e $MK/argv ]] && echo yes)"
mk_g3b RUN=
check "make G3b, RUN empty: exit 2, message, wrapper not called" \
	"$([[ $rc -eq 2 && "$out" == *"RUN=<G3a run id> is required"* && ! -e $MK/argv ]] && echo yes)"
M="$WORK/marks"
for v in "a b" "x; touch $M/a" "\$(touch $M/b)" "\`touch $M/c\`" "\$(shell touch $M/d)" "\${shell touch $M/e}" "a'b" 'a"b'; do
	mk_g3b RUN="$v"
	check "make G3b, RUN='$v': one literal argument, no command run" \
		"$([[ $rc -eq 0 && -z "$(command ls -A "$M")" ]] && argv_is artifacts --run "$v" && echo yes)"
done
g3b RUN="$G3A_ID" make -s --no-print-directory -C "$MK" cluster-resolve-pins-artifacts
check "make G3b, RUN from the environment: same argv" \
	"$([[ $rc -eq 0 ]] && argv_is artifacts --run "$G3A_ID" && echo yes)"
K64=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
mk_g3b RUN="$G3A_ID" K8S_KEY_SHA256="$K64"
check "make G3b, with K8S_KEY_SHA256: options still passed after the run" \
	"$([[ $rc -eq 0 ]] && argv_is artifacts --run "$G3A_ID" --k8s-key-sha256 "$K64" && echo yes)"

# ---- make: G3a and G3b pass each resolver option as one literal argument
# after its flag; absent or empty options are omitted; order is fixed.
mk_g3a() { g3b make -s --no-print-directory -C "$MK" cluster-resolve-pins-metadata "$@"; }
no_marks() { [[ -z "$(command ls -A "$M")" ]]; }
OPT_VARS=(UBUNTU_RELEASE FLANNEL_VERSION FLANNEL_MANIFEST_SHA256 K8S_KEY_SHA256 REGISTRY_REDIRECT_HOST)
OPT_FLAGS=(--ubuntu-release --flannel-version --flannel-manifest-sha256 --k8s-key-sha256 --registry-redirect-host)
OPT_GOOD=(20261201 v0.28.11 "$K64" "$K64" registry.example.org)

mk_g3a
check "make G3a, no option: wrapper gets exactly: metadata" "$([[ $rc -eq 0 ]] && argv_is metadata && echo yes)"
mk_g3a UBUNTU_RELEASE= FLANNEL_VERSION= FLANNEL_MANIFEST_SHA256= K8S_KEY_SHA256= REGISTRY_REDIRECT_HOST=
check "make G3a, all five options empty: omitted" "$([[ $rc -eq 0 ]] && argv_is metadata && echo yes)"
for i in 0 1 2 3 4; do
	mk_g3a "${OPT_VARS[i]}=${OPT_GOOD[i]}"
	check "make G3a, ${OPT_VARS[i]} alone: metadata ${OPT_FLAGS[i]} <value>" \
		"$([[ $rc -eq 0 ]] && argv_is metadata "${OPT_FLAGS[i]}" "${OPT_GOOD[i]}" && echo yes)"
done
all=() want=()
for i in 0 1 2 3 4; do all+=("${OPT_VARS[i]}=${OPT_GOOD[i]}"); want+=("${OPT_FLAGS[i]}" "${OPT_GOOD[i]}"); done
mk_g3a "${all[@]}"
check "make G3a, all five options: 11 arguments in the fixed order" "$([[ $rc -eq 0 ]] && argv_is metadata "${want[@]}" && echo yes)"
for i in 0 1 2 3 4; do
	for v in "a b" "x; touch $M/$i-a" "\$(shell touch $M/$i-b)" "\`touch $M/$i-c\`" 'a"b'; do
		mk_g3a "${OPT_VARS[i]}=$v"
		check "make G3a, ${OPT_VARS[i]}='$v': one literal argument, no command run" \
			"$([[ $rc -eq 0 ]] && no_marks && argv_is metadata "${OPT_FLAGS[i]}" "$v" && echo yes)"
	done
done
g3b FLANNEL_VERSION=v0.28.11 make -s --no-print-directory -C "$MK" cluster-resolve-pins-metadata
check "make G3a, option from the environment: same argv" \
	"$([[ $rc -eq 0 ]] && argv_is metadata --flannel-version v0.28.11 && echo yes)"
# A value of only spaces: make trims it to empty on the command line (omitted,
# as before); from the environment it is not trimmed and arrives as one
# literal argument, which the resolver refuses (it is not vX.Y.Z).
mk_g3a "FLANNEL_VERSION=  "
check "make G3a, only spaces on the command line: omitted" "$([[ $rc -eq 0 ]] && argv_is metadata && echo yes)"
g3b FLANNEL_VERSION="  " make -s --no-print-directory -C "$MK" cluster-resolve-pins-metadata
check "make G3a, only spaces from the environment: passed as one literal argument" \
	"$([[ $rc -eq 0 ]] && argv_is metadata --flannel-version "  " && echo yes)"

mk_g3b RUN="$G3A_ID" K8S_KEY_SHA256=
check "make G3b, K8S_KEY_SHA256 empty: omitted" "$([[ $rc -eq 0 ]] && argv_is artifacts --run "$G3A_ID" && echo yes)"
mk_g3b RUN="$G3A_ID" K8S_KEY_SHA256="$K64" REGISTRY_REDIRECT_HOST=registry.example.org
check "make G3b, two options: both pairs in the fixed order" \
	"$([[ $rc -eq 0 ]] && argv_is artifacts --run "$G3A_ID" --k8s-key-sha256 "$K64" --registry-redirect-host registry.example.org && echo yes)"
for v in "a b" "x; touch $M/g-a" "\$(shell touch $M/g-b)" "\`touch $M/g-c\`" 'a"b'; do
	mk_g3b RUN="$G3A_ID" K8S_KEY_SHA256="$v"
	check "make G3b, K8S_KEY_SHA256='$v': one literal argument, no command run" \
		"$([[ $rc -eq 0 ]] && no_marks && argv_is artifacts --run "$G3A_ID" --k8s-key-sha256 "$v" && echo yes)"
done
mk_g3b K8S_KEY_SHA256="$K64"
check "make G3b, RUN unset with options set: exit 2, wrapper not called" \
	"$([[ $rc -eq 2 && "$out" == *"RUN=<G3a run id> is required"* && ! -e $MK/argv ]] && echo yes)"

# Make 4.4+ expands exported variables to run $(shell ...), so RUN and the
# resolver options must be unexported before the first $(shell ...) the
# Makefile evaluates (a behaviour case only fails with make >= 4.4; this one
# fails with any make). Two checks: the exclusion exists, and it comes first.
mf_unexport_line() { grep -n '^unexport ' "$1" | grep -E ':unexport( .*)? RUN( |$)' | grep -F '$(RESOLVE_VARS)' | head -1 | cut -d: -f1; }
mf_first_shell() { grep -n '\$(shell ' "$1" | grep -v '^[0-9]*:[[:space:]]*#' | head -1 | cut -d: -f1; }
ul="$(mf_unexport_line "$ROOT/Makefile")"; fs="$(mf_first_shell "$ROOT/Makefile")"
check "Makefile: one unexport line names RUN and \$(RESOLVE_VARS) (exclusion present)" "$([[ -n "$ul" ]] && echo yes)"
check "Makefile: that unexport comes before the first \$(shell ...) (exclusion not late)" \
	"$([[ -n "$ul" && -n "$fs" && $ul -lt $fs ]] && echo yes)"

echo "t10b-evidence tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
