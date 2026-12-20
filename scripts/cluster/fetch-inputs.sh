#!/usr/bin/env bash
# Download the pinned file inputs into the cache (SPEC-001 FR-009, T10a).
# A network action: each run needs the owner's approval.
#
# Usage: fetch-inputs.sh [PREFIX...]   default: every file input
#        (prefixes: OBS_IMAGE OBS_K8S_APT_KEY OBS_CONTAINERD OBS_CONTAINERD_UNIT
#         OBS_RUNC, and the Kubernetes package files OBS_PKG_KUBEADM
#         OBS_PKG_KUBELET OBS_PKG_KUBECTL OBS_PKG_CRI_TOOLS
#         OBS_PKG_KUBERNETES_CNI)
#
# For each input: skipped if the cached file already matches its pin.
# Otherwise it is fetched with lab_fetch (scripts/lib/fetch.sh): https only,
# redirects followed by hand (never curl --location), at most 3 hops, each
# hop https and on the allowlist for that input; anything else is refused
# before the next request. The download goes to a temporary file in the
# cache, is checked against the pinned SHA-256 and only then moved into
# place; on a mismatch it is deleted. This script never writes
# cluster/obs-cluster.env.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"

# shellcheck source=scripts/lib/fetch.sh
source "$ROOT/scripts/lib/fetch.sh"

die() { echo "fetch-inputs: $*" >&2; exit 1; }
say() { echo "fetch-inputs: $*"; }
trap lab_fetch_cleanup EXIT

# Hosts a redirect may lead to, per input (the initial host is fixed by the
# parser, scripts/lib/cluster-def.sh lab_input_host).
redirect_hosts() {
	case "$1" in
		OBS_CONTAINERD | OBS_RUNC) echo "objects.githubusercontent.com release-assets.githubusercontent.com" ;;
		OBS_K8S_APT_KEY | OBS_PKG_*) echo "prod-cdn.packages.k8s.io" ;;
		*) echo "" ;;
	esac
}

# report_hops PREFIX: one line per hop of the last lab_fetch call.
report_hops() {
	local i=0 h
	for h in $LAB_FETCH_HOPS; do
		say "$1: hop $i: ${h%:*} -> HTTP ${h##*:}"
		i=$((i + 1))
	done
}

lab_read_cluster_def "$LAB_CLUSTER_DEF_FILE" definition sizes pins || die "pins incomplete or invalid: nothing downloaded"

inputs=("$@")
((${#inputs[@]})) || inputs=("${LAB_CLUSTER_DEF_FILE_INPUTS[@]}")
for p in "${inputs[@]}"; do
	[[ " ${LAB_CLUSTER_DEF_FILE_INPUTS[*]} " == *" $p "* ]] || die "unknown input '$p': nothing downloaded"
done

for p in "${inputs[@]}"; do
	sha_var="${p}_SHA256" want="${!sha_var}"
	url="$(lab_input_url "$p")" || die "$p: no URL"
	dest="$(lab_cache_path "$p")"
	if [[ -f "$dest" && ! -L "$dest" && "$(lab_sha256_file "$dest")" == "$want" ]]; then
		say "$p: already cached and matching its pin"
		continue
	fi
	(umask 022 && mkdir -p "$(dirname "$dest")")
	host="$(lab_input_host "$p")" || die "$p: no host rule"
	if ! lab_fetch --url "$url" --initial-hosts "$host" --redirect-hosts "$(redirect_hosts "$p")" \
		--out "$dest" --sha256 "$want"; then
		report_hops "$p"
		die "$p: $LAB_FETCH_ERR"
	fi
	report_hops "$p"
	say "$p: cached ($want)"
done
say "OK"
