#!/usr/bin/env bash
# K8 lab: does traffic reach new backends after a scale-out when clients hold long-lived connections? HAProxy 3.2.9 in
# front of four backends, two of them added 10 s into a 30 s run, eight keep-alive clients:
#   1. L4 (TCP) balancing, clients keep their connections
#   2. L4, clients reopen each connection after 5 s (a maximum connection age)
#   3. L7 (HTTP) balancing per request, clients keep their connections
# An analogue for any connection-level balancer (an NLB, Global Accelerator, a TCP proxy) against a request-level one.
# Needs Docker, bash and Python 3. Images: haproxy:3.2.9, nicolaka/netshoot:v0.9. Internal network k8-net; no host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
HA=haproxy:3.2.9; NS=nicolaka/netshoot:v0.9; NET=k8-net
CONT="k8-a k8-b k8-c k8-d k8-lb k8-client"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
cleanup() { docker rm -f $CONT >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; true; }

section "0. Four backends, HAProxy with an L4 and an L7 frontend"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
trap cleanup EXIT
for img in $HA $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker network create --internal $NET >/dev/null
for s in a b c d; do docker run -d --name k8-$s --network $NET -v "$(winpath "$HERE/k8"):/k8:ro" $NS python3 /k8/backend.py $s 8080 >/dev/null; done
docker run -d --name k8-lb --network $NET -v "$(winpath "$HERE/k8/haproxy.cfg"):/usr/local/etc/haproxy/haproxy.cfg:ro" $HA >/dev/null
docker run -d --name k8-client --network $NET -v "$(winpath "$HERE/k8"):/k8:ro" $NS sleep 3600 >/dev/null
for i in $(seq 1 40); do docker exec k8-client sh -c 'curl -s http://k8-lb:8002/ && curl -s http://k8-lb:8001/' 2>/dev/null | grep -q . && break; sleep 0.5; done
echo "  $(docker exec k8-lb haproxy -v 2>&1 | head -1 | tr -d '\r')"

section "1-3. Scale out from 2 to 4 backends after 10 s of a 30 s run, 8 keep-alive clients"
r1=$(docker exec k8-client python3 /k8/client.py k8-lb 8001 l4_pool 8 30 10 0 | tr -d '\r')
r2=$(docker exec k8-client python3 /k8/client.py k8-lb 8001 l4_pool 8 30 10 5 | tr -d '\r')
r3=$(docker exec k8-client python3 /k8/client.py k8-lb 8002 l7_pool 8 30 10 0 | tr -d '\r')
for r in "$r1" "$r2" "$r3"; do
  echo "$r" | js '"  %s, max connection age %s: %d requests, %d errors; share on the new backends in the last 10 s: %d%% %s; per 5-s window: %s" % ("L4 (TCP)" if d["backend"] == "l4_pool" else "L7 (HTTP)", ("%s s" % d["max_age"]) if d["max_age"] else "none", d["requests"], d["errors"], round(100 * d["new_share_last_third"]), d["by_backend_last_third"], d["new_share_per_5s"])'
done
echo "$r1 $r2 $r3" > out/k8-last.json
s1=$(echo "$r1" | js 'd["new_share_last_third"]'); s2=$(echo "$r2" | js 'd["new_share_last_third"]'); s3=$(echo "$r3" | js 'd["new_share_last_third"]')
"$PYH" -c "import sys; sys.exit(0 if $s1 < 0.05 and 0.3 <= $s2 <= 0.7 and 0.4 <= $s3 <= 0.6 else 1)" \
  && [ "$(echo "$r1" | js 'd["errors"]')" = 0 ] && [ "$(echo "$r3" | js 'd["errors"]')" = 0 ] \
  && ok "with L4 balancing the two new backends got $(echo "$s1" | awk '{print int($1*100)}')% of traffic 20 s after the scale-out (existing connections stay where they were); a 5-s maximum connection age moved $(echo "$s2" | awk '{print int($1*100)}')% to them; L7 balancing per request gave them $(echo "$s3" | awk '{print int($1*100)}')% with no reconnects" \
  || bad "rebalancing: $s1 $s2 $s3"

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
