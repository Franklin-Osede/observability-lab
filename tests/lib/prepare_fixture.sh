#!/usr/bin/env bash
# Fixture shared by the tests that run bootstrap.sh prepare (SPEC-001 T11a,
# T13a). Call prepare_fixture after lab_fixture and pins_fixture, with WORK and
# NB set and tests/lib/node_fakes.sh sourced: it writes the fake node tools into
# NB and re-pins the cached inputs to files the fake tools can use.

# The fixture's containerd tarball and runc become the cached, pinned inputs.
pin_file() { # PREFIX FILE
	local url sha
	url="$(sed -n "s/^${1}_URL=//p" "$PIN_DEF")"
	sha="$(shasum -a 256 "$2" | awk '{print $1}')"
	mkdir -p "$LAB_ROOT/bin/cache/$sha"
	cp "$2" "$LAB_ROOT/bin/cache/$sha/$(basename "$url")"
	pins_set "${1}_SHA256" "$sha"
}
# The five package files become fixture .deb files (control fields), re-pinned.
pin_deb() { # PREFIX NAME
	local url="PIN_URL_$1" ver f sha
	ver="$(sed -n "s/^${1}=//p" "$PIN_DEF")"
	f="$WORK/debs/$(basename "${!url}")"
	node_deb "$f" "$2" "$ver"
	sha="$(shasum -a 256 "$f" | awk '{print $1}')"
	mkdir -p "$LAB_ROOT/bin/cache/$sha"
	cp "$f" "$LAB_ROOT/bin/cache/$sha/"
	pins_set "${1}_SHA256" "$sha"
}

prepare_fixture() {
	node_fakes "$NB"
	COPYFILE_DISABLE=1 node_artifacts "$WORK/art" 2.2.1 1.3.0
	pin_file OBS_CONTAINERD "$NODE_TARBALL"
	pin_file OBS_RUNC "$NODE_RUNC"
	pin_deb OBS_PKG_KUBEADM kubeadm
	pin_deb OBS_PKG_KUBELET kubelet
	pin_deb OBS_PKG_KUBECTL kubectl
	pin_deb OBS_PKG_CRI_TOOLS cri-tools
	pin_deb OBS_PKG_KUBERNETES_CNI kubernetes-cni
}
