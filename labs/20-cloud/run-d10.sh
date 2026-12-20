#!/usr/bin/env bash
# D10 lab: resilience without an AWS account (DECISIONS.md D-016). What can be computed or measured honestly:
#   1. A two-Region warm standby planned with the AWS provider (hashicorp/aws 6.74.0) and dummy credentials: Auto Scaling
#      groups across three AZs (the primary sized for static stability), ALBs, a DynamoDB global table, Route 53
#      failover; what plan does not check (desired capacity above the maximum).
#   2. Static stability as an analogue: three capacity-limited backends ("zones") behind HAProxy under open-loop load at
#      50%, 67% and 80% of total capacity; one zone is taken away abruptly (net/d10-*.py, net/d10-haproxy.cfg).
#   3. Computed: capacity to pre-provision per number of AZs, availability of serial and redundant dependencies, and
#      the standby Region's quota for taking the whole load.
# Needs Docker, bash and Python 3. Images: hashicorp/terraform:1.17.1, haproxy:3.2.9, nicolaka/netshoot:v0.9. No host
# ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; HA=haproxy:3.2.9; NS=nicolaka/netshoot:v0.9; CACHE=d1-tfcache; NET=d10-net
OUT="$HERE/out/d10-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d10.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d10.py")" "$@" | tr -d '\r'; }
CONT="d10-tf d10-a d10-b d10-c d10-lb d10-client"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d10-tf -v "$(winpath "$OUT/resilience"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         if [ "$(cat "$OUT/plan-$n.rc")" = 2 ]; then tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; fi; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d10.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d10.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "a Docker network named $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
for img in $TF $HA $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/resilience" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r')"

section "1. Two Regions, warm standby, planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan ok; plan bad desired_over_max=true
echo "  default: exit code $(cat "$OUT/plan-ok.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-ok.log"): $(sum ok 'd["creates"]')"
echo "  Auto Scaling groups: $(sum ok 'd["asgs"]'); global table replicas: $(sum ok 'd["replicas"]'); failover records: $(sum ok 'd["failover"]')"
echo "  desired capacity 9 with a maximum of 6: exit code $(cat "$OUT/plan-bad.rc"), primary group planned as $(sum bad 'd["asgs"]["primary"]')"
[ "$(cat "$OUT/plan-ok.rc")" = 2 ] && [ "$(sum ok 'd["asgs"]["primary"]["desired"]')" = 6 ] && [ "$(sum ok 'd["asgs"]["primary"]["subnets"]')" = 3 ] \
   && [ "$(sum ok 'd["replicas"]')" = "['eu-central-1']" ] && [ "$(sum ok 'd["failover"]')" = "['PRIMARY', 'SECONDARY']" ] \
  && ok "planned a primary Region sized to lose an AZ (6 instances across 3 AZs for a load needing 4), a scaled-down standby Region (3), a DynamoDB global table in both and Route 53 failover between them ($(sum ok 'd["total"]') resources) with no account" \
  || bad "resilience plan: $(sum ok 'd["creates"]')"
[ "$(cat "$OUT/plan-bad.rc")" = 2 ] && [ "$(sum bad 'd["asgs"]["primary"]["desired_within"]')" = False ] \
  && ok "plan accepted a desired capacity of 9 for a group whose maximum is 6 (exit code 2); EC2 Auto Scaling requires minimum <= desired <= maximum, so only the API call would refuse it" \
  || bad "desired over max: exit $(cat "$OUT/plan-bad.rc")"

