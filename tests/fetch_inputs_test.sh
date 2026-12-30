#!/usr/bin/env bash
# Tests for scripts/cluster/fetch-inputs.sh (SPEC-001 T10a). Fake curl on a
# closed PATH (the real curl is unreachable): no network.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/content"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
# shellcheck source=tests/lib/pins_fixture.sh
source "$ROOT/tests/lib/pins_fixture.sh"
lab_fixture "$WORK/root"
pins_fixture
CACHE="$LAB_ROOT/bin/cache"
cp -R "$CACHE" "$WORK/cache.good"

# Fake curl: routes in $FAKE_ROUTES, lines "URL CODE ARG": for 200, ARG is a
# file whose content is served; for 3xx, ARG is the Location header.
cat >"$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >>"$FAKE_LOG"
# Every hop: -q first (no user curlrc) and --globoff (URL used literally).
[[ ${1:-} == -q && " $* " == *" --globoff "* ]] || { echo "fake curl: -q must come first and --globoff must be set" >&2; exit 2; }
o="" d="" w="" url=""
while (($#)); do
	case $1 in
		-o) o=$2; shift ;;
		-D) d=$2; shift ;;
		-w) w=$2; shift ;;
		--proto | --max-redirs | --connect-timeout | --max-time) shift ;;
		-*) ;;
		*) url=$1 ;;
	esac
	shift
done
line=$(awk -v u="$url" '$1 == u' "$FAKE_ROUTES" | head -1)
[[ -n "$line" ]] || { echo "curl: (6) Could not resolve host" >&2; exit 6; }
read -r _ code arg <<<"$line"
if [[ $code == 200 ]]; then
	cat "$arg" >"$o"; printf 'HTTP/1.1 200 OK\r\n\r\n' >"$d"
else
	: >"$o"; printf 'HTTP/1.1 %s Found\r\nLocation: %s\r\n\r\n' "$code" "$arg" >"$d"
fi
[[ $w == '%{http_code}' ]] && printf '%s' "$code"
exit 0
FAKE
chmod +x "$WORK/bin/curl"
for t in jq bash; do ln -s "$(command -v "$t")" "$WORK/bin/$t"; done
SAFE_PATH="$WORK/bin:/usr/bin:/bin"
export FAKE_LOG="$WORK/calls.log" FAKE_ROUTES="$WORK/routes"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
no() { echo "FAIL  $1"; failc=$((failc + 1)); }
check() { if [[ "$2" == yes ]]; then ok "$1"; else no "$1 (rc=$rc): $out"; fi; }

if [[ "$(PATH="$SAFE_PATH" command -v curl)" == "$WORK/bin/curl" ]]; then ok "closed PATH: only the fake curl is reachable"; else no "closed PATH"; exit 1; fi

url_of() { local v="PIN_URL_$1"; echo "${!v}"; }
cached() { local sha; sha="$(sed -n "s/^${1}_SHA256=//p" "$PIN_DEF")"; echo "$CACHE/$sha/$(basename "$(url_of "$1")")"; }
content_file() { local v="PIN_CONTENT_$1"; printf '%s' "${!v}" >"$WORK/content/$1"; echo "$WORK/content/$1"; }
# direct_routes: every input served directly with its correct content.
direct_routes() { local p; : >"$FAKE_ROUTES"; for p in "${PIN_INPUTS[@]}"; do echo "$(url_of "$p") 200 $(content_file "$p")" >>"$FAKE_ROUTES"; done; }
empty_cache() { rm -rf "$CACHE"; mkdir -p "$CACHE"; }
run() { : >"$FAKE_LOG"; rc=0; out="$(env PATH="$SAFE_PATH" bash "$ROOT/scripts/cluster/fetch-inputs.sh" "$@" 2>&1)" || rc=$?; }
leftovers() { find "$CACHE" -name '.part.*' | wc -l | tr -d ' '; }

# ---- downloads
empty_cache; direct_routes; run
check "all inputs fetched directly: cached, closure passes" \
	"$([[ $rc -eq 0 ]] && bash -c "source '$ROOT/scripts/lib/guard.sh' && lab_check_host_closure" 2>/dev/null && echo yes)"
check "  every request: -q first, --globoff, https only, no automatic redirects, no --location" \
	"$([[ -s $FAKE_LOG ]] && ! grep -v '^curl -q ' "$FAKE_LOG" | grep -q . && ! grep -v -- ' --globoff ' "$FAKE_LOG" | grep -q . && ! grep -v -- '--proto =https' "$FAKE_LOG" | grep -q . && ! grep -v -- '--max-redirs 0' "$FAKE_LOG" | grep -q . && ! grep -Eq -- ' (-L|--location)( |$)' "$FAKE_LOG" && echo yes)"
check "  one request per input (nine: no apt key since T11d), the five Kubernetes packages at their exact URLs" \
	"$([[ $(wc -l <"$FAKE_LOG" | tr -d ' ') -eq 9 ]] && for f in kubeadm_1.37.2-1.1 kubelet_1.37.2-1.1 kubectl_1.37.2-1.1 cri-tools_1.37.0-1.1 kubernetes-cni_1.7.1-1.1; do
		grep -qE " https://pkgs\.k8s\.io/core:/stable:/v1\.37/deb/arm64/${f}_arm64\.deb$" "$FAKE_LOG" || exit 1
	done && echo yes)"
