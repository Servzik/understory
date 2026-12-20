#!/usr/bin/env bash
# A15 lab: load balancing and proxies. Runs INSIDE a privileged container (see run-a15.sh).
#
#   client 10.7.0.1 ──veth── lb 10.7.0.2 | 10.7.1.1 ──bridge── b1 10.7.1.11, b2 10.7.1.12, b3 10.7.1.13
#
# lb runs HAProxy (one frontend port per experiment) and nginx (passive failure and retries).
# Backends run lb_backend.py; the client runs curl and loadgen.py.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
api() { echo "$*" | nsx lb socat stdio unix-connect:/tmp/haproxy.sock; }
status_of() { api "show stat" | awk -F, -v p="$1" -v s="$2" '$1==p && $2==s {print $18}'; }
W=/tmp/lab; mkdir -p "$W"; cd "$W"

section "Setup: network, backends, HAProxy, nginx"
for ns in client lb b1 b2 b3; do ip netns add $ns; done
ip link add c0 type veth peer name l0
ip link set c0 netns client; ip link set l0 netns lb
nsx client ip link set c0 name eth0; nsx lb ip link set l0 name eth0
nsx client ip addr add 10.7.0.1/24 dev eth0; nsx lb ip addr add 10.7.0.2/24 dev eth0
ip link add br-be type bridge; ip link set br-be up
ip link add lbb type veth peer name lbb-br
ip link set lbb netns lb; ip link set lbb-br master br-be; ip link set lbb-br up
nsx lb ip link set lbb name eth1; nsx lb ip addr add 10.7.1.1/24 dev eth1
i=11
for b in b1 b2 b3; do
  ip link add $b-e type veth peer name $b-br
  ip link set $b-e netns $b; ip link set $b-br master br-be; ip link set $b-br up
  nsx $b ip link set $b-e name eth0; nsx $b ip addr add 10.7.1.$i/24 dev eth0
  i=$((i+1))
done
for ns in client lb b1 b2 b3; do nsx $ns ip link set lo up; done
for ns in client b1 b2 b3; do nsx $ns ip link set eth0 up; done
nsx lb ip link set eth0 up; nsx lb ip link set eth1 up

declare -A PID
start() {  # start <ns> <port> [args...]  (records the PID as PID[ns:port])
  local ns=$1 port=$2; shift 2
  ip netns exec "$ns" python3 /lab/lb_backend.py "$ns" "$port" "$@" >> "$W/$ns-$port.log" 2>&1 &   # ip execs python: same PID
  PID[$ns:$port]=$!
}
for b in b1 b2 b3; do
  start $b 8080                                         # normal
  start $b 9080 --proxy-protocol                        # expects a PROXY protocol line
done
start b1 8082; start b2 8082; start b3 8082 --delay 0.3 # b3 is slow on 8082
start b1 8083; start b2 8083 --drop-after-request        # b2 drops requests on 8083
sleep 1

cat > haproxy.cfg <<'EOF'
global
  stats socket /tmp/haproxy.sock mode 600 level admin
  pidfile /tmp/haproxy.pid
defaults
  mode http
  timeout connect 2s
  timeout client 30s
  timeout server 30s
frontend rr
  bind 10.7.0.2:80
  option forwardfor
  default_backend be_rr
backend be_rr
  balance roundrobin
  option httpchk GET /health
  server s1 10.7.1.11:8080 check inter 1s fall 2 rise 2
  server s2 10.7.1.12:8080 check inter 1s fall 2 rise 2
  server s3 10.7.1.13:8080 check inter 1s fall 2 rise 2
frontend redisp
  bind 10.7.0.2:88
  option forwardfor
  default_backend be_redisp
backend be_redisp
  balance roundrobin
  option redispatch
  option httpchk GET /health
  server s1 10.7.1.11:8080 check inter 1s fall 2 rise 2
  server s2 10.7.1.12:8080 check inter 1s fall 2 rise 2
  server s3 10.7.1.13:8080 check inter 1s fall 2 rise 2
frontend slow_rr
  bind 10.7.0.2:81
  option forwardfor
  default_backend be_slow_rr
backend be_slow_rr
  balance roundrobin
  server s1 10.7.1.11:8082
  server s2 10.7.1.12:8082
  server s3 10.7.1.13:8082
frontend slow_lc
  bind 10.7.0.2:82
  option forwardfor
  default_backend be_slow_lc
