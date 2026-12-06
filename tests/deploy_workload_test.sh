#!/usr/bin/env bash
# Tests for scripts/deploy-workload.sh (SPEC-002 T8). Fake kubectl (stateful
# namespace and applied objects, configurable pod), fake port-forward process
# and fake curl; never touches a real cluster.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'reap; rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin"
# shellcheck source=tests/lib/lab_fixture.sh
source "$ROOT/tests/lib/lab_fixture.sh"
lab_fixture "$WORK/root"

REF=localhost/incident-workload:abc1234
M=sha256:$(printf '%064d' 1 | tr 0 a)
C=sha256:$(printf '%064d' 2 | tr 0 c)
TID=4bf92f3577b34da6a3ce929d0e0e4736

cat >"$WORK/bin/kubectl" <<'FAKE'
#!/usr/bin/env bash
echo "kubectl $*" >>"$FAKE_LOG"
S=$FAKE_STATE
args="$*"
case "$args" in
	*" config get-contexts -o name") echo lab ;;
	*".contexts[?"*) echo lab-cluster ;;
	*".clusters[?"*) echo "https://192.168.64.2:6443" ;;
	*"get nodes -o jsonpath"*) printf 'cp \nw1 \nw2 \n' ;;
	*" get node w1 -o json") printf '{"metadata":{"labels":{"lab.io/pool":"%s"}}}\n' "${FAKE_POOL-workload}" ;;
	*" get namespace workload --ignore-not-found -o name") [[ -e $S/ns ]] && echo namespace/workload || true ;;
	*" create -f "*"namespace.yaml --dry-run=server") [[ -z "${FAKE_NS_DRYRUN_FAIL:-}" ]] ;;
	*" create -f "*"namespace.yaml") [[ -e $S/ns ]] && exit 1; touch "$S/ns"; echo "namespace/workload created" ;;
	*" apply --dry-run=server "*)
		[[ -e $S/ns ]] || { echo 'namespaces "workload" not found' >&2; exit 1; }
		[[ -z "${FAKE_APPLY_DRYRUN_FAIL:-}" ]] ;;
	*" apply -f "*"service.yaml")
		[[ -n "${FAKE_SVC_FAIL:-}" ]] && exit 1
		if [[ -e $S/svc ]]; then echo "service/incident-workload unchanged"; else touch "$S/svc"; echo "service/incident-workload created"; fi ;;
	*" apply -f "*"deployment.yaml")
		[[ -n "${FAKE_DEPLOY_FAIL:-}" ]] && exit 1
		cp "${args##* }" "$S/rendered.yaml"
		if [[ -e $S/deploy ]]; then echo "deployment.apps/incident-workload configured"; else touch "$S/deploy"; echo "deployment.apps/incident-workload created"; fi ;;
	*" rollout status deployment/incident-workload --timeout=180s") [[ -z "${FAKE_ROLLOUT_FAIL:-}" ]] ;;
	*" get pods -l app.kubernetes.io/name=incident-workload -o json")
		n=${FAKE_PODS:-1} items=""
		for ((i = 0; i < n; i++)); do
			[[ -n "$items" ]] && items+=","
			items+=$(printf '{"metadata":{"name":"incident-workload-%d"},"spec":{"nodeName":"%s"},"status":{"qosClass":"%s","conditions":[{"type":"Ready","status":"%s"}],"containerStatuses":[{"image":"%s","imageID":"%s","restartCount":0}]}}' \
				"$i" "${FAKE_POD_NODE:-w1}" "${FAKE_QOS:-Guaranteed}" "${FAKE_READY:-True}" "${FAKE_IMAGE:-$FAKE_REF}" "${FAKE_IMAGE_ID:-$FAKE_C}")
		done
		echo "{\"items\":[$items]}" ;;
	*" port-forward --address 127.0.0.1 pod/incident-workload-0 :8080")
		if [[ -n "${FAKE_PF_FAIL:-}" ]]; then # e.g. cannot bind: never reports a port
			echo "error: unable to listen on any of the requested ports" >&2; exit 1
		fi
		echo $$ >"$S/pf.pid"
		if [[ -z "${FAKE_PF_SILENT:-}" ]]; then
			echo "Forwarding from 127.0.0.1:${FAKE_PF_PORT:-43117} -> 8080"
			echo "${FAKE_PF_PORT:-43117}" >"$S/pf.port"
		fi
		[[ -n "${FAKE_PF_EXIT_AFTER_PORT:-}" ]] && exit 1
		exec sleep "${FAKE_PF_SLEEP:-60}" </dev/null >/dev/null 2>&1 ;;
	*) echo "fake kubectl: unexpected: $args" >&2; exit 1 ;;
