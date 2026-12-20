#!/usr/bin/env bash
# G14 lab: timeouts, retries, retry budgets, circuit breakers, load shedding and a metastable failure.
# A gateway (gw/) turns each user request into one or more attempts against the G12 service (svc/), a pool of 4
# workers with a 10 ms mean service time. k6 2.4.0 sends open-model load to the gateway from inside a Docker network.
#   0. Setup: the backend's capacity, measured at saturation as in G12.
#   1. Timeouts from the latency distribution: one retry, attempt timeouts of 15, 50 and 200 ms at half of capacity
#      (with one retry the worst case is 2 x 50% = 100% of capacity, an edge on purpose).
#   2. A metastable failure: 70% of capacity for 60 s, a 3 s stall at 15 s, under seven policies: no retries; 3
#      immediate retries; 3 retries with exponential backoff and full jitter; 3 retries within a 10% retry budget;
#      3 retries behind a circuit breaker; 3 retries against a backend with a bounded queue; the same with
#      cancellation honoured. The service's queue is first in, first out and, unless stated, unbounded and
#      unaware of cancellation: the conditions under which retries can sustain an overload.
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
  docker run --rm --name g14-k6 --user "$(id -u):$(id -g)" --network $NET -v "$(winpath "$HERE/k6"):/scripts:ro" -v "$(winpath "$OUT"):/out" \
    "${envs[@]}" -e SUMMARY=/out/$name.json $K6 run --quiet /scripts/load.js >"$OUT/$name.log" 2>&1 \
    || echo "  (k6 exited non-zero for $name; see $OUT/$name.log)"
}
js() { "$PY" -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))' "$1" | tr -d '\015'; }
up() { for i in $(seq 1 30); do curl -sf "http://127.0.0.1:$1/$2" >/dev/null && return 0; sleep 0.5; done; bad "port $1 not ready"; exit 1; }
# summary fields: 1 requests 2 rate 3 avg 4 med 5 p95 6 p99 7 p99.9 8 max 9 dropped 10 vus_max 11 failed 12 duration
sumf() { AN summary "$(winpath "$OUT/$1.json")" | awk '{print $2, $4, $6, $8, $10, $12, $14, $16, $18, $20, $22, $24}'; }
SER() { winpath "$OUT/$1-series.json"; }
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
echo "  backend: 4 workers held $H ms on average at saturation: capacity about $CAP requests a second; the scenarios offer $LOAD (x$LOADF), $HALF (x0.5) and $OVER (x1.5)"

section "1. Timeouts from the latency distribution: one retry, $HALF requests a second"
for to in 200 50 15; do
  start "" "RETRIES=1 TIMEOUT_MS=$to"
  curl -sf "http://127.0.0.1:$PG/reset" >/dev/null
  k6run to-$to MODE=open RATE=$HALF PREVUS=200 MAXVUS=2000 URL=http://g14-gw:8080/api DURATION=30s
  curl -sf "http://127.0.0.1:$PG/series" > "$OUT/to-$to-series.json"
  b=$(curl -sf "http://127.0.0.1:$PS/stats")
  read okmed okp99 <<< "$(AN okq "$(winpath "$OUT/to-$to.json")")"
  read _ _ _ off _ good _ att _ per _ _ _ _ _ _ <<< "$(AN window "$(SER to-$to)" 0 40)"
  read col colw <<< "$(AN collapsed "$(SER to-$to)" 5 30)"
  succ=$(awk -v g="$good" -v o="$off" 'BEGIN{printf "%.2f", 100 * g / o}')
  wa=$(echo "$b" | js 'd["wasted"]')
  echo "  attempt timeout $to ms: $per attempts per request, $succ% succeeded; successful requests' median $okmed ms, p99 $okp99 ms; seconds with goodput under 10% of offered: $col of $colw; the service completed $wa attempts for callers who had gone"
  echo "$to $per $succ $okmed $okp99 $col $wa" >> "$OUT/to.txt"
done
read _ per200 s200 _ _ c200 _ <<< "$(grep '^200 ' "$OUT/to.txt")"; read _ per50 s50 _ _ c50 _ <<< "$(grep '^50 ' "$OUT/to.txt")"; read _ per15 s15 _ _ c15 w15 <<< "$(grep '^15 ' "$OUT/to.txt")"
awk -v a="$per200" -v b="$per15" -v sa="$s200" -v sb="$s15" -v c="$per50" -v c200="$c200" 'BEGIN{exit !(a <= 1.01 && sa >= 99.9 && c200 == 0 && c < b && b >= 1.15 && sb < 90)}' \
  && ok "a 200 ms timeout (well above the backend's tail) sent $per200 attempts per request and $s200% succeeded; 50 ms (near its p99) sent $per50; 15 ms (inside its normal latencies) sent $per15, only $s15% succeeded, and the service spent $c15 of 25 seconds with goodput under 10%, completing $w15 attempts nobody waited for" \
  || bad "timeouts: 200 ms $per200/$s200 (collapsed $c200 s), 50 ms $per50/$s50, 15 ms $per15/$s15"

