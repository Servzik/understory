#!/usr/bin/env bash
# G3 lab: Prometheus internals on a real Prometheus scraping a controllable exporter (exporter/main.go).
# Sections: what a series is and what a scrape adds; heap per active series as cardinality grows; churn (new
# label values) filling the head while the live series count stays flat; staleness markers versus samples
# with explicit timestamps, and a target going down; Pushgateway semantics (pushed values outlive the job);
# sample_limit failing a whole scrape; the data directory and three restarts (graceful, SIGKILL, graceful with
# memory-snapshot-on-shutdown); head compaction into blocks and head truncation, with cardinality analysis;
# GOMEMLIMIT set from a container memory limit.
# Needs Docker and Python 3. Removes what it creates (KEEP=1 keeps the containers, network and volume; the
# work folder is always kept). Prometheus on localhost:9094, exporter on 18081, Pushgateway on 9095.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; PGW=prom/pushgateway:v1.11.4; EXPIMG=g3-exporter:lab
NET=g3-net; VOL=g3-data; P=9094; EXP=18081; GW=9095; SI=5
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/g3-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/cfg"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PQ="$(winpath "$HERE/promq.py")"
pq() { "$PY" "$PQ" "$P" "$@" | tr -d '\015'; }
px() { "$PY" "$PQ" - "$@" | tr -d '\015'; }
ex() { px get "http://localhost:$EXP/$1" >/dev/null; }
mib() { awk -v x="${1:-0}" 'BEGIN{printf "%.1f", x/1048576}'; }
cleanup() {
  [ "${KEEP:-0}" = 1 ] && return
  docker rm -fv g3-prom g3-exp g3-pgw g3-gml >/dev/null 2>&1; docker volume rm $VOL >/dev/null 2>&1
  docker network rm $NET >/dev/null 2>&1; true
}
start_prom() {  # extra flags as arguments; the data volume persists across calls
  docker rm -f g3-prom >/dev/null 2>&1
  docker run -d --name g3-prom --network $NET -p $P:9090 -v $VOL:/prometheus \
    -v "$(winpath "$OUT/cfg"):/cfg:ro" $PROM --config.file=/cfg/prometheus.yml --storage.tsdb.path=/prometheus \
    --web.enable-admin-api "$@" >/dev/null
}
# wait until the demo job's last scrape carried at least N samples, then K more scrape intervals
settle() { pq wait 'scrape_samples_scraped{job="demo"}' '>=' "$1" 120 >/dev/null; sleep $(( ${2:-3} * SI )); }

section "0. Setup: an exporter with a controllable number of series, a Pushgateway and Prometheus $PROM"
for c in g3-prom g3-exp g3-pgw; do
  docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }
done
docker pull -q $PROM >/dev/null && docker pull -q $PGW >/dev/null || { bad "cannot pull images"; exit 1; }
trap cleanup EXIT
T0=$(date +%s)
docker build -q -t $EXPIMG exporter > "$OUT/build.txt" 2>&1 || { bad "exporter build failed: $(tail -3 "$OUT/build.txt")"; exit 1; }
echo "  exporter image built in $(( $(date +%s) - T0 )) s (Go, client_golang v1.25.0)"
docker network create $NET >/dev/null; docker volume create $VOL >/dev/null
docker run -d --name g3-exp --network $NET -p $EXP:8080 $EXPIMG >/dev/null
docker run -d --name g3-pgw --network $NET -p $GW:9091 $PGW >/dev/null
cat > "$OUT/cfg/prometheus.yml" <<EOF
global:
  scrape_interval: ${SI}s
  scrape_timeout: ${SI}s
scrape_configs:
  - job_name: demo
    static_configs: [{targets: ["g3-exp:8080"]}]
  - job_name: demo_limited          # the same target, with a sample limit
    sample_limit: 1000
    static_configs: [{targets: ["g3-exp:8080"]}]
  - job_name: pushgateway
    honor_labels: true
    static_configs: [{targets: ["g3-pgw:9091"]}]
  - job_name: prometheus
    static_configs: [{targets: ["localhost:9090"]}]
EOF
start_prom
r=$(pq ready 60); echo "  Prometheus ready after $r s; scrape interval ${SI} s"
sleep 1; ex "set?n=1000&gen=0"; settle 1000 2

