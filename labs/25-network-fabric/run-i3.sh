#!/usr/bin/env bash
# I3 lab: OSPF on the I1 fabric, its convergence with and without BFD, how far a failure floods, ECMP hashing and an
# elephant flow. FRR 10.6.2, 2 spines and 4 leaves, every link and LAN in OSPF area 0 (broadcast network type).
#
#   0  Hash polarisation in a two-stage fabric (i3_polar.py; a simulation, computed)
#   1  OSPF: adjacencies, timers, link-state database, ECMP routes
#   2  Spine 1 fails while 32 UDP flows probe, with OSPF's default timers (hello 10 s, dead 40 s): (a) its links go
#      down one by one, so it can still flood the change (SPF runs counted on leaf 4, two hops away); (b) silently:
#      100% loss on every fabric interface at once, links up, nothing announced
#   3  The silent failure again with BFD on every OSPF interface
#   4  Links shaped (100 Mbit/s fabric, 300 Mbit/s access): 16 TCP flows; then one elephant TCP flow with 16 UDP
#      "mice" measuring round-trip time
#   5  The fabric rebuilt with Linux's layer-3 ECMP hash (addresses only): 16 TCP flows between the same two hosts
#
# Needs: Docker. About 20 minutes on Docker Desktop for Windows. Writes out/i3-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
source ./fabric.sh
OUT="out/i3-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
trap fabric_down EXIT
ROUTERS="spine1 spine2 leaf1 leaf2 leaf3 leaf4"
vty() { local r=$1; shift; local a=(); for c in "$@"; do a+=(-c "$c"); done; fx "$r" vtysh "${a[@]}"; }
iperf() { fx "$1" iperf3 -c "$2" -P "$3" -t "${4:-8}" -J | "$PY" -c "import json,sys; print(round(json.load(sys.stdin)['end']['sum_received']['bits_per_second']/1e6, 1))"; }
spf() { vty leaf4 'show ip ospf' | grep -o 'SPF algorithm executed [0-9]* times' | grep -o '[0-9]*'; }
fabric_ifs() { fx "$1" ip -o -4 addr show | awk '$4 ~ /^10\.255\./ {print $2}'; }
setup_hosts() {
  for h in host1 host2 host3 host4; do docker cp udp_probe.py f-$h:/udp_probe.py; docker exec -d f-$h python3 /udp_probe.py echo 9000; done
  for r in $ROUTERS; do docker cp fab_events.py f-$r:/fab_events.py; done
  for h in host1 host2 host3 host4; do fx $h iperf3 -s -D; done
}
converge() { for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || wait_routes leaf$l 172.16.$p.0/24 2 180 || { echo "UNEXPECTED: leaf$l has no ECMP route to 172.16.$p.0/24"; exit 1; }; done; done; }
shape_all() {
  for l in 1 2 3 4; do
    for s in 1 2; do shape leaf$l 10.255.$l$s.2 100mbit; shape spine$s 10.255.$l$s.3 100mbit; done
    shape leaf$l 172.16.$l.2 300mbit; shape host$l 172.16.$l.10 300mbit
  done
}
# fail <tag> <probe seconds> <linksdown|blackhole>: spine1 fails 6 s into the probes; leaf1 is watched for a single
# next hop; spine1 is left failed (call repair)
fail() {
  local tag=$1 secs=$2 how=$3 t0
  fx host1 python3 /udp_probe.py probe 172.16.4.10 9000 16 50 "$secs" > "$OUT/probe-$tag-h1.json" &
  fx host2 python3 /udp_probe.py probe 172.16.3.10 9000 16 50 "$secs" > "$OUT/probe-$tag-h2.json" &
  sleep 5
  fx leaf1 python3 /fab_events.py waitpaths 172.16.4.0/24 1 $(( secs + 10 )) > "$OUT/conv-$tag.txt" &
  sleep 1
  t0=$(fx spine1 python3 /fab_events.py "$how" 10.255.)
  wait $(jobs -p)   # a bare "wait" can also wait for the tee above, which ends only when this script does
  echo "$tag event_ms=$t0 one_path_after_ms=$(( $(cat "$OUT/conv-$tag.txt") - t0 ))" | tee -a "$OUT/events.txt"
}
# repair: undo the failure, then wait until every leaf has Full adjacencies with both spines and two next hops again
# (an earlier version waited only for routes and started the next test while adjacencies were still re-forming)
repair() {
  local l i
  fx spine1 python3 /fab_events.py unblackhole 10.255. >/dev/null
  for i in $(fx spine1 ip -o link show | awk -F': ' '$2 ~ /^eth/ {print $2}' | cut -d@ -f1); do fx spine1 ip link set "$i" up; done
  for l in 1 2 3 4; do
    for i in $(seq 1 120); do [ "$(vty leaf$l 'show ip ospf neighbor' | grep -c Full)" = 2 ] && break; sleep 2; done
    [ "$(vty leaf$l 'show ip ospf neighbor' | grep -c Full)" = 2 ] || { echo "UNEXPECTED: leaf$l adjacencies not Full"; exit 1; }
  done
  converge
  sleep 10
}