backend be_slow_lc
  balance leastconn
  server s1 10.7.1.11:8082
  server s2 10.7.1.12:8082
  server s3 10.7.1.13:8082
frontend slow_p2c
  bind 10.7.0.2:83
  option forwardfor
  default_backend be_slow_p2c
backend be_slow_p2c
  balance random(2)
  server s1 10.7.1.11:8082
  server s2 10.7.1.12:8082
  server s3 10.7.1.13:8082
frontend hash_cons
  bind 10.7.0.2:84
  option forwardfor
  default_backend be_hash_cons
backend be_hash_cons
  balance uri
  hash-type consistent
  server s1 10.7.1.11:8080
  server s2 10.7.1.12:8080
  server s3 10.7.1.13:8080
frontend hash_map
  bind 10.7.0.2:85
  option forwardfor
  default_backend be_hash_map
backend be_hash_map
  balance uri
  hash-type map-based
  server s1 10.7.1.11:8080
  server s2 10.7.1.12:8080
  server s3 10.7.1.13:8080
frontend l4
  mode tcp
  bind 10.7.0.2:86
  default_backend be_l4
backend be_l4
  mode tcp
  balance roundrobin
  server s1 10.7.1.11:8080
  server s2 10.7.1.12:8080
  server s3 10.7.1.13:8080
frontend l4_proxy
  mode tcp
  bind 10.7.0.2:87
  default_backend be_l4_proxy
backend be_l4_proxy
  mode tcp
  server s1 10.7.1.11:9080 send-proxy
