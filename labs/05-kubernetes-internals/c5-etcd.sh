#!/usr/bin/env bash
# Helpers for the C5 etcd lab, sourced by run-c5.sh: start and stop members of a three-member etcd
# cluster (quay.io/coreos/etcd, plain HTTP on a private Docker network) and run etcdctl against it.
IMG=quay.io/coreos/etcd:v3.6.16
NET=c5net
CLUSTER_SPEC="etcd1=http://etcd1:2380,etcd2=http://etcd2:2380,etcd3=http://etcd3:2380"
ALL=http://etcd1:2379,http://etcd2:2379,http://etcd3:2379

# start NAME [extra etcd flags...]: a member with its data in a named volume, so it survives a stop
start() {
  local n=$1; shift
  docker run -d --name "$n" --network $NET -v "c5-$n:/data" $IMG etcd --name "$n" --data-dir /data \
    --listen-peer-urls http://0.0.0.0:2380 --initial-advertise-peer-urls "http://$n:2380" \
    --listen-client-urls http://0.0.0.0:2379 --advertise-client-urls "http://$n:2379" \
    --initial-cluster "$CLUSTER_SPEC" --initial-cluster-state new --initial-cluster-token c5 \
    --listen-metrics-urls http://0.0.0.0:2381 "$@" >/dev/null
}
# ctl CONTAINER etcdctl-args...: etcdctl inside a running member, against all endpoints by default
ctl() { local n=$1; shift; docker exec "$n" etcdctl --endpoints=$ALL "$@"; }
# ctl1 CONTAINER args...: etcdctl against that member only
ctl1() { local n=$1; shift; docker exec "$n" etcdctl --endpoints="http://$n:2379" "$@"; }
leader() { ctl "$1" endpoint status -w table 2>/dev/null | awk -F'|' '$10 ~ /true/ {gsub(/ |http:\/\//,"",$2); sub(":2379","",$2); print $2}'; }
c5_cleanup() {
  docker rm -f etcd1 etcd2 etcd3 etcdq etcdr >/dev/null 2>&1
  docker volume rm c5-etcd1 c5-etcd2 c5-etcd3 c5-etcdq c5-etcdr c5-snap >/dev/null 2>&1
  docker network rm $NET >/dev/null 2>&1
}
