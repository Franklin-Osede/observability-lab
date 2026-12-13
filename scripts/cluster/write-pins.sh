#!/usr/bin/env bash
# Write the T10b pins into cluster/obs-cluster.env (SPEC-001 T10b, G4).
# No network: sources no fetch code and calls no curl, gpg or registry tool.
# Writing tracked files needs the owner's approval; this script never
# commits.
#
# Usage: write-pins.sh --run <G3b run id>
#
# Design: bin/handoff/2026-12-13-g4-proposal.md, revision 2 (git-ignored).
# In this order, and any failure before the publication point leaves
# nothing behind:
#   -. --run must be a full G3b run id (phase "artifacts"); otherwise the run
#      stops before the lock, the evidence file or any path is formed.
#   0. Takes the lock bin/write-pins.lock (mkdir); refuses, touching
#      nothing, if it exists. A lock left by a killed process is removed by
#      the owner, never here. Refuses links (broken ones too) on cluster/,
#      cluster/obs-cluster.env and cluster/flannel. Creates the evidence
#      file evidence/dev/<date>-spec-001-t10b-pins[-N].txt (noclobber).
#   1. The G3b run passes the entry check (rp_verify_run) and its
#      staging lists proposed-pins.env and no metadata.env.
#   2. The first line of proposed-pins.env names a full G3a run id (phase
#      "metadata") and this G3b run; that G3a run passes the entry check.
#   3. proposed-pins.env passes the parser for the pins group and holds
#      exactly the pin keys, each once, nothing else.
#   4. cluster/obs-cluster.env passes the parser for definition and sizes,
#      holds no pin key ("pins already written" otherwise) and ends with the
#      pending block below.
#   5. The flannel manifest is copied from the staging to
#      cluster/flannel/<staged name> (destination must be absent), through a
#      temp file, after its hash and its two image references are checked.
#   6. A candidate definition (current lines without the pending block, a
#      comment block, the pins in list order) must pass the parser for every
#      group, keep every definition and size value, hold exactly the
#      proposed pins and pass host closure (cache and manifest).
#   7. Publication point: one mv of the candidate over
#      cluster/obs-cluster.env, then the file is hashed again.
#
# Cleanup (EXIT, and INT, TERM, HUP through it) decides from the live file,
# not from a flag: the manifest and a cluster/flannel created by this run are
# removed only when cluster/obs-cluster.env is read and holds no
# OBS_FLANNEL_MANIFEST line for them; a read error keeps them. So a failure
# before the mv (state A) leaves nothing, and a failure after it (state B:
# re-hash, evidence write, signal) keeps both files for review; a rerun is
# then refused. Exit 0 only if every step and the last evidence line were
# written; the evidence ends with "write-pins-exit: <rc>".
#
# Test-only: LAB_TEST_TMP_ONE_X=1 makes the temp name templates end in one
# "X", so a test can fill every name mktemp may pick (collision tests).
# Fault injection: LAB_TEST_FAULT=rename | signal-before-publish |
# unreadable-before-publish | after-publish | signal-after-publish |
# evidence-after-publish | evidence-last-line | candidate-size |
# candidate-pin (used by
# tests/write_pins_test.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"
# shellcheck source=scripts/lib/resolve-core.sh
source "$ROOT/scripts/lib/resolve-core.sh"

WP_G3B_RE='^[0-9]{8}T[0-9]{6}Z-artifacts-[0-9a-f]{6}$'
WP_G3A_RE='^[0-9]{8}T[0-9]{6}Z-metadata-[0-9a-f]{6}$'
WP_HEADER_RE='^# Proposed pins from G3a run ([^ ]+) and G3b run ([^ ]+) \(SPEC-001 T10b\)\. Review before G4\.$'
WP_PENDING='# Pins (FR-009) are written in T10b from verified downloads. Until then the
# host-closure check refuses this file ("missing key"), so provisioning cannot
# start.'

WP_LOCK="$LAB_ROOT/bin/write-pins.lock"
WP_CLUSTER="$LAB_ROOT/cluster"
WP_DEF="$LAB_ROOT/cluster/obs-cluster.env"
WP_FLDIR="$LAB_ROOT/cluster/flannel"
WP_LOCK_OWNED="" WP_EV="" WP_REASON="" WP_CAND="" WP_MAN_TMP="" WP_MAN="" WP_MAN_REL=""
WP_MAN_CREATED="" WP_DIR_CREATED=""

say() { echo "write-pins: $*" >&2; }

