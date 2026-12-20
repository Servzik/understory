#!/usr/bin/env bash
# H5 lab: sharing one real GPU by time-slicing, first between processes (Docker), then between pods that each hold a
# "replica" of the GPU advertised by the handbook's device plugin with --count=4 (Kubernetes, the H3 setup).
# The workloads come from h5_share.py: hand-written PTX kernels run through the CUDA driver API, no toolkit needed.
#
#   Part 1  The device as one process sees it
#   Part 2  Compute: 1, 2 and 4 processes running the same full-GPU kernel at the same moment
#   Part 3  Memory: what a second process can allocate, and how fast it can write, next to a 6 GiB neighbour
#   Part 4  Faults: one process writes to address 0 while another computes
#   Part 5  Kubernetes: four replicas of one GPU; four pods, a fifth Pending; equal shares for a 2-replica pod
#
# MIG, MPS and vGPU need data-centre GPUs, Linux or a hypervisor; they are covered from NVIDIA's documentation.
# Needs: Docker Desktop with GPU support (WSL 2), kind, kubectl, internet. About 6 minutes.
# Writes out/h5-<timestamp>/. KEEP=1 keeps the cluster h5.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h5-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
exec > >(tee "$OUT/run.log") 2>&1
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
IMG=python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
ITERS=6000000
W=$(cygpath -w "$HERE" 2>/dev/null || echo "$HERE")
gpu() { docker run --rm --gpus all -v "$W:/lab:ro" "$IMG" sh -c "$1"; }

docker info --format '{{json .DiscoveredDevices}}' | grep -q 'nvidia.com/gpu' || fail "Docker reports no NVIDIA CDI device"

banner "Part 1: the device"
gpu 'python /lab/h5_share.py info' | tee "$OUT/p1-info.json"

banner "Part 2: 1, 2 and 4 processes on one GPU"
gpu "python /lab/h5_share.py spin $ITERS 20; python /lab/h5_share.py multi 2 $ITERS 10; python /lab/h5_share.py multi 4 $ITERS 10" >"$OUT/p2.jsonl"
"$PY" - "$OUT/p2.jsonl" <<'EOF' | tee "$OUT/p2-summary.txt"
import json, statistics as st, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
alone = rows[0]; base = st.median(alone['launch_ms'][2:])
print('alone: median launch %.1f ms (%d launches)' % (base, len(alone['launch_ms'])))
for r in rows[1:]:
    ps = r['procs']; meds = [st.median(p['launch_ms'][1:]) for p in ps]
    span = max(p['end'] for p in ps) - min(p['start'] for p in ps)
    work = sum(len(p['launch_ms']) for p in ps)
    rate = work / span; base_rate = 1000 / base
    print('n=%d: median launch per process %s ms; %.1f x alone; all launches %.2f/s against %.2f/s alone = %.0f%%'
          % (r['n'], ' '.join('%.0f' % m for m in meds), st.median(meds) / base, rate, base_rate, 100 * rate / base_rate))
EOF

banner "Part 3: memory next to a neighbour"
gpu 'python /lab/h5_share.py alloc 4096 0
S=$(python -c "import time;print(time.time()+3)")
python /lab/h5_share.py alloc 6144 20 $S & sleep 9; python /lab/h5_share.py alloc 4096 0; wait' >"$OUT/p3.jsonl"
sed 's/^/  /' "$OUT/p3.jsonl"

banner "Part 4: a fault in one process"
gpu "python /lab/h5_share.py spin $ITERS 40 & python /lab/h5_share.py fault 1.5; wait" >"$OUT/p4.jsonl"
cut -c1-300 "$OUT/p4.jsonl" | sed 's/^/  /'

