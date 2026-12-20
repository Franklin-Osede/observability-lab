#!/usr/bin/env bash
# G3a requests and checks of scripts/cluster/resolve-pins.sh (SPEC-001 T10b,
# R1-R52): Ubuntu, Kubernetes apt, containerd and runc, Kubernetes source
# and agnhost, flannel and the CNI coverage (amendment A1), images. Sourced
# by the resolver after scripts/lib/resolve-core.sh; uses its globals.
# shellcheck disable=SC2034 # RP_* values are read by the resolver

# ---- G3a: Ubuntu (R1-R5)

g3a_ubuntu() {
	local D sums man img_sha man_sha kernel rb
	rp_get R1 ubuntu-key.asc "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x$RP_UBUNTU_FPR" keyserver.ubuntu.com ""
	rp_key_inspect "$RP_FILE" "$RP_UBUNTU_FPR"
	rp_keyring "$RP_FILE" "$RP_RUN_DIR/R1-ubuntu-keyring.gpg"
	rp_check "Ubuntu key: one primary key, fingerprint $RP_UBUNTU_FPR, not revoked or expired"
	rp_meta OBS_UBUNTU_SIGNING_KEY_FINGERPRINT "$RP_UBUNTU_FPR"
	rp_prov OBS_UBUNTU_SIGNING_KEY_FINGERPRINT "$RP_UBUNTU_FPR" "R1 keyserver.ubuntu.com" "full fingerprint of the only primary key" "official documentation (O1)"

	if [[ -z "$UBUNTU_RELEASE" ]]; then
		rp_get R2 listing.html "$RP_UBUNTU_BASE/" cloud-images.ubuntu.com ""
		D="$(grep -oE 'href="release-[0-9]{8}/"' "$RP_FILE" | sed -E 's/.*release-([0-9]{8}).*/\1/' | sort -u | tail -1)" || true
		[[ "$D" =~ ^[0-9]{8}$ ]] || rp_die "no release-YYYYMMDD/ directory in the listing"
		rp_check "newest release in the listing: release-$D (a recorded choice, not proof of freshness)"
	else
		D="$UBUNTU_RELEASE"
		RP_STEP=R2
		rp_log "R2 skipped: UBUNTU_RELEASE=$D given"
	fi
	rp_meta META_UBUNTU_RELEASE "$D"
	rb="$RP_UBUNTU_BASE/release-$D"
	rp_get R3 SHA256SUMS "$rb/SHA256SUMS" cloud-images.ubuntu.com ""
	sums="$RP_FILE"
	rp_get R4 SHA256SUMS.gpg "$rb/SHA256SUMS.gpg" cloud-images.ubuntu.com ""
	rp_gpgv "$RP_RUN_DIR/R1-ubuntu-keyring.gpg" "$RP_UBUNTU_FPR" "$RP_FILE" "$sums"
	rp_check "SHA256SUMS signed by primary key $RP_PRIMARY (signing key $RP_SIGNER)"
	man="${RP_IMG%.img}.manifest"
	img_sha="$(rp_line_hash "$sums" "$RP_IMG")"
	man_sha="$(rp_line_hash "$sums" "$man")"
	rp_check "signed list has exactly one line each for $RP_IMG and $man"
	rp_get R5 "$man" "$rb/$man" cloud-images.ubuntu.com ""
	[[ "$(rp_sha "$RP_FILE")" == "$man_sha" ]] || rp_die ".manifest SHA-256 differs from its signed line"
	kernel="$(rp_one_match "$RP_FILE" '^linux-image-([0-9]+\.[0-9]+\.[0-9]+-[0-9]+-generic)[[:space:]]' "kernel package in the .manifest")"
	rp_check ".manifest matches its signed line; one kernel package: $kernel"
	rp_meta OBS_IMAGE_URL "$rb/$RP_IMG"
	rp_meta OBS_IMAGE_SHA256 "$img_sha"
	rp_meta OBS_KERNEL "$kernel"
	rp_prov OBS_IMAGE_URL "$rb/$RP_IMG" "R2 listing (choice)" "release directory recorded" "recorded choice (Q3)"
	rp_prov OBS_IMAGE_SHA256 "$img_sha" "R3 SHA256SUMS" "line of the list signed by the Ubuntu key (R4)" "signature by the expected key"
	rp_prov OBS_KERNEL "$kernel" "R5 .manifest" "manifest hash equals its signed line" "hash binding to the signed list"
}

# ---- G3a: Kubernetes apt (R6-R10)

release_entry() { # RELEASE NAME: "hash size" of NAME in the SHA256 section, exactly once
	local out
	out="$(awk -v n="$2" '/^SHA256:/ {s = 1; next} /^[^ ]/ {s = 0} s && NF == 3 && $3 == n {print $1, $2}' "$1")"
	[[ "$(printf '%s' "$out" | grep -c .)" == 1 && "$out" =~ ^[0-9a-f]{64}\ [0-9]+$ ]] || return 1
	echo "$out"
}

# packages_arm64 PACKAGES: "name<TAB>version<TAB>filename<TAB>sha256<TAB>size<TAB>depends"
# per arm64 stanza (deb822: continuation lines, starting with a space or a
# tab, are joined to their field). "depends" holds Pre-Depends and Depends.
packages_arm64() {
	awk 'BEGIN { RS = ""; FS = "\n" }
		{ delete f; k = ""
		  for (i = 1; i <= NF; i++) {
			line = $i
			if (line ~ /^[ \t]/) { if (k != "") { sub(/^[ \t]+/, " ", line); f[k] = f[k] line }; continue }
			c = index(line, ":"); if (c < 2) { k = ""; continue }
			k = substr(line, 1, c - 1); v = substr(line, c + 1); sub(/^[ \t]+/, "", v); f[k] = v }
		  d = f["Pre-Depends"]; if (d != "" && f["Depends"] != "") d = d ", "; d = d f["Depends"]
		  gsub(/\t/, " ", d)
		  if (f["Architecture"] == "arm64") print f["Package"] "\t" f["Version"] "\t" f["Filename"] "\t" f["SHA256"] "\t" f["Size"] "\t" d }' "$1"
}

