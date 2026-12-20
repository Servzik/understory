#!/usr/bin/env bash
# H20 lab: eight training workers, one of them fails. Who notices, how long does it take, what is lost?
#
#   Part 1  Timed drills, one at a time: no fault; SIGKILL; SIGSTOP (frozen) with only the process group timeout, with
#           --shutdown-timeout 5, and with an external watchdog; a worker stuck outside the collective, with the watchdog
#   Part 2  Pass-or-fail drills, three at a time: restore with and without the optimiser state; no checkpoint; a worker
#           killed while saving, with and without atomic checkpoints; a damaged checkpoint; a bug that comes back; and
#           ten restarts each with torchrun's default store, a prefixed store, and the shared store turned off
#
# The workers are CPU processes (gloo), one per pretend GPU; each 50 ms step is mostly padding. The process group timeout
# is 15 s here (PyTorch's defaults: 10 minutes for NCCL, 30 minutes for gloo).
# Needs: Docker and the PyTorch image (as H1). No GPU. About 7 minutes. Writes out/h20-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
TORCH=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h20-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")

docker run --rm -i --shm-size=2g -v "$W:/lab:ro" "$TORCH" bash -s <<'INNER' | tr -d '\r' >"$OUT/raw.txt"
D="python /lab/h20_drill.py"
mkdir -p /tmp/r
echo "== Part 1 (timed, one at a time)" >&2
$D clean >/tmp/r/01
$D kill FAULT=kill >/tmp/r/02
$D freeze FAULT=freeze >/tmp/r/03
$D freeze_shutdown5 FAULT=freeze "TORCHRUN=--shutdown-timeout 5" >/tmp/r/04
$D freeze_watchdog FAULT=freeze WATCH=1 KILL=1 >/tmp/r/05
$D stuck_watchdog FAULT=stuck WATCH=1 KILL=1 >/tmp/r/06
echo "== Part 2 (pass or fail, three at a time)" >&2
cat >/tmp/store.sh <<'S'
ok=0; formed=0
for i in 1 2 3 4 5 6 7 8 9 10; do
  if env "$2" OMP_NUM_THREADS=1 torchrun --standalone --nproc-per-node 8 --max-restarts 1 /lab/h20_store.py >/tmp/store-$1 2>/dev/null </dev/null; then ok=$((ok+1)); fi
  grep -q "attempt=0" /tmp/store-$1 && formed=$((formed+1))
  ports="$(grep -o 'port=[0-9]*' /tmp/store-$1 | sort -u | wc -l)"
