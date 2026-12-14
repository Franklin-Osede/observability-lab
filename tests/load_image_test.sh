#!/usr/bin/env bash
# Tests for scripts/load-image.sh and scripts/lib/image.sh (SPEC-002 T8).
# Fake kubectl and fake multipass (which emulates the node's containerd
# content store); never touches a real cluster or VM.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
lab_fixture "$WORK/root"
# shellcheck source=scripts/lib/image.sh
source "$ROOT/scripts/lib/image.sh"

sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

# make_tar OUT [config-text]: synthetic docker-save OCI layout with one
# linux/arm64 manifest. Prints "M C".
make_tar() {
	local out=$1 d m c
	d=$(mktemp -d "$WORK/tar.XXXX")
	mkdir -p "$d/blobs/sha256"
	printf '{"architecture":"arm64","os":"linux","note":"%s"}' "${2:-v1}" >"$d/cfg"
	c=$(sha "$d/cfg"); mv "$d/cfg" "$d/blobs/sha256/$c"
	printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"mediaType":"application/vnd.oci.image.config.v1+json","digest":"sha256:%s","size":1},"layers":[]}' "$c" >"$d/man"
	m=$(sha "$d/man"); mv "$d/man" "$d/blobs/sha256/$m"
	printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":1,"annotations":{"io.containerd.image.name":"localhost/incident-workload:abc1234","org.opencontainers.image.ref.name":"abc1234"}}]}' "$m" >"$d/index.json"
	printf '[{"Config":"blobs/sha256/%s","RepoTags":["localhost/incident-workload:abc1234"],"Layers":[]}]' "$c" >"$d/manifest.json"
	echo '{"imageLayoutVersion":"1.0.0"}' >"$d/oci-layout"
	tar -cf "$out" -C "$d" index.json manifest.json oci-layout blobs
	echo "sha256:$m sha256:$c"
}

# variant OUT JQ_INDEX JQ_MANIFEST [extra-file]: copy of $TAR with index.json
# and manifest.json rewritten by jq (and optionally one extra file added).
variant() {
	local out=$1 d
	d=$(mktemp -d "$WORK/var.XXXX")
	tar -xf "$TAR" -C "$d"
	jq -c "$2" "$d/index.json" >"$d/i" && mv "$d/i" "$d/index.json"
	jq -c "$3" "$d/manifest.json" >"$d/j" && mv "$d/j" "$d/manifest.json"
	local files=(index.json manifest.json oci-layout blobs)
	if [[ -n "${4:-}" ]]; then echo '{}' >"$d/$4"; files+=("$4"); fi
	tar -cf "$out" -C "$d" "${files[@]}"
}

# ---- fake kubectl (guard + node reads)
cat >"$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "kubectl $*" >>"$FAKE_LOG"
args="$*"
case "$args" in
	*" config get-contexts -o name") echo lab ;;
	*".contexts[?"*) echo lab-cluster ;;
	*".clusters[?"*) echo "https://192.168.64.2:6443" ;;
	*"get nodes -o jsonpath"*) printf 'cp \nw1 \nw2 \n' ;;
	*" get node w1 -o json") printf '{"metadata":{"labels":{"lab.io/pool":"%s"}}}\n' "${FAKE_POOL-workload}" ;;
	*" get node w1 -o jsonpath={.status.nodeInfo.machineID}") echo "${FAKE_K8S_ID:-abc}" ;;
	*) echo "fake kubectl: unexpected: $args" >&2; exit 1 ;;
esac
FAKE

# ---- fake multipass: node w1 with a containerd content store in $FAKE_NODE
cat >"$WORK/bin/multipass" <<'FAKE'
#!/usr/bin/env bash
echo "multipass $*" >>"$FAKE_LOG"
N=$FAKE_NODE
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
if [[ $1 == transfer ]]; then
	cp "$2" "$N/copied.tar"
	[[ -n "${FAKE_CORRUPT:-}" ]] && printf 'x' >>"$N/copied.tar"
	echo "${3#*:}" >"$N/copied.path"; exit 0
