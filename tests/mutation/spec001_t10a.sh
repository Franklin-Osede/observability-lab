#!/usr/bin/env bash
# shellcheck disable=SC2016 # perl substitutions are single-quoted on purpose: "$" must reach perl literally
# Mutation tests for SPEC-001 T10a (typed parser, host closure, fetch-inputs
# redirect policy, create/delete barrier, vms.sh). Not part of `make check`.
#
# Each mutation disables or weakens one check in a copy of the tree (never in
# the working tree), then runs the listed tests from that copy. A mutation is
# KILLED when at least one of them fails, SURVIVED otherwise. A mutation whose
# pattern does not match is reported as NOT APPLIED and counts as a failure.
# Prints a table: id | mutation | result | failing tests. Exit 0 only if every
# mutation is applied and killed. MUT_DRY=1 only checks that each one applies.
# MUT_ONLY="ID ID" runs only those, so the suite can be split into parts.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

total=0 killed=0 bad=0

# mut ID FILE PERL-SUBSTITUTION "TESTS" DESCRIPTION
mut() {
	local id="$1" file="$2" expr="$3" tests="$4" desc="$5" copy="$WORK/$1" t failed=""
	[[ -z "${MUT_ONLY:-}" || " $MUT_ONLY " == *" $id "* ]] || return 0
	total=$((total + 1))
	mkdir -p "$copy"
	cp -R "$ROOT/scripts" "$ROOT/tests" "$ROOT/cluster" "$ROOT/deploy" "$ROOT/Makefile" "$copy/"
	perl -0pi -e "$expr" "$copy/$file"
	if cmp -s "$ROOT/$file" "$copy/$file"; then
		printf '| %s | %s | NOT APPLIED | - |\n' "$id" "$desc"
		bad=$((bad + 1)); rm -rf "$copy"; return
	fi
	if [[ -n "${MUT_DRY:-}" ]]; then printf '| %s | %s | applied (dry run) | - |\n' "$id" "$desc"; rm -rf "$copy"; return; fi
	for t in $tests; do
		bash "$copy/tests/$t" >"$copy/$t.out" 2>&1 || failed+="$t "
	done
	if [[ -n "$failed" ]]; then
		printf '| %s | %s | KILLED | %s|\n' "$id" "$desc" "$failed"
		killed=$((killed + 1))
	else
		printf '| %s | %s | SURVIVED | - |\n' "$id" "$desc"
		bad=$((bad + 1))
	fi
	rm -rf "$copy"
}

P=pins_test.sh F=fetch_inputs_test.sh V=vms_test.sh G=guard_test.sh
CD=scripts/lib/cluster-def.sh PN=scripts/lib/pins.sh OV=scripts/lib/obsvm.sh GD=scripts/lib/guard.sh
FE=scripts/cluster/fetch-inputs.sh FL=scripts/lib/fetch.sh VM=scripts/cluster/vms.sh

echo "| ID | Mutation | Result | Failing tests |"
echo "|---|---|---|---|"

# ---- typed parser (cluster-def.sh)
mut T1 $CD "s/^LAB_CLUSTER_DEF_LINE_RE=.*\$/LAB_CLUSTER_DEF_LINE_RE='^([A-Z][A-Z0-9_]*)=(.*)\\\$'/m" "$P $G" "parser: any characters accepted in values"
mut T2 $CD 's/if \[\[ "\$v" == \*latest\* \|\| "\$v" == \*current\* \]\]; then/if false; then/' "$P" "parser: floating aliases (latest, current) accepted"
for t in name cpus size cidr sha256 fpr kernel semver debver path digest image; do
	mut "T-$t" $CD "s/^(\t\t$t\) )\[\[ [^\n]*\]\] ;;\$/\${1}true ;;/m" "$P $G" "parser: type $t not validated"