section "2. A metastable failure: $LOAD requests a second for 60 s, a ${STALL_MS} ms stall at 15 s"
printf '  %-10s | %-15s | %-15s | %-15s | %-9s | %-8s %-7s | %-7s | %s\n' policy "before: offered" "during stall:" "20-40 s after:" "attempts" "breaker" "budget" "wasted" "recovered"
printf '  %-10s | %-15s | %-15s | %-15s | %-9s | %-8s %-7s | %-7s | %s\n' "" "/ goodput a s" "goodput a s" "offered/goodput" "per req." "rejected" "denied" "work" "after (s)"
for p in none immediate backoff budget breaker shedq shed; do
  case $p in
    none) se=""; ge="RETRIES=0";;
    immediate) se=""; ge="RETRIES=3";;
    backoff) se=""; ge="RETRIES=3 BACKOFF=exp JITTER=full";;
    budget) se=""; ge="RETRIES=3 BUDGET=0.1";;
    breaker) se=""; ge="RETRIES=3 BREAKER=on";;
    shedq) se="MAXQ=$MAXQ"; ge="RETRIES=3";;
    shed) se="MAXQ=$MAXQ HONOR_CANCEL=1"; ge="RETRIES=3";;
  esac
  start "$se" "$ge"
  r0=$(curl -sf "http://127.0.0.1:$PG/reset")
  k6run ms-$p MODE=open RATE=$LOAD PREVUS=800 MAXVUS=4000 URL=http://g14-gw:8080/api DURATION=60s &
  sleep 15; s0=$(curl -sf "http://127.0.0.1:$PS/stall?ms=$STALL_MS" | tr -d '\r\n'); wait
  curl -sf "http://127.0.0.1:$PG/series" > "$OUT/ms-$p-series.json"
  b=$(curl -sf "http://127.0.0.1:$PS/stats"); g=$(curl -sf "http://127.0.0.1:$PG/stats")
  if ! [[ "$s0" =~ ^[0-9]+$ && "$r0" =~ ^[0-9]+$ ]]; then bad "$p: the stall or reset request failed ('$s0', '$r0')"; continue; fi
  # seconds since the gateway's reset (both containers share the Docker VM's clock)
  T1=$(( (s0 - r0) / 1000 )); T2=$(( (s0 + STALL_MS - r0 + 999) / 1000 )); A1=$((T2 + 20))
  [ $A1 -lt 50 ] || { bad "$p: the after window would be empty (A1=$A1)"; continue; }
  read _ _ _ bo _ bg _ _ _ _ _ _ _ _ _ _ <<< "$(AN window "$(SER ms-$p)" 5 $T1)"
  read _ _ _ do_ _ dg _ _ _ _ _ _ _ _ _ _ <<< "$(AN window "$(SER ms-$p)" $T1 $T2)"
  read _ _ _ ao _ ag _ aa _ ap _ _ _ _ _ _ <<< "$(AN window "$(SER ms-$p)" $A1 58)"
  rec=$(AN recovery "$(SER ms-$p)" $T2 58)
  br=$(echo "$g" | js 'd["totals"][4]'); bd=$(echo "$g" | js 'd["totals"][5]'); bo_n=$(echo "$g" | js 'd["breaker_opened"]')
  wa=$(echo "$b" | js 'd["wasted"]'); sh=$(echo "$b" | js 'd["shed"]'); ca=$(echo "$b" | js 'd["cancelled"]')
  printf '  %-10s | %-15s | %-15s | %-15s | %-9s | %-8s %-7s | %-7s | %s\n' $p "$bo / $bg" "$dg" "$ao / $ag" "$ap" "$br" "$bd" "$wa" "$rec"
  echo "  $(printf '%-10s' '') timeline (offered/goodput/attempts a second): $(AN timeline "$(SER ms-$p)" 60 5)"
  [ "$p" = breaker ] && echo "  $(printf '%-10s' '') the breaker opened $bo_n time(s) and rejected $br requests in all"
  case $p in shed*) echo "  $(printf '%-10s' '') the service refused $sh attempts with 503 and stopped waiting for $ca whose callers had gone";; esac
  echo "$p $bo $bg $dg $ao $ag $ap $br $bd $wa $rec $sh $ca $bo_n" >> "$OUT/ms.txt"