banner "Part 5: four replicas of one GPU in Kubernetes"
docker build -q -t handbook-gpu-device-plugin:h3 deviceplugin >/dev/null
for i in 1 2 3; do kind get clusters | grep -qx h5 && break; kind create cluster --name h5 --config h3-kind.yaml --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx h5 || fail "could not create h5"
K="kubectl --context kind-h5"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
kind load docker-image --name h5 handbook-gpu-device-plugin:h3 >/dev/null
$K create configmap h5-share --from-file=h5_share.py=h5_share.py --dry-run=client -o yaml | $K apply -f - >/dev/null
sed 's/--count=1/--count=4/' h3-plugin.yaml | $K apply -f - >/dev/null
$K -n kube-system rollout status ds/handbook-gpu-device-plugin --timeout=120s >/dev/null
for i in $(seq 1 60); do [ "$($K get node h5-worker -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')" = 4 ] && break; sleep 1; done
echo "  node h5-worker: capacity $($K get node h5-worker -o jsonpath='{.status.capacity.nvidia\.com/gpu}'), allocatable $($K get node h5-worker -o jsonpath='{.status.allocatable.nvidia\.com/gpu}') nvidia.com/gpu"
sharepod() { # sharepod <name> <gpus> <command>
  cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  restartPolicy: Never
  containers:
    - name: main
      image: $IMG
      imagePullPolicy: IfNotPresent
      command: ["sh", "-c", "echo devices=\$HANDBOOK_GPU_DEVICE_IDS; $3"]
      resources: {limits: {nvidia.com/gpu: $2}}
      volumeMounts: [{name: cfg, mountPath: /cfg}]
  volumes: [{name: cfg, configMap: {name: h5-share}}]
EOF
}
phase() { $K get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
# warm the node's image cache so all pods start together
sharepod warm 1 'python /cfg/h5_share.py info'
for i in $(seq 1 300); do [ "$(phase warm)" = Succeeded ] && break; sleep 1; done
$K logs warm >"$OUT/p5-warm.log"; sed 's/^/  warm | /' "$OUT/p5-warm.log"
$K delete pod warm --wait=true >/dev/null
# 5a: four 1-replica pods start the same kernel at the same moment; a fifth waits
AT=$(( $(date +%s) + 25 ))
for p in a b c d; do sharepod share-$p 1 "python /cfg/h5_share.py spin $ITERS 10 $AT"; done
sharepod share-e 1 "python /cfg/h5_share.py info"
sleep 8
echo "  share-e: $(phase share-e) / $($K get pod share-e -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}')"
echo "share_e_phase=$(phase share-e)" >"$OUT/p5-facts.txt"
for p in a b c d; do for i in $(seq 1 120); do [ "$(phase share-$p)" = Succeeded ] && break; sleep 1; done; done
for p in a b c d; do $K logs share-$p >"$OUT/p5a-$p.log"; done
$K delete pod share-a share-b share-c share-d share-e --wait=true >/dev/null
# 5b: two 1-replica pods and one 2-replica pod at the same moment
AT=$(( $(date +%s) + 20 ))
sharepod one-a 1 "python /cfg/h5_share.py spin $ITERS 10 $AT"
sharepod one-b 1 "python /cfg/h5_share.py spin $ITERS 10 $AT"
sharepod two 2 "python /cfg/h5_share.py spin $ITERS 10 $AT"
for p in one-a one-b two; do for i in $(seq 1 120); do [ "$(phase $p)" = Succeeded ] && break; sleep 1; done; done
for p in one-a one-b two; do $K logs $p >"$OUT/p5b-$p.log"; done
"$PY" - "$OUT" <<'EOF' | tee "$OUT/p5-summary.txt"
import json, statistics as st, sys, glob, os
d = sys.argv[1]
def load(path):
    lines = open(path).read().splitlines()
    return lines[0].replace('devices=', ''), json.loads(lines[-1])
for part, names in (('5a', 'abcd'), ('5b', ['one-a', 'one-b', 'two'])):
    for n in names:
        dev, r = load(os.path.join(d, 'p%s-%s.log' % (part, n)))
        print('%s %s: devices %s, median launch %.0f ms, first start %.3f' % (part, n, dev, st.median(r['launch_ms'][1:]), r['start']))
EOF

banner "Checks"
"$PY" - "$OUT" <<'EOF' >"$OUT/checks.txt"
import json, re, statistics as st, sys, os
d = sys.argv[1]
info = json.loads(open(os.path.join(d, 'p1-info.json')).read().strip().splitlines()[-1])
p2 = [json.loads(l) for l in open(os.path.join(d, 'p2.jsonl')) if l.strip()]
base = st.median(p2[0]['launch_ms'][2:])
med = lambda r: st.median(st.median(p['launch_ms'][1:]) for p in r['procs'])
def eff(r):
    span = max(p['end'] for p in r['procs']) - min(p['start'] for p in r['procs'])
    return sum(len(p['launch_ms']) for p in r['procs']) / span / (1000 / base)
p3 = [json.loads(l) for l in open(os.path.join(d, 'p3.jsonl')) if l.strip()]
p4 = [json.loads(l) for l in open(os.path.join(d, 'p4.jsonl')) if l.strip()]
spinner = [r for r in p4 if 'launch_ms' in r][0]; fault = [r for r in p4 if 'fault_sync' in r][0]
s5 = open(os.path.join(d, 'p5-summary.txt')).read()
facts = dict(l.strip().split('=', 1) for l in open(os.path.join(d, 'p5-facts.txt')))
m5 = {m.group(1): float(m.group(2)) for m in re.finditer(r'^5\w (\S+?): devices .*?median launch (\d+) ms', s5, re.M)}
dev5 = {m.group(1): m.group(2) for m in re.finditer(r'^5\w (\S+?): devices (\S+),', s5, re.M)}
checks = [
  ('one GPU seen: name, SM count and memory', info['sms'] > 0 and info['total_mib'] > 0),
  ('2 processes: each launch takes at least 1.8x as long as alone', med(p2[1]) >= 1.8 * base),
  ('4 processes: each launch takes at least 3.6x as long as alone', med(p2[2]) >= 3.6 * base),
  ('sharing does not add throughput: all launches together at most 105% of one process alone', eff(p2[1]) <= 1.05 and eff(p2[2]) <= 1.05),
  ('memory: a second process allocates next to a 6 GiB neighbour without any limit applied by the GPU', p3[1]['got_mib'] == 6144 and p3[2]['got_mib'] > 0),
  ('memory: the neighbour slows the second process\'s first writes at least 2x', p3[2]['memset_gb_s'] * 2 <= p3[0]['memset_gb_s']),
  ('fault: the faulting process gets CUDA_ERROR_ILLEGAL_ADDRESS, and its context stays broken', fault['fault_sync'] == 'CUDA_ERROR_ILLEGAL_ADDRESS' and fault['later_alloc'] == 'CUDA_ERROR_ILLEGAL_ADDRESS'),
  ('fault: the other process finished all 40 launches', len(spinner['launch_ms']) == 40),
  ('Kubernetes: four replicas advertised for one GPU, a fifth pod Pending', 'capacity 4, allocatable 4' in open(os.path.join(d, 'run.log')).read() and facts['share_e_phase'] == 'Pending'),
  ('Kubernetes: four 1-replica pods each ran at least 3x slower than alone', all(m5[k] >= 3 * base for k in 'abcd')),
  ('Kubernetes: the 2-replica pod got two device IDs', len(dev5['two'].split(',')) == 2),
  ('Kubernetes: the 2-replica pod got no more GPU time than a 1-replica pod (within 25%)', m5['two'] >= 0.75 * min(m5['one-a'], m5['one-b'])),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name h5 >/dev/null 2>&1; fi
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
