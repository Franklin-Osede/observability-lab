#!/usr/bin/env bash
# shellcheck disable=SC2016 # bash -c scripts are single-quoted on purpose
# Tests for scripts/lib/fetch.sh (SPEC-001 T10b, plan v7 section 5): host
# rules, sanitised fields, header temp files, memory mode (bounded exact
# capture, refusal order, HTTP 200 required, Content-Length optional) and
# credential handling. Fake curl on a closed PATH: no network.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap '[[ -n "${KEEP:-}" ]] || { chmod -R u+w "$WORK" 2>/dev/null; rm -rf "$WORK"; }' EXIT
mkdir -p "$WORK/bin" "$WORK/out" "$WORK/raw" "$WORK/lft"
# shellcheck source=tests/lib/t10b_fixture.sh
source "$ROOT/tests/lib/t10b_fixture.sh"
t10b_fakes "$WORK/bin"
for t in jq bash; do ln -s "$(command -v "$t")" "$WORK/bin/$t"; done
SAFE_PATH="$WORK/bin:/usr/bin:/bin"
export FAKE_LOG="$WORK/calls.log" FAKE_ROUTES="$WORK/routes" FAKE_STDIN_LOG="$WORK/stdin.log" FAKE_ENV_LOG="$WORK/env.log"
FAKE_TOKEN=CANARY-LIB-5e1d0b77
printf '%s' "$FAKE_TOKEN" >"$WORK/token"
export FAKE_TOKEN_FILE="$WORK/token" LAB_FETCH_TMPDIR="$WORK/lft"
: >"$FAKE_STDIN_LOG"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; failc=$((failc + 1)); }
check() { if [[ "$2" == yes ]]; then ok "$1"; else no "$1 (rc=$rc): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"; fi; }

if [[ "$(PATH="$SAFE_PATH" command -v curl)" == "$WORK/bin/curl" ]]; then ok "closed PATH: only the fake curl is reachable"; else no "closed PATH"; exit 1; fi

# lf ARGS...: lab_fetch in a fresh shell; prints the result fields.
LF='source "$1"; shift; rc=0; lab_fetch "$@" || rc=$?
printf "ERR=%s\nCAP=%s\nHOPS=%s\nCT=%s\nDG=%s\nREFUSED=%s\n" "$LAB_FETCH_ERR" "$LAB_FETCH_CAPTURED" "$LAB_FETCH_HOPS" "$LAB_FETCH_CTYPE" "$LAB_FETCH_DIGEST" "$LAB_FETCH_REFUSED_HOST"
[[ -n "${VARNAME:-}" ]] && printf "VAR=%s\n" "${!VARNAME:-}"
exit $rc'
lf() { : >"$FAKE_LOG"; rc=0; out="$(env PATH="$SAFE_PATH" bash -c "$LF" _ "$ROOT/scripts/lib/fetch.sh" "$@" 2>&1)" || rc=$?; }
# lf_auth LINE ARGS...: same, with LINE on standard input.
lf_auth() { local l="$1"; shift; : >"$FAKE_LOG"; rc=0; out="$(printf '%s\n' "$l" | env PATH="$SAFE_PATH" bash -c "$LF" _ "$ROOT/scripts/lib/fetch.sh" "$@" 2>&1)" || rc=$?; }
field() { printf '%s\n' "$out" | sed -n "s/^$1=//p"; }
ncalls() { grep -c '^curl ' "$FAKE_LOG" || true; }
raw() { # NAME: stdin to a raw response file
	cat >"$WORK/raw/$1"
	echo "$WORK/raw/$1"
}
body() { printf '%s' "$2" >"$WORK/raw/$1"; echo "$WORK/raw/$1"; }
fsha() { shasum -a 256 "$1" | awk '{print $1}'; }

TOKURL="https://ghcr.io/token?scope=repository:flannel-io/flannel:pull&service=ghcr.io"
MANURL="https://ghcr.io/v2/flannel-io/flannel/manifests/v0.27.4"
AUTH="Authorization: Bearer $FAKE_TOKEN"
OUT="$WORK/out/m.json"
mem_tok() { lf --url "$TOKURL" --initial-hosts ghcr.io --memory --limit 65536 --body-to-var tokjson; }
mem_man() { rm -f "$OUT"; lf_auth "$AUTH" --url "$MANURL" --initial-hosts ghcr.io --memory --limit 1048576 --auth-stdin --out "$OUT"; }
export VARNAME=tokjson

