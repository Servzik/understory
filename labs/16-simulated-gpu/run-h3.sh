#!/usr/bin/env bash
# H3 lab: how a GPU becomes a schedulable Kubernetes resource, with the handbook's own device plugin and the real GPU
# behind Docker Desktop (WSL 2), then scheduling rules at fleet scale with KWOK fake GPU nodes.
#
#   Part 1  Before any plugin: the node has no nvidia.com/gpu; a pod that asks for one stays Pending
#   Part 2  Plugin up: registration, capacity, the pending pod scheduled, what Allocate put in the container
#   Part 3  No overcommit: one device, a second pod waits until the first is gone; a pod without a request gets nothing
#   Part 4  Health: a device marked unhealthy leaves allocatable but not capacity, and the running pod keeps running
#   Part 5  Plugin removed: what the node reports afterwards
#   Part 6  API validation of GPU requests and limits (server-side dry run)
#   Part 7  KWOK: three fake 8-GPU nodes with a taint and a product label: tolerations, fragmentation, node selection
#
# Needs: Docker Desktop with GPU support (WSL 2 and an NVIDIA driver), kind, kubectl, internet (images, KWOK v0.8.0).
# About 6 minutes on a warm image cache. Writes out/h3-<timestamp>/. KEEP=1 keeps the cluster h3.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
KWOK=v0.8.0
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h3-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT" out/kwok
exec > >(tee "$OUT/run.log") 2>&1
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
ms() { date +%s%3N; }
note() { echo "$1=$2" >>"$OUT/facts.txt"; echo "  $1: $2"; }

docker info --format '{{json .CDISpecDirs}} {{json .DiscoveredDevices}}' 2>/dev/null | grep -q 'nvidia.com/gpu' \
  || fail "Docker reports no NVIDIA CDI device: this lab needs Docker Desktop with GPU support"
for f in kwok.yaml stage-fast.yaml; do
  [ -s "out/kwok/$f" ] || for i in 1 2 3 4 5 6; do curl -4 -sfL -o "out/kwok/$f" "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/$f" && break; sleep 5; done
  [ -s "out/kwok/$f" ] || fail "download $f"
done
docker build -q -t handbook-gpu-device-plugin:h3 deviceplugin >/dev/null
for i in 1 2 3; do kind get clusters | grep -qx h3 && break; kind create cluster --name h3 --config h3-kind.yaml --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx h3 || fail "could not create h3"
K="kubectl --context kind-h3"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
kind load docker-image --name h3 handbook-gpu-device-plugin:h3 >/dev/null
$K create configmap h2-cuda --from-file=h2_cuda.py=../24-gpu/h2_cuda.py --dry-run=client -o yaml | $K apply -f - >/dev/null
gpu() { $K get node h3-worker -o jsonpath="{.status.$1.nvidia\.com/gpu}"; }
phase() { $K get pod "$1" -o jsonpath='{.status.phase}' 2>/dev/null; }
schedmsg() { $K get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}'; }
waitphase() { # waitphase <pod> <phase> <seconds>
  for i in $(seq 1 "$3"); do [ "$(phase "$1")" = "$2" ] && return 0; sleep 1; done; return 1; }
# a pod that holds a GPU and sleeps (same image as gpu-test, so nothing new to pull)
holder() {
  cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  restartPolicy: Never
  terminationGracePeriodSeconds: 1
  containers:
    - name: main
      image: python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
      imagePullPolicy: IfNotPresent
      command: ["sh", "-c", "echo devices=\$HANDBOOK_GPU_DEVICE_IDS; ls /dev/dxg 2>&1; sleep 3600"]
      resources: {limits: {nvidia.com/gpu: ${2:-1}}}
EOF
}

banner "Part 1: before any device plugin"
note p1_capacity "'$(gpu capacity)'"
note p1_allocatable "'$(gpu allocatable)'"
$K apply -f h3-gpu-pod.yaml >/dev/null
sleep 8
note p1_gpu_test_phase "$(phase gpu-test)"
note p1_gpu_test_sched "$(schedmsg gpu-test)"

