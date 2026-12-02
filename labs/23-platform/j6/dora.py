"""Compute DORA's five software delivery metrics from a deployment event log, and show how two common
"improvements" move the numbers without improving delivery.

Usage: dora.py <events.csv>
The log in j6/events.csv is SYNTHETIC (invented for the lab, four weeks of one service); every number this
script prints is computed from it. Definitions follow dora.dev (five-metric model):
  change lead time               commit to deployed in production (here: first commit of the change)
  deployment frequency           deployments per period
  change fail rate               share of deployments that needed immediate intervention
  failed deployment recovery     time from a failed deployment to recovery
  deployment rework rate         share of deployments that were unplanned, made because of an incident
"""
import csv, datetime as dt, statistics, sys

def load(path):
    rows = list(csv.DictReader(open(path, encoding="utf-8")))
    p = lambda s: dt.datetime.fromisoformat(s) if s else None
    for r in rows:
        r["commit"], r["deployed"], r["recovered"] = p(r["first_commit_utc"]), p(r["deployed_utc"]), p(r["recovered_utc"])
    return rows

def metrics(rows, weeks=4):
    lead = [(r["deployed"] - r["commit"]).total_seconds() / 3600 for r in rows]
    failed = [r for r in rows if r["needed_intervention"] == "yes"]
    rec = [(r["recovered"] - r["deployed"]).total_seconds() / 60 for r in failed]
    return {
        "deployments per week": len(rows) / weeks,
        "change lead time, median hours": statistics.median(lead),
        "change fail rate": len(failed) / len(rows),
        "failed deployment recovery, median minutes": statistics.median(rec) if rec else 0,
        "deployment rework rate": sum(r["unplanned"] == "yes" for r in rows) / len(rows),
    }

def show(title, m):
    print(title)
    for k, v in m.items():
        print(f"  {k:<44} {v:.2f}" if isinstance(v, float) else f"  {k:<44} {v}")

rows = load(sys.argv[1])
show(f"Baseline: {len(rows)} deployments over 4 weeks (synthetic log)", metrics(rows))

# Gaming 1: split every planned deployment into three (code, config, feature-flag flip), same changes.
split = []
for r in rows:
    split.append(r)
    if r["unplanned"] == "no" and r["needed_intervention"] == "no":
        for _ in range(2):
            split.append(dict(r, needed_intervention="no", unplanned="no"))
show("Gaming 1: each healthy planned deploy split into three, no change in what ships", metrics(split))

# Gaming 2: call a rollback "not a failure" because it was automated.
relabel = [dict(r, needed_intervention="no") if r["needed_intervention"] == "yes" else r for r in rows]
show("Gaming 2: failed deployments relabelled as successful because the rollback was automatic", metrics(relabel))
