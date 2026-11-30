"""Summarise a role log written by `dr.py roles` ("unix_ms host primary|replica|down" per line).

  python roles.py LOGFILE T0_MS
prints JSON: for each host the intervals (ms relative to T0) in which it answered "primary", taken from the first to
the last consecutive "primary" sample; overlap_ms, the total time in which two or more hosts had answered "primary"
in overlapping intervals (a split brain); and, for the first change of primary after T0, the old primary's last
"primary" sample, the new primary's first, and the gap between them (no server accepting writes).
"""
import json, sys

log, t0 = sys.argv[1], int(sys.argv[2])
samples = {}
for line in open(log):
    p = line.split()
    if len(p) == 3:
        samples.setdefault(p[1], []).append((int(p[0]) - t0, p[2]))

intervals = {}
for h, ss in samples.items():
    iv, start, last = [], None, None
    for t, st in ss:
        if st == "primary":
            if start is None:
                start = t
            last = t
        elif start is not None:
            iv.append([start, last]); start = None
    if start is not None:
        iv.append([start, last])
    intervals[h] = iv

overlap = 0
hosts = sorted(intervals)
for i, a in enumerate(hosts):
    for b in hosts[i + 1:]:
        for s1, e1 in intervals[a]:
            for s2, e2 in intervals[b]:
                overlap += max(0, min(e1, e2) - max(s1, s2))

# the primary at T0, and the first other host to become primary after T0
old = next((h for h in hosts for s, e in intervals[h] if s <= 0 <= e), None)
new_first, new_host = None, None
for h in hosts:
    if h == old:
        continue
    for s, e in intervals[h]:
        if s > 0 and (new_first is None or s < new_first):
            new_first, new_host = s, h
old_last = next((e for s, e in intervals.get(old, []) if s <= 0 <= e), None)
print(json.dumps({"intervals": intervals, "overlap_ms": overlap, "old": old, "old_last_ms": old_last,
                  "new": new_host, "new_first_ms": new_first,
                  "gap_ms": (new_first - old_last) if new_first is not None and old_last is not None else None}))
