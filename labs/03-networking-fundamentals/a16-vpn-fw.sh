#!/usr/bin/env bash
# A16 lab: VPNs (WireGuard) and stateful firewalls (nftables). Runs INSIDE a privileged container
# (see run-a16.sh). The WireGuard module comes from the host kernel.
#
#   a1 10.10.1.10 ── gwA 10.10.1.1 | 192.0.2.2 ── inet 192.0.2.1 | 198.51.100.1 ── 198.51.100.2 gwB | 10.20.1.1 ── b1 10.20.1.10
#
# "inet" plays the internet: it routes only the public ranges, never 10.x.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
link() {  # link <nsA> <ifA> <addrA> <nsB> <ifB> <addrB>
  ip link add "$2-$1" type veth peer name "$5-$4"
  ip link set "$2-$1" netns "$1"; ip link set "$5-$4" netns "$4"
  nsx "$1" ip link set "$2-$1" name "$2"; nsx "$4" ip link set "$5-$4" name "$5"
  nsx "$1" ip addr add "$3" dev "$2"; nsx "$4" ip addr add "$6" dev "$5"
  nsx "$1" ip link set "$2" up; nsx "$4" ip link set "$5" up
}
W=/tmp/lab; mkdir -p "$W"; cd "$W"
PIDS=()

section "Setup: two sites joined by an 'internet' that routes only public addresses"
for ns in a1 gwA inet gwB b1; do ip netns add $ns; nsx $ns ip link set lo up; done
link a1 eth0 10.10.1.10/24 gwA lan 10.10.1.1/24
link gwA wan 192.0.2.2/24 inet ea 192.0.2.1/24
link inet eb 198.51.100.1/24 gwB wan 198.51.100.2/24
link gwB lan 10.20.1.1/24 b1 eth0 10.20.1.10/24
nsx a1 ip route add default via 10.10.1.1
nsx b1 ip route add default via 10.20.1.1
nsx gwA ip route add default via 192.0.2.1
nsx gwB ip route add default via 198.51.100.1
for ns in gwA inet gwB; do nsx $ns sysctl -qw net.ipv4.ip_forward=1; done
head -c 1048576 /dev/urandom > "$W/1M.bin"
( cd "$W" && exec ip netns exec b1 python3 -m http.server 8080 --bind 0.0.0.0 >/dev/null 2>&1 ) & PIDS+=($!)
( cd "$W" && exec ip netns exec b1 python3 -m http.server 9090 --bind 0.0.0.0 >/dev/null 2>&1 ) & PIDS+=($!)
( cd "$W" && exec ip netns exec b1 python3 -m http.server 9091 --bind 0.0.0.0 >/dev/null 2>&1 ) & PIDS+=($!)
( cd "$W" && exec ip netns exec a1 python3 -m http.server 8080 --bind 0.0.0.0 >/dev/null 2>&1 ) & PIDS+=($!)
( cd "$W" && exec ip netns exec gwB python3 -m http.server 8000 --bind 198.51.100.2 >/dev/null 2>&1 ) & PIDS+=($!)
cat > echo_server.py <<'EOF'
import socket, threading
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("0.0.0.0", 7000)); s.listen(8)
def h(c):
    with c:
        while (d := c.recv(1024)):
            c.sendall(d)
while True:
    c, _ = s.accept(); threading.Thread(target=h, args=(c,), daemon=True).start()
EOF
( exec ip netns exec b1 python3 "$W/echo_server.py" ) & PIDS+=($!)
sleep 1
wg --version; nft --version

section "1. Without a VPN, private sites cannot reach each other across the internet"
out=$(nsx a1 ping -c 2 -W 1 10.20.1.10 2>&1 | tail -3)
echo "$out" | sed 's/^/  /'
echo "$out" | grep -q ' 0% packet loss' && bad "a1 reached b1 without a tunnel" \
  || ok "a1 cannot reach 10.20.1.10: the internet router has no route for private addresses"

section "2. A WireGuard site-to-site tunnel"
for g in gwA gwB; do wg genkey > $g.key; wg pubkey < $g.key > $g.pub; done
nsx gwA ip link add wg0 type wireguard; nsx gwB ip link add wg0 type wireguard
nsx gwA ip addr add 10.99.0.1/30 dev wg0; nsx gwB ip addr add 10.99.0.2/30 dev wg0
nsx gwA wg set wg0 private-key gwA.key listen-port 51820 \
  peer "$(cat gwB.pub)" endpoint 198.51.100.2:51820 allowed-ips 10.99.0.2/32,10.20.1.0/24
nsx gwB wg set wg0 private-key gwB.key listen-port 51820 \
  peer "$(cat gwA.pub)" endpoint 192.0.2.2:51820 allowed-ips 10.99.0.1/32,10.10.1.0/24
