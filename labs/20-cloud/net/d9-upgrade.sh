#!/usr/bin/env bash
# D9 lab, section 2 (run by run-d9.sh inside the PostgreSQL 18.7 container "d9-new"): a major-version upgrade with
# logical replication from PostgreSQL 16 ("d9-old", wal_level=logical) to 18 while writes continue, then a switchover.
# An analogue of what RDS Blue/Green Deployments do for PostgreSQL (the chapter cites AWS's documentation for that);
# here every step is done by hand so each can be measured. Output lines start with a tag read by run-d9.sh.
set -u
export PGPASSWORD=lab
old() { psql -h d9-old -U postgres -d app -qtAX -c "$1"; }
new() { psql -h localhost -U postgres -d app -qtAX -c "$1"; }
now() { date +%s.%N; }
sub() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.2f", a - b}'; }
for h in d9-old localhost; do for i in $(seq 1 60); do pg_isready -q -h $h -U postgres && break; sleep 0.5; done; done
psql -h d9-old -U postgres -qtAX -c "create database app" >/dev/null; psql -h localhost -U postgres -qtAX -c "create database app" >/dev/null
echo "VERSIONS old=$(old 'show server_version') new=$(new 'show server_version') old_wal_level=$(old 'show wal_level')"

# the existing database: 50,000 orders
DDL="create table orders (id bigserial primary key, note text, at timestamptz not null default clock_timestamp())"
old "$DDL"; old "insert into orders(note) select 'seed' from generate_series(1, 50000)"
old "create publication upg for table orders"
# logical replication does not copy schema: the new side gets the table first
new "$DDL"
new "create subscription upg connection 'host=d9-old dbname=app user=postgres password=lab' publication upg" 2>&1 | grep -v NOTICE
t0=$(now)
for i in $(seq 1 120); do [ "$(new 'select count(*) from orders')" = 50000 ] && break; sleep 0.25; done
t1=$(now); echo "COPY rows=$(new 'select count(*) from orders') seconds=$(sub "$t1" "$t0")"

# writes continue on the old side: 50 inserts a second
echo "insert into orders(note) values ('live');" > /tmp/ins.sql
pgbench -n -h d9-old -U postgres -f /tmp/ins.sql -R 50 -T 10 app > /tmp/pgb-old.log 2>&1 & W=$!
sleep 6
lag=$(old "select pg_wal_lsn_diff(pg_current_wal_lsn(), confirmed_flush_lsn) from pg_replication_slots where slot_name = 'upg'")
echo "LIVE slot_lag_bytes=$lag old_rows_so_far=$(old 'select count(*) from orders')"

# switchover: stop writes, wait until the new side has everything, fix sequences, move the writer
wait $W 2>/dev/null; ts=$(now)                   # the writer stops after its 10 s: writes are frozen from here
oc=$(old 'select count(*) from orders'); om=$(old 'select max(id) from orders')
for i in $(seq 1 200); do [ "$(new 'select count(*) from orders')" = "$oc" ] && break; sleep 0.05; done
tc=$(now)
new "alter subscription upg disable"
dup=$(new "insert into orders(note) values ('first write on 18')" 2>&1 | grep -o 'duplicate key value violates unique constraint "orders_pkey"' | head -1)
seqv=$(new "select last_value from orders_id_seq")
new "select setval('orders_id_seq', (select max(id) from orders))" >/dev/null
pgbench -n -h localhost -U postgres -f /tmp/ins.sql -R 50 -T 5 app > /tmp/pgb-new.log 2>&1
tn=$(now)
first_new=$(new "select extract(epoch from min(at)) from orders where id > $om")
last_old=$(old "select extract(epoch from max(at)) from orders")
echo "SWITCH old_rows=$oc caught_up_seconds=$(sub "$tc" "$ts") sequence_on_new=$seqv first_insert_without_setval=${dup:-ok}"
echo "GAP write_gap_seconds=$(sub "$first_new" "$last_old")"
echo "CHECK old_rows=$oc new_rows_up_to_cutover=$(new "select count(*) from orders where id <= $om") distinct_ids=$(new 'select count(distinct id) = count(*) from orders') new_rows_after=$(new "select count(*) from orders where id > $om")"
