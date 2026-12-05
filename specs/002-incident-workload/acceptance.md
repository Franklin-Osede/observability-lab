# SPEC-002 — Acceptance

Evidence: [`evidence/dev/2026-12-05-spec-001-002-local-checks.txt`](../../evidence/dev/2026-12-05-spec-001-002-local-checks.txt)
(dev container, x86-64, not the lab hardware).

| ID | Criterion | Verification | Status |
|---|---|---|---|
| AC-002-1 | `/work?ms=N&parallel=P` executes exactly N × calibration iterations for any P | `TestBurnExecutesExactIterations`, `TestIterationsScaleLinearly` | PASS |
| AC-002-2 | Requesting N ms consumes N ms ± 25 % of thread CPU time, for P = 1, 2, 4 | `make test-integration` (measured 49.4–49.9 ms for 50 ms) | PASS (dev container) |
| AC-002-3 | Same on the workload node (arm64) | `make test-integration` on a lab node | PENDING |
| AC-002-4 | Invalid input returns 400; limits are configurable | `TestWorkEndpointValidation`, `TestLoadConfig` | PASS |
| AC-002-5 | `/metrics` exposes the histogram with the agreed buckets, counter, `trace_id` exemplars, CPU-time histogram and gauges in OpenMetrics | `TestMetricsExposeHistogramWithExemplars` | PASS |
| AC-002-6 | One series per route/method/code regardless of query string | `TestRouteLabelIsBounded` | PASS |
| AC-002-7 | Incoming `traceparent` trace id is reused | `TestTraceparentIsHonoured` | PASS |
| AC-002-8 | Readiness is false until started and during shutdown | `TestReadiness`; shutdown log observed on SIGTERM in a manual run | PASS |
| AC-002-9 | Builds for linux/arm64 and darwin/arm64 without cgo | `make build-arm64` (ELF aarch64, static) | PASS |
| AC-002-10 | Unit tests pass with the race detector and contain no wall-clock assertions | `make test` | PASS |
| AC-002-11 | Instrumentation overhead is negligible compared with requested work | `BenchmarkWorkHandlerOverhead`: ~5 µs/request | PASS (dev container) |
| AC-002-12 | Service runs on the workload node and Prometheus scrapes it | Prometheus targets page | PENDING (T8) |

Project-level mapping: AC-002-5/12 → **AC-002 (Prometheus collects metrics)**;
AC-002-1/2 → precondition for **AC-005/AC-006** in SPEC-003.