esac
FAKE

cat >"$WORK/bin/curl" <<'FAKE'
#!/usr/bin/env bash
echo "curl $*" >>"$FAKE_LOG"
body="" headers="" url=""
while (($#)); do
	case $1 in
		-o) body=$2; shift ;;
		-D) headers=$2; shift ;;
		-w | -H | --noproxy | --connect-timeout | --max-time) shift ;;
		http*) url=$1 ;;
	esac
	shift
done
# Who answers on this port? The pod, through the live fake port-forward on the
# port it reported; or, with FAKE_OTHER_SERVER, an unrelated local process on
# 18090 that answers every endpoint correctly (the case a fixed port risks).
port=${url#http://127.0.0.1:}; port=${port%%/*}
S=$FAKE_STATE
if [[ -e $S/pf.port && $port == "$(cat "$S/pf.port")" ]] && kill -0 "$(cat "$S/pf.pid")" 2>/dev/null; then
	echo "pod" >>"$S/answered"
elif [[ -n "${FAKE_OTHER_SERVER:-}" && $port == 18090 ]]; then
	echo "other" >>"$S/answered"
else
	echo "curl: (7) Failed to connect to 127.0.0.1 port $port" >&2; exit 7
fi
case "$url" in
	*/healthz) code=200; echo ok >"$body"; printf 'content-type: text/plain\r\n' >"$headers" ;;
	*/work\?ms=50)
		code=${FAKE_WORK_CODE:-200}
		printf '{"requested_cpu_ms":50,"parallel":1,"iterations":%s,"cpu_ms":50.3,"wall_ms":51.0,"checksum":"1","trace_id":"%s"}\n' "${FAKE_ITERS:-24000000}" "$FAKE_TID" >"$body"
		printf 'content-type: application/json\r\n' >"$headers" ;;
	*/metrics)
		code=200
		printf 'content-type: %s\r\n' "${FAKE_CT:-application/openmetrics-text; version=1.0.0; charset=utf-8}" >"$headers"
		{
			[[ -z "${FAKE_NO_HIST:-}" ]] && printf 'http_server_request_duration_seconds_bucket{code="200",method="GET",route="/work",le="0.05"} 0\nhttp_server_request_duration_seconds_bucket{code="200",method="GET",route="/work",le="0.075"} 1 # {trace_id="%s"} 0.051\n' "${FAKE_EXEMPLAR:-$FAKE_TID}"
			[[ -n "${FAKE_COUNT-1}" ]] && printf 'http_server_requests_total{code="200",method="GET",route="/work"} %s\n' "${FAKE_COUNT-1}"
			[[ -z "${FAKE_NO_EOF:-}" ]] && echo "# EOF"
		} >"$body" ;;
	*) code=404 ;;
esac
printf '%s' "$code"
FAKE
chmod +x "$WORK/bin/kubectl" "$WORK/bin/curl"
export PATH="$WORK/bin:$PATH" FAKE_LOG="$WORK/calls.log" FAKE_STATE="$WORK/state" FAKE_REF=$REF FAKE_C=$C FAKE_TID=$TID

printf '%s\n' "$FIX_ENV" >"$WORK/lab.env"
printf '%s\n' "${FIX_ENV/LAB_KUBE_CONTEXT=lab/LAB_KUBE_CONTEXT=other}" >"$WORK/bad.env"
printf '%s\n' "IMAGE_REF=$REF" "MANIFEST_DIGEST=$M" "CONFIG_DIGEST=$C" >"$WORK/image.meta"

pass=0 failc=0
expect() { if [[ "$2" == yes ]]; then echo "PASS  $1"; pass=$((pass + 1)); else echo "FAIL  $1 rc=$rc out: $out"; failc=$((failc + 1)); fi; }
reap() { if [[ -e $FAKE_STATE/pf.pid ]]; then kill "$(cat "$FAKE_STATE/pf.pid")" 2>/dev/null || true; fi; }
setup() { reap; rm -rf "$FAKE_STATE"; mkdir -p "$FAKE_STATE"; : >"$FAKE_LOG"; [[ "${1:-}" == ns ]] && touch "$FAKE_STATE/ns"; return 0; }
run() { rc=0; out="$(LAB_ENV_FILE="${ENVF:-$WORK/lab.env}" bash "$ROOT/scripts/deploy-workload.sh" "$WORK/image.meta" 2>&1)" || rc=$?; }
line() { grep -n -- "$1" "$FAKE_LOG" | head -1 | cut -d: -f1; }
pf_alive() { [[ -e $FAKE_STATE/pf.pid ]] && kill -0 "$(cat "$FAKE_STATE/pf.pid")" 2>/dev/null; }
mutations() { grep -E ' (create|apply) -f ' "$FAKE_LOG" | grep -vc -- '--dry-run' || true; }

