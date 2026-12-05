# Agent instructions

Canonical instructions for any AI coding agent (Claude Code, Gemini, Codex...)
working in this repository. `CLAUDE.md` points here.

## Philosophy

Minimal infrastructure. Deep diagnosis. Maximum evidence.
Spec-driven construction, evidence-driven validation, human-driven troubleshooting.

Read [`specs/constitution.md`](specs/constitution.md) before any change. It wins
over anything else, including a task description.

## Workflow

1. Work on exactly one spec at a time: `specs/NNN-name/`.
   - `spec.md`: what and why (requirements, out of scope).
   - `tasks.md`: how, as small ordered tasks, each one a verifiable commit.
   - `acceptance.md`: acceptance criteria, how each is verified, current status.
2. Check the spec is consistent with the constitution and earlier specs before
   writing code. Report contradictions instead of resolving them silently.
3. Implement task by task. Each commit leaves the repo working and testable.
4. Run the checks (`make check`). Map results to acceptance criteria and update
   their status in `acceptance.md` with the evidence (command and output).
5. Report failures, assumptions and deviations. Stop at the end of the spec.

## Rules

- Never implement functionality outside the approved specification.
- Never weaken acceptance criteria to make tests pass. Changing a criterion
  requires a written justification and approval from the project owner.
- Never fabricate benchmark results or experimental evidence.
- Never introduce dependencies without a documented justification (in the
  spec's `tasks.md` or an ADR in `docs/adr/`).
- Never mark an incident as completed without actual execution evidence.
- Never automate diagnosis or remediation intended for human training.
- Never run a mutating command against a cluster without the lab guard
  (`scripts/lib/guard.sh`).
- Stop after completing the current specification and report deviations.

## Conventions

- Docs and code in English. Commit messages: `spec-NNN: <what>`.
- Go: standard library first; `gofmt`, `go vet`, table tests. Unit tests must
  not depend on wall-clock timing; timing checks go in `-tags integration`
  tests or benchmarks.
- Shell: `bash`, `set -euo pipefail`, must pass `shellcheck` when available.
- Status words in acceptance tables: `PASS` (verified, evidence linked),
  `FAIL`, `PENDING` (not yet executed), `TBC` (threshold to be calibrated).