# wp_log LINE: evidence and stderr; a failed append is a failure.
wp_log() {
	echo "write-pins: $*" >&2
	printf '%s\n' "$*" >>"$WP_EV" || { WP_REASON="cannot write the evidence file"; exit 1; }
}

wp_die() {
	WP_REASON="$*"
	exit 1
}

wp_fault() { [[ "${LAB_TEST_FAULT:-}" == "$1" ]]; }

# shellcheck disable=SC2329 # invoked by the EXIT trap
wp_on_exit() {
	local rc=$? s=1 state=A
	set +e
	[[ -n "$WP_CAND" ]] && rm -f "$WP_CAND"
	[[ -n "$WP_MAN_TMP" ]] && rm -f "$WP_MAN_TMP"
	# Published or not is read from the live file: 0 named, 1 read and not
	# named, 2 not readable (kept, as if published).
	if [[ -n "$WP_MAN_REL" ]]; then
		grep -qxF "OBS_FLANNEL_MANIFEST=$WP_MAN_REL" "$WP_DEF" 2>/dev/null
		s=$?
		((s == 1)) || state=B
	fi
	if [[ -n "$WP_MAN_CREATED$WP_DIR_CREATED" ]]; then
		if ((s == 1)); then
			# Read, and not published: remove what this run created, newest first.
			[[ -n "$WP_MAN_CREATED" ]] && rm -f "$WP_MAN"
			[[ -n "$WP_DIR_CREATED" ]] && rmdir "$WP_FLDIR" 2>/dev/null
		elif ((s == 0)); then
			say "cluster/obs-cluster.env names $WP_MAN_REL: manifest kept"
		else
			say "cluster/obs-cluster.env could not be read: manifest kept for review"
		fi
	fi
	if [[ -n "$WP_EV" ]]; then
		if ((rc != 0)); then
			[[ -n "$WP_REASON" ]] || WP_REASON="$(cat "$RP_TMP/reason" 2>/dev/null || echo "exit $rc")"
			if [[ "$state" == B ]]; then
				say "RESULT: FAIL after publication (state B: both files kept for review): $WP_REASON"
				printf 'RESULT: FAIL after publication (state B: both files kept for review): %s\n' "$WP_REASON" >>"$WP_EV" 2>/dev/null
			else
				say "RESULT: FAIL (state A: nothing written): $WP_REASON"
				printf 'RESULT: FAIL (state A: nothing written): %s\n' "$WP_REASON" >>"$WP_EV" 2>/dev/null
			fi
		fi
		printf 'write-pins-exit: %s\n' "$rc" >>"$WP_EV" 2>/dev/null || {
			say "cannot write the last evidence line"
			((rc != 0)) || rc=74
		}
	fi
	[[ -n "${RP_TMP:-}" ]] && rm -rf "$RP_TMP"
	[[ -n "$WP_LOCK_OWNED" ]] && rm -rf "$WP_LOCK"
	exit "$rc"
}

RUN=""
while (($#)); do
	case "$1" in
		--run) RUN="${2:-}"; shift 2 || { say "--run needs a value"; exit 2; } ;;
		*) say "usage: write-pins.sh --run <G3b run id>"; exit 2 ;;
	esac
done

# The id is checked before the lock, the evidence file or any path is
# formed, so an invalid value has no side effect at all.
[[ "$RUN" =~ $WP_G3B_RE ]] || { say "REFUSED: --run is not a G3b run id (<UTC time>-artifacts-<6 hex>)"; exit 2; }

trap wp_on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ---- 0. lock, links, evidence
[[ ! -L "$LAB_ROOT/bin" ]] || { say "REFUSED: bin is a link"; exit 2; }
mkdir -p "$LAB_ROOT/bin" || { say "cannot create bin"; exit 2; }
if mkdir "$WP_LOCK" 2>/dev/null; then
	WP_LOCK_OWNED=1
else
	say "REFUSED: lock $(rp_rel "$WP_LOCK") exists (another G4 run, or one that was killed: check, then remove it by hand)"
	exit 2
fi
printf 'pid: %s\nstarted: %s\n' "$$" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$WP_LOCK/owner"
RP_TMP="$(mktemp -d)"

[[ ! -L "$WP_CLUSTER" && -d "$WP_CLUSTER" ]] || { say "REFUSED: cluster/ is a link or not a directory"; exit 2; }
[[ ! -L "$WP_DEF" && -f "$WP_DEF" ]] || { say "REFUSED: cluster/obs-cluster.env is a link or not a regular file"; exit 2; }
[[ ! -L "$WP_FLDIR" ]] || { say "REFUSED: cluster/flannel is a link"; exit 2; }
[[ ! -e "$WP_FLDIR" || -d "$WP_FLDIR" ]] || { say "REFUSED: cluster/flannel is not a directory"; exit 2; }

