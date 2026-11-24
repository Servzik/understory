#!/usr/bin/env bash
# G8 lab: logs in Loki (an index of labels, chunks of compressed lines) and Elasticsearch (an inverted index of
# every field), and a log pipeline that survives a backend outage and a Collector restart.
# Sections: the same 200,000 JSON log lines into both, and what each stores; the same questions asked of both
# (a label selection, a needle search, a structured filter), with Loki's bytes processed and Elasticsearch's
# "took"; a high-cardinality label in Loki and a field explosion in Elasticsearch; an OpenTelemetry Collector
# tailing a log file into Loki through an outage, with an in-memory queue and then with file_storage for the
# queue and the file offsets, killed mid-outage.
# Needs Docker and Python 3; Elasticsearch takes about 1.5 GB of memory. Ports on 127.0.0.1 only. Removes what
# it creates (KEEP=1 keeps it). The work folder is always kept.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
LOKI=grafana/loki:3.7.10; ES=docker.elastic.co/elasticsearch/elasticsearch:9.5.7
COL=otel/opentelemetry-collector-contrib:0.165.0; PYI=python:3.14.10-slim; NET=g8-net
LP=13100; EP=19200; N=200000
PY="$HERE/../../.venv/Scripts/python.exe"
if [ ! -x "$PY" ]; then for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g8-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/col"
LOCK="$HERE/out/g8.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
LQ="$(winpath "$HERE/logq.py")"
lq() { "$PY" "$LQ" "$@" | tr -d '\015'; }
ALL="g8-loki g8-es g8-col g8-writer"; VOLS="g8-logs g8-colstate g8-lokidata"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  [ "${KEEP:-0}" != 1 ] && { docker rm -fv $ALL >/dev/null 2>&1; docker volume rm $VOLS >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; }
  rm -f "$LOCK"; true
}
mib() { awk -v b="$1" 'BEGIN{printf "%.1f", b/1048576}'; }
lcount() { lq loki-q $LP "sum(count_over_time($1[2h]))" | cut -d' ' -f1; }
lstreams() { curl -s "http://127.0.0.1:$LP/metrics" | awk '$1 ~ /^loki_ingester_memory_streams\{/ {s+=$2} END{print s+0}'; }
startloki() {  # $1 = extra docker args (a volume for /loki, or nothing)
  docker rm -f g8-loki >/dev/null 2>&1
  docker run -d --name g8-loki --network $NET -p 127.0.0.1:$LP:3100 ${1:-} -v "$(winpath "$HERE/loki"):/etc/loki-lab:ro" $LOKI -config.file=/etc/loki-lab/loki.yaml >/dev/null
  for i in $(seq 1 120); do [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$LP/ready)" = 200 ] && return 0; sleep 1; done; return 1
}

section "0. Setup: Loki $LOKI, Elasticsearch $ES, 200,000 generated JSON log lines"
if [ -f "$LOCK" ]; then kill -0 "$(cat "$LOCK")" 2>/dev/null && { bad "another run-g8.sh (pid $(cat "$LOCK")) is running"; exit 1; }; rm -f "$LOCK"; fi
for c in $ALL; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
for v in $VOLS; do docker volume inspect $v >/dev/null 2>&1 && { bad "volume $v exists; remove it and run again"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; exit 1; }
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g8.sh took the lock"; exit 1; }
trap cleanup EXIT
for img in $LOKI $ES $COL $PYI; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker network create $NET >/dev/null; for v in $VOLS; do docker volume create $v >/dev/null; done
docker run -d --name g8-es --network $NET -p 127.0.0.1:$EP:9200 -e discovery.type=single-node -e xpack.security.enabled=false \
  -e ES_JAVA_OPTS="-Xms1g -Xmx1g" $ES >/dev/null
lr=""; startloki "-v g8-lokidata:/loki" && lr=1
er=""; for i in $(seq 1 180); do curl -s "http://127.0.0.1:$EP/_cluster/health" 2>/dev/null | grep -q '"status":"\(green\|yellow\)"' && { er=1; break; }; sleep 1; done
[ -n "$lr" ] && [ -n "$er" ] || { bad "Loki ready=$lr Elasticsearch ready=$er"; exit 1; }
needle=$(lq gen "$(winpath "$OUT/logs.jsonl")" $N 8)
raw=$(wc -c < "$OUT/logs.jsonl")
echo "  Loki and Elasticsearch ready; $N lines, $(mib $raw) MiB of raw JSON; one line: $(head -1 "$OUT/logs.jsonl" | cut -c1-230)"
echo "  needle for the search: $needle (one line has it)"

