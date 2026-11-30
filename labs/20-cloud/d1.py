"""D1 lab helper (Python standard library only).

  d1.py cidr OUTPUTS_JSON VPC_CIDR
      check the CIDR plans that Terraform computed (terraform output -json): every subnet inside the VPC, no two
      overlapping, the addresses AWS leaves usable (size - 5, the AWS documentation's reserved addresses), and the
      addresses skipped for alignment between the first and the last subnet; the IPv6 /64s inside their /56
  d1.py plan PLAN_JSON VPC_CIDR
      from `terraform show -json PLAN`: resources to create by type, and the planned IPv4 subnets checked like above
  d1.py eks
      max pods per node from the documented formula against the documented values; how many nodes fit in a /19
      with individual secondary IPs and with /28 prefixes; and a seeded simulation of a fragmented subnet
"""
import ipaddress, json, math, random, sys
from collections import Counter

RESERVED = 5  # AWS reserves the first four addresses and the last one in every subnet (VPC user guide)


def check(cidrs, vpc):
    vpc = ipaddress.ip_network(vpc)
    nets = [ipaddress.ip_network(c) for c in cidrs]
    outside = [str(n) for n in nets if not n.subnet_of(vpc)]
    overlaps = [(str(a), str(b)) for i, a in enumerate(nets) for b in nets[i + 1:] if a.overlaps(b)]
    inside = sorted((n for n in nets if n.subnet_of(vpc)), key=lambda n: int(n.network_address))
    span_end = max((int(n.broadcast_address) for n in inside), default=int(vpc.network_address) - 1)
    used = sum(n.num_addresses for n in inside) if not overlaps else None
    skipped = (span_end - int(vpc.network_address) + 1 - used) if used is not None else None
    gaps, cur = [], int(vpc.network_address)
    for n in inside:
        if int(n.network_address) > cur:
            gaps.append("%s-%s" % (ipaddress.ip_address(cur), ipaddress.ip_address(int(n.network_address) - 1)))
        cur = max(cur, int(n.broadcast_address) + 1)
    bad_size = [str(n) for n in nets if not 16 <= n.prefixlen <= 28]  # AWS allows /16 to /28
    return {"subnets": [str(n) for n in nets], "outside": outside, "overlaps": overlaps, "bad_size": bad_size,
            "usable": {str(n): n.num_addresses - RESERVED for n in nets},
            "skipped_for_alignment": skipped, "gaps": gaps,
            "free_after_last": int(vpc.broadcast_address) - span_end}


def cmd_cidr(path, vpc):
    out = json.load(open(path))
    res = {k: check(out[k]["value"], vpc) for k in ("small_first", "large_first")}
    v6 = [ipaddress.ip_network(c) for c in out["ipv6"]["value"]]
    parent = ipaddress.ip_network("2001:db8:1234:1a00::/56")
    res["ipv6"] = {"subnets": [str(n) for n in v6], "all_64": all(n.prefixlen == 64 for n in v6),
                   "inside": all(n.subnet_of(parent) for n in v6), "possible_64s_in_56": 2 ** (64 - 56)}
    print(json.dumps(res))


def cmd_plan(path, vpc):
    p = json.load(open(path))
    creates = Counter(rc["type"] for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"])
    cidrs = [rc["change"]["after"]["cidr_block"] for rc in p.get("resource_changes", [])
             if rc["type"] == "aws_subnet" and rc["change"]["after"].get("cidr_block")]
    c = check(cidrs, vpc)
    print(json.dumps({"creates": dict(sorted(creates.items())), "total": sum(creates.values()),
                      "subnets": len(cidrs), "outside": c["outside"], "overlaps": c["overlaps"], "bad_size": c["bad_size"]}))


# documentation: EC2 general purpose instance types, "Max. network interfaces" and "IP addresses per interface",
# and the published max-pods values in amazon-vpc-cni-k8s misc/eni-max-pods.txt
TYPES = {"t3.medium": (3, 6, 17), "m5.large": (3, 10, 29), "m5.xlarge": (4, 15, 58), "m7i.large": (3, 10, 29),
         "m7i.4xlarge": (8, 30, 234)}


def cmd_eks():
    res = {"formula": {}}
    for t, (enis, ips, published) in TYPES.items():
        f = enis * (ips - 1) + 2
        res["formula"][t] = {"enis": enis, "ips_per_eni": ips, "computed": f, "published": published, "match": f == published}
    sub = ipaddress.ip_network("10.20.0.0/19"); usable = sub.num_addresses - RESERVED
    # secondary-IP mode: a node can hold up to ENIs x IPs per ENI addresses (every slot filled, warm pool included)
    per = {t: e * i for t, (e, i, _) in TYPES.items()}
    res["secondary_ip_mode"] = {"subnet": str(sub), "usable": usable,
                                "addresses_per_node_max": per, "nodes_at_max": {t: usable // a for t, a in per.items()}}
    # prefix mode: 110 pods (the cap for instances under 30 vCPUs) need ceil(110 / 16) /28 prefixes; prefixes must be
    # aligned, contiguous /28 blocks. An upper bound: it ignores the nodes' own primary addresses and warm prefixes.
    pre = math.ceil(110 / 16)
    blocks = sub.num_addresses // 16
    # the reserved first four and last address fall in the first and last /28, so those two cannot be prefixes
    free_blocks = blocks - 2
    res["prefix_mode"] = {"prefixes_per_node_for_110_pods": pre, "aligned_28s_in_subnet": blocks,
                          "usable_28s": free_blocks, "nodes": free_blocks // pre}
    # fragmentation, simulated: scatter secondary IPs uniformly at random over the subnet (seeded; EC2's real allocation
    # order is not documented) and count the /28s left whole, against the expected usable_28s x (1 - share) ^ 16
    rnd = random.Random(16)
    addrs = list(range(4, sub.num_addresses - 1))
    out = {}
    for used_share in (0.1, 0.25, 0.5):
        used = set(rnd.sample(addrs, int(used_share * len(addrs))))
        whole = sum(1 for b in range(1, blocks - 1) if not any((b * 16 + k) in used for k in range(16)))
        out["%d%%" % (used_share * 100)] = {"free_addresses": len(addrs) - len(used), "whole_28s": whole,
                                           "expected_whole_28s": round(free_blocks * (1 - used_share) ** 16, 1),
                                           "nodes_by_prefix": whole // pre}
    res["fragmented"] = out
    print(json.dumps(res))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"cidr": cmd_cidr, "plan": cmd_plan, "eks": cmd_eks}[c](*a)
