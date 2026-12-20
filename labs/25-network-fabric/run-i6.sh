#!/usr/bin/env bash
# I6 lab: DNS behaviour that decides failover: TTLs, losing authoritative servers, serve-stale, negative caching.
# CoreDNS 1.15.0: auth1 and auth2 serve example.test from the same zone file (file plugin, reloaded every second);
# res1 and res2 are caching forwarders standing in for recursive resolvers (forward to both authoritatives, cache);
# res1 also has serve_stale. A client runs dig. Docker network f-dns, 10.53.0.0/24.
#
#   1  TTL counting down in a resolver's cache
#   2  Failover by changing a record (TTL 20 s): how long clients behind the resolver keep the old answer
#   3  One authoritative server down: 20 uncached queries through the resolver
#   4  Both authoritative servers down (a region lost): an expired cached name with and without serve_stale, and a
#      name never cached
#   5  Negative caching: how long a resolver keeps an NXDOMAIN when the SOA record's TTL is 3600 and its minimum 15,
#      and how long a new name stays invisible when the SOA TTL is 15
#
# Needs: Docker. About 4 minutes. Writes out/i6-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
CD=coredns/coredns:1.15.0@sha256:0a9d8c8ddf34347eb59aad9a8784f0710de88d6d112726d11d271f9bc6daca26
IMG=nicolaka/netshoot:v0.17@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a
OUT="out/i6-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/zones" "$OUT/res1" "$OUT/res2" "$OUT/auth"
exec > >(tee "$OUT/run.log") 2>&1
down() { docker rm -f f-auth1 f-auth2 f-res1 f-res2 f-dclient >/dev/null 2>&1 || true; docker network rm f-dns >/dev/null 2>&1 || true; }
down; trap down EXIT
W=$(cygpath -w "$HERE/$OUT" 2>/dev/null || echo "$HERE/$OUT")
ms() { "$PY" -c 'import time; print(int(time.time()*1000))'; }
zone() { # zone <serial> <www address> [extra records] [SOA TTL, default 3600]
  cat > "$OUT/zones/example.test.db" <<EOF
\$ORIGIN example.test.
@     ${4:-3600} IN SOA ns1 hostmaster $1 60 30 600 15
@     3600 IN NS  ns1
@     3600 IN NS  ns2
ns1   3600 IN A   10.53.0.11
ns2   3600 IN A   10.53.0.12
www     20 IN A   $2
api    300 IN A   192.0.2.30
*.dyn   60 IN A   192.0.2.99
${3:-}
EOF
}
zone 1 192.0.2.10
printf 'example.test {\n  file /zones/example.test.db {\n    reload 1s\n  }\n}\n' > "$OUT/auth/Corefile"
printf 'example.test {\n  forward . 10.53.0.11 10.53.0.12 {\n    health_check 500ms\n    max_fails 1\n  }\n  cache 3600 {\n    serve_stale 1h\n  }\n}\n' > "$OUT/res1/Corefile"
printf 'example.test {\n  forward . 10.53.0.11 10.53.0.12 {\n    health_check 500ms\n    max_fails 1\n  }\n  cache 3600\n}\n' > "$OUT/res2/Corefile"
docker network create --subnet 10.53.0.0/24 f-dns >/dev/null
for i in 1 2; do docker run -d --name f-auth$i --network f-dns --ip 10.53.0.1$i -v "$W/zones:/zones:ro" -v "$W/auth:/etc/coredns:ro" "$CD" -conf /etc/coredns/Corefile >/dev/null; done
docker run -d --name f-res1 --network f-dns --ip 10.53.0.53 -v "$W/res1:/etc/coredns:ro" "$CD" -conf /etc/coredns/Corefile >/dev/null
docker run -d --name f-res2 --network f-dns --ip 10.53.0.54 -v "$W/res2:/etc/coredns:ro" "$CD" -conf /etc/coredns/Corefile >/dev/null
docker run -d --name f-dclient --network f-dns --ip 10.53.0.10 "$IMG" sleep infinity >/dev/null
sleep 3
q() { docker exec f-dclient dig +tries=1 +time=4 @"$1" "$2" A; }   # full dig output
ans() { q "$1" "$2" | awk '/^;; ->>HEADER<<-/ {for (i=1;i<=NF;i++) if ($i=="status:") st=$(i+1)} /IN[ \t]+A[ \t]/ && !/^;/ {ttl=$2; ip=$5} /Query time/ {t=$4} END {gsub(",","",st); if (st == "") st = "TIMEOUT"; print st, (ip?ip:"-"), (ttl!=""?ttl:"-"), t}'; }

echo "== 1: TTL in the cache (status address ttl query-ms)"
{ echo "first  $(ans 10.53.0.53 www.example.test)"; sleep 4; echo "second $(ans 10.53.0.53 www.example.test)"; } | tee "$OUT/ttl.txt"

echo "== 2: www moves to 192.0.2.20 (TTL 20 s)"
ans 10.53.0.53 www.example.test > /dev/null
zone 2 192.0.2.20
T0=$(ms); TA=""; TR=""
for i in $(seq 1 80); do
  [ -z "$TA" ] && [ "$(ans 10.53.0.11 www.example.test | cut -d' ' -f2)" = 192.0.2.20 ] && TA=$(ms)
  [ -z "$TR" ] && [ "$(ans 10.53.0.53 www.example.test | cut -d' ' -f2)" = 192.0.2.20 ] && TR=$(ms)
  [ -n "$TA" ] && [ -n "$TR" ] && break
  sleep 0.5