section "1. What a series is, and what a scrape adds"
echo "  exporter exposes 1,000 demo_series{id=...} gauges, one histogram (4 buckets + +Inf, _sum, _count) and nothing else"
echo "  one stored series: $(pq q 'demo_series{id="g0-7"}')"
echo "  series the demo job's scrape stored, by metric name:"
pq q 'sort_desc(count by (__name__) ({job="demo"}))' | sed 's/^/    /'
up=$(pq v 'up{job="demo"}'); ss=$(pq v 'scrape_samples_scraped{job="demo"}'); sd=$(pq v 'scrape_duration_seconds{job="demo"}')
sa=$(pq v 'scrape_series_added{job="demo"}')
echo "  up=$up  scrape_samples_scraped=$ss  scrape_series_added (last scrape)=$sa  scrape_duration_seconds=$sd"
n_demo=$(pq v 'count(demo_series)')
[ "$up" = 1 ] && [ "$n_demo" = 1000 ] && pq q 'demo_series{id="g0-7"}' | grep -q 'instance="g3-exp:8080"' && pq q 'demo_series{id="g0-7"}' | grep -q 'job="demo"' \
  && ok "each unique metric name plus label set is one series (1,000 demo_series); Prometheus added job and instance labels and five scrape series of its own (up, scrape_*)" \
  || bad "series identity: up=$up count=$n_demo"

section "2. Heap per active series as cardinality grows (heap in use after a forced GC)"
printf '  %-10s %-14s %-12s %-12s %-12s %s\n' "series" "head_series" "heap_MiB" "rss_MiB" "head_chunks" "scrape_s"
: > "$OUT/mem.txt"
for n in 0 25000 50000 100000 200000; do
  ex "set?n=$n&gen=0"; settle $n 4
  read heap rss hs hc <<< "$(pq mem)"
  sd=$(pq v 'scrape_duration_seconds{job="demo"}')
  echo "$n $hs $heap $rss $hc" >> "$OUT/mem.txt"
  printf '  %-10s %-14s %-12.1f %-12.1f %-12s %.3f\n' $n $hs $(mib $heap) $(mib $rss) $hc $sd
done
read slope r2 <<< "$("$PY" - "$(winpath "$OUT/mem.txt")" <<'EOF'
import sys
rows = [list(map(float, l.split())) for l in open(sys.argv[1]) if l.strip()]
xs = [r[1] for r in rows]; ys = [r[2] for r in rows]
n = len(xs); mx = sum(xs) / n; my = sum(ys) / n
sxy = sum((x - mx) * (y - my) for x, y in zip(xs, ys)); sxx = sum((x - mx) ** 2 for x in xs)
b = sxy / sxx; a = my - b * mx
ss_res = sum((y - (a + b * x)) ** 2 for x, y in zip(xs, ys)); ss_tot = sum((y - my) ** 2 for y in ys)
print("%.0f %.3f" % (b, 1 - ss_res / ss_tot))
EOF
)"
echo "  least-squares slope: $slope bytes of heap per head series (R^2 $r2), each series holding a few samples in one open chunk"
[ "${slope:-0}" -gt 0 ] 2>/dev/null && awk "BEGIN{exit !($r2 > 0.9)}" \
  && ok "heap grew linearly with head series: about $slope bytes per series (R^2 $r2); 200,000 series cost $(awk -v s=$slope 'BEGIN{printf "%.0f", s*200000/1048576}') MiB before any long history" \
  || bad "heap per series: slope=$slope r2=$r2"

section "3. Churn: new label values every few scrapes, the same number of live series"
TCH=$(date +%s); ex "set?n=20000&gen=1"; settle 20000 3
printf '  %-6s %-22s %-14s %-24s %s\n' "gen" "live count(demo_series)" "head_series" "series created (total)" "heap_MiB"
for g in 1 2 3 4 5; do
  [ $g -gt 1 ] && { ex "set?n=20000&gen=$g"; sleep $(( 3 * SI )); }
  read heap rss hs hc <<< "$(pq mem)"
  live=$(pq v 'count(demo_series)'); created=$(pq v 'prometheus_tsdb_head_series_created_total')
  printf '  %-6s %-22s %-14s %-24s %.1f\n' $g $live $hs $created $(mib $heap)
  echo "$g $live $hs" >> "$OUT/churn.txt"
