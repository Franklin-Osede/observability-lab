#!/usr/bin/env bash
# Fixture for the T10b tests (fetch library, resolver, evidence wrapper).
# Everything here is FAKE: no network, no GnuPG, made-up keys and digests.
#
# t10b_fakes BINDIR   writes fake curl, gpg, gpgv, ar, tar, zstd and git into
#                     BINDIR (put it first on a closed PATH).
# t10b_world DIR      writes a consistent fake upstream (every response of
#                     R1-R60) under DIR/r and its routes into $FAKE_ROUTES.
#
# Fake curl routes ($FAKE_ROUTES, last matching line wins, so a test can
# override a route by appending): "URL CODE ARG [HDRFILE]".
#   200/4xx/5xx  ARG is the body file; HDRFILE holds extra header lines.
#   3xx          ARG is the Location value.
#   raw          memory mode only: ARG holds the exact response bytes
#                (status line, headers, body); HDRFILE is curl's exit code.
#   fail         ARG is curl's exit code; the full URL is written to stderr
#                (worst case for curl's own error text).
# ghcr.io requests must use memory mode (-D - -o - into a pipe); a /v2/
# request without "Authorization: Bearer <token in FAKE_TOKEN_FILE>" on
# stdin gets 401.
# Logs: FAKE_LOG (arguments; also VIOLATION lines), FAKE_STDIN_LOG (host
# and stdin line), FAKE_ENV_LOG (environment of each call). FAKE_LOCK_DIRS
# are made non-writable at the first ghcr.io request; FAKE_SCAN_DIRS are
# searched for the canary at every request.
# FAKE_LITTER=URL: that ordinary request also leaves a stray .part.litter
# next to its output file (a temporary file left in staging).

t10b_fakes() {
	local b="$1"
	cat >"$b/curl" <<'FAKE'
#!/usr/bin/env bash
[[ ${1:-} == --version ]] && { echo "curl 8.7.1 (fake)"; exit 0; }
printf 'curl %s\n' "$*" >>"$FAKE_LOG"
env >>"${FAKE_ENV_LOG:-/dev/null}"
[[ ${1:-} == -q && " $* " == *" --globoff "* ]] || { echo "fake curl: -q must come first and --globoff must be set" >&2; exit 2; }
o="" d="" w="" url="" stdin_hdr=""
while (($#)); do
	case $1 in
		-o) o=$2; shift ;;
		-D) d=$2; shift ;;
		-w) w=$2; shift ;;
		-H | --header) [[ $2 == @- ]] && stdin_hdr=yes; shift ;;
		--proto | --max-redirs | --connect-timeout | --max-time | --max-filesize) shift ;;
		-*) ;;
		*) url=$1 ;;
	esac
	shift