# ---- happy paths
setup; run
expect "fresh install: namespace created by this run, then dry run, apply, rollout, verify, smoke" \
	"$([[ $rc -eq 0 && $out == *"namespace workload created by this run"* && $out == *"service: created; deployment: created"* && $out == *"OK (install validated"* ]] && echo yes)"
expect "namespace exists before the workload dry run (phase order)" \
	"$(a=$(line ' create -f .*namespace.yaml$'); b=$(line 'apply --dry-run=server'); [[ -n $a && -n $b && $a -lt $b ]] && echo yes)"
expect "rendered deployment carries the exact image ref" "$(grep -q "image: $REF\$" "$FAKE_STATE/rendered.yaml" && ! grep -q IMAGE_REF "$FAKE_STATE/rendered.yaml" && echo yes)"
expect "verify output states node, QoS, Ready and which identifier matched" \
	"$([[ $out == *"node = w1"* && $out == *"QoS class = Guaranteed"* && $out == *"Ready = True"* && $out == *"pod imageID is a config digest, compared with C) = $C"* ]] && echo yes)"
expect "smoke: /work succeeded, cpu_ms is labelled an observation" \
	"$([[ $out == *"GET /work?ms=50 -> 200"* && $out == *"observation (not a calibration result): cpu_ms=50.3"* ]] && echo yes)"
expect "smoke: /metrics checked after the /work request, with its trace_id" \
	"$(a=$(line 'work?ms=50'); b=$(line '/metrics'); [[ -n $a && -n $b && $a -lt $b && $out == *"carries trace_id $TID"* ]] && echo yes)"
expect "port-forward is stopped at the end" "$(! pf_alive && echo yes)"

setup ns; run
expect "pre-existing namespace: not created, reported as pre-existing" \
	"$([[ $rc -eq 0 && $out == *"pre-existing (not created by this run)"* ]] && ! grep -q ' create -f ' "$FAKE_LOG" && echo yes)"

setup; FAKE_IMAGE_ID="docker.io/localhost/incident-workload@$M" run
expect "pod imageID in repo-digest form is compared with the manifest digest M" \
	"$([[ $rc -eq 0 && $out == *"pod imageID is a repo digest, compared with M) = $M"* ]] && echo yes)"

# ---- failures and what stays applied
setup; FAKE_NS_DRYRUN_FAIL=1 run
expect "namespace dry run fails: nothing applied" "$([[ $rc -ne 0 && $out == *"namespace dry run failed: nothing changed"* && $(mutations) -eq 0 ]] && echo yes)"

setup; FAKE_APPLY_DRYRUN_FAIL=1 run
expect "workload dry run fails after namespace creation: reports the namespace as created by this run" \
	"$([[ $rc -ne 0 && $out == *"applied so far: namespace workload: created by this run; service: not applied; deployment: not applied"* ]] && echo yes)"

setup; FAKE_DEPLOY_FAIL=1 run
expect "deployment apply fails: reports namespace and service as applied" \
	"$([[ $rc -ne 0 && $out == *"applied so far: namespace workload: created by this run; service: created; deployment: not applied"* ]] && echo yes)"

setup ns; FAKE_ROLLOUT_FAIL=1 run
expect "rollout fails: reports what was applied" \
	"$([[ $rc -ne 0 && $out == *"rollout did not complete"* && $out == *"namespace workload: pre-existing"*"deployment: created"* ]] && echo yes)"

