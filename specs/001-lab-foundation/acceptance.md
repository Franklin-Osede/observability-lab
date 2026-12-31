# SPEC-001 — Acceptance

Status: `PASS` verified with evidence · `FAIL` · `PENDING` not executed yet · `TBC` threshold to calibrate.

Environment of each result: **old** = cluster `multipass-lab` (controlplane,
node01, node02; belongs to k8s-break-fix-lab), **obs** = dedicated cluster
`obs-lab` (obs-cp, obs-w1, obs-w2), **local** = no cluster. Results on the
old cluster are kept as recorded; they are not re-labelled as obs results.

## Foundation (unchanged criteria)

| ID | Criterion | Verification | Status |
|---|---|---|---|
| AC-001-1 | `make doctor` reports every required tool and fails if one is missing | Run on a machine without `kubectl`: `[FAIL] kubectl not found`, exit 1 | PASS (local, dev container, 2026-12-05) |
| AC-001-2 | `make doctor` checks the lab cluster read-only (nodes Ready, roles exist and differ, arch, cgroup v2) | `make doctor` on the Mac with `lab.env` | PASS (old, 2026-12-05, [evidence](../../evidence/lab/2026-12-05-spec-001-readonly-checks.txt)). obs: PENDING (AC-001-17) |
| AC-001-3 | The guard refuses: no `lab.env`, missing vars, unknown context, public API server, non-allowed hostname, cloud providerID, extra/missing node, node list failure | `make test-guard` (17 cases incl. AC-001-4; 63 after T9) | PASS (local, dev container, 2026-12-05). Re-run after T9: PASS (local, macOS, 2026-12-06, [evidence](../../evidence/dev/2026-12-06-spec-001-t9-local-checks-2.txt)) |
| AC-001-4 | The guard is read-only and pins `--context` on cluster calls | `make test-guard` (call log assertions) | PASS (local, dev container, 2026-12-05); extended by AC-001-9 (PASS, 2026-12-06) |
| AC-001-5 | The guard accepts the real lab cluster | `make guard` on the Mac with `lab.env` | PASS (old, 2026-12-05, [evidence](../../evidence/lab/2026-12-05-spec-001-readonly-checks.txt)). obs: PENDING (AC-001-17) |
| AC-001-6 | All scripts pass shellcheck | `make lint` (shellcheck 0.11.0) | PASS (local, dev container, 2026-12-05). After T9: PASS (local, macOS, 2026-12-06, [evidence](../../evidence/dev/2026-12-06-spec-001-t9-local-checks-2.txt)). After T10a: PASS (local, macOS, fake tools, 2026-12-06, f354ebd, [evidence](../../evidence/dev/2026-12-06-spec-001-t10a-local-checks.txt)); re-run after T11–T12 |
| AC-001-7 | Prometheus and Grafana run only on the platform node and scrape the workload | `kubectl get pods -o wide`, Prometheus `/api/v1/targets` | PENDING (T7, obs) |
| AC-001-8 | No dashboard or label visible in Grafana names the faulted node or the fault | Review of dashboards JSON | PENDING (T7, obs) |

## Dedicated cluster (new criteria, amendment of 2026-12-06)

Local criteria are verified with fake tools in `make check`. Each local
criterion is also mutation-tested: disabling the check it covers makes at
least one test fail, recorded as a mutation → failing test table.

