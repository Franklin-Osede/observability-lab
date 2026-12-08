#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2119,SC2120 # sed/awk/jq programs are single-quoted; g3b takes optional arguments
# Tests for scripts/cluster/resolve-pins.sh through t10b-evidence.sh (SPEC-001
# T10b, plan v7 sections 4-6). Fake curl, gpg, gpgv, ar, tar, zstd and git on
# a closed PATH: no network, no GnuPG. Every case runs in its own copy of the
# fixture; cases run in parallel (T10B_JOBS, default 8). T10B_ONLY="name ..."
# runs only those cases (used by tests/mutation/spec001_t10b.sh).
#
# A failing case asserts where it stops (RESULT: FAIL at <R#>), that no later
# request was made, that run.ok and marker.pending are absent, that the cache
# is unchanged (G3a) and that the evidence ends with resolver-exit: <rc>.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || { chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; }' EXIT
BASE="$WORK/base"
mkdir -p "$BASE/bin" "$WORK/c"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
# shellcheck source=tests/lib/t10b_fixture.sh
source "$ROOT/tests/lib/t10b_fixture.sh"
t10b_fakes "$BASE/bin"
for t in jq bash; do ln -s "$(command -v "$t")" "$BASE/bin/$t"; done
SAFE_PATH="$BASE/bin:/usr/bin:/bin"
export FAKE_ROUTES="$BASE/routes" FAKE_LOG="$BASE/calls.log" FAKE_STDIN_LOG="$BASE/stdin.log" FAKE_ENV_LOG="$BASE/env.log"
t10b_world "$BASE"
lab_fixture "$BASE/root"
printf '%s\n' '# test fixture: definition and sizes, no pins yet' OBS_CONTEXT=lab OBS_CONTROL_PLANE=cp OBS_WORKLOAD_NODE=w1 \
	OBS_PLATFORM_NODE=w2 OBS_CP_CPUS=2 OBS_CP_MEMORY=4G OBS_CP_DISK=20G OBS_W1_CPUS=2 OBS_W1_MEMORY=3G OBS_W1_DISK=15G \
	OBS_W2_CPUS=2 OBS_W2_MEMORY=4G OBS_W2_DISK=20G OBS_POD_CIDR=10.244.0.0/16 >"$LAB_ROOT/cluster/obs-cluster.env"
mkdir -p "$LAB_ROOT/bin/cache"
unset LAB_ROOT

if [[ "$(PATH="$SAFE_PATH" command -v curl)" != "$BASE/bin/curl" ]]; then echo "FAIL  closed PATH"; exit 1; fi
echo "PASS  closed PATH: only the fake curl is reachable"
KS="https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x$T10B_UFPR"
K8S_KEY_SHA="$(t10b_sha "$T10B_K8S_KEY")"
ZERO64=0000000000000000000000000000000000000000000000000000000000000000

# ---- helpers available inside a case (C, LAB_ROOT, FAKE_* and T10B_R are per case)

ok() { echo "PASS  $1"; }
no() { echo "FAIL  $1 (rc=${rc:-}): $(printf '%s' "${out:-}" | grep -E 'RESULT|REFUSED|refused|t10b-evidence' | tr '\n' ' ' | cut -c1-400)"; }
check() { if [[ "$2" == yes ]]; then ok "$1"; else no "$1"; fi; }
put() { t10b_put "$@"; }
route_file() { awk -v u="$1" '$1 == u {f = $3} END {print f}' "$FAKE_ROUTES"; }
json_edit() { # URL JQ: the URL's current body edited with jq
	local f
	f="$(jq -c "$2" "$(route_file "$1")" | put "edit-$RANDOM.json")"
	t10b_set_body "$1" "$f"
}
text_edit() { # URL SED: the URL's current body edited with sed -E
	local f
	f="$(sed -E "$2" "$(route_file "$1")" | put "edit-$RANDOM.txt")"
	t10b_set_body "$1" "$f"
}
resign_packages() { # FILE: Release and InRelease for a new Packages
	local p="$1" r st
	r="$(printf 'Origin: test\nSHA256:\n %s %s Packages\n' "$(t10b_sha "$p")" "$(wc -c <"$p" | tr -d ' ')" | put Release.edit)"
	st="$({ printf 'FAKECLEARSIG primary=%s signer=%s sha=%s\n' "$T10B_KFPR" "$T10B_KFPR" "$(t10b_sha "$r")"; cat "$r"; } | put InRelease.edit)"
	t10b_set_body "$T10B_APT/InRelease" "$st"
	t10b_set_body "$T10B_APT/Packages" "$p"
}
packages_edit() { # AWK program over Packages stanzas (paragraph mode), then re-signed
	resign_packages "$(awk 'BEGIN { RS = ""; ORS = "\n\n" } '"$1" "$BASE/r/Packages" | put Packages.edit)"
}
cni_pkg() { # FILES [xz|gz|zst]: a kubernetes-cni package with these files, indexed and signed
	t10b_cni_deb "${2:-xz}" "$1"
	t10b_packages ""
	t10b_set_body "$T10B_APT/arm64/kubernetes-cni_1.7.1-1.1_arm64.deb" "$T10B_DEB"
}
flannel_edit() { # SED over kube-flannel.yml; release digest follows
	T10B_FLANNEL_YML="$(sed -E "$1" "$BASE/r/kube-flannel.yml" | put kube-flannel.edit.yml)"
	t10b_flannel_release
}
listing() { [[ -d "$1" ]] && (cd "$1" && find . -type f | LC_ALL=C sort | while IFS= read -r f; do echo "$f $(shasum -a 256 "$f" | awk '{print $1}')"; done); }

# phase PHASE ARGS...: the wrapper; sets rc, out, EV (evidence path), RD (run dir).
phase() {
	: >"$FAKE_LOG"
	rc=0
	out="$(env PATH="$SAFE_PATH" bash "$ROOT/scripts/cluster/t10b-evidence.sh" "$@" 2>&1)" || rc=$?
	EV="$LAB_ROOT/$(printf '%s\n' "$out" | sed -n 's/^t10b-evidence: evidence: \([^;]*\);.*/\1/p' | tail -1)"
	RD="$LAB_ROOT/bin/t10b/$(printf '%s\n' "$out" | sed -n 's/^t10b-evidence: evidence: .*; run: //p' | tail -1)"
}
g3a() { phase metadata "$@"; }
g3b() { phase artifacts --run "$G3A_RUN" --k8s-key-sha256 "$K8S_KEY_SHA" "$@"; }
# direct ARGS...: the resolver without the wrapper (evidence created here).
direct() {
	local ev="evidence/dev/2026-01-01-spec-001-t10b-metadata.txt"
	mkdir -p "$LAB_ROOT/evidence/dev"
	: >"$LAB_ROOT/$ev"
	DRUN="20260101T000000Z-metadata-abcdef"
	EV="$LAB_ROOT/$ev" RD="$LAB_ROOT/bin/t10b/$DRUN"
	: >"$FAKE_LOG"
	rc=0
	out="$(env PATH="$SAFE_PATH" "$@" "$ROOT/scripts/cluster/resolve-pins.sh" metadata --evidence "$ev" --run-id "$DRUN" 2>"$C/stderr")" || rc=$?
}
max_req() { grep -oE '^R[0-9]+[a-z]? GET ' "$EV" | sed -E 's/^R([0-9]+).*/\1/' | sort -n | tail -1; }
cache_same() { [[ "$(listing "$LAB_ROOT/bin/cache")" == "$(cat "$C/cache.before")" ]]; }
# fails STEP TEXT: the run stopped at STEP with TEXT in the reason.
fails() {
	local n="${1#R}" mx
	n="${n%%[!0-9]*}"
	mx="$(max_req)"
	[[ $rc -ne 0 && -f "$EV" ]] || return 1
	grep "^RESULT: FAIL at $1: " "$EV" | grep -qF -- "$2" || return 1
	[[ -z "$n" || -z "$mx" || "$mx" -le "$n" ]] || return 1
	[[ ! -e "$RD/run.ok" && ! -e "$RD/marker.pending" && ! -e "$RD/marker.pending.tmp" ]] || return 1
	[[ "$(tail -n 1 "$EV")" == "resolver-exit: $rc" && "$(grep -c '^resolver-exit:' "$EV")" == 1 ]] || return 1
	[[ -z "$(find "$LAB_ROOT/bin/cache" -name '.part.*')" ]] || return 1
	return 0
}
fails_g3a() { fails "$@" && cache_same; }
succeeded() { [[ $rc -eq 0 && -f "$RD/run.ok" && ! -e "$RD/marker.pending" && "$(tail -n 1 "$EV")" == "resolver-exit: 0" ]] && grep -q '^RESULT: CHECKS VERIFIED' "$EV"; }
no_canary() { ! grep -rqF -- "$T10B_TOKEN" "$LAB_ROOT" "$FAKE_LOG" "$FAKE_ENV_LOG" && [[ "$out" != *"$T10B_TOKEN"* ]]; }

# ---- G3a: success and general properties

