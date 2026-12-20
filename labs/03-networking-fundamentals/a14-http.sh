#!/usr/bin/env bash
# A14 lab: HTTP/1.1, HTTP/2 and HTTP/3. Runs INSIDE a privileged container (see run-a14.sh).
#
#   client 10.6.0.1 ──veth── server 10.6.0.2   (netem: 50 ms each way, so 100 ms round trip)
#
# The server is nginx with HTTP/1.1 and h2c on port 80, and HTTP/1.1, HTTP/2 (TLS) and HTTP/3 (QUIC)
# on port 443. The client is curl 8.14 (OpenSSL 3.5 QUIC + nghttp3; curl calls this backend
# experimental) and nghttp.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
median() { sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }
W=/tmp/lab; mkdir -p "$W" /srv/www/obj /tmp/dl; cd "$W"

section "Setup: network, certificate, content, nginx"
ip netns add client; ip netns add server
ip link add c0 type veth peer name s0
ip link set c0 netns client; ip link set s0 netns server
nsx client ip link set c0 name eth0; nsx server ip link set s0 name eth0
for ns in client server; do nsx "$ns" ip link set lo up; nsx "$ns" ip link set eth0 up; done
nsx client ip addr add 10.6.0.1/24 dev eth0; nsx server ip addr add 10.6.0.2/24 dev eth0
nsx client tc qdisc add dev eth0 root netem delay 50ms
nsx server tc qdisc add dev eth0 root netem delay 50ms

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=Lab CA" \
  -keyout ca.key -out ca.crt 2>/dev/null
openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=web.lab.test" \
  -keyout web.key -out web.csr 2>/dev/null
printf 'subjectAltName=DNS:web.lab.test\nextendedKeyUsage=serverAuth\n' > web.ext
openssl x509 -req -in web.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile web.ext \
  -out web.crt 2>/dev/null
head -c 1024 /dev/urandom > /srv/www/small
for i in $(seq 1 30); do head -c 10240 /dev/urandom > /srv/www/obj/$i; done
for i in $(seq 1 30); do head -c 102400 /dev/urandom > /srv/www/obj/big$i; done

cat > nginx.conf <<'EOF'
user root;
worker_processes 1;
pid /tmp/nginx.pid;
error_log /tmp/nginx-error.log warn;
events { worker_connections 1024; }
http {
  log_format lab '$server_protocol conn=$connection req=$connection_requests $request_uri $status';
  access_log /tmp/access.log lab;
  keepalive_timeout 5s;
  server {
    listen 80;
    listen 443 ssl;
    listen 443 quic reuseport;
    http2 on;
    http3 on;
    server_name web.lab.test;
    ssl_certificate     /tmp/lab/web.crt;
    ssl_certificate_key /tmp/lab/web.key;
    ssl_protocols TLSv1.3;
    root /srv/www;
    add_header Alt-Svc 'h3=":443"; ma=60' always;
  }
}
EOF
nsx server nginx -c "$W/nginx.conf"
sleep 1
nginx -v 2>&1; curl -V | head -1
C="curl -s --cacert $W/ca.crt --resolve web.lab.test:443:10.6.0.2 --resolve web.lab.test:80:10.6.0.2"
U=https://web.lab.test

section "1. Time to first byte on a NEW connection, by protocol (5 runs each, median)"
echo "  round trip 100 ms. connect = TCP (or QUIC) done; appconnect = TLS done; ttfb = first response byte"
declare -A TTFB
for proto in plain-h1 h1 h2 h3; do
  case $proto in
    plain-h1) args="--http1.1 http://web.lab.test/small" ;;
    h1) args="--http1.1 $U/small" ;;
    h2) args="--http2 $U/small" ;;
    h3) args="--http3-only $U/small" ;;
  esac
  : > runs
  for r in 1 2 3 4 5; do
    nsx client $C -o /dev/null -w '%{http_version} %{time_connect} %{time_appconnect} %{time_starttransfer}\n' $args >> runs
  done
  v=$(awk '{print $1}' runs | sort -u | tr '\n' ' ')
  c=$(awk '{print $2}' runs | median); a=$(awk '{print $3}' runs | median); t=$(awk '{print $4}' runs | median)
  TTFB[$proto]=$t
  printf '  %-9s http_version=%-3s connect=%s appconnect=%s ttfb=%s\n' "$proto" "$v" "$c" "$a" "$t"
