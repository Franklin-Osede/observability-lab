#!/usr/bin/env bash
# Fixture for tests of host closure, fetch-inputs and vms (SPEC-001 T10a).
# Call after lab_fixture (tests/lib/lab_fixture.sh). `pins_fixture` rewrites
# $LAB_ROOT/cluster/obs-cluster.env with the fixture target (lab / cp / w1 /
# w2), sizes and a complete set of pins, creates every cached file input
# under $LAB_ROOT/bin/cache and a flannel manifest. All values are FIXTURES:
# file contents are short strings, versions and digests are made up. Real
# pins are written in T10b.
# Sets PIN_DEF (file path), PIN_INPUTS (prefix of every file input),
# PIN_URL_<PREFIX> and PIN_CONTENT_<PREFIX> (URL and content of each input).
# The package URLs are written out here, not derived, so the tests compare
# lab_input_url with literal values.

pins_fixture_digest() { printf '%s' "$1" | shasum -a 256 | awk '{print "sha256:" $1}'; }

pins_fixture() {
	local root="$LAB_ROOT" def="$LAB_ROOT/cluster/obs-cluster.env" p url content sha
	PIN_DEF="$def"
	mkdir -p "$root/cluster/flannel" "$root/bin/cache"
	PIN_INPUTS=(OBS_IMAGE OBS_CONTAINERD OBS_CONTAINERD_UNIT OBS_RUNC
		OBS_PKG_KUBEADM OBS_PKG_KUBELET OBS_PKG_KUBECTL OBS_PKG_CRI_TOOLS OBS_PKG_KUBERNETES_CNI)
	local flannel_img flannel_cni_img
	flannel_img="ghcr.io/flannel-io/flannel@$(pins_fixture_digest flannel)"
	flannel_cni_img="ghcr.io/flannel-io/flannel-cni-plugin@$(pins_fixture_digest flannel-cni)"
	printf '%s\n' 'apiVersion: apps/v1' 'kind: DaemonSet' 'spec:' '  template:' '    spec:' \
		'      initContainers:' "      - image: $flannel_cni_img" '      containers:' \
		"      - image: $flannel_img" "        name: kube-flannel" >"$root/cluster/flannel/kube-flannel.yml"
	{
		echo "# FIXTURE (tests/lib/pins_fixture.sh): not real pins"
		printf '%s\n' OBS_CONTEXT=lab OBS_CONTROL_PLANE=cp OBS_WORKLOAD_NODE=w1 OBS_PLATFORM_NODE=w2
		printf '%s\n' OBS_CP_CPUS=2 OBS_CP_MEMORY=4G OBS_CP_DISK=20G OBS_W1_CPUS=2 OBS_W1_MEMORY=3G OBS_W1_DISK=15G \
			OBS_W2_CPUS=2 OBS_W2_MEMORY=4G OBS_W2_DISK=20G OBS_POD_CIDR=10.244.0.0/16
		# The apt key keeps its two pins but is not a file input (T11d): not cached.
		for p in OBS_K8S_APT_KEY "${PIN_INPUTS[@]}"; do
			case "$p" in
				OBS_IMAGE) url=https://cloud-images.ubuntu.com/releases/noble/release-20261201/ubuntu-24.04-server-cloudimg-arm64.img ;;
				OBS_K8S_APT_KEY) url=https://pkgs.k8s.io/core:/stable:/v1.37/deb/Release.key ;;
				OBS_CONTAINERD) url=https://github.com/containerd/containerd/releases/download/v2.2.1/containerd-2.2.1-linux-arm64.tar.gz ;;
				OBS_CONTAINERD_UNIT) url=https://raw.githubusercontent.com/containerd/containerd/v2.2.1/containerd.service ;;
				OBS_RUNC) url=https://github.com/opencontainers/runc/releases/download/v1.3.0/runc.arm64 ;;
				OBS_PKG_KUBEADM) url=https://pkgs.k8s.io/core:/stable:/v1.37/deb/arm64/kubeadm_1.37.2-1.1_arm64.deb ;;
				OBS_PKG_KUBELET) url=https://pkgs.k8s.io/core:/stable:/v1.37/deb/arm64/kubelet_1.37.2-1.1_arm64.deb ;;
				OBS_PKG_KUBECTL) url=https://pkgs.k8s.io/core:/stable:/v1.37/deb/arm64/kubectl_1.37.2-1.1_arm64.deb ;;
				OBS_PKG_CRI_TOOLS) url=https://pkgs.k8s.io/core:/stable:/v1.37/deb/arm64/cri-tools_1.37.0-1.1_arm64.deb ;;
				OBS_PKG_KUBERNETES_CNI) url=https://pkgs.k8s.io/core:/stable:/v1.37/deb/arm64/kubernetes-cni_1.7.1-1.1_arm64.deb ;;
			esac
			content="fixture content of $p"
			printf -v "PIN_CONTENT_$p" '%s' "$content"
			printf -v "PIN_URL_$p" '%s' "$url"
			sha="$(printf '%s' "$content" | shasum -a 256 | awk '{print $1}')"
			if [[ "$p" != OBS_K8S_APT_KEY ]]; then
				mkdir -p "$root/bin/cache/$sha"
				printf '%s' "$content" >"$root/bin/cache/$sha/$(basename "$url")"
			fi
			[[ "$p" == OBS_PKG_* ]] || echo "${p}_URL=$url"
			echo "${p}_SHA256=$sha"
		done
		echo OBS_UBUNTU_SIGNING_KEY_FINGERPRINT=0123456789ABCDEF0123456789ABCDEF01234567
		echo OBS_KERNEL=6.8.0-90-generic
		echo OBS_K8S_VERSION=1.37.2
		echo OBS_K8S_APT_REPO=https://pkgs.k8s.io/core:/stable:/v1.37/deb/
		echo OBS_PKG_KUBEADM=1.37.2-1.1
		echo OBS_PKG_KUBELET=1.37.2-1.1
		echo OBS_PKG_KUBECTL=1.37.2-1.1
		echo OBS_PKG_CRI_TOOLS=1.37.0-1.1
		echo OBS_PKG_KUBERNETES_CNI=1.7.1-1.1
		echo OBS_CONTAINERD_VERSION=2.2.1
		echo OBS_RUNC_VERSION=1.3.0
		echo OBS_FLANNEL_MANIFEST=cluster/flannel/kube-flannel.yml
		echo "OBS_FLANNEL_MANIFEST_SHA256=$(shasum -a 256 "$root/cluster/flannel/kube-flannel.yml" | awk '{print $1}')"
		local img
		for img in APISERVER CONTROLLER_MANAGER SCHEDULER PROXY ETCD COREDNS PAUSE NETTEST; do
			echo "OBS_IMG_$img=registry.k8s.io/fixture/$(tr 'A-Z_' 'a-z-' <<<"$img")@$(pins_fixture_digest "$img")"
			echo "OBS_IMG_${img}_ARM64=$(pins_fixture_digest "$img-arm64")"
		done
		echo "OBS_IMG_FLANNEL=$flannel_img"
		echo "OBS_IMG_FLANNEL_ARM64=$(pins_fixture_digest flannel-arm64)"
		echo "OBS_IMG_FLANNEL_CNI=$flannel_cni_img"
		echo "OBS_IMG_FLANNEL_CNI_ARM64=$(pins_fixture_digest flannel-cni-arm64)"
	} >"$def"
	export PIN_DEF
}

# pins_set KEY VALUE | pins_set KEY: replace (or with one argument remove) a key.
pins_set() {
	local tmp="$PIN_DEF.tmp"
	grep -v "^$1=" "$PIN_DEF" >"$tmp" || true
	(($# > 1)) && echo "$1=$2" >>"$tmp"
	mv "$tmp" "$PIN_DEF"
}
