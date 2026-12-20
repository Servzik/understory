#!/usr/bin/env bash
# H12 lab: a second batch system next to Kueue, fair sharing between weighted teams, and showback from queue usage.
# Two KWOK nodes of 8 GPUs (16 in total) on a kind cluster with both Volcano v1.16.1 and Kueue v0.21.0.
#
#   Part 1  Volcano: two VolcanoJobs that each need all 16 GPUs (minAvailable 8): gang scheduling in Volcano's own
#           scheduler. Compare with Kueue in H11, where the waiting job had no pods.
#   Part 2  Kueue fair sharing: three ClusterQueues with weights 1, 1 and 2 sharing a 16-GPU Cohort pool. Team a fills
#           the pool alone; then teams b and c submit; Kueue preempts towards weighted shares.
#   Part 3  Showback: the ClusterQueues' GPU usage sampled every 5 s for 60 s, integrated to GPU-hours per team and
#           idle GPU-hours, priced at H8's fetched AWS Capacity Block rate.
#
# Needs: Docker, kind, kubectl, internet (manifests and images). About 7 minutes. Writes out/h12-<timestamp>/.
# KEEP=1 keeps the cluster h12.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
KUEUE=v0.21.0 KWOK=v0.8.0 VOLCANO=v1.16.1
PRICE=5.970   # USD per H100 GPU-hour, AWS p5.48xlarge Capacity Block, fetched in H8 on 2026-12-05
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h12-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT" out/kwok
exec > >(tee "$OUT/run.log") 2>&1
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
note() { echo "$1=$2" >>"$OUT/facts.txt"; echo "  $1: $2"; }
get() { [ -s "$2" ] || for i in 1 2 3 4 5 6; do curl -4 -sfL -o "$2" "$1" && break; sleep 5; done; [ -s "$2" ] || fail "download $1"; }
get "https://github.com/kubernetes-sigs/kueue/releases/download/$KUEUE/manifests.yaml" "out/kueue-$KUEUE.yaml"
get "https://raw.githubusercontent.com/volcano-sh/volcano/$VOLCANO/installer/volcano-development.yaml" "out/volcano-$VOLCANO.yaml"
for f in kwok.yaml stage-fast.yaml; do get "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/$f" "out/kwok/$f"; done
"$PY" - "out/kueue-$KUEUE.yaml" "out/kueue-fair.yaml" <<'EOF'
import sys
s = open(sys.argv[1], encoding='utf-8').read()
a = "    #fairSharing:\n    #  preemptionStrategies: [LessThanOrEqualToFinalShare, LessThanInitialShare]\n"
assert a in s
s = s.replace(a, "    fairSharing:\n      preemptionStrategies: [LessThanOrEqualToFinalShare, LessThanInitialShare]\n", 1)
open(sys.argv[2], 'w', encoding='utf-8', newline='\n').write(s)
EOF

for i in 1 2 3; do kind get clusters | grep -qx h12 && break; kind create cluster --name h12 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx h12 || fail "could not create h12"
K="kubectl --context kind-h12"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
$K apply --server-side -f out/kwok/kwok.yaml >/dev/null
$K apply --server-side -f out/kwok/stage-fast.yaml >/dev/null
$K delete stage pod-complete >/dev/null
$K -n kube-system rollout status deploy/kwok-controller --timeout=300s >/dev/null
for n in gpu-a gpu-b; do cat <<EOF; done | $K apply -f - >/dev/null
---
apiVersion: v1
kind: Node
metadata:
  name: $n
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {kubernetes.io/hostname: $n, type: kwok, handbook.example/gpu-model: h100}
spec:
  taints: [{effect: NoSchedule, key: kwok.x-k8s.io/node, value: fake}]
status:
  allocatable: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
  capacity: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
EOF

