#!/usr/bin/env bash
# H10 lab: three GPU failure modes you can see without breaking hardware.
#
#   Part 1  Throttling: a full-GPU kernel for 60 s while nvidia-smi samples clocks, power, temperature and the clock
#           event (throttle) reasons every 500 ms; ECC and remapped-row fields as this GPU reports them
#   Part 2  A straggler: 8 gloo processes, one slowed; every rank's step time follows it; per-rank compute time finds it
#   Part 3  Draining a GPU node without killing a training job: cordon, then a drain blocked by a PodDisruptionBudget,
#           then a drain after the job is allowed to go (kind + a KWOK GPU node)
#
# Needs: NVIDIA GPU, Docker with --gpus, the PyTorch image (as H1), kind, kubectl, internet (KWOK manifests).
# About 5 minutes. Writes out/h10-<timestamp>/. KEEP=1 keeps the cluster h10.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
KWOK=v0.8.0
TORCH=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
SLIM=python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h10-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT" ../16-simulated-gpu/out/kwok
exec > >(tee "$OUT/run.log") 2>&1
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
note() { echo "$1=$2" >>"$OUT/facts.txt"; echo "  $1: $2"; }
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")
W16=$(cygpath -w "$HERE/../16-simulated-gpu" 2>/dev/null || echo "$HERE/../16-simulated-gpu")

echo "== Part 1: throttling under a full-GPU load"
Q=timestamp,clocks.sm,clocks.max.sm,power.draw,temperature.gpu,utilization.gpu,clocks_event_reasons.active,clocks_event_reasons.sw_power_cap,clocks_event_reasons.hw_slowdown,clocks_event_reasons.sw_thermal_slowdown,clocks_event_reasons.hw_thermal_slowdown,clocks_event_reasons.hw_power_brake_slowdown,clocks_event_reasons.gpu_idle
docker run --rm --gpus all -v "$W16:/lab16:ro" "$SLIM" sh -c "
  nvidia-smi --query-gpu=ecc.mode.current,remapped_rows.pending,remapped_rows.failure,retired_pages.pending,clocks_event_reasons_counters.sw_power_cap,clocks_event_reasons_counters.sw_thermal_slowdown --format=csv > /tmp/before.csv
  nvidia-smi --query-gpu=$Q --format=csv,noheader,nounits -lms 500 > /tmp/samples.csv &
  S=\$!; sleep 5
  python /lab16/h5_share.py spin 6000000 700 > /tmp/spin.json
  sleep 5; kill \$S
  nvidia-smi --query-gpu=clocks_event_reasons_counters.sw_power_cap,clocks_event_reasons_counters.sw_thermal_slowdown --format=csv,noheader > /tmp/after.csv
  cat /tmp/before.csv; echo ===; cat /tmp/after.csv; echo ===; cat /tmp/samples.csv" >"$OUT/p1-raw.txt"
"$PY" - "$OUT" <<'EOF' | tee "$OUT/p1-summary.txt"
import json, statistics as st, sys
d = sys.argv[1]
parts = open(d + '/p1-raw.txt').read().split('===\n')
before, after, samples = parts[0].strip().splitlines(), parts[1].strip(), parts[2].strip().splitlines()
print('before: ' + ' | '.join(before))
print('counters after: ' + after)
rows = [[c.strip() for c in l.split(',')] for l in samples if l.count(',') >= 12]
def num(x):
    try: return float(x)
    except ValueError: return None
load = [r for r in rows if num(r[5]) is not None and num(r[5]) >= 90]
idle = [r for r in rows if num(r[5]) is not None and num(r[5]) < 10]
out = {'samples': len(rows), 'load_samples': len(load), 'idle_samples': len(idle)}
if load:
    out['load_sm_clock_median'] = st.median(num(r[1]) for r in load)
    out['load_sm_clock_min'] = min(num(r[1]) for r in load)
    out['max_sm_clock'] = num(load[0][2])
    out['load_power_median_w'] = st.median(num(r[3]) for r in load)
    out['load_temp_max_c'] = max(num(r[4]) for r in load)
    names = ['sw_power_cap', 'hw_slowdown', 'sw_thermal_slowdown', 'hw_thermal_slowdown', 'hw_power_brake_slowdown']
    out['load_reason_active_pct'] = {n: round(100 * sum(r[7 + i] == 'Active' for r in load) / len(load)) for i, n in enumerate(names)}
