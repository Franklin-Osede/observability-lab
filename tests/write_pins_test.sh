#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2034 # check() evals single-quoted conditions; the variables they read are set here
# Tests for scripts/cluster/write-pins.sh (SPEC-001 T10b, G4). No network:
# a fake curl, gpg, gpgv, git-free root; every case asserts no network tool
# was called. Each case runs on its own copy of a base root built here:
# synthetic G3a and G3b runs (run.ok, stage manifest, evidence ending
# "resolver-exit: 0"), a cache with every file input and pin values from
# tests/lib/pins_fixture.sh. All values are FIXTURES.
# WRITE_PINS_ONLY="group group" (or T10B_ONLY, set by the mutation suite)
# runs only those groups: success ids entry pins def manifest closure faults
# collision make lock links.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'chmod -R u+rw "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
# shellcheck source=tests/lib/pins_fixture.sh
source "$ROOT/tests/lib/pins_fixture.sh"
# shellcheck source=scripts/lib/cluster-def.sh
source "$ROOT/scripts/lib/cluster-def.sh"

G3A=20261210T214618Z-metadata-b5b74d
G3B=20261212T165110Z-artifacts-a4b515
PENDING='# Pins (FR-009) are written in T10b from verified downloads. Until then the
# host-closure check refuses this file ("missing key"), so provisioning cannot
# start.'
MAN=cluster/flannel/kube-flannel.yml

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; failc=$((failc + 1)); }
check() { if eval "$2"; then ok "$1"; else no "$1 ($2) rc=$rc: $out"; fi; }
sha() { shasum -a 256 "$1" | awk '{print $1}'; }

# ---- fake network tools
FAKE="$WORK/fakebin"
mkdir -p "$FAKE"
for t in curl wget gpg gpgv skopeo crane; do
	printf '#!/usr/bin/env bash\necho "%s $*" >>"$NET_LOG"\nexit 99\n' "$t" >"$FAKE/$t"
	chmod +x "$FAKE/$t"
done

# restage DIR: rewrite stage-manifest.sha256 (every file but run.ok and the
# manifest) and run.ok, so a test can change a staged file and keep the run
# usable.
restage() {
	local d="$1" id ev f
	id="$(basename "$d")" ev="$(sed -n 's/^evidence: //p' "$d/run.ok")"
	(cd "$d" && for f in *; do
		case "$f" in run.ok | stage-manifest.sha256) continue ;; esac
		printf '%s  %s\n' "$(shasum -a 256 "$f" | awk '{print $1}')" "$f"
	done) >"$d/stage-manifest.sha256"
	printf 'run-id: %s\nmanifest-sha256: %s\nevidence: %s\n' "$id" "$(sha "$d/stage-manifest.sha256")" "$ev" >"$d/run.ok"
}

# make_run ROOT ID EVIDENCE-NAME: run directory with its evidence.
make_run() {
	local r="$1" id="$2" ev="evidence/dev/$3"
	mkdir -p "$r/bin/t10b/$id" "$r/evidence/dev"
	printf 'run-id: %s\nRESULT: CHECKS VERIFIED (1 checks; marker pending)\nresolver-exit: 0\n' "$id" >"$r/$ev"
	printf 'run-id: %s\nmanifest-sha256: x\nevidence: %s\n' "$id" "$ev" >"$r/bin/t10b/$id/run.ok"
}