c_success() {
	g3a
	check "G3a: all checks pass, run.ok published by the wrapper, cache unchanged" "$(succeeded && cache_same && echo yes)"
	check "  newest dated release chosen (20261201), kernel from the signed .manifest" \
		"$(grep -qx META_UBUNTU_RELEASE=20261201 "$RD/metadata.env" && grep -qx OBS_KERNEL=6.8.0-90-generic "$RD/metadata.env" && echo yes)"
	check "  cri-tools: no package declares it, 1.36.0-1.1 and 1.37.0-1.1 present; lab rule picks the 1.37 series, recorded as a lab rule" \
		"$(grep -qx OBS_PKG_CRI_TOOLS=1.37.0-1.1 "$RD/metadata.env" && grep -q '^OBS_PKG_CRI_TOOLS	1.37.0-1.1	R8 Packages	only arm64 version in the Kubernetes minor series 1.37 (lab rule, amendment A2)' "$RD/provenance.tsv" && ! grep -q 'cri-tools (' "$RD/R8-Packages" && echo yes)"
	check "  packages: kubeadm/kubelet/kubectl 1.37.2-1.1, cri-tools 1.37.0-1.1, kubernetes-cni 1.7.1-1.1" \
		"$(grep -qx OBS_PKG_CRI_TOOLS=1.37.0-1.1 "$RD/metadata.env" && grep -qx OBS_PKG_KUBERNETES_CNI=1.7.1-1.1 "$RD/metadata.env" && grep -qx OBS_PKG_KUBECTL=1.37.2-1.1 "$RD/metadata.env" && echo yes)"
	check "  runc version from containerd's runc-version at the pinned commit; unit URL names that commit" \
		"$(grep -qx OBS_RUNC_VERSION=1.3.4 "$RD/metadata.env" && grep -qx "OBS_CONTAINERD_UNIT_URL=https://raw.githubusercontent.com/containerd/containerd/$T10B_CC/containerd.service" "$RD/metadata.env" && echo yes)"
	check "  CNI inventory recorded; Q1: delegate bridge and IPAM host-local from source defaults, loopback needed" \
		"$(grep -qx bridge "$RD/R10-cni-inventory.txt" && grep -q 'delegate.type absent (absent)' "$EV" && grep -q 'flannel delegate bridge (default at' "$EV" && grep -q 'required \[bridge flannel host-local loopback portmap\]' "$EV" && echo yes)"
	check "  agnhost 2.66.1 (three parts, as in the real v1.37.2 manifest) read at R23 and matched by VERSION" "$(grep -q '^  ok: agnhost 2.66.1 at ' "$EV" && echo yes)"
	check "  R24c: final stage adds agnhost with ADD agnhost agnhost (real v1.37.2 form); recorded as a source check, /agnhost startup left to AC-001-16" \
		"$(grep -q '^  source check only (R24c): the final stage adds agnhost to the relative path agnhost with no WORKDIR; .*(AC-001-16)$' "$EV" && echo yes)"
	check "  ten image pins and their arm64 digests are typed (parser rules)" \
		"$([[ $(grep -c '^OBS_IMG_' "$RD/metadata.env") == 20 ]] && echo yes)"
	check "  staging: metadata.env, provenance.tsv, stage-manifest.sha256 listing every other staged file" \
		"$([[ -f $RD/metadata.env && -f $RD/provenance.tsv ]] && (cd "$RD" && shasum -a 256 -c stage-manifest.sha256 >/dev/null 2>&1) && [[ $(wc -l <"$RD/stage-manifest.sha256") -eq $(($(command ls "$RD" | grep -cv -e '^stage-manifest.sha256$' -e '^run.ok$'))) ]] && echo yes)"
	check "  every request: -q first, --globoff, https only, --max-redirs 0, never --location" \
		"$(! grep -v '^curl -q ' "$FAKE_LOG" | grep -v '^VIOLATION' | grep -q . && ! grep '^curl ' "$FAKE_LOG" | grep -v -- ' --globoff ' | grep -q . && ! grep '^curl ' "$FAKE_LOG" | grep -v -- '--proto =https' | grep -q . && ! grep '^curl ' "$FAKE_LOG" | grep -v -- '--max-redirs 0' | grep -q . && ! grep -Eq -- ' (-L|--location)( |$)' "$FAKE_LOG" && echo yes)"
	check "  ghcr.io only in memory mode with curl output to a pipe (no violation)" "$(! grep -q VIOLATION "$FAKE_LOG" && echo yes)"
	check "  token canary: absent from arguments, environment, staging, evidence and output" "$(no_canary && echo yes)"
	check "  token canary: present only on curl's stdin, only for ghcr.io" \
		"$(grep -qF "$T10B_TOKEN" "$FAKE_STDIN_LOG" && ! awk -F'\t' '$1 != "ghcr.io"' "$FAKE_STDIN_LOG" | grep -q . && echo yes)"
	check "  evidence: relative paths only (no work directory), before and after state, O1 source" \
		"$(! grep -qF "$C" "$EV" && grep -q '^--- BEFORE STATE' "$EV" && grep -q '^--- AFTER STATE' "$EV" && grep -q 'verify-image-checksum' "$EV" && echo yes)"
	check "  GitHub API requests: at most 11" "$([[ $(grep -c 'https://api.github.com/' "$FAKE_LOG") -le 11 ]] && echo yes)"
}

c_release_given() {
	g3a --ubuntu-release 20261201 --flannel-version "$T10B_F" --k8s-key-sha256 "$K8S_KEY_SHA"
	check "retry with UBUNTU_RELEASE, FLANNEL_VERSION and K8S_KEY_SHA256: listing and latest release not requested" \
		"$(succeeded && ! grep -qF "$T10B_UB/ " "$FAKE_LOG" && ! grep -q 'releases/latest' "$FAKE_LOG" && grep -q 'R2 skipped' "$EV" && echo yes)"
}

c_dirty_tree() {
	FAKE_GIT_STATUS=" M scripts/x.sh" g3a
	check "working tree not clean: refused at R0, zero requests" "$(fails_g3a R0 "working tree not clean" && [[ ! -s $FAKE_LOG ]] && echo yes)"
}

