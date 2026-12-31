#!/usr/bin/env bash
# obs-lab VM helpers (SPEC-001 FR-008, FR-010, FR-012). Sourced by
# scripts/lib/guard.sh. Only the three literal names of cluster/obs-cluster.env
# are ever passed to multipass; other VMs are only rows of the inventory.
#
# Host state, outside git: $OBS_LAB_STATE_DIR (default
# ${XDG_STATE_HOME:-$HOME/.local/state}/obs-lab), mode 0700:
#   install-token  one random token per installation (0600), never printed
#   intents.log    "UTC-time run-id action vm" per launch attempt or deletion
#   lock/          FR-012 lock (mkdir); holds run-id; never removed by others

OBS_LAB_STATE_DIR="${OBS_LAB_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/obs-lab}"
OBS_MARKER_FILE=/etc/obs-lab/install-id
# Code location, not LAB_ROOT (LAB_ROOT locates data: lab.env, cluster/, cache).
OBS_CLOUD_INIT_TEMPLATE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../cluster" && pwd)/cloud-init.tmpl"
OBS_TOKEN=""
OBS_INVENTORY=""
OBS_RUN_ID="${OBS_RUN_ID:-$(date -u +%Y%m%dT%H%M%SZ)-$$}"
OBS_LOCK_HELD=no

obs_err() { echo "vms: $*" >&2; }

# Display form of the state directory (home shortened), for messages.
obs_state_display() { echo "${OBS_LAB_STATE_DIR/#$HOME/~}"; }

obs_names() { echo "$OBS_CONTROL_PLANE $OBS_WORKLOAD_NODE $OBS_PLATFORM_NODE"; }

# obs_size_prefix VM: CP, W1 or W2 (keys OBS_<prefix>_CPUS, ...).
obs_size_prefix() {
	case "$1" in
		"$OBS_CONTROL_PLANE") echo CP ;;
		"$OBS_WORKLOAD_NODE") echo W1 ;;
		"$OBS_PLATFORM_NODE") echo W2 ;;
		*) return 1 ;;
	esac
}

# ---- state directory, lock, intents
obs_state_init() {
	(umask 077 && mkdir -p "$OBS_LAB_STATE_DIR") || { obs_err "cannot create state directory $(obs_state_display)"; return 1; }
	chmod 700 "$OBS_LAB_STATE_DIR"
}

obs_lock_acquire() {
	local lock="$OBS_LAB_STATE_DIR/lock"
	if ! mkdir "$lock" 2>/dev/null; then
		obs_err "REFUSED: another run holds the lock $(obs_state_display)/lock (run $(cat "$lock/run-id" 2>/dev/null || echo unknown)); it is never removed automatically"
		return 1
	fi
	echo "$OBS_RUN_ID" >"$lock/run-id"
	OBS_LOCK_HELD=yes
}

obs_lock_release() {
	local lock="$OBS_LAB_STATE_DIR/lock"
	[[ "$OBS_LOCK_HELD" == yes && "$(cat "$lock/run-id" 2>/dev/null)" == "$OBS_RUN_ID" ]] || return 0
	rm -f "$lock/run-id" && rmdir "$lock" && OBS_LOCK_HELD=no
}

obs_intent() { # ACTION VM
	printf '%s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$OBS_RUN_ID" "$1" "$2" >>"$OBS_LAB_STATE_DIR/intents.log"
}

obs_has_intent() { [[ -f "$OBS_LAB_STATE_DIR/intents.log" ]] && awk -v n="$1" '$3 == "launch" && $4 == n {f=1} END {exit !f}' "$OBS_LAB_STATE_DIR/intents.log"; }

# ---- installation token
obs_token_load() {
	local f="$OBS_LAB_STATE_DIR/install-token" t
	OBS_TOKEN=""
	[[ -f "$f" && ! -L "$f" ]] || return 1
	[[ -n "$(find "$f" -maxdepth 0 -perm 600 2>/dev/null)" ]] || { obs_err "install token has wrong permissions (expected 0600)"; return 1; }
	t="$(<"$f")"
	[[ "$t" =~ ^[0-9a-f]{64}$ ]] || { obs_err "install token is malformed"; return 1; }
	OBS_TOKEN="$t"
}