done
echo "authoritative_new_after_ms=$(( ${TA:-0} - T0 )) resolver_new_after_ms=$(( ${TR:-0} - T0 ))" | tee "$OUT/change.txt"

echo "== 3: auth1 down; 20 uncached queries"
docker stop f-auth1 >/dev/null
for n in $(seq 1 20); do echo "q$n $(ans 10.53.0.53 q$n.dyn.example.test)"; done | tee "$OUT/one-down.txt"

echo "== 4: both authoritatives down"
ans 10.53.0.53 www.example.test > /dev/null; ans 10.53.0.54 www.example.test > /dev/null   # fresh in both caches
docker stop f-auth2 >/dev/null
sleep 25                                                                                    # past the 20 s TTL
{ echo "res1-stale-www $(ans 10.53.0.53 www.example.test)"
  echo "res2-nostale-www $(ans 10.53.0.54 www.example.test)"
  echo "res1-stale-new $(ans 10.53.0.53 never-cached.dyn.example.test)"; } | tee "$OUT/region-loss.txt"

echo "== 5: negative caching"
docker start f-auth1 f-auth2 >/dev/null; sleep 3
# (a) SOA record TTL 3600, SOA minimum 15: how long does the resolver keep the NXDOMAIN?
echo "a-before $(ans 10.53.0.54 late.example.test)" | tee "$OUT/negative.txt"
echo "a-authority $(q 10.53.0.11 late.example.test | grep -A1 'AUTHORITY SECTION' | tail -1)" | tee -a "$OUT/negative.txt"
sleep 3
echo "a-cached-soa-ttl $(q 10.53.0.54 late.example.test | grep -A1 'AUTHORITY SECTION' | tail -1 | awk '{print $2}')" | tee -a "$OUT/negative.txt"
# (b) SOA record TTL 15: a name queried before it exists, then added
zone 4 192.0.2.20 '' 15; sleep 3
echo "b-before $(ans 10.53.0.54 later.example.test)" | tee -a "$OUT/negative.txt"
echo "b-authority $(q 10.53.0.11 later.example.test | grep -A1 'AUTHORITY SECTION' | tail -1)" | tee -a "$OUT/negative.txt"
zone 5 192.0.2.20 'later   20 IN A   192.0.2.77' 15
T0=$(ms); TN=""
for i in $(seq 1 80); do [ "$(ans 10.53.0.54 later.example.test | cut -d' ' -f2)" = 192.0.2.77 ] && { TN=$(ms); break; }; sleep 0.5; done
echo "b_negative_cached_for_ms=$(( ${TN:-0} - T0 ))" | tee -a "$OUT/negative.txt"

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import re, sys
d = sys.argv[1]
r = lambda n: open('%s/%s' % (d, n)).read()
ttl = [l.split() for l in r('ttl.txt').splitlines()]
ch = dict(re.findall(r'(\w+)=(-?\d+)', r('change.txt')))
one = [l.split() for l in r('one-down.txt').splitlines() if l.strip()]
rl = {l.split()[0]: l.split() for l in r('region-loss.txt').splitlines() if l.strip()}
neg = r('negative.txt'); nc = int(re.search(r'b_negative_cached_for_ms=(-?\d+)', neg).group(1))
checks = [
  ('the cached answer counted down (second TTL lower than the first)', int(ttl[1][3]) < int(ttl[0][3])),
  ('after the change the authoritative answered new within 5 s; the resolver kept the old answer for up to the 20 s TTL', 0 < int(ch['authoritative_new_after_ms']) <= 5000 and 0 < int(ch['resolver_new_after_ms']) <= 23000),
  ('one authoritative down: all 20 uncached queries answered NOERROR', all(x[1] == 'NOERROR' for x in one) and len(one) == 20),
  ('both down: the resolver with serve_stale answered the expired name with TTL 0', rl['res1-stale-www'][1] == 'NOERROR' and rl['res1-stale-www'][3] == '0'),
  ('both down: the resolver without serve_stale gave no usable answer (SERVFAIL or no reply in 4 s)', rl['res2-nostale-www'][1] in ('SERVFAIL', 'TIMEOUT')),
  ('both down: a name never cached failed even with serve_stale', rl['res1-stale-new'][1] in ('SERVFAIL', 'TIMEOUT')),
  ('SOA TTL 3600: the authoritative sent the SOA with TTL 3600 and the resolver cached the NXDOMAIN for over 1,000 s', re.search(r'a-authority \S+\s+3600\s+IN\s+SOA', neg) is not None and int(re.search(r'a-cached-soa-ttl (\d+)', neg).group(1)) > 1000),
  ('SOA TTL 15: NXDOMAIN, then the new name became visible within 5 to 20 s', 'b-before NXDOMAIN' in neg and 5000 <= nc <= 20000),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(bool(ok) for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q "^FAIL" "$OUT/checks.txt" && exit 1 || exit 0