# ---- base root
BASE="$WORK/base"
lab_fixture "$BASE" >/dev/null
pins_fixture
BASE="$LAB_ROOT"
{
	echo "# FIXTURE definition for tests/write_pins_test.sh"
	grep -E "^($(
		IFS='|'
		echo "${LAB_CLUSTER_DEF_DEFINITION[*]}|${LAB_CLUSTER_DEF_SIZES[*]}"
	))=" "$PIN_DEF"
	echo
	printf '%s\n' "$PENDING"
} >"$BASE/cluster/obs-cluster.env.new"
make_run "$BASE" "$G3A" 2026-12-10-spec-001-t10b-metadata.txt
echo "OBS_K8S_VERSION=1.37.2" >"$BASE/bin/t10b/$G3A/metadata.env"
restage "$BASE/bin/t10b/$G3A"
make_run "$BASE" "$G3B" 2026-12-12-spec-001-t10b-artifacts.txt
{
	echo "# Proposed pins from G3a run $G3A and G3b run $G3B (SPEC-001 T10b). Review before G4."
	for k in "${LAB_CLUSTER_DEF_PINS[@]}"; do grep "^$k=" "$PIN_DEF"; done
} >"$BASE/bin/t10b/$G3B/proposed-pins.env"
mv "$BASE/$MAN" "$BASE/bin/t10b/$G3B/kube-flannel.yml"
rmdir "$BASE/cluster/flannel"
printf 'key\tvalue\n' >"$BASE/bin/t10b/$G3B/provenance.tsv"
restage "$BASE/bin/t10b/$G3B"
mv "$BASE/cluster/obs-cluster.env.new" "$BASE/cluster/obs-cluster.env"
rm -f "$BASE/kubeconfig"
BASE_DEF_SHA="$(sha "$BASE/cluster/obs-cluster.env")"
BASE_HEAD_LINES=$(($(wc -l <"$BASE/cluster/obs-cluster.env") - 3))
FL_SHA="$(sha "$BASE/bin/t10b/$G3B/kube-flannel.yml")"

