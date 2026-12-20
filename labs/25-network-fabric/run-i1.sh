#!/usr/bin/env bash
# I1 lab: a leaf-spine (Clos) fabric, its capacity, and its failure domains.
# FRR 10.6.2 routers in Docker: 2 spines (AS 65000), 4 leaves (AS 65001 to 65004), eBGP on every link (RFC 7938),
# one host per leaf plus a second host on leaf 1. Links are shaped with tc: leaf-spine 100 Mbit/s each way, host
# access 300 Mbit/s, so every leaf is 1.5:1 oversubscribed (300 down, 2 x 100 up).
#
#   0  Sizing arithmetic for real fabrics (i1_size.py; computed)
#   1  Routes: ECMP next hops on every leaf; the path a packet takes
#   2  Capacity: 16 TCP flows and 1 TCP flow across the fabric, 8 flows within a leaf; bytes carried by each spine
#   3  Spine failure, two ways, with 32 UDP flows probing: (a) spine1's links go down, so it stops forwarding but
#      the leaves' side of each link stays up; (b) spine1's processes freeze (docker pause) while its kernel keeps
#      forwarding. Loss per flow, time to reconverge, capacity afterwards
#   4  Leaf failure: which hosts lose the fabric
#
# Needs: Docker. About 10 minutes on Docker Desktop for Windows (each docker exec takes about a second). Writes out/i1-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
source ./fabric.sh
OUT="out/i1-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
trap fabric_down EXIT
iperf() { # iperf <from> <to-ip> <flows> -> Mbit/s received
  fx "$1" iperf3 -c "$2" -P "$3" -t 8 -J | "$PY" -c "import json,sys; print(round(json.load(sys.stdin)['end']['sum_received']['bits_per_second']/1e6, 1))"
}
rxb() { local i; i=$(ifname "$1" "$2"); fx "$1" cat /sys/class/net/$i/statistics/rx_bytes; }

echo "== 0: sizing (computed)"
"$PY" i1_size.py | tee "$OUT/sizing.txt"

echo "== 1: build and converge"
fabric_up "$OUT/cfg" 2 4 bgp
for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || wait_routes leaf$l 172.16.$p.0/24 2 90 || { echo "UNEXPECTED: leaf$l has no ECMP route to 172.16.$p.0/24"; exit 1; }; done; done
fx leaf1 vtysh -c 'show bgp summary' | grep -E 'spine|Neighbor' | tee "$OUT/bgp-summary.txt"
fx leaf1 vtysh -c 'show ip bgp 172.16.4.0/24' > "$OUT/bgp-path.txt"
fx leaf1 vtysh -c 'show bgp neighbors 10.255.11.3' | grep -iE 'hold time|keepalive' | sed -n 1,3p | tee "$OUT/bgp-timers.txt"
for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || echo "leaf$l 172.16.$p.0/24 $(fx leaf$l ip route show 172.16.$p.0/24 | grep -c 'nexthop via')"; done; done | tee "$OUT/ecmp.txt"
fx host1 traceroute -n -q 1 -w 1 172.16.4.10 | tee "$OUT/traceroute.txt"

echo "== 2: capacity"
for l in 1 2 3 4; do
  for s in 1 2; do shape leaf$l 10.255.$l$s.2 100mbit; shape spine$s 10.255.$l$s.3 100mbit; done
  shape leaf$l 172.16.$l.2 300mbit; shape host$l 172.16.$l.10 300mbit
done
shape host1b 172.16.1.11 300mbit
for h in host1 host2 host3 host4 host1b; do fx $h iperf3 -s -D; done
sleep 1
a1=$(rxb spine1 10.255.11.3); a2=$(rxb spine2 10.255.12.3)
P8=$(iperf host1 172.16.4.10 16)
b1=$(rxb spine1 10.255.11.3); b2=$(rxb spine2 10.255.12.3)
P1=$(iperf host1 172.16.4.10 1)
LOCAL=$(iperf host1 172.16.1.11 8)
echo "fabric_16flows_mbit=$P8 fabric_1flow_mbit=$P1 local_8flows_mbit=$LOCAL spine1_bytes=$((b1 - a1)) spine2_bytes=$((b2 - a2))" | tee "$OUT/capacity.txt"