section "1. The same logs into both: what each stores"
t0=$(date +%s); r=$(lq loki-push $LP "$(winpath "$OUT/logs.jsonl")"); tl=$(( $(date +%s) - t0 ))
read lok lbad lerr <<< "$r"; echo "  Loki push (labels service and level only): $lok accepted, $lbad rejected in $tl s ($lerr)"
t0=$(date +%s); r=$(lq es-bulk $EP logs "$(winpath "$OUT/logs.jsonl")"); te=$(( $(date +%s) - t0 ))
read eok ebad eerr <<< "$r"; echo "  Elasticsearch _bulk (dynamic mapping): $eok indexed, $ebad errors in $te s ($eerr)"
streams=$(lstreams)
lnames=$(curl -s "http://127.0.0.1:$LP/loki/api/v1/labels" | "$PY" -c 'import json,sys; print(",".join(json.load(sys.stdin)["data"]))' | tr -d '\015')
nser=$(curl -s -G "http://127.0.0.1:$LP/loki/api/v1/series" --data-urlencode 'match[]={service=~".+"}' --data-urlencode "start=$(( $(date +%s) - 7200 ))" | "$PY" -c 'import json,sys; d=json.load(sys.stdin)["data"]; print(len(d), sorted({tuple(sorted(x)) for x in d}))' | tr -d '\015')
echo "  Loki label names: $lnames; series by /series: $nser"
curl -s -X POST "http://127.0.0.1:$LP/flush" -o /dev/null -w '  POST /flush on Loki: HTTP %{http_code}\n'; sleep 15
# the Loki image has no shell: measure its data volume from a helper container
read lchunks nchunks lindex lwal <<< "$(docker run --rm -v g8-lokidata:/loki $PYI python -c "
import os
def walk(top, skip=()):
    n = b = 0
    for d, dirs, fs in os.walk(top):
        dirs[:] = [x for x in dirs if os.path.join(d, x) not in skip]
        for f in fs:
            n += 1; b += os.path.getsize(os.path.join(d, f))
    return n, b