| ID | Criterion | Verification | Status |
|---|---|---|---|
| AC-001-9 | Guard and `labctl` pin `--kubeconfig "$LAB_KUBECONFIG"` and `--context` on every call, including the guard's local kubeconfig reads. Before any kubectl or multipass call, normal mode refuses a `lab.env` that does not match `cluster/obs-cluster.env`: (a) the complete old configuration (`multipass-lab`, `controlplane node01 node02`) with a kubeconfig that contains a working `multipass-lab` context; (b) obs context with the old node list; (c) old context with the obs node list; (d) `LAB_KUBECONFIG` unset, missing, or not a regular file. Each case: refused, zero kubectl and multipass calls, and `make label-nodes` makes no call either | `make test-guard`, `make test-label-nodes` (call log); also `make test-load-image`, `make test-deploy-workload`, `make test-doctor`. Mutation tests: `make test-mutation-t9` | PASS (local, macOS, 2026-12-06, [evidence](../../evidence/dev/2026-12-06-spec-001-t9-local-checks-2.txt)). Re-run after the T9 mutation-suite fix: PASS (local, macOS, 2026-12-13, 67af57d, 46/46 mutations killed, [evidence](../../evidence/dev/2026-12-13-spec-001-t9-local-checks-3.txt)) |
| AC-001-10 | doctor fails (exit 1) on: missing `lab.env` when a cluster check is requested, a failed readiness query, arch not arm64, workload node not cgroup v2 | `make test-doctor` (fake kubectl, multipass). Mutation tests: `make test-mutation-t9` | PASS (local, macOS, 2026-12-06, [evidence](../../evidence/dev/2026-12-06-spec-001-t9-local-checks-2.txt)). Re-run after the T9 mutation-suite fix: PASS (local, macOS, 2026-12-13, 67af57d, 46/46 mutations killed, [evidence](../../evidence/dev/2026-12-13-spec-001-t9-local-checks-3.txt)) |
| AC-001-11 | Ownership boundary: provisioning never calls multipass on a VM outside `obs-cp obs-w1 obs-w2`; a failed inventory is a failure, not "absent"; a same-name VM without the installation marker is refused; delete requires the exact typed confirmation and uses per-instance purge; no `--all`, no global `purge`, no `stop` of other VMs. Launch succeeded but marker missing (fake launch creates the VM, cloud-init fails): the run fails naming that VM; a retry refuses adoption and deletion, makes zero mutating calls, names the blocking VM, reports whether an intent entry exists, and prints the manual resolution | Stateful fake multipass with argument log (`make test-vms`); mutation tests `make test-mutation-t10a` | PASS (local, macOS, fake tools, 2026-12-06, f354ebd, [evidence](../../evidence/dev/2026-12-06-spec-001-t10a-local-checks.txt)). Real multipass inventory and cloud-init behaviour: PENDING (T13) |
| AC-001-12 | Pin closure is complete and effective. Host closure: removing, emptying or aliasing any single pin in `cluster/obs-cluster.env`, or corrupting any single file input, aborts before the first `multipass launch` (one test per pin, generated from the pin list so a new pin cannot be left untested). Phase closure: an apt candidate different from the pin aborts before any install; a kubeadm image digest mismatch aborts before `kubeadm init`; a flannel image digest mismatch aborts before the manifest is applied. Phase closure also covers: pinned dependencies (an apt candidate or installed version of cri-tools or kubernetes-cni different from the pin aborts), and the network-test image (digest mismatch aborts before the test pod is created). Runtime closure: a running container whose `imageID` differs from its pin, or an installed version of a pinned package different from its pin, makes the provisioning result FAIL. Unpinned Ubuntu dependencies are not compared. Effective use: the image is launched from the pinned file; install commands name the exact versions and hold them; every image is pulled by digest. The per-pin generated tests cover input validation only; effective values are shown by AC-001-16 | Fake tools with argument log (asserts the commands run, not the config text) | Host closure with fixture pins: PASS (local, macOS, fake tools, 2026-12-06, f354ebd, [evidence](../../evidence/dev/2026-12-06-spec-001-t10a-local-checks.txt)). Host closure on the real pins: PASS (local, macOS, offline with network stubs, none called, 2026-12-13, afd353e, [evidence](../../evidence/dev/2026-12-13-spec-001-t10c-host-closure.txt)). Phase closure for apt (candidates of the five pinned packages, cri-tools and kubernetes-cni included, checked before any install; the install names the exact versions and holds them): PASS (local, macOS, fake tools, 2026-12-18, 5f7b652, [evidence](../../evidence/dev/2026-12-18-spec-001-t11a-prepare-local-checks-2.txt)); that code was replaced by T11d, whose result for the A4 cases is in the A4 section below. Phase closure for images: PENDING (T11b, T11c). Runtime closure: PENDING (T13) |
| AC-001-13 | Bootstrap guard: every mutating step is preceded by `lab_guard_bootstrap <phase>` and a barrier failure means zero writes for that step. Cases, each asserting zero mutating calls after the failure: VM not owned or not Running; IP not private; init with admin.conf or static manifests already present; SANs or advertise address different from obs-cp's IP; admin.conf `server` pointing to an unexpected endpoint; admin.conf CA different from `pki/ca.crt`; `/readyz` failing TLS verification; `kube-system` UID different from the one recorded at init; registered node set different from the phase's expected set; worker already has kubelet.conf; for `delete`: a name that is not a literal obs name or is given twice, a target not owned, an IP not private, a missing or different typed confirmation, a target that changed after the confirmation. `create` and `delete` pass target identity without a kubeconfig file, and a break-fix `lab.env` makes zero multipass calls in every phase; `delete` works without pins or cached file inputs. Pre-kubeconfig API calls run only inside obs-cp with admin.conf; no host kubeconfig or context is used before publication; the join token never appears in output | Fake multipass and API doubles | `create`, `delete`: PASS (local, macOS, fake tools, 2026-12-06, f354ebd, [evidence](../../evidence/dev/2026-12-06-spec-001-t10a-local-checks.txt)). `prepare`: PASS (local, macOS, fake tools, 2026-12-18, 5f7b652, [evidence](../../evidence/dev/2026-12-18-spec-001-t11a-prepare-local-checks-2.txt)). `init`, `post-init`: PENDING (T11b, T11c) |
| AC-001-14 | Kubeconfig publication: mode 0600, atomic move, refused for a symlink or foreign target, TLS verified (no insecure flag), no key or token in output; `~/.kube/config` never written | Local tests; lab check in AC-001-16 | PENDING (T11, local) |
| AC-001-15 | Idempotency and partial failure: a concurrent run is refused by the lock; a failure after each phase is followed by a retry that resumes or names the cleanup; a repeated run on a healthy state makes zero mutating calls | Fake tools | Lock, create retry and repeat, delete: PASS (local, macOS, fake tools, 2026-12-06, f354ebd, [evidence](../../evidence/dev/2026-12-06-spec-001-t10a-local-checks.txt)). Prepare retry and repeat: PASS (local, macOS, fake tools, 2026-12-18, 5f7b652, [evidence](../../evidence/dev/2026-12-18-spec-001-t11a-prepare-local-checks-2.txt)). Init and post-init: PENDING (T11b, T11c) |
| AC-001-16 | Provisioning on the lab: evidence file records date, revision, pinned inputs, commands and exit codes; VM inventory before and after (three obs VMs with effective CPU, memory, disk; every other VM unchanged); three nodes Ready, arm64, capacity and allocatable; kernel identical on the three nodes and equal to the pinned image's; kubelet, kubeadm, containerd, runc versions equal to the pins; cgroup v2 on obs-w1; CNI Ready; the effective digest of every running container in `kube-system`, `kube-flannel` and the network-test pod, read from pod status `imageID`, equal to its pin; the installed version of every pinned package, per node, equal to its pin; the full installed package list per node, recorded for reference and not compared (it includes unpinned Ubuntu dependencies); pod CIDR; a bounded cross-node pod connectivity and DNS check using temporary resources from the pinned test image, removed and verified gone. The test's own results are read from pod status, never from `kubectl exec`: every check runs as a separate Pod with `restartPolicy: Never` and `activeDeadlineSeconds`, its result is the container's `state.terminated.exitCode` and its logs (`kubectl logs`, stdout and stderr), and the exit code of every kubectl call is recorded separately, so a kubectl failure is a FAIL of the procedure, never a test result. Checks: (1) server Pod on obs-w1 running `/agnhost netexec --http-port=8080`, with a TCP readiness probe on 8080, behind a ClusterIP Service; (2) client Pods on obs-w2; the assigned node is read from `spec.nodeName` (server `obs-w1`, every client `obs-w2`), the pod IP from `status.podIP` (inside `OBS_POD_CIDR`): `/agnhost connect <server pod IP>:8080 --timeout=5s` exits 0 with empty logs; `curl -fsS --max-time 5 http://<service>.<namespace>.svc.cluster.local:8080/hostname` exits 0 and prints the server Pod's name (netexec answers on the requested port, through cluster DNS, across nodes); `/agnhost connect <server pod IP>:8081 --timeout=5s` against a TCP port with no listener exits 1 with logs starting `REFUSED`; `/agnhost connect does-not-exist.invalid:80 --timeout=5s` exits 1 with logs starting `DNS:`; (3) every test container uses the `/agnhost` entrypoint of the image (only `args` set, except the `curl` check, which sets `command`), and its `imageID` equals the pinned digest; (4) the whole check has a deadline (pods 60 s, waits 90 s each, total 5 min); (5) cleanup deletes the temporary namespace and then requires it to be NotFound within 120 s; a leftover is a FAIL. These runtime results are the only check of the image's behaviour (amendment A3, 2026-12-08). The port 8081 check uses TCP; netexec's UDP listener default is also 8081 and does not answer TCP; kubeconfig mode 0600, TLS verified, `~/.kube/config` unchanged (checksum compared, not printed); no credentials in the evidence | `make cluster-up` through the evidence wrapper | PENDING (T13, obs) |
| AC-001-17 | `make guard` and `make doctor` pass against `obs-lab` | Run after provisioning; included in the AC-001-16 evidence. Also `make doctor-lab` (same checks, but a missing `lab.env` fails instead of skipping), to show the cluster checks ran | PENDING (T13, obs) |
| AC-001-18 | A repeated `make cluster-up` on the healthy cluster makes no change | Second run, separate evidence file; the command log shows no mutating call | PENDING (T13, obs) |
| AC-001-19 | Node roles on obs-lab: obs-w1 `lab.io/pool=workload`, obs-w2 `lab.io/pool=platform` | `make label-nodes`, evidence file | PENDING (T14, obs) |

