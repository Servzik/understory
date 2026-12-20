#!/usr/bin/env bash
# K11 and K12 lab: the numbers behind two AI-infrastructure designs. Pure computation and simulation, no cluster.
#
#   K11  k11sim.py: useful share of a synchronous training job's time against size, checkpoint interval, hang detection,
#        spare nodes and save cost; simulation against the exact formula and a first-order estimate
#   K12  k12sim.py: many fine-tuning loops sharing one pool of GPUs: utilisation, waiting time, and a greedy tenant
#
# Needs: Python 3. Under a minute. Writes out/k11-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/k11-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
"$PY" k11sim.py | tr -d '\r' >"$OUT/k11.json" & p1=$!
"$PY" k12sim.py | tr -d '\r' >"$OUT/k12.json" & p2=$!
wait $p1 $p2   # by PID: a bare "wait" can also wait for the tee above, which ends only when this script does

"$PY" - "$OUT" <<'EOF'
import json, sys
d = sys.argv[1]
a, b = (json.load(open(f'{d}/{n}.json')) for n in ('k11', 'k12'))
print('K11 assumptions', json.dumps(a['assumptions']))
for r in a['scale']: print('  %5d GPUs' % r['gpus'], json.dumps({k: v for k, v in r.items() if k not in ('nodes', 'gpus')}))
for n, r in a['choices'].items(): print('  %-56s %s' % (n, json.dumps(r)))
for n, r in b.items(): print('K12 %-22s %s' % (n, json.dumps(r)))
C, every = a['choices'], a['scale'] + list(a['choices'].values())
base = C['as above']['useful']
fix = C['all three fixes: 5 s save, 60 s hang detection, spares']['useful']
checks = [
  ('K11: the parts add up to the wall time', all(abs(r['useful'] + r['saving'] + r['repeated'] + r['down'] - 1) < 2e-3 for r in every)),
  ('K11: the exact formula and the simulation agree within 0.015', all(abs(r['useful'] - r['exact']) < 0.015 for r in every)),
  ('K11: the first-order estimate is within 0.01 of the exact one, except at 4-hour intervals', all((abs(r['exact'] - r['estimate']) < 0.01) == (r['interval_min'] < 240) for r in every)),
  ('K11: bigger jobs waste more', [r['useful'] for r in a['scale']] == sorted((r['useful'] for r in a['scale']), reverse=True)),
  ('K11: both too rare and too frequent checkpoints cost more than Young\'s interval', C['checkpoint every 4 hours']['useful'] < base and C['checkpoint every 5 minutes']['useful'] < base),
  ('K11: the fixes together beat the starting point', fix > base + 0.02),
  ('K12: sharing raises utilisation', b['shared_8']['utilisation'] > 4 * b['one_tenant_per_pool']['utilisation']),
  ('K12: pipelining gives each tenant more steps', b['shared_8_pipelined']['steps_per_tenant_hour'] > 1.5 * b['shared_8']['steps_per_tenant_hour']),
  ('K12: a greedy tenant ruins first come, first served', b['greedy_fifo']['wait_p95_s'] > 5 * b['shared_8']['wait_p95_s']),
  ('K12: one batch per tenant in turn protects the others', b['greedy_fair']['wait_p95_s'] < 2 * b['shared_8']['wait_p95_s'] and b['greedy_fair']['utilisation'] > 0.9),
]
out = [('PASS' if ok else 'FAIL') + '  ' + n for n, ok in checks]
out.append('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
print('== Checks'); print('\n'.join(out))
open(d + '/checks.txt', 'w').write('\n'.join(out) + '\n')
EOF
if grep -q "^FAIL" "$OUT/checks.txt"; then exit 1; fi
