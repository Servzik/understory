"""Summarise the API server's admission metrics, or the difference between two snapshots.

Usage: admission_metrics.py snapshot > before.json        (reads `kubectl get --raw /metrics` on stdin)
       admission_metrics.py diff before.json after.json  (prints calls and mean latency per webhook/policy)
"""
import json, re, sys

FAMILIES = {
    "apiserver_admission_webhook_admission_duration_seconds": "name",
    "apiserver_validating_admission_policy_check_duration_seconds": "policy",
    "apiserver_mutating_admission_policy_check_duration_seconds": "policy",
}

def snapshot(text):
    out = {}
    for line in text.splitlines():
        m = re.match(r'^(\w+)_(sum|count)\{(.*)\} (\S+)$', line)
        if not m or m.group(1) not in FAMILIES:
            continue
        labels = dict(re.findall(r'(\w+)="([^"]*)"', m.group(3)))
        key = f"{m.group(1).split('_')[1]}:{labels.get(FAMILIES[m.group(1)], '?')}"
        out.setdefault(key, {"sum": 0.0, "count": 0.0})[m.group(2)] += float(m.group(4))
    return out

if sys.argv[1] == "snapshot":
    json.dump(snapshot(sys.stdin.read()), sys.stdout)
else:
    a, b = (json.load(open(f, encoding="utf-8")) for f in sys.argv[2:4])
    for k in sorted(b):
        dc = b[k]["count"] - a.get(k, {}).get("count", 0)
        ds = b[k]["sum"] - a.get(k, {}).get("sum", 0)
        if dc > 0:
            print(f"  {k:<62} calls {int(dc):>4}  mean {1000 * ds / dc:7.2f} ms")
