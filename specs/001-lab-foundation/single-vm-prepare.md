# SPEC-001 T13a: one real run of `prepare` on a single VM

Status: PROPOSED (2026-12-30). Nothing here is approved, and nothing has been
run. No VM exists for it yet. Each approval in the last section is given
separately by the project owner.

## Why, and what it does not cover

`prepare` (T11a, T11d) has only been tested with fake tools. The next tasks
(T11b, T11c) build on it, so its assumptions about real apt, dpkg and
multipass are checked first, on one VM, before that code is written.

[tasks.md](tasks.md) reserves runs on real VMs for T13. This is one limited
exception: **obs-w1 only**, create, `prepare` twice, collect, delete. Full
provisioning, three VMs, `kubeadm init`, joins and the AC-001-16 to AC-001-18
evidence stay in T13. No acceptance criterion is marked as passed by this run.

obs-w1 is proposed because it is the smallest of the three (2 CPUs, 3 GB of
memory, 15 GB of disk).

## Prerequisite: create one VM (code change, own approval)

`scripts/cluster/vms.sh create` takes no names and launches every absent obs
VM, so today it would create all three. It has to accept names, as `delete-own`
and `bootstrap.sh prepare` already do:

- `vms.sh create obs-w1` launches only obs-w1; without names nothing changes;
- a name that is not an obs VM, or given twice, is refused before any
  multipass call;
- the create barrier still classifies all three VMs and refuses on any that is
  foreign, unmarked, stopped or unhealthy;
- tests and mutations in the T10a suites, in its own commit and review.

Launching the VM by hand with `multipass launch` is not an alternative: without
this installation's marker, `prepare` and `delete-own` refuse it.

## Checked offline (2026-12-30)

- Dependencies: of the five pinned packages only kubelet declares any
  (`kubernetes-cni`, `mount`, `util-linux`, `libc6`; it recommends
  `iptables`). kubernetes-cni is one of the five; the others are in the package list (`.manifest`) of
  the pinned image, so apt should have nothing to fetch. Read from the cached
  files; not a result on a VM.
- `lab.env` on this Mac may still describe the old cluster, and is then
  refused. The run uses `LAB_ENV_FILE=lab.env.example`, which matches
  `cluster/obs-cluster.env`; `lab.env` is not changed.

## Safety barriers

| Barrier | Where |
|---|---|
| Only the name obs-w1 is passed to a command that changes anything | commands below |
| Target definition checked before any multipass call | `lab_check_target_identity` |
| 48 pins and 9 cached files intact, before create and before every changing step | `lab_check_host_closure` |
| Ownership: name-bound installation marker | `obs_classify` |
| Sizes, private IPv4, cloud-init done, pinned kernel, before every changing step | `lab_guard_bootstrap prepare` |
| One run at a time | host lock |
| Simulated install and download check pass before the install; downloads disabled in the install | `prepare.sh` |
| Other VMs: names and states equal before and after | steps 1 and 7, and `delete-own` |

Never touched: the VMs controlplane, node01 and node02, `~/.kube/config`, the
owner's `lab.env`. Never used: `multipass delete --all`, `purge`, `stop`,
`restart`, a direct `apt` or `dpkg` change in the VM.

Changed on the Mac: the VM obs-w1, `~/.local/state/obs-lab` (install token,
intent log and lock; it does not exist yet) and `bin/single-vm/` (raw output,
git-ignored). The lab's commands ask for no download, but the VM's network is
not blocked.

## Commands

Run in one bash shell, from a clean checkout of the approved revision, with
the Mac on AC power and kept awake. Each step runs only if the one before it
met its expected result.

