#!/usr/bin/env bash
# shellcheck disable=SC2016 # FAKE_HOOK code is single-quoted on purpose: the fake expands it
# Tests for scripts/cluster/single-vm-run.sh (SPEC-001 T13a). The script, vms.sh,
# bootstrap.sh and the node script run for real from a committed copy of the
# tree, against a stateful fake multipass on a closed PATH and the fake node
# tools of tests/lib/node_fakes.sh. No real VM, no network, no root.
# Cases are independent and run in parallel (SVR_JOBS, default 4); results are
# printed in order. SVR_ONLY="case ..." runs only those.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
umask 022 # the safe-path checks refuse group- or other-writable fixtures
WORK="$(cd -P "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/res" "$WORK/tmp"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
# shellcheck source=tests/lib/pins_fixture.sh
source "$ROOT/tests/lib/pins_fixture.sh"
# shellcheck source=tests/lib/node_fakes.sh
source "$ROOT/tests/lib/node_fakes.sh"
# shellcheck source=tests/lib/prepare_fixture.sh
source "$ROOT/tests/lib/prepare_fixture.sh"
lab_fixture "$WORK/root"
pins_fixture
NB="$WORK/nodebin"
prepare_fixture
export NODEBIN="$NB"
# The checkout under test: scripts and fixture data, committed, bin/ ignored.
TREE="$LAB_ROOT"
unset LAB_ROOT
cp -R "$ROOT/scripts" "$TREE/"
printf '%s\n' "$FIX_ENV" >"$TREE/lab.env.example"
echo /bin/ >"$TREE/.gitignore"
g() { git -C "$TREE" -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false -c core.hooksPath=/dev/null "$@"; }
g init -q
g add -A
g commit -qm fixture
REV="$(g rev-parse HEAD)"

