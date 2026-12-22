# SPEC-001 — Lab foundation

## Objective

Provide a safe, reproducible base on which incident experiments can run: a
dedicated local Multipass Kubernetes cluster built from pinned inputs
(`obs-lab`), verified tooling, a safety guard that confines every script to
that cluster, separate planes for the system under test and the measuring
tools, and a monitoring stack.

## Why a dedicated cluster (amendment of 2026-12-06)

Until 2026-12-06 this lab ran against an existing cluster (context
`multipass-lab`: `controlplane`, `node01`, `node02`). That cluster belongs to
k8s-break-fix-lab, whose exercises deliberately break clusters, and it was
installed by hand, so its inputs cannot be rebuilt from this repository. This
lab measures CPU time, throttling and latency, which requires an environment
it controls and can rebuild (constitution I and V).

`obs-lab` is a **new baseline**, not a copy of the old cluster. Results
measured on the old cluster stay in `evidence/lab/` unchanged and keep their
status, including the AC-002-3 FAIL on node01. A result on `obs-lab` is a
result on the new baseline; it does not correct, explain or replace a result
on the old one.

### Old cluster: what the existing evidence records

No new query of the old cluster was made for this amendment (owner decision,
2026-12-06). Values below come only from files already in `evidence/lab/`.

| Item | Recorded value | Source |
|---|---|---|
| Kubelet version, all nodes | v1.37.2 | 2026-12-05-spec-001-t6-label-nodes.txt |
| Architecture, all nodes | arm64 | 2026-12-05-spec-001-readonly-checks.txt |
| CPU capacity | 2 per node | same |
| Memory capacity | controlplane 3027180Ki; node01 2002120Ki; node02 2002184Ki | same |
| cgroup on node01 | v2 (cgroup2fs) | same; 2026-12-05-ac-002-3-node01.txt |
| node01 kernel | 6.8.0-151-generic | 2026-12-05-ac-002-3-node01.txt |

Not recorded, therefore unknown: OS image and release, kernels of
controlplane and node02, containerd and runc versions and their origin,
package holds, kubeadm configuration, kubelet cgroup driver, CNI and its
image digests, unattended-upgrades state, and the cause of the AC-002-3 FAIL.
Values seen during earlier sessions without being saved as evidence are not
used as facts.

### Minimal infrastructure (constitution III)

The new code is limited to what a rebuildable baseline needs: create and
delete three VMs, install pinned packages, `kubeadm init`, apply one pinned
CNI, join two workers, publish a kubeconfig. No snapshots, no high
availability, no additional components.

## Requirements

- **FR-001** A single command checks that the required local tools are present.
- **FR-002** The same command checks the lab cluster read-only: nodes Ready,
  architecture arm64, capacity, cgroup v2 on the workload node. Each of these
  is a check that can fail, not a printed value (see FR-013).
- **FR-003** A safety guard (`scripts/lib/guard.sh`) refuses to act unless the
  target is the lab cluster (explicit kubeconfig file and context, private API
  server, no cloud nodes, exact node list). Every script that talks to the
  cluster calls it first and pins `--kubeconfig` and `--context` on every call.
  - The guard has two modes. **Normal mode** (`lab_guard`) is used by every
    script once the three nodes exist. **Bootstrap mode**
    (`lab_guard_bootstrap <phase>`, FR-010) is used only by the provisioning
    scripts before that. Both live in `scripts/lib/guard.sh`, so constitution
    VI ("every mutating script must pass the lab guard first") applies to
    provisioning without an exception.
  - **Stale configuration is refused before any API call.** `lab.env` is
    git-ignored and can still hold the old cluster's complete, valid
    configuration. Normal mode therefore checks `lab.env` against the
    version-controlled cluster definition (`cluster/obs-cluster.env`) before
    contacting anything: `LAB_KUBE_CONTEXT` must equal its context (`obs-lab`),
    `LAB_EXPECTED_NODES` must equal its three node names, and
    `LAB_KUBECONFIG` must be set to an existing regular file. Any mismatch,
    including the full old configuration (`multipass-lab`, `controlplane
    node01 node02`, a working kubeconfig), is refused with zero kubectl or
    multipass calls. This is an allowlist from a versioned file, not a list
    of retired names.
- **FR-004** Node roles are configured, not hard-coded: one *workload* node for
  the service under test, one *platform* node for monitoring. Load is generated
  outside the workload node (from the host Mac by default).
- **FR-005** Prometheus and Grafana run on the platform node, installed from
  version-controlled configuration, with exemplar storage enabled.
