#!/usr/bin/env bash
# G12 lab: load models, the knee of the latency curve, Little's law, a CPU limit, and a forecast.
# A Go service (svc/) with a fixed pool of workers in front of a slow resource, driven by k6 2.4.0 (k6/load.js) from
# inside a Docker network. Sections:
#   1. Coordinated omission: the same service measured by a closed-loop generator (10 users with think time) and an
#      open-loop generator (100 requests a second on schedule), each with a 2 s stall injected mid-run.
#   2. The knee: open-loop load at 30% to 105% of a 4-worker pool's capacity, measured against M/M/4 (Erlang C).
#   3. Little's law: the service's time-averaged in-flight count against throughput x mean latency.
#   4. A CPU limit: bursts of CPU-bound requests in a container limited to 2 CPUs, with Go's default GOMAXPROCS and with
#      GOMAXPROCS=32; cgroup throttling counters and latency.
#   5. A forecast (computed): a synthetic demand series fitted for growth, against the capacity measured in 2.
# Needs Docker and Python 3 (analyze.py, standard library only). Builds g12-svc:lab. Ports on 127.0.0.1 only.
# Removes what it creates (KEEP=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
K6=grafana/k6:2.4.0; GO=golang:1.27.4-alpine; SVC=g12-svc:lab; NET=g12-net
PCO=18201; PKN=18202; PCPU=18203
if command -v cygpath >/dev/null && [ -x "$HERE/../../.venv/Scripts/python.exe" ]; then PY="$HERE/../../.venv/Scripts/python.exe"
else PY=""; for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g12-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/g12.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
AN() { "$PY" "$(winpath "$HERE/analyze.py")" "$@" | tr -d '\015'; }
ALL="g12-co g12-knee g12-cpu g12-k6"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  if [ "${KEEP:-0}" != 1 ]; then docker rm -fv $ALL >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1
  else echo "  kept: $ALL; remove with: docker rm -fv $ALL; docker network rm $NET"; fi
  rm -f "$LOCK"; true
}
# k6 NAME [VAR=VALUE ...]: one run inside the network; summary to $OUT/NAME.json, raw samples with RAW=1
k6run() {
  local name=$1; shift; local envs=() raw=()
  for kv in "$@"; do [ "$kv" = RAW=1 ] && raw=(--out "json=/out/$name-raw.json") || envs+=(-e "$kv"); done
  docker run --rm --name g12-k6 --network $NET -v "$(winpath "$HERE/k6"):/scripts:ro" -v "$(winpath "$OUT"):/out" \
    "${envs[@]}" -e SUMMARY=/out/$name.json $K6 run --quiet "${raw[@]}" /scripts/load.js >"$OUT/$name.log" 2>&1 \
    || echo "  (k6 exited non-zero for $name; see $OUT/$name.log)"
}
js() { "$PY" -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))' "$1" | tr -d '\015'; }
num() { awk -v x="$1" 'BEGIN{exit !(x == x + 0)}'; }

section "0. Setup: the service, k6 $K6"
[ -n "$PY" ] || { bad "Python 3 is needed"; exit 1; }
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-g12.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g12.sh took the lock"; exit 1; }
for c in $ALL; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it (docker rm -fv $c) and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
for img in $K6 $GO; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker build -q -t $SVC "$(winpath "$HERE/svc")" >/dev/null || { bad "cannot build $SVC"; exit 1; }
docker network create $NET >/dev/null || { bad "cannot create network $NET"; exit 1; }
runc() { docker run -d "$@" >/dev/null || { bad "cannot start container ${2:-?} (a port in use?)"; exit 1; }; }
echo "  k6 $(docker run --rm $K6 version 2>/dev/null | head -1 | awk '{print $2}'), service built with $GO; Docker reports $(docker info --format '{{.NCPU}}') CPUs, kernel $(docker info --format '{{.KernelVersion}}')"