### Creating named VMs (T13a prerequisite, approved 2026-12-31)

`vms.sh create VM...` launches only the named VMs. AC-001-11, AC-001-13 and
AC-001-15 apply to it unchanged:

| Case | Required result |
|---|---|
| Names given | Only those are launched, in the fixed order; without names nothing changes |
| A name that is not an obs VM, is empty, or is given twice | Refused, zero multipass calls, no state directory created |
| Another obs VM is foreign, unmarked, stopped or unhealthy | Refused, nothing launched: all three are classified in every run |
| The named VM exists, owned and healthy | Zero mutating calls |

Status: PASS (local, macOS, fake tools, 2026-12-31, [evidence](../../evidence/dev/2026-12-31-spec-001-t13a-local-checks.txt)). On real VMs: PENDING.

Review on 2026-12-31, AC-001-11, AC-001-13 and AC-001-15 (local portions
only) **PASS** with fake tools. The [review evidence](../../evidence/dev/2026-12-31-spec-001-t13a-engineering-review.txt)
covers grouped names, ambiguous inventory, missing ownership, interrupted
prepare, incomplete evidence and second-run changes. Real T13a is PENDING
and requires separate approval. It cannot satisfy AC-001-16 to AC-001-18.

The review found one more defect, in the interruption fix itself: a client
that read the terminal suspended the run for ever. Fixed at 607379e with a
regression test, and mutations for every review fix; local checks **PASS**
with fake tools ([evidence](../../evidence/dev/2026-12-31-spec-001-t13a-terminal-input-local-checks.txt)).

