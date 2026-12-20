#!/usr/bin/env bash
# D8 lab: storage behaviour without an AWS account (DECISIONS.md D-016). What can be computed or measured honestly:
#   1. S3 (versioning, Object Lock, lifecycle, replication with RTC), EBS (gp3, io2, st1) and EFS planned with the AWS
#      provider (hashicorp/aws 6.74.0) and dummy credentials; which documented limits plan enforces.
#   2. and 3. The S3 API's documented semantics against LocalStack's S3 emulation (an analogue: the API, not S3's
#      storage): versions and delete markers, read-after-write, conditional writes, Object Lock; and two writers
#      incrementing one object, blind and with If-Match (net/d8-s3.sh, in the amazon/aws-cli image).
#   4. and 5. Computed from AWS's documented figures: what eleven nines means and does not, and EBS performance (gp2
#      burst credits, gp3 baseline and maximums, the instance's own EBS limit).
# Needs Docker, bash and Python 3. Images: hashicorp/terraform:1.17.1, localstack/localstack:4.4.0,
# amazon/aws-cli:2.27.0. The AWS provider comes from the Docker volume d1-tfcache. No host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; LS=localstack/localstack:4.4.0; CLI=amazon/aws-cli:2.27.0; CACHE=d1-tfcache; NET=d8-net
OUT="$HERE/out/d8-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d8.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d8.py")" "$@" | tr -d '\r'; }
CONT="d8-tf d8-s3 d8-cli"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d8-tf -v "$(winpath "$OUT/storage"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         if [ "$(cat "$OUT/plan-$n.rc")" = 2 ]; then tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; fi; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }
tag() { grep "^$1 " "$OUT/s3.log" | head -1 | cut -d' ' -f2-; }
kv() { echo "$1" | tr ' ' '\n' | grep "^$2=" | head -1 | cut -d= -f2-; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d8.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d8.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "a Docker network named $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
for img in $TF $LS $CLI; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/storage" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r'); $(docker run --rm $CLI --version | tr -d '\r' | cut -d' ' -f1)"

section "1. S3, EBS and EFS planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan ok; plan ratio gp3_size=10 gp3_iops=10000; plan iopsmax gp3_iops=100000; plan tput gp3_tput=3000; plan st1 st1_size=100; plan gap glacier_gap=true
echo "  default: exit code $(cat "$OUT/plan-ok.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-ok.log"): $(sum ok 'd["creates"]')"
echo "  volumes: $(sum ok 'd["volumes"]'); EFS: $(sum ok 'd["efs"]')"
te=$(grep -o 'expected throughput to be in the range (125 - 2000), got 3000' "$OUT/plan-tput.log" | head -1)
echo "  gp3 10 GiB with 10000 IOPS: exit code $(cat "$OUT/plan-ratio.rc"); gp3 with 100000 IOPS: exit code $(cat "$OUT/plan-iopsmax.rc")"
echo "  gp3 at 3000 MiB/s: exit code $(cat "$OUT/plan-tput.rc"): ${te:-no such error}"
echo "  st1 of 100 GiB: exit code $(cat "$OUT/plan-st1.rc"); one lifecycle rule to GLACIER_IR after 4 days and DEEP_ARCHIVE after 20: exit code $(cat "$OUT/plan-gap.rc")"
[ "$(cat "$OUT/plan-ok.rc")" = 2 ] && [ "$(sum ok 'd["total"]')" = 13 ] \
  && ok "planned a versioned bucket with Object Lock, lifecycle and replication (with replication time control), three EBS volume types and an EFS file system (13 resources) with no account" \
  || bad "storage plan: exit $(cat "$OUT/plan-ok.rc"), $(sum ok 'd["creates"]')"
[ "$(cat "$OUT/plan-tput.rc")" = 1 ] && [ -n "$te" ] && [ "$(cat "$OUT/plan-ratio.rc")$(cat "$OUT/plan-iopsmax.rc")$(cat "$OUT/plan-st1.rc")$(cat "$OUT/plan-gap.rc")" = 2222 ] \
  && ok "plan refused gp3 throughput above 2000 MiB/s (exit code 1) but planned 10,000 IOPS on a 10 GiB gp3 volume (500 per GiB allowed), 100,000 IOPS (80,000 maximum), a 100 GiB st1 volume (from 0.125 TiB) and one lifecycle rule moving objects to Glacier Instant Retrieval after 4 days and Deep Archive after 20, AWS's own example of a rule it refuses (90-day minimum), all outside AWS's documented limits (exit code 2 each)" \
  || bad "plan checks: tput $(cat "$OUT/plan-tput.rc"), ratio $(cat "$OUT/plan-ratio.rc"), max $(cat "$OUT/plan-iopsmax.rc"), st1 $(cat "$OUT/plan-st1.rc"), gap $(cat "$OUT/plan-gap.rc")"

section "2. The S3 API's semantics against LocalStack (analogue)"
docker network create --internal $NET >/dev/null
docker run -d --name d8-s3 --network $NET -e SERVICES=s3 $LS >/dev/null
up=no; for i in $(seq 1 90); do docker exec d8-s3 curl -s localhost:4566/_localstack/health 2>/dev/null | grep -q '"s3": "\(available\|running\)"' && { up=yes; break; }; sleep 1; done
echo "  LocalStack S3 ready: $up"
docker run --rm --name d8-cli --network $NET -e AWS_ACCESS_KEY_ID=lab -e AWS_SECRET_ACCESS_KEY=lab -e AWS_DEFAULT_REGION=eu-west-1 \
  -v "$(winpath "$HERE/net"):/net:ro" --entrypoint sh $CLI /net/d8-s3.sh 20 > "$OUT/s3.log" 2>&1
grep -v "^RACE" "$OUT/s3.log" | sed 's/^/  /'
v=$(tag VERSIONS); r=$(tag RAW); c=$(tag COND); l=$(tag LOCK)
[ "$up" = yes ] && [ "$(kv "$v" current)" = two ] && [ "$(kv "$v" by_version_id)" = one ] && [ "$(kv "$v" after_delete)" = NoSuchKey ] \
   && [ "$(kv "$v" after_removing_marker)" = two ] && [ "$r" = "read=fresh listed=1" ] \
   && [ "$c" = "create_first=ok create_again=PreconditionFailed update_with_current_etag=ok update_with_stale_etag=PreconditionFailed" ] \
   && [ "$(kv "$l" delete_version)" = AccessDenied ] && [ "$(kv "$l" locked_version_still)" = keep ] \
  && ok "a delete in a versioned bucket only added a delete marker (removing it brought the object back), a new object was readable and listed at once, If-None-Match refused a second create and If-Match a stale update (412), and Object Lock in compliance mode refused deleting the locked version" \
  || bad "S3 semantics: $v | $r | $c | $l"

section "3. Two writers, one object: last writer wins, unless the write is conditional"
grep "^RACE" "$OUT/s3.log" | sed 's/^/  /'
b=$(grep "^RACE conditional=no" "$OUT/s3.log"); y=$(grep "^RACE conditional=yes" "$OUT/s3.log")
bf=$(echo "$b" | sed -n 's/.*final=\([0-9]*\).*/\1/p'); yf=$(echo "$y" | sed -n 's/.*final=\([0-9]*\).*/\1/p'); yr=$(echo "$y" | sed -n 's/.*retries=\([0-9]*\).*/\1/p')
[ -n "$bf" ] && [ "$bf" -lt 40 ] && [ "$yf" = 40 ] && [ "${yr:-0}" -gt 0 ] \
  && ok "blind read-modify-write lost $((40 - bf)) of 40 increments (last writer wins, as AWS documents for concurrent PUTs); with If-Match every increment landed, after $yr retries on 412" \
  || bad "race: blind '$b', conditional '$y'"

section "4. What eleven nines means (arithmetic)"
d=$(py durability); echo "$d" > "$OUT/durability.json"
echo "$d" | js '"\n".join("  %s" % x for x in d["lines"])'
echo "  (arithmetic only, no check: durability is a design figure AWS publishes, not something a lab can measure)"

section "5. EBS performance (computed from documented figures)"
e=$(py ebs); echo "$e" > "$OUT/ebs.json"
echo "$e" | js '"\n".join("  %s" % x for x in d["lines"])'
[ "$(echo "$e" | js 'd["ok"]')" = True ] \
  && ok "the documented gp2 formula (burst = 5.4 million credits / (3000 - baseline), refill at the baseline rate) reproduced all $(echo "$e" | js 'd["rows"]') rows of AWS's gp2 table, and an m5.large's own EBS limit held a 16,000-IOPS volume to $(echo "$e" | js 'round(d["sustained_share"] * 100)')% of it once its 30-minute burst was spent" || bad "ebs: $e"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
