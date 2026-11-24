#!/usr/bin/env bash
# G7 lab: distributed tracing with OpenTelemetry. Three small Python services (svc/svc.py: frontend ->
# checkout -> payment, instrumented by hand with the OpenTelemetry SDK) send spans over OTLP to OpenTelemetry
# Collectors, which forward them to Jaeger. Payment's internal card call fails once for every 50th request and
# is retried inside payment, so only that one span carries the error; payment is slow on every 100th request + 7.
# Sections: W3C traceparent propagation across the three services; what one service that does not propagate
# does to the trace; head sampling (10% in the SDK, parent-based) against tail sampling in the Collector (keep
# errors, slow traces and 10% of the rest), with span metrics counted before sampling; and tail sampling split
# across two gateway Collectors, first without and then with a trace-ID-aware load-balancing agent tier.
# Needs Docker and Python 3. Ports on 127.0.0.1 only. Removes what it creates (KEEP=1 keeps it; Jaeger UI on
# http://127.0.0.1:16686). The work folder is always kept.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
COL=otel/opentelemetry-collector-contrib:0.165.0; JAE=jaegertracing/jaeger:2.23.0; SVC=g7-svc:lab; NET=g7-net
FP=18100; JP=16686; MP=18889; N=1000
PY="$HERE/../../.venv/Scripts/python.exe"
if [ ! -x "$PY" ]; then for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g7-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/col"
LOCK="$HERE/out/g7.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
TQ="$(winpath "$HERE/traceq.py")"
tq() { "$PY" "$TQ" "$@" | tr -d '\015'; }
jv() { "$PY" -c "import json,sys; d=json.loads(sys.stdin.read()); print(d.get('$1', 0))" | tr -d '\015'; }
ALL="g7-frontend g7-checkout g7-payment g7-gw1 g7-gw2 g7-agent g7-jaeger"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  [ "${KEEP:-0}" != 1 ] && { docker rm -fv $ALL >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; }
  rm -f "$LOCK"; true
}
# collector config: $1 file, $2 mode (pass | tail | agent), $3 1 = add span metrics before sampling
colcfg() {
  local f="$OUT/col/$1" mode=$2 sm=${3:-0}
  if [ "$mode" = agent ]; then
    cat > "$f" <<'EOF'
receivers:
  otlp:
    protocols: {http: {endpoint: 0.0.0.0:4318}}
exporters:
  load_balancing:
    routing_key: traceID
    protocol:
      otlp: {tls: {insecure: true}}
    resolver:
      static: {hostnames: [g7-gw1:4317, g7-gw2:4317]}
service:
  pipelines:
    traces: {receivers: [otlp], exporters: [load_balancing]}
EOF
    return
  fi
  cat > "$f" <<'EOF'
receivers:
  otlp:
    protocols: {grpc: {endpoint: 0.0.0.0:4317}, http: {endpoint: 0.0.0.0:4318}}
processors:
  batch: {timeout: 1s}
  tail_sampling:
    decision_wait: 5s
    policies:
      - {name: errors, type: status_code, status_code: {status_codes: [ERROR]}}
      - {name: slow, type: latency, latency: {threshold_ms: 500}}
      - {name: rest, type: probabilistic, probabilistic: {sampling_percentage: 10}}
connectors:
  span_metrics: {metrics_flush_interval: 5s}
exporters:
  otlp_grpc/jaeger: {endpoint: g7-jaeger:4317, tls: {insecure: true}}
  prometheus: {endpoint: 0.0.0.0:8889}
service:
  pipelines:
EOF
  local procs="[batch]"; [ "$mode" = tail ] && procs="[tail_sampling, batch]"
  echo "    traces/out: {receivers: [otlp], processors: $procs, exporters: [otlp_grpc/jaeger]}" >> "$f"
  if [ "$sm" = 1 ]; then
    echo "    traces/all: {receivers: [otlp], exporters: [span_metrics]}" >> "$f"
    echo "    metrics: {receivers: [span_metrics], exporters: [prometheus]}" >> "$f"
  else
    sed -i '/^connectors:/,/^exporters:/{/^connectors:/d;/span_metrics/d}' "$f"; sed -i '/prometheus: {endpoint/d' "$f"
  fi
}
start_col() {  # $1 name, $2 config file, $3 extra docker args
  docker rm -f "$1" >/dev/null 2>&1
  docker run -d --name "$1" --network $NET ${3:-} -v "$(winpath "$OUT/col"):/cfg:ro" $COL --config "/cfg/$2" >/dev/null
  for i in $(seq 1 30); do docker logs "$1" 2>&1 | grep -q "Everything is ready" && return 0; sleep 1; done
  bad "collector $1 did not start: $(docker logs "$1" 2>&1 | tail -3)"; return 1
}
# services: $1 frontend endpoint, $2 checkout endpoint, $3 payment endpoint, $4 sampler, $5 checkout propagates (1|0)
start_svcs() {
  local s ep
  docker rm -f g7-frontend g7-checkout g7-payment >/dev/null 2>&1
  for s in payment checkout frontend; do
    case $s in frontend) ep=$1; dn=http://g7-checkout:8000/checkout;; checkout) ep=$2; dn=http://g7-payment:8000/pay;; payment) ep=$3; dn="";; esac
    local pr=1; [ $s = checkout ] && pr=$5
    local pub=""; [ $s = frontend ] && pub="-p 127.0.0.1:$FP:8000"
    docker run -d --name g7-$s --network $NET $pub -e SERVICE=$s -e DOWNSTREAM=$dn -e PROPAGATE=$pr \
      -e OTEL_EXPORTER_OTLP_ENDPOINT=$ep -e OTEL_TRACES_SAMPLER=$4 -e OTEL_TRACES_SAMPLER_ARG=0.1 $SVC >/dev/null
  done
  for i in $(seq 1 30); do [ "$(tq one $FP warmup 1 2>/dev/null | wc -l)" = 3 ] && return 0; sleep 1; done
  bad "services did not answer"; return 1
}
settle() { sleep 12; }   # BatchSpanProcessor 0.5 s, tail_sampling decision_wait 5 s, batch 1 s

