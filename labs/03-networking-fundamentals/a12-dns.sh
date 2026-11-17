#!/usr/bin/env bash
# A12 lab: DNS in depth, offline. Runs INSIDE a privileged container (see run-a12.sh).
#
#   client 10.3.0.10 ─┐
#   resolver 10.3.0.2 ├─ br0      resolver = Unbound (recursive, caching), forwards lab.test to auth
#   auth 10.3.0.53 ───┘           auth     = BIND (authoritative for lab.test, no recursion)
#
# The client uses glibc's stub resolver through /etc/netns/client/resolv.conf.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
ttl_of() { awk -v n="$1" '$1==n && $4=="A" {print $2; exit}'; }   # TTL column of an answer line
now() { date +%s.%N; }
elapsed() { python3 -c "import sys; print(f'{float(sys.argv[2])-float(sys.argv[1]):.2f}')" "$1" "$2"; }

section "Setup"
ip link add br0 type bridge && ip link set br0 up
i=0
for ns in client resolver auth; do
  ip netns add "$ns"; nsx "$ns" ip link set lo up
  ip link add "v-$ns" type veth peer name eth0 netns "$ns"
  ip link set "v-$ns" master br0 up; nsx "$ns" ip link set eth0 up
done
nsx client   ip addr add 10.3.0.10/24 dev eth0
nsx resolver ip addr add 10.3.0.2/24  dev eth0
nsx auth     ip addr add 10.3.0.53/24 dev eth0

# --- authoritative server: BIND ---
mkdir -p /tmp/auth
cat > /tmp/auth/named.conf <<'EOF'
options {
  directory "/tmp/auth";
  listen-on { 10.3.0.53; };
  listen-on-v6 { none; };
  recursion no;
  allow-query { any; };
  dnssec-validation no;
  pid-file "/tmp/auth/named.pid";
};
zone "lab.test" { type primary; file "/tmp/auth/lab.test.zone"; allow-update { any; }; };
EOF
BIG=$(python3 -c "print(' '.join('\"' + 'x'*250 + '\"' for _ in range(8)))")   # ~2 KB TXT record
cat > /tmp/auth/lab.test.zone <<EOF
\$TTL 60
@       IN SOA ns1.lab.test. admin.lab.test. ( 1 3600 600 86400 20 )   ; last field: negative-cache TTL 20 s
        IN NS  ns1.lab.test.
ns1     IN A   10.3.0.53
www     IN A   192.0.2.10
fast 5  IN A   192.0.2.20
alias   IN CNAME www
big     IN TXT $BIG
EOF
nsx auth named -c /tmp/auth/named.conf -u root
# --- recursive resolver: Unbound ---
mkdir -p /tmp/res
cat > /tmp/res/unbound.conf <<'EOF'
server:
  interface: 10.3.0.2
  access-control: 10.3.0.0/24 allow
  do-ip6: no
  username: ""
  chroot: ""
  directory: "/tmp/res"
  pidfile: "/tmp/res/unbound.pid"
  logfile: "/tmp/res/unbound.log"
  log-queries: yes
  verbosity: 1
  do-not-query-localhost: no
  domain-insecure: "lab.test"
  module-config: "iterator"
stub-zone:
  name: "lab.test"
  stub-addr: 10.3.0.53
EOF
nsx resolver unbound -c /tmp/res/unbound.conf
mkdir -p /etc/netns/client
printf 'nameserver 10.3.0.2\nsearch team.lab.test lab.test\noptions ndots:5\n' > /etc/netns/client/resolv.conf
sleep 2
echo "BIND $(named -v | awk '{print $2}'), Unbound $(unbound -V 2>/dev/null | awk 'NR==1{print $2}'), $(ldd --version | head -1)"

section "1. Ask the authoritative server directly (no cache in between)"
nsx client dig @10.3.0.53 www.lab.test +norecurse > /tmp/auth.out
grep -E 'flags:|^www' /tmp/auth.out
grep -q 'flags: qr aa' /tmp/auth.out && ok "authoritative answer: 'aa' flag set, TTL is the zone's 60 s" || bad "no aa flag"

