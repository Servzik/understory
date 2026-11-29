#!/usr/bin/env bash
# G15 lab: disaster recovery with PostgreSQL 18.7 on one machine: replication lag as RPO, synchronous replication,
# failover, split brain and fail-back with pg_rewind, and point-in-time recovery from a base backup and a WAL archive.
# A Python client (client/dr.py, psycopg 3.3.9) writes numbered rows and records every acknowledged one, so data loss
# is counted against what the database said it had committed.
#   0. Setup: a primary with WAL archiving (archive_timeout 10 s) and 2,000,000 pgbench rows; an asynchronous replica.
#   1. Replication lag under 200 writes a second.
#   2. RPO with asynchronous replication: the replica is cut off for 10 s, then the primary is killed; promote.
#   3. Split brain and fail-back: the old primary is started again without fencing, both accept writes; pg_rewind
#      makes it a replica of the new primary, against a full re-clone with pg_basebackup.
#   4. Synchronous replication: commit latency, a 5 s cut (commits wait), and a failover under load.
#   5. Point-in-time recovery: a bad change at a known time, a restore to just before it, and the RPO of a restore
#      from the archive alone after the primary's disk is lost.
# Needs Docker, bash and Python 3 on the host (to read JSON; the client runs in a container). Builds g15-client:lab.
# No host ports. Removes the containers, volumes and network it creates (KEEP=1 keeps them; the image stays).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PG=postgres:18.7; PYI=python:3.14.10-slim; CL=g15-client:lab; NET=g15-net
D=/var/lib/postgresql/18/docker
OUT="$HERE/out/g15-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/g15.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
CONT="g15-p g15-r1 g15-s g15-s2 g15-b g15-rst g15-rst2 g15-w1 g15-w2 g15-w3 g15-dns"
VOLS="g15-p g15-r1 g15-s g15-s2 g15-b g15-arch g15-arch2 g15-arch3 g15-backup g15-reclone g15-rst g15-rst2"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  if [ "${KEEP:-0}" != 1 ]; then docker rm -fv $CONT >/dev/null 2>&1; docker volume rm $VOLS >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1
  else echo "  kept: containers, volumes and network $NET; remove with: docker rm -fv $CONT; docker volume rm $VOLS; docker network rm $NET"; fi
  rm -f "$LOCK"; true
}
now_ms() { date +%s%3N; }
[ "$(date +%N)" = N ] && now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }   # BSD date (macOS)
# the containers' clock (the Docker VM's), to compare with the client's acknowledgement times
vm_ms() { docker exec "$1" date +%s%3N | tr -d '\r'; }
q() { docker exec "$1" psql -U postgres -Atc "$2" 2>&1 | tr -d '\r'; }
ready() { for i in $(seq 1 90); do docker exec "$1" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && return 0; sleep 1; done; bad "$1 did not become ready"; return 1; }
cl() { docker run --rm --network $NET -v "$(winpath "$OUT"):/out" $CL "$@" | tr -d '\r'; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
# writer NAME HOST SECONDS RATE START TAG: starts in the background; its acks go to $OUT/NAME.acks
writer() { docker run -d --name "$1" --network $NET -v "$(winpath "$OUT"):/out" $CL write "$2" "$3" "$4" "$5" "/out/$1.acks" "$6" >/dev/null; }
wsum() { docker wait "$1" >/dev/null; docker rm "$1" >/dev/null; cat "$OUT/$1.acks.summary"; mv "$OUT/$1.acks" "$OUT/$1-$2.acks"; mv "$OUT/$1.acks.summary" "$OUT/$1-$2.summary"; }
# a primary: NAME VOLUME ARCHIVE-VOLUME [extra -c settings]
primary() {
  local n=$1 v=$2 a=$3; shift 3
  docker run --rm -v $a:/archive $PG chown postgres:postgres /archive >/dev/null
  docker run -d --name $n --network $NET -e POSTGRES_HOST_AUTH_METHOD=trust -v $v:/var/lib/postgresql -v $a:/archive \
    -v "$(winpath "$HERE/pg"):/docker-entrypoint-initdb.d:ro" $PG -c cluster_name=$n -c archive_mode=on \
    -c "archive_command=test ! -f /archive/%f && cp %p /archive/%f" -c archive_timeout=10 "$@" >/dev/null || { bad "cannot start $n"; exit 1; }
  ready $n || exit 1
}
# a streaming replica: NAME VOLUME PRIMARY SLOT (application_name = NAME through cluster_name)
replica() {
  local n=$1 v=$2 p=$3 s=$4
  docker run -d --name $n --network $NET -v $v:/var/lib/postgresql --entrypoint bash $PG -c \
    "set -e; mkdir -p $D; chown -R postgres:postgres /var/lib/postgresql; chmod 700 $D; \
     gosu postgres pg_basebackup -h $p -U postgres -D $D -R -X stream -C -S $s -c fast; exec gosu postgres postgres -c cluster_name=$n" >/dev/null \
    || { bad "cannot start $n"; exit 1; }
  ready $n || exit 1
  for i in $(seq 1 60); do [ "$(q $p "SELECT count(*) FROM pg_stat_replication WHERE application_name = '$n' AND state = 'streaming'")" = 1 ] && return 0; sleep 1; done
  bad "$n is not streaming from $p"; exit 1
}
promote() {  # NAME: prints the milliseconds from pg_promote to accepting writes
  local t0=$(now_ms)
  q $1 "SELECT pg_promote(true, 60)" >/dev/null
  for i in $(seq 1 600); do [ "$(q $1 "SELECT pg_is_in_recovery()")" = f ] && { echo $(( $(now_ms) - t0 )); return; }; sleep 0.1; done
  echo never
}

section "0. Setup: PostgreSQL $PG, a primary with WAL archiving, 2,000,000 rows, an asynchronous replica"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-g15.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g15.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it (docker rm -fv $c) and run again"; rm -f "$LOCK"; exit 1; }; done
for v in $VOLS; do docker volume inspect $v >/dev/null 2>&1 && { bad "a volume named $v exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
for img in $PG $PYI; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker build -q -t $CL "$(winpath "$HERE/client")" >/dev/null || { bad "cannot build $CL"; exit 1; }
docker network create $NET >/dev/null || { bad "cannot create network $NET"; exit 1; }
primary g15-p g15-p g15-arch
t0=$(now_ms); docker exec g15-p pgbench -U postgres -i -q -s 20 postgres >/dev/null 2>&1; tl=$(( $(now_ms) - t0 ))
size=$(q g15-p "SELECT pg_size_pretty(pg_database_size('postgres'))")
echo "  $(q g15-p 'SELECT version()' | cut -d, -f1); data checksums $(q g15-p 'SHOW data_checksums'); pgbench -s 20 loaded in $tl ms: $(q g15-p 'SELECT count(*) FROM pgbench_accounts') rows, database $size"
replica g15-r1 g15-r1 g15-p r1
echo "  replica g15-r1 streaming from g15-p: $(q g15-p "SELECT application_name || ' ' || state || ' ' || sync_state FROM pg_stat_replication")"

section "1. Replication lag under 200 writes a second (asynchronous)"
writer g15-w1 g15-p 20 200 1 lag
sleep 3; lg=$(cl lag g15-p 15)
s1=$(wsum g15-w1 lag)
echo "  lag: $lg"
echo "  writer: $s1"
lmed=$(echo "$lg" | js 'd["replay_lag_ms_median"]'); lmax=$(echo "$lg" | js 'd["replay_lag_ms_max"]'); bmed=$(echo "$lg" | js 'd["bytes_median"]')
ap50=$(echo "$s1" | js '"%.2f" % d["p50_ms"]'); ap99=$(echo "$s1" | js '"%.2f" % d["p99_ms"]')
awk -v m="$lmed" -v s="$(echo "$lg" | js 'd["samples"]')" 'BEGIN{exit !(s >= 10 && m < 1000)}' \
  && ok "with the replica connected, the asynchronous lag was small: replay_lag median $lmed ms (max $lmax ms), median $bmed bytes behind; commits took $ap50 ms (p50) and $ap99 ms (p99)" \
  || bad "lag: $lg"

section "2. RPO with asynchronous replication: the replica is cut off for 10 s, then the primary dies"
writer g15-w1 g15-p 30 200 100000 rpo
ipof() { docker inspect -f "{{(index .NetworkSettings.Networks \"$NET\").IPAddress}}" $1; }
ipp=$(ipof g15-p); ipr=$(ipof g15-r1)
sleep 5; tc=$(vm_ms g15-p); docker network disconnect $NET g15-r1; echo "  replica disconnected"
sleep 9.5
# a probe resolving g15-p every 0.1 s across the kill, in the containers' clock
docker run -d --name g15-dns --network $NET --entrypoint sh $CL -c 'end=$(( $(date +%s) + 5 )); while [ $(date +%s) -lt $end ]; do echo "$(date +%s%3N) $(timeout 0.3 getent hosts g15-p | cut -d" " -f1)"; sleep 0.1; done' >/dev/null
sleep 0.5; docker kill -s KILL g15-p >/dev/null; tk=$(vm_ms g15-r1); echo "  primary killed $(( tk - tc )) ms after the cut began (container clock)"
docker network connect $NET g15-r1
echo "  addresses: g15-p was $ipp; g15-r1 was $ipr, and after reconnecting it has $(ipof g15-r1)"
pt=$(promote g15-r1); echo "  g15-r1 promoted: accepting writes $pt ms after pg_promote()"
s2=$(wsum g15-w1 rpo)
c2=$(cl check g15-r1 /out/g15-w1-rpo.acks)
echo "  writer: $s2"
echo "  acknowledged rows on the promoted replica: $c2"
post=$(awk -v k="$tk" '$2 > k' "$OUT/g15-w1-rpo.acks" | wc -l | tr -d ' ')
echo "  writes the client, still connecting to the name g15-p, had acknowledged after the kill: $post (whatever answered at g15-p's old address)"
docker wait g15-dns >/dev/null; docker logs g15-dns > "$OUT/dns.log" 2>&1; docker rm g15-dns >/dev/null
dns=$(awk -v k="$tk" 'NF >= 2 {l = $1} END {print (l ? l - k : "never")}' "$OUT/dns.log")
echo "  the name g15-p last resolved $dns ms relative to docker kill returning (negative: before it; probe every 0.1 s for 5 s; $OUT/dns.log)"
miss=$(echo "$c2" | js 'd["missing"]'); nr=$(echo "$c2" | js 'd["nranges"]')
win=$(echo "$c2" | js '"%.1f" % ((d["last_missing_ack_ms"] - d["first_missing_ack_ms"]) / 1000) if d["missing"] else "0"')
echo "$miss $win $pt" > "$OUT/rpo.txt"
[ "$nr" = 1 ] && awk -v m="$miss" -v w="$win" -v c="$(( tk - tc ))" 'BEGIN{exit !(m >= 100 * w && w >= c/1000 - 1.5 && w <= c/1000 + 0.5)}' \
  && ok "the primary had acknowledged $miss writes that never reached the replica, one contiguous range covering $win s of acknowledgements: the $(( tk - tc )) ms from the cut to the kill; asynchronous replication's RPO is the lag at the moment of failure, here the whole cut" \
  || bad "async RPO: missing $miss in $nr ranges over $win s (cut to kill $(( tk - tc )) ms)"

section "3. Split brain and fail-back"
docker start g15-p >/dev/null; ready g15-p
echo "  the old primary started again without fencing: in recovery? $(q g15-p 'SELECT pg_is_in_recovery()'); timelines: old $(q g15-p 'SELECT timeline_id FROM pg_control_checkpoint()'), new $(q g15-r1 'SELECT timeline_id FROM pg_control_checkpoint()')"
writer g15-w2 g15-p 5 50 300000 oldprimary; writer g15-w3 g15-r1 5 50 400000 newprimary
so=$(wsum g15-w2 split); sn=$(wsum g15-w3 split)
ao=$(echo "$so" | js 'd["acked"]'); an=$(echo "$sn" | js 'd["acked"]')
echo "  for 5 s both accepted writes: old primary acknowledged $ao, new primary $an"
docker stop -t 30 g15-p >/dev/null
t0=$(now_ms)
docker run --rm --network $NET -v g15-p:/var/lib/postgresql --user postgres $PG pg_rewind --target-pgdata=$D \
  --source-server="host=g15-r1 user=postgres dbname=postgres" -R > "$OUT/rewind.log" 2>&1; rc=$?
tr=$(( $(now_ms) - t0 ))
echo "  pg_rewind exit $rc in $tr ms: $(grep -i 'done\|servers diverged\|rewinding' "$OUT/rewind.log" | tr '\n' ' ' | cut -c1-200)"
# pg_rewind copies the source's configuration files too, including the new primary's own leftover
# primary_slot_name ('r1', from when it was a replica): replace the replication settings and give the old primary
# a slot of its own on the new one
stale=$(docker run --rm -v g15-p:/var/lib/postgresql $PG grep -c "primary_slot_name = 'r1'" $D/postgresql.auto.conf)
echo "  after pg_rewind the old primary's postgresql.auto.conf contains the new primary's primary_slot_name 'r1': $stale line(s)"
q g15-r1 "SELECT pg_create_physical_replication_slot('oldp')" >/dev/null
docker run --rm -v g15-p:/var/lib/postgresql --user postgres $PG bash -c "sed -i '/^primary_slot_name/d; /^primary_conninfo/d' $D/postgresql.auto.conf && \
  printf \"primary_conninfo = 'host=g15-r1 user=postgres application_name=g15-p'\nprimary_slot_name = 'oldp'\n\" >> $D/postgresql.auto.conf"
docker start g15-p >/dev/null; ready g15-p
for i in $(seq 1 60); do [ "$(q g15-r1 "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'")" -ge 1 ] && break; sleep 1; done
rec=$(q g15-p 'SELECT pg_is_in_recovery()'); strm=$(q g15-r1 "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'")
sleep 2
oldrows=$(q g15-p "SELECT count(*) FROM t WHERE tag = 'oldprimary'"); newrows=$(q g15-p "SELECT count(*) FROM t WHERE tag = 'newprimary'")
docker volume create g15-reclone >/dev/null
t0=$(now_ms)
docker run --rm --network $NET -v g15-reclone:/var/lib/postgresql $PG bash -c "mkdir -p $D && chown -R postgres:postgres /var/lib/postgresql && chmod 700 $D && gosu postgres pg_basebackup -h g15-r1 -U postgres -D $D -X stream -c fast" > "$OUT/reclone.log" 2>&1
tb=$(( $(now_ms) - t0 ))
echo "  the old primary now: in recovery $rec, streaming from g15-r1 ($strm standby); its rows from the split: $oldrows (of $ao it had acknowledged); rows from the new primary: $newrows of $an"
echo "  fail-back cost: pg_rewind $tr ms against a full re-clone with pg_basebackup in $tb ms ($size of data)"
echo "$ao $an $oldrows $newrows $tr $tb" > "$OUT/failback.txt"
[ "$rc" = 0 ] && [ "$ao" -gt 0 ] && [ "$an" -gt 0 ] && [ "$rec" = t ] && [ "$strm" -ge 1 ] && [ "$oldrows" = 0 ] && [ "$newrows" = "$an" ] \
  && ok "without fencing both primaries accepted writes ($ao and $an); pg_rewind turned the old primary into a replica of the new one in $tr ms (a full re-clone took $tb ms; both include starting a container), and in doing so discarded all $ao writes it had acknowledged during the split" \
  || bad "fail-back: rewind rc $rc; acked old $ao new $an; recovery $rec streaming $strm; old rows $oldrows new rows $newrows; rewind $tr ms re-clone $tb ms"

section "4. Synchronous replication"
# synchronous_standby_names is set only once the standby streams: set at start, the image's own initialisation
# commits would wait for a standby that does not exist yet
primary g15-s g15-s g15-arch3      # each primary archives to its own volume: WAL file names repeat across clusters
replica g15-s2 g15-s2 g15-s s2
# a name with a hyphen must be double-quoted in synchronous_standby_names: unquoted, ALTER SYSTEM rejects the value
r=$(q g15-s "ALTER SYSTEM SET synchronous_standby_names = '\"g15-s2\"'"); [ "$r" = "ALTER SYSTEM" ] || { bad "ALTER SYSTEM: $r"; exit 1; }
q g15-s "SELECT pg_reload_conf()" >/dev/null
for i in $(seq 1 30); do [ "$(q g15-s "SELECT sync_state FROM pg_stat_replication WHERE application_name = 'g15-s2'")" = sync ] && break; sleep 1; done
[ "$(q g15-s "SELECT sync_state FROM pg_stat_replication WHERE application_name = 'g15-s2'")" = sync ] || { bad "g15-s2 is not a synchronous standby"; exit 1; }
echo "  $(q g15-s "SELECT application_name || ' ' || state || ' ' || sync_state FROM pg_stat_replication"); synchronous_commit $(q g15-s 'SHOW synchronous_commit')"
writer g15-w1 g15-s 20 200 1 sync; s4=$(wsum g15-w1 sync)
sp50=$(echo "$s4" | js '"%.2f" % d["p50_ms"]'); sp99=$(echo "$s4" | js '"%.2f" % d["p99_ms"]')
echo "  commit latency: synchronous p50 $sp50 ms, p99 $sp99 ms (asynchronous in section 1: $ap50 ms, $ap99 ms)"
writer g15-w1 g15-s 20 200 100000 cut
sleep 5; t1=$(vm_ms g15-s); docker network disconnect $NET g15-s2; sleep 5; docker network connect $NET g15-s2; t2=$(vm_ms g15-s)
s4c=$(wsum g15-w1 cut)
gap=$(echo "$s4c" | js '"%.1f" % d["max_gap_s"]'); mx=$(echo "$s4c" | js '"%.0f" % d["max_ms"]'); cut=$(awk -v a="$t1" -v b="$t2" 'BEGIN{printf "%.1f", (b - a) / 1000}')
echo "  a cut of $cut s (from before the disconnect to after the reconnect): the longest time without an acknowledged commit was $gap s, the slowest commit took $mx ms; $s4c"
# the same failure as section 2: the standby is cut off, then the primary dies
writer g15-w1 g15-s 20 200 200000 failover
sleep 6; tc=$(vm_ms g15-s); docker network disconnect $NET g15-s2; sleep 2
docker kill -s KILL g15-s >/dev/null; tk=$(vm_ms g15-s2); docker network connect $NET g15-s2
# only writes acknowledged before the kill count: later ones may have gone to the promoted standby itself
ps=$(promote g15-s2); s4f=$(wsum g15-w1 failover); c4=$(cl check g15-s2 /out/g15-w1-failover.acks $tk)
during=$(awk -v a="$tc" -v b="$tk" '$2 > a && $2 <= b' "$OUT/g15-w1-failover.acks" | wc -l | tr -d ' ')
post4=$(awk -v k="$tk" '$2 > k' "$OUT/g15-w1-failover.acks" | wc -l | tr -d ' ')
echo "  standby cut off, primary killed $(( tk - tc )) ms later, g15-s2 promoted in $ps ms; writes acknowledged between the cut and the kill: $during; acknowledged before the kill, on g15-s2: $c4; acknowledged after the kill under the old name: $post4"
m4=$(echo "$c4" | js 'd["missing"]'); a4=$(echo "$c4" | js 'd["acked"]')
echo "$sp50 $sp99 $gap $cut $m4 $a4 $during" > "$OUT/sync.txt"
awk -v g="$gap" -v s="$sp50" -v a="$ap50" -v m="$m4" -v n="$a4" 'BEGIN{exit !(g >= 4 && s > a && m == 0 && n >= 200)}' \
  && ok "with synchronous replication every commit waited for the standby (p50 $sp50 ms against $ap50 ms asynchronous), writes stopped for $gap s during a $cut s cut, and when the primary died during a cut all $a4 acknowledged writes were on the promoted standby" \
  || bad "sync: p50 $sp50 vs $ap50, gap $gap s, missing $m4 of $a4"

section "5. Point-in-time recovery from a base backup and the WAL archive"
primary g15-b g15-b g15-arch2
docker exec g15-b pgbench -U postgres -i -q -s 20 postgres >/dev/null 2>&1
docker run --rm -v g15-backup:/backup $PG chown postgres:postgres /backup >/dev/null
t0=$(now_ms)
docker run --rm --network $NET -v g15-backup:/backup --user postgres $PG pg_basebackup -h g15-b -U postgres -D /backup/base -X stream -c fast > "$OUT/basebackup.log" 2>&1
tbb=$(( $(now_ms) - t0 )); echo "  base backup taken in $tbb ms"
writer g15-w1 g15-b 30 100 1 pitr
sleep 15
# both forms of the target time from one statement: two docker exec calls are about 0.4 s apart on this host
read tbad1 tbad2 tbadms <<< "$(q g15-b "SELECT now()::text || ' ' || (extract(epoch FROM now()) * 1000)::bigint")"; tbad="$tbad1 $tbad2"
q g15-b "DROP TABLE pgbench_accounts" >/dev/null; echo "  the bad change: DROP TABLE pgbench_accounts at $tbad"
s5=$(wsum g15-w1 pitr)
q g15-b "SELECT pg_switch_wal()" >/dev/null
arch=no; for i in $(seq 1 30); do [ "$(q g15-b "SELECT last_archived_wal = pg_walfile_name(pg_current_wal_lsn() - 1) FROM pg_stat_archiver")" = t ] && { arch=yes; break; }; sleep 1; done
[ $arch = yes ] || bad "the WAL segment with the bad change was not archived within 30 s"
restore() {  # NAME VOLUME TARGET-SETTING: copy the base backup, set recovery, start; prints copy ms and start-to-ready ms
  local n=$1 v=$2 tgt=$3 t0 t1
  t0=$(now_ms)
  docker run --rm -v g15-backup:/backup -v $v:/var/lib/postgresql $PG bash -c "mkdir -p $D && cp -a /backup/base/. $D/ && \
    chown -R postgres:postgres /var/lib/postgresql && chmod 700 $D && touch $D/recovery.signal && \
    printf \"restore_command = 'cp /archive/%%f %%p'\n$tgt\n\" >> $D/postgresql.auto.conf" >/dev/null
  t1=$(now_ms)
  docker run -d --name $n --network $NET -v $v:/var/lib/postgresql -v g15-arch2:/archive:ro $PG >/dev/null
  for i in $(seq 1 600); do
    [ "$(q $n "SELECT pg_is_in_recovery()" 2>/dev/null)" = f ] && break
    [ "$(docker inspect -f '{{.State.Running}}' $n)" = true ] || { docker logs --tail 20 $n > "$OUT/$n.log" 2>&1; echo "  ($n exited; see $OUT/$n.log)" >&2; break; }
    sleep 0.2
  done
  echo "$(( t1 - t0 )) $(( $(now_ms) - t1 ))"
}
read cp1 st1 <<< "$(restore g15-rst g15-rst "recovery_target_time = '$tbad'\nrecovery_target_inclusive = false\nrecovery_target_action = 'promote'")"
acc=$(q g15-rst "SELECT count(*) FROM pgbench_accounts"); after=$(q g15-rst "SELECT count(*) FROM t WHERE ts >= '$tbad'")
c5=$(cl check g15-rst /out/g15-w1-pitr.acks $tbadms)
echo "  restore to just before the bad change: copy $cp1 ms, start and replay $st1 ms (RTO $(( cp1 + st1 )) ms for $size); pgbench_accounts rows $acc; rows written after the target: $after; writes acknowledged before it: $c5"
m5=$(echo "$c5" | js 'd["missing"]'); a5=$(echo "$c5" | js 'd["acked"]')
echo "$cp1 $st1 $acc $after $m5 $a5 $tbb" > "$OUT/pitr.txt"
[ "$acc" = 2000000 ] && [ "$after" = 0 ] && [ "$m5" = 0 ] && [ "$a5" -ge 500 ] \
  && ok "point-in-time recovery brought back the dropped table (2,000,000 rows) and all $a5 writes acknowledged before the bad change, and nothing after it, in $(( cp1 + st1 )) ms from copy to accepting writes" \
  || bad "PITR: accounts $acc, rows after target $after, missing $m5 of $a5"
# the archive alone: more writes, then the primary and its disk are lost without a final WAL switch
writer g15-w1 g15-b 25 100 500000 archonly
sleep 20; docker kill -s KILL g15-b >/dev/null; tk=$(vm_ms g15-rst); sa=$(wsum g15-w1 archonly)
read cp2 st2 <<< "$(restore g15-rst2 g15-rst2 "recovery_target_action = 'promote'")"
c6=$(cl check g15-rst2 /out/g15-w1-archonly.acks)
lw=$(echo "$c6" | js '"%.1f" % (('"$tk"' - d["first_missing_ack_ms"]) / 1000) if d["missing"] else "0"')
echo "  restore from the archive alone after losing the primary under load: copy $cp2 ms, replay $st2 ms; writer: $sa; acknowledged writes: $c6; the lost ones cover the last $lw s before the kill"
m6=$(echo "$c6" | js 'd["missing"]')
echo "$m6 $lw $cp2 $st2" > "$OUT/archonly.txt"
awk -v m="$m6" -v w="$lw" 'BEGIN{exit !(m > 0 && w <= 12)}' \
  && ok "restoring from the archive alone lost the $m6 acknowledged writes of the last $lw s, not yet in an archived WAL segment: the RPO of backup-based recovery is bounded by archive_timeout (10 s here)" \
  || bad "archive only: missing $m6 over $lw s"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
