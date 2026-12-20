#!/usr/bin/env bash
# Resolve the real FR-009 pins for obs-lab (SPEC-001 T10b). Network: every
# phase needs the owner's approval. Always run through
# scripts/cluster/t10b-evidence.sh, which creates the evidence file, passes
# --evidence and --run-id, records the exit code and publishes run.ok.
#
# Usage: resolve-pins.sh metadata  --evidence FILE --run-id ID [--ubuntu-release YYYYMMDD]
#                        --flannel-version vX.Y.Z --flannel-manifest-sha256 HEX
#                        [--k8s-key-sha256 HEX]
#                        [--registry-redirect-host HOST]
#        resolve-pins.sh artifacts --evidence FILE --run-id ID --run G3A-RUN-ID
#                        --k8s-key-sha256 HEX [--registry-redirect-host HOST]
#
# metadata (G3a, requests R1-R52): small files only, written to the new
# staging directory bin/t10b/<run-id>/; the cache is not written. Ends with
# metadata.env, provenance.tsv, stage-manifest.sha256 and marker.pending.
# artifacts (G3b, R54-R60): refused unless the G3a run passes the entry
# check (run.ok, manifest hash, every staged file, evidence); downloads the
# containerd tarball, runc, the cloud image and four Kubernetes packages into
# the cache, publishes the apt key, the containerd unit and the kubernetes-cni
# package from the G3a staging, writes
# proposed-pins.env and the flannel manifest with digest references. Never
# writes cluster/obs-cluster.env (that is G4, a reviewed commit).
#
# The resolver never creates run.ok and never writes an exit code to the
# evidence. Plan: bin/handoff/2026-12-07-t10b-plan-v7.md (git-ignored);
# trust basis of each check: plan section 3.
#
# Ubuntu signing key (open item O1, closed 2026-12-07): read on 2026-12-07 at
# https://ubuntu.com/docs/public-images/public-images-how-to/verify-image-checksum/
# ("Verify an image checksum", section "Check if you have the public key"):
# "Here, D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81 is the public ID of the
# signing key used by Ubuntu." The page ties the key to cloud images through
# its workflow (SHA256SUMS and SHA256SUMS.gpg from cloud-images.ubuntu.com).
# It fetches the key from keyserver.ubuntu.com over hkp://; R1 uses https://
# to the same host and checks the full fingerprint.
#
# Test-only fault injection: LAB_TEST_FAULT=close-write|close-reread makes
# the closing sequence fail at that step (used by tests/resolve_pins_test.sh).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"
# shellcheck source=scripts/lib/fetch.sh
source "$ROOT/scripts/lib/fetch.sh"
# shellcheck source=scripts/lib/resolve-core.sh
source "$ROOT/scripts/lib/resolve-core.sh"
# shellcheck source=scripts/lib/resolve-g3a.sh
source "$ROOT/scripts/lib/resolve-g3a.sh"

RP_UBUNTU_FPR=D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81
RP_UBUNTU_BASE=https://cloud-images.ubuntu.com/releases/noble
RP_IMG=ubuntu-24.04-server-cloudimg-arm64.img
RP_K8S_VERSION=1.37.2
RP_APT=https://pkgs.k8s.io/core:/stable:/v1.37/deb
RP_APT_REDIRECT=prod-cdn.packages.k8s.io
RP_CONTAINERD_VERSION=2.2.1
RP_CNI_MAX_SIZE=104857600
RP_PKG_KEYS="kubeadm kubelet kubectl cri-tools kubernetes-cni"

usage() {
	sed -n '7,12p' "$0" >&2
	exit 2
}

PHASE="${1:-}"
[[ "$PHASE" == metadata || "$PHASE" == artifacts ]] || usage
shift
EV_ARG="" RUN_ID="" UBUNTU_RELEASE="" FLANNEL_VERSION="" FLANNEL_MANIFEST_SHA256="" K8S_KEY_SHA256="" RP_REGISTRY_REDIRECT_HOST="" G3A_RUN=""
while (($#)); do
	[[ $# -ge 2 ]] || usage
	case "$1" in
		--evidence) EV_ARG="$2" ;;
		--run-id) RUN_ID="$2" ;;
		--ubuntu-release) UBUNTU_RELEASE="$2" ;;
		--flannel-version) FLANNEL_VERSION="$2" ;;
		--flannel-manifest-sha256) FLANNEL_MANIFEST_SHA256="$2" ;;
		--k8s-key-sha256) K8S_KEY_SHA256="$2" ;;
		--registry-redirect-host) RP_REGISTRY_REDIRECT_HOST="$2" ;;
		--run) G3A_RUN="$2" ;;
		*) usage ;;
	esac
	shift 2
