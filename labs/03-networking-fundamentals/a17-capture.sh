#!/usr/bin/env bash
# A17 lab: packet capture with tcpdump and tshark. Runs INSIDE a privileged container (see run-a17.sh).
#
#   client 10.8.0.1 ── router (netem 20 ms on each side: 40 ms round trip) ── server 10.8.1.2
#
# The delay sits on the router, not on the hosts: tcpdump sees a host's outgoing packets after that
# host's own qdisc, so netem on the capturing host would be invisible in its capture.
#
# The server runs nginx (HTTP on 80, HTTP/1.1 + HTTP/2 over TLS 1.3 on 443). Captures are taken on the
# client's interface unless a section says otherwise.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
W=/tmp/lab; mkdir -p "$W" /srv/www; cd "$W"
cap() {  # cap <file> <filter> -- <command...> : capture on the client's eth0 while running a command
  local f=$1 filt=$2; shift 3
  ip netns exec client tcpdump -i eth0 -nn -s 0 -U -w "$f" "$filt" 2>"$f.err" & local tp=$!
  sleep 1.5; "$@"; sleep 0.5; kill -INT $tp; wait $tp 2>/dev/null
}
TS="tshark -n -o tcp.relative_sequence_numbers:TRUE"

section "Setup"
for ns in client router server; do ip netns add $ns; nsx $ns ip link set lo up; done
ip link add c0 type veth peer name rc; ip link add s0 type veth peer name rs
ip link set c0 netns client; ip link set rc netns router; ip link set s0 netns server; ip link set rs netns router
nsx client ip link set c0 name eth0; nsx server ip link set s0 name eth0
nsx client ip addr add 10.8.0.1/24 dev eth0; nsx router ip addr add 10.8.0.254/24 dev rc
nsx server ip addr add 10.8.1.2/24 dev eth0; nsx router ip addr add 10.8.1.254/24 dev rs
for x in "client eth0" "server eth0" "router rc" "router rs"; do nsx ${x% *} ip link set ${x#* } up; done
nsx client ip route add default via 10.8.0.254; nsx server ip route add default via 10.8.1.254
nsx router sysctl -qw net.ipv4.ip_forward=1
nsx router tc qdisc add dev rc root netem delay 20ms; nsx router tc qdisc add dev rs root netem delay 20ms
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=web.lab.test" \
  -addext "subjectAltName=DNS:web.lab.test" -keyout web.key -out web.crt 2>/dev/null
echo hello > /srv/www/index.html; head -c 1048576 /dev/urandom > /srv/www/1M.bin
cat > nginx.conf <<'EOF'
user root; worker_processes 1; pid /tmp/nginx.pid; error_log /tmp/nginx-error.log error;
events {}
http {
  access_log off;
  server {
    listen 80; listen 443 ssl; http2 on;
    ssl_certificate /tmp/lab/web.crt; ssl_certificate_key /tmp/lab/web.key; ssl_protocols TLSv1.3;
    root /srv/www;
  }
}
EOF
nsx server nginx -c "$W/nginx.conf"; sleep 0.5
nsx client ping -c 2 -q 10.8.1.2 >/dev/null   # warm the ARP caches so the first capture is not slowed by ARP
C="curl -s --cacert $W/web.crt --resolve web.lab.test:443:10.8.1.2"
tcpdump --version 2>&1 | head -1; tshark --version 2>/dev/null | head -1

section "1. A TCP connection and an HTTP request, as tcpdump prints them"
cap one.pcap 'tcp port 80' -- nsx client curl -s -o /dev/null http://10.8.1.2/
tcpdump -nn -r one.pcap 2>/dev/null | head -2 | sed -E 's/^[0-9:.]+ //; s/^/  /'
tcpdump -nn -r one.pcap 2>/dev/null | tail -n +3 | sed -E 's/^[0-9:.]+ //; s/, options \[[^]]*\]//; s/^/  /'
flags=$(tcpdump -nn -r one.pcap 2>/dev/null | grep -oE 'Flags \[[^]]*\]' | head -3 | tr '\n' ' ')
[ "$flags" = "Flags [S] Flags [S.] Flags [.] " ] \
  && ok "the handshake is SYN, SYN-ACK, ACK ([S], [S.], [.])" || bad "unexpected handshake flags: $flags"

section "2. Timing from a capture: the handshake shows the round-trip time"
cap two.pcap 'tcp port 80' -- nsx client curl -s -o /dev/null -w '  curl on the client: TCP connect %{time_connect} s\n' http://10.8.1.2/
$TS -r two.pcap -Y 'tcp.flags.syn==1' -T fields -e frame.time_relative -e tcp.flags.str -e tcp.analysis.ack_rtt 2>/dev/null | sed 's/^/  /'
rtt=$($TS -r two.pcap -Y 'tcp.flags.syn==1 && tcp.flags.ack==1' -T fields -e tcp.analysis.ack_rtt 2>/dev/null | head -1)
awk -v r="$rtt" 'BEGIN{exit !(r>0.035 && r<0.06)}' \
  && ok "SYN to SYN-ACK took ${rtt} s, the 40 ms round trip set by netem" || bad "unexpected handshake RTT '$rtt'"

section "3. Capture filters (BPF): only the SYNs that open connections"
five() { for i in 1 2 3 4 5; do nsx client curl -s -o /dev/null http://10.8.1.2/; done; }
cap syns.pcap 'tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn' -- five
tcpdump -nn -r syns.pcap 2>/dev/null > syns.txt
echo "  captured packets: $(grep -c . syns.txt)"; head -2 syns.txt | sed -E 's/, options.*//; s/^/  /'
[ "$(grep -c . syns.txt)" = 5 ] && ok "five requests, five SYNs: the filter dropped every other packet in the kernel" \
  || bad "expected 5 SYN lines"

section "4. What TLS 1.3 shows on the wire: the server name, but not the certificate or the request"
cap tls.pcap 'tcp port 443' -- nsx client $C -o /dev/null --http2 https://web.lab.test/index.html
echo "  SNI from the ClientHello:  $($TS -r tls.pcap -Y tls.handshake.type==1 -T fields -e tls.handshake.extensions_server_name 2>/dev/null)"
echo "  ALPN offered:              $($TS -r tls.pcap -Y tls.handshake.type==1 -T fields -e tls.handshake.extensions_alpn_str 2>/dev/null)"
echo "  certificates visible:      $($TS -r tls.pcap -Y tls.handshake.type==11 2>/dev/null | grep -c .)"
echo "  HTTP/2 frames visible:     $($TS -r tls.pcap -Y http2 2>/dev/null | grep -c .)"
echo "  record types after hello:  $($TS -r tls.pcap -Y tls -T fields -e tls.record.content_type 2>/dev/null | tr '\n' ' ' | cut -c1-60)"
[ "$($TS -r tls.pcap -Y tls.handshake.type==1 -T fields -e tls.handshake.extensions_server_name 2>/dev/null)" = web.lab.test ] \
  && [ "$($TS -r tls.pcap -Y http2 2>/dev/null | grep -c .)" = 0 ] \
  && ok "the SNI is readable by anyone on the path; certificates and HTTP are encrypted" || bad "TLS visibility not as expected"

section "5. Decrypting your own TLS with SSLKEYLOGFILE"
rm -f keys.log
cap tls2.pcap 'tcp port 443' -- env SSLKEYLOGFILE="$W/keys.log" ip netns exec client $C -o /dev/null --http2 https://web.lab.test/index.html
echo "  key log lines written by curl: $(grep -c . keys.log)  (first field of each: $(cut -d' ' -f1 keys.log | sort -u | tr '\n' ' '))"
$TS -r tls2.pcap -o "tls.keylog_file:$W/keys.log" -Y 'http2.type==1' -T fields -e http2.header.name -e http2.header.value 2>/dev/null \
  | head -2 | cut -c1-160 | sed 's/^/  decrypted HEADERS: /'
$TS -r tls2.pcap -o "tls.keylog_file:$W/keys.log" -Y 'http2.type==1' -T fields -e http2.header.value 2>/dev/null | grep -q '/index.html' \
  && ok "with the session keys, tshark decrypted the HTTP/2 request and response headers" || bad "decryption failed"

section "6. Retransmissions under 5% loss, counted from the capture and from the kernel"
nsx router tc qdisc change dev rc root netem delay 20ms loss 5%
before=$(nsx server nstat -az TcpRetransSegs | awk '/TcpRetransSegs/ {print $2}')
cap loss.pcap 'tcp port 80' -- nsx client curl -s -o /dev/null -w '  1 MB download: %{time_total} s\n' http://10.8.1.2/1M.bin
after=$(nsx server nstat -az TcpRetransSegs | awk '/TcpRetransSegs/ {print $2}')
nsx router tc qdisc change dev rc root netem delay 20ms
kern=$((after-before))
retr=$($TS -r loss.pcap -Y 'tcp.analysis.retransmission || tcp.analysis.fast_retransmission' 2>/dev/null | grep -c .)
ooo=$($TS -r loss.pcap -Y 'tcp.analysis.out_of_order' 2>/dev/null | grep -c .)
dup=$($TS -r loss.pcap -Y 'tcp.analysis.duplicate_ack' 2>/dev/null | grep -c .)
sack=$($TS -r loss.pcap -Y 'tcp.options.sack_le' 2>/dev/null | grep -c .)
echo "  server kernel counter TcpRetransSegs: +$kern"
echo "  tshark on the client: labelled retransmission $retr, labelled out-of-order $ooo (together $((retr+ooo))), duplicate ACKs $dup, ACKs with SACK blocks $sack"
grep -E 'captured|dropped by kernel' loss.pcap.err | sed 's/^/  tcpdump: /' 
$TS -r loss.pcap -q -z expert,note 2>/dev/null | grep -E 'Retransmission|Duplicate|Previous segment' | sed -E 's/ +/ /g; s/^/  expert: /' | head -5
[ "$kern" -ge 1 ] && [ "$retr" -ge 1 ] && [ "$retr" -lt "$kern" ] \
  && ok "the receiver's capture labelled only $retr of the sender's $kern retransmissions as retransmissions ($ooo more as out-of-order)" \
  || bad "retransmission counts not as expected (kernel $kern, capture $retr)"

section "7. A refused connection and a reset"
cap rst.pcap 'tcp port 81' -- nsx client curl -s -o /dev/null --max-time 2 http://10.8.1.2:81/
tcpdump -nn -r rst.pcap 2>/dev/null | sed -E 's/^[0-9:.]+ //; s/, options \[[^]]*\]//; s/^/  /'
tcpdump -nn -r rst.pcap 2>/dev/null | grep -q 'Flags \[R.\]' \
  && ok "a closed port answers the SYN with RST-ACK ([R.]): 'connection refused'" || bad "no RST seen"

section "8. Capture points: where you capture changes what you see"
cap both_c.pcap 'tcp port 80' -- true
ip netns exec server tcpdump -i eth0 -nn -U -w both_s.pcap 'tcp port 80' 2>/dev/null & sp=$!
cap both_c.pcap 'tcp port 80' -- nsx client curl -s -o /dev/null http://10.8.1.2/
kill -INT $sp; wait $sp 2>/dev/null
c=$($TS -r both_c.pcap -Y 'tcp.flags.syn==1 && tcp.flags.ack==1' -T fields -e tcp.analysis.ack_rtt 2>/dev/null | head -1)
s=$($TS -r both_s.pcap -Y 'tcp.flags.syn==1 && tcp.flags.ack==0' -T fields -e frame.time_epoch 2>/dev/null | head -1)
s2=$($TS -r both_s.pcap -Y 'tcp.flags.syn==1 && tcp.flags.ack==1' -T fields -e frame.time_epoch 2>/dev/null | head -1)
sgap=$(awk -v a="$s" -v b="$s2" 'BEGIN{printf "%.6f", b-a}')
echo "  client capture: SYN -> SYN-ACK = $c s (includes both directions of the path)"
echo "  server capture: SYN -> SYN-ACK = $sgap s (only the server's own processing)"
awk -v a="$c" -v b="$sgap" 'BEGIN{exit !(a>0.035 && b<0.005)}' \
  && ok "the client side sees the network round trip; the server side sees only its own reaction time" \
  || bad "capture-point timing not as expected"

section "9. Long captures: snap length and ring buffers"
ip netns exec client tcpdump -i eth0 -nn -s 0 -U -w full.pcap 'tcp port 80' 2>/dev/null & t1=$!
ip netns exec client tcpdump -i eth0 -nn -s 96 -U -w snap.pcap 'tcp port 80' 2>/dev/null & t2=$!
ip netns exec client tcpdump -i eth0 -nn -Z root -s 0 -C 1 -W 3 -w ring.pcap 'tcp port 80' 2>/dev/null & t3=$!
sleep 1
for i in 1 2 3 4 5; do nsx client curl -s -o /dev/null http://10.8.1.2/1M.bin; done
sleep 0.5; kill -INT $t1 $t2 $t3; wait $t1 $t2 $t3 2>/dev/null
pk=$(tcpdump -nn -r full.pcap 2>/dev/null | grep -c .); pk2=$(tcpdump -nn -r snap.pcap 2>/dev/null | grep -c .)
printf '  5 MB downloaded. Full packets: %s bytes (%s packets). Snap length 96: %s bytes (%s packets)\n' \
  "$(stat -c %s full.pcap)" "$pk" "$(stat -c %s snap.pcap)" "$pk2"
ls -l ring.pcap* | awk '{printf "  ring file %s: %s bytes\n", $NF, $5}'
echo "  server offloads: $(nsx server ethtool -k eth0 2>/dev/null | grep -E '^(tcp-segmentation-offload|generic-segmentation-offload):' | tr '\n' ' ')"
echo "  client $(nsx client ethtool -k eth0 2>/dev/null | grep -E '^generic-receive-offload:')"
nsx server ethtool -K eth0 tso off gso off 2>/dev/null
cap noff.pcap 'tcp port 80' -- nsx client curl -s -o /dev/null http://10.8.1.2/1M.bin
nsx server ethtool -K eth0 tso on gso on 2>/dev/null
cap onoff.pcap 'tcp port 80' -- nsx client curl -s -o /dev/null http://10.8.1.2/1M.bin
for f in onoff noff; do
  printf '  1 MB with server TSO/GSO %-3s: %4s data packets from the server, largest %s bytes\n' "$([ $f = onoff ] && echo on || echo off)" \
    "$(tshark -r $f.pcap -Y 'ip.src==10.8.1.2 && tcp.len>0' 2>/dev/null | grep -c .)" \
    "$(tshark -r $f.pcap -Y 'ip.src==10.8.1.2' -T fields -e tcp.len 2>/dev/null | sort -n | tail -1)"
done
n=$(ls ring.pcap* | wc -l)
[ "$n" = 3 ] && [ "$(stat -c %s snap.pcap)" -lt "$(( $(stat -c %s full.pcap) / 5 ))" ] \
  && ok "snap length 96 kept every header in a fraction of the space; the ring kept only the newest 3 files of about 1 MB" \
  || bad "expected 3 ring files and a much smaller snap capture (got $n files)"

section "Result"
echo "passed: $pass  failed: $fail"
nsx server nginx -c "$W/nginx.conf" -s stop 2>/dev/null
[ "$fail" = 0 ]
