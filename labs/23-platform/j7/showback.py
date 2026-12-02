"""Showback for one node: allocate its cost to teams by requests, by usage, and by max(request, usage),
and show where the idle cost goes.

Usage: showback.py <pods.json> <usage-samples.json> <node.json> <cpu-capacity-cores>
  pods.json            kubectl get pods -A -o json          (requests come from the pod specs)
  usage-samples.json   a JSON list of metrics.k8s.io PodMetricsList objects, sampled over time
  node.json            kubectl get node -o json             (allocatable memory; reported CPU)
  cpu-capacity-cores   the CPU the node really has (the lab pins it to 4 cores with a cpuset)

Prices are ASSUMPTIONS for the arithmetic, not any provider's price list:
  $0.030 per vCPU-hour and $0.004 per GiB-hour, 730 hours a month.
Inputs (requests, usage, capacity) are measured; costs are computed from them.
"""
import collections, json, sys

CPU_HOUR, GIB_HOUR, HOURS = 0.030, 0.004, 730

def cpu(q):
    q = str(q)
    if q.endswith("n"): return int(q[:-1]) / 1e9
    if q.endswith("u"): return int(q[:-1]) / 1e6
    if q.endswith("m"): return int(q[:-1]) / 1000
    return float(q)

def mem(q):
    q = str(q)
    units = {"Ki": 2**10, "Mi": 2**20, "Gi": 2**30, "Ti": 2**40, "k": 1e3, "M": 1e6, "G": 1e9}
    for u, f in units.items():
        if q.endswith(u): return float(q[:-len(u)]) * f / 2**30
    return float(q) / 2**30

pods_path, usage_path, node_path, cap_cpu = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
pods = json.load(open(pods_path, encoding="utf-8"))["items"]
samples = json.load(open(usage_path, encoding="utf-8"))
node = json.load(open(node_path, encoding="utf-8"))["items"][0]
cap_mem = mem(node["status"]["allocatable"]["memory"])
print(f"node: reported allocatable cpu {node['status']['allocatable']['cpu']} (the host's cores), real cpu {cap_cpu:g} (cpuset); "
      f"allocatable memory {cap_mem:.1f} GiB")

def team(p):
    ns = p["metadata"]["namespace"]
    return ns[5:] if ns.startswith("team-") else "platform (kube-system, metrics, ...)"

req = collections.defaultdict(lambda: [0.0, 0.0])
key = {}
for p in pods:
    if p["status"].get("phase") != "Running":
        continue
    t = team(p)
    key[(p["metadata"]["namespace"], p["metadata"]["name"])] = t
    for c in p["spec"]["containers"]:
        r = c.get("resources", {}).get("requests", {})
        req[t][0] += cpu(r.get("cpu", 0))
        req[t][1] += mem(r.get("memory", 0))

use = collections.defaultdict(lambda: [0.0, 0.0])
for s in samples:
    for item in s["items"]:
        t = key.get((item["metadata"]["namespace"], item["metadata"]["name"]))
        if t is None:
            continue
        for c in item["containers"]:
            use[t][0] += cpu(c["usage"]["cpu"]) / len(samples)
            use[t][1] += mem(c["usage"]["memory"]) / len(samples)

teams = sorted(set(req) | set(use), key=lambda t: (t.startswith("platform"), t))
node_cost = (cap_cpu * CPU_HOUR + cap_mem * GIB_HOUR) * HOURS
print(f"node cost at the assumed prices: ${node_cost:,.2f} a month\n")
print(f"{'team':<38}{'cpu req':>8}{'cpu use':>9}{'max':>7}  {'by requests':>12}{'by usage':>10}{'by max':>9}")

def cost(c, m): return (c * CPU_HOUR + m * GIB_HOUR) * HOURS
tot = collections.Counter()
rows = {}
for t in teams:
    rc, rm = req[t]; uc, um = use[t]
    mc, mm = max(rc, uc), max(rm, um)
    rows[t] = (cost(rc, rm), cost(uc, um), cost(mc, mm), mc, mm)
    tot["req"] += rows[t][0]; tot["use"] += rows[t][1]; tot["max"] += rows[t][2]
    tot["mc"] += mc; tot["mm"] += mm
    print(f"{t:<38}{rc:>8.2f}{uc:>9.2f}{mc:>7.2f}  ${rows[t][0]:>10,.2f}${rows[t][1]:>9,.2f}${rows[t][2]:>8,.2f}")
print(f"{'allocated':<38}{'':>24}  ${tot['req']:>10,.2f}${tot['use']:>9,.2f}${tot['max']:>8,.2f}")
for k, label in (("req", "by requests"), ("use", "by usage"), ("max", "by max")):
    print(f"idle (node cost minus allocated), {label:<12} ${node_cost - tot[k]:>9,.2f}  ({(node_cost - tot[k]) / node_cost:.0%} of the node)")

idle = node_cost - tot["max"]
print(f"\nmax(request, usage) with the idle ${idle:,.2f} spread in proportion to each team's allocation (one common choice):")
for t in teams:
    share = rows[t][2] / tot["max"] if tot["max"] else 0
    print(f"  {t:<38} ${rows[t][2] + idle * share:>9,.2f}")
print("\nreading the reported allocatable CPU instead of the real 4 cores would price the node at "
      f"${(cpu(node['status']['allocatable']['cpu']) * CPU_HOUR + cap_mem * GIB_HOUR) * HOURS:,.2f} a month")