fi
shift 3 # exec w1 --
[[ $1 == sudo ]] && shift
case "$1 $2 $3 $4" in
	"cat /etc/machine-id  ") echo "${FAKE_VM_ID:-abc}" ;;
	"mktemp -d /tmp/load-image.XXXXXXXX ") echo "${FAKE_MKTEMP_OUT:-/tmp/load-image.Ab12Cd34}"; touch "$N/dir" ;;
	"sha256sum "*) sha "$N/copied.tar" ;;
	"ctr -n k8s.io images")
		case $5 in
		ls)
			echo "REF TYPE DIGEST SIZE PLATFORMS LABELS"
			ref=${6#name==}
			[[ -e "$N/images/$(echo "$ref" | tr '/:' '__')" ]] && echo "$ref $(cat "$N/images/$(echo "$ref" | tr '/:' '__')") 4.0MiB linux/arm64 -" || true # real ctr exits 0 when nothing matches
			;;
		import)
			[[ -n "${FAKE_IMPORT_FAIL:-}" ]] && exit 1
			d=$(mktemp -d); tar -xf "$N/copied.tar" -C "$d"
			mkdir -p "$N/content" "$N/images"; cp "$d"/blobs/sha256/* "$N/content/"
			ref=$(jq -r '.manifests[0].annotations["io.containerd.image.name"]' "$d/index.json")
			m=$(jq -r '.manifests[0].digest' "$d/index.json")
			# containerd creates one image per name in the archive
			jq -r '.manifests[1:][] | "\(.annotations["io.containerd.image.name"]) \(.digest)"' "$d/index.json" |
				while read -r xref xm; do echo "application/vnd.oci.image.manifest.v1+json $xm" >"$N/images/$(echo "$xref" | tr '/:' '__')"; done
			if [[ -n "${FAKE_IMPORT_WRONG:-}" ]]; then
				printf '{"config":{"digest":"sha256:%064d"}}' 0 >"$d/w"; w=$(sha "$d/w"); cp "$d/w" "$N/content/$w"; m=sha256:$w
			fi
			if [[ -n "${FAKE_WRONG_CONFIG:-}" ]]; then # store under M a manifest naming another config
				printf '{"config":{"digest":"sha256:%064d"}}' 0 >"$N/content/${m#sha256:}"
			fi
			if [[ -n "${FAKE_AS_INDEX:-}" ]]; then
				printf '{"manifests":[{"digest":"sha256:%064d","platform":{"os":"linux","architecture":"amd64"}},{"digest":"%s","platform":{"os":"linux","architecture":"arm64"}}]}' 1 "$m" >"$d/i"
				i=$(sha "$d/i"); cp "$d/i" "$N/content/$i"
				echo "application/vnd.oci.image.index.v1+json sha256:$i" >"$N/images/$(echo "$ref" | tr '/:' '__')"
			else
				echo "application/vnd.oci.image.manifest.v1+json $m" >"$N/images/$(echo "$ref" | tr '/:' '__')"
			fi ;;
		esac ;;
	"ctr -n k8s.io content") cat "$N/content/${6#sha256:}" ;;
	"bash -c "*) # emulate only what the script really asks for: bash -c SCRIPT _ DIR
		[[ -n "${FAKE_RM_FAIL:-}" ]] && exit 1
		[[ "$5" == /tmp/load-image.Ab12Cd34 ]] || exit 1
		if [[ "$3" == *'rm -rf -- "$1"'* && -z "${FAKE_RM_NOOP:-}" ]]; then rm -f "$N/dir"; fi
		if [[ "$3" == *'test ! -e "$1"'* ]]; then [[ ! -e "$N/dir" ]]; fi ;;
	*) echo "fake multipass: unexpected: $*" >&2; exit 1 ;;
esac
FAKE
chmod +x "$WORK/bin/kubectl" "$WORK/bin/multipass"
export PATH="$WORK/bin:$PATH" FAKE_LOG="$WORK/calls.log" FAKE_NODE="$WORK/node"

printf '%s\n' "$FIX_ENV" >"$WORK/lab.env"
BADENV="$WORK/bad.env"
printf '%s\n' "${FIX_ENV/LAB_KUBE_CONTEXT=lab/LAB_KUBE_CONTEXT=other}" >"$BADENV"

TAR="$WORK/image.tar"
read -r M C < <(make_tar "$TAR")
REF=localhost/incident-workload:abc1234

pass=0 failc=0
expect() { if [[ "$2" == yes ]]; then echo "PASS  $1"; pass=$((pass + 1)); else echo "FAIL  $1 rc=$rc out: $out"; failc=$((failc + 1)); fi; }

# write_meta [overrides as KEY=VALUE...]
write_meta() {
	local f="$WORK/image.meta"
	{
		echo "IMAGE_REF=$REF"; echo "TAR_FILE=$TAR"; echo "TAR_SHA256=$(sha "$TAR")"
		echo "MANIFEST_DIGEST=$M"; echo "CONFIG_DIGEST=$C"
		for kv in "$@"; do echo "$kv"; done
	} >"$f"
}
setup() { rm -rf "$FAKE_NODE"; mkdir -p "$FAKE_NODE"; : >"$FAKE_LOG"; write_meta "$@"; }
run() { rc=0; out="$(LAB_ENV_FILE="${ENVF:-$WORK/lab.env}" bash "$ROOT/scripts/load-image.sh" "$WORK/image.meta" 2>&1)" || rc=$?; }
node_changed() { grep -Eq 'mktemp|transfer|images import' "$FAKE_LOG"; }

# ---- library
got=$(tar_image_digests "$TAR")
expect "tar_image_digests returns manifest and config digests" "$([[ "$got" == "$M $C" ]] && echo yes)"
# Control: the same unpack and repack, without tampering, is accepted, so the
# refusal below comes from the altered blob and not from the archive layout
# (GNU tar would store "./index.json" if the repack named "." instead).
ok="$WORK/repacked.tar"; d=$(mktemp -d); tar -xf "$TAR" -C "$d"; tar -cf "$ok" -C "$d" index.json manifest.json oci-layout blobs
expect "tar_image_digests accepts an untampered repack (control for the next case)" "$([[ "$(tar_image_digests "$ok")" == "$M $C" ]] && echo yes)"
bad="$WORK/bad.tar"; d=$(mktemp -d); tar -xf "$TAR" -C "$d"; printf 'x'>>"$d/blobs/sha256/${C#sha256:}"; tar -cf "$bad" -C "$d" index.json manifest.json oci-layout blobs
rc=0; out=$(tar_image_digests "$bad" 2>&1) || rc=$?
expect "tar_image_digests rejects a config blob that does not hash to its name" "$([[ $rc -ne 0 && $out == *"config blob hash"* ]] && echo yes)"
idx='{"manifests":[{"digest":"sha256:'"$(printf '%064d' 1)"'","platform":{"os":"linux","architecture":"amd64"}},{"digest":"'"$M"'","platform":{"os":"linux","architecture":"arm64"}}]}'
expect "pick_manifest selects linux/arm64 from a multi-platform index" "$([[ "$(pick_manifest "$idx")" == "$M" ]] && echo yes)"
amb='{"manifests":[{"digest":"'"$M"'","platform":{"os":"linux","architecture":"arm64"}},{"digest":"'"$M"'","platform":{"os":"linux","architecture":"arm64"}}]}'
expect "pick_manifest refuses an ambiguous index" "$(! pick_manifest "$amb" >/dev/null 2>&1 && echo yes)"
expect "tar_check_single_ref accepts a docker-save archive naming only the ref" "$(tar_check_single_ref "$TAR" "$REF" "$M" "$C" && echo yes)"

# ---- load-image
setup; run
expect "happy path: imports and verifies M and C, cleans up" \
	"$([[ $rc -eq 0 && $out == *"check 1a: tar file sha256"* && $out == *"check 1c: tar holds manifest M=$M with config C=$C"* && $out == *"check 2: tar on node sha256"* && $out == *"check 3: containerd $REF -> manifest M=$M, config C=$C"* && $out == *"imported by this run: yes"* && ! -e $FAKE_NODE/dir ]] && echo yes)"
expect "each check names the identifier it compares" "$([[ $out == *"tar file sha256"* && $out == *"manifest M="* && $out == *"config C="* ]] && echo yes)"

: >"$FAKE_LOG"; run
expect "second run: already present with same M and C, not re-imported" \
	"$([[ $rc -eq 0 && $out == *"already present"* && $out == *"imported by this run: no"* ]] && ! grep -q 'images import' "$FAKE_LOG" && echo yes)"

setup; FAKE_AS_INDEX=1 run
expect "containerd target is an index: resolves its linux/arm64 manifest" \
	"$([[ $rc -eq 0 && $out == *"-> index "*"-> linux/arm64 manifest $M"* ]] && echo yes)"

# ---- archive names: each variant must be refused before anything leaves the Mac
v=$WORK/variant.tar
names_case() { # names_case DESCRIPTION EXPECTED-REASON JQ_INDEX JQ_MANIFEST [extra-file]
	variant "$v" "$3" "$4" "${5:-}"
	setup "TAR_FILE=$v" "TAR_SHA256=$(sha "$v")"; run
	expect "$1: refused at check 1b, no transfer, ctr images import never called" \
		"$([[ $rc -ne 0 && $out == *"check 1b (archive names): "*"$2"*"nothing changed"* ]] && ! node_changed && ! grep -q 'images import' "$FAKE_LOG" && echo yes)"
}
names_case "extra tag (as docker save writes it)" "index.json names 2 images" \
	'.manifests += [.manifests[0] | .annotations = {"io.containerd.image.name":"localhost/extra:probe","org.opencontainers.image.ref.name":"probe"}]' \
	'.[0].RepoTags += ["localhost/extra:probe"]'
names_case "extra tag only in manifest.json RepoTags" "manifest.json RepoTags are" \
	'.' '.[0].RepoTags += ["localhost/extra:probe"]'
names_case "single image named another ref" "expected $REF" \
	'.manifests[0].annotations["io.containerd.image.name"] = "localhost/other:abc1234"' '.[0].RepoTags = ["localhost/other:abc1234"]'
names_case "ref.name for a different tag" "ref.name is" \
	'.manifests[0].annotations["org.opencontainers.image.ref.name"] = "latest"' '.'
names_case "nested index entry" "expected a single image manifest" \
	'.manifests[0].mediaType = "application/vnd.oci.image.index.v1+json"' '.'
names_case "manifest.json points at another config" "manifest.json Config is" \
	'.' ".[0].Config = \"blobs/sha256/$(printf '%064d' 0)\""
names_case "second image only in manifest.json" "manifest.json has 2 images" \
	'.' '. += [{"Config":.[0].Config,"RepoTags":["localhost/extra:probe"],"Layers":[]}]'
names_case "extra file in the archive (legacy repositories)" "entries outside the OCI layout" '.' '.' repositories
cp "$TAR" "$v"; d=$(mktemp -d "$WORK/dup.XXXX"); echo '{"manifests":[]}' >"$d/index.json"; tar -rf "$v" -C "$d" index.json
setup "TAR_FILE=$v" "TAR_SHA256=$(sha "$v")"; run
expect "second index.json appended to the archive: refused at check 1b, no transfer" \
	"$([[ $rc -ne 0 && $out == *"2 index.json entries"* ]] && ! node_changed && echo yes)"
cp "$TAR" "$v"; echo '[]' >"$d/manifest.json"; tar -rf "$v" -C "$d" manifest.json
setup "TAR_FILE=$v" "TAR_SHA256=$(sha "$v")"; run
expect "second manifest.json appended to the archive: refused at check 1b, no transfer" \
	"$([[ $rc -ne 0 && $out == *"2 manifest.json entries"* ]] && ! node_changed && echo yes)"
cp "$TAR" "$v"
tar -xf "$TAR" -C "$d" "blobs/sha256/${M#sha256:}"
tar -rf "$v" -C "$d" "blobs/sha256/${M#sha256:}"
setup "TAR_FILE=$v" "TAR_SHA256=$(sha "$v")"; run
expect "duplicate manifest blob: refused at check 1b, no transfer" \
	"$([[ $rc -ne 0 && $out == *"duplicate blob entries"* ]] && ! node_changed && echo yes)"
setup "MANIFEST_DIGEST=sha256:$(printf '%064d' 0)"; run
expect "meta manifest digest differs from the archive's only entry: refused at check 1b" \
	"$([[ $rc -ne 0 && $out == *"check 1b (archive names): index.json entry is $M, expected manifest M="* ]] && ! node_changed && echo yes)"

setup "TAR_SHA256=$(printf '%064d' 0)"; run
expect "local tar sha256 mismatch: nothing changes on the node" "$([[ $rc -ne 0 && $out == *"check 1 (tar file sha256)"* ]] && ! node_changed && echo yes)"

setup "CONFIG_DIGEST=sha256:$(printf '%064d' 0)"; run
expect "meta config digest differs from the tar: refused at check 1b, nothing changes on the node" "$([[ $rc -ne 0 && $out == *"check 1b (archive names): manifest.json Config is"* ]] && ! node_changed && echo yes)"
d=$(mktemp -d "$WORK/nomj.XXXX"); tar -xf "$TAR" -C "$d"; tar -cf "$v" -C "$d" index.json oci-layout blobs
setup "TAR_FILE=$v" "TAR_SHA256=$(sha "$v")" "CONFIG_DIGEST=sha256:$(printf '%064d' 0)"; run
expect "OCI archive without manifest.json, meta config differs: refused at check 1c" "$([[ $rc -ne 0 && $out == *"check 1b: archive names exactly one image"* && $out == *"check 1c (tar contents)"* ]] && ! node_changed && echo yes)"

setup; FAKE_CORRUPT=1 run
expect "tar corrupted in transfer: not imported, cleaned up" \
	"$([[ $rc -ne 0 && $out == *"check 2 (tar on node sha256)"* && ! -e $FAKE_NODE/dir ]] && ! grep -q 'images import' "$FAKE_LOG" && echo yes)"

setup; FAKE_IMPORT_WRONG=1 run
expect "imported image resolves to a different manifest: fails, reports the import" \
	"$([[ $rc -ne 0 && $out == *"check 3 FAILED"* && $out == *"imported by this run: yes"* && $out == *"stays in containerd"* && ! -e $FAKE_NODE/dir ]] && echo yes)"

setup; FAKE_WRONG_CONFIG=1 run
expect "imported manifest names a different config: fails on C" \
	"$([[ $rc -ne 0 && $out == *"check 3 FAILED"*"expected M=$M C=$C"* ]] && echo yes)"

setup; FAKE_IMPORT_FAIL=1 run
expect "import fails: non-zero, nothing imported, cleaned up" \
	"$([[ $rc -ne 0 && $out == *"import FAILED"* && $out == *"imported by this run: no"* && ! -e $FAKE_NODE/dir ]] && echo yes)"

setup; FAKE_RM_FAIL=1 run
expect "cleanup fails: non-zero even though the import verified" "$([[ $rc -ne 0 && $out == *"cleanup of"*"FAILED"* ]] && echo yes)"

setup; FAKE_IMPORT_WRONG=1 run >/dev/null; : >"$FAKE_LOG"; run
expect "ref already present with a different image: refuses before copying" \
	"$([[ $rc -ne 0 && $out == *"refusing to replace"* ]] && ! node_changed && echo yes)"

setup; FAKE_RM_NOOP=1 run
expect "rm reports success but the directory remains: non-zero" "$([[ $rc -ne 0 && $out == *"cleanup of"*"FAILED"* ]] && echo yes)"

setup; FAKE_MKTEMP_OUT=/ run
expect "unexpected mktemp output: refused before copying" "$([[ $rc -ne 0 && $out == *"unexpected mktemp output"* ]] && ! grep -Eq 'transfer|images import|bash -c' "$FAKE_LOG" && echo yes)"

setup; FAKE_POOL=platform run
expect "node not labelled workload: refused, nothing changed" "$([[ $rc -ne 0 && $out == *"expected workload"* ]] && ! node_changed && echo yes)"

setup; FAKE_VM_ID=zzz run
expect "machine ID mismatch: refused without printing raw IDs" "$([[ $rc -ne 0 && $out == *"identity mismatch"* && $out != *zzz* ]] && ! node_changed && echo yes)"

setup; ENVF=$BADENV run
expect "guard refusal: no node or VM call at all" "$([[ $rc -ne 0 ]] && ! grep -q 'multipass' "$FAKE_LOG" && ! grep -q 'get node' "$FAKE_LOG" && echo yes)"

printf '%s\n' "${FIX_ENV/LAB_WORKLOAD_NODE=w1/LAB_WORKLOAD_NODE=node01}" >"$WORK/node01.env"
setup; ENVF=$WORK/node01.env run
expect "workload role node01, rest obs: refused with zero kubectl and multipass calls" "$([[ $rc -ne 0 && ! -s "$FAKE_LOG" && $out == *"LAB_WORKLOAD_NODE='node01'"* ]] && echo yes)"

printf '%s\n' "$FIX_OLD_ENV" >"$WORK/old.env"
setup; ENVF=$WORK/old.env run
expect "complete old configuration: refused with zero kubectl and multipass calls" "$([[ $rc -ne 0 && ! -s "$FAKE_LOG" ]] && echo yes)"

setup; run
expect "every kubectl call pins --kubeconfig and --context" "$(grep -q '^kubectl ' "$FAKE_LOG" && ! grep '^kubectl ' "$FAKE_LOG" | grep -vq -- "^kubectl $FIX_PIN " && echo yes)"
expect "every kubectl node call pins --context" "$(! grep 'get node' "$FAKE_LOG" | grep -vq -- '--context lab ' && echo yes)"

echo "load-image tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