run
check "everything already cached: zero requests" "$([[ $rc -eq 0 && ! -s $FAKE_LOG ]] && echo yes)"

empty_cache; direct_routes
R=https://release-assets.githubusercontent.com/github-production-release-asset/1/containerd
sedi "s#^$(url_of OBS_CONTAINERD) .*#$(url_of OBS_CONTAINERD) 302 $R#" "$FAKE_ROUTES"
echo "$R 200 $(content_file OBS_CONTAINERD)" >>"$FAKE_ROUTES"
run OBS_CONTAINERD
check "GitHub release redirect to an allowed host: cached, hops reported" \
	"$([[ $rc -eq 0 && -f "$(cached OBS_CONTAINERD)" && $out == *"hop 1: release-assets.githubusercontent.com -> HTTP 200"* ]] && echo yes)"
check "  both hops: curl -q first and --globoff" \
	"$([[ $(grep -cE '^curl -q( | .* )--globoff ' "$FAKE_LOG") -eq 2 && $(wc -l <"$FAKE_LOG" | tr -d ' ') -eq 2 ]] && echo yes)"

# Amendment A4, T11d: the apt key is no longer a file input; it is not
# requested, by name or by default.
empty_cache; direct_routes
run OBS_K8S_APT_KEY
check "the apt key named as an input: refused, zero requests" "$([[ $rc -ne 0 && $out == *"unknown input 'OBS_K8S_APT_KEY'"* && ! -s $FAKE_LOG ]] && echo yes)"
empty_cache; direct_routes
run
check "empty cache, every input: the apt key URL is not requested" "$([[ $rc -eq 0 ]] && ! grep -qF "$(url_of OBS_K8S_APT_KEY)" "$FAKE_LOG" && echo yes)"

# Amendment A4: each package goes through the redirect policy.
pkg_redirect() { # PREFIX: its URL redirects to the upstream CDN
	empty_cache; direct_routes
	K="https://prod-cdn.packages.k8s.io/repositories/isv:/kubernetes:/core:/stable:/v1.37/deb/arm64/$(basename "$(url_of "$1")")"
	sedi "s#^$(url_of "$1") .*#$(url_of "$1") 302 $K#" "$FAKE_ROUTES"
	echo "$K 200 $(content_file "$1")" >>"$FAKE_ROUTES"
	run "$1"
}
for p in OBS_PKG_KUBEADM OBS_PKG_KUBELET OBS_PKG_KUBECTL OBS_PKG_CRI_TOOLS OBS_PKG_KUBERNETES_CNI; do
	pkg_redirect "$p"
	check "$p redirect to prod-cdn.packages.k8s.io: cached, nothing else requested" \
		"$([[ $rc -eq 0 && -f "$(cached "$p")" && $(wc -l <"$FAKE_LOG" | tr -d ' ') -eq 2 ]] && echo yes)"
done