done
echo "JSON {\"store\": \"$1\", \"restarts\": 10, \"first_attempt_formed\": $formed, \"recovered\": $ok, \"ports_last_run\": $ports}"
S
cat >/tmp/jobs <<J
$D weights_only FAULT=kill RESTORE=weights-only >/tmp/r/10
$D warmup FAULT=kill WARMUP=1 >/tmp/r/11
$D no_checkpoint FAULT=kill CKPT_EVERY=1000 >/tmp/r/12
$D atomic_save FAULT=kill-in-save FAULT_RANK=0 >/tmp/r/13
$D naive_save FAULT=kill-in-save FAULT_RANK=0 SAFE_CKPT=0 RESTARTS=3 >/tmp/r/14
$D damaged >/tmp/r/15; $D damaged KEEP=1 DAMAGE=1 STEPS=140 >/tmp/r/16
$D bug FAULT=bug REPEAT=1 RESTARTS=3 >/tmp/r/17
bash /tmp/store.sh default A=1 >/tmp/r/20
bash /tmp/store.sh prefix STORE=prefix >/tmp/r/21
bash /tmp/store.sh own_store TORCH_DISABLE_SHARE_RDZV_TCP_STORE=1 >/tmp/r/22
J
xargs -P 3 -d '\n' -I{} bash -c '{}' </tmp/jobs
cat /tmp/r/*
INNER

"$PY" - "$OUT" <<'EOF'
import json, sys
d = sys.argv[1]
J = [json.loads(l[5:]) for l in open(d + '/raw.txt') if l.startswith('JSON ')]
S = {j['store']: j for j in J if 'store' in j}
A, damaged = {}, []
for j in J:
    if 'drill' in j:
        damaged.append(j) if j['drill'] == 'damaged' else A.__setitem__(j['drill'], j)
print('seconds after the fault:')
print('%-17s %5s %9s %10s %10s %10s %8s %9s  %s' % ('drill', 'exit', 'restarts', 'survivors', 'new', 'training', 'resumed', 'steps', 'largest weight'))
print('%-17s %5s %9s %10s %10s %10s %8s %9s  %s' % ('', '', 'used', 'fail', 'workers', 'again', 'from', 'repeated', 'difference'))
for j in list(A.values()) + damaged:
    e, f = j.get('survivor_errors') or {}, j.get('final') or {}
    print('%-17s %5s %9s %10s %10s %10s %8s %9s  %s' % (j['drill'], j['exit'], j['restarts'], e.get('first_s', '-'), j.get('respawned_s', '-'), j.get('training_again_s', '-'),
          j.get('resumed_from', j['first_start_from']), j.get('steps_repeated', '-'), f.get('max_weight_diff_vs_clean', '-')))
for n in ('freeze_watchdog', 'stuck_watchdog'):
    print(n, json.dumps({k: v for k, v in A[n]['watchdog'].items()}))
print('kill, survivors:', A['kill']['survivor_errors']['kinds'][0][:170])
print('freeze, survivors:', A['freeze']['survivor_errors']['count'], A['freeze']['survivor_errors']['kinds'][-1][:170])
print('damaged checkpoint: rejected', damaged[1]['checkpoints_rejected'], 'started from', damaged[1]['first_start_from'])
print('bug: faults at steps', A['bug']['faults'])
for s in S.values(): print('store', json.dumps(s))
fin = lambda n: A[n].get('final', {}).get('ranks_done')
checks = [
  ('no fault: 8 ranks finish with identical weights', A['clean']['exit'] == 0 and fin('clean') == 8 and len(A['clean']['final']['weights']) == 1),
  ('SIGKILL: survivors fail within 1 s and the job resumes from step 60', A['kill']['survivor_errors']['first_s'] < 1 and A['kill']['resumed_from'] == 60 and A['kill']['exit'] == 0),
  ('SIGSTOP: all 7 survivors wait for the 15 s timeout', A['freeze']['survivor_errors']['count'] == 7 and 14.5 <= A['freeze']['survivor_errors']['first_s'] <= 17),
  ('SIGSTOP: then about 30 s more to get rid of the frozen process', 44 < A['freeze']['respawned_s'] < 50),
  ('--shutdown-timeout 5 does not shorten that', 44 < A['freeze_shutdown5']['respawned_s'] < 50),
  ('watchdog on a frozen worker: names rank 3, new workers within 10 s', A['freeze_watchdog']['watchdog']['ranks'] == [3] and A['freeze_watchdog']['watchdog']['verdict'] == 'process not running' and A['freeze_watchdog']['respawned_s'] < 10),
  ('watchdog on a stuck worker with a fresh heartbeat: names rank 3 by its phase', A['stuck_watchdog']['watchdog']['ranks'] == [3] and 'never reached' in A['stuck_watchdog']['watchdog']['verdict'] and A['stuck_watchdog']['respawned_s'] < 10),
  ('full restore: final weights within 1e-6 of the uninterrupted run', A['kill']['final']['max_weight_diff_vs_clean'] < 1e-6),
  ('full restore after a warm-up pass: identical bit for bit', A['warmup']['final']['weights'] == A['clean']['final']['weights']),
  ('weights-only restore: a real difference, over 1e-3', A['weights_only']['final']['max_weight_diff_vs_clean'] > 1e-3),
  ('no checkpoint: all 70 steps repeated', A['no_checkpoint']['steps_repeated'] == 70 and A['no_checkpoint']['exit'] == 0),
  ('killed while saving, atomic: resumes from step 60', A['atomic_save']['resumed_from'] == 60 and A['atomic_save']['exit'] == 0),
  ('killed while saving, not atomic: never trains again, restarts used up', A['naive_save']['exit'] != 0 and A['naive_save']['restarts'] == 3 and 'resumed_from' not in A['naive_save']),
  ('damaged newest checkpoint: rejected by checksum, the previous one used', damaged[1]['checkpoints_rejected'] == ['ckpt-000120.pt'] and damaged[1]['first_start_from'] == 100),
  ('a bug that comes back uses every restart at the same step', A['bug']['faults'] == [70] * 4 and A['bug']['exit'] != 0),
  ('default store: the first attempt always forms, the restart mostly does not', S['default']['first_attempt_formed'] == 10 and S['default']['recovered'] <= 5),
  ('prefixed store and own store: 10 of 10 restarts recover', S['prefix']['recovered'] == 10 and S['own_store']['recovered'] == 10),
]
out = [('PASS' if ok else 'FAIL') + '  ' + n for n, ok in checks]
out.append('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
print('== Checks'); print('\n'.join(out))
open(d + '/checks.txt', 'w').write('\n'.join(out) + '\n')
EOF
if grep -q "^FAIL" "$OUT/checks.txt"; then exit 1; fi
