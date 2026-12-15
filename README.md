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
| [001](specs/001-lab-foundation/) Lab foundation | Tooling checks, safety guard, Makefile, dedicated cluster `obs-lab` | Local part done. On the old cluster: doctor and guard passed, node roles applied (`node01` workload, `node02` platform). Amended 2026-12-06 to provision a dedicated cluster `obs-lab` (`obs-cp`, `obs-w1`, `obs-w2`) from pinned inputs. Guard and doctor hardened for it (T9). VM lifecycle, typed pin list and host closure implemented and tested locally with fake tools (T10a). The resolver for the real pins is written and tested with fake tools (T10b code); its first nine network runs (G3a, 2026-12-07 to 2026-12-10) stopped at R8, R9, R23, R24c, R25a, R26b, R28, R31 and R53 without publishing `run.ok`; each cause is fixed, or removed by amendment A3, and tested locally; the tenth run (2026-12-10) verified all 39 checks and published `run.ok` ([evidence](evidence/dev/2026-12-10-spec-001-t10b-metadata-3.txt)). The first artefact run (G3b, 2026-12-12) stopped at R54 before any request because a clean checkout has no `bin/cache` ([evidence](evidence/dev/2026-12-12-spec-001-t10b-artifacts.txt)); after the fix, the second G3b run (2026-12-12) verified and cached all five file inputs and published `run.ok` and the proposed pins ([evidence](evidence/dev/2026-12-12-spec-001-t10b-artifacts-2.txt)). The G4 run (2026-12-13) wrote the 43 pins into `cluster/obs-cluster.env` and the flannel manifest into `cluster/flannel/` ([evidence](evidence/dev/2026-12-13-spec-001-t10b-pins.txt)). The recorded host-closure check of the committed file against the cache passed offline (T10c, 2026-12-13, [evidence](evidence/dev/2026-12-13-spec-001-t10c-host-closure.txt)). Bootstrap (T11) and provisioning not done yet. Monitoring pending, on `obs-w2` |
| [002](specs/002-incident-workload/) Incident workload | Go service, metrics, tests, benchmarks | Code done and review fixes applied; Linux timing check passes in a VM; on-node timing check fails on node01 of the old cluster (2 of 3 acceptance runs pass; 9 of 10 in a later characterisation; cause unconfirmed), to be re-run on `obs-w1`; image and deploy scripts prepared and tested locally with fake tools, not yet run on the lab; on-node calibration pending |
| 003 CPU throttling | EP01 scenario | Not started (needs approval) |
| 004 Experimental evidence | Repetitions, mitigation comparison | Planned (V2) |
| 005 Memory and OOMKilled | EP02 | Backlog |
| 006 DNS degradation | EP03 | Backlog |
| 007 Blind incident mode | Random fault, hidden cause | Backlog |

Against the old lab cluster so far: read-only checks (`make doctor`, `make guard`),
the integration test on node01's host (AC-002-3, FAIL), and the node role
labels. Evidence is in [`evidence/lab/`](evidence/lab/); local results are in
[`evidence/dev/`](evidence/dev/). Nothing has been deployed yet.

### Migration to a dedicated cluster (planned)

