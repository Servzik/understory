#!/usr/bin/env bash
# G14 lab: timeouts, retries, retry budgets, circuit breakers, load shedding and a metastable failure.
# A gateway (gw/) turns each user request into one or more attempts against the G12 service (svc/), a pool of 4
# workers with a 10 ms mean service time. k6 2.4.0 sends open-model load to the gateway from inside a Docker network.
#   0. Setup: the backend's capacity, measured at saturation as in G12.
#   1. Timeouts from the latency distribution: one retry, attempt timeouts of 15, 50 and 200 ms at half of capacity.
#   2. A metastable failure: 70% of capacity for 60 s, a 3 s stall at 15 s, under six policies: no retries; 3
#      immediate retries; 3 retries with exponential backoff and full jitter; 3 retries within a 10% retry budget;
#      3 retries behind a circuit breaker; 3 retries against a backend that sheds load (bounded queue, cancellation).
#   3. Overload: 150% of capacity for 30 s, no retries, with an unbounded queue and with load shedding.
# Needs Docker and Python 3 (analyze.py). Builds g12-svc:lab and g14-gw:lab. Ports on 127.0.0.1 only.
# Removes what it creates (KEEP=1 keeps the network). Parameters: LOADF (0.7), STALL_MS (3000), MAXQ (8).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
K6=grafana/k6:2.4.0; GO=golang:1.27.4-alpine; SVC=g12-svc:lab; GW=g14-gw:lab; NET=g14-net
PS=18301; PG=18302
LOADF=${LOADF:-0.7}; STALL_MS=${STALL_MS:-3000}; MAXQ=${MAXQ:-8}
if command -v cygpath >/dev/null && [ -x "$HERE/../../.venv/Scripts/python.exe" ]; then PY="$HERE/../../.venv/Scripts/python.exe"
else PY=""; for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g14-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/g14.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
AN() { "$PY" "$(winpath "$HERE/analyze.py")" "$@" | tr -d '\015'; }
ALL="g14-svc g14-gw g14-k6"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -fv $ALL >/dev/null 2>&1
  if [ "${KEEP:-0}" != 1 ]; then docker network rm $NET >/dev/null 2>&1
  else echo "  kept: network $NET; remove with: docker network rm $NET"; fi
  rm -f "$LOCK"; true
}
k6run() {
  local name=$1; shift; local envs=()
  for kv in "$@"; do envs+=(-e "$kv"); done
  docker run --rm --name g14-k6 --network $NET -v "$(winpath "$HERE/k6"):/scripts:ro" -v "$(winpath "$OUT"):/out" \
    "${envs[@]}" -e SUMMARY=/out/$name.json $K6 run --quiet /scripts/load.js >"$OUT/$name.log" 2>&1 \
    || echo "  (k6 exited non-zero for $name; see $OUT/$name.log)"
}
js() { "$PY" -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))' "$1" | tr -d '\015'; }
up() { for i in $(seq 1 30); do curl -sf "http://127.0.0.1:$1/$2" >/dev/null && return 0; sleep 0.5; done; bad "port $1 not ready"; exit 1; }
# summary fields: 1 requests 2 rate 3 avg 4 med 5 p95 6 p99 7 p99.9 8 max 9 dropped 10 vus_max 11 failed 12 duration
sumf() { AN summary "$(winpath "$OUT/$1.json")" | awk '{print $2, $4, $6, $8, $10, $12, $14, $16, $18, $20, $22, $24}'; }
# start the backend and the gateway: backend env (space separated) then gateway env
start() {
  docker rm -fv g14-svc g14-gw >/dev/null 2>&1
  local se=() ge=()
  for kv in $1; do se+=(-e "$kv"); done; for kv in $2; do ge+=(-e "$kv"); done
  docker run -d --name g14-svc --network $NET -p 127.0.0.1:$PS:8080 "${se[@]}" $SVC >/dev/null || { bad "cannot start g14-svc"; exit 1; }
  docker run -d --name g14-gw --network $NET -p 127.0.0.1:$PG:8080 -e BACKEND=http://g14-svc:8080/work "${ge[@]}" $GW >/dev/null || { bad "cannot start g14-gw"; exit 1; }
  up $PS stats; up $PG stats
}

