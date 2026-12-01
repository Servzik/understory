"""D10 lab helper (Python standard library only).

  d10.py plan PLAN_JSON
      from `terraform show -json`: resources to create, Auto Scaling groups by Region, global table replicas,
      failover records
  d10.py compute
      static stability (capacity to pre-provision for N AZs), availability of serial and redundant dependencies (the
      whitepaper's product rule, with its caveat that the result is a rough estimate), and the quota a standby Region
      needs to take the whole load
  d10.py analogue LOGFILE
      the AZ-loss analogue's results, with the utilisation each run had after losing one of three zones
"""
import json, math, re, sys
from collections import Counter


def cmd_plan(path):
    p = json.load(open(path))
    rcs = [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]
    asgs = {}
    for rc in rcs:
        if rc["type"] == "aws_autoscaling_group":
            a = rc["change"]["after"]
            asgs[rc["name"]] = {"min": a["min_size"], "desired": a["desired_capacity"], "max": a["max_size"],
                                "subnets": len(a.get("vpc_zone_identifier") or []), "desired_within": a["min_size"] <= a["desired_capacity"] <= a["max_size"]}
    reps = [r["region_name"] for rc in rcs if rc["type"] == "aws_dynamodb_table" for r in rc["change"]["after"].get("replica", [])]
    fo = sorted(rc["change"]["after"]["failover_routing_policy"][0]["type"] for rc in rcs if rc["type"] == "aws_route53_record")
    print(json.dumps({"creates": dict(sorted(Counter(rc["type"] for rc in rcs).items())), "total": len(rcs),
                      "asgs": asgs, "replicas": reps, "failover": fo}))


def cmd_compute():
    need = 4                                   # instances the load needs
    stat = []
    for n in (2, 3, 4, 6):
        per_az = math.ceil(need / (n - 1))
        stat.append({"azs": n, "per_az": per_az, "total": per_az * n, "lean": need, "extra": per_az * n / need - 1,
                     "max_utilisation": round((n - 1) / n, 3)})
    avail = []
    for label, a in (("one dependency at 99.9%", 0.999), ("three serial dependencies at 99.9%", 0.999 ** 3),
                     ("three serial dependencies at 99.99%", 0.9999 ** 3),
                     ("two redundant copies at 99.9%", 1 - (1 - 0.999) ** 2),
                     ("two redundant copies at 99%", 1 - (1 - 0.99) ** 2)):
        avail.append({"case": label, "availability": a, "minutes_per_year": round((1 - a) * 525960, 1)})
    vcpu = 2                                   # m7g.large: 2 vCPUs (EC2 general purpose specifications)
    quota = {"standby_instances": 3, "full_load_instances": 6, "vcpus_per_instance": vcpu,
             "standby_vcpus": 3 * vcpu, "needed_vcpus_after_failover": 6 * vcpu}
    print(json.dumps({"static": stat, "availability": avail, "quota": quota}))


def cmd_analogue(path):
    runs, cur = [], None
    for line in open(path):
        m = re.match(r"RATE (\d+)", line)
        if m:
            cur = {"rate": int(m.group(1))}; runs.append(cur); continue
        if line.startswith("{") and cur is not None:
            d = json.loads(line); cur[d["phase"]] = d
    for r in runs:
        r["utilisation_before"] = round(r["rate"] / 300, 2)    # three zones of about 100 requests a second
        r["utilisation_after"] = round(r["rate"] / 200, 2)     # two left
    print(json.dumps({"runs": runs}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"plan": cmd_plan, "compute": cmd_compute, "analogue": cmd_analogue}[c](*a)
