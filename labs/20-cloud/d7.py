"""D7 lab helper (Python standard library only).

  d7.py plan PLAN_JSON
      from `terraform show -json`: resources to create, Route 53 records by routing policy, the apex record's type
  d7.py failover RESULTS_FILE
      a model of DNS failover time from the documented pieces (a health check every I seconds, N consecutive failures,
      then the new answer reaches a client once the old one leaves its resolver's cache, up to the TTL later), checked
      against the analogue's measurements in RESULTS_FILE, then applied to Route 53's documented settings
  d7.py invalidation
      invalidation paths per month for three ways of shipping changed files, against CloudFront's 1,000 free paths
      per month per account (documentation); counts only, no prices
"""
import json, re, sys
from collections import Counter


def cmd_plan(path):
    p = json.load(open(path))
    rcs = [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]
    pol = Counter()
    apex = None
    for rc in rcs:
        if rc["type"] == "aws_route53_record":
            a = rc["change"]["after"]
            kind = ("failover" if a.get("failover_routing_policy") else "weighted" if a.get("weighted_routing_policy")
                    else "latency" if a.get("latency_routing_policy") else "simple")
            pol[kind] += 1
            if a["name"] == "lab-example.com":
                apex = {"type": a["type"], "alias": bool(a.get("alias")), "ttl": a.get("ttl")}
    print(json.dumps({"creates": dict(sorted(Counter(rc["type"] for rc in rcs).items())), "total": len(rcs),
                      "records_by_policy": dict(sorted(pol.items())), "apex": apex}))


def window(I, N, T):
    # detection: the first failed probe comes up to I after the failure, so N failures take between (N-1)*I and N*I;
    # then a resolver that cached the old answer just before the switch keeps it for up to T more
    return {"detect_min": (N - 1) * I, "detect_max": N * I, "client_min": (N - 1) * I, "client_max": N * I + T}


def cmd_failover(path):
    runs = []
    for line in open(path):
        m = re.search(r"interval=(\S+) threshold=(\S+) ttl=(\S+) detect=(\S+) client=(\S+) cache=(\S+)", line)
        if m:
            I, N, T, d, c, k = (float(x) for x in m.groups())
            w = window(I, N, T)
            slack = 0.6   # probe timeout (0.5 s) and the client's 0.2 s polling
            runs.append({"interval": I, "threshold": N, "ttl": T, "detect": d, "client": c, "cache": k, "model": w,
                         "within": w["detect_min"] - slack <= d <= w["detect_max"] + slack and w["client_min"] - slack <= c <= w["client_max"] + slack})
    r53 = []
    for I, N, T, label in ((30, 3, 60, "standard checks, default threshold, TTL 60"), (10, 3, 60, "fast checks"),
                           (10, 1, 60, "fast checks, threshold 1"), (30, 3, 300, "standard checks, TTL 300")):
        r53.append({"case": label, "interval": I, "threshold": N, "ttl": T, **window(I, N, T)})
    print(json.dumps({"runs": runs, "route53": r53}))


def cmd_invalidation():
    deploys, changed = 20, 200
    cases = {"invalidate every changed file": deploys * changed, "one /* wildcard per deploy": deploys * 1,
             "versioned file names (no invalidation)": 0}
    print(json.dumps({"deploys_per_month": deploys, "files_changed_per_deploy": changed, "free_paths": 1000,
                      "cases": {k: {"paths": v, "billable": max(0, v - 1000)} for k, v in cases.items()}}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"plan": cmd_plan, "failover": cmd_failover, "invalidation": cmd_invalidation}[c](*a)
