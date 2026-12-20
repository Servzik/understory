#!/usr/bin/env bash
# H11 lab: Kueue v0.21.0 on kind, with two KWOK nodes of 8 GPUs (16 in total) and two teams sharing them.
#
#   Part 0  Install: Kueue's API kinds; one ResourceFlavor; ClusterQueues cq-a and cq-b with 8 GPUs each in cohort
#           "research"; a LocalQueue per team namespace; WorkloadPriorityClasses low and high
#   Part 1  Admission: a team-a Job is created suspended, admitted, and its pods get the flavor's node labels
#   Part 2  Borrowing: a second team-a Job uses team-b's unused quota
#   Part 3  Reclaim: team-b submits work; Kueue preempts the borrowing Job
#   Part 4  Priority: a high-priority team-a Job preempts a low-priority one inside cq-a
#   Part 5  Two Jobs that each need all 16 GPUs: one admitted whole, the other suspended with no pods (H6's deadlock)
#   Part 6  Quota above physical capacity: an admitted Job whose pods cannot all be placed is evicted by waitForPodsReady
#
# Needs: Docker, kind, kubectl, internet (Kueue v0.21.0 and KWOK v0.8.0 manifests, Kueue image). About 6 minutes.
# Writes out/h11-<timestamp>/. KEEP=1 keeps the cluster h11.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
KUEUE=v0.21.0 KWOK=v0.8.0
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h11-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT" out/kwok
exec > >(tee "$OUT/run.log") 2>&1
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
note() { echo "$1=$2" >>"$OUT/facts.txt"; echo "  $1: $2"; }
ms() { date +%s%3N; }
get() { [ -s "$2" ] || for i in 1 2 3 4 5 6; do curl -4 -sfL -o "$2" "$1" && break; sleep 5; done; [ -s "$2" ] || fail "download $1"; }
get "https://github.com/kubernetes-sigs/kueue/releases/download/$KUEUE/manifests.yaml" "out/kueue-$KUEUE.yaml"
for f in kwok.yaml stage-fast.yaml; do get "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/$f" "out/kwok/$f"; done
# turn on waitForPodsReady (all-or-nothing with ready pods) with a short timeout for Part 6
"$PY" - "out/kueue-$KUEUE.yaml" "out/kueue-configured.yaml" <<'EOF'
import sys
s = open(sys.argv[1], encoding='utf-8').read()
a = "    #waitForPodsReady:\n    #  timeout: 30m\n"
assert a in s
s = s.replace(a, "    waitForPodsReady:\n      timeout: 40s\n", 1)
open(sys.argv[2], 'w', encoding='utf-8', newline='\n').write(s)
EOF

for i in 1 2 3; do kind get clusters | grep -qx h11 && break; kind create cluster --name h11 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx h11 || fail "could not create h11"
K="kubectl --context kind-h11"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
$K apply --server-side -f out/kwok/kwok.yaml >/dev/null
$K apply --server-side -f out/kwok/stage-fast.yaml >/dev/null
$K delete stage pod-complete >/dev/null   # keep Job pods Running: by default KWOK completes them at once
$K -n kube-system rollout status deploy/kwok-controller --timeout=300s >/dev/null
for n in gpu-a gpu-b; do cat <<EOF; done | $K apply -f - >/dev/null
---
apiVersion: v1
kind: Node
metadata:
  name: $n
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {kubernetes.io/hostname: $n, type: kwok, handbook.example/gpu-model: a100}
spec:
  taints: [{effect: NoSchedule, key: kwok.x-k8s.io/node, value: fake}]
status:
  allocatable: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
  capacity: {cpu: "96", memory: 1Ti, pods: "110", nvidia.com/gpu: "8"}
EOF
$K apply --server-side -f out/kueue-configured.yaml >/dev/null
$K -n kueue-system rollout status deploy/kueue-controller-manager --timeout=300s >/dev/null
for i in $(seq 1 60); do $K get --raw /api/v1/namespaces/kueue-system/endpoints/kueue-webhook-service 2>/dev/null | grep -q '"ip"' && break; sleep 2; done
sleep 5

