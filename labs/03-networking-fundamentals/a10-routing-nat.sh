#!/usr/bin/env bash
# A10 lab: IP, CIDR, ARP, routing and NAT with Linux network namespaces.
# Runs INSIDE a privileged container (see run-a10.sh), so nothing touches the host's network.
#
# Topology (all inside one container):
#
#   client1 10.0.1.10 ─┐                           ┌─ server 10.0.2.20
#                      ├─ br-lan ── router ────────┤
#   client2 10.0.1.11 ─┘  10.0.1.1   10.0.2.1      └─ (r-srv)
#                                    192.0.2.1 ─── inet 192.0.2.254
#                                                   service 198.51.100.7:8080
#
# "inet" stands for the internet: it has a route to 192.0.2.0/24 only, so it cannot reply to
# 10.0.x.x addresses unless the router translates them.
set -u

pass=0; fail=0
ok()   { echo "  PASS: $*"; pass=$((pass+1)); }
bad()  { echo "  FAIL: $*"; fail=$((fail+1)); }
expect_ok()   { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
expect_fail() { local d=$1; shift; if "$@" >/dev/null 2>&1; then bad "$d (unexpectedly succeeded)"; else ok "$d"; fi; }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }

section "Setup"
for ns in client1 client2 router server inet; do ip netns add "$ns"; nsx "$ns" ip link set lo up; done
# LAN: a bridge nsx the router namespace, one veth per client
nsx router ip link add br-lan type bridge
nsx router ip link set br-lan up
for c in client1 client2; do
  ip link add "eth0-$c" type veth peer name "p-$c"
  ip link set "eth0-$c" netns "$c";  nsx "$c" ip link set "eth0-$c" name eth0
  ip link set "p-$c" netns router;   nsx router ip link set "p-$c" master br-lan up
  nsx "$c" ip link set eth0 up
done
nsx router ip addr add 10.0.1.1/24 dev br-lan
nsx client1 ip addr add 10.0.1.10/24 dev eth0
nsx client2 ip addr add 10.0.1.11/24 dev eth0
# Server link and WAN link
ip link add r-srv type veth peer name s-eth0
ip link set r-srv netns router; ip link set s-eth0 netns server
nsx server ip link set s-eth0 name eth0
nsx router ip addr add 10.0.2.1/24 dev r-srv; nsx router ip link set r-srv up
nsx server ip addr add 10.0.2.20/24 dev eth0; nsx server ip link set eth0 up
ip link add r-wan type veth peer name i-eth0
ip link set r-wan netns router; ip link set i-eth0 netns inet
nsx inet ip link set i-eth0 name eth0
nsx router ip addr add 192.0.2.1/24 dev r-wan; nsx router ip link set r-wan up
nsx inet ip addr add 192.0.2.254/24 dev eth0; nsx inet ip link set eth0 up
nsx inet ip addr add 198.51.100.7/32 dev lo
# Default routes: hosts point at the router; the router points at the internet
for h in client1 client2; do nsx "$h" ip route add default via 10.0.1.1; done
nsx server ip route add default via 10.0.2.1
nsx router ip route add default via 192.0.2.254
# Services: one nsx the "internet", one on the private server
nsx inet sh -c 'cd /tmp && python3 -m http.server 8080 --bind 198.51.100.7 >/tmp/inet-http.log 2>&1 &'
nsx server sh -c 'cd /tmp && python3 -m http.server 8080 --bind 0.0.0.0 >/tmp/server-http.log 2>&1 &'
sleep 1
echo "namespaces: $(ip netns list | awk '{print $1}' | tr '\n' ' ')"

section "1. CIDR arithmetic"
python3 - <<'EOF'
import ipaddress
for net in ["10.0.1.0/24", "10.0.1.0/27", "10.0.1.96/27", "172.20.0.0/14", "10.0.0.0/8"]:
    n = ipaddress.ip_network(net)
    hosts = n.num_addresses - 2 if n.prefixlen < 31 else n.num_addresses
    print(f"{net:16} netmask {str(n.netmask):15} addresses {n.num_addresses:>9,}  usable hosts {hosts:>9,}  "
          f"first {n[1]}  last {n[-2]}  broadcast {n.broadcast_address}")
