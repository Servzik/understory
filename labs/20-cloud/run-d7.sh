#!/usr/bin/env bash
# D7 lab: DNS and edge without an AWS account (DECISIONS.md D-016). What can be computed or measured honestly:
#   1. Route 53 (alias, failover with a health check, weighted, latency), CloudFront (S3 behind origin access control,
#      the ALB behind a secret header, two cache policies) and a WAF web ACL planned with the AWS provider
#      (hashicorp/aws 6.74.0) and dummy credentials; which documented rules plan enforces.
#   2. and 3. DNS failover end to end as an analogue (BIND, a health checker, Unbound; net/d7-failover.sh), checked
#      against a model built from the documented pieces, and the model applied to Route 53's settings.
#   4. and 5. An edge cache as an analogue (nginx proxy_cache; net/d7-cache.sh): cache hit ratios for three cache keys,
#      stale content until the TTL, and versioned names; invalidation paths per month (computed).
# Needs Docker, bash and Python 3. Images: hashicorp/terraform:1.17.1 and handbook-edge-lab:1, built from
# edge.Dockerfile (Debian trixie-slim with BIND, Unbound, nginx). No host ports; the analogues use loopback addresses
# inside one container (NET_ADMIN for the extra loopback addresses).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; EDGE=handbook-edge-lab:1; CACHE=d1-tfcache
OUT="$HERE/out/d7-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d7.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d7.py")" "$@" | tr -d '\r'; }
CONT="d7-tf d7-dns d7-cache"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d7-tf -v "$(winpath "$OUT/edge"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         if [ "$(cat "$OUT/plan-$n.rc")" = 2 ]; then tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; fi; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d7.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d7.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
trap cleanup EXIT
docker image inspect $TF >/dev/null 2>&1 || docker pull -q $TF >/dev/null || { bad "cannot pull $TF"; exit 1; }
docker image inspect $EDGE >/dev/null 2>&1 || docker build -q -t $EDGE -f "$(winpath "$HERE/edge.Dockerfile")" "$(winpath "$HERE")" >/dev/null || { bad "cannot build $EDGE"; exit 1; }
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/edge" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r')"

section "1. Route 53, CloudFront and WAF planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan ok; plan cname apex_cname=true; plan aliasttl alias_ttl=true; plan hc hc_interval=20; plan rate rate=5
echo "  default: exit code $(cat "$OUT/plan-ok.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-ok.log"): $(sum ok 'd["creates"]')"
echo "  records by routing policy: $(sum ok 'd["records_by_policy"]'); apex: $(sum ok 'd["apex"]')"
e1=$(grep -c 'Conflicting configuration arguments' "$OUT/plan-aliasttl.log"); e2=$(grep -o 'expected request_interval to be one of \[10 30\], got 20' "$OUT/plan-hc.log" | head -1)
e3=$(grep -o 'expected rule.0.statement.0.rate_based_statement.0.limit to be in the range (10 - 2000000000), got 5' "$OUT/plan-rate.log" | head -1)
echo "  CNAME at the zone apex: exit code $(cat "$OUT/plan-cname.rc"), apex planned as $(sum cname 'd["apex"]')"
echo "  alias record with a TTL: exit code $(cat "$OUT/plan-aliasttl.rc") (Conflicting configuration arguments: $e1)"
echo "  health check every 20 s: exit code $(cat "$OUT/plan-hc.rc"): ${e2:-no such error}"
echo "  WAF rate limit 5: exit code $(cat "$OUT/plan-rate.rc"): ${e3:-no such error}"
[ "$(cat "$OUT/plan-ok.rc")" = 2 ] && [ "$(sum ok 'd["records_by_policy"]')" = "{'failover': 2, 'latency': 2, 'simple': 1, 'weighted': 2}" ] && [ "$(sum ok 'd["apex"]["alias"]')" = True ] \
  && ok "planned a hosted zone with an alias at the apex, failover, weighted and latency records and a health check, a CloudFront distribution with two origins and cache policies, and a WAF web ACL in us-east-1 ($(sum ok 'd["total"]') resources) with no account" \
  || bad "edge plan: exit $(cat "$OUT/plan-ok.rc"), $(sum ok 'd["creates"]')"