# Debian version comparison (deb-version(7), the dpkg algorithm) for
# versions without an epoch: upstream and revision split at the last "-";
# non-digit runs compare character by character with "~" before the end of
# the string, the end before letters, letters before other characters;
# digit runs compare as numbers.
RP_DEBVER_RE='^[0-9][A-Za-z0-9.+~]*(-[A-Za-z0-9.+~]+)?$'
_deb_w() { # weight of one character (empty = end of string)
	local c="$1"
	if [[ -z "$c" ]]; then echo 0
	elif [[ "$c" == "~" ]]; then echo -1
	elif [[ "$c" == [A-Za-z] ]]; then printf '%d' "'$c"
	else echo $(($(printf '%d' "'$c") + 256)); fi
}
_deb_cmp_part() { # A B: prints -1, 0 or 1
	local a="$1" b="$2" na nb da db i wa wb
	while [[ -n "$a" || -n "$b" ]]; do
		na="${a%%[0-9]*}" nb="${b%%[0-9]*}"
		a="${a#"$na"}" b="${b#"$nb"}"
		for ((i = 0; i < ${#na} || i < ${#nb}; i++)); do
			wa="$(_deb_w "${na:i:1}")" wb="$(_deb_w "${nb:i:1}")"
			((wa < wb)) && { echo -1; return; }
			((wa > wb)) && { echo 1; return; }
		done
		da="${a%%[!0-9]*}" db="${b%%[!0-9]*}"
		a="${a#"$da"}" b="${b#"$db"}"
		da="${da#"${da%%[!0]*}"}" db="${db#"${db%%[!0]*}"}"
		if ((${#da} != ${#db})); then ((${#da} < ${#db})) && echo -1 || echo 1; return; fi
		[[ "$da" < "$db" ]] && { echo -1; return; }
		[[ "$da" > "$db" ]] && { echo 1; return; }
	done
	echo 0
}
deb_vercmp() { # A B: prints -1, 0 or 1; fails on a version it cannot evaluate
	local a="$1" b="$2" ua ub ra="" rb="" r
	[[ "$a" =~ $RP_DEBVER_RE && "$b" =~ $RP_DEBVER_RE ]] || return 1
	ua="$a" ub="$b"
	if [[ "$a" == *-* ]]; then ua="${a%-*}" ra="${a##*-}"; fi
	if [[ "$b" == *-* ]]; then ub="${b%-*}" rb="${b##*-}"; fi
	r="$(_deb_cmp_part "$ua" "$ub")"
	[[ "$r" == 0 ]] && r="$(_deb_cmp_part "$ra" "$rb")"
	echo "$r"
}

# rp_pkg_pin NAME: the version selected for a pinned package (OBS_PKG_*).
rp_pkg_pin() { local k; k="OBS_PKG_$(echo "$1" | tr 'a-z-' 'A-Z_')"; printf '%s' "${!k}"; }

# ver_ok VERSION OP WANT: the Debian relation (<<, <=, =, >=, >>).
ver_ok() {
	local r
	r="$(deb_vercmp "$1" "$3")" || return 2
	case "$2" in
		"<<") [[ "$r" == -1 ]] ;;
		"<=") [[ "$r" != 1 ]] ;;
		"=") [[ "$r" == 0 ]] ;;
		">=") [[ "$r" != -1 ]] ;;
		">>") [[ "$r" == 1 ]] ;;
		*) return 2 ;;
	esac
}

# apt_rels DEPENDS: appends each relation of a stanza to the caller's
# "clean" array in normal form; refuses syntax outside the evaluated forms
# and same-repo dependencies that are not pinned keys (uses the caller's
# rel_re and repo_pkgs).
apt_rels() {
	local -a rels=()
	local dep name want
	IFS=',' read -r -a rels <<<"$1"
	for dep in "${rels[@]}"; do
		dep="$(echo "$dep" | sed -E 's/^ +//; s/ +$//; s/ +/ /g; s/\( +/(/; s/ +\)/)/; s/^([^ (]+)\(/\1 (/; s/\((<<|<=|=|>=|>>)([^ ])/(\1 \2/')"
		[[ -n "$dep" ]] || continue
		[[ "$dep" =~ $rel_re ]] || rp_die "unsupported dependency syntax: $dep"
		name="${BASH_REMATCH[1]}" want="${BASH_REMATCH[4]}"
		[[ -z "$want" || "$want" =~ $RP_DEBVER_RE ]] || rp_die "unsupported version in dependency: $dep"
		clean+=("$dep")
		[[ "$repo_pkgs" == *" $name "* ]] || continue
		[[ " $RP_PKG_KEYS " == *" $name "* ]] || rp_die "unexpected same-repo dependency: $name"
	done
}

