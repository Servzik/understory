#!/usr/bin/env bash
# H7 lab: what a simulated GPU node can and cannot show.
#
#   Part 1  The handbook's device plugin in simulation mode on a node with no NVIDIA device: Kubernetes advertises
#           and allocates 8 GPUs; the pod gets device IDs and no GPU, and CUDA says so
#   Part 2  A fake fleet: 128 KWOK nodes with 8 GPUs each, 1,000 single-GPU pods, the free GPUs left, an 8-GPU pod
#   Part 3  Scale down to 500 pods: where the free GPUs are now, and how many 8-GPU pods fit
#   Part 4  A simulated GPU failure: one node's allocatable patched from 8 to 7, as a device plugin would report it
#
# Needs: Docker, kind, kubectl, internet (KWOK v0.8.0 manifests, nvidia/cuda and python images). About 6 minutes.
# Writes out/h7-<timestamp>/. KEEP=1 keeps the cluster h7.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
KWOK=v0.8.0 NODES=128 PODS=1000
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h7-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT" out/kwok
exec > >(tee "$OUT/run.log") 2>&1
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
note() { echo "$1=$2" >>"$OUT/facts.txt"; echo "  $1: $2"; }
ms() { date +%s%3N; }

for f in kwok.yaml stage-fast.yaml; do
  [ -s "out/kwok/$f" ] || for i in 1 2 3 4 5 6; do curl -4 -sfL -o "out/kwok/$f" "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/$f" && break; sleep 5; done
  [ -s "out/kwok/$f" ] || fail "download $f"
done
docker build -q -t handbook-gpu-device-plugin:h3 deviceplugin >/dev/null
for i in 1 2 3; do
  kind get clusters | grep -qx h7 && break
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes:\n  - role: control-plane\n  - role: worker\n    labels: {handbook.example/gpu-node: "true"}\n' \
    | kind create cluster --name h7 --config - --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break
  sleep 10
done
kind get clusters | grep -qx h7 || fail "could not create h7"
K="kubectl --context kind-h7"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
kind load docker-image --name h7 handbook-gpu-device-plugin:h3 >/dev/null

banner "Part 1: a device plugin with no device behind it"
note p1_worker_has_nvidia_dev "$(docker exec h7-worker sh -c 'ls /dev/nvidia* 2>/dev/null | wc -l')"
note p1_worker_has_wsl_libs "$(docker exec h7-worker sh -c 'ls /usr/lib/wsl/lib/libcuda.so.1 2>/dev/null | wc -l')"
# same DaemonSet as H3, but 8 devices, and a device node that does not exist: the plugin runs in simulation mode
sed -e 's/--count=1/--count=8/' -e 's#"--probe-dev-dir=/host/dev"#"--probe-dev-dir=/host/dev", "--device-node=/dev/nvidia0"#' h3-plugin.yaml | $K apply -f - >/dev/null
$K -n kube-system rollout status ds/handbook-gpu-device-plugin --timeout=120s >/dev/null
for i in $(seq 1 60); do [ "$($K get node h7-worker -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')" = 8 ] && break; sleep 1; done
note p1_allocatable "$($K get node h7-worker -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')"
note p1_plugin_log "$($K -n kube-system logs ds/handbook-gpu-device-plugin | grep 'real device' | sed 's/^[0-9/]* [0-9:]* //')"
$K create configmap h2-cuda --from-file=h2_cuda.py=../24-gpu/h2_cuda.py --dry-run=client -o yaml | $K apply -f - >/dev/null
sed 's/nvidia.com\/gpu: 1/nvidia.com\/gpu: 2/' h3-gpu-pod.yaml | $K apply -f - >/dev/null
for i in $(seq 1 600); do p=$($K get pod gpu-test -o jsonpath='{.status.phase}'); [ "$p" = Succeeded ] || [ "$p" = Failed ] && break; sleep 1; done
$K logs gpu-test -c main >"$OUT/p1-pod.log" 2>&1 || true
sed 's/^/  | /' "$OUT/p1-pod.log"
note p1_pod_phase "$($K get pod gpu-test -o jsonpath='{.status.phase}')"
note p1_allocate_log "$($K -n kube-system logs ds/handbook-gpu-device-plugin | grep 'Allocate:' | sed 's/^[0-9/]* [0-9:]* //')"
$K delete pod gpu-test --wait=false >/dev/null