# real_git: the case's LAB_ROOT becomes a real Git repository with one commit
# (bin/ ignored, as in the lab), and $C/git-bin holds only a link to the real
# git, put in front of the closed PATH; curl and every other tool stay fake.
REAL_GIT="$(command -v git)"
real_git() {
	mkdir -p "$C/git-bin"
	ln -s "$REAL_GIT" "$C/git-bin/git"
	export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
	printf 'bin/\n' >"$LAB_ROOT/.gitignore"
	git -C "$LAB_ROOT" init -q &&
		git -C "$LAB_ROOT" add -A &&
		git -C "$LAB_ROOT" -c user.name=t -c user.email=t@t commit -qm fixture
}
c_git_own_evidence() {
	real_git || { no "real Git fixture"; return; }
	SAFE_PATH="$C/git-bin:$SAFE_PATH" g3a
	check "real Git, clean tree: the run's own new evidence file does not stop R0; run.ok published" \
		"$(succeeded && cache_same && grep -q "^working tree: clean except this run's evidence ${EV#"$LAB_ROOT/"} (untracked)" "$EV" && grep -q "^revision: $(git -C "$LAB_ROOT" rev-parse HEAD)" "$EV" && echo yes)"
	check "  closed PATH with real Git: curl is still the fake" "$([[ "$(PATH="$C/git-bin:$SAFE_PATH" command -v curl)" == "$BASE/bin/curl" ]] && echo yes)"
}
c_git_other_untracked() {
	real_git || { no "real Git fixture"; return; }
	printf 'x\n' >"$LAB_ROOT/notes.txt"
	SAFE_PATH="$C/git-bin:$SAFE_PATH" g3a
	check "real Git: another untracked file next to the own evidence: refused at R0, zero requests" \
		"$(fails_g3a R0 "working tree not clean (1 entries besides this run's evidence)" && [[ ! -s $FAKE_LOG ]] && echo yes)"
}
c_git_prior_evidence() {
	real_git || { no "real Git fixture"; return; }
	mkdir -p "$LAB_ROOT/evidence/dev"
	: >"$LAB_ROOT/evidence/dev/2026-01-01-spec-001-t10b-metadata.txt"
	SAFE_PATH="$C/git-bin:$SAFE_PATH" g3a
	check "real Git: an earlier uncommitted evidence file is not excluded: refused at R0, zero requests" \
		"$(fails_g3a R0 "working tree not clean (1 entries" && [[ ! -s $FAKE_LOG ]] && [[ $EV != */2026-01-01-spec-001-t10b-metadata.txt ]] && echo yes)"
}
c_git_untracked_dir() {
	real_git || { no "real Git fixture"; return; }
	mkdir -p "$LAB_ROOT/evidence/dev/new"
	printf 'x\n' >"$LAB_ROOT/evidence/dev/new/a.txt"
	printf 'x\n' >"$LAB_ROOT/evidence/dev/new/b.txt"
	SAFE_PATH="$C/git-bin:$SAFE_PATH" g3a
	check "real Git: files in an untracked directory are listed one by one and stop R0" \
		"$(fails_g3a R0 "working tree not clean (2 entries" && [[ ! -s $FAKE_LOG ]] && echo yes)"
}
c_git_modified() {
	real_git || { no "real Git fixture"; return; }
	printf '# edit\n' >>"$LAB_ROOT/cluster/obs-cluster.env"
	SAFE_PATH="$C/git-bin:$SAFE_PATH" g3a
	check "real Git: a modified tracked file stops R0 even with the own evidence excluded" \
		"$(fails_g3a R0 "working tree not clean (1 entries" && [[ ! -s $FAKE_LOG ]] && echo yes)"
}

c_never_publishes() {
	direct bash
	check "resolver alone: marker.pending written, never run.ok, never an exit line in the evidence" \
		"$([[ $rc -eq 0 && -f $RD/marker.pending && ! -e $RD/run.ok ]] && ! grep -qE '^(resolver-exit|exit):' "$EV" && echo yes)"
}

c_bash_x() {
	direct bash -x
	check "resolver under bash -x: token canary absent from the trace" "$([[ $rc -eq 0 && -s $C/stderr ]] && ! grep -qF -- "$T10B_TOKEN" "$C/stderr" && no_canary && echo yes)"
}

c_staging_exists() {
	mkdir -p "$LAB_ROOT/bin/t10b/20260101T000000Z-metadata-abcdef"
	direct bash
	check "staging directory already exists: refused, zero requests" "$([[ $rc -ne 0 && ! -s $FAKE_LOG ]] && grep -q 'RESULT: FAIL at R0: staging .* already exists' "$EV" && echo yes)"
}

c_fault_write() {
	LAB_TEST_FAULT=close-write g3a
	check "closing: write error: no marker.pending, no run.ok" "$(fails_g3a R53 "cannot write metadata.env" && echo yes)"
}

c_fault_reread() {
	LAB_TEST_FAULT=close-reread g3a
	check "closing: evidence re-read missing a block: no marker.pending, no run.ok" "$(fails_g3a R53 "re-read is missing" && echo yes)"
}

# ---- Ubuntu

c_key_fpr() {
	t10b_set_body "$KS" "$(printf 'FAKEKEY\npub:-::%s\n' 9999888877776666555544443333222211110000 | put k)"
	g3a
	check "R1 key with another fingerprint: refused" "$(fails_g3a R1 "differs from the expected" && echo yes)"
}
c_key_two() {
	t10b_set_body "$KS" "$(printf 'FAKEKEY\npub:-::%s\npub:-::%s\n' "$T10B_UFPR" "$T10B_USUB" | put k)"
	g3a
	check "R1 key file with two primary keys: refused" "$(fails_g3a R1 "holds 2 primary keys" && echo yes)"
}
c_key_revoked() {
	t10b_set_body "$KS" "$(printf 'FAKEKEY\npub:r::%s\n' "$T10B_UFPR" | put k)"
	g3a
	check "R1 revoked key: refused" "$(fails_g3a R1 "revoked" && echo yes)"
}
c_key_expired() {
	t10b_set_body "$KS" "$(printf 'FAKEKEY\npub:-:1000000000:%s\n' "$T10B_UFPR" | put k)"
	g3a
	check "R1 expired key: refused" "$(fails_g3a R1 "expired" && echo yes)"
}
c_sums_badsig() {
	text_edit "$T10B_UB/release-$T10B_D/SHA256SUMS" '1s/^/x/'
	g3a
	check "R4 SHA256SUMS changed after signing: BADSIG, refused" "$(fails_g3a R4 "BADSIG" && echo yes)"
}
c_sums_other_key() {
	text_edit "$T10B_UB/release-$T10B_D/SHA256SUMS.gpg" "s/primary=$T10B_UFPR/primary=$T10B_KFPR/"
	g3a
	check "R4 signed by a key not in the keyring: NO_PUBKEY, refused" "$(fails_g3a R4 "NO_PUBKEY" && echo yes)"
}
c_sums_two_validsig() {
	text_edit "$T10B_UB/release-$T10B_D/SHA256SUMS.gpg" 's/$/ validsig=2/'
	g3a
	check "R4 two VALIDSIG lines: refused" "$(fails_g3a R4 "exactly one VALIDSIG, found 2" && echo yes)"
}
c_sums_expkeysig() {
	text_edit "$T10B_UB/release-$T10B_D/SHA256SUMS.gpg" 's/$/ status=EXPKEYSIG/'
	g3a
	check "R4 EXPKEYSIG with gpgv exit 0: refused" "$(fails_g3a R4 "EXPKEYSIG" && echo yes)"
}
c_sums_exit() {
	text_edit "$T10B_UB/release-$T10B_D/SHA256SUMS.gpg" 's/$/ exit=2/'
	g3a
	check "R4 gpgv exits 2 without a bad status: refused" "$(fails_g3a R4 "gpgv exited 2" && echo yes)"
}
c_sums_subkey_primary() {
	text_edit "$T10B_UB/release-$T10B_D/SHA256SUMS.gpg" "s/signer=$T10B_USUB/signer=$T10B_UFPR/"
	g3a
	check "R4 signed directly by the primary key (no subkey): accepted" "$(succeeded && echo yes)"
}
c_img_not_listed() {
	T10B_IMG_FILE="$BASE/r/image.img"
	local s g
	s="$(printf '%s *%s.manifest\n' "$(t10b_sha "$T10B_MAN_FILE")" "$T10B_IMG" | put sums)"
	g="$(printf 'FAKESIG primary=%s signer=%s sha=%s\n' "$T10B_UFPR" "$T10B_USUB" "$(t10b_sha "$s")" | put sums.gpg)"
	t10b_set_body "$T10B_UB/release-$T10B_D/SHA256SUMS" "$s"
	t10b_set_body "$T10B_UB/release-$T10B_D/SHA256SUMS.gpg" "$g"
	g3a
	check "image not in the signed list: refused" "$(fails_g3a R4 "$T10B_IMG.img: expected exactly one checksum line, found 0" && echo yes)"
}
c_manifest_hash() {
	t10b_set_body "$T10B_UB/release-$T10B_D/$T10B_IMG.manifest" "$(printf 'linux-image-6.8.0-91-generic\t1\n' | put m)"
	g3a
	check "R5 .manifest differs from its signed line: refused" "$(fails_g3a R5 "differs from its signed line" && echo yes)"
}
c_two_kernels() {
	T10B_MAN_FILE="$(printf 'linux-image-6.8.0-90-generic\t1\nlinux-image-6.8.0-91-generic\t1\n' | put m)"
	t10b_ubuntu_sums
	t10b_set_body "$T10B_UB/release-$T10B_D/$T10B_IMG.manifest" "$T10B_MAN_FILE"
	g3a
	check "R5 two kernel packages in the .manifest: refused" "$(fails_g3a R5 "matched 2 times" && echo yes)"
}

# ---- Kubernetes apt

c_k8s_key_changed() {
	g3a --k8s-key-sha256 "$ZERO64"
	check "R6 K8S_KEY_SHA256 differs on a retry: refused (key changed after first use)" "$(fails_g3a R6 "changed after first use" && echo yes)"
}
c_inrelease_badsig() {
	text_edit "$T10B_APT/InRelease" '$s/$/x/'
	g3a
	check "R7 InRelease altered: BADSIG, refused" "$(fails_g3a R7 "BADSIG" && echo yes)"
	check "  no R7-Release and no temporary file left after the refusal" "$(r7_absent && echo yes)"
}
# r7_absent: neither the verified text nor its temporary file is in staging.
r7_absent() { [[ -d "$RD" && ! -e "$RD/R7-Release" && ! -e "$RD/R7-Release.verify.tmp" && ! -e "$RD/R7-Release.part" ]]; }
c_inrelease_empty_text() {
	text_edit "$T10B_APT/InRelease" '1s/$/ text=empty/'
	g3a
	check "R7 good signature but no signed text written: refused at R7, R7-Release absent, Packages not requested" \
		"$(fails_g3a R7 "gpgv wrote no signed text for R7-Release" && r7_absent && ! grep -q '/Packages' "$FAKE_LOG" && echo yes)"
}
c_inrelease_wrong_key() {
	text_edit "$T10B_APT/InRelease" "1s/primary=$T10B_KFPR/primary=$T10B_UFPR/"
	g3a
	check "R7 InRelease signed by a key outside the keyring: refused, no temporary file left" "$(fails_g3a R7 "NO_PUBKEY" && r7_absent && echo yes)"
}
c_inrelease_stdout() {
	g3a
	check "R7: gpgv called with --output - and --status-fd 3; the text reaches R7-Release, not a .part file" \
		"$(succeeded && grep -q -- '--status-fd 3 --output - ' "$FAKE_LOG.gpgv" && [[ -s $RD/R7-Release && ! -e $RD/R7-Release.part && ! -e $RD/R7-Release.verify.tmp ]] && grep -q '^R7-Release$' <(awk '{print $2}' "$RD/stage-manifest.sha256") && echo yes)"
}
c_packages_hash() {
	text_edit "$T10B_APT/Packages" '1s/^/X/'
	g3a
	check "R8 Packages differs from its InRelease entry: refused" "$(fails_g3a R8 "differs from InRelease" && echo yes)"
}
c_packages_gz() {
	local gz r st
	gz="$T10B_R/Packages.gz"
	gzip -c "$BASE/r/Packages" >"$gz"
	r="$(printf 'Origin: test\nSHA256:\n %s %s Packages.gz\n' "$(t10b_sha "$gz")" "$(wc -c <"$gz" | tr -d ' ')" | put Release.gz)"
	st="$({ printf 'FAKECLEARSIG primary=%s signer=%s sha=%s\n' "$T10B_KFPR" "$T10B_KFPR" "$(t10b_sha "$r")"; cat "$r"; } | put InRelease.gz)"
	t10b_set_body "$T10B_APT/InRelease" "$st"
	t10b_set_body "$T10B_APT/Packages.gz" "$gz"
	g3a
	check "R8 only Packages.gz listed: hash checked, decompressed, accepted" "$(succeeded && grep -q 'R8 GET .*Packages.gz' "$EV" && echo yes)"
}
c_kubeadm_two() {
	t10b_packages "$(printf 'Package: kubeadm\nVersion: 1.37.2-2.1\nArchitecture: arm64\nFilename: arm64/kubeadm_1.37.2-2.1_arm64.deb\nSHA256: %s\nSize: 1\n' "$ZERO64")"
	g3a
	check "R9 two 1.37.2 revisions of kubeadm: refused" "$(fails_g3a R9 "kubeadm: 2 arm64 versions" && echo yes)"
}
c_kubectl_missing() {
	packages_edit '!($0 ~ /^Package: kubectl\n/) {print}'
	g3a
	check "R9 kubectl 1.37.2 missing: refused" "$(fails_g3a R9 "kubectl: 0 arm64 versions" && echo yes)"
}
c_unexpected_dep() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/conntrack/, "conntrack, kubelet-extra (>= 1.0)"); print }
		END { printf "Package: kubelet-extra\nVersion: 1.0\nArchitecture: arm64\nFilename: arm64/x.deb\nSHA256: %s\nSize: 1\n\n", "'"$ZERO64"'" }'
	g3a
	check "R9 same-repo dependency that is not a pinned key: refused" "$(fails_g3a R9 "unexpected same-repo dependency: kubelet-extra" && echo yes)"
}
c_dep_continuation() {
	packages_edit '{ if ($0 ~ /^Package: kubeadm\nVersion: 1.37.2-1.1\nArchitecture: arm64/) { sub(/Depends: kubelet \(>= 1.30.0\), kubectl \(>= 1.30.0\), /, "Depends: kubelet (>= 1.30.0),\n kubectl (>= 1.30.0),\n kubeadm-extra (>= 1.0), ") }; print }
		END { printf "Package: kubeadm-extra\nVersion: 1.0\nArchitecture: arm64\nFilename: arm64/x.deb\nSHA256: %s\nSize: 1\n\n", "'"$ZERO64"'" }'
	g3a
	check "R9 dependency on a Depends continuation line: read, unexpected same-repo dependency refused" "$(fails_g3a R9 "unexpected same-repo dependency: kubeadm-extra" && echo yes)"
}
c_dep_continuation_constraint() {
	packages_edit '{ if ($0 ~ /^Package: kubeadm\nVersion: 1.37.2-1.1\nArchitecture: arm64/) sub(/Depends: kubelet/, "Depends:\n cri-tools (<< 1.37.0),\n kubelet"); print }'
	g3a
	check "R9 cri-tools constraint on a continuation line is applied: << 1.37.0 leaves no 1.37 version, refused" "$(fails_g3a R9 "cri-tools: 0 arm64 versions in the Kubernetes minor series 1.37 satisfy" && echo yes)"
}
c_predepends() {
	packages_edit '{ if ($0 ~ /^Package: kubeadm\nVersion: 1.37.2-1.1\nArchitecture: arm64/) sub(/Size: 100\n/, "Size: 100\nPre-Depends: kubeadm-extra\n"); print }
		END { printf "Package: kubeadm-extra\nVersion: 1.0\nArchitecture: arm64\nFilename: arm64/x.deb\nSHA256: %s\nSize: 1\n\n", "'"$ZERO64"'" }'
	g3a
	check "R9 Pre-Depends read with Depends: unexpected same-repo dependency refused" "$(fails_g3a R9 "unexpected same-repo dependency: kubeadm-extra" && echo yes)"
}
c_pin_kubelet_dep() {
	packages_edit '{ if ($0 ~ /^Package: kubeadm\nVersion: 1.37.2-1.1\nArchitecture: arm64/) sub(/kubelet \(>= 1.30.0\)/, "kubelet (>= 1.37.3)"); print }'
	g3a
	check "R9 kubeadm requires kubelet >= 1.37.3, pinned 1.37.2-1.1: refused before the .deb request" "$(fails_g3a R9 "pinned kubelet 1.37.2-1.1 breaks the dependency kubelet (>= 1.37.3)" && ! grep -q 'kubernetes-cni_1.7.1-1.1_arm64.deb' "$FAKE_LOG" && echo yes)"
}
c_pin_cni_stanza_dep() {
	packages_edit '{ if ($0 ~ /^Package: kubernetes-cni\nVersion: 1.7.1-1.1/) sub(/\nSize: [0-9]+/, "&\nDepends: kubelet (<< 1.37.0)"); print }'
	g3a
	check "R9 selected kubernetes-cni requires kubelet << 1.37.0: refused before the .deb request" "$(fails_g3a R9 "pinned kubelet 1.37.2-1.1 breaks the dependency kubelet (<< 1.37.0)" && ! grep -q 'kubernetes-cni_1.7.1-1.1_arm64.deb' "$FAKE_LOG" && echo yes)"
}
c_dep_operator() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/kubernetes-cni \(>= 1.2.0\)/, "kubernetes-cni (~= 1.2.0)"); print }'
	g3a
	check "R9 unrecognized relation operator: refused, not skipped" "$(fails_g3a R9 "unsupported dependency syntax: kubernetes-cni (~= 1.2.0)" && echo yes)"
}
c_dep_obsolete_gt() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/kubernetes-cni \(>= 1.2.0\)/, "kubernetes-cni (> 1.2.0)"); print }'
	g3a
	check "R9 obsolete > operator: refused" "$(fails_g3a R9 "unsupported dependency syntax: kubernetes-cni (> 1.2.0)" && echo yes)"
}
c_dep_archq() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/iptables \(>= 1.4.21\)/, "iptables:any (>= 1.4.21)"); print }'
	g3a
	check "R9 architecture qualifier: refused" "$(fails_g3a R9 "unsupported dependency syntax: iptables:any" && echo yes)"
}
c_dep_alternative() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/conntrack/, "conntrack | conntrack-tools"); print }'
	g3a
	check "R9 alternative dependency: refused" "$(fails_g3a R9 "unsupported dependency syntax: conntrack | conntrack-tools" && echo yes)"
}
c_dep_tilde() {
	packages_edit '{ if ($0 ~ /^Package: kubeadm\nVersion: 1.37.2-1.1\nArchitecture: arm64/) sub(/Depends: /, "Depends: cri-tools (>= 1.37.0), "); print }
		END { printf "Package: cri-tools\nVersion: 1.37.0~rc1-1.1\nArchitecture: arm64\nFilename: arm64/x.deb\nSHA256: %s\nSize: 1\n\n", "'"$ZERO64"'" }'
	g3a
	check "R9 1.37.0~rc1 sorts before 1.37.0 (Debian order): does not satisfy >= 1.37.0, 1.37.0-1.1 selected" "$(succeeded && grep -q '^OBS_PKG_CRI_TOOLS=1.37.0-1.1$' "$RD/metadata.env" && echo yes)"
}
c_dep_tilde_upper() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/kubernetes-cni \(>= 1.2.0\)/, "kubernetes-cni (<< 1.7.1)"); print }
		END { printf "Package: kubernetes-cni\nVersion: 1.7.1~rc1-1.1\nArchitecture: arm64\nFilename: arm64/x.deb\nSHA256: %s\nSize: 1\n\n", "'"$ZERO64"'" }'
	g3a
	check "R9 with >= 1.2.0 and << 1.7.1 only 1.7.1~rc1 satisfies (Debian order): selected" "$(fails_g3a R10 "request to pkgs.k8s.io failed" && grep -q 'kubernetes-cni 1.7.1~rc1-1.1; same-repo' "$EV" && echo yes)"
}
c_dep_numeric() {
	packages_edit '{ if ($0 ~ /^Package: kubeadm\nVersion: 1.37.2-1.1\nArchitecture: arm64/) sub(/Depends: /, "Depends: cri-tools (>= 1.37.9), "); print }
		END { printf "Package: cri-tools\nVersion: 1.37.10-1.1\nArchitecture: arm64\nFilename: arm64/x.deb\nSHA256: %s\nSize: 1\n\n", "'"$ZERO64"'" }'
	g3a
	check "R9 digit runs compare as numbers: 1.37.10 satisfies >= 1.37.9 (1.37.0 does not), selected" "$(succeeded && grep -q '^OBS_PKG_CRI_TOOLS=1.37.10-1.1$' "$RD/metadata.env" && echo yes)"
}
c_dep_revision() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/kubernetes-cni \(>= 1.2.0\)/, "kubernetes-cni (>> 1.7.1-1.0)"); print }'
	g3a
	check "R9 Debian revision compared: 1.7.1-1.1 satisfies >> 1.7.1-1.0" "$(succeeded && grep -q '^OBS_PKG_KUBERNETES_CNI=1.7.1-1.1$' "$RD/metadata.env" && echo yes)"
}
c_dep_epoch_want() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/kubernetes-cni \(>= 1.2.0\)/, "kubernetes-cni (>= 1:1.2.0)"); print }'
	g3a
	check "R9 epoch in a dependency version: refused" "$(fails_g3a R9 "unsupported version in dependency: kubernetes-cni (>= 1:1.2.0)" && echo yes)"
}
c_dep_bad_version() {
	t10b_packages "$(printf 'Package: cri-tools\nVersion: 1.38_beta\nArchitecture: arm64\nFilename: arm64/x.deb\nSHA256: %s\nSize: 1\n' "$ZERO64")"
	g3a
	check "R9 a version outside the comparable syntax: refused" "$(fails_g3a R9 "cannot be compared by this resolver" && echo yes)"
}
c_cri_two_in_series() {
	t10b_packages "$(printf 'Package: cri-tools\nVersion: 1.37.1-1.1\nArchitecture: arm64\nFilename: arm64/x.deb\nSHA256: %s\nSize: 1\n' "$ZERO64")"
	g3a
	check "R9 two cri-tools versions in the 1.37 series: refused" "$(fails_g3a R9 "cri-tools: 2 arm64 versions in the Kubernetes minor series 1.37 satisfy" && echo yes)"
}
c_cri_none_in_series() {
	packages_edit '{ if ($0 !~ /^Package: cri-tools\nVersion: 1.37.0-1.1/) print }'
	g3a
	check "R9 only cri-tools 1.36.0-1.1 in the index: no 1.37 version, refused (no fallback to another series)" "$(fails_g3a R9 "cri-tools: 0 arm64 versions in the Kubernetes minor series 1.37 satisfy" && echo yes)"
}
c_cri_constraint_excludes() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/Depends: /, "Depends: cri-tools (>= 1.38.0), "); print }'
	g3a
	check "R9 a declared cri-tools constraint that the 1.37 series cannot meet: refused" "$(fails_g3a R9 "cri-tools: 0 arm64 versions in the Kubernetes minor series 1.37 satisfy" && echo yes)"
}
c_cri_constraint_selects_old() {
	packages_edit '{ if ($0 ~ /^Package: kubelet\nVersion: 1.37.2/) sub(/Depends: /, "Depends: cri-tools (<< 1.37.0), "); print }'
	g3a
	check "R9 constraint allowing only 1.36.0-1.1: the lab rule does not fall back to it, refused" "$(fails_g3a R9 "cri-tools: 0 arm64 versions in the Kubernetes minor series 1.37 satisfy" && echo yes)"
}
c_cni_two() {
	t10b_packages "$(printf 'Package: kubernetes-cni\nVersion: 1.6.0-1.1\nArchitecture: arm64\nFilename: arm64/kubernetes-cni_1.6.0-1.1_arm64.deb\nSHA256: %s\nSize: 1\n' "$ZERO64")"
	g3a
	check "R9 two kubernetes-cni versions satisfy the dependencies: refused" "$(fails_g3a R9 "kubernetes-cni: 2 arm64 versions satisfy" && echo yes)"
}
c_cni_big() {
	packages_edit '{ if ($0 ~ /^Package: kubernetes-cni\nVersion: 1.7.1/) sub(/Size: [0-9]+/, "Size: 104857601"); print }'
	g3a
	check "R9 kubernetes-cni above 100 MB: refused before the download" "$(fails_g3a R9 "above 100 MB" && echo yes)"
}
c_deb_hash() {
	t10b_set_body "$T10B_APT/arm64/kubernetes-cni_1.7.1-1.1_arm64.deb" "$(printf 'FAKEDEB data.tar.xz\nFAKETAR\n' | put d)"
	g3a
	check "R10 .deb differs from Packages: refused" "$(fails_g3a R10 "differs from Packages" && echo yes)"
}
c_deb_zst() {
	cni_pkg "bridge host-local loopback portmap" zst
	g3a
	check "R10 data.tar.zst listed through zstd: accepted" "$(succeeded && grep -q 'data.tar.zst lists 4 files' "$EV" && echo yes)"
}
c_deb_zst_missing() {
	cni_pkg "bridge host-local loopback portmap" zst
	mkdir -p "$C/bin"
	for f in "$BASE"/bin/*; do [[ "$(basename "$f")" == zstd ]] || ln -s "$f" "$C/bin/"; done
	SAFE_PATH="$C/bin:/usr/bin:/bin" g3a
	check "R10 data.tar.zst without zstd: refused, cache unchanged" "$(fails_g3a R10 "needs zstd" && echo yes)"
}
c_deb_two_members() {
	t10b_cni_deb xz "bridge host-local loopback portmap"
	sed -i '' '1s/.*/FAKEDEB data.tar.xz data.tar.gz/' "$T10B_DEB"
	t10b_packages ""
	t10b_set_body "$T10B_APT/arm64/kubernetes-cni_1.7.1-1.1_arm64.deb" "$T10B_DEB"
	g3a
	check "R10 two data members: refused" "$(fails_g3a R10 "2 data members" && echo yes)"
}

