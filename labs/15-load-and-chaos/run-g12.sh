#!/usr/bin/env bash
# G12 lab: load models, the knee of the latency curve, Little's law, a CPU limit, and a forecast.
# A Go service (svc/) with a fixed pool of workers in front of a slow resource, driven by k6 2.4.0 (k6/load.js) from
# inside a Docker network. Sections:
#   1. Coordinated omission: the same service measured by a closed-loop generator (10 users with think time) and an
#      open-loop generator (100 requests a second on schedule), each with a 2 s stall injected mid-run.
#   2. The knee: the pool's capacity measured from its workers' hold time, then open-loop load at 30% to 105% of it,
#      against a simulation of evenly spaced arrivals (D/M/c, what k6 sends) and the M/M/c formula for contrast.
#   3. Little's law: the service's time-averaged in-flight count against throughput x mean latency.
#   4. A CPU limit: bursts of CPU-bound requests in a container limited to CPUS CPUs, with Go's default GOMAXPROCS and
#      with GOMAXPROCS=32, and GOMAXPROCS=32 without a limit for the cost of parallel work alone.
#   5. A forecast (computed): a synthetic fleet demand series against the planning limit from section 2.
# Parameters (environment): CO_PREVUS (400), POOL (4), MEAN_MS (10), DIST (exp|const), CPUS (2), SLO_MS (100),
# INSTANCES (3), SPARE (1). Needs Docker and Python 3 (analyze.py, standard library only). Builds g12-svc:lab.
# Ports on 127.0.0.1 only. Removes what it creates (KEEP=1 keeps the network for your own runs).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
K6=grafana/k6:2.4.0; GO=golang:1.27.4-alpine; SVC=g12-svc:lab; NET=g12-net
PCO=18201; PKN=18202; PCPU=18203
CO_PREVUS=${CO_PREVUS:-400}; POOL=${POOL:-4}; MEAN_MS=${MEAN_MS:-10}; DIST=${DIST:-exp}; CPUS=${CPUS:-2}
SLO_MS=${SLO_MS:-100}; INSTANCES=${INSTANCES:-3}; SPARE=${SPARE:-1}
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
  else docker rm -fv $ALL >/dev/null 2>&1; echo "  kept: network $NET (start $SVC on it for your own k6 runs); remove with: docker network rm $NET"; fi
  rm -f "$LOCK"; true
}
# k6 NAME [VAR=VALUE ...]: one run inside the network; summary to $OUT/NAME.json, raw samples with RAW=1
k6run() {
  local name=$1; shift; local envs=() raw=()
  for kv in "$@"; do [ "$kv" = RAW=1 ] && raw=(--out "json=/out/$name-raw.json") || envs+=(-e "$kv"); done
  docker run --rm --name g12-k6 --user "$(id -u):$(id -g)" --network $NET -v "$(winpath "$HERE/k6"):/scripts:ro" -v "$(winpath "$OUT"):/out" \
    "${envs[@]}" -e SUMMARY=/out/$name.json $K6 run --quiet "${raw[@]}" /scripts/load.js >"$OUT/$name.log" 2>&1 \
    || echo "  (k6 exited non-zero for $name; see $OUT/$name.log)"
}
js() { "$PY" -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))' "$1" | tr -d '\015'; }
up() { for i in $(seq 1 30); do curl -sf "http://127.0.0.1:$1/stats" >/dev/null && return 0; sleep 0.5; done; bad "service on port $1 not ready"; exit 1; }
# summary fields: 1 requests 2 rate 3 avg 4 med 5 p95 6 p99 7 p99.9 8 max 9 dropped 10 vus_max 11 failed 12 duration
sumf() { AN summary "$(winpath "$OUT/$1.json")" | awk '{print $2, $4, $6, $8, $10, $12, $14, $16, $18, $20, $22, $24}'; }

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
echo "  parameters: CO_PREVUS=$CO_PREVUS POOL=$POOL MEAN_MS=$MEAN_MS DIST=$DIST CPUS=$CPUS SLO_MS=$SLO_MS INSTANCES=$INSTANCES SPARE=$SPARE"