section "1. Coordinated omission: closed and open load, each with a 2 s stall"
runc --name g12-co --network $NET -p 127.0.0.1:$PCO:8080 -e POOL=64 -e DIST=const -e MEAN_MS=5 $SVC
for i in $(seq 1 20); do curl -sf "http://127.0.0.1:$PCO/stats" >/dev/null && break; sleep 0.5; done
echo "  service: 64 workers, 5 ms per request (capacity about 12,800 requests a second); every request should take about 5 ms"
for m in closed open; do
  curl -sf "http://127.0.0.1:$PCO/arrivals?reset=1" >/dev/null
  if [ $m = closed ]; then k6run co-$m MODE=closed VUS=10 THINK=0.095 URL=http://g12-co:8080/work DURATION=30s RAW=1 &
  else k6run co-$m MODE=open RATE=100 PREVUS=400 MAXVUS=1000 URL=http://g12-co:8080/work DURATION=30s RAW=1 & fi
  sleep 14; st=$(curl -sf "http://127.0.0.1:$PCO/stall?ms=2000" | tr -d '\r\n'); wait
  curl -sf "http://127.0.0.1:$PCO/arrivals" > "$OUT/co-$m-arrivals.json"
  r=$(AN co "$(winpath "$OUT/co-$m-raw.json")" "$(winpath "$OUT/co-$m-arrivals.json")" "$st" 2000)
  dr=$(AN summary "$(winpath "$OUT/co-$m.json")" | awk '{print $18}')
  echo "$m $r" >> "$OUT/co.txt"
  echo "  $m: $r dropped_iterations $dr"
done
read _ _ cn _ c50 _ c99 _ c999 _ cmax _ cslow _ cdur _ cbef <<< "$(grep '^closed ' "$OUT/co.txt")"
read _ _ on _ o50 _ o99 _ o999 _ omax _ oslow _ odur _ obef <<< "$(grep '^open ' "$OUT/co.txt")"
awk -v c99="$c99" -v o99="$o99" -v cd="$cdur" -v cb="$cbef" -v od="$odur" -v ob="$obef" -v cs="$cslow" -v os="$oslow" \
  'BEGIN{exit !(o99 >= 10 * c99 && cd <= 0.2 * cb && od >= 0.8 * ob && os >= 10 * cs)}' \
  && ok "the same 2 s stall: the closed-loop users sent $cdur requests during it (against $cbef in the 2 s before) and recorded $cslow slow samples, p99 $c99 ms; the open-loop schedule kept sending ($odur against $obef) and recorded $oslow slow samples, p99 $o99 ms" \
  || bad "coordinated omission: closed $(grep '^closed ' "$OUT/co.txt"); open $(grep '^open ' "$OUT/co.txt")"
docker rm -fv g12-co >/dev/null

section "2. The knee: a 4-worker pool, 10 ms mean (exponential) per request, capacity 400 requests a second"
runc --name g12-knee --network $NET -p 127.0.0.1:$PKN:8080 -e POOL=4 -e MEAN_MS=10 $SVC
for i in $(seq 1 20); do curl -sf "http://127.0.0.1:$PKN/stats" >/dev/null && break; sleep 0.5; done
printf '  %-6s %-5s | %-9s %-9s %-9s %-9s | %-9s %-9s | %-8s %-8s %-6s\n' rate rho p50 p95 p99 max "M/M/4" "M/M/4" "L" "rate x W" dropped
printf '  %-6s %-5s | %-9s %-9s %-9s %-9s | %-9s %-9s | %-8s %-8s %-6s\n' "" "" ms ms ms ms "mean ms" "p99 ms" "server" "" ""
for r in 120 200 280 320 360 380 420; do
  curl -sf "http://127.0.0.1:$PKN/stats?reset=1" >/dev/null
  k6run knee-$r MODE=open RATE=$r PREVUS=400 MAXVUS=2000 URL=http://g12-knee:8080/work DURATION=30s
  L=$(curl -sf "http://127.0.0.1:$PKN/stats" | js '"%.2f" % d["inflight_avg"]')
  s=$(AN summary "$(winpath "$OUT/knee-$r.json")"); m=$(AN mmc $r 10 4)
  read _ n _ rate _ avg _ med _ p95 _ p99 _ p999 _ mx _ drop _ vus <<< "$s"; read _ rho _ pw _ mmean _ mp99 <<< "$m"
  lw=$(awk -v a="$rate" -v w="$avg" 'BEGIN{printf "%.2f", a * w / 1000}')
  printf '  %-6s %-5s | %-9s %-9s %-9s %-9s | %-9s %-9s | %-8s %-8s %-6s\n' $r $rho $med $p95 $p99 $mx $mmean $mp99 $L $lw $drop
  echo "$r $rho $med $p95 $p99 $mx $mmean $mp99 $L $lw $drop $n $rate $avg" >> "$OUT/knee.txt"
