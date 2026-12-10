#!/usr/bin/env bash
# Download helper (SPEC-001 FR-009): the T10a download policy, shared by
# scripts/cluster/fetch-inputs.sh (T10a) and scripts/cluster/resolve-pins.sh
# (T10b). Source it and call lab_fetch. Network: every call is a request.
#
# lab_fetch --url URL --initial-hosts "H ..." [--redirect-hosts "H ..."]
#           (--out FILE | --body-to-var NAME) [--sha256 HEX] [--accept TYPES]
#           [--memory --limit BYTES] [--auth-stdin]
#
# Common rules: URL must be https and its host one of --initial-hosts (exact
# match, no wildcards). curl always starts with -q (no user curlrc) and uses
# --globoff --proto =https --tlsv1.2 --max-redirs 0: redirects are never
# followed by curl.
#
# Ordinary mode: each Location must be absolute https and its host one of
# --redirect-hosts; at most LAB_FETCH_MAX_HOPS (3) redirects. The body goes
# to a .part file next to FILE and is moved to FILE only on HTTP 200 (and a
# matching --sha256). Raw response headers go to a temporary file in a 0700
# directory outside the repository, are parsed once and deleted before
# lab_fetch returns. Nothing raw is kept.
#
# Memory mode (--memory, required for --body-to-var and --auth-stdin; no
# redirect hosts allowed): status line, headers and body are captured
# through one pipe, cut at --limit + 1 bytes while reading (head -c), and
# hex-encoded (od), so the exact bytes are kept and no response byte touches
# the disk before the checks. Refusals, in this order: credential reflected
# (--auth-stdin only), response above the limit, transfer failed, not
# exactly one status line, HTTP status other than 200, malformed headers,
# Content-Length (when present) different from the body length. Only then is
# the body written to FILE (or put in NAME).
# --auth-stdin: one line "Authorization: Bearer <token>" is read from
# standard input with shell tracing off, sent to curl through a pipe with
# --header @- (never an argument, never in the environment or a file), and
# the token is searched for in the captured response before anything is
# published.
#
# Results (globals): LAB_FETCH_CODE, LAB_FETCH_CTYPE (parameters dropped,
# lower case), LAB_FETCH_DIGEST (Docker-Content-Digest), LAB_FETCH_CLEN,
# LAB_FETCH_HOPS ("host:code ..."), LAB_FETCH_ERR (reason on failure),
# LAB_FETCH_REFUSED_HOST (a redirect host that was not followed),
# LAB_FETCH_HEADERS_HEX (memory mode with --body-to-var only; the caller
# unsets it), LAB_FETCH_CAPTURED (memory mode: bytes retained, at most
# --limit + 1). Every returned field is validated against a strict pattern.

# shellcheck disable=SC2034 # LAB_FETCH_* results are read by the caller
LAB_FETCH_MAX_HOPS=3
LAB_FETCH_TMPDIR="${LAB_FETCH_TMPDIR:-}"

_lf_err() {
	LAB_FETCH_ERR="$*"
	return 1
}

_lf_in() { [[ " $2 " == *" $1 "* ]]; }

_lf_host() {
	local h="${1#https://}"
	h="${h%%/*}"
	echo "${h%%\?*}"
}

# _lf_tmpdir: a private 0700 directory for header files (created once).
_lf_tmpdir() {
	if [[ -z "$LAB_FETCH_TMPDIR" || ! -d "$LAB_FETCH_TMPDIR" ]]; then
		LAB_FETCH_TMPDIR="$(mktemp -d)" || return 1
	fi
	chmod 700 "$LAB_FETCH_TMPDIR"
}

# lab_fetch_cleanup: remove the private directory (call from an EXIT trap).
lab_fetch_cleanup() {
	[[ -n "$LAB_FETCH_TMPDIR" && -d "$LAB_FETCH_TMPDIR" ]] && rm -rf "$LAB_FETCH_TMPDIR"
	LAB_FETCH_TMPDIR=""
}

# _lf_field NAME TEXT: last value of header NAME in TEXT, CR stripped, trimmed.
_lf_field() {
	printf '%s\n' "$2" | awk -v n="$1" 'BEGIN { n = tolower(n) }
		{ sub(/\r$/, ""); i = index($0, ":")
		  if (i > 1 && tolower(substr($0, 1, i - 1)) == n) {
			v = substr($0, i + 1); sub(/^[ \t]+/, "", v); sub(/[ \t]+$/, "", v); last = v } }
		END { if (last != "") print last }'
}

