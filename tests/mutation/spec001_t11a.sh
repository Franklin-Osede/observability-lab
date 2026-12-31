#!/usr/bin/env bash
# shellcheck disable=SC2016 # perl substitutions are single-quoted on purpose: "$" must reach perl literally
# Mutation tests for SPEC-001 T11a and T11d (phase prepare: fixed in-VM commands,
# prepare barrier, bootstrap.sh, node script). Not part of `make check`.
#
# Each mutation disables or weakens one check in a copy of the tree (never in
# the working tree), then runs the listed tests from that copy. A mutation is
# KILLED when at least one of them reports a failing check (a FAIL line and a
# nonzero exit), SURVIVED when all pass. A suite that stops without a FAIL line
# (crash, missing tool) proves nothing: the result is ERROR. ERROR, SURVIVED and
# NOT APPLIED (the pattern does not match) all count as a failure of this run.
# One failing check is enough for KILLED, so each run stops there: the suite
# stops at its first failing check (TEST_FAIL_FAST) and the suites after it are
# not run. A mutation that SURVIVED went through every check of every listed
# suite. MUT_FULL=1 runs every suite to its end instead.
# Prints a table: id | mutation | result | first failing check, per failing
# suite (does it fail for the reason the mutation is about?). Exit 0 only if every
# mutation is applied and killed. MUT_DRY=1 only checks that each one applies.
# MUT_SHARD=I/N (I from 1 to N) runs every N-th mutation, starting at the I-th:
# the N shards together are the whole suite and may run at the same time.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

total=0 killed=0 bad=0 seen=0
SHARD=${MUT_SHARD:-1/1}
if ! [[ $SHARD =~ ^([1-9][0-9]?)/([1-9][0-9]?)$ ]] || ((BASH_REMATCH[1] > BASH_REMATCH[2])); then
	echo "MUT_SHARD must be I/N with I from 1 to N" >&2
	exit 2
fi
shard_i=${BASH_REMATCH[1]} shard_n=${BASH_REMATCH[2]}

# mut ID FILE PERL-SUBSTITUTION "TESTS" DESCRIPTION [CASES]
# CASES (single_vm_run_test.sh only): the cases that run, instead of all.
mut() {
	local id="$1" file="$2" expr="$3" tests="$4" desc="$5" copy="$WORK/$1" t failed="" fast=1 why error=""
	[[ -z "${MUT_FULL:-}" ]] || fast=""
	seen=$((seen + 1))
	(((seen - 1) % shard_n == shard_i - 1)) || return 0
	total=$((total + 1))
	mkdir -p "$copy"
	cp -R "$ROOT/scripts" "$ROOT/tests" "$ROOT/cluster" "$ROOT/deploy" "$copy/"
	perl -0pi -e "$expr" "$copy/$file"
	if cmp -s "$ROOT/$file" "$copy/$file"; then
		printf '| %s | %s | NOT APPLIED | - |\n' "$id" "$desc"
		bad=$((bad + 1)); rm -rf "$copy"; return
	fi
	if [[ -n "${MUT_DRY:-}" ]]; then printf '| %s | %s | applied (dry run) | - |\n' "$id" "$desc"; rm -rf "$copy"; return; fi
	for t in $tests; do
		SVR_ONLY="${6:-}" SVR_JOBS=2 TEST_FAIL_FAST=$fast bash "$copy/tests/$t" >"$copy/$t.out" 2>&1 && continue
		why="$(sed -nE '/^FAIL  /{s/^FAIL +//;s/ \(rc=[0-9]+\):.*//;s/[|]/\//g;p;q;}' "$copy/$t.out")"
		[[ -n $why ]] || error=1
		failed+="$t: ${why:-stopped without a FAIL line}; "
		[[ -z $fast ]] || break
	done
	if [[ -n $error ]]; then
		printf '| %s | %s | ERROR | %s|\n' "$id" "$desc" "$failed"
		bad=$((bad + 1))
	elif [[ -n "$failed" ]]; then
		printf '| %s | %s | KILLED | %s|\n' "$id" "$desc" "$failed"
		killed=$((killed + 1))
	else
		printf '| %s | %s | SURVIVED | - |\n' "$id" "$desc"
		bad=$((bad + 1))
	fi
	rm -rf "$copy"
}

N=node_prepare_test.sh B=bootstrap_prepare_test.sh U=single_vm_run_test.sh SV=scripts/cluster/single-vm-run.sh
OV=scripts/lib/obsvm.sh GD=scripts/lib/guard.sh BS=scripts/cluster/bootstrap.sh NS=scripts/cluster/node/prepare.sh

echo "| ID | Mutation | Result | First failing check |"
echo "|---|---|---|---|"