section "1. Coordinated omission: closed and open load, each with a 2 s stall"
runc --name g12-co --network $NET -p 127.0.0.1:$PCO:8080 -e POOL=64 -e DIST=const -e MEAN_MS=5 $SVC; up $PCO
echo "  service: 64 workers, 5 ms per request; every request should take about 5 ms"
for m in closed open; do
  curl -sf "http://127.0.0.1:$PCO/arrivals?reset=1" >/dev/null
  if [ $m = closed ]; then k6run co-$m MODE=closed VUS=10 THINK=0.095 URL=http://g12-co:8080/work DURATION=30s RAW=1 &
  else k6run co-$m MODE=open RATE=100 PREVUS=$CO_PREVUS MAXVUS=1000 URL=http://g12-co:8080/work DURATION=30s RAW=1 & fi
  sleep 14; st=$(curl -sf "http://127.0.0.1:$PCO/stall?ms=2000" | tr -d '\r\n'); wait
  curl -sf "http://127.0.0.1:$PCO/arrivals" > "$OUT/co-$m-arrivals.json"
  r=$(AN co "$(winpath "$OUT/co-$m-raw.json")" "$(winpath "$OUT/co-$m-arrivals.json")" "$st" 2000)
  read _ _ _ _ _ _ _ _ dr vm fr _ <<< "$(sumf co-$m)"
  echo "$m $r dropped $dr failed $fr" >> "$OUT/co.txt"
  echo "  $m: $r dropped_iterations $dr vus_max $vm failed_rate $fr"
done
read _ _ cn _ c50 _ c99 _ c999 _ cmax _ cslow _ cdur _ cbef _ cdr _ cfr <<< "$(grep '^closed ' "$OUT/co.txt")"
read _ _ on _ o50 _ o99 _ o999 _ omax _ oslow _ odur _ obef _ odr _ ofr <<< "$(grep '^open ' "$OUT/co.txt")"
awk -v c99="$c99" -v o99="$o99" -v cd="$cdur" -v cb="$cbef" -v od="$odur" -v ob="$obef" -v cs="$cslow" -v os="$oslow" -v odr="$odr" -v cf="$cfr" -v of="$ofr" \
  'BEGIN{exit !(cb >= 160 && ob >= 160 && cs == 10 && cd <= 0.2 * cb && od >= 0.8 * ob && odr == 0 && cf == 0 && of == 0 && o99 >= 10 * c99 && os >= 10 * cs)}' \
  && ok "the same 2 s stall: the 10 closed-loop users sent $cdur requests during it (against $cbef in the 2 s before), each recorded one slow sample, and the p99 was $c99 ms; the open-loop schedule kept sending ($odur against $obef, none dropped) and recorded $oslow slow samples, p99 $o99 ms; no request failed" \
  || bad "coordinated omission: closed $(grep '^closed ' "$OUT/co.txt"); open $(grep '^open ' "$OUT/co.txt")"
docker rm -fv g12-co >/dev/null