banner "Part 0: queues"
note p0_kueue_image "$($K -n kueue-system get deploy kueue-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}')"
note p0_api "$($K api-resources --api-group=kueue.x-k8s.io --no-headers | awk '{print $NF}' | sort | tr '\n' ' ')"
cat <<EOF >"$OUT/queues.yaml"
apiVersion: kueue.x-k8s.io/v1beta2
kind: ResourceFlavor
metadata: {name: a100}
spec:
  nodeLabels: {handbook.example/gpu-model: a100}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
EOF
for t in a b; do cat <<EOF >>"$OUT/queues.yaml"
---
apiVersion: v1
kind: Namespace
metadata: {name: team-$t}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: ClusterQueue
metadata: {name: cq-$t}
spec:
  cohortName: research
  namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: team-$t}}
  preemption:
    reclaimWithinCohort: Any
    withinClusterQueue: LowerPriority
  resourceGroups:
    - coveredResources: [cpu, memory, nvidia.com/gpu]
      flavors:
        - name: a100
          resources:
            - {name: cpu, nominalQuota: 96}
            - {name: memory, nominalQuota: 1Ti}
            - {name: nvidia.com/gpu, nominalQuota: 8}
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: LocalQueue
metadata: {name: lq, namespace: team-$t}
spec:
  clusterQueue: cq-$t
EOF
done
cat <<EOF >>"$OUT/queues.yaml"
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: low}
value: 100
---
apiVersion: kueue.x-k8s.io/v1beta2
kind: WorkloadPriorityClass
metadata: {name: high}
value: 1000
EOF
for i in 1 2 3 4 5; do $K apply -f "$OUT/queues.yaml" >"$OUT/queues-apply.txt" 2>&1 && break; sleep 5; done
cat "$OUT/queues-apply.txt" | sed 's/^/  | /'
note p0_cq_active "$($K get clusterqueues -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Active")].status} {end}')"

# job <ns> <name> <pods> <gpus-per-pod> [priority]: a batch Job sent to the namespace's LocalQueue
jobyaml() {
  local pri=""; [ -n "${5:-}" ] && pri="kueue.x-k8s.io/priority-class: $5"
  cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: $2
  namespace: $1
  labels: {kueue.x-k8s.io/queue-name: lq${pri:+, $pri}}
spec:
  parallelism: $3
  completions: $3
  template:
    spec:
      restartPolicy: Never
      containers: [{name: c, image: fake-image, resources: {requests: {cpu: "1", memory: 1Gi}, limits: {nvidia.com/gpu: $4}}}]
EOF
}
job() { jobyaml "$@" | $K apply -f - >/dev/null; }
wl() { $K -n "$1" get workloads -o jsonpath="{.items[?(@.metadata.ownerReferences[0].name==\"$2\")].metadata.name}" 2>/dev/null; }
cond() { $K -n "$1" get workload "$(wl "$1" "$2")" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].status}" 2>/dev/null; }
condmsg() { $K -n "$1" get workload "$(wl "$1" "$2")" -o jsonpath="{.status.conditions[?(@.type==\"$3\")].reason}: {.status.conditions[?(@.type==\"$3\")].message}" 2>/dev/null; }
running() { $K -n "$1" get pods -l "batch.kubernetes.io/job-name=$2" --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l; }
podsof() { $K -n "$1" get pods -l "batch.kubernetes.io/job-name=$2" --no-headers 2>/dev/null | wc -l; }
suspended() { $K -n "$1" get job "$2" -o jsonpath='{.spec.suspend}'; }
waitcond() { for i in $(seq 1 "${4:-60}"); do [ "$(cond "$1" "$2" "$3")" = True ] && return 0; sleep 0.5; done; return 1; }
usage() { $K get clusterqueue "$1" -o jsonpath='{range .status.flavorsUsage[*].resources[?(@.name=="nvidia.com/gpu")]}total={.total} borrowed={.borrowed}{end}'; }
clean() { for t in a b; do $K -n team-$t delete jobs --all --wait=true >/dev/null 2>&1 || true; done
  for i in $(seq 1 60); do [ "$($K get pods -n team-a --no-headers 2>/dev/null | wc -l)$($K get pods -n team-b --no-headers 2>/dev/null | wc -l)" = 00 ] && break; sleep 1; done; }

