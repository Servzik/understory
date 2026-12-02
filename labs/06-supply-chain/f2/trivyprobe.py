"""Summarise a `trivy config --format json` report read from stdin.

Usage: ... | trivyprobe.py list <label>                 print every failing check ID and title
       ... | trivyprobe.py <caught|missed> <label> <ID>  check one ID; exit 1 if not as expected
"""
import json, sys

mode, label, *ids = sys.argv[1:]
d = json.loads(sys.stdin.read())
fails = {}
for r in d.get("Results") or []:
    for m in r.get("Misconfigurations") or []:
        if m.get("Status") == "FAIL":
            fails.setdefault(m["ID"], m["Title"])
if mode == "list":
    for k, v in sorted(fails.items()):
        print(f"{label}: {k} {v}")
    sys.exit(0)
got = "caught" if ids[0] in fails else "missed"
print(f"{label:<36} {got:<7} {ids[0]} (failing check IDs: {len(fails)})")
if got != mode:
    print(f"UNEXPECTED: wanted {mode}", file=sys.stderr)
    sys.exit(1)
