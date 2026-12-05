"""H8: GPU cost per hour and per million tokens, from prices fetched by run-h8.sh.

  python h8_cost.py OUT_DIR
Reads OUT_DIR/azure-nd-h100-v5.json (Azure Retail Prices API), OUT_DIR/capacity-blocks.txt (text of the AWS Capacity
Blocks pricing page) and OUT_DIR/spot-advisor.json (AWS Spot Instance Advisor data), and writes OUT_DIR/prices.json
and OUT_DIR/report.txt. Everything after the parsing is arithmetic: the token rates are upper bounds from the memory
bandwidth roofline (H1), not measurements of any serving stack.
"""
import json, re, sys

out = sys.argv[1]
HOURS_PER_YEAR = 8760

# ---- parse what was fetched ----
az = json.load(open(out + '/azure-nd-h100-v5.json'))['Items']
linux = [i for i in az if 'Windows' not in i['productName']]
def one(pred):
    m = [i for i in linux if pred(i)]
    return m[0] if m else None
paygo = one(lambda i: i['type'] == 'Consumption' and i['skuName'] == 'ND96isrH100v5')
spot = one(lambda i: i['type'] == 'Consumption' and i['skuName'].endswith('Spot'))
ri1 = one(lambda i: i['type'] == 'Reservation' and i.get('reservationTerm') == '1 Year')
ri3 = one(lambda i: i['type'] == 'Reservation' and i.get('reservationTerm') == '3 Years')
azure = {
    'pay_as_you_go_per_hour': paygo['retailPrice'],
    'spot_per_hour': spot['retailPrice'],
    'reserved_1y_total': ri1['retailPrice'], 'reserved_1y_per_hour': ri1['retailPrice'] / HOURS_PER_YEAR,
    'reserved_3y_total': ri3['retailPrice'], 'reserved_3y_per_hour': ri3['retailPrice'] / (3 * HOURS_PER_YEAR),
}
cb = open(out + '/capacity-blocks.txt', encoding='utf-8').read()
def block(itype, region):
    m = re.search(re.escape(itype) + r'\|' + re.escape(region) + r'\|\$([\d,.]+) USD \(\$([\d,.]+) USD\)\|(\d+) x ([\w-]+)', cb)
    return {'per_hour': float(m.group(1).replace(',', '')), 'per_accelerator_hour': float(m.group(2).replace(',', '')),
            'accelerators': int(m.group(3)), 'accelerator': m.group(4)} if m else None
aws_cb = {'p5.48xlarge': block('p5.48xlarge', 'US East (N. Virginia)'), 'p6-b200.48xlarge': block('p6-b200.48xlarge', 'US East (N. Virginia)')}
sa = json.load(open(out + '/spot-advisor.json'))
ranges = {r['index']: r['label'] for r in sa['ranges']}
adv = sa['spot_advisor']['us-east-1']['Linux']
aws_spot = {k: {'savings_pct': adv[k]['s'], 'interruption': ranges[adv[k]['r']]}
            for k in ('p5.48xlarge', 'p5en.48xlarge', 'p6-b200.48xlarge', 'p4d.24xlarge', 'g6e.xlarge', 'g6.xlarge') if k in adv}
prices = {'azure_nd96isr_h100_v5_eastus': azure, 'aws_capacity_blocks_us_east_1': aws_cb, 'aws_spot_advisor_us_east_1_linux': aws_spot}
json.dump(prices, open(out + '/prices.json', 'w'), indent=1)

# ---- arithmetic ----
lines = []
p = lines.append
gpu_hour = {
    'Azure ND H100 v5, pay as you go': azure['pay_as_you_go_per_hour'] / 8,
    'Azure ND H100 v5, 1-year reservation': azure['reserved_1y_per_hour'] / 8,
    'Azure ND H100 v5, 3-year reservation': azure['reserved_3y_per_hour'] / 8,
    'Azure ND H100 v5, spot': azure['spot_per_hour'] / 8,
    'AWS p5.48xlarge, Capacity Block': aws_cb['p5.48xlarge']['per_accelerator_hour'],
}
p('Price per H100 GPU-hour (fetched; per GPU = per VM / 8):')
for k, v in gpu_hour.items():
    p('  %-42s $%6.2f' % (k, v))
p('  Azure discounts against pay as you go: 1-year %.0f%%, 3-year %.0f%%, spot %.0f%%' % (
    100 * (1 - azure['reserved_1y_per_hour'] / azure['pay_as_you_go_per_hour']),
    100 * (1 - azure['reserved_3y_per_hour'] / azure['pay_as_you_go_per_hour']),
    100 * (1 - azure['spot_per_hour'] / azure['pay_as_you_go_per_hour'])))
p('  AWS p6-b200.48xlarge Capacity Block: $%.3f per B200 GPU-hour' % aws_cb['p6-b200.48xlarge']['per_accelerator_hour'])
p('AWS Spot Instance Advisor, us-east-1 Linux (savings against on-demand; interruption frequency band):')
for k, v in aws_spot.items():
    p('  %-18s savings %d%%, interruption %s' % (k, v['savings_pct'], v['interruption']))

# Decode upper bound: each generated token reads all weights once (H1); batch B shares that read.
H100_BW = 3.35e12          # bytes/s, H100 SXM (NVIDIA datasheet, H1)
H100_FP16_DENSE = 989e12   # FLOP/s, half of the 1,979 "with sparsity" figure (NVIDIA datasheet, H1)
def tokens_per_s(params, bytes_per_param, batch, gpus=1):
    mem = batch * gpus * H100_BW / (params * bytes_per_param)
    flops = gpus * H100_FP16_DENSE / (2 * params)
    return min(mem, flops), ('memory' if mem <= flops else 'compute')
p('')
p('Decode upper bound on H100 SXM (computed: weights read once per step, KV cache and overheads ignored):')
cases = [('8B, FP16, 1 GPU', 8e9, 2, 1), ('8B, FP8, 1 GPU', 8e9, 1, 1), ('70B, FP16, 8 GPUs (tensor parallel)', 70e9, 2, 8)]
price = gpu_hour['AWS p5.48xlarge, Capacity Block']
spot_price = gpu_hour['Azure ND H100 v5, spot']
for name, params, bpp, gpus in cases:
    for b in (1, 8, 64, 256):
        t, bound = tokens_per_s(params, bpp, b, gpus)
        usd = price * gpus / (t * 3600) * 1e6
        usd_spot = spot_price * gpus / (t * 3600) * 1e6
        p('  %-36s batch %3d: %8.0f tokens/s (%s-bound) -> $%7.3f per million at $%.2f/GPU-h, $%7.3f at spot $%.2f' % (
            name, b, t, bound, usd, price, usd_spot, spot_price))

# Spot break-even: useful fraction u = 1 - lambda * (C/2 + R); spot wins while P_spot / u < P_on_demand.
p('')
p('Spot break-even (computed): interruptions per hour a job can absorb before spot costs more than pay as you go')
ratio = azure['spot_per_hour'] / azure['pay_as_you_go_per_hour']
for C, R in ((1.0, 0.25), (0.5, 0.25), (4.0, 0.5)):
    lam = (1 - ratio) / (C / 2 + R)
    p('  checkpoint every %.1f h, %.2f h to restart: break-even %.2f interruptions per job-hour' % (C, R, lam))
    for nodes in (1, 16, 128):
        p('    a job on %3d nodes reaches it at %.4f interruptions per node-hour' % (nodes, lam / nodes))
open(out + '/report.txt', 'w').write('\n'.join(lines) + '\n')
print('\n'.join(lines))
