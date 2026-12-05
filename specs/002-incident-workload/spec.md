# SPEC-002 — Incident workload

## Objective

A small Go service, `incident-workload`, built to be broken on purpose. It
offers deterministic CPU work and the telemetry needed to diagnose what happens
to that work under resource pressure. It grows one capability per incident;
this spec covers only CPU work and HTTP metrics.

## Requirements

- **FR-001** `GET /work?ms=N[&parallel=P]` executes a fixed amount of
  computation equal to N ms of CPU time, split across P goroutines (default 1).
  The amount of work depends only on N and the calibration value, never on
  wall-clock time: throttling must stretch latency, not shrink the work.
- **FR-002** Calibration measures loop iterations per ms of *thread CPU time*
  (`CLOCK_THREAD_CPUTIME_ID`, Linux and macOS), so it stays correct even if it
  runs while the container is throttled. There is no wall-clock fallback:
  automatic calibration (at startup when no value is pinned, or via
  `incident-workload calibrate`) fails if the thread CPU clock cannot be read.
  `WORK_ITERATIONS_PER_MS` pins the value so every run of an experiment
  executes the same work; a pinned value bypasses calibration, so startup can
  succeed without the clock (per-request CPU is then reported as unknown).
  `incident-workload calibrate` prints the value. Startup fails if
  `WORK_MAX_MS × WORK_ITERATIONS_PER_MS` does not fit in an unsigned 64-bit
  integer, so no accepted request can wrap to a smaller amount of work.
- **FR-003** `GET /healthz` (liveness) and `GET /readyz` (readiness, false
  during shutdown).
- **FR-004** `GET /metrics` in OpenMetrics format with:
  - `http_server_request_duration_seconds` histogram, labels
    `method, route, code`, buckets 5 ms … 10 s, fine between 50 ms and 5 s,
    covering every request (probes, scrapes, 404 and 405 included);
  - `http_server_requests_total` counter, same labels;
  - `trace_id` exemplars on the histogram (from W3C `traceparent` if present,
    random otherwise) so tracing can be added later without changing metrics;
  - `incident_workload_work_cpu_seconds` (measured CPU per request) to contrast
    with wall latency, not observed when any worker's CPU clock read fails,
    plus calibration, GOMAXPROCS and build info gauges;
  - Go runtime and process collectors.
- **FR-005** Bounded label cardinality: `route` is the matched route path or
  `unmatched`, never the raw URL or query; `method` is a standard HTTP method
  or `OTHER`.
- **FR-006** Configurable limits via env: `WORK_MAX_MS` (2000),
  `WORK_MAX_PARALLEL` (8), `LISTEN_ADDR` (:8080). Out-of-range, non-integer,
  empty, repeated or malformed (bad percent-encoding) query values return 400;
  only an omitted parameter takes its default.
- **FR-007** Graceful shutdown on SIGTERM: readiness drops, in-flight requests
  finish (10 s timeout); exceeding the timeout exits non-zero.
- **FR-008** Structured JSON logs (`log/slog`); per-request logs off by default
  (`LOG_REQUESTS=true`) so logging cost does not distort experiments.

## Non-functional requirements

- Builds for linux/arm64 and darwin/arm64 with `CGO_ENABLED=0`.
- Minimal dependencies (see `tasks.md`).
- Unit tests do not assert wall-clock timing; timing goes in integration tests
  and benchmarks.

## Out of scope (until an incident needs it)

Memory, disk, DNS, downstream calls, file descriptors, OpenTelemetry SDK,
tracing backend, container image and Kubernetes manifests (next task, pending
approval).
