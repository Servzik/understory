"""D2 lab helper (Python standard library only).

  d2.py compute
      connecting N VPCs, computed from AWS's documented quotas: a full peering mesh (connections, peerings per VPC,
      routes per route table) against one transit gateway (attachments, routes); and attachment-hours at the rate in
      AWS's pricing example (US East (Ohio)), which is an example, not a quote for any Region
  d2.py plan PLAN_JSON
      from `terraform show -json PLAN`: resources to create by type; the planned VPC CIDRs and which peered pairs
      overlap; routes by target; transit gateway associations and propagations; endpoints by type and the network
      interfaces the interface endpoints will create (one per subnet listed)
"""
import ipaddress, json, sys
from collections import Counter

# documentation (saved pages, 2026-12-01): VPC peering quotas; Amazon VPC quotas; Transit Gateway quotas and pricing
Q = {"peerings_per_vpc_default": 50, "peerings_per_vpc_max": 125, "routes_per_rt_default": 500, "routes_per_rt_max": 1000,
     "tgw_attachments": 5000, "tgw_routes_total": 10000, "tgw_route_tables": 20}
ATTACH_HOUR_EXAMPLE = 0.05   # "$0.05 per VPC attachment" per hour, AWS's US East (Ohio) pricing example
GB_EXAMPLE = 0.02            # "$0.02" per GB processed, same example
HOURS = 730                  # an average month, for scale only


def cmd_compute():
    rows = []
    for n in (3, 10, 51, 52, 100, 126, 127, 200):
        mesh = n * (n - 1) // 2
        rows.append({"n": n, "mesh_connections": mesh, "peerings_per_vpc": n - 1,
                     "mesh_fits_default": n - 1 <= Q["peerings_per_vpc_default"],
                     "mesh_fits_max": n - 1 <= Q["peerings_per_vpc_max"],
                     "mesh_routes_per_vpc_rt": n - 1,      # one route per peer CIDR (more if a VPC has several CIDRs)
                     "mesh_routes_total": n * (n - 1),     # one route table per VPC; multiply by route tables in use
                     "tgw_attachments": n, "tgw_fits": n <= Q["tgw_attachments"],
                     "tgw_routes_per_vpc_rt": 1,           # one summary route (for example 10.0.0.0/8) to the transit gateway
                     "tgw_propagated_routes": n,           # one per VPC CIDR in a route table every VPC propagates to
                     "tgw_attach_hours_month_usd": round(n * ATTACH_HOUR_EXAMPLE * HOURS, 2)})
    print(json.dumps({"quotas": Q, "rows": rows, "gb_example": GB_EXAMPLE,
                      "tb10_processed_usd": round(10 * 1024 * GB_EXAMPLE, 2)}))


def cmd_plan(path):
    p = json.load(open(path))
    rcs = [rc for rc in p.get("resource_changes", []) if "create" in rc["change"]["actions"]]
    creates = Counter(rc["type"] for rc in rcs)
    vpcs = {}
    for rc in rcs:
        if rc["type"] == "aws_vpc":
            vpcs[rc["address"]] = rc["change"]["after"]["cidr_block"]
    # peering keys are "i-j" (for_each over pairs of aws_vpc.v indexes)
    overlaps = []
    for rc in rcs:
        if rc["type"] == "aws_vpc_peering_connection":
            a, b = (int(x) for x in rc["index"].split("-"))
            ca, cb = vpcs["aws_vpc.v[%d]" % a], vpcs["aws_vpc.v[%d]" % b]
            if ipaddress.ip_network(ca).overlaps(ipaddress.ip_network(cb)):
                overlaps.append("%s %s and %s %s" % (a, ca, b, cb))
    route_targets = Counter()
    for rc in rcs:
        if rc["type"] == "aws_route":
            a = rc["change"]["after"]; u = rc["change"]["after_unknown"]
            t = ("peering" if (a.get("vpc_peering_connection_id") or u.get("vpc_peering_connection_id"))
                 else "transit_gateway" if (a.get("transit_gateway_id") or u.get("transit_gateway_id")) else "other")
            route_targets[t] += 1
    # subnet_ids is a set of IDs not known until apply, so the plan shows it as wholly unknown; the configuration in
    # the same JSON says which subnet resources it refers to, and the plan says how many of those it creates
    conf = {r["address"]: r for r in p.get("configuration", {}).get("root_module", {}).get("resources", [])}
    planned = Counter(rc["address"].split("[")[0] for rc in rcs)
    eps = Counter(); enis = 0
    for rc in rcs:
        if rc["type"] == "aws_vpc_endpoint":
            t = rc["change"]["after"]["vpc_endpoint_type"]; eps[t] += 1
            if t == "Interface":
                refs = conf[rc["address"].split("[")[0]]["expressions"]["subnet_ids"]["references"]
                enis += sum(planned[r] for r in refs if r in planned)
    print(json.dumps({"creates": dict(sorted(creates.items())), "total": sum(creates.values()),
                      "vpc_cidrs": sorted(vpcs.values()), "overlapping_peerings": overlaps,
                      "route_targets": dict(route_targets), "endpoints": dict(eps), "interface_enis": enis}))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"compute": cmd_compute, "plan": cmd_plan}[c](*a)