g3a_apt() {
	local kfpr ksha entry pkgs recs k n line deps dups dep name op want cand v ok c key fname psha psize members member inv
	# The only relation forms evaluated: "name" and "name (OP version)".
	# Anything else (alternatives, architecture qualifiers, profiles, the
	# obsolete < and > operators, epochs) stops the run.
	local rel_re='^([a-z0-9][a-z0-9+.-]+)( \((<<|<=|=|>=|>>) ([^ )]+)\))?$'
	rp_get R6 Release.key "$RP_APT/Release.key" pkgs.k8s.io "$RP_APT_REDIRECT"
	rp_key_inspect "$RP_FILE"
	kfpr="$RP_KEY_FPR" ksha="$(rp_sha "$RP_FILE")"
	if [[ -n "$K8S_KEY_SHA256" && "$ksha" != "$K8S_KEY_SHA256" ]]; then
		rp_die "Release.key SHA-256 $ksha differs from K8S_KEY_SHA256 (the key changed after first use)"
	fi
	rp_keyring "$RP_FILE" "$RP_RUN_DIR/R6-k8s-keyring.gpg"
	rp_check "Kubernetes apt key: one primary key $kfpr, SHA-256 $ksha (trust on first use over HTTPS)"
	rp_meta OBS_K8S_VERSION "$RP_K8S_VERSION"
	rp_meta OBS_K8S_APT_REPO "$RP_APT/"
	rp_meta OBS_K8S_APT_KEY_URL "$RP_APT/Release.key"
	rp_meta OBS_K8S_APT_KEY_SHA256 "$ksha"
	rp_meta META_K8S_KEY_FPR "$kfpr"
	rp_prov OBS_K8S_APT_KEY_SHA256 "$ksha" "R6 pkgs.k8s.io" "one primary key, fingerprint $kfpr" "trust on first use over HTTPS (Q6)"

	rp_get R7 InRelease "$RP_APT/InRelease" pkgs.k8s.io "$RP_APT_REDIRECT"
	rp_gpgv "$RP_RUN_DIR/R6-k8s-keyring.gpg" "$kfpr" "$RP_FILE" --output "$RP_RUN_DIR/R7-Release"
	rp_check "InRelease signed by the first-use key $RP_PRIMARY"

	RP_STEP=R8
	if entry="$(release_entry "$RP_RUN_DIR/R7-Release" Packages)"; then
		rp_get R8 Packages "$RP_APT/Packages" pkgs.k8s.io "$RP_APT_REDIRECT"
		pkgs="$RP_FILE"
		[[ "$(rp_sha "$pkgs") $(wc -c <"$pkgs" | tr -d ' ')" == "$entry" ]] || rp_die "Packages hash or size differs from InRelease"
	elif entry="$(release_entry "$RP_RUN_DIR/R7-Release" Packages.gz)"; then
		rp_get R8 Packages.gz "$RP_APT/Packages.gz" pkgs.k8s.io "$RP_APT_REDIRECT"
		[[ "$(rp_sha "$RP_FILE") $(wc -c <"$RP_FILE" | tr -d ' ')" == "$entry" ]] || rp_die "Packages.gz hash or size differs from InRelease"
		gunzip -c "$RP_FILE" >"$RP_RUN_DIR/R8-Packages" || rp_die "Packages.gz does not decompress"
		pkgs="$RP_RUN_DIR/R8-Packages"
	else
		rp_die "InRelease lists neither Packages nor Packages.gz exactly once"
	fi
	rp_check "package index matches its InRelease entry"

	RP_STEP=R9
	recs="$RP_TMP/arm64.tsv"
	packages_arm64 "$pkgs" >"$recs"
	! awk -F'\t' '$2 ~ /:/' "$recs" | grep -q . || rp_die "epoch versions are not supported by this resolver"
	awk -F'\t' '{print $2}' "$recs" | while IFS= read -r v; do [[ "$v" =~ $RP_DEBVER_RE ]] || exit 1; done ||
		rp_die "an arm64 version cannot be compared by this resolver"
	# H7: one arm64 stanza per package and version. Candidates below are
	# deduplicated and the kubernetes-cni stanza is taken by version, so a
	# second stanza with the same version (another Filename or SHA256) would
	# otherwise be merged or chosen silently. The pipeline status is checked
	# on its own: a failed pipeline with no output is not "no duplicates".
	for k in $RP_PKG_KEYS; do
		dups="$(awk -F'\t' -v k="$k" '$1 == k {print $2}' "$recs" | LC_ALL=C sort | uniq -d)" ||
			rp_die "$k: cannot check the arm64 stanzas for duplicate versions"
		[[ -z "$dups" ]] || rp_die "$k: the same arm64 version appears in more than one stanza"
	done
	deps=""
	for k in kubeadm kubelet kubectl; do
		n="$(awk -F'\t' -v k="$k" -v w="$RP_K8S_VERSION-" '$1 == k && index($2, w) == 1' "$recs" | grep -c . || true)"
		[[ "$n" == 1 ]] || rp_die "$k: $n arm64 versions $RP_K8S_VERSION-*, expected exactly 1"
		line="$(awk -F'\t' -v k="$k" -v w="$RP_K8S_VERSION-" '$1 == k && index($2, w) == 1' "$recs")"
		v="$(printf '%s' "$line" | cut -f2)"
		rp_meta "OBS_PKG_$(echo "$k" | tr 'a-z-' 'A-Z_')" "$v"
		rp_prov "OBS_PKG_$(echo "$k" | tr 'a-z-' 'A-Z_')" "$v" "R8 Packages" "only arm64 $RP_K8S_VERSION revision" "hash binding to the signed index (TOFU root)"
		deps+="$(printf '%s' "$line" | cut -f6),"
	done
	# same-repo dependencies must all be pinned keys
	local repo_pkgs
	repo_pkgs=" $(grep '^Package: ' "$pkgs" | cut -c10- | sort -u | xargs) "
	local -a clean=()
	apt_rels "$deps"
	for c in cri-tools kubernetes-cni; do
		ok=""
		while IFS= read -r cand; do
			[[ -n "$cand" ]] || continue
			local sat=yes
			for dep in "${clean[@]}"; do
				[[ "$dep" =~ $rel_re && "${BASH_REMATCH[1]}" == "$c" && -n "${BASH_REMATCH[3]}" ]] || continue
				op="${BASH_REMATCH[3]}" want="${BASH_REMATCH[4]}"
				local vr=0
				ver_ok "$cand" "$op" "$want" || vr=$?
				((vr != 2)) || rp_die "cannot compare $c $cand with ($op $want)"
				((vr == 0)) || sat=""
			done
			[[ -n "$sat" ]] && ok+="$cand "
		done < <(awk -F'\t' -v k="$c" '$1 == k {print $2}' "$recs" | sort -u)
		if [[ "$c" == cri-tools ]]; then
			# Lab rule (amendment A2): no package in the index needs to declare
			# cri-tools, so the lab pins it explicitly and keeps only the
			# versions in the Kubernetes minor series (1.37.*). The declared
			# relations above still apply to every candidate.
			local series="${RP_K8S_VERSION%.*}" inser=""
			for cand in $ok; do [[ "$cand" == "$series".* ]] && inser+="$cand "; done
			n="$(echo "$inser" | wc -w | tr -d ' ')"
			[[ "$n" == 1 ]] || rp_die "$c: $n arm64 versions in the Kubernetes minor series $series satisfy the dependencies, expected exactly 1"
			v="${inser% }"
			rp_meta "OBS_PKG_CRI_TOOLS" "$v"
			rp_prov "OBS_PKG_CRI_TOOLS" "$v" "R8 Packages" "only arm64 version in the Kubernetes minor series $series (lab rule, amendment A2) satisfying every declared dependency" "hash binding to the signed index (TOFU root)"
			continue
		fi
		n="$(echo "$ok" | wc -w | tr -d ' ')"
		[[ "$n" == 1 ]] || rp_die "$c: $n arm64 versions satisfy the dependencies, expected exactly 1"
		v="${ok% }"
		rp_meta "OBS_PKG_$(echo "$c" | tr 'a-z-' 'A-Z_')" "$v"
		rp_prov "OBS_PKG_$(echo "$c" | tr 'a-z-' 'A-Z_')" "$v" "R8 Packages" "only arm64 version satisfying the kubeadm/kubelet/kubectl dependencies" "hash binding to the signed index (TOFU root)"
	done
	# Final check: every relation between pinned packages, from all five
	# selected stanzas, holds for the selected versions.
	for c in cri-tools kubernetes-cni; do
		v="$(rp_pkg_pin "$c")"
		apt_rels "$(awk -F'\t' -v k="$c" -v v="$v" '$1 == k && $2 == v {print $6; exit}' "$recs")"
	done
	for dep in "${clean[@]}"; do
		[[ "$dep" =~ $rel_re && -n "${BASH_REMATCH[3]}" && " $RP_PKG_KEYS " == *" ${BASH_REMATCH[1]} "* ]] || continue
		name="${BASH_REMATCH[1]}" op="${BASH_REMATCH[3]}" want="${BASH_REMATCH[4]}"
		v="$(rp_pkg_pin "$name")"
		local vr=0
		ver_ok "$v" "$op" "$want" || vr=$?
		((vr != 2)) || rp_die "cannot compare $name $v with ($op $want)"
		((vr == 0)) || rp_die "pinned $name $v breaks the dependency $dep"
	done
	# Amendment A4: the SHA-256 of each selected package file. Its URL is not a
	# pin, so the index must name the file exactly as lab_input_url derives it.
	# kubernetes-cni is last: R10 below uses its values.
	for k in kubeadm kubelet kubectl cri-tools kubernetes-cni; do
		v="$(rp_pkg_pin "$k")" key="OBS_PKG_$(echo "$k" | tr 'a-z-' 'A-Z_')"
		line="$(awk -F'\t' -v k="$k" -v v="$v" '$1 == k && $2 == v' "$recs")"
		fname="$(printf '%s' "$line" | cut -f3)" psha="$(printf '%s' "$line" | cut -f4)" psize="$(printf '%s' "$line" | cut -f5)"
		[[ "$psha" =~ ^[0-9a-f]{64}$ && "$psize" =~ ^[0-9]+$ ]] || rp_die "$k stanza has a malformed SHA256 or Size"
		[[ "$RP_APT/$fname" == "$(lab_input_url "$key")" ]] || rp_die "$k: Filename is not arm64/${k}_${v}_arm64.deb"
		rp_meta "${key}_SHA256" "$psha"
		rp_prov "${key}_SHA256" "$psha" "R8 Packages" "SHA256 of the arm64 stanza $k $v" "hash binding to the signed index (TOFU root)"
	done
	((psize <= RP_CNI_MAX_SIZE)) || rp_die "kubernetes-cni Size $psize is above 100 MB"
	rp_check "arm64: kubeadm, kubelet, kubectl $OBS_PKG_KUBEADM; cri-tools $OBS_PKG_CRI_TOOLS; kubernetes-cni $OBS_PKG_KUBERNETES_CNI; same-repo dependencies all pinned and satisfied by the pins"

	rp_get R10 kubernetes-cni.deb "$RP_APT/$fname" pkgs.k8s.io "$RP_APT_REDIRECT"
	[[ "$(rp_sha "$RP_FILE")" == "$psha" ]] || rp_die "kubernetes-cni .deb SHA-256 differs from Packages"
	members="$(ar t "$RP_FILE" 2>/dev/null)" || rp_die "kubernetes-cni .deb is not an ar archive"
	n="$(printf '%s\n' "$members" | grep -cE '^data\.tar\.(gz|xz|zst)$' || true)"
	[[ "$n" == 1 ]] || rp_die "kubernetes-cni .deb has $n data members, expected one data.tar.gz, .xz or .zst"
	member="$(printf '%s\n' "$members" | grep -E '^data\.tar\.(gz|xz|zst)$')"
	inv="$RP_RUN_DIR/R10-cni-inventory.txt"
	case "$member" in
		*.zst)
			command -v zstd >/dev/null 2>&1 || rp_die "data.tar.zst needs zstd, which is not installed"
			(set -o pipefail; ar p "$RP_FILE" "$member" | zstd -dc | tar -tf -) >"$RP_TMP/list" || rp_die "cannot list $member"
			;;
		*) (set -o pipefail; ar p "$RP_FILE" "$member" | tar -tf -) >"$RP_TMP/list" || rp_die "cannot list $member" ;;
	esac
	{ grep -E '^(\./)?opt/cni/bin/[^/]+$' "$RP_TMP/list" || true; } | sed -E 's#^(\./)?opt/cni/bin/##' | LC_ALL=C sort -u >"$inv"
	[[ -s "$inv" ]] || rp_die "kubernetes-cni installs nothing in /opt/cni/bin"
	rp_check "kubernetes-cni .deb matches Packages; $member lists $(wc -l <"$inv" | tr -d ' ') files in /opt/cni/bin: $(xargs <"$inv")"
}