echo "== 0: hash polarisation (simulation, computed)"
"$PY" i3_polar.py | tee "$OUT/polarisation.txt"

echo "== 1: OSPF fabric"
fabric_up "$OUT/cfg" 2 4 ospf bfd
converge
setup_hosts
vty leaf1 'show ip ospf neighbor' | tee "$OUT/ospf-neighbors.txt"
vty leaf1 'show ip ospf interface' | grep -E 'is up|Network Type|Hello' | tee "$OUT/ospf-timers.txt"
vty leaf1 'show ip ospf database' | tee "$OUT/ospf-lsdb.txt" | grep -E 'Link States|^[0-9]' | awk '/Link States/ {t=$0; next} {n[t]++} END {for (k in n) print n[k], k}' | tee "$OUT/lsdb-counts.txt"
for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || echo "leaf$l 172.16.$p.0/24 $(fx leaf$l ip route show 172.16.$p.0/24 | grep -c 'nexthop via')"; done; done | tee "$OUT/ecmp.txt"

echo "== 2a: spine1's links go down one by one (it can still announce the change), default OSPF timers"
S0=$(spf)
fail announced 30 linksdown
S1=$(spf)
echo "leaf4_spf_runs_before=$S0 after=$S1" | tee "$OUT/spf.txt"
repair
echo "== 2b: spine1 goes silent (100% loss on every fabric interface at once), default OSPF timers"
fail silent 70 blackhole
for l in 1 2 3 4; do docker logs -t f-leaf$l 2>&1 | grep AdjChg | tail -2 | sed "s/^/leaf$l /"; done | tee "$OUT/adjchg-silent.txt"
repair

echo "== 3: silent failure again, with BFD on every OSPF interface"
for r in $ROUTERS; do
  cmds=('conf t'); for i in $(fabric_ifs $r); do cmds+=("interface $i" 'ip ospf bfd' 'exit'); done
  vty $r "${cmds[@]}" >/dev/null
done
sleep 5
vty leaf1 'show bfd peers brief' | tee "$OUT/bfd-peers.txt"
fail bfd 30 blackhole
repair

echo "== 4: shaped links, 16 flows, then an elephant and mice"
shape_all
L4=$(iperf host1 172.16.4.10 16)
fx host1 iperf3 -c 172.16.4.10 -P 1 -t 25 -J > "$OUT/elephant.json" & ELEPHANT=$!
sleep 4
fx host1 python3 /udp_probe.py probe 172.16.4.10 9000 16 20 15 > "$OUT/probe-mice.json"
wait $ELEPHANT   # by PID: a bare "wait" can also wait for the tee above, which ends only when this script does
echo "l4hash_16flows_mbit=$L4" | tee "$OUT/hash.txt"

