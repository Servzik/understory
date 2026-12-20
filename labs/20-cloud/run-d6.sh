#!/usr/bin/env bash
# D6 lab: load balancers without an AWS account (DECISIONS.md D-016). What can be computed or measured honestly:
#   1. An ALB, an NLB and a GWLB with target groups planned with the AWS provider (hashicorp/aws 6.74.0) and dummy
#      credentials; which documented constraints plan enforces and which it does not.
#   2. to 4. An analogue on a Docker network with no outside access: HAProxy (mode http for an ALB, mode tcp for an NLB)
#      in front of three Python backends (net/d6-backend.py): what makes a 502, a 503 and a 504; how a target sees the
#      client (X-Forwarded-For, plain TCP, PROXY protocol v2); draining and its expiry. HAProxy is not an ALB: every
#      result is compared with what AWS documents, and where they differ the chapter says so.
#   5. Cross-zone load balancing: per-target shares from the documented rule, checked against AWS's worked example.
# Needs Docker, bash and Python 3. Images: hashicorp/terraform:1.17.1, haproxy:3.2.9, nicolaka/netshoot:v0.9. The AWS
# provider comes from the Docker volume d1-tfcache (tf/lb has its lock file). No host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; HA=haproxy:3.2.9; NS=nicolaka/netshoot:v0.9; CACHE=d1-tfcache; NET=d6-net
OUT="$HERE/out/d6-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d6.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d6.py")" "$@" | tr -d '\r'; }
CONT="d6-tf d6-b1 d6-b2 d6-b3 d6-lb d6-client"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d6-tf -v "$(winpath "$OUT/lb"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         if [ "$(cat "$OUT/plan-$n.rc")" = 2 ]; then tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; fi; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }
C() { docker exec d6-client "$@" | tr -d '\r'; }
admin() { C sh -c "echo '$1' | nc -w 1 d6-lb 9999" >/dev/null; }
code() { C curl -s -o /dev/null -m 20 -w '%{http_code} %{time_total}' "$@"; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d6.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d6.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "a Docker network named $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
for img in $TF $HA $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/lb" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r'); $(docker run --rm $HA haproxy -v 2>&1 | head -1 | tr -d '\r')"

section "1. ALB, NLB and GWLB planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan ok; plan dereg dereg=4000; plan one one_subnet=true; plan lor lor_slow=true; plan nlbslow nlb_slow=true
echo "  default: exit code $(cat "$OUT/plan-ok.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-ok.log"): $(sum ok 'd["creates"]')"
echo "  target groups: $(sum ok 'd["target_groups"]')"
derr=$(grep -o 'expected deregistration_delay to be at between (0) and (3600), got 4000' "$OUT/plan-dereg.log" | head -1)
echo "  deregistration delay 4000 s: exit code $(cat "$OUT/plan-dereg.rc"): ${derr:-no such error}"
echo "  ALB in one subnet: exit code $(cat "$OUT/plan-one.rc") (subnets planned: $(sum one 'd["subnets"]["lab-alb"]'))"
echo "  least outstanding requests with slow start: exit code $(cat "$OUT/plan-lor.rc") ($(sum lor 'd["target_groups"]["lab-web"]["load_balancing_algorithm_type"]'), slow start $(sum lor 'd["target_groups"]["lab-web"]["slow_start"]') s)"
echo "  slow start on the NLB's TCP target group: exit code $(cat "$OUT/plan-nlbslow.rc") (slow start $(sum nlbslow 'd["target_groups"]["lab-tcp"]["slow_start"]') s)"
[ "$(cat "$OUT/plan-ok.rc")" = 2 ] && [ "$(sum ok 'd["load_balancers"]')" = "['application', 'gateway', 'network']" ] && [ "$(sum ok 'd["total"]')" = 9 ] \
  && ok "planned an ALB, an NLB and a GWLB with a target group and listener each (9 resources) with no account" \
  || bad "load balancer plan: exit $(cat "$OUT/plan-ok.rc"), $(sum ok 'd["creates"]')"
[ "$(cat "$OUT/plan-dereg.rc")" = 1 ] && [ -n "$derr" ] && [ "$(cat "$OUT/plan-one.rc")$(cat "$OUT/plan-lor.rc")$(cat "$OUT/plan-nlbslow.rc")" = 222 ] \
  && ok "plan enforced the deregistration delay's range (exit code 1) but planned an ALB in one subnet, least outstanding requests with slow start, and slow start on an NLB target group (exit code 2 each), all of which AWS's documentation rules out" \
  || bad "plan checks: dereg $(cat "$OUT/plan-dereg.rc"), one subnet $(cat "$OUT/plan-one.rc"), lor+slow $(cat "$OUT/plan-lor.rc"), nlb slow $(cat "$OUT/plan-nlbslow.rc")"

section "2. The analogue: what makes a 502, a 503 and a 504"
docker network create --internal $NET >/dev/null
for b in b1 b2 b3; do docker run -d --name d6-$b --network $NET -v "$(winpath "$HERE/net"):/net:ro" $NS python3 /net/d6-backend.py $b >/dev/null; done
docker run -d --name d6-lb --network $NET -v "$(winpath "$HERE/net/d6-haproxy.cfg"):/usr/local/etc/haproxy/haproxy.cfg:ro" $HA >/dev/null
docker run -d --name d6-client --network $NET $NS sleep 3600 >/dev/null
up=""; for i in $(seq 1 40); do up=$(C sh -c 'echo "show servers state web" | nc -w 1 d6-lb 9999' 2>/dev/null | awk 'NR>2 && $6 == 2' | wc -l); [ "$up" = 3 ] && break; sleep 0.5; done
echo "  backends up behind HAProxy: $up of 3"
r200=$(code http://d6-lb/ok); r504=$(code "http://d6-lb/slow?s=5"); r502a=$(code http://d6-lb/reset); r502b=$(code http://d6-lb/garbage)
echo "  /ok: $r200; target slower than the 3 s server timeout: $r504; target resets the connection: $r502a; malformed response: $r502b"
for b in b1 b2 b3; do docker exec d6-$b sh -c 'echo down > /tmp/health'; done
for i in $(seq 1 20); do [ "$(C sh -c 'echo "show servers state web" | nc -w 1 d6-lb 9999' | awk 'NR>2 && $6 == 2' | wc -l)" = 0 ] && break; sleep 0.5; done
r503a=$(code http://d6-lb/ok)
for b in b1 b2 b3; do docker exec d6-$b sh -c 'echo up > /tmp/health'; done
for i in $(seq 1 20); do [ "$(C sh -c 'echo "show servers state web" | nc -w 1 d6-lb 9999' | awk 'NR>2 && $6 == 2' | wc -l)" = 3 ] && break; sleep 0.5; done
for b in b1 b2 b3; do admin "set server web/$b state maint"; done
r503b=$(code http://d6-lb/ok)
for b in b1 b2 b3; do admin "set server web/$b state ready"; done
echo "  every target failing its health check: ${r503a%% *} (an ALB fails open instead); no target in service: ${r503b%% *}"
t504=${r504#* }
[ "$up" = 3 ] && [ "${r200%% *}" = 200 ] && [ "${r504%% *}" = 504 ] && "$PYH" -c "import sys; sys.exit(0 if 2.9 <= $t504 <= 3.5 else 1)" \
   && [ "${r502a%% *}" = 502 ] && [ "${r502b%% *}" = 502 ] && [ "${r503a%% *}" = 503 ] && [ "${r503b%% *}" = 503 ] \
  && ok "a slow target gave a 504 when the server timeout expired (after $t504 s), a reset connection and a malformed response gave 502s, and no usable target gave 503s; AWS documents the same causes for an ALB's 502 and 504, but an ALB answers 503 only with no registered targets: when all targets fail health checks it fails open" \
  || bad "status codes: up $up; $r200 / $r504 / $r502a / $r502b / $r503a / $r503b"

section "3. The analogue: what the target sees as the client"
cip=$(C sh -c "ip -4 -o addr show eth0 | awk '{print \$4}' | cut -d/ -f1"); lip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' d6-lb | tr -d '\r')
h=$(C curl -s http://d6-lb/ok); t1=$(C sh -c 'echo | nc -w 2 d6-lb 9000'); t2=$(C sh -c 'echo | nc -w 2 d6-lb 9001')
echo "  client $cip, load balancer $lip"
echo "  HTTP (like an ALB):          $h"
echo "  TCP, no PROXY protocol:      $t1"
echo "  TCP with PROXY protocol v2:  $t2"
echo "$h" | grep -q "peer=$lip xff=$cip" && echo "$t1" | grep -q "peer=$lip$" && echo "$t2" | grep -q "peer=$lip proxied-client=$cip" \
  && ok "behind the HTTP proxy the target saw the proxy's address and the client in X-Forwarded-For; behind the TCP proxy it saw only the proxy, until PROXY protocol v2 carried the client's address (an NLB with client IP preservation off behaves like the TCP case, AWS documents)" \
  || bad "client address: http '$h', tcp '$t1', pp '$t2'"

section "4. The analogue: draining and its expiry"
# the slow request runs from the host as a background docker exec (a background job inside the container's shell did
# not start reliably in run 1); it is confirmed in flight on the long backend before b1 is drained
slow() { (docker exec d6-client sh -c 'curl -s -m 20 -H "x-target: b1" -w " %{http_code} %{time_total}" "http://d6-lb:81/slow?s=6"; echo " curl_exit=$?"' | tr -d '\r' > "$1" 2>&1 &); }
inflight_n() { C sh -c 'echo "show sess" | nc -w 1 d6-lb 9999' | grep -c "be=long"; }
slow "$OUT/inflight.txt"
for i in $(seq 1 20); do [ "$(inflight_n)" -ge 1 ] && break; sleep 0.2; done; f1=$(inflight_n)
admin "set server long/b1 state drain"
dist=$(C sh -c 'for i in 1 2 3 4 5 6; do curl -s http://d6-lb:81/ok | cut -d" " -f1; done | sort | uniq -c | tr -s " " | tr "\n" ";"')
for i in $(seq 1 20); do grep -q curl_exit "$OUT/inflight.txt" 2>/dev/null && break; sleep 0.5; done
inflight=$(tr "\n" " " < "$OUT/inflight.txt" | tr -s " ")
echo "  b1 draining with a 6 s request in flight ($f1 session on the backend): new requests went to [$dist]; the in-flight request ended: $inflight"
admin "set server long/b1 state ready"; sleep 2
slow "$OUT/cut.txt"
for i in $(seq 1 20); do [ "$(inflight_n)" -ge 1 ] && break; sleep 0.2; done; f2=$(inflight_n)
admin "set server long/b1 state drain"; sleep 2; admin "shutdown sessions server long/b1"
for i in $(seq 1 20); do grep -q curl_exit "$OUT/cut.txt" 2>/dev/null && break; sleep 0.5; done
cut=$(tr "\n" " " < "$OUT/cut.txt" | tr -s " ")
echo "  the same, with the drain period ending after 2 s (sessions shut down; $f2 session in flight): the request ended: $cut"
admin "set server long/b1 state ready"
[ "$f1" -ge 1 ] && [ "$f2" -ge 1 ] && echo "$dist" | grep -qv "b1" && echo "$inflight" | grep -q "b1 slow done 200" && echo "$cut" | grep -q "curl_exit=52" \
  && ok "draining sent no new requests to b1 while its in-flight request finished (200 from b1); when the drain period ended first, the request was cut (HAProxy closed the connection, curl exit 52; AWS documents a 502 from an ALB in that case)" \
  || bad "draining: sessions $f1/$f2, [$dist], in flight '$inflight', cut '$cut'"

section "5. Cross-zone load balancing (computed from the documented rule)"
z=$(py crosszone); echo "$z" > "$OUT/crosszone.json"
echo "  AWS's example, 2 targets in AZ A and 8 in AZ B: on $(echo "$z" | js '[round(x * 100, 2) for x in d["doc"]["on"]]')% per target; off $(echo "$z" | js '[round(x * 100, 2) for x in d["doc"]["off"]]')% (A, B)"
echo "$z" | js '"\n".join("  targets per AZ %s: on %s%%; off %s%%, busiest target %.1fx the quietest" % (r["layout"], [round(x * 100, 1) for x in r["on"]], [round(x * 100, 1) for x in r["off"]], r["max_over_min_off"]) for r in d["other"])'
[ "$(echo "$z" | js 'd["doc"]["match"]')" = True ] && [ "$(echo "$z" | js 'd["other"][0]["max_over_min_off"]')" = 3.0 ] \
  && ok "the rule reproduced AWS's example (10% each with cross-zone on; 25% and 6.25% with it off), and with 1 and 3 targets in two AZs, turning it off made the lone target carry 3 times the load of each of the others" \
  || bad "cross-zone: $(echo "$z" | js 'd["doc"]')"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
