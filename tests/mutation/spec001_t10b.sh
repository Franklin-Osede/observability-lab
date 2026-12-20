#!/usr/bin/env bash
# shellcheck disable=SC2016 # mutation texts are single-quoted on purpose: "$" must stay literal
# Mutation tests for SPEC-001 T10b (fetch library memory mode and credential
# handling, resolver checks R1-R60, run entry check, evidence wrapper, G4
# pin writer). Not
# part of `make check`.
#
# Each mutation replaces one literal text (exactly one occurrence) in a copy
# of the tree (never the working tree), disabling or weakening one check,
# then runs the listed tests from that copy. "file.sh:case,case" runs only
# those cases of tests/resolve_pins_test.sh (T10B_ONLY). A mutation is KILLED
# when at least one test fails, SURVIVED otherwise. A text that is not found
# exactly once is NOT APPLIED and counts as a failure. Mutations run in
# parallel (MUT_JOBS, default 4). Exit 0 only if every mutation is applied
# and killed. MUT_DRY=1 only checks that each one applies.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"' EXIT
ids=()

# run_mut ID FILE OLD NEW TESTS DESC (in the background; result in WORK/ID.res)
run_mut() {
	local id="$1" file="$2" old="$3" new="$4" tests="$5" desc="$6" copy="$WORK/$1" content rest n t name only failed=""
	mkdir -p "$copy"
	cp -R "$ROOT/scripts" "$ROOT/tests" "$ROOT/cluster" "$ROOT/Makefile" "$copy/"
	content="$(cat "$copy/$file"; printf x)"
	content="${content%x}"
	rest="${content//"$old"/}"
	n=$(((${#content} - ${#rest}) / ${#old}))
	if [[ "$n" != 1 ]]; then
		printf '| %s | %s | NOT APPLIED (%s matches) | - |\n' "$id" "$desc" "$n"
		return 0
	fi
	printf '%s' "${content/"$old"/"$new"}" >"$copy/$file"
	if [[ -n "${MUT_DRY:-}" ]]; then printf '| %s | %s | applied (dry run) | - |\n' "$id" "$desc"; return 0; fi
	for t in $tests; do
		name="${t%%:*}" only=""
		[[ "$t" == *:* ]] && only="${t#*:}"
		if ! T10B_ONLY="${only//,/ }" T10B_JOBS="${T10B_JOBS:-4}" bash "$copy/tests/$name" >"$copy/$name.out" 2>&1; then failed+="$t "; fi
	done
	if [[ -n "$failed" ]]; then
		printf '| %s | %s | KILLED | %s|\n' "$id" "$desc" "$failed"
	else
		printf '| %s | %s | SURVIVED | - |\n' "$id" "$desc"
	fi
	rm -rf "$copy"
}

running=0
mut() {
	[[ " ${ids[*]} " != *" $1 "* ]] || { echo "duplicate mutation id $1: each id names its own work copy and result file" >&2; exit 2; }
	ids+=("$1")
	(run_mut "$@" >"$WORK/$1.res" 2>&1) &
	running=$((running + 1))
	if ((running >= ${MUT_JOBS:-4})); then
		wait -n || true
		running=$((running - 1))
	fi
}

FL=scripts/lib/fetch.sh RC=scripts/lib/resolve-core.sh RG=scripts/lib/resolve-g3a.sh
RS=scripts/cluster/resolve-pins.sh WR=scripts/cluster/t10b-evidence.sh
WS=scripts/cluster/write-pins.sh WT=write_pins_test.sh
L=fetch_lib_test.sh R=resolve_pins_test.sh E=t10b_evidence_test.sh
T='true ||'

# ---- fetch library: memory mode and credential (plan section 5)
mut M1 $FL 'if [[ -n "$tokhex" && "$hex" == *"$tokhex"* ]]; then' 'if false; then' "$L $R:c_ghcr_refl_hdr" "memory: credential reflection not checked"
mut M2 $FL 'if ((${#hex} / 2 > limit)); then' 'if false; then' "$L" "memory: size limit not enforced"
mut M3 $FL 'head -c $((limit + 1)) | od' 'od' "$L" "memory: capture not bounded while reading"
mut M4 $FL '[[ "$code" == 200 ]] || { _lf_err "HTTP $code from $host"; return 1; }' ':' "$L $R:c_ghcr_403" "memory: HTTP 200 not required"
mut M5 $FL 'if [[ -n "$LAB_FETCH_CLEN" && "$LAB_FETCH_CLEN" != "$blen" ]]; then' 'if false; then' "$L" "memory: Content-Length not compared"
mut M6 $FL '((rc == 0)) || { hex=""; _lf_err "transfer failed' "$T { hex=\"\"; _lf_err \"transfer failed" "$L" "memory: pipeline status ignored"
mut M7 $FL '[[ "$nstatus" == 1 ]] ||' "$T" "$L" "memory: more than one status line accepted"
mut M8 $FL '[[ "$hdrhex" =~ ^(0[9ad]|[2-6][0-9a-f]|7[0-9a-e])*$ ]] ||' "$T" "$L" "memory: non-ASCII header bytes accepted"
mut M9 $FL '[[ -z "$redir" ]] || { _lf_err "lab_fetch: memory mode allows no redirect hosts"' "$T { _lf_err \"x\"" "$L" "memory: redirect hosts allowed"
mut M10 $FL 'if [[ -z "$init" ]] || ! _lf_in "$host" "$init"; then' 'if false; then' "$L" "initial host not checked"
mut M11 $FL 'extra+=(--header @-)' 'extra+=(--header "$line")' "$L $R:c_success" "credential passed as a curl argument"
mut M12 $FL $'{ set +x; } 2>/dev/null\n\t_lf_memory_inner' $'_lf_memory_inner' "$L" "tracing left on around the credential (fetch)"
mut M13 $FL '[[ -z "$ct" || "$ct" =~ ^[a-z0-9.+/-]+$ ]] ||' "$T" "$L" "Content-Type not validated"
mut M14 $FL $'\trm -f "$hdr" "$err"\n\t_lf_sanitize' $'\t_lf_sanitize' "$L" "header temp file kept after success"
mut M15 $FL '[[ "$auth" == yes ]]; then printf' '[[ "$auth" == never ]]; then printf' "$L $R:c_success" "credential not sent on stdin"
# ---- OpenPGP
mut G1 $RC '[[ -z "${2:-}" || "$fpr" == "$2" ]] ||' "$T" "$R:c_key_fpr" "key fingerprint not compared"
mut G2 $RC '[[ "$pubs" == 1 ]] ||' "$T" "$R:c_key_two" "key file may hold several primary keys"
mut G3 $RC '[[ "$validity" != r ]] ||' "$T" "$R:c_key_revoked" "revoked key accepted"
mut G4 $RC '[[ -z "$expiry" || ("$expiry" =~ ^[0-9]+$ && "$expiry" -gt "$now") ]] ||' "$T" "$R:c_key_expired" "expired key accepted"
mut G5 $RC 'if printf '"'"'%s\n'"'"' "$status" | grep -Eq' 'if false && printf '"'"'%s\n'"'"' "$status" | grep -Eq' "$R:c_sums_expkeysig" "gpgv bad status lines ignored"
mut G6 $RC '((rc == 0)) || rp_gpgv_fail "gpgv exited $rc"' ':' "$R:c_sums_exit" "gpgv exit status ignored"
mut G7 $RC '[[ "$n" == 1 ]] || rp_gpgv_fail "expected exactly one VALIDSIG' "$T rp_gpgv_fail \"x" "$R:c_sums_two_validsig" "several VALIDSIG lines accepted"
mut G8 $RC "primary=\"\$(echo \"\$line\" | awk '{print (NF >= 12 ? \$12 : \$3)}')\"" "primary=\"\$(echo \"\$line\" | awk '{print \$3}')\"" "$R:c_success" "signing subkey compared instead of the primary key"
mut G9 $RC '[[ ",$expected," == *",$primary,"* ]] ||' "$T" "$R:c_sums_other_key b_runc_sig" "signer not compared with the expected keys (defence in depth)"
# ---- Ubuntu and apt (R1-R10)
mut U1 $RG '[[ "$(rp_sha "$RP_FILE")" == "$man_sha" ]] ||' "$T" "$R:c_manifest_hash" ".manifest not compared with its signed line"
mut U2 $RC '[[ "$n" == 1 && "$out" =~ ^[0-9a-f]{64}$ ]] || rp_die "$2: expected exactly one checksum line' "$T rp_die \"x" "$R:c_img_not_listed" "checksum line not required exactly once"
mut U3 $RG 'sort -u | tail -1)' 'sort -u | head -1)' "$R:c_success" "oldest release chosen instead of the newest"
mut A1 $RG 'if [[ -n "$K8S_KEY_SHA256" && "$ksha" != "$K8S_KEY_SHA256" ]]; then' 'if false; then' "$R:c_k8s_key_changed" "apt key change after first use accepted"
mut A2 $RG '[[ "$(rp_sha "$pkgs") $(wc -c <"$pkgs" | tr -d '"' '"')" == "$entry" ]] ||' "$T" "$R:c_packages_hash" "Packages not compared with InRelease"
mut A3 $RG '[[ "$n" == 1 ]] || rp_die "$k: $n arm64 versions' "$T rp_die \"x" "$R:c_kubeadm_two c_kubectl_missing" "1.37.2 revision not required exactly once"
mut A4 $RG '[[ " $RP_PKG_KEYS " == *" $name "* ]] ||' "$T" "$R:c_unexpected_dep" "unpinned same-repo dependency accepted"
mut A5 $RG '[[ "$n" == 1 ]] || rp_die "$c: $n arm64 versions satisfy' "$T rp_die \"x" "$R:c_cni_two" "several satisfying versions accepted"
mut A6 $RG '((vr == 0)) || sat=""' 'true' "$R:c_success" "dependency version constraints ignored"
mut A11 $RG 'f[k] = f[k] line }' 'f[k] = f[k] }' "$R:c_dep_continuation c_dep_continuation_constraint" "Depends continuation lines dropped"
mut A12 $RG '|| rp_die "unsupported dependency syntax: $dep"' '|| continue' "$R:c_dep_operator c_dep_obsolete_gt c_dep_archq c_dep_alternative" "unsupported relation syntax skipped instead of refused"
mut A13 $RG 'elif [[ "$c" == "~" ]]; then echo -1' 'elif [[ "$c" == "~" ]]; then echo 1' "$R:c_dep_tilde c_dep_tilde_upper" "tilde sorts after the end of the string (not Debian order)"
mut A14 $RG 'if ((${#da} != ${#db})); then' 'if false; then' "$R:c_dep_numeric" "digit runs compared as strings"
mut A15 $RG '[[ "$r" == 0 ]] && r="$(_deb_cmp_part "$ra" "$rb")"' ':' "$R:c_dep_revision" "Debian revision ignored"
mut A16 $RG '[[ "$v" =~ $RP_DEBVER_RE ]] || exit 1' ':' "$R:c_dep_bad_version" "uncomparable package versions accepted"
mut A17 $RG '[[ -z "$want" || "$want" =~ $RP_DEBVER_RE ]] ||' "$T" "$R:c_dep_epoch_want" "uncomparable dependency version accepted"
mut A18 $RG 'd = f["Pre-Depends"];' 'd = "";' "$R:c_predepends" "Pre-Depends not read"
mut A19 $RG '((vr == 0)) || rp_die "pinned $name $v breaks the dependency $dep"' 'true' "$R:c_pin_kubelet_dep c_pin_cni_stanza_dep" "relations between pinned packages not checked against the pins"
mut A20 $RG 'apt_rels "$(awk' ': "$(awk' "$R:c_pin_cni_stanza_dep" "relations of the selected cri-tools and kubernetes-cni stanzas not read"
mut A21 $RG '" $RP_PKG_KEYS " == *" ${BASH_REMATCH[1]} "*' '" cri-tools kubernetes-cni " == *" ${BASH_REMATCH[1]} "*' "$R:c_pin_kubelet_dep" "final check limited to cri-tools and kubernetes-cni"
mut A7 $RG '((psize <= RP_CNI_MAX_SIZE)) ||' "$T" "$R:c_cni_big" "kubernetes-cni size limit not applied"
mut A22 $RG '[[ "$RP_APT/$fname" == "$(lab_input_url "$key")" ]] ||' "$T" "$R:c_pkg_filename" "package Filename not compared with the derived name"
mut A23 $RG '[[ "$psha" =~ ^[0-9a-f]{64}$ && "$psize" =~ ^[0-9]+$ ]] ||' "$T" "$R:c_pkg_sha_malformed" "package stanza SHA256 and Size not checked"
mut A24 $RG 'for k in kubeadm kubelet kubectl cri-tools kubernetes-cni; do' 'for k in kubeadm kubelet kubectl kubernetes-cni; do' "$R:c_success" "one package hash left out of the metadata"
mut A8 $RG '[[ "$(rp_sha "$RP_FILE")" == "$psha" ]] ||' "$T" "$R:c_deb_hash" ".deb not compared with Packages"
mut A9 $RG '[[ "$n" == 1 ]] || rp_die "kubernetes-cni .deb has $n data members' "$T rp_die \"x" "$R:c_deb_two_members" "several data members accepted"
mut A10 $RG 'command -v zstd >/dev/null 2>&1 ||' "$T" "$R:c_deb_zst_missing" "zstd presence not checked"
# ---- GitHub, containerd, runc (R11-R20)
mut H1 $RC "[[ \"\$(jq -r '.draft' \"\$RP_FILE\")\" == false ]] ||" "$T" "$R:c_cd_draft" "draft release accepted"
mut H2 $RC "[[ \"\$(jq -r '.prerelease' \"\$RP_FILE\")\" == false ]] ||" "$T" "$R:c_cd_prerelease c_fl_prerelease" "prerelease accepted"
mut H3 $RC '[[ "$d" =~ ^sha256:[0-9a-f]{64}$ ]] ||' "$T" "$R:c_cd_no_digest" "API digest not required"
mut H4 $RC '[[ "$type" == commit ]] ||' "$T" "$R:c_tag_tree" "tag may resolve to something other than a commit"
mut H5 $RC 'if [[ "$type" == tag ]]; then' 'if false; then' "$R:c_tag_annotated" "annotated tag not dereferenced"
mut H6 $RG '[[ "$(rp_sha "$RP_FILE")" == "$sum_api" ]] ||' "$T" "$R:c_sum_vs_api" "containerd .sha256sum not compared with its API digest"
mut H7 $RG '[[ "$(rp_line_hash "$RP_FILE" "$tgz")" == "$tgz_api" ]] ||' "$T" "$R:c_sum_line" "tarball checksum line not compared"
mut H8 $RG "[[ \"\$(grep -c . \"\$RP_FILE\" || true)\" == 1 ]] ||" "$T" "$R:c_runc_version" "runc-version may have several lines"
mut H9 $RG '[[ "$(rp_sha "$RP_FILE")" == "$rasc" ]] ||' "$T" "$R:c_runc_asc" "runc signature file not compared with its API digest"
# ---- Kubernetes source and agnhost version (R21-R24a; behaviour moved to AC-001-16 by A3)
mut K1 $RC '[[ "$n" == 1 ]] || rp_die "$3: pattern matched' "$T rp_die \"x" "$R:c_etcd_two c_delegate_two c_two_kernels" "source regex may match several lines"
mut K2 $RG '[[ "$ver" == "$a" ]] ||' "$T" "$R:c_agnhost_version" "agnhost VERSION not compared"
# ---- flannel and Q1 (R26-R30)
mut Q1 $RG '[[ "$(rp_sha "$f")" == "$mdig" ]] ||' "$T" "$R:c_fl_digest" "flannel manifest not compared with its API digest"
mut Q2 $RG '[[ "$net" == "$OBS_POD_CIDR" ]] ||' "$T" "$R:c_fl_network" "flannel Network not compared with OBS_POD_CIDR"
mut Q3 $RG "[[ \"\$(printf '%s\n' \"\$images\" | grep -c .)\" == 2 ]] ||" "$T" "$R:c_fl_three_images" "flannel image count not checked"
mut Q4 $RG '[[ -n "$img_f" && -n "$img_p" ]] ||' "$T" "$R:c_fl_dreg" "flannel images outside ghcr.io accepted"
mut Q5 $RG $'if [[ -z "$dtype" ]]; then\n\t\tdtype=' $'if true; then\n\t\tdtype=' "$R:c_explicit_missing c_explicit_present" "explicit delegate.type ignored"
mut Q6 $RG $'if [[ -z "$itype" ]]; then\n\t\titype=' $'if true; then\n\t\titype=' "$R:c_explicit_ipam" "explicit delegate.ipam.type ignored"
mut Q7 $RG '[[ "$loop" == binary ]] && req+=" loopback"' ':' "$R:c_q1_loopback" "loopback requirement dropped"
mut Q8 $RG 'grep -qx -- "$r" "$inv" ||' "$T" "$R:c_q1_bridge c_q1_portmap" "required plugins not checked against the package"
mut Q9 $RG '! grep -qx flannel "$inv" ||' "$T" "$R:c_q1_flannel" "flannel in the package accepted"
mut Q10 $RG '[[ "$bindir" == /opt/cni/bin ]] ||' "$T" "$R:c_bindir" "containerd CNI directory not compared"
mut Q11 $RG "[[ \"\$words\" == \$'cp\\n-f\\n/flannel\\n/opt/cni/bin/flannel' ]] ||" "$T" "$R:c_init_path c_init_source c_init_extra_arg c_init_no_force" "init container argument list not checked"
mut Q14 $RG "\$'cp\\n-f\\n/flannel\\n/opt/cni/bin/flannel' ]]" "\$'cp\\n-f\\n'*\$'\\n/opt/cni/bin/flannel' ]]" "$R:c_init_source" "init container source path not checked"
mut Q15 $RG "\$'cp\\n-f\\n/flannel\\n/opt/cni/bin/flannel' ]]" "\$'cp\\n-f\\n/flannel\\n/opt/cni/bin/flannel'* ]]" "$R:c_init_extra_arg" "extra init container arguments accepted"
# ---- rp_gpgv clearsigned output (G3a run 1: GnuPG 2.5 --output FILE writes FILE.part)
mut V1 $RC '--status-fd 3 --output - --keyring' '--status-fd 3 --output "$out" --keyring' "$R:c_success,c_inrelease_stdout" "clearsigned text requested with --output FILE again"
mut V2 $RC '[[ -f "$tmp" && ! -L "$tmp" && -s "$tmp" ]] ||' '[[ -f "$tmp" && ! -L "$tmp" ]] ||' "$R:c_inrelease_empty_text" "empty signed text accepted"
mut V3 $RC '[[ -n "${tmp:-}" ]] && rm -f "$tmp"' ':' "$R:c_inrelease_badsig,c_inrelease_wrong_key,c_inrelease_empty_text" "temporary file left after a refusal"
mut V4 $RC 'mv "$tmp" "$out" ||' 'cp "$tmp" "$out" ||' "$R:c_inrelease_stdout" "temporary file kept next to the verified text"
mut V5 $RC '--status-fd 3 --output -' '--status-fd 1 --output -' "$R:c_success,c_inrelease_stdout" "status mixed into the signed text"
# ---- R9 cri-tools lab rule (amendment A2, G3a run 2)
mut C1 $RG '[[ "$cand" == "$series".* ]] && inser+=' 'inser+=' "$R:c_success" "cri-tools taken from any minor series"
mut C2 $RG '[[ "$n" == 1 ]] || rp_die "$c: $n arm64 versions in the Kubernetes minor series' '[[ "$n" -ge 1 ]] || rp_die "$c: $n arm64 versions in the Kubernetes minor series' "$R:c_cri_two_in_series" "several cri-tools versions in the series accepted"
mut C3 $RG 'for cand in $ok; do [[' 'for cand in $(awk -F'"'"'\t'"'"' -v k="$c" '"'"'$1 == k {print $2}'"'"' "$recs"); do [[' "$R:c_cri_constraint_excludes,c_dep_continuation_constraint" "declared cri-tools constraints ignored by the lab rule"
mut C4 $RG 'only arm64 version in the Kubernetes minor series $series (lab rule, amendment A2)' 'only arm64 version satisfying the dependencies' "$R:c_success" "provenance does not record the lab rule"
mut C5 $RG 'local series="${RP_K8S_VERSION%.*}"' 'local series="${RP_K8S_VERSION%%.*}"' "$R:c_success" "series reduced to the major version"
# ---- R23 agnhost version syntax (G3a run 3)
mut N1 $RG '"agnhost",[[:space:]]*"([0-9]+\.[0-9]+(\.[0-9]+)?)"' '"agnhost",[[:space:]]*"([0-9]+\.[0-9]+)"' "$R:c_success" "agnhost version limited to X.Y again"
mut N2 $RG '"agnhost",[[:space:]]*"([0-9]+\.[0-9]+(\.[0-9]+)?)"' '"agnhost",[[:space:]]*"([0-9][0-9.a-z-]*)"' "$R:c_agnhost_four_part,c_agnhost_suffix" "agnhost version accepts any suffix"
# ---- amendment A3: flannel version and manifest digest from the approved observation
mut F1 $RG '[[ "$mdig" == "$FLANNEL_MANIFEST_SHA256" ]] ||' "$T" "$R:c_fl_digest_changed" "published flannel digest not compared with the approved observation"
mut F2 $RG 'rp_gh_release R26 flannel-io/flannel "$FLANNEL_VERSION"' 'rp_gh_release R26 flannel-io/flannel latest' "$R:c_fl_tag_requested" "flannel taken from releases/latest again"
mut F3 $RS '[[ -n "$FLANNEL_VERSION" && -n "$FLANNEL_MANIFEST_SHA256" ]] ||' "$T" "$R:c_fl_no_version,c_fl_no_sha" "G3a runs without the approved flannel inputs"
mut F4 $RS '[[ -z "$FLANNEL_MANIFEST_SHA256" || "$FLANNEL_MANIFEST_SHA256" =~ ^[0-9a-f]{64}$ ]] ||' "$T" "$R:c_fl_bad_sha" "malformed --flannel-manifest-sha256 accepted"
mut F5 $RS '[[ -z "$UBUNTU_RELEASE$FLANNEL_VERSION$FLANNEL_MANIFEST_SHA256" ]]' '[[ -z "$UBUNTU_RELEASE$FLANNEL_VERSION" ]]' "$R:b_flannel_sha" "G3b accepts a flannel digest input"
# ---- R26b install-cni-plugin reader (G3a run 6: upstream sorts the keys)
mut J1 $RG 'words = cmd args' 'words = args cmd' "$R:c_init_swapped" "args read before command"
mut J2 $RG '[[ "$n" == 1 ]] || rp_die "install-cni-plugin named' "$T rp_die \"x" "$R:c_init_homonym_two" "a second container named install-cni-plugin accepted"
mut J3 $RG $'[[ "${words%%$\'\\n\'*}" == 1 ]] ||' "$T" "$R:c_init_homonym_outside" "install-cni-plugin accepted outside initContainers"
mut J4 $RG 'dash && i == ii { flush(); item = 1; line = substr(line, 1, i) "  " substr(line, i + 3) }' 'dash && i == ii { flush(); item = 1; next }' "$R:c_success,c_init_name_first" "the key on the list item line ignored (key order matters again)"
mut J5 $RG 'ic && ii < 0 { if (!dash) { ic = 0 } else { ii = i } }' 'ic && ii < 0 { if (!dash) { ic = 0 } else { ii = ki + 2 } }' "$R:c_success" "list items at the parent key indentation not read"
mut J6 $RG 'ic && ((dash && i < ii) || (!dash && i <= ki)) { flush(); ic = 0 }' 'ic && 0 { flush(); ic = 0 }' "$R:c_init_homonym_outside" "initContainers never ends: containers read as init containers"
mut J7 $RG '[[ "$words" != ambiguous ]] ||' "$T" "$R:c_init_second_inline,c_init_second_block" "repeated or inline command/args accepted"
mut J8 $RG 'amb = (kc > 1 || ka > 1 || inl)' 'amb = (kc > 1 || ka > 1)' "$R:c_init_flow_list" "an inline command or args value not reported as ambiguous"
mut J9 $RG 'amb = (kc > 1 || ka > 1 || inl)' 'amb = (inl)' "$R:c_init_second_block" "a repeated block args key accepted"
# ---- R28 defaults read as the single statement of their hasKey branch (G3a run 7)
mut D1 $RC 'if (na != 1) {' 'if (na < 1) {' "$R:c_ipam_two,c_delegate_two" "several assignments of the key accepted"
mut D2 $RC 'if (!match(t, /=[ \t]*"[a-z0-9-]+"$/))' 'if (!match(t, /=/))' "$R:c_ipam_expr" "a default from an expression accepted"
mut D3 $RC 'trim(L[p]) != "if !hasKey(" var ", \"type\") {" ||' '0 ||' "$R:c_ipam_unguarded,c_ipam_other_guard" "assignment outside the missing-key branch accepted"
mut D4 $RC '|| q > NR || trim(L[q]) != "}") {' ') {' "$R:c_ipam_else,c_ipam_two_statements" "else or a second statement in the branch accepted"
mut D5 $RC $'\trp_go_code "$1" dq | awk' $'\tcat "$1" | awk' "$R:c_ipam_comment" "commented-out assignments counted as candidates"
mut D6 $RG '[[ "$itype" != ERR:* ]] ||' "$T" "$R:c_ipam_two" "IPAM default error ignored"
mut D7 $RG '[[ "$dtype" != ERR:* ]] ||' "$T" "$R:c_delegate_two" "delegate default error ignored"
mut D8 $RC 'if (c == "`") { st = ""; out = out c; all = all c } else lit = lit c;' 'if (c == "`") { st = ""; out = out c; all = all c } else { lit = lit c; all = all c };' "$R:c_ipam_raw" "raw string contents read as code by R28 (mode dq)"
# ---- R29b CNI binary directory (observed containerd v2.2.1 source)
mut B1 $RG 'if (starts == 1 && nall == 1 && nin == 1) print ln;' 'if (nin >= 1) print ln;' "$R:c_bindir_two_fields" "two CNI binary directory fields accepted"
mut B2 $RG 'if (depth == 1) { nin++; ln = NR }' '{ nin++; ln = NR }' "$R:c_bindir_outside" "the field outside the CniConfig initializer accepted"
mut B3 $RG 'NetworkPluginBinDirs:[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)\(\),?' 'NetworkPluginBinDirs:[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)\([^)]*\),?' "$R:c_bindir_args" "a call with arguments accepted"
mut B4 $RG '{ if (n == 1) print ln; else print "ERR:" n + 0 }' '{ print ln }' "$R:c_bindir_no_func" "the called function need not be defined once"
mut B5 $RG $'\\[\\]string\\{\\"(/[^\\"]*)\\"\\}[[:space:]]*$ ]] ||' $'\\[\\]string\\{\\"(/[^}]*)\\"\\}[[:space:]]*$ ]] ||' "$R:c_bindir_two_paths" "a function returning several paths accepted"
mut B6 $RG $'{ n++; ln = NR } END { if (n == 1) print ln; else print "ERR:" n + 0 }\' "$code")"' $'{ n++; ln = NR } END { if (n == 1) print ln; else print "ERR:" n + 0 }\' "$RP_FILE")"' "$R:c_bindir_func_in_raw" "a function found inside a raw string"
mut B7 $RG '[[ "$bindir" != ERR:* ]] ||' "$T" "$R:c_bindir_two_paths" "CNI binary directory error ignored"
mut Q12 $RG '[[ "$ndst" == 1 ]] ||' "$T" "$R:c_other_writer" "other writers into /opt/cni/bin accepted"
mut Q13 $RG 'loop=binary why="UseInternalLoopback not set' 'loop=internal why="UseInternalLoopback not set' "$R:c_success,c_q1_loopback" "internal loopback assumed on"
# ---- H2: loopback default from Go code only (R29a, R29b)
mut L1 $RC 'if (d == "//") break' 'if (0) break' "$R:c_loop_line_comment,c_loop_trailing_comment,c_loop_doc_comment" "Go line comments read as code"
mut L2 $RC 'if (d == "/*") { st = "block"' 'if (0) { st = "block"' "$R:c_loop_block_comment" "Go block comments read as code"
mut L3 $RC 'else if (c == "`") st = "raw"' '' "$R:c_loop_raw_string" "raw strings not recognised: a /* inside one hides code"
mut L4 $RC 'if (c == "\"") st = "dq"; else if' 'if' "$R:c_loop_raw_string" "interpreted strings not recognised: a /* inside one hides code"
mut L5 $RG $'\trp_go_code "$RP_FILE" >"$code"' $'\tcat "$RP_FILE" >"$code"' "$R:c_loop_line_comment" "config_unix.go read with its comments"
mut L6 $RG '[[ "$nref" == 1 ]] || rp_die "containerd config.go' "$T rp_die \"x" "$R:c_loop_go_ref" "config.go code references besides the declaration accepted"
mut L7 $RG '[[ "$nref" == 1 ]] || rp_die "containerd config_unix.go' "$T rp_die \"x" "$R:c_loop_two" "several UseInternalLoopback assignments accepted"
mut L8 $RG '[[ "$line" =~ ^[[:space:]]*UseInternalLoopback:[[:space:]]*(true|false),?[[:space:]]*$ ]] ||' "$T" "$R:c_loop_expr" "UseInternalLoopback set from an expression accepted"
mut L9 $RG 'if [[ "${BASH_REMATCH[1]}" == true ]]; then loop=internal' 'if true; then loop=internal' "$R:c_loop_false" "UseInternalLoopback: false read as internal"
mut L10 $RG '&& depth == 1) found = 1' ') found = 1' "$R:c_loop_nested" "nested struct field accepted as the CniConfig field"
mut L12 $RG $'[[ "$(rp_count_re "$code.lit" \'UseInternalLoopback\')" == 0 ]] || rp_die "containerd config_unix.go' "$T rp_die \"x" "$R:c_loop_string,c_loop_raw_init" "UseInternalLoopback inside a config_unix.go literal accepted"
mut L13 $RG $'[[ "$(rp_count_re "$code.lit" \'UseInternalLoopback\')" == 0 ]] || rp_die "containerd config.go' "$T rp_die \"x" "$R:c_loop_go_string" "UseInternalLoopback inside a config.go literal accepted"
mut L14 $RC 'out = out c; all = all c } else lit = lit c;' 'out = out c; all = all c } else { lit = lit c; out = out c };' "$R:c_loop_brace_literals" "raw string contents counted as code"
mut L15 $RC 'else { lit = lit c; if (st == "dq") all = all c }' 'else { lit = lit c; out = out c; if (st == "dq") all = all c }' "$R:c_loop_brace_literals" "interpreted string contents counted as code"
mut L11 $RG 'rp_die "containerd config_unix.go: UseInternalLoopback is not a direct field' 'true "x' "$R:c_loop_outside,c_loop_nested" "assignment outside the CniConfig initializer accepted"
# ---- registries and GHCR (R31-R52)
mut I1 $RC 'if _rp_is "$ct" "$RP_MAN_TYPES"; then rp_die' 'if false; then rp_die' "$R:c_reg_direct" "direct manifest accepted (D-SINGLE)"
mut I2 $RC '[[ -z "$LAB_FETCH_DIGEST" || "$LAB_FETCH_DIGEST" == "sha256:$RP_INDEX" ]] ||' "$T" "$R:c_reg_header" "Docker-Content-Digest not compared"
mut I3 $RC '[[ "$n" == 1 ]] || rp_die "index has $n linux/arm64 entries' "$T rp_die \"x" "$R:c_reg_two_arm64" "several arm64 entries accepted"
mut I4 $RC '[[ "$got" == "$RP_ARM64" ]] ||' "$T" "$R:c_reg_arm64_hash" "arm64 manifest not compared with the index entry"
mut I5 $RC '[[ -z "$bmt" || "$bmt" == "$ct" ]] ||' "$T" "$R:c_reg_mediatype" "body mediaType not compared with Content-Type"
mut I6 $RC '[[ "$n" == 1 ]] || rp_die "index has' '[[ "$n" -ge 0 ]] || rp_die "index has' "$R:c_reg_v7" "index without an arm64 v8 entry accepted"
mut I7 $RC 'if [[ "$LAB_FETCH_HEADERS_HEX" == *"$tokhex"* ]]; then' 'if false; then' "$R:c_ghcr_tok_refl" "token reflection in the token response not checked"
mut I8 $RC $'{ set +x; } 2>/dev/null\n\t_rp_ghcr_inner' $'_rp_ghcr_inner' "$R:c_bash_x" "tracing left on around the token (resolver)"
mut I9 $RC '_rp_is "$ct" "$RP_IDX_TYPES" ||' "$T" "$R:c_reg_ctype" "unexpected Content-Type accepted"
# ---- R53 postconditions without bin/cache (G3a run 9)
mut Y1 $RS '[[ -d "$CACHE" ]] && dirs+=("$CACHE")' 'dirs+=("$CACHE")' "$R:c_g3a_nocache" "missing cache searched again (find fails)"
mut Y2 $RS $'leftovers="$(find "${dirs[@]}" -name \'.part.*\' | wc -l | tr -d \' \')" ||' $'leftovers="$(find "${dirs[@]}" -name \'.part.*\' 2>/dev/null | wc -l | tr -d \' \')" || true ||' "$R:c_leftovers_find_fail" "find failure on a present directory ignored"
mut Y3 $RS 'local -a dirs=("$RP_RUN_DIR")' 'local -a dirs=("$RP_TMP")' "$R:c_leftovers_staging" "staging not searched for temporary files"
mut Y4 $RS '[[ -d "$CACHE" ]] && dirs+=("$CACHE")' 'true' "$R:c_leftovers_cache" "cache not searched for temporary files"
mut Y5 $RS '[[ "$leftovers" == 0 ]] ||' "$T" "$R:c_leftovers_staging,c_leftovers_cache" "temporary files left accepted"
# ---- H7: one arm64 stanza per package and version; H5: unquoted rewrite checked in G3b
mut Z1 $RG '[[ -z "$dups" ]] ||' "$T" "$R:c_dup_cri,c_dup_cni" "duplicate arm64 stanzas accepted"
mut Z2 $RG $'for k in $RP_PKG_KEYS; do\n\t\tdups=' $'for k in kubeadm kubelet kubectl; do\n\t\tdups=' "$R:c_dup_cri,c_dup_cni" "duplicate check limited to kubeadm, kubelet and kubectl"
mut Z4 $RG $'uniq -d)" ||\n\t\t\trp_die "$k: cannot check' $'uniq -d)" || true ||\n\t\t\trp_die "$k: cannot check' "$R:c_dup_check_fail" "duplicate-check pipeline failure read as no duplicates"
mut Z3 $RS '[[ "$images" == "$want" ]] || rp_die "rewritten flannel manifest images' "$T rp_die \"x" "$R:b_flannel_quoted" "rewritten flannel manifest not checked in G3b"
# G3b without bin/cache (G3b run 1 stopped at R54)
mut Z5 $RS 'if [[ ! -d "$CACHE" ]]; then' 'if false; then' "$R:b_nocache_success,b_nocache_fail_first,b_nocache_fail_late" "cache directory not created when missing"
mut Z6 $RS 'for ((i = ${#RP_NEW_CACHE_DIRS[@]} - 1; i >= 0; i--)); do rmdir "${RP_NEW_CACHE_DIRS[i]}" 2>/dev/null; done' 'for d in "${RP_NEW_CACHE_DIRS[@]}"; do rmdir "$d" 2>/dev/null; done' "$R:b_nocache_fail_first,b_nocache_fail_late" "new cache directories removed in creation order (cache before its entries)"
mut Z7 $RS $'if [[ ! -d "$CACHE" ]]; then\n\t\tmkdir "$CACHE" || rp_die "cannot create the cache directory"\n\t\tRP_NEW_CACHE_DIRS+=("$CACHE")\n\tfi' $'[[ -d "$CACHE" ]] || mkdir "$CACHE" || rp_die "cannot create the cache directory"\n\tRP_NEW_CACHE_DIRS+=("$CACHE")' "$R:b_foreign_redirect" "cache recorded as new even when it existed before the run"
# ---- a redirect Location with a query (run 9 replay review): never in the evidence or the terminal
mut X1 $FL 'if ((hop > 0)) && [[ "$url" == *"?"* ]]; then' 'if false; then' "$R:c_o2q_curlfail" "curl message shown for a redirect URL with a query"
mut X2 $FL $'\t\t\t: >"$err"\n\t\t\tif ((crc != 0)); then\n\t\t\t\trm -f "$part" "$hdr" "$err"\n\t\t\t\t_lf_err "request to $host failed (curl exit' $'\t\t\tcat "$err" >&2\n\t\t\tif ((crc != 0)); then\n\t\t\t\trm -f "$part" "$hdr" "$err"\n\t\t\t\t_lf_err "request to $host failed (curl exit' "$R:c_o2q_curlfail" "query branch passes curl's message through"
mut X3 $FL 'redirect URL has a query)"' 'redirect URL has a query) $url"' "$R:c_o2q_curlfail" "redirect URL with its query put in the diagnostic"
mut X4 $FL $'\t\t\tcat "$err" >&2\n' $'\t\t\t:\n' "$R:c_o2_curlfail_noquery,c_curlfail_initial" "curl message dropped for the caller's own URLs"
mut X5 $RC 'rp_die "body mediaType differs from Content-Type (values not recorded)"' 'rp_die "body mediaType $bmt differs from Content-Type (values not recorded)"' "$R:c_o2q_body_mt" "body mediaType quoted in the refusal"
mut X6 $RC 'rp_die "unexpected Content-Type (value not recorded)"' 'rp_die "unexpected Content-Type $ct (value not recorded)"' "$R:c_o2q_ctype,c_reg_ctype" "Content-Type quoted in the index refusal"
mut X7 $RC 'rp_die "linux/arm64 entry is not a manifest (media type not recorded)"' 'rp_die "linux/arm64 entry is not a manifest $emt (media type not recorded)"' "$R:c_o2q_entry_mt" "descriptor mediaType quoted in the refusal"
mut X8 $RC 'rp_die "arm64 response is not a manifest (Content-Type not recorded)"' 'rp_die "arm64 response is not a manifest $LAB_FETCH_CTYPE (Content-Type not recorded)"' "$R:c_o2q_arm64_ct" "manifest Content-Type quoted in the refusal"
mut X9 $FL 'url="$loc"' 'url="${loc%%\?*}"' "$R:c_o2q_ok" "query dropped from the followed redirect"
# ---- run entry check and G3b
mut E1 $RC '[[ "$(rp_sha "$man")" == "$m" ]] ||' "$T" "$R:b_manifest_altered b_runok_other_m" "manifest hash not compared with run.ok first"
mut E2 $RC '[[ "$(rp_sha "$f")" == "$h" ]] ||' "$T" "$R:b_staged_altered" "staged files not re-hashed"
mut E3 $RC '[[ -f "$ok" && ! -L "$ok" ]]' '[[ -f "$ok" ]]' "$R:b_runok_symlink" "run.ok may be a symlink"
mut E4 $RC '[[ "$(tail -n 1 "$LAB_ROOT/$ev")" == "resolver-exit: 0" ]] ||' "$T" "$R:b_evidence_tail $E" "evidence need not end with resolver-exit: 0"
mut E5 $RC '[[ "$listed" == *" $name "* ]] ||' "$T" "$R:b_unlisted_file" "unlisted staged files accepted"
mut E6 $RS $'\trp_verify_run "$g3a_dir"\n' $'\n' "$R:b_no_runok $E" "G3b entry check skipped"
mut E7 $RS '[[ "$OBS_K8S_APT_KEY_SHA256" == "$K8S_KEY_SHA256" ]] ||' "$T" "$R:b_key_mismatch" "G3b accepts another apt key"
mut E22 $RS 'lab_cache_path "$p" >/dev/null ||' "$T" "$R:b_run_before_a4" "G3a run without package hashes refused only after downloads"
mut E23 $RS $'\tcache_get R59 OBS_PKG_KUBECTL "$RP_APT_REDIRECT"\n' '' "$R:b_success" "a package not cached by G3b"
mut E24 $RS 'cache_get R57 OBS_PKG_KUBEADM "$RP_APT_REDIRECT"' 'cache_get R57 OBS_PKG_KUBEADM "$RP_APT_REDIRECT $RP_GH_ASSET_HOSTS"' "$R:b_pkg_redirect" "another redirect host accepted for a package"
mut E25 $RS 'publish_staged OBS_PKG_KUBERNETES_CNI "$g3a_dir/R10-kubernetes-cni.deb"' 'cache_get R61 OBS_PKG_KUBERNETES_CNI "$RP_APT_REDIRECT"' "$R:b_success" "kubernetes-cni downloaded again instead of taken from the verified run"
mut E8 $RS $'\trp_gpgv "$g3a_dir/R18-runc-keyring.gpg"' $'\ttrue "$g3a_dir/R18-runc-keyring.gpg"' "$R:b_runc_sig" "runc signature not verified in G3b"
mut E9 $RS 'RP_REMOVE_ON_FAIL=("$(lab_cache_path OBS_RUNC)")' 'RP_REMOVE_ON_FAIL=()' "$R:b_runc_sig" "runc with a bad signature left in the cache"
mut E10 $RS $'if [[ -f "$dest" && ! -L "$dest" && "$(rp_sha "$dest")" == "${!sha_var}" ]]; then\n\t\trp_log "$id' $'if false; then\n\t\trp_log "$id' "$R:b_success" "already present cache entries not recognised"
mut E11 $RS '[[ -z "$other" ]] ||' "$T" "$R:c_dirty_tree,c_git_other_untracked" "dirty working tree accepted"
mut E12 $RS 'if [[ "${LAB_TEST_FAULT:-}" == close-reread ]] || ! grep -q "^$f" "$RP_EV"; then' 'if false; then' "$R:c_fault_reread" "evidence not re-read before the marker"
mut E13 $RS "'NF && \$0 != own'" "'NF'" "$R:c_git_own_evidence" "R0 counts the run's own evidence file as dirty"
mut E14 $RS "'NF && \$0 != own'" "'NF && \$0 !~ /^[?][?] /'" "$R:c_git_other_untracked,c_git_prior_evidence" "R0 ignores every untracked file"
mut E15 $RS "'NF && \$0 != own'" "'NF && index(\$0, \"?? evidence/dev/\") != 1'" "$R:c_git_prior_evidence,c_git_untracked_dir" "R0 ignores every untracked evidence file"
# ---- H3: evidence and run directory of the previous run
mut E17 $RC '[[ ! -L "$LAB_ROOT/$ev" ]] ||' "$T" "$R:b_evidence_symlink" "evidence named in run.ok may be a symlink"
mut E18 $RC $'[[ "$(sed -n \'s/^run-id: //p\' "$LAB_ROOT/$ev")" == "$id" ]] ||' "$T" "$R:b_evidence_other_runid,b_evidence_two_runid" "evidence of another run accepted"
mut E19 $RC $'[[ "$(rp_count_re "$LAB_ROOT/$ev" \'^RESULT: \')" == 1 ]] ||' "$T" "$R:b_evidence_two_results" "evidence with a second RESULT line accepted"
mut E20 $RC 'for f in "$dir"/* "$dir"/.*; do' 'for f in "$dir"/*; do' "$R:b_hidden_file" "hidden entries in the run directory ignored"
mut E21 $RC '[[ -e "$f" || -L "$f" ]] || continue' ':' "$R:b_success" "an unmatched hidden-entry pattern read as a staged file"
mut E16 $RS 'status --porcelain --untracked-files=all' 'status --porcelain' "$R:c_git_untracked_dir" "untracked directories collapsed to one entry"
# ---- evidence wrapper (plan section 6)
mut W1 $WR $'set -C\nuntil' $'set +C\nuntil' "$E" "evidence file may be overwritten (noclobber off)"
mut W2 $WR '[[ "$last" == "resolver-exit: $rc" ]] ||' "$T" "$E" "evidence not re-read after the append"
mut W3 $WR '[[ "$got" == "$want" ]] || refuse 72' "$T refuse 72" "$E" "marker manifest hash not compared"
mut W4 $WR '((rc == 0)) || refuse "$rc" "resolver exited $rc"' ':' "$E" "a failed resolver may still be published"
mut W5 $WR '>>"$EV" 2>/dev/null || refuse "$(code_or 70)"' '>>"$EV" 2>/dev/null || true' "$E" "failed append ignored"
mut W6 $WR $'refuse() { # CODE REASON\n\trm -f "$RUN_DIR/marker.pending"' $'refuse() { # CODE REASON\n\t:' "$E" "marker.pending kept after a refusal"
mut W7 $WR '&& ! -L "$RUN_DIR/stage-manifest.sha256" ]]' ' ]]' "$E" "stage-manifest.sha256 may be a symlink when run.ok is published"
# ---- G4 pin writer (design: bin/handoff/2026-12-13-g4-proposal.md, revision 2)
mut P1 $WS 'rp_verify_run "$g3b"' 'true "$g3b"' "$WT:entry" "G3b run entry check skipped"
mut P2 $WS 'rp_verify_run "$LAB_ROOT/bin/t10b/$g3a_id"' 'true' "$WT:entry" "G3a run entry check skipped"
mut P3 $WS '[[ "${BASH_REMATCH[2]}" == "$RUN" ]] ||' "$T" "$WT:pins" "header naming another G3b run accepted"
mut P4 $WS "WP_G3B_RE='^[0-9]{8}T[0-9]{6}Z-artifacts-" "WP_G3B_RE='^[0-9]{8}T[0-9]{6}Z-[a-z]+-" "$WT:ids" "G3b run id regex without its phase"
mut P5 $WS "Z-artifacts-[0-9a-f]{6}\$'" "Z-artifacts-[0-9a-f]{6}'" "$WT:ids" "G3b run id regex not anchored at the end"
mut P6 $WS "WP_G3A_RE='^[0-9]{8}T[0-9]{6}Z-metadata-" "WP_G3A_RE='^[0-9]{8}T[0-9]{6}Z-[a-z]+-" "$WT:pins" "G3a run id regex without its phase"
mut P7 $WS '|| wp_die "the run lists metadata.env' '|| true "x' "$WT:entry" "a run listing metadata.env accepted as G3b"
mut P8 $WS '[[ " ${LAB_CLUSTER_DEF_PINS[*]} " == *" $k "* ]] ||' "$T" "$WT:pins" "a non-pin key in proposed-pins.env accepted"
mut P9 $WS '! grep -q "^$k=" "$WP_DEF" || wp_die "pins already written' 'true || wp_die "pins already written' "$WT:def,success" "pins already written not checked"
mut P10 $WS '[[ "$(tail -n 3 "$WP_DEF")" == "$WP_PENDING" &&' '[[' "$WT:def" "pending block not required"
mut P11 $WS '[[ "$(rp_sha "$staged")" == "$WP_P_OBS_FLANNEL_MANIFEST_SHA256" ]] ||' "$T" "$WT:manifest" "staged manifest hash not compared with its pin"
mut P12 $WS '[[ "$images" == "$want" ]] || wp_die "staged' "$T wp_die \"staged" "$WT:manifest" "staged manifest images not checked"
mut P13 $WS '[[ "$mname" =~ ^[A-Za-z0-9._-]+\.ya?ml$ && "$WP_MAN_REL" == "cluster/flannel/$mname" ]] ||' "$T" "$WT:manifest" "OBS_FLANNEL_MANIFEST outside cluster/flannel accepted"
mut P14 $WS '[[ ! -L "$WP_MAN" && ! -e "$WP_MAN" ]] || wp_die "$WP_MAN_REL already exists' "$T wp_die \"\$WP_MAN_REL already exists" "$WT:manifest" "an existing manifest may be overwritten"
mut P15 $WS '[[ ! -L "$WP_MAN" && ! -e "$WP_MAN" ]] || wp_die "$WP_MAN_REL already exists' '[[ ! -e "$WP_MAN" ]] || wp_die "$WP_MAN_REL already exists' "$WT:links" "a broken link at the manifest destination accepted"
mut P16 $WS '[[ ! -L "$WP_CLUSTER" && -d' '[[ -d' "$WT:links" "cluster/ may be a link"
mut P17 $WS '[[ ! -L "$WP_DEF" && -f "$WP_DEF" ]] || { say' '[[ -f "$WP_DEF" ]] || { say' "$WT:links" "cluster/obs-cluster.env may be a link"
mut P18 $WS '[[ ! -L "$WP_FLDIR" ]] || { say' "$T { say" "$WT:links" "cluster/flannel link not refused before any check"
mut P19 $WS 'LAB_CLUSTER_DEF_FILE="$WP_CAND" lab_check_host_closure 2>"$RP_TMP/closure" ||' "$T" "$WT:closure" "host closure not run on the candidate"
mut P20 $WS '[[ "${!k}" == "${!v}" ]] || wp_die "candidate changes $k"' 'true' "$WT:faults" "candidate definition and sizes not compared"
mut P21 $WS '[[ "${!k}" == "${!v}" ]] || wp_die "candidate pin' 'true || wp_die "candidate pin' "$WT:faults" "candidate pins not compared"
mut P22 $WS '[[ -n "$WP_MAN_CREATED" ]] && rm -f "$WP_MAN"' ':' "$WT:closure" "manifest created by a failed run kept"
mut P23 $WS $'if ((s == 1)); then\n\t\t\t# Read' $'if true; then\n\t\t\t# Read' "$WT:faults" "cleanup removes the manifest whatever the file state"
mut P24 $WS $'if ((s == 1)); then\n\t\t\t# Read' $'if ((s != 0)); then\n\t\t\t# Read' "$WT:faults" "unreadable definition read as not published"
mut P25 $WS '((s == 1)) || state=B' ':' "$WT:faults" "state B not reported after publication"
mut P26 $WS 'if mkdir "$WP_LOCK" 2>/dev/null; then' 'if mkdir -p "$WP_LOCK" 2>/dev/null; then' "$WT:lock" "no lock: a second G4 run is not refused"
mut P27 $WS $'else\n\tsay "REFUSED: lock' $'else\n\tWP_LOCK_OWNED=1\n\tsay "REFUSED: lock' "$WT:lock" "a refused run removes the other run's lock"
mut P28 $WS '((rc != 0)) || rc=74' ':' "$WT:faults" "failed last evidence line ignored (exit 0)"
mut P29 $WS 'tmp="$(mktemp "$WP_FLDIR/.write-pins.$WP_TMP_X")" ||' 'tmp="$WP_FLDIR/.write-pins.$WP_TMP_X"; (set -C; : >"$tmp") ||' "$WT:collision" "manifest temp reserved with noclobber on a fixed name (opens a FIFO)"
mut P30 $WS 'tmp="$(mktemp "$WP_CLUSTER/.obs-cluster.env.write-pins.$WP_TMP_X")" ||' 'tmp="$WP_CLUSTER/.obs-cluster.env.write-pins.$WP_TMP_X"; (set -C; : >"$tmp") ||' "$WT:collision" "candidate temp reserved with noclobber on a fixed name (opens a FIFO)"
mut P31 Makefile $'unexport RUN $(RESOLVE_VARS)\n' $'unexport $(RESOLVE_VARS)\n' "$WT:make" "RUN exported: make expands it for every recipe"
mut P32 Makefile '@scripts/cluster/write-pins.sh --run "$$WP_RUN"' '@scripts/cluster/write-pins.sh --run $(RUN)' "$WT:make" "RUN interpolated into the recipe (parsed by the shell)"
mut P33 $WS 'chmod 0644 "$WP_CAND" ||' 'true ||' "$WT:success" "published definition keeps mktemp's mode 0600"
mut P34 Makefile '--run "$$G3B_RUN" $${opts[@]+"$${opts[@]}"}' '--run $(RUN) $${opts[@]+"$${opts[@]}"}' "$E" "G3b: RUN interpolated into the recipe (parsed by the shell)"
mut P35 Makefile '@[[ -n "$$G3B_RUN" ]]' '@[[ -n "$(RUN)" ]]' "$E" "G3b: RUN interpolated into the missing-value check"
mut P36 Makefile $'cluster-resolve-pins-artifacts: export G3B_RUN = $(value RUN)\n' '' "$E" "G3b: G3B_RUN not exported (the run never reaches the wrapper)"
mut P37 Makefile $'\t@[[ -n "$$G3B_RUN" ]] || { echo "RUN=<G3a run id> is required"; exit 2; }\n' '' "$E" "G3b: missing RUN not refused before the wrapper"
mut P38 Makefile $'unexport RUN $(RESOLVE_VARS)\n' $'unexport RUN\n' "$E" "resolver options exported: make expands them for every recipe"
mut P39 Makefile 'opts+=(--flannel-version "$$RPO_FLANNEL_VERSION")' 'opts+=(--flannel-version $$RPO_FLANNEL_VERSION)' "$E" "an option value unquoted (split by the shell)"
mut P40 Makefile '[[ -z "$$RPO_K8S_KEY_SHA256" ]] || opts+=' 'opts+=' "$E" "an empty option not omitted (flag with an empty value)"
mut P41 Makefile $'$(T10B_TARGETS): export RPO_UBUNTU_RELEASE = $(value UBUNTU_RELEASE)\n' '' "$E" "an option not exported (its value never reaches the wrapper)"
mut P42 Makefile 'scripts/cluster/t10b-evidence.sh metadata $${opts[@]+"$${opts[@]}"}' 'scripts/cluster/t10b-evidence.sh metadata' "$E" "G3a: options not passed to the wrapper"
mut P43 Makefile 'artifacts --run "$$G3B_RUN" $${opts[@]+"$${opts[@]}"}' 'artifacts --run "$$G3B_RUN"' "$E" "G3b: options not passed to the wrapper"
mut P44 Makefile 'artifacts --run "$$G3B_RUN" $${opts[@]+"$${opts[@]}"}' 'artifacts --run "$$G3B_RUN" $${opts[@]}' "$E" "G3b: options array expanded unquoted (values split)"
mut P45 Makefile $'unexport RUN $(RESOLVE_VARS)\n\nSHELL_SCRIPTS := $(shell find scripts tests -name \'*.sh\' 2>/dev/null)\n' $'\nSHELL_SCRIPTS := $(shell find scripts tests -name \'*.sh\' 2>/dev/null)\nunexport RUN $(RESOLVE_VARS)\n' "$E" 'RUN and options unexported only after the first $(shell ...) (make 4.4 expands them there)'
wait || true

echo "| ID | Mutation | Result | Failing tests |"
echo "|---|---|---|---|"
total=0 killed=0 bad=0
for id in "${ids[@]}"; do
	line="$(cat "$WORK/$id.res" 2>/dev/null || echo "| $id | ? | NO RESULT | - |")"
	echo "$line"
	total=$((total + 1))
	if [[ "$line" == *"| KILLED |"* || "$line" == *"applied (dry run)"* ]]; then
		[[ "$line" == *KILLED* ]] && killed=$((killed + 1))
	else
		bad=$((bad + 1))
	fi
done
echo "mutations: $total, killed: $killed, survived or not applied: $bad"
[[ $bad -eq 0 ]]
