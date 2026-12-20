#!/usr/bin/env bash
# G4 lab: PromQL behaviour measured on a real Prometheus. Two hours of hand-built counters, gauges and classic
# histograms (exact values, one sample every 15 s unless noted) are backfilled into a TSDB, then queried at
# chosen evaluation times: rate, irate and increase (extrapolation, left-open ranges, too few samples), counter
# resets and why rate comes before sum, a spike that irate shows and a coarse graph step hides, vector
# matching (label mismatch, ignoring, group_left, an info-metric join and its duplicate-series failure),
# 0/0 in a ratio, and how histogram quantiles mislead (interpolation, averaging quantiles, dropping le).
# A second Prometheus scrapes the G3 exporter with native histograms on and compares classic and native
# quantiles with the exact values. Needs Docker and Python 3. Removes what it creates (KEEP=1 keeps them).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; EXPIMG=g3-exporter:lab; NET=g4-net
PB=9096; PL=9097; EXP=18082
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"
if [ ! -x "$PY" ]; then for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
LOCK="$HERE/out/g4.lock"
OUT="$HERE/out/g4-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/cfg"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PQ="$(winpath "$HERE/promq.py")"
pb() { "$PY" "$PQ" "$PB" "$@" | tr -d '\015'; }
pl() { "$PY" "$PQ" "$PL" "$@" | tr -d '\015'; }
px() { "$PY" "$PQ" - "$@" | tr -d '\015'; }
# show EXPR at time T: prints "  expr  ->  result" (several result lines indented)
show() { local t=$1 e=$2 r; r=$(pb q "$e" "$t"); printf '  %s\n      -> %s\n' "$e" "$(echo "$r" | sed '2,$s/^/         /')"; echo "$r" | grep -v '^NOTE: ' > "$OUT/last.txt"; echo "$r" | grep '^NOTE: ' > "$OUT/notes.txt"; true; }
cleanup() {  # only the run that holds the lock removes anything
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  [ "${KEEP:-0}" != 1 ] && { docker rm -fv g4-prom g4-live g4-exp >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; }
  rm -f "$LOCK"; true
}

section "0. Setup: two hours of exact synthetic data, backfilled"
if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK")" 2>/dev/null; then bad "another run-g4.sh (pid $(cat "$LOCK")) is running"; exit 1; fi
docker image inspect $EXPIMG >/dev/null 2>&1 || { bad "exporter image $EXPIMG missing; run run-g3.sh first"; exit 1; }
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; exit 1; }
for c in g4-prom g4-live g4-exp; do
  docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }
done
docker pull -q $PROM >/dev/null || { bad "cannot pull $PROM"; exit 1; }
echo $$ > "$LOCK"; trap cleanup EXIT
END=$(( $(date +%s) / 3600 * 3600 )); T0=$(( END - 3 * 3600 ))
cat > "$OUT/gen.py" <<'EOF'
import sys
f, T0 = sys.argv[1], int(sys.argv[2])
N = 480                                    # 2 hours of 15-second samples, t = T0 + 15 i
fam = {}                                   # family -> (type, {series: [(t, v)]})
def add(family, typ, series, t, v):
    fam.setdefault(family, (typ, {}))[1].setdefault(series, []).append((t, v))
