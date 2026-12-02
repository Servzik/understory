"""Print PolicyReport results for a namespace: kind, name, policy, result, how it was produced, message.

Usage: kubectl get policyreports -n NS -o json | reports.py [policy-name]
"""
import json, sys

want = sys.argv[1] if len(sys.argv) > 1 else None
rows = []
for r in json.load(sys.stdin)["items"]:
    s = r["scope"]
    for x in r.get("results", []):
        if want and x["policy"] != want:
            continue
        rows.append(f"{s['kind']:<11} {s['name']:<32} {x['policy']:<18} {x['result']:<5} "
                    f"{x.get('properties', {}).get('process', ''):<16} {x.get('message', '')[:70]}")
print("\n".join(sorted(rows)) if rows else "(no results)")
