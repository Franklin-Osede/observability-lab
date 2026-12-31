# observability-lab — run `make help` for the list of targets.
SHELL := bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

# Values passed to the network targets as data (RUN and the resolver options,
# see G3a, G3b and G4 below) are unexported here, before the first $(shell):
# from GNU Make 4.4 on, $(shell) gets the exported variables in its
# environment, so make expands them first, and a value such as $(shell cmd)
# given on the command line would run while the Makefile is read.
RESOLVE_VARS := UBUNTU_RELEASE FLANNEL_VERSION FLANNEL_MANIFEST_SHA256 K8S_KEY_SHA256 REGISTRY_REDIRECT_HOST
unexport RUN $(RESOLVE_VARS)

SHELL_SCRIPTS := $(shell find scripts tests -name '*.sh' 2>/dev/null)
WORKLOAD_DIR  := workload/incident-workload
VERSION       ?= $(shell git describe --always --dirty 2>/dev/null || echo dev)
LDFLAGS       := -s -w -X main.version=$(VERSION)
IMAGE_META    ?= bin/image/incident-workload-$(shell git rev-parse --short HEAD 2>/dev/null).meta

##@ General
.PHONY: help
help: ## Show this help
	@awk 'BEGIN{FS=":.*##"} /^##@/{printf "\n%s\n", substr($$0,5)} /^[a-zA-Z0-9_-]+:.*##/{printf "  %-22s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

.PHONY: check
check: fmt-check vet test lint test-guard test-doctor test-pins test-fetch-inputs test-fetch-lib test-resolve-pins test-t10b-evidence test-write-pins test-vms test-node-prepare test-bootstrap-prepare test-single-vm-run test-label-nodes test-load-image test-deploy-workload ## Run every local check (no cluster needed)

##@ Lab foundation (SPEC-001) — read-only, never modifies the cluster
.PHONY: doctor
doctor: ## Check local tools and, if lab.env exists, the lab cluster
	@scripts/doctor.sh

.PHONY: doctor-lab
doctor-lab: ## Like doctor, but the lab cluster checks are required (missing lab.env fails)
	@scripts/doctor.sh --require-cluster

.PHONY: guard
guard: ## Run the lab safety guard against the configured cluster
	@scripts/guard.sh

.PHONY: test-guard
test-guard: ## Safety tests for the lab guard (fake kubectl)
	@tests/guard_test.sh

.PHONY: test-doctor
test-doctor: ## Tests for doctor (fake kubectl, multipass)
	@tests/doctor_test.sh

.PHONY: test-mutation-t9
test-mutation-t9: ## Mutation tests for SPEC-001 T9 on a temp copy (slow, about 6 min; not in check)
	@tests/mutation/spec001_t9.sh

.PHONY: test-label-nodes
test-label-nodes: ## Tests for the node-labelling script (fake kubectl)
	@tests/label_nodes_test.sh

.PHONY: lint
lint: ## shellcheck all scripts (skipped with a warning if not installed)
	@if command -v shellcheck >/dev/null; then shellcheck -x $(SHELL_SCRIPTS) && echo "shellcheck: ok"; \
	else echo "shellcheck not installed: skipping (install shellcheck to lint)"; fi

##@ obs-lab inputs and VMs (SPEC-001 T10a)
.PHONY: cluster-check-inputs
cluster-check-inputs: ## Host closure: every pin present and typed, cached files match (no network)
	@bash -c 'source scripts/lib/guard.sh && lab_check_host_closure'

.PHONY: cluster-inputs
cluster-inputs: ## NETWORK: download the pinned file inputs into bin/cache and verify them (needs approval)
	@scripts/cluster/fetch-inputs.sh

.PHONY: vms-status
vms-status: ## Read-only: ownership, health and IPv4 of obs-cp, obs-w1, obs-w2
	@scripts/cluster/vms.sh status

.PHONY: test-pins
test-pins: ## Tests for the typed parser and host closure (one generated test per pin)
	@tests/pins_test.sh

