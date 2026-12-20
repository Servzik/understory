#!/usr/bin/env bash
# I10 lab: two things that make AI training traffic hard for a fabric, on a 4-spine version of the I1 fabric.
# FRR 10.6.2, 4 spines and 4 leaves, eBGP and ECMP; every leaf-spine link shaped to 100 Mbit/s each way, so each leaf
# has 400 Mbit/s of uplinks. RDMA, PFC and DCQCN cannot run here: part B uses TCP with ECN to show the mechanism that
# DCQCN builds on.
#
#   0  ECMP collisions for few large flows (i10_collide.py; computed)
#   A  A ring step: every host sends to the next leaf's host at once (as in ring all-reduce), with 4 and then 16
#      TCP flows per host; the slowest flow decides when the step ends
#   B  Incast: hosts 1, 2 and 3 send 4 flows each to host 4 through a 100 Mbit/s port, while 16 small UDP flows from
#      host1b measure round-trip time; the port's queue is drop-tail, then fq_codel without ECN, then fq_codel with
#      ECN (senders request ECN)
#
# Needs: Docker. About 12 minutes on Docker Desktop for Windows. Writes out/i10-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
source ./fabric.sh
OUT="out/i10-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
trap fabric_down EXIT

echo "== 0: collisions (computed)"
"$PY" i10_collide.py | tee "$OUT/collide.txt"

echo "== build: 4 spines, 4 leaves"
fabric_up "$OUT/cfg" 4 4 bgp
for l in 1 2 3 4; do for p in 1 2 3 4; do [ $l = $p ] || wait_routes leaf$l 172.16.$p.0/24 4 180 || { echo "UNEXPECTED: leaf$l lacks 4-way ECMP"; exit 1; }; done; done
for l in 1 2 3 4; do for s in 1 2 3 4; do shape leaf$l 10.255.$l$s.2 100mbit; shape spine$s 10.255.$l$s.3 100mbit; done; done
for h in host1 host2 host3 host4; do for p in 5201 5202 5203; do fx $h iperf3 -s -D -p $p; done; done
docker cp udp_probe.py f-host4:/udp_probe.py; docker cp udp_probe.py f-host1b:/udp_probe.py
docker exec -d f-host4 python3 /udp_probe.py echo 9000
sleep 1

echo "== A: ring step"
for P in 4 16; do
  for l in 1 2 3 4; do n=$(( l % 4 + 1 )); fx host$l iperf3 -c 172.16.$n.10 -P $P -t 10 -J > "$OUT/ring-P$P-host$l.json" & done
  wait $(jobs -p)   # a bare "wait" can also wait for the tee above, which ends only when this script does
done

echo "== B: incast into host 4"
Q=$(ifname leaf4 172.16.4.2)
incast() { # incast <tag>
  for l in 1 2 3; do fx host$l iperf3 -c 172.16.4.10 -p 520$l -P 4 -t 12 -J > "$OUT/incast-$1-host$l.json" & done
  sleep 3
  fx host1b python3 /udp_probe.py probe 172.16.4.10 9000 16 20 6 > "$OUT/mice-$1.json"
  wait $(jobs -p)   # a bare "wait" can also wait for the tee above, which ends only when this script does
  fx leaf4 tc -s qdisc show dev "$Q" > "$OUT/qdisc-$1.txt"
}
fx leaf4 tc qdisc replace dev "$Q" root tbf rate 100mbit burst 64kb latency 50ms
incast droptail
fx leaf4 sh -c "tc qdisc del dev $Q root; tc qdisc add dev $Q root handle 1: tbf rate 100mbit burst 64kb latency 50ms && tc qdisc add dev $Q parent 1:1 handle 10: fq_codel noecn"
incast fqcodel
fx leaf4 sh -c "tc qdisc del dev $Q root; tc qdisc add dev $Q root handle 1: tbf rate 100mbit burst 64kb latency 50ms && tc qdisc add dev $Q parent 1:1 handle 10: fq_codel ecn"
for l in 1 2 3; do fx host$l ip route replace 172.16.4.0/24 via 172.16.$l.2 features ecn; done
incast ecn

"$PY" - "$OUT" <<'EOF' | tee "$OUT/summary.txt"
import json, re, statistics, sys
d = sys.argv[1]
res = {'ring': {}, 'incast': {}}
for P in (4, 16):
    hosts = {}
    for l in (1, 2, 3, 4):
        j = json.load(open('%s/ring-P%d-host%d.json' % (d, P, l)))
        streams = [s['receiver']['bits_per_second'] / 1e6 for s in j['end']['streams']]
        hosts['host%d' % l] = {'total': round(j['end']['sum_received']['bits_per_second'] / 1e6, 1), 'slowest_flow': round(min(streams), 1)}
    eff = min(h['slowest_flow'] * P / 400 for h in hosts.values())
    res['ring']['P%d' % P] = {'hosts': hosts, 'collective_efficiency': round(eff, 2)}
    print('ring P=%-2d efficiency %.0f%% (slowest flow x flows / 400)  %s' % (P, 100 * eff, hosts))
for tag in ('droptail', 'fqcodel', 'ecn'):
    tot = retx = 0
    for l in (1, 2, 3):
        j = json.load(open('%s/incast-%s-host%d.json' % (d, tag, l)))
        tot += j['end']['sum_received']['bits_per_second'] / 1e6; retx += j['end']['sum_sent']['retransmits']
    mice = [f['rtt_ms_p50'] for f in json.load(open('%s/mice-%s.json' % (d, tag)))['flows'] if f['rtt_ms_p50'] is not None]
    q = open('%s/qdisc-%s.txt' % (d, tag)).read()
    marks = sum(int(x) for x in re.findall(r'ecn_mark (\d+)', q))
    drops = sum(int(x) for x in re.findall(r'dropped (\d+)', q))
    res['incast'][tag] = {'goodput_mbit': round(tot, 1), 'retransmits': retx, 'mice_rtt_p50_ms': round(statistics.median(mice), 2), 'qdisc_dropped': drops, 'ecn_marks': marks}
    print('incast %-8s goodput %.1f Mbit/s, retransmits %d, mice median RTT %.2f ms, qdisc dropped %d, ECN marks %d' % (tag, tot, retx, statistics.median(mice), drops, marks))
json.dump(res, open(d + '/facts.json', 'w'), indent=1)
EOF

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
d = sys.argv[1]
f = json.load(open(d + '/facts.json')); r, i = f['ring'], f['incast']
checks = [
  ('every leaf had 4 ECMP next hops to every other LAN (the build waited for it)', True),
  ('16 flows per host used all 4 uplinks: every host received at least 340 Mbit/s', all(h['total'] >= 340 for h in r['P16']['hosts'].values())),
  ('with 4 flows per host the slowest flow cut the collective below 90% of the uplinks', r['P4']['collective_efficiency'] < 0.9),
  ('drop-tail incast: the mice waited (median RTT >= 10 ms)', i['droptail']['mice_rtt_p50_ms'] >= 10),
  ('fq_codel kept the mice fast (median RTT <= 5 ms)', i['fqcodel']['mice_rtt_p50_ms'] <= 5),
  ('with ECN the port marked instead of dropping: ECN marks > 0 and retransmits under half of fq_codel without ECN', i['ecn']['ecn_marks'] > 0 and i['ecn']['retransmits'] < 0.5 * i['fqcodel']['retransmits']),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(bool(ok) for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q "^FAIL" "$OUT/checks.txt" && exit 1 || exit 0