for h in host1 host2 host3 host4; do docker cp udp_probe.py f-$h:/udp_probe.py; docker exec -d f-$h python3 /udp_probe.py echo 9000; done
for r in leaf1 spine1; do docker cp fab_events.py f-$r:/fab_events.py; done
# spine_fail <tag> <how>: probe host1->host4 and host2->host3 (16 UDP flows each, 50 packets/s per flow, 30 s) while
# spine1 fails 5 s in; record when leaf1 drops to one next hop
spine_fail() {
  fx host1 python3 /udp_probe.py probe 172.16.4.10 9000 16 50 30 > "$OUT/probe-$1-h1.json" &
  fx host2 python3 /udp_probe.py probe 172.16.3.10 9000 16 50 30 > "$OUT/probe-$1-h2.json" &
  sleep 5
  local t0 t1
  fx leaf1 python3 /fab_events.py waitpaths 172.16.4.0/24 1 60 > "$OUT/conv-$1.txt" &
  sleep 1
  if [ "$2" = links ]; then
    t0=$(fx spine1 python3 /fab_events.py linksdown 10.255.)
  else
    t0=$(fx leaf1 python3 /fab_events.py now); docker pause f-spine1 >/dev/null
  fi
  wait $(jobs -p)   # a bare "wait" can also wait for the tee above, which ends only when this script does
  t1=$(cat "$OUT/conv-$1.txt")
  echo "$1 failed_at_ms=$t0 reconverged_ms=$(( t1 - t0 ))" | tee -a "$OUT/failure.txt"
}
echo "== 3a: spine1's links go down (data plane dead; the leaves' side of each link stays up)"
spine_fail links links
fx leaf1 ip route show 172.16.4.0/24 | tee -a "$OUT/failure.txt"
AFTER=$(iperf host1 172.16.4.10 16)
echo "fabric_16flows_after_mbit=$AFTER" | tee -a "$OUT/failure.txt"
for i in $(fx spine1 ip -o link show | awk -F': ' '$2 ~ /^eth/ {print $2}' | cut -d@ -f1); do fx spine1 ip link set "$i" up; done
wait_routes leaf1 172.16.4.0/24 2 120 || { echo "UNEXPECTED: spine1 did not come back"; exit 1; }
echo "== 3b: spine1's routing process hangs (docker pause: the kernel keeps forwarding)"
spine_fail hang pause
docker unpause f-spine1 >/dev/null
wait_routes leaf1 172.16.4.0/24 2 120 || true
"$PY" - "$OUT" <<'PYEOF' | tee "$OUT/probes.txt"
import json, re, sys
d = sys.argv[1]
for tag in ('links', 'hang'):
    flows = [f for h in ('h1', 'h2') for f in json.load(open('%s/probe-%s-%s.json' % (d, tag, h)))['flows']]
    lossy = [f for f in flows if f['lost']]
    outage = max(((f['last_lost'] - f['first_lost']) + 0.02 for f in lossy), default=0)
    t0 = int(re.search(tag + r' failed_at_ms=(\d+)', open(d + '/failure.txt').read()).group(1)) / 1000
    first = min((f['first_lost'] - t0 for f in lossy), default=0); last = max((f['last_lost'] - t0 for f in lossy), default=0)
    print('%s flows=%d lossy=%d lost=%d sent=%d max_outage_s=%.2f first_loss_after_s=%.2f last_loss_after_s=%.2f' % (tag, len(flows), len(lossy), sum(f['lost'] for f in flows), sum(f['sent'] for f in flows), outage, first, last))
PYEOF

echo "== 4: leaf4 fails (paused)"
docker pause f-leaf4 >/dev/null
sleep 12
H4=$(fx host1 ping -c 3 -W 1 -q 172.16.4.10 | grep -o '[0-9]* received' || true)
H2=$(fx host1 ping -c 3 -W 1 -q 172.16.2.10 | grep -o '[0-9]* received' || true)
echo "host1_to_host4: $H4; host1_to_host2: $H2" | tee "$OUT/leaf-failure.txt"
docker unpause f-leaf4 >/dev/null

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import re, sys
d = sys.argv[1]
r = lambda f: open('%s/%s' % (d, f)).read()
kv = lambda f: dict(re.findall(r'(\w+)=(-?[\d.]+)', r(f)))
cap, fail = kv('capacity.txt'), kv('failure.txt')
ecmp = [int(l.split()[-1]) for l in r('ecmp.txt').splitlines() if l.strip()]
hops = [l for l in r('traceroute.txt').splitlines() if re.match(r'\s*\d+\s', l)]
p8, p1, local = float(cap["fabric_16flows_mbit"]), float(cap['fabric_1flow_mbit']), float(cap['local_8flows_mbit'])
s1, s2 = int(cap['spine1_bytes']), int(cap['spine2_bytes'])
fl = dict(re.findall(r'(\w+) failed_at_ms=\d+ reconverged_ms=(\d+)', r('failure.txt')))
pr = {l.split()[0]: dict(re.findall(r'(\w+)=([\d.]+)', l)) for l in r('probes.txt').splitlines() if l.strip()}
lf = r('leaf-failure.txt')
checks = [
  ('every leaf has every other leaf\'s host prefix with 2 ECMP next hops (12 of 12)', len(ecmp) == 12 and all(n == 2 for n in ecmp)),
  ('host to host crosses leaf, spine, leaf: 4 hops', len(hops) == 4),
  ('16 flows used both spines (each carried >= 20% of the bytes)', min(s1, s2) >= 0.2 * (s1 + s2)),
  ('16 flows across the fabric reached 80 to 105% of the 200 Mbit/s of uplinks', 160 <= p8 <= 210),
  ('1 flow stayed on one 100 Mbit/s path', p1 <= 105),
  ('within a leaf, 8 flows got more than 16 across the fabric (oversubscription)', local > 1.1 * p8),
  ('links down: leaf1 dropped to 1 next hop within 15 s', 0 < int(fl['links']) <= 15000),
  ('links down: some flows lost packets (those hashed via spine1), others none, and no flow was cut for more than 15 s', 0 < int(pr['links']['lossy']) < int(pr['links']['flows']) and float(pr['links']['max_outage_s']) <= 15),
  ('process hang: routes withdrawn within 15 s, yet no probe was lost (the kernel kept forwarding)', 0 < int(fl['hang']) <= 15000 and int(pr['hang']['lost']) == 0),
  ('after the spine failure, 16 flows got at most 55% of the earlier throughput', float(fail['fabric_16flows_after_mbit']) <= 0.55 * p8),
  ('leaf failure: host4 unreachable, host1 to host2 unaffected', 'host1_to_host4: 0 received' in lf and 'host1_to_host2: 3 received' in lf),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