banner "Part 1: Volcano gang scheduling"
$K apply --server-side -f "out/volcano-$VOLCANO.yaml" >/dev/null
for d in volcano-admission volcano-controllers volcano-scheduler; do $K -n volcano-system rollout status deploy/$d --timeout=300s >/dev/null; done
sleep 10
note p1_volcano_images "$($K -n volcano-system get deploy -o jsonpath='{range .items[*]}{.spec.template.spec.containers[0].image} {end}')"
note p1_scheduler_conf "$($K -n volcano-system get cm volcano-scheduler-configmap -o jsonpath='{.data.volcano-scheduler\.conf}' | grep -o 'actions: "[^"]*"')"
vcjob() {
  cat <<EOF | $K apply -f - >/dev/null
apiVersion: batch.volcano.sh/v1alpha1
kind: Job
metadata: {name: $1, namespace: default}
spec:
  schedulerName: volcano
  minAvailable: 8
  queue: default
  tasks:
    - replicas: 8
      name: worker
      template:
        spec:
          restartPolicy: Never
          tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
          nodeSelector: {type: kwok}
          containers: [{name: c, image: fake-image, resources: {requests: {cpu: "1", memory: 1Gi}, limits: {nvidia.com/gpu: 2}}}]
EOF
}
for i in 1 2 3 4 5; do vcjob whole-1 2>/dev/null && break; sleep 5; done
vcjob whole-2
sleep 25
for j in whole-1 whole-2; do
  note "p1_${j}" "pods=$($K get pods -l volcano.sh/job-name=$j --no-headers 2>/dev/null | wc -l) running=$($K get pods -l volcano.sh/job-name=$j --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l) podgroup=$($K get podgroups -o jsonpath="{range .items[?(@.metadata.ownerReferences[0].name==\"$j\")]}{.status.phase}{end}") job=$($K get jobs.batch.volcano.sh $j -o jsonpath='{.status.state.phase}')"
done
WAIT=whole-2; [ "$($K get pods -l volcano.sh/job-name=whole-2 --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)" -gt 0 ] && WAIT=whole-1
note p1_waiting_podgroup_msg "$($K get podgroups -o jsonpath="{range .items[?(@.metadata.ownerReferences[0].name==\"$WAIT\")]}{.status.conditions[-1].reason}: {.status.conditions[-1].message}{end}")"
note p1_waiting_pod_msg "$($K get pods -l volcano.sh/job-name=$WAIT -o jsonpath='{.items[0].status.conditions[?(@.type=="PodScheduled")].message}')"
$K delete jobs.batch.volcano.sh --all >/dev/null
for i in $(seq 1 60); do [ "$($K get pods -n default --no-headers 2>/dev/null | wc -l)" -eq 0 ] && break; sleep 1; done

banner "Part 2: Kueue fair sharing"
$K apply --server-side -f out/kueue-fair.yaml >/dev/null
$K -n kueue-system rollout status deploy/kueue-controller-manager --timeout=300s >/dev/null
for i in $(seq 1 60); do $K get --raw /api/v1/namespaces/kueue-system/endpoints/kueue-webhook-service 2>/dev/null | grep -q '"ip"' && break; sleep 2; done
sleep 5
cat <<EOF >"$OUT/queues.yaml"
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: h100}
spec:
  nodeLabels: {handbook.example/gpu-model: h100}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: Cohort
metadata: {name: research}
spec:
  resourceGroups:
    - coveredResources: [cpu, memory, nvidia.com/gpu]
      flavors:
        - name: h100
          resources:
            - {name: cpu, nominalQuota: 192}
            - {name: memory, nominalQuota: 2Ti}
            - {name: nvidia.com/gpu, nominalQuota: 16}
EOF
for t in a:1 b:1 c:2; do n=${t%:*}; w=${t#*:}; cat <<EOF >>"$OUT/queues.yaml"
---
apiVersion: v1
kind: Namespace
metadata: {name: team-$n}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: cq-$n}
spec:
  cohortName: research
  fairSharing: {weight: "$w"}
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: team-$n}}
  preemption: {reclaimWithinCohort: Any, withinClusterQueue: LowerPriority}
  resourceGroups:
    - coveredResources: [cpu, memory, nvidia.com/gpu]
      flavors:
        - name: h100
          resources:
            - {name: cpu, nominalQuota: 0}
            - {name: memory, nominalQuota: 0}
            - {name: nvidia.com/gpu, nominalQuota: 0}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: lq, namespace: team-$n}
spec:
  clusterQueue: cq-$n
EOF
done
for i in 1 2 3 4 5; do $K apply -f "$OUT/queues.yaml" >"$OUT/queues-apply.txt" 2>&1 && break; sleep 5; done
sed 's/^/  | /' "$OUT/queues-apply.txt"
note p2_queues "$($K get clusterqueues -o jsonpath='{range .items[*]}{.metadata.name}:w={.spec.fairSharing.weight}:active={.status.conditions[?(@.type=="Active")].status} {end}')"
kjob() { # kjob <team> <name>: one pod with 2 GPUs
  cat <<EOF
---
apiVersion: batch/v1
kind: Job
metadata: {name: $2, namespace: team-$1, labels: {kueue.x-k8s.io/queue-name: lq}}
spec:
  template:
    spec:
      restartPolicy: Never
      containers: [{name: c, image: fake-image, resources: {requests: {cpu: "1", memory: 1Gi}, limits: {nvidia.com/gpu: 2}}}]
EOF
}
usage() { $K get clusterqueue "cq-$1" -o jsonpath='{range .status.flavorsUsage[*].resources[?(@.name=="nvidia.com/gpu")]}{.total}{end}'; }
shares() { echo "a=$(usage a) b=$(usage b) c=$(usage c)"; }
for i in $(seq 1 8); do kjob a a$i; done | $K apply -f - >/dev/null
for i in $(seq 1 60); do [ "$(usage a)" = 16 ] && break; sleep 0.5; done
sleep 3
note p2_team_a_alone "$(shares)"
for i in $(seq 1 8); do kjob b b$i; kjob c c$i; done | $K apply -f - >/dev/null
for i in $(seq 1 120); do [ "$(shares)" = "a=4 b=4 c=8" ] && break; sleep 1; done
sleep 5
note p2_after_b_c "$(shares)"
note p2_weighted_shares "$($K get clusterqueues -o jsonpath='{range .items[*]}{.metadata.name}={.status.fairSharing.weightedShare} {end}')"
note p2_preempted_a "$($K -n team-a get workloads -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Preempted")].reason} {end}' | tr ' ' '\n' | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
note p2_pending "a=$($K -n team-a get workloads -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Admitted")].status}{"\n"}{end}' | grep -vc True) b=$($K -n team-b get workloads -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Admitted")].status}{"\n"}{end}' | grep -vc True) c=$($K -n team-c get workloads -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Admitted")].status}{"\n"}{end}' | grep -vc True)"

banner "Part 3: showback from queue usage"
: >"$OUT/usage.csv"
for i in $(seq 0 12); do echo "$(date +%s) $(usage a) $(usage b) $(usage c)" >>"$OUT/usage.csv"; [ "$i" = 6 ] && $K -n team-c delete job c1 c2 c3 c4 --wait=false >/dev/null; sleep 5; done
"$PY" - "$OUT/usage.csv" "$PRICE" <<'EOF' | tee "$OUT/showback.txt"
import sys
rows = [list(map(int, l.split())) for l in open(sys.argv[1]) if l.strip()]
price = float(sys.argv[2])
gpu_s = {'a': 0.0, 'b': 0.0, 'c': 0.0, 'idle': 0.0}
for (t0, *u0), (t1, *_) in zip(rows, rows[1:]):
    dt = t1 - t0
    for k, v in zip('abc', u0):
        gpu_s[k] += v * dt
    gpu_s['idle'] += (16 - sum(u0)) * dt
total = sum(gpu_s.values())
print('window %d s, 16 GPUs' % (rows[-1][0] - rows[0][0]))
for k in ('a', 'b', 'c', 'idle'):
    h = gpu_s[k] / 3600
    print('%-5s %7.3f GPU-hours  %5.1f%%  $%.2f' % ('team-' + k if k != 'idle' else 'idle', h, 100 * gpu_s[k] / total, h * price))
EOF

banner "Checks"
"$PY" - "$OUT/facts.txt" "$OUT/showback.txt" >"$OUT/checks.txt" <<'EOF'
import re, sys
f = dict(l.rstrip('\n').split('=', 1) for l in open(sys.argv[1]) if '=' in l)
sb = open(sys.argv[2]).read()
j1, j2 = f['p1_whole-1'], f['p1_whole-2']
run = [x for x in (j1, j2) if 'running=8' in x]; wait = [x for x in (j1, j2) if 'running=0' in x]
checks = [
  ('Volcano: one whole-cluster job runs all 8 pods', len(run) == 1),
  ('Volcano: the other job has its pods created but none running (gang held in the scheduler)', len(wait) == 1 and 'pods=8' in wait[0]),
  ('Kueue: three ClusterQueues with weights 1, 1, 2, active', f['p2_queues'].split() == ['cq-a:w=1:active=True', 'cq-b:w=1:active=True', 'cq-c:w=2:active=True']),
  ('team a alone borrowed the whole 16-GPU pool', f['p2_team_a_alone'] == 'a=16 b=0 c=0'),
  ('fair sharing settled at weighted shares 4 / 4 / 8', f['p2_after_b_c'] == 'a=4 b=4 c=8'),
  ("team a's surplus was preempted to get there", 'InCohortFairSharing' in f['p2_preempted_a'] or 'Fair' in f['p2_preempted_a']),
  ('showback covers every GPU-second: teams plus idle sum to 100%', abs(sum(float(x) for x in re.findall(r'([\d.]+)%', sb)) - 100) < 0.5),
  ('freed GPUs were re-used: idle GPU time under 20% of the window', float(re.search(r'idle\s+[\d.]+ GPU-hours\s+([\d.]+)%', sb).group(1)) < 20),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name h12 >/dev/null 2>&1; fi
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
