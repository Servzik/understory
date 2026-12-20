#!/usr/bin/env bash
# H21 lab: service levels for a training platform, and what LoRA changes for it.
#
#   Part 1  30 simulated days of jobs on 448 nodes (h21_slo.py, seeded): naive success rate against platform reliability,
#           queue wait, recovery time and goodput from the same records
#   Part 2  Full fine-tuning against LoRA on a small transformer (h21_lora.py), measured on the CPU
#
# Needs: Docker and the PyTorch image (as H1). No GPU. About 2 minutes. Writes out/h21-<timestamp>/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
TORCH=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h21-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")
"$PY" h21_slo.py | tr -d '\r' >"$OUT/slo.json"
docker run --rm -v "$W:/lab:ro" "$TORCH" python /lab/h21_lora.py | tr -d '\r' >"$OUT/lora.json"

"$PY" - "$OUT" <<'EOF'
import json, sys
d = sys.argv[1]
s, l = (json.load(open(f'{d}/{n}.json')) for n in ('slo', 'lora'))
print('Part 1'); print(json.dumps(s, indent=1)); print('Part 2'); print(json.dumps(l, indent=1))
f, a = l['full'], l['lora']
print('LoRA against full: trainable %.2f%%, checkpoint %.1fx smaller, weights only %.1fx smaller, step %.2fx' % (
    100 * a['trainable'] / f['trainable'], f['checkpoint_bytes'] / a['checkpoint_bytes'], f['weights_only_bytes'] / a['weights_only_bytes'], a['step_ms'] / f['step_ms']))
B = s['by_class']
checks = [
  ('every job has exactly one result', sum(s['results'].values()) == s['jobs']),
  ('the naive success rate is far below platform reliability', s['platform_reliability'] - s['naive_success'] > 0.15),
  ('large jobs are interrupted more often than fine-tunes', B['large']['interrupted_share'] > 5 * B['fine-tune']['interrupted_share']),
  ('the average hides it: large jobs are less reliable than fine-tunes', B['large']['platform_reliability'] < B['fine-tune']['platform_reliability']),
  ('goodput is below 1 and above 0.9', 0.9 < s['goodput_of_owned_jobs'] < 1),
  ('both ways of fine-tuning learned task 2', l['base_loss_task2'] > 1 and f['loss_task2'] < 0.1 and a['loss_task2'] < 0.1),
  ('LoRA trains under 10% of the parameters', a['trainable'] < 0.1 * f['trainable']),
  ('the LoRA checkpoint is over 10x smaller', f['checkpoint_bytes'] > 10 * a['checkpoint_bytes']),
  ('merging the adapter changes the output by less than 1e-3', l['merge_max_diff'] < 1e-3),
]
out = [('PASS' if ok else 'FAIL') + '  ' + n for n, ok in checks]
out.append('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
print('== Checks'); print('\n'.join(out))
open(d + '/checks.txt', 'w').write('\n'.join(out) + '\n')
EOF
if grep -q "^FAIL" "$OUT/checks.txt"; then exit 1; fi