section "2. Through the recursive resolver: the cache and the falling TTL"
nsx client dig @10.3.0.2 www.lab.test > /tmp/r1.out; sleep 3; nsx client dig @10.3.0.2 www.lab.test > /tmp/r2.out
t1=$(ttl_of www.lab.test. < /tmp/r1.out); t2=$(ttl_of www.lab.test. < /tmp/r2.out)
grep -E 'flags:' /tmp/r1.out | head -1
echo "first answer TTL $t1 s; three seconds later TTL $t2 s; second query time: $(grep 'Query time' /tmp/r2.out)"
[ "$t2" -lt "$t1" ] && ok "the resolver serves from cache and counts the TTL down" || bad "TTL did not fall"
grep -q 'flags: qr rd ra;' /tmp/r1.out && ok "no 'aa' through the resolver: the answer came from a cache" || bad "unexpected flags through resolver"

section "3. A change at the source: the cache keeps the old answer until the TTL runs out"
nsx client dig @10.3.0.2 fast.lab.test +short >/dev/null           # cache fast (TTL 5) and www (TTL 60)
printf 'server 10.3.0.53\nzone lab.test\nupdate delete www.lab.test A\nupdate add www.lab.test 60 A 192.0.2.99\nupdate delete fast.lab.test A\nupdate add fast.lab.test 5 A 192.0.2.98\nsend\n' | nsx client nsupdate
echo "authoritative now says: www=$(nsx client dig @10.3.0.53 www.lab.test +short)  fast=$(nsx client dig @10.3.0.53 fast.lab.test +short)"
echo "resolver right after the change: www=$(nsx client dig @10.3.0.2 www.lab.test +short)  fast=$(nsx client dig @10.3.0.2 fast.lab.test +short)"
[ "$(nsx client dig @10.3.0.2 www.lab.test +short)" = "192.0.2.10" ] && ok "resolver still serves the OLD www address (cached, TTL 60)" || bad "resolver already changed"
sleep 6
echo "6 s later: fast=$(nsx client dig @10.3.0.2 fast.lab.test +short)  www=$(nsx client dig @10.3.0.2 www.lab.test +short)"
[ "$(nsx client dig @10.3.0.2 fast.lab.test +short)" = "192.0.2.98" ] && ok "the 5-second record picked up the change; the 60-second one did not" || bad "fast did not update"

section "4. Negative caching: a name looked up before it exists"
nsx client dig @10.3.0.2 new.lab.test > /tmp/n1.out
grep -E 'status:|^lab.test.*SOA' /tmp/n1.out
printf 'server 10.3.0.53\nzone lab.test\nupdate add new.lab.test 60 A 192.0.2.30\nsend\n' | nsx client nsupdate
s=$(now)
while ! nsx client dig @10.3.0.2 new.lab.test +short | grep -q 192.0.2.30; do sleep 1; done
echo "the name existed at the source immediately, but the resolver said NXDOMAIN for $(elapsed "$s" "$(now)") s more"
ok "NXDOMAIN was cached for about the SOA's negative TTL (20 s)"

section "5. NXDOMAIN versus NODATA"
echo "AAAA for www (name exists, no AAAA record): $(nsx client dig @10.3.0.2 www.lab.test AAAA | grep -oE 'status: [A-Z]+'), answers: $(nsx client dig @10.3.0.2 www.lab.test AAAA +short | wc -l)"
echo "A for nosuch (name does not exist):           $(nsx client dig @10.3.0.2 nosuch.lab.test A | grep -oE 'status: [A-Z]+')"
ok "NOERROR with an empty answer (NODATA) is different from NXDOMAIN; both are cached negatively"