# ---- G3a: containerd and runc (R11-R20)

g3a_runtime() {
	local rel tgz tgz_api sum_api cc unit_url runc_ver r cr rarm rasc rsum
	tgz="containerd-$RP_CONTAINERD_VERSION-linux-arm64.tar.gz"
	rp_gh_release R11 containerd/containerd "v$RP_CONTAINERD_VERSION"
	rel="$RP_FILE"
	tgz_api="$(rp_gh_digest "$rel" "$tgz")"
	sum_api="$(rp_gh_digest "$rel" "$tgz.sha256sum")"
	rp_gh_commit R12 containerd/containerd "v$RP_CONTAINERD_VERSION"
	cc="$RP_COMMIT"
	rp_get R13 "$tgz.sha256sum" "https://github.com/containerd/containerd/releases/download/v$RP_CONTAINERD_VERSION/$tgz.sha256sum" github.com "$RP_GH_ASSET_HOSTS"
	[[ "$(rp_sha "$RP_FILE")" == "$sum_api" ]] || rp_die "$tgz.sha256sum differs from its API digest"
	[[ "$(rp_line_hash "$RP_FILE" "$tgz")" == "$tgz_api" ]] || rp_die "$tgz checksum line differs from the API digest"
	rp_check "containerd: .sha256sum equals its API digest; tarball line equals the tarball API digest"
	rp_meta OBS_CONTAINERD_VERSION "$RP_CONTAINERD_VERSION"
	rp_meta OBS_CONTAINERD_URL "https://github.com/containerd/containerd/releases/download/v$RP_CONTAINERD_VERSION/$tgz"
	rp_meta OBS_CONTAINERD_SHA256 "$tgz_api"
	rp_prov OBS_CONTAINERD_SHA256 "$tgz_api" "R11 API digest, R13 .sha256sum" "both equal" "same-origin checksum"

	unit_url="https://raw.githubusercontent.com/containerd/containerd/$cc/containerd.service"
	rp_raw R14 containerd.service containerd/containerd "$cc" containerd.service
	rp_meta OBS_CONTAINERD_UNIT_URL "$unit_url"
	rp_meta OBS_CONTAINERD_UNIT_SHA256 "$(rp_sha "$RP_FILE")"
	rp_check "containerd.service at commit $cc recorded (no upstream checksum exists)"
	rp_prov OBS_CONTAINERD_UNIT_SHA256 "$OBS_CONTAINERD_UNIT_SHA256" "R14 raw at $cc" "hash recorded on first use" "digest of a pinned commit over HTTPS"

	rp_raw R15 runc-version containerd/containerd "$cc" script/setup/runc-version
	[[ "$(grep -c . "$RP_FILE" || true)" == 1 ]] || rp_die "runc-version is not one line"
	runc_ver="$(rp_one_match "$RP_FILE" '^v([0-9]+\.[0-9]+\.[0-9]+)[[:space:]]*$' "runc version")"
	r="v$runc_ver"
	rp_check "containerd $cc names runc $r"

	rp_gh_release R16 opencontainers/runc "$r"
	rel="$RP_FILE"
	rarm="$(rp_gh_digest "$rel" runc.arm64)" rasc="$(rp_gh_digest "$rel" runc.arm64.asc)" rsum="$(rp_gh_digest "$rel" runc.sha256sum)"
	rp_gh_commit R17 opencontainers/runc "$r"
	cr="$RP_COMMIT"
	rp_raw R18 runc.keyring opencontainers/runc "$cr" runc.keyring
	rp_keyring "$RP_FILE" "$RP_RUN_DIR/R18-runc-keyring.gpg"
	rp_check "runc keyring at $cr: primary keys $RP_KEYRING_FPRS"
	rp_meta META_RUNC_KEYRING_FPRS "${RP_KEYRING_FPRS//,/+}"
	rp_get R19 runc.sha256sum "https://github.com/opencontainers/runc/releases/download/$r/runc.sha256sum" github.com "$RP_GH_ASSET_HOSTS"
	[[ "$(rp_sha "$RP_FILE")" == "$rsum" ]] || rp_die "runc.sha256sum differs from its API digest"
	[[ "$(rp_line_hash "$RP_FILE" runc.arm64)" == "$rarm" ]] || rp_die "runc.arm64 checksum line differs from the API digest"
	rp_get R20 runc.arm64.asc "https://github.com/opencontainers/runc/releases/download/$r/runc.arm64.asc" github.com "$RP_GH_ASSET_HOSTS"
	[[ "$(rp_sha "$RP_FILE")" == "$rasc" ]] || rp_die "runc.arm64.asc differs from its API digest"
	rp_check "runc: runc.sha256sum and runc.arm64.asc equal their API digests; runc.arm64 line equals its API digest"
	rp_meta OBS_RUNC_VERSION "$runc_ver"
	rp_meta OBS_RUNC_URL "https://github.com/opencontainers/runc/releases/download/$r/runc.arm64"
	rp_meta OBS_RUNC_SHA256 "$rarm"
	rp_prov OBS_RUNC_SHA256 "$rarm" "R16 API digest, R19 runc.sha256sum; signature in G3b" "both equal" "same-origin checksum; same-origin keyring"
	RP_CC="$cc"
}