cn, cb = walk('/loki/chunks', skip=('/loki/chunks/index',))
_, ib1 = walk('/loki/chunks/index'); _, ib2 = walk('/loki/tsdb-shipper-active'); _, wb = walk('/loki/wal')
print(cb, cn, ib1 + ib2, wb)" | tr -d '\015')"
curl -s -X POST "http://127.0.0.1:$EP/logs/_refresh" >/dev/null
curl -s -X POST "http://127.0.0.1:$EP/logs/_forcemerge?max_num_segments=1" >/dev/null
estore=$(curl -s "http://127.0.0.1:$EP/_cat/indices/logs?bytes=b&h=store.size" | tr -d ' \r\n')
efields=$(curl -s "http://127.0.0.1:$EP/logs/_mapping" | "$PY" -c 'import json,sys
d=json.load(sys.stdin)["logs"]["mappings"]["properties"]
n=sum(1+len(v.get("fields",{})) for v in d.values()); t=sorted({v["type"] for v in d.values()})
print(len(d), n, ",".join(t))' | tr -d '\015')
read ef_top ef_all ef_types <<< "$efields"
echo "  Loki: $streams streams; $nchunks chunk files, $(mib $lchunks) MiB of chunks and $(mib $lindex) MiB of index (raw JSON $(mib $raw) MiB); ingester WAL $(mib $lwal) MiB (transient)"
echo "  Elasticsearch: $(mib $estore) MiB on disk after a force-merge to one segment; dynamic mapping made $ef_top fields, $ef_all with sub-fields (types $ef_types)"
echo "$raw $lchunks $lindex $estore" > "$OUT/sizes.txt"
[ "$lok" = $N ] && [ "$eok" = $N ] && [ "${lchunks:-0}" -gt 0 ] && [ "${estore:-0}" -gt "${lchunks:-0}" ] \
  && ok "both took all $N lines; Loki kept $streams streams in $(mib $lchunks) MiB of compressed chunks plus $(mib $lindex) MiB of label index, Elasticsearch $(mib $estore) MiB with every field indexed ($ef_all fields and sub-fields)" \
  || bad "storage: loki $lok/$lchunks es $eok/$estore"

section "2. The same questions to both (each asked twice; the second answer shown)"
q2() { lq loki-q $LP "$1" >/dev/null; lq loki-q $LP "$1"; }
e2() { lq es-q $EP logs "$1" >/dev/null; lq es-q $EP logs "$1"; }
a1=$(q2 'sum(count_over_time({service="checkout"}[2h]))'); b1=$(e2 '{"size":0,"track_total_hits":true,"query":{"term":{"service.keyword":"checkout"}}}')
a2=$(q2 "{service=~\".+\"} |= \"$needle\""); b2=$(e2 "{\"size\":5,\"query\":{\"term\":{\"order_id.keyword\":\"$needle\"}}}")
a3=$(q2 'sum(count_over_time({service="checkout"} | json | status >= 500 and duration_ms > 100 [2h]))')
b3=$(e2 '{"size":0,"track_total_hits":true,"query":{"bool":{"filter":[{"term":{"service.keyword":"checkout"}},{"range":{"status":{"gte":500}}},{"range":{"duration_ms":{"gt":100}}}]}}}')
a4=$(q2 'sum(count_over_time({service=~".+"} |= "finished with 404" [2h]))'); b4=$(e2 '{"size":0,"track_total_hits":true,"query":{"match_phrase":{"msg":"finished with 404"}}}')
truth=$("$PY" -c 'import json,sys
c=n=s=f=0
for l in open(sys.argv[1]):
    r=json.loads(l); c+=r["service"]=="checkout"; s+=r["service"]=="checkout" and r["status"]>=500 and r["duration_ms"]>100; f+=r["status"]==404
print(c, s, f)' "$(winpath "$OUT/logs.jsonl")" | tr -d '\015')
read t1 t3 t4 <<< "$truth"
printf '  %-48s %-62s %s\n' "question (truth from the generator)" "Loki" "Elasticsearch"
printf '  %-48s %-62s %s\n' "lines of service checkout ($t1)" "$a1" "$b1"
printf '  %-48s %-62s %s\n' "the line with order $needle (1)" "$a2" "$b2"
printf '  %-48s %-62s %s\n' "checkout, status >= 500, > 100 ms ($t3)" "$a3" "$b3"
printf '  %-48s %-62s %s\n' "text \"finished with 404\" ($t4)" "$a4" "$b4"
echo "$a1|$a2|$a3|$a4" > "$OUT/loki-q.txt"; echo "$b1|$b2|$b3|$b4" > "$OUT/es-q.txt"
[ "${a1%% *}" = "$t1" ] && [ "${b1%% *}" = "$t1" ] && [ "${a2%% *}" = 1 ] && [ "${b2%% *}" = 1 ] && [ "${a3%% *}" = "$t3" ] && [ "${b3%% *}" = "$t3" ] && [ "${a4%% *}" = "$t4" ] && [ "${b4%% *}" = "$t4" ] \
  && ok "both answered all four questions exactly; Loki read the lines of the selected streams to answer anything below the labels (bytes processed above), Elasticsearch looked the terms up in its index" \
  || bad "queries: loki $a1 / $a2 / $a3 / $a4 ; es $b1 / $b2 / $b3 / $b4 ; truth $t1 1 $t3 $t4"

section "3. Cardinality: a user_id label in Loki, a field explosion in Elasticsearch"
head -20000 "$OUT/logs.jsonl" > "$OUT/logs20k.jsonl"
s0=$(lstreams)
r=$(lq loki-push $LP "$(winpath "$OUT/logs20k.jsonl")" user_id); read cok cbad cerr <<< "$r"
s1=$(lstreams); stored=$(lcount '{user_id=~".+"}')
nb=$("$PY" -c 'import json,time; print(json.dumps({"streams":[{"stream":{"service":"another-team","level":"info"},"values":[[str(time.time_ns()),"a line from another team"]]}]}))' | tr -d '\015')
blast=$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:$LP/loki/api/v1/push" -H 'Content-Type: application/json' --data-binary "$nb")
users=$(cat "$OUT/logs20k.jsonl" | "$PY" -c 'import json,sys; print(len({json.loads(l)["user_id"] for l in sys.stdin}))' | tr -d '\015')
echo "  20,000 lines with user_id as a label ($users distinct users, about $(( users * 4 )) possible streams with service and level):"
echo "    push requests of 2,000 lines: $cok lines in accepted requests, $cbad in rejected ones; Loki stored $stored lines with a user_id label; streams in memory $s0 -> $s1"
echo "    first error: $cerr" | cut -c1-330
echo "    then one line for a new stream from another team (service=\"another-team\"): HTTP $blast"
echo "    (Loki's discarded-samples counter by reason: $(curl -s "http://127.0.0.1:$LP/metrics" | awk '/^loki_discarded_samples_total\{/' | sed 's/^loki_discarded_samples_total//' | tr '\n' ' ' | cut -c1-200))"
"$PY" -c 'import json; print(json.dumps({"f%04d" % i: i for i in range(1200)}))' | tr -d '\015' > "$OUT/wide.json"
ex=$(curl -s -X POST "http://127.0.0.1:$EP/wide/_doc" -H 'Content-Type: application/json' --data-binary @"$(winpath "$OUT/wide.json")")
echo "  Elasticsearch: one document with 1,200 distinct field names: $(echo "$ex" | "$PY" -c 'import json,sys; d=json.load(sys.stdin); e=d.get("error",{}); print(e.get("type","indexed"), "-", e.get("reason","")[:120])' | tr -d '\015')"
[ "${cbad:-0}" -gt 0 ] && echo "$cerr" | grep -qi "stream limit" && [ "$blast" = 429 ] && echo "$ex" | grep -q "Limit of total fields" \
  && ok "Loki stopped creating streams at its per-tenant limit ($s1 in memory) and then refused a new stream from another team too (HTTP $blast); Elasticsearch refused a document that would have pushed the mapping past 1,000 fields: both protect their index from unbounded keys" \
  || bad "cardinality: loki $cok/$cbad '$cerr' es '$ex'"

section "4. A log pipeline through a Loki outage and a Collector restart"
colcfg() {  # $1 file, $2 persistent (1|0)
  local st="" ext="" qst=""
  [ "$2" = 1 ] && { ext="extensions: {file_storage: {directory: /var/lib/otelcol/state}}"; st="    storage: file_storage"; qst="      storage: file_storage"; }
  cat > "$OUT/col/$1" <<EOF
$ext
receivers:
  file_log:
    include: [/logs/*.log]
$st
processors:
  resource:
    attributes: [{key: service.name, value: writer, action: upsert}]
exporters:
  otlp_http/loki:
    endpoint: http://g8-loki:3100/otlp
    retry_on_failure: {enabled: true, initial_interval: 1s, max_interval: 5s, max_elapsed_time: 300s}
    sending_queue:
      enabled: true
$qst
service:
$( [ "$2" = 1 ] && echo "  extensions: [file_storage]" )
  pipelines:
    logs: {receivers: [file_log], processors: [resource], exporters: [otlp_http/loki]}
EOF
}
colcfg mem.yaml 0; colcfg persist.yaml 1
startloki || { bad "a fresh Loki did not start"; exit 1; }
echo "  a fresh Loki (the stream limit is still exhausted in the old one) without a volume, so stop and start keep its files"
startcol() { docker rm -f g8-col >/dev/null 2>&1; docker run -d --name g8-col --network $NET --user 0:0 -v g8-logs:/logs -v g8-colstate:/var/lib/otelcol/state \
  -v "$(winpath "$OUT/col"):/cfg:ro" $COL --config "/cfg/$1" >/dev/null
  for i in $(seq 1 30); do docker logs g8-col 2>&1 | grep -q "Everything is ready" && return 0; sleep 1; done; bad "collector did not start"; return 1; }
# one scenario: $1 run name, $2 config, $3 kill the Collector during the outage (1|0)
scenario() {
  local run=$1 cfg=$2 kill=$3 got
  startcol "$cfg" || return
  docker rm -f g8-writer >/dev/null 2>&1
  docker run -d --name g8-writer -v g8-logs:/logs $PYI python -c "
import time
with open('/logs/$run.log', 'a', buffering=1) as f:
    for i in range(1, 601):
        f.write('run=$run seq=%d level=info msg=hello\n' % i); time.sleep(0.05)
" >/dev/null
  sleep 5; docker stop -t 2 g8-loki >/dev/null; echo "    t=5 s: Loki stopped"
  sleep 8
  if [ "$kill" = 1 ]; then docker kill -s KILL g8-col >/dev/null; sleep 2; docker start g8-col >/dev/null; echo "    t=15 s: Collector killed (SIGKILL) and started again"; else sleep 2; fi
  sleep 10; docker start g8-loki >/dev/null; echo "    t=25 s: Loki started again"
  for i in $(seq 1 60); do [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$LP/ready)" = 200 ] && break; sleep 1; done
  sleep 25
  got=$(lcount "{service_name=\"writer\"} |= \"run=$run \"")
  echo "  $run: 600 lines written, $got in Loki"
  echo "$run $got" >> "$OUT/pipeline.txt"
}
: > "$OUT/pipeline.txt"
echo "  scenario A: in-memory sending queue, Loki down for 20 s, Collector keeps running"; scenario a mem.yaml 0
echo "  scenario B: in-memory sending queue, Loki down, Collector killed during the outage"; scenario b mem.yaml 1
echo "  scenario C: file_storage for the sending queue and the file offsets, same outage and kill"; scenario c persist.yaml 1
ga=$(awk '$1=="a"{print $2}' "$OUT/pipeline.txt"); gb=$(awk '$1=="b"{print $2}' "$OUT/pipeline.txt"); gc=$(awk '$1=="c"{print $2}' "$OUT/pipeline.txt")
[ "$ga" = 600 ] && [ "${gb:-0}" -lt 550 ] && [ "${gc:-0}" -ge 590 ] && [ "${gc:-0}" -le 610 ] \
  && ok "retries carried the in-memory queue through a 20 s outage (600 of 600); killing the Collector mid-outage lost $(( 600 - ${gb:-0} )) lines with the in-memory queue; with file_storage for the queue and the offsets $gc of 600 arrived (a SIGKILL can still lose or repeat the last few lines)" \
  || bad "pipeline: a=$ga b=$gb c=$gc"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
