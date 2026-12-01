"""D8 lab helper (Python standard library only).

  d8.py plan PLAN_JSON
      from `terraform show -json`: resources to create, the EBS volumes, the EFS file system
  d8.py durability
      what 99.999999999% annual durability and 99.99% availability mean as numbers (arithmetic, labelled computed)
  d8.py ebs
      EBS performance from AWS's documented figures: the gp2 burst formula checked against every row of the gp2
      example table, gp3 limits for a few sizes, and an m5.large's own EBS limits against a volume's
"""
import json, math, sys
from collections import Counter


def cmd_plan(path):
    p = json.load(open(path))
    rcs = [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]
    vols = {rc["name"]: {k: rc["change"]["after"].get(k) for k in ("type", "size", "iops", "throughput")}
            for rc in rcs if rc["type"] == "aws_ebs_volume"}
    efs = [{k: rc["change"]["after"].get(k) for k in ("performance_mode", "throughput_mode")} for rc in rcs if rc["type"] == "aws_efs_file_system"]
    print(json.dumps({"creates": dict(sorted(Counter(rc["type"] for rc in rcs).items())), "total": len(rcs),
                      "volumes": vols, "efs": efs}))


def cmd_durability():
    lines = []
    loss = 1e-11                     # 1 - 0.99999999999, written exactly
    for n in (10_000, 10_000_000, 1_000_000_000):
        per_year = n * loss
        lines.append("%13s objects: expected objects lost per year %.0e, i.e. one every %s years on average"
                     % ("{:,}".format(n), per_year, "{:,.0f}".format(1 / per_year)))
    down = (1 - 0.9999) * 365.25 * 24 * 60
    lines.append("99.99%% availability: up to %.1f minutes a year when requests may fail; the data is not lost" % down)
    lines.append("not covered by durability: your own deletes and overwrites (versioning, Object Lock), bad writes from "
                 "your application, loss of access to a Region (replication), account compromise")
    print(json.dumps({"lines": lines, "per_year_10m": 10_000_000 * loss, "down_minutes": down}))


CREDITS = 5_400_000          # gp2: initial and maximum I/O credit balance
# AWS's gp2 table: size (GiB), baseline IOPS, burst seconds at 3,000 IOPS, seconds to refill an empty balance
GP2_TABLE = [(33.33, 100, 1862, 54000), (100, 300, 2000, 18000), (334, 1002, 2703, 5389), (750, 2250, 7200, 2400),
             (1000, 3000, None, None), (5334, 16000, None, None)]


def gp2(size):
    base = min(max(100, 3 * math.ceil(size)), 16000) if size > 33.33 else 100
    if base >= 3000:
        return base, None, None
    return base, round(CREDITS / (3000 - base)), round(CREDITS / base)   # credits earned at the baseline rate


def gp3_max(size):
    # documented: baseline 3,000 IOPS and 125 MiB/s; up to 500 IOPS per GiB, max 80,000; 0.25 MiB/s per IOPS, max 2,000
    iops = min(80000, max(3000, 500 * size))
    return iops, min(2000, max(125, 0.25 * iops))


def cmd_ebs():
    lines, ok = [], True
    for size, base, burst, refill in GP2_TABLE:
        b, d, r = gp2(size)
        match = (b, d, r) == (base, burst, refill)
        ok &= match
        lines.append("gp2 %6s GiB: baseline %5d IOPS, burst %s s, refill %s s   (AWS's table: %d, %s, %s)%s"
                     % (size, b, d, r, base, burst, refill, "" if match else "  MISMATCH"))
    for size in (8, 50, 160, 1000):
        i, t = gp3_max(size)
        lines.append("gp3 %6d GiB: baseline 3000 IOPS and 125 MiB/s; at most %d IOPS and %d MiB/s" % (size, i, t))
    # m5.large (EC2 documentation): baseline / maximum EBS IOPS 3,600 / 18,750 (16 KiB I/O), throughput 81.25 / 593.75
    # MB/s (128 KiB I/O); the maximum is available for 30 minutes at least once every 24 hours
    vol_iops, inst_base, inst_max = 16000, 3600, 18750
    lines.append("m5.large with a gp3 volume provisioned at %d IOPS: the instance allows %d IOPS for up to 30 minutes, "
                 "then %d: the volume can deliver at most %d%% of what it was provisioned for, sustained"
                 % (vol_iops, inst_max, inst_base, 100 * inst_base / vol_iops))
    print(json.dumps({"lines": lines, "ok": ok, "rows": len(GP2_TABLE), "sustained_share": inst_base / vol_iops}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"plan": cmd_plan, "durability": cmd_durability, "ebs": cmd_ebs}[c](*a)