banner "Part 2: a fake fleet of $NODES nodes and $(( NODES * 8 )) GPUs"
$K apply --server-side -f out/kwok/kwok.yaml >/dev/null
$K apply --server-side -f out/kwok/stage-fast.yaml >/dev/null
$K -n kube-system rollout status deploy/kwok-controller --timeout=300s >/dev/null
"$PY" - "$NODES" >"$OUT/nodes.yaml" <<'EOF'
import sys
for i in range(int(sys.argv[1])):
    print(f"""---
apiVersion: v1
kind: Node
metadata:
  name: fake-gpu-{i:03d}
  annotations: {{node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}}
  labels: {{kubernetes.io/hostname: fake-gpu-{i:03d}, kubernetes.io/os: linux, type: kwok}}
spec:
  taints: [{{effect: NoSchedule, key: kwok.x-k8s.io/node, value: fake}}]
status:
  allocatable: {{cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}}
  capacity: {{cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}}""")
EOF
t0=$(ms); $K apply -f "$OUT/nodes.yaml" >/dev/null
until [ "$($K get nodes -l type=kwok --no-headers 2>/dev/null | grep -cw Ready)" -ge "$NODES" ]; do sleep 2; done
note p2_s_nodes_ready "$(( ($(ms) - t0) / 1000 ))"
note p2_fleet_gpus "$($K get nodes -l type=kwok -o jsonpath='{range .items[*]}{.status.allocatable.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END {print s}')"
$K create ns fleet --dry-run=client -o yaml | $K apply -f - >/dev/null
cat <<EOF | $K apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: one-gpu, namespace: fleet}
spec:
  replicas: 0
  selector: {matchLabels: {app: one-gpu}}
  template:
    metadata: {labels: {app: one-gpu}}
    spec:
      nodeSelector: {type: kwok}
      tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
      containers: [{name: c, image: fake-image, resources: {requests: {cpu: "1", memory: 1Gi}, limits: {nvidia.com/gpu: 1}}}]
EOF
free_report() { # free GPUs per KWOK node -> histogram, total, nodes with all 8 free
  $K get pods -n fleet -o json | "$PY" -c '
import json, sys, collections
used = collections.Counter()
for p in json.load(sys.stdin)["items"]:
    n = p["spec"].get("nodeName")
    if n and p["status"].get("phase") in ("Running", "Pending"):
        used[n] += int(p["spec"]["containers"][0]["resources"]["limits"]["nvidia.com/gpu"])
nodes = int(sys.argv[1])
free = [8 - used.get("fake-gpu-%03d" % i, 0) for i in range(nodes)]
h = collections.Counter(free)
print("free_total=%d whole_free_nodes=%d histogram=%s" % (sum(free), h.get(8, 0), ",".join("%dfree:%d" % (k, h[k]) for k in sorted(h))))' "$NODES"; }
t0=$(ms); $K -n fleet scale deploy/one-gpu --replicas=$PODS >/dev/null
for i in $(seq 1 600); do [ "$($K -n fleet get pods --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)" -ge $PODS ] && break; sleep 2; done
note p2_s_pods_running "$(( ($(ms) - t0) / 1000 ))"
note p2_running "$($K -n fleet get pods --field-selector=status.phase=Running --no-headers | wc -l)"
note p2_free "$(free_report)"
cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: eight, namespace: fleet, labels: {app: eight}}
spec:
  nodeSelector: {type: kwok}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers: [{name: c, image: fake-image, resources: {limits: {nvidia.com/gpu: 8}}}]
EOF
sleep 8
note p2_eight_gpu_pod "$($K -n fleet get pod eight -o jsonpath='{.status.phase}/{.spec.nodeName}')"
$K -n fleet delete pod eight --grace-period=0 --force >/dev/null 2>&1

banner "Part 3: scaled down to 500 pods"
$K -n fleet scale deploy/one-gpu --replicas=500 >/dev/null
for i in $(seq 1 300); do [ "$($K -n fleet get pods --no-headers 2>/dev/null | wc -l)" -le 500 ] && break; sleep 2; done
note p3_free "$(free_report)"
for i in $(seq 0 39); do cat <<EOF; done | $K apply -f - >/dev/null
---
apiVersion: v1
kind: Pod
metadata: {name: eight-$i, namespace: fleet, labels: {app: eight}}
spec:
  nodeSelector: {type: kwok}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers: [{name: c, image: fake-image, resources: {limits: {nvidia.com/gpu: 8}}}]
