# SPEC-001 — Acceptance

Status: `PASS` verified with evidence · `PENDING` not executed yet · `TBC` threshold to calibrate.

| ID | Criterion | Verification | Status |
|---|---|---|---|
| AC-001-1 | `make doctor` reports every required tool and fails if one is missing | Run on a machine without `kubectl`: `[FAIL] kubectl not found`, exit 1 | PASS (dev container, 2026-12-05) |
| AC-001-2 | `make doctor` checks the lab cluster read-only (nodes Ready, roles exist and differ, arch, cgroup v2) | `make doctor` on the Mac with `lab.env` | PASS (lab, 2026-12-05, [evidence](../../evidence/lab/2026-12-05-spec-001-readonly-checks.txt)) |
| AC-001-3 | The guard refuses: no `lab.env`, missing vars, unknown context, public API server, non-allowed hostname, cloud providerID, extra/missing node, node list failure | `make test-guard` (17 cases incl. AC-001-4) | PASS (dev container, 2026-12-05) |
| AC-001-4 | The guard is read-only and pins `--context` on cluster calls | `make test-guard` (call log assertions) | PASS (dev container, 2026-12-05) |
| AC-001-5 | The guard accepts the real lab cluster | `make guard` on the Mac with `lab.env` | PASS (lab, 2026-12-05, [evidence](../../evidence/lab/2026-12-05-spec-001-readonly-checks.txt)) |
| AC-001-6 | All scripts pass shellcheck | `make lint` (shellcheck 0.11.0) | PASS (dev container, 2026-12-05) |
| AC-001-7 | Prometheus and Grafana run only on the platform node and scrape the workload | `kubectl get pods -o wide`, Prometheus `/api/v1/targets` | PENDING (T7) |
| AC-001-8 | No dashboard or label visible in Grafana names the faulted node or the fault | Review of dashboards JSON | PENDING (T6/T7) |

AC-001-3 maps to the project-level criterion **AC-009** (no injection outside the lab).
