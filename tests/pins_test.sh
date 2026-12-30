#!/usr/bin/env bash
# Tests for the typed cluster-definition parser and host closure (SPEC-001
# FR-009 point 1, AC-001-12 host part). No network, no multipass: closure is
# purely local. One generated test per pin, from LAB_CLUSTER_DEF_PINS.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
# shellcheck source=tests/lib/pins_fixture.sh
source "$ROOT/tests/lib/pins_fixture.sh"
# shellcheck source=scripts/lib/cluster-def.sh
source "$ROOT/scripts/lib/cluster-def.sh"
lab_fixture "$WORK/root"
pins_fixture
cp "$PIN_DEF" "$WORK/good.env"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; failc=$((failc + 1)); }

# closure: runs lab_check_host_closure on the fixture root; sets rc, out.
closure() {
	rc=0
	out="$(bash -c "source '$ROOT/scripts/lib/guard.sh' && lab_check_host_closure" 2>&1)" || rc=$?
}
reset() { cp "$WORK/good.env" "$PIN_DEF"; }
# expect_fail NAME TEXT: closure must fail and mention TEXT.
expect_fail() {
	closure
	if [[ $rc -ne 0 && "$out" == *"$2"* ]]; then ok "$1"; else no "$1 (rc=$rc, expected '$2'): $out"; fi
	reset
}

closure
if [[ $rc -eq 0 ]]; then ok "complete fixture pins: closure passes"; else no "complete fixture pins: $out"; fi

# ---- generated: every pin, and every size key
gen=0
for key in "${LAB_CLUSTER_DEF_PINS[@]}" "${LAB_CLUSTER_DEF_SIZES[@]}"; do
	pins_set "$key"; expect_fail "generated: $key removed" "missing key $key"
	echo "$key=" >>"$PIN_DEF"; expect_fail "generated: $key empty" "is not KEY=value"
	pins_set "$key" latest; expect_fail "generated: $key=latest" "$key: floating alias"
	# The parser's own reason: with a package version of "x" the closure would
	# also stop later, at the missing cached file.
	pins_set "$key" x; expect_fail "generated: $key wrong type" "$key: not a"
	gen=$((gen + 4))
done
echo "      ($gen generated cases for ${#LAB_CLUSTER_DEF_PINS[@]} pins and ${#LAB_CLUSTER_DEF_SIZES[@]} size keys)"

# ---- file inputs in the cache
cache_file() { # PREFIX: path of the cached file for PREFIX
	local url="PIN_URL_$1" sha
	sha="$(sed -n "s/^${1}_SHA256=//p" "$PIN_DEF")"
	echo "$LAB_ROOT/bin/cache/$sha/$(basename "${!url}")"
}
# The list is compared with the fixture's own: the loop below cannot notice
# an input missing from LAB_CLUSTER_DEF_FILE_INPUTS.
if [[ "${LAB_CLUSTER_DEF_FILE_INPUTS[*]}" == "${PIN_INPUTS[*]}" ]]; then ok "file inputs: the four of T10a without the apt key, and the five Kubernetes packages (A4, T11d)"; else no "file inputs: ${LAB_CLUSTER_DEF_FILE_INPUTS[*]}"; fi
# Same for the pins: the generated cases cannot notice a hash left out of the list.
missing=""
for p in "${PIN_INPUTS[@]}"; do [[ " ${LAB_CLUSTER_DEF_PINS[*]} " == *" ${p}_SHA256 "* ]] || missing+="${p}_SHA256 "; done
if [[ -z "$missing" ]]; then ok "file inputs: the SHA-256 of each one is a required pin"; else no "hashes that are not pins: $missing"; fi
# Every file bootstrap.sh copies to a VM is a file input (A4; since T11d the
# five package files, and no apt key).
used="$(sed -n 's/^\tfor p in \(OBS_[A-Z0-9_ ]*\); do$/\1/p' "$ROOT/scripts/cluster/bootstrap.sh")"
missing=""
for p in $used; do [[ " ${LAB_CLUSTER_DEF_FILE_INPUTS[*]} " == *" $p "* ]] || missing+="$p "; done
if [[ -n "$used" && -z "$missing" ]]; then ok "file inputs: hold everything bootstrap.sh copies ($used)"; else no "bootstrap.sh copies inputs that are not checked: [$missing] of [$used]"; fi
for p in "${PIN_INPUTS[@]}"; do
	url="PIN_URL_$p"
	got="$(lab_read_cluster_def "$PIN_DEF" pins && lab_input_url "$p")" || true
	if [[ "$got" == "${!url}" ]]; then ok "URL of $p"; else no "URL of $p: [$got], expected [${!url}]"; fi
