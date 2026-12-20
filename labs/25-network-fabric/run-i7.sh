#!/usr/bin/env bash
# I7 lab: anycast on the I1 fabric. Two "PoPs" (host2 behind leaf2, host3 behind leaf3) serve the same address,
# 10.200.0.1, and their leaves announce it in BGP (a static route to the PoP's host). FRR 10.6.2, BFD on.
#
#   1  Where clients land: routes to the anycast /32, and 100 HTTP connections from host1 and from host4
#   2  Draining a PoP by withdrawing its route while 9 long-lived TCP connections are open
#   3  A PoP whose service dies while its leaf keeps announcing (no health-checked announcement): UDP probes
#      before and after a health check withdraws the route
#
# Needs: Docker. About 8 minutes on Docker Desktop for Windows. Writes out/i7-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
source ./fabric.sh
OUT="out/i7-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
trap fabric_down EXIT
vty() { local r=$1; shift; local a=(); for c in "$@"; do a+=(-c "$c"); done; fx "$r" vtysh "${a[@]}"; }
AC=10.200.0.1
announce() { vty leaf$1 'conf t' "ip route $AC/32 172.16.$1.10" "router bgp $((65000 + $1))" 'address-family ipv4 unicast' "network $AC/32" >/dev/null; }
withdraw() { vty leaf$1 'conf t' "router bgp $((65000 + $1))" 'address-family ipv4 unicast' "no network $AC/32" >/dev/null; }

echo "== build"
SPINE_HASH=ports fabric_up "$OUT/cfg" 2 4 bgp bfd   # leaves and spines both split flows here; see fabric.sh
for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || wait_routes leaf$l 172.16.$p.0/24 2 120 || { echo "UNEXPECTED: no ECMP"; exit 1; }; done; done
for h in host1 host2 host3 host4; do docker cp lb_tools.py f-$h:/lb_tools.py; docker cp udp_probe.py f-$h:/udp_probe.py; done
for s in 2 3; do
  fx host$s ip addr add $AC/32 dev lo
  docker exec -d f-host$s python3 /lb_tools.py serve 8080
  docker exec -d f-host$s python3 /lb_tools.py echo 8081
  docker exec -d f-host$s python3 /udp_probe.py echo 9000
  announce $s
done
wait_routes leaf1 $AC/32 2 60 || true
sleep 3

echo "== 1: where clients land"
fx leaf1 ip route show $AC/32 | tee "$OUT/route-leaf1.txt"
vty spine1 "show ip bgp $AC/32" | grep -E 'Paths:|multipath|best' | tee "$OUT/bgp-spine1.txt"
for sp in spine1 spine2; do echo "$sp: $(fx $sp ip route show $AC/32 | tr -s ' 	
' ' ')"; done | tee "$OUT/fib-spines.txt"
for c in host1 host4; do echo "$c $(fx $c python3 /lb_tools.py many $AC 8080 100)"; done | tee "$OUT/spread.txt"

echo "== 2: drain PoP 3 by withdrawing its route, with 9 TCP connections open from host1"
BG=""; for n in $(seq 1 9); do fx host1 python3 /lb_tools.py hold $AC 8081 10 > "$OUT/hold-$n.json" & BG="$BG $!"; done
sleep 4
withdraw 3
wait $BG   # by PID: a bare "wait" can also wait for the tee above, which ends only when this script does
cat "$OUT"/hold-*.json | tee "$OUT/drain.txt"
vty spine1 "show ip bgp $AC/32" | grep "Paths:" | tee -a "$OUT/drain.txt"
announce 3; wait_routes leaf1 $AC/32 2 60 || true; sleep 3

echo "== 3: PoP 3's service dies, its leaf keeps announcing; a health check withdraws it 15 s later"
BG=""; for c in host1 host4; do fx $c python3 /udp_probe.py probe $AC 9000 16 20 35 > "$OUT/probe-$c.json" & BG="$BG $!"; done
sleep 5
T0=$(fx host3 python3 -c 'import time; print(int(time.time()*1000))')
docker exec f-host3 pkill -f 'udp_probe.py echo'      # the service dies; host, leaf and route stay up
sleep 15
T1=$(fx leaf3 python3 -c 'import time; print(int(time.time()*1000))')
withdraw 3                                              # what a health-checked announcement would have done
wait $BG   # by PID: a bare "wait" can also wait for the tee above, which ends only when this script does
echo "service_died_ms=$T0 withdrawn_ms=$T1" | tee "$OUT/blackhole.txt"

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, re, sys
d = sys.argv[1]
t = dict((k, int(v)) for k, v in re.findall(r'(\w+)=(\d+)', open(d + '/blackhole.txt').read()))
out = {}
for c in ('host1', 'host4'):
    fl = json.load(open('%s/probe-%s.json' % (d, c)))['flows']
    lossy = [f for f in fl if f['lost']]
    out[c] = {'flows': len(fl), 'lossy': len(lossy),
              'loss_from_s': [round(f['first_lost'] - t['service_died_ms'] / 1000, 1) for f in lossy],
              'loss_until_after_withdraw_s': [round(f['last_lost'] - t['withdrawn_ms'] / 1000, 1) for f in lossy]}
print(json.dumps(out))
json.dump(out, open(d + '/blackhole.json', 'w'))
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
d = sys.argv[1]
r = lambda n: open('%s/%s' % (d, n)).read()
sp = {l.split(' ', 1)[0]: json.loads(l.split(' ', 1)[1]) for l in r('spread.txt').splitlines() if l.strip()}
holds = [json.loads(l) for l in r('drain.txt').splitlines() if l.startswith('{')]
bh = json.load(open(d + '/blackhole.json'))
checks = [
  ('leaf1 reached the anycast /32 over both spines', r('route-leaf1.txt').count('nexthop via') == 2),
  ('100 connections from host1 landed on both PoPs, and so did host4', all(len(sp[c]) == 2 for c in ('host1', 'host4'))),
  ('withdrawing PoP 3: connections on PoP 2 carried on, connections on PoP 3 did not', any(h['end'] == 'completed' and h['backends'] == ['host2'] for h in holds) and any(h['backends'][:1] == ['host3'] and h['end'] != 'completed' for h in holds)),
  ('spine1 held 2 paths to the anycast /32 before the withdrawal (one per PoP) and 1 after', 'Paths: (2 available' in r('bgp-spine1.txt') and 'Paths: (1 available' in r('drain.txt')),
  ('service dead, route still announced: some flows were lost and kept being lost until the route was withdrawn', all(bh[c]['lossy'] > 0 for c in ('host1', 'host4')) and all(max(bh[c]['loss_until_after_withdraw_s']) > -3 for c in ('host1', 'host4'))),
  ('after the withdrawal every flow was answered again (no loss later than 3 s after it)', all(max(bh[c]['loss_until_after_withdraw_s']) <= 3 for c in ('host1', 'host4'))),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(bool(ok) for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q "^FAIL" "$OUT/checks.txt" && exit 1 || exit 0