EOF
sleep 15
note p3_eight_gpu_pods_running "$($K -n fleet get pods -l app=eight --field-selector=status.phase=Running --no-headers | wc -l)/40"
$K -n fleet delete pods -l app=eight --grace-period=0 --force >/dev/null 2>&1

banner "Part 4: a simulated GPU failure"
$K -n fleet scale deploy/one-gpu --replicas=0 >/dev/null
for i in $(seq 1 300); do [ "$($K -n fleet get pods --no-headers 2>/dev/null | wc -l)" -eq 0 ] && break; sleep 2; done
$K patch node fake-gpu-000 --subresource=status --type=merge -p '{"status":{"allocatable":{"nvidia.com/gpu":"7"}}}' >/dev/null
sleep 5
note p4_after_patch "capacity $($K get node fake-gpu-000 -o jsonpath='{.status.capacity.nvidia\.com/gpu}'), allocatable $($K get node fake-gpu-000 -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')"
sleep 30
note p4_after_30s "capacity $($K get node fake-gpu-000 -o jsonpath='{.status.capacity.nvidia\.com/gpu}'), allocatable $($K get node fake-gpu-000 -o jsonpath='{.status.allocatable.nvidia\.com/gpu}')"
cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: eight-on-000, namespace: fleet}
spec:
  nodeSelector: {kubernetes.io/hostname: fake-gpu-000}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers: [{name: c, image: fake-image, resources: {limits: {nvidia.com/gpu: 8}}}]
EOF
sleep 8
note p4_eight_on_failed_node "$($K -n fleet get pod eight-on-000 -o jsonpath='{.status.phase}') $($K -n fleet get pod eight-on-000 -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}')"

banner "Checks"
"$PY" - "$OUT/facts.txt" "$OUT/p1-pod.log" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
f = dict(l.rstrip('\n').split('=', 1) for l in open(sys.argv[1]) if '=' in l)
log = open(sys.argv[2]).read()
cuda = [json.loads(l) for l in log.splitlines() if l.startswith('{')]
num = lambda s, k: int(re.search(k + r'=(\d+)', s).group(1))
checks = [
  ('the worker has no NVIDIA device node and no driver libraries', f['p1_worker_has_nvidia_dev'] == '0' and f['p1_worker_has_wsl_libs'] == '0'),
  ('the plugin ran in simulation mode and the node advertised 8 GPUs', 'real device: false' in f['p1_plugin_log'] and f['p1_allocatable'] == '8'),
  ('the pod was given two device IDs', re.search(r'HANDBOOK_GPU_DEVICE_IDS=h7-worker-gpu-\d,h7-worker-gpu-\d', log) is not None),
  ('and no GPU: CUDA reported no driver', cuda and cuda[-1]['driver_version'] == 0 and cuda[-1]['device_count_rc'] != 'cudaSuccess'),
  ('the kubelet asked the plugin to allocate two devices all the same', re.search(r'Allocate: container gets devices \[h7-worker-gpu-\d h7-worker-gpu-\d\]', f['p1_allocate_log']) is not None),
  ('the fake fleet advertised 1,024 GPUs', f['p2_fleet_gpus'] == '1024'),
  ('1,000 single-GPU pods all Running', f['p2_running'] == '1000'),
  ('after 1,000 pods no node had 8 GPUs free and the 8-GPU pod was Pending', num(f['p2_free'], 'whole_free_nodes') == 0 and f['p2_eight_gpu_pod'].startswith('Pending')),
  ('after scaling down to 500, 8-GPU pods fit only on wholly free nodes, fewer than free GPUs / 8', int(f['p3_eight_gpu_pods_running'].split('/')[0]) == min(40, num(f['p3_free'], 'whole_free_nodes')) and num(f['p3_free'], 'whole_free_nodes') < num(f['p3_free'], 'free_total') // 8),
  ('a patched allocatable of 7 stuck (KWOK did not reset it)', 'allocatable 7' in f['p4_after_30s'] and 'capacity 8' in f['p4_after_30s']),
  ('and an 8-GPU pod could no longer land on that node', f['p4_eight_on_failed_node'].startswith('Pending') and 'Insufficient nvidia.com/gpu' in f['p4_eight_on_failed_node']),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name h7 >/dev/null 2>&1; fi
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
