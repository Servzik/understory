#!/usr/bin/env bash
# G3 lab: Prometheus internals on a real Prometheus scraping a controllable exporter (exporter/main.go).
# Sections: what a series is and what a scrape adds; heap and resident memory per scraped series as
# cardinality grows; churn (new label values) filling the head while the live series count stays flat;
# staleness markers versus samples with explicit timestamps, and a target going down; Pushgateway semantics
# (pushed values outlive the job); sample_limit failing a whole scrape, the series a rejected scrape still
# creates, and metric relabelling that brings a target under the limit; the data directory and three restarts
# (graceful, SIGKILL, graceful with memory-snapshot-on-shutdown); head compaction into blocks and head
# truncation, with cardinality analysis; GOMEMLIMIT set from a container memory limit.
# Needs Docker and Python 3. Removes what it creates (KEEP=1 keeps the containers, network and volume; the
# work folder is always kept). Prometheus on localhost:9094, exporter on 18081, Pushgateway on 9095.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; PGW=prom/pushgateway:v1.11.4; EXPIMG=g3-exporter:lab
NET=g3-net; VOL=g3-data; P=9094; EXP=18081; GW=9095; SI=5
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"
if [ ! -x "$PY" ]; then for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g3-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/cfg"
LOCK="$HERE/out/g3.lock"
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
cleanup() {  # only the run that holds the lock removes anything
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  if [ "${KEEP:-0}" != 1 ]; then
    docker rm -fv g3-prom g3-exp g3-pgw g3-gml >/dev/null 2>&1; docker volume rm $VOL >/dev/null 2>&1
    docker network rm $NET >/dev/null 2>&1
  fi
  rm -f "$LOCK"; true
}
start_prom() {  # extra flags as arguments; the data volume persists across calls
  docker rm -f g3-prom >/dev/null 2>&1
  docker run -d --name g3-prom --network $NET -p $P:9090 -v $VOL:/prometheus \
    -v "$(winpath "$OUT/cfg"):/cfg:ro" $PROM --config.file=/cfg/prometheus.yml --storage.tsdb.path=/prometheus \
    --web.enable-admin-api --web.enable-lifecycle "$@" >/dev/null
}
# wait until the demo job stores exactly N series of generation G, then K more scrape intervals
settle() {
  local n=$1 g=$2 k=${3:-3} r
  if [ "$n" = 0 ]; then r=$(pq wait 'scrape_samples_scraped{job="demo"}' '<=' 20 120)
  else r=$(pq wait "count(demo_series{job=\"demo\",id=~\"g$g-.*\"})" '==' "$n" 120); fi
  [ "$r" = TIMEOUT ] && bad "timed out waiting for $n series of generation $g"
  sleep $(( k * SI ))
}

section "0. Setup: an exporter with a controllable number of series, a Pushgateway and Prometheus $PROM"
if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK")" 2>/dev/null; then bad "another run-g3.sh (pid $(cat "$LOCK")) is running"; exit 1; fi
for c in g3-prom g3-exp g3-pgw g3-gml; do
  docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }
done
docker volume inspect $VOL >/dev/null 2>&1 && { bad "volume $VOL exists (a KEEP=1 run?); remove it and run again"; exit 1; }
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; exit 1; }
echo $$ > "$LOCK"; trap cleanup EXIT
docker pull -q $PROM >/dev/null && docker pull -q $PGW >/dev/null || { bad "cannot pull images"; exit 1; }
T0=$(date +%s)
docker build -q -t $EXPIMG exporter > "$OUT/build.txt" 2>&1 || { bad "exporter build failed: $(tail -3 "$OUT/build.txt")"; exit 1; }
cid=$(docker create $EXPIMG); cg=$(docker cp $cid:/client_golang.txt - | tar -xO); docker rm $cid >/dev/null
echo "  exporter image built in $(( $(date +%s) - T0 )) s (Go, $cg, from the committed go.mod and go.sum)"
docker network create $NET >/dev/null; docker volume create $VOL >/dev/null
docker run -d --name g3-exp --network $NET -p $EXP:8080 $EXPIMG >/dev/null
docker run -d --name g3-pgw --network $NET -p $GW:9091 $PGW >/dev/null
write_cfg() {  # $1 = 1 adds the two limited jobs (section 6 onwards)
  cat > "$OUT/cfg/prometheus.yml" <<EOF
global:
  scrape_interval: ${SI}s
  scrape_timeout: ${SI}s
scrape_configs:
  - job_name: demo
    static_configs: [{targets: ["g3-exp:8080"]}]
  - job_name: pushgateway
    honor_labels: true
    static_configs: [{targets: ["g3-pgw:9091"]}]
  - job_name: prometheus
    static_configs: [{targets: ["localhost:9090"]}]
EOF
  [ "$1" = 1 ] && cat >> "$OUT/cfg/prometheus.yml" <<EOF
  - job_name: demo_limited          # the same target, with a sample limit
    sample_limit: 1000
    static_configs: [{targets: ["g3-exp:8080"]}]
  - job_name: demo_relabeled        # the same limit, with the big metric dropped by metric relabelling
    sample_limit: 1000
    static_configs: [{targets: ["g3-exp:8080"]}]
    metric_relabel_configs:
      - source_labels: [__name__]
        regex: demo_series
        action: drop
EOF
  true
}
write_cfg 0
start_prom
r=$(pq ready 60); echo "  Prometheus ready after $r s; scrape interval ${SI} s"
sleep 1; ex "set?n=1000&gen=0"; settle 1000 0 2

section "1. What a series is, and what a scrape adds"
echo "  exporter exposes 1,000 demo_series{id=...} gauges, one histogram (4 buckets + +Inf, _sum, _count) and nothing else"
echo "  one stored series: $(pq q 'demo_series{id="g0-7"}')"
echo "  series the demo job's scrape stored, by metric name:"
pq q 'sort_desc(count by (__name__) ({job="demo"}))' | sed 's/^/    /'
up=$(pq v 'up{job="demo"}'); ss=$(pq v 'scrape_samples_scraped{job="demo"}'); sd=$(pq v 'scrape_duration_seconds{job="demo"}')
sa=$(pq v 'scrape_series_added{job="demo"}'); nsc=$(pq v 'count(count by (__name__) ({job="demo",__name__=~"up|scrape_.*"}))')
echo "  up=$up  scrape_samples_scraped=$ss  scrape_series_added (last scrape)=$sa  scrape_duration_seconds=$sd; scrape series names: $nsc"
n_demo=$(pq v 'count(demo_series)')
[ "$up" = 1 ] && [ "$n_demo" = 1000 ] && [ "$ss" = 1007 ] && [ "$nsc" = 5 ] && pq q 'demo_series{id="g0-7"}' | grep -q 'instance="g3-exp:8080"' && pq q 'demo_series{id="g0-7"}' | grep -q 'job="demo"' \
  && ok "each unique metric name plus label set is one series (1,000 demo_series, 7 histogram series, 1,007 samples a scrape); Prometheus added job and instance labels and 5 scrape series of its own" \
  || bad "series identity: up=$up count=$n_demo samples=$ss scrape-series=$nsc"

section "2. Memory per scraped series as cardinality grows (after two forced GCs)"
printf '  %-10s %-14s %-12s %-12s %-12s %s\n' "series" "head_series" "heap_MiB" "rss_MiB" "head_chunks" "scrape_s"
: > "$OUT/mem.txt"
for n in 0 25000 50000 100000 200000; do
  ex "set?n=$n&gen=0"; settle $n 0 4
  read heap rss hs hc <<< "$(pq mem)"
  sd=$(pq v 'scrape_duration_seconds{job="demo"}')
  echo "$n $hs $heap $rss $hc" >> "$OUT/mem.txt"
  printf '  %-10s %-14s %-12.1f %-12.1f %-12s %.3f\n' $n $hs $(mib $heap) $(mib $rss) $hc $sd
