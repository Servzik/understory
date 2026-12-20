#!/usr/bin/env bash
# E11 lab: schema changes that a release pipeline runs, measured on PostgreSQL in Docker. Sections: lock
# queueing (an ALTER waiting behind a long transaction blocks every later query, and lock_timeout as the
# guard); which ALTER TABLE forms rewrite the table (fast defaults, volatile defaults, type changes,
# constraints NOT VALID then VALIDATE, SET NOT NULL with a proven CHECK); CREATE INDEX versus CREATE INDEX
# CONCURRENTLY under concurrent writes, and a failed concurrent build; a column rename done directly and by
# expand and contract with an old and a new app version running together; transactional DDL.
# Needs Docker and Python 3. Removes what it creates (KEEP=1 keeps the database; the work folder is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PG=postgres:18.7; C=e11-pg; ROWS=2000000
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/e11-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
# q: one psql session reading SQL from stdin (tuples only, unaligned); qt: the same with \timing on
q()  { docker exec -i $C psql -U lab -d lab -X -q -At -v ON_ERROR_STOP=0 2>&1; }
qt() { { echo '\timing on'; cat; } | docker exec -i $C psql -U lab -d lab -X -q -At -v ON_ERROR_STOP=0 2>&1; }
ms() { grep -oE '^Time: [0-9.]+ ms' | awk '{print $2}'; }
maxms() { ms | sort -n | tail -1; }
cleanup() { [ "${KEEP:-0}" != 1 ] && docker rm -fv $C >/dev/null 2>&1; true; }

section "0. Setup"
docker ps -aq --filter name=^$C$ | grep -q . && { bad "a container named $C exists; remove it and run again"; exit 1; }
docker pull -q $PG >/dev/null || { bad "cannot pull $PG"; exit 1; }
trap cleanup EXIT
docker run -d --name $C -e POSTGRES_USER=lab -e POSTGRES_PASSWORD=lab -e POSTGRES_DB=lab $PG >/dev/null
until docker exec $C pg_isready -U lab -d lab -q 2>/dev/null; do sleep 0.5; done; sleep 1
until echo 'select 1' | q | grep -qx 1; do sleep 0.5; done
LOAD=$(qt <<EOF
CREATE TABLE orders (id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, customer text, amount int);
INSERT INTO orders (customer, amount) SELECT 'c' || (g % 50000), g % 1000 FROM generate_series(1, $ROWS) g;
VACUUM ANALYZE orders;
EOF
)
echo "  $(echo 'select version()' | q | cut -d, -f1); orders: $(echo 'select count(*) from orders' | q) rows, $(echo "select pg_size_pretty(pg_total_relation_size('orders'))" | q); load $(echo "$LOAD" | ms | awk '{s+=$1} END {printf "%.0f", s/1000}') s"

