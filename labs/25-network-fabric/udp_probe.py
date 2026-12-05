"""Part I: measure loss per flow with UDP probes (standard library only).

  python udp_probe.py echo PORT                          echo every datagram back to its sender
  python udp_probe.py probe DEST PORT FLOWS PPS SECONDS  send from FLOWS source ports, PPS packets/s per flow
The probe prints one JSON object: for every flow (source port) the packets sent and lost, the wall-clock
times of the first and last lost packet, and the median and 99th-percentile round-trip time of the echoes. A packet
counts as lost when no echo arrives within 1 s. Different source ports hash onto different ECMP paths, so a set of
flows samples every path of a fabric.
"""
import json, select, socket, sys, time

mode = sys.argv[1]
if mode == 'echo':
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(('0.0.0.0', int(sys.argv[2])))
    while True:
        data, addr = s.recvfrom(2048)
        s.sendto(data, addr)

dest, port, flows, pps, secs = sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), float(sys.argv[5]), float(sys.argv[6])
socks = []
for i in range(flows):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.bind(('0.0.0.0', 41000 + i))
    s.setblocking(False)
    socks.append(s)
sent = [dict() for _ in range(flows)]          # seq -> send time
got = [set() for _ in range(flows)]
rtts = [[] for _ in range(flows)]
interval = 1.0 / pps
t0 = time.time(); seq = 0; nxt = t0
while True:
    now = time.time()
    if now >= nxt and now - t0 < secs:
        for i, s in enumerate(socks):
            s.sendto(b'%d %d' % (i, seq), (dest, port))
            sent[i][seq] = now
        seq += 1; nxt += interval
    if now - t0 >= secs + 1.0:
        break
    r, _, _ = select.select(socks, [], [], max(0.0, min(nxt - time.time(), 0.01)))
    for s in r:
        try:
            while True:
                data, _ = s.recvfrom(2048)
                i, q = map(int, data.split())
                got[i].add(q)
                rtts[i].append(time.time() - sent[i][q])
        except BlockingIOError:
            pass
res = {'start': t0, 'pps_per_flow': pps, 'flows': []}
for i in range(flows):
    lost = sorted(q for q in sent[i] if q not in got[i])
    rt = sorted(rtts[i]); pct = lambda p: round(rt[min(len(rt) - 1, int(p * len(rt)))] * 1000, 3) if rt else None
    res['flows'].append({'sport': 41000 + i, 'sent': len(sent[i]), 'lost': len(lost),
                         'first_lost': sent[i][lost[0]] if lost else None, 'last_lost': sent[i][lost[-1]] if lost else None,
                         'rtt_ms_p50': pct(0.5), 'rtt_ms_p99': pct(0.99)})
print(json.dumps(res))