done
for p in "${LAB_CLUSTER_DEF_FILE_INPUTS[@]}"; do
	f="$(cache_file "$p")"
	mv "$f" "$f.away"; expect_fail "file input $p: cached file missing" "$p: cached file missing"; mv "$f.away" "$f"
	cp "$f" "$f.orig"; printf 'x' >>"$f"; expect_fail "file input $p: cached file corrupted" "$p: cached file SHA-256"; mv "$f.orig" "$f"
	mv "$f" "$f.real"; ln -s "$f.real" "$f"; expect_fail "file input $p: cached file is a symlink" "$p: cached file missing"; rm "$f"; mv "$f.real" "$f"
done

# ---- flannel manifest
M="$LAB_ROOT/cluster/flannel/kube-flannel.yml"
cp "$M" "$WORK/manifest.orig"
mv "$M" "$M.away"; expect_fail "flannel manifest missing" "flannel manifest cluster/flannel/kube-flannel.yml missing"; mv "$M.away" "$M"
printf '# x\n' >>"$M"; expect_fail "flannel manifest changed" "flannel manifest SHA-256"; cp "$WORK/manifest.orig" "$M"
# A manifest whose images differ from the pins (re-pinned so only the image rule fires).
set_manifest() { printf '%s\n' "$@" >"$M"; pins_set OBS_FLANNEL_MANIFEST_SHA256 "$(shasum -a 256 "$M" | awk '{print $1}')"; }
FL="$(sed -n 's/^OBS_IMG_FLANNEL=//p' "$PIN_DEF")" FLC="$(sed -n 's/^OBS_IMG_FLANNEL_CNI=//p' "$PIN_DEF")"
set_manifest "      - image: $FL" "      - image: ghcr.io/flannel-io/flannel:v0.27.0"
expect_fail "flannel manifest image by tag" "are not exactly the pinned flannel images"
cp "$WORK/manifest.orig" "$M"
set_manifest "      - image: $FL"
expect_fail "flannel manifest missing the CNI image" "are not exactly the pinned flannel images"
cp "$WORK/manifest.orig" "$M"
set_manifest "      - image: $FL" "      - image: $FLC" "      - image: docker.io/library/busybox@sha256:$(printf '%064d' 7)"
expect_fail "flannel manifest with an extra image" "are not exactly the pinned flannel images"
cp "$WORK/manifest.orig" "$M"
# Quoted images are read too: the two pinned images quoted pass, and a third
# quoted image is refused by name, with the manifest pin updated each time.
EXTRA="registry.example/extra@sha256:$(printf '%064d' 7)"
set_manifest "      - image: \"$FL\"" "      - image: '$FLC'"
closure
if [[ $rc -eq 0 ]]; then ok "flannel manifest with the pinned images quoted: closure passes"; else no "quoted pinned images: $out"; fi
reset; cp "$WORK/manifest.orig" "$M"
set_manifest "      - image: $FL" "      - image: $FLC" "      - image: \"$EXTRA\""
expect_fail "flannel manifest with a third image in double quotes" "$EXTRA"
cp "$WORK/manifest.orig" "$M"
set_manifest "      - image: $FL" "      - image: $FLC" "      - image: '$EXTRA'"
expect_fail "flannel manifest with a third image in single quotes" "$EXTRA"
cp "$WORK/manifest.orig" "$M"