evdir="$LAB_ROOT/evidence/dev"
[[ ! -L "$LAB_ROOT/evidence" && ! -L "$evdir" ]] || { say "REFUSED: evidence/dev is a link"; exit 2; }
mkdir -p "$evdir" || { say "cannot create evidence/dev"; exit 2; }
base="$(date +%Y-%m-%d)-spec-001-t10b-pins" name="$base.txt" n=1
set -C
until { : >"$evdir/$name"; } 2>/dev/null; do
	n=$((n + 1))
	((n <= 99)) || { set +C; say "no free evidence file name for $base"; exit 2; }
	name="$base-$n.txt"
done
set +C
WP_EV="$evdir/$name"
say "evidence: evidence/dev/$name"
wp_log "G4 write-pins (SPEC-001 T10b): writes the pins of a G3b run into cluster/obs-cluster.env. No network."
wp_log "date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
wp_log "revision: $(git -C "$ROOT" rev-parse HEAD 2>/dev/null || echo unknown)"
wp_log "run: $RUN"

# ---- 1. G3b run
g3b="$LAB_ROOT/bin/t10b/$RUN"
rp_verify_run "$g3b"
g3b_ev="$RP_VERIFIED_EVIDENCE"
wp_log "  ok: G3b run $RUN: run.ok, manifest hash, every staged file and its evidence ($g3b_ev) verified"
grep -qE '^[0-9a-f]{64}  proposed-pins\.env$' "$g3b/stage-manifest.sha256" || wp_die "the run lists no proposed-pins.env: not a G3b run"
! grep -qE '  metadata\.env$' "$g3b/stage-manifest.sha256" || wp_die "the run lists metadata.env: not a G3b run"
pp="$g3b/proposed-pins.env"

# ---- 2. G3a run named by the G3b run
[[ "$(head -n 1 "$pp")" =~ $WP_HEADER_RE ]] || wp_die "proposed-pins.env has no header naming its G3a and G3b runs"
g3a_id="${BASH_REMATCH[1]}"
[[ "${BASH_REMATCH[2]}" == "$RUN" ]] || wp_die "proposed-pins.env names another G3b run"
[[ "$g3a_id" =~ $WP_G3A_RE ]] || wp_die "proposed-pins.env names no valid G3a run id"
rp_verify_run "$LAB_ROOT/bin/t10b/$g3a_id"
g3a_ev="$RP_VERIFIED_EVIDENCE"
wp_log "  ok: G3a run $g3a_id: run.ok, manifest hash, every staged file and its evidence ($g3a_ev) verified"

