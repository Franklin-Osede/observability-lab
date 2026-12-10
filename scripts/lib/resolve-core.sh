#!/usr/bin/env bash
# Helpers for scripts/cluster/resolve-pins.sh (SPEC-001 T10b): evidence and
# staging, requests through lab_fetch, OpenPGP checks, GitHub release and
# tag checks, and the container registry contract. Plan:
# bin/handoff/2026-12-07-t10b-plan-v7.md (git-ignored).
#
# shellcheck disable=SC2034 # result globals (RP_*) are read by the caller
# Needs: scripts/lib/fetch.sh sourced, and RP_RUN_DIR, RP_EV, RP_TMP set by
# the caller. Every failure goes through rp_die, which records the reason;
# the caller's EXIT trap writes the after-state and the result.

RP_IDX_TYPES="application/vnd.oci.image.index.v1+json application/vnd.docker.distribution.manifest.list.v2+json"
RP_MAN_TYPES="application/vnd.oci.image.manifest.v1+json application/vnd.docker.distribution.manifest.v2+json"
RP_ACCEPT_ALL="application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
RP_ACCEPT_MAN="application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
RP_GH_ACCEPT="application/vnd.github+json"
RP_GH_ASSET_HOSTS="release-assets.githubusercontent.com objects.githubusercontent.com"
RP_VALUE_RE='^[A-Za-z0-9._:/@+~-]+$'

RP_STEP="R0" RP_FAIL_REASON="" RP_CHECKS=0 RP_META="" RP_PROV=""

# ---- evidence, failure, staging

rp_log() {
	printf '%s\n' "$*" >>"$RP_EV" || { echo "resolve-pins: cannot write the evidence file" >&2; exit 1; }
	printf '%s\n' "$*"
}

# rp_die REASON: stop the run. Also called inside command substitutions, so
# the reason is kept in a file the EXIT trap reads.
rp_die() {
	RP_FAIL_REASON="$*"
	printf '%s\n' "$*" >"$RP_TMP/reason" 2>/dev/null || true
	exit 1
}

rp_check() {
	RP_CHECKS=$((RP_CHECKS + 1))
	rp_log "  ok: $*"
}

rp_sha() { shasum -a 256 "$1" | awk '{print $1}'; }

rp_rel() { echo "${1#"$LAB_ROOT"/}"; }

# rp_listing DIR: "path size sha256" for every regular file, relative, sorted.
rp_listing() {
	[[ -d "$1" ]] || return 0
	(cd "$1" && find . -type f ! -name '.part.*' | LC_ALL=C sort | while IFS= read -r f; do
		printf '%s %s %s\n' "${f#./}" "$(wc -c <"$f" | tr -d ' ')" "$(shasum -a 256 "$f" | awk '{print $1}')"
	done)
}

# rp_meta KEY VALUE: a value carried from G3a to G3b (metadata.env). OBS_
# keys are pins and must pass the parser's type check now.
rp_meta() {
	local why
	[[ "$1" =~ ^(OBS|META)_[A-Z0-9_]+$ && "$2" =~ $RP_VALUE_RE ]] || rp_die "invalid value for $1"
	if [[ "$1" == OBS_* ]]; then
		why="$(lab_def_check_value "$1" "$2")" || rp_die "$1: $why"
	fi
	printf -v "$1" '%s' "$2"
	RP_META+="$1=$2"$'\n'
}

# rp_prov KEY VALUE SOURCE CHECK TRUST: one provenance row.
rp_prov() {
	RP_PROV+="$1	$2	$3	$4	$5"$'\n'
}

# rp_load_meta FILE: sets the OBS_ and META_ values written by rp_meta.
rp_load_meta() {
	local k v n=0 name
	name="$(basename "$1")"
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ "$line" =~ ^((OBS|META)_[A-Z0-9_]+)=([A-Za-z0-9._:/@+~-]+)$ ]] || rp_die "malformed line in $name"
		k="${BASH_REMATCH[1]}" v="${BASH_REMATCH[3]}"
		printf -v "$k" '%s' "$v"
		n=$((n + 1))
	done <"$1"
	((n > 0)) || rp_die "empty $name"
}

