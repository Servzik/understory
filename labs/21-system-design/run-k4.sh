#!/usr/bin/env bash
# K4 lab: two failure modes of a metrics platform, measured with Prometheus 3.16, plus the sizing for prompt SD-10.
#   1. Remote write through a receiver outage: the receiving Prometheus is stopped for 60 s; what the sender queues,
#      how long it takes to catch up, and whether the received data has a gap
#   2. A cardinality explosion: one team's exporter goes from 200 to 20,000 series. Its job has a per-scrape
#      sample_limit; a control job scrapes the same exporter without one; another team's job carries on
#   3. Computed: SD-10's active series, samples a second, local disk, and a horizontally scaled store's resources from
#      Grafana Mimir's published capacity ratios
# Needs Docker, bash and Python 3. Images: prom/prometheus:v3.16.0, nicolaka/netshoot:v0.9. Internal network k4-net;
# no host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; NS=nicolaka/netshoot:v0.9; NET=k4-net
CONT="k4-a k4-b k4-prom k4-recv k4-client"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round, "min": min, "max": max, "len": len, "float": float}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
est() { "$PYH" "$(winpath "$HERE/estimate.py")" "$@" | tr -d '\r'; }
now() { "$PYH" -c 'import time; print(round(time.time(), 3))'; }
# q HOST PROMQL: instant query, prints the first value or "none"
q() { docker exec k4-client curl -s "http://$1:9090/api/v1/query" --data-urlencode "query=$2" | tr -d '\r' | js '(d["data"]["result"][0]["value"][1] if d["data"]["result"] else "none")'; }
# m NAME: a metric from the sender's own /metrics (sum over label sets)
m() { docker exec k4-client curl -s http://k4-prom:9090/metrics | tr -d '\r' | awk -v n="$1" '$1 == n || index($1, n"{") == 1 {s += $NF; f = 1} END {if (f) printf "%.0f\n", s; else print "none"}'; }
# lagf: seconds between the newest sample in the sender's WAL and the newest sample sent (from its own /metrics)
lagf() { local a b; a=$(m prometheus_remote_storage_highest_timestamp_in_seconds); b=$(m prometheus_remote_storage_queue_highest_sent_timestamp_seconds)
         if [ "$a" = none ] || [ "$b" = none ]; then echo none; else echo $(( a - b )); fi; }
cleanup() { docker rm -f $CONT >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; true; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "a Docker network named $NET exists; remove it and run again"; exit 1; }
trap cleanup EXIT
for img in $PROM $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker network create --internal $NET >/dev/null
for t in a b; do docker run -d --name k4-$t --network $NET -v "$(winpath "$HERE/k4"):/k4:ro" $NS python3 /k4/exporter.py 9100 200 >/dev/null; done
docker run -d --name k4-recv --network $NET $PROM --config.file=/etc/prometheus/prometheus.yml --web.enable-remote-write-receiver >/dev/null
docker run -d --name k4-prom --network $NET -v "$(winpath "$HERE/k4/prometheus.yml"):/etc/prometheus/prometheus.yml:ro" $PROM --config.file=/etc/prometheus/prometheus.yml >/dev/null
docker run -d --name k4-client --network $NET $NS sleep 3600 >/dev/null
for i in $(seq 1 60); do [ "$(q k4-prom 'count(up == 1)')" = 3 ] && [ "$(q k4-recv 'count(up{job=~"team.*"})')" = 3 ] && break; sleep 1; done
echo "  $(docker exec k4-prom prometheus --version 2>&1 | head -1 | tr -d '\r'); targets up on the sender: $(q k4-prom 'count(up == 1)'); team series arriving at the receiver: $(q k4-recv 'count({__name__="k4_requests_total"})')"
docker exec k4-client curl -s http://k4-prom:9090/metrics | tr -d '\r' | grep -o '^prometheus_remote_storage_[a-z_]*' | sort -u > out/k4-rw-metrics.txt
echo "  remote-write metrics the sender exposes: $(wc -l < out/k4-rw-metrics.txt | tr -d ' ') names (out/k4-rw-metrics.txt)"

section "1. Remote write through a 60-second receiver outage"
sleep 30                                  # steady state at the receiver before the window that is checked starts
t_stop=$(now); docker stop -t 1 k4-recv >/dev/null
for s in 20 40 60; do sleep 20
  lag=$(lagf)
  echo "  outage +${s}s: sender lag ${lag} s; retried samples so far $(m prometheus_remote_storage_samples_retried_total); failed $(m prometheus_remote_storage_samples_failed_total); pending $(m prometheus_remote_storage_samples_pending)"
done
docker start k4-recv >/dev/null; t_start=$(now)
for i in $(seq 1 120); do
  r=$(q k4-recv 'count(up{job="team-a"})' 2>/dev/null)
  lag=$(lagf)
  [ "$r" = 1 ] && [ "$lag" != none ] && [ "$lag" -lt 5 ] && break; sleep 1
done
t_ok=$(now)
catch=$("$PYH" -c "print(round($t_ok - $t_start, 1))")
sleep 6
# samples of up{job="team-a"} the receiver holds in each 10-second window across the outage (2-s scrapes: about 5)
rng=$(docker exec k4-client curl -s "http://k4-recv:9090/api/v1/query_range" --data-urlencode 'query=count_over_time(up{job="team-a"}[10s])' \
      --data-urlencode "start=$("$PYH" -c "print($t_stop - 20)")" --data-urlencode "end=$("$PYH" -c "print($t_start + 10)")" --data-urlencode "step=10" | tr -d '\r')
counts=$(echo "$rng" | js '[int(float(v[1])) for v in d["data"]["result"][0]["values"]]')
echo "  receiver back after 60 s; sender caught up (lag under 5 s) $catch s later"
echo "  samples of up{job=\"team-a\"} at the receiver per 10 s window, from 20 s before the stop to 10 s after the start: $counts"
echo "  failed samples (dropped) at the end: $(m prometheus_remote_storage_samples_failed_total); retried: $(m prometheus_remote_storage_samples_retried_total)"
[ "$(echo "$rng" | js 'min(int(float(v[1])) for v in d["data"]["result"][0]["values"]) >= 4 and len(d["data"]["result"][0]["values"]) >= 9')" = True ] \
   && "$PYH" -c "import sys; sys.exit(0 if $catch < 60 else 1)" \
  && ok "the sender queued from its WAL while the receiver was down and backfilled it on return: every 10-second window of the outage holds its samples at the receiver (no gap), caught up in $catch s" \
  || bad "remote write: catch=$catch counts=$counts"

section "2. A cardinality explosion: 200 -> 20,000 series from team-b's exporter"
h0=$(m prometheus_tsdb_head_series); e0=$(m prometheus_target_scrapes_exceeded_sample_limit_total)
docker exec k4-client curl -s "http://k4-b:9100/set?n=20000" >/dev/null
sleep 12
h1=$(m prometheus_tsdb_head_series); e1=$(m prometheus_target_scrapes_exceeded_sample_limit_total)
echo "  head series before: $h0; 12 s after: $h1"
echo "  up: team-a $(q k4-prom 'up{job="team-a"}'), team-b (sample_limit 1000) $(q k4-prom 'up{job="team-b"}'), team-b-nolimit $(q k4-prom 'up{job="team-b-nolimit"}')"
echo "  samples scraped last time: team-a $(q k4-prom 'scrape_samples_scraped{job="team-a"}'), team-b $(q k4-prom 'scrape_samples_scraped{job="team-b"}'), team-b-nolimit $(q k4-prom 'scrape_samples_scraped{job="team-b-nolimit"}')"
echo "  series stored per job: team-b $(q k4-prom 'count(k4_requests_total{job="team-b"})'), team-b-nolimit $(q k4-prom 'count(k4_requests_total{job="team-b-nolimit"})'); scrapes over the limit: $e0 -> $e1"
echo "  the same explosion at the receiver (through remote write): $(q k4-recv 'count(k4_requests_total{job="team-b-nolimit"})') series"
[ "$(q k4-prom 'up{job="team-b"}')" = 0 ] && [ "$(q k4-prom 'up{job="team-a"}')" = 1 ] && [ "$(q k4-prom 'up{job="team-b-nolimit"}')" = 1 ] \
   && [ "$(q k4-prom 'count(k4_requests_total{job="team-b-nolimit"})')" = 20000 ] && [ "$e1" -gt "$e0" ] && [ "$h1" -ge $(( h0 + 19000 )) ] \
   && [ "$(q k4-prom 'scrape_samples_scraped{job="team-a"}')" = 200 ] \
  && ok "with sample_limit the whole team-b scrape was refused (up 0) and its series stopped growing; without it the same exporter added 20,000 series to the shared server and, through remote write, to the receiver; team-a kept scraping its 200" \
  || bad "cardinality: h0=$h0 h1=$h1 e=$e0/$e1"

section "3. Sizing SD-10 (computed from assumptions and published ratios)"
# 2,000 services x 10 instances x 1,000 series each; 15-second scrapes; 15 days local retention; 1.5 bytes a sample
S=20000000
r=$("$PYH" -c "print($S / 15)")
st=$(est storage "$r" 1.5 15 1)
echo "  active series: 20,000,000; samples a second at a 15 s scrape: $("$PYH" -c "print(round($r))")"
echo "  local disk for 15 days at 1-2 bytes a sample (Prometheus docs; 1.5 used): $(echo "$st" | js 'round(d["total_tb"], 1)') TB"
echo "  Mimir ratios (published, rough): distributors $("$PYH" -c "print(round($r / 25000))") cores and GB; ingesters with replication 3: $("$PYH" -c "print(round($S * 3 / 300000))") cores, $("$PYH" -c "print(round($S * 3 / 300000 * 2.5))") GB memory, $("$PYH" -c "print(round($S * 3 / 300000 * 5))") GB disk; plus the 50% headroom Mimir advises"
echo "  one Prometheus holding all of it: G3 measured 1,476-2,068 bytes resident per head series, so $("$PYH" -c "print(round($S * 1476 / 1e9))")-$("$PYH" -c "print(round($S * 2068 / 1e9))") GB for the head alone, before churn and queries"
[ "$("$PYH" -c "print(round($S * 3 / 300000))")" = 200 ] && ok "20 million series at 15 s is about 1.33 million samples a second: tens of GB of head memory in one server (a single failure domain and query bottleneck), or on the order of 200 ingester cores and 500 GB of memory in a replicated store before headroom" || bad "sizing"

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
