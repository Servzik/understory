#!/usr/bin/env bash
# I5 lab: an L4 load balancer in the Linux kernel (IPVS): Maglev hashing, NAT against direct server return, and a
# connection that survives moving to another balancer.
# One Docker network (10.98.0.0/24): client .10, balancers lb1 .2, lb2 .3 and lb3 .4, backends be1 to be3 .21 to .23.
# lb2 is created with net.ipv4.vs.sloppy_tcp=1 (IPVS may schedule a TCP packet of a connection it never saw start);
# lb1 and lb3 keep the default, 0. /proc/sys is read-only inside a container, so this is fixed at creation.
# The service is VIP 10.98.1.100; the client routes the VIP to a balancer, as ECMP from a router would.
#
#   0  Maglev against mod-N hashing and a hash ring: balance and disruption (i5_maglev.py; simulation, computed)
#   1  Spread: 300 short connections from one client through lb1 with the Maglev scheduler (mh, which hashes the
#      source address), mh with the mh-port flag (address and port), and round robin (rr)
#   2  Bytes through the balancer for a 50 MB download: NAT (masquerade) against direct server return (gatewaying)
#   3  Nine long-lived connections through lb1 (DR, mh with mh-port) move to another balancer halfway: lb2 with the
#      same scheduler and sloppy TCP; lb3 with the same scheduler without sloppy TCP; lb2 with round robin
#
# Needs: Docker on a kernel with IPVS (ip_vs, ip_vs_mh). About 5 minutes. Writes out/i5-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
IMG=nicolaka/netshoot:v0.17@sha256:7c6d613e96cbd29bc74f2d1d35035eeb2ec5e7b1cfbbc3277bd697bc3db7b40a
VIP=10.98.1.100
OUT="out/i5-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
x() { local c=$1; shift; docker exec "f-$c" "$@"; }
down() { docker rm -f f-client f-lb1 f-lb2 f-lb3 f-be1 f-be2 f-be3 >/dev/null 2>&1 || true; docker network rm f-lb >/dev/null 2>&1 || true; }
down; trap down EXIT

echo "== 0: Maglev simulation (computed)"
"$PY" i5_maglev.py | tee "$OUT/maglev.txt"

echo "== build"
docker network create --subnet 10.98.0.0/24 f-lb >/dev/null
docker run -d --name f-be1 --hostname be1 --cap-add NET_ADMIN --network f-lb --ip 10.98.0.21 "$IMG" sleep infinity >/dev/null   # loads ip_vs on first use below
docker run --rm --cap-add NET_ADMIN "$IMG" ipvsadm -Ln >/dev/null    # make sure the ip_vs module is loaded before sysctls are set
for i in 1 2 3; do
  sloppy=0; [ $i = 2 ] && sloppy=1
  docker run -d --name f-lb$i --hostname lb$i --cap-add NET_ADMIN --network f-lb --ip 10.98.0.$((i + 1)) \
    --sysctl net.ipv4.ip_forward=1 --sysctl net.ipv4.vs.sloppy_tcp=$sloppy "$IMG" sleep infinity >/dev/null
  x lb$i ip addr add $VIP/32 dev lo
done
for i in 2 3; do docker run -d --name f-be$i --hostname be$i --cap-add NET_ADMIN --network f-lb --ip 10.98.0.2$i "$IMG" sleep infinity >/dev/null; done
docker run -d --name f-client --hostname client --cap-add NET_ADMIN --network f-lb --ip 10.98.0.10 "$IMG" sleep infinity >/dev/null
for i in 1 2 3; do
  docker cp lb_tools.py f-be$i:/lb_tools.py
  x be$i ip addr add $VIP/32 dev lo        # DR: the backend accepts packets for the VIP and answers from it
  docker exec -d f-be$i python3 /lb_tools.py serve 8080
  docker exec -d f-be$i python3 /lb_tools.py echo 8081
done
docker cp lb_tools.py f-client:/lb_tools.py
x client ip route add $VIP/32 via 10.98.0.2
sleep 2
lbsvc() { # lbsvc <lb> <scheduler> <-g|-m> [scheduler flags]: one service per port, all three backends
  local lb=$1 s=$2 fwd=$3 fl=${4:-} p i
  x $lb ipvsadm -C
  for p in 8080 8081; do
    x $lb ipvsadm -A -t $VIP:$p -s "$s" ${fl:+-b $fl}
    for i in 1 2 3; do x $lb ipvsadm -a -t $VIP:$p -r 10.98.0.2$i:$p "$fwd"; done
  done
}
bytes() { x "$1" sh -c 'cat /sys/class/net/eth0/statistics/rx_bytes /sys/class/net/eth0/statistics/tx_bytes' | paste -sd' '; }

echo "== 1: spread of 300 connections"
lbsvc lb1 mh -g
echo "mh $(x client python3 /lb_tools.py many $VIP 8080 300)" | tee "$OUT/spread.txt"
lbsvc lb1 mh -g mh-port
echo "mh-port $(x client python3 /lb_tools.py many $VIP 8080 300)" | tee -a "$OUT/spread.txt"
lbsvc lb1 rr -g
echo "rr $(x client python3 /lb_tools.py many $VIP 8080 300)" | tee -a "$OUT/spread.txt"
x lb1 ipvsadm -Ln | tee "$OUT/ipvs-lb1.txt"