for i in range(N + 1):
    t = T0 + 15 * i
    add("steady", "counter", "steady_total", t, i)                               # +1 every 15 s
    add("slow", "counter", "slow_total", t, (15 * i) // 60)                      # +1 every 60 s
    add("reset", "counter", 'reset_total{instance="a"}', t, 10 * i if i < 240 else 10 * (i - 240))  # restarts at T0+3600
    add("reset", "counter", 'reset_total{instance="b"}', t, 10 * i)
    add("spiky", "counter", "spiky_total", t, i + (300 if 15 * i >= 5400 else 0))  # +300 in the 15 s before T0+5400
    add("http_requests", "counter", 'http_requests_total{job="api",instance="i1"}', t, 100 * i)
    add("http_errors", "counter", 'http_errors_total{job="api",instance="i1",code="500"}', t, 2 * i)
    add("http_errors", "counter", 'http_errors_total{job="api",instance="i1",code="503"}', t, 1 * i)
    add("build_info", "gauge", 'build_info{instance="i1",version="1.2.3"}', t, 1)
    if 15 * i >= 6000:                                                           # a second version appears
        add("build_info", "gauge", 'build_info{instance="i1",version="1.2.4"}', t, 1)
    add("idle_requests", "counter", "idle_requests_total", t, 500)               # no traffic
    add("idle_errors", "counter", "idle_errors_total", t, 0)
    # classic histogram: i1 250 requests per 15 s at 50 ms, i2 25 per 15 s at 900 ms
    for inst, n, v in (("i1", 250, 0.05), ("i2", 25, 0.9)):
        c = n * i
        for le in ("0.1", "0.25", "0.5", "1", "+Inf"):
            add("lat_seconds", "histogram", 'lat_seconds_bucket{instance="%s",le="%s"}' % (inst, le), t, c if float(le) >= v else 0)
        add("lat_seconds", "histogram", 'lat_seconds_count{instance="%s"}' % inst, t, c)
        add("lat_seconds", "histogram", 'lat_seconds_sum{instance="%s"}' % inst, t, round(c * v, 3))
for k in range(0, N // 4 + 1):                                                   # scraped every 60 s
    add("sparse", "counter", "sparse_total", T0 + 60 * k, 60 * k)
out = []
for family, (typ, series) in fam.items():
    out.append("# TYPE %s %s" % (family, typ))
    for s, pts in series.items():
        out += ["%s %s %d" % (s, v, t) for t, v in pts]
open(f, "w", newline="\n").write("\n".join(out) + "\n# EOF\n")
print(sum(len(p) for _, s in fam.values() for p in s.values()))
EOF
ns=$("$PY" "$(winpath "$OUT/gen.py")" "$(winpath "$OUT/data.om")" $T0 | tr -d '\015')
docker run --rm --user "$(id -u):$(id -g)" -v "$(winpath "$OUT"):/w" --entrypoint promtool $PROM tsdb create-blocks-from openmetrics /w/data.om /w/tsdb > "$OUT/backfill.txt" 2>&1 \
  || { bad "backfill failed: $(tail -3 "$OUT/backfill.txt")"; exit 1; }
docker run -d --name g4-prom -p $PB:9090 --user "$(id -u):$(id -g)" -v "$(winpath "$OUT"):/w" $PROM --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/w/tsdb >/dev/null
pb ready 60 >/dev/null
echo "  $ns samples backfilled; data from T0 to T0+7200 s; T0 = $T0 ($(date -u -d @$T0 +%H:%M 2>/dev/null) UTC); every query below is an instant query at the time shown"

section "1. rate, irate and increase on a counter that grows by 1 every 15 s"
E=$(( T0 + 3000 ))
echo "  at T0+3000 (a sample lands exactly on the evaluation time):"
for e in 'count_over_time(steady_total[1m])' 'rate(steady_total[1m])' 'irate(steady_total[1m])' 'increase(steady_total[1m])' 'rate(steady_total[5m])' 'increase(steady_total[5m])'; do show $E "$e"; done
c1=$(pb v 'count_over_time(steady_total[1m])' $E); i1=$(pb v 'increase(steady_total[1m])' $E)
echo "  a counter that grows by 1 every 60 s, sampled every 15 s: increase(slow_total[1m]) at T0+3000, +15, +30, +45 s:"
sl=""; for d in 0 15 30 45; do sl="$sl $(pb v 'increase(slow_total[1m])' $(( E + d )))"; done; echo "     $sl"
echo "  the same with the anchored modifier (Prometheus 3.x: no extrapolation; uses the last sample before the range):"
sa=""; for d in 0 15 30 45; do sa="$sa $(pb v 'increase(slow_total[1m] anchored)' $(( E + d )))"; done; echo "     $sa"
echo "  a counter sampled every 60 s, at T0+3000:"
show $E 'rate(sparse_total[1m])'; r1=$(cat "$OUT/last.txt")
show $E 'rate(sparse_total[2m])'; r2=$(cat "$OUT/last.txt")
echo "$sl" | grep -q '1.333' && echo "$sl" | grep -qw '0' && ! echo "$sa" | grep -q '\.' && [ "$c1" = 4 ] && [ "$r1" = EMPTY ] && [ "$r2" != EMPTY ] \
  && ok "the 1-minute range held 4 samples, not 5 (ranges are left-open in Prometheus 3); increase() extrapolates, so an integer counter gave $(echo $sl | tr ' ' '\n' | sort -u | tr '\n' ' ')over 1 minute, and anchored gave whole numbers ($(echo $sa)); rate over a range holding one sample returned nothing" \
  || bad "rate basics: count=$c1 increase=$i1 slow=$sl r1=$r1 r2=$r2"

section "2. Counter resets: rate before sum"
E=$(( T0 + 3600 + 120 ))
echo "  reset_total{instance=\"a\"} restarted from 0 at T0+3600; both instances grow 10 per 15 s; at T0+3720:"
show $E 'resets(reset_total[5m])'
show $E 'sum(rate(reset_total[5m]))'; good=$(pb v 'sum(rate(reset_total[5m]))' $E)
show $E 'rate(sum(reset_total)[5m:15s])'; badv=$(pb v 'rate(sum(reset_total)[5m:15s])' $E)
awk -v g="$good" -v b="$badv" 'BEGIN{exit !(g > 1.25 && g < 1.34 && (b - g > 1 || g - b > 1))}' \
  && ok "rate per series then sum gave $good per second, close to the true 1.333 (the 10 requests between the last sample before the restart and the restart were not counted); summing first hid the reset inside the sum, which rate then read as a reset of the sum: $badv" \
  || bad "resets: good=$good bad=$badv"

section "3. A spike: irate, rate and a coarse graph step"
echo "  spiky_total grows 1 per 15 s, plus 300 in the 15 s before T0+5400"
for d in 0 15; do show $(( T0 + 5400 + d )) "irate(spiky_total[1m])"; done
show $(( T0 + 5415 )) 'rate(spiky_total[5m])'
rq() { px get "http://localhost:$PB/api/v1/query_range?query=$1&start=$2&end=$3&step=$4" | "$PY" -c 'import json,sys; d=json.load(sys.stdin)["data"]["result"]; v=[float(x) for _, x in d[0]["values"]] if d else []; print(("%.3f" % max(v)) if v else "EMPTY", ("%.3f" % min(v)) if v else "EMPTY")' | tr -d '\015' | cut -d" " -f${5:-1}; }
mx60=$(rq 'irate(spiky_total%5B1m%5D)' $(( T0 + 5355 )) $(( T0 + 5895 )) 60)
mx15=$(rq 'irate(spiky_total%5B1m%5D)' $(( T0 + 5355 )) $(( T0 + 5895 )) 15)
sub=$(pb v 'max_over_time(irate(spiky_total[1m])[10m:15s])' $(( T0 + 5895 )))
echo "  range query of irate(spiky_total[1m]) from T0+5355 to T0+5895: max with step 60 s $mx60; with step 15 s $mx15"
echo "  max_over_time(irate(spiky_total[1m])[10m:15s]) at T0+5895: $sub"
rmax=$(rq 'rate(spiky_total%5B5m%5D)' $(( T0 + 5415 )) $(( T0 + 5655 )) 60 1); rmin=$(rq 'rate(spiky_total%5B5m%5D)' $(( T0 + 5415 )) $(( T0 + 5655 )) 60 2)
echo "  range query of rate(spiky_total[5m]) from T0+5415 to T0+5655, step 60 s (every step within 5 minutes after the spike): min $rmin, max $rmax"
awk -v a="$mx60" -v b="$mx15" -v s="$sub" -v r="$rmin" 'BEGIN{exit !(a < 1 && b > 19 && s > 19 && r > 0.9)}' \
  && ok "irate showed the spike for one sample only; a graph with a 60 s step never evaluated that moment (max $mx60), a 15 s step or a 15 s subquery caught it ($mx15); rate over 5 minutes stayed at $rmin or more at every 60 s step after it" \
  || bad "spike: mx60=$mx60 mx15=$mx15 sub=$sub"

section "4. Vector matching"
E=$(( T0 + 3000 ))
show $E 'rate(http_errors_total[5m]) / rate(http_requests_total[5m])'; m1=$(cat "$OUT/last.txt")
show $E 'rate(http_errors_total{code="500"}[5m]) / ignoring(code) rate(http_requests_total[5m])'
show $E 'rate(http_errors_total[5m]) / ignoring(code) rate(http_requests_total[5m])'; m3=$(cat "$OUT/last.txt")
show $E 'rate(http_errors_total[5m]) / ignoring(code) group_left rate(http_requests_total[5m])'; m4=$(cat "$OUT/last.txt")
show $E 'sum by (job, instance) (rate(http_errors_total[5m])) / sum by (job, instance) (rate(http_requests_total[5m]))'
show $E 'rate(http_requests_total[5m]) * on (instance) group_left (version) build_info'; m6=$(cat "$OUT/last.txt")
echo "  at T0+6600, while build_info has two versions for i1:"
show $(( T0 + 6600 )) 'rate(http_requests_total[5m]) * on (instance) group_left (version) build_info'; m7=$(cat "$OUT/last.txt")
show $(( T0 + 6600 )) 'rate(http_requests_total[5m]) * on (instance) group_left (version) topk by (instance) (1, build_info)'; m8=$(cat "$OUT/last.txt")
[ "$m1" = EMPTY ] && echo "$m3" | grep -q '^ERROR' && [ $(echo "$m4" | wc -l) = 2 ] && echo "$m6" | grep -q 'version="1.2.3"' && echo "$m7" | grep -q '^ERROR' && [ $(echo "$m8" | grep -c version=) = 1 ] \
  && ok "labels must match exactly: the plain ratio returned nothing; ignoring(code) with two error codes was refused until group_left; the info join copied version, failed outright when two versions overlapped for one instance, and worked again with topk by (instance) (1, ...)" \
  || bad "matching: m1=$m1 m3=$m3 m7=$m7"

section "5. A ratio with no traffic"
E=$(( T0 + 3000 ))
show $E 'rate(idle_errors_total[5m]) / rate(idle_requests_total[5m])'; n1=$(cat "$OUT/last.txt")
show $E '(rate(idle_errors_total[5m]) / rate(idle_requests_total[5m])) > 0.0144'; n2=$(cat "$OUT/last.txt")
show $E '(rate(idle_errors_total[5m]) / rate(idle_requests_total[5m])) > 0.0144 or (rate(idle_errors_total[5m]) / rate(idle_requests_total[5m])) != (rate(idle_errors_total[5m]) / rate(idle_requests_total[5m]))'; n3=$(cat "$OUT/last.txt")
echo "$n1" | grep -q 'NaN' && [ "$n2" = EMPTY ] && echo "$n3" | grep -q NaN \
  && ok "0/0 gave NaN, and NaN > threshold is false, so an error-ratio alert is silent when traffic stops; x != x selects NaN if you need to see it" \
  || bad "NaN: $n1 / $n2 / $n3"

section "6. Classic histogram quantiles (exact data: i1 250 requests at 50 ms, i2 25 at 900 ms, per 15 s)"
E=$(( T0 + 3000 ))
echo "  truth: 275 requests per 15 s, 90% of them = the first 247.5, all from i1 at 0.050 s; true p90 0.050 s"
show $E 'histogram_quantile(0.9, sum by (le) (rate(lat_seconds_bucket[5m])))'; h1=$(pb v 'histogram_quantile(0.9, sum by (le) (rate(lat_seconds_bucket[5m])))' $E)
show $E 'histogram_quantile(0.9, sum by (instance, le) (rate(lat_seconds_bucket[5m])))'
show $E 'avg(histogram_quantile(0.9, sum by (instance, le) (rate(lat_seconds_bucket[5m]))))'; h3=$(pb v 'avg(histogram_quantile(0.9, sum by (instance, le) (rate(lat_seconds_bucket[5m]))))' $E)
show $E 'histogram_quantile(0.9, sum(rate(lat_seconds_bucket[5m])))'; h4=$(cat "$OUT/last.txt"); h4n=$(cat "$OUT/notes.txt")
show $E 'sum(rate(lat_seconds_sum[5m])) / sum(rate(lat_seconds_count[5m]))'
awk -v a="$h1" -v b="$h3" 'BEGIN{exit !(a > 0.09 && a <= 0.1 && b > 0.5)}' && [ "$h4" = EMPTY ] && echo "$h4n" | grep -q 'le' \
  && ok "interpolation put the global p90 at $h1 s for a true 0.050 s; averaging per-instance p90s gave $h3 s, meaningless; summing away le left histogram_quantile nothing to work with (an empty result with only a warning)" \
  || bad "classic quantiles: h1=$h1 h3=$h3 h4=$h4"

section "7. Native versus classic histograms on a live scrape"
docker network create $NET >/dev/null
docker run -d --pull=never --name g4-exp --network $NET -p $EXP:8080 $EXPIMG >/dev/null || { bad "cannot start the exporter"; exit 1; }
cat > "$OUT/cfg/prometheus.yml" <<EOF
global:
  scrape_interval: 5s
scrape_configs:
  - job_name: demo
    scrape_native_histograms: true
    always_scrape_classic_histograms: true
    static_configs: [{targets: ["g4-exp:8080"]}]
EOF
docker run -d --name g4-live --network $NET -p $PL:9090 -v "$(winpath "$OUT/cfg"):/cfg:ro" $PROM --config.file=/cfg/prometheus.yml >/dev/null
pl ready 60 >/dev/null; sleep 1
px get "http://localhost:$EXP/observe?n=100000&seed=7" >/dev/null
truth=$(px get "http://localhost:$EXP/truth"); echo "  exact, from the 100,000 observed values: $truth"
pl wait 'histogram_count(demo_latency_seconds)' '>=' 100000 60 >/dev/null; sleep 6
echo "  stored: $(pl q 'demo_latency_seconds')"
echo "  classic series for the same histogram: $(pl q 'count(demo_latency_seconds_bucket)')"
read nbk wr <<< "$(pl nhb 'demo_latency_seconds')"
echo "  native buckets populated: $nbk; median bucket upper/lower bound ratio $wr (each bucket about $(awk -v r=$wr 'BEGIN{printf "%.1f", (r-1)*100}')% wider than the one below)"
printf '  %-10s %-12s %-12s %s\n' quantity exact classic native
: > "$OUT/nh.txt"
for p in 0.5 0.9 0.99; do
  tv=$(echo "$truth" | grep -o "q$p=[0-9.]*" | cut -d= -f2)
  cv=$(pl v "histogram_quantile($p, demo_latency_seconds_bucket)"); nv=$(pl v "histogram_quantile($p, demo_latency_seconds)")
  printf '  %-10s %-12s %-12.4f %.4f\n' "$(awk -v p=$p 'BEGIN{printf "p%g", p*100}')" "$tv" "$cv" "$nv"; echo "$p $tv $cv $nv" >> "$OUT/nh.txt"
done
tf=$(echo "$truth" | grep -o 'under_0.3=[0-9.]*' | cut -d= -f2)
cf=$(pl v 'histogram_fraction(0, 0.3, demo_latency_seconds_bucket)'); nf=$(pl v 'histogram_fraction(0, 0.3, demo_latency_seconds)')
printf '  %-10s %-12s %-12.4f %.4f\n' "under 0.3" "$tf" "$cf" "$nf"; echo "f $tf $cf $nf" >> "$OUT/nh.txt"
read ce ne <<< "$(awk '{c=($3-$2)/$2; n=($4-$2)/$2; if(c<0)c=-c; if(n<0)n=-n; if(c>mc)mc=c; if(n>mn)mn=n} END{printf "%.3f %.3f", mc, mn}' "$OUT/nh.txt")"
echo "  largest relative error: classic $ce, native $ne"
awk -v c="$ce" -v n="$ne" 'BEGIN{exit !(n < c && n < 0.05)}' \
  && ok "the native histogram, one series with exponential buckets, stayed within $(awk -v n=$ne 'BEGIN{printf "%.1f", n*100}')% of the exact values; the four classic buckets were off by up to $(awk -v c=$ce 'BEGIN{printf "%.1f", c*100}')%" \
  || bad "native: classic $ce native $ne"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
