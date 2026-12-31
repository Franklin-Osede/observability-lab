#!/usr/bin/env bash
# Tests for scripts/cluster/bootstrap.sh prepare and lab_guard_bootstrap
# prepare (SPEC-001 T11a, T11d: FR-009, FR-010, FR-012; AC-001-12 phase
# closure for the packages, amendment A4; AC-001-13 prepare, AC-001-15 prepare). Fake multipass on a closed PATH.
# Each VM has a fake root; `exec ... sudo bash -c CMD` runs the real fixed
# command (only the three constants of scripts/lib/obsvm.sh are accepted) and
# the real node script there, with the fake node tools of
# tests/lib/node_fakes.sh. No root, no network, no real VM.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
umask 022 # the safe-path checks refuse group- or other-writable fixtures
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/tmp"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
# shellcheck source=tests/lib/pins_fixture.sh
source "$ROOT/tests/lib/pins_fixture.sh"
# shellcheck source=tests/lib/node_fakes.sh
source "$ROOT/tests/lib/node_fakes.sh"
lab_fixture "$WORK/root"
pins_fixture
NB="$WORK/nodebin"
node_fakes "$NB"
COPYFILE_DISABLE=1 node_artifacts "$WORK/art" 2.2.1 1.3.0
# The fixture's containerd tarball and runc become the cached, pinned inputs.
pin_file() { # PREFIX FILE
	local url sha
	url="$(sed -n "s/^${1}_URL=//p" "$PIN_DEF")"
	sha="$(shasum -a 256 "$2" | awk '{print $1}')"
	mkdir -p "$LAB_ROOT/bin/cache/$sha"
	cp "$2" "$LAB_ROOT/bin/cache/$sha/$(basename "$url")"
	pins_set "${1}_SHA256" "$sha"
}
pin_file OBS_CONTAINERD "$NODE_TARBALL"
pin_file OBS_RUNC "$NODE_RUNC"
# The five package files become fixture .deb files (control fields), re-pinned.
pin_deb() { # PREFIX NAME
	local url="PIN_URL_$1" ver f sha
	ver="$(sed -n "s/^${1}=//p" "$PIN_DEF")"
	f="$WORK/debs/$(basename "${!url}")"
	node_deb "$f" "$2" "$ver"
	sha="$(shasum -a 256 "$f" | awk '{print $1}')"
	mkdir -p "$LAB_ROOT/bin/cache/$sha"
	cp "$f" "$LAB_ROOT/bin/cache/$sha/"
	pins_set "${1}_SHA256" "$sha"
}
pin_deb OBS_PKG_KUBEADM kubeadm
pin_deb OBS_PKG_KUBELET kubelet
pin_deb OBS_PKG_KUBECTL kubectl
pin_deb OBS_PKG_CRI_TOOLS cri-tools
pin_deb OBS_PKG_KUBERNETES_CNI kubernetes-cni
# shellcheck source=scripts/lib/obsvm.sh
source "$ROOT/scripts/lib/obsvm.sh"
export EXP_CHECK="$OBS_NODE_CHECK" EXP_INSTALL="$OBS_NODE_INSTALL" EXP_RUN="$OBS_NODE_RUN" NODEBIN="$NB"

