#!/usr/bin/env bash
# I11 lab: "host1 cannot reach svc.lab.test": inject one fault at a time into the I1 fabric and let a layered
# diagnosis (i11_diag.py, run on host1) name the failing layer. The service is lb_tools.py sizes on host4:8080
# (/small 3 bytes, /big 100 kB); host1 resolves svc.lab.test through /etc/hosts.
#
#   faults: none (baseline); wrong name resolution; host4's LAN filtered out of BGP on the spines; a firewall rule
#   dropping TCP 8080 on host4; an MTU black hole (leaf1's LAN interface at MTU 1300, ICMP "fragmentation needed"
#   blocked on host4); the service stopped
#
# Needs: Docker. About 8 minutes on Docker Desktop for Windows. Writes out/i11-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
source ./fabric.sh
OUT="out/i11-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
trap fabric_down EXIT
vty() { local r=$1; shift; local a=(); for c in "$@"; do a+=(-c "$c"); done; fx "$r" vtysh "${a[@]}"; }
hosts() { fx host1 sh -c "grep -v svc.lab.test /etc/hosts > /tmp/h; cat /tmp/h > /etc/hosts; echo '$1 svc.lab.test' >> /etc/hosts"; }
diag() { # diag <fault>: run the diagnosis and record it
  local out; out=$(fx host1 python3 /i11_diag.py svc.lab.test 8080 172.16.4.10)
  echo "$1 $out" >> "$OUT/diag.txt"
  echo "$1 -> $(echo "$out" | "$PY" -c 'import json,sys; v=json.load(sys.stdin)["verdict"]; print(v["layer"] + ": " + v["reason"])')"
}

echo "== build"
fabric_up "$OUT/cfg" 2 4 bgp
for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || wait_routes leaf$l 172.16.$p.0/24 2 120 || { echo "UNEXPECTED: no ECMP"; exit 1; }; done; done
docker cp lb_tools.py f-host4:/lb_tools.py; docker cp i11_diag.py f-host1:/i11_diag.py
docker exec -d f-host4 python3 /lb_tools.py sizes 8080
hosts 172.16.4.10
sleep 2
: > "$OUT/diag.txt"

echo "== baseline";                diag none
echo "== fault: wrong name";        hosts 172.16.4.99; diag name; hosts 172.16.4.10
echo "== fault: route filtered"
for s in 1 2; do vty spine$s 'conf t' 'ip prefix-list NO4 seq 5 deny 172.16.4.0/24' 'ip prefix-list NO4 seq 10 permit 0.0.0.0/0 le 32' \
  'router bgp 65000' 'address-family ipv4 unicast' "neighbor 10.255.4$s.2 prefix-list NO4 in" >/dev/null; done
for i in $(seq 1 30); do fx leaf1 ip route show 172.16.4.0/24 | grep -q . || break; sleep 1; done
diag route
echo "leaf1: $(fx leaf1 ip route get 172.16.4.10 2>&1 | sed -n 1p || true)" | tee "$OUT/route-leaf1.txt"   # next step: ask the first router
for s in 1 2; do vty spine$s 'conf t' 'router bgp 65000' 'address-family ipv4 unicast' "no neighbor 10.255.4$s.2 prefix-list NO4 in" >/dev/null; done
wait_routes leaf1 172.16.4.0/24 2 60 || true
echo "== fault: firewall";          fx host4 iptables -I INPUT -p tcp --dport 8080 -j DROP; diag filter; fx host4 iptables -D INPUT -p tcp --dport 8080 -j DROP
echo "== fault: MTU black hole"
L1=$(ifname leaf1 172.16.1.2)
fx leaf1 ip link set dev "$L1" mtu 1300
fx host4 iptables -I INPUT -p icmp --icmp-type fragmentation-needed -j DROP
diag mtu
fx host4 iptables -D INPUT -p icmp --icmp-type fragmentation-needed -j DROP
fx leaf1 ip link set dev "$L1" mtu 1500
echo "== fault: service stopped";   docker exec f-host4 pkill -f 'lb_tools.py sizes'; diag service
docker exec -d f-host4 python3 /lb_tools.py sizes 8080; sleep 2
echo "== after all repairs";        diag none-again

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
d = sys.argv[1]
v = {l.split(' ', 1)[0]: json.loads(l.split(' ', 1)[1]) for l in open(d + '/diag.txt') if l.strip()}
want = {'none': 'none', 'name': 'name', 'route': 'network path', 'filter': 'filter', 'mtu': 'MTU', 'service': 'service', 'none-again': 'none'}
checks = [('%s: diagnosed as "%s"' % (k, w), v[k]['verdict']['layer'] == w) for k, w in want.items()]
checks.append(('route fault: no hop beyond leaf1 answered, and leaf1 itself had no route to host4', set(v['route']['path']['hops']) <= {'172.16.1.2'} and 'unreachable' in open(d + '/route-leaf1.txt').read().lower()))
checks.append(('MTU fault: the small response arrived while the 100 kB one did not', v['mtu']['size']['small'].startswith('200 3') and not v['mtu']['size']['ok']))
checks.append(('filter fault: ICMP worked while TCP 8080 timed out', v['filter']['reach']['ok'] and v['filter']['port']['state'] == 'timeout'))
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(bool(ok) for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q "^FAIL" "$OUT/checks.txt" && exit 1 || exit 0
