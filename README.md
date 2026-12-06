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
| Experiments | Does the system behave? | `evidence/` (fault scenarios start with spec 003) |
| Incidents | Can a human diagnose and recover it? | videos, postmortems |

Rules for humans and agents: [specs/constitution.md](specs/constitution.md) and
[AGENTS.md](AGENTS.md).

## Status

| Spec | Scope | Status |
|---|---|---|
| [001](specs/001-lab-foundation/) Lab foundation | Tooling checks, safety guard, Makefile | Local part done; node labels and monitoring stack next |
| [002](specs/002-incident-workload/) Incident workload | Go service, metrics, tests, benchmarks | Code, tests and benchmarks done; container image, deploy and on-node calibration next |
| 003 CPU throttling | EP01 scenario | Next |
| 004 Experimental evidence | Repetitions, mitigation comparison | Planned (V2) |
| 005 Memory and OOMKilled | EP02 | Backlog |
| 006 DNS degradation | EP03 | Backlog |
| 007 Blind incident mode | Random fault, hidden cause | Backlog |

This is an early-stage project. Nothing has been run against the lab cluster
yet; the results so far are local checks, in [`evidence/dev/`](evidence/dev/).

## Quick start (local, no cluster)

Requirements: Go 1.26+, make, jq, curl; `shellcheck` optional.

```bash
make help              # list targets
make check             # gofmt, vet, unit tests (race), shellcheck, guard safety tests
make test-integration  # N ms requested == N ms of CPU (Linux)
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

## Layout

```
specs/        constitution and one folder per spec (spec, tasks, acceptance)
workload/     incident-workload Go service
scripts/      doctor, safety guard
tests/        script tests (guard safety tests)
evidence/     measured results; dev/ = local checks, not lab hardware
```

## Author

Built by Franklin Osede, platform and DevOps engineer.
[LinkedIn](https://www.linkedin.com/in/franklinosede/) ·
[GitHub](https://github.com/Franklin-Osede)