# ---- URL rules
pins_set OBS_CONTAINERD_URL https://evil.example.com/containerd-2.2.1-linux-arm64.tar.gz
expect_fail "URL on another host" "OBS_CONTAINERD_URL: not an https URL on github.com"
pins_set OBS_CONTAINERD_URL http://github.com/containerd/containerd/releases/download/v2.2.1/c.tar.gz
expect_fail "URL over http" "OBS_CONTAINERD_URL: not an https URL"
pins_set OBS_IMAGE_URL https://cloud-images.ubuntu.com/releases/noble/release/ubuntu-24.04-server-cloudimg-arm64.img
expect_fail "image URL without a dated release directory" "dated release-YYYYMMDD"
pins_set OBS_IMAGE_URL https://cloud-images.ubuntu.com/noble/current/noble-server-cloudimg-arm64.img
expect_fail "image URL in current/" "OBS_IMAGE_URL: floating alias"
pins_set OBS_IMG_PAUSE registry.k8s.io/pause:3.10
expect_fail "image pinned by tag" "OBS_IMG_PAUSE: not a valid image"
pins_set OBS_IMG_PAUSE "registry.k8s.io/pause@sha256:$(printf '%063d' 1)"
expect_fail "image digest too short" "OBS_IMG_PAUSE: not a valid image"
pins_set OBS_PKG_KUBEADM '1.37.*'
expect_fail "package version with a wildcard" "is not KEY=value"
echo "OBS_UNKNOWN_PIN=1" >>"$PIN_DEF"
expect_fail "unknown key" "unknown key OBS_UNKNOWN_PIN"
dup="$(grep '^OBS_RUNC_VERSION=' "$PIN_DEF")"; echo "$dup" >>"$PIN_DEF"
expect_fail "duplicate pin" "duplicate key OBS_RUNC_VERSION"

# ---- the repository file: every key of every group, typed (pins written by
# G4, 2026-12-13), and the committed flannel manifest present as a regular
# file whose SHA-256 is its pin. Its images are read by lab_check_host_closure
# (tested above on the fixture); closure against the real cache (bin/cache,
# not in git) is T10c, recorded with its own evidence.
rc=0
out="$(env -u LAB_ROOT bash -c "source '$ROOT/scripts/lib/guard.sh' && lab_read_cluster_def \"\$LAB_CLUSTER_DEF_FILE\" definition sizes pins" 2>&1)" || rc=$?
if [[ $rc -eq 0 ]]; then ok "repository cluster/obs-cluster.env: definition, sizes and the ${#LAB_CLUSTER_DEF_PINS[@]} pins parse"; else no "repository file: $out"; fi
rc=0
# shellcheck disable=SC2016 # the inner script is single-quoted on purpose
out="$(env -u LAB_ROOT bash -c '
	source "'"$ROOT"'/scripts/lib/guard.sh" && lab_read_cluster_def "$LAB_CLUSTER_DEF_FILE" pins || exit 1
	f="$LAB_ROOT/$OBS_FLANNEL_MANIFEST"
	[[ -f "$f" && ! -L "$f" ]] || { echo "manifest $OBS_FLANNEL_MANIFEST is not a regular file"; exit 1; }
	[[ "$(lab_sha256_file "$f")" == "$OBS_FLANNEL_MANIFEST_SHA256" ]] || { echo "manifest hash differs from its pin"; exit 1; }
' 2>&1)" || rc=$?
if [[ $rc -eq 0 ]]; then
	ok "repository flannel manifest: a regular file that hashes to its pin"
else
	no "repository flannel manifest: rc=$rc $out"
fi

# ---- make clean keeps what is not build output
# bin/ also holds the pinned inputs (bin/cache), the resolver runs (bin/t10b),
# design notes and image archives; a rebuild cannot always get them back.
CL="$WORK/clean"
mkdir -p "$CL/bin/cache/aa" "$CL/bin/t10b/run" "$CL/bin/handoff" "$CL/bin/image"
cp "$ROOT/Makefile" "$CL/Makefile"
keep=(bin/cache/aa/input bin/t10b/run/run.ok bin/handoff/plan.md bin/image/x.tar bin/image/x.meta)
for f in "${keep[@]}" bin/incident-workload bin/incident-workload-linux-arm64; do echo x >"$CL/$f"; done
rc=0
out="$(make -C "$CL" clean 2>&1)" || rc=$?
kept=yes
for f in "${keep[@]}"; do [[ -f "$CL/$f" ]] || kept="no: $f"; done
if [[ $rc -eq 0 && "$kept" == yes ]]; then ok "make clean: pinned inputs, resolver runs, notes and images kept"; else no "make clean (rc=$rc, kept $kept): $out"; fi
if [[ ! -e "$CL/bin/incident-workload" && ! -e "$CL/bin/incident-workload-linux-arm64" ]]; then ok "make clean: compiled binaries removed"; else no "make clean: binaries left: $out"; fi
rc=0
out="$(make -C "$CL" clean 2>&1)" || rc=$?
if [[ $rc -eq 0 ]]; then ok "make clean: nothing to remove is not an error"; else no "make clean, second run (rc=$rc): $out"; fi

echo "pins tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