# ---- G3a: Kubernetes source and agnhost version (R21-R24a; amendment A3:
# the agnhost behaviour is not read from source, AC-001-16 runs the image)

g3a_k8s_source() {
	local ck f a ver
	rp_gh_commit R21 kubernetes/kubernetes "v$RP_K8S_VERSION"
	ck="$RP_COMMIT"
	rp_raw R22 constants.go kubernetes/kubernetes "$ck" cmd/kubeadm/app/constants/constants.go
	RP_ETCD="$(rp_one_match "$RP_FILE" '^[[:space:]]*DefaultEtcdVersion[[:space:]]*=[[:space:]]*"([0-9]+\.[0-9]+\.[0-9]+-[0-9]+)"' "etcd version")"
	RP_PAUSE="$(rp_one_match "$RP_FILE" '^[[:space:]]*PauseVersion[[:space:]]*=[[:space:]]*"([0-9]+\.[0-9]+(\.[0-9]+)?)"' "pause version")"
	RP_COREDNS="$(rp_one_match "$RP_FILE" '^[[:space:]]*CoreDNSVersion[[:space:]]*=[[:space:]]*"(v[0-9]+\.[0-9]+\.[0-9]+)"' "CoreDNS version")"
	rp_check "kubeadm constants at $ck: etcd $RP_ETCD, pause $RP_PAUSE, CoreDNS $RP_COREDNS"
	rp_raw R23 manifest.go kubernetes/kubernetes "$ck" test/utils/image/manifest.go
	f="$RP_FILE"
	[[ "$(rp_count_re "$f" 'PromoterE2eRegistry:[[:space:]]*"registry\.k8s\.io/e2e-test-images"')" == 1 ]] ||
		rp_die "agnhost contract: e2e registry registry.k8s.io/e2e-test-images not declared exactly once"
	a="$(rp_one_match "$f" '^[[:space:]]*configs\[Agnhost\][[:space:]]*=[[:space:]]*Config\{list\.PromoterE2eRegistry,[[:space:]]*"agnhost",[[:space:]]*"([0-9]+\.[0-9]+(\.[0-9]+)?)"\}' "agnhost entry")"
	RP_AGNHOST="$a"
	rp_raw R24a VERSION kubernetes/kubernetes "$ck" test/images/agnhost/VERSION
	ver="$(tr -d ' \n\r' <"$RP_FILE")"
	[[ "$ver" == "$a" ]] || rp_die "agnhost contract: VERSION is $ver, not $a"
	rp_check "agnhost $a at $ck: e2e manifest entry and VERSION agree (behaviour is checked at runtime in AC-001-16, amendment A3)"
}

# ---- G3a: flannel and the CNI coverage (R26-R30)