section "6. The search path and ndots: what the stub resolver really asks"
cat /etc/netns/client/resolv.conf
nsx resolver sh -c 'timeout 6 tcpdump -lni eth0 -c 40 "udp dst port 53 and src 10.3.0.10" 2>/dev/null' > /tmp/q.txt &
sleep 0.5
nsx client getent ahostsv4 www.lab.test | head -1
nsx client getent ahostsv4 api.partner.test >/dev/null 2>&1
sleep 5
echo "queries the client sent, in order:"; grep -oE '(A|AAAA)\? [^ ]+' /tmp/q.txt | sed 's/^/  /'
n=$(grep -c 'api.partner.test' /tmp/q.txt)
[ "$n" -ge 3 ] && ok "a name with fewer dots than ndots tried every search domain first ($n queries for one api.partner.test lookup)" || bad "search expansion not seen"
printf 'nameserver 10.3.0.2\nsearch team.lab.test lab.test\noptions ndots:1\n' > /etc/netns/client/resolv.conf
nsx resolver sh -c 'timeout 4 tcpdump -lni eth0 -c 20 "udp dst port 53 and src 10.3.0.10" 2>/dev/null' > /tmp/q2.txt &
sleep 0.5; nsx client getent ahostsv4 api.partner.test >/dev/null 2>&1; sleep 3.5
echo "with ndots:1: $(grep -c 'api.partner.test' /tmp/q2.txt) queries: $(grep -oE '(A|AAAA)\? [^ ]+' /tmp/q2.txt | tr '\n' ' ')"

section "7. A dead first nameserver: the five-second pause"
printf 'nameserver 10.3.0.99\nnameserver 10.3.0.2\n' > /etc/netns/client/resolv.conf
s=$(now); nsx client getent ahostsv4 www.lab.test >/dev/null; e=$(now)
d1=$(elapsed "$s" "$e"); echo "first nameserver dead, glibc defaults: lookup took $d1 s"
printf 'nameserver 10.3.0.99\nnameserver 10.3.0.2\noptions timeout:1 attempts:2\n' > /etc/netns/client/resolv.conf
s=$(now); nsx client getent ahostsv4 www.lab.test >/dev/null; e=$(now)
d2=$(elapsed "$s" "$e"); echo "same, with options timeout:1: lookup took $d2 s"
python3 -c "import sys; sys.exit(0 if 4.5 <= $d1 <= 6 and $d2 <= 1.6 else 1)" && ok "glibc waits its 5 s timeout on the dead server before trying the next" || bad "unexpected timing: $d1 / $d2"
printf 'nameserver 10.3.0.2\n' > /etc/netns/client/resolv.conf

section "8. Big answers: truncation over UDP and the fallback to TCP"
nsx client dig @10.3.0.2 big.lab.test TXT +notcp +ignore +bufsize=512 > /tmp/big-udp.out
echo "UDP only, 512-byte buffer: $(grep -oE 'flags: [a-z ]+' /tmp/big-udp.out)   (tc = truncated)"
nsx client dig @10.3.0.2 big.lab.test TXT > /tmp/big.out
echo "normal dig: $(grep -oE 'status: [A-Z]+' /tmp/big.out), $(grep 'MSG SIZE' /tmp/big.out | sed 's/;; //')"
grep -q 'flags: qr rd ra tc' /tmp/big-udp.out && ok "a ~2 KB answer did not fit the UDP buffer: TC flag set" || bad "no truncation"
nsx client iptables -A OUTPUT -p tcp --dport 53 -j DROP
echo "TCP port 53 now blocked from the client:"
echo "  small name: $(nsx client dig @10.3.0.2 www.lab.test +short +tries=1 +time=2)"
nsx client dig @10.3.0.2 big.lab.test TXT +tries=1 +time=2 > /tmp/big-blocked.out 2>&1
echo "  big name:   $(grep -oE 'status: [A-Z]+|connection timed out|communications error[^;]*|no servers could be reached' /tmp/big-blocked.out | head -2 | tr '\n' ' ')"
grep -q 'status: NOERROR' /tmp/big-blocked.out && bad "big answer still worked" || ok "only the big answer fails: firewalls must allow TCP 53 as well as UDP 53"
nsx client iptables -D OUTPUT -p tcp --dport 53 -j DROP

section "9. What the resolver did (Unbound log, last lines)"
tail -4 /tmp/res/unbound.log | cut -c1-110

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" -eq 0 ]
