#!/usr/bin/env bash
# H19 lab: PyTorch distributed basics on CPU processes (gloo backend), started by torchrun.
#
#   Part 1  What torchrun gives each worker; DDP's gradient against one process with the whole batch; sub-groups;
#           DistributedSampler with and without set_epoch; a rank with fewer batches (hang, then Join); two ranks calling
#           different collectives, with and without TORCH_DISTRIBUTED_DEBUG=DETAIL. Pass or fail, so run side by side.
#   Part 2  Step time with and without gradient synchronisation at 1, 2, 4 and 8 workers, run alone
#
# Needs: Docker and the PyTorch image (as H1). No GPU. About 1 minute. Writes out/h19-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
TORCH=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h19-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")

docker run --rm --shm-size=2g -e OMP_NUM_THREADS=1 -v "$W:/lab:ro" "$TORCH" bash -c '
run() { f=$1; n=$2; shift 2; torchrun --standalone --nproc-per-node "$n" /lab/h19_ddp.py "$@" >/tmp/$f.out 2>/tmp/$f.err || echo "EXIT $f $?" >>/tmp/$f.out; }
echo "== Part 1" >&2
run env 4 env & run grads 4 grads & run groups 4 groups & run sampler 4 sampler &
PG_TIMEOUT=10 run uneven 4 uneven & run join 4 join &
PG_TIMEOUT=10 run mismatch 4 mismatch & TORCH_DISTRIBUTED_DEBUG=DETAIL PG_TIMEOUT=10 run detail 4 mismatch &
wait
echo "== Part 2" >&2
for n in 1 2 4 8; do run scale$n $n scale; done
cat /tmp/{env,grads,groups,sampler,uneven,join,mismatch,detail,scale1,scale2,scale4,scale8}.out' | tr -d '\r' >"$OUT/raw.txt"

"$PY" - "$OUT" <<'EOF'
import json, sys
d = sys.argv[1]
lines = open(d + '/raw.txt').read().splitlines()
J = [json.loads(l[5:]) for l in lines if l.startswith('JSON ')]
R = [json.loads(l[5:]) for l in lines if l.startswith('RANK ')]
bad = [l for l in lines if l.startswith('EXIT')]
one = {j['mode']: j for j in J if j['mode'] != 'scale'}
scale = {j['world']: j for j in J if j['mode'] == 'scale'}
uneven = sorted((r for r in R if r['mode'] == 'uneven'), key=lambda r: r['rank'])
join = sorted((r for r in R if r['mode'] == 'join'), key=lambda r: r['rank'])
plain = sorted((r for r in R if r['mode'] == 'mismatch' and not r['debug']), key=lambda r: r['rank'])
detail = sorted((r for r in R if r['mode'] == 'mismatch' and r['debug']), key=lambda r: r['rank'])
print('env rank 3:', json.dumps(one['env']['ranks'][3]))
print('grads:', json.dumps({k: v for k, v in one['grads'].items() if k not in ('mode',)}))
print('groups:', json.dumps(one['groups']))
for k in ('no_set_epoch', 'set_epoch'):
    print('sampler', k, 'rank 0 epoch 0, 1:', one['sampler'][k][0][0], one['sampler'][k][1][0])
for name, rows in (('uneven', uneven), ('join', join), ('mismatch', plain), ('mismatch DETAIL', detail)):
    for r in rows:
        print(name, 'rank', r['rank'], {k: (v[:150] if isinstance(v, str) else v) for k, v in r.items() if k in ('steps', 'seconds', 'error')})
print('workers  local ms  synced ms  samples/s  against 1 worker')
for n, s in sorted(scale.items()):
    print('%7d %9.1f %10.1f %10d %12.2fx' % (n, s['local_ms'], s['synced_ms'], s['samples_per_s'], s['samples_per_s'] / scale[1]['samples_per_s']))
flat = lambda parts: sorted(i for p in parts for i in p)
checks = [
  ('every torchrun exited 0', not bad),
  ('torchrun set RANK 0 to 3 and WORLD_SIZE 4', [r['RANK'] for r in one['env']['ranks']] == list('0123') and {r['WORLD_SIZE'] for r in one['env']['ranks']} == {'4'}),
  ('DDP gave every rank rank 0\'s weights', len(set(one['grads']['weights_before'])) == 4 and set(one['grads']['weights_after']) == {one['grads']['weights_before'][0]}),
  ('the averaged gradient equals the whole-batch gradient to 1e-6', one['grads']['grad_max_abs_diff'] < 1e-6),
  ('sub-group sums are 0+1 and 2+3, the world sum 6', one['groups']['group_sums'] == [1.0, 1.0, 5.0, 5.0] and set(one['groups']['world_sums']) == {6.0}),
  ('each epoch, the four shards cover the data exactly once', all(flat(e) == list(range(20)) for k in ('no_set_epoch', 'set_epoch') for e in one['sampler'][k])),
  ('without set_epoch the order repeats, with it the order changes', one['sampler']['no_set_epoch'][0] == one['sampler']['no_set_epoch'][1] and one['sampler']['set_epoch'][0] != one['sampler']['set_epoch'][1]),
  ('one short rank: the others stop after 3 steps and time out at 10 s', all(r['steps'] == 3 and 'Timed out' in (r['error'] or '') and 9.5 <= r['seconds'] <= 12 for r in uneven if r['rank'] != 1)),
  ('with Join every rank finishes its own batches', [r['steps'] for r in join] == [5, 3, 5, 5] and not any(r['error'] for r in join)),
  ('different collectives: a plain timeout that names nobody', len(plain) == 4 and all('Timed out' in r['error'] for r in plain)),
  ('DETAIL names the collectives at once', len(detail) == 4 and all('mismatch' in r['error'] and r['seconds'] < 2 for r in detail)),
  ('8 workers process more than 2x the samples of 1, less than 8x', 2 < scale[8]['samples_per_s'] / scale[1]['samples_per_s'] < 8),
]
out = [('PASS' if ok else 'FAIL') + '  ' + n for n, ok in checks]
out.append('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
print('== Checks'); print('\n'.join(out))
open(d + '/checks.txt', 'w').write('\n'.join(out) + '\n')
EOF
if grep -q "^FAIL" "$OUT/checks.txt"; then exit 1; fi
