#!/usr/bin/env bash
# Parser for cluster/obs-cluster.env (SPEC-001 FR-003, FR-007, FR-009).
#
# The file is data, never sourced: each line is blank, a comment starting with
# "#" in the first column, or KEY=value. KEY must be a known key (any group
# below) and value must match KEY's type. Anything else (unknown, duplicate
# key, quotes, spaces, "$", backticks, an alias such as "latest", any other
# line) is refused. The caller names the key groups it needs; a key of those
# groups that is absent is refused. On success the keys found are set as shell
# variables; on failure every known key is unset.
#
# Groups: definition (T9), sizes (T10a), pins (T10a list, values from T10b).

LAB_CLUSTER_DEF_DEFINITION=(OBS_CONTEXT OBS_CONTROL_PLANE OBS_WORKLOAD_NODE OBS_PLATFORM_NODE)
LAB_CLUSTER_DEF_SIZES=(OBS_CP_CPUS OBS_CP_MEMORY OBS_CP_DISK OBS_W1_CPUS OBS_W1_MEMORY OBS_W1_DISK
	OBS_W2_CPUS OBS_W2_MEMORY OBS_W2_DISK OBS_POD_CIDR)
# Every pin (FR-009; 48 after amendment A4, 2026-12-20: the SHA-256 of each
# Kubernetes package file; 43 after A1, which dropped the CNI tarball). This
# list also generates the per-pin tests (tests/pins_test.sh), so a pin
# cannot be added without a test.
LAB_CLUSTER_DEF_PINS=(
	OBS_IMAGE_URL OBS_IMAGE_SHA256 OBS_UBUNTU_SIGNING_KEY_FINGERPRINT OBS_KERNEL
	OBS_K8S_VERSION OBS_K8S_APT_REPO OBS_K8S_APT_KEY_URL OBS_K8S_APT_KEY_SHA256
	OBS_PKG_KUBEADM OBS_PKG_KUBELET OBS_PKG_KUBECTL OBS_PKG_CRI_TOOLS OBS_PKG_KUBERNETES_CNI
	OBS_PKG_KUBEADM_SHA256 OBS_PKG_KUBELET_SHA256 OBS_PKG_KUBECTL_SHA256
	OBS_PKG_CRI_TOOLS_SHA256 OBS_PKG_KUBERNETES_CNI_SHA256
	OBS_CONTAINERD_VERSION OBS_CONTAINERD_URL OBS_CONTAINERD_SHA256
	OBS_CONTAINERD_UNIT_URL OBS_CONTAINERD_UNIT_SHA256
	OBS_RUNC_VERSION OBS_RUNC_URL OBS_RUNC_SHA256
	OBS_FLANNEL_MANIFEST OBS_FLANNEL_MANIFEST_SHA256
	OBS_IMG_APISERVER OBS_IMG_APISERVER_ARM64
	OBS_IMG_CONTROLLER_MANAGER OBS_IMG_CONTROLLER_MANAGER_ARM64
	OBS_IMG_SCHEDULER OBS_IMG_SCHEDULER_ARM64
	OBS_IMG_PROXY OBS_IMG_PROXY_ARM64
	OBS_IMG_ETCD OBS_IMG_ETCD_ARM64
	OBS_IMG_COREDNS OBS_IMG_COREDNS_ARM64
	OBS_IMG_PAUSE OBS_IMG_PAUSE_ARM64
	OBS_IMG_FLANNEL OBS_IMG_FLANNEL_ARM64
	OBS_IMG_FLANNEL_CNI OBS_IMG_FLANNEL_CNI_ARM64
	OBS_IMG_NETTEST OBS_IMG_NETTEST_ARM64
)
# File inputs fetched on the host: PREFIX -> its URL (lab_input_url) and
# <PREFIX>_SHA256. The Kubernetes apt key is not one since T11d: the VMs
# install the five package files and get no repository (amendment A4). Its
# pins stay, for the provenance of the package hashes and for G3a.
# shellcheck disable=SC2034 # used by scripts/lib/pins.sh and fetch-inputs.sh
LAB_CLUSTER_DEF_FILE_INPUTS=(OBS_IMAGE OBS_CONTAINERD OBS_CONTAINERD_UNIT OBS_RUNC
	OBS_PKG_KUBEADM OBS_PKG_KUBELET OBS_PKG_KUBECTL OBS_PKG_CRI_TOOLS OBS_PKG_KUBERNETES_CNI)