- **FR-006** Node role labels use neutral names (`lab.io/pool: workload |
  platform`). Nothing visible on dashboards may reveal which node a fault will
  target (needed later for blind mode).
- **FR-007 Provisioning.** One command creates `obs-lab` from the pinned inputs
  in a version-controlled data file (`cluster/obs-cluster.env`, parsed, never
  sourced):

  | VM | Role | CPU | Memory | Disk |
  |---|---|---|---|---|
  | obs-cp | control plane | 2 | 4G | 20G |
  | obs-w1 | workload | 2 | 3G | 15G |
  | obs-w2 | platform (Prometheus, Grafana) | 2 | 4G | 20G |

- **FR-008 Ownership boundary.** Provisioning scripts act only on the literal
  VM names `obs-cp`, `obs-w1`, `obs-w2`.
  - The VM inventory must be read successfully before any change; an error
    from `multipass` is a failure, never read as "absent".
  - A VM is resumed or deleted only with proof that this installation created
    it: a marker written into the VM at creation and matched against a token
    kept on the host outside git. A same-name VM without that proof is
    foreign and is refused.
  - **Launch succeeded, marker missing.** If `multipass launch` creates a VM
    but cloud-init fails before writing the marker, the VM cannot be told
    apart from a foreign one. The run stops with a failure that names that
    VM. Before each launch, the host records an intent entry (VM name, time,
    run ID) in its state outside git. A later run that finds an unmarked
    obs VM refuses to adopt or delete it, makes no change, names the blocking
    VM, says whether an intent entry for it exists, and prints the manual
    resolution: the owner inspects the VM and, under a separate approval,
    deletes it by name (`multipass delete --purge <name>`) or adds the
    marker. The tool never takes either action on its own.
  - Deletion names the exact VMs, requires a typed confirmation listing them,
    and uses per-instance purge (`multipass delete --purge <names>`). Never
    `--all`, never the global `multipass purge`, never an action on any other
    VM, never an automatic stop of another lab's VMs.
