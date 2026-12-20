#!/usr/bin/env bash
# K7 lab: backfilling a column on a live 2-million-row table, measured with PostgreSQL 18 and a streaming replica.
# Three ways to set the new column b = a * 2 for every row, each on its own copy of the table:
#   A. one UPDATE statement
#   B. batches of 50,000 rows by id range, back to back
#   C. the same batches, pausing while the replica is more than 4 MB behind
# During each, a live workload (pgbench, 50 transactions a second) updates random rows of the same table on the
# primary; the replica's lag is sampled every half second. The replica gets a fifth of a CPU (docker --cpus 0.2), standing
# in for a replica that replays more slowly than the primary writes (an analogue).
# Needs Docker, bash and Python 3. Image: postgres:18.7. Containers k7-p, k7-r on the internal network k7-net; volumes
# k7-p, k7-r; no host ports. Everything is removed at the end.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PG=postgres:18.7; NET=k7-net; D=/var/lib/postgresql/18/docker
OUT="$HERE/out/k7-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
ROWS=2000000; BATCH=50000; LAGMAX=${LAGMAX:-4194304}; RCPUS=${RCPUS:-0.2}
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
q() { docker exec "$1" psql -U postgres -tA -v ON_ERROR_STOP=1 -c "$2" 2>&1 | tr -d '\r'; }
now() { "$PYH" -c 'import time; print(time.time())'; }
lag() { q k7-p "select coalesce(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn), 0)::bigint from pg_stat_replication where application_name = 'k7-r'"; }
ready() { for i in $(seq 1 120); do docker exec "$1" pg_isready -U postgres >/dev/null 2>&1 && [ "$(q "$1" 'select 1')" = 1 ] && return 0; sleep 0.5; done; bad "$1 not ready"; return 1; }
cleanup() { [ -n "${SAMPLER:-}" ] && kill "$SAMPLER" 2>/dev/null; docker rm -f k7-p k7-r >/dev/null 2>&1; docker volume rm k7-p k7-r >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; true; }

section "0. A primary, a slower streaming replica, three copies of a 2 M row table"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3"; exit 1; }
for c in k7-p k7-r; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
trap cleanup EXIT
docker image inspect $PG >/dev/null 2>&1 || docker pull -q $PG >/dev/null || { bad "cannot pull $PG"; exit 1; }
docker network create --internal $NET >/dev/null
docker run -d --name k7-p --network $NET -e POSTGRES_HOST_AUTH_METHOD=trust -v k7-p:/var/lib/postgresql $PG \
  -c cluster_name=k7-p -c max_wal_size=4GB >/dev/null
ready k7-p || exit 1
docker exec k7-p bash -c "echo 'host replication all all trust' >> $D/pg_hba.conf" && q k7-p "select pg_reload_conf()" >/dev/null
for t in t1 t2 t3; do q k7-p "create table $t (id bigint primary key, a int not null, b int); insert into $t select g, g % 1000, null from generate_series(1, $ROWS) g" >/dev/null; done
q k7-p "vacuum analyze" >/dev/null
# the batched backfill runs inside the server, committing each batch; with maxlag > 0 it waits while the replica is
# further behind than maxlag bytes (pg_stat_replication), and records its batches and pauses
q k7-p "create table backfill_stats (tbl text, pauses int, batches int)" >/dev/null
cat > "$OUT/backfill.sql" <<'SQL'
create or replace procedure backfill(tbl text, batch int, maxlag bigint) language plpgsql as $$
declare lo bigint := 1; hi bigint; pauses int := 0; n int := 0; l bigint;
begin
  execute format('select max(id) from %I', tbl) into hi;
  while lo <= hi loop
    execute format('update %I set b = a * 2 where id between $1 and $2 and b is null', tbl) using lo, lo + batch - 1;
    commit;
    n := n + 1;
    if maxlag > 0 then
      loop
        select coalesce(max(pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn)), 0) into l from pg_stat_replication;
        exit when l <= maxlag;
        pauses := pauses + 1;
        perform pg_sleep(0.1);
      end loop;
    end if;
    lo := lo + batch;
  end loop;
  insert into backfill_stats values (tbl, pauses, n);
  commit;
end $$;
SQL
docker cp "$(winpath "$OUT/backfill.sql")" k7-p:/tmp/backfill.sql >/dev/null
docker exec k7-p psql -U postgres -q -v ON_ERROR_STOP=1 -f /tmp/backfill.sql >/dev/null || { bad "procedure"; exit 1; }
docker run -d --name k7-r --network $NET --cpus $RCPUS -v k7-r:/var/lib/postgresql --entrypoint bash $PG -c \
  "set -e; mkdir -p $D; chown -R postgres:postgres /var/lib/postgresql; chmod 700 $D; \
   gosu postgres pg_basebackup -h k7-p -U postgres -D $D -R -X stream -C -S k7r -c fast; exec gosu postgres postgres -c cluster_name=k7-r" >/dev/null
ready k7-r || exit 1
for i in $(seq 1 120); do [ "$(lag)" = 0 ] && break; sleep 0.5; done
echo "  $(q k7-p 'select version()' | cut -c1-16); tables t1, t2, t3 with $(q k7-r 'select count(*) from t3') rows each on the replica; replica CPU limit $(docker inspect k7-r --format '{{.HostConfig.NanoCpus}}' | awk '{print $1/1e9}'); lag now $(lag) bytes"

