#!/usr/bin/env bash
# A11 lab: TCP in depth, measured. Runs INSIDE a privileged container (see run-a11.sh).
#
#   client 10.1.0.1 ──veth── server 10.1.0.2
#
# Delay and loss are added with netem on each side when a section needs them.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
secs() { python3 -c 'import sys; print(f"{float(sys.argv[1]):.3f}")' "$1"; }
ge() { python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) >= float(sys.argv[2]) else 1)' "$1" "$2"; }
le() { python3 -c 'import sys; sys.exit(0 if float(sys.argv[1]) <= float(sys.argv[2]) else 1)' "$1" "$2"; }
netem() { # netem <delay-ms> [loss%]  applied on both ends, so RTT = 2 x delay
  for ns in client server; do
    nsx "$ns" tc qdisc replace dev eth0 root netem delay "${1}ms" ${2:+loss "$2%"}
  done
}
nonetem() { for ns in client server; do nsx "$ns" tc qdisc del dev eth0 root 2>/dev/null; done; }

section "Setup"
ip netns add client; ip netns add server
ip link add c-eth0 type veth peer name s-eth0
ip link set c-eth0 netns client; ip link set s-eth0 netns server
nsx client ip link set c-eth0 name eth0; nsx server ip link set s-eth0 name eth0
for ns in client server; do nsx "$ns" ip link set lo up; nsx "$ns" ip link set eth0 up; done
nsx client ip addr add 10.1.0.1/24 dev eth0
nsx server ip addr add 10.1.0.2/24 dev eth0
nsx server sh -c 'mkdir -p /srv && head -c 204800 /dev/urandom > /srv/200k.bin && head -c 2048 /dev/urandom > /srv/2k.bin'
# HTTP/1.1 server so that connections can be kept alive and reused (python -m http.server speaks
# HTTP/1.0 and closes after every response, which would hide connection reuse).
# Port 8080 sets TCP_NODELAY, as production servers and proxies do. Port 8081 is the same server
# without it, used in section 10: the handler writes headers and body separately, so Nagle's
# algorithm holds the body back for a round trip.
cat > /tmp/keepalive_server.py <<'EOF'
import functools, http.server, socket, sys
port, nodelay = int(sys.argv[1]), sys.argv[2] == "1"
class H(http.server.SimpleHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def setup(self):
        super().setup()
        if nodelay:
            self.connection.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
http.server.ThreadingHTTPServer(("0.0.0.0", port), functools.partial(H, directory="/srv")).serve_forever()
EOF
nsx server sh -c 'python3 /tmp/keepalive_server.py 8080 1 >/dev/null 2>&1 &'
nsx server sh -c 'python3 /tmp/keepalive_server.py 8081 0 >/dev/null 2>&1 &'
sleep 1
echo "kernel $(uname -r); congestion control: $(nsx client sysctl -n net.ipv4.tcp_congestion_control) (available: $(nsx client sysctl -n net.ipv4.tcp_available_congestion_control))"
echo "initial RTO and cwnd come from the kernel; somaxconn in a new namespace: $(nsx server sysctl -n net.core.somaxconn)"

section "1. The handshake and what it negotiates"
nsx server sh -c 'timeout 4 tcpdump -lni eth0 -c 3 "tcp port 8080 and tcp[tcpflags] & (tcp-syn|tcp-ack) != 0" 2>/dev/null' > /tmp/hs.txt &
sleep 0.5; nsx client curl -s -o /dev/null http://10.1.0.2:8080/2k.bin; wait
cut -c17- /tmp/hs.txt | sed 's/, length 0//'
grep -q 'Flags \[S\],' /tmp/hs.txt && grep -q 'Flags \[S\.\]' /tmp/hs.txt && ok "SYN then SYN-ACK captured" || bad "handshake not captured"

section "2. Refused versus dropped"
s=$(date +%s.%N); nsx client curl -sS --max-time 5 http://10.1.0.2:9999/ 2>&1 | head -1; e=$(date +%s.%N)
t=$(python3 -c "print($e-$s)"); echo "closed port answered in $(secs "$t") s"
le "$t" 0.5 && ok "closed port: immediate refusal (RST)" || bad "closed port slow"
nsx server iptables -A INPUT -p tcp --dport 9998 -j DROP
s=$(date +%s.%N); nsx client curl -sS --connect-timeout 3 http://10.1.0.2:9998/ 2>&1 | head -1; e=$(date +%s.%N)
t=$(python3 -c "print($e-$s)"); echo "filtered port gave up after $(secs "$t") s"
ge "$t" 2.9 && ok "filtered port: silence until the client's own timeout" || bad "filtered port returned early"

section "3. SYN retransmission timing"
nsx server sh -c 'timeout 9 tcpdump -lni eth0 -tt "tcp dst port 9998 and tcp[tcpflags] & tcp-syn != 0" 2>/dev/null' > /tmp/syn.txt &
sleep 0.5; nsx client curl -s --connect-timeout 8 http://10.1.0.2:9998/ >/dev/null 2>&1; wait
python3 - /tmp/syn.txt <<'EOF'
import sys
ts = [float(l.split()[0]) for l in open(sys.argv[1]) if l.strip()]
gaps = [round(b - a, 2) for a, b in zip(ts, ts[1:])]
print(f"SYNs sent: {len(ts)}; gaps between them (s): {gaps}")
open("/tmp/gaps.txt", "w").write(" ".join(map(str, gaps)))
EOF
echo "net.ipv4.tcp_syn_linear_timeouts = $(nsx client sysctl -n net.ipv4.tcp_syn_linear_timeouts 2>/dev/null || echo 'not present (older kernel)')"
read -r g1 g2 g3 g4 g5 g6 _ < /tmp/gaps.txt
if [ -n "${g6:-}" ] && le "$g5" 1.2 && ge "$g6" 1.9 && le "$g6" 2.3; then
  ok "five retransmissions 1 s apart, then the first exponential step (2 s): linear timeouts, then doubling"
elif ge "$g2" 1.9 && le "$g2" 2.3; then
  ok "retransmissions at 1 s then 2 s: classic exponential backoff (older kernel)"
else bad "unexpected SYN retransmission gaps: $(cat /tmp/gaps.txt)"; fi
nsx server iptables -D INPUT -p tcp --dport 9998 -j DROP

section "4. Round trips and slow start: fresh connection vs reused connection (RTT 100 ms)"
netem 50
nsx client ping -c 3 -q 10.1.0.2 | tail -1
fmt='%{time_connect} %{time_starttransfer} %{time_total}\n'
read -r c1 f1 t1 <<<"$(nsx client curl -s -o /dev/null -w "$fmt" http://10.1.0.2:8080/2k.bin)"
read -r c2 f2 t2 <<<"$(nsx client curl -s -o /dev/null -w "$fmt" http://10.1.0.2:8080/200k.bin)"
echo "2 KB, new connection:   connect $(secs "$c1") s, first byte $(secs "$f1") s, total $(secs "$t1") s"
echo "200 KB, new connection: connect $(secs "$c2") s, first byte $(secs "$f2") s, total $(secs "$t2") s"
python3 -c "print(f'  extra round trips to deliver 200 KB after the first byte: {($t2-$f2)/0.1:.1f}')"
# Two requests in one curl run: curl reuses the kept-alive connection for the second URL.
nsx client curl -s -o /dev/null -o /dev/null -w '%{time_total} %{num_connects}\n' http://10.1.0.2:8080/200k.bin http://10.1.0.2:8080/200k.bin > /tmp/reuse.txt
read -r r1 n1 < <(sed -n 1p /tmp/reuse.txt); read -r r2 n2 < <(sed -n 2p /tmp/reuse.txt)
echo "same 200 KB twice in one curl run: first $(secs "$r1") s (new connections: $n1), second $(secs "$r2") s (new connections: $n2)"
if [ "$n2" = "0" ] && python3 -c "import sys; sys.exit(0 if $r2 < 0.8*$r1 else 1)"; then
  ok "second transfer reused the warm connection: no handshake, larger congestion window"
else bad "connection not reused or not faster"; fi
echo "the SENDER's congestion window (server side, ss -ti), sampled every 100 ms during a new 200 KB transfer:"
nsx client curl -s -o /dev/null http://10.1.0.2:8080/200k.bin &
CURL_PID=$!
for i in 1 2 3 4 5 6; do
  sleep 0.1
  nsx server ss -tin 'sport = :8080' 2>/dev/null | grep -oE 'cwnd:[0-9]+' | head -1 | sed "s/^/  t=0.${i}s /"
done
wait "$CURL_PID"
echo "is the RECEIVER's window limiting too? raise the client's initial receive buffer to 1 MB and repeat:"
nsx client sysctl -qw net.ipv4.tcp_rmem="4096 1048576 33554432"
read -r c3 f3 t3 <<<"$(nsx client curl -s -o /dev/null -w "$fmt" http://10.1.0.2:8080/200k.bin)"
echo "200 KB, new connection, 1 MB receive buffer: first byte $(secs "$f3") s, total $(secs "$t3") s"
python3 -c "print(f'  extra round trips after the first byte: {($t3-$f3)/0.1:.1f} (was {($t2-$f2)/0.1:.1f} with the default 128 KB buffer)')"
python3 -c "import sys; sys.exit(0 if ($t2-$f2) - ($t3-$f3) > 0.08 else 1)" \
  && ok "with a larger receive buffer the transfer needed one round trip less: the receive window was limiting" \
  || bad "receive buffer made no difference"
nsx client sysctl -qw net.ipv4.tcp_rmem="4096 131072 33554432"

section "5. Loss: retransmissions and throughput (RTT 100 ms, 3% loss)"
rs0=$(nsx server nstat -az TcpRetransSegs | awk '/TcpRetransSegs/{print $2}')
netem 50 3
t=$(nsx client curl -s -o /dev/null --max-time 30 -w '%{time_total}' http://10.1.0.2:8080/200k.bin)
rs1=$(nsx server nstat -az TcpRetransSegs | awk '/TcpRetransSegs/{print $2}')
echo "200 KB with 3% loss took $(secs "$t") s (versus $(secs "$t2") s without loss); server retransmitted $((rs1-rs0)) segments"
[ $((rs1-rs0)) -gt 0 ] && ok "loss caused retransmissions" || bad "no retransmissions recorded"
nonetem

section "6. Accept queue overflow: the application is not calling accept()"
nsx server python3 - <<'EOF' &
import socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("10.1.0.2", 7000)); s.listen(2)          # backlog 2, and we never call accept()
time.sleep(30)
EOF
sleep 1
ov0=$(nsx server nstat -az TcpExtListenOverflows | awk '/ListenOverflows/{print $2}')
nsx client python3 - <<'EOF'
import socket, time, concurrent.futures as cf
def connect(i):
    t = time.time(); s = socket.socket(); s.settimeout(10)
    try:
        s.connect(("10.1.0.2", 7000)); s.send(b"x")
        return round(time.time() - t, 2)
    except Exception as e:
        return f"{type(e).__name__}"
with cf.ThreadPoolExecutor(8) as ex:
    print("connect times (s) for 8 simultaneous clients:", sorted(ex.map(connect, range(8)), key=str))
EOF
ov1=$(nsx server nstat -az TcpExtListenOverflows | awk '/ListenOverflows/{print $2}')
echo "server listen socket (Recv-Q = queued, Send-Q = limit): $(nsx server ss -ltn 'sport = :7000' | tail -1)"
echo "TcpExtListenOverflows increased by $((ov1-ov0))"
[ $((ov1-ov0)) -gt 0 ] && ok "accept queue overflowed and the kernel counted it" || bad "no overflow counted"
kill %1 2>/dev/null; wait 2>/dev/null

section "7. TIME_WAIT and source-port exhaustion"
# A sink that reads until the client closes, so the CLIENT closes first and holds TIME_WAIT
# (the side that closes first is the one that waits).
nsx server python3 - <<'EOF' &
import socket, threading
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("10.1.0.2", 7300)); s.listen(64)
def sink(c):
    while c.recv(4096): pass
    c.close()