if idle:
    out['idle_sm_clock_median'] = st.median(num(r[1]) for r in idle)
    out['idle_gpu_idle_reason_pct'] = round(100 * sum(r[12] == 'Active' for r in idle) / len(idle))
print(json.dumps(out))
json.dump(out, open(d + '/p1.json', 'w'))
EOF

echo "== Part 2: a straggler"
docker run --rm "$TORCH" true >/dev/null 2>&1 || true
{ docker run --rm --shm-size=2g -v "$W:/lab:ro" "$TORCH" python /lab/h10_straggler.py 8 30 -1 40 40
  docker run --rm --shm-size=2g -v "$W:/lab:ro" "$TORCH" python /lab/h10_straggler.py 8 30 5 40 80; } | tee "$OUT/p2.jsonl"

echo "== Part 3: draining a GPU node under a training job"
for f in kwok.yaml stage-fast.yaml; do
  [ -s "../16-simulated-gpu/out/kwok/$f" ] || for i in 1 2 3 4 5 6; do curl -4 -sfL -o "../16-simulated-gpu/out/kwok/$f" "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/$f" && break; sleep 5; done
done
for i in 1 2 3; do kind get clusters | grep -qx h10 && break; kind create cluster --name h10 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx h10 || fail "could not create h10"
K="kubectl --context kind-h10"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
$K apply --server-side -f ../16-simulated-gpu/out/kwok/kwok.yaml >/dev/null
$K apply --server-side -f ../16-simulated-gpu/out/kwok/stage-fast.yaml >/dev/null
$K -n kube-system rollout status deploy/kwok-controller --timeout=300s >/dev/null
for n in gpu-a gpu-b; do cat <<EOF; done | $K apply -f - >/dev/null
---
apiVersion: v1
kind: Node
metadata:
  name: $n
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {kubernetes.io/hostname: $n, type: kwok}
spec:
  taints: [{effect: NoSchedule, key: kwok.x-k8s.io/node, value: fake}]
status:
  allocatable: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
  capacity: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
EOF
for i in $(seq 1 60); do [ "$($K get nodes -l type=kwok --no-headers 2>/dev/null | grep -cw Ready)" -ge 2 ] && break; sleep 1; done
cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Namespace
metadata: {name: train}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: week-long-job, namespace: train}
spec:
  maxUnavailable: 0
  selector: {matchLabels: {job: week-long}}
EOF
# the job's workers, owned by a controller (drain refuses to evict bare pods without --force)
cat <<EOF | $K apply -f - >/dev/null
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: worker, namespace: train}
spec:
  replicas: 4
  podManagementPolicy: Parallel
  serviceName: worker
  selector: {matchLabels: {job: week-long}}
  template:
    metadata: {labels: {job: week-long}}
    spec:
      nodeSelector: {kubernetes.io/hostname: gpu-a}
      tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
      containers: [{name: c, image: fake-image, resources: {limits: {nvidia.com/gpu: 2}}}]
EOF
for i in $(seq 1 60); do [ "$($K -n train get pods --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)" -ge 4 ] && break; sleep 1; done
note p3_workers_running "$($K -n train get pods --field-selector=status.phase=Running --no-headers | wc -l)"
note p3_pdb "$($K -n train get pdb week-long-job -o jsonpath='disruptionsAllowed={.status.disruptionsAllowed} currentHealthy={.status.currentHealthy}')"
# step 1: cordon (a GPU on gpu-a reported XID 48 + 63, say): no new work lands there, running work continues
$K cordon gpu-a >/dev/null
note p3_cordoned "unschedulable=$($K get node gpu-a -o jsonpath='{.spec.unschedulable}') taints=$($K get node gpu-a -o jsonpath='{range .spec.taints[*]}{.key}:{.effect} {end}')"
cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: newcomer, namespace: train}
spec:
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  nodeSelector: {type: kwok}
  containers: [{name: c, image: fake-image, resources: {limits: {nvidia.com/gpu: 2}}}]