# Fake multipass. One directory per VM under $FAKE_MP: state, cpus, mem, disk,
# ip, ci, marker, kernel, root/ (the fake VM root), env (optional: VAR=value
# lines exported to the node side for that VM, e.g. FAKE_APT_PARTIAL=2), and
# flip (optional: a node subcommand after which the marker becomes foreign).
# Log lines: "multipass <verb> VM ..." with "bash-c <kind> [sub]" for the fixed
# commands; an unknown bash -c text is logged as UNKNOWN-CMD and exits 99.
cat >"$WORK/bin/multipass" <<'FAKE'
#!/usr/bin/env bash
M=$FAKE_MP
case $1 in
list)
	echo "multipass list" >>"$FAKE_LOG"
	items=""
	for d in "$M"/*/; do
		[[ -d $d ]] || continue
		n=$(basename "$d"); [[ -n "$items" ]] && items+=","
		items+="{\"name\":\"$n\",\"state\":\"$(cat "$d/state")\",\"ipv4\":[\"$(cat "$d/ip")\"],\"release\":\"24.04 LTS\"}"
	done
	printf '{"list":[%s]}\n' "$items" ;;
info)
	echo "multipass info $2" >>"$FAKE_LOG"
	d=$M/$2; [[ -d $d ]] || exit 2
	printf '{"errors":[],"info":{"%s":{"state":"%s","cpu_count":"%s","memory":{"total":%s,"used":1},"disks":{"sda1":{"total":"%s","used":"1"}},"ipv4":["%s"]}}}\n' \
		"$2" "$(cat "$d/state")" "$(cat "$d/cpus")" "$(cat "$d/mem")" "$(cat "$d/disk")" "$(cat "$d/ip")" ;;
transfer)
	shift; [[ $1 == --parents ]] && shift
	src=$1 dst=$2 vm=${2%%:*} path=${2#*:}
	echo "multipass transfer $vm $(basename "$path")" >>"$FAKE_LOG"
	[[ -d $M/$vm && $(cat "$M/$vm/state") == Running ]] || exit 2
	mkdir -p "$(dirname "$M/$vm/root$path")"; cp "$src" "$M/$vm/root$path" ;;
exec)
	n=$2; d=$M/$n; shift 3
	[[ -d $d && $(cat "$d/state") == Running ]] || { echo "multipass exec $n (not running)" >>"$FAKE_LOG"; exit 2; }
	if [[ $1 == sudo && $2 == sh ]]; then
		echo "multipass exec $n marker" >>"$FAKE_LOG"
		[[ -f $d/marker ]] || exit 3
		echo "$(shasum -a 256 "$d/marker" | awk '{print $1}')  /etc/obs-lab/install-id"; exit 0
	fi
	if [[ $1 == uname && $2 == -r ]]; then echo "multipass exec $n uname" >>"$FAKE_LOG"; cat "$d/kernel"; exit 0; fi
	if [[ $1 == sudo && $2 == bash && $3 == -c ]]; then
		cmd=$4; shift 4
		case "$cmd" in
			"$EXP_CHECK") kind=node-check sub="" ;;
			"$EXP_INSTALL") kind=node-install sub="" ;;
			"$EXP_RUN") kind=node-run sub="$4" ;;
			*) echo "multipass exec $n UNKNOWN-CMD" >>"$FAKE_LOG"; exit 99 ;;
		esac
		[[ $1 == obs-lab ]] || { echo "multipass exec $n BAD-ARG0" >>"$FAKE_LOG"; exit 99; }
		echo "multipass exec $n bash-c $kind${sub:+ $sub}" >>"$FAKE_LOG"
		rc=0
		(
			set -a
			[[ -f $d/env ]] && source "$d/env"
			set +a
			LC_ALL= OBS_NODE_ROOT="$d/root" OBS_NODE_UID="${OBS_NODE_UID:-$(id -u)}" PATH="$NODEBIN:/usr/bin:/bin" bash -c "$cmd" "$@"
		) || rc=$?
		if [[ -n $sub && -f $d/flip && "$(cat "$d/flip")" == "$sub" ]]; then echo "obs-lab $n someone-else" >"$d/marker"; fi
		exit "$rc"
	fi
	case "$*" in
		"cloud-init status") echo "multipass exec $n cloud-init" >>"$FAKE_LOG"; echo "status: $(cat "$d/ci")"; [[ $(cat "$d/ci") != error ]] ;;
		*) echo "multipass exec $n UNEXPECTED $*" >>"$FAKE_LOG"; exit 1 ;;
	esac ;;
*) echo "multipass UNEXPECTED $*" >>"$FAKE_LOG"; exit 1 ;;
esac
FAKE
chmod +x "$WORK/bin/multipass"
for t in jq bash; do ln -s "$(command -v "$t")" "$WORK/bin/$t"; done
SAFE_PATH="$WORK/bin:/usr/bin:/bin"
export FAKE_LOG="$WORK/calls.log" FAKE_MP="$WORK/mp" OBS_LAB_STATE_DIR="$WORK/state" FAKE_NODE_LOG="$WORK/node.log"

pass=0 failc=0
ok() { echo "PASS  $1"; pass=$((pass + 1)); }
# TEST_FAIL_FAST=1 (set by the mutation suite): stop, exit 1, at the first failure.
no() { echo "FAIL  $1"; failc=$((failc + 1)); [[ -z "${TEST_FAIL_FAST:-}" ]] || exit 1; }
check() { if [[ "$2" == yes ]]; then ok "$1"; else no "$1 (rc=$rc): $(tail -n 5 <<<"$out")"; fi; }

if [[ "$(PATH="$SAFE_PATH" command -v multipass)" == "$WORK/bin/multipass" ]]; then ok "closed PATH: only the fake multipass is reachable"
else no "closed PATH"; exit 1; fi

make_token() { mkdir -p "$OBS_LAB_STATE_DIR"; chmod 700 "$OBS_LAB_STATE_DIR"; (umask 077; printf '%064d' 42 | tr 0 a >"$OBS_LAB_STATE_DIR/install-token"); }
token() { cat "$OBS_LAB_STATE_DIR/install-token"; }
# mkvm NAME [own|foreign]: a healthy VM with pinned sizes and kernel, fresh root.
mkvm() {
	local n=$1 d="$FAKE_MP/$1" g=4 disk=20
	[[ $n == w1 ]] && { g=3; disk=15; }
	mkdir -p "$d"; echo Running >"$d/state"; echo "done" >"$d/ci"; echo 2 >"$d/cpus"
	echo $((g * 1073741824 * 95 / 100)) >"$d/mem"; echo $((disk * 1073741824 * 97 / 100)) >"$d/disk"
	echo "192.168.64.$((20 + ${#n}))" >"$d/ip"; echo 6.8.0-90-generic >"$d/kernel"
	if [[ ${2:-own} == own ]]; then echo "obs-lab $n $(token)" >"$d/marker"; else echo "obs-lab $n someone-else" >"$d/marker"; fi
	node_root_init "$d/root"
	# A package of the base system, outside the five: P8 must list it too.
	echo "installed 13ubuntu10" >"$d/root/fake/dpkg/base-files"
}
other_vms() { local n; for n in controlplane node01 node02; do mkdir -p "$FAKE_MP/$n"; echo Running >"$FAKE_MP/$n/state"; echo 192.168.252.9 >"$FAKE_MP/$n/ip"; done; }
reset() {
	rm -rf "$FAKE_MP" "$OBS_LAB_STATE_DIR"; mkdir -p "$FAKE_MP"; make_token; other_vms
	mkvm cp; mkvm w1; mkvm w2; : >"$FAKE_LOG"; : >"$FAKE_NODE_LOG"
}
ENVF="$WORK/lab.env"
printf '%s\n' "$FIX_ENV" >"$ENVF"
run() {
	rc=0
	out="$(env PATH="$SAFE_PATH" LAB_ENV_FILE="$ENVF" TMPDIR="$WORK/tmp" "$@" 2>&1)" || rc=$?
}
boot() { run bash "$ROOT/scripts/cluster/bootstrap.sh" "$@"; }
# A mutating call: a transfer, a node-install, or a node-run of a changing subcommand.
MUT='^multipass (transfer [^ ]+ |exec [^ ]+ bash-c (node-install|node-run (runtime|kernel|install))$)'
mutating() { grep -E "$MUT" "$FAKE_LOG" | grep -E "${1:+ $1 }" || true; }
nmut() { mutating "${1:-}" | grep -c . || true; }
vm_calls() { grep -cE "^multipass [a-z]+ $1( |$)" "$FAKE_LOG" || true; }
healthy_root() { # VM: the node side of VM is fully prepared
	local r="$FAKE_MP/$1/root"
	[[ "$(sort "$r/fake/holds" 2>/dev/null | xargs)" == "cri-tools kubeadm kubectl kubelet kubernetes-cni" &&
		-x $r/usr/local/sbin/runc && "$(cat "$r/fake/systemd/containerd" 2>/dev/null)" == "enabled active" &&
		"$(cat "$r/fake/sysctl/net.ipv4.ip_forward")" == 1 ]]
}

# --------------------------------------------------------- full prepare
reset; boot prepare
check "prepare on three fresh VMs: OK, in order cp, w1, w2" \
	"$([[ $rc -eq 0 && $out == *"OK: prepared cp w1 w2"* && "$(grep -oE '^multipass transfer (cp|w1|w2)' "$FAKE_LOG" | awk '{print $3}' | uniq | xargs)" == "cp w1 w2" ]] && echo yes)"
check "  each VM: runtime, kernel settings, the five packages held" "$(healthy_root cp && healthy_root w1 && healthy_root w2 && echo yes)"
check "  every bash -c text is one of the three fixed commands, first argument obs-lab" \
	"$([[ ! $(grep -cE 'UNKNOWN-CMD|BAD-ARG0|UNEXPECTED' "$FAKE_LOG") -gt 0 && "$(grep -c 'bash-c' "$FAKE_LOG")" -gt 0 ]] && echo yes)"
check "  nothing is run from the user transfer stage (no exec names /home/ubuntu)" "$(! grep -qF '/home/ubuntu' "$FAKE_LOG" && echo yes)"
check "  the transfer stage is gone after P1 on each VM" "$([[ ! -e $FAKE_MP/cp/root/home/ubuntu/obs-lab-stage && ! -e $FAKE_MP/w2/root/home/ubuntu/obs-lab-stage ]] && echo yes)"
# Every mutating call follows a barrier (its kernel read, the barrier's last
# step) with no other step's mutation in between; P1's transfers and install
# share one barrier.
barrier_order() {
	awk -v mut="$MUT" '
		function step(l) { if (l ~ / transfer / || l ~ /node-install/) return "P1"; n = split(l, a, " "); return a[n] }
		{ split($0, f, " "); vm = f[3] }
		$0 ~ / uname$/ { last[vm] = "barrier"; next }
		$0 ~ mut { s = step($0); if (last[vm] != "barrier" && last[vm] != s) { bad = 1; print "no barrier before: " $0 }; last[vm] = s }
		END { exit bad }' "$FAKE_LOG"
}
check "  every mutating step is preceded by the prepare barrier for its VM" "$(barrier_order >/dev/null && echo yes)"
# Amendment A4 (T11d): the packages come from the five files, never from a repository.
check "  each VM: the five .deb files transferred, no apt key" \
	"$(for v in cp w1 w2; do [[ "$(grep -cE "^multipass transfer $v [a-z-]+_[0-9.-]+_arm64\.deb$" "$FAKE_LOG")" == 5 ]] || exit 1; done; ! grep -q 'Release.key' "$FAKE_LOG" && echo yes)"
check "  per VM: one simulation, one download check, one real install with --no-download, each with its attempt's archive directory" \
	"$([[ "$(grep -cE '^apt-get -o Dir::Cache::Archives=[^ ]+/apt-archives/[^ ]+/ install -s --no-download' "$FAKE_NODE_LOG")" == 3 && "$(grep -cE '^apt-get -o Dir::Cache::Archives=[^ ]+/apt-archives/[^ ]+/ install --print-uris' "$FAKE_NODE_LOG")" == 3 && "$(grep -cE '^apt-get -o DPkg::Lock::Timeout=300 -o Dir::Cache::Archives=[^ ]+/apt-archives/[^ ]+/ install -y' "$FAKE_NODE_LOG")" == 3 && "$(grep -cE '^apt-get .*install -y --no-download --no-install-recommends( /[^ ]+_arm64\.deb){5}$' "$FAKE_NODE_LOG")" == 3 && "$(grep -cE 'install -y' "$FAKE_NODE_LOG")" == 3 ]] && echo yes)"
check "  no VM gets a Kubernetes repository, key or preferences; apt-cache and apt-get update never run" \
	"$([[ ! -e $FAKE_MP/cp/root/etc/apt && ! -e $FAKE_MP/w1/root/etc/apt && ! -e $FAKE_MP/w2/root/etc/apt ]] && ! grep -qE '^apt-cache|^apt-get update' "$FAKE_NODE_LOG" && ! grep -rqs 'pkgs.k8s.io' "$FAKE_MP"/*/root/etc && echo yes)"