obs_token_ensure() {
	local f="$OBS_LAB_STATE_DIR/install-token" tmp
	if [[ ! -e "$f" ]]; then
		tmp="$f.tmp.$$"
		if ! (umask 077 && od -An -tx1 -N32 /dev/urandom | tr -d ' \n' >"$tmp") || ! mv "$tmp" "$f"; then
			rm -f "$tmp"
			obs_err "cannot create the install token"
			return 1
		fi
	fi
	obs_token_load
}

# obs_expected_digest VM: SHA-256 of the name-bound marker line.
obs_expected_digest() { printf 'obs-lab %s %s\n' "$1" "$OBS_TOKEN" | shasum -a 256 | awk '{print $1}'; }

# obs_render_cloud_init VM FILE: writes the cloud-init user data for VM
# (mode 0600). The token is substituted in-process, never passed as an argument.
obs_render_cloud_init() {
	local tmpl
	tmpl="$(<"$OBS_CLOUD_INIT_TEMPLATE")" || return 1
	[[ "$tmpl" == *@OBS_MARKER@* ]] || return 1
	(umask 077 && printf '%s\n' "${tmpl//@OBS_MARKER@/obs-lab $1 $OBS_TOKEN}" >"$2")
}

# ---- inventory
obs_inventory() {
	local out
	OBS_INVENTORY=""
	if ! out="$(multipass list --format json 2>/dev/null)"; then
		obs_err "cannot read the multipass inventory (multipass list failed): treated as a failure, not as absent"
		return 1
	fi
	if ! jq -es 'length == 1' <<<"$out" >/dev/null 2>&1 ||
		! jq -e '(.list | type) == "array"
		and all(.list[]; type == "object" and (.name | type) == "string" and (.state | type) == "string")
		and all(.list[]; (.name | length) > 0 and (.state | length) > 0)
		and ((.list | map(.name) | length) == (.list | map(.name) | unique | length))' <<<"$out" >/dev/null 2>&1; then
		obs_err "the multipass inventory is not a valid list (null, wrong type, missing or empty field, or duplicate name)"
		return 1
	fi
	OBS_INVENTORY="$out"
}

# obs_inv_has VM: 0 when the inventory has a row for VM. Absence is decided
# only here, never from an empty state.
obs_inv_has() { jq -e --arg n "$1" 'any(.list[]; .name == $n)' <<<"$OBS_INVENTORY" >/dev/null 2>&1; }
obs_inv_state() { jq -r --arg n "$1" '.list[] | select(.name == $n) | .state' <<<"$OBS_INVENTORY"; }

# Non-obs rows of the inventory, "name state" sorted (for the unchanged check).
obs_inv_others() {
	jq -r --arg a "$OBS_CONTROL_PLANE" --arg b "$OBS_WORKLOAD_NODE" --arg c "$OBS_PLATFORM_NODE" \
		'.list[] | select(.name != $a and .name != $b and .name != $c) | "\(.name) \(.state)"' <<<"$OBS_INVENTORY" | sort
}

# ---- classification: sets OBS_CLASS and OBS_DETAIL
#   absent | stopped | unmarked | foreign | unverifiable | owned
obs_classify() {
	local vm="$1" state out rc=0 digest
	OBS_DETAIL=""
	if ! obs_inv_has "$vm"; then OBS_CLASS=absent; return 0; fi
	state="$(obs_inv_state "$vm")"
	if [[ -z "$state" ]]; then
		OBS_CLASS=unverifiable OBS_DETAIL="inventory row without a state"
		return 0
	fi
	if [[ "$state" != Running ]]; then
		OBS_CLASS=stopped OBS_DETAIL="state $state: ownership not verified"
		return 0
	fi
	if [[ -z "$OBS_TOKEN" ]]; then
		OBS_CLASS=unverifiable OBS_DETAIL="no install token on this host"
		return 0
	fi
	# shellcheck disable=SC2016 # expands inside the VM
	out="$(multipass exec "$vm" -- sudo sh -c 'test -e "$1" || exit 3; sha256sum "$1"' _ "$OBS_MARKER_FILE" 2>/dev/null)" || rc=$?
	if ((rc == 3)); then OBS_CLASS=unmarked OBS_DETAIL="marker file absent"; return 0; fi
	if ((rc != 0)); then OBS_CLASS=unverifiable OBS_DETAIL="marker read failed (exit $rc)"; return 0; fi
	if [[ ! "$out" =~ ^([0-9a-f]{64})[[:space:]] ]]; then
		OBS_CLASS=unverifiable OBS_DETAIL="marker read returned unexpected output"
		return 0
	fi
	digest="${BASH_REMATCH[1]}"
	if [[ "$digest" == "$(obs_expected_digest "$vm")" ]]; then
		OBS_CLASS=owned
	else
		OBS_CLASS=foreign OBS_DETAIL="marker belongs to another installation or another VM"
	fi
}