done
read slope r2 rslope rr2 <<< "$("$PY" - "$(winpath "$OUT/mem.txt")" <<'EOF'
import sys
rows = [list(map(float, l.split())) for l in open(sys.argv[1]) if l.strip()]
def fit(xs, ys):
    n = len(xs); mx = sum(xs) / n; my = sum(ys) / n
    sxy = sum((x - mx) * (y - my) for x, y in zip(xs, ys)); sxx = sum((x - mx) ** 2 for x in xs)
    b = sxy / sxx; a = my - b * mx
    ss_res = sum((y - (a + b * x)) ** 2 for x, y in zip(xs, ys)); ss_tot = sum((y - my) ** 2 for y in ys)
    return b, 1 - ss_res / ss_tot
xs = [r[1] for r in rows]
b, r2 = fit(xs, [r[2] for r in rows]); rb, rr2 = fit(xs, [r[3] for r in rows])
print("%.0f %.3f %.0f %.3f" % (b, r2, rb, rr2))
EOF
)"
echo "  least-squares slope: heap $slope bytes per head series (R^2 $r2); resident memory $rslope bytes per head series (R^2 $rr2)"
echo "  (heap includes the head and the scrape cache for the target; each series holds a few samples of an unchanging value in one open chunk)"
[ "${slope:-0}" -gt 0 ] 2>/dev/null && awk "BEGIN{exit !($r2 > 0.9)}" \
  && ok "heap grew linearly with head series: about $slope bytes per series (R^2 $r2), resident memory about $rslope; 200,000 series cost $(awk -v s=$slope 'BEGIN{printf "%.0f", s*200000/1048576}') MiB of heap before any long history" \
  || bad "heap per series: slope=$slope r2=$r2"

section "3. Churn: new label values every few scrapes, the same number of live series"
TCH=$(date +%s); ex "set?n=20000&gen=1"; settle 20000 1 3
printf '  %-6s %-22s %-14s %-24s %s\n' "gen" "live count(demo_series)" "head_series" "series created (total)" "heap_MiB"
for g in 1 2 3 4 5; do
  [ $g -gt 1 ] && { ex "set?n=20000&gen=$g"; settle 20000 $g 2; }
  read heap rss hs hc <<< "$(pq mem)"
  live=$(pq v 'count(demo_series)'); created=$(pq v 'prometheus_tsdb_head_series_created_total')
  printf '  %-6s %-22s %-14s %-24s %.1f\n' $g $live $hs $created $(mib $heap)
  echo "$g $live $hs" >> "$OUT/churn.txt"
done
echo "  series created during the churn, by job and metric name (from /api/v1/series over the churn period):"
px get "http://localhost:$P/api/v1/series?match%5B%5D=%7Bjob%3D~%22.%2B%22%7D&start=$TCH" | "$PY" -c '
import json, sys, collections
d = json.load(sys.stdin)["data"]; c = collections.Counter((x.get("job"), x["__name__"]) for x in d)
for (j, n), k in c.most_common(3): print("    %7d  job=%s  %s" % (k, j, n))' | tr -d '\015'
read l1 h1 <<< "$(awk '$1==1{print $2, $3}' "$OUT/churn.txt")"; read l5 h5 <<< "$(awk '$1==5{print $2, $3}' "$OUT/churn.txt")"
[ "$l1" = 20000 ] && [ "$l5" = 20000 ] && [ $(( h5 - h1 )) -ge 79000 ] && [ $(( h5 - h1 )) -le 81000 ] \
  && ok "four changes of label values left 20,000 live series but added $(( h5 - h1 )) head series (20,000 per change): old series stay in the head (and in memory) after they go stale, until head compaction" \
  || bad "churn: live $l1/$l5 head $h1/$h5"

