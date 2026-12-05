# SPEC-001 — Tasks

Plan: everything that can be built without touching the cluster comes first
(T1–T4). Tasks that modify the cluster (T5–T7) require explicit approval from
the project owner before they run.

| # | Task | Commit | Status |
|---|---|---|---|
| T1 | Base `Makefile` with `help`, `check`, `lint` | spec-001 | Done |
| T2 | `lab.env.example` with context, expected nodes and node roles | spec-001 | Done |
| T3 | `scripts/lib/guard.sh` + `scripts/guard.sh` (FR-003), read-only | spec-001 | Done |
| T4 | `scripts/doctor.sh` / `make doctor` (FR-001, FR-002, FR-004 checks) | spec-001 | Done |
| T5 | `tests/guard_test.sh`: safety tests with a fake `kubectl` | spec-001 | Done |
| T6 | Label nodes `lab.io/pool` (FR-004, FR-006) — modifies cluster: `scripts/label-nodes.sh`, `make label-nodes`, `tests/label_nodes_test.sh` | spec-001 | Done: applied and verified on the lab 2026-12-05 from `1392ce6` ([evidence](../../evidence/lab/2026-12-05-spec-001-t6-label-nodes.txt)) |
| T7 | kube-prometheus-stack values + install target on platform node (FR-005) — modifies cluster | — | Pending approval |

T6 lab run: `node01` → `lab.io/pool=workload`, `node02` → `lab.io/pool=platform`,
both absent before and added by this run (writes conditional on the
`resourceVersion` read). The evidence header shows "working tree: 1 changed
files": the only extra file `git status` counted was the evidence capture
itself, reserved before the run started. The code executed corresponds to
`1392ce6`.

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
- **Dependencies added:** none. Bash, kubectl, jq and curl only;
  `shellcheck` is optional for linting.
