#!/usr/bin/env bash
# Image identity helpers (SPEC-002 T8). Two identifiers are tracked and only
# ever compared with their own kind:
#   M = manifest digest (sha256 of the image manifest JSON)
#   C = config digest   (sha256 of the image config JSON)
# Docker's "image ID" is M with the containerd image store (Docker >= 29 here)
# and C with the classic store, so it is recorded but never assumed to be one
# or the other.

# is_index JSON: true if JSON is an image index (has a manifests array).
is_index() {
	jq -e '(.manifests? | type) == "array"' <<<"$1" >/dev/null
}

# pick_manifest INDEX_JSON: print the linux/arm64 manifest digest of an image
# index, or the only manifest if there is exactly one and it has no platform.
# Fails if there is no unique match.
pick_manifest() {
	jq -er '
		[.manifests[] | select(.platform.os == "linux" and .platform.architecture == "arm64")] as $p
		| if ($p | length) == 1 then $p[0].digest
		  elif ($p | length) == 0 and (.manifests | length) == 1 and (.manifests[0].platform == null) then .manifests[0].digest
		  else error("no unique linux/arm64 manifest") end
		| select(test("^sha256:[0-9a-f]{64}$"))' <<<"$1"
}

# config_of_manifest JSON: print the config digest of an image manifest.
config_of_manifest() {
	jq -er '.config.digest | select(test("^sha256:[0-9a-f]{64}$"))' <<<"$1"
}

# tar_image_digests TAR: verify a `docker save` OCI-layout tar and print "M C".
# Every blob used is re-hashed and must match its name.
tar_image_digests() {
	local tar=$1 index m mjson c blobhash
	index=$(tar -xOf "$tar" index.json) || { echo "no index.json in $tar" >&2; return 1; }
	is_index "$index" || { echo "index.json is not an image index" >&2; return 1; }
	m=$(pick_manifest "$index") || { echo "cannot pick a manifest from index.json" >&2; return 1; }
	mjson=$(tar -xOf "$tar" "blobs/sha256/${m#sha256:}") || { echo "manifest blob $m missing" >&2; return 1; }
	# Hash straight from the archive: command substitution strips trailing
	# newlines, so $mjson is not byte-exact.
	blobhash=$(tar -xOf "$tar" "blobs/sha256/${m#sha256:}" | shasum -a 256 | cut -d' ' -f1) || return 1
	[[ "sha256:$blobhash" == "$m" ]] || { echo "manifest blob hash $blobhash != $m" >&2; return 1; }
	c=$(config_of_manifest "$mjson") || { echo "manifest $m has no valid config digest" >&2; return 1; }
	blobhash=$(tar -xOf "$tar" "blobs/sha256/${c#sha256:}" | shasum -a 256 | cut -d' ' -f1) || return 1
	[[ "sha256:$blobhash" == "$c" ]] || { echo "config blob hash $blobhash != $c" >&2; return 1; }
	echo "$m $c"
}

# tar_check_single_ref TAR REF M C: succeed only if the archive can create
# exactly one image name in containerd, REF, pointing at manifest M with
# config C. `ctr images import` creates or moves one image per name it finds
# (index.json annotations; manifest.json RepoTags in Docker archives), so a
# tar with extra tags would change other refs before any later check ran.
# Layout as written by `docker save` (Docker 29, containerd image store):
#   index.json: one manifest entry, annotations io.containerd.image.name=REF
#               and org.opencontainers.image.ref.name=<tag>
#   manifest.json: one entry, RepoTags=[REF], Config=blobs/sha256/<C>
# Anything else in the archive (other files, duplicate entries, a nested
# index, a second name) is refused.
tar_check_single_ref() {
	local tar=$1 ref=$2 m=$3 c=$4 entries other n reason duplicate_blobs
	entries=$(tar -tf "$tar") || { echo "cannot list $tar" >&2; return 1; }
	other=$(grep -Ev '^(\./)?(blobs/(sha256/([0-9a-f]{64})?)?|index\.json|manifest\.json|oci-layout)?$' <<<"$entries" || true)
	[[ -z "$other" ]] || { echo "archive has entries outside the OCI layout: $(tr '\n' ' ' <<<"$other")" >&2; return 1; }
	n=$(grep -Ec '^(\./)?index\.json$' <<<"$entries" || true)
	[[ "$n" -eq 1 ]] || { echo "archive has $n index.json entries, expected 1" >&2; return 1; }
	n=$(grep -Ec '^(\./)?manifest\.json$' <<<"$entries" || true)
	[[ "$n" -le 1 ]] || { echo "archive has $n manifest.json entries, expected at most 1" >&2; return 1; }
	duplicate_blobs=$(sed -nE 's|^(\./)?(blobs/sha256/[0-9a-f]{64})$|\2|p' <<<"$entries" | sort | uniq -d) || return 1
	[[ -z "$duplicate_blobs" ]] || { echo "archive has duplicate blob entries: $duplicate_blobs" >&2; return 1; }

	reason=$(tar -xOf "$tar" index.json | jq -r --arg ref "$ref" --arg m "$m" '
		def names: [.manifests[]? | .annotations["io.containerd.image.name"] // .annotations["org.opencontainers.image.ref.name"] // "<unnamed>"];
		if (.manifests | type) != "array" then "index.json has no manifests array"
		elif (.manifests | length) != 1 then "index.json names \(.manifests | length) images (\(names | join(", "))), expected only \($ref)"
		elif (.manifests[0].mediaType | IN("application/vnd.oci.image.manifest.v1+json", "application/vnd.docker.distribution.manifest.v2+json") | not) then "index.json entry is \(.manifests[0].mediaType), expected a single image manifest"
		elif .manifests[0].digest != $m then "index.json entry is \(.manifests[0].digest), expected manifest M=\($m)"
		elif .manifests[0].annotations["io.containerd.image.name"] != $ref then "index.json names \(.manifests[0].annotations["io.containerd.image.name"] // "<none>"), expected \($ref)"
		elif ((.manifests[0].annotations["org.opencontainers.image.ref.name"] // ($ref | sub("^.*:"; ""))) | IN($ref, ($ref | sub("^.*:"; ""))) | not) then "index.json ref.name is \(.manifests[0].annotations["org.opencontainers.image.ref.name"]), expected the tag of \($ref)"
		else "" end' 2>&1) || reason="index.json is not valid JSON"
	[[ -z "$reason" ]] || { echo "$reason" >&2; return 1; }

	if grep -Eq '^(\./)?manifest\.json$' <<<"$entries"; then
		reason=$(tar -xOf "$tar" manifest.json | jq -r --arg ref "$ref" --arg cfg "blobs/sha256/${c#sha256:}" '
			if type != "array" then "manifest.json is not an array"
			elif length != 1 then "manifest.json has \(length) images, expected 1"
			elif .[0].RepoTags != [$ref] then "manifest.json RepoTags are \(.[0].RepoTags | tojson), expected [\"\($ref)\"]"
			elif .[0].Config != $cfg then "manifest.json Config is \(.[0].Config), expected \($cfg) (config C)"
			else "" end' 2>&1) || reason="manifest.json is not valid JSON"
		[[ -z "$reason" ]] || { echo "$reason" >&2; return 1; }
	fi
}

# read_meta FILE KEY: print KEY's value from a KEY=VALUE metadata file
# (parsed, never sourced).
read_meta() {
	local v
	v=$(grep -E "^$2=" "$1" | tail -1) || return 1
	v=${v#*=}
	[[ -n "$v" ]] || return 1
	printf '%s\n' "$v"
}
