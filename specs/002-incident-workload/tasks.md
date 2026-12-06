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
| T7b | Review fixes (2026-12-05 review of 2fcb1e0..ae8e196): overflow guard, no wall-clock calibration, CPU validity per request, strict query parsing, whole-mux instrumentation, strict `traceparent`, testable shutdown, overhead control benchmark | spec-002 | Done |
| T8 | Image (Dockerfile, distroless, linux/arm64), manifests pinned to the workload node, `build-image.sh`, `load-image.sh`, `deploy-workload.sh` with fake-tool tests — modifies cluster | — | Scripts and local tests prepared; image load and deploy on node01 pending approval |
| T9 | Calibrate on the workload node and pin `WORK_ITERATIONS_PER_MS` in the manifest | — | Pending (needs T8) |

## Design notes

- **Why thread CPU time?** Wall-clock calibration done while throttled would
  under-count iterations per ms, and every later request would do less work,
  hiding the incident. `CLOCK_THREAD_CPUTIME_ID` counts only cycles the thread
  actually ran. `getrusage(RUSAGE_THREAD)` was considered and discarded
  because its resolution can be tick-based. (An earlier version of this note
  quoted an error figure with no recorded measurement; it was removed.)
- **Why pin the calibration?** Auto-calibration varied ~10 % between runs on
  the dev container (see evidence). Comparing experiments needs identical work
  per request, so the value is measured once per node and pinned.
- **Why `parallel`?** Total CPU is unchanged, but the burst shape inside a
  100 ms CFS period changes. It lets EP01 show throttling while average CPU
  usage stays below the limit.
- **CPU time per request on the macOS host.** 50 ms of requested CPU
  measured 35.8–41.7 ms over three `make test-integration` runs at `e30b58c`;
  one of the three runs fell outside ±25 %
  (evidence/dev/2026-12-05-spec-002-e30b58c-macos.txt). A possible
  explanation is that calibration and the burn were scheduled on different
  core types (the M5 has 4 performance and 6 efficiency cores). The evidence
  measures CPU time only; it does not identify which cores ran calibration or
  the workload, so the cause is unconfirmed. The work (iterations) is fixed;
  its CPU cost varied. AC-002-3 measures the same on node01, and the
  per-request CPU histogram exposes such variation during experiments.
- **Removed metrics.** `http_server_requests_in_flight` and
  `incident_workload_work_requested_cpu_seconds` were not in FR-004 and were
  removed. They can come back through a spec change if an incident needs them.
- **GOMAXPROCS.** Go ≥ 1.25 sets it from the cgroup CPU limit. It is exported
  as a metric because it changes when the limit changes and affects results.

## T8 design notes

- **Image identifiers.** Three different things are verified, each against
  its own kind of identifier:
  1. the tar file: `TAR_SHA256`, checked on the Mac before copying and on
     node01 before importing. Also before copying, the archive must name
     exactly one image, IMAGE_REF, pointing at M and C. `ctr images import`
     creates one image per name in the archive, so an extra tag would change
     another ref before any later check ran. Checked: one `index.json` entry
     (an image manifest, not a nested index) annotated with IMAGE_REF;
     `manifest.json`, if present, with `RepoTags` exactly `[IMAGE_REF]` and
     `Config` equal to C; no other files and no duplicate entries.
     `build-image.sh` runs the same check. Confirmed against real `docker
     save` archives from Docker 29: a single-tag archive is accepted, and a
     two-tag archive (two `index.json` entries, two `RepoTags`) is refused;
  2. the image: manifest digest **M** and config digest **C**. The blob
     hashes are recomputed from the tar, and after the import containerd's
     record for the ref must resolve to M and C;
  3. the running pod: the kubelet reports `imageID` either as a config digest
     (`sha256:<hex>`, compared with C) or as a repo digest (`…@sha256:<hex>`,
     compared with M). The script prints which comparison it made.

  Docker 29 with the containerd image store reports `docker image inspect
  .Id` as the manifest digest, not the config digest. `build-image.sh`
  records which of the two it matched (`DOCKER_IMAGE_ID_IS`) and never
  compares unlike identifiers.
- **No registry.** The image is copied with `multipass transfer` and imported
  with `ctr -n k8s.io images import`. `imagePullPolicy: Never` stops the
  kubelet from looking for it anywhere else. If the ref already exists with
  the same M and C, the image is not imported again; if it exists with a
  different identity, the script refuses.
- **Install phases.** `deploy-workload.sh` runs in this order:
  1. preflight: guard, node label, render the image ref;
  2. namespace: created only if it is missing; the output says whether this
     run created it;
  3. server-side dry run of the Service and Deployment;
  4. apply;
  5. rollout;
  6. verify: one pod, on node01, QoS Guaranteed, Ready, running the expected
     image;
  7. smoke test over a port-forward: `GET /work?ms=50`, then `/metrics` in
     OpenMetrics with the `/work` histogram, the request counted, and an
     exemplar carrying that request's trace_id. The port-forward targets the
     pod verified in step 6, binds 127.0.0.1, and lets kubectl choose a free
     local port. The script waits for kubectl's `Forwarding from` line and
     uses only that port. With a fixed port, a failed bind could send the
     smoke requests to an unrelated local process. Every curl call has a
     2 s connect timeout and a 10 s overall limit.

  Any failure prints what is still applied (namespace, Service, Deployment).
  The script never deletes or overwrites anything to recover.
- **Calibration stays out of T8.** `WORK_ITERATIONS_PER_MS` is deliberately
  left unset, so the pod auto-calibrates at start-up. The smoke test reports
  `cpu_ms` and `wall_ms` as observations, not as a calibration or timing
  result. Pinning the value is T9; AC-002-3 stays FAIL.
- **AC-002-12** (Prometheus scrapes the service) is not checked by T8. It
  waits for monitoring (SPEC-001 T7).
- **Tests.** `tests/load_image_test.sh` fakes kubectl, multipass and a
  containerd content store. `tests/deploy_workload_test.sh` fakes kubectl
  (including port-forward) and curl. Every check in both scripts was weakened
  one at a time (mutation testing), and each weakening made at least one
  test fail.

## Dependencies

| Module | Why |
|---|---|
| `github.com/prometheus/client_golang` | Reference Prometheus client; exemplars and OpenMetrics exposition |
| `golang.org/x/sys` | `CLOCK_THREAD_CPUTIME_ID` (not exposed by `syscall`); already a transitive dep of the client |
| `github.com/prometheus/client_model` | Tests only: inspect gathered metric families |

T8 build-time inputs (not Go modules):

| Input | Why |
|---|---|
| `golang:1.26.5` (pinned by digest) | Build stage; same Go version as local builds |
| `gcr.io/distroless/static-debian12:nonroot` (pinned by digest) | Runtime: static binary, no shell, non-root uid 65532 |
| Docker (local, e.g. Colima) | Builds and saves the image tar on the Mac; nothing is pushed to a registry |