nsx gwA ip link set wg0 up; nsx gwB ip link set wg0 up
nsx gwA ip route add 10.20.1.0/24 dev wg0; nsx gwB ip route add 10.10.1.0/24 dev wg0
echo "  gwA's wg0 MTU: $(nsx gwA cat /sys/class/net/wg0/mtu)"
nsx inet timeout 4 tcpdump -i ea -nn -c 4 2>/dev/null > cap.txt & tpid=$!
sleep 0.5
out=$(nsx a1 ping -c 3 -W 1 10.20.1.10 2>&1)
echo "$out" | grep -E 'bytes from|packet loss' | sed 's/^/  /'
wait $tpid
echo "  what the internet router saw:"; sed 's/^/    /' cap.txt
echo "  gwA's view of the peer:"
nsx gwA wg show wg0 | grep -E 'endpoint|allowed ips|latest handshake|transfer' | sed 's/^/  /'
echo "$out" | grep -q ' 0% packet loss' && grep -q 'UDP' cap.txt && ! grep -q 'ICMP' cap.txt \
  && ok "a1 reaches b1 through the tunnel; the internet sees only UDP 51820 between the gateways" \
  || bad "tunnel not working as expected"

section "3. AllowedIPs is a routing table and an access list (cryptokey routing)"
nsx gwB wg set wg0 peer "$(cat gwA.pub)" allowed-ips 10.99.0.1/32
out=$(nsx a1 ping -c 2 -W 1 10.20.1.10 2>&1 | grep 'packet loss')
echo "  gwB allows only 10.99.0.1/32 from gwA: $out"
nsx gwB wg set wg0 peer "$(cat gwA.pub)" allowed-ips 10.99.0.1/32,10.10.1.0/24
out2=$(nsx a1 ping -c 2 -W 1 10.20.1.10 2>&1 | grep 'packet loss')
echo "  10.10.1.0/24 allowed again:           $out2"
echo "$out" | grep -q '100% packet loss' && echo "$out2" | grep -q ' 0% packet loss' \
  && ok "gwB dropped decrypted packets whose source was not in the peer's AllowedIPs" \
  || bad "AllowedIPs filtering not as expected"

section "4. Tunnel overhead and MTU"
for s in 1392 1393; do
  printf '  ping -M do -s %s (packet %s bytes) a1 -> b1: ' $s $((s+28))
  nsx a1 ping -M do -c 1 -W 1 -s $s 10.20.1.10 2>&1 | grep -oE '1 received|0 received|mtu=[0-9]+|Message too long|Frag needed[^)]*' | head -1
done
echo "  (a1's own interface is 1500; the 'mtu' comes from gwA's wg0 via an ICMP 'fragmentation needed')"
nsx gwA timeout 4 tcpdump -i wan -nn -v -c 2 'udp port 51820' 2>/dev/null > big.txt & tpid=$!
sleep 0.5; nsx a1 ping -M do -c 1 -W 1 -s 1392 10.20.1.10 >/dev/null 2>&1; wait $tpid
echo "  outer packet for a 1420-byte inner packet (tcpdump -v on gwA's WAN):"
head -1 big.txt | grep -oE 'flags \[[^]]*\].*length [0-9]+\)' | sed 's/^/    /'
rep=$(nsx a1 ping -M do -c 1 -W 1 -s 1393 10.20.1.10 2>&1 | grep -iE 'mtu|too long' | head -1)
echo "  the same ping again, now that a1 has cached the path MTU: $rep"
cached=$(nsx a1 ip route get 10.20.1.10 | grep -o 'mtu [0-9]*')
echo "  a1's route cache for 10.20.1.10: $cached"
[ "$cached" = "mtu 1420" ] && echo "$rep" | grep -q 'Message too long' \
  && ok "a 1,421-byte packet does not fit: WireGuard's 1420 MTU leaves 80 bytes for its outer headers" \
  || bad "expected an MTU 1420 error"