banner "Part 1: admission"
# what Kueue's webhook does to a queued Job at creation (server-side dry run: mutation without persisting)
note p1_suspended_on_create "$(jobyaml team-a a1 4 2 low | $K apply --dry-run=server -o jsonpath='{.spec.suspend}' -f -)"
t0=$(ms); job team-a a1 4 2 low
waitcond team-a a1 Admitted || fail "a1 not admitted"
note p1_ms_to_admitted "$(( $(ms) - t0 ))"
for i in $(seq 1 60); do [ "$(running team-a a1)" -ge 4 ] && break; sleep 0.5; done
note p1_running "$(running team-a a1)"
note p1_suspended_after "$(suspended team-a a1)"
note p1_pod_node_selector "$($K -n team-a get pods -l batch.kubernetes.io/job-name=a1 -o jsonpath='{.items[0].spec.nodeSelector}')"
note p1_workload "$($K -n team-a get workloads --no-headers | tr -s ' ')"
note p1_cq_a "$(usage cq-a)"

banner "Part 2: borrowing"
job team-a a2 4 2 low
waitcond team-a a2 Admitted || fail "a2 not admitted"
for i in $(seq 1 60); do [ "$(running team-a a2)" -ge 4 ] && break; sleep 0.5; done
note p2_a2_running "$(running team-a a2)"
# the ClusterQueue status is updated after admission, not with it: wait for it to settle
for i in $(seq 1 60); do usage cq-a | grep -q "borrowed=8" && break; sleep 0.5; done
note p2_cq_a "$(usage cq-a)"
note p2_cq_b "$(usage cq-b)"

banner "Part 3: reclaim"
t0=$(ms); job team-b b1 4 2 low
waitcond team-b b1 Admitted 120 || true
note p3_ms_b1_admitted "$(( $(ms) - t0 ))"
note p3_b1_admitted "$(cond team-b b1 Admitted)"
note p3_a1_admitted "$(cond team-a a1 Admitted)"
note p3_a2_admitted "$(cond team-a a2 Admitted)"
note p3_a2_evicted "$(condmsg team-a a2 Evicted)"
note p3_a2_preempted "$(condmsg team-a a2 Preempted)"
note p3_a2_suspended "$(suspended team-a a2)"
for i in $(seq 1 60); do [ "$(podsof team-a a2)" -eq 0 ] && break; sleep 0.5; done
note p3_a2_pods_left "$(podsof team-a a2)"
for i in $(seq 1 60); do usage cq-a | grep -q "total=8 borrowed=0" && usage cq-b | grep -q "total=8" && break; sleep 0.5; done
note p3_cq_a "$(usage cq-a)"
note p3_cq_b "$(usage cq-b)"

banner "Part 4: priority inside a ClusterQueue"
$K -n team-b delete job b1 --wait=true >/dev/null
waitcond team-a a2 Admitted 120 || true
note p4_a2_readmitted "$(cond team-a a2 Admitted)"
job team-a a3 4 2 high
waitcond team-a a3 Admitted 120 || true
sleep 2
note p4_a3_admitted "$(cond team-a a3 Admitted)"
note p4_a1 "$(cond team-a a1 Admitted) $(condmsg team-a a1 Preempted)"
note p4_a2 "$(cond team-a a2 Admitted) $(condmsg team-a a2 Preempted)"
clean

banner "Part 5: two jobs that each need all 16 GPUs"
job team-a whole-a 8 2 low
job team-b whole-b 8 2 low
sleep 12
note p5_whole_a "admitted=$(cond team-a whole-a Admitted) pods=$(podsof team-a whole-a) running=$(running team-a whole-a) suspend=$(suspended team-a whole-a)"
note p5_whole_b "admitted=$(cond team-b whole-b Admitted) pods=$(podsof team-b whole-b) running=$(running team-b whole-b) suspend=$(suspended team-b whole-b)"
note p5_whole_b_msg "$(condmsg team-b whole-b QuotaReserved)"
clean

