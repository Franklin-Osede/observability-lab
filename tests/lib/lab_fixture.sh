#!/usr/bin/env bash
# Shared fixture for tests of guarded scripts (SPEC-001 T9). Source it, then
# call `lab_fixture DIR`. It creates, under DIR (resolved with pwd -P, so the
# kubeconfig path equals the one the guard resolves):
#   cluster/obs-cluster.env  a cluster definition naming lab / cp / w1 / w2
#   kubeconfig               an empty file (kubectl is faked in every test)
# and sets:
#   LAB_ROOT                 DIR, exported: the guard reads the definition there
#   FIX_KUBECONFIG           the kubeconfig path
#   FIX_ENV                  lab.env content that matches the definition
#   FIX_OLD_ENV              the old cluster's complete lab.env (multipass-lab,
#                            controlplane node01 node02, roles node01/node02),
#                            with a valid LAB_KUBECONFIG
#   FIX_PIN                  the prefix every guarded kubectl call must carry

lab_fixture() {
	mkdir -p "$1/cluster"
	local root
	root="$(cd -P "$1" && pwd -P)"
	printf '%s\n' '# test fixture' '' OBS_CONTEXT=lab OBS_CONTROL_PLANE=cp OBS_WORKLOAD_NODE=w1 OBS_PLATFORM_NODE=w2 \
		>"$root/cluster/obs-cluster.env"
	: >"$root/kubeconfig"
	export LAB_ROOT="$root"
	FIX_KUBECONFIG="$root/kubeconfig"
	FIX_ENV="$(printf '%s\n' LAB_KUBE_CONTEXT=lab "LAB_KUBECONFIG=$FIX_KUBECONFIG" \
		'LAB_EXPECTED_NODES="cp w1 w2"' LAB_WORKLOAD_NODE=w1 LAB_PLATFORM_NODE=w2)"
	FIX_OLD_ENV="$(printf '%s\n' LAB_KUBE_CONTEXT=multipass-lab "LAB_KUBECONFIG=$FIX_KUBECONFIG" \
		'LAB_EXPECTED_NODES="controlplane node01 node02"' LAB_WORKLOAD_NODE=node01 LAB_PLATFORM_NODE=node02)"
	FIX_PIN="--kubeconfig $FIX_KUBECONFIG --context lab"
	export FIX_KUBECONFIG FIX_ENV FIX_OLD_ENV FIX_PIN
}

# sedi SCRIPT FILE: edit FILE in place with sed, on BSD (macOS) and GNU sed
# alike. `sed -i ''` is BSD only: GNU sed reads '' as a file name.
sedi() { sed -i.bak "$1" "$2" && rm -f "$2.bak"; }
