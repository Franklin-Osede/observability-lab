#!/usr/bin/env bash
# Build the incident-workload image for linux/arm64 and export it as a tar
# for import into the workload node's containerd (SPEC-002 T8). Local only:
# never talks to the lab cluster. Needs a clean working tree so the image tag
# (git short sha) identifies the code exactly.
#
# Output: bin/image/incident-workload-<rev>.tar and .meta (KEY=VALUE):
#   IMAGE_REF, REVISION, TAR_SHA256, MANIFEST_DIGEST (M), CONFIG_DIGEST (C),
#   DOCKER_IMAGE_ID and DOCKER_IMAGE_ID_IS (manifest|config).
# Docker context: $LAB_DOCKER_CONTEXT if set, otherwise Docker's current one.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/image.sh
source "$ROOT/scripts/lib/image.sh"
cd "$ROOT"

die() { echo "build-image: $*" >&2; exit 1; }
dk() { docker ${LAB_DOCKER_CONTEXT:+--context "$LAB_DOCKER_CONTEXT"} "$@"; }

[[ -z "$(git status --porcelain)" ]] || die "working tree is not clean: commit first so the tag identifies the code"
rev=$(git rev-parse --short HEAD)
ref=localhost/incident-workload:$rev
out_dir=$ROOT/bin/image
tar=$out_dir/incident-workload-$rev.tar
meta=$out_dir/incident-workload-$rev.meta
mkdir -p "$out_dir"

echo "build-image: building $ref (linux/arm64)"
dk build --platform linux/arm64 --build-arg VERSION="$rev" -t "$ref" workload/incident-workload
arch=$(dk image inspect "$ref" --format '{{.Os}}/{{.Architecture}}')
[[ "$arch" == linux/arm64 ]] || die "image is $arch, expected linux/arm64"
docker_id=$(dk image inspect "$ref" --format '{{.Id}}')

rm -f "$tar" "$meta"
dk save -o "$tar" "$ref"
read -r m c < <(tar_image_digests "$tar") || die "tar verification failed"
ref_err=$(tar_check_single_ref "$tar" "$ref" "$m" "$c" 2>&1) || die "tar must name only $ref: $ref_err"
case "$docker_id" in
	"$m") id_is=manifest ;;
	"$c") id_is=config ;;
	*) die "docker image ID $docker_id matches neither manifest $m nor config $c" ;;
esac
tar_sha=$(shasum -a 256 "$tar" | cut -d' ' -f1)

cat >"$meta" <<EOF
IMAGE_REF=$ref
REVISION=$(git rev-parse HEAD)
TAR_FILE=$tar
TAR_SHA256=$tar_sha
MANIFEST_DIGEST=$m
CONFIG_DIGEST=$c
DOCKER_IMAGE_ID=$docker_id
DOCKER_IMAGE_ID_IS=$id_is
EOF
echo "build-image: tar sha256   $tar_sha"
echo "build-image: manifest (M) $m"
echo "build-image: config (C)   $c"
echo "build-image: docker image ID = $id_is digest"
echo "build-image: wrote $meta"