while True:
    c, _ = s.accept(); threading.Thread(target=sink, args=(c,), daemon=True).start()
EOF
SINK_PID=$!
sleep 0.5
nsx client sysctl -qw net.ipv4.ip_local_port_range="40000 40009"     # 10 ports, to make it visible
nsx client sysctl -qw net.ipv4.tcp_tw_reuse=0
echo "client ephemeral ports: $(nsx client sysctl -n net.ipv4.ip_local_port_range | tr '\t' ' '); tcp_tw_reuse=0"
cat > /tmp/churn.py <<'EOF'
import socket, sys, time
n, gap = int(sys.argv[1]), float(sys.argv[2])
ok, errs = 0, set()
for i in range(n):
    s = socket.socket()
    try:
        s.connect(("10.1.0.2", 7300)); s.send(b"hello"); s.close(); ok += 1   # client closes first
    except OSError as e:
        errs.add(f"[Errno {e.errno}] {e.strerror}")
    time.sleep(gap)
print(f"{ok} of {n} connected; errors: {sorted(errs) or 'none'}")
sys.exit(0 if ok == n else 1)
EOF
nsx client python3 /tmp/churn.py 14 0.05; r=$?
echo "client sockets in TIME_WAIT: $(nsx client ss -tan state time-wait | tail -n +2 | wc -l)"
[ $r -ne 0 ] && ok "only 10 connections fit: every port is held in TIME_WAIT (EADDRNOTAVAIL)" || bad "port exhaustion not reproduced"
sleep 1.5
echo "1.5 s later, still tcp_tw_reuse=0:"; nsx client python3 /tmp/churn.py 3 0.05 && bad "ports freed early?" || ok "TIME_WAIT lasts 60 s, so ports are still unavailable"
nsx client sysctl -qw net.ipv4.tcp_tw_reuse=1
echo "with tcp_tw_reuse=1 (TIME_WAIT entries now over 1 s old):"; nsx client python3 /tmp/churn.py 3 0.05 && ok "tcp_tw_reuse lets new outgoing connections take over TIME_WAIT ports" || bad "tcp_tw_reuse did not help"
nsx client sysctl -qw net.ipv4.ip_local_port_range="32768 60999" net.ipv4.tcp_tw_reuse=2
kill "$SINK_PID" 2>/dev/null; wait "$SINK_PID" 2>/dev/null