banner "Part 2: the device plugin"
t0=$(ms)
$K apply -f h3-plugin.yaml >/dev/null
$K -n kube-system rollout status ds/handbook-gpu-device-plugin --timeout=120s >/dev/null
t1=$(ms)
for i in $(seq 1 120); do [ "$(gpu allocatable)" = 1 ] && break; sleep 0.5; done
t2=$(ms)
note p2_ms_apply_to_plugin_ready "$(( t1 - t0 ))"
note p2_capacity "$(gpu capacity)"
note p2_allocatable "$(gpu allocatable)"
note p2_ms_ready_to_allocatable "$(( t2 - t1 ))"
for i in $(seq 1 60); do [ -n "$($K get pod gpu-test -o jsonpath='{.spec.nodeName}')" ] && break; sleep 0.5; done
note p2_ms_apply_to_scheduled "$(( $(ms) - t0 ))"
note p2_gpu_test_node "$($K get pod gpu-test -o jsonpath='{.spec.nodeName}')"
waitphase gpu-test Succeeded 600 || fail "gpu-test did not succeed: $(phase gpu-test)"
$K logs gpu-test -c main >"$OUT/gpu-test.log"
note p2_gpu_test_qos "$($K get pod gpu-test -o jsonpath="{.status.qosClass}")"
sed 's/^/  | /' "$OUT/gpu-test.log"
PLUGIN=$($K -n kube-system get pod -l app=handbook-gpu-device-plugin -o jsonpath='{.items[0].metadata.name}')
$K -n kube-system logs "$PLUGIN" >"$OUT/plugin-1.log"
sed 's/^/  plugin | /' "$OUT/plugin-1.log"
$K get pod gpu-test -o jsonpath='{.spec.containers[0].resources}' >"$OUT/gpu-test-resources.json"; echo >>"$OUT/gpu-test-resources.json"
note p2_gpu_test_resources "$(cat "$OUT/gpu-test-resources.json")"
docker exec h3-worker ls /var/lib/kubelet/device-plugins >"$OUT/device-plugins-dir.txt"
note p2_device_plugins_dir "$(tr '\n' ' ' <"$OUT/device-plugins-dir.txt")"
$K delete pod gpu-test --wait=true >/dev/null

banner "Part 3: one device, no overcommit"
holder holder-a
waitphase holder-a Running 300 || fail "holder-a not Running"
holder holder-b
sleep 8
note p3_holder_b_phase "$(phase holder-b)"
note p3_holder_b_sched "$(schedmsg holder-b)"
note p3_allocated "$($K describe node h3-worker | grep -E '^\s+nvidia.com/gpu' | tail -1 | tr -s ' ')"
t0=$(ms)
$K delete pod holder-a --wait=true >/dev/null
waitphase holder-b Running 120 || fail "holder-b not Running after holder-a deleted"
note p3_ms_delete_to_b_running "$(( $(ms) - t0 ))"
note p3_holder_b_log "$($K logs holder-b | tr '\n' ' ')"
cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: no-gpu}
spec:
  restartPolicy: Never
  nodeSelector: {handbook.example/gpu-node: "true"}
  containers:
    - name: main
      image: python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
      imagePullPolicy: IfNotPresent
      command: ["sh", "-c", "echo devices=[\$HANDBOOK_GPU_DEVICE_IDS]; ls /dev/dxg 2>&1; ls /usr/lib/wsl 2>&1 | sed -n 1p"]
EOF
waitphase no-gpu Succeeded 120 || fail "no-gpu did not finish"
note p3_no_gpu_log "$($K logs no-gpu | tr '\n' ' ')"
$K delete pod no-gpu --wait=false >/dev/null