section "0. Setup: the backend's capacity"
[ -n "$PY" ] || { bad "Python 3 is needed"; exit 1; }
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-g14.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g14.sh took the lock"; exit 1; }
for c in $ALL; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it (docker rm -fv $c) and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
for img in $K6 $GO; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker build -q -t $SVC "$(winpath "$HERE/svc")" >/dev/null || { bad "cannot build $SVC"; exit 1; }
docker build -q -t $GW "$(winpath "$HERE/gw")" >/dev/null || { bad "cannot build $GW"; exit 1; }
docker network create $NET >/dev/null || { bad "cannot create network $NET"; exit 1; }
echo "  k6 $(docker run --rm $K6 version 2>/dev/null | head -1 | awk '{print $2}'), images built with $GO; parameters LOADF=$LOADF STALL_MS=$STALL_MS MAXQ=$MAXQ"
start "" ""
curl -sf "http://127.0.0.1:$PS/stats?reset=1" >/dev/null
k6run cal MODE=open RATE=520 PREVUS=400 MAXVUS=3000 URL=http://g14-svc:8080/work DURATION=15s
H=$(curl -sf "http://127.0.0.1:$PS/stats" | js '"%.2f" % d["hold_ms_avg"]')
CAP=$(awk -v h="$H" 'BEGIN{printf "%.0f", 4000 / h}')
LOAD=$(awk -v c="$CAP" -v f="$LOADF" 'BEGIN{printf "%d", c * f + 0.5}'); HALF=$(awk -v c="$CAP" 'BEGIN{printf "%d", c * 0.5 + 0.5}'); OVER=$(awk -v c="$CAP" 'BEGIN{printf "%d", c * 1.5 + 0.5}')
echo "  backend: 4 workers held $H ms on average at saturation: capacity $CAP requests a second; the scenarios offer $LOAD (x$LOADF), $HALF (x0.5) and $OVER (x1.5)"

section "1. Timeouts from the latency distribution: one retry, $HALF requests a second"
for to in 200 50 15; do
  start "" "RETRIES=1 TIMEOUT_MS=$to"
  curl -sf "http://127.0.0.1:$PG/reset" >/dev/null
  k6run to-$to MODE=open RATE=$HALF PREVUS=200 MAXVUS=2000 URL=http://g14-gw:8080/api DURATION=30s
  curl -sf "http://127.0.0.1:$PG/series" > "$OUT/to-$to-series.json"
  read n rate avg med p95 p99 p999 mx drop vus failed dur <<< "$(sumf to-$to)"
  w=$(AN window "$(winpath "$OUT/to-$to-series.json")" 0 40)
  read _ _ _ off _ good _ att _ per _ _ _ _ _ _ <<< "$w"
  succ=$(awk -v g="$good" -v o="$off" 'BEGIN{printf "%.2f", 100 * g / o}')
  echo "  attempt timeout $to ms: $per attempts per request, $succ% succeeded; user latency median $med ms, p99 $p99 ms, max $mx ms"
  echo "$to $per $succ $med $p99 $mx" >> "$OUT/to.txt"
done
read _ per200 s200 _ p99200 _ <<< "$(grep '^200 ' "$OUT/to.txt")"; read _ per50 s50 _ p9950 _ <<< "$(grep '^50 ' "$OUT/to.txt")"; read _ per15 s15 _ p9915 _ <<< "$(grep '^15 ' "$OUT/to.txt")"
awk -v a="$per200" -v b="$per15" -v sa="$s200" -v sb="$s15" -v c="$per50" 'BEGIN{exit !(a <= 1.01 && sa >= 99.9 && c < b && b >= 1.15 && sb < sa)}' \
  && ok "a 200 ms timeout (well above the backend's tail) sent $per200 attempts per request and $s200% succeeded; 50 ms (near its p99) sent $per50; 15 ms (inside its normal latencies) sent $per15 and only $s15% succeeded even with a retry" \
  || bad "timeouts: 200 ms $per200/$s200, 50 ms $per50/$s50, 15 ms $per15/$s15"