### Amendment A4 (approved 2026-12-20): effect on AC-001-12

The owner approved this change on 2026-12-20. AC-001-12 keeps its text and
status until T11d implements the VM side (done with fake tools on 2026-12-21). Its apt clauses
("an apt candidate different from the pin aborts before any install", also
for cri-tools and kubernetes-cni) assume a repository inside the VM, which A4
removes. They are replaced by the cases below. This is not a weaker check:
the version is still compared before any install, and the content of each
file, its architecture and the complete set of changes are compared too. The
other clauses (one test per pin, holds, installed versions, images, runtime
closure) do not change.

| Case | Required result |
|---|---|
| A pin `OBS_PKG_<NAME>_SHA256` missing, empty or malformed; a cached `.deb` missing, a link, or with another SHA-256 (one test per file) | Host closure refuses; zero multipass calls |
| The root-owned copy in the VM has another SHA-256 | Refused before apt runs |
| Package, version or architecture in a file's control fields differs from the pin | Refused before the simulated install |
| The simulated install omits one of the five that is not installed yet, shows another version, or adds, upgrades or removes any other package | Refused before the install |
| The simulated install would download a package | Refused before the install |
| The download check lists a local file that is not one of the five submitted files, including one of the same name in another directory (added 2026-12-30, final review F2) | Refused before the install; the real install is not run |
| The download check prints a line that is not a well-formed record of a submitted file (indented, malformed, any other text), also after five valid records, or exits nonzero after valid output (added 2026-12-30, review of 2bf5bb0) | Refused before the install; the real install is not run. Empty output, or a warning on stderr only, is accepted; the warning is shown |
| A download check record whose name holds whitespace of any kind (a tab), or records that cannot be read to the end (added 2026-12-31, review of 5ca52f5) | Refused, or stopped with an error, before the install; the real install is not run. A read error is never taken as the end of the records |
| The simulated install configures a package outside the install, or one at another version (added 2026-12-22, review F3) | Refused before the install |
| apt's archive directory holds an archive of the same name and size as a checked file, with other content (added 2026-12-22, review F1) | The checked file is the one installed: each attempt uses a new, empty archive directory for the simulation, the download check and the install |
| `dpkg --audit`, `dpkg-query` or `apt-mark showhold` fails (added 2026-12-22, review F4) | The step stops with an error before any install; the failure is never read as "nothing unfinished" or "not installed" |
| An install fetched a package despite disabled downloads, then the step is repeated (added 2026-12-22, review F5) | FAIL, nothing held; every retry refuses the VM as foreign (the fetch stays in the install log) |
| An acquisition line in any install log from a source other than a submitted file (http, `mirror+https`, another local path), including an older log followed by a clean one (added 2026-12-24, review SF2) | Foreign; acquisition lines for the submitted files are not a fetch |
| An install log that cannot be read (added 2026-12-24, review SF2); the log directory cannot be listed or searched, or a log's name gives no time (added 2026-12-29, third review) | The step stops with an error, state unknown; never read as "no fetch" or "no logs" |
| A package is installed at its pin, but no install log of this lab records its install (added 2026-12-22, review F2; tightened 2026-12-24, review SF1) | Refused as foreign; a retry that only sets holds says that nothing was installed in that run |
| A package at its pin whose log holds only the submission (the attempt failed or was interrupted before apt returned), a submission or installed record with a missing or other SHA-256, an installed record without a matching submission, or one for a package installed before that attempt (added 2026-12-24, review SF1) | Refused as foreign, nothing held |
| A package installed by this lab, then removed, then missing in a later attempt that was cut off before its installed record (added 2026-12-29, third review) | Refused as foreign, nothing held: the latest log that found the package missing decides, not an older installed record. If that later attempt recorded the install, the package is this lab's |
| The clock is behind the newest install log (added 2026-12-29, third review) | The step stops before the install: the order of the logs would no longer be known |
| P8: dpkg still knows a removed package whose configuration files remain (added 2026-12-30, final review F3) | Not listed under installed packages |
| P8: `dpkg-query` or `apt-mark showhold` fails (added 2026-12-24, review SF3) | P8 fails and the run stops; a package is reported absent only when `dpkg-query` does not know it |
| The simulation is clean but the real install needs a download | The install runs with downloads disabled and fails; nothing is fetched, the step is not reported as done |
| The option that disables downloads is missing from the real install | Test fails (checked in the argument log; recorded as a mutation) |
| Install interrupted, then repeated | Resumes or names the cleanup, as AC-001-15 requires. Since review SF1 (2026-12-24): an apt failure after which the log records what was installed resumes; an interruption before those records were written names the cleanup (the packages cannot be claimed). AC-001-15 allows both outcomes, so its text does not change |
| Installed version or hold differs after the install | FAIL |
| `make cluster-inputs` with an empty cache | The five files are fetched from `OBS_K8S_APT_REPO` and checked by SHA-256; another redirect host stops the download. From T11d on, the signing key is not requested |
| Any command that disables signature verification, or (from T11d) pkgs.k8s.io configured in a VM | Test fails (checked in the argument log and the fake root) |