done
awk -v a="${TTFB[h2]}" -v b="${TTFB[h3]}" 'BEGIN {exit !(a - b > 0.07)}' \
  && ok "HTTP/3 reached the first byte about one round trip sooner than HTTP/2 over TCP+TLS" \
  || bad "expected h3 ttfb about 100 ms below h2 (h2=${TTFB[h2]} h3=${TTFB[h3]})"

section "2. Connection reuse: two requests, one connection"
nsx client $C -w '  %{http_version} num_connects=%{num_connects} ttfb=%{time_starttransfer}\n' \
  -o /dev/null -o /dev/null --http2 $U/small $U/small | tee reuse
[ "$(sed -n 2p reuse | grep -c 'num_connects=0')" = 1 ] \
  && ok "the second request reused the connection (no new TCP or TLS handshake)" \
  || bad "second request did not reuse the connection"

section "3. Thirty 10 KB objects: HTTP/1.1 serial, HTTP/1.1 x6, HTTP/2 and HTTP/3 multiplexed"
fetch30() {  # $1 label, rest: curl args. Connections = sum of curl's per-transfer num_connects.
  local label=$1; shift
  local t0 t1; t0=$(date +%s.%N)
  nsx client $C -o "/tmp/dl/#1" -w '%{num_connects}
' "$@" "$U/obj/[1-30]" > /tmp/nc.$label
  t1=$(date +%s.%N)
  local conns; conns=$(awk '{s+=$1} END {print s}' /tmp/nc.$label)
  printf '  %-26s %5.2f s  new connections=%s  transfers=%s
' "$label"     "$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" "$conns" "$(grep -c . /tmp/nc.$label)"
  echo "$conns" > /tmp/conns.$label
}
fetch30 h1-serial --http1.1
fetch30 h1-parallel6 --http1.1 --parallel --parallel-max 6
fetch30 h2-multiplexed --http2 --parallel --parallel-max 30
fetch30 h3-multiplexed --http3-only --parallel --parallel-max 30
[ "$(cat /tmp/conns.h1-parallel6)" -ge 2 ] && [ "$(cat /tmp/conns.h2-multiplexed)" = 1 ] \
  && ok "HTTP/1.1 needed several connections to work in parallel; HTTP/2 used one" \
  || bad "connection counts not as expected"