check "  none of the four searched options that disable signature verification, in the argument logs or any file of the fake VM roots" \
	"$(! grep -qiE 'allow-unauthenticated|trusted=yes|AllowUnauthenticated|allow-insecure' "$FAKE_NODE_LOG" "$FAKE_LOG" && ! grep -rqsiE 'allow-unauthenticated|trusted=yes|AllowUnauthenticated|allow-insecure' "$FAKE_MP"/*/root && echo yes)"
# F7 (review 2026-12-22): P8's record is in the run's output, per VM.
check "  P8: each VM's report is printed with its prefix (versions, holds, cgroup, package list)" \
	"$(for v in cp w1 w2; do [[ $out == *"bootstrap: $v: P8: package kubeadm: installed 1.37.2-1.1"* && $out == *"bootstrap: $v: P8: holds: cri-tools kubeadm kubectl kubelet kubernetes-cni"* && $out == *"bootstrap: $v: P8: cgroup: v2"* && $out == *"bootstrap: $v: P8: installed packages:"* ]] || exit 1; done && echo yes)"
# SF4 (review 2026-12-24): the inventory rows themselves, after the heading,
# including a package outside the five.
check "  P8: each VM's inventory rows are printed after the heading (base-files and the five)" \
	"$(for v in cp w1 w2; do rows="$(sed -n "/^bootstrap: $v: P8: installed packages:\$/,/^bootstrap: $v: prepared\$/p" <<<"$out")"; for r in "base-files 13ubuntu10" "kubeadm 1.37.2-1.1" "kubelet 1.37.2-1.1" "kubectl 1.37.2-1.1" "cri-tools 1.37.0-1.1" "kubernetes-cni 1.7.1-1.1"; do grep -qx "bootstrap: $v: P8: $r" <<<"$rows" || exit 1; done; done && echo yes)"