section "0. Setup: three traced services, OpenTelemetry Collector $COL, Jaeger $JAE"
if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK")" 2>/dev/null; then bad "another run-g7.sh (pid $(cat "$LOCK")) is running"; exit 1; fi
for c in $ALL; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; exit 1; }
echo $$ > "$LOCK"; trap cleanup EXIT
docker pull -q $COL >/dev/null && docker pull -q $JAE >/dev/null || { bad "cannot pull images"; exit 1; }
docker build -q -t $SVC svc > "$OUT/build.txt" 2>&1 || { bad "service image build failed"; exit 1; }
echo "  service image: $(docker run --rm --entrypoint cat $SVC /otel-versions.txt | grep -E 'opentelemetry-(sdk|exporter-otlp-proto-http) ' | tr -s ' ' | tr '\n' ';')"
docker network create $NET >/dev/null
docker run -d --name g7-jaeger --network $NET -p 127.0.0.1:$JP:16686 $JAE >/dev/null
for i in $(seq 1 60); do curl -sf "http://127.0.0.1:$JP/api/v3/services" >/dev/null 2>&1 && break; sleep 1; done
colcfg gw-pass.yaml pass 0; colcfg gw-tail.yaml tail 1; colcfg gw-tail-only.yaml tail 0; colcfg agent.yaml agent
start_col g7-gw1 gw-pass.yaml || exit 1
echo "  Jaeger and one gateway Collector (no sampling) running"

section "1. One request: the traceparent header across three services"
start_svcs http://g7-gw1:4318 http://g7-gw1:4318 http://g7-gw1:4318 always_on 1 || exit 1
tq one $FP prop 1 | tee "$OUT/prop.txt"
settle
s1=$(tq stats $JP prop); echo "  in Jaeger: $s1"
tids=$(awk '{print $NF}' "$OUT/prop.txt" | sort -u | wc -l); tp=$(sed -n 2p "$OUT/prop.txt" | awk '{print $4}')
[ "$tids" = 1 ] && echo "$tp" | grep -qE '^00-[0-9a-f]{32}-[0-9a-f]{16}-0[13]$' && [ "$(echo "$s1" | jv traces)" = 1 ] && [ "$(echo "$s1" | jv complete)" = 1 ] \
  && ok "the three services shared one trace ID; each received traceparent 00-<trace id>-<parent span id>-<flags> from its caller (flags ${tp##*-}); Jaeger assembled one trace of $(echo "$s1" | jv spans) spans across three services" \
  || bad "propagation: tids=$tids tp=$tp stats=$s1"

section "2. One service that does not propagate"
start_svcs http://g7-gw1:4318 http://g7-gw1:4318 http://g7-gw1:4318 always_on 0 || exit 1
tq one $FP noprop 1 | tee "$OUT/noprop.txt"
settle
s2=$(tq stats $JP noprop); echo "  in Jaeger: $s2"
[ "$(awk '{print $NF}' "$OUT/noprop.txt" | sort -u | wc -l)" = 2 ] && [ "$(echo "$s2" | jv traces)" = 2 ] && [ "$(echo "$s2" | jv complete)" = 0 ] \
  && ok "with checkout not injecting the header, payment started a new trace: one request became two unconnected traces" \
  || bad "broken propagation: $s2"