# ---- requests

# rp_get ID NAME URL INITIAL-HOSTS REDIRECT-HOSTS [ACCEPT]: ordinary request
# into the staging file <ID>-<NAME>; sets RP_FILE.
rp_get() {
	local id="$1" name="$2" url="$3" init="$4" redir="$5" accept="${6:-}"
	RP_STEP="$id"
	RP_FILE="$RP_RUN_DIR/$id-$name"
	if lab_fetch --url "$url" --initial-hosts "$init" --redirect-hosts "$redir" --out "$RP_FILE" --accept "$accept"; then
		rp_log "$id GET $url hops: ${LAB_FETCH_HOPS% } -> $(rp_sha "$RP_FILE")"
		return 0
	fi
	[[ -n "$LAB_FETCH_REFUSED_HOST" ]] && rp_log "$id redirect host observed, not followed: $LAB_FETCH_REFUSED_HOST"
	rp_log "$id GET $url hops: ${LAB_FETCH_HOPS:-none} -> FAILED"
	if [[ -n "$LAB_FETCH_REFUSED_HOST" ]]; then rp_die "unapproved redirect host $LAB_FETCH_REFUSED_HOST"; fi
	rp_die "$LAB_FETCH_ERR"
}

# rp_line_hash FILE NAME: the hash of NAME in a checksum list ("<hex> [*]NAME"),
# exactly one line.
rp_line_hash() {
	local out n
	out="$(awk -v n="$2" '{ f = $2; sub(/^\*/, "", f); if (NF == 2 && f == n) print $1 }' "$1")"
	n="$(printf '%s' "$out" | grep -c . || true)"
	[[ "$n" == 1 && "$out" =~ ^[0-9a-f]{64}$ ]] || rp_die "$2: expected exactly one checksum line, found $n"
	echo "$out"
}

# rp_count_re FILE ERE: number of lines matching.
rp_count_re() { grep -cE -- "$2" "$1" || true; }

# rp_go_code FILE [code|lit|dq]: Go source split by lexical state, one
# output line per input line. "code" (default): comments removed and the
# contents of interpreted strings, raw strings and runes removed (their
# delimiters stay), so neither comment markers nor braces nor names inside
# literals count as code, including raw strings over several lines. "lit":
# only the contents of those literals, so a caller can refuse a name found
# there. "dq": comments removed, interpreted strings kept as written, the
# contents of raw strings and runes removed (delimiters stay); an
# interpreted string cannot span lines, so text inside a literal never
# starts a line, while a raw string over several lines could.
rp_go_code() {
	awk -v mode="${2:-code}" '
	{
		out = ""; lit = ""; all = ""; n = length($0); i = 1
		while (i <= n) {
			c = substr($0, i, 1); d = substr($0, i, 2)
			if (st == "block") { if (d == "*/") { st = ""; i += 2 } else i++; continue }
			if (st == "raw") { if (c == "`") { st = ""; out = out c; all = all c } else lit = lit c; i++; continue }
			if (st == "dq" || st == "rune") {
				if (c == "\\") { lit = lit substr($0, i, 2); if (st == "dq") all = all substr($0, i, 2); i += 2; continue }
				if ((st == "dq" && c == "\"") || (st == "rune" && c == "\047")) { st = ""; out = out c; all = all c }
				else { lit = lit c; if (st == "dq") all = all c }
				i++; continue
			}
			if (d == "//") break
			if (d == "/*") { st = "block"; out = out " "; all = all " "; i += 2; continue }
			if (c == "\"") st = "dq"; else if (c == "`") st = "raw"; else if (c == "\047") st = "rune"
			out = out c; all = all c; i++
		}
		if (st == "dq" || st == "rune") st = ""
		print (mode == "lit" ? lit : (mode == "dq" ? all : out))
	}' "$1"
}

