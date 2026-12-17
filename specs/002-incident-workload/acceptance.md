# SPEC-002 — Acceptance

Current evidence, re-run from a clean checkout of `e30b58c` on the macOS host
(Apple M5, not the lab nodes):
[`evidence/dev/2026-12-05-spec-002-e30b58c-macos.txt`](../../evidence/dev/2026-12-05-spec-002-e30b58c-macos.txt).

The earlier file [`evidence/dev/2026-12-05-spec-001-002-local-checks.txt`](../../evidence/dev/2026-12-05-spec-001-002-local-checks.txt)
is superseded: its header names revision `16321b2`, which does not exist in
this repository, and it predates the review fixes. It is kept unedited.

| ID | Criterion | Verification | Status |
|---|---|---|---|
| AC-002-1 | `/work?ms=N&parallel=P` executes exactly N × calibration iterations for any P | `TestBurnExecutesExactWork` (iteration count plus independently computed checksum, P = 1, 3, 4, 7, 8), `TestNewCPUBurner` and `TestStartupRejectsOverflowingCalibration` (no accepted setting can wrap) | PASS |
| AC-002-2 | Requesting N ms consumes N ms ± 25 % of thread CPU time, for P = 1, 2, 4 (Linux) | `make test-integration` ×3 on Linux 6.8 aarch64 (isolated Colima VM, 2 vCPU, Go 1.26.5) at `b4a13d4`: 49.1–50.5 ms measured for 50 ms, all P, 3/3 runs pass ([evidence](../../evidence/dev/2026-12-05-ac-002-2-linux-colima.txt)) | PASS (Linux VM, not the lab nodes) |
| AC-002-3 | Same on the workload node (arm64) | Integration test binary built at `98a8225` (sha256 `772176c8…eb2f`), run ×3 on node01's host (outside any pod), private temp dir, checksum verified before running: runs 2 and 3 pass (49.8–51.3 ms); run 1 fails at P=2 with 100.7 ms against the 62.5 ms maximum (P=1 49.0, P=4 53.3). 2 of 3 runs pass; cleanup verified ([evidence](../../evidence/lab/2026-12-05-ac-002-3-node01.txt)) | FAIL |
| AC-002-4 | Invalid input returns 400; limits are configurable | `TestWorkEndpointValidation` (12 invalid incl. empty, repeated, bad percent-encoding; 6 valid), `TestLoadConfig` (all env vars effective) | PASS |
| AC-002-5 | `/metrics` exposes the histogram with the agreed buckets, counter, `trace_id` exemplars, CPU-time histogram and gauges in OpenMetrics | `TestMetricsContract` (parsed registry: exact families, exact buckets, counts per label set incl. probes/404/405, exemplars, content type, `# EOF`) | PASS |
| AC-002-6 | One series per route/method/code regardless of query string | `TestRouteLabelIsBounded` (only `/work` and `unmatched`; fails if family absent) | PASS |
| AC-002-7 | Incoming `traceparent` trace id is reused | `TestTraceparent` (12 malformed headers; exemplar equals response header) | PASS |
| AC-002-8 | Readiness is false until started and during shutdown | `TestReadinessLifecycle`, `TestShutdownDrainsInFlight`, `TestShutdownDeadlineIsEnforced`; manual SIGTERM run in the evidence file (1.5 s request returned 200, new connections refused, exit 0) | PASS |
| AC-002-9 | Builds for linux/arm64 and darwin/arm64 without cgo | `make build` (Mach-O arm64) and `make build-arm64` (ELF aarch64, statically linked), `file` output in evidence | PASS |
| AC-002-10 | Unit tests pass with the race detector and contain no wall-clock assertions | `make test` | PASS |
| AC-002-11 | Instrumentation overhead is negligible compared with requested work | `BenchmarkWorkHandler` control vs instrumented, `-count=5`: at ms=0, 1073–1175 ns vs 2032–2407 ns (≈ 1.2 µs difference); at ms=1 the difference is not resolvable (run-to-run spread ~ 0.4 ms). No threshold or comparison method agreed yet | TBC |
| AC-002-12 | Service runs on the workload node and Prometheus scrapes it | Prometheus targets page | PENDING (SPEC-002 T8; scrape after SPEC-001 T7) |

## Observations (not acceptance criteria)

- **macOS host, integration test.** `make test-integration` was run three
  times on the M5 host (4 performance + 6 efficiency cores): run 1 failed
  (35.8–37.7 ms measured for 50 ms requested), runs 2–3 passed
  (39.9–41.7 ms). A possible explanation is scheduling across performance and
  efficiency cores; the evidence does not identify which cores ran calibration
  or the workload, so the cause is unconfirmed. macOS is not an acceptance platform; this is
  recorded because the Multipass vCPUs run on the same host cores, which
  AC-002-3 will check.
- **node01, AC-002-3.** The failing measurement is about twice the requested
  CPU time for a fixed amount of work (iterations are counted, not timed).
  Possible explanations, not confirmed by the evidence: the vCPU running on a
  slower host core type, or host preemption charged to the guest thread.
- **node01, characterisation (10 runs, same binary, node and configuration).**
  9 of 10 runs passed; run 9 failed at P=2 with 77.2 ms against the 62.5 ms
  maximum. Passing measurements ranged 48.3–58.4 ms. Cleanup verified
  ([evidence](../../evidence/lab/2026-12-05-ac-002-3-node01-characterisation-10runs.txt)).
  AC-002-3 stays FAIL; the original result is unchanged.
- **Observed on node01 (both files).** 2 of 13 runs and 2 of 39 measurements
  were out of tolerance. Both measurements were at P=2: 77.2 ms and 100.7 ms
  for 50 ms requested. The steal counter in `/proc/stat` stayed at zero
  during the characterisation. The cause is unconfirmed.
- **Proposal for EP01 (not decided).** Use the cgroup `cpu.stat` counters as
  the throttling signal, together with latency and offered load. How those
  counters behave under a CPU limit in this VM has not been checked yet.

Project-level mapping: AC-002-5/12 → **AC-002 (Prometheus collects metrics)**;
AC-002-1/2 → precondition for **AC-005/AC-006** in SPEC-003.
