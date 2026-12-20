#!/usr/bin/env bash
# I4 lab: a layer-2 tenant segment stretched over the I1 fabric with VXLAN, using BGP EVPN as the control plane.
# FRR 10.6.2; the eBGP fabric carries l2vpn evpn; leaves 1, 2 and 4 are VTEPs for VNI 100 (source: their loopback);
# each has a tenant host in a network namespace, 192.168.100.<leaf>/24. Spines carry routes only.
#
#   1  Control plane: EVPN routes (type 3 builds the flood list, type 2 carries MACs), remote VTEPs, the spines' view
#   2  Data plane: tenant pings across the fabric; the leaf's forwarding table
#   3  What the underlay sees: a capture on both spines while 16 tenant flows run
#   4  MTU: datagrams with DF set of 1,450 and 1,451 bytes across a 1,500-byte underlay
#   5  MAC mobility: the tenant host on leaf 4 moves to leaf 2 with the same MAC and IP
#
# Needs: Docker. About 8 minutes on Docker Desktop for Windows. Writes out/i4-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
source ./fabric.sh
source ./evpn.sh
OUT="out/i4-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
trap fabric_down EXIT
vty() { local r=$1; shift; local a=(); for c in "$@"; do a+=(-c "$c"); done; fx "$r" vtysh "${a[@]}"; }
capture() { docker run --rm --net "container:f-$1" "$HOSTIMG" timeout 25 tcpdump -nn -l -i any udp port 4789 2>/dev/null; }

echo "== build: fabric, EVPN, VNI 100 on leaves 1, 2 and 4"
fabric_up "$OUT/cfg" 2 4 bgp
for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || wait_routes leaf$l 172.16.$p.0/24 2 120 || { echo "UNEXPECTED: no ECMP"; exit 1; }; done; done
for l in leaf1 leaf2 leaf4; do tenant $l 100 0; docker cp udp_probe.py f-$l:/udp_probe.py; docker cp vx_mtu.py f-$l:/vx_mtu.py; done
evpn_on
for i in $(seq 1 60); do [ "$(vty leaf1 'show evpn vni 100' | grep -cE '^\s+10\.0\.0\.[24]')" = 2 ] && break; sleep 2; done

echo "== 1: control plane"
vty leaf1 'show bgp l2vpn evpn summary' | grep -E 'Neighbor|spine' | tee "$OUT/evpn-summary.txt"
vty leaf1 'show evpn vni 100' | tee "$OUT/vni-leaf1.txt"
vty leaf1 'show bgp l2vpn evpn route type multicast' | tee "$OUT/type3.txt" | grep -E '^\s*\*>' || true
fx leaf1 bridge fdb show dev vxlan100 | grep '00:00:00:00:00:00' | tee "$OUT/floodlist.txt"
vty spine1 'show evpn vni' > "$OUT/spine-vni.txt" 2>&1 || true
vty spine1 'show bgp l2vpn evpn summary' | grep -E 'leaf' | tee "$OUT/spine-evpn-summary.txt"
echo "spine1 kernel vxlan devices: $(fx spine1 ip -o link show type vxlan | wc -l)" | tee -a "$OUT/spine-vni.txt"

echo "== 2: data plane"
for d in 4 2; do echo "leaf1 -> 192.168.100.$d: $(tx leaf1 100 ping -c 3 -W 1 -q 192.168.100.$d | grep -o '[0-9]* packets received')"; done | tee "$OUT/ping.txt"
fx leaf1 bridge fdb show dev vxlan100 | tee "$OUT/fdb-leaf1.txt"
vty leaf1 'show bgp l2vpn evpn route type macip' | grep -E '^\s*\*>' | tee "$OUT/type2.txt" || true

echo "== 3: capture on both spines during 16 tenant flows"
docker exec -d f-leaf4 ip netns exec t100 python3 /udp_probe.py echo 9000
capture spine1 > "$OUT/cap-spine1.txt" & CAP1=$!
capture spine2 > "$OUT/cap-spine2.txt" & CAP2=$!
sleep 8
tx leaf1 100 python3 /udp_probe.py probe 192.168.100.4 9000 16 5 4 > "$OUT/probe-tenant.json"
wait $CAP1 $CAP2   # by PID: a bare "wait" can also wait for the tee above, which ends only when this script does
grep -h 'VXLAN' "$OUT"/cap-spine*.txt | sed -n 1,4p

echo "== 4: MTU across a 1,500-byte underlay (DF set)"
{
  echo "1450 $(tx leaf1 100 python3 /vx_mtu.py 192.168.100.4 9000 1450)"
  echo "1451 $(tx leaf1 100 python3 /vx_mtu.py 192.168.100.4 9000 1451)"
  echo "1451-again $(tx leaf1 100 python3 /vx_mtu.py 192.168.100.4 9000 1451)"
  echo "route: $(tx leaf1 100 ip route get 192.168.100.4 | tr '\n' ' ')"
} | tee "$OUT/mtu.txt"

