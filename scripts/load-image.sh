#!/usr/bin/env bash
# Import the incident-workload image tar into the workload node's containerd
# (namespace k8s.io), without any registry (SPEC-002 T8).
#
# Usage: load-image.sh bin/image/incident-workload-<rev>.meta
#
# Identity checks, each against its own kind of identifier:
#   1. local tar:  (a) sha256 of the file == TAR_SHA256; (b) the archive
#                  names exactly one image, IMAGE_REF, pointing at M and C,
#                  so the import cannot touch any other ref; (c) manifest blob
#                  hashes to M and config blob hashes to C (MANIFEST_DIGEST,
#                  CONFIG_DIGEST in the .meta)
#   2. on node:    sha256 of the copied tar == TAR_SHA256, before importing
#   3. containerd: the image ref resolves to manifest M (directly or via an
#                  index's linux/arm64 entry) and that manifest's config is C
# Preflight (lab guard, node role label, k8s/VM machine-ID match, existing
# ref) runs before anything changes on the node. The tar goes to a private
# mktemp directory that is removed at the end. Exit non-zero on any failure.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"
# shellcheck source=scripts/lib/image.sh
source "$ROOT/scripts/lib/image.sh"

REMOTE_DIR_RE='^/tmp/load-image\.[A-Za-z0-9]{8}$'
remote_dir=""

die() { echo "load-image: $*" >&2; exit 1; }
say() { echo "load-image: $*"; }
on_node() { multipass exec "$NODE" -- "$@"; }
ctr_k8s() { on_node sudo ctr -n k8s.io "$@"; }

cleanup_remote() {
	[[ -n "$remote_dir" ]] || return 0
	[[ "$remote_dir" =~ $REMOTE_DIR_RE ]] || { echo "refusing to remove unexpected path '$remote_dir'" >&2; return 1; }
	# shellcheck disable=SC2016 # $1 expands on the node
	on_node bash -c 'rm -rf -- "$1" && test ! -e "$1"' _ "$remote_dir"
}

# resolve_ref REF: print "M C" for REF in containerd, empty if REF is absent.
resolve_ref() {
	local line target type json m c
	line=$(ctr_k8s images ls "name==$1" | awk -v r="$1" '$1 == r {print $2, $3}') || return 1
	[[ -n "$line" ]] || return 0
	read -r type target <<<"$line"
	json=$(ctr_k8s content get "$target") || return 1
	if is_index "$json"; then
		m=$(pick_manifest "$json") || { echo "load-image: $1: index $target has no unique linux/arm64 manifest" >&2; return 1; }
		say "containerd: $1 -> index $target ($type) -> linux/arm64 manifest $m" >&2
		json=$(ctr_k8s content get "$m") || return 1
	else
		m=$target
		say "containerd: $1 -> manifest $target ($type)" >&2
	fi
	c=$(config_of_manifest "$json") || { echo "load-image: $1: manifest $m has no valid config digest" >&2; return 1; }
	echo "$m $c"
}

meta=${1:-}
[[ -n "$meta" && -f "$meta" ]] || die "usage: load-image.sh <bin/image/...meta>"
REF=$(read_meta "$meta" IMAGE_REF) || die "IMAGE_REF missing in $meta"
TAR=$(read_meta "$meta" TAR_FILE) || die "TAR_FILE missing in $meta"
TAR_SHA=$(read_meta "$meta" TAR_SHA256) || die "TAR_SHA256 missing in $meta"
M=$(read_meta "$meta" MANIFEST_DIGEST) || die "MANIFEST_DIGEST missing in $meta"
C=$(read_meta "$meta" CONFIG_DIGEST) || die "CONFIG_DIGEST missing in $meta"
[[ "$REF" =~ ^localhost/incident-workload:[0-9a-f]{7,40}$ ]] || die "unexpected IMAGE_REF '$REF'"

