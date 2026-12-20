# Part I fabric: sourced by run-i*.sh. A leaf-spine fabric of FRR containers on Docker bridge networks.
#   fabric_up <cfgdir> <spines> <leaves> [bgp|ospf] [bfd]   build it (one host per leaf: hostL; plus host1b on leaf1)
#   fabric_down                                             remove every container and network it made
#   fx <container> <cmd...>                                 run a command in a container
#   ifname <container> <ip>                                 the interface that holds an IP address
#   shape <container> <ip> <rate>                           limit egress of that interface (tc tbf)
# Addressing is in gen_frr.py. Every container and network is named f-*. HASH=0 builds the routers with Linux's
# layer-3 ECMP hash (source and destination address only); the default, 1, adds ports and protocol. SPINE_HASH=ports makes
# the spines hash the ports only. Use it when leaves and spines both choose between next hops: with one hash everywhere, a
# spine sees only flows that already hashed one way, so all of them can take the same next hop (polarisation, I3).
FRR=quay.io/frrouting/frr:10.6.2@sha256:89e5e1ec8b17c5dffaf57dbac58a29ebeb3731a84e5bc09dad1662adff2ba7f5
# Traffic crosses several of these networks on its way. On Linux, Docker Engine 28 and later drops a packet for a
# container's address that arrives through any bridge but its own, and rewrites the source address of packets leaving a
# network; its bridges see this traffic when br_netfilter is on. These options turn both off. No port is published.
NETOPTS=(-o com.docker.network.bridge.gateway_mode_ipv4=nat-unprotected -o com.docker.network.bridge.enable_ip_masquerade=false)
HOSTIMG=nicolaka/netshoot:v0.17@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a

fx() { local c=$1; shift; docker exec "f-$c" "$@"; }
ifname() { docker exec "f-$1" sh -c "ip -o -4 addr show | awk '\$4 ~ /^$2\\// {print \$2}'"; }
shape() { local i; i=$(ifname "$1" "$2"); docker exec "f-$1" tc qdisc replace dev "$i" root tbf rate "$3" burst 64kb latency 50ms; }

fabric_down() {
  docker ps -aq --filter name='^f-' | xargs -r docker rm -f >/dev/null 2>&1 || true
  docker network ls -q --filter name='^f-' | xargs -r docker network rm >/dev/null 2>&1 || true
}

fabric_up() {
  local cfg=$1 S=$2 L=$3 proto=${4:-bgp} bfd=${5:-}
  fabric_down
  "$PY" gen_frr.py "$cfg" "$S" "$L" "$proto" $bfd
  local wcfg; wcfg=$(cygpath -w "$HERE/$cfg" 2>/dev/null || echo "$HERE/$cfg")
  local opts=(--cap-add NET_ADMIN --cap-add SYS_ADMIN --cap-add NET_RAW --sysctl net.ipv4.ip_forward=1
              --sysctl net.ipv4.fib_multipath_hash_policy=${HASH:-1} --sysctl net.ipv4.conf.all.rp_filter=0)
  local sopts=("${opts[@]}")
  if [ "${SPINE_HASH:-}" = ports ]; then   # fields 0x10 (source port) + 0x20 (destination port) = 48
    sopts+=(--sysctl net.ipv4.fib_multipath_hash_policy=3 --sysctl net.ipv4.fib_multipath_hash_fields=48)
  fi
  for l in $(seq 1 $L); do
    docker network create "${NETOPTS[@]}" --subnet 172.16.$l.0/24 "f-h$l" >/dev/null
    for s in $(seq 1 $S); do docker network create "${NETOPTS[@]}" --subnet 10.255.$l$s.0/29 "f-l${l}s$s" >/dev/null; done
  done
  for s in $(seq 1 $S); do
    docker run -d --name "f-spine$s" --hostname "spine$s" "${sopts[@]}" --network "f-l1s$s" --ip 10.255.1$s.3 \
      -v "$wcfg/spine$s:/etc/frr" "$FRR" >/dev/null
    for l in $(seq 2 $L); do docker network connect --ip 10.255.$l$s.3 "f-l${l}s$s" "f-spine$s"; done
  done
  for l in $(seq 1 $L); do
    docker run -d --name "f-leaf$l" --hostname "leaf$l" "${opts[@]}" --network "f-h$l" --ip 172.16.$l.2 \
      -v "$wcfg/leaf$l:/etc/frr" "$FRR" >/dev/null
    for s in $(seq 1 $S); do docker network connect --ip 10.255.$l$s.2 "f-l${l}s$s" "f-leaf$l"; done
    docker run -d --name "f-host$l" --hostname "host$l" --cap-add NET_ADMIN --network "f-h$l" --ip 172.16.$l.10 \
      "$HOSTIMG" sleep infinity >/dev/null
    docker exec "f-host$l" ip route replace default via 172.16.$l.2
  done
  docker run -d --name f-host1b --hostname host1b --cap-add NET_ADMIN --network f-h1 --ip 172.16.1.11 \
    "$HOSTIMG" sleep infinity >/dev/null
  docker exec f-host1b ip route replace default via 172.16.1.2
  # Docker's bridge gateway (.1) gives each router a default route out of the fabric; remove it so that only routes
  # learned from the routing protocol forward traffic.
  for c in $(docker ps --format '{{.Names}}' --filter name='^f-(leaf|spine)'); do docker exec "$c" ip route del default 2>/dev/null || true; done
}

# wait_routes <leaf> <prefix> <paths> <timeout s>: wait until the leaf has the prefix with that many next hops
wait_routes() {
  local i n
  for i in $(seq 1 "$4"); do
    n=$(fx "$1" ip route show "$2" 2>/dev/null | grep -c 'nexthop via' || true)
    [ "$n" = 0 ] && fx "$1" ip route show "$2" 2>/dev/null | grep -q ' via ' && n=1
    [ "${n:-0}" -ge "$3" ] && return 0
    sleep 1
  done
  return 1
}
