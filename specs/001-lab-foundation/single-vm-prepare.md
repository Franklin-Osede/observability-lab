# SPEC-001 T13a: one real run of `prepare` on a single VM

Status: PROPOSED, revised 2026-12-31. The code is written and tested with fake
tools only. No real run has been made. VM inventory is unverified. The run and
the later deletion each need their own approval from the project owner.

The first version (2026-12-30) was rejected in review: its pasted commands
printed STOP and carried on, and some of its checks could hide a failure. They
are replaced by one script, [`single-vm-run.sh`](../../scripts/cluster/single-vm-run.sh),
that stops at the first unexpected result.

## Why, and what it does not cover

`prepare` (T11a, T11d) has only been tested with fake tools. T11b and T11c build
on it, so its assumptions about real apt, dpkg and multipass are checked first,
on one VM.

[tasks.md](tasks.md) reserves runs on real VMs for T13. This is one limited
exception: **obs-w1 only** (the smallest: 2 CPUs, 3 GB of memory, 15 GB of
disk), create, `prepare` twice, collect. Full provisioning and the AC-001-16 to
AC-001-18 evidence stay in T13. No acceptance criterion passes through this run.

## Procedure

### 1. The run (needs approval, for one named commit)

From a clean checkout of the approved commit, Mac on AC power, with a bash 4 or
later first in `PATH`. Use the default local Multipass endpoint and the
approved cache in `bin/cache`. Keep local notes outside the clean checkout.
Do not run other lab commands during the experiment. The lock covers each
mutating command separately.

```bash
git rev-parse HEAD          # must be the approved commit
git status --porcelain --untracked-files=all      # must print nothing
caffeinate -is scripts/cluster/single-vm-run.sh APPROVED_COMMIT   # its 40 hex digits
```

Run it once. A stop is a result, not a reason to run it again.

### 2. Review of the evidence (no VM needed)

The raw files are in `bin/single-vm/<run>/` (git-ignored, private), their
checksums next to it on a completed run. Require exit 0, the exact PASSED
line naming the revision in `RESULT.txt`, and a successful
`(cd "bin/single-vm/$RUN" && shasum -a 256 -c "../$RUN.sha256")`.
The manifest covers the observations and run metadata. The final result is
written last and checked separately. A stopped run may lack a manifest. A reviewed copy without tokens, home paths or IP
addresses goes to `evidence/lab/<date>-spec-001-t13a-single-vm-prepare.txt`,
also when the run stopped.

### 3. Deletion of obs-w1 (needs its own approval, after the review)

Not part of the script. `delete-own` proves ownership, asks to type
`delete obs-w1`, checks ownership again, and checks that the other VMs did not
change. In bash, with RUN set to the name of the run's directory:

```bash
RUN='...'                   # fill in
export LAB_ENV_FILE="$PWD/lab.env.example"
rc=0; scripts/cluster/vms.sh delete-own obs-w1 || rc=$?
echo "delete-own exit: $rc" | tee "bin/single-vm/$RUN.delete.txt"
scripts/cluster/vms.sh status    # exit 1 and three "absent" lines
```

## What the script does

| Step | Action | Continues only if |
|---|---|---|
| local | revision, clean tree, no inherited `LAB_*`, `OBS_*` or `GIT_*` setting that redirects it, target definition, 48 pins and 9 cached files | all hold; otherwise no VM is contacted |
| 10-14 | multipass version, disk, memory, inventory, `vms.sh status` | 30 GB of disk and 25 % of memory free, no obs VM at first inventory and exactly three "absent" lines at status |
| 20-21 | `vms.sh create obs-w1`; inventory | created, owned and healthy; every other VM as before |
| 30-32 | in obs-w1: idle, tool versions, apt lists | no apt, dpkg, unattended-upgrade or cloud-init process |
| 40 | `bootstrap.sh prepare obs-w1` | exit 0 and its OK line |
| 50-56 | in obs-w1: idle, logs, `dpkg --audit`, state, kubelet, apt lists, default archives | see "Expected results" |
| 60-68 | snapshot, second `prepare`, snapshot | four "healthy, no change" lines; lab files and state identical |
| 70 | inventory | obs-w1 present, Running and owned, every other VM as before |

Rules for every step:

- The script never deletes, stops, starts or repairs a VM.
- Before each read in obs-w1 the inventory, the install token and the
  name-bound marker are checked again. If ownership is not proven, nothing is
  read. The check itself reads one thing in the VM: the marker's SHA-256.
- Each observation has its own command, output, error and exit code file. An
  unexpected exit code stops the run, and so does evidence that cannot be
  written or read back. The evidence directory is new for each run.
- The run uses `lab.env.example`, which matches `cluster/obs-cluster.env`. The
  owner's `lab.env` is not read or changed.

Never touched: the VMs controlplane, node01 and node02 (rows of the inventory
only) and `~/.kube/config`. Changed on the Mac: the VM obs-w1,
`~/.local/state/obs-lab` (install token, intent log, lock) and `bin/single-vm/`.

## Expected results

| To establish | Expected | Files |
|---|---|---|
| multipass fields, sizes, cloud-init, kernel | the create and prepare barriers accept them | 20, 40 |
| apt's plan, download check and `Get:` lines | `prepare` accepts them; the exact text is read in the review | 51 |
| No unexpected package acquisition | apt reports none, with downloads disabled; `/var/lib/apt/lists` unchanged | 51, 55 |
| Archive isolation | no Kubernetes package in apt's default archive directory | 56 |
| `_apt` permissions | the files are root-only, so apt may warn that it reads them as root: recorded, not judged | 51 |
| Versions and holds | five packages at their pins and held; running kernel's image and modules held; `dpkg --audit` empty | 52, 53 |
| kubelet | loaded and inactive. Whether it is enabled is recorded, not judged | 54 |
| Second run changes nothing | see below | 60-67 |
| Other VMs | same names and states | 21, 70 |

**No change** compares, for every path `prepare` writes (directly or through
apt and dpkg): type, mode, owner and group, size, modification and change
time, SHA-256 or link target. The comparison includes the transfer stage and
non-directory paths listed by `dpkg -L` for all five packages. It also
compares holds, all package versions,
and containerd's process and start time. `/etc`, `/var/lib/dpkg`,
`/var/lib/apt` and `/var/cache/apt` as a whole also change without `prepare`:
their difference is recorded in file 68 and read in the review.

## Limits

- The VM's network stays on. The run can show that apt reported no unexpected
  acquisition with downloads disabled, not that nothing was downloaded.
- The ownership check and the read after it are separate calls.
- The idle check looks for process names at one moment.
- There is no time limit of its own: if a multipass call hangs, interrupt it.
- A pass is about one VM, one day and these pins. It says nothing about
  `kubeadm init`, joins, or a rebuild from an empty cache.

## After a stop or an interruption

- **Stop:** the script records the reason in `RESULT.txt`. If obs-w1 may exist,
  it tries to read the inventory, the idle check and prepare's logs, with the
  same ownership rule. Keep the VM and report. A fix changes the code, the
  fakes and the tests on a branch with its own review; a new run needs a new
  approval and a newly created VM.
- **Interruption** (Ctrl-C, TERM, HUP) sends TERM to the host workflow and
  its Multipass client as a separate process group. Do not retry or inspect
  the guest automatically. Even if the client exits,
  a launch, apt or dpkg may still be running there. `kill -9` or a power loss
  can leave no `RESULT.txt`. A run without one did not pass.
- **Terminal:** the workflow runs in the background of the terminal and gets no
  input from it, so a key pressed during the run cannot suspend it.
- **Lock:** a lock left in `~/.local/state/obs-lab` does not show whether a
  command still runs. Remove it by hand only after checking for lab commands on
  the Mac and package tools in the VM.
- **No marker:** if the launch was cut off before cloud-init wrote the marker,
  the VM cannot be told apart from a foreign one. No lab command claims or
  deletes it; the owner inspects it and decides.

## Backlog (non-blocking)

- Record subsecond timestamps in the snapshot. The current comparison uses
  whole seconds plus content hashes and metadata. A same-content rewrite
  within one second can escape detection.
- Preserve a partial checksum manifest after a stop when storage permits.
  Retain all available files even if the manifest is missing.
- `make check` took between 15 and 27 minutes on the macOS runner; the CI
  limit is 30. Shorten it or raise the limit before adding much more.

## Approvals

1. Done 2026-12-31: `vms.sh create VM...` and this script, code and fake-tool
   tests only.
2. One run of the script at a named commit. Not given.
3. The deletion of obs-w1, after the evidence is reviewed. Not given.
