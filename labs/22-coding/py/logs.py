"""L5: log parsing and text processing. Standard library only."""
import heapq
import re
from collections import Counter, defaultdict
from datetime import datetime

# combined log format plus request time in seconds at the end (as nginx's $request_time is often appended)
LINE = re.compile(r'(?P<ip>\S+) \S+ \S+ \[(?P<ts>[^\]]+)\] "(?P<method>\S+) (?P<path>\S+) [^"]*" '
                  r'(?P<status>\d{3}) (?P<size>\d+|-) "[^"]*" "[^"]*" (?P<rt>[\d.]+)$')


def parse(line):
    """Parse one line; returns a dict or None for a malformed line (count them, do not crash)."""
    m = LINE.match(line.strip())
    if not m:
        return None
    d = m.groupdict()
    d["status"] = int(d["status"]); d["rt"] = float(d["rt"])
    d["time"] = datetime.strptime(d["ts"], "%d/%b/%Y:%H:%M:%S %z")
    return d


def summary(lines, top=3):
    """P5-1 Status counts, top paths, p95 request time (nearest-rank), malformed lines. One pass, O(n) time;
    the latencies list is O(n) memory (a histogram would bound it)."""
    status, paths, rts, bad = Counter(), Counter(), [], 0
    for ln in lines:
        r = parse(ln)
        if r is None:
            bad += 1; continue
        status[r["status"]] += 1; paths[r["path"]] += 1; rts.append(r["rt"])
    rts.sort()
    p95 = rts[max(0, -(-95 * len(rts) // 100) - 1)] if rts else None
    return {"status": dict(status), "top_paths": paths.most_common(top), "p95": p95, "malformed": bad}


def errors_per_minute(lines):
    """P5-2 5xx count per minute, as {"HH:MM": n}; minutes without errors are omitted."""
    out = defaultdict(int)
    for ln in lines:
        r = parse(ln)
        if r and r["status"] >= 500:
            out[r["time"].strftime("%H:%M")] += 1
    return dict(out)


def merge_sorted(*streams, key):
    """P5-3 Merge k already-sorted streams (for example per-host logs) into one sorted stream with a heap:
    O(n log k) time, O(k) memory; streams are consumed lazily."""
    return heapq.merge(*streams, key=key)


def group_by_request(lines, field="req"):
    """P5-4 Group structured lines "key=value ..." by a request id, keeping order; lines without the id are
    returned under None."""
    out = defaultdict(list)
    for ln in lines:
        kv = dict(p.split("=", 1) for p in ln.split() if "=" in p)
        out[kv.get(field)].append(ln)
    return dict(out)