# ---- containerd and runc

REL_CD="https://api.github.com/repos/containerd/containerd/releases/tags/v2.2.1"
REL_RUNC="https://api.github.com/repos/opencontainers/runc/releases/tags/v1.3.4"
c_cd_draft() {
	json_edit "$REL_CD" '.draft = true'
	g3a
	check "R11 containerd release is a draft: refused" "$(fails_g3a R11 "is a draft" && echo yes)"
}
c_cd_prerelease() {
	json_edit "$REL_CD" '.prerelease = true'
	g3a
	check "R11 containerd release is a prerelease: refused" "$(fails_g3a R11 "is a prerelease" && echo yes)"
}
c_cd_no_digest() {
	json_edit "$REL_CD" '.assets[0].digest = null'
	g3a
	check "R11 API digest missing for the tarball: refused" "$(fails_g3a R11 "API digest missing" && echo yes)"
}
c_cd_no_asset() {
	json_edit "$REL_CD" '.assets |= map(select(.name | endswith(".sha256sum") | not))'
	g3a
	check "R11 .sha256sum asset missing: refused" "$(fails_g3a R11 "release asset containerd-2.2.1-linux-arm64.tar.gz.sha256sum missing" && echo yes)"
}
c_tag_annotated() {
	local t=7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a7a
	t10b_set_body "https://api.github.com/repos/containerd/containerd/git/ref/tags/v2.2.1" "$(printf '{"ref":"refs/tags/v2.2.1","object":{"type":"tag","sha":"%s"}}' "$t" | put ref)"
	t10b_set_body "https://api.github.com/repos/containerd/containerd/git/tags/$t" "$(printf '{"object":{"type":"commit","sha":"%s"}}' "$T10B_CC" | put tag)"
	g3a
	check "R12 annotated tag dereferenced to its commit (R12b): accepted" "$(succeeded && grep -q '^R12b GET' "$EV" && echo yes)"
}
c_tag_tree() {
	t10b_set_body "https://api.github.com/repos/containerd/containerd/git/ref/tags/v2.2.1" "$(printf '{"ref":"refs/tags/v2.2.1","object":{"type":"tree","sha":"%s"}}' "$T10B_CC" | put ref)"
	g3a
	check "R12 tag resolving to a tree: refused" "$(fails_g3a R12 "not a commit" && echo yes)"
}
c_sum_vs_api() {
	t10b_set_body "https://release-assets.githubusercontent.com/c/sum" "$(printf '%s  other\n' "$ZERO64" | put s)"
	g3a
	check "R13 .sha256sum differs from its API digest: refused" "$(fails_g3a R13 "differs from its API digest" && echo yes)"
}
c_sum_line() {
	local s
	s="$(printf '%s  containerd-2.2.1-linux-arm64.tar.gz\n' "$ZERO64" | put s)"
	t10b_set_body "https://release-assets.githubusercontent.com/c/sum" "$s"
	json_edit "$REL_CD" "(.assets[] | select(.name | endswith(\".sha256sum\")) | .digest) = \"sha256:$(t10b_sha "$s")\""
	g3a
	check "R13 tarball line differs from the tarball API digest: refused" "$(fails_g3a R13 "checksum line differs" && echo yes)"
}
c_runc_version() {
	t10b_raw containerd/containerd "$T10B_CC" script/setup/runc-version "$(printf 'v1.3.4\nv1.3.5\n' | put rv)"
	g3a
	check "R15 runc-version is not one line: refused" "$(fails_g3a R15 "not one line" && echo yes)"
}
c_runc_keyring() {
	t10b_raw opencontainers/runc "$T10B_CR" runc.keyring "$(printf 'not a key\n' | put kr)"
	g3a
	check "R18 runc keyring unreadable: refused" "$(fails_g3a R18 "cannot be imported" && echo yes)"
}
c_runc_asc() {
	t10b_set_body "https://github.com/opencontainers/runc/releases/download/v1.3.4/runc.arm64.asc" "$(printf 'other\n' | put a)"
	g3a
	check "R20 runc.arm64.asc differs from its API digest: refused" "$(fails_g3a R20 "differs from its API digest" && echo yes)"
}

