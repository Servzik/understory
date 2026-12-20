#!/usr/bin/env bash
# I2 lab: BGP in the fabric: convergence with and without BFD, draining a spine, and a bad advertisement stopped by
# filters. The I1 fabric (2 spines, 4 leaves, eBGP, FRR 10.6.2) with BFD daemons running.
#
#   1  Convergence: spine1's links go down while 32 UDP flows probe the fabric, first with BFD on every session
#      (FRR's default 300 ms x 3), then with BFD removed (BGP hold timer only)
#   2  Drain: 'bgp graceful-shutdown' on spine1 (RFC 8326 community); the leaves' view of the route; loss while
#      draining and when spine1's links then go down
#   3  A bad advertisement: leaf3 originates 172.16.4.0/25, a more-specific of leaf4's LAN, and blackholes it; then
#      prefix lists on the spines accept only each leaf's own prefixes
#
# Needs: Docker. About 12 minutes on Docker Desktop for Windows. Writes out/i2-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
source ./fabric.sh
OUT="out/i2-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
trap fabric_down EXIT
vty() { local r=$1; shift; local a=(); for c in "$@"; do a+=(-c "$c"); done; fx "$r" vtysh "${a[@]}"; }
asn() { case $1 in spine*) echo 65000;; leaf*) echo $((65000 + ${1#leaf}));; esac; }
ROUTERS="spine1 spine2 leaf1 leaf2 leaf3 leaf4"

# probe_event <tag> <command...>: 32 UDP flows for 30 s; the command runs 6 s in and prints the event time (ms);
# leaf1 is watched for a single next hop to 172.16.4.0/24
probe_event() {
  local tag=$1; shift
  fx host1 python3 /udp_probe.py probe 172.16.4.10 9000 16 50 30 > "$OUT/probe-$tag-h1.json" &
  fx host2 python3 /udp_probe.py probe 172.16.3.10 9000 16 50 30 > "$OUT/probe-$tag-h2.json" &
  sleep 5
  fx leaf1 python3 /fab_events.py waitpaths 172.16.4.0/24 1 40 > "$OUT/conv-$tag.txt" &
  sleep 1
  local t0; t0=$("$@")
  wait $(jobs -p)   # a bare "wait" can also wait for the tee above, which ends only when this script does
  echo "$tag event_ms=$t0 one_path_after_ms=$(( $(cat "$OUT/conv-$tag.txt") - t0 ))" | tee -a "$OUT/events.txt"
}
spine1_links() { # down|up
  if [ "$1" = down ]; then fx spine1 python3 /fab_events.py linksdown 10.255.
  else for i in $(fx spine1 ip -o link show | awk -F': ' '$2 ~ /^eth/ {print $2}' | cut -d@ -f1); do fx spine1 ip link set "$i" up; done; fi
}
restore_spine1() { spine1_links up; wait_routes leaf1 172.16.4.0/24 2 120 || { echo "UNEXPECTED: spine1 did not come back"; exit 1; }; }
gshut_on() { local t; t=$(fx spine1 python3 /fab_events.py now); vty spine1 'conf t' 'router bgp 65000' 'bgp graceful-shutdown' >/dev/null; echo "$t"; }

echo "== build (BFD on every session)"
fabric_up "$OUT/cfg" 2 4 bgp bfd
for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || wait_routes leaf$l 172.16.$p.0/24 2 120 || { echo "UNEXPECTED: no ECMP"; exit 1; }; done; done
for h in host1 host2 host3 host4; do docker cp udp_probe.py f-$h:/udp_probe.py; docker exec -d f-$h python3 /udp_probe.py echo 9000; done
for r in $ROUTERS; do docker cp fab_events.py f-$r:/fab_events.py; done
vty leaf1 'show bfd peers brief' | tee "$OUT/bfd-peers.txt"
vty spine1 'show bgp summary' | grep -E 'Neighbor|leaf' | tee "$OUT/spine1-summary.txt"

echo "== 1a: spine1's links go down, BFD on"
probe_event bfd spine1_links down
restore_spine1
echo "== 1b: the same without BFD"
for r in $ROUTERS; do vty $r 'conf t' "router bgp $(asn $r)" 'no neighbor FABRIC bfd' >/dev/null; done
sleep 3
vty leaf1 'show bfd peers brief' | tee "$OUT/bfd-peers-off.txt"
probe_event nobfd spine1_links down
restore_spine1

echo "== 2: drain spine1 with graceful shutdown, then take its links down"
probe_event drain gshut_on
vty leaf1 'show ip bgp 172.16.4.0/24' | tee "$OUT/drain-path.txt"
fx leaf1 ip route show 172.16.4.0/24 | tee -a "$OUT/drain-path.txt"
probe_event drained spine1_links down
spine1_links up
vty spine1 'conf t' 'router bgp 65000' 'no bgp graceful-shutdown' >/dev/null
wait_routes leaf1 172.16.4.0/24 2 120 || { echo "UNEXPECTED: spine1 did not return after the drain"; exit 1; }

echo "== 3: leaf3 originates a more-specific of leaf4's LAN"
vty leaf3 'conf t' 'ip route 172.16.4.0/25 blackhole' 'router bgp 65003' 'address-family ipv4 unicast' 'network 172.16.4.0/25' >/dev/null
sleep 5
vty leaf1 'show ip bgp 172.16.4.10' | tee "$OUT/hijack-path.txt"
fx leaf1 ip route get 172.16.4.10 | tee -a "$OUT/hijack-path.txt"
H=$(fx host1 ping -c 5 -W 1 -q 172.16.4.10 | grep -o '[0-9]* received' || true)
echo "hijacked: host1_to_host4 $H" | tee "$OUT/hijack.txt"
for s in 1 2; do
  cmds=('conf t')
  for l in 1 2 3 4; do
    cmds+=("ip prefix-list LEAF$l seq 10 permit 172.16.$l.0/24" "ip prefix-list LEAF$l seq 20 permit 10.0.0.$l/32")
  done
  cmds+=('router bgp 65000' 'address-family ipv4 unicast')
  for l in 1 2 3 4; do cmds+=("neighbor 10.255.$l$s.2 prefix-list LEAF$l in"); done
  vty spine$s "${cmds[@]}" >/dev/null
done
sleep 5
vty leaf1 'show ip bgp 172.16.4.10' | tee -a "$OUT/hijack-path.txt"
H=$(fx host1 ping -c 5 -W 1 -q 172.16.4.10 | grep -o '[0-9]* received' || true)
echo "filtered: host1_to_host4 $H" | tee -a "$OUT/hijack.txt"
vty spine1 'show bgp summary' | grep -E 'Neighbor|leaf' | tee "$OUT/spine1-summary-filtered.txt"

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, re, sys
d = sys.argv[1]
ev = {m[0]: (int(m[1]), int(m[2])) for m in re.findall(r'(\w+) event_ms=(\d+) one_path_after_ms=(-?\d+)', open(d + '/events.txt').read())}
res = {}
for tag in ('bfd', 'nobfd', 'drain', 'drained'):
    flows = [f for h in ('h1', 'h2') for f in json.load(open('%s/probe-%s-%s.json' % (d, tag, h)))['flows']]
    lossy = [f for f in flows if f['lost']]
    t0 = ev[tag][0] / 1000
    res[tag] = {'one_path_after_ms': ev[tag][1], 'lossy_flows': len(lossy), 'lost': sum(f['lost'] for f in flows),
                'sent': sum(f['sent'] for f in flows),
                'max_outage_s': round(max(((f['last_lost'] - f['first_lost']) + 0.02 for f in lossy), default=0), 2),
                'last_loss_after_s': round(max((f['last_lost'] - t0 for f in lossy), default=0), 2)}
    print(tag, res[tag])
json.dump(res, open(d + '/facts.json', 'w'), indent=1)
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
d = sys.argv[1]
f = json.load(open(d + '/facts.json')); r = lambda n: open('%s/%s' % (d, n)).read()
hj = r('hijack.txt'); dp = r('drain-path.txt')
checks = [
  ('BFD sessions were up to both spines', len(re.findall(r'\bup\b', r('bfd-peers.txt'))) >= 2),
  ('with BFD, leaf1 dropped spine1 within 2 s and no flow was cut for more than 2 s', 0 < f['bfd']['one_path_after_ms'] <= 2000 and 0 < f['bfd']['max_outage_s'] <= 2),
  ('without BFD, it took the hold timer: 5 to 12 s', 5000 <= f['nobfd']['one_path_after_ms'] <= 12000 and f['nobfd']['max_outage_s'] >= 5),
  ('graceful shutdown moved leaf1 to one next hop with no probe lost', 0 < f['drain']['one_path_after_ms'] and f['drain']['lost'] == 0),
  ("leaf1 saw spine1's path with the graceful-shutdown community and local preference 0", 'graceful-shutdown' in dp and re.search(r'localpref 0\b', dp) is not None),
  ('after the drain, spine1 failing cost no probe', f['drained']['lost'] == 0),
  ("leaf3's more-specific won on leaf1 and host4 became unreachable from host1", '172.16.4.0/25' in r('hijack-path.txt') and 'hijacked: host1_to_host4 0 received' in hj),
  ('prefix lists on the spines dropped it and host4 was reachable again', 'filtered: host1_to_host4 5 received' in hj),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
