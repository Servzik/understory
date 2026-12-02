"""D11 lab helper: a computed cost model of one EKS platform in US East (Ohio), from d11-prices.json.

  python d11.py report PRICES_JSON      the bill, each optimisation, commitments, Spot, unit cost (text)
  python d11.py json PRICES_JSON        the same numbers as JSON, for run-d11.sh's checks

Everything here is COMPUTED: prices are AWS's published rates (snapshot, see d11-prices.json), the usage is an
ASSUMED reference platform (constants below). Nothing was run on AWS.
"""
import json, math, sys

H = 730  # hours in AWS's billing month

# ---- the assumed reference platform (change these, rerun) ----
NODE = 'm7i.xlarge'           # 4 vCPU, 16 GiB
NODES_NOW = 40                # on-demand today
CPU_REQUESTED = 96            # vCPU requested by all pods, steady
TARGET_UTIL = 0.80            # bin-packing target after rightsizing (requests / allocatable)
NAT_GATEWAYS = 3              # one per AZ
NAT_GB = 40_000               # GB a month through NAT gateways
NAT_S3_GB = 30_000            # of which to S3 (gateway endpoint candidate)
CROSS_AZ_GB = 60_000          # GB a month between pods in different AZs
CROSS_AZ_KEEP_LOCAL = 0.5     # share kept in-zone with topology-aware routing (assumption)
EGRESS_GB = 20_000            # GB a month to the internet
LOGS_GB = 8_000               # CloudWatch Logs ingested a month (about 270 GB a day)
LOGS_CUT = 0.5                # share removed by dropping debug logs and sampling (assumption)
SPOT_SHARE = 0.30             # share of nodes that are stateless and interruption tolerant
SPOT_POOL = ['m7i.xlarge', 'm7a.xlarge', 'm7i-flex.xlarge']
COMMIT_SHARE = 0.80           # share of the rightsized on-demand baseline covered by a commitment
REQUESTS_MONTH = 1.2e9        # requests served a month, for unit cost


def tiers(gb, rows):
    out = 0.0
    for r in sorted(rows, key=lambda r: float(r['begin'])):
        lo = float(r['begin']); hi = math.inf if r['end'] == 'Inf' else float(r['end'])
        if gb > lo:
            out += (min(gb, hi) - lo) * r['usd']
    return out