section "2. A metastable failure: $LOAD requests a second for 60 s, a ${STALL_MS} ms stall at 15 s"
printf '  %-12s | %-16s | %-16s | %-16s | %-9s %-7s %-7s | %s\n' policy "before: offered" "after: offered" "after: attempts" "breaker" "budget" "wasted" "recovered"
printf '  %-12s | %-16s | %-16s | %-16s | %-9s %-7s %-7s | %s\n' "" "/ goodput a s" "/ goodput a s" "per request" "rejected" "denied" "work" ""
for p in none immediate backoff budget breaker shed; do
  case $p in
    none) se=""; ge="RETRIES=0";;
    immediate) se=""; ge="RETRIES=3";;
    backoff) se=""; ge="RETRIES=3 BACKOFF=exp JITTER=full";;
    budget) se=""; ge="RETRIES=3 BUDGET=0.1";;
    breaker) se=""; ge="RETRIES=3 BREAKER=on";;
    shed) se="MAXQ=$MAXQ HONOR_CANCEL=1"; ge="RETRIES=3";;
  esac
  start "$se" "$ge"
  curl -sf "http://127.0.0.1:$PG/reset" >/dev/null; r0=$(date +%s)
  k6run ms-$p MODE=open RATE=$LOAD PREVUS=800 MAXVUS=4000 URL=http://g14-gw:8080/api DURATION=60s &
  sleep 15; ts=$(date +%s); curl -sf "http://127.0.0.1:$PS/stall?ms=$STALL_MS" >/dev/null; wait
  curl -sf "http://127.0.0.1:$PG/series" > "$OUT/ms-$p-series.json"
  b=$(curl -sf "http://127.0.0.1:$PS/stats")
  T=$((ts - r0)); A1=$((T + STALL_MS / 1000 + 20))
  read _ _ _ bo _ bg _ _ _ _ _ _ _ _ _ _ <<< "$(AN window "$(winpath "$OUT/ms-$p-series.json")" 5 $T)"
  read _ _ _ ao _ ag _ aa _ ap _ _ _ br _ bd <<< "$(AN window "$(winpath "$OUT/ms-$p-series.json")" $A1 58)"
  wa=$(echo "$b" | js 'd["wasted"]'); sh=$(echo "$b" | js 'd["shed"]'); ca=$(echo "$b" | js 'd["cancelled"]')
  rec=$(awk -v o="$ao" -v g="$ag" 'BEGIN{print (g >= 0.9 * o) ? "yes" : "no"}')
  printf '  %-12s | %-16s | %-16s | %-16s | %-9s %-7s %-7s | %s\n' $p "$bo / $bg" "$ao / $ag" "$ap" "$br" "$bd" "$wa" "$rec"
  echo "  $(printf '%-12s' '') timeline (offered/goodput/attempts a second): $(AN timeline "$(winpath "$OUT/ms-$p-series.json")" 60 5)"
  [ "$p" = shed ] && echo "  $(printf '%-12s' '') backend shed $sh requests with 503 and stopped waiting for $ca whose callers had gone"
  echo "$p $bo $bg $ao $ag $ap $br $bd $wa $rec $sh $ca $T" >> "$OUT/ms.txt"