# ---- ordinary mode: host rules, sanitised fields, temporary files
: >"$FAKE_ROUTES"
echo "https://example.org/a 200 $(body a.txt hello)" >>"$FAKE_ROUTES"
lf --url https://example.org/a --initial-hosts other.org --out "$WORK/out/a"
check "initial host not allowed: refused, zero requests" "$([[ $rc -ne 0 && $(field ERR) == *"not an allowed initial host"* && $(ncalls) == 0 && ! -e $WORK/out/a ]] && echo yes)"
lf --url http://example.org/a --initial-hosts example.org --out "$WORK/out/a"
check "http URL: refused, zero requests" "$([[ $rc -ne 0 && $(field ERR) == "not an https URL" && $(ncalls) == 0 ]] && echo yes)"
lf --url https://example.org/a --initial-hosts example.org --out "$WORK/out/a"
check "allowed host: fetched, header temp file removed" "$([[ $rc -eq 0 && $(cat "$WORK/out/a") == hello && -z $(command ls -A "$WORK/lft") ]] && echo yes)"
echo "https://example.org/r 302 https://evil.example.com/x" >>"$FAKE_ROUTES"
lf --url https://example.org/r --initial-hosts example.org --redirect-hosts good.example.com --out "$WORK/out/r"
check "redirect to an unlisted host: refused, host recorded, not requested, temp file removed" \
	"$([[ $rc -ne 0 && $(field REFUSED) == evil.example.com && $(ncalls) == 1 && -z $(command ls -A "$WORK/lft") && -z $(find "$WORK/out" -name '.part.*') ]] && echo yes)"
printf '%s\n' "https://example.org/h1 302 https://example.org/h2" "https://example.org/h2 302 https://example.org/h3" \
	"https://example.org/h3 302 https://example.org/h4" "https://example.org/h4 302 https://example.org/h5" >>"$FAKE_ROUTES"
lf --url https://example.org/h1 --initial-hosts example.org --redirect-hosts example.org --out "$WORK/out/h"
check "fourth redirect: refused before the fifth request" "$([[ $rc -ne 0 && $(field ERR) == *"more than 3 redirects"* && $(ncalls) == 4 ]] && echo yes)"
echo "https://example.org/rel 301 /elsewhere" >>"$FAKE_ROUTES"
lf --url https://example.org/rel --initial-hosts example.org --redirect-hosts example.org --out "$WORK/out/h"
check "relative Location: refused" "$([[ $rc -ne 0 && $(field ERR) == *"non-https or relative"* && $(ncalls) == 1 ]] && echo yes)"
printf 'Content-Type: text/html bad\n' >"$WORK/raw/h-ct"
echo "https://example.org/ct 200 $WORK/raw/a.txt $WORK/raw/h-ct" >>"$FAKE_ROUTES"
lf --url https://example.org/ct --initial-hosts example.org --out "$WORK/out/ct"
check "malformed Content-Type: refused, nothing written" "$([[ $rc -ne 0 && $(field ERR) == "malformed Content-Type header" && ! -e $WORK/out/ct && -z $(find "$WORK/out" -name '.part.*') ]] && echo yes)"
printf 'Docker-Content-Digest: sha256:XYZ\n' >"$WORK/raw/h-dg"
echo "https://example.org/dg 200 $WORK/raw/a.txt $WORK/raw/h-dg" >>"$FAKE_ROUTES"
lf --url https://example.org/dg --initial-hosts example.org --out "$WORK/out/dg"
check "malformed Docker-Content-Digest: refused" "$([[ $rc -ne 0 && $(field ERR) == "malformed Docker-Content-Digest header" ]] && echo yes)"
lf_auth "$AUTH" --url "$MANURL" --initial-hosts ghcr.io --redirect-hosts other.io --memory --limit 10 --auth-stdin --out "$OUT"
check "--auth-stdin with redirect hosts: refused, zero requests" "$([[ $rc -ne 0 && $(field ERR) == *"allows no redirect hosts"* && $(ncalls) == 0 ]] && echo yes)"
lf_auth "$AUTH" --url "$MANURL" --initial-hosts ghcr.io --auth-stdin --out "$OUT"
check "--auth-stdin without --memory: refused, zero requests" "$([[ $rc -ne 0 && $(field ERR) == *"require --memory"* && $(ncalls) == 0 ]] && echo yes)"
lf --url "$TOKURL" --initial-hosts ghcr.io --body-to-var tokjson
check "--body-to-var without --memory: refused, zero requests" "$([[ $rc -ne 0 && $(field ERR) == *"require --memory"* && $(ncalls) == 0 ]] && echo yes)"
lf_auth "Authorization: Bearer bad token" --url "$MANURL" --initial-hosts ghcr.io --memory --limit 100 --auth-stdin --out "$OUT"
check "malformed credential line: refused, zero requests" "$([[ $rc -ne 0 && $(field ERR) == *"malformed credential line"* && $(ncalls) == 0 ]] && echo yes)"