echo "== 5: the tenant host on leaf 4 moves to leaf 2"
MAC=$(tx leaf4 100 cat /sys/class/net/tv100/address)
echo "moving MAC $MAC" | tee "$OUT/move.txt"
fx leaf1 bridge fdb show dev vxlan100 | grep "$MAC" | grep ' dst ' | tee -a "$OUT/move.txt"
T0=$(fx leaf1 python3 -c 'import time; print(int(time.time()*1000))')
# As in a live migration, the old host goes silent while its switch port stays up, so leaf 4 still claims the MAC. (Cutting
# the link would make leaf 4 withdraw the MAC first, and the sequence number would stay 0. Deleting the namespace would
# not even stop the host: the echo server inside keeps it alive.)
fx leaf4 sh -c "ip netns pids t100 | xargs -r kill; ip netns exec t100 ip addr flush dev tv100 &&
  ip netns exec t100 ip link set tv100 address 02:00:00:00:04:64"
fx leaf2 sh -c "ip netns add tm && ip link add tvm type veth peer name tbm && ip link set tvm netns tm &&
  ip netns exec tm ip link set tvm address $MAC && ip link set tbm master br100 && ip link set tbm up &&
  ip netns exec tm ip addr add 192.168.100.4/24 dev tvm && ip netns exec tm ip link set tvm up"
fx leaf2 ip netns exec tm ping -c 2 -W 1 -q 192.168.100.1 > /dev/null || true   # the moved host speaks first
T1=""
for i in $(seq 1 100); do
  if fx leaf1 bridge fdb show dev vxlan100 | grep "$MAC" | grep -q 'dst 10.0.0.2'; then T1=$(fx leaf1 python3 -c 'import time; print(int(time.time()*1000))'); break; fi
  sleep 0.2
done
echo "fdb_moved_after_ms=$(( ${T1:-0} - T0 )) (includes docker exec time)" | tee -a "$OUT/move.txt"
fx leaf1 bridge fdb show dev vxlan100 | grep "$MAC" | grep ' dst ' | tee -a "$OUT/move.txt"
vty leaf1 "show evpn mac vni 100 mac $MAC" | tee -a "$OUT/move.txt"
echo "after move: $(tx leaf1 100 ping -c 3 -W 1 -q 192.168.100.4 | grep -o '[0-9]* packets received')" | tee -a "$OUT/move.txt"

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
d = sys.argv[1]
r = lambda n: open('%s/%s' % (d, n)).read()
cap = r('cap-spine1.txt') + r('cap-spine2.txt')
outer = re.findall(r'IP (10\.0\.0\.\d+)\.(\d+) > (10\.0\.0\.\d+)\.4789: VXLAN, flags \[I\] \(0x08\), vni (\d+)', cap)
sports = {p for s, p, dd, v in outer if s == '10.0.0.1' and dd == '10.0.0.4'}
fdb = r('fdb-leaf1.txt'); mtu = r('mtu.txt'); mv = r('move.txt')
checks = [
  ('leaf1 has EVPN sessions with both spines', len(re.findall(r'spine\d\(', r('evpn-summary.txt'))) == 2),
  ('leaf1 knows the 2 remote VTEPs and built its flood list from type-3 routes (2 entries, no static config)', all(x in r('vni-leaf1.txt') for x in ('10.0.0.2', '10.0.0.4')) and len(r('floodlist.txt').strip().splitlines()) == 2),
  ('spines carry EVPN routes but hold no VNI and no VXLAN device', 'spine1 kernel vxlan devices: 0' in r('spine-vni.txt') and 'VNI' not in r('spine-vni.txt').split('spine1 kernel')[0].replace('VNIs', '')),
  ('tenant pings crossed the routed fabric at layer 2 (leaf1 to leaf4 and leaf2)', r('ping.txt').count('3 packets received') == 2),
  ("leaf1 learned remote tenant MACs from EVPN (extern_learn, dst = the remote VTEP's loopback)", re.search(r'dst 10\.0\.0\.4 self extern_learn', fdb) is not None and re.search(r'dst 10\.0\.0\.2 self extern_learn', fdb) is not None),
  ('the spines saw only outer headers between loopbacks on UDP 4789, VNI 100, on both spines', len(outer) > 0 and all(v == '100' for *_, v in outer) and 'VXLAN' in r('cap-spine1.txt') and 'VXLAN' in r('cap-spine2.txt')),
  ('16 tenant flows got at least 8 different outer UDP source ports (ECMP entropy)', len(sports) >= 8),
  ('MTU: 1,450 bytes crossed; the first 1,451 was lost; then the sender had learned a path MTU of 1,450', '1450 ok' in mtu and '1451 lost' in mtu and '1451-again EMSGSIZE' in mtu and 'mtu 1450' in mtu),
  ('MAC move: leaf1 pointed the MAC at leaf2, EVPN counted exactly one move (sequence number 1), and the host answered again', 'dst 10.0.0.2' in mv.split('fdb_moved_after_ms')[1] and 'Remote VTEP: 10.0.0.2' in mv and re.search(r'Remote Seq: *1\b', mv) is not None and 'after move: 3 packets received' in mv),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
