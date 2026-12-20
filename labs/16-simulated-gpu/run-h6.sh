#!/usr/bin/env bash
# H6 lab: scheduling GPU pods on four KWOK nodes with 8 GPUs each, in two racks, on Kubernetes v1.37.
#
#   Part 1  Spread against pack: sixteen 1-GPU pods with the default scheduler and with a bin-packing scheduler, then
#           an 8-GPU pod
#   Part 2  Two 8-worker jobs that each need the whole cluster, without gang scheduling: both half-placed
#   Part 3  The same with PodGroups and a gang policy: one job whole, the other waiting; then it runs
#   Part 4  The gang quorum: pods are held until minCount of them exist
#   Part 5  Topology: a gang constrained to one rack, against the default scheduler; a gang too big for any rack
#
# Needs: Docker, kind, kubectl, internet (KWOK v0.8.0 manifests). About 5 minutes. Writes out/h6-<timestamp>/.
# KEEP=1 keeps the cluster h6.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
KWOK=v0.8.0
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h6-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT" out/kwok
exec > >(tee "$OUT/run.log") 2>&1
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
note() { echo "$1=$2" >>"$OUT/facts.txt"; echo "  $1: $2"; }
ms() { date +%s%3N; }

for f in kwok.yaml stage-fast.yaml; do
  [ -s "out/kwok/$f" ] || for i in 1 2 3 4 5 6; do curl -4 -sfL -o "out/kwok/$f" "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/$f" && break; sleep 5; done
  [ -s "out/kwok/$f" ] || fail "download $f"
done
for i in 1 2 3; do kind get clusters | grep -qx h6 && break; kind create cluster --name h6 --config h6-kind.yaml --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx h6 || fail "could not create h6"
K="kubectl --context kind-h6"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
$K apply --server-side -f out/kwok/kwok.yaml >/dev/null
$K apply --server-side -f out/kwok/stage-fast.yaml >/dev/null
$K -n kube-system rollout status deploy/kwok-controller --timeout=300s >/dev/null
for i in 0 1 2 3; do
  rack=rack-a; [ $i -ge 2 ] && rack=rack-b
  cat <<EOF
---
apiVersion: v1
kind: Node
metadata:
  name: gpu-$i
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {kubernetes.io/hostname: gpu-$i, kubernetes.io/os: linux, type: kwok, topology.example.com/rack: $rack}
spec:
  taints: [{effect: NoSchedule, key: kwok.x-k8s.io/node, value: fake}]
status:
  allocatable: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
  capacity: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
EOF
done | $K apply -f - >/dev/null
for i in $(seq 1 60); do [ "$($K get nodes -l type=kwok --no-headers 2>/dev/null | grep -cw Ready)" -ge 4 ] && break; sleep 1; done
SIMG=$($K -n kube-system get pod kube-scheduler-h6-control-plane -o jsonpath='{.spec.containers[0].image}')
sed "s#IMAGE#$SIMG#" h6-binpack-scheduler.yaml | $K apply -f - >/dev/null
$K -n kube-system rollout status deploy/bin-packing-scheduler --timeout=180s >/dev/null
note p0_scheduler_image "$SIMG"
note p0_api "$($K api-resources --api-group=scheduling.k8s.io --no-headers | awk '{print $NF"("$(NF-2)")"}' | tr '\n' ' ')"
$K create ns gpu --dry-run=client -o yaml | $K apply -f - >/dev/null

# gpod <name> <gpus> [schedulerName] [podGroup] [extra labels]: a KWOK pod asking for GPUs, 1 CPU and 1Gi each
gpod() {
  local sn="" sg=""
  [ -n "${3:-}" ] && sn="schedulerName: $3"
  [ -n "${4:-}" ] && sg="schedulingGroup: {podGroupName: $4}"
  cat <<EOF
---
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: gpu, labels: {job: "${5:-none}"}}
spec:
  $sn
  $sg
  terminationGracePeriodSeconds: 0
  nodeSelector: {type: kwok}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  containers: [{name: c, image: fake-image, resources: {requests: {cpu: "1", memory: 1Gi}, limits: {nvidia.com/gpu: $2}}}]
