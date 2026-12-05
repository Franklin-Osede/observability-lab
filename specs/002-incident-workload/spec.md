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
  (`CLOCK_THREAD_CPUTIME_ID`), so it stays correct even if it runs while the
  container is throttled. `WORK_ITERATIONS_PER_MS` pins the value so every run
  of an experiment executes the same work; `incident-workload calibrate`
  prints it.
- **FR-003** `GET /healthz` (liveness) and `GET /readyz` (readiness, false
  during shutdown).
- **FR-004** `GET /metrics` in OpenMetrics format with:
  - `http_server_request_duration_seconds` histogram, labels
    `method, route, code`, buckets 5 ms … 10 s, fine between 50 ms and 5 s;
  - `http_server_requests_total` counter, same labels;
  - `trace_id` exemplars on the histogram (from W3C `traceparent` if present,
    random otherwise) so tracing can be added later without changing metrics;
  - `incident_workload_work_cpu_seconds` (measured CPU per request) to contrast
    with wall latency, plus calibration, GOMAXPROCS and build info gauges;
  - Go runtime and process collectors.
- **FR-005** Bounded label cardinality: `route` is a fixed template, never the
  raw URL or query.
- **FR-006** Configurable limits via env: `WORK_MAX_MS` (2000),
  `WORK_MAX_PARALLEL` (8), `LISTEN_ADDR` (:8080). Out-of-range input returns 400.
- **FR-007** Graceful shutdown on SIGTERM: readiness drops, in-flight requests
  finish (10 s timeout).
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