# ---- refusals
redirect_case() { # NAME PREFIX LOCATION EXPECTED-TEXT
	empty_cache; direct_routes
	sedi "s#^$(url_of "$2") .*#$(url_of "$2") 302 $3#" "$FAKE_ROUTES"
	echo "$3 200 $(content_file "$2")" >>"$FAKE_ROUTES"
	run "$2"
	check "$1" "$([[ $rc -ne 0 && $out == *"$4"* && ! -e "$(cached "$2")" && $(leftovers) -eq 0 ]] && ! grep -qF -- "$3" "$FAKE_LOG" && echo yes)"
}
redirect_case "redirect to a foreign host: refused, never requested" OBS_CONTAINERD \
	https://evil.example.com/containerd.tar.gz "redirect to host evil.example.com is not allowed"
redirect_case "Ubuntu image redirect (no redirect host allowed): refused" OBS_IMAGE \
	https://release-assets.githubusercontent.com/x.img "redirect to host release-assets.githubusercontent.com is not allowed"
redirect_case "Kubernetes package redirect to another host (one allowed only for GitHub): refused" OBS_PKG_KUBELET \
	https://objects.githubusercontent.com/kubelet.deb "redirect to host objects.githubusercontent.com is not allowed"
redirect_case "redirect downgraded to http: refused" OBS_RUNC \
	http://objects.githubusercontent.com/runc "non-https or relative"
redirect_case "relative redirect: refused" OBS_RUNC /download/runc "non-https or relative"

empty_cache; direct_routes
H=https://objects.githubusercontent.com/hop
sedi "s#^$(url_of OBS_RUNC) .*#$(url_of OBS_RUNC) 302 ${H}1#" "$FAKE_ROUTES"
printf '%s\n' "${H}1 302 ${H}2" "${H}2 302 ${H}3" "${H}3 302 ${H}4" "${H}4 200 $(content_file OBS_RUNC)" >>"$FAKE_ROUTES"
run OBS_RUNC
check "more than 3 redirects: refused before the 4th hop is requested" \
	"$([[ $rc -ne 0 && $out == *"more than 3 redirects"* && ! -e "$(cached OBS_RUNC)" ]] && ! grep -qF "${H}4" "$FAKE_LOG" && echo yes)"

empty_cache; direct_routes
printf 'tampered' >"$WORK/content/tampered"
sedi "s#^$(url_of OBS_CONTAINERD_UNIT) .*#$(url_of OBS_CONTAINERD_UNIT) 200 $WORK/content/tampered#" "$FAKE_ROUTES"
run OBS_CONTAINERD_UNIT
check "checksum mismatch: file discarded, nothing left in the cache" \
	"$([[ $rc -ne 0 && $out == *"does not match the pin"* && ! -e "$(cached OBS_CONTAINERD_UNIT)" && $(leftovers) -eq 0 ]] && echo yes)"

empty_cache; direct_routes
sedi "s#^$(url_of OBS_PKG_KUBEADM) .*#$(url_of OBS_PKG_KUBEADM) 200 $WORK/content/tampered#" "$FAKE_ROUTES"
run OBS_PKG_KUBEADM
check "Kubernetes package with another SHA-256: file discarded, nothing left in the cache" \
	"$([[ $rc -ne 0 && $out == *"OBS_PKG_KUBEADM: "*"does not match the pin"* && ! -e "$(cached OBS_PKG_KUBEADM)" && $(leftovers) -eq 0 ]] && echo yes)"

empty_cache; direct_routes; run OBS_BOGUS
check "unknown input: refused by name, zero requests" "$([[ $rc -ne 0 && $out == *"unknown input 'OBS_BOGUS'"* && ! -s $FAKE_LOG ]] && echo yes)"

cp "$PIN_DEF" "$WORK/def.good"; pins_set OBS_RUNC_SHA256; run
check "pins incomplete: refused, zero requests" "$([[ $rc -ne 0 && $out == *"missing key OBS_RUNC_SHA256"* && ! -s $FAKE_LOG ]] && echo yes)"
cp "$WORK/def.good" "$PIN_DEF"

cp "$PIN_DEF" "$WORK/def.before"; empty_cache; direct_routes; run
check "fetch never edits cluster/obs-cluster.env" "$(cmp -s "$PIN_DEF" "$WORK/def.before" && echo yes)"

echo "fetch-inputs tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
