# observability-lab

A local laboratory for reproducible SRE incident experiments on Kubernetes.
The goal is to inject a fault, diagnose it with telemetry down to the Linux
kernel, fix it by hand, and prove the recovery with numbers under the same
offered load.

That goal is not reached yet: no incident scenario, monitoring stack or
dedicated cluster exists today. What runs today is the instrumented Go
workload (locally with `make run`), the safety guard and its tests, the
tooling checks, and the offline check of the pinned cluster inputs (see
[Status](#status)). The first scenario (EP01, CPU throttling) and the video
series **SRE Incident Files** it is meant to back are planned.

> Minimal infrastructure. Deep diagnosis. Maximum evidence.

## How this repository is built

Lightweight Spec-Driven Development plus TDD plus controlled experiments:

| Layer | Answers | Lives in |
|---|---|---|
| Specs | What to build and why | `specs/` |
| Tests | Does the software behave? | `*_test.go`, `tests/` |
| Experiments | Does the system behave? | `evidence/` (`scenarios/` planned) |
| Incidents | Can a human diagnose and recover it? | videos, postmortems (planned) |

Rules for humans and agents: [specs/constitution.md](specs/constitution.md) and
[AGENTS.md](AGENTS.md).

## Status

| Spec | Scope | Status |
|---|---|---|
| [001](specs/001-lab-foundation/) Lab foundation | Tooling checks, safety guard, Makefile, dedicated cluster `obs-lab` | Makefile, guard, doctor and their tests done; on the old cluster, doctor and guard passed and node roles were applied (T6). Amended 2026-12-06 for a dedicated cluster `obs-lab` built from pinned inputs: guard hardening (T9) and VM lifecycle code (T10a) tested with fake tools; 43 pins resolved from the network, written and checked offline (T10b, T10c); the five Kubernetes package files pinned, downloaded and checked as well (T10d). Bootstrap split into prepare (T11a, and T11d for the packages from their files: done and reviewed, tested with fake tools only, not run on VMs), init (T11b) and post-init (T11c); one trial run on a single VM (T13a) scripted, not approved; provisioning (T13) and monitoring (T7, on `obs-w2`) not done. Details and evidence: [tasks](specs/001-lab-foundation/tasks.md) |
| [002](specs/002-incident-workload/) Incident workload | Go service, metrics, tests, benchmarks | Code done; Linux timing check passes in a VM; on-node timing check fails on node01 of the old cluster (cause unconfirmed), to be re-run on `obs-w1`; image and deploy scripts tested with fake tools, not yet run on the lab; on-node calibration pending. Details: [acceptance](specs/002-incident-workload/acceptance.md) |
| 003 CPU throttling | EP01 scenario | Not started (needs approval) |
| 004 Experimental evidence | Repetitions, mitigation comparison | Planned (V2) |
| 005 Memory and OOMKilled | EP02 | Backlog |
| 006 DNS degradation | EP03 | Backlog |
| 007 Blind incident mode | Random fault, hidden cause | Backlog |

Against the old lab cluster so far: read-only checks (`make doctor`, `make guard`),
the integration test on node01's host (AC-002-3, FAIL), and the node role
labels. Evidence is in [`evidence/lab/`](evidence/lab/); local results are in
[`evidence/dev/`](evidence/dev/). Nothing has been deployed yet.

### Before the first scenario

None of these steps has started. Each needs its own approval; details in
[tasks](specs/001-lab-foundation/tasks.md).

| Order | Step | Needs |
|---|---|---|
| 1 | One trial run of `prepare` on a single VM (T13a) | the script below, done |
| 2 | Init, post-init, `cluster-up` (T11b, T11c, T12), the real cluster (T13), node roles (T14) | step 1 |
| 3 | CPU timing check on `obs-w1` (AC-002-3), pass rule agreed first; workload deployed and calibrated | step 2 |
| 4 | Prometheus and Grafana on `obs-w2` (T7) | step 3: its check scrapes the deployed workload |
| 5 | Load sent from the Mac to the workload | step 3 |
| 6 | Full review of the lab, then the EP01 spec (003) | steps 1 to 5 |

### Migration to a dedicated cluster (planned)

Until 2026-12-06 this lab used a Multipass cluster (`controlplane`, `node01`,
`node02`) that belongs to another project,
[k8s-break-fix-lab](https://github.com/Franklin-Osede/k8s-break-fix-lab), whose
exercises deliberately break clusters and which cannot be rebuilt from this
repository. Because this lab measures CPU time, throttling and latency, it
moves to its own cluster, `obs-lab`, built from pinned inputs
([SPEC-001](specs/001-lab-foundation/spec.md)). `obs-lab` is a new baseline:
results from the old cluster stay in `evidence/lab/` as recorded, including
the AC-002-3 FAIL on node01. Provisioning is specified but not implemented
yet.

## Quick start (local, no cluster)

Requirements: Go 1.26+, bash 4+, make, jq, curl, gnupg, zstd, xz and `ar`
(binutils on Linux); `shellcheck` optional (0.11.0 is the version used here).
`make check` needs no cluster and no network. The lab itself (VMs and pinned
cluster inputs, all arm64) targets a macOS host on Apple Silicon only.
CI runs `make check` on macOS and Ubuntu for pull requests targeting `main`
and pushes to `main` ([workflow](.github/workflows/check.yml)). Both runners
passed in run
[53003705910](https://github.com/Franklin-Osede/observability-lab/actions/runs/53003705910)
at 607379e. The mutation suites run locally.

```bash
make help              # list targets
make check             # gofmt, vet, unit tests (race), shellcheck, guard, doctor, pins, input download, pin resolver, VM lifecycle, bootstrap prepare, single-VM run, labelling, image-load and deploy tests
make test-integration  # N ms requested == N ms of CPU (Linux; also runs on macOS but can fail there, see SPEC-002 acceptance)
make bench
make run               # service on :8080
curl 'localhost:8080/work?ms=20&parallel=2'
curl -H 'Accept: application/openmetrics-text' localhost:8080/metrics
```

## Lab cluster checks (read-only)

```bash
cp lab.env.example lab.env   # context, kubeconfig file, exact node list, node roles
make doctor                  # tools; with lab.env: nodes Ready, arm64, capacity, cgroup v2
make doctor-lab              # same, but a missing lab.env fails instead of skipping
make guard                   # the safety guard every cluster script runs first
```

`lab.env` must match the version-controlled target definition
[`cluster/obs-cluster.env`](cluster/obs-cluster.env): context `obs-lab`, nodes
`obs-cp obs-w1 obs-w2`, workload node `obs-w1`, platform node `obs-w2`.
`LAB_KUBECONFIG` names the lab's own kubeconfig file (not `~/.kube/config`);
every kubectl call passes it with `--kubeconfig` and `--context`, so the
current context and an exported `KUBECONFIG` cannot redirect a script.

A `lab.env` written for the old cluster (`multipass-lab`, `controlplane node01
node02`) is refused on purpose before any kubectl or multipass call. `obs-lab`
is not provisioned yet, so the cluster commands refuse until it exists and
`lab.env` is recreated from `lab.env.example`.

## obs-lab inputs and VMs (SPEC-001 T10a, not run yet)

```bash
make cluster-check-inputs   # every pin present and typed, cached files match (no network)
make vms-status             # read-only: ownership, health and IPv4 of obs-cp, obs-w1, obs-w2
make cluster-inputs         # network: download the pinned inputs into bin/cache (needs approval)
```

The scripts behind these targets are tested with fake `multipass` and `curl`;
none has been run against real VMs yet. `make cluster-check-inputs` passed
offline on the real cache with the 48 pins (T10d, 10 file inputs then). Since
T11d the cache holds 9 file inputs: the Kubernetes signing key stays pinned
for provenance but is no longer copied to the VMs; the host closure passed
with 48 pins and 9 file inputs on 2026-12-21
([evidence](evidence/dev/2026-12-21-spec-001-t11d-local-checks.txt)). The cached inputs came
from the T10b resolver runs and, for the five Kubernetes packages, from one
run of the script behind `make cluster-inputs`; filling an empty cache with
it has not been tried.
`scripts/cluster/vms.sh` creates, checks and deletes only `obs-cp`, `obs-w1`
and `obs-w2` (`create` takes names, to launch only those), proves each VM belongs to this installation through a
name-bound marker before touching it, and deletes only with a typed
confirmation. Its cloud-init disables automatic upgrades and holds the
running kernel and every installed kernel metapackage (tested with fake
tools, not yet on real VMs, T13).

`make clean`
removes only the compiled binaries and keeps everything else in `bin/`: the
pinned inputs, the resolver runs and the images.

## obs-lab pins (SPEC-001 T10b and T10c, done)

Each network run and the pin write need the owner's approval, one run at a
time. Fill in the quoted values; the run ids are printed by the previous
phase and recorded in its evidence.

```bash
# G3a, network: pin metadata into bin/t10b/<run>
FLANNEL_VERSION='v0.28.11'      # fill in
FLANNEL_MANIFEST_SHA256='...'   # fill in: hex digest of the flannel manifest
make cluster-resolve-pins-metadata FLANNEL_VERSION="$FLANNEL_VERSION" FLANNEL_MANIFEST_SHA256="$FLANNEL_MANIFEST_SHA256"
# optional on G3a: add REGISTRY_REDIRECT_HOST="$REGISTRY_REDIRECT_HOST" to approve one redirect host

# G3b, network: artefacts into bin/cache, proposed pins
G3A_RUN='...'                   # fill in: a G3a run id with run.ok
K8S_KEY_SHA256='...'            # fill in: hex digest of the Kubernetes apt key
make cluster-resolve-pins-artifacts RUN="$G3A_RUN" K8S_KEY_SHA256="$K8S_KEY_SHA256"

# G4, no network: writes cluster/obs-cluster.env and cluster/flannel/
G3B_RUN='...'                   # fill in: a G3b run id with run.ok
make cluster-write-pins RUN="$G3B_RUN"

make test-resolve-pins          # fake curl, gpg, gpgv, ar, tar, zstd, git; part of make check
make test-write-pins            # G4 writer on a fake root; part of make check
make test-mutation-t10b         # mutation tests (slow, not in make check)
```

`scripts/cluster/resolve-pins.sh` resolves the 48 pins in two network
phases, G3a (metadata) and G3b (artefacts), and writes proposed pins for
review; it never writes `cluster/obs-cluster.env`. Each run writes a new
evidence file through `scripts/cluster/t10b-evidence.sh` and is usable only
after a fully verified result (`run.ok`). Checks include the Ubuntu
signature on `SHA256SUMS`, the signed Kubernetes apt index, upstream
checksums and digests, CNI plugin coverage and image digests per registry.

G3a took ten runs: nine stopped at a failed check without publishing
`run.ok`; each cause was fixed, or removed by amendment, and tested locally,
and run 10 verified all 39 checks
([evidence](evidence/dev/2026-12-10-spec-001-t10b-metadata-3.txt)). G3b
verified and cached the five file inputs on its second run
([evidence](evidence/dev/2026-12-12-spec-001-t10b-artifacts-2.txt)). The
G4 writer (`scripts/cluster/write-pins.sh`) then wrote the 43 pins of that time into
[`cluster/obs-cluster.env`](cluster/obs-cluster.env) and the flannel
manifest into [`cluster/flannel/`](cluster/flannel/)
([evidence](evidence/dev/2026-12-13-spec-001-t10b-pins.txt)); it refuses
links and invalid run ids, serializes runs with a lock and replaces the
definition with one rename. T10c checked the written pins offline against
the cache: exit 0, no network call
([evidence](evidence/dev/2026-12-13-spec-001-t10c-host-closure.txt)). Every
run, stop and fix is recorded with its evidence in
[tasks.md](specs/001-lab-foundation/tasks.md) (T10b, T10c).

The pinned key that signs the Kubernetes apt repository expired on 2026-12-29, so a
rebuild must not depend on that repository (amendment A4 in
[spec.md](specs/001-lab-foundation/spec.md)). Five more pins now hold the
SHA-256 of the kubeadm, kubelet, kubectl, cri-tools and kubernetes-cni
package files. They come from the signed index of run 10, and the chain was
verified again offline
([evidence](evidence/dev/2026-12-20-spec-001-t10d-package-provenance.txt)).
The five files were downloaded on 2026-12-20; their SHA-256, names, versions
and architecture match the pins
([evidence](evidence/dev/2026-12-20-spec-001-a4-package-download.txt)).
Since T11d, `prepare` below installs the packages from these files; the VMs
get neither the repository nor its key.

## obs-lab bootstrap, phase prepare (SPEC-001 T11a and T11d): tested with fake tools, not run on VMs

```bash
make test-node-prepare        # node side and the fixed in-VM commands, fake root; part of make check
make test-bootstrap-prepare   # bootstrap.sh prepare and its barrier, fake multipass; part of make check
make test-single-vm-run       # the single-VM run script, fake multipass; part of make check
make test-mutation-t11a       # mutation tests (slow, not in make check)
```

The mutation suite stops each mutated run at its first failing check and
prints that check. `MUT_SHARD=1/4 make test-mutation-t11a` runs one of four
parts, which can run at the same time; `MUT_FULL=1` runs every test to its end.
A test script that stops without a failing check (a crash, a missing tool)
gives `ERROR`, not `KILLED`, and the run then exits nonzero.

`scripts/cluster/bootstrap.sh prepare` installs, on obs-cp, obs-w1 and
obs-w2 in that order, containerd, runc and the containerd unit, the kernel
modules and sysctls Kubernetes needs, and the five pinned packages
(kubeadm, kubelet, kubectl, cri-tools, kubernetes-cni) from their cached
`.deb` files, held. It has been run only against fake tools;
full provisioning stays in T13. A trial
on `obs-w1` only is proposed, not approved
([plan](specs/001-lab-foundation/single-vm-prepare.md)). It has its own
script, `scripts/cluster/single-vm-run.sh`: it creates the VM, prepares it
twice, records each observation with its exit code, stops at the first
unexpected result and never deletes the VM. Before reporting a pass it
rechecks ownership and verifies the files against checksums taken during
the run. Deletion needs separate approval after evidence review.

The prepare steps use these safeguards:

- the prepare barrier runs before every step that changes a VM: owned,
  Running, pinned sizes, private IPv4, running kernel equal to the pin, pins
  and cached files intact;
- code reaches a VM only through three fixed commands sent by the host;
  files are copied into a root-owned directory and their SHA-256 is checked
  there before anything runs; every path from `/` down to a file must be
  owned by root and not writable by group or others, or nothing is copied
  or run;
- before any install, each package file's SHA-256 is checked again on its
  root-owned copy, and its package name, version and architecture must equal
  the pins; a simulated install must show exactly the packages not installed
  yet, at their pins, configuring only those, with nothing else added,
  upgraded, removed or configured; every line of the download check that is not
  empty must be a record of one of the five submitted files, so a download,
  another local file or a line it does not understand stops the step before
  the install. When apt accepts the check, its warnings (stderr) are shown
  but not judged; when a check fails, only the last line of apt's output is
  shown. What apt printed in both checks is kept in the VM next to the
  install logs;
- each install attempt gives apt a new, empty archive directory of its own,
  so apt cannot take an older archive of the same name and size from its
  cache in place of the checked file (apt reuses such an archive without
  comparing it; read in apt 2.8.3's source, not seen on a VM yet);
- the install runs with downloads disabled (`--no-download`): if apt would
  have to fetch a package, the install fails. This does not make the install
  equal the simulation; versions and holds are checked afterwards;
- apt's output is parsed in the C locale. An acquisition line (`Get:`) is
  allowed only for one of the submitted files; any other source (http,
  https, `mirror+`, another local path) counts as a fetch, fails the step and
  makes every retry refuse the VM. An install log that cannot be read, or a
  log directory that cannot be listed, stops the step as unknown. The exact `Get:` text of a local install on real apt
  is not known yet (T13);
- a package tool that fails (`dpkg --audit`, `dpkg-query`, `apt-mark`) stops
  the step: the state is unknown, so nothing is decided from it;
- a package at its pin counts as this lab's only if one install log holds
  both the submission of its exact file (name, version, SHA-256) and, after
  apt returned, a record that the package, missing before that attempt, was
  then at its pin. Only the latest log that found the package missing counts:
  an older install record does not cover a later reinstall. An attempt
  interrupted before those records were written leaves packages the lab cannot
  claim: the step then refuses the VM and names the cleanup (rebuild it)
  instead of resuming;
- P8 prints each VM's record (kernel, runtime and package versions, holds,
  cgroup mode, installed packages) in the run's output; a failing package
  tool fails P8 and the run;
- two separate checks cover signature verification. The four options the
  tests search for (`--allow-unauthenticated`, `trusted=yes`,
  `AllowUnauthenticated`, `allow-insecure`) are searched in the argument logs
  and in every file of the fake VM roots; separately, the fake roots must
  hold no `/etc/apt` entries from prepare and no pkgs.k8s.io source. The
  list is finite: another way of disabling verification would not be
  detected;
- each step reads the VM's state first: a healthy step makes no change, a
  partial one resumes, and state this lab did not produce stops the run
  without repair.

Init (T11b) and post-init (T11c) are next.

## Lab setup (modifies the cluster, guarded)

```bash
make label-nodes   # lab.io/pool=workload|platform on the nodes named in lab.env
```

Validates both nodes before writing to either, never overwrites a label, and
makes every write conditional on the node's `resourceVersion`; on failure it
prints an undo command that runs the guard again. Tested with a fake
`kubectl`; applied and verified on the old cluster on 2026-12-05
([evidence](evidence/lab/2026-12-05-spec-001-t6-label-nodes.txt)).

### Deploy the incident workload (SPEC-002 T8, not yet run on the lab)

Needs local Docker (for example Colima) to build the image; there is no registry.

```bash
make image            # build linux/arm64, save bin/image/incident-workload-<rev>.tar + .meta (clean tree only)
make load-image       # copy the tar to the workload node and import it into containerd
make deploy-workload  # namespace, Service, Deployment; verify the pod; smoke-test /work and /metrics
```

Both cluster targets run the lab guard first and use the `.meta` file for
the current commit (override with `IMAGE_META=...`). The image is checked at
three points, each against its own identifier:

- the tar file SHA-256, on the Mac and again on the node;
- the manifest and config digests after the import;
- the pod's reported `imageID`.

The smoke test uses a port-forward to the verified pod. `deploy-workload`
never deletes anything and, on failure, lists what stays applied. Tested
with fake kubectl, multipass, containerd and curl.

## Layout

```
.github/      CI workflow (make check on macOS and Ubuntu)
specs/        constitution and one folder per spec (spec, tasks, acceptance)
workload/     incident-workload Go service
deploy/       Kubernetes manifests (incident-workload)
cluster/      obs-lab target definition and pins (data only, parsed by the guard)
scripts/      doctor, safety guard, node labelling, pin resolver, VMs, image build/load, deploy
tests/        script tests with fake kubectl, multipass, containerd, curl; mutation tests
evidence/     measured results; dev/ = local checks, lab/ = lab cluster
```
