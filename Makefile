# observability-lab — run `make help` for the list of targets.
SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

SHELL_SCRIPTS := $(shell find scripts tests -name '*.sh' 2>/dev/null)
WORKLOAD_DIR  := workload/incident-workload
VERSION       ?= $(shell git describe --always --dirty 2>/dev/null || echo dev)
LDFLAGS       := -s -w -X main.version=$(VERSION)

##@ General
.PHONY: help
help: ## Show this help
	@awk 'BEGIN{FS=":.*##"} /^##@/{printf "\n%s\n", substr($$0,5)} /^[a-zA-Z0-9_-]+:.*##/{printf "  %-18s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: check
check: fmt-check vet test lint test-guard test-label-nodes ## Run every local check (no cluster needed)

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

.PHONY: test-label-nodes
test-label-nodes: ## Tests for the node-labelling script (fake kubectl)
	@tests/label_nodes_test.sh

.PHONY: lint
lint: ## shellcheck all scripts (skipped with a warning if not installed)
	@if command -v shellcheck >/dev/null; then shellcheck -x $(SHELL_SCRIPTS) && echo "shellcheck: ok"; \
	else echo "shellcheck not installed: skipping (brew install shellcheck)"; fi

##@ Lab setup (SPEC-001) — modifies the cluster, guarded
.PHONY: label-nodes
label-nodes: ## Label workload/platform nodes lab.io/pool (validates both, never overwrites)
	@scripts/label-nodes.sh

##@ Incident workload (SPEC-002)
.PHONY: fmt-check
fmt-check: ## Fail if Go code is not gofmt-formatted
	@out="$$(cd $(WORKLOAD_DIR) && gofmt -l .)"; if [[ -n "$$out" ]]; then echo "gofmt needed: $$out"; exit 1; fi

.PHONY: vet
vet: ## go vet (unit and integration build tags)
	cd $(WORKLOAD_DIR) && go vet ./... && go vet -tags integration ./...

.PHONY: test
test: ## Unit tests with the race detector (no timing assertions)
	cd $(WORKLOAD_DIR) && go test -race -count=1 ./...

.PHONY: test-integration
test-integration: ## Timing-dependent tests: N ms requested = N ms of CPU (Linux, macOS)
	cd $(WORKLOAD_DIR) && go test -tags integration -count=1 -v -run Consumes ./...

.PHONY: bench
bench: ## Benchmarks (loop cost, burn shape, handler overhead)
	cd $(WORKLOAD_DIR) && go test -run '^$$' -bench . -benchmem ./...

.PHONY: build
build: ## Build the service for this machine into bin/
	cd $(WORKLOAD_DIR) && CGO_ENABLED=0 go build -trimpath -ldflags '$(LDFLAGS)' -o ../../bin/incident-workload .

.PHONY: build-arm64
build-arm64: ## Cross-compile for linux/arm64 (Multipass on Apple Silicon)
	cd $(WORKLOAD_DIR) && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags '$(LDFLAGS)' -o ../../bin/incident-workload-linux-arm64 .

.PHONY: run
run: build ## Run locally on :8080
	bin/incident-workload

.PHONY: calibrate
calibrate: build ## Print WORK_ITERATIONS_PER_MS for this machine
	bin/incident-workload calibrate

.PHONY: clean
clean: ## Remove build output (bin/)
	rm -r -f ./bin