Until 2026-12-06 this lab used an existing Multipass cluster (`controlplane`,
`node01`, `node02`) that belongs to another project,
[k8s-break-fix-lab](https://github.com/Franklin-Osede/k8s-break-fix-lab), whose
exercises deliberately break clusters. It was installed by hand, so it cannot
be rebuilt from this repository. Because this lab measures CPU time,
throttling and latency, it moves to its own cluster, `obs-lab`, built from
pinned inputs ([SPEC-001](specs/001-lab-foundation/spec.md)).

`obs-lab` is a new baseline, not a copy of the old cluster. Results measured
on the old cluster stay in `evidence/lab/` as recorded, including the
AC-002-3 FAIL on node01. Provisioning is specified but not implemented yet;
the commands to create the cluster will be added here when they exist.

## Quick start (local, no cluster)

Requirements: Go 1.26+, bash 4+, make, jq, curl, gnupg, zstd, xz and `ar`
(binutils on Linux); `shellcheck` optional (0.11.0 is the version used here).
`make check` needs no cluster and no network. The lab itself (VMs and pinned
cluster inputs, all arm64) targets a macOS host on Apple Silicon only.
CI runs `make check` on macOS and Ubuntu for pull requests targeting `main`
and pushes to `main` ([workflow](.github/workflows/check.yml)). Both runners
passed in run
[49507155980](https://github.com/Franklin-Osede/observability-lab/actions/runs/49507155980)
at c1ba8aa. The mutation suites run locally.

```bash
make help              # list targets
make check             # gofmt, vet, unit tests (race), shellcheck, guard, doctor, pins, input download, pin resolver, VM lifecycle, labelling, image-load and deploy tests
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

**The old `lab.env` is refused on purpose.** Since 2026-12-06 (SPEC-001 T9),
a `lab.env` written for the old cluster (`multipass-lab`, `controlplane
node01 node02`) makes `make guard`, `make doctor`, `make label-nodes`,
`make load-image` and `make deploy-workload` refuse before any kubectl or
multipass call. `obs-lab` is not provisioned yet, so these commands refuse
until it exists and `lab.env` is recreated from `lab.env.example`. The
results recorded on the old cluster stay in `evidence/lab/`.

## obs-lab inputs and VMs (SPEC-001 T10a, not run yet)

```bash
make cluster-check-inputs   # every pin present and typed, cached files match (no network)
make vms-status             # read-only: ownership, health and IPv4 of obs-cp, obs-w1, obs-w2
make cluster-inputs         # network: download the pinned inputs into bin/cache (needs approval)
```

The scripts behind these targets are tested with fake `multipass` and
`curl`. None has been run against real VMs yet. The pins are written (T10b)
and `make cluster-check-inputs` passed on them offline (T10c). The cached
inputs came from the T10b resolver runs, not from `make cluster-inputs`,
which has not been run.
`scripts/cluster/vms.sh` creates, checks and deletes only `obs-cp`, `obs-w1`
and `obs-w2`. It proves each VM belongs to this installation through a
name-bound marker before touching it, and it deletes only with a typed
confirmation and `multipass delete --purge <names>`. Its cloud-init user
data disables automatic upgrades and holds the running kernel and every
installed kernel metapackage, generic and virtual (the arm64 cloud image of
G3a run 10 ships `linux-virtual`, `linux-image-virtual` and
`linux-headers-virtual`). A metapackage counts as installed only when dpkg
reports it `installed`, not when it was removed and kept its configuration
files. Tested by running the rendered hold command with fake tools, not yet
on real VMs (T13).

## obs-lab pins (SPEC-001 T10b, in progress)

```bash
make cluster-resolve-pins-metadata FLANNEL_VERSION=<vX.Y.Z> FLANNEL_MANIFEST_SHA256=<hex> [REGISTRY_REDIRECT_HOST=<host>]   # network (G3a): pin metadata into bin/t10b/<run>
make cluster-resolve-pins-artifacts RUN=<G3a run> K8S_KEY_SHA256=<hex>   # network (G3b): artefacts into bin/cache
make cluster-write-pins RUN=<G3b run>   # no network (G4): pins into cluster/obs-cluster.env; needs approval
make test-write-pins                  # G4 writer on a fake root; part of make check
make test-resolve-pins                # fake curl, gpg, gpgv, ar, tar, zstd, git; part of make check
make test-mutation-t10b               # mutation tests (slow, not in make check)
```

`scripts/cluster/resolve-pins.sh` resolves the 43 pins in two phases and
writes `proposed-pins.env` for review; it never writes
`cluster/obs-cluster.env`. Each run goes through
`scripts/cluster/t10b-evidence.sh`, which writes a new evidence file in
`evidence/dev/` and marks a run usable (`run.ok`) only after a fully
verified result. Checks include the Ubuntu signature on `SHA256SUMS`, the
signed Kubernetes apt index, upstream checksums and API digests, the CNI
plugin coverage of amendment A1, and image digests per registry. The
network targets need the owner's approval for each run and GnuPG 2.x
(`gpg`, `gpgv`) on the host; GnuPG 2.5.24 was installed with Homebrew on
2026-12-07 ([evidence](evidence/dev/2026-12-07-spec-001-t10b-g1-gnupg.txt)).
The first network run (G3a, metadata, 2026-12-07) answered requests R1-R7
and verified the Ubuntu signature and the signed Kubernetes apt index, then
stopped at R8 and did not publish `run.ok`: GnuPG 2.5.24 wrote the verified
`InRelease` text to a `.part` file instead of the requested file
([evidence](evidence/dev/2026-12-07-spec-001-t10b-metadata.txt)). The
resolver now reads that text from `gpgv --output -` and publishes it only
after every signature check; this is tested with fake tools and with the
real `gpgv` on local copies, without network
([evidence](evidence/dev/2026-12-07-spec-001-t10b-gpgv-local-checks.txt)).
The second run (2026-12-08) passed R1-R8 and stopped at R9: no package in
the index declares cri-tools, and two versions (1.36.0-1.1, 1.37.0-1.1)
were left ([evidence](evidence/dev/2026-12-08-spec-001-t10b-metadata.txt)).
Amendment A2 makes cri-tools an explicit lab pin: the only arm64 version in
the Kubernetes minor series that satisfies every declared relation
(tested with fake tools,
[evidence](evidence/dev/2026-12-08-spec-001-t10b-cri-local-checks.txt)).
The third run (2026-12-08) passed R1-R22 and stopped at R23 without
publishing `run.ok`: the Kubernetes v1.37.2 e2e manifest declares agnhost
`2.66.1` and the resolver accepted only two-part versions
([evidence](evidence/dev/2026-12-08-spec-001-t10b-metadata-2.txt)). In that
run the package versions, containerd, runc and the kubeadm image versions
were resolved; for runc, G3a compared `runc.sha256sum` and `runc.arm64.asc`
with their GitHub API digests, and the signature check of the `runc.arm64`
binary is done in G3b. R23 now accepts `X.Y` and `X.Y.Z` (tested with fake
tools, [evidence](evidence/dev/2026-12-08-spec-001-t10b-agnhost-local-checks.txt)).
The fourth run (2026-12-08) passed R1-R24b and stopped at R24c without
publishing `run.ok`: the agnhost Dockerfile adds the binary with
`ADD agnhost agnhost`, and the resolver required `COPY agnhost /agnhost`
([evidence](evidence/dev/2026-12-08-spec-001-t10b-metadata-3.txt)). R24c
now checks only the final build stage, with instructions read in any case
and indentation: it must add `agnhost` exactly once to `/agnhost` or
`agnhost`, and have exactly one `ENTRYPOINT`, whose argument parsed with
jq is exactly `["/agnhost"]`, so a later instruction cannot override it. A relative
destination is accepted only without `WORKDIR` in that stage, and is
recorded as a check of the source: its effective path depends on the base
image, so that `/agnhost` starts in the pinned image is left to the
connectivity and DNS test (AC-001-16). Tested with fake tools
([evidence](evidence/dev/2026-12-08-spec-001-t10b-dockerfile-local-checks.txt),
[evidence](evidence/dev/2026-12-08-spec-001-t10b-dockerfile-local-checks-2.txt)).
The fifth run (2026-12-08) passed R1-R24c and stopped at R25a without
publishing `run.ok`: agnhost's `connect.go` prints `DNS: %v` once per
protocol, and the resolver required the literal `"DNS"` exactly once
([evidence](evidence/dev/2026-12-08-spec-001-t10b-metadata-4.txt)).
Three of the five stops came from checks that read agnhost's source with
patterns written against the test fixture. Amendment A3 removes those
checks (R24b-R25b): the agnhost version is still resolved and
cross-checked, and its behaviour is verified when the cross-node
connectivity and DNS test (AC-001-16) runs the pinned image. A3 also fixes
the flannel version by one approved read of the GitHub release API:
`v0.28.11`, with its manifest digest
([evidence](evidence/dev/2026-12-08-spec-001-t10b-flannel-version.txt));
G3a now requires both and stops if the published digest changes. Tested
with fake tools
([evidence](evidence/dev/2026-12-09-spec-001-t10b-a3-local-checks.txt)).
Two review findings were then fixed before the next run. R29 reads
containerd's loopback default from Go code only: comments and the contents
of string literals do not count as code, and the name inside a literal, a
second assignment or an assignment outside the `CniConfig` initializer stops
the run. The check that G3b runs on a G3a run
now also requires the evidence to be a regular file naming that run, with
a single `RESULT` line, and refuses hidden files missing from the manifest;
the wrapper refuses a manifest that is a link. Tested with fake tools
([evidence](evidence/dev/2026-12-09-spec-001-t10b-h2-h3-local-checks.txt),
[evidence](evidence/dev/2026-12-09-spec-001-t10b-h2-h3-local-checks-2.txt)).
The sixth run (2026-12-09) passed R1-R26, downloaded `kube-flannel.yml`
with the approved digest and stopped at R26b without publishing `run.ok`:
the reader of the `install-cni-plugin` init container expected the list
item to start with `name:`, and the upstream manifest sorts the keys, so
the item starts with `args:` ([evidence](evidence/dev/2026-12-09-spec-001-t10b-metadata.txt)).
The reader now takes the single `initContainers` item named
`install-cni-plugin`, whatever the key order, and compares its command
then its arguments with `cp -f /flannel /opt/cni/bin/flannel`; a repeated
or inline `command` or `args` in that item stops the run. R26 and R26b
were replayed offline on the files the sixth run downloaded and pass; R27
onwards still has to meet the real files. Tested with fake tools
([evidence](evidence/dev/2026-12-09-spec-001-t10b-r26b-local-checks.txt),
[evidence](evidence/dev/2026-12-09-spec-001-t10b-r26b-local-checks-2.txt)). The same change gives every mutation its
own identifier: nine identifiers had been used twice since the H2 change,
so the mutation totals recorded for H2 and H3 were overstated.
The seventh run (2026-12-09) passed R1-R27 and stopped at R28 without
publishing `run.ok`: the resolver expected flannel's default IPAM type as a
map literal, and upstream assigns `ipam["type"] = "host-local"` under
`if !hasKey(ipam, "type")` ([evidence](evidence/dev/2026-12-09-spec-001-t10b-metadata-2.txt)). R28 now reads the delegate
and IPAM defaults only as the single statement of their missing-key branch.
Before the next run, containerd's two CRI config sources were read in one
approved observation ([evidence](evidence/dev/2026-12-09-spec-001-t10b-containerd-sources.txt)). They showed that R29b
would also stop: upstream sets the CNI binary directory through a call to
`defaultNetworkPluginBinDirs()`. R29b now resolves such a call only to a
function of the same file whose single statement returns one literal path.
Replayed offline with the files of the seventh run and the two observed
sources, R26-R30 pass (CNI coverage included). Tested with fake tools
([evidence](evidence/dev/2026-12-09-spec-001-t10b-r28-local-checks.txt),
[evidence](evidence/dev/2026-12-09-spec-001-t10b-r28-local-checks-2.txt)).
The eighth run (2026-12-10) passed R1-R30 and the CNI coverage against the
real servers and stopped at R31 without publishing `run.ok`: registry.k8s.io
answered with a 307 to `europe-southwest1-docker.pkg.dev`, a host no run had
approved; the host was recorded and not contacted
([evidence](evidence/dev/2026-12-10-spec-001-t10b-metadata.txt)). Two
approved observations of that redirect followed. The first stopped at the
307 because its Location carries a query
([evidence](evidence/dev/2026-12-10-spec-001-t10b-registry-observation.txt));
the second sent the query to that host only, without recording it, and got a
200 without a credential
([evidence](evidence/dev/2026-12-10-spec-001-t10b-registry-observation-2.txt)).
A run approves one redirect host with `REGISTRY_REDIRECT_HOST`; runs 9 and
10 named this one. Before run 9, the resolver stopped quoting response
values in its refusals, and it hides curl's error message for a redirected
URL that carries a query, so the query reaches neither the evidence nor the
terminal (tested with fake tools). The ninth run (2026-12-10) passed R1-R52 against the real servers,
including 16 registry.k8s.io requests redirected to the approved host, and
stopped at R53 without publishing `run.ok`: the final check for temporary
files searched `bin/cache`, which does not exist in a clean checkout
([evidence](evidence/dev/2026-12-10-spec-001-t10b-metadata-2.txt)). R53 now
searches staging always and the cache only when it exists (tested with fake
tools). The tenth run (2026-12-10, revision `ccecd84`) verified all 39 checks,
left the cache and `cluster/obs-cluster.env` unchanged, and published
`run.ok` for run `20261210T214618Z-metadata-b5b74d`
([evidence](evidence/dev/2026-12-10-spec-001-t10b-metadata-3.txt)). G3a is
done. After run 10, R9 also refuses two arm64
stanzas with the same package and version (review finding H7); replayed
offline on run 10's package index, the check passes, so that run stays
usable for G3b
([evidence](evidence/dev/2026-12-11-spec-001-t10b-h5-h7-local-checks.txt), [evidence](evidence/dev/2026-12-11-spec-001-t10b-h5-h7-local-checks-2.txt)).
The first G3b run (2026-12-12, revision `5cfb5c5`) passed the entry check
of run 10 and stopped at R54 before its first request: a clean checkout has
no `bin/cache`, and the resolver created only the entry directory inside it.
Nothing was downloaded, and the cache and `cluster/obs-cluster.env` stayed
unchanged ([evidence](evidence/dev/2026-12-12-spec-001-t10b-artifacts.txt)). G3b now
creates `bin/cache` when it is missing and, if the run fails, removes the
directories it created, each entry before the cache; directories that
existed and verified artefacts are kept (tested with fake tools,
[evidence](evidence/dev/2026-12-12-spec-001-t10b-g3b-cache-local-checks.txt)). The second G3b
run (2026-12-12, revision `176de1e`, same inputs) verified 9 checks with
resolver exit 0: containerd, runc (its signature checked with `gpgv`) and the
Ubuntu ARM64 image downloaded with the SHA-256 recorded in G3a, the
Kubernetes apt key and the containerd unit copied from the G3a staging, five
files in a newly created `bin/cache`, and 43 proposed pins in the run's
staging. It published `run.ok` for run `20261212T165110Z-artifacts-a4b515`
([evidence](evidence/dev/2026-12-12-spec-001-t10b-artifacts-2.txt)). G3b is
done.

The G4 writer, `scripts/cluster/write-pins.sh`, takes a G3b run, checks it
and the G3a run it names with the same entry check G3b uses, and requires
exactly the 43 pin keys. It copies the flannel manifest into
`cluster/flannel/` and then replaces `cluster/obs-cluster.env` with one
rename, after the new file keeps every definition and size value and passes
host closure. A failure before that rename leaves nothing behind; a failure
after it keeps both files for review, and a second run is refused. Runs are
serialized by a lock, links are refused, and an invalid run id is refused
before anything is written, also when it comes through `make`. Tested with
fake inputs, no network ([evidence](evidence/dev/2026-12-13-spec-001-t10b-g4-local-checks-3.txt)).

The G4 run (2026-12-13, revision `94abf7c`, G3b run
`20261212T165110Z-artifacts-a4b515`) wrote the 43 pins into
[`cluster/obs-cluster.env`](cluster/obs-cluster.env) and
[`cluster/flannel/kube-flannel-v0.28.11.yml`](cluster/flannel/kube-flannel-v0.28.11.yml)
(SHA-256 `25ec518adc9ae439ad193c5880e4848f3619329842a2eb6ba9f97f2330521f55`, images by digest). The definition and size
lines are unchanged, the pins equal the proposed ones, and host closure
passed on the new file before it replaced the old one
([evidence](evidence/dev/2026-12-13-spec-001-t10b-pins.txt)). T10c then ran `make cluster-check-inputs`
once on `main` at `afd353e`, with the network tools replaced by stubs (none
was called), against the real `bin/cache`: the five cached files match their
pins and the result was `host-closure: OK (43 pins, 5 file inputs, flannel
manifest)`, exit 0
([evidence](evidence/dev/2026-12-13-spec-001-t10c-host-closure.txt)). The
pins are written and checked; T11 (bootstrap) is next.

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
cluster/      obs-lab target definition (data only, parsed by the guard)
scripts/      doctor, safety guard, node labelling, image build/load, deploy
tests/        script tests with fake kubectl, multipass, containerd, curl; mutation tests
evidence/     measured results; dev/ = local checks, lab/ = lab cluster
```
