#!/usr/bin/env bash
# Node side of phase `prepare` (SPEC-001 T11a, T11d, FR-009 to FR-012). Runs inside
# an obs VM as root, only through OBS_NODE_RUN (scripts/lib/obsvm.sh), which
# checks this file's SHA-256 first. The host runs the prepare barrier before
# every mutating subcommand and decides from the read-only state-* answers.
#
#   state-runtime  CVER RVER UNIT_SHA                     read-only
#   runtime        CVER RVER UNIT_SHA TARBALL RUNC UNIT   P2
#   state-kernel                                          read-only
#   kernel                                                P3
#   state-packages PKG=VER=SHA256...                      read-only
#   install        PKG=VER=SHA256...                      P6 (from the files)
#   cni                                                   P7, read-only
#   report         PKG=VER...                             P8, read-only
#
# state-* print one line "state: healthy|absent|partial|foreign: detail" and
# exit 0, or exit 1 with no state line when a tool they read fails (the state
# is then unknown). Exit codes otherwise: 0 done, 1 error, 4 refused (state this lab
# did not produce, nothing changed by this step), 5 FAIL (verification after
# a change). OBS_NODE_ROOT prefixes every path: empty in a VM, a fake root in
# tests.
set -euo pipefail

R="${OBS_NODE_ROOT:-}"
STAGE="$R/var/lib/obs-lab/stage"
LOGDIR="$R/var/lib/obs-lab/log"
CONTAINERD="$R/usr/local/bin/containerd"
RUNC="$R/usr/local/sbin/runc"
UNIT="$R/etc/systemd/system/containerd.service"
CONFIG="$R/etc/containerd/config.toml"
CONFIG_HEADER="# obs-lab: containerd config (SPEC-001 T11a)"
MODULES="$R/etc/modules-load.d/obs-lab.conf"
SYSCTL="$R/etc/sysctl.d/99-obs-lab.conf"
# Amendment A4: the five Kubernetes packages come from their pinned .deb files
# in the root stage, named as the index names them; no repository, no key.
ARCH=arm64
# The CNI plugins kubernetes-cni must provide: Q1 of T10b, G3a run 10
# (evidence/dev/2026-12-10-spec-001-t10b-metadata-3.txt). flannel itself comes
# from the pinned flannel CNI image. A new flannel or containerd pin needs
# this list reviewed.
CNI_REQUIRED="bridge host-local loopback portmap"
MODULES_CONTENT=$'overlay\nbr_netfilter'
SYSCTL_KEYS="net.bridge.bridge-nf-call-iptables net.bridge.bridge-nf-call-ip6tables net.ipv4.ip_forward"
SYSCTL_CONTENT=$'net.bridge.bridge-nf-call-iptables = 1\nnet.bridge.bridge-nf-call-ip6tables = 1\nnet.ipv4.ip_forward = 1'

