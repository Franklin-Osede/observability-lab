#!/usr/bin/env bash
# Host closure of the pinned inputs (SPEC-001 FR-009, point 1). No network.
# Requires scripts/lib/cluster-def.sh and LAB_ROOT / LAB_CLUSTER_DEF_FILE
# (both set by scripts/lib/guard.sh, which sources this file).
#
# lab_check_host_closure refuses unless:
#   - cluster/obs-cluster.env has every key of the definition, sizes and pins
#     groups, each of the right type (no empty value, alias or "latest");
#   - every file input is in the cache at <cache>/<sha256>/<basename of URL>,
#     is a regular file (not a link) and hashes to its pinned SHA-256;
#   - the vendored flannel manifest hashes to its pin and references exactly
#     the two pinned flannel images, by digest.

LAB_CACHE_DIR="${LAB_CACHE_DIR:-$LAB_ROOT/bin/cache}"

lab_sha256_file() { shasum -a 256 "$1" | awk '{print $1}'; }

closure_die() {
	echo "host-closure: REFUSED: $*" >&2
	return 1
}

# lab_cache_path PREFIX: cache path of a file input (PREFIX_URL, PREFIX_SHA256).
lab_cache_path() {
	local url_var="${1}_URL" sha_var="${1}_SHA256"
	[[ -n "${!url_var:-}" && -n "${!sha_var:-}" ]] || return 1
	echo "$LAB_CACHE_DIR/${!sha_var}/$(basename "${!url_var}")"
}

lab_check_host_closure() {
	lab_read_cluster_def "$LAB_CLUSTER_DEF_FILE" definition sizes pins || return 1
	local p f got sv
	for p in "${LAB_CLUSTER_DEF_FILE_INPUTS[@]}"; do
		f="$(lab_cache_path "$p")" || { closure_die "$p: no URL or SHA-256"; return 1; }
		if [[ -L "$f" || ! -f "$f" ]]; then
			closure_die "$p: cached file missing (run make cluster-inputs, a network action that needs approval)"
			return 1
		fi
		got="$(lab_sha256_file "$f")" sv="${p}_SHA256"
		if [[ "$got" != "${!sv}" ]]; then
			closure_die "$p: cached file SHA-256 does not match its pin"
			return 1
		fi
	done

	f="$LAB_ROOT/$OBS_FLANNEL_MANIFEST"
	if [[ -L "$f" || ! -f "$f" ]]; then
		closure_die "flannel manifest $OBS_FLANNEL_MANIFEST missing"
		return 1
	fi
	if [[ "$(lab_sha256_file "$f")" != "$OBS_FLANNEL_MANIFEST_SHA256" ]]; then
		closure_die "flannel manifest SHA-256 does not match its pin"
		return 1
	fi
	local images want
	images="$(sed -nE 's/^[[:space:]]*(- )?image:[[:space:]]*["'\'']?([^"'\''[:space:]]+)["'\'']?[[:space:]]*$/\2/p' "$f" | sort -u | xargs)"
	want="$(printf '%s\n' "$OBS_IMG_FLANNEL" "$OBS_IMG_FLANNEL_CNI" | sort -u | xargs)"
	if [[ "$images" != "$want" ]]; then
		closure_die "flannel manifest images [$images] are not exactly the pinned flannel images"
		return 1
	fi
	echo "host-closure: OK (${#LAB_CLUSTER_DEF_PINS[@]} pins, ${#LAB_CLUSTER_DEF_FILE_INPUTS[@]} file inputs, flannel manifest)" >&2
}
