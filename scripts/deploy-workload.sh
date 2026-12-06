#!/usr/bin/env bash
# Deploy incident-workload to the workload node and validate the installation
# (SPEC-002 T8). This is an install check, not a calibration: the CPU time of
# the smoke request is printed as an observation only.
#
# Usage: deploy-workload.sh bin/image/incident-workload-<rev>.meta
#
# Phases (each one reports what is applied if a later phase fails):
#   0 preflight   lab guard, node role label, rendered manifests
#   1 namespace   if `workload` is absent: server dry run, then create
#                 (records whether this run created it)
#   2 dry run     server-side dry run of Service and Deployment (needs the
#                 namespace to exist, hence phase 1 first)
#   3 apply       Service, then Deployment
#   4 rollout     kubectl rollout status
#   5 verify      exactly one pod, on the workload node, QoS Guaranteed, Ready,
#                 running the expected image (config digest C or manifest M,
#                 depending on the form the runtime reports; stated in output)
#   6 smoke       through a port-forward to the verified pod, on a local port
#                 kubectl picks and reports (never a fixed port), with curl
#                 time limits: one GET /work?ms=50 must succeed;
#                 then /metrics must be OpenMetrics, contain the /work latency
#                 histogram, count that request and carry its trace_id exemplar
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/lib/guard.sh
source "$ROOT/scripts/lib/guard.sh"
# shellcheck source=scripts/lib/image.sh
source "$ROOT/scripts/lib/image.sh"

NS=workload
APP=incident-workload
MANIFESTS=$ROOT/deploy/incident-workload

say() { echo "deploy-workload: $*"; }
ns_state="not checked" svc_result="not applied" deploy_result="not applied"
report_applied() {
	echo "deploy-workload: applied so far: namespace $NS: $ns_state; service: $svc_result; deployment: $deploy_result" >&2
}
die() {
	echo "deploy-workload: $*" >&2
	report_applied
	exit 1
}

work=$(mktemp -d)
pf_pid=""
cleanup() {
	if [[ -n "$pf_pid" ]]; then kill "$pf_pid" 2>/dev/null || true; wait "$pf_pid" 2>/dev/null || true; fi
	rm -rf "$work"
}
trap cleanup EXIT

# ---- phase 0: preflight
meta=${1:-}
[[ -n "$meta" && -f "$meta" ]] || die "usage: deploy-workload.sh <bin/image/...meta>"
REF=$(read_meta "$meta" IMAGE_REF) || die "IMAGE_REF missing in $meta"
M=$(read_meta "$meta" MANIFEST_DIGEST) || die "MANIFEST_DIGEST missing in $meta"
C=$(read_meta "$meta" CONFIG_DIGEST) || die "CONFIG_DIGEST missing in $meta"
[[ "$REF" =~ ^localhost/incident-workload:[0-9a-f]{7,40}$ ]] || die "unexpected IMAGE_REF '$REF'"

lab_guard || die "lab guard refused: nothing changed"
NODE=${LAB_WORKLOAD_NODE:-}
[[ -n "$NODE" ]] || die "LAB_WORKLOAD_NODE not set: nothing changed"
pool=$(labctl get node "$NODE" -o json | jq -r '.metadata.labels["lab.io/pool"] // ""') || die "cannot read node $NODE"
[[ "$pool" == workload ]] || die "$NODE has lab.io/pool='$pool', expected workload: nothing changed"

sed "s|IMAGE_REF|$REF|" "$MANIFESTS/deployment.yaml" >"$work/deployment.yaml"
if [[ $(grep -c "image: $REF\$" "$work/deployment.yaml") -ne 1 ]] || grep -q IMAGE_REF "$work/deployment.yaml"; then
	die "rendering the image reference failed: nothing changed"
fi
say "image $REF (manifest M=$M, config C=$C)"