On the real VMs (T13) the evidence also records that the package step
downloaded nothing.

Status on 2026-12-20, after T10d (host side), and on 2026-12-21, after T11d (VM side, fake tools). AC-001-12 keeps its recorded
results, each for the code and pins it names: its host closure PASS on the
real pins (2026-12-13) covers the 43 pins of that date. The result for the 48
pins is in the table.

| Part of A4 | Status |
|---|---|
| Host closure: pin missing, empty or malformed; file missing, linked or with another SHA-256 | Verified with fixtures ([evidence](../../evidence/dev/2026-12-20-spec-001-t10d-local-checks.txt)) |
| `make cluster-inputs` from an empty cache: the five URLs, SHA-256 check, redirect hosts | Verified with a fake `curl` only (same evidence) |
| The five real package files downloaded, and the host closure passing on the real cache | PASS (2026-12-20, macOS, b382b92): SHA-256, package, version and architecture of each file equal the pins; `host-closure: OK (48 pins, 10 file inputs, flannel manifest)`, exit 0 ([evidence](../../evidence/dev/2026-12-20-spec-001-a4-package-download.txt)). The other five inputs were already cached |
| A real rebuild starting from an empty cache | PENDING |
| Every case inside a VM: root-owned copy, control fields, simulated install, install with downloads disabled, retry, versions and holds | Verified with fake tools (2026-12-21, macOS, ba040a7): one test per case of the table above, mutations D1-D19 and S13-S15 killed ([evidence](../../evidence/dev/2026-12-21-spec-001-t11d-local-checks.txt)). On real VMs: PENDING (T13) |
| The cases added by the review of 2026-12-22 (F1-F5): archive directory, configuration lines, failing package tools, fetch on retry, packages not installed by this lab | Verified with fake tools only (2026-12-23, macOS): [evidence](../../evidence/dev/2026-12-23-spec-001-t11d-review-fixes-local-checks.txt). The fake apt's archive reuse and line formats are modeled on apt 2.8.3's source, not on a real apt run. On real VMs: PENDING (T13) |
| The cases added by the review of 2026-12-24 (SF1-SF5): ownership from complete install records, fetch scan of every log with read errors as unknown, P8 tool failures, P8 inventory rows | Verified with fake tools only (2026-12-27, macOS): [evidence](../../evidence/dev/2026-12-27-spec-001-t11d-second-review-fixes-local-checks.txt). The `Get:` text of a local install and the C-locale output are modeled, not seen on real apt. On real VMs: PENDING (T13) |
| The cases added by the third review (2026-12-29): a reinstall cut off after an older install record, order of the logs and a clock behind the newest one, a log directory that cannot be listed, all six P8 inventory rows | Verified with fake tools only (2026-12-30, macOS, 86530d1): [evidence](../../evidence/dev/2026-12-30-spec-001-t11d-third-review-fixes-local-checks.txt). On real VMs: PENDING (T13) |
| The cases added by the final review (2026-12-30): a local file that was not submitted in the download check, a removed package in the P8 inventory | Verified with fake tools only (2026-12-30, macOS, 9f40218): [evidence](../../evidence/dev/2026-12-30-spec-001-t11d-followup-local-checks.txt). On real VMs: PENDING (T13) |
| The case added by the review of 2bf5bb0 (2026-12-30): download check output that is not a record of a submitted file, or a failing check after valid output | Verified with fake tools only (2026-12-30, macOS, 7293902): [evidence](../../evidence/dev/2026-12-30-spec-001-t11d-download-check-local-checks.txt). On real VMs: PENDING (T13) |
| The case added by the review of 5ca52f5 (2026-12-31): whitespace in a record's name, records that cannot be read to the end | Verified with fake tools only (2026-12-31, macOS): [evidence](../../evidence/dev/2026-12-31-spec-001-t13a-local-checks.txt). On real VMs: PENDING (T13) |
| From T11d: the signing key not requested by `make cluster-inputs`; no pkgs.k8s.io source, key or preferences in a VM; none of the four searched options that disable signature verification | Verified with fake tools (same evidence): `fetch-inputs.sh` refuses `OBS_K8S_APT_KEY` and does not request it by default; the fake VM roots have no `/etc/apt` entries from prepare and no pkgs.k8s.io source; none of the four options (`--allow-unauthenticated`, `trusted=yes`, `AllowUnauthenticated`, `allow-insecure`) in the argument logs or, since 2026-12-24, in any file of the fake VM roots. This covers the criterion only in part: the list is finite, and another way of disabling verification (for example `Acquire::AllowInsecureRepositories=true`) would not be detected |

In the AC-001-16 evidence, results simulated with fakes and results executed
on the lab are listed separately. Divergences from the old cluster's recorded
values (spec.md, "Old cluster") are listed, not explained, unless evidence
explains them.

AC-001-3 and AC-001-11 map to the project-level criterion **AC-009** (no
injection outside the lab).
