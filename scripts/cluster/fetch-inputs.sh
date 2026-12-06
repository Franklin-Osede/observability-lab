#!/usr/bin/env bash
# Download the pinned file inputs into the cache (SPEC-001 FR-009, T10a).
# A network action: each run needs the owner's approval.
#
# Usage: fetch-inputs.sh [PREFIX...]   default: every file input
#        (prefixes: OBS_IMAGE OBS_K8S_APT_KEY OBS_CONTAINERD OBS_CONTAINERD_UNIT
#         OBS_RUNC OBS_CNI_PLUGINS)
#
# For each input: skipped if the cached file already matches its pin.
# Otherwise it is fetched over https only, redirects followed by hand (never
# curl --location), at most 3 hops, each hop https and on the allowlist for
# that input; anything else is refused before the next request. The download
# goes to a temporary file in the cache, is checked against the pinned
# SHA-256 and only then moved into place; on a mismatch it is deleted. This
# script never writes cluster/obs-cluster.env.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"

MAX_HOPS=3
tmp="" hdr=""

die() { echo "fetch-inputs: $*" >&2; exit 1; }
say() { echo "fetch-inputs: $*"; }
cleanup() { rm -f "$tmp" "$hdr"; }
trap cleanup EXIT

# Hosts a redirect may lead to, per input (the initial host is fixed by the
# parser, scripts/lib/cluster-def.sh lab_def_url_host).
redirect_hosts() {
	case "$1" in
		OBS_CONTAINERD | OBS_RUNC | OBS_CNI_PLUGINS) echo "objects.githubusercontent.com release-assets.githubusercontent.com" ;;
		OBS_K8S_APT_KEY) echo "prod-cdn.packages.k8s.io" ;;
		*) echo "" ;;
	esac
}

lab_read_cluster_def "$LAB_CLUSTER_DEF_FILE" definition sizes pins || die "pins incomplete or invalid: nothing downloaded"

inputs=("$@")
((${#inputs[@]})) || inputs=("${LAB_CLUSTER_DEF_FILE_INPUTS[@]}")
for p in "${inputs[@]}"; do
	[[ " ${LAB_CLUSTER_DEF_FILE_INPUTS[*]} " == *" $p "* ]] || die "unknown input '$p': nothing downloaded"
done

for p in "${inputs[@]}"; do
	url_var="${p}_URL" sha_var="${p}_SHA256"
	url="${!url_var}" want="${!sha_var}"
	dest="$(lab_cache_path "$p")"
	if [[ -f "$dest" && ! -L "$dest" && "$(lab_sha256_file "$dest")" == "$want" ]]; then
		say "$p: already cached and matching its pin"
		continue
	fi
	(umask 022 && mkdir -p "$(dirname "$dest")")
	tmp="$(mktemp "$(dirname "$dest")/.part.XXXXXX")"
	hdr="$(mktemp)"
	allowed=" $(redirect_hosts "$p") "
	hop=0
	while :; do
		host="${url#https://}" host="${host%%/*}"
		# -q first: no user curlrc; --globoff: the URL is used literally.
		code="$(curl -q --globoff --proto =https --tlsv1.2 --max-redirs 0 --connect-timeout 15 --max-time 1800 \
			-sS -o "$tmp" -D "$hdr" -w '%{http_code}' "$url")" || die "$p: request to $host failed"
		say "$p: hop $hop: $host -> HTTP $code"
		case "$code" in
			200) break ;;
			301 | 302 | 303 | 307 | 308)
				loc="$(awk 'tolower($1) == "location:" {print $2}' "$hdr" | tr -d '\r' | tail -1)"
				[[ "$loc" =~ ^https://([^/]+)/ ]] || die "$p: redirect to a non-https or relative location refused"
				[[ "$allowed" == *" ${BASH_REMATCH[1]} "* ]] ||
					die "$p: redirect to host ${BASH_REMATCH[1]} is not allowed for this input: refused"
				hop=$((hop + 1))
				((hop <= MAX_HOPS)) || die "$p: more than $MAX_HOPS redirects: refused"
				url="$loc"
				;;
			*) die "$p: HTTP $code from $host" ;;
		esac
	done
	got="$(lab_sha256_file "$tmp")"
	[[ "$got" == "$want" ]] || die "$p: downloaded SHA-256 does not match the pin: file discarded"
	mv "$tmp" "$dest"
	tmp=""
	say "$p: cached ($want)"
done
say "OK"