section "2. The knee: $POOL workers, $MEAN_MS ms mean ($DIST) per request"
runc --name g12-knee --network $NET -p 127.0.0.1:$PKN:8080 -e POOL=$POOL -e MEAN_MS=$MEAN_MS -e DIST=$DIST $SVC; up $PKN
curl -sf "http://127.0.0.1:$PKN/stats?reset=1" >/dev/null
# capacity is defined at saturation: offer 130% of the nominal rate so every worker is always busy, then read the
# mean hold time and the completed rate
k6run knee-cal MODE=open RATE=$(awk -v p="$POOL" -v m="$MEAN_MS" 'BEGIN{printf "%d", 1.3 * p * 1000 / m}') PREVUS=400 MAXVUS=3000 URL=http://g12-knee:8080/work DURATION=15s
H=$(curl -sf "http://127.0.0.1:$PKN/stats" | js '"%.2f" % d["hold_ms_avg"]')
CAP=$(awk -v p="$POOL" -v h="$H" 'BEGIN{printf "%.0f", p * 1000 / h}')
read _ calrate _ <<< "$(sumf knee-cal)"
sleep 20   # let the calibration's queue drain
echo "  measured at saturation (130% of nominal offered for 15 s): a worker is held $H ms on average (configured mean"
echo "  $MEAN_MS ms; the rest is sleep overshoot and scheduling in the VM), so the pool's capacity is $POOL x 1000 / $H = $CAP requests a second"
echo "  (k6 counted $calrate completed requests a second over the step, which includes the queue's tail)"
printf '  %-5s %-5s | %-8s %-8s %-8s %-8s | %-8s %-8s | %-7s %-7s | %-6s %-7s %-6s\n' rate rho p50 p95 p99 max "D/M/c" "M/M/c" "L" "rate.W" drop achieved failed
printf '  %-5s %-5s | %-8s %-8s %-8s %-8s | %-8s %-8s | %-7s %-7s | %-6s %-7s %-6s\n' "" "" ms ms ms ms "p99 ms" "p99 ms" server "" "" "rate" ""
for f in 0.30 0.50 0.70 0.80 0.90 0.95 1.05; do
  r=$(awk -v c="$CAP" -v f="$f" 'BEGIN{printf "%d", c * f + 0.5}')
  curl -sf "http://127.0.0.1:$PKN/stats?reset=1" >/dev/null
  k6run knee-$f MODE=open RATE=$r PREVUS=400 MAXVUS=2000 URL=http://g12-knee:8080/work DURATION=30s
  st=$(curl -sf "http://127.0.0.1:$PKN/stats")
  read n rate avg med p95 p99 p999 mx drop vus failed dur <<< "$(sumf knee-$f)"
  # the service averaged in-flight over its own window (reset to now); scale to the k6 test's duration
  L=$(echo "$st" | js '"%.2f" % (d["inflight_avg"] * d["avg_window_s"] / '"$dur"')')
  lw=$(awk -v a="$rate" -v w="$avg" 'BEGIN{printf "%.2f", a * w / 1000}')
  read _ rho _ _ _ _ _ sp99 <<< "$(AN sim $r $H $POOL $DIST 600 3)"; read _ _ _ _ _ _ _ mp99 <<< "$(AN mmc $r $H $POOL)"
  [ "$DIST" = const ] && mp99=n/a
  printf '  %-5s %-5s | %-8s %-8s %-8s %-8s | %-8s %-8s | %-7s %-7s | %-6s %-7s %-6s\n' $r $rho $med $p95 $p99 $mx $sp99 $mp99 $L $lw $drop $rate $failed
  echo "$f $r $rho $med $p95 $p99 $mx $sp99 $mp99 $L $lw $drop $rate $failed $n $avg" >> "$OUT/knee.txt"
done
# fields: 1 f 2 rate 3 rho 4 p50 5 p95 6 p99 7 max 8 sim p99 9 mmc p99 10 L 11 rate.W 12 dropped 13 achieved 14 failed 15 n 16 avg
off=$(awk '$1 <= 0.905 && $8 != "unstable" {d = ($6 - $8) / $8; if (d < 0) d = -d; if (d > 0.35) b++} END{print b + 0}' "$OUT/knee.txt")
q30=$(awk '$1 == "0.30" {print $6}' "$OUT/knee.txt"); q90=$(awk '$1 == "0.90" {print $6}' "$OUT/knee.txt"); q95=$(awk '$1 == "0.95" {print $6}' "$OUT/knee.txt")
m50=$(awk '$1 == "0.50" {print $4}' "$OUT/knee.txt"); mo=$(awk '$1 == "1.05" {print $4}' "$OUT/knee.txt"); ach=$(awk '$1 == "1.05" {print $13}' "$OUT/knee.txt")
fl=$(awk '{s += $14} END{print s + 0}' "$OUT/knee.txt")
awk -v off="$off" -v a="$q30" -v b="$q90" -v m50="$m50" -v mo="$mo" -v ach="$ach" -v cap="$CAP" -v fl="$fl" \
  'BEGIN{exit !(off == 0 && b >= 1.3 * a && mo >= 10 * m50 && ach >= 0.95 * cap && ach <= 1.03 * cap && fl == 0)}' \
  && ok "the measured p99 stayed within 35% of the D/M/$POOL simulation from 30% to 90% of capacity, where queueing had raised it to $q90 ms from $q30 ms at 30%; at 95% it was $q95 ms; past capacity the pool completed $ach requests a second (capacity $CAP) and the median grew to $mo ms; no request failed" \
  || bad "knee: steps off the model up to 90%: $off; p99 at 30% $q30, at 90% $q90; median at 50% $m50, past capacity $mo; achieved past capacity $ach (capacity $CAP); failed $fl"