done
echo "  series created during the churn, by job and metric name (from /api/v1/series over the churn period):"
px get "http://localhost:$P/api/v1/series?match%5B%5D=%7Bjob%3D~%22.%2B%22%7D&start=$TCH" | "$PY" -c '
import json, sys, collections
d = json.load(sys.stdin)["data"]; c = collections.Counter((x.get("job"), x["__name__"]) for x in d)
for (j, n), k in c.most_common(4): print("    %7d  job=%s  %s" % (k, j, n))' | tr -d '\015'
read l1 h1 <<< "$(awk '$1==1{print $2, $3}' "$OUT/churn.txt")"; read l5 h5 <<< "$(awk '$1==5{print $2, $3}' "$OUT/churn.txt")"
[ "$l1" = 20000 ] && [ "$l5" = 20000 ] && [ $(( h5 - h1 )) -ge 79000 ] \
  && ok "four changes of label values left 20,000 live series but added $(( h5 - h1 )) head series: old series stay in the head (and in memory) until head compaction, whether or not they still receive samples" \
  || bad "churn: live $l1/$l5 head $h1/$h5"

section "4. Staleness: a series that disappears, an explicit timestamp, a target that goes down"
tsms=$(px get "http://localhost:$EXP/flag?on=1" | sed -n 's/.*ts=\([0-9]*\).*/\1/p'); sleep $(( 2 * SI ))
echo "  while exposed: demo_flag=$(pq v demo_flag) demo_ts_gauge=$(pq v demo_ts_gauge) (exposed with timestamp $tsms)"
ex "flag?on=0"; toff=$(date +%s)
gone=$(pq wait 'demo_flag' empty 0 60)
sleep 10
ts_after=$(pq v demo_ts_gauge); flag_after=$(pq v demo_flag)
ts_s=$(( tsms / 1000 ))
at299=$(pq v demo_ts_gauge $(( ts_s + 299 ))); at301=$(pq v demo_ts_gauge $(( ts_s + 301 )))
echo "  after the exporter stopped exposing both: demo_flag gone from instant queries after $gone s (scrape interval $SI s)"
echo "  $(( $(date +%s) - toff )) s after: demo_flag=$flag_after, demo_ts_gauge=$ts_after"
echo "  demo_ts_gauge evaluated at its timestamp + 299 s: $at299; at + 301 s: $at301 (instant queries at a future time over the stored data; lookback delta 5m)"
docker stop -t 2 g3-exp >/dev/null; tdown=$(date +%s)
upgone=$(pq wait 'up{job="demo"}' '==' 0 60); sgone=$(pq v 'count(demo_series{job="demo"})')
echo "  exporter container stopped: up{job=\"demo\"} became 0 after $upgone s, and at that moment count(demo_series{job=\"demo\"}) returned $sgone"
docker start g3-exp >/dev/null; sleep 1; ex "set?n=20000&gen=5"
[ "$flag_after" = EMPTY ] && [ "$ts_after" = 1 ] && [ "$at299" = 1 ] && [ "$at301" = EMPTY ] && [ "$sgone" = EMPTY ] \
  && ok "a series missing from a scrape got a staleness marker and vanished within $gone s; the explicitly timestamped one got none and stayed visible for the 5-minute lookback; a failed scrape marked every series of the target stale" \
  || bad "staleness: flag_after=$flag_after ts_after=$ts_after 299=$at299 301=$at301 sgone=$sgone"

