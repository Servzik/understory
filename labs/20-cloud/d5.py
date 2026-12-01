"""D5 lab helper (Python standard library only).

  d5.py plan PLAN_JSON
      from `terraform show -json`: resources to create, add-ons and the VPC CNI's configuration, Auto Mode settings
  d5.py cni
      a model of the VPC CNI's warm-pool settings, written from its documentation (amazon-vpc-cni-k8s docs
      "eni-and-ip-target.md" and "prefix-and-ip-target.md"), checked against every row of the example tables in those
      documents; rows where a document's own columns disagree are reported, not hidden
  d5.py subnet
      the same model used to ask how many m5.large nodes fit in a subnet before addresses run out, for three settings
      and three pod densities (computed; a model, not EC2's allocator)
  d5.py upgrade FROM TO
      node rollouts for an EKS upgrade from FROM to TO under the two readings of EKS's update page: the control plane
      moves one minor version at a time; kubelets may be up to three minor versions older (its "detailed
      considerations" and the Kubernetes skew policy), or nodes must match before each step (its first step)
"""
import ipaddress, json, math, sys
from collections import Counter

# ---------------------------------------------------------------- plan


def cmd_plan(path):
    p = json.load(open(path))
    rcs = [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]
    addons, cni_conf, auto = [], None, {}
    for rc in rcs:
        a = rc["change"]["after"]
        if rc["type"] == "aws_eks_addon":
            addons.append(a["addon_name"])
            if a["addon_name"] == "vpc-cni" and a.get("configuration_values"):
                cni_conf = json.loads(a["configuration_values"])
        if rc["type"] == "aws_eks_cluster":
            auto = {"compute": bool(a.get("compute_config") and a["compute_config"][0]["enabled"]),
                    "storage": bool(a.get("storage_config") and a["storage_config"][0]["block_storage"][0]["enabled"]),
                    "elb": bool(a.get("kubernetes_network_config") and a["kubernetes_network_config"][0].get("elastic_load_balancing")
                                and a["kubernetes_network_config"][0]["elastic_load_balancing"][0]["enabled"]),
                    "version": a.get("version"), "authentication_mode": a["access_config"][0]["authentication_mode"],
                    "bootstrap_self_managed_addons": a.get("bootstrap_self_managed_addons")}
    print(json.dumps({"creates": dict(sorted(Counter(rc["type"] for rc in rcs).items())), "total": len(rcs),
                      "addons": sorted(addons), "cni_config": cni_conf, "cluster": auto}))


# ---------------------------------------------------------------- the VPC CNI model
# instance data from the documents' own text: t3.small "a maximum of 3 ENIs and 4 IPv4 addresses per ENI" (3 usable
# for pods, the primary address excluded); p3dn.24xlarge shows 49 secondary addresses per ENI. The p3dn's ENI maximum
# is never reached in the tables, so none is applied.
INST = {"t3.small": {"enis": 3, "sec": 3}, "p3dn.24xlarge": {"enis": None, "sec": 49}, "m5.large": {"enis": 3, "sec": 9}}


def secondary_mode(inst, pods, warm_eni=None, warm_ip=None, min_ip=None):
    """Attached ENIs and secondary IPs. WARM_ENI_TARGET keeps that many whole ENIs free beyond those holding pods;
    WARM_IP_TARGET/MINIMUM_IP_TARGET (which override it) keep max(pods + warm, minimum) addresses."""
    i = INST[inst]; sec = i["sec"]; cap = i["enis"]
    if warm_ip is not None or min_ip is not None:
        ips = max(pods + (warm_ip or 0), min_ip or 0)
        if cap:
            ips = min(ips, cap * sec)
        enis = max(1, math.ceil(ips / sec))
    else:
        enis = math.ceil(pods / sec) + (1 if warm_eni is None else warm_eni)
        if cap:
            enis = min(enis, cap)
        enis = max(enis, 1)
        ips = enis * sec
    return {"enis": enis, "ips": ips, "unused": ips - pods}


def prefix_mode(inst, pods, warm_prefix=None, warm_ip=None, min_ip=None):
    """Attached /28 prefixes. WARM_PREFIX_TARGET keeps that many whole prefixes free beyond those holding pods;
    WARM_IP_TARGET/MINIMUM_IP_TARGET override it, rounded up to whole prefixes."""
    if warm_ip is not None or min_ip is not None:
        prefixes = max(1, math.ceil(max(pods + (warm_ip or 0), min_ip or 0) / 16))
    else:
        prefixes = math.ceil(pods / 16) + (1 if warm_prefix is None else warm_prefix)
    return {"prefixes": prefixes, "unused": prefixes * 16 - pods}