done
host=${url#https://}; host=${host%%/*}; host=${host%%\?*}
memory=""
[[ $o == - && $d == - ]] && memory=yes
if [[ -n $memory ]]; then
	[[ -p /dev/stdout ]] || { echo "VIOLATION: memory mode stdout is not a pipe" >>"$FAKE_LOG"; exit 2; }
	# shellcheck disable=SC2086 # list of directories
	[[ -n ${FAKE_LOCK_DIRS:-} && $host == ghcr.io ]] && chmod a-w $FAKE_LOCK_DIRS
elif [[ $host == ghcr.io ]]; then
	echo "VIOLATION: ghcr.io request not in memory mode" >>"$FAKE_LOG"; exit 2
fi
# The expected token is read from FAKE_TOKEN_FILE (never from the
# environment, so the environment log can prove it is not exported).
want_tok=""
[[ -n ${FAKE_TOKEN_FILE:-} && -f $FAKE_TOKEN_FILE ]] && want_tok=$(cat "$FAKE_TOKEN_FILE")
# FAKE_SCAN_DIRS: directories that must not hold the canary while a request runs.
if [[ -n ${FAKE_SCAN_DIRS:-} && -n $want_tok ]]; then
	# shellcheck disable=SC2086 # list of directories
	grep -rqF -- "$want_tok" $FAKE_SCAN_DIRS 2>/dev/null && echo "VIOLATION: canary on disk during a request to $host" >>"$FAKE_LOG"
fi
cred=""
if [[ -n $stdin_hdr ]]; then
	IFS= read -r cred || true
	printf '%s\t%s\n' "$host" "$cred" >>"$FAKE_STDIN_LOG"
fi
line=$(awk -v u="$url" '$1 == u' "$FAKE_ROUTES" | tail -1)
[[ -n $line ]] || { echo "curl: (6) Could not resolve host: $host" >&2; exit 6; }
read -r _ code arg hfile <<<"$line"
[[ -n ${FAKE_LITTER:-} && $url == "$FAKE_LITTER" && -n $o && $o != - ]] && : >"$(dirname "$o")/.part.litter"
if [[ $code == fail ]]; then echo "curl: ($arg) simulated failure for $url" >&2; exit "$arg"; fi
if [[ $code == raw ]]; then
	[[ -n $memory ]] || { echo "fake curl: raw route needs memory mode" >&2; exit 2; }
	cat "$arg"
	exit "${hfile:-0}"
fi
if [[ $host == ghcr.io && $url == */v2/* && ( -z $want_tok || $cred != "Authorization: Bearer $want_tok" ) ]]; then
	code=401 arg=/dev/null hfile=""
fi
body=$arg loc=""
if [[ $code == 3* ]]; then body=/dev/null loc=$arg; fi
hdr() {
	printf 'HTTP/1.1 %s X\r\n' "$code"
	[[ -n $loc ]] && printf 'Location: %s\r\n' "$loc"
	[[ -n $hfile ]] && while IFS= read -r h; do printf '%s\r\n' "$h"; done <"$hfile"
	printf 'Content-Length: %s\r\n\r\n' "$(wc -c <"$body" | tr -d ' ')"
}
if [[ -n $memory ]]; then
	hdr
	cat "$body"
else
	hdr >"$d"
	cat "$body" >"$o"
	[[ $w == '%{http_code}' ]] && printf '%s' "$code"
fi
exit 0
FAKE
	cat >"$b/gpg" <<'FAKE'
#!/usr/bin/env bash
# Fake gpg. Key files: "FAKEKEY" then lines "pub:<validity>:<expiry>:<FPR>".
home="" mode="" file=""
while (($#)); do
	case $1 in
		--homedir) home=$2; shift ;;
		--show-keys) mode=show ;;
		--import) mode=import ;;
		--export) mode=export ;;
		--list-keys) mode=list ;;
		--version) echo "gpg (GnuPG) fake"; exit 0 ;;
		-*) ;;
		*) file=$1 ;;
	esac
	shift
done
[[ -n $home && -d $home ]] || { echo "fake gpg: --homedir with an existing directory is required" >&2; exit 2; }
colons() { grep '^pub:' "$1" | while IFS=: read -r _ val exp fpr; do
	printf 'pub:%s:4096:1:%s:1600000000:%s::-:::scESC:\n' "${val:--}" "${fpr:24}" "$exp"
	printf 'fpr:::::::::%s:\n' "$fpr"
done; }
case $mode in
	show) [[ $(head -1 "$file") == FAKEKEY ]] || exit 2; colons "$file" ;;
	import) [[ $(head -1 "$file") == FAKEKEY ]] || exit 2; grep '^pub:' "$file" >>"$home/pubring" ;;
	export) [[ -s $home/pubring ]] || exit 2; echo FAKEKEYRING; cat "$home/pubring" ;;
	list) colons "$home/pubring" ;;
	*) exit 2 ;;
esac
FAKE
	cat >"$b/gpgv" <<'FAKE'
#!/usr/bin/env bash
# Fake gpgv. Detached signature: "FAKESIG primary=<FPR> signer=<FPR> sha=<sha256 of data>".
# Clearsigned: first line "FAKECLEARSIG ..." with sha of the rest. Optional
# fields: status=<KEYWORD> (emitted), validsig=<n>, exit=<code>, text=empty
# (no signed text written). Like GnuPG 2.5.24: status lines go to the
# --status-fd descriptor; "--output -" writes the signed text to stdout,
# "--output FILE" writes FILE.part and never FILE.
printf 'gpgv %s\n' "$*" >>"${FAKE_LOG:-/dev/null}.gpgv"
home="" out="" keyring="" sfd=2 pos=()
while (($#)); do
	case $1 in
		--homedir) home=$2; shift ;;
		--status-fd) sfd=$2; shift ;;
		--output) out=$2; shift ;;
		--keyring) keyring=$2; shift ;;
		--version) echo "gpgv (GnuPG) fake"; exit 0 ;;
		-*) ;;
		*) pos+=("$1") ;;
	esac
	shift
done
[[ -n $home && -n $keyring ]] || { echo "fake gpgv: --homedir and --keyring are required" >&2; exit 2; }
sig=${pos[0]} data=${pos[1]:-}
first=$(head -1 "$sig")
field() { printf '%s\n' "$first" | tr ' ' '\n' | sed -n "s/^$1=//p"; }
primary=$(field primary) signer=$(field signer) want=$(field sha) status=$(field status) nv=$(field validsig) ex=$(field exit) text=$(field text)
st() { echo "$*" >&"$sfd"; }
case $first in
	FAKECLEARSIG*) got=$(tail -n +2 "$sig" | shasum -a 256 | awk '{print $1}') ;;
	FAKESIG*) got=$(shasum -a 256 "$data" | awk '{print $1}') ;;
	*) st "[GNUPG:] NODATA 1"; exit 2 ;;
esac
grep -q "^pub:[^:]*:[^:]*:$primary\$" "$keyring" || { st "[GNUPG:] NO_PUBKEY ${primary:24}"; exit 2; }
[[ $got == "$want" ]] || { st "[GNUPG:] BADSIG ${signer:24} fake"; exit 1; }
st "[GNUPG:] NEWSIG"
[[ -n $status ]] && st "[GNUPG:] $status ${signer:24} fake"
st "[GNUPG:] GOODSIG ${signer:24} fake"
for ((i = 0; i < ${nv:-1}; i++)); do st "[GNUPG:] VALIDSIG $signer 2026-12-01 1764547200 0 4 0 1 10 00 $primary"; done
if [[ -n $out && $text != empty ]]; then
	if [[ $out == - ]]; then tail -n +2 "$sig"; else tail -n +2 "$sig" >"$out.part"; fi
fi
exit "${ex:-0}"
FAKE
	cat >"$b/ar" <<'FAKE'
#!/usr/bin/env bash
# Fake ar. .deb: first line "FAKEDEB <member>...", the rest is the member's bytes.
read -r tag members <<<"$(head -1 "$2")"
[[ $tag == FAKEDEB ]] || { echo "ar: not an archive" >&2; exit 1; }
case $1 in
	t) printf '%s\n' debian-binary control.tar.xz $members ;;
	p) [[ " $members " == *" $3 "* ]] || exit 1; tail -n +2 "$2" ;;
	*) exit 1 ;;
esac
FAKE
	cat >"$b/tar" <<'FAKE'
#!/usr/bin/env bash
[[ ${1:-} == --version ]] && { echo "bsdtar 3.5.3 - fake"; exit 0; }
[[ "$*" == "-tf -" ]] || { echo "fake tar: only -tf -" >&2; exit 2; }
IFS= read -r l; [[ $l == FAKETAR ]] || { echo "tar: unrecognized archive format" >&2; exit 1; }
cat
FAKE
	cat >"$b/zstd" <<'FAKE'
#!/usr/bin/env bash
[[ ${1:-} == --version ]] && { echo "zstd fake"; exit 0; }
[[ "$*" == "-dc" ]] || exit 2
IFS= read -r l; [[ $l == FAKEZST ]] || exit 1
cat
FAKE
	cat >"$b/git" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
	*"rev-parse HEAD"*) echo 0123456789abcdef0123456789abcdef01234567 ;;
	*"status --porcelain"*) printf '%s' "${FAKE_GIT_STATUS:-}" ;;
	*) exit 1 ;;
esac
FAKE
	chmod +x "$b/curl" "$b/gpg" "$b/gpgv" "$b/ar" "$b/tar" "$b/zstd" "$b/git"
}

# ---- fake upstream

T10B_UFPR=D2EB44626FDDC30B513D5BB71A5D6C4C7DB87C81
T10B_USUB=1111222233334444555566667777888899990000
T10B_KFPR=2222333344445555666677778888999900001111
T10B_RUNC1=AAAA1111BBBB2222CCCC3333DDDD4444EEEE5555
T10B_RUNC2=FFFF6666AAAA7777BBBB8888CCCC9999DDDD0000
T10B_CC=c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0c0
T10B_CR=d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1d1
T10B_CK=e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2e2
T10B_CP=f3f3f3f3f3f3f3f3f3f3f3f3f3f3f3f3f3f3f3f3
T10B_D=20261201
T10B_F=v0.27.4
T10B_P=v1.7.1-flannel1
T10B_A=2.66.1 # as in the real v1.37.2 e2e manifest (G3a run 3)
T10B_APT=https://pkgs.k8s.io/core:/stable:/v1.37/deb
T10B_CDN=https://prod-cdn.packages.k8s.io/repositories/isv:/kubernetes:/core:/stable:/v1.37/deb
T10B_UB=https://cloud-images.ubuntu.com/releases/noble
T10B_IMG=ubuntu-24.04-server-cloudimg-arm64

t10b_sha() { shasum -a 256 "$1" | awk '{print $1}'; }

# t10b_put NAME: stdin into DIR/r/NAME; prints the path.
t10b_put() {
	cat >"$T10B_R/$1"
	echo "$T10B_R/$1"
}
t10b_route() { echo "$*" >>"$FAKE_ROUTES"; }

# t10b_set_body URL FILE [HDRFILE]: (re)route URL to a 200 with FILE.
t10b_set_body() { t10b_route "$1 200 $2 ${3:-}"; }

t10b_world() {
	T10B_R="$1/r"
	mkdir -p "$T10B_R"
	: >"$FAKE_ROUTES"
	local f g tok
	# ---- Ubuntu (R1-R5, R56)
	f="$(printf 'FAKEKEY\npub:-::%s\n' "$T10B_UFPR" | t10b_put ubuntu.key)"
	t10b_set_body "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x$T10B_UFPR" "$f"
	f="$(printf '<a href="release-20261120/">release-20261120/</a>\n<a href="release-%s/">release-%s/</a>\n<a href="release/">release/</a>\n' "$T10B_D" "$T10B_D" | t10b_put listing.html)"
	t10b_set_body "$T10B_UB/" "$f"
	T10B_IMG_FILE="$(printf 'fake ubuntu cloud image bytes\n' | t10b_put image.img)"
	T10B_MAN_FILE="$(printf 'linux-image-6.8.0-90-generic\t6.8.0-90.91\nlinux-image-virtual\t6.8.0.90.91\nopenssh-server\t1:9.6p1\n' | t10b_put image.manifest)"
	t10b_ubuntu_sums
	t10b_set_body "$T10B_UB/release-$T10B_D/$T10B_IMG.manifest" "$T10B_MAN_FILE"
	t10b_set_body "$T10B_UB/release-$T10B_D/$T10B_IMG.img" "$T10B_IMG_FILE"

	# ---- Kubernetes apt (R6-R10)
	T10B_K8S_KEY="$(printf 'FAKEKEY\npub:-::%s\n' "$T10B_KFPR" | t10b_put Release.key)"
	t10b_set_body "$T10B_APT/Release.key" "$T10B_K8S_KEY"
	t10b_cni_deb xz "bridge host-local loopback portmap ptp"
	t10b_packages ""
	t10b_set_body "$T10B_APT/arm64/kubernetes-cni_1.7.1-1.1_arm64.deb" "$T10B_DEB"

	# ---- containerd (R11-R15, R29, R54)
	T10B_TGZ="$(printf 'fake containerd tarball\n' | t10b_put containerd.tgz)"
	f="$(printf '%s  containerd-2.2.1-linux-arm64.tar.gz\n' "$(t10b_sha "$T10B_TGZ")" | t10b_put containerd.sha256sum)"
	t10b_release containerd/containerd v2.2.1 "containerd-2.2.1-linux-arm64.tar.gz=$T10B_TGZ" "containerd-2.2.1-linux-arm64.tar.gz.sha256sum=$f"
	t10b_ref containerd/containerd v2.2.1 "$T10B_CC"
	t10b_route "https://github.com/containerd/containerd/releases/download/v2.2.1/containerd-2.2.1-linux-arm64.tar.gz.sha256sum 302 https://release-assets.githubusercontent.com/c/sum"
	t10b_set_body "https://release-assets.githubusercontent.com/c/sum" "$f"
	t10b_route "https://github.com/containerd/containerd/releases/download/v2.2.1/containerd-2.2.1-linux-arm64.tar.gz 302 https://release-assets.githubusercontent.com/c/tgz"
	t10b_set_body "https://release-assets.githubusercontent.com/c/tgz" "$T10B_TGZ"
	T10B_UNIT="$(printf '[Unit]\nDescription=containerd container runtime\n' | t10b_put containerd.service)"
	t10b_raw containerd/containerd "$T10B_CC" containerd.service "$T10B_UNIT"
	t10b_raw containerd/containerd "$T10B_CC" script/setup/runc-version "$(printf 'v1.3.4\n' | t10b_put runc-version)"
	# shellcheck disable=SC2016 # Go struct tags, literal backquotes
	t10b_raw containerd/containerd "$T10B_CC" internal/cri/config/config.go "$(printf 'type CniConfig struct {\n\tNetworkPluginBinDirs []string `toml:"bin_dirs"`\n\tUseInternalLoopback bool `toml:"use_internal_loopback"`\n}\n' | t10b_put config.go)"
	t10b_raw containerd/containerd "$T10B_CC" internal/cri/config/config_unix.go "$(printf '%s\n' \
		'// Shaped as upstream config_unix.go at v2.2.1 (observed 2026-12-09).' \
		'func defaultNetworkPluginBinDirs() []string {' \
		'	return []string{"/opt/cni/bin"}' \
		'}' \
		'' \
		'func DefaultConfig() PluginConfig {' \
		'	return PluginConfig{' \
		'		CniConfig: CniConfig{' \
		'			NetworkPluginBinDirs: defaultNetworkPluginBinDirs(),' \
		'			NetworkPluginConfDir: "/etc/cni/net.d",' \
		'		},' \
		'	}' \
		'}' | t10b_put config_unix.go)"

	# ---- runc (R16-R20, R55)
	T10B_RUNC="$(printf 'fake runc arm64 binary\n' | t10b_put runc.arm64)"
	f="$(printf '%s  runc.amd64\n%s  runc.arm64\n' 0000000000000000000000000000000000000000000000000000000000000000 "$(t10b_sha "$T10B_RUNC")" | t10b_put runc.sha256sum)"
	g="$(printf 'FAKESIG primary=%s signer=%s sha=%s\n' "$T10B_RUNC1" "$T10B_RUNC1" "$(t10b_sha "$T10B_RUNC")" | t10b_put runc.arm64.asc)"
	t10b_release opencontainers/runc v1.3.4 "runc.arm64=$T10B_RUNC" "runc.arm64.asc=$g" "runc.sha256sum=$f"
	t10b_ref opencontainers/runc v1.3.4 "$T10B_CR"
	t10b_raw opencontainers/runc "$T10B_CR" runc.keyring "$(printf 'FAKEKEY\npub:-::%s\npub:-::%s\n' "$T10B_RUNC1" "$T10B_RUNC2" | t10b_put runc.keyring)"
	t10b_set_body "https://github.com/opencontainers/runc/releases/download/v1.3.4/runc.sha256sum" "$f"
	t10b_set_body "https://github.com/opencontainers/runc/releases/download/v1.3.4/runc.arm64.asc" "$g"
	t10b_route "https://github.com/opencontainers/runc/releases/download/v1.3.4/runc.arm64 302 https://objects.githubusercontent.com/r/runc"
	t10b_set_body "https://objects.githubusercontent.com/r/runc" "$T10B_RUNC"

	# ---- Kubernetes source (R21-R25)
	t10b_ref kubernetes/kubernetes v1.37.2 "$T10B_CK"
	local k=kubernetes/kubernetes
	t10b_raw $k "$T10B_CK" cmd/kubeadm/app/constants/constants.go "$(printf 'const (\n\tPauseVersion = "3.10.1"\n\tDefaultEtcdVersion = "3.6.5-0"\n\tCoreDNSVersion = "v1.12.4"\n)\n' | t10b_put constants.go)"
	t10b_raw $k "$T10B_CK" test/utils/image/manifest.go "$(printf 'var registry = RegistryList{\n\tPromoterE2eRegistry: "registry.k8s.io/e2e-test-images",\n}\nfunc initImageConfigs(list RegistryList) {\n\tconfigs[Agnhost] = Config{list.PromoterE2eRegistry, "agnhost", "%s"}\n}\n' "$T10B_A" | t10b_put manifest.go)"
	t10b_raw $k "$T10B_CK" test/images/agnhost/VERSION "$(printf '%s\n' "$T10B_A" | t10b_put VERSION)"

	# ---- flannel (R26-R28)
	t10b_flannel_manifest ""
	t10b_ref flannel-io/cni-plugin "$T10B_P" "$T10B_CP"
	t10b_raw flannel-io/cni-plugin "$T10B_CP" flannel_linux.go "$(printf '%s\n' \
		'// Shaped as upstream flannel_linux.go (G3a run 7): defaults assigned under hasKey guards.' \
		'func getDelegateIPAM(n *NetConf, fenv *subnetEnv) (map[string]interface{}, error) {' \
		'	ipam := n.IPAM' \
		'	if ipam == nil {' \
		'		ipam = map[string]interface{}{}' \
		'	}' \
		'' \
		'	if !hasKey(ipam, "type") {' \
		'		ipam["type"] = "host-local"' \
		'	}' \
		'	return ipam, nil' \
		'}' \
		'' \
		'func doCmdAdd(args *skel.CmdArgs, n *NetConf, fenv *subnetEnv) error {' \
		'	if !hasKey(n.Delegate, "type") {' \
		'		n.Delegate["type"] = "bridge"' \
		'	}' \
		'	ipam, err := getDelegateIPAM(n, fenv)' \
		'	n.Delegate["ipam"] = ipam' \
		'	return err' \
		'}' | t10b_put flannel_linux.go)"

	# ---- registries (R31-R52)
	local e ns tag
	for e in "kube-apiserver v1.37.2" "kube-controller-manager v1.37.2" "kube-scheduler v1.37.2" "kube-proxy v1.37.2" \
		"etcd 3.6.5-0" "coredns/coredns v1.12.4" "pause 3.10.1" "e2e-test-images/agnhost $T10B_A"; do
		ns="${e%% *}" tag="${e#* }"
		t10b_image "https://registry.k8s.io/v2/$ns/manifests" "$tag" "$ns"
	done
	T10B_TOKEN=CANARY-TOKEN-7f3a9c2e
	printf '%s' "$T10B_TOKEN" >"$1/token"
	FAKE_TOKEN_FILE="$1/token"
	export FAKE_TOKEN_FILE
	tok="$(printf '{"token":"%s","expires_in":300}' "$T10B_TOKEN" | t10b_put ghcr-token.json)"
	t10b_set_body "https://ghcr.io/token?scope=repository:flannel-io/flannel:pull&service=ghcr.io" "$tok"
	t10b_set_body "https://ghcr.io/token?scope=repository:flannel-io/flannel-cni-plugin:pull&service=ghcr.io" "$tok"
	t10b_image "https://ghcr.io/v2/flannel-io/flannel/manifests" "$T10B_F" flannel
	t10b_image "https://ghcr.io/v2/flannel-io/flannel-cni-plugin/manifests" "$T10B_P" flannel-cni
}

# t10b_ubuntu_sums: SHA256SUMS and its signature from the current image and manifest.
t10b_ubuntu_sums() {
	local s g
	s="$(printf '%s *%s.img\n%s *%s.manifest\n%s *ubuntu-24.04-server-cloudimg-amd64.img\n' \
		"$(t10b_sha "$T10B_IMG_FILE")" "$T10B_IMG" "$(t10b_sha "$T10B_MAN_FILE")" "$T10B_IMG" \
		1111111111111111111111111111111111111111111111111111111111111111 | t10b_put SHA256SUMS)"
	g="$(printf 'FAKESIG primary=%s signer=%s sha=%s\n' "$T10B_UFPR" "$T10B_USUB" "$(t10b_sha "$s")" | t10b_put SHA256SUMS.gpg)"
	t10b_set_body "$T10B_UB/release-$T10B_D/SHA256SUMS" "$s"
	t10b_set_body "$T10B_UB/release-$T10B_D/SHA256SUMS.gpg" "$g"
}

# t10b_cni_deb xz|gz|zst "FILES": the kubernetes-cni .deb.
t10b_cni_deb() {
	local f
	{
		echo "FAKEDEB data.tar.$1"
		[[ $1 == zst ]] && echo FAKEZST
		echo FAKETAR
		printf '%s\n' ./ ./opt/ ./opt/cni/ ./opt/cni/bin/
		for f in $2; do echo "./opt/cni/bin/$f"; done
		echo ./usr/share/doc/kubernetes-cni/copyright
	} | t10b_put kubernetes-cni.deb >/dev/null
	T10B_DEB="$T10B_R/kubernetes-cni.deb"
}

# t10b_packages [EXTRA-STANZAS]: Packages, Release and InRelease (signed).
# Like the real v1.37 index (G3a run 2): no package declares cri-tools, and
# two cri-tools series are present (1.36.0-1.1, 1.37.0-1.1).
t10b_packages() {
	local p r st pk n v
	for n in kubeadm kubelet kubectl cri-tools; do
		v=1.37.2-1.1
		[[ $n != cri-tools ]] || v=1.37.0-1.1
		printf 'fake %s package\n' "$n" >"$T10B_R/$n.deb"
		t10b_route "$T10B_APT/arm64/${n}_${v}_arm64.deb 302 $T10B_CDN/arm64/${n}_${v}_arm64.deb"
		t10b_set_body "$T10B_CDN/arm64/${n}_${v}_arm64.deb" "$T10B_R/$n.deb"
	done
	pk="$(printf 'Package: kubeadm\nVersion: 1.37.2-1.1\nArchitecture: arm64\nFilename: arm64/kubeadm_1.37.2-1.1_arm64.deb\nSHA256: %s\nSize: 100\nDepends: kubelet (>= 1.30.0), kubectl (>= 1.30.0), kubernetes-cni (>= 1.2.0)\n' \
		"$(t10b_sha "$T10B_R/kubeadm.deb")")"
	{
		printf '%s\n\n' "$pk"
		printf 'Package: kubeadm\nVersion: 1.37.2-1.1\nArchitecture: amd64\nFilename: amd64/kubeadm_1.37.2-1.1_amd64.deb\nSHA256: %s\nSize: 100\n\n' aaaa000000000000000000000000000000000000000000000000000000000002
		printf 'Package: kubeadm\nVersion: 1.37.1-1.1\nArchitecture: arm64\nFilename: arm64/kubeadm_1.37.1-1.1_arm64.deb\nSHA256: %s\nSize: 100\n\n' aaaa000000000000000000000000000000000000000000000000000000000003
		printf 'Package: kubelet\nVersion: 1.37.2-1.1\nArchitecture: arm64\nFilename: arm64/kubelet_1.37.2-1.1_arm64.deb\nSHA256: %s\nSize: 100\nDepends: iptables (>= 1.4.21), kubernetes-cni (>= 1.2.0), iproute2, socat, util-linux, mount, ebtables, ethtool, conntrack\n\n' "$(t10b_sha "$T10B_R/kubelet.deb")"
		printf 'Package: kubectl\nVersion: 1.37.2-1.1\nArchitecture: arm64\nFilename: arm64/kubectl_1.37.2-1.1_arm64.deb\nSHA256: %s\nSize: 100\n\n' "$(t10b_sha "$T10B_R/kubectl.deb")"
		printf 'Package: cri-tools\nVersion: 1.37.0-1.1\nArchitecture: arm64\nFilename: arm64/cri-tools_1.37.0-1.1_arm64.deb\nSHA256: %s\nSize: 100\n\n' "$(t10b_sha "$T10B_R/cri-tools.deb")"
		printf 'Package: cri-tools\nVersion: 1.36.0-1.1\nArchitecture: arm64\nFilename: arm64/cri-tools_1.36.0-1.1_arm64.deb\nSHA256: %s\nSize: 100\n\n' aaaa000000000000000000000000000000000000000000000000000000000007
		printf 'Package: kubernetes-cni\nVersion: 1.7.1-1.1\nArchitecture: arm64\nFilename: arm64/kubernetes-cni_1.7.1-1.1_arm64.deb\nSHA256: %s\nSize: %s\n\n' "$(t10b_sha "$T10B_DEB")" "$(wc -c <"$T10B_DEB" | tr -d ' ')"
		printf 'Package: kubernetes-cni\nVersion: 1.1.1-1.1\nArchitecture: arm64\nFilename: arm64/kubernetes-cni_1.1.1-1.1_arm64.deb\nSHA256: %s\nSize: 100\n' aaaa000000000000000000000000000000000000000000000000000000000008
		if [[ -n "${1:-}" ]]; then printf '\n%s\n' "$1"; fi
	} | t10b_put Packages >/dev/null
	p="$T10B_R/Packages"
	r="$(printf 'Origin: obs://build.opensuse.org/isv:kubernetes:core:stable:v1.37/deb\nLabel: isv:kubernetes:core:stable:v1.37\nSHA256:\n %s %s Packages\n %s %s Release\n' \
		"$(t10b_sha "$p")" "$(wc -c <"$p" | tr -d ' ')" 2222222222222222222222222222222222222222222222222222222222222222 10 | t10b_put Release)"
	st="$( { printf 'FAKECLEARSIG primary=%s signer=%s sha=%s\n' "$T10B_KFPR" "$T10B_KFPR" "$(t10b_sha "$r")"; cat "$r"; } | t10b_put InRelease)"
	t10b_set_body "$T10B_APT/InRelease" "$st"
	t10b_set_body "$T10B_APT/Packages" "$p"
}

# t10b_release REPO TAG NAME=FILE...: release JSON with API digests.
t10b_release() {
	local repo="$1" tag="$2" a assets="" f
	shift 2
	for a in "$@"; do
		assets+="${assets:+,}{\"name\":\"${a%%=*}\",\"digest\":\"sha256:$(t10b_sha "${a#*=}")\"}"
	done
	f="$(printf '{"tag_name":"%s","draft":false,"prerelease":false,"assets":[%s]}\n' "$tag" "$assets" | t10b_put "rel-${repo//\//-}-$tag.json")"
	t10b_set_body "https://api.github.com/repos/$repo/releases/tags/$tag" "$f"
}

t10b_ref() { # REPO TAG COMMIT
	local f
	f="$(printf '{"ref":"refs/tags/%s","object":{"type":"commit","sha":"%s"}}\n' "$2" "$3" | t10b_put "ref-${1//\//-}-$2.json")"
	t10b_set_body "https://api.github.com/repos/$1/git/ref/tags/$2" "$f"
}

t10b_raw() { t10b_set_body "https://raw.githubusercontent.com/$1/$2/$3" "$4"; } # REPO COMMIT PATH FILE

# t10b_flannel_manifest EXTRA-FLANNEL-PLUGIN-JSON: kube-flannel.yml and the latest release.
t10b_flannel_manifest() {
	local m
	m="$(cat <<YAML | t10b_put kube-flannel.yml
---
kind: ConfigMap
apiVersion: v1
metadata:
  name: kube-flannel-cfg
  namespace: kube-flannel
data:
  cni-conf.json: |
    {
      "name": "cbr0",
      "cniVersion": "0.3.1",
      "plugins": [
        {
          "type": "flannel",
          "delegate": {
            ${1}"hairpinMode": true,
            "isDefaultGateway": true
          }
        },
        {
          "type": "portmap",
          "capabilities": {
            "portMappings": true
          }
        }
      ]
    }
  net-conf.json: |
    {
      "Network": "10.244.0.0/16",
      "EnableNFTables": false,
      "Backend": {
        "Type": "vxlan"
      }
    }
---
apiVersion: apps/v1
kind: DaemonSet
metadata:
  name: kube-flannel-ds
spec:
  template:
    spec:
      initContainers:
      - args:
        - -f
        - /flannel
        - /opt/cni/bin/flannel
        command:
        - cp
        image: ghcr.io/flannel-io/flannel-cni-plugin:${T10B_P}
        name: install-cni-plugin
        volumeMounts:
        - mountPath: /opt/cni/bin
          name: cni-plugin
      - args:
        - -f
        - /etc/kube-flannel/cni-conf.json
        - /etc/cni/net.d/10-flannel.conflist
        command:
        - cp
        image: ghcr.io/flannel-io/flannel:${T10B_F}
        name: install-cni
      containers:
      - name: kube-flannel
        image: ghcr.io/flannel-io/flannel:${T10B_F}
        command:
        - /opt/bin/flanneld
      volumes:
      - name: cni-plugin
        hostPath:
          path: /opt/cni/bin
YAML
)"
	T10B_FLANNEL_YML="$m"
	t10b_flannel_release
}

t10b_flannel_release() {
	local f
	f="$(printf '{"tag_name":"%s","draft":false,"prerelease":false,"assets":[{"name":"kube-flannel.yml","digest":"sha256:%s"}]}\n' "$T10B_F" "$(t10b_sha "$T10B_FLANNEL_YML")" | t10b_put rel-flannel.json)"
	t10b_set_body "https://api.github.com/repos/flannel-io/flannel/releases/latest" "$f"
	t10b_set_body "https://api.github.com/repos/flannel-io/flannel/releases/tags/$T10B_F" "$f"
	t10b_set_body "https://github.com/flannel-io/flannel/releases/download/$T10B_F/kube-flannel.yml" "$T10B_FLANNEL_YML"
}

# t10b_image BASE TAG NAME: OCI index (arm64 + amd64) and the arm64 manifest.
t10b_image() {
	local base="$1" tag="$2" n="${3//\//-}" man idx hm hi
	man="$(printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{"digest":"sha256:%064d"},"layers":[],"annotations":{"name":"%s"}}' 1 "$n" | t10b_put "man-$n.json")"
	idx="$(printf '{"schemaVersion":2,"mediaType":"application/vnd.oci.image.index.v1+json","manifests":[{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%s","size":%s,"platform":{"architecture":"arm64","os":"linux"}},{"mediaType":"application/vnd.oci.image.manifest.v1+json","digest":"sha256:%064d","size":1,"platform":{"architecture":"amd64","os":"linux"}}]}' \
		"$(t10b_sha "$man")" "$(wc -c <"$man" | tr -d ' ')" 2 | t10b_put "idx-$n.json")"
	hm="$(printf 'Content-Type: application/vnd.oci.image.manifest.v1+json\nDocker-Content-Digest: sha256:%s\n' "$(t10b_sha "$man")" | t10b_put "hdr-man-$n")"
	hi="$(printf 'Content-Type: application/vnd.oci.image.index.v1+json\nDocker-Content-Digest: sha256:%s\n' "$(t10b_sha "$idx")" | t10b_put "hdr-idx-$n")"
	t10b_set_body "$base/$tag" "$idx" "$hi"
	t10b_set_body "$base/sha256:$(t10b_sha "$man")" "$man" "$hm"
}