.PHONY: test-fetch-inputs
test-fetch-inputs: ## Tests for fetch-inputs (fake curl, redirect policy)
	@tests/fetch_inputs_test.sh

.PHONY: test-vms
test-vms: ## Tests for vms.sh and the create/delete barrier (stateful fake multipass)
	@tests/vms_test.sh

.PHONY: test-mutation-t10a
test-mutation-t10a: ## Mutation tests for SPEC-001 T10a on a temp copy (slow; not in check)
	@tests/mutation/spec001_t10a.sh

##@ obs-lab bootstrap (SPEC-001 T11a): phase prepare, tested with fake tools only
.PHONY: test-node-prepare
test-node-prepare: ## Tests for the node side of prepare and the fixed in-VM commands (fake root, fake apt and dpkg)
	@tests/node_prepare_test.sh

.PHONY: test-bootstrap-prepare
test-bootstrap-prepare: ## Tests for bootstrap.sh prepare and its barrier (fake multipass with per-VM state)
	@tests/bootstrap_prepare_test.sh

.PHONY: test-single-vm-run
test-single-vm-run: ## Tests for the guarded single-VM run script (fake multipass; parallel cases)
	@tests/single_vm_run_test.sh

.PHONY: test-mutation-t11a
test-mutation-t11a: ## Mutation tests for SPEC-001 T11a on a temp copy (slow; not in check)
	@tests/mutation/spec001_t11a.sh

##@ obs-lab pins (SPEC-001 T10b): resolve, verify, propose; never writes cluster/obs-cluster.env
# The optional resolver options reach the wrapper as data, like RUN below:
# each value is exported unexpanded ($(value ...)) under an RPO_ name, for the
# two network targets only, and the recipe adds "--option value" as two
# arguments when the value is not empty. A value of only spaces given on the
# command line is trimmed to empty by make (omitted); from the environment it
# is passed as is, and the resolver refuses it. The variables themselves are
# unexported at the top of this file (see the note there).
T10B_TARGETS := cluster-resolve-pins-metadata cluster-resolve-pins-artifacts
$(T10B_TARGETS): export RPO_UBUNTU_RELEASE = $(value UBUNTU_RELEASE)
$(T10B_TARGETS): export RPO_FLANNEL_VERSION = $(value FLANNEL_VERSION)
$(T10B_TARGETS): export RPO_FLANNEL_MANIFEST_SHA256 = $(value FLANNEL_MANIFEST_SHA256)
$(T10B_TARGETS): export RPO_K8S_KEY_SHA256 = $(value K8S_KEY_SHA256)
$(T10B_TARGETS): export RPO_REGISTRY_REDIRECT_HOST = $(value REGISTRY_REDIRECT_HOST)
# Shell text written here (never user input): builds the bash array "opts".
RESOLVE_OPTS_SH = opts=(); \
	[[ -z "$$RPO_UBUNTU_RELEASE" ]] || opts+=(--ubuntu-release "$$RPO_UBUNTU_RELEASE"); \
	[[ -z "$$RPO_FLANNEL_VERSION" ]] || opts+=(--flannel-version "$$RPO_FLANNEL_VERSION"); \
	[[ -z "$$RPO_FLANNEL_MANIFEST_SHA256" ]] || opts+=(--flannel-manifest-sha256 "$$RPO_FLANNEL_MANIFEST_SHA256"); \
	[[ -z "$$RPO_K8S_KEY_SHA256" ]] || opts+=(--k8s-key-sha256 "$$RPO_K8S_KEY_SHA256"); \
	[[ -z "$$RPO_REGISTRY_REDIRECT_HOST" ]] || opts+=(--registry-redirect-host "$$RPO_REGISTRY_REDIRECT_HOST")

.PHONY: cluster-resolve-pins-metadata
cluster-resolve-pins-metadata: ## NETWORK (G3a, needs approval): metadata into bin/t10b/<run>; FLANNEL_VERSION FLANNEL_MANIFEST_SHA256 required; optional UBUNTU_RELEASE K8S_KEY_SHA256 REGISTRY_REDIRECT_HOST
	@$(RESOLVE_OPTS_SH); scripts/cluster/t10b-evidence.sh metadata $${opts[@]+"$${opts[@]}"}

