# SPEC-001 — Tasks

Plan: everything that can be built without touching a cluster comes first.
Tasks that create VMs or modify a cluster require explicit approval from the
project owner before each run.

| # | Task | Commit | Status |
|---|---|---|---|
| T1 | Base `Makefile` with `help`, `check`, `lint` | spec-001 | Done |
| T2 | `lab.env.example` with context, expected nodes and node roles | spec-001 | Done |
| T3 | `scripts/lib/guard.sh` + `scripts/guard.sh` (FR-003), read-only | spec-001 | Done |
| T4 | `scripts/doctor.sh` / `make doctor` (FR-001, FR-002, FR-004 checks) | spec-001 | Done |
| T5 | `tests/guard_test.sh`: safety tests with a fake `kubectl` | spec-001 | Done |
| T6 | Label nodes `lab.io/pool` (FR-004, FR-006) — modifies cluster: `scripts/label-nodes.sh`, `make label-nodes`, `tests/label_nodes_test.sh` | spec-001 | Done on the old cluster (`multipass-lab`): applied and verified 2026-12-05 from `1392ce6` ([evidence](../../evidence/lab/2026-12-05-spec-001-t6-label-nodes.txt)). Re-run on obs-lab is T14 |
| T7 | kube-prometheus-stack values + install target on the platform node (FR-005) — modifies cluster | — | Pending; runs on obs-lab (obs-w2) after T14. Its scrape check (AC-001-7) also needs the workload deployed on obs-w1 (SPEC-002 T8), see "Before the first scenario" |
| T8 | Amendment: dedicated cluster `obs-lab` as a new baseline (this change to spec, tasks, acceptance) | spec-001 | Applied 2026-12-06 with owner approval |
| T9 | Guard and doctor hardening (FR-003, FR-013): `LAB_KUBECONFIG` in `lab.env.example`, guard and `labctl` pin it; creates a minimal `cluster/obs-cluster.env` with the target definition only (context `obs-lab`, the three VM and node names, their roles) and its parser (data only, never sourced); normal mode checks `lab.env` against it before any call (stale configuration refused); doctor failures instead of prints; extended `tests/guard_test.sh`, new `tests/doctor_test.sh` and `make test-doctor` in `make check` | spec-001 | Done (local, fakes): `make check` and 46 mutations killed, 2026-12-06 ([evidence](../../evidence/dev/2026-12-06-spec-001-t9-local-checks-2.txt)). After T10a changed guard.sh and cluster-def.sh, mutations G5, C2 and C5 no longer applied; their patterns were updated (67af57d) and the suite killed 46/46 again from a clean tree on 2026-12-13 ([evidence](../../evidence/dev/2026-12-13-spec-001-t9-local-checks-3.txt)) |
| T10a | Code and fake-tool tests, no network, no VMs. `cluster/obs-cluster.env` gains the VM sizes (FR-007); the T9 parser validates every key by type, with the pin list (FR-009) fixed in code and used to generate one test per pin (fixture values); host closure; `scripts/cluster/fetch-inputs.sh` (downloads into a git-ignored cache, verifies SHA-256, follows redirects only to allowlisted hosts, never edits pins); `lab_guard_bootstrap` with the checks common to every phase and the `create` and `delete` phases (FR-010); `scripts/cluster/vms.sh` create / status / delete-own (FR-008, FR-012); stateful fake-multipass and fake-curl tests; mutation tests | spec-001 | Done (local, fake tools): `make check` passed and 72 of 72 mutations killed at f354ebd, 2026-12-06 ([evidence](../../evidence/dev/2026-12-06-spec-001-t10a-local-checks.txt)). Not run against multipass or the network |
| T10b | Write the real pins: approved downloads only; verify the GPG signature of Ubuntu's `SHA256SUMS` by the pinned Ubuntu key, and the cloud image and its `.manifest` against that signed list; verify `InRelease` of pkgs.k8s.io by the recorded repository key, and the package index and the `kubernetes-cni` package against it; verify each other file input against its published upstream checksum; record the trust basis of the two inputs that have no published checksum: the Kubernetes apt key (trust on first use over HTTPS, then pinned by SHA-256) and the containerd systemd unit (content at a commit pinned over HTTPS, hash recorded on first use); prove the CNI plugin coverage (FR-009) before any pin is written; resolve the image digests (pull reference and linux/arm64 manifest) and the exact package versions, including the pinned dependencies; record every value, its source and the redirect hops seen in `evidence/dev/`. Code change (amendment A1, 2026-12-07): `OBS_CNI_PLUGINS_VERSION`, `_URL`, `_SHA256` leave the pin list (46 to 43 pins) and `OBS_CNI_PLUGINS` leaves the file inputs; the generated per-pin tests follow the list. Amendment A2 (2026-12-08): no package in the v1.37 index declares cri-tools, so the lab pins it explicitly as the only arm64 version in the Kubernetes minor series (1.37.*) that satisfies every declared relation; zero or several candidates stop R9 (FR-009). Amendment A3 (2026-12-08): R24b-R25b leave T10b; agnhost behaviour is verified at runtime in AC-001-16 (pod exit codes and logs, not kubectl exec); R27-R29b and the CNI coverage stay; the flannel version is chosen by one approved observation and its manifest digest is compared in R26. Plan: `bin/handoff/2026-12-07-t10b-plan-v7.md` (git-ignored) | — | Done (2026-12-13): amendment A1 approved 2026-12-07; code and fake-tool tests (G2) done on branch spec-001-a1-cni after three Codex reviews: `make check` passed, 108 of 108 T10b and 72 of 72 T10a mutations killed, 2026-12-07 ([evidence](../../evidence/dev/2026-12-07-spec-001-t10b-g2-local-checks-3.txt)); GnuPG installed 2026-12-07 (G1: gnupg 2.5.24 with Homebrew, [evidence](../../evidence/dev/2026-12-07-spec-001-t10b-g1-gnupg.txt)). G3a run 1 (2026-12-07) reached R8 and failed, no `run.ok` ([evidence](../../evidence/dev/2026-12-07-spec-001-t10b-metadata.txt)); R7 fix tested locally, `make check` passed and 117 of 117 T10b mutations killed ([evidence](../../evidence/dev/2026-12-07-spec-001-t10b-gpgv-local-checks.txt)). G3a run 2 (2026-12-08) passed R1-R8 and stopped at R9: two cri-tools versions and no declared dependency to choose between them, no `run.ok` ([evidence](../../evidence/dev/2026-12-08-spec-001-t10b-metadata.txt)); amendment A2 rule implemented and tested with fake tools ([evidence](../../evidence/dev/2026-12-08-spec-001-t10b-cri-local-checks.txt)). G3a run 3 (2026-12-08) passed R1-R22 and stopped at R23 (agnhost `2.66.1`, the pattern accepted only `X.Y`), no `run.ok` ([evidence](../../evidence/dev/2026-12-08-spec-001-t10b-metadata-2.txt)); R23 fix tested with fake tools ([evidence](../../evidence/dev/2026-12-08-spec-001-t10b-agnhost-local-checks.txt)). G3a run 4 (2026-12-08) passed R1-R24b and stopped at R24c (the Dockerfile adds agnhost with `ADD agnhost agnhost`, the pattern required `COPY agnhost /agnhost`), no `run.ok` ([evidence](../../evidence/dev/2026-12-08-spec-001-t10b-metadata-3.txt)); R24c final-stage fix tested with fake tools ([evidence](../../evidence/dev/2026-12-08-spec-001-t10b-dockerfile-local-checks.txt), [evidence](../../evidence/dev/2026-12-08-spec-001-t10b-dockerfile-local-checks-2.txt)). G3a run 5 (2026-12-08) passed R1-R24c and stopped at R25a (`connect.go` prints `DNS: %v` once per protocol, the pattern required the literal `"DNS"` once), no `run.ok` ([evidence](../../evidence/dev/2026-12-08-spec-001-t10b-metadata-4.txt)). Amendment A3 applied and tested with fake tools ([evidence](../../evidence/dev/2026-12-09-spec-001-t10b-a3-local-checks.txt)); flannel `v0.28.11` chosen by one approved observation ([evidence](../../evidence/dev/2026-12-08-spec-001-t10b-flannel-version.txt)). Review findings H2 (loopback default read from Go code only) and H3 (G3b entry check: evidence of this run, regular file, one `RESULT` line, hidden files; wrapper refuses a linked manifest) fixed and tested with fake tools ([evidence](../../evidence/dev/2026-12-09-spec-001-t10b-h2-h3-local-checks.txt), [evidence](../../evidence/dev/2026-12-09-spec-001-t10b-h2-h3-local-checks-2.txt)). G3a run 6 (2026-12-09) passed R1-R26 and stopped at R26b (the upstream manifest sorts the keys of the init container, the reader required `- name:` first), no `run.ok` ([evidence](../../evidence/dev/2026-12-09-spec-001-t10b-metadata.txt)); key-order-independent reader tested with fake tools and replayed offline on the files run 6 downloaded ([evidence](../../evidence/dev/2026-12-09-spec-001-t10b-r26b-local-checks.txt), [evidence](../../evidence/dev/2026-12-09-spec-001-t10b-r26b-local-checks-2.txt)). G3a run 7 (2026-12-09) passed R1-R27 and stopped at R28 (upstream assigns the IPAM default under a `hasKey` guard, the pattern expected a map literal), no `run.ok` ([evidence](../../evidence/dev/2026-12-09-spec-001-t10b-metadata-2.txt)); R28 fix tested with fake tools and replayed offline, and containerd's CRI config sources read in one approved observation ([evidence](../../evidence/dev/2026-12-09-spec-001-t10b-containerd-sources.txt)); R29b now resolves the upstream `defaultNetworkPluginBinDirs()` call, and R26-R30 pass when replayed offline on the real files ([evidence](../../evidence/dev/2026-12-09-spec-001-t10b-r28-local-checks.txt), [evidence](../../evidence/dev/2026-12-09-spec-001-t10b-r28-local-checks-2.txt)). G3a run 8 (2026-12-10) passed R1-R30 and Q1 and stopped at R31 on a 307 from registry.k8s.io to the unapproved host `europe-southwest1-docker.pkg.dev`, no `run.ok` ([evidence](../../evidence/dev/2026-12-10-spec-001-t10b-metadata.txt)); two approved observations of that redirect: the first stopped at the 307 (Location with a query, not recorded) ([evidence](../../evidence/dev/2026-12-10-spec-001-t10b-registry-observation.txt)), the second got a 200 without a credential ([evidence](../../evidence/dev/2026-12-10-spec-001-t10b-registry-observation-2.txt)); redirect query kept out of the evidence and the terminal, tested with fake tools (`e7e7344`). G3a run 9 (2026-12-10, `REGISTRY_REDIRECT_HOST=europe-southwest1-docker.pkg.dev`) passed R1-R52 and stopped at R53 (missing `bin/cache`), no `run.ok` ([evidence](../../evidence/dev/2026-12-10-spec-001-t10b-metadata-2.txt)); R53 fix tested with fake tools (`ccecd84`). G3a run 10 (2026-12-10, from `ccecd84`, same inputs as run 9) verified 39 checks, resolver exit 0, `run.ok` published for run `20261210T214618Z-metadata-b5b74d` ([evidence](../../evidence/dev/2026-12-10-spec-001-t10b-metadata-3.txt)). G3a done. Review findings H5-H7: H7 fixed (R9 refuses duplicate arm64 stanzas), H5 covered by a test, H6 kept by decision; run 10's `run.ok` stays valid ([evidence](../../evidence/dev/2026-12-11-spec-001-t10b-h5-h7-local-checks.txt), [evidence](../../evidence/dev/2026-12-11-spec-001-t10b-h5-h7-local-checks-2.txt)). G3b run 1 (2026-12-12, from `5cfb5c5`) passed the entry check and stopped at R54 before any request (missing `bin/cache`), no `run.ok` ([evidence](../../evidence/dev/2026-12-12-spec-001-t10b-artifacts.txt)); fix tested with fake tools ([evidence](../../evidence/dev/2026-12-12-spec-001-t10b-g3b-cache-local-checks.txt)). G3b run 2 (2026-12-12, from `176de1e`, `RUN=20261210T214618Z-metadata-b5b74d`) verified 9 checks, resolver exit 0: R54-R56 downloads match the G3a hashes, runc signature checked with `gpgv`, five files in `bin/cache`, 43 proposed pins in staging, `cluster/obs-cluster.env` unchanged; `run.ok` published for run `20261212T165110Z-artifacts-a4b515` ([evidence](../../evidence/dev/2026-12-12-spec-001-t10b-artifacts-2.txt)). G3b done. G4 pin writer (`scripts/cluster/write-pins.sh`) written and tested with fake inputs, no network ([evidence](../../evidence/dev/2026-12-13-spec-001-t10b-g4-local-checks.txt), [evidence](../../evidence/dev/2026-12-13-spec-001-t10b-g4-local-checks-2.txt), [evidence](../../evidence/dev/2026-12-13-spec-001-t10b-g4-local-checks-3.txt)). G4 run (2026-12-13, from `94abf7c`, `RUN=20261212T165110Z-artifacts-a4b515`) wrote the 43 pins into `cluster/obs-cluster.env` and `cluster/flannel/kube-flannel-v0.28.11.yml`, definition and sizes unchanged, host closure passed on the candidate, `write-pins-exit: 0` ([evidence](../../evidence/dev/2026-12-13-spec-001-t10b-pins.txt)). T10c then checked the committed file on `main` (see T10c). Later fix (2026-12-13, `f827c16`): the G3b Make recipe passes `RUN` to the wrapper as one literal argument (as G4 does); before, it was interpolated into the shell command. Tested through a copy of the Makefile with a fake wrapper; `make check` exit 0, t10b mutations 225/225 killed ([evidence](../../evidence/dev/2026-12-13-spec-001-g3b-run-local-checks.txt)). The G3a and G3b runs recorded above used valid run ids and are not affected. Then (2026-12-14, `9f8cd2c`) the five optional resolver options (`UBUNTU_RELEASE`, `FLANNEL_VERSION`, `FLANNEL_MANIFEST_SHA256`, `K8S_KEY_SHA256`, `REGISTRY_REDIRECT_HOST`) reach the wrapper the same way, each value one literal argument after its flag, empty ones omitted, order unchanged; `make check` exit 0, t10b mutations 232/232 killed ([evidence](../../evidence/dev/2026-12-14-spec-001-resolve-opts-local-checks.txt)). The recorded runs used valid typed values and are not affected |
| T10c | Host closure on the real `cluster/obs-cluster.env` against the cache, without network; evidence | — | Done (2026-12-13): `make cluster-check-inputs` run once on `main` at `afd353e`, offline (network tools replaced by stubs, none called), against the real `bin/cache`: five cached files match their directory hashes, `host-closure: OK (43 pins, 5 file inputs, flannel manifest)`, exit 0, tree clean after the run ([evidence](../../evidence/dev/2026-12-13-spec-001-t10c-host-closure.txt)) |
| T11 | `lab_guard_bootstrap` phases `prepare`, `init` and `post-init` (FR-010; `create` and `delete` are T10a) and `scripts/cluster/bootstrap.sh`: phase and runtime pin closure, kernel policy, image digest check, `kubeadm init`, flannel, join, kubeconfig publication (FR-009 to FR-012); fake multipass and API doubles. Split on 2026-12-18 (owner approval) into T11a, T11b and T11c, one per FR-010 phase; acceptance unchanged; nothing runs on real VMs before T13 | — | Pending (after T10c) |
| T11a | Phase `prepare`, per VM: versioned in-VM scripts (`scripts/cluster/node/`) checked by SHA-256 before they run, one host entry point `obs_exec`; transfer of the host-verified file inputs; containerd, runc and unit; kernel modules and sysctls; the pkgs.k8s.io repository with the pinned key; apt candidates equal to the pins before any install; the five pinned packages installed and held; CNI coverage inside the VM; retry after a partial failure (FR-012) | — | Done (local, fake tools; design revision 2 approved 2026-12-18): make check exit 0, t11a mutations 61/61 and t10a 77/77 killed from a clean tree at 5f7b652, [evidence](../../evidence/dev/2026-12-18-spec-001-t11a-prepare-local-checks-2.txt). The run at 1c5b581 ([evidence](../../evidence/dev/2026-12-18-spec-001-t11a-prepare-local-checks.txt), 52/52) predates the review fix that requires every path from / to a node file to be root-owned and not writable by others. CI run [50474330950](https://github.com/Franklin-Osede/observability-lab/actions/runs/50474330950) at 2621095 failed on both runners: on Ubuntu the fake-tool setup ran chmod through a link to the system bash; on macOS `candidates` stopped with 141 (an awk early exit sent SIGPIPE to apt-cache under pipefail), a real bug in the node script. Fixed at 0b3ce6b with a regression test (8 MiB of policy output) and mutation P27: make check exit 0 on macOS and in an offline ubuntu:24.04 container, t11a mutations 62/62 killed from a clean tree, [evidence](../../evidence/dev/2026-12-19-spec-001-t11a-ci-fix-local-checks.txt). PR #3 run [50504817025](https://github.com/Franklin-Osede/observability-lab/actions/runs/50504817025) at 145750a then failed on Ubuntu only: SIGPIPE is ignored on that runner, and `yes | head` inside the fake apt-cache printed a broken-pipe warning ahead of the node script's output (test-only). Fixed at 8a5465c (padding written with printf): make check exit 0 on macOS and in the offline container, node-prepare 85/85 and P27 killed with SIGPIPE default and ignored on both, t11a mutations 62/62 killed from a clean tree, [evidence](../../evidence/dev/2026-12-19-spec-001-t11a-ci-fix-local-checks-2.txt). Real VMs: T13 |
| T10d | Amendment A4, host side: offline check of the hash chain of G3a run 10 with evidence; five pins `OBS_PKG_<NAME>_SHA256`; the five `.deb` files added as file inputs, the signing key kept as one until T11d (bootstrap still uses it); `fetch-inputs.sh`; resolver and pin writer carry the new pins; tests and mutations. The download of the files is a separate run with its own approval | — | Done (2026-12-20, local, fake tools): hash chain verified offline before the pins were written ([evidence](../../evidence/dev/2026-12-20-spec-001-t10d-package-provenance.txt)); at 632b9b0 make check exit 0 and t10a mutations 85/85, after two survivors at db6b038: T-debver (a bad package version was refused only by a later check, and the test accepted that message; it now requires the parser's own reason) and A3 (the pin tests are generated from the pin list, so a hash missing from the list lost its test; each file input's hash is now required explicitly); t10b 240/240 and t11a 62/62 at db6b038 ([evidence](../../evidence/dev/2026-12-20-spec-001-t10d-local-checks.txt)). G3b now has requests R54-R60 and refuses a G3a run without package hashes; the writer refuses the 43-key proposal of the recorded G3b run. The five files were downloaded once, with owner approval, on 2026-12-20 at b382b92 (`fetch-inputs.sh` limited to them); the real host closure passes with 48 pins and 10 file inputs, exit 0 ([evidence](../../evidence/dev/2026-12-20-spec-001-a4-package-download.txt)). Not shown by this: a rebuild from an empty cache, or the installation in a VM |
| T11d | Amendment A4, VM side: `prepare` installs from the five files; the repository step (P4), the candidate check against it and the signing key as a file input are removed together; control fields and simulated install checked first; the install runs with downloads disabled, with its own test and mutation; AC-001-12 cases of A4; tests and mutations. Replaces the apt part of T11a, whose recorded results stay valid for the code they name | — | Done (2026-12-21, local, fake tools): P1 copies the five `.deb` files and no apt key; P4 (repository) and P5 (candidates) removed, step numbers kept; the node checks each root-owned copy (SHA-256, regular file) and its control fields (package, version, architecture), runs a simulated install that must list exactly the packages not installed yet, at their pins, with nothing added, upgraded or removed, refuses any download listed by `--print-uris`, installs with `--no-download --no-install-recommends`, refuses a log showing a fetch, then holds and verifies. A retry simulates only the missing packages; with all five installed it only holds. `OBS_K8S_APT_KEY` is no longer a file input (its pins stay); G3b no longer publishes it. At ba040a7: make check exit 0, 1347 PASS; host closure on the real cache exit 0 (48 pins, 9 file inputs); mutations t10a 87/87, t10b 240/240, t11a 68/68, including D5 (no simulation) and D12 (no `--no-download`) killed separately ([evidence](../../evidence/dev/2026-12-21-spec-001-t11d-local-checks.txt)). Assumed, to confirm on real apt in T13: the `Inst` line format for local files, that `--print-uris` lists no local file as a download, and the `--no-download` failure. Not run on VMs. Review of 2026-12-22 (independent reviewer, approve with changes, PR #6 kept in draft): fixed on the same branch on 2026-12-23, fake tools only. F1: apt reuses a same-name, same-size archive from its archive directory without comparing it (read in apt 2.8.3's source); each attempt now uses a new, empty `Dir::Cache::Archives` for the simulation, the download check and the install. F3: `Conf` lines allowed only for the packages being installed, at their pins. F4: a failing `dpkg --audit`, `dpkg-query` or `apt-mark showhold` stops the step. F5, F2: the install log names the files given to apt; a fetch in any install log makes every retry refuse; a package at its pin without an install log of this lab naming it is foreign; the hold-only message no longer claims an install. F7: P8 printed per VM. F6: fakes model archive reuse, `Conf` lines, `file:` URIs and failing tools, with their limits listed. F8, F9: README and acceptance narrowed. At b06cc2f: make check exit 0, 1371 PASS; host closure exit 0 (48 pins, 9 file inputs); mutations t10a 87/87, t10b 240/240, t11a 83/83 (D20-D33, S16 new) ([evidence](../../evidence/dev/2026-12-23-spec-001-t11d-review-fixes-local-checks.txt)). Second review of 2026-12-24 (approve with changes; the four commits pushed to draft PR #6 on 2026-12-27): fixed on the same branch on 2026-12-27, fake tools only. SF1: a package at its pin is this lab's only with an installed record, written after apt returned for a package missing before the attempt and confirmed at its pin, matching the exact PKG=VER=SHA256 of the same log's submission; a submission alone (failed or interrupted attempt), a missing or other SHA-256, or a record without a matching submission is foreign; state-packages now takes the SHA-256 too. An interruption before the records are written now names the cleanup instead of resuming (AC-001-15 allows both). SF2: one scan for the new log and every earlier one, apt run with LC_ALL=C, a Get: line allowed only for a submitted file (http, https, mirror+, other local paths are a fetch), an unreadable log stops as unknown. SF3: P8 fails on a failing dpkg-query, apt-mark showhold or package list. SF4: P8 inventory rows asserted per VM. SF5, N1, N2: wording. At 003208a: make check exit 0, 1409 PASS; host closure exit 0 (48 pins, 9 file inputs); mutations t10a 87/87, t10b 240/240, t11a 100/100 (D34-D46, P27-P29, S17 new) ([evidence](../../evidence/dev/2026-12-27-spec-001-t11d-second-review-fixes-local-checks.txt)). Third review of 2026-12-29 (of f63413e, approve with changes): fixed on the same branch, fake tools only. A later log that found a package missing ends its older install record; logs are read in the order of their times and a log directory that cannot be listed stops as unknown; D38 now changes only the unreadable-log case (its earlier KILLED result did not show that coverage); the P8 inventory is asserted for all five packages; the `partial/` comment corrected. At 86530d1: every make check target exit 0, 1418 PASS; host closure exit 0; mutations t11a 107/107 (D47-D52, S18 new), t10a and t10b not rerun (their files did not change) ([evidence](../../evidence/dev/2026-12-30-spec-001-t11d-third-review-fixes-local-checks.txt)). The reviewer approved 86530d1 for the draft PR on these results. The 1418 counts PASS lines; the suite summaries add up to 1417, because `resolve_pins_test.sh` prints one PASS (its closed PATH check) before it starts counting. Final review of the whole branch, 2026-12-30 (of c95a897, approve with changes): the acceptance criterion on disabling signature verification, narrowed on 2026-12-23 without the owner's recorded approval, has main's wording again, and its partial coverage is stated with the verification instead. Left open at the merge (PR #6, 2a05ad4) and fixed on 2026-12-30 on branch spec-001-t11d-followup, fake tools only: F2, the download check before the install accepted any `file:` URI (the scan of the install log caught it, but only after the install); it now accepts only the submitted files. F3, the P8 inventory also listed removed packages whose configuration files remain; it now lists only installed ones. Mutations D53-D55 and P30 new, D11 and D33 adapted to the new check. The mutation suite now stops each mutated run at its first failing check (separate commit). At 9f40218: every make check target exit 0, 1425 PASS; host closure exit 0; mutations t11a 111/111, each run once, before (1d363fb, 81 min) and after (9f40218, 16 min) the speedup, 4 shards ([evidence](../../evidence/dev/2026-12-30-spec-001-t11d-followup-local-checks.txt)). Since 70954d2 a test suite that stops without a FAIL line is an ERROR, not a killed mutation: again 111/111 and make check 1425 PASS ([evidence](../../evidence/dev/2026-12-30-spec-001-t11d-followup-error-rule-local-checks.txt)); the suites t9, t10a and t10b do not have this rule yet. Merged as PR #7 (1143a9a). Review of 2bf5bb0 (approve): the download check skipped lines not starting with a quote; since 7293902 it fails closed on any line that is not a record of a submitted file, and keeps apt's output of both checks in the VM. At 7293902: every make check target exit 0, 1438 PASS; host closure exit 0; mutations t11a 116/116 (D56-D60 new) ([evidence](../../evidence/dev/2026-12-30-spec-001-t11d-download-check-local-checks.txt)). Nothing of this was checked against real apt: PENDING (T13) |
| T13a | Limited exception to T13, before T11b: one real run of `prepare` on obs-w1 only (create, prepare twice, collect evidence), to check the assumptions about real apt, dpkg and multipass ([plan](single-vm-prepare.md)). Code: `vms.sh create VM...` launches only the named VMs, after classifying all three; `scripts/cluster/single-vm-run.sh` does the run, stops at the first unexpected result and never deletes. Deleting obs-w1 is a separate step. Full provisioning stays in T13 | — | Code done (2026-12-31, fake tools only; [evidence](../../evidence/dev/2026-12-31-spec-001-t13a-local-checks.txt)). [Engineering review and mutation results](../../evidence/dev/2026-12-31-spec-001-t13a-engineering-review.txt). Terminal input fix and mutations for the review fixes at 607379e ([evidence](../../evidence/dev/2026-12-31-spec-001-t13a-terminal-input-local-checks.txt)). The first plan (2026-12-30) was rejected in review and replaced. The run: PROPOSED, not approved, not run |
| T11b | Phase `init` on obs-cp: kubeadm images pulled by digest and checked against the pins, tagged for kubeadm (option (a), approved 2026-12-18), no pull by tag during init or after a join; `kubeadm init` with advertise address and SANs equal to obs-cp's IP; cluster identity recorded | — | Pending (after T11a) |
| T11c | Phase `post-init`: flannel manifest, joins of obs-w1 and obs-w2, kubeconfig publication (FR-011), all API calls inside obs-cp with admin.conf before publication | — | Pending (after T11b) |
| T12 | Make targets `cluster-up`, `cluster-status`, `cluster-down` (section "modifies the host / cluster"); tests in `make check`; README cluster section with the runnable instructions | — | Pending (after T11) |
| T13 | Provision obs-lab through an evidence wrapper, then repeat `cluster-up` on the healthy cluster (zero changes) — creates VMs | — | Pending; two separate approvals (provision, repeat) |
| T14 | Label obs-w1 `workload` and obs-w2 `platform` with `make label-nodes` — modifies cluster | — | Pending; own approval, after T13 |

`make clean` (hygiene, no change to acceptance): it removed all of `bin/`,
including the pinned inputs and the resolver runs, which upstream may not
serve again. Since 895e2b1 it removes only the two compiled binaries, with
three tests and two mutations (K1, K2). From a clean tree at 895e2b1
(2026-12-20): `make check` exit 0, t10a mutations 79/79 killed
([evidence](../../evidence/dev/2026-12-20-spec-001-clean-keeps-inputs-local-checks.txt)).

Portability of the local checks (hygiene, no change to acceptance): the tests
assumed BSD `sed -i ''`, BSD tar entry names, a user-owned bash and no system
`zstd`; fixed in 7c8123f, with `.github/workflows/check.yml` (make check on
macOS and Ubuntu, ShellCheck 0.11.0 pinned and required). From a clean tree at
7c8123f (2026-12-14): `make check` exit 0 on macOS and exit 0 offline as a
non-root user in a throwaway ubuntu:24.04 container (digest recorded), mutation
suites t9 46/46, t10a 77/77, t10b 232/232, tree clean after
([evidence](../../evidence/dev/2026-12-14-spec-001-portability-local-checks.txt)).
The first CI run is recorded below.

The first CI run (PR #2, run 49486004795) passed on macOS and failed on
Ubuntu, which has GNU Make 4.4.1: from Make 4.4 on, `$(shell ...)` expands
exported variables, and `unexport RUN` / `unexport $(RESOLVE_VARS)` came after
the first `$(shell ...)`, so a `$(shell cmd)` value for RUN or a resolver option
given on the command line ran while the Makefile was read (the wrapper still
got the literal value). The G3b RUN and RESOLVE_OPTS guarantees above held only
for Make 3.81 and 4.3, the versions they were tested with; the recorded G3a,
G3b and G4 runs used Make 3.81 and valid values and are not affected. Fixed by
unexporting both at the top of the Makefile, with a static test (exclusion
present, and before the first `$(shell ...)`), per-case marker isolation in the
make tests, and mutation P45 (t10b suite: 233). From a clean tree at b1158a3
(2026-12-15): `make check` exit 0 on macOS (Make 3.81) and offline in the
Ubuntu 24.04 container with Make 4.3 and with Make 4.4.1, t10b mutations
233/233, tree clean after
([evidence](../../evidence/dev/2026-12-15-spec-001-make44-unexport-local-checks.txt)).
The CI re-run (PR #2, run
[49507155980](https://github.com/Franklin-Osede/observability-lab/actions/runs/49507155980),
at c1ba8aa, 2026-12-15) passed on both runners: macOS and Ubuntu (GNU Make
4.4.1, t10b-evidence 80/80).

A proposed inventory of the old cluster was dropped on 2026-12-06 by owner
decision: the amendment uses the existing evidence only; no new query
of the old cluster was made. What that evidence records and what stays
unknown is listed in spec.md.

README: the change that applies this amendment (T8) only updates the
status table and adds a short migration note (why the lab moves, that
obs-lab is planned, that old results stay as recorded). No cluster commands
appear in the README until T12 adds the targets they use.

Tasks outside SPEC-001 that depend on obs-lab, each with its own approval:
AC-002-3 re-run on obs-w1 (SPEC-002), SPEC-002 T8 load-wrapper update, image
load and deploy, SPEC-002 T9 calibration.

### Before the first scenario (order agreed 2026-12-31)

Between T14 and EP01. Nothing here is started, and each step needs its own
approval.

1. AC-002-3 on obs-w1, with the number of runs and the pass rule agreed
   before the first run. The recorded FAIL on node01 stays.
2. SPEC-002 T8, then T9: image, deployment on obs-w1, pinned calibration.
3. T7: monitoring on obs-w2. AC-001-7 requires Prometheus to scrape the
   workload, so T7 can only be finished after step 2.
4. A way to send load from the Mac to the workload, outside the workload node
   (FR-004). There is none today: the Service is reachable only inside the
   cluster.
5. A full review of the lab, then SPEC-003 (EP01) written and approved.

## Design notes

- **Why a node allowlist instead of a marker ConfigMap?** A marker would need a
  write to the cluster during foundation work; the exact node list is just as
  specific to this lab and keeps the guard 100 % read-only.
- **Node labelling is validate-then-write.** `label-nodes.sh` reads both
  nodes as JSON and checks whether the `lab.io/pool` key is present (an empty
  value counts as present), keeps a correct value, stops on any other value,
  and runs a server-side dry run of every write before the first real write.
- **Ownership of a label is proven, not assumed.** Every write is conditional
  on the `resourceVersion` read (`--resource-version`) and never uses
  `--overwrite`. Without that, `kubectl label` succeeds when another process
  has just added the same value, and the run would claim and offer to remove
  a label it did not add. On a failed write the script prints
  `label-nodes.sh --undo <nodes>` for the labels this run added; undo runs the
  lab guard again, validates every node before removing anything, and removes
  only the expected value, conditionally on the `resourceVersion` it read.
  Trade-off: any concurrent change to the Node object (for example a status
  update) also makes the write fail. A conflict on the second node can leave
  the first node's label applied (the test that reports
  `added by this run: w1` shows this case). After a partial application,
  first check the state of both nodes, then decide whether to complete the
  assignment or undo the label that was added. Repeating the command
  completes T6 if both labels are still absent or already have the expected
  value; any other value stops it.
- **T6 lab run (old cluster).** `node01` → `lab.io/pool=workload`, `node02` →
  `lab.io/pool=platform`, both absent before and added by this run. The
  evidence header shows "working tree: 1 changed files": the only extra file
  `git status` counted was the evidence capture itself, reserved before the
  run started. The code executed corresponds to `1392ce6`. Those labels are
  still on the old cluster; removing them is out of scope.
- **T9 guard and doctor hardening (decisions).**
  - The guard compares `lab.env` with `cluster/obs-cluster.env` before any
    call: context, node list, and also the workload and platform roles.
    FR-003 names only context, nodes and kubeconfig. Without the role check,
    a `lab.env` with the obs context and nodes but `LAB_WORKLOAD_NODE=node01`
    would pass, and `load-image.sh` and doctor would then run
    `multipass exec node01` on the old VM.
  - `lab.env` is the only source of the `LAB_*` settings: values inherited
    from the environment are discarded before it is sourced, so an exported
    variable cannot complete a stale file.
  - `LAB_KUBECONFIG` may be a symlink when reading: it is resolved once
    (at most 20 links) to a regular, readable file, and that resolved path is
    used in every call. Publishing the file (T11, FR-011) still refuses a
    symlinked target.
  - Every kubectl call of the guard, `labctl` and `labctl_stream` passes
    `--kubeconfig` and `--context`, the guard's local config reads included.
    `deploy-workload.sh` uses `labctl_stream` for `rollout status` (its own
    `--timeout`, no `--request-timeout`), and starts `port-forward` with both
    flags written out, so that `$!` is kubectl's own PID and cleanup stops it.
  - Each guard config read (`get-contexts`, the two `config view` reads) is
    checked on its own exit code. Scripts call `lab_guard || ...`, where
    `set -e` does not apply, so a read that prints a plausible value and then
    fails would otherwise let the guard continue to `get nodes`.
  - doctor checks Ready=True, arm64 and a valid positive CPU and memory
    capacity for each node in `LAB_EXPECTED_NODES`, from one query. A failed
    query, an empty answer, a missing node or an incomplete line is a failure.
  - `make doctor` keeps skipping the cluster checks when there is no
    `lab.env` (AC-001-1, local use). `make doctor-lab` runs
    `doctor.sh --require-cluster`, where a missing `lab.env` fails. T13
    records both against obs-lab: `make doctor` for the text of AC-001-17,
    `make doctor-lab` to show the cluster checks could not be skipped.
  - From T9 on, a `lab.env` written for the old cluster is refused by every
    guarded command, by design. Until obs-lab exists, `make guard`,
    `make doctor` (with a `lab.env`) and the cluster scripts refuse.
  - Mutation tests: `tests/mutation/spec001_t9.sh` (`make test-mutation-t9`)
    applies 46 mutations, one at a time, to a temporary copy of the tree.
    A first evidence run from `7ea9237` (43 mutations,
    [evidence](../../evidence/dev/2026-12-06-spec-001-t9-local-checks.txt))
    preceded the review that added the config-read checks and the remaining
    AC-001-9 cases from `make label-nodes`.
- **T10a (decisions and assumptions).**
  - Host state lives outside git in `${XDG_STATE_HOME:-~/.local/state}/obs-lab`
    (mode 0700): the install token (0600), `intents.log` and the lock.
    The token is substituted into cloud-init in-process, never passed as a
    command argument, and only its name-bound SHA-256 is compared.
  - Assumptions not verified against the real multipass (no VM access in
    T10a), to be confirmed before or during T13:
    - the field names of `multipass info --format json`: `cpu_count`,
      `memory.total`, `disks.*.total`, `ipv4`;
    - multipass reports usable memory and disk between 85 % and 100 % of
      the requested size.
    The fake multipass returns that format, so the fake-tool results show
    local behaviour only; compatibility with the real inventory and the size
    tolerance stay pending.
  - Health requires `cloud-init status` to exit 0 and print `status: done`.
    An exit code other than 0 fails the check even when the text says done
    (newer cloud-init exits 2 for "done with recoverable errors": refused).
    The fake models cloud-init as assumed, not verified (pending T13):
    `status --wait` exits 0 only when done; a plain `status` exits 0 while
    running and 1 on error. Two separate tests cover the check: `status:
    done` with a non-zero exit, and `status: running` with exit 0.
  - Redirect hosts allowed by `fetch-inputs.sh` (GitHub release assets,
    `prod-cdn.packages.k8s.io`) are expectations. T10b records the hops
    actually seen; a different host stops the download, and allowing it
    needs approval.
  - The real `cluster/obs-cluster.env` now has the target definition and the
    VM sizes. Its pins come in T10b; until then `make cluster-check-inputs`
    refuses with "missing key".
  - The barrier repeats the checks `vms.sh` runs first (target identity,
    host closure, names). Tests call the barrier on its own, so each copy is
    covered by the mutation tests.
  - The inventory is invalid when any row has an empty name or state. A VM
    is absent only when the inventory has no row for its name; a row with an
    empty state is never read as absent.
  - `fetch-inputs.sh` calls `curl -q` (first argument: no user `.curlrc`)
    with `--globoff`, so each request uses exactly the URL the script
    validated.
- **Why a new baseline, not a replica.** The old cluster was installed by
  hand and its inputs were not recorded (spec.md). Replicating unknown inputs
  is not possible; pinning known ones is. Divergences from the recorded old
  values (memory capacity, kernel) are listed in the provisioning evidence.
- **Ownership marker (FR-008).** At creation, cloud-init writes a random
  installation token into each VM (for example `/etc/obs-lab/install-id`,
  root-only); the host keeps the same token outside git. Resume and delete
  require the token on every VM they touch. The token proves ownership; it is
  never printed or written to evidence.
- **Bootstrap barrier (FR-010).** Running pre-kubeconfig API calls inside
  obs-cp with admin.conf means no host context can be picked up by mistake
  during bootstrap. The failure this prevents: the guard refuses a
  half-built cluster and an installer falls back to the current context.
- **Kernel policy (FR-009).** The pinned image fixes the kernel at creation;
  disabling unattended-upgrades and holding kernel packages keeps it there.
  The provisioning evidence records `uname -r` per node and requires all three
  to match. cloud-init holds `linux-image-$(uname -r)` and
  `linux-modules-$(uname -r)`, and each kernel metapackage whose dpkg
  `db:Status-Status` is `installed` (not `dpkg -s`, which also succeeds for a
  removed package that kept its configuration files; Codex review
  2026-12-11): `linux-image-generic`, `linux-generic`,
  `linux-headers-generic`, and (added 2026-12-11, review of 2026-12-08)
  `linux-image-virtual`, `linux-virtual`, `linux-headers-virtual`. The arm64
  image manifest staged by G3a run 10 lists the three virtual metapackages
  and, of the generic ones, only `linux-headers-generic` (all at
  6.8.0-147.147), so before this change `linux-virtual` and
  `linux-image-virtual`, which pull new kernels, would not have been held on
  that image. Tested by running the hold command of the rendered user data
  with fake `uname`, `dpkg-query`, `dpkg` and `apt-mark`, one metapackage in
  state config-files (`make test-vms`, mutations V9-V13 in
  `make test-mutation-t10a`) (evidence:
  [first revision](../../evidence/dev/2026-12-11-spec-001-cloud-init-holds-local-checks.txt),
  [second revision](../../evidence/dev/2026-12-11-spec-001-cloud-init-holds-local-checks-2.txt));
  that the holds are in place on the VMs is checked in T13.
- **T10b code (G2, 2026-12-07).** `scripts/lib/fetch.sh` holds the T10a
  download policy (`lab_fetch`), now shared by `fetch-inputs.sh` and the
  resolver; its memory mode keeps GHCR responses off the disk until the
  credential reflection, size, status and header checks pass.
  `scripts/cluster/resolve-pins.sh` (with `scripts/lib/resolve-core.sh`
  and `scripts/lib/resolve-g3a.sh`) runs G3a (`metadata`, R1-R52) and G3b
  (`artifacts`, R54-R56); `scripts/cluster/t10b-evidence.sh` is the only
  writer of `run.ok`. R9 reads Packages as deb822 (continuation lines
  joined; Pre-Depends and Depends) and evaluates only `name` and
  `name (OP version)` with OP in `<< <= = >= >>`; anything else
  (alternatives, architecture qualifiers, `<` or `>`, unknown operators,
  epochs, versions outside the comparable syntax) stops the run. Versions
  are compared with the deb-version(7) algorithm, epochs excluded. After
  the selection, every relation between the five pinned packages (from all
  five selected stanzas) must hold for the selected versions, before the
  `.deb` is requested. R26
  requires the install-cni-plugin init container to be exactly
  `cp -f /flannel /opt/cni/bin/flannel`. Limits recorded in the code: G4 uses the same run entry check
  (`rp_verify_run`). Test-only hooks: `LAB_TEST_FAULT` (closing failures)
  and `T10B_RESOLVER` (fake resolver for the wrapper tests).
- **Network request during the G2 tests (2026-12-07).** G2 was approved
  with fake tools and no network. While debugging the GHCR token fetch, one
  ad-hoc shell command (not a test, not a Make target) set
  `W=$(ls -dt <temp dirs> | head -1)`. In that shell `ls` is an alias for
  `eza`, which refused `-dt`, so `W` was empty and the command's
  `PATH="$W/bin:/usr/bin:/bin"` reached the real `/usr/bin/curl` instead of
  the fake one. It sent one HTTPS GET,
  `https://ghcr.io/token?scope=repository:flannel-io/flannel:pull&service=ghcr.io`,
  with no credentials, and ghcr.io returned an anonymous token, which was
  not used for anything. No artefacts were downloaded and no file in
  the repository changed. The token was printed in the command output, which the
  local Claude Code session transcript keeps, outside the repository. The
  [G2 evidence](../../evidence/dev/2026-12-07-spec-001-t10b-g2-local-checks.txt)
  (section "Incident") records the request; it calls the cause an empty work
  directory and says the token was not stored, and this note makes both
  precise. A search on 2026-12-12 found the value in no file of the working
  tree (ignored files included) and in none of the patches
  inspected by `git log --all -p`
  ([evidence](../../evidence/dev/2026-12-12-spec-001-ghcr-request-checks.txt)).
  The procedure adopted since then: an ad-hoc command that relies on a fake
  `curl` first checks that it is the one on `PATH`, and calls `command ls`
  (the transcript shows it applied in the next command).
- **T10b fixes before and after G3a run 1 (2026-12-07).** R0 lists untracked
  files one by one and excludes only the run's own new evidence file, which
  the wrapper creates before the resolver starts; anything else still stops
  the run (tested with a real Git repository,
  [evidence](../../evidence/dev/2026-12-07-spec-001-t10b-r0-local-checks.txt)).
  Run 1 then stopped at R8 because GnuPG 2.5.24 writes `--output FILE` to
  `FILE.part`. R7 now runs `gpgv --status-fd 3 --output -`, writes the text
  to a temporary file in staging and renames it to `R7-Release` only after
  every signature check and a non-empty check; a failure leaves no file
  ([evidence](../../evidence/dev/2026-12-07-spec-001-t10b-gpgv-local-checks.txt)).
  Run 2 then stopped at R9: the real kubeadm and kubectl stanzas declare
  no dependencies and kubelet only `kubernetes-cni`, while the index holds
  cri-tools 1.36.0-1.1 and 1.37.0-1.1. R9 now applies every declared
  relation to all cri-tools candidates and then keeps only the 1.37 series
  (amendment A2); the provenance records it as a lab rule. The test fixture
  follows the real index (no package declares cri-tools, two series).
  Run 3 then stopped at R23: the v1.37.2 e2e manifest declares agnhost
  `2.66.1`. R23 now accepts `X.Y` or `X.Y.Z`; it still requires exactly one
  entry in the e2e registry, and R24a still requires `VERSION` to equal the
  extracted version. In run 3, runc was checked in G3a by comparing
  `runc.sha256sum` and `runc.arm64.asc` with their GitHub API digests; the
  signature of the `runc.arm64` binary is verified in G3b.
  Run 4 then stopped at R24c: the v1.37.2 agnhost Dockerfile adds the
  binary with `ADD agnhost agnhost` in its final stage (`FROM $BASEIMAGE
  AS main`, no `WORKDIR`). R24c now reads only the final stage (after the
  last `FROM`), with keywords in any case and indentation: exactly one
  `ADD` or `COPY` of `agnhost`, to `/agnhost` or `agnhost`, and exactly one
  `ENTRYPOINT`, whose argument parsed as JSON with jq (all values read)
  is exactly `["/agnhost"]`; a Dockerfile without `FROM`, a
  second `ENTRYPOINT` or `ADD`/`COPY` of `agnhost`,
  a `WORKDIR` with a relative destination, or these instructions only in
  an earlier stage stop the run. The relative form is recorded in the
  evidence as a source check: its effective path depends on the working
  directory of the base image, and that `/agnhost` starts in the pinned
  image is left to the connectivity and DNS test (AC-001-16).
  Run 5 then stopped at R25a: the v1.37.2 `connect.go` prints
  `fmt.Fprintf(os.Stderr, "DNS: %v\n", err)` once per protocol, and R25a
  required the literal `"DNS"` exactly once, a form taken from the test
  fixture. Three of the five stops (R23, R24c, R25a) came from patterns
  written against the fixture rather than the upstream files.
- **Amendment A3 (approved 2026-12-08, applied 2026-12-09).** R24b, R24c,
  R25a and R25b leave the resolver, with their fixture files, cases and
  mutations: the agnhost behaviour (entrypoint, `connect` exit codes and
  DNS class, `netexec --http-port`) is verified when AC-001-16 runs the
  pinned image, with results read from pod status and container logs. R23
  and R24a still resolve and cross-check the agnhost version. R26-R30
  (flannel manifest, defaults read from the flannel cni-plugin and
  containerd sources, CNI coverage) are unchanged. G3a now requires
  `--flannel-version` and `--flannel-manifest-sha256` (Make variables
  `FLANNEL_VERSION`, `FLANNEL_MANIFEST_SHA256`), taken from one approved
  read of the GitHub release API (`v0.28.11`, manifest
  `sha256:bc9e5462…0328133`); R26 requests that tag, never `latest`, and
  stops if the published digest differs.
- **Review fixes H2 and H3 (2026-12-09, before G3a run 6).** H2: R29a and
  R29b read `UseInternalLoopback` from Go code split by lexical state:
  comments and the contents of strings, raw strings and runes do not count
  as code (names, braces and lines inside them are ignored for structure),
  and the name inside a literal stops R29. `config.go` may hold only the
  field declaration; `config_unix.go` either never sets it (Go zero value
  `false`, loopback from the binary) or sets it once as a plain
  `true`/`false` field of the single `CniConfig` initializer. Any other form
  stops R29. H3: `rp_verify_run` also requires the evidence named in
  `run.ok` to be a regular file, not a link, with one `run-id:` line naming
  the run and one `RESULT:` line, and checks hidden entries of the run
  directory; `t10b-evidence.sh` refuses to publish `run.ok` when
  `stage-manifest.sha256` is a link.
- **R26b init container reader (2026-12-09, after G3a run 6).** The reader
  walks the items of `initContainers` with their keys in any order (the
  upstream manifest sorts them: args, command, image, name, volumeMounts)
  and list items at the indentation of their parent key. Exactly one
  container in the file is named `install-cni-plugin`, it is an init
  container, and its command followed by its args (execution order) is
  exactly `cp -f /flannel /opt/cni/bin/flannel`; `command` or `args`
  given twice or with an inline value (a flow list) in that item stops
  R26b as ambiguous. The fixture now sorts the
  keys as upstream does. Mutation identifiers are unique (the suite refuses
  a repeated one): from the H2 change until this one, H1-H9 were used twice,
  so the two copies of each shared a work copy and a result file, and the
  totals recorded for H2 and H3 (139 and 143) counted nine results twice.
- **R28 defaults (2026-12-09, after G3a run 7).** The flannel delegate and
  IPAM defaults are read from Go code (comments and raw-string contents
  removed, interpreted strings kept) only as
  `if !hasKey(VAR, "type") {` / `VAR["type"] = "<value>"` / `}`: one
  assignment of `VAR["type"]` in the file, a plain string, the only
  statement of the missing-key branch, no else. The fixture is shaped as
  upstream. An approved observation of containerd's `config.go` and
  `config_unix.go` at the v2.2.1 commit shows R29b would stop: the
  `CniConfig` initializer sets `NetworkPluginBinDirs:
  defaultNetworkPluginBinDirs()`, a function returning
  `[]string{"/opt/cni/bin"}`.
- **R29b CNI binary directory (2026-12-09, same change).** The field is
  read once, as a direct field of the single `CniConfig` initializer
  (structure from code with literals emptied, value from the same line).
  Its value is a string literal or a call without arguments to a function
  defined once in the same file whose only statement is
  `return []string{"<one path>"}`; anything else stops R29b. R30 still
  compares the path with `/opt/cni/bin`.
- **Registry redirect query (2026-12-10, after G3a run 8).** The
  registry.k8s.io redirect to `europe-southwest1-docker.pkg.dev` carries a
  query, which is sent to that host only and never recorded. The registry
  index and manifest refusals use fixed messages instead of quoting response
  values (body mediaType, Content-Type, descriptor mediaType). `lab_fetch`
  captures curl's stderr and, for a URL taken from a redirect that carries a
  query, discards it and prints a fixed diagnostic with the host and curl's
  exit code; other URLs keep curl's message. Tested with fake tools,
  sentinel-query cases and mutations X1-X9 (`make check` passed,
  `test-mutation-t10b` 176 of 176 killed; no separate evidence file).
- **R53 postconditions (2026-12-10, after G3a run 9).** A clean checkout has
  no `bin/cache`, and the search for temporary files failed on it under
  `pipefail`. R53 now searches staging always and the cache only when it
  exists (absent counts as empty, as in the cache listing); a failing search
  of a present directory stops the run. Tested with fake tools and mutations
  Y1-Y5 (`make check` passed, `test-mutation-t10b` 181 of 181 killed; no
  separate evidence file). Run 10 then passed without `bin/cache`.
- **G4 pin writer (2026-12-13).** `scripts/cluster/write-pins.sh --run
  <G3b run>` (`make cluster-write-pins`), no network. Design:
  `bin/handoff/2026-12-13-g4-proposal.md` revision 2 (git-ignored), after a
  Codex HOLD on run id paths, links, the publication point and
  serialization. Order: lock `bin/write-pins.lock` (a refused run touches
  nothing; a stale lock is removed by hand); links refused, broken ones
  too, on `cluster/`, `cluster/obs-cluster.env`, `cluster/flannel` and the
  manifest destination; `--run` a full G3b id before any path is built;
  entry check of the G3b run and of the G3a run named in the first line of
  `proposed-pins.env` (full G3a id); exactly the 43 pin keys through the
  project parser; the current definition holds no pin and ends with the
  pending block; the staged flannel manifest is copied to
  `cluster/flannel/<name>` after its hash and two image digests are
  checked; a candidate keeps every definition and size value, holds exactly
  the proposed pins and passes host closure; then one `mv` replaces
  `cluster/obs-cluster.env` (the publication point). Cleanup reads the live
  file: the manifest is removed only when the file is read and does not
  name it (state A, nothing left); otherwise it is kept (state B, both
  files kept for review, a rerun refused). Exit 74 if only the last
  evidence line fails. Revisions 2 and 3, after two Codex HOLDs on the
  implementation: temp files are reserved with `mktemp` in their directory
  (created with `O_EXCL`, so an existing entry, a link, a broken link or a
  FIFO is refused without being opened or followed) and recorded for
  cleanup only after that, so a path this run did not create is kept; the
  published files get mode 0644; `--run` is checked before the lock or
  the evidence file; the Make target passes `RUN` as data (`$(value RUN)`
  exported as `WP_RUN`, one quoted argument, `RUN` itself unexported so make
  never expands it). Tests: 198 checks on a fake root, including signals
  before and after the `mv`, an unreadable definition at cleanup, a held
  lock, four link cases, every temp name taken by FIFOs, links and files
  (with a 20 s limit, so a blocked open fails the test) and nine invalid
  `RUN` values through `make`; mutations P1-P33
  ([evidence](../../evidence/dev/2026-12-13-spec-001-t10b-g4-local-checks.txt), [evidence](../../evidence/dev/2026-12-13-spec-001-t10b-g4-local-checks-2.txt), [evidence](../../evidence/dev/2026-12-13-spec-001-t10b-g4-local-checks-3.txt)). Run on the real files on 2026-12-13 ([evidence](../../evidence/dev/2026-12-13-spec-001-t10b-pins.txt)).
- **G3b cache directory (2026-12-12, after G3b run 1).** Run 1 passed the
  entry check of G3a run 10 and stopped at R54 before its first request:
  `cache_get` created the entry directory `bin/cache/<sha256>` with a plain
  `mkdir`, and a clean checkout has no `bin/cache`. The tests always created
  `bin/cache`; only G3a had a case without it. `cache_get` and
  `publish_staged` now both call `rp_cache_dir`, which creates `bin/cache`
  when it is missing and records only the directories the run creates, the
  cache before its entries. On a failure the cleanup removes them newest
  first, so an empty entry goes before the cache; a directory that existed
  before the run, and an entry holding a verified artefact, are kept. New
  cases without `bin/cache`: success (cache created, five file inputs,
  `run.ok`, `proposed-pins.env`), failure at the first download (cache
  removed again) and failure at R56 (containerd and runc kept, no empty
  directory); mutations Z5-Z7
  ([evidence](../../evidence/dev/2026-12-12-spec-001-t10b-g3b-cache-local-checks.txt)). G3a run 10's
  `run.ok` stays valid. G3b run 2 then passed without `bin/cache`
  ([evidence](../../evidence/dev/2026-12-12-spec-001-t10b-artifacts-2.txt)).
- **Review findings H5-H7 (2026-12-11, after G3a run 10).** Non-blocking
  findings of the 2026-12-09 review. H7: R9 refuses a second arm64 stanza
  with the same package and version among the five pinned packages, before
  any candidate is chosen, and also stops if that check itself fails
  (pipeline status checked on its own); before, cri-tools and kubernetes-cni candidates
  were deduplicated and the kubernetes-cni stanza for R10 was the first one
  found. H5: the G3b rewrite of `kube-flannel.yml` replaces only unquoted
  image references at the end of a line, while G3a also reads quoted ones;
  no code change, because the check after the rewrite stops G3b at S2
  without writing proposed pins, and a test now covers it. H6: an image
  index entry with `"variant": ""` is still refused (decision: kept); every
  linux/arm64 entry served in run 10 has no `variant`, and accepting an empty
  one would loosen the check for an input no registry sent. Run 10's
  `run.ok` stays valid: G3b does not re-run R9, and R9's duplicate check,
  replayed offline on run 10's `R8-Packages`, passes (18 arm64 stanzas, no
  duplicate) ([evidence](../../evidence/dev/2026-12-11-spec-001-t10b-h5-h7-local-checks.txt), [evidence](../../evidence/dev/2026-12-11-spec-001-t10b-h5-h7-local-checks-2.txt)).
- **Dependencies added:** none in this amendment. T10 and T11 use bash,
  multipass, jq, curl, shasum and kubectl, all already used by the
  existing scripts. Exception: T10b needs GnuPG (`gpgv`) to verify the
  signature of Ubuntu's `SHA256SUMS`; it was not installed on the host
  (checked 2026-12-06) and was installed with Homebrew on 2026-12-07
  after its own approval (G1: gnupg 2.5.24,
  [evidence](../../evidence/dev/2026-12-07-spec-001-t10b-g1-gnupg.txt));
  this repo does not install it. T10c and
  later launches check only the pinned SHA-256. T10b may use `zstd` (host
  tool, already installed, not installed by this repo) only to list the
  `kubernetes-cni` package contents if its data member is zstd-compressed;
  bsdtar on the host has no zstd support. Not used elsewhere (amendment
  A1). Inputs downloaded at provisioning time (Ubuntu image, packages,
  containerd, runc, flannel images) are listed with their pins in
  `cluster/obs-cluster.env` and justified there.