# ---- preflight: nothing on the node changes until all of these pass
lab_guard || die "lab guard refused: nothing changed"
NODE=${LAB_WORKLOAD_NODE:-}
[[ -n "$NODE" ]] || die "LAB_WORKLOAD_NODE not set: nothing changed"
pool=$(labctl get node "$NODE" -o json | jq -r '.metadata.labels["lab.io/pool"] // ""') || die "cannot read node $NODE"
[[ "$pool" == workload ]] || die "$NODE has lab.io/pool='$pool', expected workload (run T6 first): nothing changed"
k8s_id=$(labctl get node "$NODE" -o jsonpath='{.status.nodeInfo.machineID}')
vm_id=$(on_node cat /etc/machine-id)
[[ -n "$k8s_id" && "$k8s_id" == "$vm_id" ]] ||
	die "identity mismatch: Kubernetes node $NODE and Multipass VM $NODE have different machine IDs: nothing changed"
say "node $NODE: lab.io/pool=workload, machine ID matches the VM"

local_sha=$(shasum -a 256 "$TAR" | cut -d' ' -f1)
[[ "$local_sha" == "$TAR_SHA" ]] || die "check 1 (tar file sha256): $local_sha != $TAR_SHA: nothing changed"
say "check 1a: tar file sha256 = $TAR_SHA"
# Before the tar leaves the Mac: ctr imports every name in the archive, so it
# must name exactly one image, IMAGE_REF, or other refs could change.
ref_err=$(tar_check_single_ref "$TAR" "$REF" "$M" "$C" 2>&1) || die "check 1b (archive names): $ref_err: nothing changed"
say "check 1b: archive names exactly one image, $REF -> manifest M, config C"
read -r tm tc < <(tar_image_digests "$TAR") || die "check 1c (tar contents) failed: nothing changed"
[[ "$tm" == "$M" && "$tc" == "$C" ]] || die "check 1c (tar contents): tar has M=$tm C=$tc, meta has M=$M C=$C: nothing changed"
say "check 1c: tar holds manifest M=$M with config C=$C (blob hashes verified)"

existing=$(resolve_ref "$REF") || die "cannot query containerd on $NODE: nothing changed"
if [[ -n "$existing" ]]; then
	read -r em ec <<<"$existing"
	[[ "$em" == "$M" && "$ec" == "$C" ]] ||
		die "$REF already exists on $NODE as M=$em C=$ec, not M=$M C=$C: refusing to replace, nothing changed"
	say "check 3: $REF already present with manifest M and config C: not re-imported"
	say "imported by this run: no"
	exit 0
fi

# ---- copy and import
created=$(on_node mktemp -d /tmp/load-image.XXXXXXXX)
[[ "$created" =~ $REMOTE_DIR_RE ]] || die "unexpected mktemp output '$created'"
remote_dir=$created
trap 'cleanup_remote || true' EXIT
dest=$remote_dir/image.tar
say "copying to $NODE:$dest"
multipass transfer "$TAR" "$NODE:$dest"
remote_sha=$(on_node sha256sum "$dest" | awk '{print $1}')
[[ "$remote_sha" == "$TAR_SHA" ]] || die "check 2 (tar on node sha256): $remote_sha != $TAR_SHA: not imported"
say "check 2: tar on node sha256 = $TAR_SHA"

import_rc=0
ctr_k8s images import "$dest" || import_rc=$?
imported=no
if ((import_rc == 0)); then imported=yes; fi

verify_rc=0
if [[ "$imported" == yes ]]; then
	if got=$(resolve_ref "$REF") && [[ -n "$got" ]]; then
		read -r gm gc <<<"$got"
		if [[ "$gm" == "$M" && "$gc" == "$C" ]]; then
			say "check 3: containerd $REF -> manifest M=$gm, config C=$gc"
		else
			echo "load-image: check 3 FAILED: containerd has M=$gm C=$gc, expected M=$M C=$C" >&2
			verify_rc=1
		fi
	else
		echo "load-image: check 3 FAILED: $REF not found in containerd after import" >&2
		verify_rc=1
	fi
else
	echo "load-image: import FAILED (exit $import_rc)" >&2
fi

cleanup_rc=0
cleanup_remote || cleanup_rc=$?
if ((cleanup_rc == 0)); then remote_dir=""; say "removed $created"; else echo "load-image: cleanup of $created FAILED" >&2; fi

say "imported by this run: $imported"
if ((import_rc || verify_rc || cleanup_rc)); then
	[[ "$imported" == yes ]] && echo "load-image: note: the image was imported and stays in containerd on $NODE" >&2
	exit 1
fi
say "OK"