# ---- per case
R="" rc=0 out=""
ONLY="${WRITE_PINS_ONLY:-${T10B_ONLY:-}}"
want() { [[ -z "$ONLY" || " $ONLY " == *" $1 "* ]]; }
fresh() {
	R="$WORK/c-$1"
	cp -R "$BASE" "$R"
	export NET_LOG="$R.net"
	: >"$NET_LOG"
}
wp() { # [ENV=VALUE...] -- ARGS: run the script on $R
	local envs=()
	while [[ "$1" != -- ]]; do envs+=("$1"); shift; done
	shift
	rc=0
	out="$(env "${envs[@]}" LAB_ROOT="$R" PATH="$FAKE:$PATH" bash "$ROOT/scripts/cluster/write-pins.sh" "$@" 2>&1)" || rc=$?
}
run() { wp -- --run "${1:-$G3B}"; }
evs() { find "$R/evidence/dev" -name '*-spec-001-t10b-pins*.txt' 2>/dev/null | LC_ALL=C sort; }
evlast() { # last line of the newest pins evidence (by suffix)
	local f
	f="$(evs | awk '{n=$0; sub(/.*pins/, "", n); sub(/\.txt$/, "", n); sub(/^-/, "", n); if (n == "") n = 1; print n "\t" $0}' | sort -n | tail -n 1 | cut -f2)"
	[[ -n "$f" ]] && tail -n 1 "$f"
}
def_same() { [[ "$(sha "$R/cluster/obs-cluster.env")" == "$BASE_DEF_SHA" ]]; }
no_manifest() { [[ ! -e "$R/$MAN" && ! -L "$R/$MAN" && ! -e "$R/cluster/flannel" ]]; }
no_temp() { [[ -z "$(find "$R/cluster" -name '.*write-pins*' 2>/dev/null)" ]]; }
no_lock() { [[ ! -e "$R/bin/write-pins.lock" ]]; }
no_net() { [[ ! -s "$NET_LOG" ]]; }
published() { grep -qx "OBS_FLANNEL_MANIFEST=$MAN" "$R/cluster/obs-cluster.env"; }
# state_a NAME TEXT: refused with TEXT, nothing left behind.
state_a() {
	sa_text="$2"
	check "$1: refused with '$2'" '[[ $rc -ne 0 && "$out" == *"$sa_text"* ]]'
	check "$1: definition unchanged" def_same
	check "$1: no manifest, no cluster/flannel" no_manifest
	check "$1: no temp file, lock removed, no network" 'no_temp && no_lock && no_net'
}
# set_pp KEY VALUE | set_pp KEY: change proposed-pins.env and restage.
set_pp() {
	local f="$R/bin/t10b/$G3B/proposed-pins.env"
	grep -v "^$1=" "$f" >"$f.tmp" || true
	(($# > 1)) && echo "$1=$2" >>"$f.tmp"
	mv "$f.tmp" "$f"
	restage "$R/bin/t10b/$G3B"
}

# ---- success
if want success; then
	fresh success
	run
	check "success: exit 0" '[[ $rc -eq 0 ]]'
	check "success: definition and size lines unchanged byte for byte" \
		'[[ "$(sed -n "1,${BASE_HEAD_LINES}p" "$R/cluster/obs-cluster.env")" == "$(sed -n "1,${BASE_HEAD_LINES}p" "$BASE/cluster/obs-cluster.env")" ]]'
	check "success: pending block replaced by the G4 comment block" \
		'! grep -q "are written in T10b from verified downloads" "$R/cluster/obs-cluster.env" && grep -q "written by G4" "$R/cluster/obs-cluster.env" && grep -q "(Q2)" "$R/cluster/obs-cluster.env" && grep -q "(Q6)" "$R/cluster/obs-cluster.env"'
	check "success: comment block names both runs and their evidence" \
		'grep -q "$G3A (evidence/dev/2026-12-10-spec-001-t10b-metadata.txt)" "$R/cluster/obs-cluster.env" && grep -q "$G3B (evidence/dev/2026-12-12-spec-001-t10b-artifacts.txt)" "$R/cluster/obs-cluster.env"'
	check "success: the ${#LAB_CLUSTER_DEF_PINS[@]} pins, in list order, at the end" \
		'[[ "$(tail -n ${#LAB_CLUSTER_DEF_PINS[@]} "$R/cluster/obs-cluster.env" | cut -d= -f1 | xargs)" == "${LAB_CLUSTER_DEF_PINS[*]}" ]]'
	check "success: every pin equals proposed-pins.env" \
		'[[ "$(tail -n ${#LAB_CLUSTER_DEF_PINS[@]} "$R/cluster/obs-cluster.env")" == "$(grep -v "^#" "$R/bin/t10b/$G3B/proposed-pins.env")" ]]'
	check "success: manifest at its path with its pinned hash" '[[ -f "$R/$MAN" && ! -L "$R/$MAN" && "$(sha "$R/$MAN")" == "$FL_SHA" ]]'
	check "success: published files have mode 0644 (mktemp creates 0600)" \
		'[[ "$(ls -l "$R/$MAN" | cut -c1-10)" == -rw-r--r-- && "$(ls -l "$R/cluster/obs-cluster.env" | cut -c1-10)" == -rw-r--r-- ]]'
	check "success: host closure passes on the written definition" \
		'LAB_ROOT="$R" bash -c "source \"$ROOT/scripts/lib/guard.sh\" && lab_check_host_closure" 2>/dev/null'
	check "success: evidence ends with write-pins-exit: 0 after RESULT: PINS WRITTEN" \
		'[[ "$(evlast)" == "write-pins-exit: 0" ]] && grep -q "^RESULT: PINS WRITTEN" "$(evs | head -n 1)"'
	check "success: no temp file, lock removed, no network" 'no_temp && no_lock && no_net'
	after_sha="$(sha "$R/cluster/obs-cluster.env")"
	run
	check "applied twice: second run refused (pins already written)" '[[ $rc -ne 0 && "$out" == *"pins already written"* ]]'
	check "applied twice: definition and manifest unchanged" \
		'[[ "$(sha "$R/cluster/obs-cluster.env")" == "$after_sha" && "$(sha "$R/$MAN")" == "$FL_SHA" ]]'
	check "applied twice: new evidence file, first one kept" '[[ $(evs | wc -l) -eq 2 && "$(evlast)" == "write-pins-exit: 1" ]]'
fi

# ---- run ids, before any path is built
if want ids; then
	for id in ../x x-artifacts-y "$G3A" "20261212T165110Z-artifacts-a4b51" "20261212T165110Z-artifacts-a4b515/.."; do
		fresh ids
		run "$id"
		state_a "run id '$id'" "not a G3b run id"
		check "run id '$id': refused before the lock and the evidence file" '[[ $rc -eq 2 && -z "$(evs)" && ! -e "$R/bin/write-pins.lock" ]]'
		rm -rf "$R"
	done
fi

# ---- G3b and G3a entry checks
if want entry; then
	fresh entry; rm "$R/bin/t10b/$G3B/run.ok"; run; state_a "G3b run.ok missing" "run.ok missing"
	fresh entry2; echo "# x" >>"$R/bin/t10b/$G3B/stage-manifest.sha256"; run; state_a "G3b manifest hash mismatch" "differs from run.ok"
	fresh entry3; echo x >>"$R/bin/t10b/$G3B/provenance.tsv"; run; state_a "G3b staged file tampered" "differs from stage-manifest"
	fresh entry4; : >"$R/bin/t10b/$G3B/extra"; run; state_a "G3b extra staged file" "is not in stage-manifest"
	fresh entry5; rm "$R/bin/t10b/$G3A/run.ok"; run; state_a "G3a run fails its entry check" "run.ok missing"
	fresh entry6; mv "$R/bin/t10b/$G3B/proposed-pins.env" "$R/bin/t10b/$G3B/x.env"; restage "$R/bin/t10b/$G3B"; run
	state_a "G3b run without proposed-pins.env" "lists no proposed-pins.env"
	fresh entry7; echo x >"$R/bin/t10b/$G3B/metadata.env"; restage "$R/bin/t10b/$G3B"; run; state_a "G3b run listing metadata.env" "lists metadata.env"
fi

# ---- proposed pins
if want pins; then
	fresh pins1; set_pp OBS_K8S_VERSION; run; state_a "proposed pins: one key missing" "missing key OBS_K8S_VERSION"
	fresh pins1b; set_pp OBS_PKG_KUBELET_SHA256; run; state_a "proposed pins from before amendment A4 (no package hash)" "missing key OBS_PKG_KUBELET_SHA256"
	fresh pins2; set_pp OBS_FOO 1; run; state_a "proposed pins: unknown key" "unknown key OBS_FOO"
	fresh pins3; set_pp OBS_CONTEXT lab; run; state_a "proposed pins: a definition key inside" "OBS_CONTEXT, which is not a pin"
	fresh pins4; echo "OBS_K8S_VERSION=1.37.2" >>"$R/bin/t10b/$G3B/proposed-pins.env"; restage "$R/bin/t10b/$G3B"; run
	state_a "proposed pins: duplicate key" "duplicate key OBS_K8S_VERSION"
	fresh pins5; set_pp OBS_K8S_VERSION latest; run; state_a "proposed pins: bad value" "OBS_K8S_VERSION:"
	for hdr in "# Proposed pins from G3a run $G3A and G3b run 20261212T165110Z-artifacts-000000 (SPEC-001 T10b). Review before G4.|names another G3b run" \
		"# Proposed pins from G3a run 20261210T214618Z-artifacts-b5b74d and G3b run $G3B (SPEC-001 T10b). Review before G4.|no valid G3a run id" \
		"# Proposed pins from G3a run ../$G3A and G3b run $G3B (SPEC-001 T10b). Review before G4.|no valid G3a run id" \
		"# Proposed pins|no header"; do
		fresh pins6
		f="$R/bin/t10b/$G3B/proposed-pins.env"
		{ echo "${hdr%%|*}"; tail -n +2 "$f"; } >"$f.tmp" && mv "$f.tmp" "$f"
		restage "$R/bin/t10b/$G3B"
		run
		state_a "proposed pins header: ${hdr##*|}" "${hdr##*|}"
		rm -rf "$R"
	done
fi

# ---- current definition
if want def; then
	# The pin goes before the pending block, so only the "no pin" check can refuse it.
	fresh def1; BASE_DEF_SHA_SAVE="$BASE_DEF_SHA"
	{ head -n 2 "$BASE/cluster/obs-cluster.env"; echo "OBS_K8S_VERSION=1.37.2"; tail -n +3 "$BASE/cluster/obs-cluster.env"; } >"$R/cluster/obs-cluster.env"
	BASE_DEF_SHA="$(sha "$R/cluster/obs-cluster.env")"; run; state_a "definition: a pin already present" "pins already written"
	fresh def2; sed -i.bak '$d' "$R/cluster/obs-cluster.env"; rm "$R/cluster/obs-cluster.env.bak"
	BASE_DEF_SHA="$(sha "$R/cluster/obs-cluster.env")"; run; state_a "definition: pending block changed" "pending pins block"
	fresh def3; sed -i.bak 's/^OBS_W1_DISK=.*/OBS_W1_DISK=15/' "$R/cluster/obs-cluster.env"; rm "$R/cluster/obs-cluster.env.bak"
	BASE_DEF_SHA="$(sha "$R/cluster/obs-cluster.env")"; run; state_a "definition: invalid size value" "refused by the parser"
	BASE_DEF_SHA="$BASE_DEF_SHA_SAVE"
fi

# ---- flannel manifest
if want manifest; then
	fresh man1; echo "# x" >>"$R/bin/t10b/$G3B/kube-flannel.yml"; restage "$R/bin/t10b/$G3B"; run
	state_a "manifest: staged hash differs from the pin" "does not hash to OBS_FLANNEL_MANIFEST_SHA256"
	fresh man2; set_pp OBS_FLANNEL_MANIFEST cluster/other/kube-flannel.yml; run; state_a "manifest: path outside cluster/flannel" "is not cluster/flannel/<file>.yml"
	fresh man3; f="$R/bin/t10b/$G3B/kube-flannel.yml"; grep -v flannel-cni-plugin "$f" >"$f.tmp"; mv "$f.tmp" "$f"
	set_pp OBS_FLANNEL_MANIFEST_SHA256 "$(sha "$f")"; run; state_a "manifest: staged images not the two pins" "not exactly the two pinned flannel images"
	fresh man4; mkdir "$R/cluster/flannel"; echo keep >"$R/$MAN"; run
	check "manifest: destination present: refused" '[[ $rc -ne 0 && "$out" == *"already exists"* ]]'
	check "manifest: destination present: kept as it was, definition unchanged" '[[ "$(cat "$R/$MAN")" == keep ]] && def_same && no_temp && no_lock'
fi

# ---- host closure on the candidate fails: state A after the manifest was written
if want closure; then
	fresh closure
	rm "$(find "$R/bin/cache" -name 'runc.arm64')"
	run
	state_a "candidate fails host closure (cached runc missing)" "fails host closure"
	check "closure failure: evidence ends with write-pins-exit: 1 after a state A result" \
		'[[ "$(evlast)" == "write-pins-exit: 1" ]] && grep -q "^RESULT: FAIL (state A" "$(evs)"'
	fresh closure2; mkdir "$R/cluster/flannel"; rm "$(find "$R/bin/cache" -name 'runc.arm64')"; run
	check "closure failure with an existing cluster/flannel: directory kept, manifest removed" \
		'[[ $rc -ne 0 && -d "$R/cluster/flannel" && ! -e "$R/$MAN" ]] && def_same && no_temp'
fi

# ---- faults around the publication point
if want faults; then
	fresh f-rename; wp LAB_TEST_FAULT=rename -- --run "$G3B"; state_a "fault at the rename" "cannot replace cluster/obs-cluster.env"
	fresh f-csize; wp LAB_TEST_FAULT=candidate-size -- --run "$G3B"; state_a "candidate with a changed size" "candidate changes OBS_W1_DISK"
	fresh f-cpin; wp LAB_TEST_FAULT=candidate-pin -- --run "$G3B"; state_a "candidate with a changed pin" "candidate pin OBS_K8S_VERSION differs"
	fresh f-sigbefore; wp LAB_TEST_FAULT=signal-before-publish -- --run "$G3B"
	check "signal before the mv: exit 143" '[[ $rc -eq 143 ]]'
	check "signal before the mv: state A (definition unchanged, no manifest, no temp, no lock)" 'def_same && no_manifest && no_temp && no_lock'
	fresh f-unread; wp LAB_TEST_FAULT=unreadable-before-publish -- --run "$G3B"; chmod u+r "$R/cluster/obs-cluster.env"
	check "definition unreadable at cleanup: manifest kept" '[[ $rc -ne 0 && -f "$R/$MAN" && "$out" == *"could not be read"* ]]'
	check "definition unreadable at cleanup: definition not replaced, no temp, lock removed" 'def_same && no_temp && no_lock'
	for f in after-publish signal-after-publish evidence-after-publish; do
		fresh "f-$f"
		wp LAB_TEST_FAULT="$f" -- --run "$G3B"
		chmod -R u+w "$R/evidence"
		check "$f: non-zero exit" '[[ $rc -ne 0 ]]'
		check "$f: state B (definition holds the pins, manifest kept)" 'published && [[ "$(sha "$R/$MAN")" == "$FL_SHA" ]]'
		check "$f: no temp file, lock removed" 'no_temp && no_lock && no_net'
		pub_sha="$(sha "$R/cluster/obs-cluster.env")"
		wp -- --run "$G3B"
		check "$f: a rerun is refused and changes nothing" \
			'[[ $rc -ne 0 && "$out" == *"pins already written"* && "$(sha "$R/cluster/obs-cluster.env")" == "$pub_sha" && -f "$R/$MAN" ]]'
	done
	fresh f-ev; wp LAB_TEST_FAULT=evidence-after-publish -- --run "$G3B"; chmod -R u+w "$R/evidence"
	check "evidence write fails after the mv: exit non-zero and no write-pins-exit line" \
		'[[ $rc -ne 0 && "$(evlast)" != write-pins-exit:* ]]'
	fresh f-last; wp LAB_TEST_FAULT=evidence-last-line -- --run "$G3B"; chmod -R u+w "$R/evidence"
	check "only the last evidence line fails: exit 74, RESULT kept, no write-pins-exit line" \
		'[[ $rc -eq 74 && "$(evlast)" == "RESULT: PINS WRITTEN"* ]] && published && [[ -f "$R/$MAN" ]] && no_lock'
	fresh f-after; wp LAB_TEST_FAULT=after-publish -- --run "$G3B"
	check "re-hash fails after the mv: evidence records state B" 'grep -q "^RESULT: FAIL after publication (state B" "$(evs)" && [[ "$(evlast)" == "write-pins-exit: 1" ]]'
fi

# ---- temp file collisions: every name mktemp may pick is taken (one-X
# templates), by FIFOs, broken links, links to a file outside and regular
# files. The run must refuse without opening or following any of them
# (a FIFO would block it), keep them all and leave state A.
# fill DIR PREFIX: one entry per name; the kind cycles. Names that collide
# on a case-insensitive file system are skipped.
fill() {
	local d="$1" pre="$2" c i=0
	# X first, as a FIFO: the name a fixed one-X template would use.
	for c in X {a..z} {A..Z} {0..9}; do
		[[ -e "$d/$pre$c" || -L "$d/$pre$c" ]] && continue
		case $((i % 4)) in
			0) mkfifo "$d/$pre$c" ;;
			1) ln -s "$WORK/nowhere-$c" "$d/$pre$c" ;;
			2) ln -s "$WORK/outside" "$d/$pre$c" ;;
			3) echo keep >"$d/$pre$c" ;;
		esac
		i=$((i + 1))
	done
}
listing() { (cd "$1" && find . -name "$2*" -exec ls -ld {} + | awk '{print $1, $NF}' | LC_ALL=C sort); }
# wp_limited ENV...: wp with a 20 s limit; sets hung=1 and kills the run if it blocks.
wp_limited() {
	hung=0 rc=0
	env "$@" LAB_ROOT="$R" PATH="$FAKE:$PATH" bash "$ROOT/scripts/cluster/write-pins.sh" --run "$G3B" >"$R.out" 2>&1 &
	local p=$! i
	for ((i = 0; i < 200; i++)); do kill -0 "$p" 2>/dev/null || break; /bin/sleep 0.1; done
	if kill -0 "$p" 2>/dev/null; then hung=1; pkill -KILL -P "$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null; fi
	wait "$p" || rc=$?
	out="$(cat "$R.out")"
}
if want collision; then
	echo outside >"$WORK/outside"
	fresh col1; mkdir "$R/cluster/flannel"; fill "$R/cluster/flannel" .write-pins.
	before="$(listing "$R/cluster/flannel" .write-pins.)"
	wp_limited LAB_TEST_TMP_ONE_X=1
	check "manifest temp names all taken: refused, not blocked" '[[ $hung -eq 0 && $rc -ne 0 && "$out" == *"cannot reserve a temp file in cluster/flannel"* ]]'
	check "manifest temp names all taken: every entry kept, same kind and target" '[[ "$(listing "$R/cluster/flannel" .write-pins.)" == "$before" ]]'
	check "manifest temp names all taken: nothing followed or written" '[[ "$(cat "$WORK/outside")" == outside && -z "$(find "$WORK" -maxdepth 1 -name "nowhere-*")" && ! -e "$R/$MAN" ]] && def_same && no_lock && no_net'
	fresh col2; fill "$R/cluster" .obs-cluster.env.write-pins.
	before="$(listing "$R/cluster" .obs-cluster.env.write-pins.)"
	wp_limited LAB_TEST_TMP_ONE_X=1
	check "candidate temp names all taken: refused, not blocked" '[[ $hung -eq 0 && $rc -ne 0 && "$out" == *"cannot reserve a temp file in cluster/"* ]]'
	check "candidate temp names all taken: every entry kept, same kind and target" '[[ "$(listing "$R/cluster" .obs-cluster.env.write-pins.)" == "$before" ]]'
	check "candidate temp names all taken: state A (manifest and cluster/flannel removed)" '[[ "$(cat "$WORK/outside")" == outside && ! -e "$R/cluster/flannel" ]] && def_same && no_lock && no_net'
	fresh col3; mkdir "$R/cluster/flannel"; mkfifo "$R/cluster/flannel/.write-pins.x"; ln -s "$WORK/outside" "$R/cluster/.obs-cluster.env.write-pins.y"
	wp_limited
	check "unrelated temp-like entries: the run succeeds and keeps them" '[[ $hung -eq 0 && $rc -eq 0 && -p "$R/cluster/flannel/.write-pins.x" && -L "$R/cluster/.obs-cluster.env.write-pins.y" ]] && published'