echo "== 5: rebuilt with the layer-3 hash"
HASH=0 fabric_up "$OUT/cfg-l3" 2 4 ospf
converge
for h in host1 host4; do fx $h iperf3 -s -D; done
shape_all
L3=$(iperf host1 172.16.4.10 16)
echo "l3hash_16flows_mbit=$L3" | tee -a "$OUT/hash.txt"

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, re, statistics, sys
d = sys.argv[1]
ev = {m[0]: (int(m[1]), int(m[2])) for m in re.findall(r'(\w+) event_ms=(\d+) one_path_after_ms=(-?\d+)', open(d + '/events.txt').read())}
res = {}
for tag in ('announced', 'silent', 'bfd'):
    flows = [f for h in ('h1', 'h2') for f in json.load(open('%s/probe-%s-%s.json' % (d, tag, h)))['flows']]
    lossy = [f for f in flows if f['lost']]
    res[tag] = {'one_path_after_ms': ev[tag][1], 'lossy_flows': len(lossy), 'lost': sum(f['lost'] for f in flows),
                'max_outage_s': round(max(((f['last_lost'] - f['first_lost']) + 0.02 for f in lossy), default=0), 2)}
mice = json.load(open(d + '/probe-mice.json'))['flows']
p50 = sorted(f['rtt_ms_p50'] for f in mice)
slow = [x for x in p50 if x >= 5]; fast = [x for x in p50 if x < 5]
el = json.load(open(d + '/elephant.json'))['end']['sum_received']['bits_per_second'] / 1e6
res['mice'] = {'rtt_p50_ms_sorted': p50, 'slow_flows': len(slow), 'fast_flows': len(fast),
               'slow_median_ms': statistics.median(slow) if slow else None, 'fast_median_ms': statistics.median(fast) if fast else None,
               'elephant_mbit': round(el, 1)}
res['hash'] = dict((k, float(v)) for k, v in re.findall(r'(\w+)=([\d.]+)', open(d + '/hash.txt').read()))
res['spf'] = dict((k, int(v)) for k, v in re.findall(r'(\w+)=(\d+)', open(d + '/spf.txt').read()))
for k, v in res.items():
    print(k, v)
json.dump(res, open(d + '/facts.json', 'w'), indent=1)
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
d = sys.argv[1]
f = json.load(open(d + '/facts.json')); r = lambda n: open('%s/%s' % (d, n)).read()
ecmp = [int(l.split()[-1]) for l in r('ecmp.txt').splitlines() if l.strip()]
pol = r('polarisation.txt')
checks = [
  ('leaf1 had full OSPF adjacencies with both spines and every leaf had 2 next hops to every other LAN (12 of 12)', r('ospf-neighbors.txt').count('Full') == 2 and len(ecmp) == 12 and all(n == 2 for n in ecmp)),
  ('default timers: hello 10 s, dead 40 s', 'Hello 10s, Dead 40s' in r('ospf-timers.txt')),
  ('announced failure (links down one by one): leaf1 dropped spine1 within 2 s, losses under 2 s', 0 < f['announced']['one_path_after_ms'] <= 2000 and f['announced']['max_outage_s'] <= 2),
  ('silent failure, default timers: leaf1 kept the dead path for 30 to 45 s and flows were cut for at least 30 s', 30000 <= f['silent']['one_path_after_ms'] <= 45000 and f['silent']['max_outage_s'] >= 30),
  ('leaf 4, two hops from the failure, ran SPF again', f['spf']['after'] > f['spf']['leaf4_spf_runs_before']),
  ('silent failure with BFD: one path within 2 s, no flow cut for more than 2 s', 0 < f['bfd']['one_path_after_ms'] <= 2000 and 0 < f['bfd']['max_outage_s'] <= 2),
  ('layer-4 hash: 16 flows used both uplinks (>= 160 Mbit/s)', f['hash']['l4hash_16flows_mbit'] >= 160),
  ('layer-3 hash: 16 flows between one host pair stayed on one uplink (<= 105 Mbit/s)', f['hash']['l3hash_16flows_mbit'] <= 105),
  ("mice on the elephant's path waited: median RTT >= 5x the others, and both groups exist", f['mice']['slow_flows'] > 0 and f['mice']['fast_flows'] > 0 and f['mice']['slow_median_ms'] >= 5 * f['mice']['fast_median_ms']),
  ('simulation: one hash everywhere used 4 of 16 spine uplinks; a keyed hash per device used 16', 'same CRC everywhere    spine uplinks used:  4 of 16' in pol and 'keyed hash per device  spine uplinks used: 16 of 16' in pol),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