# ---- fixed in-VM commands (obsvm.sh)
mut K1 $OV 's/if \[\[ "\$\(sha256sum <"\$f" \| cut -d" " -f1\)" != "\$s" \]\]; then/if false; then/' "$N $B" "node-install: SHA-256 of the root copy not checked"
mut K2 $OV 's/if \[\[ "\$\(sha256sum <"\$f" \| cut -d" " -f1\)" != "\$s" \]\]; then/if [[ "\$(sha256sum <"\$u\/\$n" | cut -d" " -f1)" != "\$s" ]]; then/' "$N $B" "node-install: checks the user stage copy instead of the root copy"
mut K3 $OV 's/\tif \[\[ -e \$f \|\| -L \$f \]\]; then\n/\tif false; then\n/' "$N $B" "node-install: an existing root copy with another hash is overwritten"
mut K4 $OV 's/does not match" >&2; undo; exit 3/does not match" >\&2; exit 3/' "$N $B" "node-install: a failed copy is not removed"
mut K5 $OV 's/\[\[ "\$\(sha256sum <"\$f" \| cut -d" " -f1\)" == "\$s" \]\] \|\| \{ echo "node-run/true || { echo "node-run/' "$N" "node-run: SHA-256 of the node script not checked"
mut K6 $OV 's/b="\$\{OBS_NODE_ROOT:-\}\/var\/lib\/obs-lab\/bin" s=\$1/b="\${OBS_NODE_ROOT:-}\/home\/ubuntu\/obs-lab-stage" s=\$1/' "$N $B" "node-run: runs from the user transfer stage"
mut K7 $OV 's/\[\[ \$n =~ \^\[a-z\]\[a-z0-9-\]\*\[\.\]sh\$ \]\] \|\|/true ||/' "$N" "node-run: script name not restricted (path traversal)"
mut K8 $OV 's/else echo "mismatch \$1\/\$2"; fi/else echo "ok \$1\/\$2"; fi/' "$N $B" "node-check: another hash reported as ok"
mut K9 $OV 's/\[\[ -f \$f && ! -L \$f \]\] \|\| \{ echo "node-run: \$n is not installed"/[[ -e \$f ]] || { echo "node-run: \$n is not installed"/' "$N" "node-run: missing-script check weakened (still requires the hash)"
mut K10 $OV 's/\t\tif \[\[ -e \$p \|\| -L \$p \]\] && ! safe "\$p"; then c=unsafe; fi/\t\ttrue/' "$N $B" "node-check: an unsafe directory above the file ignored"
mut K11 $OV 's/\telif ! safe "\$f"; then echo "unsafe \$1\/\$2"\n//' "$N" "node-check: a right-hash file writable by others reported ok"
mut K12 $OV 's/\tsafe "\$d" \|\| \{ echo "node-install: \$d is not owned by root or is writable by others: nothing copied" >&2; exit 4; \}/\ttrue/' "$N" "node-install: /, /var, /var/lib not checked"
mut K13 $OV 's/\tsafe "\$d" \|\| \{ echo "node-install: \$d is not owned by root or is writable by others: nothing copied" >&2; undo; exit 4; \}/\ttrue/' "$N" "node-install: existing obs-lab directories not checked"
mut K14 $OV 's/\t\t\tsafe "\$f" && continue\n\t\t\techo "node-install: \$d\/\$n is not owned by root or is writable by others: not reused" >&2; undo; exit 4\n/\t\t\tcontinue\n/' "$N" "node-install: a reused root copy not checked"
mut K15 $OV 's/\tsafe "\$p" \|\| \{ echo "node-run: \$p/\ttrue || { echo "node-run: \$p/' "$N $B" "node-run: the path to the script not checked before it runs"
mut K16 $OV 's/-user "\$o" //g' "$N" "safe paths: owner not checked"
mut K17 $OV 's/! -perm -g\+w //g' "$N" "safe paths: group-writable accepted"
# ---- prepare barrier (guard.sh)
mut G1 $GD 's/\[\[ "\$kernel" == "\$OBS_KERNEL" \]\] \|\|/true ||/' "$B" "barrier prepare: running kernel not compared with OBS_KERNEL"
mut G2 $GD 's/\t\t\tobs_health "\$vm" \|\| \{ lab_bootstrap_die "\$vm is owned, not healthy: \$OBS_DETAIL"; return 1; \}\n\t\t\tlocal kernel/\t\t\tlocal kernel/' "$B" "barrier prepare: health (state, cloud-init, sizes, IP) not checked"
mut G3 $GD 's/\t\t\tif \[\[ "\$OBS_CLASS" != owned \]\]; then\n\t\t\t\t\[\[/\t\t\tif false; then\n\t\t\t\t[[/' "$B" "barrier prepare: ownership not required"
mut G4 $GD 's/\t\t\tlab_check_obs_names "\$vm" \|\| return 1\n\t\t\tlab_check_host_closure \|\| return 1\n/\t\t\tlab_check_obs_names "\$vm" || return 1\n/' "$B" "barrier prepare: host closure skipped"
mut G5 $GD 's/\t\t\tvm=\$1\n\t\t\tlab_check_target_identity \|\| return 1\n/\t\t\tvm=\$1\n/' "$B" "barrier prepare: target identity skipped"
mut G6 $GD 's/\t\t\t\(\(\$# == 1\)\) \|\| \{ lab_bootstrap_die "prepare takes one VM"; return 1; \}\n//' "$B" "barrier prepare: more than one VM accepted"
# ---- bootstrap.sh
mut S1 $BS 's/\tbarrier "\$vm" "\$step"\n\tnode_state/\tnode_state/' "$B" "bootstrap: no barrier before P2, P3"
mut S2 $BS 's/\tbarrier "\$vm" "P6 packages"\n/\t:\n/' "$B" "bootstrap: no barrier before P6"
mut S3 $BS 's/\tbarrier "\$vm" "P1 files"\n/\t:\n/' "$B" "bootstrap: no barrier before P1"
mut S6 $BS 's/if lab_guard_bootstrap delete "\$vm" 2>\/dev\/null; then/if true; then/' "$B" "bootstrap: cleanup named without the delete barrier"
mut S7 $BS 's/\t\t\tmismatch\) stop_foreign/\t\t\tmismatch) missing+=("\$i") ;;\n\t\t\tnever) stop_foreign/' "$B" "bootstrap: unexpected root content in P1 treated as missing"
mut S8 $BS 's/\t\tforeign\) stop_foreign "\$vm" "\$step: \$ST_DETAIL" ;;\n/\t\tforeign) ;;\n/' "$B" "bootstrap: foreign state in P2-P4 not stopped by the host"
mut S9 $BS 's/\t\thealthy\) say "\$vm: \$step: healthy, no change"; return 0 ;;\n/\t\thealthy) ;;\n/' "$B" "bootstrap: a healthy step is applied again"
mut S10 $BS 's/for vm in \$\(obs_names\); do \[\[ " \$\* " == \*" \$vm "\* \]\] && targets\+=\("\$vm"\); done/targets=("\$@")/' "$B" "bootstrap: named VMs not put in the canonical order"
mut S11 $BS 's/\t\thealthy\) say "\$vm: P6 packages: healthy, no change"; return 0 ;;\n/\t\thealthy) ;;\n/' "$B" "bootstrap: healthy packages installed again"
mut S12 $BS 's/\t\t\tunsafe\) stop_foreign/\t\t\tunsafe) ;;\n\t\t\tnever) stop_foreign/' "$B" "bootstrap: an unsafe root copy in P1 treated as ok"
mut S13 $BS 's/ OBS_RUNC OBS_PKG_KUBEADM OBS_PKG_KUBELET OBS_PKG_KUBECTL OBS_PKG_CRI_TOOLS OBS_PKG_KUBERNETES_CNI; do/ OBS_RUNC; do/' "$B" "bootstrap: the five package files not copied in P1 (A4)"
mut S14 $BS 's/obs_exec "\$vm" prepare\.sh install "\$\{PKGF\[@\]\}"/obs_exec "\$vm" prepare.sh install "\${PKGS[@]}"/' "$B" "bootstrap: install given no file hashes (A4)"
mut S15 $BS 's/\(\(rc == 4\)\) && die "\$vm: P6 packages refused before the install/((rc == 4)) \&\& return 0; die "\$vm: P6 packages refused before the install/' "$B" "bootstrap: a refused install treated as done (A4)"
# ---- node script: packages from files (amendment A4, T11d)
mut D1 $NS 's/\[\[ "\$\(sha "\$f"\)" == "\$\{p##\*=\}" \]\] \|\| refuse/true || refuse/' "$N" "node: SHA-256 of the root-owned package copy not checked"
mut D2 $NS 's/\[\[ -f \$f && ! -L \$f \]\] \|\| refuse "\$name:/[[ -f \$f ]] || refuse "\$name:/' "$N" "node: a link in place of a package copy accepted"
mut D3 $NS 's/\[\[ "\$got" == "\$\{field#\*=\}" \]\] \|\| refuse/true || refuse/' "$N" "node: control fields not compared"
mut D4 $NS 's/ "Version=\$ver" "Architecture=\$ARCH"; do/ "Version=\$ver"; do/' "$N" "node: architecture of the package file not checked"
mut D5 $NS 's/\t\tcheck_plan "\$\{missing\[@\]\}" -- "\$@"\n/\t\t:\n/' "$N $B" "node: no simulated install before the install"
mut D6 $NS 's/\[\[ \$line =~ \^Inst\\ \[\^\\ \]\+\\ \\\[ \]\] && refuse/false \&\& refuse/' "$N" "node: an upgrade in the simulation accepted"
mut D7 $NS 's/\[\[ -n \$want \]\] \|\| refuse "simulated install adds/true || refuse "simulated install adds/' "$N $B" "node: another package in the simulation not refused as such"
mut D8 $NS 's/\[\[ "\$ver" == "\$want" \]\] \|\| refuse/true || refuse/' "$N $B" "node: version in the simulation not compared"
mut D9 $NS 's/Purg\\ \*\) refuse "simulated install removes/Purg\\ *) : "simulated install removes/' "$N" "node: a removal in the simulation accepted"
mut D10 $NS 's/ \|\|\n\t\trefuse "simulated install \[/ || true ||\n\t\trefuse "simulated install [/' "$N $B" "node: the simulated set not compared with the missing packages"
mut D11 $NS 's/\t\t\t\*\) refuse "the install would download: \$line" ;;\n/\t\t\t*) : ;;\n/' "$N $B" "node: a download in the plan accepted"
mut D12 $NS 's/install -y --no-download --no-install-recommends "\$\{files\[@\]\}"/install -y --no-install-recommends "\${files[@]}"/' "$N $B" "node: real install without --no-download"
mut D13 $NS 's/\[\[ \$p == hold:\* \]\] \|\| missing\+=\("\$p"\)/missing+=("\${p#hold:}")/' "$N" "node: on a retry the installed packages expected in the plan"
mut D14 $NS 's/\(\(rc == 0\)\) \|\| die "apt-get install exit/true || die "apt-get install exit/' "$N $B" "node: a failed install not fatal"
mut D15 $NS 's/\[\[ -z \$LOG_FETCH \]\] \|\| fail/true || fail/' "$N $B" "node: a package fetched despite --no-download accepted"
mut D16 $NS 's/install -y --no-download --no-install-recommends "\$\{files\[@\]\}" >>"\$log"/install -y --no-download "\${files[@]}" >>"\$log"/' "$N $B" "node: real install without --no-install-recommends"
mut D17 $NS 's/\tapt-mark hold "\$\{@%%=\*\}" >\/dev\/null\n/\t:\n/' "$N $B" "node: packages not held"
mut D18 $NS 's/\t\tcheck_files "\$@"\n/\t\t:\n/' "$N" "node: package copies and control fields not checked"
mut D19 $NS 's/install -s --no-download --no-install-recommends "\$\{files\[@\]\}"/install -s --no-download --no-install-recommends "\${files[@]:1}"/' "$N $B" "node: simulation of four files only"
# ---- node script: review findings F1-F7 (2026-12-22)
mut D20 $NS 's/apt-get -o DPkg::Lock::Timeout=300 "\$\{APT_ARCHIVES\[@\]\}" install/apt-get -o DPkg::Lock::Timeout=300 install/' "$N $B" "node: real install with apt's default archive directory (F1)"
mut D21 $NS 's/\t\tnew_archives\n/\t\tAPT_ARCHIVES=()\n/' "$N $B" "node: no archive directory of its own for the attempt (F1)"
mut D22 $NS 's/\tmkdir -m 0700 "\$d\/partial"\n//' "$N $B" "node: archive directory without partial/ (F1; the fake requires it as this lab's chosen setup, not as a shown property of real apt)"
mut D23 $NS 's/\td="\$base\/\$\(date -u \+%Y%m%dT%H%M%SZ\)-\$\$"\n\tmkdir -m 0700 "\$d" \|\|(.*)\n\tmkdir -m 0700 "\$d\/partial"/\td="\$base\/fixed"\n\tmkdir -p -m 0700 "\$d" ||$1\n\tmkdir -p -m 0700 "\$d\/partial"/' "$N" "node: one archive directory reused by every attempt (F1)"
mut D24 $NS 's/\t\t\tConf\\ \*\)\n/\t\t\tNoConf\\ *)\n/' "$N" "node: configuration lines of the simulation ignored (F3)"
mut D25 $NS 's/\[\[ "\$ver" == "\$want" \]\] \|\| refuse "simulated configuration/true || refuse "simulated configuration/' "$N" "node: version in a configuration line not compared (F3)"
mut D26 $NS 's/\telif \(\(arc != 0\)\); then die/\telif false; then die/' "$N $B" "node: dpkg --audit exit status ignored (F4)"
mut D27 $NS 's/\(\(qrc <= 1\)\) \|\| die/true || die/' "$N" "node: a dpkg-query error taken as not installed (F4)"
mut D28 $NS 's/holds="\$\(apt-mark showhold 2>\/dev\/null\)" \|\| die "apt-mark showhold failed: holds unknown"/holds="\$(apt-mark showhold 2>\/dev\/null || true)"/' "$N" "node: apt-mark showhold failure ignored (F4)"
mut D29 $NS 's/\[\[ -z \$fetched \]\] \|\| BAD/true || BAD/' "$N $B" "node: a fetch seen by an earlier attempt forgotten on retry (F5)"
mut D30 $NS 's/\t\t\tif \[\[ \$owned == \*" \$p "\* \]\]; then/\t\t\tif true; then/' "$N" "node: a package at its pin accepted without an install by this lab (F2)"
mut D31 $NS 's/\t\tprintf \x27obs-lab: submitted: %s\\nobs-lab: missing: %s\\n\x27 "\$\*" "\$\{missing\[\*\]\}" >"\$log"\n/\t\t: >"\$log"\n/' "$N $B" "node: install log without the submission record (F2, SF1)"
mut D32 $NS 's/packages: nothing installed this run; the five are at their pins, installed by an earlier attempt of this step \(its log records the install\), and now held/packages: the five installed from the checked files and held/' "$N" "node: hold-only retry claims an install from the files (F2)"
mut D33 $NS 's/ \|\| \$uri == "file:\$p" \|\| \$uri == "file:\/\/\$p" \]\] && ok=1/ ]] \&\& ok=1/' "$N $B" "node: a submitted file listed as a file: URI refused (F6)"
mut S16 $BS 's/\twhile IFS= read -r line; do say "\$vm: P8: \$line"; done <<<"\$report"\n/\t:\n/' "$B" "bootstrap: P8 report discarded (F7)"
# ---- node script and bootstrap: second review (2026-12-24, SF1-SF4)
mut D34 $NS 's/\t\t\tif \[\[ \$owned == \*" \$p "\* \]\]; then/\t\t\tif [[ \$owned == *" \${p%=*}="* ]]; then/' "$N" "node: an installed record with another SHA-256 accepted (prefix match) (SF1)"
mut D35 $NS 's/\[\[ \$tok =~ \$LOG_TOKEN_RE \]\] \|\|/true ||/' "$N" "node: a malformed submission record (empty SHA-256) accepted as such (SF1)"
mut D36 $NS 's/\t\t\tif \[\[ \$owned == \*" \$p "\* \]\]; then/\t\t\tif [[ "\$owned \$submitted" == *" \$p "* ]]; then/' "$N" "node: a submission alone (failed attempt) taken as an install by this lab (SF1)"
mut D37 $NS 's/\tfor log in \$\{LOGS\[@\]\+"\$\{LOGS\[@\]\}"\}; do\n/\tfor log in \${LOGS[@]+"\${LOGS[\${#LOGS[@]} - 1]}"}; do\n/' "$N" "node: only the newest install log read (SF2)"
mut D38 $NS 's/(mapfile -t lines 2>\/dev\/null <"\$log" \|\| )die "cannot read install log [^\n]*\n/${1}return 0\n/' "$N" "node: an unreadable install log read as clean (SF2)"
mut D39 $NS 's/\[\[ -n \$ok \|\| -n \$LOG_FETCH \]\] \|\| LOG_FETCH=\$line/[[ -n \$LOG_FETCH ]] || LOG_FETCH=\$line/' "$N" "node: acquisition of a submitted local file taken as a fetch (SF2)"
mut D40 $NS 's/\t\t\telif \[\[ \$line == Get:\* \]\]; then/\t\t\telif [[ \$line =~ ^Get:[0-9]+\\ [a-z]+:\/\/ ]]; then/' "$N" "node: only plain scheme://  Get: lines taken as a fetch (SF2)"
mut D41 $NS 's/\t\t\t\[\[ " \$\{missing\[\*\]\} " == \*" \$n "\* \]\] \|\| continue\n/\t\t\ttrue || continue\n/' "$N $B" "node: installed records for packages installed before the attempt (SF1)"
mut D42 $NS 's/\t\t\t\[\[ " \$\{missing\[\*\]\} " == \*" \$n "\* \]\] \|\| continue\n/\t\t\t[[ " \${missing[*]} " == *" \$n "* \&\& \$rc == 0 ]] || continue\n/' "$N $B" "node: no installed records after a partial apt failure (SF1)"
mut D43 $NS 's/\[\[ \$st != "installed \$\(cut -d= -f2 <<<"\$p"\)" \]\] \|\| echo "obs-lab: installed:/echo "obs-lab: installed:/' "$N" "node: installed record written without checking the package is at its pin (SF1)"
mut D44 $NS 's/\t\t\telif \[\[ \$line == "obs-lab: "\* \]\]; then\n\t\t\t\tLOG_BAD=[^\n]*\n//' "$N" "node: records before apt-get returned not refused (SF1)"
mut D45 $NS 's/\t\tLC_ALL=C DEBIAN_FRONTEND/\t\tDEBIAN_FRONTEND/' "$N $B" "node: real install without LC_ALL=C (SF2)"
mut D46 $NS 's/\tLC_ALL=C apt-get "\$\{APT_ARCHIVES\[\@\]\}" install -s/\tapt-get "\${APT_ARCHIVES[\@]}" install -s/' "$N $B" "node: simulation without LC_ALL=C (SF2)"
# ---- third review (2026-12-29)
mut D47 $NS 's/\[\[ \$LOG_MISSING == \*" \$\{tok%%=\*\} "\* \]\] \|\| kept/true; kept/' "$N" "node: an earlier install still counts after a later log found the package missing (R3-1)"
mut D48 $NS 's/LC_ALL=C sort <<<"\$list"/LC_ALL=C sort -r <<<"\$list"/' "$N" "node: install logs read newest first (R3-1)"
mut D49 $NS 's/\[\[ -z \$last \|\| \$now > \$last \]\] \|\|/true ||/' "$N" "node: a new log older than the newest one accepted (R3-1)"
mut D50 $NS 's/ \|\| die "cannot list the install logs in [^\n]*\n/ || true\n/' "$N" "node: a log directory that cannot be listed read as no logs (R3-4)"
mut D51 $NS 's/\[\[ -d \$d && -x \$d \]\] \|\| die/true || die/' "$N" "node: a log directory hidden by its parent read as no logs (R3-4)"
mut D52 $NS 's/\[\[ \$\{log##\*\/\} =~ \$LOG_NAME_RE \]\] \|\| die/true || die/' "$N" "node: a log name without a time accepted (R3-1)"
mut P27 $NS 's/\t\t\t\*\) die "report: dpkg-query failed for/\t\t\t*) echo "package \${p%%=*}: absent" ;; x) die "report: dpkg-query failed for/' "$N" "node: P8 reports a dpkg-query error as absent (SF3)"
mut P28 $NS 's/holds="\$\(apt-mark showhold 2>\/dev\/null\)" \|\| die "report: apt-mark showhold failed"/holds="\$(apt-mark showhold 2>\/dev\/null)" || true/' "$N" "node: P8 ignores a failing apt-mark showhold (SF3)"
mut P29 $NS 's/ \|\| die "report: dpkg-query failed to list the installed packages"/ || true/' "$N $B" "node: P8 ignores a failing package list (SF3)"
mut S17 $BS 's/\twhile IFS= read -r line; do say "\$vm: P8: \$line"; done <<<"\$report"\n/\twhile IFS= read -r line; do\n\t\tsay "\$vm: P8: \$line"\n\t\t[[ \$line != "installed packages:" ]] || break\n\tdone <<<"\$report"\n/' "$B" "bootstrap: P8 inventory rows discarded after the heading (SF4)"
mut S18 $BS 's/\twhile IFS= read -r line; do say "\$vm: P8: \$line"; done <<<"\$report"\n/\twhile IFS= read -r line; do [[ \$line == "kubectl "* || \$line == "cri-tools "* ]] || say "\$vm: P8: \$line"; done <<<"\$report"\n/' "$B" "bootstrap: P8 inventory rows of kubectl and cri-tools dropped (R3-3)"
# ---- final review of T11d (2026-12-30)
mut D53 $NS 's/\$uri == "file:\$p" \|\|/\$uri == file:* ||/' "$N" "node: any file: URI accepted by the download check (F2)"
mut D54 $NS 's/\$uri == "\$p" \|\|/\$uri == \/* ||/' "$N" "node: any local path accepted by the download check (F2)"
mut D55 $NS 's/\$uri == "\$p" \|\|/\${uri##*\/} == "\${p##*\/}" ||/' "$N" "node: a file of the same name in another directory accepted by the download check (F2)"
mut D56 $NS 's/\[\[ \$line =~ \$URI_RECORD_RE \]\] \|\| refuse [^\n]*/[[ \$line =~ \$URI_RECORD_RE ]] || continue/' "$N" "node: a line the download check does not understand skipped"
mut D57 $NS 's/2>"\$out\.uris-stderr\.txt" \|\|\n\t\trefuse/2>"\$out.uris-stderr.txt" ||\n\t\t: refuse/' "$N" "node: a failing download check ignored"
mut D58 $NS 's/\[\[ -z \$ok \]\] \|\| continue/[[ -z \$ok ]] || break/' "$N" "node: only the first record of the download check judged"
mut D59 $NS 's/>"\$out\.uris\.txt" 2>"\$out\.uris-stderr\.txt"/2>"\$out.uris-stderr.txt" >"\$out.uris.txt" 2>\&1/' "$N" "node: warnings of the download check judged as records"
mut D60 $NS 's/ \[\^\[:space:\]\]\+ \[0-9\]\+\( \(\[A-Za-z0-9\]\+:\[0-9A-Fa-f\]\+\)\?\)\?\\\$"/"/' "$N" "node: only the quoted URI of a record checked, not the rest of the line"
# Review of 5ca52f5: whitespace in a record's name; a read error is not the end.
mut D61 $NS 's/\[\^\[:space:\]\]\+ \[0-9\]/[^ ]+ [0-9]/' "$N" "node: a tab accepted in the name of a download check record"
mut D62 $NS 's/uris="\$\(cat "\$out\.uris\.txt"\)" \|\| die [^\n]*/uris="\$(cat "\$out.uris.txt")" || true/' "$N" "node: a failed read of the download check's records taken as their end"
mut P30 $NS 's/awk \x27\$1 == "installed" \{print/awk \x27{print/' "$N" "node: P8 inventory lists removed packages (F3)"
# ---- node script (prepare.sh)
mut P11 $NS 's/BAD\+=\("\$name installed at \$\{st#installed \}, pinned \$ver"\)/TODO+=("\$name")/' "$N $B" "node: package at another version treated as missing"
mut P12 $NS 's/if \[\[ -n \$audit \]\]; then BAD\+=/if false; then BAD+=/' "$N" "node: unfinished dpkg work ignored"
mut P13 $NS 's/\[\[ "\$v" == "v\$1" \]\] \|\| BAD/true || BAD/' "$N $B" "node: containerd version not compared"
mut P14 $NS 's/\[\[ \$CLASS == foreign \]\] && refuse "runtime: \$DETAIL"/:/' "$N" "node: runtime does not refuse foreign state"
mut P15 $NS 's/\[\[ -z "\$\(swapon --show --noheadings 2>\/dev\/null\)" \]\] \|\|/true ||/' "$N" "node: active swap accepted"
mut P16 $NS 's/\$\{def\/SystemdCgroup = false\/SystemdCgroup = true\}/\${def}/' "$N" "node: SystemdCgroup not set"
mut P19 $NS 's/CNI_REQUIRED="bridge host-local loopback portmap"/CNI_REQUIRED="bridge host-local loopback"/' "$N" "node: portmap dropped from the required CNI plugins"
mut P20 $NS 's/! grep -qx \/opt\/cni\/bin\/flannel <<<"\$files" \|\| refuse/true || refuse/' "$N" "node: flannel binary from the package accepted"
mut P21 $NS 's/<<<"\$dump" \|\|\n\t\trefuse "containerd.s effective CNI/<<<"\$dump" || true ||\n\t\trefuse "containerd effective CNI/' "$N" "node: containerd CNI directory not checked"
mut P23 $NS 's/apt-get -o DPkg::Lock::Timeout=300 /apt-get /' "$N" "node: no apt lock timeout"
mut P24 $NS 's/\[\[ \$CLASS == foreign \]\] && refuse "packages: \$DETAIL"/:/' "$N" "node: install does not refuse foreign package state"
mut P25 $NS 's/\[\[ \$CLASS == foreign \]\] && refuse "kernel: \$DETAIL"/:/' "$N" "node: kernel does not refuse foreign state"
mut P26 $NS 's/\[\[ \$CLASS == healthy \]\] \|\| fail "packages after the install/true || fail "packages after the install/' "$N" "node: versions and holds not verified after the install"