section "4. Staleness: a series that disappears, an explicit timestamp, a target that goes down"
tsms=$(px get "http://localhost:$EXP/flag?on=1" | sed -n 's/.*ts=\([0-9]*\).*/\1/p')
pq wait 'demo_flag' '==' 1 60 >/dev/null; sleep $SI
f_on=$(pq v demo_flag); t_on=$(pq v demo_ts_gauge)
echo "  while exposed: demo_flag=$f_on demo_ts_gauge=$t_on (exposed with timestamp $tsms)"
ex "flag?on=0"; toff=$(date +%s)
gone=$(pq wait 'demo_flag' empty 0 60)
sleep 10
ts_after=$(pq v demo_ts_gauge); flag_after=$(pq v demo_flag)
ts_s=$(( tsms / 1000 ))
at299=$(pq v demo_ts_gauge $(( ts_s + 299 ))); at301=$(pq v demo_ts_gauge $(( ts_s + 301 )))
echo "  after the exporter stopped exposing both: demo_flag gone from instant queries after $gone s (scrape interval $SI s)"
echo "  $(( $(date +%s) - toff )) s after: demo_flag=$flag_after, demo_ts_gauge=$ts_after"
echo "  demo_ts_gauge evaluated at its timestamp + 299 s: $at299; at + 301 s: $at301 (instant queries at a future time over the stored data; lookback delta 5m)"
docker stop -t 2 g3-exp >/dev/null
upgone=$(pq wait 'up{job="demo"}' '==' 0 60); sgone=$(pq v 'count(demo_series{job="demo"})')
echo "  exporter container stopped: up{job=\"demo\"} became 0 after $upgone s, and at that moment count(demo_series{job=\"demo\"}) returned $sgone"
docker start g3-exp >/dev/null; sleep 1; ex "set?n=20000&gen=5"; settle 20000 5 1
[ "$f_on" = 1 ] && [ "$t_on" = 1 ] && [ "$gone" != TIMEOUT ] && [ "$flag_after" = EMPTY ] && [ "$ts_after" = 1 ] && [ "$at299" = 1 ] && [ "$at301" = EMPTY ] && [ "$sgone" = EMPTY ] \
  && ok "a series missing from a scrape got a staleness marker and vanished within $gone s; the explicitly timestamped one got none and stayed visible for the 5-minute lookback; a failed scrape marked every series of the target stale" \
  || bad "staleness: on=$f_on/$t_on gone=$gone flag_after=$flag_after ts_after=$ts_after 299=$at299 301=$at301 sgone=$sgone"