# ---- Kubernetes source and agnhost

KSRC="https://raw.githubusercontent.com/kubernetes/kubernetes/$T10B_CK"
c_etcd_zero() {
	text_edit "$KSRC/cmd/kubeadm/app/constants/constants.go" '/DefaultEtcdVersion/d'
	g3a
	check "R22 etcd version not found: refused" "$(fails_g3a R22 "etcd version: pattern matched 0 times" && echo yes)"
}
c_etcd_two() {
	text_edit "$KSRC/cmd/kubeadm/app/constants/constants.go" 's/^(.*DefaultEtcdVersion.*)$/\1\n\1/'
	g3a
	check "R22 etcd version matched twice: refused" "$(fails_g3a R22 "etcd version: pattern matched 2 times" && echo yes)"
}
c_agnhost_entry() {
	text_edit "$KSRC/test/utils/image/manifest.go" '/configs\[Agnhost\]/d'
	g3a
	check "R23 agnhost entry missing: refused" "$(fails_g3a R23 "agnhost entry" && echo yes)"
}
c_agnhost_two_part() {
	text_edit "$KSRC/test/utils/image/manifest.go" 's/"agnhost", "2\.66\.1"/"agnhost", "2.59"/'
	t10b_raw kubernetes/kubernetes "$T10B_CK" test/images/agnhost/VERSION "$(printf '2.59\n' | put v)"
	g3a
	check "R23 a two-part agnhost version (2.59) is still accepted; R24 and R25 checks pass for it" \
		"$(grep -q '^  ok: agnhost 2.59 at ' "$EV" && ! grep -qE '^RESULT: FAIL at R2[345]' "$EV" && echo yes)"
}
c_agnhost_four_part() {
	text_edit "$KSRC/test/utils/image/manifest.go" 's/"agnhost", "2\.66\.1"/"agnhost", "2.66.1.1"/'
	g3a
	check "R23 agnhost 2.66.1.1 (four parts): refused, VERSION not requested" "$(fails_g3a R23 "agnhost entry: pattern matched 0 times" && ! grep -q 'agnhost/VERSION' "$FAKE_LOG" && echo yes)"
}
c_agnhost_suffix() {
	text_edit "$KSRC/test/utils/image/manifest.go" 's/"agnhost", "2\.66\.1"/"agnhost", "2.66.1-rc1"/'
	g3a
	check "R23 agnhost 2.66.1-rc1 (suffix): refused, VERSION not requested" "$(fails_g3a R23 "agnhost entry: pattern matched 0 times" && ! grep -q 'agnhost/VERSION' "$FAKE_LOG" && echo yes)"
}
c_agnhost_version() {
	t10b_raw kubernetes/kubernetes "$T10B_CK" test/images/agnhost/VERSION "$(printf '2.60\n' | put v)"
	g3a
	check "R24a VERSION differs from the e2e manifest: refused" "$(fails_g3a R24a "VERSION is 2.60" && echo yes)"
}
c_agnhost_subcmd() {
	text_edit "$KSRC/test/images/agnhost/agnhost.go" '/CmdNetexec/d'
	g3a
	check "R24b netexec subcommand missing: refused" "$(fails_g3a R24b "netexec.CmdNetexec not registered" && echo yes)"
}
c_agnhost_entrypoint() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's/ENTRYPOINT.*/ENTRYPOINT ["\/bin\/sh"]/'
	g3a
	check "R24c ENTRYPOINT is not /agnhost: refused" "$(fails_g3a R24c "ENTRYPOINT" && echo yes)"
}
c_agnhost_copy() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" '/^ADD agnhost/d'
	g3a
	check "R24c final stage never adds the binary: refused" "$(fails_g3a R24c "does not add the binary exactly once" && echo yes)"
}
c_agnhost_copy_abs() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^ADD agnhost agnhost$|COPY agnhost /agnhost|'
	g3a
	check "R24c COPY agnhost /agnhost in the final stage: accepted, no source-only note" \
		"$(grep -q '^  ok: agnhost 2.66.1 at ' "$EV" && ! grep -q 'source check only (R24c)' "$EV" && ! grep -q '^RESULT: FAIL at R24c' "$EV" && echo yes)"
}
c_agnhost_workdir() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^(FROM \$BASEIMAGE AS main)$|\1\nWORKDIR /app|'
	g3a
	check "R24c relative destination with WORKDIR /app in the final stage: refused" "$(fails_g3a R24c "sets WORKDIR and adds agnhost to a relative path" && echo yes)"
}
c_agnhost_other_dest() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^ADD agnhost agnhost$|ADD agnhost /usr/bin/agnhost|'
	g3a
	check "R24c ADD agnhost /usr/bin/agnhost: refused" "$(fails_g3a R24c "does not add the binary exactly once" && echo yes)"
}
c_agnhost_two_adds() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^(ADD agnhost agnhost)$|\1\nCOPY agnhost /agnhost|'
	g3a
	check "R24c binary added twice in the final stage: refused" "$(fails_g3a R24c "does not add the binary exactly once" && echo yes)"
}
c_agnhost_earlier_stage() {
	t10b_raw kubernetes/kubernetes "$T10B_CK" test/images/agnhost/Dockerfile \
		"$(printf 'FROM golang AS preparer\nADD agnhost agnhost\nENTRYPOINT ["/agnhost"]\nFROM $BASEIMAGE AS main\nCMD ["pause"]\n' | put df)"
	g3a
	check "R24c ADD and ENTRYPOINT only in an earlier stage: refused" "$(fails_g3a R24c "does not add the binary exactly once" && echo yes)"
}
c_agnhost_add_earlier() {
	t10b_raw kubernetes/kubernetes "$T10B_CK" test/images/agnhost/Dockerfile \
		"$(printf 'FROM golang AS preparer\nADD agnhost agnhost\nFROM $BASEIMAGE AS main\nENTRYPOINT ["/agnhost"]\n' | put df)"
	g3a
	check "R24c ADD only in an earlier stage, ENTRYPOINT in the final stage: refused" "$(fails_g3a R24c "does not add the binary exactly once" && echo yes)"
}
c_agnhost_entry_earlier() {
	t10b_raw kubernetes/kubernetes "$T10B_CK" test/images/agnhost/Dockerfile \
		"$(printf 'FROM golang AS preparer\nENTRYPOINT ["/agnhost"]\nFROM $BASEIMAGE AS main\nADD agnhost agnhost\n' | put df)"
	g3a
	check "R24c ENTRYPOINT only in an earlier stage: refused" "$(fails_g3a R24c "ENTRYPOINT of the final stage" && echo yes)"
}
c_agnhost_second_entrypoint() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^(ENTRYPOINT \["/agnhost"\])$|\1\nENTRYPOINT ["/other"]|'
	g3a
	check "R24c a second ENTRYPOINT [\"/other\"] after [\"/agnhost\"] in the final stage: refused" "$(fails_g3a R24c "ENTRYPOINT of the final stage is not exactly one" && grep -q '(2 ENTRYPOINT instructions)' "$EV" && echo yes)"
}
c_agnhost_lower_override() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^(CMD .*)$|\1\n  entrypoint ["/bin/sh"]|'
	g3a
	check "R24c an indented lower-case entrypoint overriding /agnhost: refused" "$(fails_g3a R24c "ENTRYPOINT of the final stage is not exactly one" && echo yes)"
}
c_agnhost_lower_from() {
	t10b_raw kubernetes/kubernetes "$T10B_CK" test/images/agnhost/Dockerfile \
		"$(printf 'FROM golang AS preparer\nADD agnhost agnhost\nENTRYPOINT ["/agnhost"]\nfrom $BASEIMAGE AS main\nCMD ["pause"]\n' | put df)"
	g3a
	check "R24c final stage started by a lower-case from, ADD and ENTRYPOINT only before it: refused" "$(fails_g3a R24c "does not add the binary exactly once" && echo yes)"
}
c_agnhost_lower_indented() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^FROM (\$BASEIMAGE AS main)$|  from \1|; s|^ADD agnhost agnhost$|\tadd   agnhost agnhost|; s|^ENTRYPOINT \["/agnhost"\]$|  entrypoint [ "/agnhost" ]|'
	g3a
	check "R24c lower-case, indented from, add and entrypoint in the final stage: accepted as the same contract" \
		"$(grep -q '^  ok: agnhost 2.66.1 at ' "$EV" && grep -q 'source check only (R24c)' "$EV" && ! grep -q '^RESULT: FAIL at R24c' "$EV" && echo yes)"
}
c_agnhost_lower_workdir() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^(ADD agnhost agnhost)$|\tworkdir /app\n\1|'
	g3a
	check "R24c an indented lower-case workdir with a relative destination: refused" "$(fails_g3a R24c "sets WORKDIR and adds agnhost to a relative path" && echo yes)"
}
c_agnhost_extra_copy() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^(ADD agnhost agnhost)$|\1\nCOPY agnhost /usr/bin/agnhost|'
	g3a
	check "R24c a second ADD or COPY of agnhost to another path in the final stage: refused" "$(fails_g3a R24c "(2 ADD or COPY of agnhost)" && echo yes)"
}
c_agnhost_comment() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^(CMD .*)$|\1\n  # ENTRYPOINT ["/other"]\n# FROM other|'
	g3a
	check "R24c comment lines (# ENTRYPOINT, # FROM) in the final stage: ignored, accepted" \
		"$(grep -q '^  ok: agnhost 2.66.1 at ' "$EV" && ! grep -q '^RESULT: FAIL at R24c' "$EV" && echo yes)"
}
c_agnhost_only_lower_from() {
	t10b_raw kubernetes/kubernetes "$T10B_CK" test/images/agnhost/Dockerfile \
		"$(printf 'from base\nCOPY agnhost /agnhost\nENTRYPOINT ["/agnhost"]\n' | put df)"
	g3a
	check "R24c a single stage started by a lower-case from: accepted" \
		"$(grep -q '^  ok: agnhost 2.66.1 at ' "$EV" && ! grep -q '^RESULT: FAIL at R24c' "$EV" && echo yes)"
}
c_agnhost_entry_inner_space() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^ENTRYPOINT \["/agnhost"\]$|ENTRYPOINT ["/agn host"]|'
	g3a
	check "R24c ENTRYPOINT [\"/agn host\"] (space inside the JSON string): refused" "$(fails_g3a R24c "ENTRYPOINT of the final stage is not exactly one" && echo yes)"
}
c_agnhost_entry_json_spaces() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^ENTRYPOINT \["/agnhost"\]$|ENTRYPOINT   [ "/agnhost" ]  |'
	g3a
	check "R24c ENTRYPOINT with spaces around the JSON delimiters ([ \"/agnhost\" ]): accepted" \
		"$(grep -q '^  ok: agnhost 2.66.1 at ' "$EV" && ! grep -q '^RESULT: FAIL at R24c' "$EV" && echo yes)"
}
c_agnhost_entry_trailing() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^ENTRYPOINT \["/agnhost"\]$|ENTRYPOINT ["/other"] ["/agnhost"]|'
	g3a
	check "R24c ENTRYPOINT with a second JSON value after the first: refused" "$(fails_g3a R24c "ENTRYPOINT of the final stage is not exactly one" && echo yes)"
}
c_agnhost_entry_shell_form() {
	text_edit "$KSRC/test/images/agnhost/Dockerfile" 's|^ENTRYPOINT \["/agnhost"\]$|ENTRYPOINT /agnhost|'
	g3a
	check "R24c ENTRYPOINT in shell form (/agnhost, not JSON): refused" "$(fails_g3a R24c "ENTRYPOINT of the final stage is not exactly one" && echo yes)"
}
c_agnhost_no_from() {
	t10b_raw kubernetes/kubernetes "$T10B_CK" test/images/agnhost/Dockerfile \
		"$(printf 'ADD agnhost agnhost\nENTRYPOINT ["/agnhost"]\n' | put df)"
	g3a
	check "R24c Dockerfile without FROM: refused" "$(fails_g3a R24c "has no FROM" && echo yes)"
}
c_agnhost_timeout() {
	text_edit "$KSRC/test/images/agnhost/connect/connect.go" 's/"timeout"/"deadline"/'
	g3a
	check "R25a connect without a timeout duration flag: refused" "$(fails_g3a R25a "duration flag timeout" && echo yes)"
}
c_agnhost_dns() {
	text_edit "$KSRC/test/images/agnhost/connect/connect.go" 's/"DNS"/"NAME"/'
	g3a
	check "R25a connect without the DNS error class: refused" "$(fails_g3a R25a "DNS error class" && echo yes)"
}
c_agnhost_exit() {
	text_edit "$KSRC/test/images/agnhost/connect/connect.go" '/os\.Exit/d'
	g3a
	check "R25a connect never exits 1: refused" "$(fails_g3a R25a "never exits 1" && echo yes)"
}
c_agnhost_port() {
	text_edit "$KSRC/test/images/agnhost/netexec/netexec.go" 's/IntVar/StringVar/'
	g3a
	check "R25b netexec without an int http-port flag: refused" "$(fails_g3a R25b "http-port" && echo yes)"
}