- **FR-009 Pinned inputs.** Any missing or mismatched input aborts, with no
  fallback to a floating version or alias. Inputs are checked at three
  points, because some can only be checked inside a VM and a pin checked at
  download time does not prove what ends up running:
  1. **Host closure, before any VM is created:** `cluster/obs-cluster.env`
     has a value for every pin below and no empty value, alias or `latest`;
     version strings and digests match their expected formats; every file
     input fetched on the host (cloud image, the five Kubernetes package
     files, containerd tarball, containerd systemd unit, runc binary, the
     flannel manifest) is present and its SHA-256 matches (amendment A4;
     until T11d the Kubernetes apt key was also one of these files).
     One check covers the whole list, so a pin cannot be skipped by omission.
     Container image pins can only be checked for format here; their content
     is checked when pulled by digest (point 2) and at runtime (point 3).
  2. **Phase closure, inside a VM, before that phase's mutation:** before
     anything is installed, each of the five package files has its pinned
     SHA-256 and its control fields (package, version, architecture) equal
     the pins, and a simulated install of those files shows only the
     packages of the five that are not installed yet, at their pinned
     versions, no other change and no download; the install itself runs with
     downloads disabled; after the install, the installed versions equal the
     pins and the five packages are held (amendment A4, implemented by T11d;
     before T11d the exact package versions were the apt candidates before
     the install). Every
     container image is pulled by
     digest and its digest compared before use: kubeadm images before
     `kubeadm init`, flannel images before the manifest is applied, the
     network-test image before the test pod is created.
  3. **Runtime closure, after provisioning:** the digests actually running
     are read back from the cluster (pod status `imageID` for every container
     in `kube-system`, `kube-flannel` and the network-test pod) and must
     equal the pins. On each node, the installed version of every pinned
     package is read back and must equal its pin. The full installed
     package list is also recorded per node, for reference only: it includes
     Ubuntu dependencies that are not pinned, so it is not compared.
  The provisioning evidence lists every pin with its expected value, its
  observed value, and the closure point that checked it. Effective digests
  and versions come from points 2 and 3, never only from the config file.

  Pins:
  - Ubuntu 24.04 arm64 cloud image: a specific release file, verified by
    SHA-256, launched from that file (not the `24.04` alias);
  - Kubernetes v1.37.2: kubeadm, kubelet, kubectl at exact package versions
    from pkgs.k8s.io, each also pinned by the SHA-256 of its arm64 `.deb`
    file and installed from that file (amendment A4), held; their
    dependencies that come from the same repository and can vary between installs (for example kubernetes-cni)
    are pinned and held too, and installs use `--no-install-recommends`.
    The list is fixed when the pins are written (T10b) from the packages'
    declared dependencies, plus cri-tools, which the lab pins explicitly
    because no package in the v1.37 index declares it (amendment A2,
    2026-12-08). Its version is the only arm64 cri-tools in the Kubernetes
    minor series (1.37.*) that satisfies every declared relation; zero or
    several candidates stop T10b. Every relation between the five pinned
    packages must hold for the pinned versions. Other dependencies come from
    the pinned Ubuntu image's archive and are recorded per node, not pinned;
  - containerd 2.2.1 and runc at exact versions with SHA-256. containerd
    comes from the upstream release tarball for linux/arm64 (decision D2):
    the artefact and its SHA-256 are verified when the pin is written
    (T10b), before it enters `cluster/obs-cluster.env`; runc and the
    systemd unit are pinned alongside it;
  - the CNI plugins come from the pinned `kubernetes-cni` package, except
    the `flannel` binary, which the pinned flannel CNI plugin image
    installs; no other source writes `/opt/cni/bin` (amendment A1,
    2026-12-07). Before the pins are written, T10b proves that the package
    contains every plugin needed by the pinned flannel manifest's
    effective CNI configuration (explicit `delegate.type` and `ipam.type`
    when set, otherwise the defaults of the flannel CNI plugin source at
    the pinned tag) and by containerd (defaults of the containerd source at
    the pinned tag), and that the package does not ship the `flannel`
    binary. T11 repeats the check inside the VM and compares containerd's
    effective CNI directory and loopback mode before the manifest is
    applied. The source reading shows the behaviour of the published code;
    it does not verify the provenance of the binaries in the images;
  - the kernel shipped by the pinned image, kept: unattended-upgrades and
    automatic kernel installation disabled at creation, kernel packages held;
    the kernel must be identical on the three nodes;
  - flannel: a version-controlled manifest, its file SHA-256, every image
    referenced by digest. The version is chosen once from the GitHub
    release API, recorded in its own evidence with the manifest's
    published digest, and then given to T10b, which stops if the published
    digest differs (amendment A3, 2026-12-08);
  - kubeadm control-plane images: pulled before `kubeadm init` and checked
    against pinned digests; a mismatch aborts before init;
  - the image used by the cross-node connectivity and DNS test (AC-001-16),
    pinned by digest. Its version comes from the Kubernetes e2e image
    manifest at the pinned Kubernetes commit and must equal the image's
    `VERSION` file there. Its behaviour (the `/agnhost` entrypoint,
    `connect` exit codes and DNS error class, `netexec --http-port`) is not
    read from source in T10b; it is verified when AC-001-16 runs the image
    (amendment A3, 2026-12-08). If the pinned image does not behave as the
    test expects, the failure appears during the cluster validation, not
    before the pins are written.

  **Amendment A4: package files pinned by SHA-256** (approved by the
  owner on 2026-12-20 with two changes, both included here: compatibility
  between T10d and T11d, and no downloads during the install).

  *Why.* The VMs check the pkgs.k8s.io repository with the pinned key, and
  that key expires on 2026-12-29 01:33:44 UTC. Upstream served the same key
  on 2026-12-20. A rebuild after that date depends on a renewed key, whose
  hash differs from the pin, and on the repository still serving the pinned
  versions. The cluster version is fixed on purpose, so a rebuild needs five
  known files, not a repository.

  *Provenance.* The five hashes come from the `Packages` index of G3a run
  `20261210T214618Z-metadata-b5b74d`: the signature of `InRelease` was
  verified with the pinned key on 2026-12-10, while the key was valid, and
  the index hash equals the one in that signed file. The chain is checked
  again offline, and recorded in `evidence/dev/`, before the hashes enter
  `cluster/obs-cluster.env`. The signing key keeps its pin as part of this
  provenance. From T11d on it is no longer a file input and is not copied to
  the VMs. It is then needed only to resolve new versions, where the resolver
  already refuses an expired key.

  *Pins.* Five new keys, `OBS_PKG_<NAME>_SHA256` (43 to 48 pins). No URL is
  pinned: the index names each file
  `arm64/<name>_<version>_arm64.deb` under `OBS_K8S_APT_REPO`, so the URL
  follows from existing pins. The five keys are added by one reviewed edit
  with its evidence; the resolver and the pin writer carry them from then
  on, so a later resolution cannot omit them.

  *Compatibility between T10d and T11d.* T10d adds the five files to the file
  inputs and removes nothing: `prepare` still copies the signing key and uses
  the repository, so `OBS_K8S_APT_KEY` stays a file input until T11d removes
  it together with the step that uses it. Every commit in between leaves
  `make check` passing. From T10d on, the host closure refuses the real cache
  until the package files have been downloaded (a separate, approved run), so
  no VM can be created or prepared with an incomplete cache.

  *Installation (T11d).*
  - The files are cached and copied like the other file inputs: SHA-256
    checked on the host, and again on the root-owned copy in the VM.
  - `apt-get install` receives the five files in one command, with
    `--no-install-recommends`. On a fresh VM the simulated install
    must list exactly those five packages; on a retry, exactly the ones not
    installed yet. An extra install, an upgrade, a removal or a package that
    would be downloaded stops the step before any change.
  - The real install also runs with downloads disabled (`--no-download`), so
    a difference between the simulation and the install fails instead of
    fetching a package. The simulation alone is not accepted as proof. Tests
    and mutations cover both controls separately: each one must fail when
    only its own control is removed.
  - The VMs do not get the pkgs.k8s.io repository, its key or its
    preferences. Installed versions and holds are checked as before.
  - Signature verification stays enabled for every repository a VM uses:
    `--allow-unauthenticated`, `[trusted=yes]` and equivalent settings are
    not used. The package files are trusted through their pinned SHA-256.

  *Dependencies.* In the index only kubelet declares any: `kubernetes-cni`,
  which is pinned, and `mount`, `util-linux` and `libc6`, which the pinned
  Ubuntu image's manifest lists. The package step therefore should need no
  download inside the VM, and it is not allowed one: a missing dependency
  stops the step and is never fetched.

  *What a rebuild needs.*

  | Situation | Host downloads | Inside the VMs | Result |
  |---|---|---|---|
  | Cache complete | none | container images, pulled by digest | independent of the signing key and of the package repository |
  | Cache missing or incomplete | the missing files, with `make cluster-inputs` (needs approval) | same | works while upstream serves the same files; the SHA-256 is checked, the signing key is not needed |
  | Cache missing, a file gone upstream | not possible | nothing | refused. Restore the cache from a copy, or resolve new versions under a new amendment |
  | No network at all | none | container images cannot be pulled | not supported |

  A missing, linked or corrupted cached file is refused before any VM is
  created, as for every file input; a bad file is not replaced silently.
  The cache is outside git. Keeping a copy of it elsewhere is the owner's
  decision; `LAB_CACHE_DIR` already lets the scripts read one. No private
  package repository is built.