# ---- memory mode
IDX='{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[]}'
ok_resp() { # NAME BODY-FILE [HEADER-LINES]
	{
		printf 'HTTP/2 200\r\ncontent-type: application/vnd.oci.image.index.v1+json\r\n'
		if [[ -n "${3:-}" ]]; then printf '%s\r\n' "$3"; fi
		printf '\r\n'
		cat "$2"
	} | raw "$1"
}
echo "$TOKURL 302 https://ghcr.io/elsewhere" >"$FAKE_ROUTES"
mem_tok
check "memory mode and a 3xx: refused, no second request" "$([[ $rc -ne 0 && $(field ERR) == "HTTP 302 from ghcr.io" && $(ncalls) == 1 && -z $(field VAR) ]] && echo yes)"

{ printf 'HTTP/2 200\r\n'; for i in $(seq 1 1100); do printf 'x-pad-%04d: %060d\r\n' "$i" 0; done; printf '\r\n{"token":"%s"}' "$FAKE_TOKEN"; } | raw big-hdr >/dev/null
echo "$TOKURL raw $WORK/raw/big-hdr" >"$FAKE_ROUTES"
mem_tok
cap="$(field CAP)"
check "token request, 70 KB of headers: response above limit, at most L+1 bytes retained, no token" \
	"$([[ $rc -ne 0 && $(field ERR) == *"response above limit"* && -n $cap && $cap -le 65537 && -z $(field VAR) ]] && echo yes)"
echo "$TOKURL raw $WORK/raw/big-hdr 23" >"$FAKE_ROUTES"
mem_tok
check "  same with curl exiting non-zero: still response above limit" "$([[ $rc -ne 0 && $(field ERR) == *"response above limit"* ]] && echo yes)"
{ printf 'HTTP/2 200\r\n'; for i in $(seq 1 16500); do printf 'x-pad-%05d: %059d\r\n' "$i" 0; done; printf '\r\n%s' "$IDX"; } | raw big-hdr-man >/dev/null
echo "$MANURL raw $WORK/raw/big-hdr-man" >"$FAKE_ROUTES"
mem_man
cap="$(field CAP)"
check "manifest request, 1.1 MB of headers: response above limit, at most L+1 retained, --out not created" \
	"$([[ $rc -ne 0 && $(field ERR) == *"response above limit"* && $cap -le 1048577 && ! -e $OUT ]] && echo yes)"
head -c 1153434 /dev/zero | tr '\0' 'a' >"$WORK/raw/big-body"
ok_resp big-body-resp "$WORK/raw/big-body" >/dev/null
echo "$MANURL raw $WORK/raw/big-body-resp" >"$FAKE_ROUTES"
mem_man
cap="$(field CAP)"
check "manifest request, 1.1 MB body: response above limit, at most L+1 retained, --out not created" \
	"$([[ $rc -ne 0 && $(field ERR) == *"response above limit"* && $cap -le 1048577 && ! -e $OUT ]] && echo yes)"

