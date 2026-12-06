# observability-lab

A local laboratory for reproducible SRE incident experiments on Kubernetes:
inject a fault, diagnose it with telemetry down to the Linux kernel, fix it by
hand, and prove the recovery with numbers under the same offered load.

It backs the video series **SRE Incident Files**.

> Minimal infrastructure. Deep diagnosis. Maximum evidence.

## How this repository is built

Lightweight Spec-Driven Development plus TDD plus controlled experiments:

| Layer | Answers | Lives in |
|---|---|---|
| Specs | What to build and why | `specs/` |
| Tests | Does the software behave? | `*_test.go`, `tests/` |
| Experiments | Does the system behave? | `scenarios/`, `evidence/` |
| Incidents | Can a human diagnose and recover it? | videos, postmortems |

Rules for humans and agents: [specs/constitution.md](specs/constitution.md) and
[AGENTS.md](AGENTS.md).

## Status

| Spec | Scope | Status |
|---|---|---|
| [001](specs/001-lab-foundation/) Lab foundation | Tooling checks, safety guard, Makefile | Local part done; doctor and guard pass on the lab cluster; node roles applied and verified (`node01` workload, `node02` platform); monitoring deployment pending, AC-001-8 pending review of what Grafana will show |
| [002](specs/002-incident-workload/) Incident workload | Go service, metrics, tests, benchmarks | Code done and review fixes applied; Linux timing check passes in a VM; on-node timing check fails on node01 (2 of 3 runs pass, under investigation); image and deploy scripts prepared and tested locally with fake tools, not yet run on the lab; on-node calibration pending |
| 003 CPU throttling | EP01 scenario | Not started (needs approval) |
| 004 Experimental evidence | Repetitions, mitigation comparison | Planned (V2) |
| 005 Memory and OOMKilled | EP02 | Backlog |
| 006 DNS degradation | EP03 | Backlog |
| 007 Blind incident mode | Random fault, hidden cause | Backlog |

Against the lab cluster so far: read-only checks (`make doctor`, `make guard`),
the integration test on node01's host (AC-002-3, FAIL), and the node role
labels. Evidence is in [`evidence/lab/`](evidence/lab/); local results are in
[`evidence/dev/`](evidence/dev/). Nothing has been deployed yet.

## Quick start (local, no cluster)

Requirements: Go 1.26+, make, jq, curl; `shellcheck` optional.

```bash
make help              # list targets
make check             # gofmt, vet, unit tests (race), shellcheck, guard, labelling, image-load and deploy tests
make test-integration  # N ms requested == N ms of CPU (Linux; also runs on macOS but can fail there, see SPEC-002 acceptance)
make bench
make run               # service on :8080
curl 'localhost:8080/work?ms=20&parallel=2'
curl -H 'Accept: application/openmetrics-text' localhost:8080/metrics
```

## Lab cluster checks (read-only)

```bash
cp lab.env.example lab.env   # set context, exact node list, node roles
make doctor                  # tools + nodes Ready + roles + arch + cgroup v2
make guard                   # the safety guard every cluster script runs first
```

## Lab setup (modifies the cluster, guarded)

```bash
make label-nodes   # lab.io/pool=workload|platform on the nodes named in lab.env
```

Validates both nodes before writing to either, keeps correct labels, refuses
any other value (including an empty one), and makes every write conditional on
the node's `resourceVersion`, so it only reports labels it actually added. If a
write fails it prints `scripts/label-nodes.sh --undo <nodes>`, which runs the
lab guard again and removes only those labels. Tested with a fake `kubectl`
(`make test-label-nodes`). Applied and verified on the lab on 2026-12-05:
[evidence](evidence/lab/2026-12-05-spec-001-t6-label-nodes.txt).

### Deploy the incident workload (SPEC-002 T8, not yet run on the lab)

Needs local Docker (for example Colima) to build the image; there is no registry.

```bash
make image            # build linux/arm64, save bin/image/incident-workload-<rev>.tar + .meta (clean tree only)
make load-image       # copy the tar to the workload node and import it into containerd
make deploy-workload  # namespace, Service, Deployment; verify the pod; smoke-test /work and /metrics
```

Both cluster targets run the lab guard first and take the `.meta` file for the
current commit (override with `IMAGE_META=...`). The image is checked at three
points, each against its own identifier: the tar file sha256 (on the Mac and
again on the node), the manifest and config digests after the import, and the
pod's reported `imageID`. Before the tar leaves the Mac, the archive must name
exactly one image, the expected ref, so the import cannot change any other
image. The smoke test talks to the verified pod through a port-forward on a
local port that kubectl chooses and reports. `deploy-workload` reports whether this run created
the namespace, and on any failure lists what stays applied; it never deletes
anything. Tested with fake kubectl, multipass, containerd and curl
(`make test-load-image`, `make test-deploy-workload`).

## Layout

```
specs/        constitution and one folder per spec (spec, tasks, acceptance)
workload/     incident-workload Go service
deploy/       Kubernetes manifests (incident-workload)
scripts/      doctor, safety guard, node labelling, image build/load, deploy
tests/        script tests with fake kubectl, multipass, containerd, curl
evidence/     measured results; dev/ = local checks, lab/ = lab cluster
```