echo "== 2: 50 MB through NAT and through direct server return"
lbsvc lb1 rr -m
for i in 1 2 3; do x be$i ip route add 10.98.0.10/32 via 10.98.0.2; done   # NAT: replies must return through lb1
b0=$(bytes lb1); x client curl -s -o /dev/null -w '%{size_download} %{time_total}\n' http://$VIP:8080/big | tee "$OUT/nat-curl.txt"; b1=$(bytes lb1)
echo "nat lb1_rx_tx_before=$b0 after=$b1" | tee "$OUT/bytes.txt"
for i in 1 2 3; do x be$i ip route del 10.98.0.10/32 via 10.98.0.2; done
lbsvc lb1 rr -g
b0=$(bytes lb1); x client curl -s -o /dev/null -w '%{size_download} %{time_total}\n' http://$VIP:8080/big | tee "$OUT/dsr-curl.txt"; b1=$(bytes lb1)
echo "dsr lb1_rx_tx_before=$b0 after=$b1" | tee -a "$OUT/bytes.txt"

echo "== 3: a long-lived connection moves from lb1 to lb2"
hold_move() { # hold_move <tag> <to-lb> <scheduler on it> [flags]: 9 connections via lb1 (mh, mh-port) move to <to-lb>
  local tag=$1 to=$2 n ip
  lbsvc lb1 mh -g mh-port; lbsvc $to "$3" -g "${4:-}"
  x client ip route replace $VIP/32 via 10.98.0.2
  for n in $(seq 1 9); do x client python3 /lb_tools.py hold $VIP 8081 8 > "$OUT/hold-$tag-$n.json" & done   # one file each:
  # concurrent appends to one file from Windows processes overwrote each other in an earlier run
  sleep 5
  ip=10.98.0.$(( ${to#lb} + 1 ))
  x client ip route replace $VIP/32 via $ip      # the client's next packets reach a balancer that never saw the SYNs
  wait $(jobs -p)   # a bare "wait" can also wait for the tee above, which ends only when this script does
  cat "$OUT"/hold-$tag-*.json > "$OUT/hold-$tag.jsonl"
  echo "$tag $("$PY" -c "import json,sys; c=[json.loads(l) for l in open(sys.argv[1]) if l.strip()]; print(json.dumps({'connections': len(c), 'survived_same_backend': sum(1 for x in c if x['end'] == 'completed' and len(x['backends']) == 1), 'ends': sorted(set(x['end'] for x in c))}))" "$OUT/hold-$tag.jsonl")" | tee -a "$OUT/move.txt"
}
hold_move mh-sloppy lb2 mh mh-port
hold_move mh-strict lb3 mh mh-port
hold_move rr-sloppy lb2 rr

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
d = sys.argv[1]
r = lambda n: open('%s/%s' % (d, n)).read()
sp = {l.split(' ', 1)[0]: json.loads(l.split(' ', 1)[1]) for l in r('spread.txt').splitlines() if l.strip()}
b = {m[0]: [int(v) for v in (m[1] + ' ' + m[2]).split()] for m in re.findall(r'(\w+) lb1_rx_tx_before=(\d+ \d+) after=(\d+ \d+)', r('bytes.txt'))}
through = {k: (v[2] - v[0]) + (v[3] - v[1]) for k, v in b.items()}
mv = {l.split(' ', 1)[0]: json.loads(l.split(' ', 1)[1]) for l in r('move.txt').splitlines() if l.strip()}
mag = r('maglev.txt')
checks = [
  ('simulation: removing 1 of 100 backends moved <= 2% of flows with Maglev and >= 90% with mod N', re.search(r'100\s+maglev\s+\S+\s+\S+\s+(\d+\.\d)%', mag) is not None and float(re.search(r'100\s+maglev\s+\S+\s+\S+\s+(\d+\.\d)%', mag).group(1)) <= 2 and float(re.search(r'100\s+mod N\s+\S+\s+\S+\s+(\d+\.\d)%', mag).group(1)) >= 90),
  ('mh (source address only) sent all 300 connections from one client to one backend', len(sp['mh']) == 1),
  ('mh with mh-port spread them over all 3 backends; rr gave exactly 100 each', len(sp['mh-port']) == 3 and sorted(sp['rr'].values()) == [100, 100, 100]),
  ('both downloads were 50 MB', all(r(f).split()[0] == '50000000' for f in ('nat-curl.txt', 'dsr-curl.txt'))),
  ('NAT: the balancer carried the 50 MB response (>= 100 MB in and out)', through['nat'] >= 100_000_000),
  ('DSR: the balancer carried under 10% of what it carried with NAT', through['dsr'] < 0.1 * through['nat']),
  ('same Maglev scheduler and sloppy TCP: all 9 connections survived the move on their backend', mv['mh-sloppy']['survived_same_backend'] == 9),
  ('same scheduler without sloppy TCP: none survived (the balancer never saw them start)', mv['mh-strict']['survived_same_backend'] == 0),
  ('round robin on the new balancer: at least 3 of 9 broke or changed backend', mv['rr-sloppy']['survived_same_backend'] <= 6),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(bool(ok) for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
