# observability-lab — run `make help` for the list of targets.
SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

SHELL_SCRIPTS := $(shell find scripts tests -name '*.sh' 2>/dev/null)

##@ General
.PHONY: help
help: ## Show this help
	@awk 'BEGIN{FS=":.*##"} /^##@/{printf "\n%s\n", substr($$0,5)} /^[a-zA-Z0-9_-]+:.*##/{printf "  %-18s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: check
check: lint test-guard ## Run every local check (no cluster needed)

##@ Lab foundation (SPEC-001) — read-only, never modifies the cluster
.PHONY: doctor
doctor: ## Check local tools and, if lab.env exists, the lab cluster
	@scripts/doctor.sh

.PHONY: guard
guard: ## Run the lab safety guard against the configured cluster
	@scripts/guard.sh

.PHONY: test-guard
test-guard: ## Safety tests for the lab guard (fake kubectl)
	@tests/guard_test.sh

.PHONY: lint
lint: ## shellcheck all scripts (skipped with a warning if not installed)
	@if command -v shellcheck >/dev/null; then shellcheck -x $(SHELL_SCRIPTS) && echo "shellcheck: ok"; \
	else echo "shellcheck not installed: skipping (brew install shellcheck)"; fi