section "5. Pushgateway: pushed values outlive the job that pushed them"
now=$(date +%s)
r=$(px put "http://localhost:$GW/metrics/job/nightly" "batch_last_success_timestamp_seconds $now
")
echo "  a batch job pushed batch_last_success_timestamp_seconds=$now (HTTP ${r%% *}) and exited"
sleep $(( 2 * SI )); v1=$(pq v 'batch_last_success_timestamp_seconds{job="nightly"}')
sleep 30; v2=$(pq v 'batch_last_success_timestamp_seconds{job="nightly"}')
pt=$(pq v 'push_time_seconds{job="nightly"}'); age=$(pq v 'time() - batch_last_success_timestamp_seconds{job="nightly"}')
echo "  just after: $v1; 30 s later: $v2 (push_time_seconds=$pt, age by query $age s); up{job=\"pushgateway\"}=$(pq v 'up{job="pushgateway"}')"
px delete "http://localhost:$GW/metrics/job/nightly" >/dev/null
dg=$(pq wait 'batch_last_success_timestamp_seconds{job="nightly"}' empty 0 60)
echo "  after DELETE of the group on the Pushgateway: gone from queries after $dg s"
[ "$v1" = "$now" ] && [ "$v2" = "$now" ] && [ "$dg" != TIMEOUT ] \
  && ok "the pushed series kept its value with up=1 long after the job ended (only its age shows staleness); it disappeared only when the group was deleted" \
  || bad "pushgateway: v1=$v1 v2=$v2 dg=$dg"

section "6. sample_limit: one scrape over the limit fails as a whole"
hs_a=$(pq v 'prometheus_tsdb_head_series'); ex "set?n=20000&gen=6"; settle 20000 3
hs_b=$(pq v 'prometheus_tsdb_head_series')
lim_up=$(pq v 'up{job="demo_limited"}'); lim_n=$(pq v 'count(demo_series{job="demo_limited"})')
exceeded=$(pq v 'prometheus_target_scrapes_exceeded_sample_limit_total')
lasterr=$(px get "http://localhost:$P/api/v1/targets" | "$PY" -c 'import json,sys; d=json.load(sys.stdin); print([t["lastError"] for t in d["data"]["activeTargets"] if t["labels"]["job"]=="demo_limited"][0])' | tr -d '\015')
echo "  20,000 demo_series exposed, sample_limit 1000: up{job=\"demo_limited\"}=$lim_up, its demo_series stored: $lim_n"
echo "  last error: $lasterr; prometheus_target_scrapes_exceeded_sample_limit_total=$exceeded"
hl=$(( hs_b - hs_a - 20000 ))
echo "  yet head series grew by $(( hs_b - hs_a )) when 20,000 new label values appeared: 20,000 for the demo job and $hl more, created by the rejected demo_limited scrapes before they hit the limit (1,000 minus the 7 histogram samples exposed first)"
ex "set?n=500&gen=6"; settle 500 1; sleep $SI
lim_up2=$(pq v 'up{job="demo_limited"}'); lim_n2=$(pq v 'count(demo_series{job="demo_limited"})')
echo "  with 500 exposed: up{job=\"demo_limited\"}=$lim_up2, demo_series stored: $lim_n2"
[ "$lim_up" = 0 ] && [ "$lim_n" = EMPTY ] && [ "$lim_up2" = 1 ] && [ "$lim_n2" = 500 ] && [ "${hl:-0}" -ge 900 ] && [ "${hl:-0}" -le 1000 ] \
  && ok "over the limit the whole scrape was rejected (up=0, no samples queryable, not the first 1,000), though the attempt still created $hl series in the head; under the limit the target recovered" \
  || bad "sample_limit: $lim_up $lim_n $lim_up2 $lim_n2"

section "7. On disk, and three restarts"
ex "set?n=100000&gen=0"; settle 100000 4
echo "  data directory (inside the volume):"
docker exec g3-prom sh -c 'cd /prometheus && ls -1 && du -sh wal chunks_head 2>/dev/null && ls wal | head -5 && echo "WAL segments: $(ls wal | grep -c "^[0-9]")"' | sed 's/^/    /'
before=$(pq v 'count_over_time(demo_series{id="g0-7"}[30m])')
hs_before=$(pq v 'prometheus_tsdb_head_series')
echo "  before: head_series=$hs_before; samples of demo_series{id=\"g0-7\"} in the last 30 min=$before"
: > "$OUT/restart.txt"
restart_one() {  # $1 label, $2 stop command; prints ready time and the WAL replay log line
  local r line gap snap hs kept
  eval "$2" >/dev/null
  docker start g3-prom >/dev/null; r=$(pq ready 180)
  line=$(docker logs g3-prom 2>&1 | grep 'WAL replay completed' | tail -1 | grep -o 'total_replay_duration=[^ ]*')
  snap=$(docker logs g3-prom 2>&1 | grep -i 'chunk snapshot' | tail -1 | grep -o 'msg="[^"]*"' )
  sleep $(( 2 * SI ))
  hs=$(pq v 'prometheus_tsdb_head_series'); kept=$(pq v 'count_over_time(demo_series{id="g0-7"}[30m])')
  gap=$(pq samples 'up{job="demo"}[3m]' | awk 'NR>1{d=$1-p; if(d>m)m=d}{p=$1}END{printf "%.0f", m}')
  printf '  %-38s ready %5s s after docker start returned; %s; head_series %s; g0-7 samples (30 min) %s; largest gap in up{job="demo"} %s s %s\n' \
    "$1" "$r" "${line:-no replay line}" "$hs" "$kept" "$gap" "${snap}"
  echo "$1|$r|$line|$hs|$kept|$gap" >> "$OUT/restart.txt"
}
restart_one "graceful stop (SIGTERM)" "docker stop -t 60 g3-prom"
restart_one "SIGKILL" "docker kill -s KILL g3-prom"
docker stop -t 60 g3-prom >/dev/null; start_prom --enable-feature=memory-snapshot-on-shutdown; pq ready 180 >/dev/null; sleep $(( 2 * SI ))
restart_one "graceful, memory-snapshot-on-shutdown" "docker stop -t 60 g3-prom"
docker exec g3-prom ls /prometheus | tr '\n' ' ' | sed 's/^/  data directory now: /'; echo
kept_all=$(awk -F'|' -v b="$before" '$5 < b {bad=1} END{print bad ? "no" : "yes"}' "$OUT/restart.txt")
[ "$kept_all" = yes ] && ! grep -q '|TIMEOUT|' "$OUT/restart.txt" \
  && ok "all three restarts kept the data written before them (the WAL and head chunks were replayed); the only loss was the scrapes missed while it was down" \
  || bad "restarts: $(cat "$OUT/restart.txt")"

section "8. Head compaction into blocks, head truncation, cardinality"
hs0=$(pq v 'prometheus_tsdb_head_series')
docker stop -t 60 g3-prom >/dev/null
start_prom --storage.tsdb.min-block-duration=2m --storage.tsdb.max-block-duration=2m; pq ready 180 >/dev/null
echo "  restarted with 2-minute blocks (hidden test flags; the default is 2 hours) so the head, which spans more than 1.5 block ranges, compacts now"
cw=$(pq wait 'prometheus_tsdb_compactions_total' '>=' 1 120); sleep 10
nb=$(pq v 'prometheus_tsdb_blocks_loaded'); hs1=$(pq v 'prometheus_tsdb_head_series')
echo "  first compaction after $cw s; blocks loaded $nb; head_series $hs0 before, $hs1 after (live series: $(pq v 'count({job=~"demo|prometheus|pushgateway|demo_limited"})'))"
docker exec g3-prom promtool tsdb list /prometheus 2>/dev/null | head -4 | cut -c1-120 | sed 's/^/    /'
blk=$(docker exec g3-prom sh -c 'ls -d /prometheus/01* | tail -1'); echo "  one block's files: $(docker exec g3-prom ls $blk $blk/chunks | tr '\n' ' ')"
docker exec g3-prom promtool tsdb analyze --limit=3 /prometheus 2>/dev/null > "$OUT/analyze.txt"
sed -n '1,4p;/Highest cardinality labels/,/^$/p;/Highest cardinality metric names/,/^$/p' "$OUT/analyze.txt" | head -16 | sed 's/^/    /'
echo "  /api/v1/status/tsdb, top label by value count: $(px get "http://localhost:$P/api/v1/status/tsdb" | "$PY" -c 'import json,sys; d=json.load(sys.stdin)["data"]; print(d["labelValueCountByLabelName"][0], "; top metric:", d["seriesCountByMetricName"][0])' | tr -d '\015')"
grep -A1 'Highest cardinality labels' "$OUT/analyze.txt" | tail -1 | grep -q ' id$' && [ "${hs1:-0}" -lt "${hs0:-0}" ] && [ "${nb:-0}" -ge 1 ] \
  && ok "the head was cut into $nb blocks on disk; head truncation dropped series that no longer receive samples ($hs0 to $hs1); the analysis names id as the label with the most values" \
  || bad "compaction: nb=$nb hs0=$hs0 hs1=$hs1 analyze: $(grep -A1 'Highest cardinality labels' "$OUT/analyze.txt" | tail -1)"

section "9. GOMEMLIMIT from the container's memory limit"
docker rm -fv g3-prom >/dev/null 2>&1
for mode in default --no-auto-gomemlimit; do
  extra=""; [ $mode != default ] && extra=$mode
  docker run -d --name g3-gml --memory=512m -p $P:9090 $PROM --config.file=/etc/prometheus/prometheus.yml $extra >/dev/null
  pq ready 60 >/dev/null
  gml=$(px get "http://localhost:$P/metrics" | awk '$1=="go_gc_gomemlimit_bytes"{printf "%.0f", $2}')
  flag=$(px get "http://localhost:$P/api/v1/status/flags" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["data"]["auto-gomemlimit"])' | tr -d '\015')
  echo "  container limit 512 MiB, $mode: auto-gomemlimit=$flag, GOMEMLIMIT $gml bytes ($(mib $gml) MiB)"
  echo "$mode $gml" >> "$OUT/gml.txt"
  docker rm -fv g3-gml >/dev/null
done
g1=$(awk '$1=="default"{print $2}' "$OUT/gml.txt"); g2=$(awk '$1!="default"{print $2}' "$OUT/gml.txt")
[ "$g1" = 483183820 ] && [ ${#g2} -ge 18 ] \
  && ok "by default Prometheus set GOMEMLIMIT to 90% of the 512 MiB container limit; with --no-auto-gomemlimit it stayed at the Go default (no limit, $g2)" \
  || bad "gomemlimit: $g1 / $g2"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
