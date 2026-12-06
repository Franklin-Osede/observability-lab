# SPEC-001 — Tasks

Plan: everything that can be built without touching a cluster comes first.
Tasks that create VMs or modify a cluster require explicit approval from the
project owner before each run.

| # | Task | Commit | Status |
|---|---|---|---|
| T1 | Base `Makefile` with `help`, `check`, `lint` | spec-001 | Done |
| T2 | `lab.env.example` with context, expected nodes and node roles | spec-001 | Done |
| T3 | `scripts/lib/guard.sh` + `scripts/guard.sh` (FR-003), read-only | spec-001 | Done |
| T4 | `scripts/doctor.sh` / `make doctor` (FR-001, FR-002, FR-004 checks) | spec-001 | Done |
| T5 | `tests/guard_test.sh`: safety tests with a fake `kubectl` | spec-001 | Done |
| T6 | Label nodes `lab.io/pool` (FR-004, FR-006) — modifies cluster: `scripts/label-nodes.sh`, `make label-nodes`, `tests/label_nodes_test.sh` | spec-001 | Done on the old cluster (`multipass-lab`): applied and verified 2026-12-05 from `1392ce6` ([evidence](../../evidence/lab/2026-12-05-spec-001-t6-label-nodes.txt)). Re-run on obs-lab is T14 |
| T7 | kube-prometheus-stack values + install target on the platform node (FR-005) — modifies cluster | — | Pending; runs on obs-lab (obs-w2) after T14 |
| T8 | Amendment: dedicated cluster `obs-lab` as a new baseline (this change to spec, tasks, acceptance) | spec-001 | Applied 2026-12-06 with owner approval |
| T9 | Guard and doctor hardening (FR-003, FR-013): `LAB_KUBECONFIG` in `lab.env.example`, guard and `labctl` pin it; creates a minimal `cluster/obs-cluster.env` with the target definition only (context `obs-lab`, the three VM and node names, their roles) and its parser (data only, never sourced); normal mode checks `lab.env` against it before any call (stale configuration refused); doctor failures instead of prints; extended `tests/guard_test.sh`, new `tests/doctor_test.sh` and `make test-doctor` in `make check` | — | Pending (after T8) |
| T10 | Completes `cluster/obs-cluster.env` with VM sizes (FR-007) and every pin (FR-009), including the pinned package dependencies and the network-test image digest; the parser from T9 is extended to validate them, and `scripts/cluster/vms.sh` create / status / delete-own (FR-008, FR-012); stateful fake-multipass tests | — | Pending (after T9) |
| T11 | `lab_guard_bootstrap <phase>` in `scripts/lib/guard.sh` (FR-010) and `scripts/cluster/bootstrap.sh`: host and phase pin closure, kernel policy, image digest check, `kubeadm init`, flannel, join, kubeconfig publication (FR-009 to FR-012); fake multipass and API doubles | — | Pending (after T10) |
| T12 | Make targets `cluster-up`, `cluster-status`, `cluster-down` (section "modifies the host / cluster"); tests in `make check`; README cluster section with the runnable instructions | — | Pending (after T11) |
| T13 | Provision obs-lab through an evidence wrapper, then repeat `cluster-up` on the healthy cluster (zero changes) — creates VMs | — | Pending; two separate approvals (provision, repeat) |
| T14 | Label obs-w1 `workload` and obs-w2 `platform` with `make label-nodes` — modifies cluster | — | Pending; own approval, after T13 |

A proposed inventory of the old cluster was dropped on 2026-12-06 by owner
decision: the amendment uses the existing evidence only; no new query
of the old cluster was made. What that evidence records and what stays
unknown is listed in spec.md.

README: the change that applies this amendment (T8) only updates the
status table and adds a short migration note (why the lab moves, that
obs-lab is planned, that old results stay as recorded). No cluster commands
appear in the README until T12 adds the targets they use.

Tasks outside SPEC-001 that depend on obs-lab, each with its own approval:
AC-002-3 re-run on obs-w1 (SPEC-002), SPEC-002 T8 load-wrapper update, image
load and deploy, SPEC-002 T9 calibration.

## Design notes

- **Why a node allowlist instead of a marker ConfigMap?** A marker would need a
  write to the cluster during foundation work; the exact node list is just as
  specific to this lab and keeps the guard 100 % read-only.
- **Node labelling is validate-then-write.** `label-nodes.sh` reads both
  nodes as JSON and checks whether the `lab.io/pool` key is present (an empty
  value counts as present), keeps a correct value, stops on any other value,
  and runs a server-side dry run of every write before the first real write.
- **Ownership of a label is proven, not assumed.** Every write is conditional
  on the `resourceVersion` read (`--resource-version`) and never uses
  `--overwrite`. Without that, `kubectl label` succeeds when another process
  has just added the same value, and the run would claim and offer to remove
  a label it did not add. On a failed write the script prints
  `label-nodes.sh --undo <nodes>` for the labels this run added; undo runs the
  lab guard again, validates every node before removing anything, and removes
  only the expected value, conditionally on the `resourceVersion` it read.
  Trade-off: any concurrent change to the Node object (for example a status
  update) also makes the write fail. A conflict on the second node can leave
  the first node's label applied (the test that reports
  `added by this run: w1` shows this case). After a partial application,
  first check the state of both nodes, then decide whether to complete the
  assignment or undo the label that was added. Repeating the command
  completes T6 if both labels are still absent or already have the expected
  value; any other value stops it.
- **T6 lab run (old cluster).** `node01` → `lab.io/pool=workload`, `node02` →
  `lab.io/pool=platform`, both absent before and added by this run. The
  evidence header shows "working tree: 1 changed files": the only extra file
  `git status` counted was the evidence capture itself, reserved before the
  run started. The code executed corresponds to `1392ce6`. Those labels are
  still on the old cluster; removing them is out of scope.
- **Why a new baseline, not a replica.** The old cluster was installed by
  hand and its inputs were not recorded (spec.md). Replicating unknown inputs
  is not possible; pinning known ones is. Divergences from the recorded old
  values (memory capacity, kernel) are listed in the provisioning evidence.
- **Ownership marker (FR-008).** At creation, cloud-init writes a random
  installation token into each VM (for example `/etc/obs-lab/install-id`,
  root-only); the host keeps the same token outside git. Resume and delete
  require the token on every VM they touch. The token proves ownership; it is
  never printed or written to evidence.
- **Bootstrap barrier (FR-010).** Running pre-kubeconfig API calls inside
  obs-cp with admin.conf means no host context can be picked up by mistake
  during bootstrap. The failure this prevents: the guard refuses a
  half-built cluster and an installer falls back to the current context.
- **Kernel policy (FR-009).** The pinned image fixes the kernel at creation;
  disabling unattended-upgrades and holding kernel packages keeps it there.
  The provisioning evidence records `uname -r` per node and requires all three
  to match.
- **Dependencies added:** none in this amendment. T10 and T11 use bash,
  multipass, jq, curl, shasum and kubectl, all already used by the
  existing scripts. Inputs
  downloaded at provisioning time (Ubuntu image, packages, containerd, runc,
  CNI plugins, flannel images) are listed with their pins in
  `cluster/obs-cluster.env` and justified there.