# (instance, WARM_ENI_TARGET, WARM_IP_TARGET, MINIMUM_IP_TARGET, pods, ENIs, secondary IPs, unused) - the document's table
SEC_TABLE = [("t3.small", 1, None, None, 0, 1, 3, 3), ("t3.small", 1, None, None, 5, 3, 9, 4), ("t3.small", 1, None, None, 9, 3, 9, 0),
             ("t3.small", None, 1, 1, 0, 1, 1, 1), ("t3.small", None, 1, 1, 5, 2, 6, 1), ("t3.small", None, 1, 1, 9, 3, 9, 0),
             ("t3.small", None, 2, 5, 0, 2, 5, 5), ("t3.small", None, 2, 5, 5, 3, 7, 2), ("t3.small", None, 2, 5, 9, 3, 9, 0),
             ("p3dn.24xlarge", 1, None, None, 0, 1, 49, 49), ("p3dn.24xlarge", 1, None, None, 3, 2, 98, 95),
             ("p3dn.24xlarge", 1, None, None, 95, 3, 147, 52),
             ("p3dn.24xlarge", None, 5, 10, 0, 1, 10, 10), ("p3dn.24xlarge", None, 5, 10, 7, 1, 12, 5),
             ("p3dn.24xlarge", None, 5, 10, 15, 1, 20, 5), ("p3dn.24xlarge", None, 5, 10, 45, 2, 50, 5)]
# (instance, WARM_PREFIX_TARGET, WARM_IP_TARGET, MINIMUM_IP_TARGET, pods, attached prefixes, unused IPs, prefixes implied
#  by the row's other columns) - the document's table; the last field is what "Prefixes per ENI" adds up to
PRE_TABLE = [("t3.small", 1, None, None, 0, 1, 16, 1), ("t3.small", 1, None, None, 5, 2, 27, 2), ("t3.small", 1, None, None, 16, 2, 16, 2),
             ("t3.small", 1, None, None, 17, 3, 31, 3), ("t3.small", 1, None, None, 58, 5, 22, 5),
             ("t3.small", None, 1, 1, 0, 1, 16, 1), ("t3.small", None, 1, 1, 5, 1, 11, 1), ("t3.small", None, 1, 1, 17, 2, 15, 2),
             ("t3.small", None, 1, 1, 58, 4, 6, 4),
             ("t3.small", None, 7, 20, 0, 1, 16, 2), ("t3.small", None, 7, 20, 5, 2, 27, 2), ("t3.small", None, 7, 20, 17, 2, 15, 2),
             ("t3.small", None, 7, 20, 58, 5, 22, 5),
             ("p3dn.24xlarge", 1, None, None, 0, 1, 16, 1), ("p3dn.24xlarge", 1, None, None, 3, 2, 29, 2),
             ("p3dn.24xlarge", 1, None, None, 95, 7, 17, 7),
             ("p3dn.24xlarge", None, 5, 10, 0, 1, 16, 1), ("p3dn.24xlarge", None, 5, 10, 7, 1, 9, 1),
             ("p3dn.24xlarge", None, 5, 10, 15, 2, 17, 2), ("p3dn.24xlarge", None, 5, 10, 45, 4, 19, 4)]


def cmd_cni():
    sec = []
    for inst, we, wi, mi, pods, enis, ips, unused in SEC_TABLE:
        m = secondary_mode(inst, pods, we, wi, mi)
        sec.append({"row": "%s WARM_ENI=%s WARM_IP=%s MIN_IP=%s pods=%d" % (inst, we, wi, mi, pods),
                    "doc": [enis, ips, unused], "model": [m["enis"], m["ips"], m["unused"]],
                    "match": [enis, ips, unused] == [m["enis"], m["ips"], m["unused"]]})
    pre = []
    for inst, wp, wi, mi, pods, att, unused, implied in PRE_TABLE:
        m = prefix_mode(inst, pods, wp, wi, mi)
        pre.append({"row": "%s WARM_PREFIX=%s WARM_IP=%s MIN_IP=%s pods=%d" % (inst, wp, wi, mi, pods),
                    "doc": [att, unused], "model": [m["prefixes"], m["unused"]], "doc_consistent": att == implied,
                    "match": [att, unused] == [m["prefixes"], m["unused"]]})
    print(json.dumps({"secondary": sec, "prefix": pre,
                      "sec_match": sum(r["match"] for r in sec), "sec_rows": len(sec),
                      "pre_match": sum(r["match"] for r in pre), "pre_rows": len(pre),
                      "pre_inconsistent": [r["row"] for r in pre if not r["doc_consistent"]],
                      "pre_mismatch_all_inconsistent": all(not r["doc_consistent"] for r in pre if not r["match"])}))