EOF
}
pgroup() { # pgroup <name> <minCount> [rack-constrained yes]
  local tc=""
  [ "${3:-}" = yes ] && tc="  schedulingConstraints: {topology: [{key: topology.example.com/rack}]}"
  cat <<EOF | $K apply -f - >/dev/null
apiVersion: scheduling.k8s.io/v1beta1
kind: PodGroup
metadata: {name: $1, namespace: gpu}
spec:
  schedulingPolicy: {gang: {minCount: $2}}
$tc
EOF
}
pernode() { # pod count and GPUs per node for pods matching a label selector
  $K -n gpu get pods ${1:+-l $1} -o json | "$PY" -c '
import json, sys, collections
c = collections.Counter(); g = collections.Counter()
for p in json.load(sys.stdin)["items"]:
    n = p["spec"].get("nodeName")
    if n:
        c[n] += 1; g[n] += int(p["spec"]["containers"][0]["resources"]["limits"]["nvidia.com/gpu"])
print(" ".join("%s=%dpods/%dgpu" % (n, c[n], g[n]) for n in sorted(c)) or "none")'; }
bound() { $K -n gpu get pods ${1:+-l $1} -o jsonpath='{range .items[?(@.spec.nodeName)]}{.metadata.name}{"\n"}{end}' | grep -c . || true; }
racks() { # racks used by pods matching a selector
  for n in $($K -n gpu get pods -l "$1" -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u); do $K get node "$n" -o jsonpath='{.metadata.labels.topology\.example\.com/rack}{"\n"}'; done | sort -u | tr '\n' ' '; }
clean() { $K -n gpu delete pods --all --grace-period=0 --force >/dev/null 2>&1 || true; $K -n gpu delete podgroups --all >/dev/null 2>&1 || true
  for i in $(seq 1 60); do [ "$($K -n gpu get pods --no-headers 2>/dev/null | wc -l)" -eq 0 ] && break; sleep 1; done; }
settle() { sleep "${1:-8}"; }

banner "Part 1: spread against pack"
for sched in default bin-packing; do
  sn=""; [ $sched = bin-packing ] && sn=bin-packing
  for i in $(seq 0 15); do gpod "one-$i" 1 "$sn" "" ones; done | $K apply -f - >/dev/null
  for i in $(seq 1 60); do [ "$(bound job=ones)" -ge 16 ] && break; sleep 1; done
  note "p1_${sched}_placement" "$(pernode job=ones)"
  gpod big 8 "$sn" "" big | $K apply -f - >/dev/null; settle
  note "p1_${sched}_8gpu_pod" "$($K -n gpu get pod big -o jsonpath='{.status.phase}/{.spec.nodeName}') $($K -n gpu get pod big -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}')"
  clean
done

banner "Part 2: two jobs that each need the whole cluster, no gang"
for i in $(seq 0 7); do gpod "a-$i" 4 "" "" job-a; gpod "b-$i" 4 "" "" job-b; done | $K apply -f - >/dev/null
settle 12
note p2_job_a_bound "$(bound job=job-a)/8"
note p2_job_b_bound "$(bound job=job-b)/8"
note p2_placement "$(pernode)"
clean

banner "Part 3: the same jobs as gangs"
pgroup job-a 8; pgroup job-b 8
for i in $(seq 0 7); do gpod "a-$i" 4 "" job-a job-a; gpod "b-$i" 4 "" job-b job-b; done | $K apply -f - >/dev/null
settle 15
A=$(bound job=job-a); B=$(bound job=job-b)
note p3_job_a_bound "$A/8"
note p3_job_b_bound "$B/8"
WIN=job-a; LOSE=job-b; [ "$B" -gt "$A" ] && { WIN=job-b; LOSE=job-a; }
note p3_winner_status "$($K -n gpu get podgroup $WIN -o jsonpath='{range .status.conditions[*]}{.type}={.status}({.reason}) {end}')"
note p3_waiting_status "$($K -n gpu get podgroup $LOSE -o jsonpath='{range .status.conditions[*]}{.type}={.status}({.reason}): {.message} {end}')"
note p3_waiting_pod_message "$($K -n gpu get pod ${LOSE#job-}-0 -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}: {.status.conditions[?(@.type=="PodScheduled")].message}')"
t0=$(ms)
$K -n gpu delete pods -l job=$WIN --grace-period=0 --force >/dev/null 2>&1
for i in $(seq 1 120); do [ "$(bound job=$LOSE)" -ge 8 ] && break; sleep 0.5; done
note p3_ms_until_waiting_job_bound "$(( $(ms) - t0 ))"
note p3_waiting_job_bound_after "$(bound job=$LOSE)/8"
clean

banner "Part 4: the gang quorum"
pgroup quorum 4
for i in 0 1 2; do gpod "q-$i" 1 "" quorum quorum; done | $K apply -f - >/dev/null
settle 10
note p4_bound_with_3_of_4 "$(bound job=quorum)"
note p4_pod_condition "$($K -n gpu get pod q-0 -o jsonpath='{range .status.conditions[*]}{.type}={.status}({.reason}) {end}')"
t0=$(ms)
gpod q-3 1 "" quorum quorum | $K apply -f - >/dev/null
for i in $(seq 1 60); do [ "$(bound job=quorum)" -ge 4 ] && break; sleep 0.5; done
note p4_ms_4th_pod_to_all_bound "$(( $(ms) - t0 ))"
note p4_bound_with_4_of_4 "$(bound job=quorum)"
clean

banner "Part 5: topology"
for i in 0 1 2 3; do gpod "free-$i" 4 "" "" free; done | $K apply -f - >/dev/null
for i in $(seq 1 60); do [ "$(bound job=free)" -ge 4 ] && break; sleep 1; done
note p5_default_placement "$(pernode job=free)"
note p5_default_racks "$(racks job=free)"
clean
pgroup rack 4 yes
for i in 0 1 2 3; do gpod "r-$i" 4 "" rack rack; done | $K apply -f - >/dev/null
for i in $(seq 1 60); do [ "$(bound job=rack)" -ge 4 ] && break; sleep 1; done
note p5_rack_constraint "$($K -n gpu get podgroup rack -o jsonpath='{.spec.schedulingConstraints}')"
note p5_rack_placement "$(pernode job=rack)"
note p5_rack_racks "$(racks job=rack)"
clean
pgroup too-big 5 yes
for i in 0 1 2 3 4; do gpod "t-$i" 4 "" too-big too-big; done | $K apply -f - >/dev/null
settle 12
note p5_too_big_bound "$(bound job=too-big)/5"
note p5_too_big_status "$($K -n gpu get podgroup too-big -o jsonpath='{range .status.conditions[*]}{.type}={.status}({.reason}): {.message} {end}')"
note p5_too_big_pod_message "$($K -n gpu get pod t-0 -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}')"
clean
pgroup no-rack 5
for i in 0 1 2 3 4; do gpod "u-$i" 4 "" no-rack no-rack; done | $K apply -f - >/dev/null
settle 10
note p5_same_without_constraint "$(bound job=no-rack)/5 $(pernode job=no-rack)"
clean

banner "Checks"
"$PY" - "$OUT/facts.txt" >"$OUT/checks.txt" <<'EOF'
import re, sys
f = dict(l.rstrip('\n').split('=', 1) for l in open(sys.argv[1]) if '=' in l)
gpus = lambda s: sorted(int(x) for x in re.findall(r'/(\d+)gpu', s))
checks = [
  ('PodGroup and Workload served from scheduling.k8s.io/v1beta1', 'PodGroup(scheduling.k8s.io/v1beta1)' in f['p0_api'] and 'Workload(scheduling.k8s.io/v1beta1)' in f['p0_api']),
  ('default scheduler spread sixteen 1-GPU pods over all four nodes', len(gpus(f['p1_default_placement'])) == 4 and sum(gpus(f['p1_default_placement'])) == 16),
  ('so an 8-GPU pod was Pending with 16 GPUs free', f['p1_default_8gpu_pod'].startswith('Pending/') and 'Insufficient nvidia.com/gpu' in f['p1_default_8gpu_pod']),
  ('bin-packing scheduler filled two nodes', gpus(f['p1_bin-packing_placement']) == [8, 8]),
  ('so the 8-GPU pod ran', f['p1_bin-packing_8gpu_pod'].startswith('Running/gpu-')),
  ('without gangs both jobs were partly placed, neither complete', 0 < int(f['p2_job_a_bound'].split('/')[0]) < 8 and 0 < int(f['p2_job_b_bound'].split('/')[0]) < 8),
  ('with gangs one job was placed whole and the other not at all', sorted([f['p3_job_a_bound'], f['p3_job_b_bound']]) == ['0/8', '8/8']),
  ('the winning PodGroup reports PodGroupInitiallyScheduled=True', 'PodGroupInitiallyScheduled=True' in f['p3_winner_status']),
  ('the waiting job ran after the first was deleted', f['p3_waiting_job_bound_after'] == '8/8'),
  ('quorum: 3 of 4 pods were held, none bound', f['p4_bound_with_3_of_4'] == '0'),
  ('quorum: the 4th pod released all four', f['p4_bound_with_4_of_4'] == '4'),
  ('default scheduler put four 4-GPU pods across both racks', len(f['p5_default_racks'].split()) == 2),
  ('rack-constrained gang put all four in one rack', len(f['p5_rack_racks'].split()) == 1 and sum(gpus(f['p5_rack_placement'])) == 16),
  ('a gang too big for any rack was not placed at all', f['p5_too_big_bound'] == '0/5'),
  ('the same gang without the constraint was placed', f['p5_same_without_constraint'].startswith('5/5')),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name h6 >/dev/null 2>&1; fi
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
