"""D9 lab helper (Python standard library only).

  d9.py plan PLAN_JSON
      from `terraform show -json`: resources to create, the primary instance's settings, read replicas
"""
import json, sys
from collections import Counter


def cmd_plan(path):
    p = json.load(open(path))
    rcs = [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]
    prim, reps = None, []
    for rc in rcs:
        if rc["type"] == "aws_db_instance":
            a = rc["change"]["after"]
            if a.get("replicate_source_db"):
                reps.append({"identifier": a["identifier"], "source": a["replicate_source_db"]})
            else:
                prim = {k: a.get(k) for k in ("identifier", "engine", "engine_version", "multi_az", "backup_retention_period")}
                prim["blue_green"] = bool(a.get("blue_green_update") and a["blue_green_update"][0].get("enabled"))
    print(json.dumps({"creates": dict(sorted(Counter(rc["type"] for rc in rcs).items())), "total": len(rcs),
                      "primary": prim, "replicas": reps}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"plan": cmd_plan}[c](*a)