section "5. Pushgateway: pushed values outlive the job that pushed them"
now=$(date +%s)
r=$(px put "http://localhost:$GW/metrics/job/nightly" "batch_last_success_timestamp_seconds $now
")
echo "  a batch job pushed batch_last_success_timestamp_seconds=$now (HTTP ${r%% *}) and exited"
sleep $(( 2 * SI )); v1=$(pq v 'batch_last_success_timestamp_seconds{job="nightly"}')
sleep 30; v2=$(pq v 'batch_last_success_timestamp_seconds{job="nightly"}')
pt=$(pq v 'push_time_seconds{job="nightly"}'); age=$(pq v 'time() - batch_last_success_timestamp_seconds{job="nightly"}')
echo "  just after: $v1; 30 s later: $v2 (push_time_seconds=$pt, age by query $age s); up{job=\"pushgateway\"}=$(pq v 'up{job="pushgateway"}')"
echo "  labels as stored (honor_labels: true keeps the pushed job label): $(pq q 'batch_last_success_timestamp_seconds')"
px delete "http://localhost:$GW/metrics/job/nightly" >/dev/null
dg=$(pq wait 'batch_last_success_timestamp_seconds{job="nightly"}' empty 0 60)
echo "  after DELETE of the group on the Pushgateway: gone from queries after $dg s"
[ "$v1" = "$now" ] && [ "$v2" = "$now" ] && [ "$dg" != TIMEOUT ] \
  && ok "the pushed series kept its value with up=1 long after the job ended (only its age shows it is old); it went stale only when the group was deleted and the gateway stopped exposing it" \
  || bad "pushgateway: v1=$v1 v2=$v2 dg=$dg"

section "6. sample_limit: one scrape over the limit fails as a whole; metric relabelling brings it under"
write_cfg 1; rl=$(px post "http://localhost:$P/-/reload"); echo "  configuration reloaded (HTTP ${rl%% *}) with two jobs on the same target, both with sample_limit 1000; demo_relabeled drops demo_series in metric_relabel_configs"
pq wait 'up{job="demo_limited"}' '==' 0 60 >/dev/null; pq wait 'up{job="demo_relabeled"}' '==' 1 60 >/dev/null; sleep $(( 2 * SI ))
ex0=$(pq v 'sum(prometheus_target_scrapes_exceeded_sample_limit_total)')
hs_a=$(pq v 'prometheus_tsdb_head_series'); ex "set?n=20000&gen=6"; settle 20000 6 3
hs_b=$(pq v 'prometheus_tsdb_head_series')
lim_up=$(pq v 'up{job="demo_limited"}'); lim_n=$(pq v 'count(demo_series{job="demo_limited"})')
ex1=$(pq v 'sum(prometheus_target_scrapes_exceeded_sample_limit_total)')
lasterr=$(px get "http://localhost:$P/api/v1/targets" | "$PY" -c 'import json,sys; d=json.load(sys.stdin); print([t["lastError"] for t in d["data"]["activeTargets"] if t["labels"]["job"]=="demo_limited"][0])' | tr -d '\015')
echo "  20,000 demo_series exposed: up{job=\"demo_limited\"}=$lim_up, its demo_series queryable: $lim_n; last error: $lasterr"
echo "  prometheus_target_scrapes_exceeded_sample_limit_total rose from $ex0 to $ex1 over about $(( 4 * SI )) s of scrapes"
hl=$(( hs_b - hs_a - 20000 ))
echo "  yet head series grew by $(( hs_b - hs_a )) when 20,000 new label values appeared: 20,000 for the demo job and $hl more, created by the rejected demo_limited scrapes before they hit the limit (1,000 minus the 7 histogram samples exposed first)"
rel_up=$(pq v 'up{job="demo_relabeled"}'); rel_ss=$(pq v 'scrape_samples_scraped{job="demo_relabeled"}'); rel_post=$(pq v 'scrape_samples_post_metric_relabeling{job="demo_relabeled"}')
echo "  demo_relabeled: up=$rel_up, scrape_samples_scraped=$rel_ss, scrape_samples_post_metric_relabeling=$rel_post: the limit applies after metric relabelling"
ex "set?n=500&gen=6"; pq wait 'up{job="demo_limited"}' '==' 1 60 >/dev/null; sleep $SI
lim_up2=$(pq v 'up{job="demo_limited"}'); lim_n2=$(pq v 'count(demo_series{job="demo_limited"})')
echo "  with 500 exposed: up{job=\"demo_limited\"}=$lim_up2, demo_series stored: $lim_n2"
[ "$lim_up" = 0 ] && [ "$lim_n" = EMPTY ] && [ "$lim_up2" = 1 ] && [ "$lim_n2" = 500 ] && [ "${hl:-0}" -ge 900 ] && [ "${hl:-0}" -le 1000 ] \
  && [ "$rel_up" = 1 ] && [ "${rel_post:-99999}" -le 1000 ] && [ "${rel_ss:-0}" -gt 1000 ] && awk -v a="$ex0" -v b="$ex1" 'BEGIN{exit !(b > a)}' \
  && ok "over the limit the whole scrape was rejected (up=0, no samples queryable, not the first 1,000), though each attempt with new label values still created $hl series in the head; dropping the big metric in metric_relabel_configs kept the same target under the same limit; under the limit the target recovered" \
  || bad "sample_limit: $lim_up $lim_n $lim_up2 $lim_n2 hl=$hl rel=$rel_up/$rel_ss/$rel_post ex=$ex0/$ex1"

section "7. On disk, and three restarts"
ex "set?n=100000&gen=0"; settle 100000 0 4
echo "  data directory (inside the volume):"
docker exec g3-prom sh -c 'cd /prometheus && ls -1 && du -sh wal chunks_head 2>/dev/null && echo "WAL segments: $(ls wal | grep -c "^[0-9]")"' | sed 's/^/    /'
echo "  before: head_series=$(pq v 'prometheus_tsdb_head_series')"
: > "$OUT/restart.txt"
restart_one() {  # $1 label, $2 stop command
  local tq b a r line gap snap hs t1 t2 stopd
  tq=$(date +%s); sleep 1
  b=$(pq v 'count_over_time(demo_series{job="demo",id="g0-7"}[30m])' $tq)
  t1=$(date +%s%N 2>/dev/null); eval "$2" >/dev/null; t2=$(date +%s%N 2>/dev/null)
  stopd=$(awk -v a="$t1" -v b="$t2" 'BEGIN{printf "%.1f", (b-a)/1e9}')
  docker start g3-prom >/dev/null; r=$(pq ready 180)
  line=$(docker logs g3-prom 2>&1 | grep 'WAL replay completed' | tail -1 | grep -o 'total_replay_duration=[^ ]*')
  snap=$(docker logs g3-prom 2>&1 | grep -i 'chunk snapshot' | tail -1 | grep -o 'msg="[^"]*"' )
  sleep $(( 2 * SI ))
  hs=$(pq v 'prometheus_tsdb_head_series'); a=$(pq v 'count_over_time(demo_series{job="demo",id="g0-7"}[30m])' $tq)
  gap=$(pq samples 'up{job="demo"}[3m]' | awk 'NR>1{d=$1-p; if(d>m)m=d}{p=$1}END{printf "%.0f", m}')
  printf '  %-38s stop took %s s; ready %5s s after docker start returned; %s; head_series %s; samples of one series up to the stop: %s before, %s after; largest gap in up{job="demo"} %s s %s\n' \
    "$1" "$stopd" "$r" "${line:-no replay line}" "$hs" "$b" "$a" "$gap" "${snap}"
  echo "$1|$r|$line|$hs|$b|$a|$gap" >> "$OUT/restart.txt"
}
restart_one "graceful stop (SIGTERM)" "docker stop -t 60 g3-prom"
restart_one "SIGKILL" "docker kill -s KILL g3-prom"
docker stop -t 60 g3-prom >/dev/null; start_prom --enable-feature=memory-snapshot-on-shutdown; pq ready 180 >/dev/null; sleep $(( 2 * SI ))
restart_one "graceful, memory-snapshot-on-shutdown" "docker stop -t 60 g3-prom"
docker exec g3-prom ls /prometheus | tr '\n' ' ' | sed 's/^/  data directory now: /'; echo
kept_all=$(awk -F'|' '$5 != $6 || $5 == "EMPTY" {bad=1} END{print bad ? "no" : "yes"}' "$OUT/restart.txt")
[ "$kept_all" = yes ] && ! grep -q '|TIMEOUT|' "$OUT/restart.txt" \
  && ok "all three restarts kept every sample written up to the stop (the same count before and after, queried at the stop time): the WAL and head chunks were replayed; only scrapes missed while down were lost" \
  || bad "restarts: $(cat "$OUT/restart.txt")"

section "8. Head compaction into blocks, head truncation, cardinality"
hs0=$(pq v 'prometheus_tsdb_head_series')
docker stop -t 60 g3-prom >/dev/null
start_prom --storage.tsdb.min-block-duration=2m --storage.tsdb.max-block-duration=2m; pq ready 180 >/dev/null
echo "  restarted with hidden test flags min = max block duration 2m (default 2h; with min = max, no larger blocks are made), so the head, which spans more than 1.5 block ranges, compacts now"
cw=$(pq wait 'prometheus_tsdb_compactions_total' '>=' 1 120); sleep 10
nb=$(pq v 'prometheus_tsdb_blocks_loaded'); hs1=$(pq v 'prometheus_tsdb_head_series'); live=$(pq v 'count({job=~".+"})')
echo "  first compaction after $cw s; blocks loaded $nb; head_series $hs0 before, $hs1 after; live series $live, so $(( hs1 - live )) non-live series remain (samples inside the remaining head range)"
docker exec g3-prom promtool tsdb list /prometheus 2>/dev/null | head -4 | cut -c1-120 | sed 's/^/    /'
blk=$(docker exec g3-prom sh -c 'ls -d /prometheus/01* | tail -1'); echo "  one block's files: $(docker exec g3-prom ls $blk $blk/chunks | tr '\n' ' ')"
docker exec g3-prom promtool tsdb analyze --limit=3 /prometheus 2>/dev/null > "$OUT/analyze.txt"
sed -n '1,4p;/Highest cardinality labels/,/^$/p;/Highest cardinality metric names/,/^$/p' "$OUT/analyze.txt" | head -16 | sed 's/^/    /'
echo "  /api/v1/status/tsdb (head), top label by value count: $(px get "http://localhost:$P/api/v1/status/tsdb" | "$PY" -c 'import json,sys; d=json.load(sys.stdin)["data"]; print(d["labelValueCountByLabelName"][0], "; top metric:", d["seriesCountByMetricName"][0])' | tr -d '\015')"
grep -A1 'Highest cardinality labels' "$OUT/analyze.txt" | tail -1 | grep -q ' id$' && [ "${hs1:-0}" -lt "${hs0:-0}" ] && [ "${nb:-0}" -ge 1 ] \
  && ok "the head was cut into $nb blocks on disk; head truncation dropped series with no samples left in the head ($hs0 to $hs1); the analysis names id as the label with the most values" \
  || bad "compaction: nb=$nb hs0=$hs0 hs1=$hs1 analyze: $(grep -A1 'Highest cardinality labels' "$OUT/analyze.txt" | tail -1)"

section "9. GOMEMLIMIT from the container's memory limit"
docker rm -fv g3-prom >/dev/null 2>&1
: > "$OUT/gml.txt"
for mode in default --no-auto-gomemlimit; do
  extra=""; [ $mode != default ] && extra=$mode
  docker run -d --name g3-gml --memory=512m -p $P:9090 $PROM --config.file=/etc/prometheus/prometheus.yml $extra >/dev/null
  pq ready 60 >/dev/null
  gml=$(px get "http://localhost:$P/metrics" | awk '$1=="go_gc_gomemlimit_bytes"{print $2}')
  flag=$(px get "http://localhost:$P/api/v1/status/flags" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["data"]["auto-gomemlimit"])' | tr -d '\015')
  echo "  container limit 512 MiB, $mode: auto-gomemlimit=$flag, go_gc_gomemlimit_bytes $gml"
  echo "$mode $gml" >> "$OUT/gml.txt"
  docker rm -fv g3-gml >/dev/null
done
g1=$(awk '$1=="default"{printf "%.0f", $2}' "$OUT/gml.txt"); g2=$(awk '$1!="default"{print $2}' "$OUT/gml.txt")
[ "$g1" = 483183820 ] && echo "$g2" | grep -q 'e+18' \
  && ok "by default Prometheus set GOMEMLIMIT to 483,183,820 bytes, 90% of the 512 MiB container limit; with --no-auto-gomemlimit it stayed at Go's default, effectively no limit ($g2)" \
  || bad "gomemlimit: $g1 / $g2"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
