# SPEC-002 — Tasks

| # | Task | Commit | Status |
|---|---|---|---|
| T1 | Deterministic work loop (`spin`, xorshift64*) + `CPUBurner` with exact iteration accounting | spec-002 | Done |
| T2 | Calibration against thread CPU time; `calibrate` subcommand; `WORK_ITERATIONS_PER_MS` override | spec-002 | Done |
| T3 | HTTP server: `/work`, `/healthz`, `/readyz`, validation, graceful shutdown | spec-002 | Done |
| T4 | Metrics: histogram + counter + exemplars + CPU-time histogram + gauges, OpenMetrics | spec-002 | Done |
| T5 | Unit tests (work amount, config, endpoints, metrics contract, cardinality) | spec-002 | Done |
| T6 | Integration test (requested ms = measured CPU ms) and benchmarks | spec-002 | Done |
| T7 | Makefile targets: `test`, `test-integration`, `bench`, `build`, `build-arm64`, `calibrate` | spec-002 | Done |
| T8 | Dockerfile (distroless, multi-arch) + manifests pinned to the workload node — modifies cluster | — | Pending approval |
| T9 | Calibrate on the workload node and pin `WORK_ITERATIONS_PER_MS` in the manifest | — | Pending (needs T8) |

## Design notes

- **Why thread CPU time?** Wall-clock calibration done while throttled would
  under-count iterations per ms, and every later request would do less work,
  hiding the incident. `CLOCK_THREAD_CPUTIME_ID` counts only cycles the thread
  actually ran. `getrusage(RUSAGE_THREAD)` was tried first and discarded: its
  values were tick-based and off by up to 60 % on 8 ms samples.
- **Why pin the calibration?** Auto-calibration varied ~10 % between runs on
  the dev container (see evidence). Comparing experiments needs identical work
  per request, so the value is measured once per node and pinned.
- **Why `parallel`?** Total CPU is unchanged, but the burst shape inside a
  100 ms CFS period changes. It lets EP01 show throttling while average CPU
  usage stays below the limit.
- **GOMAXPROCS.** Go ≥ 1.25 sets it from the cgroup CPU limit. It is exported
  as a metric because it changes when the limit changes and affects results.

## Dependencies

| Module | Why |
|---|---|
| `github.com/prometheus/client_golang` | Reference Prometheus client; exemplars and OpenMetrics exposition |
| `golang.org/x/sys` | `CLOCK_THREAD_CPUTIME_ID` (not exposed by `syscall`); already a transitive dep of the client |
| `github.com/prometheus/client_model` | Tests only: inspect gathered metric families |