# ---- flannel and Q1

FL_LATEST="https://api.github.com/repos/flannel-io/flannel/releases/latest"
c_fl_prerelease() {
	json_edit "$FL_LATEST" '.prerelease = true'
	g3a
	check "R26 latest flannel release is a prerelease: refused" "$(fails_g3a R26 "is a prerelease" && echo yes)"
}
c_fl_digest() {
	t10b_set_body "https://github.com/flannel-io/flannel/releases/download/$T10B_F/kube-flannel.yml" "$(printf 'other\n' | put y)"
	g3a
	check "R26b manifest differs from its API digest: refused" "$(fails_g3a R26b "differs from its API digest" && echo yes)"
}
c_fl_network() {
	flannel_edit 's#"Network": "10.244.0.0/16"#"Network": "10.200.0.0/16"#'
	g3a
	check "R26b Network differs from OBS_POD_CIDR: refused" "$(fails_g3a R26b "Network 10.200.0.0/16 differs" && echo yes)"
}
c_fl_three_images() {
	flannel_edit 's#^(        image: ghcr.io/flannel-io/flannel:v0.27.4)$#\1\n      - name: x\n        image: ghcr.io/flannel-io/other:v1#'
	g3a
	check "R26b three image references: refused" "$(fails_g3a R26b "3 image references" && echo yes)"
}
c_fl_dreg() {
	flannel_edit 's#ghcr.io/flannel-io/flannel:#docker.io/flannel/flannel:#'
	g3a
	check "R26b flannel image outside ghcr.io (D-REG): refused" "$(fails_g3a R26b "D-REG" && echo yes)"
}
c_fl_no_chain() {
	flannel_edit 's#"plugins": \[#"plugin_list": [#'
	g3a
	check "R26b cni-conf.json without a plugin chain: refused" "$(fails_g3a R26b "without a plugin chain" && echo yes)"
}
c_explicit_missing() {
	t10b_flannel_manifest '"type": "ipvlan", '
	g3a
	check "explicit delegate.type ipvlan not in the package: refused at R30" "$(fails_g3a R30 "required CNI plugin ipvlan" && grep -q 'delegate.type ipvlan (explicit)' "$EV" && echo yes)"
}
c_explicit_present() {
	t10b_flannel_manifest '"type": "ptp", '
	g3a
	check "explicit delegate.type ptp overrides the source default: accepted" "$(succeeded && grep -q 'flannel delegate ptp (explicit)' "$EV" && echo yes)"
}
c_explicit_ipam() {
	t10b_flannel_manifest '"ipam": {"type": "dhcp"}, '
	g3a
	check "explicit delegate.ipam.type dhcp not in the package: refused at R30" "$(fails_g3a R30 "required CNI plugin dhcp" && echo yes)"
}
FLSRC="https://raw.githubusercontent.com/flannel-io/cni-plugin/$T10B_CP/flannel_linux.go"
c_delegate_zero() {
	text_edit "$FLSRC" '/Delegate\["type"\] =/d'
	g3a
	check "R28 default delegate type not found: refused" "$(fails_g3a R28 "default delegate type: pattern matched 0 times" && echo yes)"
}
c_delegate_two() {
	text_edit "$FLSRC" 's/^(.*Delegate\["type"\] =.*)$/\1\n\1/'
	g3a
	check "R28 default delegate type matched twice: refused" "$(fails_g3a R28 "matched 2 times" && echo yes)"
}
c_ipam_zero() {
	text_edit "$FLSRC" '/"type": +"host-local"/d'
	g3a
	check "R28 IPAM type not found: refused" "$(fails_g3a R28 "IPAM type: pattern matched 0 times" && echo yes)"
}
CDSRC="https://raw.githubusercontent.com/containerd/containerd/$T10B_CC/internal/cri/config"
c_loop_field() {
	text_edit "$CDSRC/config.go" '/UseInternalLoopback/d'
	g3a
	check "R29a UseInternalLoopback field not found: refused" "$(fails_g3a R29a "UseInternalLoopback field" && echo yes)"
}
c_loop_internal() {
	text_edit "$CDSRC/config_unix.go" 's#(NetworkPluginConfDir.*)#\1\n\t\t\tUseInternalLoopback: true,#'
	cni_pkg "bridge host-local portmap"
	g3a
	check "internal loopback on by default: loopback binary not required" "$(succeeded && grep -q 'required \[bridge flannel host-local portmap\]' "$EV" && echo yes)"
}
c_bindir() {
	text_edit "$CDSRC/config_unix.go" 's#"/opt/cni/bin"#"/usr/lib/cni"#'
	g3a
	check "containerd CNI directory differs from the package directory: refused at R30" "$(fails_g3a R30 "differs from the package directory" && echo yes)"
}
c_bindir_zero() {
	text_edit "$CDSRC/config_unix.go" '/NetworkPluginBinDirs/d'
	g3a
	check "R29b containerd CNI directory not found: refused" "$(fails_g3a R29b "CNI binary directory: pattern matched 0 times" && echo yes)"
}
c_q1_bridge() {
	cni_pkg "host-local loopback portmap"
	g3a
	check "Q1: bridge missing from kubernetes-cni: refused at R30" "$(fails_g3a R30 "required CNI plugin bridge is not in kubernetes-cni" && echo yes)"
}
c_q1_portmap() {
	cni_pkg "bridge host-local loopback"
	g3a
	check "Q1: portmap (chain plugin) missing: refused at R30" "$(fails_g3a R30 "required CNI plugin portmap" && echo yes)"
}
c_q1_loopback() {
	cni_pkg "bridge host-local portmap"
	g3a
	check "Q1: loopback missing while containerd needs the binary: refused at R30" "$(fails_g3a R30 "required CNI plugin loopback" && echo yes)"
}
c_q1_flannel() {
	cni_pkg "bridge flannel host-local loopback portmap"
	g3a
	check "Q1: kubernetes-cni ships flannel: refused at R30" "$(fails_g3a R30 "ships flannel" && echo yes)"
}
c_init_path() {
	flannel_edit 's#^        - /opt/cni/bin/flannel$#        - /opt/cni/bin/bridge#'
	g3a
	check "init container writes another path in /opt/cni/bin: refused" "$(fails_g3a R26b "is not exactly 'cp -f /flannel /opt/cni/bin/flannel'" && echo yes)"
}
c_init_source() {
	flannel_edit 's#^        - /flannel$#        - /bin/flannel#'
	g3a
	check "init container copies from another source path: refused" "$(fails_g3a R26b "is not exactly 'cp -f /flannel /opt/cni/bin/flannel'" && echo yes)"
}
c_init_extra_arg() {
	flannel_edit 's#^(        - /opt/cni/bin/flannel)$#\1\n        - /opt/cni/bin/extra-dir#'
	g3a
	check "init container with an extra argument: refused" "$(fails_g3a R26b "is not exactly 'cp -f /flannel /opt/cni/bin/flannel'" && echo yes)"
}
c_init_no_force() {
	flannel_edit '/^        - -f$/{x;s/^/x/;/^x$/{x;d;};x;}'
	g3a
	check "init container without -f: refused" "$(fails_g3a R26b "is not exactly 'cp -f /flannel /opt/cni/bin/flannel'" && echo yes)"
}
c_other_writer() {
	flannel_edit 's#^(        - /etc/cni/net.d/10-flannel.conflist)$#\1\n        - /opt/cni/bin/extra#'
	g3a
	check "another container writes into /opt/cni/bin: refused" "$(fails_g3a R26b "another container writes into /opt/cni/bin" && echo yes)"
}