printf '{"token":"%s"}' "$FAKE_TOKEN" >"$WORK/raw/tok.json"
printf '%s' "$IDX" >"$WORK/raw/idx.json"
for code in 401 403 500; do
	{ printf 'HTTP/2 %s\r\ncontent-type: application/json\r\n\r\n' "$code"; cat "$WORK/raw/tok.json"; } | raw "tok-$code" >/dev/null
	echo "$TOKURL raw $WORK/raw/tok-$code" >"$FAKE_ROUTES"
	mem_tok
	check "token request, HTTP $code with a token-shaped body: refused, no token" "$([[ $rc -ne 0 && $(field ERR) == "HTTP $code from ghcr.io" && -z $(field VAR) && $(ncalls) == 1 ]] && echo yes)"
	{ printf 'HTTP/2 %s\r\ncontent-type: application/vnd.oci.image.index.v1+json\r\n\r\n' "$code"; cat "$WORK/raw/idx.json"; } | raw "man-$code" >/dev/null
	echo "$MANURL raw $WORK/raw/man-$code" >"$FAKE_ROUTES"
	mem_man
	check "manifest request, HTTP $code with a valid index body: refused, --out not created" "$([[ $rc -ne 0 && $(field ERR) == "HTTP $code from ghcr.io" && ! -e $OUT && $(ncalls) == 1 ]] && echo yes)"
done

ok_resp no-cl "$WORK/raw/idx.json" >/dev/null
echo "$MANURL raw $WORK/raw/no-cl" >"$FAKE_ROUTES"
mem_man
check "valid response without Content-Length: accepted, bytes equal the fake's" "$([[ $rc -eq 0 && $(fsha "$OUT") == "$(fsha "$WORK/raw/idx.json")" && $(field CT) == application/vnd.oci.image.index.v1+json ]] && echo yes)"
ok_resp cl-bad "$WORK/raw/idx.json" "content-length: 5" >/dev/null
echo "$MANURL raw $WORK/raw/cl-bad" >"$FAKE_ROUTES"
mem_man
check "Content-Length different from the body length: refused" "$([[ $rc -ne 0 && $(field ERR) == *"Content-Length 5 differs"* && ! -e $OUT ]] && echo yes)"
printf 'a\0b{"x":1}\n\n' >"$WORK/raw/nul.bin"
ok_resp nul "$WORK/raw/nul.bin" "content-length: $(wc -c <"$WORK/raw/nul.bin" | tr -d ' ')" >/dev/null
echo "$MANURL raw $WORK/raw/nul" >"$FAKE_ROUTES"
mem_man
check "body with a NUL byte and trailing newlines: exact capture" "$([[ $rc -eq 0 && $(fsha "$OUT") == "$(fsha "$WORK/raw/nul.bin")" ]] && echo yes)"
echo "$MANURL raw $WORK/raw/no-cl 18" >"$FAKE_ROUTES"
mem_man
check "partial transfer (curl exit 18): transfer failed, --out not created" "$([[ $rc -ne 0 && $(field ERR) == *"transfer failed"* && ! -e $OUT ]] && echo yes)"
{ printf 'HTTP/1.1 100 Continue\r\n\r\nHTTP/2 200\r\ncontent-type: application/json\r\n\r\n'; cat "$WORK/raw/idx.json"; } | raw two-status >/dev/null
echo "$MANURL raw $WORK/raw/two-status" >"$FAKE_ROUTES"
mem_man
check "a body that starts like a second status block: refused (no 2xx with the expected media)" "$([[ $rc -ne 0 && ! -e $OUT ]] && echo yes)"
{ printf 'HTTP/2 200\r\ncontent-type: application/json\r\nHTTP/2 200\r\n\r\n'; cat "$WORK/raw/idx.json"; } | raw two-status-b >/dev/null
echo "$MANURL raw $WORK/raw/two-status-b" >"$FAKE_ROUTES"
mem_man
check "second status line in the header block: unexpected status lines" "$([[ $rc -ne 0 && $(field ERR) == *"unexpected status lines"* && ! -e $OUT ]] && echo yes)"
{ printf 'HTTP/2 200\r\nx-name: caf\xc3\xa9\r\n\r\n'; cat "$WORK/raw/idx.json"; } | raw non-ascii >/dev/null
echo "$MANURL raw $WORK/raw/non-ascii" >"$FAKE_ROUTES"
mem_man
check "non-ASCII bytes in the headers: refused" "$([[ $rc -ne 0 && $(field ERR) == *"non-ASCII"* && ! -e $OUT ]] && echo yes)"