# rp_go_default FILE VAR: the value VAR["type"] defaults to in Go code
# (rp_go_code dq: no comments, no raw-string or rune contents), printed alone; or "ERR: <reason>". Accepted only as
#     if !hasKey(VAR, "type") {
#         VAR["type"] = "<value>"
#     }
# with that assignment the only one of VAR["type"] in the file and the only
# statement of the branch taken when the key is missing: the previous code
# line is the guard, the next one is a lone "}" (so no else, no other
# statement in the branch).
rp_go_default() {
	rp_go_code "$1" dq | awk -v var="$2" '
		function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
		{ L[NR] = $0 }
		{
			t = trim($0); pfx = var "[\"type\"]"
			if (substr(t, 1, length(pfx)) == pfx && substr(t, length(pfx) + 1) ~ /^[ \t]*=[^=]/) { na++; at = NR }
		}
		END {
			if (na != 1) { printf "ERR: %d assignments of %s[\"type\"] in code, expected one\n", na + 0, var; exit }
			t = trim(L[at])
			if (!match(t, /=[ \t]*"[a-z0-9-]+"$/)) { printf "ERR: %s[\"type\"] is not assigned a plain string\n", var; exit }
			v = substr(t, RSTART); sub(/^=[ \t]*"/, "", v); sub(/"$/, "", v)
			for (p = at - 1; p > 0 && trim(L[p]) == ""; p--) ;
			for (q = at + 1; q <= NR && trim(L[q]) == ""; q++) ;
			if (p < 1 || trim(L[p]) != "if !hasKey(" var ", \"type\") {" || q > NR || trim(L[q]) != "}") {
				printf "ERR: %s[\"type\"] is not the only statement of if !hasKey(%s, \"type\") { ... } without else\n", var, var; exit
			}
			print v
		}'
}

# rp_one_match FILE ERE WHAT [GROUP]: capture group GROUP (default 1) of the
# only line matching ERE; zero or two matching lines stop the run.
rp_one_match() {
	local n line g="${4:-1}"
	n="$(rp_count_re "$1" "$2")"
	[[ "$n" == 1 ]] || rp_die "$3: pattern matched $n times in $(basename "$1"), expected once"
	line="$(grep -E -- "$2" "$1")"
	[[ "$line" =~ $2 ]] || rp_die "$3: pattern not matched"
	echo "${BASH_REMATCH[$g]}"
}

# ---- OpenPGP (gpg only with a fresh --homedir; gpgv only with --keyring)

rp_gpghome() {
	local h
	h="$(mktemp -d "$RP_TMP/gpg.XXXXXX")" || rp_die "cannot create a gpg home"
	chmod 700 "$h"
	echo "$h"
}

# rp_key_inspect FILE [EXPECTED-FPR]: exactly one primary key, not revoked
# or expired; sets RP_KEY_FPR.
rp_key_inspect() {
	local h out pubs validity expiry fpr now
	h="$(rp_gpghome)"
	out="$(gpg --homedir "$h" --batch --with-colons --show-keys "$1" 2>/dev/null)" || rp_die "key file cannot be read"
	pubs="$(printf '%s\n' "$out" | grep -c '^pub:' || true)"
	[[ "$pubs" == 1 ]] || rp_die "key file holds $pubs primary keys, expected 1"
	validity="$(printf '%s\n' "$out" | awk -F: '$1 == "pub" {print $2}')"
	expiry="$(printf '%s\n' "$out" | awk -F: '$1 == "pub" {print $7}')"
	fpr="$(printf '%s\n' "$out" | awk -F: '$1 == "pub" {p = 1; next} p && $1 == "fpr" {print $10; exit}')"
	[[ "$validity" != r ]] || rp_die "key $fpr is revoked"
	[[ "$validity" != e ]] || rp_die "key $fpr is expired"
	now="$(date +%s)"
	[[ -z "$expiry" || ("$expiry" =~ ^[0-9]+$ && "$expiry" -gt "$now") ]] || rp_die "key $fpr is expired"
	[[ "$fpr" =~ ^[0-9A-F]{40}$ ]] || rp_die "key fingerprint missing or malformed"
	[[ -z "${2:-}" || "$fpr" == "$2" ]] || rp_die "key fingerprint $fpr differs from the expected $2"
	RP_KEY_FPR="$fpr"
}

