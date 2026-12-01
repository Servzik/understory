"""D6 lab helper (Python standard library only).

  d6.py plan PLAN_JSON
      from `terraform show -json`: resources to create, load balancer types, target group settings
  d6.py crosszone
      per-target shares of traffic with cross-zone load balancing on and off, from the rule AWS documents (each load
      balancer node gets an equal share of clients through DNS and spreads it over the targets in its scope: all
      enabled AZs when on, its own AZ when off), checked against AWS's worked example, then applied to other layouts
"""
import json, sys
from collections import Counter


def cmd_plan(path):
    p = json.load(open(path))
    rcs = [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]
    lbs = sorted(rc["change"]["after"]["load_balancer_type"] for rc in rcs if rc["type"] == "aws_lb")
    tgs = {}
    for rc in rcs:
        if rc["type"] == "aws_lb_target_group":
            a = rc["change"]["after"]
            tgs[a["name"]] = {k: a.get(k) for k in ("protocol", "target_type", "deregistration_delay", "slow_start",
                                                       "load_balancing_algorithm_type", "preserve_client_ip", "proxy_protocol_v2")}
    subnets = {rc["change"]["after"]["name"]: len(rc["change"]["after"].get("subnets") or [])
               for rc in rcs if rc["type"] == "aws_lb"}
    print(json.dumps({"creates": dict(sorted(Counter(rc["type"] for rc in rcs).items())), "total": len(rcs),
                      "load_balancers": lbs, "subnets": subnets, "target_groups": tgs}))


def shares(targets_per_az, cross_zone):
    """Fraction of all traffic each target gets. targets_per_az: list of target counts, one per enabled AZ."""
    nodes = len(targets_per_az); total = sum(targets_per_az); out = []
    for n in targets_per_az:
        if cross_zone:
            out.append(1 / total)
        else:
            out.append((1 / nodes) / n)          # this AZ's node's share, split over its own targets
    return out


def cmd_crosszone():
    doc = {"layout": [2, 8], "on": shares([2, 8], True), "off": shares([2, 8], False)}
    # AWS's example: each of 10 targets 10% with cross-zone on; off: 25% each in AZ A, 6.25% each in AZ B
    doc["match"] = [round(x, 4) for x in doc["on"]] == [0.1, 0.1] and [round(x, 4) for x in doc["off"]] == [0.25, 0.0625]
    other = []
    for layout in ([1, 3], [3, 3, 1], [4, 4, 4]):
        on, off = shares(layout, True), shares(layout, False)
        other.append({"layout": layout, "on": on, "off": off, "max_over_min_off": max(off) / min(off)})
    print(json.dumps({"doc": doc, "other": other}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"plan": cmd_plan, "crosszone": cmd_crosszone}[c](*a)
