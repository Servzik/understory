#!/usr/bin/env bash
# G8 lab: logs in Loki (an index of labels, chunks of compressed lines) and Elasticsearch (an inverted index of
# fields), and a log pipeline that survives a backend outage and a Collector restart.
# Sections: the same 200,000 JSON log lines into Loki, into a plain Elasticsearch index with dynamic mapping, and
# into an Elasticsearch logs data stream with the 9.x defaults, and what each stores; the same questions asked
# of Loki and the plain index (a label selection, a needle, a structured filter, a phrase), with Loki's own
# statistics and Elasticsearch's cold "took"; a high-cardinality label in Loki and a field explosion in both
# Elasticsearch targets; an OpenTelemetry Collector tailing a log file into Loki through an outage, with an
# in-memory queue, then file_storage for the queue and the offsets, then the synchronous log emitter, killed
# mid-outage, with every line read back and checked by sequence number.
# Needs Docker and Python 3; Elasticsearch takes about 1.5 GB of memory. Ports on 127.0.0.1 only. Removes what
# it creates (KEEP=1 keeps it: the bulk-loaded Loki on 13100, the pipeline's Loki on 13101, Elasticsearch on
# 19200). The work folder is always kept.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
LOKI=grafana/loki:3.7.10; ES=docker.elastic.co/elasticsearch/elasticsearch:9.5.7
COL=otel/opentelemetry-collector-contrib:0.165.0; PYI=python:3.14.10-slim; NET=g8-net
LP=13100; LP2=13101; EP=19200; N=200000
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"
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
ALL="g8-loki g8-loki2 g8-es g8-col g8-writer"; VOLS="g8-logs g8-colstate g8-lokidata"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  [ "${KEEP:-0}" != 1 ] && { docker rm -fv $ALL >/dev/null 2>&1; docker volume rm $VOLS >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; }
  rm -f "$LOCK"; true
}
mib() { awk -v b="$1" 'BEGIN{printf "%.1f", b/1048576}'; }
lcount() { lq loki-q ${2:-$LP} metric "sum(count_over_time($1[2h]))" | cut -d' ' -f1; }
lmetric() { curl -s "http://127.0.0.1:${2:-$LP}/metrics" | awk -v m="$1" 'index($1, m"{") == 1 || $1 == m {s+=$2} END{printf "%.0f", s}'; }
startloki() {  # $1 name, $2 port, $3 extra docker args
  docker rm -f "$1" >/dev/null 2>&1
  docker run -d --name "$1" --network $NET -p 127.0.0.1:$2:3100 ${3:-} -v "$(winpath "$HERE/loki"):/etc/loki-lab:ro" $LOKI -config.file=/etc/loki-lab/loki.yaml >/dev/null
  for i in $(seq 1 120); do [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$2/ready)" = 200 ] && return 0; sleep 1; done; return 1
}
esstore() {  # $1 index pattern: refresh, force-merge, refresh, then segments and store size
  curl -s -X POST "http://127.0.0.1:$EP/$1/_refresh" >/dev/null
  curl -s -X POST "http://127.0.0.1:$EP/$1/_forcemerge?max_num_segments=1" >/dev/null
  curl -s -X POST "http://127.0.0.1:$EP/$1/_refresh" >/dev/null
  local seg size
  seg=$(curl -s "http://127.0.0.1:$EP/_cat/segments/$1?h=segment" | grep -c .)
  size=$(curl -s "http://127.0.0.1:$EP/$1/_stats/store" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["_all"]["primaries"]["store"]["size_in_bytes"])' | tr -d '\015')
  echo "$size $seg"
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
lr=""; startloki g8-loki $LP "-v g8-lokidata:/loki" && lr=1
er=""; for i in $(seq 1 180); do curl -s "http://127.0.0.1:$EP/_cluster/health" 2>/dev/null | grep -q '"status":"\(green\|yellow\)"' && { er=1; break; }; sleep 1; done
[ -n "$lr" ] && [ -n "$er" ] || { bad "Loki ready=$lr Elasticsearch ready=$er"; exit 1; }
needle=$(lq gen "$(winpath "$OUT/logs.jsonl")" $N 8)
raw=$(wc -c < "$OUT/logs.jsonl")
echo "  Loki and Elasticsearch ready; $N lines, $(mib $raw) MiB of raw JSON; one line: $(head -1 "$OUT/logs.jsonl" | cut -c1-230)"
echo "  needle for the search: $needle (one line has it)"

section "1. The same logs into Loki, a plain Elasticsearch index and an Elasticsearch logs data stream"
t0=$(date +%s); r=$(lq loki-push $LP "$(winpath "$OUT/logs.jsonl")"); tl=$(( $(date +%s) - t0 ))
read lok lbad lerr <<< "$r"; echo "  Loki push (labels service and level only, one client, 2,000-line requests): $lok accepted, $lbad rejected in about $tl s ($lerr)"
t0=$(date +%s); r=$(lq es-bulk $EP logs "$(winpath "$OUT/logs.jsonl")" index); te=$(( $(date +%s) - t0 ))
read eok ebad eerr <<< "$r"; echo "  Elasticsearch plain index logs (dynamic mapping, default codec): $eok indexed, $ebad errors in about $te s ($eerr)"
t0=$(date +%s); r=$(lq es-bulk $EP logs-g8-default "$(winpath "$OUT/logs.jsonl")" create); td=$(( $(date +%s) - t0 ))
read dok dbad derr <<< "$r"; echo "  Elasticsearch data stream logs-g8-default (the built-in logs template): $dok created, $dbad errors in about $td s ($derr)"
dset=$(curl -s "http://127.0.0.1:$EP/.ds-logs-g8-default-*/_settings" | "$PY" -c 'import json,sys
d=json.load(sys.stdin); s=next(iter(d.values()))["settings"]["index"]
print(s.get("codec","default"), s.get("mode","standard"), s.get("lifecycle",{}).get("name","-"), s.get("mapping",{}).get("total_fields",{}).get("ignore_dynamic_beyond_limit","false"))' | tr -d '\015')
read dcodec dmode dilm dignore <<< "$dset"
echo "  the data stream's backing index settings: codec $dcodec, index mode $dmode, lifecycle $dilm, mapping.total_fields.ignore_dynamic_beyond_limit $dignore"
streams=$(lmetric loki_ingester_memory_streams)
lnames=$(curl -s "http://127.0.0.1:$LP/loki/api/v1/labels" | "$PY" -c 'import json,sys; print(",".join(json.load(sys.stdin)["data"]))' | tr -d '\015')
nser=$(curl -s -G "http://127.0.0.1:$LP/loki/api/v1/series" --data-urlencode 'match[]={service=~".+"}' --data-urlencode "start=$(( $(date +%s) - 7200 ))" | "$PY" -c 'import json,sys; d=json.load(sys.stdin)["data"]; print(len(d), sum(1 for x in d if "__stream_shard__" in x))' | tr -d '\015')
read nser nshard <<< "$nser"
echo "  Loki label names: $lnames; $nser series, $nshard of them carrying __stream_shard__"
curl -s -X POST "http://127.0.0.1:$LP/flush" -o /dev/null -w '  POST /flush on Loki: HTTP %{http_code}'
for i in $(seq 1 60); do [ "$(lmetric loki_ingester_memory_chunks)" = 0 ] && break; sleep 1; done; echo "; chunks in memory after $i s: $(lmetric loki_ingester_memory_chunks)"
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
read estore eseg <<< "$(esstore logs)"; read dstore dseg <<< "$(esstore logs-g8-default)"
efields=$(curl -s "http://127.0.0.1:$EP/logs/_mapping" | "$PY" -c 'import json,sys
d=json.load(sys.stdin)["logs"]["mappings"]["properties"]
n=sum(1+len(v.get("fields",{})) for v in d.values()); t=sorted({v["type"] for v in d.values()})
print(len(d), n, ",".join(t))' | tr -d '\015')
read ef_top ef_all ef_types <<< "$efields"
echo "  Loki: $streams streams; $nchunks chunk files, $(mib $lchunks) MiB of chunks; label index $lindex bytes so far (the TSDB head, not yet written as a block); ingester WAL $(mib $lwal) MiB (transient)"
echo "  Elasticsearch plain index: $(mib $estore) MiB in $eseg segment(s); dynamic mapping made $ef_top fields, $ef_all with sub-fields (types $ef_types)"
echo "  Elasticsearch logs data stream: $(mib $dstore) MiB in $dseg segment(s)"
echo "$raw $lchunks $lindex $estore $dstore" > "$OUT/sizes.txt"
[ "$lok" = $N ] && [ "$eok" = $N ] && [ "$dok" = $N ] && [ "${lchunks:-0}" -gt 0 ] && [ "${estore:-0}" -gt "${lchunks:-0}" ] && [ "$eseg" = 1 ] \
  && ok "all three took all $N lines; Loki kept $(mib $lchunks) MiB of compressed chunks, the plain index $(mib $estore) MiB, the logs data stream $(mib $dstore) MiB" \
  || bad "storage: loki $lok/$lchunks plain $eok/$estore/$eseg stream $dok/$dstore"

section "2. The same questions to Loki and the plain index (Elasticsearch: request cache off; first run and second run)"
q2() { lq loki-q $LP metric "$1" >/dev/null; lq loki-q $LP metric "$1"; }
e2() { local a b; a=$(lq es-q $EP logs "$1"); b=$(lq es-q $EP logs "$1"); echo "$b (first run ${a##*took })"; }
a1=$(q2 'sum(count_over_time({service="checkout"}[2h]))'); b1=$(e2 '{"size":0,"track_total_hits":true,"query":{"term":{"service.keyword":"checkout"}}}')
a2=$(q2 "sum(count_over_time({service=~\".+\"} |= \"$needle\" [2h]))"); b2=$(e2 "{\"size\":0,\"track_total_hits\":true,\"query\":{\"term\":{\"order_id.keyword\":\"$needle\"}}}")
a3=$(q2 'sum(count_over_time({service="checkout"} | json | status >= 500 and duration_ms > 100 [2h]))')
b3=$(e2 '{"size":0,"track_total_hits":true,"query":{"bool":{"filter":[{"term":{"service.keyword":"checkout"}},{"range":{"status":{"gte":500}}},{"range":{"duration_ms":{"gt":100}}}]}}}')
a4=$(q2 'sum(count_over_time({service=~".+"} |= "finished with 404" [2h]))'); b4=$(e2 '{"size":0,"track_total_hits":true,"query":{"match_phrase":{"msg":"finished with 404"}}}')
truth=$("$PY" -c 'import json,sys
c=n=s=f=0
for l in open(sys.argv[1]):
    r=json.loads(l); c+=r["service"]=="checkout"; s+=r["service"]=="checkout" and r["status"]>=500 and r["duration_ms"]>100; f+=r["status"]==404
print(c, s, f)' "$(winpath "$OUT/logs.jsonl")" | tr -d '\015')
read t1 t3 t4 <<< "$truth"
echo "  question (truth from the generator)"
echo "    Loki: result | bytes processed | lines processed | splits | shards | exec;  Elasticsearch: hits | took (second run, request cache off)"
for row in "lines of service checkout ($t1)#$a1#$b1" "the line with order $needle (1)#$a2#$b2" "checkout, status >= 500, > 100 ms ($t3)#$a3#$b3" "text \"finished with 404\" ($t4)#$a4#$b4"; do
  IFS="#" read -r q la lb rest <<< "$row"
  echo "  $q"; echo "    Loki: $la"; echo "    Elasticsearch: $lb"
done
echo "$a1|$a2|$a3|$a4" > "$OUT/loki-q.txt"; echo "$b1|$b2|$b3|$b4" > "$OUT/es-q.txt"
[ "${a1%% *}" = "$t1" ] && [ "${b1%% *}" = "$t1" ] && [ "${a2%% *}" = 1 ] && [ "${b2%% *}" = 1 ] && [ "${a3%% *}" = "$t3" ] && [ "${b3%% *}" = "$t3" ] && [ "${a4%% *}" = "$t4" ] && [ "${b4%% *}" = "$t4" ] \
  && ok "both answered all four questions exactly; Loki scanned the lines of the selected streams (see bytes and lines processed), Elasticsearch looked the terms up in its index" \
  || bad "queries: loki $a1 / $a2 / $a3 / $a4 ; es $b1 / $b2 / $b3 / $b4 ; truth $t1 1 $t3 $t4"

section "3. Cardinality: a user_id label in Loki, a field explosion in Elasticsearch"
head -20000 "$OUT/logs.jsonl" > "$OUT/logs20k.jsonl"
s0=$(lmetric loki_ingester_memory_streams); d0=$(lmetric loki_discarded_samples_total)
r=$(lq loki-push $LP "$(winpath "$OUT/logs20k.jsonl")" user_id); read cok cbad cerr <<< "$r"
s1=$(lmetric loki_ingester_memory_streams); d1=$(lmetric loki_discarded_samples_total); stored=$(lcount '{user_id=~".+"}')
sets=$("$PY" -c 'import json,sys; print(len({(r["service"], r["level"], r["user_id"]) for r in map(json.loads, open(sys.argv[1]))}))' "$(winpath "$OUT/logs20k.jsonl")" | tr -d '\015')
nb=$("$PY" -c 'import json,time; print(json.dumps({"streams":[{"stream":{"service":"another-team","level":"info"},"values":[[str(time.time_ns()),"a line from another team"]]}]}))' | tr -d '\015')
blastbody=$(curl -s -w ' HTTP%{http_code}' -X POST "http://127.0.0.1:$LP/loki/api/v1/push" -H 'Content-Type: application/json' --data-binary "$nb")
blast=${blastbody##*HTTP}
echo "  20,000 lines with user_id as a label: $sets distinct label sets (service, level, user_id)"
echo "    push requests of 2,000 lines: $cok lines in accepted requests, $cbad in rejected ones; Loki stored $stored lines with a user_id label"
echo "    streams in memory $s0 -> $s1; loki_discarded_samples_total (reason stream_limit) $d0 -> $d1: $(( d1 - d0 )) lines refused"
echo "    first error: $cerr" | cut -c1-330
echo "    then one line for a new stream from another team (service=\"another-team\"): HTTP $blast, body: $(echo "${blastbody% HTTP*}" | cut -c1-120)"
"$PY" -c 'import json,time; print(json.dumps(dict({"f%04d" % i: i for i in range(1200)}, **{"@timestamp": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())})))' | tr -d '\015' > "$OUT/wide.json"
ex=$(curl -s -X POST "http://127.0.0.1:$EP/wide/_doc" -H 'Content-Type: application/json' --data-binary @"$(winpath "$OUT/wide.json")")
exd=$(curl -s -X POST "http://127.0.0.1:$EP/logs-g8-default/_doc?refresh=true" -H 'Content-Type: application/json' --data-binary @"$(winpath "$OUT/wide.json")")
fx() { "$PY" -c 'import json,sys; d=json.load(sys.stdin); e=d.get("error",{}); print((e.get("type","") + " - " + e.get("reason","")[:110]) if e else ("indexed as " + d.get("_index","?")))' | tr -d '\015'; }
echo "  Elasticsearch plain index, one document with 1,200 distinct field names: $(echo "$ex" | fx)"
echo "  Elasticsearch logs data stream, the same document: $(echo "$exd" | fx)"
ign=$(curl -s -X POST "http://127.0.0.1:$EP/logs-g8-default/_search" -H 'Content-Type: application/json' -d '{"size":1,"query":{"exists":{"field":"_ignored"}},"_source":false,"fields":["_ignored"]}' | "$PY" -c 'import json,sys; h=json.load(sys.stdin)["hits"]["hits"]; print(len(h[0]["fields"]["_ignored"]) if h else 0)' | tr -d '\015')
echo "    fields listed in that document's _ignored: $ign"
[ "${cbad:-0}" -gt 0 ] && echo "$cerr" | grep -qi "stream limit" && [ "$blast" = 429 ] && echo "$blastbody" | grep -qi "stream limit" && echo "$ex" | grep -q "Limit of total fields" \
  && ok "Loki stopped creating streams at its limit ($s1 in memory) and refused a new stream from another team for the same reason; the plain Elasticsearch index refused a document past 1,000 fields, while the logs data stream $(echo "$exd" | grep -q '"error"' && echo "refused it too" || echo "accepted it and ignored $ign fields")" \
  || bad "cardinality: loki $cok/$cbad '$cerr' blast $blast es '$ex' ds '$exd'"

section "4. A log pipeline through a Loki outage and a Collector restart (a separate Loki, g8-loki2 on $LP2)"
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
    endpoint: http://g8-loki2:3100/otlp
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
startloki g8-loki2 $LP2 || { bad "the pipeline Loki did not start"; exit 1; }
colready() { local since=$1; for i in $(seq 1 30); do docker logs --since "$since" g8-col 2>&1 | grep -q "Everything is ready" && return 0; sleep 1; done; return 1; }
startcol() {  # $1 config, $2 extra args (feature gates)
  docker rm -f g8-col >/dev/null 2>&1
  local since; since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  docker run -d --name g8-col --network $NET --user 0:0 -v g8-logs:/logs -v g8-colstate:/var/lib/otelcol/state \
    -v "$(winpath "$OUT/col"):/cfg:ro" $COL --config "/cfg/$1" ${2:-} >/dev/null
  colready "$since" || { bad "collector did not start"; return 1; }
}
# one scenario: $1 run name, $2 config, $3 kill the Collector during the outage (1|0), $4 extra Collector args
scenario() {
  local run=$1 cfg=$2 kill=$3 extra=${4:-} got prev tdown tup since
  startcol "$cfg" "$extra" || return
  docker rm -f g8-writer >/dev/null 2>&1
  docker run -d --name g8-writer -v g8-logs:/logs $PYI python -c "
import time
with open('/logs/$run.log', 'a', buffering=1) as f:
    for i in range(1, 601):
        f.write('run=$run seq=%d level=info msg=hello\n' % i); time.sleep(0.05)
" >/dev/null
  sleep 5; tdown=$(date +%s); docker stop -t 2 g8-loki2 >/dev/null; echo "    Loki stopped at t=$(( $(date +%s) - tdown + 5 )) s"
  sleep 8
  if [ "$kill" = 1 ]; then
    docker kill -s KILL g8-col >/dev/null; sleep 2; since=$(date -u +%Y-%m-%dT%H:%M:%SZ); docker start g8-col >/dev/null
    colready "$since" && echo "    Collector killed (SIGKILL) at about t=15 s, restarted and ready" || bad "restarted collector not ready"
  else sleep 2; fi
  sleep 10; docker start g8-loki2 >/dev/null
  for i in $(seq 1 90); do [ "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:$LP2/ready)" = 200 ] && break; sleep 1; done
  tup=$(date +%s); echo "    Loki ready again after about $(( tup - tdown )) s down"
  prev=-1; for i in $(seq 1 24); do sleep 5; got=$(lcount "{service_name=\"writer\"} |= \"run=$run \"" $LP2); [ "$got" = "$prev" ] && [ "$got" != EMPTY ] && break; prev=$got; done
  read nl nd ndup miss <<< "$(lq loki-seq $LP2 $run)"
  echo "  $run: 600 lines written; $nl lines in Loki, $nd distinct seq, $ndup duplicates; missing seq: $miss"
  echo "$run $nl $nd $ndup $miss" >> "$OUT/pipeline.txt"
}
: > "$OUT/pipeline.txt"
echo "  scenario A: in-memory sending queue, Loki down for about 20 s, Collector keeps running"; scenario a mem.yaml 0
echo "  scenario B: in-memory sending queue, Loki down, Collector killed during the outage"; scenario b mem.yaml 1
echo "  scenario C: file_storage for the sending queue and the file offsets, same outage and kill"; scenario c persist.yaml 1
echo "  scenario D: as C, plus the alpha feature gate stanza.synchronousLogEmitter"; scenario d persist.yaml 1 "--feature-gates=stanza.synchronousLogEmitter"
read _ _ da _ ma <<< "$(grep '^a ' "$OUT/pipeline.txt")"; read _ _ db _ mb <<< "$(grep '^b ' "$OUT/pipeline.txt")"
read _ _ dc _ mc <<< "$(grep '^c ' "$OUT/pipeline.txt")"; read _ _ dd _ md <<< "$(grep '^d ' "$OUT/pipeline.txt")"
[ "${da:-0}" = 600 ] && [ "${db:-0}" -lt 550 ] && [ "${dc:-0}" -ge 590 ] && [ "${dd:-0}" -ge 590 ] \
  && ok "retries carried the in-memory queue through the outage (600 distinct lines); killing the Collector lost $(( 600 - ${db:-0} )) lines with the in-memory queue (missing $mb); with file_storage $dc of 600 arrived (missing $mc), and with the synchronous emitter as well $dd (missing $md)" \
  || bad "pipeline: a=$da b=$db c=$dc d=$dd"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
