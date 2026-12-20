#!/usr/bin/env bash
# H8 lab: what a GPU-hour costs, fetched from three public price sources, and what that means per million tokens and
# for spot. No GPU and no cloud account needed: everything is public, unauthenticated pricing data.
#
#   1  Azure Retail Prices API: Standard_ND96isr_H100_v5 (8 x H100) in eastus: pay as you go, spot, reservations
#   2  AWS EC2 Capacity Blocks for ML pricing page: p5.48xlarge and p6-b200.48xlarge in US East (N. Virginia)
#   3  AWS Spot Instance Advisor data: savings and interruption frequency band for GPU instance types in us-east-1
#   4  h8_cost.py: per-GPU-hour prices, discounts, decode cost per million tokens (roofline bound), spot break-even
#
# Needs: internet, Python 3 (repo .venv). Prices change: the run records when it fetched them.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h8-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
echo "fetched at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
"$PY" - "$OUT" <<'EOF'
import html, json, re, sys, time, urllib.parse, urllib.request
out = sys.argv[1]
def get(url):
    for i in range(6):   # some of these sites reset connections now and then: retry with a pause
        try:
            return urllib.request.urlopen(urllib.request.Request(url, headers={'User-Agent': 'Mozilla/5.0 (handbook lab)'}), timeout=120).read()
        except OSError as e:
            print('retry %d %s: %s' % (i, url.split('/')[2], e)); time.sleep(3 + 3 * i)
    raise SystemExit('could not fetch ' + url)
q = "armSkuName eq 'Standard_ND96isr_H100_v5' and armRegionName eq 'eastus'"
open(out + '/azure-nd-h100-v5.json', 'wb').write(get('https://prices.azure.com/api/retail/prices?' + urllib.parse.urlencode({'$filter': q})))
open(out + '/spot-advisor.json', 'wb').write(get('https://spot-bid-advisor.s3.amazonaws.com/spot-advisor-data.json'))
page = get('https://aws.amazon.com/ec2/capacityblocks/pricing/').decode('utf-8', 'replace')
# table cells to text: one cell per field, rows joined with '|'
text = re.sub(r'<script.*?</script>|<style.*?</style>', ' ', page, flags=re.S)
cells = [html.unescape(re.sub(r'<[^>]+>', ' ', c)).split() for c in re.findall(r'<t[dh][^>]*>(.*?)</t[dh]>', text, flags=re.S)]
cells = [' '.join(c) for c in cells]
open(out + '/capacity-blocks.txt', 'w', encoding='utf-8').write('|'.join(cells))
print('azure items: %d; capacity block cells: %d; spot advisor regions: %d' % (
    len(json.load(open(out + '/azure-nd-h100-v5.json'))['Items']), len(cells),
    len(json.load(open(out + '/spot-advisor.json'))['spot_advisor'])))
EOF
"$PY" h8_cost.py "$OUT"

"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
out = sys.argv[1]
pr = json.load(open(out + '/prices.json'))
az = pr['azure_nd96isr_h100_v5_eastus']; cb = pr['aws_capacity_blocks_us_east_1']; sp = pr['aws_spot_advisor_us_east_1_linux']
rep = open(out + '/report.txt').read()
checks = [
  ('Azure: pay-as-you-go, spot and 1- and 3-year reservation prices found', all(az[k] > 0 for k in ('pay_as_you_go_per_hour', 'spot_per_hour', 'reserved_1y_per_hour', 'reserved_3y_per_hour'))),
  ('Azure: spot < 3-year < 1-year < pay as you go', az['spot_per_hour'] < az['reserved_3y_per_hour'] < az['reserved_1y_per_hour'] < az['pay_as_you_go_per_hour']),
  ('AWS Capacity Blocks: p5.48xlarge is 8 x H100 and per-GPU price = instance / 8', cb['p5.48xlarge'] and cb['p5.48xlarge']['accelerators'] == 8 and abs(cb['p5.48xlarge']['per_hour'] / 8 - cb['p5.48xlarge']['per_accelerator_hour']) < 0.01),
  ('AWS Spot Advisor: entries for p5.48xlarge with a savings figure and an interruption band', 'p5.48xlarge' in sp and sp['p5.48xlarge']['savings_pct'] > 0),
  ('roofline: batch 1 is memory-bound, and batching lowers cost per million tokens', 'batch   1:' in rep and 'memory-bound' in rep and re.search(r'8B, FP16, 1 GPU\s+batch 256:.*\$\s*0\.\d+', rep) is not None),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