banner "Part 6: quota above physical capacity, and waitForPodsReady"
$K cordon gpu-b >/dev/null   # physical capacity is now 8 GPUs, quota still says 16
t0=$(ms); job team-a over 8 2 low
waitcond team-a over Admitted 60 || true
sleep 3
note p6_admitted "$(cond team-a over Admitted)"
note p6_pods "running=$(running team-a over) pending=$($K -n team-a get pods -l batch.kubernetes.io/job-name=over --field-selector=status.phase=Pending --no-headers | wc -l)"
note p6_pending_pod_msg "$($K -n team-a get pods -l batch.kubernetes.io/job-name=over --field-selector=status.phase=Pending -o jsonpath='{.items[0].status.conditions[?(@.type=="PodScheduled")].message}')"
for i in $(seq 1 180); do [ "$(cond team-a over Evicted)" = True ] && break; sleep 1; done
note p6_s_to_evicted "$(( ($(ms) - t0) / 1000 ))"
note p6_evicted "$(condmsg team-a over Evicted)"
note p6_requeue "$(condmsg team-a over Requeued)"
$K uncordon gpu-b >/dev/null
clean

banner "Checks"
"$PY" - "$OUT/facts.txt" >"$OUT/checks.txt" <<'EOF'
import re, sys
f = dict(l.rstrip('\n').split('=', 1) for l in open(sys.argv[1]) if '=' in l)
gpu = lambda s, k: int(re.search(k + r'=(\d+)', s).group(1)) if re.search(k + r'=(\d+)', s) else 0
checks = [
  ('ClusterQueues active', f['p0_cq_active'].split() == ['cq-a=True', 'cq-b=True']),
  ('a queued Job starts suspended; Kueue admits and unsuspends it', f['p1_suspended_on_create'] == 'true' and f['p1_suspended_after'] == 'false' and f['p1_running'] == '4'),
  ("admitted pods carry the flavor's node labels", 'handbook.example/gpu-model' in f['p1_pod_node_selector']),
  ('team-a borrowed team-b\'s unused quota: 16 GPUs used, 8 borrowed', gpu(f['p2_cq_a'], 'total') == 16 and gpu(f['p2_cq_a'], 'borrowed') == 8 and f['p2_a2_running'] == '4'),
  ('reclaim: team-b admitted within its nominal quota', f['p3_b1_admitted'] == 'True'),
  ('reclaim: the borrowing Job was preempted, suspended and its pods removed; the other kept running', f['p3_a2_admitted'] != 'True' and 'Preempted' in f['p3_a2_evicted'] and f['p3_a2_suspended'] == 'true' and f['p3_a2_pods_left'] == '0' and f['p3_a1_admitted'] == 'True'),
  ('after reclaim neither queue borrows', gpu(f['p3_cq_a'], 'borrowed') == 0 and gpu(f['p3_cq_b'], 'borrowed') == 0),
  ('the preempted Job was re-admitted when quota returned', f['p4_a2_readmitted'] == 'True'),
  ('a high-priority Job preempted a low-priority one in the same ClusterQueue', f['p4_a3_admitted'] == 'True' and ('InClusterQueue' in f['p4_a1'] or 'InClusterQueue' in f['p4_a2'])),
  ('two whole-cluster Jobs: one admitted with all 16 pods running, the other suspended with no pods', ('admitted=True pods=8 running=8' in f['p5_whole_a'] and 'pods=0' in f['p5_whole_b'] and 'suspend=true' in f['p5_whole_b']) or ('admitted=True pods=8 running=8' in f['p5_whole_b'] and 'pods=0' in f['p5_whole_a'] and 'suspend=true' in f['p5_whole_a'])),
  ('quota above capacity: admitted, but only 4 of 8 pods placed', f['p6_admitted'] == 'True' and 'running=4 pending=4' in f['p6_pods']),
  ('waitForPodsReady evicted the half-placed Job', 'PodsReadyTimeout' in f['p6_evicted'] or 'PodsReady' in f['p6_evicted']),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name h11 >/dev/null 2>&1; fi
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