done
mut T3 $CD 's/ && "\$\{BASH_REMATCH\[1\]\}" == "\$host"//' "$P" "parser: URL host not checked"
mut T4 $CD 's/\[\[ "\$v" =~ \/release-\[0-9\]\{8\}\/\[\^\/\]\+\\\.img\$ \]\] \|\|/true ||/' "$P" "parser: image URL not required in a dated release directory"
mut T5 $CD 's/lab_def_type "\$key" >\/dev\/null \|\|/true ||/' "$P $G" "parser: unknown keys accepted"
mut T6 $CD 's/\[\[ "\$seen" != \*" \$key "\* \]\] \|\|/true ||/' "$P $G" "parser: duplicate keys accepted"
mut T7 $CD 's/\[\[ "\$seen" == \*" \$k "\* \]\] \|\| \{ lab_cluster_def_fail "\$file: missing key/true || { lab_cluster_def_fail "\$file: missing key/' "$P $G" "parser: missing keys of a requested group accepted"
# ---- host closure (pins.sh)
mut C1 $PN 's/lab_read_cluster_def "\$LAB_CLUSTER_DEF_FILE" definition sizes pins/lab_read_cluster_def "\$LAB_CLUSTER_DEF_FILE" definition sizes/' "$P $V" "closure: pins group not required"
mut C2 $PN 's/if \[\[ "\$got" != "\$\{!sv\}" \]\]; then/if false; then/' "$P" "closure: cached file SHA-256 not compared"
mut C3 $PN 's/\t\tif \[\[ -L "\$f" \|\| ! -f "\$f" \]\]; then/\t\tif [[ ! -f "\$f" ]]; then/' "$P" "closure: cached file may be a symlink"
mut C4 $PN 's/if \[\[ "\$\(lab_sha256_file "\$f"\)" != "\$OBS_FLANNEL_MANIFEST_SHA256" \]\]; then/if false; then/' "$P" "closure: flannel manifest SHA-256 not compared"
mut C5 $PN 's/if \[\[ "\$images" != "\$want" \]\]; then/if false; then/' "$P" "closure: flannel manifest images not compared with the pins"
# ---- download policy (scripts/lib/fetch.sh since T10b; used by fetch-inputs.sh)
mut F1 $FL 's/if ! _lf_in "\$rh" "\$redir"; then/if false; then/' "$F" "fetch: redirect host allowlist not applied"
mut F2 $FL 's/if ! \[\[ "\$loc" =~ \^https:\/\/\(\[\^\/\]\+\)\/ \]\]; then/if ! [[ "\$loc" =~ ^[a-z]*:?\/?\/?([^\/]*)\/ ]]; then/' "$F" "fetch: non-https or relative redirects accepted"
mut F3 $FL 's/\(\(hop <= LAB_FETCH_MAX_HOPS\)\) \|\|/true ||/' "$F" "fetch: redirect count not limited"
mut F4 $FL 's/\[\[ "\$got" == "\$want" \]\] \|\| \{ rm -f "\$part"/true || { rm -f "\$part"/' "$F" "fetch: downloaded SHA-256 not compared"
mut F5 $FL 's/curl -q --globoff --proto =https --tlsv1\.2 --max-redirs 0 --connect-timeout 15 \\\n/curl -q --globoff --tlsv1.2 --max-redirs 0 --connect-timeout 15 \\\n/' "$F" "fetch: curl not restricted to https"
mut F6 $FL 's/--max-redirs 0 --connect-timeout 15 \\\n/--location --connect-timeout 15 \\\n/' "$F" "fetch: curl follows redirects itself"
mut F7 $FE 's/if \[\[ -f "\$dest" && ! -L "\$dest" && /if false \&\& [[ -f "\$dest" \&\& ! -L "\$dest" \&\& /' "$F" "fetch: already-cached inputs downloaded again"
mut F8 $FE 's/\[\[ " \$\{LAB_CLUSTER_DEF_FILE_INPUTS\[\*\]\} " == \*" \$p "\* \]\] \|\| die/true || die/' "$F" "fetch: unknown input names accepted"
# ---- Kubernetes package files (amendment A4)
mut A1 $CD 's/\n\tOBS_PKG_KUBEADM OBS_PKG_KUBELET OBS_PKG_KUBECTL OBS_PKG_CRI_TOOLS OBS_PKG_KUBERNETES_CNI\)\n/)\n/' "$P" "file inputs: the package files left out"
mut A2 $CD 's/OBS_IMAGE OBS_CONTAINERD OBS_CONTAINERD_UNIT/OBS_IMAGE OBS_K8S_APT_KEY OBS_CONTAINERD OBS_CONTAINERD_UNIT/' "$P $F" "file inputs: the apt key back as one after T11d"
mut A3 $CD 's/\n\tOBS_PKG_KUBEADM_SHA256 OBS_PKG_KUBELET_SHA256 OBS_PKG_KUBECTL_SHA256\n/\n/' "$P" "pins: package hashes not required"
mut A4 $CD 's/name=cri-tools/name=cri_tools/' "$P" "package URL: wrong package name"
mut A5 $CD 's/\$\{!1\}_arm64\.deb"/\$\{!1\}_amd64.deb"/' "$P" "package URL: another architecture"
mut A6 $CD 's/OBS_PKG_\*\) lab_def_url_host OBS_K8S_APT_REPO/OBS_PKG_*) lab_def_url_host OBS_RUNC_URL/' "$F" "fetch: package initial host taken from another input"
mut A7 $FE 's/\tOBS_PKG_\*\) echo "prod-cdn/\tOBS_PKG_NONE) echo "prod-cdn/' "$F" "fetch: no redirect host for the packages"
mut A8 $FE 's/OBS_CONTAINERD \| OBS_RUNC\) echo/OBS_CONTAINERD | OBS_RUNC | OBS_PKG_*) echo/' "$F" "fetch: GitHub redirect hosts accepted for the packages"
# ---- bootstrap barrier (guard.sh)
mut B1 $GD 's/\t\tcreate\)\n\t\t\tlab_check_target_identity \|\| return 1\n/\t\tcreate)\n/' "$V" "barrier create: target identity skipped"
mut B2 $GD 's/\t\t\tlab_check_host_closure \|\| return 1\n/\n/' "$V" "barrier create: host closure skipped"
mut B3 $GD 's/obs_health "\$vm" \|\| \{ lab_bootstrap_die "\$vm is owned, not healthy/true || { lab_bootstrap_die "\$vm is owned, not healthy/' "$V" "barrier create: owned but unhealthy VM accepted"
mut B4 $GD 's/\[\[ " \$\{OBS_TO_LAUNCH\[\*\]\} " == \*" \$1 "\* \]\] \|\|/true ||/' "$V" "barrier create: target not re-checked as absent"
mut B5 $GD 's/\t\tdelete\)\n\t\t\tlab_check_target_identity \|\| return 1\n/\t\tdelete)\n/' "$V" "barrier delete: target identity skipped"
mut B6 $GD 's/\t\t\tlab_check_obs_names "\$@" \|\| return 1\n/\n/' "$V" "barrier delete: names not checked"
mut B7 $GD 's/if \[\[ "\$OBS_CLASS" != owned \]\]; then\n\t\t\t\t\t\[\[ "\$OBS_CLASS" == absent \]\]/if false; then\n\t\t\t\t\t[[ "\$OBS_CLASS" == absent ]]/' "$V" "barrier delete: ownership not required"
mut B8 $GD 's/obs_check_ip "\$vm" "\$info" \|\| \{ lab_bootstrap_die/true || { lab_bootstrap_die/' "$V" "barrier delete: private IPv4 not required"
mut B9 $GD 's/\[\[ "\$seen" != \*" \$n "\* \]\] \|\|/true ||/' "$V" "names: a VM named twice accepted"
mut B10 $GD 's/obs_size_prefix "\$n" >\/dev\/null \|\|/[[ "\$names" == *" \$n "* ]] ||/' "$V" "names: grouped names accepted"
# ---- VM helpers (obsvm.sh)
mut O1 $OV 's/if ! out="\$\(multipass list --format json 2>\/dev\/null\)"; then/out="\$(multipass list --format json 2>\/dev\/null)"; if false; then/' "$V" "inventory: multipass list failure ignored"
mut O2 $OV 's/! jq -e .\(\.list \| type\) == "array"/! jq -e '"'"'true or (.list | type) == "array"/' "$V" "inventory: structure not validated"
mut O3 $OV 's/\n\t\tand \(\(\.list \| map\(\.name\) \| length\) == \(\.list \| map\(\.name\) \| unique \| length\)\)//' "$V" "inventory: duplicate names accepted"
mut O3b $OV 's/! jq -es .length == 1. <<<"\$out" >\/dev\/null 2>&1 \|\|/false ||/' "$V" "inventory: two inventory documents accepted"
mut O4 $OV 's/if \(\(rc != 0\)\); then OBS_CLASS=unverifiable/if ((rc != 0)); then OBS_CLASS=unmarked/' "$V" "classify: read failure reported as unmarked"
mut O5 $OV 's/if \[\[ "\$state" != Running \]\]; then/if false; then/' "$V" "classify: stopped VMs not distinguished"
mut O6 $OV 's/if \[\[ "\$digest" == "\$\(obs_expected_digest "\$vm"\)" \]\]; then/if [[ -n "\$digest" ]]; then/' "$V" "classify: marker digest not compared (any marker owned)"
mut O7 $OV "s/printf 'obs-lab %s %s\\\\n' \"\\\$1\" \"\\\$OBS_TOKEN\"/printf 'obs-lab %s %s\\\\n' cp \"\\\$OBS_TOKEN\"/" "$V" "marker: not bound to the VM name"
mut O8 $OV 's/grep -qx .status: done. <<<"\$ci" \|\|/true ||/' "$V" "health: cloud-init status not checked"
mut O9 $OV 's/if \[\[ "\$cpu" != "\$\{!want_cpu\}" \]\]; then/if false; then/' "$V" "health: CPU count not checked"
mut O10 $OV 's/if ! obs_size_ok "\$mem"/if false \&\& ! obs_size_ok "\$mem"/' "$V" "health: memory not checked"
mut O11 $OV 's/if ! obs_size_ok "\$disk"/if false \&\& ! obs_size_ok "\$disk"/' "$V" "health: disk not checked"
mut O12 $OV 's/ && b <= w\)/)/' "$V" "health: size above the pinned value accepted"
mut O13 $OV 's/obs_check_ip "\$vm" "\$info" \|\| \{ OBS_DETAIL=/true || { OBS_DETAIL=/' "$V" "health: private IPv4 not checked"
mut O14 $OV 's/\tif ! mkdir "\$lock" 2>\/dev\/null; then/\tmkdir -p "\$lock"; if false; then/' "$V" "lock: an existing lock is not respected"
mut O15 $OV 's/\[\[ -n "\$\(find "\$f" -maxdepth 0 -perm 600 2>\/dev\/null\)" \]\] \|\|/true ||/' "$V" "token: permissions not checked"
mut O16 $OV "s/awk -v n=\"\\\$1\" '\\\$3 == \"launch\"/awk -v n=\"\\\$1\" '\\\$3 == \"never\"/" "$V" "intents: launch entries never found"
mut O17 $OV 's/printf .%s %s %s %s\\n. "\$\(date -u \+%Y-%m-%dT%H:%M:%SZ\)" "\$OBS_RUN_ID" "\$1" "\$2" >>/: >>/' "$V" "intents: entries not written"
mut O18 $OV 's/\n\t\tand all\(\.list\[\]; \(\.name \| length\) > 0 and \(\.state \| length\) > 0\)//' "$V" "inventory: empty name or state accepted"
mut O19 $OV 's/if ! obs_inv_has "\$vm"; then OBS_CLASS=absent; return 0; fi\n\tstate="\$\(obs_inv_state "\$vm"\)"\n\tif \[\[ -z "\$state" \]\]; then\n\t\tOBS_CLASS=unverifiable/state="\$(obs_inv_state "\$vm")"\n\tif [[ -z "\$state" ]]; then\n\t\tOBS_CLASS=absent/' "$V" "classify: a row with an empty state treated as absent"
mut O20 $OV 's/if \(\(rc != 0\)\); then OBS_DETAIL="cloud-init not done \(exit/if false; then OBS_DETAIL="cloud-init not done (exit/' "$V" "health: cloud-init exit code ignored"
mut O21 $OV 's/obs_inv_has\(\) \{ jq -e --arg n "\$1" .any\(\.list\[\]; \.name == \$n\)./obs_inv_has() { jq -e --arg n "\$1" '"'"'any(.list[]; .name == \$n and .state != "")'"'"'/' "$V" "inventory: a row with an empty state reported as no row"
mut F9 $FL 's/curl -q --globoff/curl --globoff/' "$F" "fetch: user curlrc not disabled (-q missing)"
mut F10 $FL 's/curl -q --globoff/curl -q/' "$F" "fetch: URL globbing not disabled"
# ---- vms.sh
mut V1 $VM 's/\[\[ "\$answer" == "\$want" \]\] \|\| die/true || die/' "$V" "delete: typed confirmation not compared"
mut V2 $VM 's/\tlab_guard_bootstrap delete "\$@" \|\| die "targets changed after the confirmation/\ttrue || die "targets changed after the confirmation/' "$V" "delete: targets not re-checked after the confirmation"
mut V3 $VM 's/\[\[ "\$\(obs_inv_others\)" == "\$others_before" \]\] \|\|/true ||/' "$V" "delete: other VMs not verified unchanged"
mut V4 $VM 's/\(\(rc == 0\)\) \|\| die "\$vm: launch reported exit/true || die "\$vm: launch reported exit/' "$V" "create: non-zero launch exit ignored when the VM looks healthy"
mut V5 $VM 's/\t\tlab_guard_bootstrap create "\$vm" \|\| die "\$vm not launched"/\t\ttrue/' "$V" "create: barrier not evaluated again before each launch"
mut V6 $VM 's/\tlab_check_host_closure \|\| die "host closure failed: nothing changed"/\ttrue/' "$V" "create: closure not run before the token and multipass"
mut V7 $VM 's/\[\[ "\$OBS_CLASS" == owned \]\] \|\|\n\t\t\tdie "\$vm: launched/true ||\n\t\t\tdie "\$vm: launched/' "$V" "create: launched VM not required to be owned"
mut V8 $VM 's/create\)\n\tlab_check_target_identity \|\| die "nothing changed"\n/create)\n/' "$V" "create: identity not checked before the lock and state directory"
mut V14 $VM 's/\t\(\(\$# == 0\)\) \|\| lab_check_obs_names "\$\@" \|\| die "nothing changed"\n//' "$V" "create: names not checked"
mut V15 $VM 's/if \(\(\$# == 0\)\) \|\| \[\[ " \$\* " == \*" \$vm "\* \]\]; then plan/if true; then plan/' "$V" "create: names ignored, every absent VM launched"
CI=scripts/cluster/cloud-init.tmpl
mut V9 $CI 's/ linux-image-virtual linux-virtual linux-headers-virtual; do/; do/' "$V" "cloud-init: virtual kernel metapackages not held"
mut V10 $CI 's/ linux-headers-virtual; do/; do/' "$V" "cloud-init: linux-headers-virtual not held"
mut V11 $CI 's/if \[ "\$\(dpkg-query [^;]*\]; then apt-mark hold "\$p"; fi;/if dpkg -s "\$p" >\/dev\/null 2>&1; then apt-mark hold "\$p"; fi;/' "$V" "cloud-init: metapackage installed check back to dpkg -s (true for config-files)"
mut V12 $CI 's/if \[ "\$\(dpkg-query [^;]*\]; then apt-mark hold "\$p"; fi;/apt-mark hold "\$p";/' "$V" "cloud-init: metapackages held without the installed check"
mut V13 $CI 's/2>\/dev\/null\)" = installed \]/2>\/dev\/null)" != "" ]/' "$V" "cloud-init: any dpkg state counted as installed"
# ---- make clean
mut K1 Makefile 's/\trm -f bin\/incident-workload bin\/incident-workload-linux-arm64\n/\trm -r -f .\/bin\n/' "$P" "clean: all of bin/ removed, pinned inputs included"
mut K2 Makefile 's/rm -f bin\/incident-workload bin\/incident-workload-linux-arm64/rm -f bin\/incident-workload/' "$P" "clean: the linux/arm64 binary left behind"

echo
echo "mutations: $total, killed: $killed, survived or not applied: $bad"
[[ $bad -eq 0 ]]
