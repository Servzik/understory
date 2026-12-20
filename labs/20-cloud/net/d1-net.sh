#!/usr/bin/env bash
# D1 lab, sections 4 and 5: the Linux mechanisms behind two AWS behaviours, in network namespaces INSIDE one
# privileged container (run by run-d1.sh), so nothing touches the host's network. These are analogues: AWS
# implements security groups, network ACLs and NAT gateways in its own infrastructure, not with iptables; what
# carries over is the behaviour the AWS documentation describes (stateful versus stateless filtering, a NAT that
# needs a free source port per destination).
#
#   inst 10.0.1.10 --- 10.0.1.1 [rtr] 192.0.2.1 --- 192.0.2.254 inet (web servers on 8080 and 8081)
#   "inst" is an instance in a subnet; "rtr" is the subnet boundary (where a network ACL applies) and, in
#   section 5, a NAT; "inet" stands for the internet.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
get() { nsx inst curl -s -o /dev/null -m 3 -w '%{http_code}' http://192.0.2.254:8080/ 2>/dev/null || true; }

for ns in inst rtr inet; do ip netns add $ns; nsx $ns ip link set lo up; done
ip link add i-eth0 type veth peer name r-in;  ip link set i-eth0 netns inst; ip link set r-in netns rtr
ip link add r-out type veth peer name w-eth0; ip link set r-out netns rtr;  ip link set w-eth0 netns inet
nsx inst ip addr add 10.0.1.10/24 dev i-eth0; nsx inst ip link set i-eth0 up; nsx inst ip route add default via 10.0.1.1
nsx rtr ip addr add 10.0.1.1/24 dev r-in; nsx rtr ip addr add 192.0.2.1/24 dev r-out
nsx rtr ip link set r-in up; nsx rtr ip link set r-out up; nsx rtr sysctl -qw net.ipv4.ip_forward=1
nsx inet ip addr add 192.0.2.254/24 dev w-eth0; nsx inet ip link set w-eth0 up
nsx inet ip route add 10.0.1.0/24 via 192.0.2.1          # removed in section 5, where only NAT can bring replies back
nsx inet python3 -m http.server 8080 --bind 192.0.2.254 >/dev/null 2>&1 &
for i in $(seq 1 50); do [ "$(nsx inet curl -s -o /dev/null -m 1 -w '%{http_code}' http://192.0.2.254:8080/)" = 200 ] && break; sleep 0.2; done
s80=$(nsx inet curl -s -o /dev/null -m 1 -w '%{http_code}' http://192.0.2.254:8080/)

section "4. Stateless (network ACL) and stateful (security group) filtering"
range=$(nsx inst cat /proc/sys/net/ipv4/ip_local_port_range | tr '\t' ' ' | tr -s ' ')
echo "  the instance's ephemeral port range (net.ipv4.ip_local_port_range, kernel default): $range"
c0=$(get); echo "  no filtering: HTTP $c0"
# "network ACL" at the subnet boundary: stateless rules in rtr's FORWARD chain, no connection tracking
nsx rtr iptables -P FORWARD DROP
nsx rtr iptables -A FORWARD -i r-in -o r-out -p tcp --dport 8080 -j ACCEPT      # outbound: the request
nsx rtr iptables -A FORWARD -i r-out -o r-in -p tcp --dport 22 -j ACCEPT        # inbound: SSH only
c1=$(get); echo "  stateless rules, inbound allows only port 22: HTTP ${c1:-none} (the reply goes to the client's ephemeral port)"
lo=${range% *}; hi=${range#* }
nsx rtr iptables -A FORWARD -i r-out -o r-in -p tcp --dport $lo:$hi -j ACCEPT
c2=$(get); echo "  inbound also allows $lo-$hi: HTTP $c2"
nsx inst sysctl -qw net.ipv4.ip_local_port_range="1024 1100"
c3=$(get); echo "  the client now picks ports 1024-1100 (another OS's range): HTTP ${c3:-none}"
nsx rtr iptables -A FORWARD -i r-out -o r-in -p tcp --dport 1024:65535 -j ACCEPT
c4=$(get); echo "  inbound allows 1024-65535: HTTP $c4"
nsx inst sysctl -qw net.ipv4.ip_local_port_range="$range"
[ "$s80" = 200 ] && [ "$c0" = 200 ] && [ "$c1" != 200 ] && [ "$c2" = 200 ] && [ "$c3" != 200 ] && [ "$c4" = 200 ] \
  && ok "stateless filtering needs an explicit inbound rule for return traffic, on the client's ephemeral ports: none failed, $lo-$hi worked until the client used 1024-1100, 1024-65535 covered both" \
  || bad "stateless: no filter $c0, port 22 only ${c1:-none}, ephemeral $c2, other range ${c3:-none}, 1024-65535 $c4"
# "security group" on the instance: stateful rules in inst's INPUT chain; the boundary lets everything through
nsx rtr iptables -F FORWARD; nsx rtr iptables -P FORWARD ACCEPT
nsx inst iptables -P INPUT DROP
nsx inst iptables -A INPUT -i lo -j ACCEPT
nsx inst iptables -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT
nsx inst iptables -A INPUT -p tcp --dport 22 -j ACCEPT
nsx inst python3 -m http.server 9090 --bind 10.0.1.10 >/dev/null 2>&1 &
for i in $(seq 1 50); do [ "$(nsx inst curl -s -o /dev/null -m 1 -w '%{http_code}' http://10.0.1.10:9090/)" = 200 ] && break; sleep 0.2; done
s90=$(nsx inst curl -s -o /dev/null -m 1 -w '%{http_code}' http://10.0.1.10:9090/)   # the server is up (from inside)
c5=$(get)
ct=$(nsx inst conntrack -L -p tcp 2>/dev/null | grep -c "dport=8080")
c6=$(nsx inet curl -s -o /dev/null -m 3 -w '%{http_code}' http://10.0.1.10:9090/ 2>/dev/null || true)
echo "  stateful rules on the instance (inbound: established and related, port 22): outbound HTTP $c5 with no rule for the reply ($ct tracked connection(s) to port 8080); a new inbound connection to port 9090 (whose server answers locally: HTTP $s90): HTTP ${c6:-none}, dropped"
[ "$s90" = 200 ] && [ "$c5" = 200 ] && [ "$c6" != 200 ] \
  && ok "stateful filtering let the reply in because the connection was tracked, and still blocked a new inbound connection to a port with no rule" \
  || bad "stateful: outbound $c5, unsolicited inbound ${c6:-none}"
nsx inst iptables -F INPUT; nsx inst iptables -P INPUT ACCEPT

section "5. Source NAT needs a free port per destination"
# a NAT with 100 source ports; the internet host no longer has a route back to 10.0.1.0/24
nsx inet ip route del 10.0.1.0/24 via 192.0.2.1
nsx rtr iptables -t nat -A POSTROUTING -o r-out -p tcp -j MASQUERADE --to-ports 20000-20099
cat > /tmp/hold.py <<'EOF'
import socket, sys, threading, time
def serve(port):
    s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); s.bind(("192.0.2.254", port)); s.listen(1024); held = []
    while True:
        c, _ = s.accept(); held.append(c)
for p in (8081, 8082):
    threading.Thread(target=serve, args=(p,), daemon=True).start()
time.sleep(3600)
EOF
cat > /tmp/open.py <<'EOF'
import socket, sys, time
port, n = int(sys.argv[1]), int(sys.argv[2]); ok = fail = 0; held = []; t0 = time.time()
for i in range(n):
    s = socket.socket(); s.settimeout(1.5)
    try:
        s.connect(("192.0.2.254", port)); ok += 1; held.append(s)
    except OSError:
        fail += 1
print(ok, fail, round(time.time() - t0, 1), flush=True)
time.sleep(float(sys.argv[3]))
EOF
nsx inet python3 /tmp/hold.py >/dev/null 2>&1 &
for i in $(seq 1 50); do nsx inet ss -ltn | grep -q ':8082 ' && break; sleep 0.2; done
nsx inet ss -ltn | grep -q ':8081 ' && nsx inet ss -ltn | grep -q ':8082 ' && hold=up || hold=down
nsx inst python3 /tmp/open.py 8081 130 150 > /tmp/o1 &   # holds its connections until the second batch is counted
for i in $(seq 1 90); do [ -s /tmp/o1 ] && break; sleep 1; done
read ok1 f1 s1 < /tmp/o1
nsx inst python3 /tmp/open.py 8082 130 30 > /tmp/o2 &
for i in $(seq 1 90); do [ -s /tmp/o2 ] && break; sleep 1; done
read ok2 f2 s2 < /tmp/o2
nat=$(nsx rtr conntrack -L -p tcp 2>/dev/null | grep -c "src=10.0.1.10")
echo "  NAT ports 20000-20099: to 192.0.2.254:8081, $ok1 of 130 connections succeeded and $f1 timed out (${s1} s); then to port 8082, $ok2 succeeded and $f2 timed out; NAT entries for the instance: $nat"
[ "$hold" = up ] && [ "$ok1" = 100 ] && [ "$f1" = 30 ] && [ "$ok2" = 100 ] && [ "$nat" = 200 ] \
  && ok "with 100 source ports, the NAT carried exactly 100 simultaneous connections to one destination and dropped the rest (timeouts), and another 100 to a second destination port: the limit is per destination, as AWS documents for NAT gateways (55,000 per unique destination per address)" \
  || bad "NAT: servers $hold; to 8081 $ok1 ok / $f1 failed; to 8082 $ok2 ok / $f2 failed; NAT entries $nat"
echo "INNER $pass $fail"