- **FR-010 Bootstrap guard.** Until the three nodes exist, normal mode cannot
  pass (it requires the final node list). Every mutating step of provisioning
  is preceded by `lab_guard_bootstrap <phase>`. If the barrier fails, that
  step makes no write. Every API call before the kubeconfig is published runs
  inside `obs-cp` with `/etc/kubernetes/admin.conf`, never with a host
  kubeconfig or context.

  Checks common to every phase: the target-identity part of FR-003's
  stale-configuration check (`LAB_KUBE_CONTEXT`, `LAB_EXPECTED_NODES` and the
  workload and platform roles equal `cluster/obs-cluster.env`). Bootstrap
  phases neither require nor read `LAB_KUBECONFIG`: the file does not exist
  until post-init publishes it, and no host kubeconfig is used before then.
  The cluster definition parses; the VM inventory is read successfully; every VM
  the phase touches is one of the literal names, Running, owned (FR-008
  marker), and has a private IPv4 address read from `multipass info` at that
  moment.

  | Phase | Mutation it authorises | Additional checks before the mutation |
  |---|---|---|
  | create | `multipass launch` of missing obs VMs | each obs VM is absent or owned; no API exists, none is contacted |
  | prepare | package install, kernel policy, sysctls on one VM | that VM's identity; the pins this phase uses are resolved (FR-009) |
  | init | `kubeadm init` on obs-cp | obs-cp has no `/etc/kubernetes/admin.conf` and no static pod manifests (if present, the state is partial and init is not run); the init configuration's advertise address and certificate SANs equal obs-cp's current IP; kubeadm image digests equal the pins |
  | post-init (CNI, join, publish) | apply the CNI manifest; join a worker; publish the kubeconfig | inside obs-cp: the `server` in admin.conf is `https://<obs-cp IP>:6443`; the CA in admin.conf equals `/etc/kubernetes/pki/ca.crt` (SHA-256 compared); `/readyz` answers with TLS verified against that CA; the cluster identity recorded at init (the UID of the `kube-system` namespace, kept in host state outside git, never printed) is unchanged; the registered node set is exactly the set expected for the phase (`obs-cp`, then `obs-cp obs-w1`, then all three). For a join: the worker has no `/etc/kubernetes/kubelet.conf`; the join token is created inside obs-cp, passed to the worker on stdin and never printed |
  | delete | `multipass delete --purge <names>` of the named obs VMs | the names are literal obs names, given once each; every named VM is owned (FR-008 marker) and has a private IPv4; the exact typed confirmation listing the names was given; after the confirmation and immediately before the delete, the inventory is read again and every target is re-checked. Pins and cached file inputs are not required, so a partial installation can be removed |

  Once the three nodes are joined and the kubeconfig is published, normal
  mode applies to everything, provisioning included, with one exception:
  `delete-own` always uses the `delete` barrier, also on a complete, healthy
  cluster. Deleting VMs depends on proven VM ownership, not on a working
  Kubernetes API, and must not depend on the kubeconfig.