# RUN reaches the scripts of G3b and G4 as data: $(value RUN) is its text
# unexpanded by make, exported under a target-specific name (G3B_RUN, WP_RUN)
# and passed as one quoted argument, so neither make nor the shell parses it;
# the script validates it before anything else. RUN itself is unexported at
# the top of this file: make would expand it to build an environment, running
# any $(shell ...) in the value.

.PHONY: cluster-resolve-pins-artifacts
cluster-resolve-pins-artifacts: export G3B_RUN = $(value RUN)
cluster-resolve-pins-artifacts: ## NETWORK (G3b, needs approval): RUN=<G3a run> K8S_KEY_SHA256=<hex>; artefacts into bin/cache, proposed pins
	@[[ -n "$$G3B_RUN" ]] || { echo "RUN=<G3a run id> is required"; exit 2; }
	@$(RESOLVE_OPTS_SH); scripts/cluster/t10b-evidence.sh artifacts --run "$$G3B_RUN" $${opts[@]+"$${opts[@]}"}

.PHONY: test-fetch-lib
test-fetch-lib: ## Tests for the download library (fake curl; memory mode, credential handling)
	@tests/fetch_lib_test.sh

.PHONY: test-resolve-pins
test-resolve-pins: ## Tests for the T10b resolver (fake curl, gpg, gpgv, ar, tar, zstd, git; parallel cases)
	@tests/resolve_pins_test.sh

.PHONY: test-t10b-evidence
test-t10b-evidence: ## Tests for the T10b evidence wrapper (closing outcomes, noclobber, next phase refuses)
	@tests/t10b_evidence_test.sh

.PHONY: cluster-write-pins
cluster-write-pins: export WP_RUN = $(value RUN)
cluster-write-pins: ## G4 (no network; writes cluster/, needs approval): RUN=<G3b run>; pins into cluster/obs-cluster.env, flannel manifest into cluster/flannel
	@[[ -n "$$WP_RUN" ]] || { echo "RUN=<G3b run id> is required"; exit 2; }
	@scripts/cluster/write-pins.sh --run "$$WP_RUN"

.PHONY: test-write-pins
test-write-pins: ## Tests for the G4 pin writer (fake root, no network; states A and B, lock, links)
	@tests/write_pins_test.sh

.PHONY: test-mutation-t10b
test-mutation-t10b: ## Mutation tests for SPEC-001 T10b on a temp copy (slow; not in check)
	@tests/mutation/spec001_t10b.sh

##@ Lab setup (SPEC-001) — modifies the cluster, guarded
.PHONY: label-nodes
label-nodes: ## Label workload/platform nodes lab.io/pool (validates both, never overwrites)
	@scripts/label-nodes.sh

##@ Incident workload deploy (SPEC-002 T8) — modifies the cluster, guarded
.PHONY: load-image
load-image: ## Import IMAGE_META's tar into containerd on the workload node (verifies sha256, M, C)
	@scripts/load-image.sh $(IMAGE_META)

.PHONY: deploy-workload
deploy-workload: ## Apply namespace, Service, Deployment for IMAGE_META; verify pod and smoke /work, /metrics
	@scripts/deploy-workload.sh $(IMAGE_META)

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

.PHONY: image
image: ## Build the linux/arm64 image locally (Docker), save tar + .meta to bin/image/ (clean tree only)
	@scripts/build-image.sh

.PHONY: test-load-image
test-load-image: ## Tests for the image loader (fake kubectl, multipass, containerd)
	@tests/load_image_test.sh

.PHONY: test-deploy-workload
test-deploy-workload: ## Tests for the deploy script (fake kubectl, port-forward, curl)
	@tests/deploy_workload_test.sh

.PHONY: clean
clean: ## Remove the compiled binaries; keeps the pinned inputs, resolver runs and images in bin/
	rm -f bin/incident-workload bin/incident-workload-linux-arm64
