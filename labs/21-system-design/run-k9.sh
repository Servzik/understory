#!/usr/bin/env bash
# K9 lab: one customer limited to 100 requests a second across three gateway replicas, offered 200 a second (open loop).
#   1. Each replica enforces the full limit locally (a common mistake)
#   2. Each enforces a third of it, requests spread round robin
#   3. The same, but the customer is pinned to one replica (source hashing)
#   4. A shared counter service, then the counter stopped: fail open against fail closed
# Needs Docker, bash and Python 3. Images: haproxy:3.2.9, nicolaka/netshoot:v0.9. Internal network k9-net; no host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
HA=haproxy:3.2.9; NS=nicolaka/netshoot:v0.9; NET=k9-net; LIMIT=100; RATE=200; SECS=11
CONT="k9-g1 k9-g2 k9-g3 k9-counter k9-lb k9-client"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
cleanup() { docker rm -f $CONT >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; true; }
gateways() {   # MODE: (re)start the three replicas in this mode
  docker rm -f k9-g1 k9-g2 k9-g3 >/dev/null 2>&1
  for g in g1 g2 g3; do docker run -d --name k9-$g --network $NET -v "$(winpath "$HERE/k9"):/k9:ro" $NS python3 /k9/gateway.py $g "$1" $LIMIT 3 k9-counter >/dev/null; done
  for i in $(seq 1 40); do [ "$(docker exec k9-client sh -c 'for g in g1 g2 g3; do curl -s -m 1 -o /dev/null -w "%{http_code}\n" http://k9-$g:8080/; done' 2>/dev/null | grep -c '200\|429')" = 3 ] && break; sleep 0.5; done
  sleep 2   # let the buckets refill after the readiness probes
}
load() { docker exec k9-client python3 /k9/client.py "http://k9-lb:$1/" $RATE $SECS | tr -d '\r'; }
fmt() { echo "$1" | js '"offered %s/s, admitted %s/s, limited %s/s, errors %s; admitted p50 %s ms, p99 %s ms" % (d["offered_per_s"], d["admitted_per_s"], d["limited_per_s"], d["errors"], d["p50_ms"], d["p99_ms"])'; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
trap cleanup EXIT
for img in $HA $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker network create --internal $NET >/dev/null
docker run -d --name k9-client --network $NET -v "$(winpath "$HERE/k9"):/k9:ro" $NS sleep 3600 >/dev/null
docker run -d --name k9-counter --network $NET -v "$(winpath "$HERE/k9"):/k9:ro" $NS python3 /k9/counter.py 8090 >/dev/null
gateways local_full
docker run -d --name k9-lb --network $NET -v "$(winpath "$HERE/k9/haproxy.cfg"):/usr/local/etc/haproxy/haproxy.cfg:ro" $HA >/dev/null
for i in $(seq 1 40); do docker exec k9-client curl -s http://k9-lb:8001/ >/dev/null 2>&1 && break; sleep 0.5; done
echo "  limit $LIMIT/s for the customer, offered $RATE/s for $SECS s (first second ignored), three replicas"

section "1. Local buckets with the full limit on each replica"
r1=$(load 8001); echo "  $(fmt "$r1")"
section "2. Local buckets with a third of the limit, round robin"
gateways local_split; r2=$(load 8001); echo "  $(fmt "$r2")"
section "3. Local buckets with a third of the limit, customer pinned to one replica"
r3=$(load 8002); echo "  $(fmt "$r3")"
section "4. A shared counter; then the counter stopped"
gateways shared_open; r4=$(load 8001); echo "  shared counter:              $(fmt "$r4")"
docker stop -t 1 k9-counter >/dev/null
r5=$(load 8001); echo "  counter down, fail open:     $(fmt "$r5")"
# the replicas resolve the counter when they start, so start the fail-closed ones while it is up, then stop it again
docker start k9-counter >/dev/null; sleep 1
gateways shared_closed; docker stop -t 1 k9-counter >/dev/null
r6=$(load 8001); echo "  counter down, fail closed:   $(fmt "$r6")"
echo "$r1 $r2 $r3 $r4 $r5 $r6" > out/k9-last.json
a() { echo "$1" | js 'd["admitted_per_s"]'; }
"$PYH" -c "
a1,a2,a3,a4,a5,a6=$(a "$r1"),$(a "$r2"),$(a "$r3"),$(a "$r4"),$(a "$r5"),$(a "$r6")
import sys
ok = a1 > 1.8*$LIMIT and 0.85*$LIMIT <= a2 <= 1.15*$LIMIT and 0.25*$LIMIT <= a3 <= 0.45*$LIMIT and 0.85*$LIMIT <= a4 <= 1.15*$LIMIT and a5 > 1.8*$LIMIT and a6 < 0.05*$LIMIT
sys.exit(0 if ok else 1)" \
  && ok "the full limit on each replica admitted $(a "$r1")/s (the limit times three, capped by what was offered); a third per replica admitted $(a "$r2")/s when spread evenly but $(a "$r3")/s when the customer was pinned to one replica; the shared counter admitted $(a "$r4")/s, and with the counter down fail-open admitted $(a "$r5")/s while fail-closed admitted $(a "$r6")/s" \
  || bad "admitted: $(a "$r1") $(a "$r2") $(a "$r3") $(a "$r4") $(a "$r5") $(a "$r6")"

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