# ---- single-VM run (T13a): single-vm-run.sh
mut R1 $SV 's/\[\[ \$rev == "\$1" \]\] \|\| early/true || early/' "$U" "single-vm: any revision accepted" local
mut R2 $SV 's/\[\[ -z \$tree \]\] \|\| early/true || early/' "$U" "single-vm: a working tree that is not clean accepted" tree
mut R3 $SV 's/\[\[ -z \$\{!v\+x\} \]\] \|\| early/true || early/' "$U" "single-vm: inherited settings accepted" local
mut R4 $SV 's/\[\[ \$IN_STOP == no \]\] \|\| exit 1\n\tENDED=yes/return 0\n\tENDED=yes/' "$U" "single-vm: a stop only prints and continues" "disk busy"
mut R5 $SV 's/\(\(rc == want\)\) \|\| stop/true || stop/' "$U" "single-vm: exit codes of observations not checked" "show pgrep"
mut R6 $SV 's/expect "\$\(for v in \$\(obs_names\); do echo "vms: \$v: absent"; done\)" "[^"]*"\n/\n/' "$U" "single-vm: exit 1 of status taken as three absent VMs" present
mut R7 $SV 's/\towned \|\| stop "ownership/\ttrue || stop "ownership/' "$U" "single-vm: ownership not checked before a read" "foreign unmarked"
mut R8 $SV 's/obs_classify "\$VM" && \[\[ \$OBS_CLASS == owned \]\]/obs_classify "\$VM"/' "$U" "single-vm: any classification read as owned" "foreign unmarked"
mut R9 $SV 's/\[\[ \$OTHERS == "\$BEFORE" \]\] \|\|/true ||/' "$U" "single-vm: other VMs not compared" "other cp"
mut R10 $SV 's/select\(\.name != \$n\)/select(.name | startswith("w") or startswith("c") | not)/' "$U" "single-vm: the other obs VMs left out of the comparison" cp
mut R11 $SV 's/vms\.sh" create "\$VM"/vms.sh" create/' "$U" "single-vm: create without a name" pass
mut R12 $SV 's/expect "\$lab_a"[^\n]*\n/\n/' "$U" "single-vm: files not compared around the second prepare" content
mut R13 $SV 's/if \(\$t eq "f" && \$h\)/if (0)/' "$U" "single-vm: snapshots without content hashes" "pass content"
mut R14 $SV 's/expect "\$state_a"[^\n]*\n/\n/' "$U" "single-vm: service, holds and packages not compared around the second prepare" restart
mut R15 $SV 's/for s in "P1 files"[^\n]*\n/\n/' "$U" "single-vm: a second prepare that changes something accepted" resume
mut R16 $SV 's/has_line ActiveState=inactive\n/\n/' "$U" "single-vm: a starting kubelet accepted" kubelet
mut R17 $SV 's/expect "\$lists"[^\n]*\n/\n/' "$U" "single-vm: apt lists not compared" lists
mut R18 $SV 's/>"\$EV\/\$1" \|\| stop "cannot write/>"\$EV\/\$1" || : "cannot write/' "$U" "single-vm: evidence that cannot be written ignored" write
mut R19 $SV 's/^trap interrupted INT TERM HUP\n//m' "$U" "single-vm: a signal not recorded" signal
mut R20 $SV 's/\$! == 2 or die "\$p: \$!\\n"; //' "$U" "single-vm: an unreadable path taken as absent" unreadable
mut R21 $SV 's/^umask 077$/umask 022/m' "$U" "single-vm: evidence readable by others" pass
mut R22 $SV 's/1\) echo idle ;;/*) echo idle ;;/' "$U" "single-vm: a failing or busy process query taken as idle" "busy pgrep"
mut R23 $SV 's/^put RESULT\.txt "PASSED/result "PASSED/m' "$U" "single-vm: a pass reported although its result was not written" result
mut R24 $SV 's/if obs_inv_has "\$v"; then stop/if false; then stop/' "$U" "single-vm: preexisting obs VM at first inventory" initial
mut R25 $SV 's/if ! obs_inv_has "\$VM" \|\| ! owned; then stop/if false; then stop/' "$U" "single-vm: final ownership not checked" lost
mut R26 $SV 's/\t\[\[ \$script == "\$G_AUDIT" \|\| -n \$OUT \]\] \|\| stop[^\n]*\n//' "$U" "single-vm: empty guest observation accepted" empty
mut R27 $SV 's/if \(\$ARGV\[0\] eq "\/var\/lib\/obs-lab"\)/if (0)/' "$U" "single-vm: package payloads not compared" payload
mut R28 $SV 's/ \/home\/ubuntu\/obs-lab-stage//' "$U" "single-vm: transfer stage not compared" stage
mut R29 $SV 's/\(cd "\$EV" && shasum -a 256 -c "\$EV\.sha256" >\/dev\/null\) \|\|/true ||/' "$U" "single-vm: final evidence hashes not verified" "missing altered"
mut R30 $SV 's/kill -TERM -- "-\$worker" 2>\/dev\/null \|\| true/true/' "$U" "single-vm: worker group not stopped on a signal" signal
mut R31 $SV 's/^service_identity\n//mg' "$U" "single-vm: containerd identity not required" pid
mut R32 $SV 's/ GIT_INDEX_FILE GIT_COMMON_DIR MULTIPASS_SERVER_ADDRESS//' "$U" "single-vm: new redirects accepted" local
mut R33 $SV 's/\(\(rc == 1\)\) \|\| stop/((rc != 0)) || stop/' "$U" "single-vm: failed archive scan accepted" scan
mut R34 $SV 's/--porcelain --untracked-files=all/--porcelain/' "$U" "single-vm: untracked-files setting not forced" tree
mut R35 $SV 's/^\) <\/dev\/null &$/) \&/m' "$U" "single-vm: the background workflow can read the terminal" stdin

echo
echo "mutations: $total, killed: $killed, survived, error or not applied: $bad"
[[ $bad -eq 0 ]]