die() { echo "prepare.sh: $*" >&2; exit 1; }
refuse() { echo "prepare.sh: REFUSED: $*" >&2; exit 4; }
fail() { echo "prepare.sh: FAIL: $*" >&2; exit 5; }
sha() { sha256sum <"$1" | cut -d' ' -f1; }
# same FILE CONTENT: a regular file (not a link) whose content is CONTENT.
same() { [[ -f $1 && ! -L $1 && "$(cat "$1")" == "$2" ]]; }
exists() { [[ -e $1 || -L $1 ]]; }
write_file() { # FILE MODE CONTENT
	mkdir -p "$(dirname "$1")"
	printf '%s\n' "$3" >"$1.obs-lab.tmp"
	chmod "$2" "$1.obs-lab.tmp"
	mv "$1.obs-lab.tmp" "$1"
}
# classify: sets CLASS from TODO (missing pieces, out of ALL) and BAD.
classify() { # ALL-COUNT
	if ((${#BAD[@]} > 0)); then CLASS=foreign DETAIL="${BAD[*]}"
	elif ((${#TODO[@]} == 0)); then CLASS=healthy DETAIL="nothing to do"
	elif ((${#TODO[@]} == $1)); then CLASS=absent DETAIL="${TODO[*]}"
	else CLASS=partial DETAIL="missing: ${TODO[*]}"; fi
}
emit() { echo "state: $CLASS: $DETAIL"; }

# check_pkgs PKG=VER...: each a package name and an exact version.
check_pkgs() {
	local p
	(($# > 0)) || die "no packages given"
	for p in "$@"; do
		[[ $p =~ ^[a-z0-9][a-z0-9.+-]*=[0-9][A-Za-z0-9.+~:-]*$ ]] || die "not PKG=VERSION: $p"
	done
}
# check_debs PKG=VER=SHA256...: a package name, an exact version, a SHA-256.
check_debs() {
	local p
	(($# > 0)) || die "no packages given"
	for p in "$@"; do
		[[ $p =~ ^[a-z0-9][a-z0-9.+-]*=[0-9][A-Za-z0-9.+~-]*=[0-9a-f]{64}$ ]] || die "not PKG=VERSION=SHA256: $p"
	done
}
# deb_file PKG=VER=SHA256: the root-owned copy of that package file.
deb_file() { local nv=${1%=*}; echo "$STAGE/${nv%%=*}_${nv#*=}_${ARCH}.deb"; }

# ------------------------------------------------------------------ runtime
containerd_version() { "$CONTAINERD" --version 2>/dev/null | awk 'NR == 1 {print $3}'; }
runc_version() { "$RUNC" --version 2>/dev/null | awk 'NR == 1 && $1 == "runc" && $2 == "version" {print $3}'; }

runtime_state() { # CVER RVER UNIT_SHA
	TODO=() BAD=()
	local v
	if exists "$CONTAINERD"; then
		v="$(containerd_version || true)"
		[[ "$v" == "v$1" ]] || BAD+=("containerd '${v:-unreadable}', pinned v$1")
	else TODO+=(containerd); fi
	if exists "$RUNC"; then
		v="$(runc_version || true)"
		[[ "$v" == "$2" ]] || BAD+=("runc '${v:-unreadable}', pinned $2")
	else TODO+=(runc); fi
	if exists "$UNIT"; then
		[[ -f $UNIT && ! -L $UNIT && "$(sha "$UNIT")" == "$3" ]] || BAD+=("containerd.service is not the pinned unit")
	else TODO+=(unit); fi
	if exists "$CONFIG"; then
		[[ -f $CONFIG && ! -L $CONFIG && "$(head -n 1 "$CONFIG")" == "$CONFIG_HEADER" ]] ||
			BAD+=("$CONFIG was not written by this lab")
	else TODO+=(config); fi
	systemctl is-enabled --quiet containerd 2>/dev/null && systemctl is-active --quiet containerd 2>/dev/null || TODO+=(service)
	classify 5
}

runtime() { # CVER RVER UNIT_SHA TARBALL RUNC UNIT
	(($# == 6)) || die "runtime: six arguments"
	runtime_state "$1" "$2" "$3"
	[[ $CLASS == foreign ]] && refuse "runtime: $DETAIL"
	local t
	for t in "${TODO[@]}"; do
		case $t in
			containerd)
				mkdir -p "$R/usr/local"
				tar -C "$R/usr/local" -xzf "$STAGE/$4" bin ;;
			runc) mkdir -p "$(dirname "$RUNC")"; install -m 0755 "$STAGE/$5" "$RUNC" ;;
			unit) mkdir -p "$(dirname "$UNIT")"; install -m 0644 "$STAGE/$6" "$UNIT" ;;
			config)
				local def
				def="$("$CONTAINERD" config default)" || die "containerd config default failed"
				[[ "$(grep -c 'SystemdCgroup = false' <<<"$def")" == 1 ]] ||
					die "containerd default config: expected exactly one 'SystemdCgroup = false'"
				write_file "$CONFIG" 0644 "$CONFIG_HEADER"$'\n'"${def/SystemdCgroup = false/SystemdCgroup = true}" ;;
			service) ;;
		esac
	done
	systemctl daemon-reload
	systemctl enable --now containerd
	runtime_state "$1" "$2" "$3"
	[[ $CLASS == healthy ]] || fail "runtime after the change: $CLASS: $DETAIL"
	echo "runtime: containerd v$1, runc $2, unit, config (SystemdCgroup = true), service active"
}

# ------------------------------------------------------------------- kernel
kernel_state() {
	TODO=() BAD=()
	local k m
	[[ -z "$(swapon --show --noheadings 2>/dev/null)" ]] || BAD+=("swap is active")
	if exists "$MODULES"; then same "$MODULES" "$MODULES_CONTENT" || BAD+=("$MODULES has other content"); else TODO+=(modules-file); fi
	if exists "$SYSCTL"; then same "$SYSCTL" "$SYSCTL_CONTENT" || BAD+=("$SYSCTL has other content"); else TODO+=(sysctl-file); fi
	for m in overlay br_netfilter; do
		[[ -d "$R/sys/module/$m" ]] || { TODO+=(modules-loaded); break; }
	done
	for k in $SYSCTL_KEYS; do
		[[ "$(sysctl -n "$k" 2>/dev/null)" == 1 ]] || { TODO+=(sysctl-live); break; }
	done
	classify 4
}

kernel() {
	kernel_state
	[[ $CLASS == foreign ]] && refuse "kernel: $DETAIL"
	exists "$MODULES" || write_file "$MODULES" 0644 "$MODULES_CONTENT"
	exists "$SYSCTL" || write_file "$SYSCTL" 0644 "$SYSCTL_CONTENT"
	modprobe overlay
	modprobe br_netfilter
	sysctl --system >/dev/null
	kernel_state
	[[ $CLASS == healthy ]] || fail "kernel after the change: $CLASS: $DETAIL"
	echo "kernel: overlay and br_netfilter loaded; $SYSCTL_KEYS = 1"
}

# ----------------------------------------------------------------- packages
# Each P6 install attempt writes one log under LOGDIR (review 2026-12-24, SF1):
#   obs-lab: submitted: PKG=VER=SHA256 x5   the checked files given to apt
#   obs-lab: missing: NAME...               packages not installed before it
#   ... apt's output, written as apt runs (survives an interruption) ...
#   obs-lab: apt-get exit: N                written once apt has returned
#   obs-lab: installed: PKG=VER=SHA256      one per package that was missing
#                                           and dpkg-query then shows at its pin
# A package at its pin is this lab's only with an "installed" record whose
# PKG=VER=SHA256 equals its pin and appears in the same log's submission. A
# log cut off before its "installed" records proves nothing: the package is
# then foreign (constitution II, VIII), and the VM is rebuilt, not repaired.
# The logs are read oldest first: a later log that records a package as missing
# ends any earlier ownership of it, so that attempt has to record its own
# install (third review, 2026-12-29). A package removed and reinstalled
# outside this step leaves no log and is not detected.
LOG_NAME_RE='^install-([0-9]{8}T[0-9]{6}Z)-[0-9]+[.]log$'

# install_logs: sets LOGS, the install logs, oldest first (by the UTC time in
# their names). Exits 1 when they cannot be listed, or when a name gives no
# time: "no logs" is concluded only from a directory that was listed, or that
# is known not to exist.
install_logs() {
	local d=$LOGDIR list log
	LOGS=()
	if ! exists "$d"; then
		# A directory that cannot be searched also hides its entries.
		while ! exists "$d"; do d="$(dirname "$d")"; done
		[[ -d $d && -x $d ]] || die "cannot search ${d#"$R"} for install logs: package state unknown"
		return 0
	fi
	[[ -d $d && ! -L $d ]] || die "${d#"$R"} is not a directory: package state unknown"
	list="$(find "$d" -mindepth 1 -maxdepth 1 -name 'install-*.log' 2>/dev/null)" || die "cannot list the install logs in ${d#"$R"}: package state unknown"
	[[ -n $list ]] || return 0
	list="$(LC_ALL=C sort <<<"$list")" || die "cannot sort the install logs: package state unknown"
	mapfile -t LOGS <<<"$list"
	for log in "${LOGS[@]}"; do
		[[ ${log##*/} =~ $LOG_NAME_RE ]] || die "install log name ${log##*/} gives no time: package state unknown"
	done
}

# new_log: sets LOG, the path of this attempt's log, which sorts after every
# earlier one. A clock behind the newest log would break that order: exit 1.
new_log() {
	local last="" now
	install_logs
	if ((${#LOGS[@]} > 0)) && [[ ${LOGS[${#LOGS[@]} - 1]##*/} =~ $LOG_NAME_RE ]]; then last=${BASH_REMATCH[1]}; fi
	now="$(date -u +%Y%m%dT%H%M%SZ)"
	[[ $now != "$last" ]] || { sleep 1; now="$(date -u +%Y%m%dT%H%M%SZ)"; }
	[[ -z $last || $now > $last ]] || die "the clock ($now) is not after the newest install log ($last): not installing"
	LOG="$LOGDIR/install-$now-$$.log"
}
LOG_TOKEN_RE='^[a-z0-9][a-z0-9.+-]*=[0-9][A-Za-z0-9.+~-]*=[0-9a-f]{64}$'

# scan_log LOG: reads one install log. Sets LOG_OWNED (" PKG=VER=SHA256 ..."
# with an installed record), LOG_SUBMITTED (the same, submitted), LOG_MISSING
# (" NAME ..." not installed before the attempt), LOG_FETCH
# (the first prohibited acquisition line, or empty) and LOG_BAD (why the log
# is not one this lab wrote, or empty). A log that cannot be read exits 1:
# its content is unknown, so nothing is decided from it.
# apt's acquisition lines ("Get:N SOURCE ...", LC_ALL=C) are allowed only for
# the files of the submission, given as PATH, file:PATH or file://PATH; any
# other source (http, https, mirror+..., another local path) is a fetch.
# The exact Get: text of a local install is not checked on real apt (T13).
scan_log() {
	local log=$1 lines=() line tok after="" i src t ok
	local -a sub=() miss=() srcs=()
	LOG_OWNED=" " LOG_SUBMITTED=" " LOG_MISSING=" " LOG_FETCH="" LOG_BAD=""
	[[ -f $log && ! -L $log ]] || die "install log ${log#"$R"} is not a regular file: package state unknown"
	mapfile -t lines 2>/dev/null <"$log" || die "cannot read install log ${log#"$R"}: package state unknown"
	if [[ ${lines[0]-} != "obs-lab: submitted: "* || ${lines[1]-} != "obs-lab: missing: "* ]]; then
		LOG_BAD="install log ${log#"$R"} has no submission record"; return 0
	fi
	read -ra sub <<<"${lines[0]#obs-lab: submitted: }"
	read -ra miss <<<"${lines[1]#obs-lab: missing: }"
	LOG_MISSING=" ${miss[*]-} "
	for tok in ${sub[@]+"${sub[@]}"}; do
		[[ $tok =~ $LOG_TOKEN_RE ]] || { LOG_BAD="install log ${log#"$R"}: malformed submission record"; return 0; }
		LOG_SUBMITTED+="$tok " t="$(deb_file "$tok")"
		srcs+=("$t" "file:$t" "file://$t")
	done
	for ((i = 2; i < ${#lines[@]}; i++)); do
		line=${lines[i]}
		if [[ -z $after ]]; then
			if [[ $line =~ ^obs-lab:\ apt-get\ exit:\ [0-9]+$ ]]; then after=1
			elif [[ $line == Get:* ]]; then
				src="$(awk '{print $2}' <<<"$line")" ok=""
				for t in ${srcs[@]+"${srcs[@]}"}; do [[ $src == "$t" ]] && ok=1; done
				[[ -n $ok || -n $LOG_FETCH ]] || LOG_FETCH=$line
			elif [[ $line == "obs-lab: "* ]]; then
				LOG_BAD="install log ${log#"$R"}: record '$line' before apt-get returned"; return 0
			fi
		elif [[ $line == "obs-lab: installed: "* ]]; then
			tok=${line#obs-lab: installed: }
			# Only a file of this submission, for a package missing before it.
			if [[ $LOG_SUBMITTED != *" $tok "* || " ${miss[*]-} " != *" ${tok%%=*} "* ]]; then
				LOG_BAD="install log ${log#"$R"}: installed record '$tok' without a matching submission"; return 0
			fi
			LOG_OWNED+="$tok "
		else
			LOG_BAD="install log ${log#"$R"}: unexpected line after apt-get returned"; return 0
		fi
	done
	return 0
}

# packages_state PKG=VER=SHA256...: TODO, BAD and CLASS of the five packages.
# A package tool that fails, or an install log that cannot be read (as
# opposed to answering "not installed"), stops here with exit 1: the state is
# unknown, so nothing is decided from it.
packages_state() { # PKG=VER=SHA256...
	TODO=() BAD=()
	local p nv name ver st holds audit arc=0 qrc log tok kept owned=" " submitted=" " fetched=""
	audit="$(dpkg --audit 2>/dev/null)" || arc=$?
	if [[ -n $audit ]]; then BAD+=("dpkg --audit reports unfinished packages")
	elif ((arc != 0)); then die "dpkg --audit failed (exit $arc) and reported nothing: package state unknown"; fi
	holds="$(apt-mark showhold 2>/dev/null)" || die "apt-mark showhold failed: holds unknown"
	holds=" $(xargs <<<"$holds") "
	# Every log, oldest first: a fetch seen by any attempt is never forgotten.
	install_logs
	for log in ${LOGS[@]+"${LOGS[@]}"}; do
		scan_log "$log"
		[[ -z $LOG_BAD ]] || BAD+=("$LOG_BAD")
		[[ -z $LOG_FETCH || -n $fetched ]] || fetched="${log#"$R"}: $LOG_FETCH"
		# Missing before this attempt: an earlier install of it no longer counts.
		kept=" "
		for tok in $owned; do
			[[ $LOG_MISSING == *" ${tok%%=*} "* ]] || kept+="$tok "
		done
		owned="$kept${LOG_OWNED# }" submitted+="${LOG_SUBMITTED# }"
	done
	[[ -z $fetched ]] || BAD+=("an earlier install fetched a package from the network ($fetched)")
	for p in "$@"; do
		nv=${p%=*} qrc=0
		name=${nv%%=*} ver=${nv#*=}
		# dpkg-query exits 1 for a package it does not know, 2 on an error.
		st="$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$name" 2>/dev/null)" || qrc=$?
		((qrc <= 1)) || die "dpkg-query failed for $name (exit $qrc): package state unknown"
		if [[ $st == "installed $ver" ]]; then
			# At its pin; ours only with an installed record of this exact file.
			if [[ $owned == *" $p "* ]]; then
				[[ $holds == *" $name "* ]] || TODO+=("hold:$name")
			elif [[ $submitted == *" $p "* ]]; then
				BAD+=("$name is installed at its pin, but its install by this lab is not recorded (submitted to apt only)")
			else
				BAD+=("$name is installed at its pin, but no install of it by this lab is recorded")
			fi
		elif [[ $st == installed\ * ]]; then
			BAD+=("$name installed at ${st#installed }, pinned $ver")
		else
			TODO+=("$name")
		fi
	done
	classify "$#"
	# absent means none of the packages is installed; a missing hold alone is partial.
	[[ $CLASS == absent && " ${TODO[*]} " == *" hold:"* ]] && CLASS=partial DETAIL="missing: ${TODO[*]}"
	return 0
}

# check_files PKG=VER=SHA256...: each root-owned copy is a regular file with
# its pinned SHA-256, and its control fields name the pinned package, version
# and architecture. Read-only; a difference refuses before apt runs.
check_files() {
	local p f nv name ver field got
	for p in "$@"; do
		f="$(deb_file "$p")" nv=${p%=*}
		name=${nv%%=*} ver=${nv#*=}
		[[ -f $f && ! -L $f ]] || refuse "$name: ${f#"$R"} is missing or not a regular file"
		[[ "$(sha "$f")" == "${p##*=}" ]] || refuse "$name: the root-owned copy ${f#"$R"} does not match its pinned SHA-256"
		for field in "Package=$name" "Version=$ver" "Architecture=$ARCH"; do
			got="$(dpkg-deb --field "$f" "${field%%=*}")" || refuse "$name: cannot read the control field ${field%%=*}"
			[[ "$got" == "${field#*=}" ]] || refuse "$name: control field ${field%%=*} is '$got', pinned '${field#*=}'"
		done
	done
}

# new_archives: a new, empty, root-owned directory for apt's package archives
# (with an empty partial/ directory: this lab's choice, not a shown requirement
# of apt), used by the simulation, the
# download check and the install of one attempt. apt reuses an archive already
# in its archive directory when name, version, architecture and size match,
# without comparing it with the file it was given (apt 2.8.3 source,
# pkgAcqArchive); in a new empty directory there is none, so the file apt
# installs can only be the checked one. Sets APT_ARCHIVES (apt options).
new_archives() {
	local base="$R/var/lib/obs-lab/apt-archives" d
	[[ -d $base ]] || mkdir -m 0700 "$base"
	d="$base/$(date -u +%Y%m%dT%H%M%SZ)-$$"
	mkdir -m 0700 "$d" || die "cannot create a new apt archive directory ${d#"$R"}"
	mkdir -m 0700 "$d/partial"
	APT_ARCHIVES=(-o "Dir::Cache::Archives=$d/")
}

# pin_of NAME PKG=VER=SHA256...: the pinned version of NAME, or nothing.
pin_of() {
	local n=$1 p nv
	shift
	for p in "$@"; do nv=${p%=*}; [[ ${nv%%=*} == "$n" ]] && { echo "${nv#*=}"; return 0; }; done
	return 0
}

# One line of apt-get --print-uris: 'URI' NAME SIZE [TYPE:HASH] (apt 2.8.3's
# source; the hash may be empty). NAME holds no whitespace of any kind.
URI_RECORD_RE="^'([^']+)' [^[:space:]]+ [0-9]+( ([A-Za-z0-9]+:[0-9A-Fa-f]+)?)?\$"

# check_plan MISSING -- PKG=VER=SHA256...: the simulated install of the files
# installs exactly the packages in MISSING (those not installed yet), each at
# its pin, configures only those, and changes nothing else: no other package,
# no upgrade, no removal, no other configuration, no download. apt changes
# nothing here (-s and --print-uris), with the archive directory of the
# attempt. What apt printed is kept next to the install logs, also when the
# plan is refused: plan-TIME-PID.simulate.txt, .uris.txt and .uris-stderr.txt.
check_plan() {
	local missing=() files=() p want line name ver planned=() sim uris uri ok out
	while [[ $1 != -- ]]; do missing+=("$1"); shift; done
	shift
	for p in "$@"; do files+=("$(deb_file "$p")"); done
	mkdir -p "$LOGDIR"
	out="$LOGDIR/plan-$(date -u +%Y%m%dT%H%M%SZ)-$$"
	LC_ALL=C apt-get "${APT_ARCHIVES[@]}" install -s --no-download --no-install-recommends "${files[@]}" >"$out.simulate.txt" 2>&1 ||
		refuse "simulated install failed: $(tail -n 1 "$out.simulate.txt")"
	sim="$(cat "$out.simulate.txt")" || die "cannot read ${out#"$R"}.simulate.txt"
	while IFS= read -r line; do
		case $line in
			Inst\ *)
				name="$(awk '{print $2}' <<<"$line")"
				[[ $line =~ ^Inst\ [^\ ]+\ \[ ]] && refuse "simulated install upgrades $name"
				ver="$(sed -nE 's/^Inst [^ ]+ \(([^ ]+) .*/\1/p' <<<"$line")"
				want="$(pin_of "$name" "$@")"
				[[ -n $want ]] || refuse "simulated install adds $name, which is not one of the pinned packages"
				[[ "$ver" == "$want" ]] || refuse "simulated install of $name is ${ver:-unreadable}, pinned $want"
				planned+=("$name") ;;
			Conf\ *)
				# Configuring is part of installing; only the packages
				# being installed, at their pins, may be configured.
				name="$(awk '{print $2}' <<<"$line")"
				ver="$(sed -nE 's/^Conf [^ ]+ \(([^ ]+) .*/\1/p' <<<"$line")"
				[[ " ${missing[*]} " == *" $name "* ]] || refuse "simulated install configures $name, which is not one of the packages to install"
				want="$(pin_of "$name" "$@")"
				[[ "$ver" == "$want" ]] || refuse "simulated configuration of $name is ${ver:-unreadable}, pinned $want" ;;
			Remv\ * | Purg\ *) refuse "simulated install removes $(awk '{print $2}' <<<"$line")" ;;
		esac
	done <<<"$sim"
	[[ "$(printf '%s\n' ${planned[@]+"${planned[@]}"} | sort | xargs)" == "$(printf '%s\n' "${missing[@]}" | sort | xargs)" ]] ||
		refuse "simulated install [${planned[*]-}] is not exactly the packages not installed yet [${missing[*]}]"
	# Nothing may be fetched, and no other file taken. Fails closed: every
	# line apt prints on stdout must be a record 'URI' NAME SIZE [TYPE:HASH]
	# whose URI is one of the submitted files, given as PATH, file:PATH or
	# file://PATH (as in scan_log). No line at all is fine: nothing to fetch.
	# stderr (warnings) is shown, not judged; a nonzero exit is refused. The
	# form real apt prints is not checked yet (T13).
	LC_ALL=C apt-get "${APT_ARCHIVES[@]}" install --print-uris -qq --no-install-recommends "${files[@]}" >"$out.uris.txt" 2>"$out.uris-stderr.txt" ||
		refuse "download check failed: $(cat "$out.uris.txt" "$out.uris-stderr.txt" | tail -n 1)"
	# Read in one checked step: a read that fails part way is an error, never
	# the end of the list.
	uris="$(cat "$out.uris.txt")" || die "cannot read ${out#"$R"}.uris.txt"
	sed 's/^/packages: download check, apt stderr: /' "$out.uris-stderr.txt" >&2
	while IFS= read -r line; do
		[[ -n $line ]] || continue
		[[ $line =~ $URI_RECORD_RE ]] || refuse "the download check printed a line that is not a URI record: '$line'"
		uri=${BASH_REMATCH[1]} ok=""
		for p in "${files[@]}"; do [[ $uri == "$p" || $uri == "file:$p" || $uri == "file://$p" ]] && ok=1; done
		[[ -z $ok ]] || continue
		case $uri in
			/* | file:*) refuse "the install would take a local file that was not submitted: $line" ;;
			*) refuse "the install would download: $line" ;;
		esac
	done <<<"$uris"
	echo "packages: plan checked; apt's output kept in ${out#"$R"}.*"
}

install_debs() { # PKG=VER=SHA256...
	local p n missing=() files=() log LOG="" rc=0 st qrc
	check_debs "$@"
	packages_state "$@"
	[[ $CLASS == foreign ]] && refuse "packages: $DETAIL"
	# On a retry only the packages not installed yet are expected in the plan.
	for p in "${TODO[@]}"; do [[ $p == hold:* ]] || missing+=("$p"); done
	if ((${#missing[@]} > 0)); then
		check_files "$@"
		new_archives
		check_plan "${missing[@]}" -- "$@"
		for p in "$@"; do files+=("$(deb_file "$p")"); done
		mkdir -p "$LOGDIR"
		new_log
		log=$LOG
		[[ ! -e $log ]] || die "install log ${log#"$R"} exists already"
		printf 'obs-lab: submitted: %s\nobs-lab: missing: %s\n' "$*" "${missing[*]}" >"$log"
		# Downloads disabled: a package apt would have to fetch makes the
		# install fail. This does not make the install equal the simulation.
		LC_ALL=C DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 "${APT_ARCHIVES[@]}" install -y --no-download --no-install-recommends "${files[@]}" >>"$log" 2>&1 || rc=$?
		echo "obs-lab: apt-get exit: $rc" >>"$log"
		# Whatever apt's exit code: record each package that was missing
		# before this attempt and is now at its pin, and nothing else.
		for p in "$@"; do
			n=${p%%=*} qrc=0
			[[ " ${missing[*]} " == *" $n "* ]] || continue
			st="$(dpkg-query -W -f='${db:Status-Status} ${Version}' "$n" 2>/dev/null)" || qrc=$?
			((qrc <= 1)) || die "dpkg-query failed for $n (exit $qrc) after apt-get: the packages step is not done"
			[[ $st != "installed $(cut -d= -f2 <<<"$p")" ]] || echo "obs-lab: installed: $p" >>"$log"
		done
		cat "$log"
		# The same scan as for earlier logs; the log stays, so a retry refuses too.
		scan_log "$log"
		[[ -z $LOG_FETCH ]] || fail "apt-get fetched a package: $LOG_FETCH"
		[[ -z $LOG_BAD ]] || die "$LOG_BAD"
		((rc == 0)) || die "apt-get install exit $rc: the packages step is not done"
	fi
	apt-mark hold "${@%%=*}" >/dev/null
	packages_state "$@"
	[[ $CLASS == healthy ]] || fail "packages after the install: $CLASS: $DETAIL"
	if ((${#missing[@]} > 0)); then
		echo "packages: installed this run from the checked files: ${missing[*]}; all five at their pins and held"
	else
		echo "packages: nothing installed this run; the five are at their pins, installed by an earlier attempt of this step (its log records the install), and now held"
	fi
}

# ---------------------------------------------------------------------- cni
cni() {
	local files p dump
	files="$(dpkg -L kubernetes-cni 2>/dev/null)" || refuse "kubernetes-cni is not installed"
	for p in $CNI_REQUIRED; do
		grep -qx "/opt/cni/bin/$p" <<<"$files" || refuse "kubernetes-cni has no /opt/cni/bin/$p"
	done
	! grep -qx /opt/cni/bin/flannel <<<"$files" || refuse "kubernetes-cni ships /opt/cni/bin/flannel"
	dump="$("$CONTAINERD" config dump)" || refuse "containerd config dump failed"
	grep -Eq "^[[:space:]]*bin_dirs = \[['\"]/opt/cni/bin['\"]\]$" <<<"$dump" ||
		refuse "containerd's effective CNI binary directory is not exactly /opt/cni/bin"
	grep -Eq '^[[:space:]]*use_internal_loopback = false$' <<<"$dump" ||
		refuse "containerd does not take loopback from the binary"
	echo "cni: [$CNI_REQUIRED] in kubernetes-cni; no flannel binary from the package; containerd uses /opt/cni/bin and the loopback binary"
}

# ------------------------------------------------------------------- report
report() { # PKG=VER...
	local p st qrc holds list
	echo "kernel: $(uname -r)"
	echo "containerd: $(containerd_version || true)"
	echo "runc: $(runc_version || true)"
	for p in "$@"; do
		qrc=0
		st="$(dpkg-query -W -f='${db:Status-Status} ${Version}' "${p%%=*}" 2>/dev/null)" || qrc=$?
		# exit 1: dpkg-query does not know the package; anything else is an error.
		case $qrc in
			0) echo "package ${p%%=*}: $st" ;;
			1) echo "package ${p%%=*}: absent" ;;
			*) die "report: dpkg-query failed for ${p%%=*} (exit $qrc)" ;;
		esac
	done
	holds="$(apt-mark showhold 2>/dev/null)" || die "report: apt-mark showhold failed"
	echo "holds: $(xargs <<<"$holds")"
	if [[ -f "$R/sys/fs/cgroup/cgroup.controllers" ]]; then echo "cgroup: v2"; else echo "cgroup: not v2"; fi
	# dpkg also knows removed packages whose configuration files remain
	# (config-files): only those with status "installed" are listed.
	list="$(dpkg-query -W -f='${db:Status-Status} ${Package} ${Version}\n' 2>/dev/null)" || die "report: dpkg-query failed to list the installed packages"
	echo "installed packages:"
	awk '$1 == "installed" {print $2, $3}' <<<"$list"
}

cmd="${1:-}"
shift || true
case $cmd in
	state-runtime) (($# == 3)) || die "state-runtime: three arguments"; runtime_state "$@"; emit ;;
	runtime) runtime "$@" ;;
	state-kernel) kernel_state; emit ;;
	kernel) kernel ;;
	state-packages) check_debs "$@"; packages_state "$@"; emit ;;
	install) install_debs "$@" ;;
	cni) cni ;;
	report) check_pkgs "$@"; report "$@" ;;
	*) die "unknown subcommand '$cmd'" ;;
esac
