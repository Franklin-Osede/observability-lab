#!/usr/bin/env bash
# Parser for cluster/obs-cluster.env (SPEC-001 FR-003, FR-007).
#
# The file is data, never sourced: each line is blank, a comment starting with
# "#" in the first column, or KEY=value where KEY is in LAB_CLUSTER_DEF_KEYS
# and value is a lowercase DNS label. Anything else (unknown, duplicate or
# missing key, quotes, spaces, "$", backticks, any other line) is refused.
# On success the keys are set as shell variables; on failure all are unset.

LAB_CLUSTER_DEF_KEYS=(OBS_CONTEXT OBS_CONTROL_PLANE OBS_WORKLOAD_NODE OBS_PLATFORM_NODE)
LAB_CLUSTER_DEF_LINE_RE='^([A-Z][A-Z0-9_]*)=([a-z0-9]([-a-z0-9]*[a-z0-9])?)$'

lab_cluster_def_fail() {
	echo "lab-guard: REFUSED: cluster definition: $*" >&2
	unset "${LAB_CLUSTER_DEF_KEYS[@]}"
	return 1
}

# lab_read_cluster_def FILE
lab_read_cluster_def() {
	local file="$1" line key value n=0 seen=" " k
	[[ -f "$file" && -r "$file" ]] || { lab_cluster_def_fail "$file is missing or unreadable"; return 1; }
	while IFS= read -r line || [[ -n "$line" ]]; do
		n=$((n + 1))
		[[ -z "$line" || "$line" == \#* ]] && continue
		[[ "$line" =~ $LAB_CLUSTER_DEF_LINE_RE ]] ||
			{ lab_cluster_def_fail "$file line $n is not KEY=value with a lowercase name"; return 1; }
		key="${BASH_REMATCH[1]}" value="${BASH_REMATCH[2]}"
		[[ " ${LAB_CLUSTER_DEF_KEYS[*]} " == *" $key "* ]] ||
			{ lab_cluster_def_fail "$file line $n: unknown key $key"; return 1; }
		[[ "$seen" != *" $key "* ]] ||
			{ lab_cluster_def_fail "$file line $n: duplicate key $key"; return 1; }
		printf -v "$key" '%s' "$value"
		seen+="$key "
	done <"$file"
	for k in "${LAB_CLUSTER_DEF_KEYS[@]}"; do
		[[ "$seen" == *" $k "* ]] || { lab_cluster_def_fail "$file: missing key $k"; return 1; }
	done
	if [[ "$OBS_CONTROL_PLANE" == "$OBS_WORKLOAD_NODE" || "$OBS_CONTROL_PLANE" == "$OBS_PLATFORM_NODE" ||
		"$OBS_WORKLOAD_NODE" == "$OBS_PLATFORM_NODE" ]]; then
		lab_cluster_def_fail "$file: control plane, workload and platform nodes must be three different names"
		return 1
	fi
}