setup; FAKE_POD_NODE=w2 run
expect "pod on the wrong node: fails" "$([[ $rc -ne 0 && $out == *"verify FAILED: pod incident-workload-0 node = 'w2', expected 'w1'"* ]] && echo yes)"
setup; FAKE_QOS=Burstable run
expect "QoS not Guaranteed: fails" "$([[ $rc -ne 0 && $out == *"QoS class = 'Burstable'"* ]] && echo yes)"
setup; FAKE_READY=False run
expect "pod not Ready: fails" "$([[ $rc -ne 0 && $out == *"Ready = 'False'"* ]] && echo yes)"
setup; FAKE_PODS=2 run
expect "more than one live pod: fails" "$([[ $rc -ne 0 && $out == *"expected exactly 1 live pod, found 2"* ]] && echo yes)"
setup; FAKE_IMAGE_ID="sha256:$(printf '%064d' 9)" run
expect "pod runs a different image (config digest): fails" "$([[ $rc -ne 0 && $out == *"compared with C) = 'sha256:"*"expected '$C'"* ]] && echo yes)"
setup; FAKE_IMAGE_ID="docker.io/localhost/incident-workload@sha256:$(printf '%064d' 9)" run
expect "pod runs a different image (manifest digest): fails" "$([[ $rc -ne 0 && $out == *"compared with M)"*"expected '$M'"* ]] && echo yes)"
setup; FAKE_IMAGE_ID="weird" run
expect "unrecognised imageID form: fails" "$([[ $rc -ne 0 && $out == *"unrecognised pod imageID"* ]] && echo yes)"
setup; FAKE_IMAGE=localhost/incident-workload:other run
expect "pod image ref differs: fails" "$([[ $rc -ne 0 && $out == *"container image = 'localhost/incident-workload:other'"* ]] && echo yes)"

setup; FAKE_WORK_CODE=500 run
expect "/work not 200: fails, port-forward stopped" "$([[ $rc -ne 0 && $out == *"returned HTTP 500"* ]] && ! pf_alive && echo yes)"
setup; FAKE_ITERS=0 run
expect "/work body with no work done: fails" "$([[ $rc -ne 0 && $out == *"unexpected /work body"* ]] && echo yes)"
setup; FAKE_CT="text/plain; version=0.0.4" run
expect "/metrics not OpenMetrics: fails" "$([[ $rc -ne 0 && $out == *"not OpenMetrics"* ]] && echo yes)"
setup; FAKE_NO_HIST=1 run
expect "/metrics without the /work histogram: fails" "$([[ $rc -ne 0 && $out == *"lacks the /work latency histogram"* ]] && echo yes)"
setup; FAKE_COUNT=0 run
expect "/metrics does not count the request: fails" "$([[ $rc -ne 0 && $out == *"does not count the /work request"* ]] && echo yes)"
setup; FAKE_EXEMPLAR=ffffffffffffffffffffffffffffffff run
expect "/metrics exemplar is not the smoke request's: fails" "$([[ $rc -ne 0 && $out == *"no exemplar with the smoke request's trace_id"* ]] && echo yes)"
setup; FAKE_NO_EOF=1 run
expect "/metrics without # EOF: fails" "$([[ $rc -ne 0 && $out == *"does not end with # EOF"* ]] && echo yes)"

# ---- port-forward: only the port kubectl reports, never another listener
setup; FAKE_OTHER_SERVER=1 run
expect "uses the port kubectl reports, not a fixed one, even with another server on 18090" \
	"$([[ $rc -eq 0 && $out == *"port-forward: pod/incident-workload-0 8080 -> 127.0.0.1:43117 (port chosen by kubectl)"* ]] && ! grep -q other "$FAKE_STATE/answered" && ! grep -q ':18090' "$FAKE_LOG" && echo yes)"
expect "forwards to the verified pod, bound to 127.0.0.1, with a kubectl-chosen local port" \
	"$(grep -q 'port-forward --address 127.0.0.1 pod/incident-workload-0 :8080$' "$FAKE_LOG" && echo yes)"
expect "every curl call has a connect timeout and a total time limit" \
	"$(n=$(grep -c '^curl ' "$FAKE_LOG"); [[ $n -ge 3 && $(grep '^curl ' "$FAKE_LOG" | grep -- '--connect-timeout 2' | grep -c -- '--max-time 10') -eq $n ]] && echo yes)"
expect "every curl call bypasses proxies for the loopback address" \
	"$(n=$(grep -c '^curl ' "$FAKE_LOG"); [[ $n -ge 3 && $(grep '^curl ' "$FAKE_LOG" | grep -c -- '--noproxy 127.0.0.1') -eq $n ]] && echo yes)"

setup; FAKE_PF_FAIL=1 FAKE_OTHER_SERVER=1 run
expect "port-forward fails while another server answers correctly: fails, no request sent anywhere" \
	"$([[ $rc -ne 0 && $out == *"did not report a listening port"* && $out == *"unable to listen"* ]] && ! grep -q '^curl ' "$FAKE_LOG" && [[ ! -e $FAKE_STATE/answered ]] && echo yes)"

