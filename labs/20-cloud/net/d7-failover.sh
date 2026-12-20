#!/usr/bin/env bash
# D7 lab, section 2 (inside the edge image, run by run-d7.sh): DNS failover end to end, as an analogue of Route 53
# failover routing. BIND (127.0.0.1) is authoritative for lab.test and accepts dynamic updates; a health checker
# probes the primary endpoint every INTERVAL seconds and, after THRESHOLD consecutive failures, replaces the answer for
# www.lab.test with the secondary's address; Unbound (127.0.0.2) caches answers for their TTL, as resolvers between
# clients and Route 53 do. A client asks Unbound every 0.2 s. The primary is stopped at t0; the script reports when the
# checker switched the record and when the client first saw the secondary.
# usage: d7-failover.sh INTERVAL THRESHOLD TTL [INTERVAL THRESHOLD TTL ...]
set -u
mkdir -p /tmp/auth /tmp/res
ip addr add 127.0.0.2/8 dev lo 2>/dev/null; ip addr add 127.0.0.11/8 dev lo 2>/dev/null; ip addr add 127.0.0.12/8 dev lo 2>/dev/null
cat > /tmp/auth/named.conf <<'EOF'
options { directory "/tmp/auth"; listen-on { 127.0.0.1; }; listen-on-v6 { none; }; recursion no;
          pid-file "/tmp/auth/named.pid"; dnssec-validation no; };
zone "lab.test" { type primary; file "/tmp/auth/lab.test.zone"; allow-update { 127.0.0.1; }; };
EOF
cat > /tmp/res/unbound.conf <<'EOF'
server:
  interface: 127.0.0.2
  access-control: 127.0.0.0/8 allow
  do-not-query-localhost: no
  do-ip6: no
  username: ""
  chroot: ""
  pidfile: "/tmp/res/unbound.pid"
  prefetch: no
  serve-expired: no
  cache-min-ttl: 0
  local-zone: "test." nodefault     # Unbound answers NXDOMAIN for the reserved .test domain otherwise
stub-zone:
  name: "lab.test"
  stub-addr: 127.0.0.1
EOF
python3 -m http.server 8080 --bind 127.0.0.12 >/dev/null 2>&1 &         # the secondary endpoint, always up
echo "BIND $(named -v | awk '{print $2}'), Unbound $(unbound -V 2>/dev/null | awk 'NR==1{print $2}')"

run() {
  local I=$1 N=$2 T=$3
  pkill -f "unbound -c" ; pkill -x named; sleep 0.3
  cat > /tmp/auth/lab.test.zone <<EOF
\$TTL $T
@   IN SOA ns1.lab.test. admin.lab.test. ( 1 3600 600 86400 5 )
@   IN NS  ns1.lab.test.
ns1 IN A   127.0.0.1
www IN A   127.0.0.11
EOF
  rm -f /tmp/auth/lab.test.zone.jnl
  named -c /tmp/auth/named.conf -u root
  unbound -c /tmp/res/unbound.conf
  python3 -m http.server 8080 --bind 127.0.0.11 >/dev/null 2>&1 & local prim=$!
  local ready=no
  for i in $(seq 1 50); do [ "$(dig @127.0.0.2 www.lab.test +short 2>/dev/null)" = 127.0.0.11 ] && curl -s -m 1 -o /dev/null http://127.0.0.11:8080/ && { ready=yes; break; }; sleep 0.1; done
  [ $ready = yes ] || { echo "RESULT interval=$I threshold=$N ttl=$T notready"; kill $prim; return; }
  python3 - "$I" "$N" "$T" > /tmp/checker.log 2>&1 <<'EOF' &
import subprocess, sys, time, urllib.request
I, N, T = float(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
fails = 0
while True:
    try:
        urllib.request.urlopen("http://127.0.0.11:8080/", timeout=0.5); fails = 0
    except Exception:
        fails += 1
        if fails >= N:
            u = "server 127.0.0.1\nzone lab.test\nupdate delete www.lab.test. A\nupdate add www.lab.test. %s A 127.0.0.12\nsend\n" % T
            subprocess.run(["nsupdate"], input=u.encode(), check=True)
            print("switched %.3f" % time.time(), flush=True)
            break
    time.sleep(I)
EOF
  local chk=$!
  sleep $((T + 2))                                   # the client has been asking all along: the cache is warm
  : > /tmp/client.log
  ( while true; do echo "$(date +%s.%N) $(dig @127.0.0.2 www.lab.test +short 2>/dev/null)" >> /tmp/client.log; sleep 0.2; done ) & local cl=$!
  sleep 1
  local t0; t0=$(date +%s.%N); kill $prim
  for i in $(seq 1 $(( (I * N + T + 10) * 5 ))); do grep -q "127.0.0.12" /tmp/client.log && break; sleep 0.2; done
  kill $cl $chk 2>/dev/null; wait $cl $chk 2>/dev/null
  local ts tc
  ts=$(awk '/switched/{print $2}' /tmp/checker.log)
  tc=$(awk '$2 == "127.0.0.12" {print $1; exit}' /tmp/client.log)
  python3 -c "import sys; t0, ts, tc = map(float, sys.argv[1:4]); print('RESULT interval=%s threshold=%s ttl=%s detect=%.1f client=%.1f cache=%.1f' % (sys.argv[4], sys.argv[5], sys.argv[6], ts - t0, tc - t0, tc - ts))" "$t0" "${ts:-0}" "${tc:-0}" "$I" "$N" "$T"
}
while [ $# -ge 3 ]; do run "$1" "$2" "$3"; shift 3; done