[ "$(cat "$OUT/plan-cname.rc")" = 2 ] && [ "$(sum cname 'd["apex"]["type"]')" = CNAME ] && [ "$(cat "$OUT/plan-aliasttl.rc")" = 1 ] && [ "$e1" -ge 1 ] \
   && [ "$(cat "$OUT/plan-hc.rc")" = 1 ] && [ -n "$e2" ] && [ "$(cat "$OUT/plan-rate.rc")" = 1 ] && [ -n "$e3" ] \
  && ok "plan refused an alias with a TTL, a 20 s health check interval and a WAF limit of 5 (exit code 1 each), but planned a CNAME at the zone apex (exit code 2), which DNS forbids and Route 53 documents it cannot create" \
  || bad "plan checks: cname $(cat "$OUT/plan-cname.rc"), alias ttl $(cat "$OUT/plan-aliasttl.rc"), hc $(cat "$OUT/plan-hc.rc"), rate $(cat "$OUT/plan-rate.rc")"

section "2. The analogue: DNS failover end to end"
docker run --rm --name d7-dns --cap-add NET_ADMIN -v "$(winpath "$HERE/net"):/net:ro" $EDGE bash /net/d7-failover.sh 1 3 5 1 3 20 2 3 10 > "$OUT/failover.log" 2>&1
head -1 "$OUT/failover.log" | sed 's/^/  /'
f=$(py failover "$(winpath "$OUT/failover.log")"); echo "$f" > "$OUT/failover.json"
echo "$f" | js '"\n".join("  probe every %gs, %d failures, TTL %ds: record switched %.1fs after the failure, the client saw it at %.1fs (model: %g-%gs and %g-%gs)" % (r["interval"], r["threshold"], r["ttl"], r["detect"], r["client"], r["model"]["detect_min"], r["model"]["detect_max"], r["model"]["client_min"], r["model"]["client_max"]) for r in d["runs"])'
fc=$(echo "$f" | js 'len(d["runs"]) == 3 and all(r["within"] for r in d["runs"])')
[ "$fc" = True ] \
  && ok "in all three settings the switch came within the probe model's window and the client saw it within the cache window: what the client waits for is detection plus whatever the resolver cache still holds" \
  || bad "failover: $(echo "$f" | js 'd["runs"]')"

section "3. Route 53's settings in the same model (computed)"
echo "$f" | js '"\n".join("  %-45s detect %3g-%3gs; clients switched %3g-%3gs after the failure" % (r["case"], r["detect_min"], r["detect_max"], r["client_min"], r["client_max"]) for r in d["route53"])'
echo "  (Route 53 also needs 18% or fewer of its health checkers to report the endpoint healthy; clients that cache DNS themselves add more)"

section "4. The analogue: what the cache key does to the hit ratio"
docker run --rm --name d7-cache -v "$(winpath "$HERE/net"):/net:ro" $EDGE bash /net/d7-cache.sh > "$OUT/cache.log" 2>&1
head -1 "$OUT/cache.log" | sed 's/^/  /'
k1=$(awk '/port=8081/{split($3,a,"=");print a[2]}' "$OUT/cache.log"); k2=$(awk '/port=8082/{split($3,a,"=");print a[2]}' "$OUT/cache.log"); k3=$(awk '/port=8083/{split($3,a,"=");print a[2]}' "$OUT/cache.log")
echo "  400 requests to 10 pages, each with one of 25 tracking values and one of 5 languages; origin requests (misses):"
echo "    path only: $k1 (hit ratio $(( (400 - k1) * 100 / 400 ))%); path and query string: $k2 ($(( (400 - k2) * 100 / 400 ))%); and Accept-Language: $k3 ($(( (400 - k3) * 100 / 400 ))%)"
[ "$k1" = 10 ] && [ "$k2" -gt "$k1" ] && [ "$k3" -gt "$k2" ] \
  && ok "every value added to the cache key split the cache: from $k1 origin requests with the path alone to $k2 with tracking query strings and $k3 with a language header, although none of them changed the response" \
  || bad "cache keys: $k1 $k2 $k3"

section "5. Stale content, versioned names and invalidation"
st=$(grep STALE "$OUT/cache.log")
echo "  $st"
i=$(py invalidation); echo "$i" > "$OUT/invalidation.json"
echo "$i" | js '"\n".join("  %d deploys a month, %d changed files each, %s: %d paths, %d over the 1,000 free" % (d["deploys_per_month"], d["files_changed_per_deploy"], k, v["paths"], v["billable"]) for k, v in d["cases"].items())'
sf=$(echo "$st" | sed -n 's/.*stale_for=\([0-9.]*\).*/\1/p')
echo "$st" | grep -q "query_version_path_key=v1 query_version_query_key=v2 new_name=v2" && "$PYH" -c "import sys; sys.exit(0 if 4.5 <= $sf <= 7 else 1)" \
  && ok "after the origin changed, the cache served the old copy for ${sf} s with a 5 s TTL; a new file name was fresh at once, and so was ?v=2, but only where the query string is part of the cache key: with a path-only key it still returned the old copy" \
  || bad "stale/versioning: $st"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
