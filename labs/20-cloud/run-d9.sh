#!/usr/bin/env bash
# D9 lab: RDS and Aurora without an AWS account (DECISIONS.md D-016). What can be computed or measured honestly:
#   1. RDS for PostgreSQL (a Multi-AZ instance with blue/green updates and a read replica), a Multi-AZ DB cluster,
#      Aurora PostgreSQL behind RDS Proxy, planned with the AWS provider (hashicorp/aws 6.74.0) and dummy credentials;
#      which documented rules plan enforces.
#   2. and 3. A major-version upgrade from PostgreSQL 16 to 18 by logical replication while writes continue, then a
#      switchover (net/d9-upgrade.sh): what RDS Blue/Green Deployments document doing for PostgreSQL, done by hand as an
#      analogue so each step can be measured, including the sequence trap.
# Failover of a primary with synchronous and asynchronous standbys was measured in G16 (labs/19-disaster-recovery,
# Patroni); this lab does not repeat it.
# Needs Docker, bash and Python 3. Images: hashicorp/terraform:1.17.1, postgres:16.11, postgres:18.7. No host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; OLDPG=postgres:16.11; NEWPG=postgres:18.7; CACHE=d1-tfcache; NET=d9-net
OUT="$HERE/out/d9-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d9.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d9.py")" "$@" | tr -d '\r'; }
CONT="d9-tf d9-old d9-new"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d9-tf -v "$(winpath "$OUT/rds"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         if [ "$(cat "$OUT/plan-$n.rc")" = 2 ]; then tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; fi; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }
tag() { grep "^$1 " "$OUT/upgrade.log" | head -1 | cut -d' ' -f2-; }
kv() { echo "$1" | tr ' ' '\n' | grep "^$2=" | head -1 | cut -d= -f2-; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d9.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d9.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "a Docker network named $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
for img in $TF $OLDPG $NEWPG; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/rds" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r')"

section "1. RDS, a Multi-AZ DB cluster and Aurora planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan ok; plan ret retention=40; plan nob no_backups=true
echo "  default: exit code $(cat "$OUT/plan-ok.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-ok.log"): $(sum ok 'd["creates"]')"
echo "  primary: $(sum ok 'd["primary"]')"
re=$(grep -o 'expected backup_retention_period to be in the range (0 - 35), got 40' "$OUT/plan-ret.log" | head -1)
echo "  backup retention 40 days: exit code $(cat "$OUT/plan-ret.rc"): ${re:-no such error}"
echo "  read replica of a primary with automated backups off: exit code $(cat "$OUT/plan-nob.rc") (primary's retention in the plan: $(sum nob 'd["primary"]["backup_retention_period"]'), replicas: $(sum nob 'd["replicas"]'))"
[ "$(cat "$OUT/plan-ok.rc")" = 2 ] && [ "$(sum ok 'd["total"]')" = 11 ] && [ "$(sum ok 'd["primary"]["multi_az"]')" = True ] \
  && ok "planned a Multi-AZ PostgreSQL instance with blue/green updates and a read replica, a Multi-AZ DB cluster, an Aurora cluster with two instances and RDS Proxy (11 resources) with no account" \
  || bad "database plan: exit $(cat "$OUT/plan-ok.rc"), $(sum ok 'd["creates"]')"
[ "$(cat "$OUT/plan-ret.rc")" = 1 ] && [ -n "$re" ] && [ "$(cat "$OUT/plan-nob.rc")" = 2 ] && [ "$(sum nob 'd["primary"]["backup_retention_period"]')" = 0 ] \
  && ok "plan refused 40 days of backup retention (exit code 1; 0 to 35 allowed) but planned a read replica of a primary with automated backups off (exit code 2), which AWS requires for a read replica's source" \
  || bad "plan checks: retention $(cat "$OUT/plan-ret.rc"), no backups $(cat "$OUT/plan-nob.rc")"

section "2. A major-version upgrade by logical replication, writes continuing (analogue)"
docker network create --internal $NET >/dev/null
docker run -d --name d9-old --network $NET -e POSTGRES_PASSWORD=lab $OLDPG -c wal_level=logical >/dev/null
docker run -d --name d9-new --network $NET -e POSTGRES_PASSWORD=lab -v "$(winpath "$HERE/net"):/net:ro" $NEWPG >/dev/null
docker exec d9-new bash /net/d9-upgrade.sh > "$OUT/upgrade.log" 2>&1
sed 's/^/  /' "$OUT/upgrade.log" | grep -v "^  $"
v=$(tag VERSIONS); c=$(tag COPY); l=$(tag LIVE); s=$(tag SWITCH); g=$(tag GAP); k=$(tag CHECK)
gap=$(kv "$g" write_gap_seconds); cu=$(kv "$s" caught_up_seconds)
echo "$v" | grep -q "old=16.11" && echo "$v" | grep -q "new=18.7" && [ "$(kv "$c" rows)" = 50000 ] \
   && [ "$(kv "$k" old_rows)" = "$(kv "$k" new_rows_up_to_cutover)" ] && [ "$(kv "$k" distinct_ids)" = t ] && [ "$(kv "$k" new_rows_after)" -gt 0 ] \
   && "$PYH" -c "import sys; sys.exit(0 if 0 <= $gap < 5 else 1)" \
  && ok "PostgreSQL 16 replicated logically into 18 while 50 writes a second continued; after writes stopped the new side caught up in ${cu} s, every one of the $(kv "$k" old_rows) rows was there, and writes resumed on 18 ${gap} s after the last write on 16" \
  || bad "upgrade: $v | $c | $l | $s | $g | $k"

section "3. The sequence trap"
seqv=$(kv "$s" sequence_on_new); fi=$(echo "$s" | sed -n 's/.*first_insert_without_setval=//p')
echo "  sequence on the new side after replication: $seqv; first insert without fixing it: $fi; after setval, $(kv "$k" new_rows_after) inserts succeeded"
[ "$seqv" = 1 ] && echo "$fi" | grep -q "duplicate key value violates unique constraint" && [ "$(kv "$k" new_rows_after)" -gt 0 ] \
  && ok "logical replication copied the rows but not the sequence: the first insert on the new primary collided with an existing id, until the sequence was set past the highest id (RDS Blue/Green documents incrementing sequences in green at switchover for this reason)" \
  || bad "sequences: $seqv, '$fi'"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