def model(p):
    od = {k: v['usd'] for k, v in p['ec2_ondemand_hour'].items()}
    sp = p['savings_plans_hour']
    dt = p['data_transfer_gb']
    intra = [r['usd'] for r in dt if r['description'].startswith('$0.010 per GB - regional')][0]
    egress_rows = [r for r in dt if 'data transfer out' in r['description']]
    nat_h, nat_gb = p['nat_gateway']['hour'], p['nat_gateway']['gb_processed']
    logs = p['cloudwatch_logs']

    def bill(nodes_od, nodes_spot=0, spot_rate=None, commit=None, nat_gb_=NAT_GB, cross=CROSS_AZ_GB, logs_gb=LOGS_GB):
        lines = {}
        lines['EKS control plane'] = p['eks_cluster_hour'] * H
        if commit:
            covered, rate = commit
            lines['EC2 nodes, Savings Plan'] = covered * rate * H
            lines['EC2 nodes, on-demand'] = (nodes_od - covered) * od[NODE] * H
        else:
            lines['EC2 nodes, on-demand'] = nodes_od * od[NODE] * H
        if nodes_spot:
            lines['EC2 nodes, Spot'] = nodes_spot * spot_rate * H
        lines['NAT gateway hours'] = NAT_GATEWAYS * nat_h * H
        lines['NAT data processing'] = nat_gb_ * nat_gb
        lines['Cross-AZ transfer (both directions)'] = cross * intra * 2
        lines['Internet egress'] = tiers(EGRESS_GB, egress_rows)
        lines['CloudWatch Logs ingestion'] = logs_gb * logs['ingest_gb']
        lines['CloudWatch Logs storage (30 days)'] = logs_gb * logs['storage_gb_month']
        return lines

    r = {'assumptions': {k: v for k, v in globals().items() if k.isupper()}}
    base = bill(NODES_NOW)
    r['baseline'] = base
    nodes = math.ceil(CPU_REQUESTED / (p['ec2_ondemand_hour'][NODE]['vcpu'] * TARGET_UTIL))
    steps = []
    def step(name, lines, note):
        prev = sum(steps[-1][1].values()) if steps else sum(base.values())
        steps.append((name, lines, note, prev - sum(lines.values())))
    step('Rightsize: bin-pack to %d%% of requests' % (TARGET_UTIL * 100), bill(nodes), '%d nodes instead of %d' % (nodes, NODES_NOW))
    step('S3 through a gateway endpoint', bill(nodes, nat_gb_=NAT_GB - NAT_S3_GB), '%d GB no longer processed by NAT' % NAT_S3_GB)
    step('Topology-aware routing', bill(nodes, nat_gb_=NAT_GB - NAT_S3_GB, cross=CROSS_AZ_GB * (1 - CROSS_AZ_KEEP_LOCAL)),
         'assumes %d%% of cross-AZ traffic stays in-zone' % (CROSS_AZ_KEEP_LOCAL * 100))
    step('Logs: drop debug, sample', bill(nodes, nat_gb_=NAT_GB - NAT_S3_GB, cross=CROSS_AZ_GB * (1 - CROSS_AZ_KEEP_LOCAL), logs_gb=LOGS_GB * (1 - LOGS_CUT)),
         'assumes %d%% fewer bytes ingested' % (LOGS_CUT * 100))
    spot_nodes = round(nodes * SPOT_SHARE)
    pool = {t: p['spot_advisor'][t] for t in SPOT_POOL}
    worst = min(v['savings_pct'] for v in pool.values())   # conservative: the pool's lowest average saving
    spot_rate = od[NODE] * (1 - worst / 100)
    common = dict(nat_gb_=NAT_GB - NAT_S3_GB, cross=CROSS_AZ_GB * (1 - CROSS_AZ_KEEP_LOCAL), logs_gb=LOGS_GB * (1 - LOGS_CUT))
    step('Spot for %d%% of nodes' % (SPOT_SHARE * 100), bill(nodes - spot_nodes, spot_nodes, spot_rate, **common),
         '%d nodes at %.0f%% below on-demand (the pool\'s lowest Spot Advisor average)' % (spot_nodes, worst))
    covered = math.floor((nodes - spot_nodes) * COMMIT_SHARE)
    csp1 = sp[NODE]['ComputeSavingsPlans 1y No Upfront']
    step('Compute Savings Plan, 1 year, no upfront', bill(nodes - spot_nodes, spot_nodes, spot_rate, commit=(covered, csp1), **common),
         '%d of %d on-demand nodes covered (%d%%)' % (covered, nodes - spot_nodes, COMMIT_SHARE * 100))
    r['steps'] = [{'name': n, 'monthly': sum(l.values()), 'saved': s, 'note': note, 'lines': l} for n, l, note, s in steps]
    final = steps[-1][1]
    r['total_before'] = sum(base.values()); r['total_after'] = sum(final.values())
    r['unit_cost_per_million_requests'] = {'before': r['total_before'] / (REQUESTS_MONTH / 1e6), 'after': r['total_after'] / (REQUESTS_MONTH / 1e6)}
    # commitments: discount and break-even for each plan type on the node type
    c = {}
    for k, v in sorted(sp[NODE].items()):
        c[k] = {'rate': v, 'discount_pct': 100 * (1 - v / od[NODE]), 'breakeven_use_pct': 100 * v / od[NODE]}
    r['commitments'] = c
    r['graviton'] = {'m7i.xlarge': od['m7i.xlarge'], 'm7g.xlarge': od['m7g.xlarge'], 'cheaper_pct': 100 * (1 - od['m7g.xlarge'] / od['m7i.xlarge'])}
    r['spot_pool'] = pool
    r['spot_all'] = p['spot_advisor']
    return r


def report(r):
    print('Baseline (assumed usage, published prices), monthly USD:')
    for k, v in r['baseline'].items():
        print('  %-40s %10.2f' % (k, v))
    print('  %-40s %10.2f' % ('TOTAL', r['total_before']))
    print('\nOptimisations, applied in order (each line: new monthly total, saved by this step):')
    for s in r['steps']:
        print('  %-44s %10.2f  -%9.2f  (%s)' % (s['name'], s['monthly'], s['saved'], s['note']))
    print('  total %.2f -> %.2f (%.0f%% less)' % (r['total_before'], r['total_after'], 100 * (1 - r['total_after'] / r['total_before'])))
    print('\nCommitments for %s (on-demand %.4f/h): rate, discount, usage below which the plan costs more than on-demand' % (NODE, r['graviton']['m7i.xlarge']))
    for k, v in r['commitments'].items():
        print('  %-40s %.5f  %5.1f%%  %5.1f%%' % (k, v['rate'], v['discount_pct'], v['breakeven_use_pct']))
    print('\nSpot Advisor (us-east-2, Linux): savings over on-demand and interruption band')
    for k, v in r['spot_all'].items():
        print('  %-18s %3d%%  %s%s' % (k, v['savings_pct'], v['interruption'], '   <- in the pool' if k in r['spot_pool'] else ''))
    g = r['graviton']
    print('\nGraviton: m7g.xlarge %.4f/h against m7i.xlarge %.4f/h on demand: %.1f%% cheaper per instance (performance not assumed equal)' % (g['m7g.xlarge'], g['m7i.xlarge'], g['cheaper_pct']))
    u = r['unit_cost_per_million_requests']
    print('\nUnit cost at %.1f billion requests a month: %.2f -> %.2f USD per million requests' % (REQUESTS_MONTH / 1e9, u['before'], u['after']))


if __name__ == '__main__':
    res = model(json.load(open(sys.argv[2])))
    if sys.argv[1] == 'json':
        print(json.dumps(res, default=str))
    else:
        report(res)