section "3. Little's law: in-flight requests = throughput x time in the system"
awk '$1 <= 0.955 {printf "  rate %s: service time-averaged in-flight %s, achieved rate x mean latency %s\n", $2, $10, $11}' "$OUT/knee.txt"
read lb ln lmax <<< "$(awk '$1 <= 0.955 {d = ($10 - $11) / $11; if (d < 0) d = -d; if (d > 0.10) b++; if (d > m) m = d; n++} END{printf "%d %d %.1f", b + 0, n + 0, 100 * m}' "$OUT/knee.txt")"
[ "$lb" = 0 ] && [ "$ln" -ge 6 ] \
  && ok "in all $ln steps below capacity the service's in-flight average (scaled to the test's duration) matched k6's throughput x mean latency within $lmax%: client and server instrumentation agree" \
  || bad "Little's law: $lb of $ln steps off by more than 10% (max $lmax%)"
docker rm -fv g12-knee >/dev/null

section "4. A CPU limit: bursts of CPU-bound requests, $CPUS CPUs, default GOMAXPROCS against GOMAXPROCS=32"
runc --name g12-cpu --network $NET -p 127.0.0.1:$PCPU:8080 $SVC; up $PCPU
for i in $(seq 1 10); do curl -sf "http://127.0.0.1:$PCPU/cpu?n=200000" >/dev/null; done
cost=$(for i in $(seq 1 40); do curl -sf "http://127.0.0.1:$PCPU/cpu?n=200000"; echo; done | "$PY" -c 'import json,sys; v=sorted(json.loads(l)["ms"] for l in sys.stdin if l.strip()); print("%.1f %.1f %.1f" % (v[len(v)//2], v[4], v[-5]))' | tr -d '\015')
read cost clo chi <<< "$cost"
docker rm -fv g12-cpu >/dev/null
CR=$(awk -v c="$cost" -v n="$CPUS" 'BEGIN{printf "%d", 0.5 * n * 60000 / (30 * c) + 0.5}')
echo "  one request (200,000 hash rounds) takes a median $cost ms of CPU alone (10th to 90th percentile $clo to $chi ms, after 10 warm-up requests);"
echo "  $CR bursts of 30 requests a minute need about $(awk -v c="$cost" -v r="$CR" 'BEGIN{printf "%.2f", c * r * 30 / 60000}') CPUs on average, half of the $CPUS-CPU limit, but each burst asks for $(awk -v c="$cost" 'BEGIN{printf "%.0f", 30 * c}') ms of CPU at once"
for g in default 32 32nolimit; do
  ge=(); lim=(--cpus=$CPUS); [ $g != default ] && ge=(-e GOMAXPROCS=32); [ $g = 32nolimit ] && lim=()
  runc --name g12-cpu --network $NET -p 127.0.0.1:$PCPU:8080 "${lim[@]}" "${ge[@]}" $SVC; up $PCPU
  b=$(curl -sf "http://127.0.0.1:$PCPU/stats")
  k6run cpu-$g MODE=burst BURST=30 TU=1m RATE=$CR PREVUS=50 MAXVUS=200 "URL=http://g12-cpu:8080/cpu?n=200000" DURATION=30s
  e=$(curl -sf "http://127.0.0.1:$PCPU/stats")
  gm=$(echo "$e" | js 'd["gomaxprocs"]'); cm=$(echo "$e" | js 'd["cpu_max"]')
  read np nt tms us nr <<< "$("$PY" -c 'import json,sys; b=json.loads(sys.argv[1]); e=json.loads(sys.argv[2]); cb, ce = b["cpu_stat"], e["cpu_stat"]