# ---- registries

REG="https://registry.k8s.io/v2/kube-apiserver/manifests"
idx_body() { route_file "$REG/v1.37.2"; }
c_reg_direct() {
	t10b_set_body "$REG/v1.37.2" "$BASE/r/man-kube-apiserver.json" "$BASE/r/hdr-man-kube-apiserver"
	g3a
	check "R31 tag names a direct manifest (D-SINGLE): refused" "$(fails_g3a R31 "D-SINGLE" && echo yes)"
}
c_reg_header() {
	t10b_set_body "$REG/v1.37.2" "$(idx_body)" "$(printf 'Content-Type: application/vnd.oci.image.index.v1+json\nDocker-Content-Digest: sha256:%s\n' "$ZERO64" | put h)"
	g3a
	check "R31 Docker-Content-Digest differs from the body: refused" "$(fails_g3a R31 "Docker-Content-Digest differs" && echo yes)"
}
c_reg_no_header_digest() {
	t10b_set_body "$REG/v1.37.2" "$(idx_body)" "$(printf 'Content-Type: application/vnd.oci.image.index.v1+json\n' | put h)"
	g3a
	check "R31 no Docker-Content-Digest: digest from the exact body, accepted" "$(succeeded && echo yes)"
}
c_reg_two_arm64() {
	local f
	f="$(jq -c '.manifests += [.manifests[0]]' "$(idx_body)" | put i)"
	t10b_set_body "$REG/v1.37.2" "$f" "$(printf 'Content-Type: application/vnd.oci.image.index.v1+json\n' | put h)"
	g3a
	check "R31 two linux/arm64 entries: refused" "$(fails_g3a R31 "2 linux/arm64 entries" && echo yes)"
}
c_reg_v7() {
	local f
	f="$(jq -c '.manifests[0].platform.variant = "v7"' "$(idx_body)" | put i)"
	t10b_set_body "$REG/v1.37.2" "$f" "$(printf 'Content-Type: application/vnd.oci.image.index.v1+json\n' | put h)"
	g3a
	check "R31 arm64 entry with variant v7 only: refused (0 entries)" "$(fails_g3a R31 "0 linux/arm64 entries" && echo yes)"
}
c_reg_mediatype() {
	local f
	f="$(jq -c '.mediaType = "application/vnd.docker.distribution.manifest.list.v2+json"' "$(idx_body)" | put i)"
	t10b_set_body "$REG/v1.37.2" "$f" "$(printf 'Content-Type: application/vnd.oci.image.index.v1+json\n' | put h)"
	g3a
	check "R31 body mediaType differs from Content-Type: refused" "$(fails_g3a R31 "differs from Content-Type" && echo yes)"
}
c_reg_ctype() {
	t10b_set_body "$REG/v1.37.2" "$(jq -c 'del(.mediaType)' "$(idx_body)" | put i)" "$(printf 'Content-Type: text/html\n' | put h)"
	g3a
	check "R31 unexpected Content-Type: refused" "$(fails_g3a R31 "unexpected Content-Type text/html" && echo yes)"
}
c_reg_arm64_hash() {
	local d
	d="$(jq -r '.manifests[0].digest' "$(idx_body)")"
	t10b_set_body "$REG/$d" "$(printf '{"schemaVersion":2}' | put m)" "$(printf 'Content-Type: application/vnd.oci.image.manifest.v1+json\n' | put h)"
	g3a
	check "R32 arm64 manifest differs from the index entry: refused" "$(fails_g3a R32 "arm64 manifest SHA-256 differs" && echo yes)"
}
c_reg_401() {
	t10b_route "$REG/v1.37.2 401 $(printf '{"errors":[]}' | put e)"
	g3a
	check "R31 registry.k8s.io 401: refused (no token flow)" "$(fails_g3a R31 "HTTP 401 from registry.k8s.io" && echo yes)"
}
AR=https://europe-west1-docker.pkg.dev/k8s-artifacts-prod/images/kube-apiserver/manifests/v1.37.2
c_o2_unapproved() {
	t10b_set_body "$AR" "$(idx_body)" "$BASE/r/hdr-idx-kube-apiserver"
	t10b_route "$REG/v1.37.2 307 $AR"
	g3a
	check "O2: redirect from registry.k8s.io not approved: host recorded, not followed, refused" \
		"$(fails_g3a R31 "unapproved redirect host europe-west1-docker.pkg.dev" && grep -q 'redirect host observed, not followed: europe-west1-docker.pkg.dev' "$EV" && ! grep -qF "$AR" "$FAKE_LOG" && echo yes)"
}
c_o2_approved() {
	t10b_set_body "$AR" "$(idx_body)" "$BASE/r/hdr-idx-kube-apiserver"
	t10b_route "$REG/v1.37.2 307 $AR"
	g3a --registry-redirect-host europe-west1-docker.pkg.dev
	check "O2: approved redirect host followed: accepted" "$(succeeded && grep -qF "$AR" "$FAKE_LOG" && echo yes)"
}

# ---- GHCR and the token

GH_IDX="https://ghcr.io/v2/flannel-io/flannel/manifests/$T10B_F"
GH_TOK="https://ghcr.io/token?scope=repository:flannel-io/flannel:pull&service=ghcr.io"
ghcr_raw() { # URL HEADER-LINE BODY-FILE
	t10b_route "$1 raw $({ printf 'HTTP/2 200\r\ncontent-type: application/vnd.oci.image.index.v1+json\r\n%s\r\n\r\n' "$2"; cat "$3"; } | put "raw-$RANDOM")"
}
c_ghcr_refl_hdr() {
	ghcr_raw "$GH_IDX" "x-echo: $T10B_TOKEN" "$BASE/r/idx-flannel.json"
	g3a
	check "R48 token reflected in a response header: refused, nothing written, no trace of the token" \
		"$(fails_g3a R48 "credential reflected by ghcr.io" && [[ ! -e $RD/R48-index.json ]] && no_canary && echo yes)"
}
c_ghcr_refl_body() {
	ghcr_raw "$GH_IDX" "x-ok: 1" "$(printf '{"echo":"%s"}' "$T10B_TOKEN" | put b)"
	g3a
	check "R48 token reflected in the body: refused, body never reaches staging" \
		"$(fails_g3a R48 "credential reflected by ghcr.io" && [[ ! -e $RD/R48-index.json ]] && no_canary && echo yes)"
}
c_ghcr_tok_refl() {
	t10b_route "$GH_TOK raw $({ printf 'HTTP/2 200\r\nx-echo: %s\r\ncontent-type: application/json\r\n\r\n{"token":"%s"}' "$T10B_TOKEN" "$T10B_TOKEN"; } | put t)"
	g3a
	check "R47 token response whose headers reflect the token: refused" "$(fails_g3a R47 "credential reflected by ghcr.io" && no_canary && echo yes)"
}
c_ghcr_tok_401() {
	t10b_route "$GH_TOK raw $({ printf 'HTTP/2 401\r\ncontent-type: application/json\r\n\r\n{"token":"%s"}' "$T10B_TOKEN"; } | put t)"
	g3a
	check "R47 token request answered 401 with a token-shaped body: refused, no manifest request" \
		"$(fails_g3a R47 "HTTP 401 from ghcr.io" && ! grep -qF "$GH_IDX" "$FAKE_LOG" && echo yes)"
}
c_ghcr_403() {
	t10b_route "$GH_IDX raw $({ printf 'HTTP/2 403\r\ncontent-type: application/vnd.oci.image.index.v1+json\r\n\r\n'; cat "$BASE/r/idx-flannel.json"; } | put t)"
	g3a
	check "R48 manifest answered 403 with a valid index body: refused, nothing written" \
		"$(fails_g3a R48 "HTTP 403 from ghcr.io" && [[ ! -e $RD/R48-index.json ]] && echo yes)"
}
c_ghcr_locked() {
	ghcr_raw "$GH_IDX" "x-echo: $T10B_TOKEN" "$BASE/r/idx-flannel.json"
	FAKE_LOCK_DIRS="$LAB_ROOT/bin/t10b/* $LAB_ROOT/bin/cache $TMPDIR $TMPDIR/*" g3a
	check "reflection with staging, cache and temp dirs non-writable for the GHCR phase: fails exactly as credential reflected" \
		"$(fails_g3a R48 "credential reflected by ghcr.io" && echo yes)"
}
c_ghcr_stage_locked() {
	FAKE_LOCK_DIRS="$LAB_ROOT/bin/t10b/*" g3a
	check "no reflection, staging non-writable: fails at the first publication to --out" \
		"$(fails_g3a R48 "cannot write the response body" && echo yes)"
}