a, b = ipaddress.ip_network("10.0.1.0/24"), ipaddress.ip_network("10.0.0.0/16")
print(f"10.0.1.0/24 inside 10.0.0.0/16? {a.subnet_of(b)}   overlaps 10.0.1.128/25? {a.overlaps(ipaddress.ip_network('10.0.1.128/25'))}")
EOF

section "2. ARP: how client1 finds the router's MAC address"
echo "client1 neighbour table before any traffic:"; nsx client1 ip neigh show
nsx router sh -c 'timeout 3 tcpdump -elni br-lan -c 2 arp 2>/dev/null' > /tmp/arp.txt &
nsx client2 sh -c 'timeout 3 tcpdump -elni eth0 -c 1 arp 2>/dev/null' > /tmp/arp-client2.txt &
sleep 0.5
expect_ok "client1 can ping its gateway" nsx client1 ping -c1 -W1 10.0.1.1
wait
echo "ARP exchange captured on the bridge (-e shows MAC addresses; the request goes to ff:ff:ff:ff:ff:ff):"
cat /tmp/arp.txt
echo "the same request, seen by client2, which was not involved:"; cat /tmp/arp-client2.txt
echo "client1 neighbour table after:"; nsx client1 ip neigh show

section "3. The routing decision: on-link or via a gateway, longest prefix wins"
echo "client1 routing table:"; nsx client1 ip route
echo "route to a neighbour on the LAN:  $(nsx client1 ip route get 10.0.1.11 | head -1)"
echo "route to the server:              $(nsx client1 ip route get 10.0.2.20 | head -1)"
echo "route to the internet service:    $(nsx client1 ip route get 198.51.100.7 | head -1)"
nsx router ip route add blackhole 10.0.0.0/8
echo "router has 10.0.2.0/24 (connected) and a blackhole for 10.0.0.0/8:"
echo "  10.0.2.20 -> $(nsx router ip route get 10.0.2.20 | head -1)"
echo "  10.9.9.9  -> $(nsx router ip route get 10.9.9.9 2>&1 | head -1)"
expect_fail "router drops 10.9.9.9 (blackhole /8 is the longest match)" nsx router ping -c1 -W1 10.9.9.9
nsx router ip route del blackhole 10.0.0.0/8
echo "address on the LAN that nobody owns:"
nsx client1 ping -c1 -W1 10.0.1.55 >/dev/null 2>&1; sleep 3
echo "  $(nsx client1 ip neigh show 10.0.1.55)"

section "4. IP forwarding: a router is a host that forwards"
echo "router net.ipv4.ip_forward = $(nsx router sysctl -n net.ipv4.ip_forward)"
nsx router sysctl -qw net.ipv4.ip_forward=0
expect_fail "client1 -> server with forwarding OFF" nsx client1 ping -c1 -W1 10.0.2.20
nsx router sysctl -qw net.ipv4.ip_forward=1
expect_ok   "client1 -> server with forwarding ON" nsx client1 ping -c1 -W1 10.0.2.20
echo "traceroute client1 -> server:"; nsx client1 traceroute -n -q1 -w1 10.0.2.20
echo "TTL seen by the server: $(nsx client1 ping -c1 -W1 10.0.2.20 | sed -n 's/.*ttl=\([0-9]*\).*/\1/p') (64 at the source, minus one per router)"

section "5. Why private addresses need NAT"
expect_fail "client1 -> internet service WITHOUT NAT" nsx client1 curl -s --max-time 3 http://198.51.100.7:8080/
echo "what the internet side saw (SYNs from 10.0.1.10 arrive, but it has no route back):"
nsx inet sh -c 'timeout 4 tcpdump -lni eth0 -c 2 "tcp port 8080" 2>/dev/null' &
sleep 0.5; nsx client1 curl -s --max-time 2 http://198.51.100.7:8080/ >/dev/null 2>&1; wait
echo "inet's route to 10.0.1.10: $(nsx inet ip route get 10.0.1.10 2>&1 | head -1)"