done
p99_50=$(awk '$1==200{print $5}' "$OUT/knee.txt"); p99_95=$(awk '$1==380{print $5}' "$OUT/knee.txt"); p50_over=$(awk '$1==420{print $3}' "$OUT/knee.txt"); p50_50=$(awk '$1==200{print $3}' "$OUT/knee.txt")
within=$(awk '$2 <= 0.81 {d = ($5 - $8) / $8; if (d < 0) d = -d; if (d > 0.35) bad++} END{print bad+0}' "$OUT/knee.txt")
awk -v a="$p99_50" -v b="$p99_95" -v c="$p50_over" -v d="$p50_50" -v w="$within" 'BEGIN{exit !(w == 0 && b >= 3 * a && c >= 10 * d)}' \
  && ok "the measured p99 stayed within 35% of the M/M/4 prediction up to 80% utilisation, rose from $p99_50 ms at 50% to $p99_95 ms at 95%, and past capacity (105%) the median itself grew to $p50_over ms as the queue built up" \
  || bad "knee: p99 at 50% $p99_50, at 95% $p99_95, p50 past capacity $p50_over (at 50% $p50_50); points off the model up to 80%: $within"

section "3. Little's law: in-flight requests = throughput x time in the system"
lbad=$(awk '$2 <= 0.96 {d = ($9 - $10) / $10; if (d < 0) d = -d; if (d > 0.15) bad++; n++} END{print bad+0, n+0}' "$OUT/knee.txt")
read lb ln <<< "$lbad"
awk '$2 <= 0.96 {printf "  rate %s: server time-averaged in-flight %s, achieved rate x mean latency %s\n", $1, $9, $10}' "$OUT/knee.txt"
[ "$lb" = 0 ] && [ "$ln" -ge 5 ] \
  && ok "in all $ln steps below capacity the service's time-averaged in-flight count matched achieved throughput x mean latency within 15%" \
  || bad "Little's law: $lb of $ln steps off by more than 15%"
docker rm -fv g12-knee >/dev/null