print(ce.get("nr_periods",0)-cb.get("nr_periods",0), ce.get("nr_throttled",0)-cb.get("nr_throttled",0), "%.0f" % ((ce.get("throttled_usec",0)-cb.get("throttled_usec",0))/1000), "%.1f" % ((ce["usage_usec"]-cb["usage_usec"])/1e6), e["requests"]-b["requests"])' "$b" "$e" | tr -d '\015')"
  read n rate avg med p95 p99 p999 mx drop vus failed dur <<< "$(sumf cpu-$g)"
  per=$(awk -v u="$us" -v n="$nr" 'BEGIN{printf "%.1f", u * 1000 / n}'); avgc=$(awk -v u="$us" -v d="$dur" 'BEGIN{printf "%.2f", u / d}')
  echo "  GOMAXPROCS $g (the service saw $gm; cpu.max \"$cm\"): $nt of $np periods throttled, $tms ms throttled (summed over CPUs), $us CPU-seconds for $nr requests ($per ms each, $avgc CPUs on average); latency median $med ms, p99 $p99 ms, max $mx ms; failed $failed"
  echo "$g $gm $np $nt $tms $us $med $p99 $mx $per $avgc $failed" >> "$OUT/cpu.txt"
  docker rm -fv g12-cpu >/dev/null
done
read _ gd npd ntd tmsd _ medd p99d _ perd avgd fd <<< "$(grep '^default ' "$OUT/cpu.txt")"
read _ g32 np32 nt32 tms32 _ med32 p9932 _ per32 avg32 f32 <<< "$(grep '^32 ' "$OUT/cpu.txt")"
read _ _ _ _ _ _ medn p99n _ pern avgn fn <<< "$(grep '^32nolimit ' "$OUT/cpu.txt")"
awk -v gd="$gd" -v g32="$g32" -v n="$CPUS" -v npd="$npd" -v ntd="$ntd" -v np32="$np32" -v nt32="$nt32" -v ad="$avgd" -v pd="$p99d" -v p32="$p9932" -v f1="$fd" -v f2="$f32" -v f3="$fn" \
  'BEGIN{exit !(gd == n && g32 == 32 && ad >= 0.8 * n / 2 && ad <= 1.3 * n / 2 && ntd <= 0.1 * npd && nt32 >= 0.5 * np32 && p32 > pd && f1 + f2 + f3 == 0)}' \
  && ok "Go set GOMAXPROCS to the container's $CPUS-CPU limit by default and the bursts (about $avgd CPUs on average) were throttled in $ntd of $npd periods, p99 $p99d ms; with GOMAXPROCS=32 they were throttled in $nt32 of $np32 periods, p99 $p9932 ms; each request also cost $per32 ms of CPU instead of $perd ms (and $pern ms with 32 threads and no limit), so part of the gap is more CPU per request, not throttling alone" \
  || bad "CPU limit: default GOMAXPROCS $gd (avg $avgd CPUs, $ntd of $npd throttled, p99 $p99d), 32 ($nt32 of $np32 throttled, p99 $p9932); cost $perd / $per32 / $pern ms; failed $fd $f32 $fn"

section "5. A forecast (computed on a synthetic series)"
usable=$(awk -v s="$SLO_MS" '$1 <= 1 && $6 <= s {u = $2} END{print u + 0}' "$OUT/knee.txt")
nextr=$(awk -v u="$usable" '$2 > u {print $2, $6; exit}' "$OUT/knee.txt")
echo "  usable capacity per instance: the highest measured step with p99 at or under $SLO_MS ms: $usable requests a second (the next step, rate and p99: $nextr), so between the two"
echo "  fleet of $INSTANCES instances planned for N+$SPARE: limit $usable x ($INSTANCES - $SPARE) = $(( usable * (INSTANCES - SPARE) )) requests a second"
echo "  $(AN forecast "$usable" $INSTANCES $SPARE)"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