done
# fields: 1 policy 2 before offered 3 before goodput 4 during goodput 5 after offered 6 after goodput 7 attempts/req 8 breaker rejected
#         9 budget denied 10 wasted 11 recovery seconds 12 shed 13 cancelled 14 breaker opened
g() { awk -v p="$1" -v f="$2" '$1 == p {print $f}' "$OUT/ms.txt"; }
dips=$(awk '{if ($4 < 0.5 * $2) n++} END{print n + 0}' "$OUT/ms.txt"); nsc=$(wc -l < "$OUT/ms.txt" | tr -d ' ')
[ "$dips" = 7 ] && [ "$nsc" = 7 ] && [ "$(g none 11)" != none ] && [ "$(g immediate 11)" = none ] && awk -v ap="$(g immediate 7)" -v ag="$(g immediate 6)" -v ao="$(g immediate 5)" 'BEGIN{exit !(ap >= 2 && ag < 0.5 * ao)}' \
  && ok "the stall cut goodput in all 7 scenarios; without retries the service was back $(g none 11) s after the stall ended; with 3 immediate retries it never came back: 20 to 40 s after the stall goodput was $(g immediate 6) of $(g immediate 5) requests a second, with $(g immediate 7) attempts per request, and the service had done $(g immediate 10) attempts' work for callers who had given up" \
  || bad "retry storm: dips $dips of $nsc; none recovered after $(g none 11) s; immediate recovered after $(g immediate 11) (goodput $(g immediate 6) of $(g immediate 5), $(g immediate 7) attempts per request)"
[ "$(g budget 11)" != none ] && [ "$(g breaker 11)" != none ] && [ "$(g backoff 11)" = none ] && awk -v b="$(g budget 7)" 'BEGIN{exit !(b <= 1.15)}' \
  && ok "backoff with full jitter did not help ($(g backoff 7) attempts per request, no recovery); a 10% retry budget kept the same policy at $(g budget 7) attempts per request and recovered $(g budget 11) s after the stall (no retries: $(g none 11) s); a circuit breaker recovered after $(g breaker 11) s, having opened $(g breaker 14) time(s) and rejected $(g breaker 8) requests" \
  || bad "backoff recovered $(g backoff 11); budget $(g budget 11) ($(g budget 7) attempts per request); breaker $(g breaker 11)"
[ "$(g shedq 11)" != none ] && [ "$(g shed 11)" != none ] && awk -v w="$(g shed 10)" -v wi="$(g immediate 10)" 'BEGIN{exit !(w < 0.1 * wi)}' \
  && ok "with the same 3 immediate retries, a bounded queue alone (at most $MAXQ waiting) recovered $(g shedq 11) s after the stall with $(g shedq 10) attempts of wasted work; with cancellation honoured too, $(g shed 11) s and $(g shed 10), against $(g immediate 10) without shedding" \
  || bad "shedding: bounded queue recovered $(g shedq 11) (wasted $(g shedq 10)); with cancellation $(g shed 11) (wasted $(g shed 10)); immediate wasted $(g immediate 10)"

section "3. Overload: $OVER requests a second (150% of capacity) for 30 s, no retries"
for q in unbounded shed; do
  se=""; [ $q = shed ] && se="MAXQ=$MAXQ HONOR_CANCEL=1"
  start "$se" "RETRIES=0 TIMEOUT_MS=1000"
  curl -sf "http://127.0.0.1:$PG/reset" >/dev/null
  k6run ov-$q MODE=open RATE=$OVER PREVUS=1000 MAXVUS=5000 URL=http://g14-gw:8080/api DURATION=30s &
  sleep 31; b=$(curl -sf "http://127.0.0.1:$PS/stats"); wait    # the service's counters at the end of the load
  curl -sf "http://127.0.0.1:$PG/series" > "$OUT/ov-$q-series.json"
  read _ _ _ oo _ og _ _ _ _ _ _ _ _ _ _ <<< "$(AN window "$(SER ov-$q)" 15 30)"
  read okmed okp99 <<< "$(AN okq "$(winpath "$OUT/ov-$q.json")")"
  read n rate avg med p95 p99 p999 mx drop vus failed dur <<< "$(sumf ov-$q)"
  echo "  $q queue: in the last 15 s offered $oo, goodput $og requests a second; by the end of the load the service had completed $(echo "$b" | js 'd["completed"]') requests, $(echo "$b" | js 'd["wasted"]') of them for callers who had gone, and shed $(echo "$b" | js 'd["shed"]'); successful requests' median $okmed ms, p99 $okp99 ms; k6 dropped $drop"
  echo "$q $oo $og" >> "$OUT/ov.txt"
done
read _ _ gu <<< "$(grep '^unbounded ' "$OUT/ov.txt")"; read _ _ gs <<< "$(grep '^shed ' "$OUT/ov.txt")"
awk -v gu="$gu" -v gs="$gs" -v c="$CAP" 'BEGIN{exit !(gu <= 0.3 * c && gs >= 0.8 * c)}' \
  && ok "at 150% of capacity an unbounded queue let every request wait past the 1 s deadline (goodput $gu a second), while shedding beyond $MAXQ waiting kept goodput at $gs a second, about the capacity of $CAP" \
  || bad "overload: goodput unbounded $gu, shed $gs (capacity $CAP)"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