# Characters allowed in any value: no quotes, spaces, "$", backticks,
# backslashes, "?", "#", "*".
LAB_CLUSTER_DEF_LINE_RE='^([A-Z][A-Z0-9_]*)=([A-Za-z0-9._:/@+~-]+)$'

# lab_def_type KEY: prints the value type of a known key, fails otherwise.
lab_def_type() {
	case "$1" in
		OBS_CONTEXT | OBS_CONTROL_PLANE | OBS_WORKLOAD_NODE | OBS_PLATFORM_NODE) echo name ;;
		OBS_*_CPUS) echo cpus ;;
		OBS_*_MEMORY | OBS_*_DISK) echo size ;;
		OBS_POD_CIDR) echo cidr ;;
		OBS_K8S_APT_REPO | OBS_*_URL) echo url ;;
		OBS_*_SHA256) echo sha256 ;;
		OBS_UBUNTU_SIGNING_KEY_FINGERPRINT) echo fpr ;;
		OBS_KERNEL) echo kernel ;;
		OBS_K8S_VERSION | OBS_CONTAINERD_VERSION | OBS_RUNC_VERSION) echo semver ;;
		OBS_PKG_*) echo debver ;;
		OBS_FLANNEL_MANIFEST) echo path ;;
		OBS_IMG_*_ARM64) echo digest ;;
		OBS_IMG_*) echo image ;;
		*) return 1 ;;
	esac
}

# lab_def_url_host KEY: the only host a URL key may name.
lab_def_url_host() {
	case "$1" in
		OBS_IMAGE_URL) echo cloud-images.ubuntu.com ;;
		OBS_K8S_APT_REPO | OBS_K8S_APT_KEY_URL) echo pkgs.k8s.io ;;
		OBS_CONTAINERD_URL | OBS_RUNC_URL) echo github.com ;;
		OBS_CONTAINERD_UNIT_URL) echo raw.githubusercontent.com ;;
		*) return 1 ;;
	esac
}

# lab_input_url PREFIX: the URL of a file input. <PREFIX>_URL, except for the
# Kubernetes packages: their URL is not a pin, it follows from the repository,
# the package name and the pinned version (amendment A4).
lab_input_url() {
	local v name
	case "$1" in
		OBS_PKG_KUBEADM) name=kubeadm ;;
		OBS_PKG_KUBELET) name=kubelet ;;
		OBS_PKG_KUBECTL) name=kubectl ;;
		OBS_PKG_CRI_TOOLS) name=cri-tools ;;
		OBS_PKG_KUBERNETES_CNI) name=kubernetes-cni ;;
		OBS_PKG_*) return 1 ;;
		*)
			v="${1}_URL"
			[[ -n "${!v:-}" ]] || return 1
			echo "${!v}"
			return 0 ;;
	esac
	[[ -n "${!1:-}" && -n "${OBS_K8S_APT_REPO:-}" ]] || return 1
	echo "${OBS_K8S_APT_REPO%/}/arm64/${name}_${!1}_arm64.deb"
}

# lab_input_host PREFIX: the only host the URL of a file input may name.
lab_input_host() {
	case "$1" in
		OBS_PKG_*) lab_def_url_host OBS_K8S_APT_REPO ;;
		*) lab_def_url_host "${1}_URL" ;;
	esac
}