# ---- G3b (artefacts), on a copy of a verified G3a run

b_success() {
	cp "$LAB_ROOT/cluster/obs-cluster.env" "$C/def.before"
	g3b
	local pins="$RD/proposed-pins.env"
	check "G3b: artefacts downloaded and published, run.ok published" "$(succeeded && echo yes)"
	check "  cache difference is exactly the five file inputs" \
		"$([[ $(listing "$LAB_ROOT/bin/cache" | wc -l | tr -d ' ') == 5 ]] && grep -q 'cache difference: added: \[.*Release.key.*containerd-2.2.1-linux-arm64.tar.gz.*containerd.service.*runc.arm64.*ubuntu-24.04-server-cloudimg-arm64.img\] changed: \[\] removed: \[\]' "$EV" && echo yes)"
	check "  proposed-pins.env passes the pins parser (43 keys)" \
		"$(env LAB_ROOT="$LAB_ROOT" bash -c 'source "$1/scripts/lib/cluster-def.sh"; lab_read_cluster_def "$2" pins' _ "$ROOT" "$pins" 2>/dev/null && [[ $(grep -c '^OBS_' "$pins") == 43 ]] && echo yes)"
	check "  flannel manifest rewritten with the two pinned digests; its hash is the pin" \
		"$(f="$RD/kube-flannel-$T10B_F.yml"; [[ -f $f ]] && grep -q "image: $(sed -n 's/^OBS_IMG_FLANNEL=//p' "$pins")\$" "$f" && grep -q "image: $(sed -n 's/^OBS_IMG_FLANNEL_CNI=//p' "$pins")\$" "$f" && grep -qx "OBS_FLANNEL_MANIFEST_SHA256=$(t10b_sha "$f")" "$pins" && echo yes)"
	check "  runc signature checked with the staged keyring; cluster/obs-cluster.env unchanged" \
		"$(grep -q 'runc.arm64 signed by' "$EV" && cmp -s "$C/def.before" "$LAB_ROOT/cluster/obs-cluster.env" && echo yes)"
	listing "$LAB_ROOT/bin/cache" >"$C/cache.mid"
	g3b
	check "  second G3b: every entry already present, cache unchanged, new evidence file" \
		"$(succeeded && [[ $(grep -c 'already present' "$EV") == 5 && "$(listing "$LAB_ROOT/bin/cache")" == "$(cat "$C/cache.mid")" && $EV == *-artifacts-2.txt ]] && echo yes)"
}
b_refused() { # NAME TEXT: G3b refused before any request
	check "$1" "$(fails R53b "$2" && cache_same && [[ ! -s $FAKE_LOG ]] && echo yes)"
}
b_no_runok() {
	mv "$G3A_DIR/run.ok" "$G3A_DIR/marker.pending"
	g3b
	b_refused "G3b on a run with only a stale marker.pending: refused before any request" "run.ok missing"
}
b_manifest_altered() {
	echo "x" >>"$G3A_DIR/R6-Release.key"
	echo "$ZERO64  R6-Release.key" >>"$G3A_DIR/stage-manifest.sha256"
	g3b
	b_refused "G3b with stage-manifest.sha256 altered: refused on the manifest hash, before hashing staged files" "stage-manifest.sha256 differs from run.ok"
}
b_staged_altered() {
	echo "x" >>"$G3A_DIR/R14-containerd.service"
	g3b
	b_refused "G3b with a staged file altered: refused before any request" "staged file R14-containerd.service differs"
}
b_unlisted_file() {
	echo "x" >"$G3A_DIR/extra.txt"
	g3b
	b_refused "G3b with a staged file not in the manifest: refused" "extra.txt is not in stage-manifest.sha256"
}
b_runok_symlink() {
	mv "$G3A_DIR/run.ok" "$C/run.ok"
	ln -s "$C/run.ok" "$G3A_DIR/run.ok"
	g3b
	b_refused "G3b with run.ok as a symlink: refused" "run.ok missing or not a regular file"
}
b_runok_other_m() {
	sed -i '' "s/^manifest-sha256: .*/manifest-sha256: $ZERO64/" "$G3A_DIR/run.ok"
	g3b
	b_refused "G3b with run.ok naming another manifest hash: refused" "stage-manifest.sha256 differs from run.ok"
}
b_evidence_tail() {
	echo "edited" >>"$LAB_ROOT/$(sed -n 's/^evidence: //p' "$G3A_DIR/run.ok")"
	g3b
	b_refused "G3b when the G3a evidence does not end with resolver-exit: 0: refused" "does not end with resolver-exit: 0"
}
b_key_mismatch() {
	K8S_KEY_SHA="$ZERO64" g3b
	b_refused "G3b with K8S_KEY_SHA256 different from the G3a record: refused" "differs from the G3a record"
}
b_image_hash() {
	t10b_set_body "$T10B_UB/release-$T10B_D/$T10B_IMG.img" "$(printf 'tampered image\n' | put img)"
	g3b
	check "R56 image hash differs: refused, nothing for the image in the cache, no .part left" \
		"$(fails R56 "does not match the pin" && [[ -z $(find "$LAB_ROOT/bin/cache" -name '*.img') ]] && echo yes)"
}
b_foreign_redirect() {
	t10b_route "https://github.com/containerd/containerd/releases/download/v2.2.1/containerd-2.2.1-linux-arm64.tar.gz 302 https://evil.example.com/t"
	g3b
	check "R54 redirect to a foreign host: refused, not requested, cache unchanged" "$(fails R54 "not allowed" && cache_same && ! grep -q evil.example.com "$FAKE_LOG" && echo yes)"
}
b_runc_sig() {
	# A G3a run whose runc signature names a key outside the keyring (G3a
	# checks only digests), then G3b.
	local asc
	asc="$(printf 'FAKESIG primary=%s signer=%s sha=%s\n' "$T10B_KFPR" "$T10B_KFPR" "$(t10b_sha "$T10B_RUNC")" | put asc)"
	t10b_set_body "https://github.com/opencontainers/runc/releases/download/v1.3.4/runc.arm64.asc" "$asc"
	json_edit "$REL_RUNC" "(.assets[] | select(.name == \"runc.arm64.asc\") | .digest) = \"sha256:$(t10b_sha "$asc")\""
	rm -rf "$LAB_ROOT/bin/t10b" "$LAB_ROOT/evidence"
	g3a
	G3A_RUN="$(basename "$RD")"
	g3b
	check "R55 runc signature by a key outside the runc keyring: refused, runc removed from the cache" \
		"$(fails R55 "NO_PUBKEY" && [[ -z $(find "$LAB_ROOT/bin/cache" -name runc.arm64) ]] && echo yes)"
}

# ---- runner

run_case() {
	local fn="$1"
	C="$WORK/c/$fn"
	mkdir -p "$C/r" "$C/tmp"
	if [[ "$fn" == b_* ]]; then cp -R "$BASE/g3a-root" "$C/root"; else cp -R "$BASE/root" "$C/root"; fi
	cp "$BASE/routes" "$C/routes"
	export LAB_ROOT="$C/root" FAKE_ROUTES="$C/routes" FAKE_LOG="$C/calls.log" FAKE_STDIN_LOG="$C/stdin.log" FAKE_ENV_LOG="$C/env.log" TMPDIR="$C/tmp"
	: >"$FAKE_STDIN_LOG"
	T10B_R="$C/r"
	G3A_RUN="$(command ls "$LAB_ROOT/bin/t10b" 2>/dev/null | head -1)" || true
	G3A_DIR="$LAB_ROOT/bin/t10b/$G3A_RUN"
	listing "$LAB_ROOT/bin/cache" >"$C/cache.before"
	set +e
	"$fn"
}

# Base G3a run for the G3b cases.
cp -R "$BASE/root" "$BASE/g3a-root"
(
	C="$BASE" LAB_ROOT="$BASE/g3a-root" TMPDIR="$BASE"
	export LAB_ROOT TMPDIR
	phase metadata
	[[ $rc -eq 0 ]] || { echo "FAIL  base G3a run for the G3b cases: $out"; exit 1; }
) || exit 1

mapfile -t all < <(declare -F | awk '{print $3}' | grep -E '^(c|b)_' | grep -v '^b_refused$')
sel=()
for fn in "${all[@]}"; do
	if [[ -z "${T10B_ONLY:-}" || " $T10B_ONLY " == *" $fn "* ]]; then sel+=("$fn"); fi
done
jobs_max="${T10B_JOBS:-8}" running=0
for fn in "${sel[@]}"; do
	(run_case "$fn" >"$WORK/c/$fn.out" 2>&1) &
	running=$((running + 1))
	if ((running >= jobs_max)); then
		wait -n || true
		running=$((running - 1))
	fi
done
wait || true

pass=0 failc=0
for fn in "${sel[@]}"; do
	f="$WORK/c/$fn.out"
	if ! grep -q '^PASS' "$f" 2>/dev/null && ! grep -q '^FAIL' "$f" 2>/dev/null; then
		echo "FAIL  $fn: case produced no result"
		failc=$((failc + 1))
		continue
	fi
	grep -E '^(PASS|FAIL)' "$f"
	pass=$((pass + $(grep -c '^PASS' "$f" || true)))
	failc=$((failc + $(grep -c '^FAIL' "$f" || true)))
done
echo "resolve-pins tests: $pass passed, $failc failed (${#sel[@]} cases)"
[[ $failc -eq 0 ]]