# run_case NAME TABLE MODE: backfill with a live workload and a lag sampler; prints JSON
run_case() {
  local name=$1 t=$2 mode=$3
  printf '\\set id random(1, %s)\nUPDATE %s SET a = a WHERE id = :id;\n' $ROWS $t > "$OUT/probe-$t.sql"
  docker cp "$(winpath "$OUT/probe-$t.sql")" k7-p:/tmp/probe.sql >/dev/null
  : > "$OUT/lag-$t.txt"
  ( while :; do echo "$(now) $(lag)" >> "$OUT/lag-$t.txt"; sleep 0.5; done ) & SAMPLER=$!
  docker exec -d k7-p bash -c "cd /tmp && rm -f pgbench_log.*; pgbench -U postgres -n -R 50 -T 600 -l -f /tmp/probe.sql postgres > /tmp/pgbench.out 2>&1"
  sleep 3
  local t0 t1 n=0 paused=0
  t0=$(now)
  if [ "$mode" = one ]; then
    q k7-p "update $t set b = a * 2" >/dev/null
  else
    q k7-p "call backfill('$t', $BATCH, $( [ "$mode" = throttled ] && echo $LAGMAX || echo 0 ))" >/dev/null
    n=$(q k7-p "select batches from backfill_stats where tbl = '$t'"); paused=$(q k7-p "select pauses from backfill_stats where tbl = '$t'")
  fi
  t1=$(now)
  for i in $(seq 1 600); do [ "$(lag)" -lt 1048576 ] && break; sleep 0.5; done
  local t2; t2=$(now)
  sleep 2; kill $SAMPLER 2>/dev/null; SAMPLER=""
  docker exec k7-p pkill -INT pgbench >/dev/null 2>&1; sleep 2
  docker exec k7-p bash -c 'cat /tmp/pgbench_log.*' > "$OUT/pgbench-$t.log" 2>/dev/null
  "$PYH" - "$(winpath "$OUT/lag-$t.txt")" "$(winpath "$OUT/pgbench-$t.log")" "$t0" "$t1" "$t2" "$name" "$n" "$paused" "$(q k7-p "select count(*) from $t where b is null")" <<'PY'
import json, sys
lagf, pgf, t0, t1, t2, name, n, paused, nulls = sys.argv[1], sys.argv[2], *map(float, sys.argv[3:6]), sys.argv[6], int(sys.argv[7]), int(sys.argv[8]), int(sys.argv[9])
lags = [(float(a), int(b)) for a, b in (l.split() for l in open(lagf) if len(l.split()) == 2 and l.split()[1].isdigit())]
during = [b for a, b in lags if t0 <= a <= t2]
lat = []
for l in open(pgf):
    f = l.split()
    # pgbench log: client_id transaction_no time(us) script_no time_epoch time_us [schedule_lag]
    if len(f) >= 6:
        end = float(f[4]) + float(f[5]) / 1e6
        if t0 <= end <= t1:
            lat.append(float(f[2]) / 1000)
lat.sort()
pct = lambda q: round(lat[min(len(lat) - 1, int(q * len(lat)))], 1) if lat else None
print(json.dumps({"case": name, "backfill_s": round(t1 - t0, 1), "caught_up_s": round(t2 - t1, 1), "batches": n,
                  "pauses": paused, "max_lag_mb": round(max(during) / 1048576, 1) if during else None,
                  "probe_n": len(lat), "probe_p50_ms": pct(.5), "probe_p99_ms": pct(.99), "probe_max_ms": round(lat[-1], 1) if lat else None,
                  "rows_left_null": nulls}))
PY
}

section "1. Backfill b = a * 2 on 2 M rows, three ways, with live updates and a replica"
A=$(run_case "one UPDATE" t1 one); echo "$A" > "$OUT/A.json"
B=$(run_case "batches, unthrottled" t2 batches); echo "$B" > "$OUT/B.json"
C=$(run_case "batches, throttled on lag" t3 throttled); echo "$C" > "$OUT/C.json"
for r in "$A" "$B" "$C"; do
  echo "$r" | js '"  %-26s backfill %s s (+%s s for the replica to catch up), %s batches, %s pauses; replica lag max %s MB; live updates during it: %s, p50 %s ms, p99 %s ms, max %s ms" % (d["case"], d["backfill_s"], d["caught_up_s"], d["batches"], d["pauses"], d["max_lag_mb"], d["probe_n"], d["probe_p50_ms"], d["probe_p99_ms"], d["probe_max_ms"])'
done
"$PYH" - "$A" "$B" "$C" > "$OUT/verdict.txt" <<'PY'
import json, sys
a, b, c = (json.loads(x) for x in sys.argv[1:4])
checks = {
  "all rows filled": a["rows_left_null"] == b["rows_left_null"] == c["rows_left_null"] == 0,
  "one UPDATE blocked live writers for most of its run": a["probe_max_ms"] > 0.5 * a["backfill_s"] * 1000,
  "batches kept writers fast": b["probe_max_ms"] < 0.25 * a["probe_max_ms"] and c["probe_max_ms"] < 0.25 * a["probe_max_ms"],
  "throttling bounded replica lag": c["max_lag_mb"] < 0.5 * b["max_lag_mb"],
  "throttling paused": c["pauses"] > 0,
}
print(json.dumps(checks))
PY
v=$(cat "$OUT/verdict.txt"); echo "  checks: $v"
[ "$(echo "$v" | js 'all(d.values())')" = True ] \
  && ok "one UPDATE made live updates of the same table wait up to $(echo "$A" | js 'round(d["probe_max_ms"] / 1000, 1)') s (row locks held to the end) and pushed the replica $(echo "$A" | js 'd["max_lag_mb"]') MB behind; batches kept writers under $(echo "$B" | js 'round(d["probe_max_ms"])') ms but still let lag reach $(echo "$B" | js 'd["max_lag_mb"]') MB; pausing on lag held it to $(echo "$C" | js 'd["max_lag_mb"]') MB at the cost of a longer backfill" \
  || bad "backfill: $v"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
