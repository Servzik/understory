#!/usr/bin/env bash
# K2 lab: what active-active writes do to data, measured with two PostgreSQL 18 servers standing for two Regions
# ("east" and "west") that replicate to each other with logical replication in both directions (origin = none). An
# analogue: managed multi-Region databases have their own rules (D10: DynamoDB MREC resolves by last writer wins), but
# the questions are the same.
#   1. Both directions work, and how fast a row crosses (on one machine, so no real distance)
#   2. The same row updated in both Regions while replication lags: what each side ends with
#   3. A payment retried in the other Region during a failover: an idempotency key that only one Region has seen
#   4. The same retry routed to the key's home Region
#   5. Computed: capacity to provision for N Regions and zones, and the write rate a hot key gets with a synchronous
#      cross-Region commit
# Needs Docker, bash and Python 3. Image: postgres:18.7. Containers k2-east, k2-west on the internal network k2-net;
# no host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PG=postgres:18.7; NET=k2-net; E=k2-east; W=k2-west
OUT="$HERE/out/k2-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
est() { "$PYH" "$(winpath "$HERE/estimate.py")" "$@" | tr -d '\r'; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
q() { docker exec "$1" psql -U postgres -tA -v ON_ERROR_STOP=1 -c "$2" 2>&1 | tr -d '\r'; }
now() { "$PYH" -c 'import time; print(time.time())'; }
# wait_val SECONDS CONTAINER SQL EXPECTED: poll until the query returns EXPECTED; prints the seconds it took or "timeout"
wait_val() { local t0 n=0; t0=$(now); while [ "$(q "$2" "$3")" != "$4" ]; do n=$((n+1)); [ $n -ge $(( $1 * 20 )) ] && { echo timeout; return 1; }; sleep 0.05; done
             "$PYH" -c "import time; print(round(time.time() - $t0, 3))"; }
stats() { q "$1" "select confl_update_origin_differs||' '||confl_insert_exists||' '||apply_error_count from pg_stat_subscription_stats where subname='$2'"; }
cleanup() { docker rm -f $E $W >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; true; }

section "0. Two Regions with bidirectional logical replication"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3"; exit 1; }
for c in $E $W; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "a Docker network named $NET exists; remove it and run again"; exit 1; }
trap cleanup EXIT
docker image inspect $PG >/dev/null 2>&1 || docker pull -q $PG >/dev/null || { bad "cannot pull $PG"; exit 1; }
docker network create --internal $NET >/dev/null
for c in $E $W; do docker run -d --name $c --network $NET -e POSTGRES_PASSWORD=lab $PG -c wal_level=logical -c track_commit_timestamp=on >/dev/null; done
for c in $E $W; do for i in $(seq 1 120); do [ "$(docker logs $c 2>&1 | grep -c 'ready to accept connections')" -ge 2 ] && break; sleep 0.5; done; done
SCHEMA="create table accounts (id int primary key, balance int, updated_by text);
        create table payments (key text primary key, amount int, region text);
        create publication pub for table accounts, payments;"
for c in $E $W; do q $c "$SCHEMA" >/dev/null; done
q $E "create subscription from_west connection 'host=$W user=postgres password=lab dbname=postgres' publication pub with (origin = none, copy_data = false)" >/dev/null
q $W "create subscription from_east connection 'host=$E user=postgres password=lab dbname=postgres' publication pub with (origin = none, copy_data = false)" >/dev/null
echo "  $(q $E 'select version()' | cut -c1-30); wal_level=$(q $E 'show wal_level'), track_commit_timestamp=$(q $E 'show track_commit_timestamp'); subscriptions with origin = none"
wait_val 30 $W "select count(*) from pg_stat_subscription where subname='from_east' and pid is not null" 1 >/dev/null
wait_val 30 $E "select count(*) from pg_stat_subscription where subname='from_west' and pid is not null" 1 >/dev/null
q $E "insert into accounts values (1, 0, 'east')" >/dev/null; t1=$(wait_val 30 $W "select updated_by from accounts where id=1" east)
q $W "insert into accounts values (2, 0, 'west')" >/dev/null; t2=$(wait_val 30 $E "select updated_by from accounts where id=2" west)
sleep 2
rows="east $(q $E 'select count(*) from accounts'), west $(q $W 'select count(*) from accounts')"
echo "  east -> west: ${t1} s; west -> east: ${t2} s (same machine: this is apply delay, not distance); rows after 2 s: $rows"
[ "$t1" != timeout ] && [ "$t2" != timeout ] && [ "$rows" = "east 2, west 2" ] \
  && ok "rows written in either Region reached the other in ${t1} s and ${t2} s, and did not loop back (origin = none)" \
  || bad "replication setup: $t1 $t2 $rows"