section "8. Flow control: a receiver that stops reading (zero window)"
nsx server python3 - <<'EOF' &
import socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
s.bind(("10.1.0.2", 7100)); s.listen(1)
c, _ = s.accept(); time.sleep(12)                 # accept, then never read
EOF
sleep 1
nsx server sh -c 'timeout 8 tcpdump -lni eth0 "tcp src port 7100 and tcp[14:2] = 0" 2>/dev/null' > /tmp/zw.txt &
nsx client python3 - <<'EOF'
import socket, time
s = socket.socket(); s.connect(("10.1.0.2", 7100)); s.setblocking(False)
sent = 0; t = time.time()
while time.time() - t < 6:
    try: sent += s.send(b"x" * 65536)
    except BlockingIOError: time.sleep(0.05)
print(f"client managed to send {sent:,} bytes in 6 s, then its send buffer filled and send() would block")
EOF
wait
n=$(grep -c 'win 0' /tmp/zw.txt); echo "segments from the server advertising window 0: $n"; head -2 /tmp/zw.txt | cut -c17-
[ "$n" -gt 0 ] && ok "receiver advertised a zero window" || bad "no zero window seen"

section "9. Keepalive detects a dead peer (fast settings)"
nsx server python3 - <<'EOF' &
import socket, time
s = socket.socket(); s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("10.1.0.2", 7200)); s.listen(1); c, _ = s.accept(); time.sleep(60)   # holds the connection open
EOF
sleep 0.5
echo "defaults on this kernel: keepalive_time=$(nsx client sysctl -n net.ipv4.tcp_keepalive_time) s, intvl=$(nsx client sysctl -n net.ipv4.tcp_keepalive_intvl) s, probes=$(nsx client sysctl -n net.ipv4.tcp_keepalive_probes)"
nsx client python3 - <<'EOF'
import socket, subprocess, time
s = socket.socket(); s.connect(("10.1.0.2", 7200))
s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 2)    # first probe after 2 s idle
s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 1)   # then every 1 s
s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 3)     # give up after 3 unanswered probes
time.sleep(0.5)
# The peer vanishes without FIN or RST: drop everything from it.
subprocess.run(["ip", "netns", "exec", "server", "iptables", "-A", "OUTPUT", "-p", "tcp", "--sport", "7200", "-j", "DROP"])
t0 = time.time()
try:
    s.recv(1)
    print("recv returned without error (unexpected)")