EOF
sleep 6
note p3_newcomer_node "$($K -n train get pod newcomer -o jsonpath='{.spec.nodeName}')"
# step 2: a drain now would kill the job; the PDB refuses evictions
set +e
$K drain gpu-a --ignore-daemonsets --delete-emptydir-data --timeout=20s >"$OUT/p3-drain1.txt" 2>&1; rc=$?
set -e
note p3_drain_with_pdb_rc "$rc"
note p3_drain_with_pdb_msg "$(grep -m1 -o 'Cannot evict pod as it would violate the pod.s disruption budget[^.]*' "$OUT/p3-drain1.txt" || true)"
note p3_workers_after_blocked_drain "$($K -n train get pods -l job=week-long --field-selector=status.phase=Running --no-headers | wc -l)"
# step 3: the job checkpoints and its owner allows the disruption: then the drain goes through
$K -n train patch pdb week-long-job --type=merge -p '{"spec":{"maxUnavailable":4}}' >/dev/null
sleep 3
set +e
$K drain gpu-a --ignore-daemonsets --delete-emptydir-data --timeout=60s >"$OUT/p3-drain2.txt" 2>&1; rc=$?
set -e
note p3_drain_after_release_rc "$rc"
note p3_pods_left_on_gpu_a "$($K get pods -A --field-selector=spec.nodeName=gpu-a,metadata.namespace=train --no-headers 2>/dev/null | wc -l)"

echo "== Checks"
"$PY" - "$OUT" >"$OUT/checks.txt" <<'EOF'
import json, sys
d = sys.argv[1]
p1 = json.load(open(d + '/p1.json'))
p2 = [json.loads(l) for l in open(d + '/p2.jsonl') if l.strip()]
f = dict(l.rstrip('\n').split('=', 1) for l in open(d + '/facts.txt') if '=' in l)
base, slow = p2
checks = [
  ('Part 1 sampled the GPU idle and under load', p1['load_samples'] >= 60 and p1['idle_samples'] >= 4),
  ('idle samples report the gpu_idle clock event reason', p1.get('idle_gpu_idle_reason_pct', 0) >= 50),
  ('under load the SM clock stayed below the maximum', p1['load_sm_clock_median'] < p1['max_sm_clock']),
  ('under load a power or thermal reason was active in some samples', any(v > 0 for v in p1['load_reason_active_pct'].values())),
  ('without a straggler, step times are similar across ranks', max(base['step_ms']) < 1.3 * min(base['step_ms'])),
  ('one slow rank slows every rank: all step times at least 1.6x the baseline', min(slow['step_ms']) >= 1.6 * max(base['step_ms']) * 0.9),
  ('per-rank compute time names the slow rank', slow['suspect'] == slow['slow_rank']),
  ('the healthy ranks spend their extra time waiting, not computing', all(slow['wait_ms'][r] > slow['wait_ms'][slow['slow_rank']] for r in range(slow['ranks']) if r != slow['slow_rank'])),
  ('cordon: new GPU work lands on the other node', f['p3_newcomer_node'] == 'gpu-b'),
  ('drain blocked by the PDB, job still running', f['p3_drain_with_pdb_rc'] != '0' and 'disruption budget' in f['p3_drain_with_pdb_msg'] and f['p3_workers_after_blocked_drain'] == '4'),
  ('after the job allows it, the drain completes and the node is empty', f['p3_drain_after_release_rc'] == '0' and f['p3_pods_left_on_gpu_a'] == '0'),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name h10 >/dev/null 2>&1; fi
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