section "1. The same row written in both Regions while replication lags"
q $E "alter subscription from_west disable" >/dev/null; q $W "alter subscription from_east disable" >/dev/null; sleep 1
q $E "update accounts set balance = 100, updated_by = 'east' where id = 1" >/dev/null
sleep 0.2
q $W "update accounts set balance = 200, updated_by = 'west' where id = 1" >/dev/null
echo "  before replication resumes: east has $(q $E 'select balance||'"' '"'||updated_by from accounts where id=1'), west has $(q $W 'select balance||'"' '"'||updated_by from accounts where id=1') (west wrote 0.2 s later)"
q $E "alter subscription from_west enable" >/dev/null; q $W "alter subscription from_east enable" >/dev/null
wait_val 30 $E "select updated_by from accounts where id=1" west >/dev/null; wait_val 30 $W "select updated_by from accounts where id=1" east >/dev/null
sleep 1
ea=$(q $E 'select balance||'"' '"'||updated_by from accounts where id=1'); wa=$(q $W 'select balance||'"' '"'||updated_by from accounts where id=1')
se=$(stats $E from_west); sw=$(stats $W from_east)
lg=$(docker logs $W 2>&1 | grep -m1 'conflict=update_origin_differs' | sed 's/.*LOG: *//' | cut -c1-120)
echo "  after: east has '$ea', west has '$wa'"
echo "  conflicts (update_origin_differs insert_exists apply_errors): east '$se', west '$sw'"
echo "  west's log: $lg"
[ "$ea" = "200 west" ] && [ "$wa" = "100 east" ] && [ "${se%% *}" = 1 ] && [ "${sw%% *}" = 1 ] && [ -n "$lg" ] \
  && ok "each Region applied the other's update over its own, so the two copies swapped and now disagree for good; PostgreSQL counted and logged update_origin_differs and applied the remote row anyway (last writer wins would have left both at 200)" \
  || bad "concurrent update: east=$ea west=$wa stats=$se/$sw log=$lg"

section "2. A retried payment during a failover: the key only one Region has seen"
q $E "insert into payments values ('k-1', 50, 'east')" >/dev/null
wait_val 30 $W "select count(*) from payments where key='k-1'" 1 >/dev/null
r1=$(q $W "insert into payments values ('k-1', 50, 'west') on conflict (key) do nothing")
echo "  replication caught up: the retry of k-1 in west: '$r1'"
q $W "alter subscription from_east disable" >/dev/null; sleep 1          # east's changes stop reaching west (lag)
q $E "insert into payments values ('k-2', 50, 'east')" >/dev/null
r2=$(q $W "insert into payments values ('k-2', 50, 'west') on conflict (key) do nothing")
echo "  east -> west lagging: k-2 charged in east, then the client fails over and retries in west: '$r2'"
q $W "alter subscription from_east enable" >/dev/null
sleep 6
se2=$(stats $E from_west); sw2=$(stats $W from_east)
charges="east $(q $E "select string_agg(region, ',') from payments where key='k-2'"), west $(q $W "select string_agg(region, ',') from payments where key='k-2'")"
lg2=$(docker logs $W 2>&1 | grep -m1 'conflict=insert_exists' | sed 's/.*ERROR: *//' | cut -c1-110)
q $E "insert into payments values ('k-3', 10, 'east')" >/dev/null
sleep 3
k3="$(q $W "select count(*) from payments where key='k-3'")"
echo "  after replication resumed: k-2 rows: $charges"
echo "  conflicts (update_origin_differs insert_exists apply_errors): east '$se2', west '$sw2'"
echo "  west's log: $lg2"
echo "  a new payment k-3 written in east 3 s later, rows in west: $k3"
echo "$r1" | grep -q "INSERT 0 0" && echo "$r2" | grep -q "INSERT 0 1" && [ "$charges" = "east east, west west" ] \
   && [ "$(echo "$sw2" | awk '{print $2}')" -ge 1 ] && [ "$(echo "$sw2" | awk '{print $3}')" -ge 1 ] && [ -n "$lg2" ] && [ "$k3" = 0 ] \
  && ok "with replication caught up the key deduplicated the retry; with lag both Regions accepted k-2 (two charges), each replica hit insert_exists, replication stopped with apply errors, and a later payment did not reach the other Region at all" \
  || bad "idempotency: r1=$r1 r2=$r2 charges=$charges stats=$se2/$sw2 log=$lg2 k3=$k3"

section "3. The same retry routed to the key's home Region"
h1=$(q $E "insert into payments values ('k-4', 50, 'east') on conflict (key) do nothing")
h2=$(q $E "insert into payments values ('k-4', 50, 'east') on conflict (key) do nothing")
echo "  k-4 is homed in east; first attempt '$h1', retry after the client's failover, still sent to east: '$h2'; rows: $(q $E "select count(*) from payments where key='k-4'")"
[ "$h1" = "INSERT 0 1" ] && [ "$h2" = "INSERT 0 0" ] \
  && ok "routing every attempt for a key to one home Region made the idempotency key work regardless of replication lag; the price is that while east is down, its keys cannot be accepted safely anywhere" \
  || bad "home routing: $h1 / $h2"

section "4. Capacity and synchronous writes (computed)"
for rz in "1 3" "2 3" "3 3" "4 3"; do h=$(est headroom $rz); echo "  $(echo "$h" | js 'int(d["regions"])') Region(s) x $(echo "$h" | js 'int(d["zones"])') zones: provision $(echo "$h" | js 'round(d["total_factor"], 2)') x the load"; done
for rtt in 1 30 80; do s=$(est serial_writes $rtt); echo "  synchronous commit with a ${rtt} ms round trip: $(echo "$s" | js 'round(d["ms_per_write"])') ms per write, at most $(echo "$s" | js 'round(d["writes_per_s_per_key"])') writes a second to one key"; done
f2=$(est headroom 2 3 | js 'round(d["total_factor"], 2)'); f3=$(est headroom 3 3 | js 'round(d["total_factor"], 2)')
[ "$f2" = 3.0 ] && [ "$f3" = 2.25 ] \
  && ok "two Regions of three zones need 3x the load to survive a Region loss and then a zone loss, three Regions 2.25x; a synchronous cross-Region commit caps a hot key at tens of writes a second" \
  || bad "headroom: $f2 $f3"

docker logs $E > "$OUT/east.log" 2>&1; docker logs $W > "$OUT/west.log" 2>&1
echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