check "  no Kubernetes API is contacted (no kubectl call in the host log; the kubectl package file aside)" "$(! grep -iE '(^| )kubectl( |$)' "$FAKE_LOG" && echo yes)"

: >"$FAKE_LOG"; boot prepare
check "repeat on prepared VMs: OK and zero mutating calls" "$([[ $rc -eq 0 && $(nmut) -eq 0 ]] && echo yes)"
check "  every step reports healthy, no change (P1, P2, P3, P6 on each VM)" "$([[ "$(grep -c 'healthy, no change' <<<"$out")" == 12 ]] && echo yes)"

reset; boot prepare w2 cp
check "prepare of named VMs keeps the canonical order and skips the others" \
	"$([[ $rc -eq 0 && $out == *"OK: prepared cp w2"* && $(vm_calls w1) -eq 0 ]] && echo yes)"

# -------------------------------------------------- barrier refusals
# Each: the refused step makes no write on that VM.
refused() { # NAME SETUP-COMMAND EXPECTED-TEXT
	reset; eval "$2"; boot prepare
	check "barrier: $1: refused, zero mutating calls on cp" "$([[ $rc -ne 0 && $(nmut cp) -eq 0 && $out == *"$3"* ]] && echo yes)"
	check "  $1: w1 and w2 untouched" "$([[ $(vm_calls w1) -eq 0 && $(vm_calls w2) -eq 0 ]] && echo yes)"
}
# shellcheck disable=SC2016 # the setup commands are evaluated later, by refused
{
refused "cp marker of another installation" 'echo "obs-lab cp someone-else" >"$FAKE_MP/cp/marker"' "cp is foreign"
refused "cp not running" 'echo Stopped >"$FAKE_MP/cp/state"' "cp is not running"
refused "cp with a public IPv4" 'echo 34.1.2.3 >"$FAKE_MP/cp/ip"' "not private"
refused "cp kernel other than OBS_KERNEL" 'echo 6.8.0-91-generic >"$FAKE_MP/cp/kernel"' "runs kernel '6.8.0-91-generic', pinned 6.8.0-90-generic"
refused "cp cloud-init not done" 'echo running >"$FAKE_MP/cp/ci"' "cloud-init not done"
refused "cp with other sizes" 'echo 1 >"$FAKE_MP/cp/cpus"' "cpus 1, expected 2"
refused "cp without marker" 'rm "$FAKE_MP/cp/marker"' "no installation marker"
}

