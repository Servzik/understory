#!/usr/bin/env bash
# G16 lab: database reliability with PostgreSQL 18.7 on one machine: what a connection costs, what happens at
# max_connections and with a pooler, how throughput depends on pool size, and high availability with Patroni:
# a planned switchover, fencing when the primary loses the consensus store, and a crash.
#   0. Setup: images g16-pg:lab (PostgreSQL 18.7 + PgBouncer 1.26.1 + Patroni 4.1.5) and g15-client:lab.
#   1. Connections: setup cost (pgbench with and without -C), memory per idle connection, max_connections
#      exhausted directly and through PgBouncer in transaction mode.
#   2. Pool size: the TPC-B-like pgbench script with 200 clients through PgBouncer pools of 4 to 128 server
#      connections (four PgBouncer processes sharing the port with so_reuseport) and directly, against a database
#      limited to 4 CPUs; then one PgBouncer process against four at a pool of 16 (the pooler's own ceiling).
#   3. Patroni (3 nodes, one etcd v3.7.4) on three networks (clients, cluster, etcd): a switchover; the primary
#      isolated while clients can still reach it, from etcd only, from etcd and the replicas, and the same with
#      synchronous_mode (does it stop taking writes before another node starts, and what is lost?); a crash.
# Needs Docker, bash and Python 3 on the host. Builds g16-pg:lab (from ha/) and g15-client:lab (from client/).
# No host ports. Removes the containers, volumes and networks it creates (KEEP=1 keeps them; images stay).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
IMG=g16-pg:lab; CL=g15-client:lab; ETCD=gcr.io/etcd-development/etcd:v3.7.4; NET=g16-app; CNET=g16-net; DCS=g16-dcs
SECS=${SECS:-15}            # seconds per pgbench measurement in sections 1 and 2
CPUS=${CPUS:-4}             # CPU limit of the database in sections 1 and 2
OUT="$HERE/out/g16-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/cfg"
LOCK="$HERE/out/g16.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
CONT="g16-db g16-pgb g16-bench g16-hold g16-etcd g16-n1 g16-n2 g16-n3 g16-roles g16-w1 g16-w2"
VOLS="g16-db g16-n1 g16-n2 g16-n3"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  if [ "${KEEP:-0}" != 1 ]; then docker rm -fv $CONT >/dev/null 2>&1; docker volume rm $VOLS >/dev/null 2>&1; docker network rm $NET $CNET $DCS >/dev/null 2>&1
  else echo "  kept: containers, volumes and networks; remove with: docker rm -fv $CONT; docker volume rm $VOLS; docker network rm $NET $CNET $DCS"; fi
  rm -f "$LOCK"; true
}
now_ms() { date +%s%3N; }
[ "$(date +%N)" = N ] && now_ms() { perl -MTime::HiRes=time -e 'printf "%d\n", time*1000'; }   # BSD date (macOS)
vm_ms() { docker exec "$1" date +%s%3N | tr -d '\r'; }    # the containers' clock, as in the client's logs
q() { docker exec "$1" psql -U postgres -Atc "$2" 2>&1 | tr -d '\r'; }
qd() { docker exec "$1" psql -U postgres -d "$2" -Atc "$3" 2>&1 | tr -d '\r'; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
cl() { docker run --rm --network $NET -v "$(winpath "$OUT"):/out" $CL "$@" | tr -d '\r'; }
writer() { docker run -d --name "$1" --network $NET -v "$(winpath "$OUT"):/out" $CL write "$2" "$3" "$4" "$5" "/out/$1.acks" "$6" >/dev/null; }
wsum() { docker wait "$1" >/dev/null; docker rm "$1" >/dev/null; mv "$OUT/$1.acks" "$OUT/$1-$2.acks"; mv "$OUT/$1.acks.summary" "$OUT/$1-$2.summary"; cat "$OUT/$1-$2.summary"; }
ready() { for i in $(seq 1 90); do docker exec "$1" pg_isready -h 127.0.0.1 -U postgres >/dev/null 2>&1 && return 0; sleep 1; done; bad "$1 did not become ready"; return 1; }
# pgbench in its own container (not under the database's CPU limit); prints its output
bench() { docker run --rm --name g16-bench --network $NET $IMG pgbench "$@" 2>&1 | tr -d '\r'; }
tps() { sed -n 's/^tps = \([0-9.]*\).*/\1/p' | head -1; }
lat() { sed -n 's/^latency average = \([0-9.]*\) ms.*/\1/p' | head -1; }
# PgBouncer, transaction pooling: POOL server connections in all, PROCS processes sharing port 6432 with
# so_reuseport (PgBouncer is single-threaded; the kernel spreads client connections over the processes), each with
# POOL / PROCS server connections
pgb() {
  local pool=$1 procs=${2:-1}
  docker rm -f g16-pgb >/dev/null 2>&1
  printf '[databases]\nappdb = host=g16-db port=5432 dbname=appdb\n[pgbouncer]\nlisten_addr = 0.0.0.0\nlisten_port = 6432\nunix_socket_dir =\nso_reuseport = 1\nauth_type = trust\nauth_file = /cfg/userlist.txt\npool_mode = transaction\ndefault_pool_size = %s\nmax_client_conn = 2000\nignore_startup_parameters = extra_float_digits\n' "$(( pool / procs ))" > "$OUT/cfg/pgbouncer-$pool-$procs.ini"
  docker run -d --name g16-pgb --network $NET -v "$(winpath "$OUT/cfg"):/cfg:ro" --entrypoint bash $IMG -c \
    "for i in \$(seq 1 $procs); do gosu postgres pgbouncer /cfg/pgbouncer-$pool-$procs.ini & done; wait" >/dev/null
  for i in $(seq 1 30); do docker exec g16-pgb pg_isready -h 127.0.0.1 -p 6432 >/dev/null 2>&1 && { sleep 1; return 0; }; sleep 0.5; done
  bad "PgBouncer did not start"; return 1
}
# the plain database for sections 1 and 2: NAME-less, MAX_CONNECTIONS
db() {
  docker rm -fv g16-db >/dev/null 2>&1; docker volume rm g16-db >/dev/null 2>&1
  docker run -d --name g16-db --network $NET --cpus=$CPUS -e POSTGRES_HOST_AUTH_METHOD=trust -v g16-db:/var/lib/postgresql $IMG \
    -c max_connections=$1 >/dev/null || { bad "cannot start g16-db"; exit 1; }
  ready g16-db || exit 1
  q g16-db "CREATE ROLE app LOGIN" >/dev/null; q g16-db "CREATE DATABASE appdb OWNER app" >/dev/null
  docker exec g16-db pgbench -U app -i -q -s 20 appdb >/dev/null 2>&1 || { bad "pgbench -i failed"; exit 1; }
}
cg() { docker exec g16-db sh -c "grep '^$1 ' /sys/fs/cgroup/memory.stat | cut -d' ' -f2" | tr -d '\r'; }   # bytes

section "0. Setup: images, networks"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-g16.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g16.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it (docker rm -fv $c) and run again"; rm -f "$LOCK"; exit 1; }; done
for v in $VOLS; do docker volume inspect $v >/dev/null 2>&1 && { bad "a volume named $v exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
for n in $NET $CNET $DCS; do docker network inspect $n >/dev/null 2>&1 && { bad "network $n exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
trap cleanup EXIT
docker image inspect $ETCD >/dev/null 2>&1 || docker pull -q $ETCD >/dev/null || { bad "cannot pull $ETCD"; exit 1; }
docker build -q -t $IMG "$(winpath "$HERE/ha")" >/dev/null || { bad "cannot build $IMG"; exit 1; }
docker build -q -t $CL "$(winpath "$HERE/client")" >/dev/null || { bad "cannot build $CL"; exit 1; }
docker network create $NET >/dev/null && docker network create $CNET >/dev/null && docker network create $DCS >/dev/null || { bad "cannot create networks"; exit 1; }
echo "  $(docker run --rm $IMG bash -c 'postgres --version; pgbouncer --version | head -1; patroni --version' | tr -d '\r' | tr '\n' ';' ); etcd $(docker run --rm $ETCD /usr/local/bin/etcd --version | head -1 | tr -d '\r')"
printf '"app" ""\n' > "$OUT/cfg/userlist.txt"

if [ "${ONLY:-all}" != ha ]; then   # ONLY=ha runs section 3 alone
section "1. Connections: setup cost, memory, max_connections"
db 50
echo "  g16-db: --cpus=$CPUS, max_connections $(q g16-db 'SHOW max_connections'), superuser_reserved_connections $(q g16-db 'SHOW superuser_reserved_connections'), reserved_connections $(q g16-db 'SHOW reserved_connections'); pgbench -s 20 as role app in appdb"
b1=$(bench -h g16-db -U app -S -n -c 8 -j 4 -T $SECS appdb); echo "$b1" > "$OUT/conn-persistent.txt"
b2=$(bench -h g16-db -U app -S -n -C -c 8 -j 4 -T $SECS appdb); echo "$b2" > "$OUT/conn-new.txt"
t1=$(echo "$b1" | tps); t2=$(echo "$b2" | tps); ac=$(echo "$b2" | sed -n 's/^average connection time = \([0-9.]*\) ms/\1/p')
echo "  select-only, 8 clients: $t1 transactions a second on persistent connections, $t2 with a new connection per transaction (-C; average connection time $ac ms)"
a0=$(cg anon)
docker run -d --name g16-hold --network $NET $CL hold g16-db 40 30 appdb >/dev/null
for i in $(seq 1 30); do [ "$(q g16-db "SELECT count(*) FROM pg_stat_activity WHERE datname = 'appdb'")" -ge 40 ] && break; sleep 0.5; done
sleep 2; a1=$(cg anon); nh=$(q g16-db "SELECT count(*) FROM pg_stat_activity WHERE datname = 'appdb'")
docker rm -f g16-hold >/dev/null
if [[ "$a0" =~ ^[0-9]+$ && "$a1" =~ ^[0-9]+$ ]]; then
  perconn=$(awk -v a="$a0" -v b="$a1" -v n="$nh" 'BEGIN{printf "%.2f", (b - a) / n / 1048576}')
  echo "  $nh idle connections: the container's anonymous memory rose from $(( a0 / 1048576 )) MiB to $(( a1 / 1048576 )) MiB, $perconn MiB a connection (cgroup memory.stat anon)"
else perconn=n/a; echo "  $nh idle connections: memory not measured (no cgroup v2 memory.stat anon in the container)"; fi
b3=$(bench -h g16-db -U app -S -n -c 60 -j 4 -T 5 appdb); echo "$b3" > "$OUT/conn-direct60.txt"
fatal=$(echo "$b3" | grep -o 'FATAL: *[^"]*' | head -1)
echo "  60 clients directly: $(echo "$b3" | grep -c 'FATAL') FATAL lines, for example: $fatal"
pgb 20 1
b4=$(bench -h g16-pgb -p 6432 -U app -S -n -c 60 -j 4 -T $SECS appdb); echo "$b4" > "$OUT/conn-pgb60.txt"
docker run -d --name g16-hold --network $NET $IMG pgbench -h g16-pgb -p 6432 -U app -S -n -c 400 -j 8 -T $SECS appdb >/dev/null
sleep $(( SECS / 2 )); srv=$(q g16-db "SELECT count(*) FROM pg_stat_activity WHERE usename = 'app'")
docker wait g16-hold >/dev/null; b5=$(docker logs g16-hold 2>&1 | tr -d '\r'); docker rm g16-hold >/dev/null; echo "$b5" > "$OUT/conn-pgb400.txt"
f4=$(echo "$b4" | sed -n 's/^number of failed transactions: \([0-9]*\).*/\1/p'); f5=$(echo "$b5" | sed -n 's/^number of failed transactions: \([0-9]*\).*/\1/p')
echo "  through PgBouncer (transaction pooling, 20 server connections): 60 clients $(echo "$b4" | tps) a second, latency $(echo "$b4" | lat) ms, failed ${f4:-?}; 400 clients $(echo "$b5" | tps) a second, latency $(echo "$b5" | lat) ms, failed ${f5:-?}; server connections from app mid-run: $srv"
echo "$t1 $t2 $ac $perconn $nh" > "$OUT/conn.txt"
echo "$fatal" | grep -q "reserved for roles with the SUPERUSER attribute\|too many clients" && [ "${f4:-x}" = 0 ] && [ "${f5:-x}" = 0 ] && [ "$srv" -le 20 ] && \
  awk -v a="$t1" -v b="$t2" 'BEGIN{exit !(b < a / 2)}' \
  && ok "a new connection per transaction cut throughput from $t1 to $t2 a second; 60 direct clients hit the connection limit ($fatal); PgBouncer served 60 and 400 clients over at most 20 server connections with no failed transactions" \
  || bad "connections: persistent $t1, new $t2; fatal '$fatal'; pgbouncer failed $f4 / $f5; server connections $srv"

section "2. Pool size against throughput, $CPUS CPUs, 200 clients"
db 300
# one measurement: WORKLOAD (select or tpcb), POOL (server connections, or direct), PGBOUNCER PROCESSES; CPU is one
# docker stats sample mid-run (100% = one core)
load() {
  local wl=$1 pool=$2 procs=$3 flag="" host st r pc dc
  [ $wl = select ] && flag="-S"
  if [ $pool = direct ]; then host="-h g16-db"; docker rm -f g16-pgb >/dev/null 2>&1; else pgb $pool $procs || exit 1; host="-h g16-pgb -p 6432"; fi
  docker run -d --name g16-hold --network $NET $IMG pgbench $host -U app $flag -n -c 200 -j 8 -T $SECS appdb >/dev/null
  sleep $(( SECS / 2 ))
  st=$(docker stats --no-stream --format '{{.Name}} {{.CPUPerc}}' g16-db $( [ $pool = direct ] || echo g16-pgb ) | tr -d '\r%')
  docker wait g16-hold >/dev/null; r=$(docker logs g16-hold 2>&1 | tr -d '\r'); docker rm g16-hold >/dev/null
  echo "$r" > "$OUT/pool-$wl-$pool-$procs.txt"
  pc=$(echo "$st" | awk '$1 == "g16-pgb" {print $2}'); dc=$(echo "$st" | awk '$1 == "g16-db" {print $2}')
  printf '%s %s %s %s %s %s %s\n' $wl $pool $procs "$(echo "$r" | tps)" "$(echo "$r" | lat)" "${pc:--}" "${dc:--}" >> "$OUT/pool.txt"
}
printf 'workload pool pgbouncers tps latency_ms pgbouncer_cpu db_cpu\n' > "$OUT/pool.txt"
for pool in 4 8 16 32 64 128; do load tpcb $pool 4; done
load tpcb direct 0
load tpcb 16 1; load select 16 1; load select 16 4
column -t "$OUT/pool.txt" 2>/dev/null | sed 's/^/  /' || sed 's/^/  /' "$OUT/pool.txt"
# checks: with four PgBouncer processes, 4 server connections starve the database, more than the best pool lowers
# throughput, and 200 direct connections do worse than the best pool; one PgBouncer process is a ceiling of its own
chk=$("$PYH" - "$(winpath "$OUT/pool.txt")" <<'PY'
import sys
rows = [l.split() for l in open(sys.argv[1]).read().splitlines()[1:]]
d = {(r[0], r[1], r[2]): (float(r[3]), r[5]) for r in rows if len(r) > 6 and r[3] != ""}
pools = ("4", "8", "16", "32", "64", "128")
t = {p: d[("tpcb", p, "4")][0] for p in pools}; t["direct"] = d[("tpcb", "direct", "0")][0]
best = max(t[p] for p in pools); bp = [p for p in pools if t[p] == best][0]
s1, s4 = d[("select", "16", "1")][0], d[("select", "16", "4")][0]; c1 = float(d[("select", "16", "1")][1])
t1 = d[("tpcb", "16", "1")][0]
ok1 = t["4"] < 0.8 * best and t["direct"] < 0.8 * best and t["128"] < 0.97 * best
ok2 = s1 < 0.85 * s4 and c1 >= 85
print("%s %s tpcb: pool 4 %.0f, best pool %s %.0f, 128 %.0f, direct %.0f; one PgBouncer process at pool 16: select %.0f against %.0f with four (its CPU %.0f%%), tpcb %.0f against %.0f"
      % ("OK" if ok1 else "NO", "OK" if ok2 else "NO", t["4"], bp, best, t["128"], t["direct"], s1, s4, c1, t1, t["16"]))
PY
)
chk=$(echo "$chk" | tr -d '\r'); echo "  $chk"
read c1 c2 rest <<< "$chk"
[ "$c1" = OK ] \
  && ok "with four PgBouncer processes, 4 server connections starved the database, throughput peaked at a small pool and fell beyond it, and 200 direct connections did worse than the best pool ($rest)" \
  || bad "pool size: $rest"
[ "$c2" = OK ] \
  && ok "one PgBouncer process was a ceiling of its own: near a full core, it carried far less than four processes at the same pool size" \
  || bad "pooler ceiling: $rest"
docker rm -fv g16-db g16-pgb >/dev/null 2>&1; docker volume rm g16-db >/dev/null 2>&1

fi

section "3. High availability with Patroni"
docker run -d --name g16-etcd --network $DCS $ETCD /usr/local/bin/etcd --name e1 --data-dir /etcd-data \
  --listen-client-urls http://0.0.0.0:2379 --advertise-client-urls http://g16-etcd:2379 --listen-peer-urls http://0.0.0.0:2380 \
  --initial-advertise-peer-urls http://g16-etcd:2380 --initial-cluster e1=http://g16-etcd:2380 >/dev/null || { bad "cannot start etcd"; exit 1; }
for n in n1 n2 n3; do
cat > "$OUT/cfg/$n.yml" <<EOF
scope: g16
name: $n
restapi:
  listen: 0.0.0.0:8008
  connect_address: pg-$n:8008
etcd3:
  hosts: g16-etcd:2379
bootstrap:
  dcs:
    ttl: 30
    loop_wait: 10
    retry_timeout: 10
    maximum_lag_on_failover: 1048576
    postgresql:
      use_pg_rewind: true
  initdb:
  - encoding: UTF8
  pg_hba:
  - host replication replicator all trust
  - host all all all trust
postgresql:
  listen: 0.0.0.0:5432
  connect_address: pg-$n:5432
  data_dir: /var/lib/postgresql/g16
  bin_dir: /usr/lib/postgresql/18/bin
  authentication:
    superuser:
      username: postgres
      password: lab
    replication:
      username: replicator
      password: lab
    rewind:
      username: postgres
      password: lab
EOF
  # three networks: replication and the REST API on $CNET, reached through the alias pg-NAME that exists only
  # there; etcd only on $DCS; clients on $NET, reaching nodes by container name. A name on two shared networks
  # resolves to either address, which in run 1 sent replication over the etcd network.
  docker run -d --name g16-$n --network $CNET --network-alias pg-$n -v g16-$n:/var/lib/postgresql -v "$(winpath "$OUT/cfg"):/cfg:ro" \
    --entrypoint bash $IMG -c "chown -R postgres:postgres /var/lib/postgresql; exec gosu postgres patroni /cfg/$n.yml" >/dev/null \
    || { bad "cannot start g16-$n"; exit 1; }
  docker network connect $DCS g16-$n; docker network connect $NET g16-$n
done
plist() { for n in n1 n2 n3; do docker exec g16-$n patronictl -c /cfg/$n.yml list -f json 2>/dev/null && return 0; done; echo '[]'; }
leader() { plist | js '([m["Member"] for m in d if m["Role"] == "Leader"] or ["none"])[0]'; }
healthy() { plist | js 'sum(1 for m in d if m["Role"] == "Leader") == 1 and sum(1 for m in d if m["State"] == "streaming") == 2'; }
members() { plist | js '", ".join(m["Member"] + " " + m["Role"] + " " + m["State"] + " TL" + str(m.get("TL", "")) for m in d)'; }
waith() { for i in $(seq 1 90); do [ "$(healthy 2>/dev/null)" = True ] && return 0; sleep 2; done; return 1; }
waith || { bad "the Patroni cluster did not form"; exit 1; }
L=$(leader); echo "  cluster formed: $(members); ttl 30, loop_wait 10, retry_timeout 10"
q g16-$L "CREATE TABLE t (id bigint PRIMARY KEY, tag text, payload text, ts timestamptz DEFAULT now())" >/dev/null
MULTI="host=g16-n1,g16-n2,g16-n3 target_session_attrs=read-write"
ra() { "$PYH" "$(winpath "$HERE/ha/roles.py")" "$(winpath "$1")" "$2" | tr -d '\r'; }
roles() { docker run -d --name g16-roles --network $NET -v "$(winpath "$OUT"):/out" $CL roles g16-n1,g16-n2,g16-n3 "$1" "/out/roles-$2.log" >/dev/null; }

# 3a. planned switchover
C=$( [ $L = n1 ] && echo n2 || echo n1 )
roles 30 switchover; writer g16-w1 "$MULTI" 25 50 1 switchover
sleep 5; t0=$(vm_ms g16-$L)
docker exec g16-$L patronictl -c /cfg/$L.yml switchover --leader $L --candidate $C --force > "$OUT/switchover.log" 2>&1
s3a=$(wsum g16-w1 switchover); docker wait g16-roles >/dev/null; docker rm g16-roles >/dev/null
r3a=$(ra "$OUT/roles-switchover.log" $t0); waith; L2=$(leader); c3a=$(cl check "g16-$L2" /out/g16-w1-switchover.acks)
echo "  switchover $L -> $C (leader now $L2): roles $r3a"
echo "  writer through the multi-host string: $s3a; acknowledged writes on $L2: $c3a"
g3a=$(echo "$r3a" | js 'd["gap_ms"]'); o3a=$(echo "$r3a" | js 'd["overlap_ms"]'); m3a=$(echo "$c3a" | js 'd["missing"]'); mg3a=$(echo "$s3a" | js '"%.1f" % d["max_gap_s"]')
echo "$g3a $o3a $m3a $mg3a" > "$OUT/switchover.txt"
[ "$L2" = "$C" ] && [ "$o3a" = 0 ] && [ "$m3a" = 0 ] \
  && ok "a planned switchover moved the primary from $L to $C with no overlap, $g3a ms with no primary, the client's longest wait $mg3a s, and no acknowledged write lost" \
  || bad "switchover: leader $L2 (wanted $C), overlap $o3a ms, gap $g3a ms, missing $m3a"

# 3b to 3d: the primary is isolated (TAG, NETWORKS to disconnect) while clients on $NET can still reach it; a writer
# pinned to it and one following the multi-host string; the role poller decides whether two primaries ever overlapped
isolate() {
  local tag=$1 nets=$2 L r sd sm lastd N cd cm o g ol nf md mm mg h rj
  L=$(leader)
  roles 75 $tag; writer g16-w1 g16-$L 70 50 $3 $tag-pinned; writer g16-w2 "$MULTI" 70 50 $(( $3 + 50000 )) $tag-multi
  sleep 5; t0=$(vm_ms g16-$L); for x in $nets; do docker network disconnect $x g16-$L; done
  echo "  $L disconnected from: $nets (clients on $NET can still reach it)"
  sd=$(wsum g16-w1 $tag-pinned); sm=$(wsum g16-w2 $tag-multi); docker wait g16-roles >/dev/null; docker rm g16-roles >/dev/null
  r=$(ra "$OUT/roles-$tag.log" $t0)
  lastd=$(awk -v t=$t0 '{x = $2} END {printf "%.1f", (x - t) / 1000}' "$OUT/g16-w1-$tag-pinned.acks")
  N=$(echo "$r" | js 'd["new"][4:] if d["new"] else "none"')
  cd=$(cl check "g16-$N" /out/g16-w1-$tag-pinned.acks); cm=$(cl check "g16-$N" /out/g16-w2-$tag-multi.acks)
  echo "  roles: $r"
  echo "  writer pinned to $L: $sd; last acknowledged write $lastd s after the cut"
  echo "  writer through the multi-host string: $sm"
  echo "  acknowledged writes on the new primary $N: pinned $cd; multi-host $cm"
  docker logs g16-$L 2>&1 | grep -i "demoting self\|demoted self" | tail -2 | sed 's/^/  log of '"$L"': /' | cut -c1-200
  o=$(echo "$r" | js 'd["overlap_ms"]'); g=$(echo "$r" | js 'd["gap_ms"]'); ol=$(echo "$r" | js '"%.1f" % (d["old_last_ms"] / 1000)')
  nf=$(echo "$r" | js '"%.1f" % (d["new_first_ms"] / 1000) if d["new_first_ms"] is not None else "none"')
  md=$(echo "$cd" | js 'd["missing"]'); mm=$(echo "$cm" | js 'd["missing"]'); mg=$(echo "$sm" | js '"%.1f" % d["max_gap_s"]')
  # reconnecting does not restore a network alias: without --alias, pg-NAME stops resolving (run 3: the node
  # could not be reached once it became leader)
  for x in $nets; do if [ $x = $CNET ]; then docker network connect --alias pg-$L $x g16-$L; else docker network connect $x g16-$L; fi; done
  t1=$(now_ms); waith; h=$(healthy); rj=$(( ($(now_ms) - t1) / 1000 ))
  echo "  $L reconnected: healthy after about $rj s ($h): $(members)"
  echo "$ol $nf $g $o $lastd $md $mm $mg $L $N" > "$OUT/$tag.txt"
  R="$o $g $ol $nf $md $mm $mg $h $L $N $lastd"
}

isolate fence-dcs "$DCS" 100000
read o g ol nf md mm mg h L N lastd <<< "$R"
[ "$N" != none ] && [ "$o" = 0 ] && awk -v a="$lastd" -v b="$nf" 'BEGIN{exit !(a < b)}' && [ "$md" = 0 ] && [ "$mm" = 0 ] && [ "$h" = True ] \
  && ok "cut off from etcd only, $L stopped accepting writes $ol s after the cut and $N became primary at $nf s: never two primaries (overlap 0 ms, $g ms with none); replication went on, so no acknowledged write was lost; $L rejoined as a replica" \
  || bad "fence (etcd only): new $N, overlap $o ms, gap $g ms, missing $md / $mm, healthy $h"

isolate fence-all "$DCS $CNET" 200000
read o g ol nf md mm mg h L N lastd <<< "$R"
[ "$N" != none ] && [ "$o" = 0 ] && awk -v a="$lastd" -v b="$nf" 'BEGIN{exit !(a < b)}' && [ "$md" -gt 0 ] && [ "$h" = True ] \
  && ok "cut off from etcd and the replicas, $L still acknowledged writes until $ol s and $N became primary at $nf s: no overlap, but $md writes acknowledged by the isolated primary (pinned client) and $mm (multi-host client) never reached $N: asynchronous replication's price for availability" \
  || bad "fence (full partition): new $N, overlap $o ms, gap $g ms, missing $md / $mm, healthy $h"

# synchronous_mode: Patroni keeps a synchronous standby and promotes only it
docker exec g16-$(leader) patronictl -c /cfg/$(leader).yml edit-config -s synchronous_mode=true --force > "$OUT/syncmode.log" 2>&1
for i in $(seq 1 60); do [ "$(plist | js 'sum(1 for m in d if m["Role"] == "Sync Standby")')" = 1 ] && break; sleep 2; done
echo "  synchronous_mode on: $(members)"
isolate fence-sync "$DCS $CNET" 300000
read o g ol nf md mm mg h L N lastd <<< "$R"
[ "$N" != none ] && [ "$o" = 0 ] && awk -v a="$lastd" -v b="$nf" 'BEGIN{exit !(a < b)}' && [ "$md" = 0 ] && [ "$mm" = 0 ] && [ "$h" = True ] \
  && ok "with synchronous_mode, the same partition lost no acknowledged write: the isolated $L acknowledged its last write $lastd s after the cut (commits waited for the unreachable synchronous standby), and $N became primary at $nf s with no overlap" \
  || bad "fence (synchronous_mode): new $N, overlap $o ms, gap $g ms, missing $md / $mm, last pinned ack $lastd s, healthy $h"
docker exec g16-$(leader) patronictl -c /cfg/$(leader).yml edit-config -s synchronous_mode=false --force >> "$OUT/syncmode.log" 2>&1

# 3e. crash of the primary
L=$(leader); P=$( [ $L = n1 ] && echo n2 || echo n1 )
roles 70 crash; writer g16-w1 "$MULTI" 65 50 400000 crash
sleep 5; t0=$(vm_ms g16-$P); docker kill -s KILL g16-$L >/dev/null
sc=$(wsum g16-w1 crash); docker wait g16-roles >/dev/null; docker rm g16-roles >/dev/null
r3e=$(ra "$OUT/roles-crash.log" $t0)
N=$(echo "$r3e" | js 'd["new"][4:] if d["new"] else "none"')
cc=$(cl check "g16-$N" /out/g16-w1-crash.acks $t0)
echo "  $L killed; roles: $r3e"
echo "  writer through the multi-host string: $sc; acknowledged before the kill, on $N: $cc"
nf=$(echo "$r3e" | js '"%.1f" % (d["new_first_ms"] / 1000) if d["new_first_ms"] is not None else "none"'); mc=$(echo "$cc" | js 'd["missing"]'); mgc=$(echo "$sc" | js '"%.1f" % d["max_gap_s"]')
docker start g16-$L >/dev/null; t1=$(now_ms); waith; h=$(healthy); rj=$(( ($(now_ms) - t1) / 1000 ))
echo "  $L restarted: healthy after about $rj s ($h): $(members)"
echo "$nf $mc $mgc $rj" > "$OUT/crash.txt"
[ "$N" != none ] && [ "$h" = True ] && awk -v f="$nf" 'BEGIN{exit !(f > 0 && f <= 30 + 10 + 10)}' \
  && ok "after $L was killed, $N became primary $nf s later (the leader lease, ttl 30 s, had to expire first); the client waited at most $mgc s; $mc acknowledged writes missing; $L came back as a replica" \
  || bad "crash: new $N at $nf s, missing $mc, healthy $h"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