# ---- credential
{ printf 'HTTP/2 200\r\nx-echo: %s\r\n\r\n' "$FAKE_TOKEN"; cat "$WORK/raw/idx.json"; } | raw refl-hdr >/dev/null
echo "$MANURL raw $WORK/raw/refl-hdr" >"$FAKE_ROUTES"
mem_man
check "credential reflected in a header: refused, --out not created, value not printed" \
	"$([[ $rc -ne 0 && $(field ERR) == "credential reflected by ghcr.io" && ! -e $OUT && $out != *"$FAKE_TOKEN"* ]] && echo yes)"
{ printf 'HTTP/2 200\r\ncontent-type: application/json\r\n\r\n{"echo":"%s"}' "$FAKE_TOKEN"; } | raw refl-body >/dev/null
echo "$MANURL raw $WORK/raw/refl-body" >"$FAKE_ROUTES"
mem_man
check "credential reflected in the body: refused, body never reaches --out" "$([[ $rc -ne 0 && $(field ERR) == "credential reflected by ghcr.io" && ! -e $OUT ]] && echo yes)"
{ printf 'HTTP/2 200\r\ncontent-type: application/json\r\n\r\n'; cat "$WORK/raw/big-body"; printf '%s' "$FAKE_TOKEN"; } | raw refl-big >/dev/null
echo "$MANURL raw $WORK/raw/refl-big" >"$FAKE_ROUTES"
mem_man
check "oversized response: the size refusal comes first unless the retained bytes reflect the token" "$([[ $rc -ne 0 && $(field ERR) == *"response above limit"* ]] && echo yes)"

: >"$FAKE_STDIN_LOG" ; : >"$FAKE_ENV_LOG"
echo "$MANURL raw $WORK/raw/no-cl" >"$FAKE_ROUTES"
export FAKE_SCAN_DIRS="$WORK/out $WORK/lft"
rm -f "$OUT"
rc=0
out="$(printf '%s\n' "$AUTH" | env PATH="$SAFE_PATH" bash -c 'exec 7>"$2"; BASH_XTRACEFD=7; set -x; source "$1"; lab_fetch --url "$3" --initial-hosts ghcr.io --memory --limit 1048576 --auth-stdin --out "$4"; echo trace-restored >/dev/null' \
	_ "$ROOT/scripts/lib/fetch.sh" "$WORK/trace" "$MANURL" "$OUT" 2>&1)" || rc=$?
unset FAKE_SCAN_DIRS
check "credential under bash -x: request made, token absent from the trace, arguments, environment and disk during the call" \
	"$([[ $rc -eq 0 && -s $WORK/trace ]] && ! grep -qF "$FAKE_TOKEN" "$WORK/trace" "$FAKE_LOG" "$FAKE_ENV_LOG" && [[ $out != *"$FAKE_TOKEN"* ]] && ! grep -q VIOLATION "$FAKE_LOG" && echo yes)"
check "  token present only on curl's standard input, only for ghcr.io" \
	"$([[ $(grep -cF "$FAKE_TOKEN" "$FAKE_STDIN_LOG") -ge 1 ]] && ! grep -vF "$FAKE_TOKEN" "$FAKE_STDIN_LOG" | grep -q . && ! awk -F'\t' '$1 != "ghcr.io"' "$FAKE_STDIN_LOG" | grep -q . && echo yes)"
check "  tracing restored after the credential section" "$(grep -q 'echo trace-restored' "$WORK/trace" && echo yes)"
check "memory mode: curl output always a pipe (no violation recorded)" "$(! grep -q 'VIOLATION' "$FAKE_LOG" && echo yes)"

echo "fetch library tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