# init_cni_command FILE: first line, the number of initContainers list
# items named install-cni-plugin; when it is exactly one, a second line
# "ambiguous" if that item has command or args more than once or with an
# inline value (a flow list, a scalar), otherwise its command entries
# followed by its args entries (execution order), one per line. Keys of an item are read in any order (the upstream manifest sorts
# them: args, command, image, name, volumeMounts); a list item may sit at
# the indentation of its parent key. Only block lists are read.
init_cni_command() {
	awk '
		function ind(s) { match(s, /^ */); return RLENGTH }
		function unq(v) { sub(/[ ]+$/, "", v); gsub(/^["\047]|["\047]$/, "", v); return v }
		function flush() {
			if (item && nm == "install-cni-plugin") { found++; words = cmd args; amb = (kc > 1 || ka > 1 || inl) }
			item = 0; nm = ""; cmd = ""; args = ""; cur = ""; kc = 0; ka = 0; inl = 0
		}
		/^[ ]*(#.*)?$/ { next }
		{ line = $0; i = ind(line); dash = (line ~ /^[ ]*- /) }
		ic && ii < 0 { if (!dash) { ic = 0 } else { ii = i } }
		ic && ((dash && i < ii) || (!dash && i <= ki)) { flush(); ic = 0 }
		!ic { if (line ~ /^[ ]*initContainers:[ ]*$/) { ic = 1; ki = i; ii = -1 } ; next }
		dash && i == ii { flush(); item = 1; line = substr(line, 1, i) "  " substr(line, i + 3) }
		ind(line) == ii + 2 && line ~ /^[ ]*[A-Za-z]+:/ {
			key = line; sub(/^[ ]*/, "", key); sub(/:.*/, "", key)
			v = line; sub(/^[ ]*[A-Za-z]+:[ ]*/, "", v); v = unq(v)
			cur = ""
			if (key == "command") kc++
			if (key == "args") ka++
			if (key == "name") nm = v
			else if ((key == "command" || key == "args") && v != "") inl = 1
			else if (key == "command" || key == "args") cur = key
			next
		}
		cur != "" && ind(line) >= ii + 2 && line ~ /^[ ]*- / {
			v = line; sub(/^[ ]*- /, "", v); v = unq(v)
			if (cur == "command") cmd = cmd v "\n"; else args = args v "\n"
			next
		}
		ind(line) <= ii + 2 { cur = "" }
		END {
			if (ic) flush()
			print found + 0
			if (found == 1 && amb) print "ambiguous"
			else if (found == 1) printf "%s", words
		}
	' "$1"
}

# cni_bin_dir CODE DQ: containerd's default CNI binary directory, read from
# config_unix.go as rp_go_code gives it (CODE: literals emptied, for the
# structure; DQ: interpreted strings kept, for the values; same line numbers).
# Prints "<path><TAB><source>" or "ERR: <reason>". The NetworkPluginBinDir(s)
# field must appear once in code, as a direct field of the single
# "CniConfig: CniConfig{" initializer, with a value that is either a string
# literal (NetworkPluginBinDir: "/p", NetworkPluginBinDirs: []string{"/p"}) or a call without arguments to a function
# of the same file, defined once as "func NAME() []string {" whose only
# statement is return []string{"/p"}. One path only; anything else (another
# expression, several paths, a function with arguments or several
# statements) is ambiguous.
cni_bin_dir() {
	local code="$1" dq="$2" at line fn hdr body
	at="$(awk '
		/^[ \t]*CniConfig:[ \t]*CniConfig\{[ \t]*$/ { starts++; if (starts == 1) { depth = 1; next } }
		/^[ \t]*NetworkPluginBinDirs?:/ { nall++; if (depth == 1) { nin++; ln = NR } }
		depth > 0 { o = gsub(/\{/, "{"); c = gsub(/\}/, "}"); depth += o - c }
		END { if (starts == 1 && nall == 1 && nin == 1) print ln; else printf "ERR: NetworkPluginBinDir(s) on %d code lines, %d of them direct fields of %d CniConfig initializers (expected 1, 1, 1)\n", nall, nin, starts }' "$code")"
	[[ "$at" != ERR:* ]] || { echo "$at"; return 0; }
	line="$(sed -n "${at}p" "$dq")"
	if [[ "$line" =~ ^[[:space:]]*NetworkPluginBinDir:[[:space:]]*\"(/[^\"]*)\",?[[:space:]]*$ ||
		"$line" =~ ^[[:space:]]*NetworkPluginBinDirs:[[:space:]]*\[\]string\{\"(/[^\"]*)\"\},?[[:space:]]*$ ]]; then
		printf '%s\t%s\n' "${BASH_REMATCH[1]}" "string literal in the CniConfig initializer"
		return 0
	fi
	[[ "$line" =~ ^[[:space:]]*NetworkPluginBinDirs:[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)\(\),?[[:space:]]*$ ]] ||
		{ echo "ERR: NetworkPluginBinDir(s) is neither a string literal nor a call without arguments"; return 0; }
	fn="${BASH_REMATCH[1]}"
	hdr="$(awk -v fn="$fn" '$0 ~ ("^func[ \t]+" fn "\\(\\)[ \t]*\\[\\][ \t]*string[ \t]*\\{[ \t]*$") { n++; ln = NR } END { if (n == 1) print ln; else print "ERR:" n + 0 }' "$code")"
	[[ "$hdr" != ERR:* ]] || { echo "ERR: function $fn() []string defined ${hdr#ERR:} times in config_unix.go code, expected once"; return 0; }
	body="$(awk -v h="$hdr" 'NR > h && /^\}[ \t]*$/ { exit } NR > h && NF { print }' "$dq")"
	# Anchored on the whole body: a second statement never matches.
	[[ "$body" =~ ^[[:space:]]*return[[:space:]]+\[\]string\{\"(/[^\"]*)\"\}[[:space:]]*$ ]] ||
		{ echo "ERR: function $fn() is not a single return []string{\"<one path>\"}"; return 0; }
	printf '%s\t%s\n' "${BASH_REMATCH[1]}" "returned by $fn() in config_unix.go"
}

g3a_flannel() {
	local F rel mdig f net images img_f img_p P conf types dtype itype dsrc isrc cp words ndst n
	# Amendment A3: the version and the manifest's published digest come from
	# one approved observation; R26 requests that tag and stops if the API
	# now publishes another digest.
	rp_gh_release R26 flannel-io/flannel "$FLANNEL_VERSION"
	F="$RP_TAG" rel="$RP_FILE"
	[[ "$F" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || rp_die "flannel release tag $F is not vX.Y.Z"
	mdig="$(rp_gh_digest "$rel" kube-flannel.yml)"
	[[ "$mdig" == "$FLANNEL_MANIFEST_SHA256" ]] ||
		rp_die "kube-flannel.yml API digest $mdig differs from FLANNEL_MANIFEST_SHA256 $FLANNEL_MANIFEST_SHA256 (the approved observation)"
	rp_get R26b kube-flannel.yml "https://github.com/flannel-io/flannel/releases/download/$F/kube-flannel.yml" github.com "$RP_GH_ASSET_HOSTS"
	f="$RP_FILE"
	[[ "$(rp_sha "$f")" == "$mdig" ]] || rp_die "kube-flannel.yml differs from its API digest"
	net="$(rp_one_match "$f" '"Network":[[:space:]]*"([0-9./]+)"' "flannel Network")"
	[[ "$net" == "$OBS_POD_CIDR" ]] || rp_die "flannel Network $net differs from OBS_POD_CIDR $OBS_POD_CIDR"
	images="$(sed -nE 's/^[[:space:]]*(- )?image:[[:space:]]*["'\'']?([^"'\''[:space:]]+)["'\'']?[[:space:]]*$/\2/p' "$f" | sort -u)"
	[[ "$(printf '%s\n' "$images" | grep -c .)" == 2 ]] || rp_die "flannel manifest has $(printf '%s\n' "$images" | grep -c .) image references, expected 2"
	img_f="$(printf '%s\n' "$images" | grep -E '^ghcr\.io/flannel-io/flannel:' || true)"
	img_p="$(printf '%s\n' "$images" | grep -E '^ghcr\.io/flannel-io/flannel-cni-plugin:' || true)"
	[[ -n "$img_f" && -n "$img_p" ]] || rp_die "flannel image outside ghcr.io/flannel-io (D-REG)"
	[[ "${img_f#*:}" == "$F" ]] || rp_die "flannel image tag ${img_f#*:} differs from the release $F"
	P="${img_p#*:}"
	[[ "$P" =~ ^v[0-9A-Za-z.+_-]+$ ]] || rp_die "flannel-cni-plugin tag malformed"
	rp_check "kube-flannel.yml $F equals its API digest; Network $net; images $img_f and $img_p"
	rp_meta META_FLANNEL_VERSION "$F"
	rp_meta META_FLANNEL_CNI_TAG "$P"
	rp_meta META_FLANNEL_UPSTREAM_SHA256 "$mdig"

	conf="$RP_RUN_DIR/R26-cni-conf.json"
	awk '
		function ind(s) { match(s, /^ */); return RLENGTH }
		!on && /^[ ]*cni-conf\.json:[ ]*\|[-+]?[ ]*$/ { on = 1; bi = ind($0); next }
		on && NF > 0 && ind($0) <= bi { exit }
		on { print }
	' "$f" >"$conf"
	jq -e '(.plugins | type == "array") and (.plugins | length > 0)' "$conf" >/dev/null 2>&1 || rp_die "cni-conf.json missing or without a plugin chain"
	types="$(jq -r '.plugins[].type' "$conf" | xargs)"
	[[ "$(jq '[.plugins[] | select(.type == "flannel")] | length' "$conf")" == 1 ]] || rp_die "cni-conf.json has no single flannel plugin"
	dtype="$(jq -r '.plugins[] | select(.type == "flannel") | .delegate.type // empty' "$conf")"
	itype="$(jq -r '.plugins[] | select(.type == "flannel") | .delegate.ipam.type // empty' "$conf")"
	dsrc=explicit isrc=explicit
	[[ -n "$dtype" ]] || dsrc=absent
	[[ -n "$itype" ]] || isrc=absent
	# One container named install-cni-plugin in the whole file, and it is an
	# init container; its command then args, word for word: the upstream
	# form only, whatever the order of the keys in the YAML.
	n="$(rp_count_re "$f" '^[ ]*(- )?name:[ ]*["'"'"']?install-cni-plugin["'"'"']?[ ]*$')"
	[[ "$n" == 1 ]] || rp_die "install-cni-plugin named $n times in kube-flannel.yml, expected once"
	words="$(init_cni_command "$f")"
	[[ "${words%%$'\n'*}" == 1 ]] || rp_die "install-cni-plugin is not an item of initContainers"
	words="${words#*$'\n'}"
	[[ "$words" != ambiguous ]] || rp_die "install-cni-plugin init container has command or args more than once or inline (ambiguous)"
	cp="$(printf '%s\n' "$words" | xargs)"
	[[ "$words" == $'cp\n-f\n/flannel\n/opt/cni/bin/flannel' ]] ||
		rp_die "install-cni-plugin init container is not exactly 'cp -f /flannel /opt/cni/bin/flannel': $cp"
	ndst="$(rp_count_re "$f" '/opt/cni/bin/[A-Za-z0-9]')"
	[[ "$ndst" == 1 ]] || rp_die "another container writes into /opt/cni/bin ($ndst references to files there)"
	rp_check "cni-conf.json plugin types: $types; delegate.type ${dtype:-absent} ($dsrc); delegate.ipam.type ${itype:-absent} ($isrc); init container: $cp"

	rp_gh_commit R27 flannel-io/cni-plugin "$P"
	rp_raw R28 flannel_linux.go flannel-io/cni-plugin "$RP_COMMIT" flannel_linux.go
	# Defaults only: each value must be the single statement of the branch
	# flannel takes when the key is missing (G3a run 7: upstream assigns
	# ipam["type"] = "host-local" under if !hasKey(ipam, "type")).
	if [[ -z "$dtype" ]]; then
		dtype="$(rp_go_default "$RP_FILE" n.Delegate)"
		[[ "$dtype" != ERR:* ]] || rp_die "flannel cni-plugin default delegate type: ${dtype#ERR: }"
		dsrc="default at $RP_COMMIT"
	fi
	if [[ -z "$itype" ]]; then
		itype="$(rp_go_default "$RP_FILE" ipam)"
		[[ "$itype" != ERR:* ]] || rp_die "flannel cni-plugin IPAM type: ${itype#ERR: }"
		isrc="default at $RP_COMMIT"
	fi
	rp_check "flannel delegate $dtype ($dsrc); IPAM $itype ($isrc)"

	rp_raw R29a config.go containerd/containerd "$RP_CC" internal/cri/config/config.go
	# The loopback default is read from code only (rp_go_code drops Go
	# comments and the contents of literals; the name inside a literal stops
	# R29 as ambiguous). config.go may hold nothing but the field declaration;
	# config_unix.go either never sets the field (Go zero value false) or sets
	# it once, as a plain true/false field of the CniConfig initializer.
	# Anything else (a string, a second assignment, another struct, a
	# statement) is ambiguous and stops R29.
	local cfg="$RP_FILE" loop bindir bdsrc code nref line why
	code="$RP_TMP/R29a-config.go.code"
	rp_go_code "$cfg" >"$code"
	rp_go_code "$cfg" lit >"$code.lit"
	[[ "$(rp_count_re "$code.lit" 'UseInternalLoopback')" == 0 ]] || rp_die "containerd config.go: UseInternalLoopback inside a string literal (ambiguous default)"
	[[ "$(rp_count_re "$code" '^[[:space:]]*UseInternalLoopback[[:space:]]+bool([[:space:]]|$)')" == 1 ]] || rp_die "containerd UseInternalLoopback field not found exactly once"
	nref="$(rp_count_re "$code" 'UseInternalLoopback')"
	[[ "$nref" == 1 ]] || rp_die "containerd config.go: UseInternalLoopback on $nref code lines, expected only the field declaration (ambiguous default)"
	rp_raw R29b config_unix.go containerd/containerd "$RP_CC" internal/cri/config/config_unix.go
	code="$RP_TMP/R29b-config_unix.go.code"
	rp_go_code "$RP_FILE" >"$code"
	rp_go_code "$RP_FILE" lit >"$code.lit"
	[[ "$(rp_count_re "$code.lit" 'UseInternalLoopback')" == 0 ]] || rp_die "containerd config_unix.go: UseInternalLoopback inside a string literal (ambiguous default)"
	nref="$(rp_count_re "$code" 'UseInternalLoopback')"
	if [[ "$nref" == 0 ]]; then
		loop=binary why="UseInternalLoopback not set in config_unix.go code, Go zero value false"
	else
		[[ "$nref" == 1 ]] || rp_die "containerd config_unix.go: UseInternalLoopback on $nref code lines (ambiguous default)"
		line="$(grep -E 'UseInternalLoopback' "$code")"
		[[ "$line" =~ ^[[:space:]]*UseInternalLoopback:[[:space:]]*(true|false),?[[:space:]]*$ ]] ||
			rp_die "containerd config_unix.go: UseInternalLoopback is not a plain true/false field (ambiguous default)"
		if [[ "${BASH_REMATCH[1]}" == true ]]; then loop=internal; else loop=binary; fi
		[[ "$(awk '
			/^[[:space:]]*CniConfig:[[:space:]]*CniConfig\{[[:space:]]*$/ { starts++; if (starts == 1) { depth = 1; next } }
			depth > 0 {
				if (index($0, "UseInternalLoopback") && depth == 1) found = 1
				o = gsub(/\{/, "{"); c = gsub(/\}/, "}"); depth += o - c
			}
			END { print (starts == 1 && found) ? "yes" : "no" }' "$code")" == yes ]] ||
			rp_die "containerd config_unix.go: UseInternalLoopback is not a direct field of the single CniConfig initializer (ambiguous default)"
		why="UseInternalLoopback: ${BASH_REMATCH[1]} in the CniConfig initializer"
	fi
	rp_go_code "$RP_FILE" dq >"$code.dq"
	bindir="$(cni_bin_dir "$code" "$code.dq")"
	[[ "$bindir" != ERR:* ]] || rp_die "containerd CNI binary directory: ${bindir#ERR: }"
	bdsrc="${bindir#*$'\t'}" bindir="${bindir%%$'\t'*}"
	rp_check "containerd at $RP_CC: loopback $([[ $loop == binary ]] && echo 'from the binary' || echo internal) ($why); CNI binary directory $bindir ($bdsrc)"

	RP_STEP=R30
	local inv="$RP_RUN_DIR/R10-cni-inventory.txt" req="" r
	req="$types $dtype $itype"
	[[ "$loop" == binary ]] && req+=" loopback"
	# shellcheck disable=SC2086 # word splitting of the list on purpose
	req="$(printf '%s\n' $req | sort -u | xargs)"
	for r in $req; do
		[[ "$r" == flannel ]] && continue
		grep -qx -- "$r" "$inv" || rp_die "Q1: required CNI plugin $r is not in kubernetes-cni"
	done
	! grep -qx flannel "$inv" || rp_die "Q1: kubernetes-cni ships flannel; the init container would overwrite a package file"
	[[ "$bindir" == /opt/cni/bin ]] || rp_die "Q1: containerd CNI binary directory $bindir differs from the package directory /opt/cni/bin"
	rp_check "Q1 coverage: required [$req]; all but flannel in kubernetes-cni; flannel not in the package; init container writes only /opt/cni/bin/flannel; containerd directory /opt/cni/bin"
	RP_F="$F" RP_P="$P"
}

# ---- G3a: images (R31-R52)

g3a_images() {
	local id=31 e key rest ns tag
	for e in "APISERVER kube-apiserver v$RP_K8S_VERSION" "CONTROLLER_MANAGER kube-controller-manager v$RP_K8S_VERSION" \
		"SCHEDULER kube-scheduler v$RP_K8S_VERSION" "PROXY kube-proxy v$RP_K8S_VERSION" "ETCD etcd $RP_ETCD" \
		"COREDNS coredns/coredns $RP_COREDNS" "PAUSE pause $RP_PAUSE" "NETTEST e2e-test-images/agnhost $RP_AGNHOST"; do
		key="${e%% *}" rest="${e#* }"
		ns="${rest%% *}" tag="${rest#* }"
		rp_k8s_image "R$id" "R$((id + 1))" "$ns" "$tag"
		rp_meta "OBS_IMG_$key" "registry.k8s.io/$ns@sha256:$RP_INDEX"
		rp_meta "OBS_IMG_${key}_ARM64" "sha256:$RP_ARM64"
		rp_prov "OBS_IMG_$key" "registry.k8s.io/$ns@sha256:$RP_INDEX" "R$id registry.k8s.io/$ns:$tag" "SHA-256 of the exact index body" "digest over HTTPS, first use of the tag (Q2)"
		rp_prov "OBS_IMG_${key}_ARM64" "sha256:$RP_ARM64" "R$((id + 1))" "body SHA-256 equals the index entry" "content address covered by the index digest"
		id=$((id + 2))
	done
	rp_ghcr_image R47 R48 R49 flannel-io/flannel "$RP_F"
	rp_meta OBS_IMG_FLANNEL "ghcr.io/flannel-io/flannel@sha256:$RP_INDEX"
	rp_meta OBS_IMG_FLANNEL_ARM64 "sha256:$RP_ARM64"
	rp_prov OBS_IMG_FLANNEL "ghcr.io/flannel-io/flannel@sha256:$RP_INDEX" "R48 ghcr.io/flannel-io/flannel:$RP_F" "SHA-256 of the exact index body" "digest over HTTPS, first use of the tag (Q2)"
	rp_ghcr_image R50 R51 R52 flannel-io/flannel-cni-plugin "$RP_P"
	rp_meta OBS_IMG_FLANNEL_CNI "ghcr.io/flannel-io/flannel-cni-plugin@sha256:$RP_INDEX"
	rp_meta OBS_IMG_FLANNEL_CNI_ARM64 "sha256:$RP_ARM64"
	rp_prov OBS_IMG_FLANNEL_CNI "ghcr.io/flannel-io/flannel-cni-plugin@sha256:$RP_INDEX" "R51 ghcr.io/flannel-io/flannel-cni-plugin:$RP_P" "SHA-256 of the exact index body" "digest over HTTPS, first use of the tag (Q2)"
}
