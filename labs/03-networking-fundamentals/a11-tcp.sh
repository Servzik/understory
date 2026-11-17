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
nsx server sh -c 'cd /srv && python3 -m http.server 8080 >/dev/null 2>&1 &'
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
read -r g1 g2 _ < /tmp/gaps.txt
if ge "$g1" 0.9 && le "$g1" 1.2 && ge "$g2" 1.9 && le "$g2" 2.3; then ok "retransmissions at about 1 s, then 2 s (doubling)"; else bad "unexpected SYN retransmission gaps: $g1 $g2"; fi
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
# Two requests on one connection: curl reuses the connection for the second URL.
nsx client curl -s -o /dev/null -o /dev/null -w '%{time_total}\n' http://10.1.0.2:8080/200k.bin http://10.1.0.2:8080/200k.bin > /tmp/reuse.txt
r1=$(sed -n 1p /tmp/reuse.txt); r2=$(sed -n 2p /tmp/reuse.txt)
echo "same 200 KB twice on ONE connection: first $(secs "$r1") s, second $(secs "$r2") s"
ge "$r1" "$r2" && ok "second transfer on a warm connection is faster" || bad "reused connection was not faster"
echo "congestion state of a live connection (ss -ti), sampled during a transfer:"
nsx client sh -c 'curl -s -o /dev/null http://10.1.0.2:8080/200k.bin & sleep 0.35; ss -tin dst 10.1.0.2 | grep -oE "cubic|bbr|rtt:[^ ]+|cwnd:[0-9]+|mss:[0-9]+|bytes_acked:[0-9]+" | tr "\n" " "; echo; wait'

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
nsx client sysctl -qw net.ipv4.ip_local_port_range="40000 40009"     # 10 ports, to make it visible
nsx client sysctl -qw net.ipv4.tcp_tw_reuse=0
echo "client ephemeral ports: $(nsx client sysctl -n net.ipv4.ip_local_port_range)"
ok_n=0; err=""
for i in $(seq 1 14); do
  if out=$(nsx client curl -sS -o /dev/null http://10.1.0.2:8080/2k.bin 2>&1); then ok_n=$((ok_n+1)); else err=$out; fi
done
echo "14 short connections: $ok_n succeeded; last error: ${err:-none}"
echo "client sockets in TIME_WAIT: $(nsx client ss -tan state time-wait | tail -n +2 | wc -l)"
[ "$ok_n" -le 10 ] && [ -n "$err" ] && ok "ran out of source ports while closed connections sat in TIME_WAIT" || bad "port exhaustion not reproduced"
nsx client sysctl -qw net.ipv4.tcp_tw_reuse=1
ok2=0; for i in $(seq 1 14); do nsx client curl -s -o /dev/null http://10.1.0.2:8080/2k.bin && ok2=$((ok2+1)); done
echo "with tcp_tw_reuse=1: $ok2 of 14 succeeded"
[ "$ok2" -eq 14 ] && ok "tcp_tw_reuse lets new outgoing connections reuse TIME_WAIT ports" || bad "tcp_tw_reuse did not help"
nsx client sysctl -qw net.ipv4.ip_local_port_range="32768 60999" net.ipv4.tcp_tw_reuse=2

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
nsx server sh -c 'socat TCP-LISTEN:7200,reuseaddr STDIO >/dev/null </dev/null 2>&1 &'
sleep 0.5
nsx client sh -c 'socat -T 60 STDIO TCP:10.1.0.2:7200,keepalive,keepidle=2,keepintvl=1,keepcnt=3 </dev/null >/tmp/ka.out 2>/tmp/ka.err & echo $! > /tmp/ka.pid'
sleep 1
nsx server iptables -A INPUT -p tcp --dport 7200 -j DROP           # peer goes silent: no FIN, no RST
s=$(date +%s.%N)
for i in $(seq 1 20); do kill -0 "$(cat /tmp/ka.pid)" 2>/dev/null || break; sleep 0.5; done
e=$(date +%s.%N); t=$(python3 -c "print($e-$s)")
echo "client noticed the dead peer after $(secs "$t") s; socat said: $(head -c 120 /tmp/ka.err)"
le "$t" 8 && ok "keepalive (idle 2 s, 3 probes 1 s apart) detected the silent peer in about 5 s" || bad "dead peer not detected"
echo "with Linux defaults (7200 s idle, 9 probes 75 s apart) the same detection takes over 2 hours"

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
