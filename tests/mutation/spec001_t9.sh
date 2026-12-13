#!/usr/bin/env bash
# shellcheck disable=SC2016 # perl substitutions are single-quoted on purpose: "$" must reach perl literally
# Mutation tests for SPEC-001 T9 (guard, cluster definition parser, doctor,
# kubeconfig pinning in deploy-workload). Not part of `make check` (slow).
#
# Each mutation disables or weakens one check in a copy of the tree (never in
# the working tree), then runs the listed tests from that copy. A mutation is
# KILLED when at least one of them fails, SURVIVED otherwise. A mutation whose
# pattern does not match is reported as NOT APPLIED and counts as a failure.
# Prints a table: id | mutation | result | failing tests. Exit 0 only if every
# mutation is applied and killed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

total=0 killed=0 bad=0

# mut ID FILE PERL-SUBSTITUTION "TESTS" DESCRIPTION
mut() {
	local id="$1" file="$2" expr="$3" tests="$4" desc="$5" copy="$WORK/$1" t failed=""
	total=$((total + 1))
	mkdir -p "$copy"
	cp -R "$ROOT/scripts" "$ROOT/tests" "$ROOT/cluster" "$ROOT/deploy" "$copy/"
	perl -0pi -e "$expr" "$copy/$file"
	if cmp -s "$ROOT/$file" "$copy/$file"; then
		printf '| %s | %s | NOT APPLIED | - |\n' "$id" "$desc"
		bad=$((bad + 1)); rm -rf "$copy"; return
	fi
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

G=guard_test.sh D=doctor_test.sh L=label_nodes_test.sh I=load_image_test.sh W=deploy_workload_test.sh
ALL="$G $D $L $I $W"

echo "| ID | Mutation | Result | Failing tests |"
echo "|---|---|---|---|"

# ---- guard: stale-configuration check (FR-003, AC-001-9 a-c)
mut G1 scripts/lib/guard.sh 's/if \[\[ "\$LAB_KUBE_CONTEXT" != "\$OBS_CONTEXT" \]\]/if false/' "$ALL" \
	"guard: context compared with the definition: disabled"
mut G2 scripts/lib/guard.sh 's/if \[\[ "\$got" != "\$want" \]\]/if false/' "$ALL" \
	"guard: node list compared with the definition: disabled"
mut G3 scripts/lib/guard.sh 's/if \[\[ "\$\{LAB_WORKLOAD_NODE:-\}" != "\$OBS_WORKLOAD_NODE" \]\]/if false/' "$ALL" \
	"guard: workload role compared with the definition: disabled"
mut G4 scripts/lib/guard.sh 's/if \[\[ "\$\{LAB_PLATFORM_NODE:-\}" != "\$OBS_PLATFORM_NODE" \]\]/if false/' "$ALL" \
	"guard: platform role compared with the definition: disabled"
mut G5 scripts/lib/guard.sh 's/(lab_check_target_identity\(\) \{\n\tlab_load_env \|\| return 1\n)\tlab_check_env_matches_definition\n/$1\ttrue\n/' "$ALL vms_test.sh" \
	"guard: whole stale-configuration step skipped (normal and bootstrap)"
mut G6 scripts/lib/guard.sh 's/\tunset "\$\{LAB_ENV_VARS\[@\]\}"\n/\t:\n/' "$G" \
	"guard: inherited LAB_* environment not discarded before sourcing lab.env"
mut G7 scripts/lib/guard.sh 's/lab_read_cluster_def "\$LAB_CLUSTER_DEF_FILE" \|\| return 1/true/' "$G" \
	"guard: cluster definition parse failure ignored"
# ---- guard: LAB_KUBECONFIG (AC-001-9 d, FR-011 reading)
mut K1 scripts/lib/guard.sh 's/\[\[ -n "\$p" \]\] \|\|/true ||/' "$G" \
	"kubeconfig: unset check removed"
mut K2 scripts/lib/guard.sh 's/\[\[ "\$p" == \/\* \]\] \|\| \{ lab_die "LAB_KUBECONFIG/true || { lab_die "LAB_KUBECONFIG/' "$G" \
	"kubeconfig: absolute-path check removed"
mut K3 scripts/lib/guard.sh 's/\[\[ -L "\$p" \]\] \|\| break/break/' "$G" \
	"kubeconfig: symlinks not followed"
mut K4 scripts/lib/guard.sh 's/\|\| ! -f "\$p" //' "$G" \
	"kubeconfig: regular-file check removed"
mut K5 scripts/lib/guard.sh 's/if \[\[ -L "\$p" \|\| /if [[ /' "$G" \
	"kubeconfig: unresolved symlink (loop) accepted"
mut K6 scripts/lib/guard.sh 's/kubectl --kubeconfig "\$LAB_KUBECONFIG_FILE" --context/kubectl --kubeconfig "\$LAB_KUBECONFIG" --context/' "$G" \
	"kubeconfig: calls use the unresolved LAB_KUBECONFIG"
mut K7 scripts/lib/guard.sh 's/lab_resolve_kubeconfig \|\| return 1/true/' "$G" \
	"kubeconfig: whole resolution step skipped"
# ---- guard: pinning on every call (AC-001-9)
mut P1 scripts/lib/guard.sh 's/kubectl --kubeconfig "\$LAB_KUBECONFIG_FILE" --context "\$LAB_KUBE_CONTEXT" "\$@"/kubectl --context "\$LAB_KUBE_CONTEXT" "\$@"/' "$ALL" \
	"pin: --kubeconfig dropped from lab_kubectl (labctl, config reads)"
mut P2 scripts/lib/guard.sh 's/kubectl --kubeconfig "\$LAB_KUBECONFIG_FILE" --context "\$LAB_KUBE_CONTEXT" "\$@"/kubectl --kubeconfig "\$LAB_KUBECONFIG_FILE" "\$@"/' "$ALL" \
	"pin: --context dropped from lab_kubectl"
mut P3 scripts/lib/guard.sh 's/contexts="\$\(lab_kubectl config get-contexts/contexts="\$(kubectl config get-contexts/' "$G" \
	"pin: get-contexts read bypasses lab_kubectl"
mut P4 scripts/lib/guard.sh 's/cluster="\$\(lab_kubectl config view/cluster="\$(kubectl config view/' "$G" \
	"pin: context config read bypasses lab_kubectl"
mut P5 scripts/lib/guard.sh 's/server="\$\(lab_kubectl config view/server="\$(kubectl config view/' "$G" \
	"pin: server config read bypasses lab_kubectl"
mut R1 scripts/lib/guard.sh 's/if ! contexts="(\$\(lab_kubectl config get-contexts[^\n]*\))"; then/contexts="$1"; if false; then/' "$G" \
	"config read: get-contexts exit code ignored"
mut R2 scripts/lib/guard.sh 's/if ! cluster="(\$\(lab_kubectl config view[^\n]*\))"; then/cluster="$1"; if false; then/' "$G" \
	"config read: context-cluster exit code ignored"
mut R3 scripts/lib/guard.sh 's/if ! server="(\$\(lab_kubectl config view[^\n]*\))"; then/server="$1"; if false; then/' "$G" \
	"config read: API server exit code ignored"
# ---- cluster definition parser
mut C1 scripts/lib/cluster-def.sh "s/^LAB_CLUSTER_DEF_LINE_RE=.*\$/LAB_CLUSTER_DEF_LINE_RE='^([A-Z][A-Z0-9_]*)=(.*)\\\$'/m" "$G" \
	"parser: any value accepted (quotes, spaces, \$, backticks)"
mut C2 scripts/lib/cluster-def.sh 's/(\tOBS_IMG_\*\) echo image ;;\n\t\t)\*\) return 1 ;;/$1*) echo name ;;/' "$G" \
	"parser: unknown keys accepted (lab_def_type types them as name)"
mut C3 scripts/lib/cluster-def.sh 's/\[\[ "\$seen" != \*" \$key "\* \]\] \|\|/true ||/' "$G" \
	"parser: duplicate keys accepted"
mut C4 scripts/lib/cluster-def.sh 's/\[\[ "\$seen" == \*" \$k "\* \]\] \|\|/true ||/' "$G" \
	"parser: missing keys accepted"
mut C5 scripts/lib/cluster-def.sh 's/if \[\[ "\$seen" == \*" OBS_CONTROL_PLANE "\* &&/if false \&\& [[ "\$seen" == *" OBS_CONTROL_PLANE "* \&\&/' "$G" \
	"parser: repeated role names accepted"
mut C6 scripts/lib/cluster-def.sh 's/\[\[ -f "\$file" && -r "\$file" \]\] \|\|/true ||/' "$G" \
	"parser: missing file not reported as such"
mut C7 scripts/lib/cluster-def.sh 's/\[\[ -z "\$line" \|\| "\$line" == \\#\* \]\] && continue/[[ -z "\$line" ]] \&\& continue/' "$G" \
	"parser: comment lines no longer skipped"
# ---- doctor (AC-001-10, FR-002)
mut D1 scripts/doctor.sh 's/bad "no lab.env: cluster checks were requested/warn "no lab.env: cluster checks were requested/' "$D" \
	"doctor: missing lab.env with --require-cluster is only a warning"
mut D2 scripts/doctor.sh 's/--require-cluster\) require_cluster=yes/--require-cluster) require_cluster=no/' "$D" \
	"doctor: --require-cluster ignored"
mut D3 scripts/doctor.sh 's/if ! lab_guard; then/if false; then/' "$D" \
	"doctor: guard failure ignored"
mut D4 scripts/doctor.sh 's/\tbad "cannot read node status/\t: "cannot read node status/' "$D" \
	"doctor: failed status query not reported"
mut D5 scripts/doctor.sh 's/\t\tbad "node \$node: no status returned"/\t\t:/' "$D" \
	"doctor: node absent from the answer accepted"
mut D6 scripts/doctor.sh 's/if \[\[ "\$ready" == True \]\]/if true/' "$D" \
	"doctor: readiness not checked"
mut D7 scripts/doctor.sh 's/if \[\[ "\$arch" == arm64 \]\]/if true/' "$D" \
	"doctor: architecture not checked"
mut D8 scripts/doctor.sh 's/\[\[ "\$cpu" =~ \^\[1-9\]\[0-9\]\*\$ && /[[ /' "$D" \
	"doctor: CPU capacity not validated"
mut D9 scripts/doctor.sh 's/ && "\$mem" =~ \^\[1-9\]\[0-9\]\*\(Ki\|Mi\|Gi\)\?\$//' "$D" \
	"doctor: memory capacity not validated"
mut D10 scripts/doctor.sh 's/ && -z "\$\{extra:-\}"//' "$D" \
	"doctor: extra fields in the status line accepted"
mut D11 scripts/doctor.sh 's/\tbad "multipass not found/\twarn "multipass not found/' "$D" \
	"doctor: multipass missing is only a warning"
mut D12 scripts/doctor.sh 's/\tbad "cannot read cgroup version/\twarn "cannot read cgroup version/' "$D" \
	"doctor: multipass exec failure is only a warning"
mut D13 scripts/doctor.sh 's/elif \[\[ "\$fs" == cgroup2fs \]\]/elif true/' "$D" \
	"doctor: cgroup v2 not compared"
# ---- deploy-workload: rollout and port-forward pinning
mut W1 scripts/deploy-workload.sh 's/labctl_stream -n "\$NS" rollout status/kubectl --context "\$LAB_KUBE_CONTEXT" -n "\$NS" rollout status/' "$W" \
	"deploy: rollout status without --kubeconfig (pre-T9 form)"
mut W2 scripts/deploy-workload.sh 's/kubectl --kubeconfig "\$LAB_KUBECONFIG_FILE" --context "\$LAB_KUBE_CONTEXT" -n "\$NS" port-forward/kubectl --context "\$LAB_KUBE_CONTEXT" -n "\$NS" port-forward/' "$W" \
	"deploy: port-forward without --kubeconfig (pre-T9 form)"
mut W3 scripts/deploy-workload.sh 's/--kubeconfig "\$LAB_KUBECONFIG_FILE" --context "\$LAB_KUBE_CONTEXT" -n "\$NS" port-forward/--kubeconfig "\$LAB_KUBECONFIG_FILE" -n "\$NS" port-forward/' "$W" \
	"deploy: port-forward without --context"
mut W4 scripts/deploy-workload.sh 's/labctl_stream -n "\$NS" rollout status/labctl -n "\$NS" rollout status/' "$W" \
	"deploy: rollout status gets --request-timeout (watch would be cut at 10s)"

echo
echo "mutations: $total, killed: $killed, survived or not applied: $bad"
[[ $bad -eq 0 ]]