reset; echo 6.8.0-91-generic >"$FAKE_MP/w1/kernel"; boot prepare
check "barrier fails on w1 only: cp prepared, w1 zero mutating calls, w2 not contacted" \
	"$([[ $rc -ne 0 && $(nmut cp) -gt 0 && $(nmut w1) -eq 0 && $(vm_calls w2) -eq 0 ]] && echo yes)"

reset; cp "$PIN_DEF" "$WORK/def.good"; pins_set OBS_PKG_KUBELET; boot prepare
check "host closure fails (a pin removed): refused before any multipass call" "$([[ $rc -ne 0 && ! -s $FAKE_LOG && $out == *"missing key OBS_PKG_KUBELET"* ]] && echo yes)"
cp "$WORK/def.good" "$PIN_DEF"
reset; f="$LAB_ROOT/bin/cache/$(sed -n 's/^OBS_RUNC_SHA256=//p' "$PIN_DEF")/runc.arm64"; cp "$f" "$WORK/runc.good"; echo x >>"$f"; boot prepare
check "host closure fails (a cached file corrupted): refused before any multipass call" "$([[ $rc -ne 0 && ! -s $FAKE_LOG && $out == *"OBS_RUNC: cached file SHA-256"* ]] && echo yes)"
cp "$WORK/runc.good" "$f"