section "6. SNAT with masquerade on the router's WAN interface"
nsx router iptables -t nat -A POSTROUTING -o r-wan -j MASQUERADE
expect_ok "client1 -> internet service WITH masquerade" nsx client1 curl -s --max-time 3 http://198.51.100.7:8080/
nsx client2 curl -s --max-time 3 -o /dev/null http://198.51.100.7:8080/
echo "who the service thinks called it (last two log lines):"; nsx inet tail -2 /tmp/inet-http.log | cut -c1-60
echo "router conntrack: original tuple, then the reply tuple the router expects:"
nsx router conntrack -L -p tcp --dport 8080 2>/dev/null | head -3

section "7. DNAT: publish the private server on the router's public address"
nsx router iptables -t nat -A PREROUTING -i r-wan -p tcp --dport 80 -j DNAT --to-destination 10.0.2.20:8080
expect_ok "internet -> 192.0.2.1:80 reaches the private server" nsx inet curl -s --max-time 3 http://192.0.2.1/
echo "who the private server thinks called it: $(nsx server tail -1 /tmp/server-http.log | cut -c1-40)"
echo "router conntrack for the published port:"
nsx router conntrack -L -p tcp --dport 80 2>/dev/null | head -2

section "8. Break it: duplicate IP address on the LAN"
nsx client2 ip addr add 10.0.1.10/24 dev eth0
echo "duplicate address detection from client2 (arping -D exits non-zero when someone answers):"
nsx client2 arping -D -c 2 -w 3 -I eth0 10.0.1.10; dad=$?
if [ "$dad" -ne 0 ]; then ok "arping -D reports 10.0.1.10 already in use (exit $dad)"; else bad "arping -D saw no other owner"; fi
echo "router's ARP entry for 10.0.1.10 now: $(nsx router ip neigh show 10.0.1.10)"
echo "MACs: client1 $(nsx client1 cat /sys/class/net/eth0/address)  client2 $(nsx client2 cat /sys/class/net/eth0/address)"
nsx client2 arping -U -c 1 -I eth0 -s 10.0.1.10 10.0.1.10 >/dev/null 2>&1 || true
sleep 0.5
echo "after client2 sends an unsolicited (gratuitous) ARP: $(nsx router ip neigh show 10.0.1.10)"
nsx client2 ip addr del 10.0.1.10/24 dev eth0

section "9. Break it: asymmetric return path and reverse-path filtering"
# Give the server a second, "back door" link to the router's LAN side and route replies there.
ip link add s-eth1 type veth peer name r-bd
ip link set s-eth1 netns server; ip link set r-bd netns router
nsx server ip addr add 10.0.3.20/24 dev s-eth1; nsx server ip link set s-eth1 up
nsx router ip addr add 10.0.3.1/24 dev r-bd;   nsx router ip link set r-bd up
nsx server ip route add 10.0.1.0/24 via 10.0.3.1 dev s-eth1          # replies leave by the back door
nsx router sysctl -qw net.ipv4.conf.all.rp_filter=1 net.ipv4.conf.r-bd.rp_filter=1
expect_fail "client1 -> server with asymmetric replies and strict rp_filter" nsx client1 ping -c1 -W1 10.0.2.20
nsx router sysctl -qw net.ipv4.conf.all.rp_filter=2 net.ipv4.conf.r-bd.rp_filter=2
expect_ok   "same path with loose rp_filter (2)" nsx client1 ping -c1 -W1 10.0.2.20
nsx server ip route del 10.0.1.0/24 via 10.0.3.1 dev s-eth1
nsx router sysctl -qw net.ipv4.conf.all.rp_filter=1 net.ipv4.conf.r-bd.rp_filter=1
expect_ok   "symmetric path restored, strict rp_filter" nsx client1 ping -c1 -W1 10.0.2.20

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