- **FR-011 Kubeconfig.** The admin kubeconfig is published to a dedicated file
  (default `~/.kube/obs-lab.yaml`) with context `obs-lab`:
  - written to a temporary file in the target directory with mode 0600, then
    moved into place atomically;
  - refused if the target is a symlink, not a regular file, not owned by the
    user, or not a file this tool wrote earlier;
  - the API endpoint must be obs-cp's current IP, private, and reached with
    normal TLS verification against the cluster CA (no insecure flag);
  - `~/.kube/config` is never read for writing, never edited and never merged
    into. Keys, certificates and tokens never appear in output or evidence.
  - Not merging is deliberate: k8s-break-fix-lab scripts act on the current
    context and allow overriding it, so a merged `obs-lab` context would be
    reachable from them.
- **FR-012 Idempotency and partial failure.** A lock (an atomically created
  directory) serialises provisioning runs; a leftover lock is reported and
  never removed automatically. Each phase classifies the state as healthy,
  partial-and-owned, or foreign. Healthy: no change. Partial and owned: resume
  from the failed phase, or stop and name the approved cleanup needed.
  Foreign: refuse. A repeated run on a healthy cluster makes no change.
- **FR-013 doctor and guard hardening.** When a cluster check is requested, a
  missing `lab.env` is a failure. A failed readiness query is an error, not
  "all nodes Ready". Architecture and cgroup v2 are checks that can fail.
  `lab.env` gains `LAB_KUBECONFIG`, used by the guard's local reads and by
  `labctl`.

## Non-functional requirements

- Local execution only, no paid resources. ARM64 (Apple Silicon) compatible.
- Idempotent setup. Read-only checks never modify the cluster.
- Cluster-specific values (context, node names, kubeconfig path) live in
  `lab.env` (git-ignored). Pinned versions, digests and VM sizes live in
  `cluster/obs-cluster.env` (version controlled, no secrets).
- During measurements other Multipass VMs on the host should be stopped by
  the owner; scripts never stop them.

## Out of scope

Snapshots and restore (deferred), high availability, a CNI other than
flannel, editing or merging `~/.kube/config`, stopping or changing VMs of
other labs, any query or change to the old `multipass-lab` cluster (including
removing the `lab.io/pool` labels T6 left on node01 and node02), Loki, Tempo,
Alertmanager rules, any chaos framework or operator, cloud deployment.

## Decisions (owner, 2026-12-06)

Sizes are the starting budget of the new baseline. The old cluster's VM
sizes are unknown: only the memory capacity Kubernetes reported is recorded
(node01 2002120Ki, controlplane 3027180Ki; see "Old cluster"), and capacity
does not prove the size requested when the VMs were created.

- **D1 obs-w1: 2 vCPU, 3G.** Same vCPU count as node01's recorded capacity.
  The memory is a budget for the new baseline, not a replica of node01.
  AC-002-3 measures CPU time on the host, outside any pod, so memory is not
  expected to change it; that expectation is an assumption, not a
  measurement.
- **D2 containerd: upstream release tarball of containerd 2.2.1** for
  linux/arm64, after verifying the arm64 artefact and its SHA-256 before the
  pin is written (T10b). runc and the upstream systemd unit are pinned with
  it (the CNI plugins come from the `kubernetes-cni` package, amendment A1).
  If the arm64 artefact or its checksum cannot be verified, T10b stops and
  the owner decides; the version or the origin is not changed silently.
- **D3 obs-cp and obs-w2: 4G each.** Budgets. T13 verifies the memory
  actually assigned to each VM, and T7 whether obs-w2's is enough for
  monitoring.
