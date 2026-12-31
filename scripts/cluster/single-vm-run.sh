#!/usr/bin/env bash
# One guarded run of phase prepare on obs-w1 only (SPEC-001 T13a). Plan and
# approvals: specs/001-lab-foundation/single-vm-prepare.md.
#
# Usage: single-vm-run.sh APPROVED-COMMIT   (40 hex digits)
#
# Creates obs-w1, runs prepare twice, and records what it observes. It stops
# at the first thing that is not as expected. It never deletes, stops or
# repairs a VM: obs-w1 is kept after a pass and after a stop.
#   - The other VMs are only rows of the inventory: their names and states
#     must stay as they were, so obs-cp and obs-w2 must stay absent.
#   - Before each read inside obs-w1 the inventory, the install token and the
#     name-bound marker are checked again. Not proven: nothing is read in it.
#   - Each observation has its own files (NAME.cmd, .out, .err, .exit) in a new
#     private directory under bin/single-vm/. An unexpected exit code, or
#     evidence that cannot be written or read back, is a stop.
# Exit: 0 passed, 1 stopped, 130 interrupted.
set -euo pipefail
umask 077
set -o noclobber
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

EV="" STEP="local checks" TOUCHED=no IN_STOP=no ENDED=no OUT=""
say() { echo "single-vm: $*"; }
early() { ENDED=yes; echo "single-vm: REFUSED: $*: no VM contacted" >&2; exit 1; }