# ---- phase 1: namespace
existing_ns=$(labctl get namespace "$NS" --ignore-not-found -o name) || die "cannot query namespace $NS: nothing changed"
if [[ -n "$existing_ns" ]]; then
	ns_state="pre-existing (not created by this run)"
	say "namespace $NS already exists: not created"
else
	labctl create -f "$MANIFESTS/namespace.yaml" --dry-run=server >/dev/null || die "namespace dry run failed: nothing changed"
	labctl create -f "$MANIFESTS/namespace.yaml" >/dev/null || die "namespace create failed: nothing changed"
	ns_state="created by this run"
	say "namespace $NS created by this run"
fi

# ---- phase 2: server-side dry run of the workload objects
labctl apply --dry-run=server -f "$MANIFESTS/service.yaml" -f "$work/deployment.yaml" >/dev/null ||
	die "server-side dry run of Service/Deployment failed"
say "dry run ok: service and deployment"

# ---- phase 3: apply
out=$(labctl apply -f "$MANIFESTS/service.yaml") || die "service apply failed"
svc_result=${out##* }
say "$out"
out=$(labctl apply -f "$work/deployment.yaml") || die "deployment apply failed"
deploy_result=${out##* }
say "$out"

# ---- phase 4: rollout (no --request-timeout: it is a watch; --timeout bounds it)
labctl_stream -n "$NS" rollout status "deployment/$APP" --timeout=180s ||
	die "rollout did not complete"

# ---- phase 5: verify the pod
pods=$(labctl -n "$NS" get pods -l "app.kubernetes.io/name=$APP" -o json) || die "cannot list pods"
live=$(jq '[.items[] | select(.metadata.deletionTimestamp == null)]' <<<"$pods")
[[ $(jq length <<<"$live") -eq 1 ]] || die "expected exactly 1 live pod, found $(jq length <<<"$live")"
pod=$(jq -r '.[0].metadata.name' <<<"$live")
fails=0
check() { if [[ "$2" == "$3" ]]; then say "verify: $1 = $2"; else echo "deploy-workload: verify FAILED: $1 = '$2', expected '$3'" >&2; fails=1; fi; }
check "pod $pod node" "$(jq -r '.[0].spec.nodeName' <<<"$live")" "$NODE"
check "QoS class" "$(jq -r '.[0].status.qosClass' <<<"$live")" Guaranteed
check "Ready" "$(jq -r '.[0].status.conditions[]? | select(.type == "Ready") | .status' <<<"$live")" True
check "container image" "$(jq -r '.[0].status.containerStatuses[0].image' <<<"$live")" "$REF"
image_id=$(jq -r '.[0].status.containerStatuses[0].imageID' <<<"$live")
if [[ "$image_id" =~ ^sha256:[0-9a-f]{64}$ ]]; then
	check "running image (pod imageID is a config digest, compared with C)" "$image_id" "$C"
elif [[ "$image_id" =~ @(sha256:[0-9a-f]{64})$ ]]; then
	check "running image (pod imageID is a repo digest, compared with M)" "${BASH_REMATCH[1]}" "$M"
else
	echo "deploy-workload: verify FAILED: unrecognised pod imageID '$image_id'" >&2
	fails=1
fi
say "restarts: $(jq -r '.[0].status.containerStatuses[0].restartCount' <<<"$live")"
((fails == 0)) || die "pod verification failed"

# ---- phase 6: smoke through a port-forward
# Forward to the pod verified above, on a local port kubectl picks itself
# (":8080"), and talk only to the port kubectl reports it is listening on. A
# fixed port could reach some other local process if kubectl failed to bind.
# kubectl is started directly (not through a shell function) so that $! is its
# own PID and cleanup stops it; the kubeconfig and context are pinned as in labctl.
kubectl --kubeconfig "$LAB_KUBECONFIG_FILE" --context "$LAB_KUBE_CONTEXT" -n "$NS" port-forward --address 127.0.0.1 "pod/$pod" :8080 >"$work/pf.log" 2>&1 &
pf_pid=$!
pf_alive() { kill -0 "$pf_pid" 2>/dev/null; }
port=""
for _ in $(seq 1 50); do
	port=$(sed -nE 's/^Forwarding from 127\.0\.0\.1:([0-9]{1,5}) -> 8080$/\1/p' "$work/pf.log" | head -1)
	[[ -n "$port" ]] && break
	pf_alive || break
	sleep 0.2
done
[[ -n "$port" && "$port" -ge 1 && "$port" -le 65535 ]] ||
	die "port-forward to pod/$pod did not report a listening port ($(tr '\n' ' ' <"$work/pf.log"))"
pf_alive || die "port-forward to pod/$pod exited after reporting port $port ($(tr '\n' ' ' <"$work/pf.log"))"
say "port-forward: pod/$pod 8080 -> 127.0.0.1:$port (port chosen by kubectl)"
base=http://127.0.0.1:$port
# fetch PATH [curl args...]: body -> $work/body, headers -> $work/headers, prints HTTP code
fetch() {
	local path=$1; shift
	pf_alive || return 1
	curl -sS --noproxy 127.0.0.1 --connect-timeout 2 --max-time 10 -o "$work/body" -D "$work/headers" -w '%{http_code}' "$@" "$base$path" 2>>"$work/curl.err" || return 1
	pf_alive
}
up=no
for _ in $(seq 1 25); do
	pf_alive || break
	if [[ "$(fetch /healthz)" == 200 ]]; then up=yes; break; fi
	sleep 0.2
done
[[ "$up" == yes ]] || die "pod/$pod did not answer /healthz through port $port ($(tr '\n' ' ' <"$work/pf.log"))"

code=$(fetch '/work?ms=50') || die "GET /work?ms=50 failed through the port-forward"
[[ "$code" == 200 ]] || die "GET /work?ms=50 returned HTTP $code"
jq -e '.requested_cpu_ms == 50 and .iterations > 0' "$work/body" >/dev/null || die "unexpected /work body: $(cat "$work/body")"
trace_id=$(jq -r .trace_id "$work/body")
say "smoke: GET /work?ms=50 -> 200, iterations=$(jq -r .iterations "$work/body"), trace_id=$trace_id"
say "observation (not a calibration result): cpu_ms=$(jq -r .cpu_ms "$work/body") wall_ms=$(jq -r .wall_ms "$work/body")"

code=$(fetch /metrics -H 'Accept: application/openmetrics-text;version=1.0.0') ||
	die "GET /metrics failed through the port-forward"
[[ "$code" == 200 ]] || die "GET /metrics returned HTTP $code"
grep -iq '^content-type: application/openmetrics-text' "$work/headers" || die "/metrics is not OpenMetrics: $(grep -i '^content-type' "$work/headers")"
grep -q '^http_server_request_duration_seconds_bucket{code="200",method="GET",route="/work",le=' "$work/body" ||
	die "/metrics lacks the /work latency histogram"
count=$(awk '$1 == "http_server_requests_total{code=\"200\",method=\"GET\",route=\"/work\"}" {print $2}' "$work/body")
if [[ -z "$count" ]] || ! awk -v n="$count" 'BEGIN { exit !(n >= 1) }'; then
	die "/metrics does not count the /work request"
fi
grep -q "trace_id=\"$trace_id\"" "$work/body" || die "/metrics has no exemplar with the smoke request's trace_id"
[[ "$(tail -1 "$work/body")" == "# EOF" ]] || die "/metrics does not end with # EOF"
say "smoke: /metrics is OpenMetrics, has the /work histogram, counts $count /work request(s), carries trace_id $trace_id"

say "applied by this run: namespace $NS: $ns_state; service: $svc_result; deployment: $deploy_result"
say "OK (install validated; WORK_ITERATIONS_PER_MS not pinned until T9)"
