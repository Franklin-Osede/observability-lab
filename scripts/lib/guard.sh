#!/usr/bin/env bash
# Lab safety guard (SPEC-001 FR-003, constitution VI).
#
# Source this file and call `lab_guard` before any command that talks to the
# cluster. It is read-only: it never modifies the cluster. It refuses unless:
#   1. lab.env exists and defines LAB_KUBE_CONTEXT and LAB_EXPECTED_NODES;
#   2. that context exists in the kubeconfig;
#   3. its API server is a loopback/private IP (or the explicitly allowed host);
#   4. no node carries a cloud providerID (aws, gce, azure, ...);
#   5. the cluster's node names are exactly LAB_EXPECTED_NODES.
# After it passes, use `labctl` instead of `kubectl`: it pins --context.

LAB_ROOT="${LAB_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
LAB_ENV_FILE="${LAB_ENV_FILE:-$LAB_ROOT/lab.env}"

lab_die() {
	echo "lab-guard: REFUSED: $*" >&2
	return 1
}

lab_load_env() {
	[[ -f "$LAB_ENV_FILE" ]] || { lab_die "no $LAB_ENV_FILE (copy lab.env.example and edit it)"; return 1; }
	# shellcheck source=/dev/null
	source "$LAB_ENV_FILE"
	[[ -n "${LAB_KUBE_CONTEXT:-}" ]] || { lab_die "LAB_KUBE_CONTEXT is not set in $LAB_ENV_FILE"; return 1; }
	[[ -n "${LAB_EXPECTED_NODES:-}" ]] || { lab_die "LAB_EXPECTED_NODES is not set in $LAB_ENV_FILE"; return 1; }
}

# lab_is_private_host HOST: true for loopback and RFC 1918 IPv4 literals.
lab_is_private_host() {
	local h="$1" a b
	[[ "$h" == "localhost" || "$h" == "::1" ]] && return 0
	[[ "$h" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
	a="${BASH_REMATCH[1]}" b="${BASH_REMATCH[2]}"
	((a == 127 || a == 10)) && return 0
	((a == 172 && b >= 16 && b <= 31)) && return 0
	((a == 192 && b == 168)) && return 0
	return 1
}

labctl() {
	kubectl --context "$LAB_KUBE_CONTEXT" --request-timeout=10s "$@"
}

lab_guard() {
	lab_load_env || return 1

	if ! kubectl config get-contexts -o name 2>/dev/null | grep -qxF "$LAB_KUBE_CONTEXT"; then
		lab_die "context '$LAB_KUBE_CONTEXT' not found in kubeconfig"
		return 1
	fi

	local cluster server host
	cluster="$(kubectl config view -o jsonpath="{.contexts[?(@.name==\"$LAB_KUBE_CONTEXT\")].context.cluster}")"
	server="$(kubectl config view -o jsonpath="{.clusters[?(@.name==\"$cluster\")].cluster.server}")"
	host="${server#*://}"
	host="${host%%/*}"
	if [[ "$host" == \[*\]* ]]; then host="${host#[}"; host="${host%%]*}"; else host="${host%%:*}"; fi
	if [[ -z "$host" ]]; then
		lab_die "cannot read API server for context '$LAB_KUBE_CONTEXT'"
		return 1
	fi
	if ! lab_is_private_host "$host" && [[ "$host" != "${LAB_ALLOWED_API_HOST:-}" ]]; then
		lab_die "API server '$host' is not a private/loopback address (set LAB_ALLOWED_API_HOST to allow it explicitly)"
		return 1
	fi

	local nodes
	if ! nodes="$(labctl get nodes -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.providerID}{"\n"}{end}')"; then
		lab_die "cannot list nodes with context '$LAB_KUBE_CONTEXT'"
		return 1
	fi
	if grep -Eq ' (aws|gce|azure|digitalocean|linode|oci|ibm|alicloud|hcloud|vsphere)://' <<<"$nodes"; then
		lab_die "a node has a cloud providerID; this is not the local lab"
		return 1
	fi

	local actual expected
	actual="$(awk 'NF{print $1}' <<<"$nodes" | sort | xargs)"
	expected="$(tr ' ' '\n' <<<"$LAB_EXPECTED_NODES" | awk 'NF' | sort | xargs)"
	if [[ "$actual" != "$expected" ]]; then
		lab_die "cluster nodes [$actual] do not match LAB_EXPECTED_NODES [$expected]"
		return 1
	fi

	echo "lab-guard: OK (context=$LAB_KUBE_CONTEXT api=$host nodes=[$actual])" >&2
}