[[ $# -eq 1 && $1 =~ ^[0-9a-f]{40}$ ]] || early "usage: single-vm-run.sh APPROVED-COMMIT (40 hex digits)"
# The run uses the defaults of this checkout: nothing inherited redirects it.
for v in LAB_ROOT LAB_ENV_FILE LAB_CACHE_DIR OBS_LAB_STATE_DIR XDG_STATE_HOME OBS_RUN_ID OBS_NODE_ROOT OBS_NODE_UID GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR MULTIPASS_SERVER_ADDRESS; do
	[[ -z ${!v+x} ]] || early "$v is set in the environment (unset it)"
done
cd "$ROOT"
rev="$(git rev-parse --verify HEAD)" || early "cannot read the revision"
[[ $rev == "$1" ]] || early "HEAD is $rev, not the approved commit"
tree="$(git status --porcelain --untracked-files=all)" || early "cannot read the state of the working tree"
[[ -z $tree ]] || early "the working tree is not clean"
export LAB_ENV_FILE="$ROOT/lab.env.example"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"
lab_check_target_identity || early "target identity"
lab_check_host_closure || early "host closure"
VM=$OBS_WORKLOAD_NODE

# ------------------------------------------------------------- stop, evidence
result() { printf '%s\n' "$*" >"$EV/RESULT.txt" || echo "single-vm: cannot write RESULT.txt" >&2; }
kept() {
	say "$VM is kept if it exists. Do not repeat a step or repair it. Evidence: ${EV#"$ROOT"/}"
	[[ ! -e $OBS_LAB_STATE_DIR/lock ]] ||
		say "the lock $(obs_state_display)/lock exists. It does not show whether a command still runs, here or in the VM: check both before removing it by hand"
}
stop() {
	echo "single-vm: STOPPED at $STEP: $*" >&2
	[[ $IN_STOP == no ]] || exit 1
	ENDED=yes
	result "STOPPED at $STEP: $*"
	# What can still be read safely; each part on its own, failures recorded.
	if [[ $TOUCHED == yes ]]; then
		IN_STOP=yes
		(inventory 90-after-stop-inventory) || true
		(vm_read 91-after-stop-idle 0 "$G_IDLE") || true
		(vm_read 92-after-stop-logs 0 "$G_LOGS") || true
	fi
	kept
	exit 1
}
# After a signal nothing is read in the VM: work there may still be running.
worker="" starting=no pending=no
interrupted() {
	if [[ $starting == yes ]]; then pending=yes; return; fi
	trap '' INT TERM HUP
	if [[ -n $worker ]]; then
		# Only our own job group, including any foreground Multipass client.
		kill -TERM -- "-$worker" 2>/dev/null || true
		STEP=unknown
		[[ ! -f $EV/step.txt ]] || STEP="$(<"$EV/step.txt")"
		[[ ! -e $EV/20-create.cmd ]] || TOUCHED=yes
	fi
	ENDED=yes
	echo "single-vm: INTERRUPTED at $STEP" >&2
	result "INTERRUPTED at $STEP"
	[[ $TOUCHED == no ]] || say "a launch, apt or dpkg may still be running. A VM without this installation's marker is not claimed"
	kept
	exit 130
}
ended() { [[ $ENDED == yes ]] || { echo "single-vm: ENDED UNEXPECTEDLY at $STEP: not a pass" >&2; [[ -z $EV ]] || { result "ENDED UNEXPECTEDLY at $STEP"; kept; }; }; }

put() { printf '%s\n' "$2" >"$EV/$1" || stop "cannot write the evidence file $1"; }
# Keep the expected hashes in memory so a lost or replaced file cannot
# silently disappear from the final manifest.
manifest=""
seal() {
	local rows
	rows="$(cd "$EV" && shasum -a 256 -- "$@")" || stop "cannot hash $*"
	manifest+="$rows"$'\n'
}
step() {
	STEP=$1
	[[ $IN_STOP == yes ]] || printf '%s\n' "$STEP" >|"$EV/step.txt" || stop "cannot record current step"
}
# observe NAME EXPECTED-EXIT COMMAND...: sets OUT to its standard output.
observe() {
	local n=$1 want=$2 rc=0
	shift 2
	step "$n"
	say "$n"
	put "$n.cmd" "$*"
	"$@" </dev/null >"$EV/$n.out" 2>"$EV/$n.err" || rc=$?
	put "$n.exit" "$rc"
	seal "$n.cmd" "$n.out" "$n.err" "$n.exit"
	OUT="$(cat "$EV/$n.out")" || stop "cannot read back $n.out"
	((rc == want)) || stop "exit $rc, expected $want (see $n.out, $n.err)"
}
expect() { [[ $OUT == "$1" ]] || stop "$2"; }
has_line() { grep -qxF -- "$1" <<<"$OUT" || stop "no line '$1'"; }

# inventory NAME: sets OTHERS, "name state" of every VM except obs-w1.
inventory() {
	step "$1"
	obs_inventory || stop "the VM inventory cannot be read"
	put "$1.json" "$OBS_INVENTORY"
	seal "$1.json"
	OTHERS="$(jq -r --arg n "$VM" '.list[] | select(.name != $n) | "\(.name) \(.state)"' <<<"$OBS_INVENTORY" | sort)" || stop "the VM inventory cannot be parsed"
}
others_unchanged() { inventory "$1"; [[ $OTHERS == "$BEFORE" ]] || stop "another VM appeared, disappeared or changed state"; }

owned() {
	OBS_CLASS=unknown
	obs_token_load && obs_inventory && obs_classify "$VM" && [[ $OBS_CLASS == owned ]]
}
# vm_read NAME EXPECTED-EXIT SCRIPT [ARG...]: a read-only script in obs-w1.
vm_read() {
	local n=$1 want=$2 script=$3
	shift 3
	step "$n"
	owned || stop "ownership of $VM is not proven now ($OBS_CLASS): nothing read in it"
	observe "$n" "$want" multipass exec "$VM" -- sudo bash -c "$script" obs-lab "$@"
	[[ $script == "$G_AUDIT" || -n $OUT ]] || stop "empty guest observation"
}

# ------------------------------------------------- read-only scripts in the VM
# The first line names each one. OBS_NODE_ROOT is unset in a VM (tests only).
# shellcheck disable=SC2016 # expands inside the VM
G_IDLE='# single-vm idle
r=0; p="$(pgrep -l -x "apt|apt-get|dpkg|unattended-upgr|cloud-init")" || r=$?
case $r in 1) echo idle ;; 0) echo "busy: $p"; exit 3 ;; *) echo "pgrep failed: $r" >&2; exit 4 ;; esac'
G_TOOLS='# single-vm tools
set -eu; uname -r; apt-get --version; dpkg --version'
# shellcheck disable=SC2016 # expands inside the VM
G_LOGS='# single-vm logs
set -eu; cd "${OBS_NODE_ROOT:-}/var/lib/obs-lab/log"
for f in *; do test -f "$f"; echo "== $f"; cat "$f"; done'
G_AUDIT='# single-vm audit
dpkg --audit'
# Holds, the installed version of every package, containerd as systemd sees it.
# shellcheck disable=SC2016 # expands inside the VM
G_STATE='# single-vm state
set -eu; echo "== holds"; apt-mark showhold
echo "== packages"; dpkg-query -W -f="\${Package} \${Version} \${db:Status-Status}\n"
echo "== containerd"; systemctl show -p LoadState -p ActiveState -p MainPID -p ExecMainStartTimestampMonotonic containerd'
G_KUBELET='# single-vm kubelet
systemctl show -p LoadState -p ActiveState -p SubState -p UnitFileState kubelet'
# snapshot HASH PATH...: one line per path, recursively: type, mode, owner:group,
# size, mtime, ctime, SHA-256 (HASH=1) or link target, path. A missing path is
# "absent"; a path that cannot be read is an error.
# shellcheck disable=SC2016 # expands inside the VM
G_SNAP='# single-vm snapshot
exec perl -MDigest::SHA -e '\''
my $h = shift; my $r = $ENV{OBS_NODE_ROOT} // "";
sub w {
	my $p = shift; my @s = lstat "$r$p";
	if (!@s) { $! == 2 or die "$p: $!\n"; print "absent $p\n"; return }
	my $t = -l _ ? "l" : -d _ ? "d" : -f _ ? "f" : "o"; my $x = "-";
	if ($t eq "l") { $x = readlink "$r$p"; defined $x or die "$p: $!\n" }
	if ($t eq "f" && $h) { $x = Digest::SHA->new(256)->addfile("$r$p")->hexdigest }
	printf "%s %04o %d:%d %d %d %d %s %s\n", $t, $s[2] & 07777, $s[4], $s[5], $s[7], $s[9], $s[10], $x, $p;
	if ($t eq "d") {
		opendir my $d, "$r$p" or die "$p: $!\n";
		my @e;
		while (1) {
			$! = 0; my $entry = readdir $d;
			if (!defined $entry) { die "$p: $!\n" if $!; last }
			push @e, $entry unless $entry =~ /^\.\.?$/;
		}
		closedir $d or die "$p: $!\n";
		@e = sort @e;
		w("$p/$_") for @e;
	}
}
w($_) for @ARGV;
# Include installed package files outside the fixed paths, including units.
if ($ARGV[0] eq "/var/lib/obs-lab") {
	for my $pkg (qw(kubeadm kubelet kubectl cri-tools kubernetes-cni)) {
		open my $list, "-|", "dpkg", "-L", $pkg or die "$pkg: $!\n";
		my $count = 0;
		while (<$list>) {
			chomp; m{^/} or die "$pkg: bad path\n";
			next if -d "$r$_" && !-l "$r$_";
			w($_); $count++;
		}
		close $list && $count or die "$pkg: incomplete file list\n";
	}
}
close STDOUT or die "stdout: $!\n";
'\'' "$@"'
# What prepare writes, or apt and dpkg on its behalf: must not change in the
# second run.
LAB_PATHS=(/var/lib/obs-lab /home/ubuntu/obs-lab-stage /etc/default/kubelet /etc/containerd /etc/modules-load.d /etc/sysctl.d /etc/systemd/system/containerd.service
	/etc/systemd/system/multi-user.target.wants/containerd.service /etc/apt /etc/kubernetes /etc/cni /usr/local/bin /usr/local/sbin
	/opt/cni /usr/bin/kubeadm /usr/bin/kubelet /usr/bin/kubectl /usr/bin/crictl /var/lib/dpkg/status
	/var/lib/apt/extended_states /var/lib/apt/lists /var/log/apt /var/log/dpkg.log)