# obs_explain VM: one message for a non-usable classification.
obs_explain() {
	local vm="$1"
	case "$OBS_CLASS" in
		stopped) echo "$vm is not running ($OBS_DETAIL). The intent log only shows whether an earlier run tried this name; identify the instance and decide separately." ;;
		unmarked)
			local intent="no intent entry exists for it"
			obs_has_intent "$vm" && intent="an intent entry exists for it (a launch by this tool was attempted)"
			echo "$vm has no installation marker; $intent. It is not adopted or deleted. Manual resolution: inspect the VM, then under a separate approval either delete it by name (multipass delete --purge $vm) or add the marker. This tool takes neither action." ;;
		foreign) echo "$vm is foreign: $OBS_DETAIL" ;;
		unverifiable) echo "$vm ownership cannot be verified: $OBS_DETAIL" ;;
		*) echo "$vm: $OBS_CLASS $OBS_DETAIL" ;;
	esac
}

# ---- health of an owned VM: sets OBS_DETAIL on failure
# obs_vm_ip VM: private IPv4 from multipass info (sets OBS_IP).
obs_vm_info() { multipass info "$1" --format json 2>/dev/null; }

obs_check_ip() { # VM INFO-JSON
	OBS_IP="$(jq -r --arg n "$1" '.info[$n].ipv4[0] // ""' <<<"$2" 2>/dev/null)"
	[[ -n "$OBS_IP" ]] && lab_is_private_host "$OBS_IP" && [[ "$OBS_IP" =~ ^[0-9.]+$ ]]
}

# obs_health VM [wait]: Running, cloud-init done, sizes as pinned, private IPv4.
# Memory and disk: multipass reports usable sizes, accepted between 85 % and
# 100 % of the requested size; CPUs must be equal.
obs_health() {
	local vm="$1" mode="${2:-}" ci rc=0 info p want_cpu want_mem want_disk cpu mem disk
	# The exit code is checked explicitly: callers use obs_health in a condition,
	# where set -e does not apply.
	if [[ "$mode" == wait ]]; then
		ci="$(multipass exec "$vm" -- timeout 900 cloud-init status --wait 2>/dev/null)" || rc=$?
	else
		ci="$(multipass exec "$vm" -- cloud-init status 2>/dev/null)" || rc=$?
	fi
	if ((rc != 0)); then OBS_DETAIL="cloud-init not done (exit $rc: ${ci:-no answer})"; return 1; fi
	grep -qx 'status: done' <<<"$ci" || { OBS_DETAIL="cloud-init not done (${ci:-no answer})"; return 1; }
	info="$(obs_vm_info "$vm")" || { OBS_DETAIL="multipass info failed"; return 1; }
	p="$(obs_size_prefix "$vm")" || { OBS_DETAIL="not an obs VM"; return 1; }
	want_cpu="OBS_${p}_CPUS" want_mem="OBS_${p}_MEMORY" want_disk="OBS_${p}_DISK"
	read -r cpu mem disk < <(jq -r --arg n "$vm" '.info[$n] | "\(.cpu_count // "") \(.memory.total // "") \(([.disks[]?.total] | first) // "")"' <<<"$info" 2>/dev/null)
	if [[ "$cpu" != "${!want_cpu}" ]]; then OBS_DETAIL="cpus $cpu, expected ${!want_cpu}"; return 1; fi
	if ! obs_size_ok "$mem" "${!want_mem}"; then OBS_DETAIL="memory $mem bytes, expected about ${!want_mem}"; return 1; fi
	if ! obs_size_ok "$disk" "${!want_disk}"; then OBS_DETAIL="disk $disk bytes, expected about ${!want_disk}"; return 1; fi
	obs_check_ip "$vm" "$info" || { OBS_DETAIL="IPv4 '${OBS_IP:-none}' is not private"; return 1; }
}

obs_size_ok() { # BYTES NG
	[[ "$1" =~ ^[0-9]+$ && "$2" =~ ^([0-9]+)G$ ]] || return 1
	awk -v b="$1" -v g="${BASH_REMATCH[1]}" 'BEGIN { w = g * 1073741824; exit !(b >= 0.85 * w && b <= w) }'
}