# _lf_sanitize TEXT: validated Content-Type, Docker-Content-Digest and
# Content-Length from header TEXT into the result globals.
_lf_sanitize() {
	local ct dg cl
	ct="$(_lf_field content-type "$1")"
	ct="${ct%%;*}"
	ct="$(printf '%s' "$ct" | tr '[:upper:]' '[:lower:]' | sed 's/[[:space:]]*$//')"
	[[ -z "$ct" || "$ct" =~ ^[a-z0-9.+/-]+$ ]] || { _lf_err "malformed Content-Type header"; return 1; }
	dg="$(_lf_field docker-content-digest "$1")"
	[[ -z "$dg" || "$dg" =~ ^sha256:[0-9a-f]{64}$ ]] || { _lf_err "malformed Docker-Content-Digest header"; return 1; }
	cl="$(_lf_field content-length "$1")"
	[[ -z "$cl" || "$cl" =~ ^[0-9]+$ ]] || { _lf_err "malformed Content-Length header"; return 1; }
	LAB_FETCH_CTYPE="$ct" LAB_FETCH_DIGEST="$dg" LAB_FETCH_CLEN="$cl"
}

_lf_sha256() { shasum -a 256 "$1" | awk '{print $1}'; }

# _lf_ordinary URL OUT REDIRECT-HOSTS SHA256 ACCEPT
_lf_ordinary() {
	local url="$1" out="$2" redir="$3" want="$4" accept="$5"
	local dir part hdr err hop=0 code host text loc rh got crc
	local -a extra=()
	[[ -n "$accept" ]] && extra=(-H "Accept: $accept")
	dir="$(dirname "$out")"
	[[ -d "$dir" ]] || { _lf_err "output directory missing"; return 1; }
	_lf_tmpdir || { _lf_err "cannot create a private temporary directory"; return 1; }
	part="$(mktemp "$dir/.part.XXXXXX")" || { _lf_err "cannot create a temporary file"; return 1; }
	hdr="$(mktemp "$LAB_FETCH_TMPDIR/hdr.XXXXXX")" || { rm -f "$part"; _lf_err "cannot create a temporary file"; return 1; }
	err="$(mktemp "$LAB_FETCH_TMPDIR/err.XXXXXX")" || { rm -f "$part" "$hdr"; _lf_err "cannot create a temporary file"; return 1; }
	while :; do
		host="$(_lf_host "$url")"
		# -q first: no user curlrc; --globoff: the URL is used literally.
		crc=0
		code="$(curl -q --globoff --proto =https --tlsv1.2 --max-redirs 0 --connect-timeout 15 \
			--max-time "${LAB_FETCH_MAX_TIME:-1800}" -sS "${extra[@]}" -o "$part" -D "$hdr" -w '%{http_code}' "$url" 2>"$err")" || crc=$?
		# curl's own messages can quote the URL. A URL taken from a redirect
		# with a query (it can carry a signature) keeps them off the terminal:
		# discarded, replaced by a fixed diagnostic with the host and curl's
		# exit code. Any other URL is the caller's own: messages shown as before.
		if ((hop > 0)) && [[ "$url" == *"?"* ]]; then
			: >"$err"
			if ((crc != 0)); then
				rm -f "$part" "$hdr" "$err"
				_lf_err "request to $host failed (curl exit $crc; curl message not shown: redirect URL has a query)"
				return 1
			fi
		else
			cat "$err" >&2
			: >"$err"
			if ((crc != 0)); then
				rm -f "$part" "$hdr" "$err"
				_lf_err "request to $host failed"
				return 1
			fi
		fi
		[[ "$code" =~ ^[0-9]{3}$ ]] || { rm -f "$part" "$hdr" "$err"; _lf_err "malformed HTTP status from $host"; return 1; }
		LAB_FETCH_HOPS+="$host:$code "
		text="$(cat "$hdr")"
		case "$code" in
			200) break ;;
			301 | 302 | 303 | 307 | 308)
				loc="$(_lf_field location "$text")"
				if ! [[ "$loc" =~ ^https://([^/]+)/ ]]; then
					rm -f "$part" "$hdr" "$err"
					_lf_err "redirect to a non-https or relative location refused"
					return 1
				fi
				rh="${BASH_REMATCH[1]}"
				[[ "$rh" =~ ^[a-z0-9.-]+$ ]] || { rm -f "$part" "$hdr" "$err"; _lf_err "redirect to a malformed host refused"; return 1; }
				if ! _lf_in "$rh" "$redir"; then
					LAB_FETCH_REFUSED_HOST="$rh"
					rm -f "$part" "$hdr" "$err"
					_lf_err "redirect to host $rh is not allowed for this input: refused"
					return 1
				fi
				hop=$((hop + 1))
				((hop <= LAB_FETCH_MAX_HOPS)) || { rm -f "$part" "$hdr" "$err"; _lf_err "more than $LAB_FETCH_MAX_HOPS redirects: refused"; return 1; }
				url="$loc"
				;;
			*)
				rm -f "$part" "$hdr" "$err"
				_lf_err "HTTP $code from $host"
				return 1
				;;
		esac
	done
	rm -f "$hdr" "$err"
	_lf_sanitize "$text" || { rm -f "$part"; return 1; }
	LAB_FETCH_CODE=200
	if [[ -n "$want" ]]; then
		got="$(_lf_sha256 "$part")"
		[[ "$got" == "$want" ]] || { rm -f "$part"; _lf_err "downloaded SHA-256 does not match the pin: file discarded"; return 1; }
	fi
	mv -f "$part" "$out"
}