reset; printf '%s\n' "$FIX_OLD_ENV" >"$WORK/old.env"
rc=0; out="$(env PATH="$SAFE_PATH" LAB_ENV_FILE="$WORK/old.env" bash "$ROOT/scripts/cluster/bootstrap.sh" prepare 2>&1)" || rc=$?
check "the old break-fix lab.env: refused, zero multipass calls" "$([[ $rc -ne 0 && ! -s $FAKE_LOG ]] && echo yes)"

reset; mkdir -p "$OBS_LAB_STATE_DIR/lock"; echo other-run >"$OBS_LAB_STATE_DIR/lock/run-id"; boot prepare
check "a held lock: refused, zero multipass calls, lock kept" "$([[ $rc -ne 0 && ! -s $FAKE_LOG && -d $OBS_LAB_STATE_DIR/lock ]] && echo yes)"
reset; boot prepare node01
check "a name that is not an obs name: refused, zero multipass calls" "$([[ $rc -ne 0 && ! -s $FAKE_LOG && $out == *"is not one of"* ]] && echo yes)"

# ---------------------------------------------------- P1 files
reset; mkdir -p "$FAKE_MP/cp/root/var/lib/obs-lab/stage"; echo other >"$FAKE_MP/cp/root/var/lib/obs-lab/stage/runc.arm64"; boot prepare
check "P1: a root copy with unexpected content stops before any transfer, not overwritten" \
	"$([[ $rc -eq 4 && $(nmut cp) -eq 0 && "$(cat "$FAKE_MP/cp/root/var/lib/obs-lab/stage/runc.arm64")" == other && $out == *"unexpected content"* ]] && echo yes)"
check "  the owned VM passes the delete barrier: delete-own named as a possible cleanup" "$([[ $out == *"scripts/cluster/vms.sh delete-own cp, then scripts/cluster/vms.sh create cp"* ]] && echo yes)"
reset; echo FAKE_INSTALL_CORRUPT=containerd.service >"$FAKE_MP/cp/env"; boot prepare
check "P1: a corrupted root copy fails; what the attempt created is removed" \
	"$([[ $rc -ne 0 && ! -e $FAKE_MP/cp/root/var/lib/obs-lab && $out == *"P1: install of the files failed"* ]] && echo yes)"
rm "$FAKE_MP/cp/env"; : >"$FAKE_LOG"; boot prepare
check "  rerun: P1 installs again (script, three runtime files, five packages) and the run completes" "$([[ $rc -eq 0 && $(mutating cp | grep -c transfer) -eq 9 ]] && echo yes)"
# Ownership and mode (review 2026-12-18), also on the path where P1 is skipped
# because every hash matches.
reset; boot prepare; chmod 0757 "$FAKE_MP/cp/root/var/lib/obs-lab/bin"; : >"$FAKE_LOG"; boot prepare
check "P1 skipped (hashes match) but bin writable by others: refused (exit 4), the script never run" \
	"$([[ $rc -eq 4 && $out == *"not owned by root or is writable by others"* && $(nmut cp) -eq 0 && $(grep -c "exec cp bash-c node-run" "$FAKE_LOG") -eq 0 && $(vm_calls w1) -eq 0 ]] && echo yes)"
reset; chmod 0777 "$FAKE_MP/cp/root/var/lib"; boot prepare
check "P1 on a fresh VM with /var/lib writable by others: refused before any transfer or copy" \
	"$([[ $rc -eq 4 && $(nmut cp) -eq 0 && ! -e $FAKE_MP/cp/root/var/lib/obs-lab && ! -e $FAKE_MP/cp/root/home/ubuntu/obs-lab-stage ]] && echo yes)"

# ------------------------------------ P6 packages (AC-001-12, amendment A4)
real_installs() { grep -cE '^apt-get .*install -y' "$FAKE_NODE_LOG" || true; }
p6_refused() { # NAME FAKE_X=value EXPECTED-TEXT
	reset; echo "$2" >"$FAKE_MP/cp/env"; boot prepare
	check "P6: $1: refused, apt-get install never run, w1 not contacted" \
		"$([[ $rc -ne 0 && $out == *"P6 packages refused before the install: apt-get install not run"* && $out == *"$3"* && $(real_installs) -eq 0 && $(vm_calls w1) -eq 0 ]] && echo yes)"
}
p6_refused "the simulation adds a package" FAKE_SIM_EXTRA=conntrack "simulated install adds conntrack"
p6_refused "the simulation shows another kubeadm version" FAKE_SIM_VERSION=kubeadm=1.37.3-1.1 "simulated install of kubeadm is 1.37.3-1.1"
p6_refused "the simulation omits kubernetes-cni" FAKE_SIM_OMIT=kubernetes-cni "not exactly the packages not installed yet"
p6_refused "the install would download a package" FAKE_URIS=libc6 "the install would download"
reset; echo FAKE_NEEDS_DOWNLOAD=libc6 >"$FAKE_MP/cp/env"; boot prepare
check "P6: simulation clean, the install needs a download: fails, nothing fetched, run stops" \
	"$([[ $rc -ne 0 && $out == *"cp: P6 packages failed (exit 1)"* && ! -e $FAKE_MP/cp/root/fake/fetched && $(vm_calls w1) -eq 0 && $out != *"OK: prepared"* ]] && echo yes)"