section "4. A CPU limit: bursts of CPU-bound requests, 2 CPUs, default GOMAXPROCS against GOMAXPROCS=32"
runc --name g12-cpu --network $NET -p 127.0.0.1:$PCPU:8080 $SVC
for i in $(seq 1 20); do curl -sf "http://127.0.0.1:$PCPU/stats" >/dev/null && break; sleep 0.5; done
cost=$(for i in $(seq 1 20); do curl -sf "http://127.0.0.1:$PCPU/cpu?n=200000"; echo; done | "$PY" -c 'import json,sys; v=sorted(json.loads(l)["ms"] for l in sys.stdin if l.strip()); print("%.1f" % v[len(v)//2])' | tr -d '\015')
docker rm -fv g12-cpu >/dev/null
CR=$(awk -v c="$cost" 'BEGIN{printf "%d", 60000 / (30 * c) + 0.5}')   # bursts of 30 per minute: about half of the 2-CPU limit
echo "  one request (200,000 hash rounds) takes a median $cost ms of CPU with no limit; $CR bursts of 30 requests a minute need about $(awk -v c="$cost" -v r="$CR" 'BEGIN{printf "%.2f", c * r * 30 / 60000}') CPUs on average, half of the 2-CPU limit, but each burst asks for $(awk -v c="$cost" 'BEGIN{printf "%.0f", 30 * c}') ms of CPU at once (the limit allows 200 ms per 100 ms period)"
for g in default 32; do
  ge=(); [ $g = 32 ] && ge=(-e GOMAXPROCS=32)
  runc --name g12-cpu --network $NET -p 127.0.0.1:$PCPU:8080 --cpus=2 "${ge[@]}" $SVC
  for i in $(seq 1 20); do curl -sf "http://127.0.0.1:$PCPU/stats" >/dev/null && break; sleep 0.5; done
  b=$(curl -sf "http://127.0.0.1:$PCPU/stats")
  k6run cpu-$g MODE=burst BURST=30 TU=1m RATE=$CR PREVUS=50 MAXVUS=200 "URL=http://g12-cpu:8080/cpu?n=200000" DURATION=30s
  e=$(curl -sf "http://127.0.0.1:$PCPU/stats")
  gm=$(echo "$e" | js 'd["gomaxprocs"]'); cm=$(echo "$e" | js 'd["cpu_max"]')
  th=$("$PY" -c 'import json,sys; b=json.loads(sys.argv[1])["cpu_stat"]; e=json.loads(sys.argv[2])["cpu_stat"]; p=e["nr_periods"]-b["nr_periods"]; t=e["nr_throttled"]-b["nr_throttled"]; print(p, t, "%.0f" % ((e["throttled_usec"]-b["throttled_usec"])/1000), "%.1f" % ((e["usage_usec"]-b["usage_usec"])/1e6))' "$b" "$e" | tr -d '\015')
  s=$(AN summary "$(winpath "$OUT/cpu-$g.json")")
  read np nt tms us <<< "$th"; read _ n _ rate _ avg _ med _ p95 _ p99 _ p999 _ mx _ drop _ vus <<< "$s"
  echo "  GOMAXPROCS $g (the service saw $gm; cpu.max \"$cm\"): $nt of $np periods throttled, $tms ms throttled in all, $us CPU-seconds used; latency median $med ms, p99 $p99 ms, max $mx ms"
  echo "$g $gm $np $nt $tms $us $med $p99 $mx" >> "$OUT/cpu.txt"
  docker rm -fv g12-cpu >/dev/null
done
read _ gd _ ntd tmsd _ medd p99d _ <<< "$(grep '^default ' "$OUT/cpu.txt")"; read _ g32 _ nt32 tms32 _ med32 p9932 _ <<< "$(grep '^32 ' "$OUT/cpu.txt")"
[ "$gd" = 2 ] && [ "$g32" = 32 ] && [ "${nt32:-0}" -gt "${ntd:-0}" ] \
  && ok "Go set GOMAXPROCS to the container's 2-CPU limit by default; with GOMAXPROCS=32 the same load was throttled in $nt32 periods ($tms32 ms) against $ntd ($tmsd ms), p99 $p9932 ms against $p99d ms" \
  || bad "CPU limit: default GOMAXPROCS $gd ($ntd throttled, p99 $p99d), 32 ($nt32 throttled, p99 $p9932)"

section "5. A forecast (computed on a synthetic series)"
usable=$(awk '$2 <= 1 && $5 <= 100 {u = $1} END{print u + 0}' "$OUT/knee.txt")
echo "  usable capacity: the highest measured rate with p99 at or under 100 ms (an example latency objective): $usable requests a second"
echo "  $(AN forecast "$usable" 1.0)"
echo "  (with N+1 redundancy across 3 instances, each must carry 1.5 times its share when one fails: plan the limit at $(awk -v u="$usable" 'BEGIN{printf "%.0f", u * 2 / 3}') per instance)"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