# _lf_hex_decode HEX: writes the bytes (NULs included) to standard output.
_lf_hex_decode() {
	local esc
	esc="$(printf '%s' "$1" | sed 's/../\\x&/g')"
	printf '%b' "$esc"
}

# _lf_memory_inner URL LIMIT AUTH OUT VAR SHA256 ACCEPT (tracing is off)
_lf_memory_inner() {
	local url="$1" limit="$2" auth="$3" out="$4" var="$5" want="$6" accept="$7"
	local line="" tok="" tokhex="" hex rc=0 host pre hdrhex bodyhex text code nstatus blen mem got body
	local -a extra=()
	host="$(_lf_host "$url")"
	[[ -n "$accept" ]] && extra+=(-H "Accept: $accept")
	if [[ "$auth" == yes ]]; then
		IFS= read -r line || { _lf_err "no credential on standard input"; return 1; }
		# Repeat counts above 255 do not compile on macOS: length checked apart.
		[[ "$line" =~ ^Authorization:\ Bearer\ [A-Za-z0-9._~+/=-]+$ && ${#line} -le 4118 ]] ||
			{ line=""; _lf_err "malformed credential line on standard input"; return 1; }
		tok="${line#Authorization: Bearer }"
		extra+=(--header @-)
	fi
	hex="$(
		set -o pipefail
		if [[ "$auth" == yes ]]; then printf '%s\n' "$line"; fi |
			curl -q --globoff --proto =https --tlsv1.2 --max-redirs 0 --connect-timeout 15 --max-time 60 \
				--max-filesize "$limit" -sS -D - -o - "${extra[@]}" "$url" |
			head -c $((limit + 1)) | od -An -v -tx1 | tr -d ' \n'
	)" || rc=$?
	line=""
	LAB_FETCH_CAPTURED=$((${#hex} / 2))
	if [[ "$auth" == yes ]]; then
		tokhex="$(printf '%s' "$tok" | od -An -v -tx1 | tr -d ' \n')"
		tok=""
		if [[ -n "$tokhex" && "$hex" == *"$tokhex"* ]]; then
			hex="" tokhex=""
			_lf_err "credential reflected by $host"
			return 1
		fi
		tokhex=""
	fi
	if ((${#hex} / 2 > limit)); then
		hex=""
		_lf_err "response above limit ($limit bytes) from $host"
		return 1
	fi
	((rc == 0)) || { hex=""; _lf_err "transfer failed from $host (exit $rc)"; return 1; }
	pre="${hex%%0d0a0d0a*}"
	if [[ "$pre" == "$hex" || $((${#pre} % 2)) -ne 0 ]]; then
		hex=""
		_lf_err "malformed response from $host (no header block)"
		return 1
	fi
	hdrhex="$pre" bodyhex="${hex:${#pre}+8}"
	hex=""
	[[ "$hdrhex" =~ ^(0[9ad]|[2-6][0-9a-f]|7[0-9a-e])*$ ]] || { _lf_err "non-ASCII bytes in the headers from $host"; return 1; }
	text="$(_lf_hex_decode "$hdrhex")"
	nstatus="$(printf '%s\n' "$text" | grep -c '^HTTP/')" || true
	[[ "$nstatus" == 1 ]] || { _lf_err "unexpected status lines from $host ($nstatus)"; return 1; }
	code="$(printf '%s\n' "$text" | awk 'NR == 1 {sub(/\r$/, ""); print $2}')"
	[[ "$code" =~ ^[0-9]{3}$ ]] || { _lf_err "malformed HTTP status from $host"; return 1; }
	LAB_FETCH_HOPS="$host:$code "
	[[ "$code" == 200 ]] || { _lf_err "HTTP $code from $host"; return 1; }
	_lf_sanitize "$text" || return 1
	blen=$((${#bodyhex} / 2))
	if [[ -n "$LAB_FETCH_CLEN" && "$LAB_FETCH_CLEN" != "$blen" ]]; then
		_lf_err "Content-Length $LAB_FETCH_CLEN differs from the body length $blen from $host"
		return 1
	fi
	LAB_FETCH_CODE=200
	if [[ -n "$var" ]]; then
		body="$(_lf_hex_decode "$bodyhex")"
		printf -v "$var" '%s' "$body"
		LAB_FETCH_HEADERS_HEX="$hdrhex"
		return 0
	fi
	mem="$(_lf_hex_decode "$bodyhex" | shasum -a 256 | awk '{print $1}')"
	if [[ -n "$want" && "$mem" != "$want" ]]; then
		_lf_err "downloaded SHA-256 does not match the expected value: nothing written"
		return 1
	fi
	_lf_hex_decode "$bodyhex" >"$out" || { _lf_err "cannot write the response body"; return 1; }
	got="$(_lf_sha256 "$out")"
	[[ "$got" == "$mem" ]] || { rm -f "$out"; _lf_err "written body differs from the bytes received"; return 1; }
}

_lf_memory() {
	local xt="" rc=0
	[[ $- == *x* ]] && xt=yes
	{ set +x; } 2>/dev/null
	_lf_memory_inner "$@" || rc=$?
	[[ -n "$xt" ]] && set -x
	return "$rc"
}

lab_fetch() {
	local url="" init="" redir="" out="" var="" want="" accept="" memory=no limit="" auth=no host
	LAB_FETCH_CODE="" LAB_FETCH_CTYPE="" LAB_FETCH_DIGEST="" LAB_FETCH_CLEN="" LAB_FETCH_HOPS=""
	LAB_FETCH_ERR="" LAB_FETCH_REFUSED_HOST="" LAB_FETCH_HEADERS_HEX="" LAB_FETCH_CAPTURED=""
	while (($#)); do
		case "$1" in
			--url) url="$2"; shift ;;
			--initial-hosts) init="$2"; shift ;;
			--redirect-hosts) redir="$2"; shift ;;
			--out) out="$2"; shift ;;
			--body-to-var) var="$2"; shift ;;
			--sha256) want="$2"; shift ;;
			--accept) accept="$2"; shift ;;
			--limit) limit="$2"; shift ;;
			--memory) memory=yes ;;
			--auth-stdin) auth=yes ;;
			*) _lf_err "lab_fetch: unknown option $1"; return 1 ;;
		esac
		shift
	done
	[[ "$url" =~ ^https://([a-z0-9.-]+)(/|\?|$) ]] || { _lf_err "not an https URL"; return 1; }
	host="${BASH_REMATCH[1]}"
	if [[ -z "$init" ]] || ! _lf_in "$host" "$init"; then
		_lf_err "host $host is not an allowed initial host"
		return 1
	fi
	if [[ -n "$out" && -n "$var" ]] || [[ -z "$out" && -z "$var" ]]; then
		_lf_err "lab_fetch: exactly one of --out and --body-to-var"
		return 1
	fi
	[[ -z "$want" || "$want" =~ ^[0-9a-f]{64}$ ]] || { _lf_err "lab_fetch: malformed --sha256"; return 1; }
	if [[ "$memory" == no ]]; then
		[[ -z "$var" && "$auth" == no ]] || { _lf_err "lab_fetch: --body-to-var and --auth-stdin require --memory"; return 1; }
		_lf_ordinary "$url" "$out" "$redir" "$want" "$accept"
		return
	fi
	[[ -z "$redir" ]] || { _lf_err "lab_fetch: memory mode allows no redirect hosts"; return 1; }
	[[ "$limit" =~ ^[1-9][0-9]*$ ]] || { _lf_err "lab_fetch: memory mode needs --limit"; return 1; }
	[[ -z "$var" || "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { _lf_err "lab_fetch: malformed variable name"; return 1; }
	_lf_memory "$url" "$limit" "$auth" "$out" "$var" "$want" "$accept"
}