# ---- 3. proposed pins: exactly the pin keys
lab_read_cluster_def "$pp" pins 2>"$RP_TMP/parse" || wp_die "proposed-pins.env refused by the parser: $(cat "$RP_TMP/parse")"
nlines=0
while IFS= read -r line || [[ -n "$line" ]]; do
	[[ -z "$line" || "$line" == \#* ]] && continue
	k="${line%%=*}"
	[[ " ${LAB_CLUSTER_DEF_PINS[*]} " == *" $k "* ]] || wp_die "proposed-pins.env holds $k, which is not a pin"
	nlines=$((nlines + 1))
done <"$pp"
((nlines == ${#LAB_CLUSTER_DEF_PINS[@]})) || wp_die "proposed-pins.env holds $nlines keys, not ${#LAB_CLUSTER_DEF_PINS[@]}"
for k in "${LAB_CLUSTER_DEF_PINS[@]}"; do printf -v "WP_P_$k" '%s' "${!k}"; done
wp_log "  ok: proposed-pins.env: exactly the ${#LAB_CLUSTER_DEF_PINS[@]} pin keys, typed values (project parser)"

# ---- 4. current definition
before="$(rp_sha "$WP_DEF")"
for k in "${LAB_CLUSTER_DEF_PINS[@]}"; do
	! grep -q "^$k=" "$WP_DEF" || wp_die "pins already written: cluster/obs-cluster.env holds $k"
done
lab_read_cluster_def "$WP_DEF" definition sizes 2>"$RP_TMP/parse" || wp_die "cluster/obs-cluster.env refused by the parser: $(cat "$RP_TMP/parse")"
for k in "${LAB_CLUSTER_DEF_DEFINITION[@]}" "${LAB_CLUSTER_DEF_SIZES[@]}"; do printf -v "WP_D_$k" '%s' "${!k}"; done
deflines="$(wc -l <"$WP_DEF" | tr -d ' ')"
[[ "$(tail -n 3 "$WP_DEF")" == "$WP_PENDING" && "$(tail -c 1 "$WP_DEF" | od -An -c | tr -d ' ')" == '\n' ]] ||
	wp_die "cluster/obs-cluster.env does not end with the pending pins block"
wp_log "  ok: cluster/obs-cluster.env: definition and sizes valid, no pin, pending block at the end (sha256 $before)"

# ---- 5. flannel manifest
WP_MAN_REL="$WP_P_OBS_FLANNEL_MANIFEST"
mname="$(basename "$WP_MAN_REL")"
[[ "$mname" =~ ^[A-Za-z0-9._-]+\.ya?ml$ && "$WP_MAN_REL" == "cluster/flannel/$mname" ]] ||
	wp_die "OBS_FLANNEL_MANIFEST is not cluster/flannel/<file>.yml"
staged="$g3b/$mname"
[[ -f "$staged" && ! -L "$staged" ]] || wp_die "the run has no staged $mname"
[[ "$(rp_sha "$staged")" == "$WP_P_OBS_FLANNEL_MANIFEST_SHA256" ]] || wp_die "staged $mname does not hash to OBS_FLANNEL_MANIFEST_SHA256"
images="$(sed -nE 's/^[[:space:]]*(- )?image:[[:space:]]*["'\'']?([^"'\''[:space:]]+)["'\'']?[[:space:]]*$/\2/p' "$staged" | sort -u | xargs)"
want="$(printf '%s\n' "$WP_P_OBS_IMG_FLANNEL" "$WP_P_OBS_IMG_FLANNEL_CNI" | sort -u | xargs)"
[[ "$images" == "$want" ]] || wp_die "staged $mname images [$images] are not exactly the two pinned flannel images"
WP_MAN="$LAB_ROOT/$WP_MAN_REL"
[[ ! -L "$WP_MAN" && ! -e "$WP_MAN" ]] || wp_die "$WP_MAN_REL already exists (or is a link): nothing overwritten"
[[ ! -L "$WP_FLDIR" ]] || wp_die "cluster/flannel is a link"
if [[ ! -d "$WP_FLDIR" ]]; then
	WP_DIR_CREATED=1
	mkdir "$WP_FLDIR" || wp_die "cannot create cluster/flannel"
fi
# Temp files are reserved with mktemp (created with O_EXCL: any existing
# entry, a link, a broken link or a FIFO, is refused without being opened
# or followed) and only then recorded for cleanup, so a path this run did
# not create is never removed. mktemp creates mode 0600; the published
# files get 0644.
WP_TMP_X=XXXXXXXX
[[ "${LAB_TEST_TMP_ONE_X:-}" == 1 ]] && WP_TMP_X=X
tmp="$(mktemp "$WP_FLDIR/.write-pins.$WP_TMP_X")" || wp_die "cannot reserve a temp file in cluster/flannel (mktemp); existing entries kept"
WP_MAN_TMP="$tmp"
[[ -f "$WP_MAN_TMP" && ! -L "$WP_MAN_TMP" && ! -s "$WP_MAN_TMP" ]] || wp_die "reserved temp file is not an empty regular file"
chmod 0644 "$WP_MAN_TMP" || wp_die "cannot set the mode of the temp file"
cat "$staged" >"$WP_MAN_TMP" || wp_die "cannot write a temp file in cluster/flannel"
[[ -f "$WP_MAN_TMP" && ! -L "$WP_MAN_TMP" && "$(rp_sha "$WP_MAN_TMP")" == "$WP_P_OBS_FLANNEL_MANIFEST_SHA256" ]] ||
	wp_die "manifest copy does not hash to its pin"
[[ ! -L "$WP_MAN" && ! -e "$WP_MAN" ]] || wp_die "$WP_MAN_REL appeared during the run"
WP_MAN_CREATED=1
mv "$WP_MAN_TMP" "$WP_MAN" || wp_die "cannot publish $WP_MAN_REL"
WP_MAN_TMP=""
[[ -f "$WP_MAN" && ! -L "$WP_MAN" && "$(rp_sha "$WP_MAN")" == "$WP_P_OBS_FLANNEL_MANIFEST_SHA256" ]] ||
	wp_die "$WP_MAN_REL does not hash to its pin after the copy"
wp_log "  ok: $WP_MAN_REL written from the staging: sha256 $WP_P_OBS_FLANNEL_MANIFEST_SHA256, images by digest"

# ---- 6. candidate definition
tmp="$(mktemp "$WP_CLUSTER/.obs-cluster.env.write-pins.$WP_TMP_X")" || wp_die "cannot reserve a temp file in cluster/ (mktemp); existing entries kept"
WP_CAND="$tmp"
[[ -f "$WP_CAND" && ! -L "$WP_CAND" && ! -s "$WP_CAND" ]] || wp_die "reserved candidate file is not an empty regular file"
chmod 0644 "$WP_CAND" || wp_die "cannot set the mode of the candidate file"
{
	sed -n "1,$((deflines - 3))p" "$WP_DEF"
	cat <<EOF
# Pins (FR-009), written by G4 (scripts/cluster/write-pins.sh) from G3a run
# $g3a_id ($g3a_ev)
# and G3b run $RUN ($g3b_ev).
# Do not edit by hand: a change needs new evidence. Trust limits:
# - images: index and linux/arm64 manifest digests read over HTTPS; no
#   signature is checked (Q2).
# - Kubernetes apt key: trust on first use over HTTPS, then fixed by
#   OBS_K8S_APT_KEY_SHA256 (Q6).
# - containerd systemd unit: content at a pinned commit read over HTTPS,
#   hash recorded on first use.
# - runc: signature checked against the runc repository keyring, which comes
#   from the same origin as runc.
# - Ubuntu image: newest release at the first resolution, then fixed (Q3).
EOF
	for k in "${LAB_CLUSTER_DEF_PINS[@]}"; do
		v="WP_P_$k"
		printf '%s=%s\n' "$k" "${!v}"
	done
} >"$WP_CAND" || wp_die "cannot write the candidate definition"
[[ -f "$WP_CAND" && ! -L "$WP_CAND" ]] || wp_die "candidate definition is not a regular file"
if wp_fault candidate-size || wp_fault candidate-pin; then
	[[ "$LAB_TEST_FAULT" == candidate-size ]] && sed -i.bak 's/^OBS_W1_DISK=.*/OBS_W1_DISK=16G/' "$WP_CAND"
	[[ "$LAB_TEST_FAULT" == candidate-pin ]] && sed -i.bak 's/^OBS_K8S_VERSION=.*/OBS_K8S_VERSION=1.37.3/' "$WP_CAND"
	rm -f "$WP_CAND.bak"
fi
lab_read_cluster_def "$WP_CAND" definition sizes pins 2>"$RP_TMP/parse" || wp_die "candidate refused by the parser: $(cat "$RP_TMP/parse")"
for k in "${LAB_CLUSTER_DEF_DEFINITION[@]}" "${LAB_CLUSTER_DEF_SIZES[@]}"; do
	v="WP_D_$k"
	[[ "${!k}" == "${!v}" ]] || wp_die "candidate changes $k"
done
for k in "${LAB_CLUSTER_DEF_PINS[@]}"; do
	v="WP_P_$k"
	[[ "${!k}" == "${!v}" ]] || wp_die "candidate pin $k differs from proposed-pins.env"
done
LAB_CLUSTER_DEF_FILE="$WP_CAND" lab_check_host_closure 2>"$RP_TMP/closure" || wp_die "candidate fails host closure: $(cat "$RP_TMP/closure")"
cand="$(rp_sha "$WP_CAND")"
wp_log "  ok: candidate: definition and sizes unchanged, exactly the ${#LAB_CLUSTER_DEF_PINS[@]} proposed pins, host closure passed (sha256 $cand)"

# ---- 7. publication point
wp_fault signal-before-publish && kill -TERM $$
wp_fault unreadable-before-publish && chmod a-r "$WP_DEF" && wp_die "test fault: definition unreadable"
[[ ! -L "$WP_DEF" && -f "$WP_DEF" ]] || wp_die "cluster/obs-cluster.env became a link"
if wp_fault rename; then false; else mv "$WP_CAND" "$WP_DEF"; fi || wp_die "cannot replace cluster/obs-cluster.env"
WP_CAND=""
wp_fault signal-after-publish && kill -TERM $$
after="$(rp_sha "$WP_DEF")"
wp_fault after-publish && after=0
[[ "$after" == "$cand" ]] || wp_die "cluster/obs-cluster.env does not hash to the candidate after the rename"
wp_fault evidence-after-publish && chmod a-w "$WP_EV"
wp_log "  ok: cluster/obs-cluster.env replaced: sha256 before $before, after $after"
wp_log "RESULT: PINS WRITTEN (${#LAB_CLUSTER_DEF_PINS[@]} pins, $WP_MAN_REL)"
wp_fault evidence-last-line && chmod a-w "$WP_EV"
exit 0