done

pre_die() {
	echo "resolve-pins: REFUSED: $*" >&2
	exit 2
}
RUN_RE='^[0-9]{8}T[0-9]{6}Z-(metadata|artifacts)-[0-9a-f]{6}$'
[[ "$RUN_ID" =~ $RUN_RE && "$RUN_ID" == *"-$PHASE-"* ]] || pre_die "--run-id missing or malformed"
[[ "$EV_ARG" =~ ^evidence/dev/[0-9]{4}-[0-9]{2}-[0-9]{2}-spec-001-t10b-$PHASE(-[0-9]+)?\.txt$ ]] ||
	pre_die "--evidence must be evidence/dev/<date>-spec-001-t10b-${PHASE}[-N].txt"
RP_EV="$LAB_ROOT/$EV_ARG"
[[ -f "$RP_EV" && ! -L "$RP_EV" && ! -s "$RP_EV" ]] || pre_die "evidence file must exist and be empty (created by t10b-evidence.sh)"
[[ -z "$UBUNTU_RELEASE" || "$UBUNTU_RELEASE" =~ ^[0-9]{8}$ ]] || pre_die "--ubuntu-release must be YYYYMMDD"
[[ -z "$FLANNEL_VERSION" || "$FLANNEL_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || pre_die "--flannel-version must be vX.Y.Z"
[[ -z "$FLANNEL_MANIFEST_SHA256" || "$FLANNEL_MANIFEST_SHA256" =~ ^[0-9a-f]{64}$ ]] || pre_die "--flannel-manifest-sha256 must be 64 hex characters"
[[ -z "$K8S_KEY_SHA256" || "$K8S_KEY_SHA256" =~ ^[0-9a-f]{64}$ ]] || pre_die "--k8s-key-sha256 must be 64 hex characters"
[[ -z "$RP_REGISTRY_REDIRECT_HOST" || "$RP_REGISTRY_REDIRECT_HOST" =~ ^[a-z0-9-]+(\.[a-z0-9-]+)+$ ]] ||
	pre_die "--registry-redirect-host must be one exact host name"
if [[ "$PHASE" == artifacts ]]; then
	[[ "$G3A_RUN" =~ $RUN_RE && "$G3A_RUN" == *-metadata-* ]] || pre_die "--run must name a G3a (metadata) run"
	[[ -n "$K8S_KEY_SHA256" ]] || pre_die "--k8s-key-sha256 is required for artifacts"
	[[ -z "$UBUNTU_RELEASE$FLANNEL_VERSION$FLANNEL_MANIFEST_SHA256" ]] || pre_die "artifacts takes the release and flannel version from the G3a run"
else
	[[ -z "$G3A_RUN" ]] || pre_die "--run is only for artifacts"
	# Amendment A3: flannel is chosen by an approved observation, never "latest".
	[[ -n "$FLANNEL_VERSION" && -n "$FLANNEL_MANIFEST_SHA256" ]] ||
		pre_die "metadata needs --flannel-version and --flannel-manifest-sha256 from the approved flannel observation (amendment A3)"
fi

RP_RUN_DIR="$LAB_ROOT/bin/t10b/$RUN_ID"
RP_TMP="$(mktemp -d)"
chmod 700 "$RP_TMP"
LAB_FETCH_TMPDIR="$RP_TMP/fetch"
CACHE="$LAB_CACHE_DIR"
RP_DONE="" RP_NEW_CACHE_DIRS=() RP_REMOVE_ON_FAIL=()

# ---- state

cache_listing() { rp_listing "$CACHE"; }

# shellcheck disable=SC2329 # invoked by the EXIT trap
rp_on_exit() {
	local rc=$? reason i
	set +e
	lab_fetch_cleanup
	if [[ -z "$RP_DONE" ]]; then
		rm -f "$RP_RUN_DIR/marker.pending" "$RP_RUN_DIR/marker.pending.tmp" "${RP_REMOVE_ON_FAIL[@]}" 2>/dev/null
		find "$CACHE" -name '.part.*' -newer "$RP_TMP/start" -exec rm -f {} + 2>/dev/null
		# Newest first: an entry directory goes before the cache it was made in.
		for ((i = ${#RP_NEW_CACHE_DIRS[@]} - 1; i >= 0; i--)); do rmdir "${RP_NEW_CACHE_DIRS[i]}" 2>/dev/null; done
		reason="$RP_FAIL_REASON"
		[[ -z "$reason" && -s "$RP_TMP/reason" ]] && reason="$(head -1 "$RP_TMP/reason")"
		[[ -n "$reason" ]] || reason="unexpected error (exit $rc)"
		write_after
		rp_log "RESULT: FAIL at $RP_STEP: $reason"
		((rc != 0)) || rc=1
	fi
	rm -rf "$RP_TMP"
	exit "$rc"
}

write_after() {
	cache_listing >"$RP_TMP/cache.after"
	rp_log "--- AFTER STATE"
	rp_log "staging: $(rp_rel "$RP_RUN_DIR")"
	rp_listing "$RP_RUN_DIR" | sed 's/^/  /' | while IFS= read -r l; do rp_log "$l"; done
	rp_log "cache: $(rp_rel "$CACHE")"
	sed 's/^/  /' "$RP_TMP/cache.after" | while IFS= read -r l; do rp_log "$l"; done
	cache_diff
	rp_log "cache difference: added: [${RP_ADDED% }] changed: [${RP_CHANGED% }] removed: [${RP_REMOVED% }]"
	rp_log "--- END AFTER STATE"
}

# cache_diff: RP_ADDED, RP_CHANGED, RP_REMOVED (paths) from before/after.
cache_diff() {
	local p
	RP_ADDED="" RP_CHANGED="" RP_REMOVED=""
	while IFS= read -r p; do
		if ! awk -v p="$p" '$1 == p {f = 1} END {exit !f}' "$RP_TMP/cache.before"; then RP_ADDED+="$p "
		elif [[ "$(awk -v p="$p" '$1 == p' "$RP_TMP/cache.before")" != "$(awk -v p="$p" '$1 == p' "$RP_TMP/cache.after")" ]]; then RP_CHANGED+="$p "; fi
	done < <(awk '{print $1}' "$RP_TMP/cache.after")
	while IFS= read -r p; do
		awk -v p="$p" '$1 == p {f = 1} END {exit !f}' "$RP_TMP/cache.after" || RP_REMOVED+="$p "
	done < <(awk '{print $1}' "$RP_TMP/cache.before")
}

tool_version() {
	local v
	if [[ "$1" == ar ]] && command -v ar >/dev/null 2>&1; then
		echo "ar: present (no version option)"
	elif command -v "$1" >/dev/null 2>&1; then
		v="$("$1" --version 2>&1 | head -1)" || true
		echo "$1: ${v:-present (no --version)}"
	else
		echo "$1: not found"
	fi
}

preflight() {
	local rev status other t d
	: >"$RP_TMP/start"
	cache_listing >"$RP_TMP/cache.before"
	rp_log "SPEC-001 T10b resolver, phase $PHASE ($([[ $PHASE == metadata ]] && echo G3a || echo G3b))"
	rp_log "run-id: $RUN_ID"
	rp_log "date (UTC): $(date -u +%Y-%m-%dT%H:%M:%SZ)"
	RP_STEP=R0
	rev="$(git -C "$LAB_ROOT" rev-parse HEAD 2>/dev/null)" || rp_die "cannot read the revision"
	status="$(git -C "$LAB_ROOT" status --porcelain --untracked-files=all 2>/dev/null)" || rp_die "cannot read the working tree status"
	rp_log "revision: $rev"
	# t10b-evidence.sh has just created this run's evidence file, so it is
	# untracked; only that exact path is excluded. Untracked files are listed
	# one by one (--untracked-files=all), never as a collapsed directory.
	other="$(printf '%s\n' "$status" | awk -v own="?? $EV_ARG" 'NF && $0 != own')"
	[[ -z "$other" ]] || rp_die "working tree not clean ($(printf '%s\n' "$other" | wc -l | tr -d ' ') entries besides this run's evidence)"
	if [[ -n "$status" ]]; then
		rp_log "working tree: clean except this run's evidence $EV_ARG (untracked)"
	else
		rp_log "working tree: clean"
	fi
	for t in curl gpgv gpg jq shasum tar ar zstd; do rp_log "tool $(tool_version "$t")"; done
	rp_log "inputs: UBUNTU_RELEASE=${UBUNTU_RELEASE:-none} FLANNEL_VERSION=${FLANNEL_VERSION:-none} FLANNEL_MANIFEST_SHA256=${FLANNEL_MANIFEST_SHA256:-none} K8S_KEY_SHA256=${K8S_KEY_SHA256:-none} REGISTRY_REDIRECT_HOST=${RP_REGISTRY_REDIRECT_HOST:-none} RUN=${G3A_RUN:-none}"
	rp_log "Ubuntu signing key source (O1): https://ubuntu.com/docs/public-images/public-images-how-to/verify-image-checksum/ read 2026-12-07"
	rp_log "--- BEFORE STATE"
	[[ ! -e "$RP_RUN_DIR" ]] || rp_die "staging $(rp_rel "$RP_RUN_DIR") already exists"
	rp_log "staging: $(rp_rel "$RP_RUN_DIR") (did not exist)"
	if [[ -d "$LAB_ROOT/bin/t10b" ]]; then
		for d in "$LAB_ROOT"/bin/t10b/*/; do [[ -d "$d" ]] && rp_log "existing run: $(basename "$d")"; done
	fi
	rp_log "cache: $(rp_rel "$CACHE")"
	sed 's/^/  /' "$RP_TMP/cache.before" | while IFS= read -r l; do rp_log "$l"; done
	RP_DEF_SHA="$(rp_sha "$LAB_CLUSTER_DEF_FILE")"
	rp_log "cluster/obs-cluster.env sha256: $RP_DEF_SHA"
	rp_log "--- END BEFORE STATE"
	mkdir -p "$LAB_ROOT/bin/t10b"
	mkdir "$RP_RUN_DIR" || rp_die "cannot create the staging directory"
	lab_read_cluster_def "$LAB_CLUSTER_DEF_FILE" definition sizes 2>/dev/null || rp_die "cluster/obs-cluster.env definition or sizes invalid"
}

# ---- closing sequence (plan section 6)

close_run() {
	local envfile="$1" m f
	RP_STEP=R53
	[[ "$PHASE" == artifacts ]] && RP_STEP=S2
	# 1. metadata.env or proposed-pins.env, provenance.tsv, stage-manifest.sha256
	if [[ "${LAB_TEST_FAULT:-}" == close-write ]]; then rp_die "closing: cannot write $envfile (test fault)"; fi
	printf '%s' "$RP_META" >"$RP_RUN_DIR/$envfile" || rp_die "closing: cannot write $envfile"
	{ printf 'key\tvalue\tsource\tcheck\ttrust basis\n'; printf '%s' "$RP_PROV"; } >"$RP_RUN_DIR/provenance.tsv" ||
		rp_die "closing: cannot write provenance.tsv"
	(cd "$RP_RUN_DIR" && for f in *; do
		case "$f" in stage-manifest.sha256 | marker.pending | marker.pending.tmp | run.ok) continue ;; esac
		printf '%s  %s\n' "$(shasum -a 256 "$f" | awk '{print $1}')" "$f"
	done) >"$RP_TMP/manifest" || rp_die "closing: cannot hash the staged files"
	cp "$RP_TMP/manifest" "$RP_RUN_DIR/stage-manifest.sha256" || rp_die "closing: cannot write stage-manifest.sha256"
	m="$(rp_sha "$RP_RUN_DIR/stage-manifest.sha256")"
	# 2. postconditions
	postconditions
	# 3. after-state and result, then re-read
	write_after
	rp_log "checks verified: $RP_CHECKS"
	rp_log "RESULT: CHECKS VERIFIED ($RP_CHECKS checks; marker pending)"
	for f in '--- BEFORE STATE' '--- END BEFORE STATE' '--- AFTER STATE' '--- END AFTER STATE' 'RESULT: CHECKS VERIFIED'; do
		if [[ "${LAB_TEST_FAULT:-}" == close-reread ]] || ! grep -q "^$f" "$RP_EV"; then
			rp_die "closing: evidence re-read is missing \"$f\""
		fi
	done
	# 4. marker candidate, atomically
	printf 'run-id: %s\nmanifest-sha256: %s\nevidence: %s\n' "$RUN_ID" "$m" "$EV_ARG" >"$RP_RUN_DIR/marker.pending.tmp" ||
		rp_die "closing: cannot write marker.pending.tmp"
	mv "$RP_RUN_DIR/marker.pending.tmp" "$RP_RUN_DIR/marker.pending" || rp_die "closing: cannot write marker.pending"
	RP_DONE=yes
}

postconditions() {
	local leftovers want p
	local -a dirs=("$RP_RUN_DIR")
	cache_listing >"$RP_TMP/cache.now"
	cp "$RP_TMP/cache.now" "$RP_TMP/cache.after"
	cache_diff
	# Staging always; the cache only when it exists (G3a from a clean checkout
	# has none: absent = empty, as in rp_listing). A find failure on a present
	# directory stays an explicit refusal.
	[[ -d "$CACHE" ]] && dirs+=("$CACHE")
	leftovers="$(find "${dirs[@]}" -name '.part.*' | wc -l | tr -d ' ')" ||
		rp_die "cannot search the cache or staging for temporary files"
	[[ "$leftovers" == 0 ]] || rp_die "temporary files left in the cache or staging"
	[[ -z "$RP_CHANGED$RP_REMOVED" ]] || rp_die "cache entries changed or removed: ${RP_CHANGED}${RP_REMOVED}"
	[[ "$(rp_sha "$LAB_CLUSTER_DEF_FILE")" == "$RP_DEF_SHA" ]] || rp_die "cluster/obs-cluster.env changed during the run"
	if [[ "$PHASE" == metadata ]]; then
		[[ -z "$RP_ADDED" ]] || rp_die "G3a wrote to the cache: $RP_ADDED"
		rp_check "S1: cache unchanged, no temporary files, cluster/obs-cluster.env unchanged"
		return 0
	fi
	want=""
	for p in "${LAB_CLUSTER_DEF_FILE_INPUTS[@]}"; do
		local cp_path
		cp_path="$(lab_cache_path "$p")"
		[[ " $RP_PRESENT " == *" $p "* ]] || want+="${cp_path#"$CACHE"/} "
	done
	[[ "$(echo "$RP_ADDED" | xargs -n1 | sort | xargs)" == "$(echo "$want" | xargs -n1 | sort | xargs)" ]] ||
		rp_die "cache difference [${RP_ADDED% }] is not exactly the expected new entries [${want% }]"
	(lab_read_cluster_def "$RP_RUN_DIR/proposed-pins.env" pins >/dev/null 2>&1) || rp_die "proposed-pins.env does not pass the pins parser"
	for p in "${LAB_CLUSTER_DEF_FILE_INPUTS[@]}"; do
		local f sv="${p}_SHA256"
		f="$(lab_cache_path "$p")"
		[[ -f "$f" && ! -L "$f" && "$(rp_sha "$f")" == "${!sv}" ]] || rp_die "$p: cached file missing or not matching its proposed pin"
	done
	rp_check "S2: proposed pins parse (${#LAB_CLUSTER_DEF_PINS[@]} keys); every file input cached and matching; cache difference exactly the expected entries; cluster/obs-cluster.env unchanged"
}

# ---- G3b: artefacts (R54-R60, publication, proposed pins)

# rp_cache_dir DIR: makes the cache entry directory DIR, and the cache itself
# when a clean checkout has none (G3b run 1 stopped at R54 on it). Only the
# directories this run creates are recorded, the cache before its entries, so
# a failure removes them again (newest first) and keeps anything that existed.
rp_cache_dir() {
	local dir="$1"
	[[ ! -d "$dir" ]] || return 0
	if [[ ! -d "$CACHE" ]]; then
		mkdir "$CACHE" || rp_die "cannot create the cache directory"
		RP_NEW_CACHE_DIRS+=("$CACHE")
	fi
	mkdir "$dir" || rp_die "cannot create a cache directory"
	RP_NEW_CACHE_DIRS+=("$dir")
}

# cache_get ID PREFIX REDIRECT-HOSTS: downloads a file input into the cache
# (temporary file in the cache, moved only after the hash matches).
cache_get() {
	local id="$1" p="$2" redir="$3" url sha_var="${2}_SHA256" dest dir host
	RP_STEP="$id"
	url="$(lab_input_url "$p")" || rp_die "$p: no URL"
	dest="$(lab_cache_path "$p")" dir="$(dirname "$dest")"
	if [[ -f "$dest" && ! -L "$dest" && "$(rp_sha "$dest")" == "${!sha_var}" ]]; then
		rp_log "$id $p: already present in the cache and matching"
		RP_PRESENT+="$p "
		return 0
	fi
	[[ ! -e "$dest" ]] || rp_die "$p: cache entry exists and does not match"
	rp_cache_dir "$dir"
	host="$(lab_input_host "$p")" || rp_die "$p: no host rule"
	if ! lab_fetch --url "$url" --initial-hosts "$host" --redirect-hosts "$redir" --out "$dest" --sha256 "${!sha_var}"; then
		rp_log "$id GET $url hops: ${LAB_FETCH_HOPS:-none} -> FAILED"
		rp_die "$p: $LAB_FETCH_ERR"
	fi
	rp_log "$id GET $url hops: ${LAB_FETCH_HOPS% } -> ${!sha_var}"
	rp_check "$p: downloaded into the cache, SHA-256 equals the G3a record"
}

# publish_staged PREFIX FILE: copies a G3a staged file into the cache after
# re-hashing it against the record.
publish_staged() {
	local p="$1" src="$2" sha_var="${1}_SHA256" dest dir tmp
	RP_STEP=publish
	dest="$(lab_cache_path "$p")" dir="$(dirname "$dest")"
	[[ "$(rp_sha "$src")" == "${!sha_var}" ]] || rp_die "$p: staged file differs from the G3a record"
	if [[ -f "$dest" && ! -L "$dest" && "$(rp_sha "$dest")" == "${!sha_var}" ]]; then
		rp_log "publish $p: already present in the cache and matching"
		RP_PRESENT+="$p "
		return 0
	fi
	[[ ! -e "$dest" ]] || rp_die "$p: cache entry exists and does not match"
	rp_cache_dir "$dir"
	tmp="$(mktemp "$dir/.part.XXXXXX")" || rp_die "cannot create a temporary file in the cache"
	if ! cp "$src" "$tmp" || [[ "$(rp_sha "$tmp")" != "${!sha_var}" ]] || ! mv -f "$tmp" "$dest"; then
		rm -f "$tmp"
		rp_die "$p: publication failed"
	fi
	rp_check "$p: published from the G3a staging into the cache (hash equals the record)"
}

g3b() {
	local g3a_dir="$LAB_ROOT/bin/t10b/$G3A_RUN" fprs out k v f p
	RP_STEP=R53b
	rp_verify_run "$g3a_dir"
	rp_check "G3a run $G3A_RUN: run.ok, manifest hash, every staged file and its evidence ($RP_VERIFIED_EVIDENCE) verified"
	rp_load_meta "$g3a_dir/metadata.env"
	[[ "$OBS_K8S_APT_KEY_SHA256" == "$K8S_KEY_SHA256" ]] || rp_die "K8S_KEY_SHA256 differs from the G3a record"
	RP_PRESENT=""
	# A G3a run from before amendment A4 has no package hashes: refuse it here,
	# not after the first downloads.
	for p in "${LAB_CLUSTER_DEF_FILE_INPUTS[@]}"; do
		lab_cache_path "$p" >/dev/null || rp_die "the G3a run has no URL or SHA-256 for $p: a new G3a run is needed"
	done

	cache_get R54 OBS_CONTAINERD "$RP_GH_ASSET_HOSTS"
	cache_get R55 OBS_RUNC "$RP_GH_ASSET_HOSTS"
	fprs="${META_RUNC_KEYRING_FPRS//+/,}"
	# A runc binary this run added is removed again if its signature fails.
	[[ " $RP_PRESENT " == *" OBS_RUNC "* ]] || RP_REMOVE_ON_FAIL=("$(lab_cache_path OBS_RUNC)")
	rp_gpgv "$g3a_dir/R18-runc-keyring.gpg" "$fprs" "$g3a_dir/R20-runc.arm64.asc" "$(lab_cache_path OBS_RUNC)"
	RP_REMOVE_ON_FAIL=()
	rp_check "runc.arm64 signed by $RP_PRIMARY (signing key $RP_SIGNER), a key of the runc repository keyring (same origin)"
	cache_get R56 OBS_IMAGE ""
	cache_get R57 OBS_PKG_KUBEADM "$RP_APT_REDIRECT"
	cache_get R58 OBS_PKG_KUBELET "$RP_APT_REDIRECT"
	cache_get R59 OBS_PKG_KUBECTL "$RP_APT_REDIRECT"
	cache_get R60 OBS_PKG_CRI_TOOLS "$RP_APT_REDIRECT"
	publish_staged OBS_PKG_KUBERNETES_CNI "$g3a_dir/R10-kubernetes-cni.deb"
	publish_staged OBS_K8S_APT_KEY "$g3a_dir/R6-Release.key"
	publish_staged OBS_CONTAINERD_UNIT "$g3a_dir/R14-containerd.service"

	RP_STEP=S2
	out="$RP_RUN_DIR/kube-flannel-$META_FLANNEL_VERSION.yml"
	sed -e "s#ghcr\.io/flannel-io/flannel:$META_FLANNEL_VERSION\$#${OBS_IMG_FLANNEL}#" \
		-e "s#ghcr\.io/flannel-io/flannel-cni-plugin:$META_FLANNEL_CNI_TAG\$#${OBS_IMG_FLANNEL_CNI}#" \
		"$g3a_dir/R26b-kube-flannel.yml" >"$out"
	local images want
	images="$(sed -nE 's/^[[:space:]]*(- )?image:[[:space:]]*["'\'']?([^"'\''[:space:]]+)["'\'']?[[:space:]]*$/\2/p' "$out" | sort -u | xargs)"
	want="$(printf '%s\n' "$OBS_IMG_FLANNEL" "$OBS_IMG_FLANNEL_CNI" | sort -u | xargs)"
	[[ "$images" == "$want" ]] || rp_die "rewritten flannel manifest images [$images] are not the two pinned digests"
	OBS_FLANNEL_MANIFEST="cluster/flannel/kube-flannel-$META_FLANNEL_VERSION.yml"
	OBS_FLANNEL_MANIFEST_SHA256="$(rp_sha "$out")"
	rp_check "flannel manifest rewritten with digest references: $(basename "$out") $OBS_FLANNEL_MANIFEST_SHA256"

	RP_META="# Proposed pins from G3a run $G3A_RUN and G3b run $RUN_ID (SPEC-001 T10b). Review before G4."$'\n'
	for k in "${LAB_CLUSTER_DEF_PINS[@]}"; do
		v="${!k:-}"
		[[ -n "$v" ]] || rp_die "proposed pin $k has no value"
		RP_META+="$k=$v"$'\n'
	done
	RP_PROV="$(tail -n +2 "$g3a_dir/provenance.tsv")"$'\n'
	rp_prov OBS_FLANNEL_MANIFEST_SHA256 "$OBS_FLANNEL_MANIFEST_SHA256" "G3b rewrite of R26b" "image references replaced by the pinned digests" "derived from the API-digest-checked manifest"
	rp_prov META_RUNC_SIGNER "$RP_PRIMARY" "R55 gpgv" "one VALIDSIG by a keyring key" "same-origin keyring"
}

trap rp_on_exit EXIT
preflight
if [[ "$PHASE" == metadata ]]; then
	g3a_ubuntu
	g3a_apt
	g3a_runtime
	g3a_k8s_source
	g3a_flannel
	g3a_images
	close_run metadata.env
else
	g3b
	close_run proposed-pins.env
fi
exit 0