EOF
nsx lb haproxy -c -f haproxy.cfg > hacheck.txt 2>&1 || cat hacheck.txt
nsx lb haproxy -D -f "$W/haproxy.cfg" 2>/dev/null
cat > nginx.conf <<'EOF'
user root;
worker_processes 1;
pid /tmp/nginx.pid;
error_log /tmp/nginx-error.log error;
events { worker_connections 256; }
http {
  access_log off;
  upstream app {                      # defaults: max_fails=1 fail_timeout=10s
    server 10.7.1.11:8083;
    server 10.7.1.12:8083;
  }
  upstream app_nomark {               # passive marking off, so b2 keeps being chosen
    server 10.7.1.11:8083 max_fails=0;
    server 10.7.1.12:8083 max_fails=0;
  }
  server {
    listen 10.7.0.2:90;
    location / { proxy_pass http://app; proxy_http_version 1.1; proxy_set_header Connection ""; }
  }
  server {
    listen 10.7.0.2:91;
    location / { proxy_pass http://app_nomark; proxy_http_version 1.1; proxy_set_header Connection ""; }
  }
}
EOF
nsx lb nginx -c "$W/nginx.conf"
sleep 3
haproxy -v | head -1; nginx -v 2>&1

section "1. Round robin, and what the backend sees as the client address"
for n in 1 2 3 4 5 6; do
  nsx client curl -s -D hdr -o body http://10.7.0.2/
  printf '  %s  peer=%s  x-forwarded-for=%s\n' "$(cat body)" "$(grep -i '^x-seen-peer' hdr | cut -d' ' -f2 | tr -d '\r')" \
    "$(grep -i '^x-seen-xff' hdr | cut -d' ' -f2 | tr -d '\r')"
done | tee rr
[ "$(awk '{print $1}' rr | tr '\n' ' ')" = "b1 b2 b3 b1 b2 b3 " ] && ok "requests rotated b1, b2, b3" || bad "rotation not as expected"
grep -q 'peer=10.7.1.1 .*x-forwarded-for=10.7.0.1' rr \
  && ok "the backend's TCP peer is the balancer; the real client is only in X-Forwarded-For" \
  || bad "expected peer 10.7.1.1 and X-Forwarded-For 10.7.0.1"

section "2. One slow backend (b3 adds 300 ms): round robin vs least connections vs two random choices"
echo "  600 requests, 20 concurrent, a new connection per request"
for p in 81:roundrobin 82:leastconn 83:random-2; do
  printf '  %-11s' "${p#*:}"; nsx client python3 /lab/loadgen.py http://10.7.0.2:${p%%:*}/ 600 20 | tee "lg.${p#*:}"
done
b3rr=$(grep -o 'b3=[0-9]*' lg.roundrobin | cut -d= -f2); b3lc=$(grep -o 'b3=[0-9]*' lg.leastconn | cut -d= -f2)
[ "${b3lc:-999}" -lt "${b3rr:-0}" ] \
  && ok "least connections sent the slow backend $b3lc requests instead of $b3rr" \
  || bad "expected leastconn to send fewer requests to b3 (rr=$b3rr lc=$b3lc)"

section "3. Active health checks: a backend dies (check every 1 s, 2 failures to mark DOWN)"
echo "  Independent probes every 50 ms to :80 (default retries 3, no redispatch) and :88 (option redispatch)."
: > probe
for n in $(seq 1 90); do
  for port in 80 88; do
    ( printf '%s %s %s\n' "$(date +%s.%N)" $port \
        "$(nsx client curl -s -o /dev/null -w '%{http_code} %{time_total}' --max-time 8 http://10.7.0.2:$port/)" >> probe ) &
  done
  sleep 0.05
  [ $n = 30 ] && { date +%s.%N > kill_t; kill "${PID[b2:8080]}"; }
done &
probe_loop=$!
sleep 1.4
down_t=""; down_r=""
for n in $(seq 1 100); do
  [ -z "$down_t" ] && [ "$(status_of be_rr s2)" = DOWN ] && down_t=$(date +%s.%N)
  [ -z "$down_r" ] && [ "$(status_of be_redisp s2)" = DOWN ] && down_r=$(date +%s.%N)
  [ -n "$down_t" ] && [ -n "$down_r" ] && break
  sleep 0.1
done
wait $probe_loop; sleep 8.5     # let the last probes finish (they run detached from the loop)
kill_t=$(cat kill_t)
for port in 80 88; do
  [ $port = 80 ] && d=$down_t || d=$down_r
  printf '  :%s  b2 killed; HAProxy marked it DOWN after %.1f s
' $port "$(awk -v a="$kill_t" -v b="$d" 'BEGIN{print b-a}')"
  awk -v p=$port -v k="$kill_t" -v d="$d" '$2==p { if ($1<k) w="1 before kill"; else if ($1<d) w="2 kill->DOWN"; else w="3 after DOWN";
       n[w]++; if ($3!="200") { e[w]++; if (index(c[w], $3)==0) c[w]=c[w] " " $3 } if ($4>m[w]) m[w]=$4 }
       END { for (w in n) printf "%s|      %-14s requests %3d  non-200 %2d%s  slowest %.3f s\n", substr(w,1,1), substr(w,3), n[w], e[w]+0, (c[w]==""?"":" (codes" c[w] ")"), m[w] }' probe | sort | cut -d'|' -f2
done | tee hc
win80=$(awk '$2==80 && $1>=k && $1<d' k="$kill_t" d="$down_t" probe)
slow80=$(echo "$win80" | awk '$4>0.9 || $3!="200"' | grep -c .)
bad88=$(awk '$2==88 && $3!="200"' probe | grep -c .)
[ -n "$down_t" ] && [ "$slow80" -ge 1 ] && [ "$bad88" = 0 ]   && ok "without redispatch, requests in the detection window hit the dead server ($slow80 slow or failed); with redispatch all succeeded"   || bad "health-check window not as expected (down_t='$down_t', slow80=$slow80, bad88=$bad88)"
start b2 8080; up_t0=$(date +%s.%N)
for n in $(seq 1 100); do [ "$(status_of be_rr s2)" = UP ] && break; sleep 0.1; done
printf '  b2 restarted; back UP after %.1f s (rise 2)\n' "$(awk -v a="$up_t0" -v b="$(date +%s.%N)" 'BEGIN{print b-a}')"

section "4. Passive failure and retries (nginx): b2 drops every request after reading it"
echo "  a) default upstream (max_fails=1, fail_timeout=10s), 10 GETs:"
codes=$(for n in $(seq 1 10); do nsx client curl -s -o /dev/null -w '%{http_code} ' http://10.7.0.2:90/; done)
echo "     status codes: $codes"
echo "     requests that reached b2: $(grep -c 'GET' "$W/b2-8083.log")"
echo "  b) passive marking off (max_fails=0), 10 GETs then 10 POSTs:"
: > "$W/b2-8083.log"
for m in GET POST; do
  if [ $m = GET ]; then codes=$(for n in $(seq 1 10); do nsx client curl -s -o /dev/null -w '%{http_code} ' http://10.7.0.2:91/; done)
  else codes=$(for n in $(seq 1 10); do nsx client curl -s -o /dev/null -w '%{http_code} ' --data-binary x http://10.7.0.2:91/; done); fi
  echo "     $m x10: $codes" | tee -a retry
done
echo "     requests that reached b2: $(grep -c . "$W/b2-8083.log")"
grep -o 'upstream prematurely closed connection while reading response header' /tmp/nginx-error.log | sort | uniq -c | sed 's/^ */     nginx error log: /'
[ "$(echo "$codes" | tr ' ' '\n' | grep -c 502)" -ge 1 ] && grep -q 'GET x10: \(200 \)\{10\}' retry \
  && ok "nginx retried failed GETs on the other server, but answered 502 for POSTs it had already sent" \
  || bad "retry behaviour not as expected"

section "5. Draining a server through the HAProxy runtime API"
api "set server be_rr/s1 state drain" >/dev/null
echo "  s1 status: $(status_of be_rr s1)"
d=$(for n in $(seq 1 12); do nsx client curl -s http://10.7.0.2/; done | sort | uniq -c | tr -s ' ' | tr '\n' ' ')
echo "  12 new requests while s1 drains: $d"
api "set server be_rr/s1 state ready" >/dev/null
echo "$d" | grep -q b1 && bad "drained server still received new requests" \
  || ok "a draining server received no new requests"

section "6. Hashing: which keys move when one of three servers is removed"
map_keys() {  # $1 port -> prints "key backend"
  for k in $(seq 1 300); do printf '%s %s\n' $k "$(nsx client curl -s http://10.7.0.2:$1/k/$k)"; done
}
for kind in cons:84 map:85; do
  map_keys ${kind#*:} > before.${kind%%:*}
done
api "set server be_hash_cons/s3 state maint" >/dev/null; api "set server be_hash_map/s3 state maint" >/dev/null
for kind in cons:84 map:85; do
  map_keys ${kind#*:} > after.${kind%%:*}
  moved=$(paste before.${kind%%:*} after.${kind%%:*} | awk '$2!="b3" && $2!=$4' | wc -l)
  onb3=$(awk '$2=="b3"' before.${kind%%:*} | wc -l)
  printf '  %-12s keys on b3 before: %3s   other keys that moved anyway: %3s of %s\n' \
    "${kind%%:*}" "$onb3" "$moved" "$((300-onb3))" | tee -a hashres
done
cmoved=$(awk '/^  cons/ {print $(NF-2)}' hashres); mmoved=$(awk '/^  map/ {print $(NF-2)}' hashres)
[ "$cmoved" = 0 ] && [ "$mmoved" -gt 50 ] \
  && ok "consistent hashing moved only the removed server's keys; map-based hashing reshuffled $mmoved others" \
  || bad "hash results not as expected (consistent moved $cmoved, map-based $mmoved)"

section "7. Layer 4 vs layer 7 with one kept-alive client connection"
printf '  layer 4 (mode tcp): '; nsx client python3 /lab/loadgen.py http://10.7.0.2:86/ 60 1 --keepalive | tee l4
printf '  layer 7 (mode http):'; nsx client python3 /lab/loadgen.py http://10.7.0.2:80/ 60 1 --keepalive | tee l7
[ "$(grep -o 'b[123]=' l4 | wc -l)" = 1 ] && [ "$(grep -o 'b[123]=' l7 | wc -l)" = 3 ] \
  && ok "layer 4 pinned the connection to one backend; layer 7 balanced each request" \
  || bad "expected 1 backend at layer 4 and 3 at layer 7"

section "8. PROXY protocol: passing the client address through a layer-4 balancer"
nsx client curl -s -D hdr -o /dev/null http://10.7.0.2:87/
pl=$(grep -i '^x-seen-proxy' hdr | cut -d' ' -f2- | tr -d '\r'); echo "  backend received first line: $pl"
echo "$pl" | grep -q '^PROXY TCP4 10.7.0.1 10.7.0.2 [0-9]* 87$' \
  && ok "the backend learned the client 10.7.0.1 from the PROXY header, not from the TCP peer" \
  || bad "PROXY line not as expected"

section "Result"
echo "passed: $pass  failed: $fail"
nsx lb kill "$(cat /tmp/haproxy.pid)" 2>/dev/null; nsx lb nginx -c "$W/nginx.conf" -s stop 2>/dev/null
for p in "${PID[@]}"; do kill "$p" 2>/dev/null; done
[ "$fail" = 0 ]