section "1. Lock queueing: an ALTER behind a long transaction, and lock_timeout"
lockrun() { # $1 = label, $2 = SQL run before the ALTER in its session
  # A: a read transaction that stays open for 12 s (a report, a forgotten BEGIN, a slow batch)
  printf "BEGIN;\nSELECT amount FROM orders WHERE id = 1;\nSELECT pg_sleep(12);\nCOMMIT;\n" | q > "$OUT/lock-$1-a.txt" &
  PA=$!; sleep 1
  # B: the migration
  printf '\\timing on\n%s\nALTER TABLE orders ADD COLUMN note_%s text;\n' "$2" "$1" | docker exec -i $C psql -U lab -d lab -X -q -At > "$OUT/lock-$1-b.txt" 2>&1 &
  PB=$!; sleep 1
  # C: the application, three sessions, each 20 primary-key reads, one every 0.25 s, each timed
  for k in 1 2 3; do ( for i in $(seq 1 20); do echo "SELECT amount FROM orders WHERE id = $((i * 7 + k));"; echo "SELECT pg_sleep(0.25);"; done ) | qt > "$OUT/lock-$1-c$k.txt" & done
  sleep 0.6
  echo "select wait_event_type || '/' || coalesce(wait_event, '-') || ' ' || left(query, 40) || ' blocked by ' || coalesce((select string_agg(left(b.query, 12), ',') from pg_stat_activity b where b.pid = any(pg_blocking_pids(a.pid))), 'nothing') from pg_stat_activity a where datname = 'lab' and pid <> pg_backend_pid() and state = 'active' order by query_start" | q > "$OUT/lock-$1-activity.txt"
  wait
}
lockrun plain ""
lockrun guarded "SET lock_timeout = '2s';"
appq() { for f in "$@"; do awk '/^Time:/{n++; if (n % 2 == 1) print $2}' "$f"; done; }   # timing lines alternate: the SELECT, then the pg_sleep
{
for l in plain guarded; do
  CT=$(appq "$OUT"/lock-$l-c[123].txt | sort -n); CMAX=$(echo "$CT" | tail -1); CSLOW=$(echo "$CT" | awk '$1 > 100' | wc -l); CQ=$(grep -c 'Lock/relation SELECT' "$OUT/lock-$l-activity.txt")
  LATER=$(for f in "$OUT"/lock-$l-c[123].txt; do appq "$f" | tail -n +2; done | sort -n | tail -1)
  echo "  $l: ALTER $(grep -E '^ERROR|^Time' "$OUT/lock-$l-b.txt" | tr '\n' ' ' | cut -c1-110)"
  echo "    0.6 s after the reads started: $(tr '\n' ';' < "$OUT/lock-$l-activity.txt" | sed 's/;/; /g')"
  echo "    application reads: 3 sessions x 20 queries, $CQ reads waiting on the table lock in that snapshot, slowest $CMAX ms, $CSLOW over 100 ms; slowest of the later reads $LATER ms (A still open in the guarded case)"
done
} | tee "$OUT/s1.txt"
PMAX=$(appq "$OUT"/lock-plain-c[123].txt | sort -n | tail -1); GMAX=$(appq "$OUT"/lock-guarded-c[123].txt | sort -n | tail -1)
GLATER=$(for f in "$OUT"/lock-guarded-c[123].txt; do appq "$f" | tail -n +2; done | sort -n | tail -1)
grep -q 'ERROR:  canceling statement due to lock timeout' "$OUT/lock-guarded-b.txt" && ! grep -q ERROR "$OUT/lock-plain-b.txt" \
  && grep -q 'Lock/relation ALTER TABLE' "$OUT/lock-plain-activity.txt" && [ "$(grep -c 'Lock/relation SELECT.*blocked by ALTER TABLE' "$OUT/lock-plain-activity.txt")" = 3 ] && [ "$(grep -c 'Lock/relation SELECT.*blocked by ALTER TABLE' "$OUT/lock-guarded-activity.txt")" = 3 ] \
  && [ "$("$PY" -c "import sys; print(1 if float(sys.argv[1]) > 5000 and float(sys.argv[2]) < 2000 and float(sys.argv[3]) < 5 else 0)" "$PMAX" "$GMAX" "$GLATER")" = 1 ] \
  && ok "reads queued behind the waiting ALTER (pg_blocking_pids named the ALTER, not the open transaction) and stalled for seconds; with lock_timeout 2s they still queued, but only until the ALTER gave up, and later reads were fast although the transaction stayed open" || bad "lock queueing"