section "5. Path MTU discovery, and the black hole when ICMP is blocked (no tunnel: gateway to gateway)"
echo "  gwA downloads 1 MB from gwB. Every interface is 1500 except inet's side of the inet-gwA link: 1400."
nsx inet ip link set ea mtu 1400
fetch() { nsx gwA curl -s -o /dev/null --max-time 5 -w '%{http_code} %{size_download} bytes in %{time_total} s' http://198.51.100.2:8000/1M.bin; }
nsx gwB ip route flush cache
r1=$(fetch); echo "  ICMP allowed:                                $r1"
nsx gwB ip route get 192.0.2.2 | grep -o 'mtu [0-9]*' | sed 's/^/    gwB (the sender) learned from ICMP: /'
# An over-eager firewall on the sender drops ICMP "fragmentation needed"; forget the learned MTU.
nsx gwB nft add table inet fw0
nsx gwB nft add chain inet fw0 inp '{ type filter hook input priority 0; policy accept; }'
nsx gwB nft add rule inet fw0 inp icmp type destination-unreachable icmp code frag-needed counter drop
nsx gwB ip route flush cache
r2=$(fetch); echo "  ICMP 'fragmentation needed' dropped on gwB:  $r2"
nsx gwB nft list chain inet fw0 inp | grep -o 'packets [0-9]*' | sed 's/^/    ICMP messages dropped: /'
# Fix without ICMP: clamp the MSS in SYNs crossing the router, so the sender never builds big segments.
nsx inet nft add table inet mangle
nsx inet nft add chain inet mangle clamp '{ type filter hook forward priority -150; }'
nsx inet nft add rule inet mangle clamp iifname ea tcp flags syn tcp option maxseg size set 1360
nsx gwB ip route flush cache
r3=$(fetch); echo "  still dropped, MSS clamped to 1360 on inet:  $r3"
echo "$r1" | grep -q '^200 1048576' && ! echo "$r2" | grep -q '^200 1048576' && echo "$r3" | grep -q '^200 1048576' \
  && ok "PMTUD worked with ICMP, the transfer stalled without it, and MSS clamping fixed it without ICMP" \
  || bad "PMTUD sequence not as expected"
nsx gwB nft delete table inet fw0; nsx inet nft delete table inet mangle
nsx inet ip link set ea mtu 1500

section "6. A stateful firewall on gwB: default drop, allow established, allow one service"
nsx gwB nft -f - <<'EOF'
table inet fw {
  chain forward {
    type filter hook forward priority 0; policy drop;
    ct state established,related accept
    ct state invalid drop
    iifname "wg0" oifname "lan" ip daddr 10.20.1.10 tcp dport { 8080, 7000 } accept comment "allow-app"
    iifname "wg0" oifname "lan" ip daddr 10.20.1.10 tcp dport 9091 reject with tcp reset
    iifname "wg0" oifname "lan" icmp type echo-request accept
  }
}
EOF
nsx gwB nft list chain inet fw forward | sed 's/^/  /'
t() { local t0 t1 r; t0=$(date +%s.%N); r=$(nsx "$1" curl -s -o /dev/null --max-time 3 -w '%{http_code}' "$2" 2>&1; echo " exit=$?"); t1=$(date +%s.%N)
      printf '%s  (%.2f s)' "$r" "$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')"; }
r_ok=$(t a1 http://10.20.1.10:8080/);   echo "  a1 -> b1:8080 (allowed):            $r_ok"
r_drop=$(t a1 http://10.20.1.10:9090/); echo "  a1 -> b1:9090 (dropped by policy):  $r_drop"
r_rej=$(t a1 http://10.20.1.10:9091/);  echo "  a1 -> b1:9091 (rejected with RST):  $r_rej"
r_back=$(t b1 http://10.10.1.10:8080/); echo "  b1 -> a1:8080 (new, from inside):   $r_back"
nsx gwB conntrack -L -p tcp --dport 8080 2>/dev/null | head -2 | sed 's/^/  conntrack: /'
echo "$r_ok" | grep -q '^200' && echo "$r_drop" | grep -q 'exit=28' && echo "$r_rej" | grep -q 'exit=7' \
  && echo "$r_back" | grep -q 'exit=28' \
  && ok "allowed service works; drop times out, reject fails at once; replies pass but new inbound flows do not" \
  || bad "firewall behaviour not as expected"

section "7. Removing an allow rule does not cut connections that are already established"
cat > echo_client.py <<'EOF'
import socket, sys, time
c = socket.create_connection(("10.20.1.10", 7000), timeout=1)
ok = 0
for i in range(16):
    try:
        c.sendall(b"ping\n"); ok += c.recv(16) == b"ping\n"
    except Exception as e:
        print(f"    echo {i}: {type(e).__name__}"); break
    time.sleep(0.25)
print(f"    echoes answered on the existing connection: {ok} of 16")
EOF
nsx a1 python3 echo_client.py > echo.out 2>&1 &
cpid=$!
sleep 1
h=$(nsx gwB nft -a list chain inet fw forward | awk '/allow-app/ {print $NF}')
nsx gwB nft delete rule inet fw forward handle "$h"
echo "  allow rule deleted after 1 s (handle $h)"
newc=$(nsx a1 timeout 2 python3 -c 'import socket; socket.create_connection(("10.20.1.10",7000),timeout=1.5); print("connected")' 2>&1 | tail -1)
echo "  a NEW connection after the change: $newc"
wait $cpid; cat echo.out
grep -q '16 of 16' echo.out && ! echo "$newc" | grep -q connected \
  && ok "the established connection kept working (conntrack); only new connections were blocked" \
  || bad "expected the old connection to survive and new ones to fail"

section "Result"
echo "passed: $pass  failed: $fail"
for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done
[ "$fail" = 0 ]