except OSError as e:
    dt = time.time() - t0
    print(f"recv failed after {dt:.1f} s: [Errno {e.errno}] {e.strerror}")
    open("/tmp/ka_dt", "w").write(f"{dt}")
EOF
t=$(cat /tmp/ka_dt 2>/dev/null || echo 999)
ge "$t" 3.5 && le "$t" 8 && ok "keepalive (idle 2 s, 3 probes 1 s apart) declared the silent peer dead in about 5 s" || bad "dead peer detection took $t s"
echo "with the defaults above, the same detection takes 7200 + 9 x 75 = 7875 s, over two hours"

section "10. Nagle's algorithm: one response written in two pieces (RTT 100 ms)"
netem 50
fmt='%{time_starttransfer} %{time_total}\n'
for port in 8081 8080; do
  label=$([ "$port" = 8080 ] && echo "TCP_NODELAY on " || echo "TCP_NODELAY off")
  read -r fb tt <<<"$(nsx client curl -s -o /dev/null -w "$fmt" "http://10.1.0.2:$port/2k.bin")"
  echo "$label: 2 KB, first byte $(secs "$fb") s, total $(secs "$tt") s"
  echo "$tt" > "/tmp/nagle-$port"
done
nsx server sh -c 'timeout 3 tcpdump -lnni eth0 -tt "tcp src port 8081 and tcp[tcpflags] & tcp-push != 0" 2>/dev/null' > /tmp/seg.txt &
SEG_PID=$!
sleep 0.5; nsx client curl -s -o /dev/null http://10.1.0.2:8081/2k.bin; wait "$SEG_PID"
python3 - /tmp/seg.txt <<'EOF'
import re, sys
rows = [l for l in open(sys.argv[1]) if l.strip()]
t0 = float(rows[0].split()[0]) if rows else 0
for l in rows:
    m = re.search(r"length (\d+)", l)
    print(f"  server sent a {m.group(1) if m else '?'}-byte segment at +{float(l.split()[0]) - t0:.3f} s")
EOF
python3 -c "import sys; sys.exit(0 if float(open('/tmp/nagle-8081').read()) - float(open('/tmp/nagle-8080').read()) > 0.08 else 1)" \
  && ok "without TCP_NODELAY the body waited one round trip for the headers to be acknowledged" || bad "no Nagle delay observed"
nonetem

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