setup; FAKE_PF_EXIT_AFTER_PORT=1 FAKE_OTHER_SERVER=1 run
expect "port-forward exits right after reporting its port: fails, no request answered" \
	"$([[ $rc -ne 0 && $out == *"port-forward to pod/incident-workload-0"* ]] && [[ ! -e $FAKE_STATE/answered ]] && echo yes)"

setup; FAKE_PF_PORT=0 run
expect "port-forward reports port 0: refused, no request sent" \
	"$([[ $rc -ne 0 && $out == *"did not report a listening port"* ]] && ! grep -q '^curl ' "$FAKE_LOG" && echo yes)"

setup; FAKE_PF_SILENT=1 FAKE_PF_SLEEP=15 run
expect "port-forward never reports a port: gives up, no request sent" \
	"$([[ $rc -ne 0 && $out == *"did not report a listening port"* ]] && ! grep -q '^curl ' "$FAKE_LOG" && echo yes)"

# ---- preflight refusals
setup; FAKE_POOL=platform run
expect "node not labelled workload: refused before any change" "$([[ $rc -ne 0 && $(mutations) -eq 0 ]] && echo yes)"
setup; ENVF=$WORK/bad.env run
expect "guard refusal: no namespace, apply or pod call" "$([[ $rc -ne 0 ]] && ! grep -Eq 'namespace|apply|pods|rollout' "$FAKE_LOG" && echo yes)"
printf '%s\n' "IMAGE_REF=registry.example.com/x:1" "MANIFEST_DIGEST=$M" "CONFIG_DIGEST=$C" >"$WORK/image.meta"
setup; run
expect "image ref outside localhost/incident-workload: refused" "$([[ $rc -ne 0 && $out == *"unexpected IMAGE_REF"* ]] && ! grep -q 'kubectl --context' "$FAKE_LOG" && echo yes)"
printf '%s\n' "IMAGE_REF=$REF" "MANIFEST_DIGEST=$M" "CONFIG_DIGEST=$C" >"$WORK/image.meta"

# ---- render guard: a copied tree whose template has two image lines
CP="$WORK/copy"
mkdir -p "$CP/scripts" "$CP/deploy"
cp -R "$ROOT/scripts/." "$CP/scripts/"
cp -R "$ROOT/deploy/incident-workload" "$CP/deploy/"
awk '{ print } /^ *image: IMAGE_REF$/ { print }' "$ROOT/deploy/incident-workload/deployment.yaml" >"$CP/deploy/incident-workload/deployment.yaml"
setup; rc=0; out="$(LAB_ENV_FILE="$WORK/lab.env" bash "$CP/scripts/deploy-workload.sh" "$WORK/image.meta" 2>&1)" || rc=$?
expect "template rendering to more than one image line: refused before any change" \
	"$([[ $rc -ne 0 && $out == *"rendering the image reference failed"* && $(mutations) -eq 0 ]] && echo yes)"

# ---- invariants
setup; run
expect "every cluster call pins --context" "$(! grep -E ' (get|create|apply|rollout|port-forward) ' "$FAKE_LOG" | grep -v 'config ' | grep -vq -- '--context lab ' && echo yes)"
expect "every kubectl call pins --kubeconfig and --context" "$(grep -q '^kubectl ' "$FAKE_LOG" && ! grep '^kubectl ' "$FAKE_LOG" | grep -vq -- "^kubectl $FIX_PIN " && echo yes)"
expect "never deletes anything" "$(! grep -Eq ' delete |--overwrite|--force' "$FAKE_LOG" && echo yes)"

# rollout status and port-forward run without --request-timeout; with an
# exported KUBECONFIG pointing elsewhere they must still pin the lab file.
setup; KUBECONFIG="$WORK/elsewhere.yaml" run
expect "exported KUBECONFIG: install still succeeds" "$([[ $rc -eq 0 ]] && echo yes)"
expect "exported KUBECONFIG: rollout status pins --kubeconfig and --context, keeps --timeout=180s" \
	"$(grep -q "^kubectl $FIX_PIN -n workload rollout status deployment/incident-workload --timeout=180s$" "$FAKE_LOG" && echo yes)"
expect "exported KUBECONFIG: port-forward pins --kubeconfig and --context" \
	"$(grep -q "^kubectl $FIX_PIN -n workload port-forward --address 127.0.0.1 pod/incident-workload-0 :8080$" "$FAKE_LOG" && echo yes)"
expect "rollout status and port-forward carry no --request-timeout" \
	"$(! grep -E ' (rollout|port-forward) ' "$FAKE_LOG" | grep -q -- '--request-timeout' && echo yes)"

echo "deploy-workload tests: $pass passed, $failc failed"
[[ $failc -eq 0 ]]