section "3. Head sampling: 10% decided in the SDK at the first service (parentbased_traceidratio)"
start_svcs http://g7-gw1:4318 http://g7-gw1:4318 http://g7-gw1:4318 parentbased_traceidratio 1 || exit 1
t0=$(date +%s); r=$(tq send $FP head $N); echo "  $N requests (ok, failed, connection retries): $r in $(( $(date +%s) - t0 )) s; by design 20 contain a failed (and retried) card call and 10 are slow"
settle
s3=$(tq stats $JP head); echo "  in Jaeger: $s3"
h_tr=$(echo "$s3" | jv traces); h_cp=$(echo "$s3" | jv complete); h_er=$(echo "$s3" | jv error_traces); h_sl=$(echo "$s3" | jv slow_traces)
[ "$h_tr" -ge 60 ] && [ "$h_tr" -le 140 ] && [ "$h_cp" = "$h_tr" ] && [ "$h_er" -le 8 ] \
  && ok "the SDK kept $h_tr of $N traces (about 10%), every one complete because downstream services followed the parent's decision; it kept $h_er of the 20 error traces and $h_sl of the 10 slow ones" \
  || bad "head sampling: $s3"

section "4. Tail sampling in one gateway Collector: keep errors, slow traces and 10% of the rest; span metrics first"
start_col g7-gw1 gw-tail.yaml "-p 127.0.0.1:$MP:8889" || exit 1
start_svcs http://g7-gw1:4318 http://g7-gw1:4318 http://g7-gw1:4318 always_on 1 || exit 1
t0=$(date +%s); r=$(tq send $FP tail $N); echo "  $N requests (ok, failed, connection retries): $r in $(( $(date +%s) - t0 )) s"
settle; sleep 5
s4=$(tq stats $JP tail); echo "  in Jaeger: $s4"
tq metric $MP traces_span_metrics_calls_total > /dev/null
echo "  span metric names from the Collector: $(curl -s http://127.0.0.1:$MP/metrics | grep -o '^traces_span_metrics_[a-z_]*' | sort -u | tr '\n' ' ')"
c_fr=$(tq metric $MP traces_span_metrics_calls_total service_name=frontend span_kind=SPAN_KIND_SERVER)
c_pe=$(tq metric $MP traces_span_metrics_calls_total service_name=payment span_name='charge card' status_code=STATUS_CODE_ERROR)
echo "  span metrics (counted from every span, before sampling; includes the warm-up requests): frontend server calls $c_fr, failed card calls $c_pe"
t_tr=$(echo "$s4" | jv traces); t_er=$(echo "$s4" | jv error_traces); t_ce=$(echo "$s4" | jv complete_error_traces); t_sl=$(echo "$s4" | jv slow_traces)
[ "$t_er" = 20 ] && [ "$t_ce" = 20 ] && [ "$t_sl" = 10 ] && [ "$t_tr" -ge 100 ] && [ "$t_tr" -le 160 ] && [ "${c_pe%.*}" = 20 ] && [ "${c_fr%.*}" -ge 1000 ] \
  && ok "tail sampling kept all 20 error traces (complete), all 10 slow ones, and about 10% of the rest ($t_tr traces in all); span metrics, computed before sampling, still counted every request ($c_fr frontend calls, $c_pe failed card calls)" \
  || bad "tail sampling: $s4 calls=$c_fr errors=$c_pe"

section "5. Tail sampling split across two gateways: services pinned to different Collectors, then a load-balancing agent"
start_col g7-gw1 gw-tail-only.yaml || exit 1; start_col g7-gw2 gw-tail-only.yaml || exit 1
start_svcs http://g7-gw1:4318 http://g7-gw1:4318 http://g7-gw2:4318 always_on 1 || exit 1
echo "  frontend and checkout send to gateway 1, payment to gateway 2 (as with round-robin DNS or per-node agents exporting to any gateway)"
r=$(tq send $FP split $N); settle; sleep 5
s5=$(tq stats $JP split); echo "  in Jaeger: $s5"
start_col g7-agent agent.yaml || exit 1
start_svcs http://g7-agent:4318 http://g7-agent:4318 http://g7-agent:4318 always_on 1 || exit 1
echo "  all services send to an agent Collector whose load_balancing exporter routes by trace ID to gateway 1 or 2"
r=$(tq send $FP lb $N); settle; sleep 5
s6=$(tq stats $JP lb); echo "  in Jaeger: $s6"
sp_ce=$(echo "$s5" | jv complete_error_traces); sp_po=$(echo "$s5" | jv payment_only); sp_er=$(echo "$s5" | jv error_traces)
lb_ce=$(echo "$s6" | jv complete_error_traces); lb_er=$(echo "$s6" | jv error_traces)
[ "$sp_ce" -lt 10 ] && [ "$sp_po" -ge 10 ] && [ "$lb_ce" = 20 ] && [ "$lb_er" = 20 ] \
  && ok "split by service, gateway 1 never saw the payment error and sampled its half of the trace at 10%: only $sp_ce of the error traces arrived complete and $sp_po as payment spans alone; routed by trace ID, all 20 error traces were complete" \
  || bad "split: $s5 / lb: $s6"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