# Changed by the system on its own as well: the difference is recorded, not judged.
SYSTEM_PATHS=(/etc /var/lib/dpkg /var/lib/apt /var/cache/apt)

# ---------------------------------------------------------------- the run
trap ended EXIT
trap interrupted INT TERM HUP
base="$ROOT/bin/single-vm"
[[ ! -L $ROOT/bin && ! -L $base ]] || early "bin/ or bin/single-vm is a link"
mkdir -p "$base" || early "cannot create bin/single-vm"
d="$base/$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir "$d" || early "cannot create a new evidence directory"
EV=$d
put run.txt "revision: $rev
vm: $VM
started: $(date -u +%Y-%m-%dT%H:%M:%SZ)
lab.env: lab.env.example
cache: ${LAB_CACHE_DIR#"$ROOT"/}
state: $(obs_state_display)"

seal run.txt

# Wait on a dedicated process group. Bash defers signal traps while a
# foreground command runs, but interrupts wait immediately. Keep descendants
# in this group, including inventory reads and the stop diagnostics. The group
# is in the background of the terminal: a client that read the terminal would
# suspend all of it (SIGTTIN) and the wait would never end, so it gets no input.
set -m
starting=yes
(
set +m
trap - EXIT INT TERM HUP
# 1. Host, read-only
observe 10-multipass-version 0 multipass version
observe 11-disk 0 df -Pk "$ROOT"
free="$(awk 'NR == 2 {print $4}' <<<"$OUT")"
[[ $free =~ ^[0-9]+$ && $free -ge $((30 * 1024 * 1024)) ]] || stop "less than 30 GB of disk free, or unreadable"
observe 12-memory 0 memory_pressure
free="$(sed -nE 's/^System-wide memory free percentage: ([0-9]+)%$/\1/p' <<<"$OUT")"
[[ $free =~ ^[0-9]+$ && $free -ge 25 ]] || stop "less than 25 % of memory free, or unreadable"
inventory 13-inventory-before
BEFORE=$OTHERS
for v in $(obs_names); do
	if obs_inv_has "$v"; then stop "$v already present"; fi
done
# Exit 1 also means other things: only three "absent" lines are accepted.
observe 14-status 1 "$ROOT/scripts/cluster/vms.sh" status
expect "$(for v in $(obs_names); do echo "vms: $v: absent"; done)" "the three obs VMs are not all absent"

# 2. Create obs-w1 only
TOUCHED=yes
observe 20-create 0 "$ROOT/scripts/cluster/vms.sh" create "$VM"
has_line "vms: OK: $VM created"
others_unchanged 21-inventory-created

# 3. The VM before prepare
vm_read 30-idle 0 "$G_IDLE"
expect idle "a package tool or cloud-init is running in $VM"
vm_read 31-tools 0 "$G_TOOLS"
vm_read 32-lists-before 0 "$G_SNAP" 1 /var/lib/apt/lists
lists=$OUT

# 4. First prepare
observe 40-prepare-1 0 "$ROOT/scripts/cluster/bootstrap.sh" prepare "$VM"
has_line "bootstrap: OK: prepared $VM"

# 5. What it left
vm_read 50-idle 0 "$G_IDLE"
expect idle "a package tool or cloud-init is running in $VM"
vm_read 51-logs 0 "$G_LOGS"
for k in 'install-.*\.log' 'plan-.*\.simulate\.txt' 'plan-.*\.uris\.txt' 'plan-.*\.uris-stderr\.txt'; do
	[[ "$(grep -cE "^== $k\$" <<<"$OUT")" == 1 ]] || stop "not exactly one $k in the logs of prepare"
done
vm_read 52-audit 0 "$G_AUDIT"
expect "" "dpkg --audit reports unfinished packages"
vm_read 53-state 0 "$G_STATE"
for p in KUBEADM KUBELET KUBECTL CRI_TOOLS KUBERNETES_CNI; do
	n="$(tr 'A-Z_' 'a-z-' <<<"$p")" v="OBS_PKG_$p"
	has_line "$n" # the hold
	has_line "$n ${!v} installed"
done
has_line "linux-image-$OBS_KERNEL"
has_line "linux-modules-$OBS_KERNEL"
has_line ActiveState=active
service_identity() {
	if ! grep -Ex 'MainPID=[1-9][0-9]*' <<<"$OUT" >/dev/null ||
		! grep -Ex 'ExecMainStartTimestampMonotonic=[1-9][0-9]*' <<<"$OUT" >/dev/null; then
		stop "missing containerd process or start time"
	fi
}
service_identity
vm_read 54-kubelet 0 "$G_KUBELET"
has_line LoadState=loaded
has_line ActiveState=inactive
vm_read 55-lists-after 0 "$G_SNAP" 1 /var/lib/apt/lists
expect "$lists" "/var/lib/apt/lists changed during prepare"
vm_read 56-apt-archives 0 "$G_SNAP" 1 /var/cache/apt/archives
rc=0
grep -E '/(kube[a-z-]*|cri-tools)_[^/]*\.deb$' <<<"$OUT" >/dev/null || rc=$?
((rc == 1)) || stop "a Kubernetes package is in apt's default archive directory or the scan failed"

# 6. Second prepare: must change nothing
vm_read 60-lab-a 0 "$G_SNAP" 1 "${LAB_PATHS[@]}"
lab_a=$OUT
vm_read 61-state-a 0 "$G_STATE"
service_identity
state_a=$OUT
vm_read 62-system-a 0 "$G_SNAP" 0 "${SYSTEM_PATHS[@]}"
observe 63-prepare-2 0 "$ROOT/scripts/cluster/bootstrap.sh" prepare "$VM"
has_line "bootstrap: OK: prepared $VM"
for s in "P1 files" "P2 runtime" "P3 kernel" "P6 packages"; do has_line "bootstrap: $VM: $s: healthy, no change"; done
vm_read 64-idle 0 "$G_IDLE"
expect idle "a package tool or cloud-init is running in $VM"
vm_read 65-lab-b 0 "$G_SNAP" 1 "${LAB_PATHS[@]}"
expect "$lab_a" "the second prepare changed a file (compare 60-lab-a.out and 65-lab-b.out)"
vm_read 66-state-b 0 "$G_STATE"
expect "$state_a" "the second prepare changed holds, packages or the containerd service (61-state-a.out, 66-state-b.out)"
vm_read 67-system-b 0 "$G_SNAP" 0 "${SYSTEM_PATHS[@]}"
rc=0
diff "$EV/62-system-a.out" "$EV/67-system-b.out" >"$EV/68-system-changes.txt" || rc=$?
((rc <= 1)) || stop "cannot compare the system paths"

seal 68-system-changes.txt

# 7. The other VMs
others_unchanged 70-inventory-after
if ! obs_inv_has "$VM" || ! owned; then stop "$VM missing or ownership not proven at finish"; fi
step result
seal step.txt
printf '%s' "$manifest" >"$EV.sha256" || stop "cannot write the checksums of the evidence"
saved="$(cat "$EV.sha256")" || stop "cannot read the checksums"
[[ $saved == "${manifest%$'\n'}" ]] || stop "incomplete checksum file"
(cd "$EV" && shasum -a 256 -c "$EV.sha256" >/dev/null) ||
	stop "evidence missing or changed"
) </dev/null &
worker=$!
starting=no
set +m
[[ $pending == no ]] || interrupted
rc=0
wait "$worker" || rc=$?
worker=""
STEP=result
if ((rc != 0)); then
	[[ ! -e $EV/RESULT.txt ]] || ENDED=yes
	exit "$rc"
fi
# The last write, and checked: a pass exists only when RESULT.txt says so.
put RESULT.txt "PASSED: every check of this script held on $VM at $rev"
ENDED=yes
say "PASSED. System paths changed between the two snapshots (recorded, not judged): $(grep -c '^[<>]' "$EV/68-system-changes.txt" || true) line(s)"
kept
say "deleting $VM needs its own approval, after the evidence is reviewed"