# F4: a package tool that fails stops the run; nothing is decided from it.
reset; echo FAKE_DPKG_AUDIT_EXIT=2 >"$FAKE_MP/cp/env"; boot prepare
check "P6: dpkg --audit fails on cp: the run stops before any install, w1 not contacted" \
	"$([[ $rc -ne 0 && $out == *"cp: state-packages failed (exit 1)"* && $(real_installs) -eq 0 && $(vm_calls w1) -eq 0 ]] && echo yes)"
# F5: a fetch despite --no-download (FAIL), then a rerun: refused, not held.
reset; printf 'FAKE_NEEDS_DOWNLOAD=libc6\nFAKE_APT_IGNORES_NO_DOWNLOAD=1\n' >"$FAKE_MP/cp/env"; boot prepare
check "P6: apt fetched a package despite --no-download: FAIL (exit 5), run stops" "$([[ $rc -ne 0 && $out == *"cp: P6 packages failed (exit 5)"* && $(vm_calls w1) -eq 0 ]] && echo yes)"
rm "$FAKE_MP/cp/env"; : >"$FAKE_LOG"; : >"$FAKE_NODE_LOG"; boot prepare
check "  rerun: refused (exit 4) as foreign, no install, nothing held, w1 not contacted" \
	"$([[ $rc -eq 4 && $out == *"cp: REFUSED: P6 packages: an earlier install fetched a package"* && $(real_installs) -eq 0 && ! -s $FAKE_MP/cp/root/fake/holds && $(vm_calls w1) -eq 0 ]] && echo yes)"
# SF3 (review 2026-12-24): a package tool failing during P8 fails the run.
reset; echo FAKE_DPKG_LIST_FAIL=1 >"$FAKE_MP/cp/env"; boot prepare
check "P8: the package list fails on cp: the run stops (P8 report failed), nothing of the report printed, w1 not contacted" \
	"$([[ $rc -ne 0 && $out == *"cp: P8 report failed"* && $out != *"cp: P8:"* && $out != *"cp: prepared"* && $(vm_calls w1) -eq 0 ]] && echo yes)"
reset; mkdir -p "$FAKE_MP/w1/root/fake/dpkg"; echo "installed 1.7.0-1.1" >"$FAKE_MP/w1/root/fake/dpkg/kubernetes-cni"; boot prepare
check "P6: kubernetes-cni installed at another version on w1: refused, not repaired" \
	"$([[ $rc -eq 4 && $out == *"w1: REFUSED: P6 packages: kubernetes-cni installed at 1.7.0-1.1"* && "$(cat "$FAKE_MP/w1/root/fake/dpkg/kubernetes-cni")" == "installed 1.7.0-1.1" ]] && echo yes)"
reset; echo FAKE_INSTALL_DRIFT=kubelet=1.37.3-1.1 >"$FAKE_MP/cp/env"; boot prepare
check "P6: kubelet at another version after the install: FAIL, run stops" "$([[ $rc -ne 0 && $out == *"P6 packages failed (exit 5)"* && $(vm_calls w1) -eq 0 ]] && echo yes)"

# ------------------------------------- sequence and retry (AC-001-15)
reset; echo FAKE_APT_PARTIAL=2 >"$FAKE_MP/w1/env"; boot prepare
check "run 1: cp prepared, w1 fails in P6 after two packages, w2 not contacted" \
	"$([[ $rc -ne 0 && $(vm_calls w2) -eq 0 && $out == *"w1: P6 packages failed"* ]] && healthy_root cp && echo yes)"