```bash
# 0. Setup: no VM is contacted
set -uo pipefail
APPROVED='...'                       # fill in: the approved commit (40 hex digits)
[[ "$(git rev-parse HEAD)" == "$APPROVED" && -z "$(git status --porcelain)" ]] || echo STOP
export LAB_ENV_FILE="$PWD/lab.env.example"
EV="$PWD/bin/single-vm/$(date -u +%Y%m%dT%H%M%SZ)"; mkdir -p "$EV"
run() { # NAME COMMAND...: output and exit code into $EV/NAME.txt
  local n=$1 rc=0; shift
  printf '$ %s\n' "$*" >"$EV/$n.txt"
  "$@" >>"$EV/$n.txt" 2>&1 || rc=$?
  echo "exit: $rc" >>"$EV/$n.txt"; cat "$EV/$n.txt"; return "$rc"
}
others() { multipass list --format json | jq -r '.list[] | select(.name | startswith("obs-") | not) | "\(.name) \(.state)"' | sort; }
vm_read() { # NAME SCRIPT: a read-only script in the VM, as root
  run "$1" multipass exec obs-w1 -- sudo bash -c "$2"
}

# 1. Host checks, read-only
run 10-inputs make cluster-check-inputs
run 11-host bash -c 'multipass version; df -h /; memory_pressure | tail -n 1'
run 12-others-before others
run 13-status scripts/cluster/vms.sh status    # exit 1 is expected: all three absent

# 2. Create obs-w1 (needs the prerequisite)
run 20-create scripts/cluster/vms.sh create obs-w1

# 3. The VM before prepare, read-only
vm_read 30-before 'uname -r; apt-get --version | head -n 1; apt-mark showhold
  dpkg-query -W mount util-linux libc6 iptables; ls -lR /var/lib/apt/lists'

# 4. First prepare
run 40-prepare-1 scripts/cluster/bootstrap.sh prepare obs-w1

# 5. Collect, read-only (also after a stop in step 4)
vm_read 50-logs 'cd /var/lib/obs-lab/log && for f in *; do echo "== $f"; cat "$f"; done'
vm_read 51-after 'dpkg --audit; apt-mark showhold; ls -lR /var/lib/apt/lists
  ls -lR /var/lib/obs-lab/apt-archives /var/cache/apt/archives
  cat /var/log/apt/history.log; systemctl is-active containerd; systemctl is-enabled kubelet; systemctl is-active kubelet'

# 6. Second prepare: must change nothing
SNAP='find /var/lib/obs-lab /etc/containerd /etc/apt /etc/modules-load.d /etc/sysctl.d /etc/systemd/system /usr/local/bin /usr/local/sbin /opt/cni /var/lib/dpkg/status /var/lib/apt/extended_states /var/log/apt -printf "%p %T@ %s %m %u\n" | sort; apt-mark showhold'
vm_read 60-snap-a "$SNAP"
run 61-prepare-2 scripts/cluster/bootstrap.sh prepare obs-w1
vm_read 62-snap-b "$SNAP"
run 63-snap-diff diff "$EV/60-snap-a.txt" "$EV/62-snap-b.txt"

# 7. Cleanup (own approval): asks to type "delete obs-w1"
scripts/cluster/vms.sh delete-own obs-w1 2>&1 | tee "$EV/70-delete.txt"
run 71-others-after others
run 72-others-diff diff <(tail -n +2 "$EV/12-others-before.txt") <(tail -n +2 "$EV/71-others-after.txt")
```

## Expected results

| To establish | Expected | File |
|---|---|---|
| multipass field names, sizes within 85 % to 100 %, cloud-init exit code | create ends with "launched and verified" | 20 |
| Kernel | `uname -r` equals `OBS_KERNEL` | 30 |
| `Inst` and `Conf` lines | five of each, `NAME (VERSION ...`, at the pins, nothing else | 50, `plan-*.simulate.txt` |
| `--print-uris` | empty, or only records of the five files; exit 0 | 50, `plan-*.uris.txt` |
| `Get:` lines | none, or only the five submitted files | 50, `install-*.log` |
| Nothing downloaded | as above; `/var/lib/apt/lists` the same before and after | 30, 50, 51 |
| Archive isolation | apt accepts the per-attempt directory; no Kubernetes package in `/var/cache/apt/archives` | 51 |
| `_apt` permissions | the files are root-only (0700), so apt may warn that it reads them unsandboxed as root: recorded, not a failure if the install succeeds | 50 |
| Versions and holds | five packages at their pins, five holds plus the kernel holds of cloud-init | 40 (P8), 51 |
| CNI and inventory | P7 passes; the P8 list includes the five packages | 40 |
| kubelet | installed, not running: nothing starts it before `kubeadm init` | 51 |
| Second run changes nothing | P1, P2, P3 and P6 say "healthy, no change"; empty snapshot diff | 61, 63 |
| Other VMs | same names and states | 72 |

The run passes only if every row holds. Any other line format is a finding,
even if `prepare` accepts it.

## Stop conditions

Stop at the first of these. Do not repeat a step, repair the VM or edit code
in the middle of the run.

- The revision is not the approved one, or the tree is not clean.
- Step 1: the inputs check fails, an obs VM already exists, or less than 30 GB
  of disk or 25 % of memory is free.
- Any command exits nonzero, except `vms.sh status` in step 1 and the
  `systemctl` queries for kubelet, which are only recorded.
- A refusal (exit 4) or a verification failure (exit 5) in `prepare`.
- A download, or a `Get:` line for anything but the five files.
- The second `prepare` changes something.
- Another VM changes its state.

After a stop: run step 5 if the VM is reachable, keep the VM, and report. If
real apt behaves differently from the fake tools, the fix, the fakes and the
tests change on a branch with its own review, and a new run needs a new
approval, on a newly created VM.

If a run is killed, the lock under `~/.local/state/obs-lab` stays. It is
removed by hand only after checking that no lab command is running.

## Evidence and cleanup

- Raw output stays in `bin/single-vm/<run>` (git-ignored). A reviewed copy goes
  to `evidence/lab/<date>-spec-001-t13a-single-vm-prepare.txt`: revision,
  commands, exit codes, results per row of the table above, apt's output. No
  token, home path or IP address. A stopped run is recorded as well.
- The evidence is collected and checked before the VM is deleted.
- obs-w1 is deleted after a passing run, so T13 starts from no VMs. Only
  `delete-own` is used: it proves ownership, asks for the typed confirmation
  and checks that the other VMs did not change.

## Approvals needed, each on its own

1. The prerequisite: `vms.sh create VM...`, code and fake-tool tests only.
2. This exception and one run of steps 0 to 6, at a named commit.
3. Step 7, the deletion of obs-w1, after the evidence is checked.