section "2. Which ALTER TABLE forms rewrite the table ($ROWS rows)"
node() { echo "select pg_relation_filenode('orders') || '/' || pg_relation_filenode('orders_pkey')" | q; }
alter() { # $1 label, $2 SQL
  local before after t; before=$(node); t=$(echo "$2" | qt); after=$(node)
  printf "  %-62s %9s ms  %s\n" "$1" "$(echo "$t" | maxms)" "$([ "${before%/*}" = "${after%/*}" ] && echo "same file" || echo "rewritten (new file)")$([ "${before#*/}" != "${after#*/}" ] && echo ", primary-key index rebuilt")$(echo "$t" | grep -m1 -oE 'ERROR: .*' | sed 's/^/  /')"; }
{
alter "ADD COLUMN flag int DEFAULT 0 (constant default)" "ALTER TABLE orders ADD COLUMN flag int DEFAULT 0;"
alter "ADD COLUMN flag2 int NOT NULL DEFAULT 0" "ALTER TABLE orders ADD COLUMN flag2 int NOT NULL DEFAULT 0;"
alter "ADD COLUMN seen timestamptz DEFAULT now() (stable)" "ALTER TABLE orders ADD COLUMN seen timestamptz DEFAULT now();"
alter "ADD COLUMN created timestamptz DEFAULT clock_timestamp()" "ALTER TABLE orders ADD COLUMN created timestamptz DEFAULT clock_timestamp();"
alter "ALTER COLUMN amount TYPE bigint" "ALTER TABLE orders ALTER COLUMN amount TYPE bigint;"
alter "ADD CONSTRAINT amount_pos CHECK (amount >= 0)" "ALTER TABLE orders ADD CONSTRAINT amount_pos CHECK (amount >= 0);"
alter "ADD CONSTRAINT amount_max CHECK (amount < 10000) NOT VALID" "ALTER TABLE orders ADD CONSTRAINT amount_max CHECK (amount < 10000) NOT VALID;"
alter "VALIDATE CONSTRAINT amount_max" "ALTER TABLE orders VALIDATE CONSTRAINT amount_max;"
alter "ALTER COLUMN customer SET NOT NULL (no proof)" "ALTER TABLE orders ALTER COLUMN customer SET NOT NULL;"
alter "ALTER COLUMN customer DROP NOT NULL" "ALTER TABLE orders ALTER COLUMN customer DROP NOT NULL;"
alter "ADD CONSTRAINT cust_nn18 NOT NULL customer NOT VALID (PostgreSQL 18)" "ALTER TABLE orders ADD CONSTRAINT cust_nn18 NOT NULL customer NOT VALID;"
alter "VALIDATE CONSTRAINT cust_nn18" "ALTER TABLE orders VALIDATE CONSTRAINT cust_nn18;"
echo "select attnotnull from pg_attribute where attrelid = 'orders'::regclass and attname = 'customer'" | q > "$OUT/nn18.txt"   # inside the tee block, so via a file
alter "DROP CONSTRAINT cust_nn18" "ALTER TABLE orders DROP CONSTRAINT cust_nn18;"
alter "ADD CONSTRAINT cust_nn CHECK (customer IS NOT NULL) NOT VALID" "ALTER TABLE orders ADD CONSTRAINT cust_nn CHECK (customer IS NOT NULL) NOT VALID;"
alter "VALIDATE CONSTRAINT cust_nn" "ALTER TABLE orders VALIDATE CONSTRAINT cust_nn;"
alter "ALTER COLUMN customer SET NOT NULL (CHECK already validated)" "ALTER TABLE orders ALTER COLUMN customer SET NOT NULL;"
} | tee "$OUT/s2.txt"
# what lock each statement takes, read while a long transaction holds the table so the statement has to queue
lockmode() { # $1 SQL; prints the lock mode the waiting statement asked for (a session holding SHARE UPDATE
  # EXCLUSIVE, which conflicts with all three, makes it queue; lock_timeout then cancels it, so nothing is applied)
  printf "BEGIN;\nLOCK TABLE orders IN SHARE UPDATE EXCLUSIVE MODE;\nSELECT pg_sleep(3);\nCOMMIT;\n" | q >/dev/null &
  local pa=$!; sleep 0.7
  printf "SET lock_timeout = '1500ms';\n%s\n" "$1" | q >/dev/null &
  local pb=$!; sleep 0.5
  echo "select l.mode from pg_locks l join pg_stat_activity a using (pid) where not l.granted and a.query like 'ALTER%' limit 1" | q
  wait $pa $pb; }
echo "ALTER TABLE orders ADD CONSTRAINT probe_v CHECK (amount >= 0) NOT VALID; CREATE TABLE refunds (id bigint, order_id bigint);" | q >/dev/null
# all locks of a waiting foreign-key statement, on both tables
fklocks() {
  printf "BEGIN;\nLOCK TABLE orders IN SHARE UPDATE EXCLUSIVE MODE;\nSELECT pg_sleep(3);\nCOMMIT;\n" | q >/dev/null &
  local pa=$!; sleep 0.7
  printf "SET lock_timeout = '1500ms';\n%s\n" "$1" | q >/dev/null &
  local pb=$!; sleep 0.5
  echo "select string_agg(l.relation::regclass || ' ' || l.mode || case when l.granted then ' (held)' else ' (waiting)' end, ', ' order by l.relation::regclass::text, l.mode) from pg_locks l join pg_stat_activity a using (pid) where a.query like 'ALTER%' and l.locktype = 'relation' and l.relation::regclass::text in ('orders', 'refunds')" | q
  wait $pa $pb; }
{
echo "  NOT NULL ... NOT VALID then VALIDATE left the column NOT NULL: $(cat "$OUT/nn18.txt")"
echo "  lock requested by: ADD COLUMN $(lockmode 'ALTER TABLE orders ADD COLUMN probe1 int;'); ADD CONSTRAINT ... NOT VALID $(lockmode 'ALTER TABLE orders ADD CONSTRAINT probe_chk CHECK (amount >= 0) NOT VALID;'); VALIDATE CONSTRAINT $(lockmode 'ALTER TABLE orders VALIDATE CONSTRAINT probe_v;'); DROP COLUMN $(lockmode 'ALTER TABLE orders DROP COLUMN flag;')"
echo "  ADD FOREIGN KEY ... NOT VALID from refunds to orders, its locks: $(fklocks 'ALTER TABLE refunds ADD CONSTRAINT refunds_order FOREIGN KEY (order_id) REFERENCES orders (id) NOT VALID;')"
} | tee -a "$OUT/s2.txt"
grep -q 'constant default) .* same file' "$OUT/s2.txt" && grep -q 'clock_timestamp() .* rewritten' "$OUT/s2.txt" && grep -q 'TYPE bigint .* rewritten' "$OUT/s2.txt" \
  && grep -q 'NOT VALID .* same file' "$OUT/s2.txt" && grep -q 'ADD COLUMN AccessExclusiveLock; ADD CONSTRAINT ... NOT VALID AccessExclusiveLock; VALIDATE CONSTRAINT ShareUpdateExclusiveLock; DROP COLUMN AccessExclusiveLock' "$OUT/s2.txt" \
  && grep -q 'NOT NULL column: t$\|left the column NOT NULL: t' "$OUT/s2.txt" && grep -q 'orders ShareRowExclusiveLock (waiting).*refunds ShareRowExclusiveLock (held)' "$OUT/s2.txt" \
  && [ "$("$PY" - "$(cygpath -w "$OUT/s2.txt" 2>/dev/null || echo "$OUT/s2.txt")" <<'EOF'
import re, sys
t = {}
for line in open(sys.argv[1]):
    m = re.match(r"  (.+?)\s+([0-9.]+) ms", line)
    if m: t[m.group(1).strip()] = float(m.group(2))
fast = t["ADD COLUMN flag int DEFAULT 0 (constant default)"]; slow = t["ADD COLUMN created timestamptz DEFAULT clock_timestamp()"]
nn1 = t["ALTER COLUMN customer SET NOT NULL (no proof)"]; nn2 = t["ALTER COLUMN customer SET NOT NULL (CHECK already validated)"]
nv = t["ADD CONSTRAINT amount_max CHECK (amount < 10000) NOT VALID"]; nnd = t["ADD COLUMN flag2 int NOT NULL DEFAULT 0"]
print(1 if slow > 20 * fast and nn1 > 5 * nn2 and nv < 20 and nnd < 20 else 0)
EOF
)" = 1 ] \
  && ok "constant and NOT NULL defaults were metadata changes and a volatile default or a type change rewrote the table; NOT VALID was instant and VALIDATE took a weaker lock; SET NOT NULL skipped its scan once a validated CHECK proved it, and PostgreSQL 18's NOT NULL ... NOT VALID worked too; a foreign key locked both tables" || bad "ALTER forms"

section "3. CREATE INDEX versus CREATE INDEX CONCURRENTLY under concurrent writes"
writer() { ( for i in $(seq 1 60); do echo "INSERT INTO orders (customer, amount) VALUES ('w$i', 1);"; echo "SELECT pg_sleep(0.1);"; done ) | qt > "$1"; }
idx() { # $1 label, $2 SQL
  writer "$OUT/idx-$1-writes.txt" & local pw=$!; sleep 1
  echo "$2" | qt > "$OUT/idx-$1.txt"; wait $pw; }
idx plain "CREATE INDEX orders_customer_a ON orders (customer);"
idx concurrent "CREATE INDEX CONCURRENTLY orders_customer_b ON orders (customer);"
wmax() { awk '/^Time:/{n++; if (n % 2 == 1) print $2}' "$1" | sort -n | tail -1; }
TXN=$(printf "BEGIN;\nCREATE INDEX CONCURRENTLY orders_amount ON orders (amount);\nROLLBACK;\n" | q | grep -m1 ERROR)
# a concurrent unique index on duplicate values fails and leaves an INVALID index behind
BADIDX=$(echo "CREATE UNIQUE INDEX CONCURRENTLY orders_customer_uq ON orders (customer);" | q | grep -m1 ERROR)
INVALID=$(echo "select indexrelid::regclass || ' valid=' || indisvalid || ' ready=' || indisready from pg_index where indexrelid = 'orders_customer_uq'::regclass" | q)
wmed() { awk '/^Time:/{n++; if (n % 2 == 1) print $2}' "$1" | sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }
{
echo "  plain CREATE INDEX: $(maxms < "$OUT/idx-plain.txt") ms; concurrent inserts meanwhile, slowest $(wmax "$OUT/idx-plain-writes.txt") ms, median $(wmed "$OUT/idx-plain-writes.txt") ms"
echo "  CREATE INDEX CONCURRENTLY: $(maxms < "$OUT/idx-concurrent.txt") ms; concurrent inserts meanwhile, slowest $(wmax "$OUT/idx-concurrent-writes.txt") ms, median $(wmed "$OUT/idx-concurrent-writes.txt") ms"
echo "  inside a transaction: $TXN"
echo "  CREATE UNIQUE INDEX CONCURRENTLY on duplicates: $BADIDX; left behind: $INVALID"
} | tee "$OUT/s3.txt"
PW=$(wmax "$OUT/idx-plain-writes.txt"); CW=$(wmax "$OUT/idx-concurrent-writes.txt")
[ "$("$PY" -c "import sys; print(1 if float(sys.argv[1]) > 300 and float(sys.argv[2]) < float(sys.argv[1]) / 3 else 0)" "$PW" "$CW")" = 1 ] \
  && echo "$TXN" | grep -q 'cannot run inside a transaction block' && echo "$INVALID" | grep -q 'valid=f' \
  && ok "a plain index build blocked concurrent inserts for most of the build; the concurrent build did not; CONCURRENTLY cannot run in a transaction, and a failed one left an INVALID index" || bad "indexes"

section "4. Renaming a column: directly, and by expand and contract with two app versions running"
# start from a clean table shape: drop what sections 2 and 3 left (indexes, extra columns, constraints)
q >/dev/null <<'EOF'
DROP INDEX IF EXISTS orders_customer_a, orders_customer_b, orders_customer_uq;
ALTER TABLE orders DROP COLUMN IF EXISTS flag, DROP COLUMN IF EXISTS created, DROP COLUMN IF EXISTS note_plain, DROP COLUMN IF EXISTS note_guarded,
  DROP CONSTRAINT IF EXISTS amount_pos, DROP CONSTRAINT IF EXISTS amount_max, DROP CONSTRAINT IF EXISTS probe_v, DROP CONSTRAINT IF EXISTS cust_nn, DROP CONSTRAINT IF EXISTS cust_nn18;
ALTER TABLE orders ALTER COLUMN customer DROP NOT NULL;
VACUUM FULL orders;
EOF
STATE=$(echo "select string_agg(column_name, ',' order by ordinal_position) from information_schema.columns where table_name = 'orders'" | q)
STATE="columns $STATE; indexes $(echo "select string_agg(indexrelid::regclass::text, ',') from pg_index where indrelid = 'orders'::regclass" | q); $(echo "select pg_size_pretty(pg_total_relation_size('orders'))" | q)"
# app v1 uses customer, app v2 uses customer_name. Each request: an insert, an update of that row, a read. $4 = requests
appv() { # $1 version, $2 output, $3 name prefix, $4 number of requests (default 40)
  local px=${3:-$1} n=${4:-40} col=customer; [ "$1" = v2 ] && col=customer_name
  ( for i in $(seq 1 $n); do
      echo "INSERT INTO orders ($col, amount) VALUES ('$px-$i', 2) RETURNING 'ok';"
      echo "UPDATE orders SET $col = '$px-$i-upd' WHERE $col = '$px-$i' RETURNING 'ok';"
      echo "SELECT 'ok' FROM orders WHERE $col = '$px-$i-upd' LIMIT 1;"
      echo "SELECT pg_sleep(0.05);"
    done ) | q > "$2"; }
errs() { grep -c '^ERROR' "$1"; }
q >/dev/null <<'EOF'
CREATE INDEX orders_customer ON orders (customer);
EOF
# a) direct rename while v1 is running
appv v1 "$OUT/rename-v1.txt" & PV=$!; sleep 1
echo "ALTER TABLE orders RENAME COLUMN customer TO customer_name;" | q > "$OUT/rename.txt"; wait $PV
DIRECT="v1: $(errs "$OUT/rename-v1.txt") errors of 120 statements, first: $(grep -m1 '^ERROR' "$OUT/rename-v1.txt")"
echo "ALTER TABLE orders RENAME COLUMN customer_name TO customer;" | q >/dev/null
# b) expand while v1 keeps running: a new column and index, a trigger that copies whichever column changed,
# and a backfill in id ranges of 50,000; every DDL statement runs with lock_timeout
appv v1 "$OUT/during-v1.txt" p0 150 & PD=$!
WAL0=$(echo "select pg_current_wal_lsn()" | q); DEAD0=$(echo "select n_dead_tup from pg_stat_user_tables where relname = 'orders'" | q)
q > "$OUT/expand.txt" <<'EOF'
SET lock_timeout = '2s';
ALTER TABLE orders ADD COLUMN customer_name text;
CREATE FUNCTION sync_customer() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.customer_name IS NULL THEN NEW.customer_name := NEW.customer; END IF;
    IF NEW.customer IS NULL THEN NEW.customer := NEW.customer_name; END IF;
  ELSIF NEW.customer IS DISTINCT FROM OLD.customer THEN NEW.customer_name := NEW.customer;
  ELSIF NEW.customer_name IS DISTINCT FROM OLD.customer_name THEN NEW.customer := NEW.customer_name;
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER orders_sync BEFORE INSERT OR UPDATE ON orders FOR EACH ROW EXECUTE FUNCTION sync_customer();
EOF
MAXID=$(echo "select max(id) from orders" | q)
t0=$(date +%s%N); B=0
for lo in $(seq 1 50000 "$MAXID"); do
  echo "UPDATE orders SET customer_name = customer WHERE id BETWEEN $lo AND $((lo + 49999)) AND customer_name IS NULL;" | q >/dev/null; B=$((B+1))
done; BACKFILL=$(( ($(date +%s%N) - t0) / 1000000 ))
WAL=$(echo "select pg_size_pretty(pg_wal_lsn_diff(pg_current_wal_lsn(), '$WAL0'))" | q); sleep 1
DEAD1=$(echo "select n_dead_tup from pg_stat_user_tables where relname = 'orders'" | q); SIZE1=$(echo "select pg_size_pretty(pg_total_relation_size('orders'))" | q)
echo "SET lock_timeout = '2s'; CREATE INDEX CONCURRENTLY orders_customer_name ON orders (customer_name);" | q >> "$OUT/expand.txt"
wait $PD
LEFT=$(echo "select count(*) from orders where customer_name is null" | q)
appv v1 "$OUT/both-v1.txt" p1 & P1=$!; appv v2 "$OUT/both-v2.txt" p2 & P2=$!; wait $P1 $P2
CROSS=$(q <<'EOF'
select count(*) filter (where customer like 'p2-%-upd') || ' v2 updates visible in customer, '
    || count(*) filter (where customer_name like 'p1-%-upd') || ' v1 updates visible in customer_name, '
    || count(*) filter (where customer like 'p%' and customer is distinct from customer_name) || ' rows where the two differ'
from orders where customer like 'p%' or customer_name like 'p%';
EOF
)
# contract: v1 retired; drop the trigger and the old column
q > "$OUT/contract.txt" <<'EOF'
\timing on
SET lock_timeout = '2s';
DROP TRIGGER orders_sync ON orders; DROP FUNCTION sync_customer();
ALTER TABLE orders DROP COLUMN customer;
EOF
DROPMS=$(grep -oE '^Time: [0-9.]+ ms' "$OUT/contract.txt" | tail -1 | awk '{print $2}')
appv v1 "$OUT/after-contract-v1.txt" p3
{
echo "  table at the start of this section: $STATE"
echo "  a) RENAME COLUMN while v1 runs: $DIRECT"
echo "  b) expand with v1 running throughout (150 requests): column, trigger, $B id-range batches of 50,000 in $BACKFILL ms, WAL written $WAL, dead tuples $DEAD0 -> $DEAD1, table $SIZE1, rows left unfilled $LEFT; expand DDL errors: $(grep -c '^ERROR' "$OUT/expand.txt"); v1 meanwhile: $(errs "$OUT/during-v1.txt") errors of 450"
echo "     v1 and v2 together (insert, update, read): v1 $(errs "$OUT/both-v1.txt") errors, v2 $(errs "$OUT/both-v2.txt") errors of 120 statements each; $CROSS"
echo "  c) contract (trigger dropped, DROP COLUMN customer in $DROPMS ms), then v1 again, as a rollback would run it: $(errs "$OUT/after-contract-v1.txt") errors of 120, first: $(grep -m1 '^ERROR' "$OUT/after-contract-v1.txt")"
} | tee "$OUT/s4.txt"
[ "$(errs "$OUT/rename-v1.txt")" -gt 0 ] && grep -q 'column "customer" .*does not exist' "$OUT/rename-v1.txt" && [ "$LEFT" = 0 ] \
  && [ "$(grep -c '^ERROR' "$OUT/expand.txt")" = 0 ] && [ "$(errs "$OUT/during-v1.txt")" = 0 ] \
  && [ "$(errs "$OUT/both-v1.txt")" = 0 ] && [ "$(errs "$OUT/both-v2.txt")" = 0 ] && grep -q '40 v2 updates visible in customer, 40 v1 updates visible in customer_name, 0 rows where the two differ' <<< "$CROSS" \
  && [ "$(errs "$OUT/after-contract-v1.txt")" = 120 ] \
  && ok "a direct rename broke the running v1 at once; expand (column, sync trigger for inserts and updates, id-range backfill, all with v1 running) caused no errors, and v1 and v2 then ran together with no errors, each seeing the other's inserts and updates; after contract, v1, as a rollback would deploy it, failed every statement" || bad "rename"

section "5. Transactional DDL: a migration that fails halfway"
TD=$(q <<'EOF'
BEGIN;
CREATE TABLE audit_log (id bigint, at timestamptz);
ALTER TABLE orders ADD COLUMN migrated boolean DEFAULT false;
SELECT 1 / 0;
COMMIT;
EOF
)
STATE=$(echo "select (select count(*) from pg_class where relname = 'audit_log') || ' audit_log tables, ' || (select count(*) from information_schema.columns where table_name = 'orders' and column_name = 'migrated') || ' migrated columns'" | q)
{
echo "  migration (CREATE TABLE, ADD COLUMN, then an error) in one transaction: $(echo "$TD" | grep -m1 ERROR); afterwards: $STATE"
} | tee "$OUT/s5.txt"
echo "$TD" | grep -q 'division by zero' && grep -q '0 audit_log tables, 0 migrated columns' "$OUT/s5.txt" \
  && ok "PostgreSQL rolled the whole failed migration back, DDL included" || bad "transactional DDL"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