banner "Part 4: an unhealthy device"
DEV=$($K logs holder-b | sed -n 's/^devices=//p' | tr -d '\r')
t0=$(ms)
docker exec h3-worker touch "/var/run/handbook-gpu/unhealthy-$DEV"
for i in $(seq 1 60); do [ "$(gpu allocatable)" = 0 ] && break; sleep 0.5; done
note p4_ms_to_allocatable_0 "$(( $(ms) - t0 ))"
note p4_capacity "$(gpu capacity)"
note p4_allocatable "$(gpu allocatable)"
sleep 5
note p4_holder_b_phase "$(phase holder-b)"
# ResourceHealthStatus (beta, on by default since v1.36): the kubelet copies device health into the pod's status
note p4_holder_b_resource_status "$($K get pod holder-b -o jsonpath='{.status.containerStatuses[0].allocatedResourcesStatus}')"
holder holder-c
sleep 8
note p4_holder_c_phase "$(phase holder-c)"
note p4_holder_c_sched "$(schedmsg holder-c)"
$K delete pod holder-b --wait=true >/dev/null
sleep 8
note p4_holder_c_phase_after_b_deleted "$(phase holder-c)"
t0=$(ms)
docker exec h3-worker rm "/var/run/handbook-gpu/unhealthy-$DEV"
for i in $(seq 1 60); do [ "$(gpu allocatable)" = 1 ] && break; sleep 0.5; done
note p4_ms_to_allocatable_1 "$(( $(ms) - t0 ))"
waitphase holder-c Running 120 || fail "holder-c not Running after the device recovered"
note p4_holder_c_phase_after_recovery "$(phase holder-c)"
$K -n kube-system logs "$PLUGIN" >"$OUT/plugin-2.log"
note p4_plugin_health_lines "$(grep 'health:' "$OUT/plugin-2.log" | sed 's/^[0-9/]* [0-9:]* //' | tr '\n' ';')"

banner "Part 5: the plugin removed"
t0=$(ms)
$K delete -f h3-plugin.yaml --wait=true >/dev/null
for i in $(seq 1 120); do [ "$(gpu allocatable)" = 0 ] && break; sleep 0.5; done
note p5_ms_to_allocatable_0 "$(( $(ms) - t0 ))"
note p5_capacity "$(gpu capacity)"
note p5_allocatable "$(gpu allocatable)"
note p5_holder_c_phase "$(phase holder-c)"
sleep 5
note p5_holder_c_resource_status "$($K get pod holder-c -o jsonpath='{.status.containerStatuses[0].allocatedResourcesStatus}')"
note p5_device_plugins_dir "$(docker exec h3-worker ls /var/lib/kubelet/device-plugins | tr '\n' ' ')"
$K delete pod holder-c --wait=false >/dev/null

banner "Part 6: API validation of GPU requests and limits (dry run)"
dry() { # dry <name> <resources-yaml>
  local r
  r=$(cat <<EOF | $K apply --dry-run=server -o jsonpath='{.spec.containers[0].resources}' -f - 2>&1 || true
apiVersion: v1
kind: Pod
metadata: {name: v-$1}
spec:
  containers: [{name: c, image: x, resources: $2}]
EOF
)
  note "p6_$1" "$(echo "$r" | tr '\n' ' ')"
}
dry limits-only '{limits: {nvidia.com/gpu: 1}}'
dry requests-only '{requests: {nvidia.com/gpu: 1}}'
dry unequal '{requests: {nvidia.com/gpu: 1}, limits: {nvidia.com/gpu: 2}}'
dry equal '{requests: {nvidia.com/gpu: 2}, limits: {nvidia.com/gpu: 2}}'
dry fraction '{limits: {nvidia.com/gpu: 500m}}'

banner "Part 7: KWOK fake GPU nodes"
$K apply --server-side -f out/kwok/kwok.yaml >/dev/null
$K apply --server-side -f out/kwok/stage-fast.yaml >/dev/null
$K -n kube-system rollout status deploy/kwok-controller --timeout=300s >/dev/null
for i in 0 1 2; do cat <<EOF; done | $K apply -f - >/dev/null
---
apiVersion: v1
kind: Node
metadata:
  name: gpu-node-$i
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {kubernetes.io/hostname: gpu-node-$i, kubernetes.io/os: linux, type: kwok, nvidia.com/gpu.product: A100-SXM4-40GB}
spec:
  taints: [{effect: NoSchedule, key: nvidia.com/gpu, value: present}]
