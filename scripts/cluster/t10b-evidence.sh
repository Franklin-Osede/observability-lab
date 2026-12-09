#!/usr/bin/env bash
# Evidence wrapper for the T10b resolver (SPEC-001 T10b; plan section 6).
# Network (through the resolver): each run needs the owner's approval.
#
# Usage: t10b-evidence.sh metadata|artifacts [resolver options]
#
# 1. Creates evidence/dev/<date>-spec-001-t10b-<phase>.txt with noclobber;
#    if the name exists, the next free -2, -3, ... (never overwrites).
# 2. Runs scripts/cluster/resolve-pins.sh with --evidence and a new --run-id.
# 3. Appends "resolver-exit: <rc>" (the resolver's code) and re-reads it.
# 4. Only if rc is 0: checks marker.pending (regular file, M equal to the
#    SHA-256 of stage-manifest.sha256, itself a regular file, not a link)
#    and publishes it with
#    mv marker.pending run.ok, the single place run.ok is created.
#
# Exit: 0 only if all of the above succeeded; otherwise the resolver's code
# if it failed, else 70 (append failed), 71 (re-read failed), 72 (marker
# missing or M mismatch), 73 (publication failed). run.ok is never created
# on failure.
#
# T10B_RESOLVER overrides the resolver path (tests only; a run published
# this way still has to pass the entry check of the next phase).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LAB_ROOT="${LAB_ROOT:-$ROOT}"
RESOLVER="${T10B_RESOLVER:-$ROOT/scripts/cluster/resolve-pins.sh}"

say() { echo "t10b-evidence: $*" >&2; }

PHASE="${1:-}"
[[ "$PHASE" == metadata || "$PHASE" == artifacts ]] || { say "usage: t10b-evidence.sh metadata|artifacts [options]"; exit 2; }
shift

dir="$LAB_ROOT/evidence/dev"
mkdir -p "$dir" || { say "cannot create evidence/dev"; exit 2; }
base="$(date +%Y-%m-%d)-spec-001-t10b-$PHASE"
name="$base.txt" n=1
set -C
until { : >"$dir/$name"; } 2>/dev/null; do
	n=$((n + 1))
	((n <= 99)) || { set +C; say "no free evidence file name for $base"; exit 2; }
	name="$base-$n.txt"
done
set +C
EV="$dir/$name" EV_REL="evidence/dev/$name"
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$PHASE-$(od -An -N3 -tx1 /dev/urandom | tr -d ' \n')"
RUN_DIR="$LAB_ROOT/bin/t10b/$RUN_ID"
say "evidence: $EV_REL; run: $RUN_ID"

rc=0
bash "$RESOLVER" "$PHASE" --evidence "$EV_REL" --run-id "$RUN_ID" "$@" || rc=$?

refuse() { # CODE REASON
	rm -f "$RUN_DIR/marker.pending"
	if [[ "$1" == 72 || "$1" == 73 ]]; then
		printf 'marker: NOT published (%s)\n' "$2" >>"$EV" 2>/dev/null || true
	fi
	say "run.ok NOT published: $2 (exit $1)"
	exit "$1"
}
code_or() { if ((rc != 0)); then echo "$rc"; else echo "$1"; fi; }

printf 'resolver-exit: %s\n' "$rc" >>"$EV" 2>/dev/null || refuse "$(code_or 70)" "cannot append resolver-exit to the evidence"
last="$(tail -n 1 "$EV" 2>/dev/null)" || last=""
[[ "$last" == "resolver-exit: $rc" ]] || refuse "$(code_or 71)" "evidence re-read does not end with resolver-exit: $rc"
((rc == 0)) || refuse "$rc" "resolver exited $rc"

m="$RUN_DIR/marker.pending"
[[ -f "$m" && ! -L "$m" ]] || refuse 72 "marker.pending missing or not a regular file"
want="$(sed -n 's/^manifest-sha256: //p' "$m")"
[[ "$want" =~ ^[0-9a-f]{64}$ ]] || refuse 72 "marker.pending has no valid manifest hash"
[[ -f "$RUN_DIR/stage-manifest.sha256" && ! -L "$RUN_DIR/stage-manifest.sha256" ]] || refuse 72 "stage-manifest.sha256 missing or not a regular file"
got="$(shasum -a 256 "$RUN_DIR/stage-manifest.sha256" | awk '{print $1}')"
[[ "$got" == "$want" ]] || refuse 72 "manifest hash in marker.pending differs from stage-manifest.sha256"
mv "$m" "$RUN_DIR/run.ok" 2>/dev/null || refuse 73 "mv marker.pending run.ok failed"
[[ -f "$RUN_DIR/run.ok" && ! -e "$m" ]] || refuse 73 "run.ok not present after the rename"
say "run.ok published for $RUN_ID"
exit 0