section "2. Losing one of three zones at 50%, 67% and 80% utilisation (analogue)"
docker network create --internal $NET >/dev/null
for z in a b c; do docker run -d --name d10-$z --network $NET -v "$(winpath "$HERE/net"):/net:ro" $NS python3 /net/d10-backend.py az-$z 0.1 >/dev/null; done
docker run -d --name d10-lb --network $NET -v "$(winpath "$HERE/net/d10-haproxy.cfg"):/usr/local/etc/haproxy/haproxy.cfg:ro" $HA >/dev/null
docker run -d --name d10-client --network $NET -v "$(winpath "$HERE/net"):/net:ro" $NS sleep 3600 >/dev/null
up=""; for i in $(seq 1 40); do up=$(docker exec d10-client sh -c 'echo "show servers state azs" | nc -w 1 d10-lb 9999' 2>/dev/null | awk 'NR>2 && $6 == 2' | wc -l | tr -d ' \r'); [ "$up" = 3 ] && break; sleep 0.5; done
echo "  zones up behind the load balancer: $up of 3 (each about 100 requests a second: 10 at a time, 0.1 s each)"
: > "$OUT/analogue.log"
for r in 150 200 240; do
  echo "RATE $r" >> "$OUT/analogue.log"
  docker exec d10-client python3 /net/d10-load.py http://d10-lb/ $r 16 6 1 d10-lb azs/az-c 2>&1 | tr -d '\r' >> "$OUT/analogue.log"
  docker exec d10-client sh -c 'echo "set server azs/az-c state ready" | nc -w 1 d10-lb 9999' >/dev/null; sleep 3
done
a=$(py analogue "$(winpath "$OUT/analogue.log")"); echo "$a" > "$OUT/analogue.json"
echo "$a" | js '"\n".join("  %d requests a second (%d%% of three zones, %d%% of the two left): before %s ok, p99 %ss; in flight on the lost zone: %s failed; after: %s ok, p50 %ss, p99 %ss, errors %s" % (r["rate"], 100 * r["utilisation_before"], 100 * r["utilisation_after"], r["before"]["ok_share"], r["before"]["p99"], r["during"]["requests"] - r["during"]["ok"], r["after"]["ok_share"], r["after"]["p50"], r["after"]["p99"], r["after"]["errors"]) for r in d["runs"])'
ac=$(echo "$a" | js '(lambda r: r[0]["after"]["ok_share"] == 1.0 and r[0]["after"]["p99"] < 0.15 and r[1]["after"]["ok_share"] == 1.0 and r[1]["after"]["p99"] > r[0]["after"]["p99"] and r[2]["after"]["ok_share"] < 0.97 and r[2]["after"]["p50"] > 0.5 and all(x["before"]["ok_share"] == 1.0 for x in r))(d["runs"])')
[ "$up" = 3 ] && [ "$ac" = True ] \
  && ok "at 50% load losing a zone changed nothing; at 67% nothing failed but latency rose (the survivors ran full); at 80% the survivors were over capacity: $(echo "$a" | js 'round((1 - d["runs"][2]["after"]["ok_share"]) * 100, 1)')% of requests were shed with 503 and the median waited $(echo "$a" | js 'd["runs"][2]["after"]["p50"]') s: static stability means running at most (N-1)/N of capacity" \
  || bad "analogue: $(echo "$a" | js '[(r["rate"], r["after"]) for r in d["runs"]]')"

section "3. Static stability, availability and quotas (computed)"
c=$(py compute); echo "$c" > "$OUT/compute.json"
echo "$c" | js '"\n".join("  %d AZs: %d per AZ, %d instances in all, for a load needing %d (%d%% extra); run at most %d%% of capacity" % (s["azs"], s["per_az"], s["total"], s["lean"], round(100 * s["extra"]), round(100 * s["max_utilisation"])) for s in d["static"])'
echo "$c" | js '"\n".join("  %-38s %.5f%%, about %s minutes a year down" % (x["case"], 100 * x["availability"], x["minutes_per_year"]) for x in d["availability"])'
echo "  (the whitepaper calls such products a rough order of magnitude: real dependencies often beat their published figures)"
echo "$c" | js '"  standby Region: %d instances (%d vCPUs) running; taking the whole load needs %d instances, %d vCPUs, within its own quotas" % (d["quota"]["standby_instances"], d["quota"]["standby_vcpus"], d["quota"]["full_load_instances"], d["quota"]["needed_vcpus_after_failover"])'
[ "$(echo "$c" | js '[s["total"] for s in d["static"]]')" = "[8, 6, 8, 6]" ] \
  && ok "static stability for a load of 4 instances: 8 across 2 AZs, 6 across 3, 8 across 4 (rounding), 6 across 6; the more AZs, the smaller the margin each must carry" \
  || bad "static stability: $(echo "$c" | js 'd["static"]')"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