# lab_def_check_value KEY VALUE: prints a reason and fails if VALUE is not a
# valid value for KEY.
lab_def_check_value() {
	local key="$1" v="$2" type host
	type="$(lab_def_type "$key")" || { echo "unknown key"; return 1; }
	if [[ "$v" == *latest* || "$v" == *current* ]]; then
		echo "floating alias in value"
		return 1
	fi
	case "$type" in
		name) [[ "$v" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]] ;;
		cpus) [[ "$v" =~ ^[1-9][0-9]?$ ]] ;;
		size) [[ "$v" =~ ^[1-9][0-9]*G$ ]] ;;
		cidr) [[ "$v" =~ ^10\.[0-9]{1,3}\.0\.0/16$ ]] ;;
		sha256) [[ "$v" =~ ^[0-9a-f]{64}$ ]] ;;
		fpr) [[ "$v" =~ ^[0-9A-F]{40}$ ]] ;;
		kernel) [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+-[0-9]+-generic$ ]] ;;
		semver) [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ;;
		debver) [[ "$v" =~ ^[0-9][0-9A-Za-z.+~-]*$ ]] ;;
		path) [[ "$v" =~ ^cluster/[a-z0-9/._-]+$ && "$v" != *..* ]] ;;
		digest) [[ "$v" =~ ^sha256:[0-9a-f]{64}$ ]] ;;
		image) [[ "$v" =~ ^[a-z0-9.-]+(/[a-z0-9._-]+)+@sha256:[0-9a-f]{64}$ ]] ;;
		url)
			host="$(lab_def_url_host "$key")" || { echo "no host rule"; return 1; }
			[[ "$v" =~ ^https://([^/]+)/[^@]+$ && "${BASH_REMATCH[1]}" == "$host" ]] ||
				{ echo "not an https URL on $host"; return 1; }
			if [[ "$key" == OBS_IMAGE_URL ]]; then
				[[ "$v" =~ /release-[0-9]{8}/[^/]+\.img$ ]] ||
					{ echo "not a .img file in a dated release-YYYYMMDD directory"; return 1; }
			fi
			return 0 ;;
	esac || { echo "not a valid $type"; return 1; }
}

lab_cluster_def_fail() {
	echo "lab-guard: REFUSED: cluster definition: $*" >&2
	unset "${LAB_CLUSTER_DEF_DEFINITION[@]}" "${LAB_CLUSTER_DEF_SIZES[@]}" "${LAB_CLUSTER_DEF_PINS[@]}"
	return 1
}

# lab_read_cluster_def FILE [GROUP...]  (default group: definition)
lab_read_cluster_def() {
	local file="$1" line key value n=0 seen=" " k why group
	shift
	local groups=("$@")
	((${#groups[@]})) || groups=(definition)
	unset "${LAB_CLUSTER_DEF_DEFINITION[@]}" "${LAB_CLUSTER_DEF_SIZES[@]}" "${LAB_CLUSTER_DEF_PINS[@]}"
	[[ -f "$file" && -r "$file" ]] || { lab_cluster_def_fail "$file is missing or unreadable"; return 1; }
	while IFS= read -r line || [[ -n "$line" ]]; do
		n=$((n + 1))
		[[ -z "$line" || "$line" == \#* ]] && continue
		[[ "$line" =~ $LAB_CLUSTER_DEF_LINE_RE ]] ||
			{ lab_cluster_def_fail "$file line $n is not KEY=value with an allowed value"; return 1; }
		key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
		lab_def_type "$key" >/dev/null ||
			{ lab_cluster_def_fail "$file line $n: unknown key $key"; return 1; }
		[[ "$seen" != *" $key "* ]] ||
			{ lab_cluster_def_fail "$file line $n: duplicate key $key"; return 1; }
		why="$(lab_def_check_value "$key" "$value")" ||
			{ lab_cluster_def_fail "$file line $n: $key: $why"; return 1; }
		printf -v "$key" '%s' "$value"
		seen+="$key "
	done <"$file"
	for group in "${groups[@]}"; do
		local -a want=()
		case "$group" in
			definition) want=("${LAB_CLUSTER_DEF_DEFINITION[@]}") ;;
			sizes) want=("${LAB_CLUSTER_DEF_SIZES[@]}") ;;
			pins) want=("${LAB_CLUSTER_DEF_PINS[@]}") ;;
			*) lab_cluster_def_fail "unknown key group $group"; return 1 ;;
		esac
		for k in "${want[@]}"; do
			[[ "$seen" == *" $k "* ]] || { lab_cluster_def_fail "$file: missing key $k"; return 1; }
		done
	done
	if [[ "$seen" == *" OBS_CONTROL_PLANE "* && ("$OBS_CONTROL_PLANE" == "${OBS_WORKLOAD_NODE:-}" ||
		"$OBS_CONTROL_PLANE" == "${OBS_PLATFORM_NODE:-}" || "${OBS_WORKLOAD_NODE:-}" == "${OBS_PLATFORM_NODE:-}") ]]; then
		lab_cluster_def_fail "$file: control plane, workload and platform nodes must be three different names"
		return 1
	fi
}
