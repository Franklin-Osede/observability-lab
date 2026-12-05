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
| [001](specs/001-lab-foundation/) Lab foundation | Tooling checks, safety guard, Makefile | In progress |
| [002](specs/002-incident-workload/) Incident workload | Go service, metrics, tests, benchmarks | In progress |
| 003 CPU throttling | EP01 scenario | Not started (needs approval) |
| 004 Experimental evidence | Repetitions, mitigation comparison | Planned (V2) |
| 005 Memory and OOMKilled | EP02 | Backlog |
| 006 DNS degradation | EP03 | Backlog |
| 007 Blind incident mode | Random fault, hidden cause | Backlog |