rm "$FAKE_MP/w1/env"; : >"$FAKE_LOG"; boot prepare
check "run 2: zero mutating calls on cp" "$([[ $rc -eq 0 && $(nmut cp) -eq 0 ]] && echo yes)"
check "  w1 resumes at P6 only (no transfer, runtime, kernel or repo change)" "$([[ "$(mutating w1 | awk '{print $NF}' | xargs)" == "install" ]] && echo yes)"
check "  w2 is prepared; all three healthy" "$(healthy_root w1 && healthy_root w2 && [[ $out == *"OK: prepared cp w1 w2"* ]] && echo yes)"
reset; echo FAKE_NEEDS_DOWNLOAD=libc6 >"$FAKE_MP/cp/env"; boot prepare
rm "$FAKE_MP/cp/env"; : >"$FAKE_LOG"; : >"$FAKE_NODE_LOG"; boot prepare
check "P6 failed for want of a download, rerun: only the install runs again on cp, then the rest" \
	"$([[ $rc -eq 0 && "$(mutating cp | awk '{print $NF}' | xargs)" == "install" && ! -e $FAKE_MP/cp/root/fake/fetched ]] && healthy_root cp && echo yes)"

# ---------------------------------------- foreign state, cleanup naming
reset; mkdir -p "$FAKE_MP/w1/root/usr/local/bin"; printf '#!/bin/sh\necho "containerd x v2.1.0 y"\n' >"$FAKE_MP/w1/root/usr/local/bin/containerd"; chmod +x "$FAKE_MP/w1/root/usr/local/bin/containerd"
boot prepare
check "w1 with containerd at another version: refused (exit 4), w1 not repaired" \
	"$([[ $rc -eq 4 && $out == *"w1: REFUSED: P2 runtime: containerd 'v2.1.0', pinned v2.2.1"* && ! -e $FAKE_MP/w1/root/usr/local/sbin/runc ]] && echo yes)"
check "  owned w1 passes the delete barrier: delete-own named as a possible cleanup" "$([[ $out == *"delete-own w1, then scripts/cluster/vms.sh create w1"* ]] && echo yes)"
reset; mkdir -p "$FAKE_MP/w1/root/usr/local/bin"; printf '#!/bin/sh\necho "containerd x v2.1.0 y"\n' >"$FAKE_MP/w1/root/usr/local/bin/containerd"; chmod +x "$FAKE_MP/w1/root/usr/local/bin/containerd"
echo state-runtime >"$FAKE_MP/w1/flip"; boot prepare
check "foreign state and ownership no longer proven: refused, no cleanup suggested" \
	"$([[ $rc -eq 4 && $out == *"no cleanup suggested: w1 does not pass the delete barrier"* && $out != *"delete-own w1"* ]] && echo yes)"

# ------------------------------------- the barrier alone (FR-010)
barrier() { run bash -c "source '$ROOT/scripts/lib/guard.sh' && lab_guard_bootstrap prepare $*"; }
reset; barrier cp
check "barrier alone on a healthy owned VM: OK" "$([[ $rc -eq 0 && $out == *"OK (prepare)"* ]] && echo yes)"
reset; f="$LAB_ROOT/bin/cache/$(sed -n 's/^OBS_RUNC_SHA256=//p' "$PIN_DEF")/runc.arm64"; cp "$f" "$WORK/runc.good"; echo x >>"$f"; barrier cp
check "barrier alone, a cached file corrupted: refused, zero multipass calls" "$([[ $rc -ne 0 && ! -s $FAKE_LOG && $out == *"cached file SHA-256"* ]] && echo yes)"
cp "$WORK/runc.good" "$f"
reset; rc=0; out="$(env PATH="$SAFE_PATH" LAB_ENV_FILE="$WORK/old.env" bash -c "source '$ROOT/scripts/lib/guard.sh' && lab_guard_bootstrap prepare cp" 2>&1)" || rc=$?
check "barrier alone with the old break-fix lab.env: refused, zero multipass calls" "$([[ $rc -ne 0 && ! -s $FAKE_LOG ]] && echo yes)"
reset; barrier cp w1
check "barrier alone: prepare takes exactly one VM" "$([[ $rc -ne 0 && $out == *"prepare takes one VM"* && ! -s $FAKE_LOG ]] && echo yes)"
reset; barrier node01
check "barrier alone: a non-obs name is refused, zero calls" "$([[ $rc -ne 0 && $out == *"is not one of"* && ! -s $FAKE_LOG ]] && echo yes)"

boot bogus
check "unknown command: refused" "$([[ $rc -ne 0 && $out == *usage* ]] && echo yes)"

echo "bootstrap-prepare tests: $pass passed, $failc failed"
((failc == 0))
