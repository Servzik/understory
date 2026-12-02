"""D11: build d11-prices.json, a small snapshot of public AWS prices for US East (Ohio), from AWS's own files.

  python d11_prices.py SRC_DIR

SRC_DIR must contain the downloaded sources (run-d11.sh --refresh downloads them, about 400 MB because the Savings
Plans file covers every instance type):
  od-ohio.json                 EC2 on-demand Linux price map used by the EC2 pricing page (b0.p.awsstatic.com)
  sp-us-east-2.json            Price List bulk file AWSComputeSavingsPlan, us-east-2 (Compute and EC2 Instance plans)
  AWSDataTransfer-us-east-2.json, AmazonEKS-us-east-2.json, AmazonCloudWatch-us-east-2.json   Price List bulk files
  spot-advisor.json            Spot Instance Advisor data (savings over on-demand, interruption-frequency band)
Prices change; the snapshot records each source's publication date.
"""
import json, os, sys

SRC = sys.argv[1]
TYPES = ['m7i.large', 'm7i.xlarge', 'm7g.xlarge', 'm7a.xlarge', 'm7i-flex.xlarge', 'c7i.xlarge', 'r7i.xlarge']


def load(n):
    return json.load(open(os.path.join(SRC, n)))


def bulk_ondemand(d, pred):
    out = []
    for sku, p in d['products'].items():
        a = p.get('attributes', {})
        if pred(a):
            for t in d['terms'].get('OnDemand', {}).get(sku, {}).values():
                for pd in t['priceDimensions'].values():
                    out.append({'usagetype': a.get('usagetype'), 'description': pd['description'], 'usd': float(pd['pricePerUnit']['USD']),
                                'unit': pd['unit'], 'begin': pd.get('beginRange'), 'end': pd.get('endRange')})
    return out


snap = {'region': 'us-east-2 (US East, Ohio)', 'sources': {}, 'ec2_ondemand_hour': {}, 'savings_plans_hour': {}, 'spot_advisor': {}}
od = load('od-ohio.json')
snap['sources']['ec2_ondemand'] = {'url': 'https://b0.p.awsstatic.com/pricing/2.0/meteredUnitMaps/ec2/USD/current/ec2-ondemand-without-sec-sel/US%20East%20(Ohio)/Linux/index.json',
                                   'published': od['manifest']['hawkFilePublicationDate']}
for v in od['regions']['US East (Ohio)'].values():
    if v.get('Instance Type') in TYPES:
        snap['ec2_ondemand_hour'][v['Instance Type']] = {'usd': float(v['price']), 'vcpu': int(v['vCPU']), 'memory': v['Memory']}

sp = load('sp-us-east-2.json')
snap['sources']['savings_plans'] = {'url': 'https://pricing.us-east-1.amazonaws.com/savingsPlan/v1.0/aws/AWSComputeSavingsPlan/current/region_index.json (us-east-2)',
                                    'published': sp['publicationDate']}
prods = {p['sku']: p for p in sp['products']}
want = {'USE2-BoxUsage:' + t: t for t in TYPES}
for t in sp['terms']['savingsPlan']:
    for r in t.get('rates', []):
        it = want.get(r.get('discountedUsageType'))
        if it and r.get('discountedOperation') == 'RunInstances':
            p = prods[t['sku']]
            key = '%s %sy %s' % (p['productFamily'], t['leaseContractLength']['duration'], p['attributes']['purchaseOption'])
            snap['savings_plans_hour'].setdefault(it, {})[key] = float(r['discountedRate']['price'])

dt = load('AWSDataTransfer-us-east-2.json')
snap['sources']['data_transfer'] = {'url': 'https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AWSDataTransfer/current/us-east-2/index.json', 'published': dt['publicationDate']}
rows = bulk_ondemand(dt, lambda a: a.get('fromLocation') == 'US East (Ohio)' and (
    a.get('transferType') in ('IntraRegion', 'AWS Outbound') or (a.get('transferType') == 'InterRegion Outbound' and a.get('toLocation') in ('US East (N. Virginia)', 'US West (Oregon)', 'EU (Ireland)'))))
snap['data_transfer_gb'] = sorted([r for r in rows if 'MultipathResilience' not in r['description']], key=lambda r: (r['description']))

eks = load('AmazonEKS-us-east-2.json')
snap['sources']['eks'] = {'url': 'https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonEKS/current/us-east-2/index.json', 'published': eks['publicationDate']}
snap['eks_cluster_hour'] = [r['usd'] for r in bulk_ondemand(eks, lambda a: a.get('usagetype') == 'USE2-AmazonEKS-Hours:perCluster')][0]

cw = load('AmazonCloudWatch-us-east-2.json')
snap['sources']['cloudwatch'] = {'url': 'https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/AmazonCloudWatch/current/us-east-2/index.json', 'published': cw['publicationDate']}
snap['cloudwatch_logs'] = {
    'ingest_gb': [r['usd'] for r in bulk_ondemand(cw, lambda a: a.get('usagetype') == 'USE2-DataProcessing-Bytes')][0],
    'storage_gb_month': [r['usd'] for r in bulk_ondemand(cw, lambda a: a.get('usagetype') == 'USE2-TimedStorage-ByteHrs')][0]}

sa = load('spot-advisor.json')
snap['sources']['spot_advisor'] = {'url': 'https://spot-bid-advisor.s3.amazonaws.com/spot-advisor-data.json', 'published': 'not stated in the file; downloaded 2026-12-03'}
bands = {r['index']: r['label'] for r in sa['ranges']}
for it in TYPES:
    v = sa['spot_advisor']['us-east-2']['Linux'].get(it)
    if v:
        snap['spot_advisor'][it] = {'savings_pct': v['s'], 'interruption': bands[v['r']]}
# NAT gateway: not in the small bulk files; AWS's VPC pricing page example for US East (Ohio), as used in D1
snap['nat_gateway'] = {'hour': 0.045, 'gb_processed': 0.045, 'source': 'https://aws.amazon.com/vpc/pricing/ (US East (Ohio) example, as cited in D1)'}
json.dump(snap, sys.stdout, indent=1, sort_keys=True)