status:
  allocatable: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
  capacity: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
EOF
for i in $(seq 1 60); do [ "$($K get nodes -l type=kwok --no-headers 2>/dev/null | grep -cw Ready)" -ge 3 ] && break; sleep 1; done
note p7_fake_nodes "$($K get nodes -l type=kwok -o jsonpath='{range .items[*]}{.metadata.name}={.status.allocatable.nvidia\.com/gpu} {end}')"
fake() { # fake <name> <gpus> <toleration yes|no> [product]
  local tol="" sel="type: kwok"
  [ "$3" = yes ] && tol="tolerations: [{key: nvidia.com/gpu, operator: Exists, effect: NoSchedule}]"
  [ -n "${4:-}" ] && sel="$sel, nvidia.com/gpu.product: $4"
  cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: fleet}
spec:
  nodeSelector: {$sel}
  $tol
  containers: [{name: c, image: fake-image, resources: {limits: {nvidia.com/gpu: $2}}}]
EOF
}
fphase() { $K -n fleet get pod "$1" -o jsonpath='{.status.phase}/{.spec.nodeName}'; }
fmsg() { $K -n fleet get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}'; }
$K create ns fleet --dry-run=client -o yaml | $K apply -f - >/dev/null
fake no-toleration 1 no; sleep 5
note p7_no_toleration "$(fphase no-toleration) $(fmsg no-toleration)"
$K -n fleet delete pod no-toleration --wait=false >/dev/null
fake train-0 6 yes; fake train-1 6 yes; fake train-2 6 yes
for i in $(seq 1 30); do [ "$($K -n fleet get pods --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)" -ge 3 ] && break; sleep 1; done
note p7_six_gpu_pods "$(for p in train-0 train-1 train-2; do printf '%s=%s ' $p "$(fphase $p)"; done)"
note p7_free_per_node "$(for n in 0 1 2; do printf 'gpu-node-%s=%s ' $n $(( 8 - $($K get pods -A --field-selector=spec.nodeName=gpu-node-$n -o jsonpath='{range .items[*]}{.spec.containers[0].resources.limits.nvidia\.com/gpu}{"\n"}{end}' | awk '{s+=$1} END {print s+0}') )); done)"
fake want-4 4 yes; sleep 5
note p7_four_gpu_pod "$(fphase want-4) $(fmsg want-4)"
fake want-t4 1 yes TESLA-T4; sleep 5
note p7_wrong_product "$(fphase want-t4) $(fmsg want-t4)"
fake want-a100 1 yes A100-SXM4-40GB; sleep 5
note p7_right_product "$(fphase want-a100)"