# rp_keyring KEYFILE OUT: binary keyring with the keys of KEYFILE; sets
# RP_KEYRING_FPRS (comma-separated primary fingerprints).
rp_keyring() {
	local h
	h="$(rp_gpghome)"
	gpg --homedir "$h" --batch --quiet --import "$1" >/dev/null 2>&1 || rp_die "key file cannot be imported"
	gpg --homedir "$h" --batch --export >"$2" 2>/dev/null || rp_die "keyring cannot be exported"
	[[ -s "$2" ]] || rp_die "empty keyring"
	RP_KEYRING_FPRS="$(gpg --homedir "$h" --batch --with-colons --list-keys 2>/dev/null |
		awk -F: '$1 == "pub" {p = 1; next} p && $1 == "fpr" {print $10; p = 0}' | paste -sd, -)"
	[[ -n "$RP_KEYRING_FPRS" ]] || rp_die "keyring has no primary key"
}

# rp_gpgv KEYRING EXPECTED SIG [DATA] [--output FILE]: exit 0, exactly one
# VALIDSIG whose primary-key fingerprint (last field when a subkey signed,
# else the first) is in EXPECTED (comma-separated); no bad status. Sets
# RP_SIGNER (signing key) and RP_PRIMARY.
# Detached signatures (R4, runc): status on stdout, nothing written.
# Clearsigned files (--output FILE, R7): gpgv writes the signed text to
# stdout (--output -; with "--output FILE" GnuPG 2.5 leaves FILE.part) into
# FILE.verify.tmp in the staging directory, and the status goes to file
# descriptor 3. FILE is created, by renaming the temporary file, only after
# every check passed and the text is not empty; on any failure the temporary
# file is removed and FILE stays absent.
rp_gpgv() {
	local keyring="$1" expected="$2" sig="$3" data="" out="" tmp="" h status rc=0 n line primary
	shift 3
	if [[ $# -gt 0 && "$1" != --output ]]; then data="$1"; shift; fi
	if [[ "${1:-}" == --output ]]; then out="$2"; fi
	h="$(rp_gpghome)"
	if [[ -n "$out" ]]; then
		tmp="$out.verify.tmp"
		[[ ! -e "$out" && ! -e "$tmp" ]] || rp_die "$(basename "$out") or its temporary file already exists"
		status="$(gpgv --homedir "$h" --status-fd 3 --output - --keyring "$keyring" "$sig" 3>&1 1>"$tmp" 2>/dev/null)" || rc=$?
	else
		local -a args=(--homedir "$h" --status-fd 1 --keyring "$keyring" "$sig")
		[[ -n "$data" ]] && args+=("$data")
		status="$(gpgv "${args[@]}" 2>/dev/null)" || rc=$?
	fi
	if printf '%s\n' "$status" | grep -Eq '^\[GNUPG:\] (BADSIG|ERRSIG|EXPKEYSIG|REVKEYSIG|EXPSIG|NO_PUBKEY)( |$)'; then
		rp_gpgv_fail "signature check failed: $(printf '%s\n' "$status" | grep -Eo '(BADSIG|ERRSIG|EXPKEYSIG|REVKEYSIG|EXPSIG|NO_PUBKEY)' | head -1)"
	fi
	((rc == 0)) || rp_gpgv_fail "gpgv exited $rc"
	n="$(printf '%s\n' "$status" | grep -c '^\[GNUPG:\] VALIDSIG ' || true)"
	[[ "$n" == 1 ]] || rp_gpgv_fail "expected exactly one VALIDSIG, found $n"
	line="$(printf '%s\n' "$status" | grep '^\[GNUPG:\] VALIDSIG ')"
	RP_SIGNER="$(echo "$line" | awk '{print $3}')"
	primary="$(echo "$line" | awk '{print (NF >= 12 ? $12 : $3)}')"
	[[ "$primary" =~ ^[0-9A-F]{40}$ ]] || rp_gpgv_fail "VALIDSIG without a valid fingerprint"
	[[ ",$expected," == *",$primary,"* ]] || rp_gpgv_fail "signed by $primary, not by the expected key"
	if [[ -n "$out" ]]; then
		[[ -f "$tmp" && ! -L "$tmp" && -s "$tmp" ]] || rp_gpgv_fail "gpgv wrote no signed text for $(basename "$out")"
		mv "$tmp" "$out" || rp_gpgv_fail "cannot rename the verified text to $(basename "$out")"
	fi
	RP_PRIMARY="$primary"
}
# rp_gpgv_fail REASON: removes rp_gpgv's temporary file (if any), then stops.
rp_gpgv_fail() {
	[[ -n "${tmp:-}" ]] && rm -f "$tmp"
	rp_die "$1"
}

# ---- GitHub

# rp_gh_release ID REPO TAG|latest: release JSON (not draft, not
# prerelease); sets RP_TAG.
rp_gh_release() {
	local url="https://api.github.com/repos/$2/releases/tags/$3" tag
	[[ "$3" == latest ]] && url="https://api.github.com/repos/$2/releases/latest"
	rp_get "$1" release.json "$url" api.github.com "" "$RP_GH_ACCEPT"
	jq -e 'type == "object"' "$RP_FILE" >/dev/null 2>&1 || rp_die "release JSON does not parse"
	tag="$(jq -r '.tag_name // ""' "$RP_FILE")"
	[[ "$tag" =~ ^v[0-9A-Za-z.+_-]+$ ]] || rp_die "release tag missing or malformed"
	[[ "$3" == latest || "$tag" == "$3" ]] || rp_die "release tag is not $3"
	[[ "$(jq -r '.draft' "$RP_FILE")" == false ]] || rp_die "release $tag is a draft"
	[[ "$(jq -r '.prerelease' "$RP_FILE")" == false ]] || rp_die "release $tag is a prerelease"
	RP_TAG="$tag"
	rp_check "$2 release $tag: published, not draft, not prerelease"
}

# rp_gh_digest RELEASE-JSON ASSET: the API sha256 digest of ASSET (hex).
rp_gh_digest() {
	local n d
	n="$(jq --arg n "$2" '[.assets[]? | select(.name == $n)] | length' "$1")"
	[[ "$n" == 1 ]] || rp_die "release asset $2 missing"
	d="$(jq -r --arg n "$2" '.assets[] | select(.name == $n) | .digest // ""' "$1")"
	[[ "$d" =~ ^sha256:[0-9a-f]{64}$ ]] || rp_die "API digest missing for asset $2"
	echo "${d#sha256:}"
}

# rp_gh_commit ID REPO TAG: the commit a tag names (an annotated tag is
# dereferenced once); sets RP_COMMIT.
rp_gh_commit() {
	local id="$1" repo="$2" tag="$3" type sha
	rp_get "$id" ref.json "https://api.github.com/repos/$repo/git/ref/tags/$tag" api.github.com "" "$RP_GH_ACCEPT"
	[[ "$(jq -r 'if type == "object" then .ref else "" end' "$RP_FILE" 2>/dev/null)" == "refs/tags/$tag" ]] ||
		rp_die "tag $tag not found as an exact ref"
	type="$(jq -r '.object.type // ""' "$RP_FILE")" sha="$(jq -r '.object.sha // ""' "$RP_FILE")"
	[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || rp_die "tag $tag: malformed object id"
	if [[ "$type" == tag ]]; then
		rp_get "${id}b" tag.json "https://api.github.com/repos/$repo/git/tags/$sha" api.github.com "" "$RP_GH_ACCEPT"
		type="$(jq -r '.object.type // ""' "$RP_FILE")" sha="$(jq -r '.object.sha // ""' "$RP_FILE")"
		[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || rp_die "tag $tag: malformed object id"
	fi
	[[ "$type" == commit ]] || rp_die "tag $tag resolves to a $type, not a commit"
	RP_COMMIT="$sha"
	rp_check "$repo tag $tag -> commit $sha"
}

# rp_raw ID NAME REPO COMMIT PATH: a source file at a pinned commit.
rp_raw() {
	rp_get "$1" "$2" "https://raw.githubusercontent.com/$3/$4/$5" raw.githubusercontent.com ""
}

# ---- container registries

_rp_is() { [[ " $2 " == *" $1 "* ]]; }

# Refusal messages here never quote a value taken from the response (it can
# reflect a redirect query); only fixed text and validated digests.
# rp_index_check FILE: the response of a tag request (Content-Type and
# Docker-Content-Digest from the last lab_fetch). Sets RP_INDEX (digest of
# the exact body) and RP_ARM64 (the only linux/arm64 entry).
rp_index_check() {
	local f="$1" ct="$LAB_FETCH_CTYPE" bmt n emt ad
	jq -e '.schemaVersion == 2' "$f" >/dev/null 2>&1 || rp_die "registry response is not a schemaVersion 2 document"
	bmt="$(jq -r '.mediaType // ""' "$f")"
	[[ -z "$bmt" || "$bmt" == "$ct" ]] || rp_die "body mediaType differs from Content-Type (values not recorded)"
	if _rp_is "$ct" "$RP_MAN_TYPES"; then rp_die "tag names a direct manifest, not an index (D-SINGLE)"; fi
	_rp_is "$ct" "$RP_IDX_TYPES" || rp_die "unexpected Content-Type (value not recorded)"
	RP_INDEX="$(rp_sha "$f")"
	[[ -z "$LAB_FETCH_DIGEST" || "$LAB_FETCH_DIGEST" == "sha256:$RP_INDEX" ]] ||
		rp_die "Docker-Content-Digest differs from the SHA-256 of the body"
	n="$(jq '[.manifests[]? | select(.platform.os == "linux" and .platform.architecture == "arm64" and ((.platform.variant // "v8") == "v8"))] | length' "$f")"
	[[ "$n" == 1 ]] || rp_die "index has $n linux/arm64 entries, expected 1"
	emt="$(jq -r '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "arm64" and ((.platform.variant // "v8") == "v8")) | .mediaType // ""' "$f")"
	_rp_is "$emt" "$RP_MAN_TYPES" || rp_die "linux/arm64 entry is not a manifest (media type not recorded)"
	ad="$(jq -r '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "arm64" and ((.platform.variant // "v8") == "v8")) | .digest // ""' "$f")"
	[[ "$ad" =~ ^sha256:[0-9a-f]{64}$ ]] || rp_die "linux/arm64 entry has a malformed digest"
	RP_ARM64="${ad#sha256:}"
}

# rp_manifest_check FILE: the arm64 manifest fetched by digest.
rp_manifest_check() {
	local f="$1" got
	_rp_is "$LAB_FETCH_CTYPE" "$RP_MAN_TYPES" || rp_die "arm64 response is not a manifest (Content-Type not recorded)"
	jq -e '.schemaVersion == 2' "$f" >/dev/null 2>&1 || rp_die "arm64 manifest is not schemaVersion 2"
	got="$(rp_sha "$f")"
	[[ "$got" == "$RP_ARM64" ]] || rp_die "arm64 manifest SHA-256 differs from the index entry"
	[[ -z "$LAB_FETCH_DIGEST" || "$LAB_FETCH_DIGEST" == "sha256:$RP_ARM64" ]] ||
		rp_die "arm64 Docker-Content-Digest differs from the index entry"
}

# rp_k8s_image ID1 ID2 NAMESPACE TAG: registry.k8s.io, no credential.
rp_k8s_image() {
	local base="https://registry.k8s.io/v2/$3/manifests"
	rp_get "$1" index.json "$base/$4" registry.k8s.io "$RP_REGISTRY_REDIRECT_HOST" "$RP_ACCEPT_ALL"
	rp_index_check "$RP_FILE"
	rp_get "$2" arm64.json "$base/sha256:$RP_ARM64" registry.k8s.io "$RP_REGISTRY_REDIRECT_HOST" "$RP_ACCEPT_MAN"
	rp_manifest_check "$RP_FILE"
	rp_check "registry.k8s.io/$3:$4 index sha256:$RP_INDEX, linux/arm64 sha256:$RP_ARM64"
}

# _rp_ghcr_inner ID-TOKEN ID-INDEX ID-ARM64 REPO TAG (tracing is off).
_rp_ghcr_inner() {
	local idt="$1" idi="$2" ida="$3" repo="$4" tag="$5" tokjson="" tok="" tokhex=""
	local turl="https://ghcr.io/token?scope=repository:$repo:pull&service=ghcr.io"
	RP_STEP="$idt"
	if ! lab_fetch --url "$turl" --initial-hosts ghcr.io --memory --limit 65536 --body-to-var tokjson; then
		rp_log "$idt GET $turl hops: ${LAB_FETCH_HOPS:-none} -> FAILED"
		rp_die "$LAB_FETCH_ERR"
	fi
	tok="$(printf '%s' "$tokjson" | jq -r '.token // empty' 2>/dev/null)" || tok=""
	tokjson=""
	if ! [[ "$tok" =~ ^[A-Za-z0-9._~+/=-]+$ && ${#tok} -le 4096 ]]; then
		tok="" LAB_FETCH_HEADERS_HEX=""
		rp_die "token response without a valid token"
	fi
	tokhex="$(printf '%s' "$tok" | od -An -v -tx1 | tr -d ' \n')"
	if [[ "$LAB_FETCH_HEADERS_HEX" == *"$tokhex"* ]]; then
		tok="" tokhex="" LAB_FETCH_HEADERS_HEX=""
		rp_die "credential reflected by ghcr.io"
	fi
	tokhex="" LAB_FETCH_HEADERS_HEX=""
	rp_log "$idt GET $turl hops: ${LAB_FETCH_HOPS% } -> anonymous token received (never recorded)"
	RP_STEP="$idi" RP_FILE="$RP_RUN_DIR/$idi-index.json"
	if ! lab_fetch --url "https://ghcr.io/v2/$repo/manifests/$tag" --initial-hosts ghcr.io --memory --limit 1048576 \
		--auth-stdin --accept "$RP_ACCEPT_ALL" --out "$RP_FILE" < <(printf 'Authorization: Bearer %s\n' "$tok"); then
		tok=""
		rp_log "$idi GET https://ghcr.io/v2/$repo/manifests/$tag hops: ${LAB_FETCH_HOPS:-none} -> FAILED"
		rp_die "$LAB_FETCH_ERR"
	fi
	rp_log "$idi GET https://ghcr.io/v2/$repo/manifests/$tag hops: ${LAB_FETCH_HOPS% } -> $(rp_sha "$RP_FILE")"
	rp_index_check "$RP_FILE"
	RP_STEP="$ida" RP_FILE="$RP_RUN_DIR/$ida-arm64.json"
	if ! lab_fetch --url "https://ghcr.io/v2/$repo/manifests/sha256:$RP_ARM64" --initial-hosts ghcr.io --memory \
		--limit 1048576 --auth-stdin --accept "$RP_ACCEPT_MAN" --out "$RP_FILE" < <(printf 'Authorization: Bearer %s\n' "$tok"); then
		tok=""
		rp_log "$ida GET https://ghcr.io/v2/$repo/manifests/sha256:$RP_ARM64 hops: ${LAB_FETCH_HOPS:-none} -> FAILED"
		rp_die "$LAB_FETCH_ERR"
	fi
	tok=""
	rp_log "$ida GET https://ghcr.io/v2/$repo/manifests/sha256:$RP_ARM64 hops: ${LAB_FETCH_HOPS% } -> $(rp_sha "$RP_FILE")"
	rp_manifest_check "$RP_FILE"
	rp_check "ghcr.io/$repo:$tag index sha256:$RP_INDEX, linux/arm64 sha256:$RP_ARM64"
}

# rp_ghcr_image ID-TOKEN ID-INDEX ID-ARM64 REPO TAG: anonymous token, then the
# index and the arm64 manifest in memory mode. Tracing is off throughout, so
# the token never reaches a trace.
rp_ghcr_image() {
	local xt="" rc=0
	[[ $- == *x* ]] && xt=yes
	{ set +x; } 2>/dev/null
	_rp_ghcr_inner "$@" || rc=$?
	[[ -n "$xt" ]] && set -x
	return "$rc"
}

# ---- run entry check (G3b on a G3a run; G4 on a G3b run)

# rp_verify_run DIR: refuses unless, in this order: run.ok is a regular file
# (not a link) naming this run; the SHA-256 of stage-manifest.sha256 equals
# its M (checked before any staged file is hashed); every staged file is
# listed and hashes to its line, and no other entry (hidden ones included)
# is in the run directory; the evidence named in run.ok is a regular file (not
# a link) with exactly one "run-id:" line naming this run, exactly one
# "RESULT:" line, "RESULT: CHECKS VERIFIED", and ends with
# "resolver-exit: 0". No request is made before this passes.
rp_verify_run() {
	local dir="$1" ok="$1/run.ok" man="$1/stage-manifest.sha256" m ev id n f h name listed=" "
	[[ -d "$dir" && ! -L "$dir" ]] || rp_die "run $(rp_rel "$dir") does not exist"
	[[ -f "$ok" && ! -L "$ok" ]] || rp_die "run.ok missing or not a regular file: run not usable"
	id="$(sed -n 's/^run-id: //p' "$ok")" m="$(sed -n 's/^manifest-sha256: //p' "$ok")" ev="$(sed -n 's/^evidence: //p' "$ok")"
	[[ "$id" == "$(basename "$dir")" ]] || rp_die "run.ok names another run"
	[[ "$m" =~ ^[0-9a-f]{64}$ ]] || rp_die "run.ok has no valid manifest hash"
	[[ -f "$man" && ! -L "$man" ]] || rp_die "stage-manifest.sha256 missing"
	[[ "$(rp_sha "$man")" == "$m" ]] || rp_die "stage-manifest.sha256 differs from run.ok: run not usable"
	n=0
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ "$line" =~ ^([0-9a-f]{64})\ \ ([A-Za-z0-9._-]+)$ ]] || rp_die "malformed line in stage-manifest.sha256"
		h="${BASH_REMATCH[1]}" name="${BASH_REMATCH[2]}" f="$dir/${BASH_REMATCH[2]}"
		[[ -f "$f" && ! -L "$f" ]] || rp_die "staged file $name missing or not a regular file"
		[[ "$(rp_sha "$f")" == "$h" ]] || rp_die "staged file $name differs from stage-manifest.sha256"
		listed+="$name "
		n=$((n + 1))
	done <"$man"
	((n > 0)) || rp_die "empty stage-manifest.sha256"
	for f in "$dir"/* "$dir"/.*; do
		[[ -e "$f" || -L "$f" ]] || continue # an unmatched pattern stays literal
		name="$(basename "$f")"
		case "$name" in . | .. | stage-manifest.sha256 | run.ok) continue ;; esac
		[[ "$listed" == *" $name "* ]] || rp_die "staged file $name is not in stage-manifest.sha256"
	done
	[[ "$ev" =~ ^evidence/dev/[A-Za-z0-9._-]+\.txt$ && -f "$LAB_ROOT/$ev" ]] || rp_die "evidence named in run.ok missing"
	[[ ! -L "$LAB_ROOT/$ev" ]] || rp_die "evidence named in run.ok is a link, not a regular file"
	# Two run-id lines give two lines of output, never equal to $id.
	[[ "$(sed -n 's/^run-id: //p' "$LAB_ROOT/$ev")" == "$id" ]] ||
		rp_die "evidence of the run does not hold exactly one run-id line naming $id"
	[[ "$(rp_count_re "$LAB_ROOT/$ev" '^RESULT: ')" == 1 ]] || rp_die "evidence of the run does not hold exactly one RESULT line"
	grep -qx 'RESULT: CHECKS VERIFIED.*' "$LAB_ROOT/$ev" || rp_die "evidence of the run has no RESULT: CHECKS VERIFIED"
	[[ "$(tail -n 1 "$LAB_ROOT/$ev")" == "resolver-exit: 0" ]] || rp_die "evidence of the run does not end with resolver-exit: 0"
	RP_VERIFIED_EVIDENCE="$ev"
}