# ---- code inside a VM (SPEC-001 T11a, FR-010)
# Nothing in the user-writable transfer stage is ever run. Three fixed
# commands, sent by the host as `multipass exec VM -- sudo bash -c CMD obs-lab
# ARGS`, are the only way in; ARGS are paths, names and SHA-256s, never a
# secret. OBS_NODE_ROOT prefixes the paths: unset in a VM (sudo resets the
# environment), a fake root in tests.
#   OBS_NODE_CHECK   read-only: for each "DIR NAME SHA" prints ok, missing,
#                    mismatch or unsafe for /var/lib/obs-lab/DIR/NAME (unsafe:
#                    the file, or an existing directory above it, is not safe).
#   OBS_NODE_INSTALL step P1, after the prepare barrier: copies each missing
#                    file from the transfer stage into /var/lib/obs-lab/DIR
#                    (root, 0700) and checks the SHA-256 of the root copy. A
#                    root copy that exists with another hash stops the step
#                    (exit 4) before anything is overwritten; a failed copy
#                    removes only what this attempt created (exit 3).
#                    Existing directories and reused copies must be safe.
#   OBS_NODE_RUN     every node subcommand: checks the root copy of the node
#                    script against its expected SHA-256, then runs it. It
#                    never copies or installs anything.
# Safe: every path from / down to the file is not a link, is owned by root
# and is not writable by group or others (unsafe: exit 4 for install, 3 for
# run). With a safe chain only root can replace a file between its hash check
# and its use. Tests set OBS_NODE_ROOT and OBS_NODE_UID (their own uid); in a
# VM sudo resets the environment, so the owner is root.
OBS_NODE_CODE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../cluster/node" && pwd)"
# shellcheck disable=SC2034 # used by scripts/cluster/bootstrap.sh (transfer target)
OBS_NODE_STAGE=/home/ubuntu/obs-lab-stage