fi

# ---- through make: RUN reaches the script as one argument, never parsed by a shell
mk() { rc=0; out="$(env LAB_ROOT="$R" PATH="$FAKE:$PATH" make -s --no-print-directory -C "$ROOT" cluster-write-pins RUN="$1" 2>&1)" || rc=$?; }
if want make; then
	M="$WORK/marks"
	mkdir -p "$M"
	for v in "x; touch $M/a" "\$(touch $M/b)" "\`touch $M/c\`" "\$(shell touch $M/d)" "\${shell touch $M/e}" "$G3B; touch $M/f" "a'b" 'a"b' ""; do
		fresh make
		mk "$v"
		check "make RUN='$v': refused" '[[ $rc -ne 0 ]]'
		check "make RUN='$v': no command run, nothing written" \
			'[[ -z "$(command ls -A "$M")" && -z "$(evs)" ]] && def_same && no_manifest && no_lock && no_net'
		rm -rf "$R"
	done
	fresh make-ok
	mk "$G3B"
	check "make RUN=<G3b run>: pins written" '[[ $rc -eq 0 && "$(evlast)" == "write-pins-exit: 0" ]] && published && [[ "$(sha "$R/$MAN")" == "$FL_SHA" ]]'
fi

# ---- lock
if want lock; then
	fresh lock; mkdir -p "$R/bin/write-pins.lock"; echo other >"$R/bin/write-pins.lock/owner"; run
	check "lock held: refused" '[[ $rc -ne 0 && "$out" == *"lock bin/write-pins.lock exists"* ]]'
	check "lock held: the other lock kept, no evidence, definition unchanged" \
		'[[ "$(cat "$R/bin/write-pins.lock/owner")" == other && -z "$(evs)" ]] && def_same && no_manifest'