# ---------------------------------------------------------------- subnet exhaustion (computed with the model)


def fit_nodes(cidr, pods, setting):
    """Add m5.large nodes until the subnet cannot hold the next one. Addresses: each attached ENI's primary address,
    plus secondary addresses (lowest free first), or whole aligned /28 prefixes (lowest fully free block). AWS reserves
    the first four addresses and the last (D1)."""
    net = ipaddress.ip_network(cidr); n = net.num_addresses
    used = bytearray(n)
    for k in (0, 1, 2, 3, n - 1):
        used[k] = 1
    nodes = 0
    while True:
        if setting == "prefix":
            m = prefix_mode("m5.large", pods, warm_prefix=1)
            enis = math.ceil(m["prefixes"] / INST["m5.large"]["sec"])   # 9 prefix slots per ENI
            need_ind, need_pre = enis, m["prefixes"]
        elif setting == "warm-ip":
            m = secondary_mode("m5.large", pods, warm_ip=2, min_ip=pods + 2)
            enis, need_ind, need_pre = m["enis"], m["enis"] + m["ips"], 0
        else:
            m = secondary_mode("m5.large", pods)
            enis, need_ind, need_pre = m["enis"], m["enis"] + m["ips"], 0
        trial = bytearray(used)
        blocks = []
        for b in range(0, n, 16):
            if len(blocks) == need_pre:
                break
            if not any(trial[b:b + 16]):
                blocks.append(b)
                for k in range(b, b + 16):
                    trial[k] = 1
        if len(blocks) < need_pre:
            break
        got = 0
        for k in range(n):
            if got == need_ind:
                break
            if not trial[k]:
                trial[k] = 1; got += 1
        if got < need_ind:
            break
        used = trial; nodes += 1
    return {"nodes": nodes, "pods": nodes * pods, "addresses_used": sum(used) - 5}


def cmd_subnet():
    out = []
    for cidr in ("10.0.0.0/24", "10.0.0.0/20"):
        for pods in (10, 20, 29):
            row = {"subnet": cidr, "pods_per_node": pods}
            for s in ("default", "warm-ip", "prefix"):
                row[s] = fit_nodes(cidr, pods, s)
            out.append(row)
        # prefix mode's reason to exist: pod density (110 pods per node is the EKS cap for instances under 30 vCPUs, D1)
        out.append({"subnet": cidr, "pods_per_node": 110, "prefix": fit_nodes(cidr, 110, "prefix")})
    per = {}
    for pods in (10, 20, 29):
        d = secondary_mode("m5.large", pods); w = secondary_mode("m5.large", pods, warm_ip=2, min_ip=pods + 2)
        pm = prefix_mode("m5.large", pods, warm_prefix=1)
        per[pods] = {"default": d["enis"] + d["ips"], "warm-ip": w["enis"] + w["ips"], "prefix": 1 + 16 * pm["prefixes"]}
    print(json.dumps({"rows": out, "addresses_per_node": per}))


# ---------------------------------------------------------------- upgrades


def cmd_upgrade(frm, to):
    major, a = frm.split("."); b = int(to.split(".")[1]); a = int(a)
    cp, nodes, steps, rollouts = a, a, [], 0
    while cp < b:
        nxt = cp + 1
        if nxt - nodes > 3:                    # the next control plane step would leave kubelets 4 minors behind
            nodes = cp; rollouts += 1
            steps.append("nodes to %s.%d" % (major, cp))
        cp = nxt
        steps.append("control plane to %s.%d" % (major, cp))
    if nodes < b:
        nodes = b; rollouts += 1
        steps.append("nodes to %s.%d" % (major, b))
    # EKS's update page also says, in its first step, that managed and Fargate nodes MUST be on the control plane's minor
    # version before the control plane is updated: under that reading every control plane step needs a node rollout
    strict = []
    for v in range(a + 1, b + 1):
        strict += ["control plane to %s.%d" % (major, v), "nodes to %s.%d" % (major, v)]
    print(json.dumps({"from": frm, "to": to, "control_plane_steps": b - a, "node_rollouts": rollouts,
                      "strict_node_rollouts": b - a, "steps": steps, "strict_steps": strict}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"plan": cmd_plan, "cni": cmd_cni, "subnet": cmd_subnet, "upgrade": cmd_upgrade}[c](*a)
