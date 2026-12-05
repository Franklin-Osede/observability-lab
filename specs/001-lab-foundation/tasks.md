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
| T6 | Label nodes `lab.io/pool` (FR-004, FR-006) — modifies cluster | — | Pending approval |
| T7 | kube-prometheus-stack values + install target on platform node (FR-005) — modifies cluster | — | Pending approval |

## Design notes

- **Why a node allowlist instead of a marker ConfigMap?** A marker would need a
  write to the cluster during foundation work; the exact node list is just as
  specific to this lab and keeps the guard 100 % read-only.
- **Dependencies added:** none. Bash, kubectl, jq and curl only;
  `shellcheck` is optional for linting.
