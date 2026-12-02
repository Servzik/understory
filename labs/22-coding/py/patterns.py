"""L11: the data-structure and algorithm patterns that show up in infrastructure rounds."""
import heapq
from collections import defaultdict, deque


def first_duplicate(items):
    """P11-1 Hash map/set: the first item seen twice, or None. O(n) time, O(n) memory."""
    seen = set()
    for x in items:
        if x in seen:
            return x
        seen.add(x)
    return None


def top_k(counts, k):
    """P11-2 Heap: the k largest (value, key) pairs from {key: value}, largest first. O(n log k)."""
    return [(key, v) for v, key in heapq.nlargest(k, ((v, key) for key, v in counts.items()))]


def merge_intervals(intervals):
    """P11-3 Intervals: merge overlapping or touching [start, end] windows (maintenance windows, outages).
    O(n log n)."""
    out = []
    for s, e in sorted(intervals):
        if out and s <= out[-1][1]:
            out[-1][1] = max(out[-1][1], e)
        else:
            out.append([s, e])
    return out


def deploy_order(deps):
    """P11-4 Graph: an order in which to start services so each starts after its dependencies (Kahn's topological
    sort). deps: {service: [services it needs]}. Raises ValueError naming the cycle's members if there is one.
    O(V + E). Ties are broken alphabetically so the answer is deterministic."""
    nodes = set(deps) | {d for ds in deps.values() for d in ds}
    indeg = {n: 0 for n in nodes}; users = defaultdict(list)
    for s, ds in deps.items():
        for d in ds:
            indeg[s] += 1; users[d].append(s)
    ready = sorted(n for n in nodes if indeg[n] == 0); q = deque(ready); out = []
    while q:
        n = q.popleft(); out.append(n)
        for u in sorted(users[n]):
            indeg[u] -= 1
            if indeg[u] == 0:
                q.append(u)
    if len(out) != len(nodes):
        raise ValueError("cycle among: %s" % sorted(n for n in nodes if indeg[n] > 0))
    return out


def max_in_window(timestamps, window):
    """P11-5 Sliding window: the largest number of events in any window of `window` seconds (events sorted).
    Two pointers, O(n)."""
    best = lo = 0
    for hi, t in enumerate(timestamps):
        while t - timestamps[lo] >= window:
            lo += 1
        best = max(best, hi - lo + 1)
    return best