banner "Checks"
"$PY" - "$OUT/facts.txt" "$OUT/gpu-test.log" "$OUT/plugin-1.log" >"$OUT/checks.txt" <<'EOF'
import json, re, sys
f = dict(l.rstrip('\n').split('=', 1) for l in open(sys.argv[1]) if '=' in l)
log, plog = open(sys.argv[2]).read(), open(sys.argv[3]).read()
cuda = json.loads([l for l in log.splitlines() if l.startswith('{')][-1])
checks = [
  ('before the plugin the node has no nvidia.com/gpu', f['p1_capacity'] == "''" and f['p1_allocatable'] == "''"),
  ('and a pod that asks for one is Pending: Insufficient', f['p1_gpu_test_phase'] == 'Pending' and 'Insufficient nvidia.com/gpu' in f['p1_gpu_test_sched']),
  ('after registration capacity and allocatable are 1', f['p2_capacity'] == '1' and f['p2_allocatable'] == '1'),
  ('the pending pod was scheduled to the GPU node', f['p2_gpu_test_node'] == 'h3-worker'),
  ('limits only: requests were defaulted to the limit', json.loads(f['p2_gpu_test_resources'])['requests'] == {'nvidia.com/gpu': '1'}),
  ('Allocate gave the container its device id, /dev/dxg and the driver path', 'HANDBOOK_GPU_DEVICE_IDS=h3-worker-gpu-0' in log and '/dev/dxg' in log and 'LD_LIBRARY_PATH=/usr/lib/wsl/lib' in log),
  ('nvidia-smi inside the pod lists the GPU', re.search(r'^GPU 0: .*\(UUID: GPU-', log, re.M) is not None),
  ('CUDA works from the pod (runtime 13.5, 1 device, malloc ok)', cuda['runtime_version'] == 13050 and cuda['device_count'] == 1 and cuda['malloc_1mib'] == 'cudaSuccess'),
  ('the plugin logged registration and the Allocate call', 'registered with the kubelet' in plog and 'Allocate: container gets devices [h3-worker-gpu-0]' in plog),
  ('the kubelet socket and the plugin socket share the directory', 'kubelet.sock' in f['p2_device_plugins_dir'] and 'handbook-gpu.sock' in f['p2_device_plugins_dir']),
  ('a second pod waits while the only device is held', f['p3_holder_b_phase'] == 'Pending' and 'Insufficient nvidia.com/gpu' in f['p3_holder_b_sched']),
  ('and runs once the first pod is deleted, with the same device', 'devices=h3-worker-gpu-0' in f['p3_holder_b_log']),
  ('a pod without a GPU request on the GPU node gets no device', 'devices=[]' in f['p3_no_gpu_log'] and 'No such file' in f['p3_no_gpu_log']),
  ('unhealthy: allocatable 0, capacity still 1', f['p4_capacity'] == '1' and f['p4_allocatable'] == '0'),
  ('the pod already using the unhealthy device keeps running', f['p4_holder_b_phase'] == 'Running'),
  ('the pod status reports the device Unhealthy (allocatedResourcesStatus)', 'h3-worker-gpu-0' in f['p4_holder_b_resource_status'] and 'Unhealthy' in f['p4_holder_b_resource_status']),
  ('a new pod stays Pending while the device is unhealthy, even once it is free', f['p4_holder_c_phase'] == 'Pending' and f['p4_holder_c_phase_after_b_deleted'] == 'Pending'),
  ('recovery: allocatable back to 1 and the waiting pod runs', f['p4_holder_c_phase_after_recovery'] == 'Running'),
  ('plugin removed: allocatable drops to 0', f['p5_allocatable'] == '0'),
  ('validation: requests without limits rejected', 'is invalid' in f['p6_requests-only'] and 'limit' in f['p6_requests-only'].lower()),
  ('validation: requests different from limits rejected', 'is invalid' in f['p6_unequal']),
  ('validation: equal requests and limits accepted', 'is invalid' not in f['p6_equal']),
  ('validation: a fractional GPU rejected', 'is invalid' in f['p6_fraction']),
  ('KWOK: three fake nodes with 8 GPUs each', f['p7_fake_nodes'].split() == ['gpu-node-%d=8' % i for i in range(3)]),
  ('a pod without a toleration for the GPU taint is not scheduled', f['p7_no_toleration'].startswith('Pending/') and 'untolerated taint' in f['p7_no_toleration']),
  ('three 6-GPU pods land on three different nodes', len({v.split('/')[1] for v in re.findall(r'=(\S+)', f['p7_six_gpu_pods'])}) == 3 and f['p7_six_gpu_pods'].count('Running/') == 3),
  ('fragmentation: 6 GPUs free in total, a 4-GPU pod still Pending', sum(int(x) for x in re.findall(r'=(\d+)', f['p7_free_per_node'])) == 6 and f['p7_four_gpu_pod'].startswith('Pending/') and 'Insufficient nvidia.com/gpu' in f['p7_four_gpu_pod']),
  ('a product label the fleet does not have keeps the pod Pending', f['p7_wrong_product'].startswith('Pending/') and 'selector' in f['p7_wrong_product']),
  ('the matching product label schedules', f['p7_right_product'].startswith('Running/gpu-node-')),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name h3 >/dev/null 2>&1; fi
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