# Fake multipass. State per VM under $FAKE_MP: state, cpus, mem, disk, ip, ci,
# marker, root/ (fake VM root), env (variables for the node side). Every call is
# one log line; `sudo bash -c` lines carry the script's first line. FAKE_HOOK
# "PATTERN@@CODE": at the first log line that matches PATTERN (the N-th with
# FAKE_HOOK_AT=N), run CODE before the call is served (M is $FAKE_MP).
cat >"$WORK/bin/multipass" <<'FAKE'
#!/usr/bin/env bash
M=$FAKE_MP
log() {
	echo "$*" >>"$FAKE_LOG"
	[[ -n "${FAKE_HOOK:-}" && "$*" =~ ${FAKE_HOOK%%@@*} ]] || return 0
	[[ "$(grep -cE -- "${FAKE_HOOK%%@@*}" "$FAKE_LOG")" != "${FAKE_HOOK_AT:-1}" ]] || eval "${FAKE_HOOK#*@@}"
}
case $1 in
version) log version; echo "multipass 1.16.0 (fake)" ;;
list)
	log list
	[[ ! -e $M/lose-next ]] || { mv "$M/w1" "$M.gone"; rm "$M/lose-next"; }
	items=""
	for d in "$M"/*/; do
		[[ -d $d ]] || continue
		n=$(basename "$d"); [[ -n "$items" ]] && items+=","
		items+="{\"name\":\"$n\",\"state\":\"$(cat "$d/state")\",\"ipv4\":[\"$(cat "$d/ip")\"]}"
	done
	printf '{"list":[%s]}\n' "$items" ;;
info)
	log "info $2"; d=$M/$2; [[ -d $d ]] || exit 2
	printf '{"errors":[],"info":{"%s":{"state":"%s","cpu_count":"%s","memory":{"total":%s},"disks":{"sda1":{"total":"%s"}},"ipv4":["%s"]}}}\n' \
		"$2" "$(cat "$d/state")" "$(cat "$d/cpus")" "$(cat "$d/mem")" "$(cat "$d/disk")" "$(cat "$d/ip")" ;;
launch)
	shift 2; name="" cpus="" mem="" disk="" ci=""
	while (($#)); do
		case $1 in --name) name=$2 ;; --cpus) cpus=$2 ;; --memory) mem=$2 ;; --disk) disk=$2 ;; --cloud-init) ci=$2 ;; esac
		shift 2
	done
	d=$M/$name; mkdir -p "$d"; echo Running >"$d/state"; echo "$cpus" >"$d/cpus"; echo "done" >"$d/ci"; echo 192.168.64.20 >"$d/ip"
	echo $((${mem%G} * 1073741824 * 95 / 100)) >"$d/mem"; echo $((${disk%G} * 1073741824 * 97 / 100)) >"$d/disk"
	cp -R "$FAKE_NEW_ROOT" "$d/root"
	[[ -n "${FAKE_NODE_ENV:-}" ]] && printf '%s\n' "$FAKE_NODE_ENV" >"$d/env"
	awk '/path: \/etc\/obs-lab\/install-id/ {f=1} f && /content: \|/ {getline; sub(/^ +/, ""); print; exit}' "$ci" >"$d/marker"
	log "launch $name" ;;
transfer)
	shift; [[ $1 == --parents ]] && shift
	vm=${2%%:*} path=${2#*:}; log "transfer $vm"
	mkdir -p "$(dirname "$M/$vm/root$path")"; cp "$1" "$M/$vm/root$path" ;;
exec)
	n=$2; d=$M/$n; shift 3
	case "$1 $2" in
		"sudo sh") log "exec $n marker" ;;
		"sudo bash") # node-run: the subcommand; this script's reads: the first argument
			l="$(head -n 1 <<<"$4")"; if [[ $l == *node-run ]]; then log "exec $n [$l] $8"; else log "exec $n [$l] ${6:-}"; fi ;;
		*) log "exec $n $*" ;;
	esac
	[[ -d $d && $(cat "$d/state") == Running ]] || exit 2
	case "$1 $2" in
		"sudo sh") [[ -f $d/marker ]] || exit 3; echo "$(shasum -a 256 "$d/marker" | awk '{print $1}')  /etc/obs-lab/install-id" ;;
		"uname -r") echo 6.8.0-90-generic ;;
		"cloud-init status" | "timeout 900") echo "status: $(cat "$d/ci")" ;;
		"sudo bash")
			cmd=$4; shift 4
			set -a
			[[ -f $d/env ]] && source "$d/env"
			set +a
			LC_ALL='' OBS_NODE_ROOT="$d/root" OBS_NODE_UID="$(id -u)" PATH="$NODEBIN:/usr/bin:/bin" bash -c "$cmd" "$@" ;;
		*) exit 1 ;;
	esac ;;
*) log "UNEXPECTED $*"; exit 1 ;;
esac
FAKE
cat >"$WORK/bin/df" <<'FAKE'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted\n/dev/x 900000000 1 %s 1%% /\n' "${FAKE_DF:-600000000}"
FAKE
cat >"$WORK/bin/memory_pressure" <<'FAKE'
#!/bin/sh
printf 'The system has 34359738368\n\nSystem-wide memory free percentage: %s%%\n' "${FAKE_MEM:-60}"
FAKE
cat >"$WORK/bin/grep" <<'FAKE'
#!/bin/sh
case "$*" in
	*'/(kube[a-z-]*|cri-tools)'*) [ -z "${FAKE_ARCHIVE_SCAN_ERROR:-}" ] || exit 2 ;;
esac
exec /usr/bin/grep "$@"
FAKE
chmod +x "$WORK/bin/"*
for t in jq bash; do ln -s "$(command -v "$t")" "$WORK/bin/$t"; done
SAFE_PATH="$WORK/bin:/usr/bin:/bin"
# The root of a new VM: base package, kernel holds of cloud-init, apt lists.
NEW="$WORK/newroot"
node_root_init "$NEW"
mkdir -p "$NEW/var/lib/apt/lists/partial" "$NEW/var/cache/apt/archives" "$NEW/etc"
echo "installed 13ubuntu10" >"$NEW/fake/dpkg/base-files"
printf '%s\n' linux-image-6.8.0-90-generic linux-modules-6.8.0-90-generic >"$NEW/fake/holds"
echo index >"$NEW/var/lib/apt/lists/noble_InRelease"

# ------------------------------------------------------------------ helpers
# One case: its own VMs, HOME (state directory) and call log.
setup() {
	C="$WORK/case.$1"
	mkdir -p "$C/mp" "$C/home"
	export FAKE_MP="$C/mp" FAKE_LOG="$C/calls.log" FAKE_NODE_LOG="$C/node.log" FAKE_NEW_ROOT="$NEW"
	: >"$FAKE_LOG"; : >"$FAKE_NODE_LOG"
	local n
	for n in controlplane node01; do mkdir -p "$FAKE_MP/$n"; echo Running >"$FAKE_MP/$n/state"; echo 192.168.252.9 >"$FAKE_MP/$n/ip"; done
	rc=0 out="" EVD=""
}
svr() { # [VAR=value...] [-- ARGS]: default argument: the committed revision
	local e=() a=("$REV")
	while (($#)) && [[ $1 != -- ]]; do e+=("$1"); shift; done
	(($# == 0)) || { shift; a=("$@"); }
	rc=0
	out="$(env HOME="$C/home" PATH="$SAFE_PATH" TMPDIR="$WORK/tmp" ${e[@]+"${e[@]}"} bash -c 'export FAKE_RUNNER_PID=$$; exec bash "$@"' _ "${SVR_TREE:-$TREE}/scripts/cluster/single-vm-run.sh" ${a[@]+"${a[@]}"} 2>&1)" || rc=$?
	EVD="$(sed -nE 's/^single-vm: .*Evidence: (.*)$/\1/p' <<<"$out" | head -n 1)"
	[[ -z $EVD ]] || EVD="${SVR_TREE:-$TREE}/$EVD"
}
check() { if [[ "$2" == yes ]]; then echo "PASS  $1"; else echo "FAIL  $1 (rc=$rc): $(tail -n 6 <<<"$out" | tr '\n' '~')"; fi; }
result() { cat "$EVD/RESULT.txt" 2>/dev/null; }
mutating() { grep -cE '^(launch|transfer|delete|purge|stop|start)|node-install|\[# obs-lab node-run\] (runtime|kernel|install)' "$FAKE_LOG" || true; }
# reads: guest reads of this script; every one directly after a marker check.
reads() { grep -c '\[# single-vm ' "$FAKE_LOG" || true; }
owned_reads() { awk '/\[# single-vm / && prev !~ / marker$/ {bad = 1} {prev = $0} END {exit bad}' "$FAKE_LOG"; }
only_w1() { ! grep -qE '^(info|exec|transfer|launch) (cp|w2|controlplane|node01)' "$FAKE_LOG" && ! grep -qE '^(delete|purge|stop|start|UNEXPECTED)' "$FAKE_LOG"; }
no_calls() { [[ ! -s $FAKE_LOG && ! -e $C/home/.local ]]; }

# ------------------------------------------------------------------- cases
c_pass() {
	svr
	check "clean run: passed, exit 0" "$([[ $rc -eq 0 && $out == *"PASSED"* && "$(result)" == "PASSED: every check of this script held on w1 at $REV" ]] && echo yes)"
	check "  only w1 launched, once; it is kept, no delete call; no call names another VM" "$([[ "$(grep -c '^launch' "$FAKE_LOG")" == 1 && -d $FAKE_MP/w1 ]] && only_w1 && echo yes)"
	check "  every read in w1 directly follows a marker check" "$([[ $(reads) -ge 15 ]] && owned_reads && echo yes)"
	check "  every observation has command, output, errors and exit code" \
		"$(for f in "$EVD"/*.out; do b=${f%.out}; [[ -f $b.cmd && -f $b.err && -s $b.exit ]] || exit 1; done; [[ "$(cd "$EVD" && grep -L '^0$' ./*.exit)" == ./14-status.exit ]] && echo yes)"
	check "  the evidence is private (directory 0700, files 0600) and its checksums verify" \
		"$([[ -n "$(find "$EVD" -maxdepth 0 -perm 700)" && -z "$(find "$EVD" -type f ! -perm 600)" ]] && (cd "$EVD" && shasum -a 256 -c "$EVD.sha256" >/dev/null) && echo yes)"
	check "  snapshots hold content hashes, owner and link targets; the logs hold apt's plan and install" \
		"$(grep -qE "^f 0?[0-7]+ [0-9]+:[0-9]+ [0-9]+ [0-9]+ [0-9]+ [0-9a-f]{64} /etc/containerd/config.toml$" "$EVD/60-lab-a.out" && grep -q '^absent /etc/cni$' "$EVD/60-lab-a.out" && grep -q '^Inst kubeadm ' "$EVD/51-logs.out" && grep -q '^obs-lab: installed: kubelet=' "$EVD/51-logs.out" && echo yes)"
	check "  the install token is in no evidence file and not in the output" "$(t="$(cat "$C/home/.local/state/obs-lab/install-token")"; [[ -n $t && $out != *"$t"* ]] && ! grep -rqF "$t" "$EVD" && echo yes)"
	: >"$FAKE_LOG"; first=$EVD
	svr
	check "a second run with w1 present: stopped before any change, a new evidence directory" "$([[ $rc -eq 1 && $(mutating) -eq 0 && $EVD != "$first" && "$(result)" == "STOPPED at 13-inventory-before: w1 already present" ]] && echo yes)"
}
# Local refusals: no multipass call, no state directory.
c_local() {
	local a
	for a in "" "main" "${REV:0:12}" "$(printf '%040d' 0)"; do
		if [[ -n $a ]]; then svr -- "$a"; else svr --; fi
		check "argument '${a:-none}': refused, no multipass call" "$([[ $rc -eq 1 ]] && no_calls && echo yes)"
	done
	for a in LAB_ROOT LAB_ENV_FILE LAB_CACHE_DIR OBS_LAB_STATE_DIR XDG_STATE_HOME OBS_RUN_ID GIT_DIR GIT_INDEX_FILE GIT_COMMON_DIR MULTIPASS_SERVER_ADDRESS; do
		svr "$a=$C/elsewhere"
		check "$a set in the environment: refused, no multipass call" "$([[ $rc -eq 1 && $out == *"$a is set"* ]] && no_calls && echo yes)"
	done
}
c_tree() {
	SVR_TREE="$C/tree"; cp -R "$TREE" "$SVR_TREE"
	echo x >"$SVR_TREE/untracked"; svr
	check "an untracked file: refused, no multipass call" "$([[ $rc -eq 1 && $out == *"not clean"* ]] && no_calls && echo yes)"
	git -C "$SVR_TREE" config status.showUntrackedFiles no; svr
	check "an untracked file that git is configured to hide: refused, no multipass call" "$([[ $rc -eq 1 && $out == *"not clean"* ]] && no_calls && echo yes)"
	rm "$SVR_TREE/untracked"; f="$SVR_TREE/bin/cache/$(sed -n 's/^OBS_RUNC_SHA256=//p' "$PIN_DEF")/runc.arm64"; echo x >>"$f"; svr
	check "a corrupted cached input: refused, no multipass call" "$([[ $rc -eq 1 && $out == *"host closure"* ]] && no_calls && echo yes)"
	cp "$TREE/${f#"$SVR_TREE"/}" "$f"; rm -rf "$SVR_TREE/bin/single-vm"; mkdir "$C/away"; ln -s "$C/away" "$SVR_TREE/bin/single-vm"; svr
	check "bin/single-vm is a link: refused, no multipass call" "$([[ $rc -eq 1 && -z "$(ls "$C/away")" ]] && no_calls && echo yes)"
	unset SVR_TREE
}
# stops NAME STEP TEXT READS(yes|no) [VAR=value...]: stopped there, VM kept.
stops() {
	local name=$1 step=$2 text=$3
	shift 3
	svr "$@"
	check "$name: stopped at $step" "$([[ $rc -eq 1 && "$(result)" == "STOPPED at $step: "*"$text"* && $out != *PASSED* ]] && only_w1 && owned_reads && echo yes)"
}
no_change() { check "  nothing launched or changed" "$([[ $(mutating) -eq 0 && ! -e $FAKE_MP/w1 ]] && echo yes)"; }
c_disk() { stops "20 GB of disk free" 11-disk "less than 30 GB" FAKE_DF=20971520; no_change; }
c_mem() { stops "20 % of memory free" 12-memory "less than 25 %" FAKE_MEM=20; no_change; }
c_initial() {
	stops "w2 exists at first inventory" 13-inventory-before "w2 already present" 'FAKE_HOOK=^list@@cp -R "$M/node01" "$M/w2"'
	no_change
}
# A client that reads the terminal from the background group is suspended for
# good: what is typed must reach no client. The first list has no redirection.
c_stdin() {
	stops "input waiting on the runner's stdin" 13-inventory-before "w2 already present" 'FAKE_HOOK=^list@@if IFS= read -r l; then echo "$l" >$M.stdin; fi; cp -R "$M/node01" "$M/w2"' <<<typed
	check "  no client of the workflow can read it" "$([[ ! -e $FAKE_MP.stdin ]] && echo yes)"
	no_change
}
c_present() {
	stops "w2 appears at status despite expected exit 1" 14-status "not all absent" FAKE_HOOK_AT=2 'FAKE_HOOK=^list@@cp -R "$M/node01" "$M/w2"'
	no_change
}
c_lost() {
	stops "w1 disappears at final inventory" 70-inventory-after "missing or ownership" FAKE_HOOK_AT=2 'FAKE_HOOK=single-vm snapshot\] 0@@touch "$M/lose-next"'
}
c_missing() {
	stops "an earlier observation disappears" result "evidence missing or changed" 'FAKE_HOOK=single-vm tools@@rm "$PWD/bin/single-vm/"*"-$FAKE_RUNNER_PID/11-disk.out"'
}
c_altered() {
	stops "an earlier observation changes" result "evidence missing or changed" 'FAKE_HOOK=single-vm tools@@echo x >>"$PWD/bin/single-vm/"*"-$FAKE_RUNNER_PID/11-disk.out"'
}
c_empty() { stops "empty snapshot with exit zero" 32-lists-before "empty guest" 'FAKE_HOOK=single-vm snapshot@@exit 0'; }
c_pid() { stops "missing containerd start time" 53-state "missing containerd" FAKE_NODE_ENV=FAKE_CONTAINERD_START=0; }
c_payload() {
	stops "a package file outside /etc and /usr/bin changes" 65-lab-b "changed a file" 'FAKE_HOOK=single-vm snapshot\] 0@@doc=$M/w1/root/usr/share/doc/kubelet; mkdir -p "$doc"; echo new >"$doc/copyright"'
}
c_stage() {
	stops "the transfer directory changes" 65-lab-b "changed a file" 'FAKE_HOOK=single-vm snapshot\] 0@@mkdir "$M/w1/root/home/ubuntu/obs-lab-stage"'
}
c_lock() { mkdir -p "$C/home/.local/state/obs-lab/lock"; echo other >"$C/home/.local/state/obs-lab/lock/run-id"; stops "a lock left by another run" 20-create "exit 1, expected 0"; no_change
	check "  the lock is kept and reported as an observation" "$([[ -d $C/home/.local/state/obs-lab/lock && $out == *"does not show whether a command still runs"* ]] && echo yes)"; }
c_other() { stops "another VM changes state during the create" 21-inventory-created "another VM" 'FAKE_HOOK=^launch@@echo Suspended >$M/node01/state'; check "  prepare not run" "$(! grep -q '^transfer' "$FAKE_LOG" && echo yes)"; }
c_cp() { stops "cp appears during the first prepare" 70-inventory-after "another VM" 'FAKE_HOOK=^transfer@@cp -R $M/node01 $M/cp'; }
c_unmarked() {
	stops "w1 launched without its marker" 20-create "exit 1, expected 0" 'FAKE_HOOK=^launch@@rm $M/w1/marker'
	check "  nothing read in w1 after the stop (ownership not proven)" "$([[ $(reads) -eq 0 && -d $FAKE_MP/w1 && $out == *"nothing read in it"* ]] && echo yes)"
}
c_foreign() {
	stops "the marker changes between two reads" 31-tools "ownership of w1 is not proven now (foreign)" 'FAKE_HOOK=single-vm idle@@echo x >$M/w1/marker'
	check "  one read before it, none after; w1 kept" "$([[ $(reads) -eq 1 && -d $FAKE_MP/w1 ]] && echo yes)"
}
c_prepfail() {
	stops "the first prepare fails" 40-prepare-1 "exit 1, expected 0" FAKE_NODE_ENV=FAKE_APT_PARTIAL=2
	check "  the logs are collected after the stop; no second prepare; w1 kept" \
		"$(grep -q 'E: Sub-process' "$EVD/92-after-stop-logs.out" && [[ ! -e $EVD/63-prepare-2.cmd && -d $FAKE_MP/w1 && "$(cat "$EVD/92-after-stop-logs.exit")" == 0 ]] && echo yes)"
}
c_preplost() {
	stops "ownership lost while prepare fails" 40-prepare-1 "exit" 'FAKE_HOOK=node-run\] cni@@echo x >$M/w1/marker; rm -rf $M/w1/root/fake/dpkg'
	check "  no guest read after the stop; the refusal is recorded in the output" "$([[ ! -e $EVD/91-after-stop-idle.cmd && ! -e $EVD/92-after-stop-logs.cmd && $out == *"not proven now (foreign)"* ]] && echo yes)"
}
c_busy() { stops "dpkg is running in w1 before prepare" 30-idle "exit 3, expected 0" FAKE_NODE_ENV=FAKE_PGREP_BUSY=dpkg; check "  prepare not run" "$(! grep -q '^transfer' "$FAKE_LOG" && echo yes)"; }
c_pgrep() { stops "pgrep itself fails" 30-idle "exit 4, expected 0" FAKE_NODE_ENV=FAKE_PGREP_EXIT=3; }
c_show() { stops "systemctl cannot be queried" 53-state "exit 1, expected 0" FAKE_NODE_ENV=FAKE_SHOW_FAIL=1; }
c_kubelet() { stops "kubelet is starting, not inactive" 54-kubelet "no line 'ActiveState=inactive'" FAKE_NODE_ENV=FAKE_KUBELET_ACTIVE=activating; }
c_audit() { stops "dpkg --audit reports a package after prepare" 52-audit "unfinished packages" 'FAKE_HOOK=single-vm logs@@echo FAKE_DPKG_AUDIT=1 >$M/w1/env'; }
c_hold() { stops "a kernel hold is missing" 53-state "no line 'linux-modules-6.8.0-90-generic'" 'FAKE_HOOK=single-vm audit@@grep -v modules $M/w1/root/fake/holds >$M/h; mv $M/h $M/w1/root/fake/holds'; }
c_lists() { stops "the apt lists change during prepare" 55-lists-after "changed during prepare" 'FAKE_HOOK=^transfer@@echo new >$M/w1/root/var/lib/apt/lists/noble_InRelease'; }
c_scan() { stops "archive scan fails" 56-apt-archives "scan failed" FAKE_ARCHIVE_SCAN_ERROR=1; }
c_archive() { stops "a Kubernetes package in apt's default archives" 56-apt-archives "default archive directory" 'FAKE_HOOK=^transfer@@echo x >$M/w1/root/var/cache/apt/archives/kubelet_1_arm64.deb'; }
c_logs() { stops "two install logs after one prepare" 51-logs "not exactly one install-" 'FAKE_HOOK=node-run\] cni@@cp $M/w1/root/var/lib/obs-lab/log/install-*.log $M/w1/root/var/lib/obs-lab/log/install-20200101T000000Z-1.log'; }
# The second prepare: same size and mtime, other content; mode only; service.
c_content() { stops "a file changes during the second prepare (same size and mtime)" 65-lab-b "changed a file" 'FAKE_HOOK=single-vm snapshot\] 0@@f=$M/w1/root/etc/containerd/config.toml; touch -r $f $M/t; sed s/version/VERSION/ $f >$M/n; cat $M/n >$f; touch -r $M/t $f'; }
c_restart() { stops "containerd restarts during the second prepare" 66-state-b "containerd service" 'FAKE_HOOK=single-vm snapshot\] 0@@echo FAKE_CONTAINERD_START=2000 >$M/w1/env'; }
c_resume() { stops "the second prepare has work to do" 63-prepare-2 "P6 packages: healthy, no change" 'FAKE_HOOK=single-vm snapshot\] 0@@grep -v kubectl $M/w1/root/fake/holds >$M/h; mv $M/h $M/w1/root/fake/holds'; }
c_system() {
	svr FAKE_HOOK_AT=2 'FAKE_HOOK=node-run\] state-kernel@@echo x >$M/w1/root/etc/other'
	check "a file under /etc outside the lab's paths appears during the second prepare: recorded, still a pass" \
		"$([[ $rc -eq 0 && $out == *PASSED* ]] && grep -q '^> f .* /etc/other$' "$EVD/68-system-changes.txt" && echo yes)"
}
c_unreadable() { stops "a path of the snapshot cannot be read" 60-lab-a "expected 0" 'FAKE_HOOK=single-vm kubelet@@mkdir -p $M/w1/root/opt; chmod 000 $M/w1/root/opt'; chmod 755 "$FAKE_MP/w1/root/opt"; }
c_write() {
	SVR_TREE="$C/tree"; cp -R "$TREE" "$SVR_TREE"
	svr 'FAKE_HOOK=single-vm idle@@chmod 500 '"$SVR_TREE"'/bin/single-vm/*'
	check "the evidence directory becomes unwritable: stop on the failed exit-file write" "$([[ $rc -eq 1 && $out == *"STOPPED at 30-idle: cannot write the evidence file 30-idle.exit"* && $out == *"cannot write RESULT.txt"* && $out != *PASSED* ]] && echo yes)"
	check "  prepare not run, w1 kept" "$(! grep -q '^transfer' "$FAKE_LOG" && [[ -d $FAKE_MP/w1 ]] && echo yes)"
	chmod 700 "$SVR_TREE"/bin/single-vm/*; unset SVR_TREE
}
c_result() {
	SVR_TREE="$C/tree"; cp -R "$TREE" "$SVR_TREE"; rm -rf "$SVR_TREE/bin/single-vm"
	svr FAKE_HOOK_AT=2 'FAKE_HOOK=single-vm snapshot\] 0@@for e in '"$SVR_TREE"'/bin/single-vm/*/; do echo x >$e/RESULT.txt; done'
	check "the result cannot be written at the end: stopped, no pass reported" "$([[ $rc -eq 1 && $out == *"STOPPED at result: cannot write the evidence file RESULT.txt"* && $out != *PASSED* && "$(result)" == x ]] && echo yes)"
	rm -rf "${SVR_TREE:?}/bin/single-vm" "$FAKE_MP/w1" "$C/home/.local"; : >"$FAKE_LOG"
	svr FAKE_HOOK_AT=2 'FAKE_HOOK=single-vm snapshot\] 0@@for e in '"$SVR_TREE"'/bin/single-vm/*/; do echo x >${e%/}.sha256; done'
	check "the checksums cannot be written: stopped, RESULT.txt is not a pass" "$([[ $rc -eq 1 && "$(result)" == "STOPPED at result: cannot write the checksums"* && $out != *PASSED* ]] && echo yes)"
	unset SVR_TREE
}
c_signal() {
	local pid i
	env HOME="$C/home" PATH="$SAFE_PATH" TMPDIR="$WORK/tmp" FAKE_HOOK='node-run\] runtime@@trap "touch $M.terminated; exit 143" TERM; : >$M.at; sleep 3; : >$M.continued' bash "$TREE/scripts/cluster/single-vm-run.sh" "$REV" >"$C/out" 2>&1 &
	pid=$!
	for ((i = 0; i < 600; i++)); do [[ -e $FAKE_MP.at ]] && break; sleep 0.1; done
	kill -TERM "$pid"; rc=0; wait "$pid" || rc=$?
	for ((i = 0; i < 50; i++)); do [[ -e $FAKE_MP.terminated ]] && break; sleep 0.1; done
	out="$(cat "$C/out")"; EVD="$TREE/$(sed -nE 's/^single-vm: .*Evidence: (.*)$/\1/p' <<<"$out" | head -n 1)"
	check "TERM during the first prepare: interrupted, exit 130, not a pass" "$([[ $rc -eq 130 && "$(result)" == "INTERRUPTED at 40-prepare-1" && $out == *"may still be running"* ]] && echo yes)"
	check "  runtime interrupted before kernel, install, cni or report" "$([[ -f $FAKE_MP.at && -f $FAKE_MP.terminated && ! -e $FAKE_MP.continued ]] && ! grep -Eq 'node-run\] (kernel|install|cni|report)$' "$FAKE_LOG" && echo yes)"
	check "  nothing read in w1 after it, w1 kept" "$([[ "$(grep -c 'single-vm' "$FAKE_LOG")" == 3 && -d $FAKE_MP/w1 ]] && only_w1 && echo yes)"
}

CASES="$(declare -F | awk '$3 ~ /^c_/ {print substr($3, 3)}')"
[[ -z "${SVR_ONLY:-}" ]] || CASES=$SVR_ONLY
for c in $CASES; do
	while (($(jobs -rp | wc -l) >= ${SVR_JOBS:-4})); do sleep 0.1; done
	(setup "$c"; "c_$c") >"$WORK/res/$c" 2>&1 || echo "FAIL  case $c ended with an error (rc=$?)" >>"$WORK/res/$c" &
done
wait
pass=0 failc=0
for c in $CASES; do
	while IFS= read -r l; do
		echo "$l"
		case $l in PASS*) pass=$((pass + 1)) ;; *) failc=$((failc + 1)); [[ -z "${TEST_FAIL_FAST:-}" || $l != FAIL* ]] || exit 1 ;; esac
	done <"$WORK/res/$c"
done
echo "single-vm-run tests: $pass passed, $failc failed"
((failc == 0 && pass > 0))
