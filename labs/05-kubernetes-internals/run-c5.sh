#!/usr/bin/env bash
# C5 lab: etcd. A three-member cluster in containers: revisions and MVCC history, killing the leader,
# losing quorum, compaction and defragmentation, the space quota alarm, snapshot and restore, disk
# latency metrics; then how Kubernetes stores its objects in etcd, in a kind cluster.
# Needs Docker, kind and kubectl. Everything is removed at the end (KEEP_CLUSTER=1 keeps the kind
# cluster "c5").
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
source ./c5-etcd.sh
CLI=handbook-etcd-client:1
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { c5_cleanup; [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name c5 >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
# cli 'shell commands': run in the client image on the cluster network, with the snapshot volume
cli() { docker run --rm --network $NET -v c5-snap:/snap -e E="$ALL" $CLI bash -c "$1"; }
ms() { date -d "$1" +%s%3N; }

docker image inspect $IMG >/dev/null 2>&1 || docker pull -q $IMG >/dev/null
docker image inspect $CLI >/dev/null 2>&1 || docker build -q -t $CLI -f etcd-client.Dockerfile . >/dev/null
c5_cleanup; docker network create $NET >/dev/null; docker volume create c5-snap >/dev/null
for n in etcd1 etcd2 etcd3; do start $n; done
for i in $(seq 1 30); do ctl etcd1 endpoint health >/dev/null 2>&1 && break; sleep 1; done

section "1. A three-member cluster"
docker exec etcd1 etcd --version | head -1 | sed 's/^/  /'
ctl etcd1 member list -w table | sed 's/^/  /'
ctl etcd1 endpoint status -w table | awk -F'|' 'NF>5 {printf "  %-19s %-9s %-8s %-10s %-10s\n", $2, $6, $10, $11, $12}' | tee "$WORK/s1.txt"
L1=$(leader etcd1)
[ "$(ctl etcd1 member list | grep -c started)" = 3 ] && [ -n "$L1" ] && [ "$(grep -c 'true' "$WORK/s1.txt")" = 1 ] \
  && ok "three started members, exactly one leader ($L1)" || bad "cluster start"

section "2. MVCC: every write is a new revision, and old revisions stay readable"
ctl etcd1 put /demo/k v1 >/dev/null; ctl etcd1 put /demo/k v2 >/dev/null; ctl etcd1 put /demo/k v3 >/dev/null
J=$(ctl etcd1 get /demo/k -w json)
CR=$(echo "$J" | grep -o '"create_revision":[0-9]*' | cut -d: -f2); MR=$(echo "$J" | grep -o '"mod_revision":[0-9]*' | cut -d: -f2); VER=$(echo "$J" | grep -o '"version":[0-9]*' | cut -d: -f2)
echo "  /demo/k: create_revision $CR, mod_revision $MR, version $VER; cluster revision $(echo "$J" | grep -o '"revision":[0-9]*' | cut -d: -f2)"
H=""; for r in $CR $((CR+1)) $((CR+2)); do v=$(ctl etcd1 get /demo/k --rev=$r --print-value-only); echo "  get --rev=$r: $v"; H="$H$v "; done
W=$(cli 'timeout 2 etcdctl --endpoints=$E watch /demo/k --rev='"$CR"' | grep -c PUT')
echo "  watch --rev=$CR replayed $W PUT events"
[ "$MR" = $((CR+2)) ] && [ "$VER" = 3 ] && [ "$H" = "v1 v2 v3 " ] && [ "$W" = 3 ] \
  && ok "three puts made revisions $CR..$MR (version 3); each old revision was still readable and a watch from $CR replayed all three" \
  || bad "MVCC history"

section "3. Kill the leader: a new one is elected and writes continue"
L=$(leader etcd1); O=$(for n in etcd1 etcd2 etcd3; do [ $n != "$L" ] && echo $n; done)
docker kill "$L" >/dev/null
for i in $(seq 1 20); do NL=$(for n in $O; do leader $n; done | head -1); [ -n "$NL" ] && [ "$NL" != "$L" ] && break; sleep 0.5; done
KT=$(docker inspect -f '{{.State.FinishedAt}}' "$L")
BT=$(docker logs "$NL" 2>&1 | grep 'became leader at term' | tail -1 | grep -o '"ts":"[^"]*"' | cut -d'"' -f4)
TERM_LINE=$(docker logs "$NL" 2>&1 | grep 'became leader at term' | tail -1 | grep -o 'became leader at term [0-9]*')
echo "  killed $L at $KT; $NL: $TERM_LINE at $BT ($(( $(ms "$BT") - $(ms "$KT") )) ms later)"
docker logs "$NL" 2>&1 | grep -E 'became (pre-candidate|candidate|leader)' | tail -3 | grep -o '"ts":"[^"]*".*"msg":"[^"]*"' | sed -E 's/"ts":"[^T]*T([^"]*)Z".*"msg":"/  \1 /; s/"$//'
P3=$(ctl "$NL" put /demo/after-kill yes 2>&1)
echo "  put with 2 of 3 members: $P3"
D3=$(( $(ms "$BT") - $(ms "$KT") ))
[ -n "$NL" ] && [ "$NL" != "$L" ] && [ "$D3" -gt 0 ] && [ "$D3" -lt 5000 ] && [ "$P3" = OK ] \
  && ok "$NL became leader $D3 ms after $L died (election timeout 1000 ms by default), and writes succeeded with 2 of 3" \
  || bad "leader election"

section "4. Lose quorum: one of three members left"
S=$(for n in $O; do [ $n != "$NL" ] && echo $n; done)
docker kill "$S" >/dev/null; sleep 3
t0=$(date +%s%3N); W4=$(ctl1 "$NL" put /demo/k v4 --command-timeout=5s 2>&1 | tail -1); t1=$(date +%s%3N)
R4=$(ctl1 "$NL" get /demo/k --command-timeout=3s 2>&1 | tail -1)
S4=$(ctl1 "$NL" get /demo/k --consistency=s --print-value-only 2>&1)
ST4=$(ctl1 "$NL" endpoint status -w table 2>&1 | awk -F'|' 'NF>5 && $2 ~ /etcd/ {print $10, $15}' | tr -s ' ')
echo "  write:                    $W4 (after $((t1-t0)) ms)"
echo "  linearizable read:        $R4"
echo "  serializable read (local): $S4"
echo "  status of $NL:            $ST4"
docker start "$L" "$S" >/dev/null
for i in $(seq 1 30); do [ -n "$(leader etcd1)" ] && break; sleep 1; done
V4=$(ctl etcd1 get /demo/k --print-value-only)
echo "  after restarting $L and $S: leader $(leader etcd1), /demo/k = $V4"
echo "$W4" | grep -q 'context deadline exceeded' && echo "$R4" | grep -q 'context deadline exceeded' && [ "$S4" = v3 ] && echo "$ST4" | grep -q 'no leader' && [ "$V4" = v3 ] \
  && ok "without quorum writes and linearizable reads timed out and the member reported no leader; a serializable read still returned the last value; the timed-out write was not applied" \
  || bad "quorum loss"

section "5. Compaction frees history, defragmentation returns the space"
cli '
st() { etcdctl --endpoints=$E endpoint status -w table | awk -F"|" "NF>5 && \$2 ~ /etcd/ {printf \"    %s db %s in use %s\n\", \$2, \$6, \$7}"; }
V=$(head -c 10000 /dev/zero | tr "\0" x)
echo "  before:"; st
for i in $(seq 1 500); do etcdctl --endpoints=$E put /demo/big "$V$i" >/dev/null; done
R=$(etcdctl --endpoints=$E get /demo/big -w json | grep -o "\"revision\":[0-9]*" | head -1 | cut -d: -f2)
echo "  after 500 puts of 10 kB to one key (revision $R):"; st
echo "  value at revision $((R-400)): ...$(etcdctl --endpoints=$E get /demo/big --rev=$((R-400)) --print-value-only | tail -c 3)"
etcdctl --endpoints=$E del /demo/big >/dev/null
echo "  after deleting the key:"; st
etcdctl --endpoints=$E compact $R >/dev/null; sleep 2
echo "  after compact $R: $(etcdctl --endpoints=$E get /demo/big --rev=$((R-400)) 2>&1 | tail -1)"; st
etcdctl --endpoints=$E put /demo/tick 1 >/dev/null; sleep 1
echo "  after one more small write:"; st
echo "  $(etcdctl --endpoints=http://etcd1:2379 defrag)"
echo "  after defragmenting etcd1 only:"; st' | tee "$WORK/s5.txt"
sz() { grep -A3 "$1" "$WORK/s5.txt" | grep "etcd$2:2379" | head -1 | awk '{print $3, $4}'; }
B=$(sz 'after 500' 1); A=$(sz 'after compact' 1); T=$(grep -A3 'after one more' "$WORK/s5.txt" | grep 'etcd1:2379' | awk '{print $3, $4, $7, $8}'); F1=$(sz 'after defrag' 1); F2=$(sz 'after defrag' 2)
echo "  etcd1: file $B after the puts, $A after compaction; after one more write file and in use: $T; $F1 after defrag (etcd2 still $F2)"
grep -q 'required revision has been compacted' "$WORK/s5.txt" && echo "$B" | grep -q MB && echo "$A" | grep -q MB && echo "$F1" | grep -q kB && echo "$F2" | grep -q MB \
  && ok "the file stayed 5.4 MB after the delete and after compaction (which removed the old revisions); only defragmentation shrank etcd1's file, member by member" \
  || bad "compaction and defragmentation"

section "6. The space quota: NOSPACE alarm and recovery"
docker run -d --name etcdq --network $NET $IMG etcd --name etcdq --data-dir /data --listen-client-urls http://0.0.0.0:2379 \
  --advertise-client-urls http://etcdq:2379 --quota-backend-bytes=8388608 >/dev/null; sleep 3
cli '
Q=http://etcdq:2379; V=$(head -c 10000 /dev/zero | tr "\0" y)
i=0; while etcdctl --endpoints=$Q put /fill/k "$V$i" >/dev/null 2>/tmp/err; do i=$((i+1)); [ $i -gt 2000 ] && break; done
echo "  puts accepted with an 8 MiB quota: $i, then: $(tail -1 /tmp/err)"
echo "  alarm list: $(etcdctl --endpoints=$Q alarm list)"
echo "  a delete while alarmed: $(etcdctl --endpoints=$Q del /fill/k 2>&1 | tail -1)"
echo "  a put after the delete: $(etcdctl --endpoints=$Q put /fill/x 1 2>&1 | tail -1)"
R=$(etcdctl --endpoints=$Q endpoint status -w json | grep -o "\"revision\":[0-9]*" | cut -d: -f2)
etcdctl --endpoints=$Q compact $R >/dev/null; etcdctl --endpoints=$Q defrag >/dev/null
echo "  after compact and defrag, alarm list: $(etcdctl --endpoints=$Q alarm list)"
echo "  put before disarm: $(etcdctl --endpoints=$Q put /fill/x 1 2>&1 | tail -1)"
etcdctl --endpoints=$Q alarm disarm >/dev/null
echo "  put after alarm disarm: $(etcdctl --endpoints=$Q put /fill/x 1 2>&1 | tail -1)"' | tee "$WORK/s6.txt"
grep -q 'then: Error: etcdserver: mvcc: database space exceeded' "$WORK/s6.txt" && grep -q 'alarm list: memberID:[0-9]* alarm:NOSPACE' "$WORK/s6.txt" \
  && grep -q 'a delete while alarmed: 1' "$WORK/s6.txt" && grep -q 'put after the delete: .*space exceeded' "$WORK/s6.txt" \
  && grep -q 'put before disarm: .*space exceeded' "$WORK/s6.txt" && grep -q 'put after alarm disarm: OK' "$WORK/s6.txt" \
  && ok "writes failed with 'database space exceeded' and a NOSPACE alarm; deletes still worked; writes came back only after compact, defrag and alarm disarm" \
  || bad "space quota"

section "7. Snapshot and restore: a new cluster with the same data"
cli '
etcdctl --endpoints=http://etcd2:2379 snapshot save /snap/s.db >/dev/null 2>&1
etcdctl --endpoints=$E put /demo/after-snapshot yes >/dev/null
etcdutl snapshot status /snap/s.db -w table | sed "s/^/  /"
etcdutl snapshot restore /snap/s.db --data-dir /snap/restored --name etcdr --initial-cluster etcdr=http://etcdr:2380 \
  --initial-advertise-peer-urls http://etcdr:2380 --initial-cluster-token restored >/dev/null 2>&1 && echo "  restored into /snap/restored"'
docker run -d --name etcdr --network $NET -v c5-snap:/snap $IMG etcd --name etcdr --data-dir /snap/restored \
  --listen-client-urls http://0.0.0.0:2379 --advertise-client-urls http://etcdr:2379 \
  --listen-peer-urls http://0.0.0.0:2380 --initial-advertise-peer-urls http://etcdr:2380 >/dev/null; sleep 3
K7=$(ctl1 etcdr get /demo --prefix --keys-only | grep -v '^$' | tr '\n' ' ')
CID_R=$(ctl1 etcdr endpoint status -w json | grep -o '"cluster_id":[0-9]*' | cut -d: -f2); CID_O=$(ctl1 etcd1 endpoint status -w json | grep -o '"cluster_id":[0-9]*' | cut -d: -f2)
REV_R=$(ctl1 etcdr endpoint status -w json | grep -o '"revision":[0-9]*' | cut -d: -f2); REV_O=$(ctl1 etcd1 endpoint status -w json | grep -o '"revision":[0-9]*' | cut -d: -f2)
echo "  restored member: $(ctl1 etcdr member list | cut -d, -f1-3); keys under /demo: $K7"
echo "  cluster id: original $CID_O, restored $CID_R; revision: original $REV_O, restored $REV_R"
echo "$K7" | grep -q '/demo/after-kill' && echo "$K7" | grep -q '/demo/k' && ! echo "$K7" | grep -q after-snapshot && [ "$REV_R" -lt "$REV_O" ] && [ "$CID_R" != "$CID_O" ] && [ "$(ctl1 etcdr member list | grep -c started)" = 1 ] \
  && ok "the restored single-member cluster had the data up to the snapshot (not the later write), an older revision ($REV_R < $REV_O), its own member list and a new cluster ID" \
  || bad "snapshot and restore"

section "8. Disk latency: what the leader's metrics say"
LD=$(leader etcd1)
cli "curl -s http://$LD:2381/metrics" > "$WORK/m.txt"
for m in etcd_disk_wal_fsync_duration_seconds etcd_disk_backend_commit_duration_seconds; do
  c=$(grep "^${m}_count" "$WORK/m.txt" | awk '{print $2}'); s=$(grep "^${m}_sum" "$WORK/m.txt" | awk '{print $2}')
  le10=$(grep "^${m}_bucket{le=\"0.008\"}" "$WORK/m.txt" | awk '{print $2}')
  echo "  $m: $c samples, mean $(awk -v s=$s -v c=$c 'BEGIN{printf "%.2f", 1000*s/c}') ms, $(awk -v a=$le10 -v c=$c 'BEGIN{printf "%.1f", 100*a/c}')% under 8 ms"
done | tee "$WORK/s8.txt"
grep -E '^etcd_server_(has_leader|leader_changes_seen_total|proposals_failed_total) ' "$WORK/m.txt" | sed 's/^/  /' | tee -a "$WORK/s8.txt"
grep -q 'etcd_disk_wal_fsync_duration_seconds: [0-9]* samples' "$WORK/s8.txt" && grep -q '^  etcd_server_has_leader 1' "$WORK/s8.txt" \
  && ok "the leader reported WAL fsync and backend commit latencies, has_leader 1 and its leader changes" \
  || bad "metrics"

section "9. Kubernetes in etcd: keys under /registry, and a Secret in plain text"
if ! kind get clusters 2>/dev/null | grep -qx c5; then kind create cluster --config c5-kind.yaml --wait 120s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }; fi
kubectl config use-context kind-c5 >/dev/null
kubectl create secret generic db-pass --from-literal=password=correct-horse-battery >/dev/null
KE() { kubectl -n kube-system exec etcd-c5-control-plane -- etcdctl --cacert=/etc/kubernetes/pki/etcd/ca.crt \
  --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key "$@"; }
echo "  $(kubectl -n kube-system get pod etcd-c5-control-plane -o jsonpath='{.spec.containers[0].image}'), $(KE endpoint status -w json | grep -o '"dbSize":[0-9]*')"
KE get /registry --prefix --keys-only | grep -v '^$' > "$WORK/keys.txt"
echo "  $(wc -l < "$WORK/keys.txt") keys; the most common resource types:"
awk -F/ '{print $3}' "$WORK/keys.txt" | sort | uniq -c | sort -rn | head -5 | sed 's/^/   /'
echo "  key of the Secret: $(grep 'secrets/default/db-pass' "$WORK/keys.txt")"
KE get /registry/secrets/default/db-pass --print-value-only > "$WORK/secret.bin"
echo "  first bytes of the value: $(head -c 4 "$WORK/secret.bin" | od -An -c | tr -s ' ')"
echo "  the password in the raw value: $(grep -a -o 'correct-horse-battery' "$WORK/secret.bin")"
grep -q '^/registry/secrets/default/db-pass$' "$WORK/keys.txt" && [ "$(head -c 4 "$WORK/secret.bin" | od -An -c | tr -d ' ')" = 'k8s\0' ] && grep -a -q 'correct-horse-battery' "$WORK/secret.bin" \
  && ok "objects live under /registry/<resource>/<namespace>/<name> as protobuf (prefix k8s\\0); without encryption at rest the Secret's value is readable in etcd" \
  || bad "Kubernetes keys"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