done
g() { awk -v p="$1" -v f="$2" '$1 == p {print $f}' "$OUT/ms.txt"; }
[ "$(g none 10)" = yes ] && [ "$(g immediate 10)" = no ] && awk -v ap="$(g immediate 6)" -v ag="$(g immediate 5)" -v ao="$(g immediate 4)" 'BEGIN{exit !(ap >= 2 && ag < 0.5 * ao)}' \
  && ok "without retries the service recovered after the stall; with 3 immediate retries it did not: 35 s after the stall ended goodput was $(g immediate 5) of $(g immediate 4) requests a second, with $(g immediate 6) attempts per request, and the backend had done $(g immediate 9) requests' work for callers who had already given up" \
  || bad "retry storm: none recovered $(g none 10); immediate recovered $(g immediate 10) (goodput $(g immediate 5) of $(g immediate 4), $(g immediate 6) attempts per request)"
[ "$(g budget 10)" = yes ] && [ "$(g breaker 10)" = yes ] && awk -v b="$(g budget 6)" 'BEGIN{exit !(b <= 1.15)}' \
  && ok "a 10% retry budget kept the same 3-retry policy at $(g budget 6) attempts per request and the service recovered; a circuit breaker in front of 3 immediate retries recovered too (it rejected $(g breaker 7) requests a second in the window after); backoff with jitter alone: recovered $(g backoff 10), $(g backoff 6) attempts per request" \
  || bad "budget recovered $(g budget 10) ($(g budget 6) attempts per request); breaker recovered $(g breaker 10); backoff recovered $(g backoff 10)"
[ "$(g shed 10)" = yes ] && awk -v w="$(g shed 9)" -v wi="$(g immediate 9)" 'BEGIN{exit !(w < 0.1 * wi)}' \
  && ok "with the same 3 immediate retries, a backend that sheds load (at most $MAXQ waiting, cancellation honoured) recovered, refused $(g shed 11) requests cheaply and did $(g shed 9) requests' wasted work against $(g immediate 9) without shedding" \
  || bad "shedding: recovered $(g shed 10), wasted $(g shed 9) against $(g immediate 9)"

section "3. Overload: $OVER requests a second (150% of capacity) for 30 s, no retries"
for q in unbounded shed; do
  se=""; [ $q = shed ] && se="MAXQ=$MAXQ HONOR_CANCEL=1"
  start "$se" "RETRIES=0 TIMEOUT_MS=1000"
  curl -sf "http://127.0.0.1:$PG/reset" >/dev/null
  k6run ov-$q MODE=open RATE=$OVER PREVUS=1000 MAXVUS=5000 URL=http://g14-gw:8080/api DURATION=30s
  curl -sf "http://127.0.0.1:$PG/series" > "$OUT/ov-$q-series.json"
  b=$(curl -sf "http://127.0.0.1:$PS/stats")
  read _ _ _ oo _ og _ _ _ _ _ _ _ _ _ _ <<< "$(AN window "$(winpath "$OUT/ov-$q-series.json")" 15 30)"
  read n rate avg med p95 p99 p999 mx drop vus failed dur <<< "$(sumf ov-$q)"
  echo "  $q queue: in the last 15 s offered $oo, goodput $og requests a second; backend completed $(echo "$b" | js 'd["completed"]'), of which $(echo "$b" | js 'd["wasted"]') for callers who had gone, shed $(echo "$b" | js 'd["shed"]'); user median $med ms, p99 $p99 ms; k6 dropped $drop"
  echo "$q $oo $og" >> "$OUT/ov.txt"
done
read _ _ gu <<< "$(grep '^unbounded ' "$OUT/ov.txt")"; read _ _ gs <<< "$(grep '^shed ' "$OUT/ov.txt")"
awk -v gu="$gu" -v gs="$gs" -v c="$CAP" 'BEGIN{exit !(gu <= 0.3 * c && gs >= 0.8 * c)}' \
  && ok "at 150% of capacity an unbounded queue let every request wait past the 1 s deadline (goodput $gu a second), while shedding beyond $MAXQ waiting kept goodput at $gs a second, near the capacity of $CAP" \
  || bad "overload: goodput unbounded $gu, shed $gs (capacity $CAP)"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