# shellcheck disable=SC2016 # expands inside the VM
OBS_NODE_CHECK='# obs-lab node-check
set -u
# A path is safe when it is not a link, is owned by root and is not
# writable by group or others: then only root can change what it holds.
o=0; [[ -n ${OBS_NODE_ROOT:-} ]] && o="${OBS_NODE_UID:-0}"
safe() { [[ ! -L $1 && -n "$(find "$1" -maxdepth 0 -user "$o" ! -perm -g+w ! -perm -o+w -print 2>/dev/null)" ]]; }
v="${OBS_NODE_ROOT:-}/var" r="${OBS_NODE_ROOT:-}/var/lib/obs-lab"
while (($# >= 3)); do
	f="$r/$1/$2" c=""
	for p in "${OBS_NODE_ROOT:-}/" "$v" "$v/lib" "$r" "$r/$1"; do
		if [[ -e $p || -L $p ]] && ! safe "$p"; then c=unsafe; fi
	done
	if [[ -n $c ]]; then echo "unsafe $1/$2"
	elif [[ ! -e $f && ! -L $f ]]; then echo "missing $1/$2"
	elif [[ -L $f || ! -f $f ]]; then echo "mismatch $1/$2"
	elif ! safe "$f"; then echo "unsafe $1/$2"
	elif [[ "$(sha256sum <"$f" | cut -d" " -f1)" == "$3" ]]; then echo "ok $1/$2"
	else echo "mismatch $1/$2"; fi
	shift 3
done'

# shellcheck disable=SC2016 # expands inside the VM
OBS_NODE_INSTALL='# obs-lab node-install
set -u
# A path is safe when it is not a link, is owned by root and is not
# writable by group or others: then only root can change what it holds.
o=0; [[ -n ${OBS_NODE_ROOT:-} ]] && o="${OBS_NODE_UID:-0}"
safe() { [[ ! -L $1 && -n "$(find "$1" -maxdepth 0 -user "$o" ! -perm -g+w ! -perm -o+w -print 2>/dev/null)" ]]; }
v="${OBS_NODE_ROOT:-}/var" r="${OBS_NODE_ROOT:-}/var/lib/obs-lab" u="${OBS_NODE_ROOT:-}/home/ubuntu/obs-lab-stage"
created=()
undo() { local i; for ((i = ${#created[@]} - 1; i >= 0; i--)); do rm -f "${created[i]}" 2>/dev/null || rmdir "${created[i]}" 2>/dev/null || true; done; }
for d in "${OBS_NODE_ROOT:-}/" "$v" "$v/lib"; do
	safe "$d" || { echo "node-install: $d is not owned by root or is writable by others: nothing copied" >&2; exit 4; }
done
for d in "$r" "$r/bin" "$r/stage"; do
	if [[ ! -e $d && ! -L $d ]]; then
		install -d -m 0700 -o root -g root "$d" || { undo; exit 3; }
		created+=("$d")
	elif [[ -L $d || ! -d $d ]]; then
		echo "node-install: $d is not a directory: nothing copied" >&2; undo; exit 4
	fi
	safe "$d" || { echo "node-install: $d is not owned by root or is writable by others: nothing copied" >&2; undo; exit 4; }
done
while (($# >= 3)); do
	d=$1 n=$2 s=$3; shift 3
	f="$r/$d/$n"
	if [[ -e $f || -L $f ]]; then
		if [[ ! -L $f && -f $f && "$(sha256sum <"$f" | cut -d" " -f1)" == "$s" ]]; then
			safe "$f" && continue
			echo "node-install: $d/$n is not owned by root or is writable by others: not reused" >&2; undo; exit 4
		fi
		echo "node-install: $d/$n exists with unexpected content: not overwritten" >&2; undo; exit 4
	fi
	if ! install -m 0700 -o root -g root "$u/$n" "$f"; then
		[[ -e $f ]] && created+=("$f")
		echo "node-install: copy of $d/$n failed" >&2; undo; exit 3
	fi
	created+=("$f")
	safe "$f" || { echo "node-install: $d/$n: the root copy is not owned by root or is writable by others" >&2; undo; exit 3; }
	if [[ "$(sha256sum <"$f" | cut -d" " -f1)" != "$s" ]]; then
		echo "node-install: $d/$n: SHA-256 of the root copy does not match" >&2; undo; exit 3
	fi
done
rm -rf "$u"'

# shellcheck disable=SC2016 # expands inside the VM
OBS_NODE_RUN='# obs-lab node-run
set -u
# A path is safe when it is not a link, is owned by root and is not
# writable by group or others: then only root can change what it holds.
o=0; [[ -n ${OBS_NODE_ROOT:-} ]] && o="${OBS_NODE_UID:-0}"
safe() { [[ ! -L $1 && -n "$(find "$1" -maxdepth 0 -user "$o" ! -perm -g+w ! -perm -o+w -print 2>/dev/null)" ]]; }
v="${OBS_NODE_ROOT:-}/var" b="${OBS_NODE_ROOT:-}/var/lib/obs-lab/bin" s=$1 n=$2
shift 2
[[ $n =~ ^[a-z][a-z0-9-]*[.]sh$ ]] || { echo "node-run: bad script name" >&2; exit 3; }
f="$b/$n"
[[ -f $f && ! -L $f ]] || { echo "node-run: $n is not installed" >&2; exit 3; }
for p in "${OBS_NODE_ROOT:-}/" "$v" "$v/lib" "${b%/bin}" "$b" "$f"; do
	safe "$p" || { echo "node-run: $p is not owned by root or is writable by others: not run" >&2; exit 3; }
done
[[ "$(sha256sum <"$f" | cut -d" " -f1)" == "$s" ]] || { echo "node-run: $n: SHA-256 does not match" >&2; exit 3; }
exec bash "$f" "$@"'

obs_node_check() { local vm=$1; shift; multipass exec "$vm" -- sudo bash -c "$OBS_NODE_CHECK" obs-lab "$@"; }
obs_node_install() { local vm=$1; shift; multipass exec "$vm" -- sudo bash -c "$OBS_NODE_INSTALL" obs-lab "$@"; }

# obs_exec VM SCRIPT SUBCOMMAND ARGS...: run a versioned node script
# (scripts/cluster/node/SCRIPT) through OBS_NODE_RUN. The expected SHA-256 is
# that of the file at this revision.
obs_exec() {
	local vm=$1 script=$2 sha
	shift 2
	sha="$(shasum -a 256 "$OBS_NODE_CODE_DIR/$script" | awk '{print $1}')" || return 3
	multipass exec "$vm" -- sudo bash -c "$OBS_NODE_RUN" obs-lab "$sha" "$script" "$@"
}