fi

# ---- links
if want links; then
	fresh link1; mv "$R/cluster" "$R/cluster.real"; ln -s cluster.real "$R/cluster"; run
	check "cluster/ is a link: refused, target unchanged" \
		'[[ $rc -ne 0 && "$out" == *"cluster/ is a link"* && "$(sha "$R/cluster.real/obs-cluster.env")" == "$BASE_DEF_SHA" && ! -e "$R/cluster.real/flannel" ]] && no_lock'
	fresh link2; mv "$R/cluster/obs-cluster.env" "$R/def.real"; ln -s ../def.real "$R/cluster/obs-cluster.env"; run
	check "obs-cluster.env is a link: refused, target unchanged" \
		'[[ $rc -ne 0 && "$out" == *"obs-cluster.env is a link"* && "$(sha "$R/def.real")" == "$BASE_DEF_SHA" ]] && no_manifest && no_lock'
	fresh link3; mkdir "$R/fl.real"; ln -s ../fl.real "$R/cluster/flannel"; run
	check "cluster/flannel is a link: refused, nothing written through it" \
		'[[ $rc -ne 0 && "$out" == *"cluster/flannel is a link"* && -z "$(command ls -A "$R/fl.real")" && -z "$(evs)" ]] && def_same && no_lock'
	fresh link4; mkdir "$R/cluster/flannel"; ln -s ../../nowhere "$R/$MAN"; run
	check "destination is a broken link: refused, link kept, nothing written" \
		'[[ $rc -ne 0 && "$out" == *"already exists (or is a link)"* && -L "$R/$MAN" && ! -e "$R/nowhere" ]] && def_same && no_temp && no_lock'
fi

echo "write-pins tests: $pass passed, $failc failed"
((failc == 0))