section "4. Header compression (HPACK): the same request twice on one HTTP/2 connection"
nsx client nghttp -nv -H ':authority: web.lab.test' https://10.6.0.2/obj/1 https://10.6.0.2/obj/2 > nghttp.out 2>&1
echo "  nginx's SETTINGS frame (its limits for this connection):"
awk '/recv SETTINGS frame/ && !/flags=0x01/ {f=1; next}
     f && /niv=/ {next}
     f && /\[SETTINGS_/ {print "   " $0; next}
     {f=0}
     /recv WINDOW_UPDATE frame.*stream_id=0>/ {w=1; next}
     w && /window_size_increment/ {print "   connection window raised by" $0; w=0}' nghttp.out
grep -E 'send HEADERS frame' nghttp.out | tee hpack
h1len=$(sed -n 1p hpack | grep -o 'length=[0-9]*' | cut -d= -f2)
h2len=$(sed -n 2p hpack | grep -o 'length=[0-9]*' | cut -d= -f2)
[ -n "$h1len" ] && [ -n "$h2len" ] && [ "$h2len" -lt "$h1len" ] \
  && ok "the second request's header block was ${h2len} bytes against ${h1len}: repeated headers are table references" \
  || bad "expected a smaller second header block (got '$h1len' then '$h2len')"

section "5. Discovering HTTP/3: the Alt-Svc header"
nsx client $C -D - -o /dev/null --http2 $U/small | grep -i '^alt-svc' | tr -d '\r'
rm -f /tmp/altsvc.txt
for n in 1 2; do
  nsx client $C --alt-svc /tmp/altsvc.txt -o /dev/null -w "  request $n: http_version=%{http_version}\n" $U/small
done | tee altsvc
grep -q 'request 1: http_version=2' altsvc && grep -q 'request 2: http_version=3' altsvc \
  && ok "first request over HTTP/2 learned Alt-Svc; the next one went straight to HTTP/3" \
  || bad "Alt-Svc upgrade not observed"

section "6. h2c: HTTP/2 without TLS needs prior knowledge"
nsx client $C -o /dev/null -w '  --http2 (Upgrade: h2c offered):   http_version=%{http_version}\n' --http2 http://web.lab.test/small | tee h2c
nsx client $C -o /dev/null -w '  --http2-prior-knowledge:          http_version=%{http_version}\n' --http2-prior-knowledge http://web.lab.test/small | tee -a h2c
grep -q 'offered.*=1.1' h2c && grep -q 'prior-knowledge.*=2' h2c \
  && ok "nginx ignored the Upgrade header (stayed on HTTP/1.1) but accepted h2c with prior knowledge" \
  || bad "h2c behaviour not as expected"

section "7. Idle timeout: the server closes a kept-alive connection the client still holds"
echo "  nginx keepalive_timeout 5s. A client sends a request, waits 6 s, reuses the same connection."
nsx client python3 - <<'EOF' | tee idle
import http.client, time
c = http.client.HTTPConnection("10.6.0.2", 80)
c.request("GET", "/small", headers={"Host": "web.lab.test"}); r = c.getresponse(); r.read()
print("  first request:", r.status, r.version)
time.sleep(6)
try:
    c.request("GET", "/small", headers={"Host": "web.lab.test"}); r = c.getresponse(); r.read()
    print("  second request after 6 s:", r.status)
except Exception as e:
    print("  second request after 6 s:", type(e).__name__, e)
EOF
grep -qE 'RemoteDisconnected|ConnectionReset|BrokenPipe' idle \
  && ok "reusing a connection the server had closed failed; the client must retry on a new one" \
  || bad "expected an error on the stale connection"

section "8. Many objects under packet loss: 30 x 100 KB, with and without 2% loss each way"
big30() {  # $1 label, rest: curl args. Prints completion time of the whole set and new connections.
  local label=$1; shift
  nsx client $C "$@" -o "/tmp/dl/#1" -w '%{time_total} %{num_connects}\n' "$U/obj/big[1-30]" > t.out
  printf '  %-30s all done %6.2f s  median object %6.2f s  new connections=%s\n' "$label" \
    "$(awk '{print $1}' t.out | sort -n | tail -1)" "$(awk '{print $1}' t.out | median)" "$(awk '{s+=$2} END {print s}' t.out)"
}
echo "  no loss:"
big30 "h1.1 x6 connections" --http1.1 --parallel --parallel-max 6
big30 "h2 one connection" --http2 --parallel --parallel-max 30
big30 "h3 one connection" --http3-only --parallel --parallel-max 30
nsx client tc qdisc change dev eth0 root netem delay 50ms loss 2%
nsx server tc qdisc change dev eth0 root netem delay 50ms loss 2%
for run in 1 2 3; do
  echo "  2% loss each way, run $run:"
  big30 "h1.1 x6 connections" --http1.1 --parallel --parallel-max 6
  big30 "h2 one connection" --http2 --parallel --parallel-max 30
  big30 "h3 one connection" --http3-only --parallel --parallel-max 30
done
nsx client tc qdisc change dev eth0 root netem delay 50ms
nsx server tc qdisc change dev eth0 root netem delay 50ms
echo "  (recorded, not a pass/fail check: loss is random. Read it as transport behaviour under loss, not"
echo "   as pure head-of-line blocking: nginx's QUIC congestion control is not Linux TCP's CUBIC)"

section "Result"
echo "passed: $pass  failed: $fail"
nsx server nginx -c "$W/nginx.conf" -s stop 2>/dev/null
[ "$fail" = 0 ]
