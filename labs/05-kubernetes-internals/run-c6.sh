#!/usr/bin/env bash
# C6 lab: the scheduler. On a four-node kind cluster (three workers in three zones, 2 CPUs allocatable
# each): why a pod is Pending, required versus preferred node affinity, NoExecute taints and
# tolerationSeconds, topology spread with a tainted zone and after it recovers, pod anti-affinity,
# priority and preemption (against a PodDisruptionBudget), and the scheduler's own metrics.
# Needs Docker, kind and kubectl. Creates the kind cluster "c6" and deletes it at the end
# (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
CLUSTER=c6; NS=c6; IMG=registry.k8s.io/pause:3.10
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
k() { kubectl -n $NS "$@"; }
apply() { k apply -f - >/dev/null; }
msg() { k get events --field-selector "involvedObject.name=$1,reason=$2" -o jsonpath='{.items[-1:].message}' 2>/dev/null; }
reset() { k delete deploy,pdb --all >/dev/null 2>&1; k delete pod --all --now >/dev/null 2>&1; }
zones() { for z in zone-a zone-b zone-c; do
    nd=$(kubectl get nodes -l topology.kubernetes.io/zone=$z -o jsonpath='{.items[0].metadata.name}')
    printf '%s=%s ' $z "$(k get pods -l app=$1 --field-selector spec.nodeName=$nd,status.phase=Running --no-headers 2>/dev/null | wc -l)"; done
  echo "pending=$(k get pods -l app=$1 --field-selector status.phase=Pending --no-headers 2>/dev/null | wc -l)"; }
smetrics() { local t; t=$(k create token metrics); docker exec -e T="$t" c6-control-plane sh -c \
  'curl -sk -H "Authorization: Bearer $T" https://127.0.0.1:10259/metrics' | grep -E "$1"; }

if ! kind get clusters 2>/dev/null | grep -qx $CLUSTER; then
  kind create cluster --config c6-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
fi
kubectl config use-context kind-$CLUSTER >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
kubectl create ns $NS >/dev/null 2>&1
k create sa metrics >/dev/null 2>&1
kubectl create clusterrolebinding c6-metrics --clusterrole=system:monitoring --serviceaccount=$NS:metrics >/dev/null 2>&1

section "1. Capacity versus allocatable"
kubectl get nodes -o custom-columns='NODE:.metadata.name,ZONE:.metadata.labels.topology\.kubernetes\.io/zone,CPU:.status.capacity.cpu,ALLOCATABLE_CPU:.status.allocatable.cpu,ALLOCATABLE_MEM:.status.allocatable.memory,TAINT:.spec.taints[*].key' | sed 's/^/  /' | tee "$WORK/s1.txt"
echo "  already requested on c6-worker: $(kubectl describe node c6-worker | grep -A4 'Allocated resources' | grep -E '^ +cpu' | tr -s ' ')"
[ "$(grep -c ' zone-[abc] *32 *2 ' "$WORK/s1.txt")" = 3 ] \
  && ok "each worker has 32 CPUs of capacity but 2 allocatable (systemReserved 30): the scheduler only uses allocatable" || bad "allocatable"

section "2. Why is my pod Pending?"
apply <<EOF
apiVersion: v1
kind: Pod
metadata: {name: big}
spec: {containers: [{name: c, image: $IMG, resources: {requests: {cpu: 2500m}}}]}
EOF
sleep 5
M2=$(msg big FailedScheduling)
echo "  pod big (requests 2500m CPU): $(k get pod big -o jsonpath='{.status.phase}'), condition $(k get pod big -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}')"
echo "  FailedScheduling: $M2"
smetrics '^scheduler_(pending_pods\{queue="unschedulable"\}|unschedulable_pods)' | sed 's/^/  /' | tee "$WORK/s2.txt"
echo "$M2" | grep -q '3 Insufficient cpu' && echo "$M2" | grep -q '1 node(s) had untolerated taint' && grep -q 'unschedulable_pods{plugin="NodeResourcesFit".* 1' "$WORK/s2.txt" \
  && ok "the message counts each node's reason (3 Insufficient cpu, 1 untolerated taint); the scheduler parked the pod in its unschedulable queue, blamed on NodeResourcesFit" \
  || bad "pending pod"

section "3. Node affinity: required versus preferred"
reset
apply <<EOF
apiVersion: v1
kind: Pod
metadata: {name: required-zone-d}
spec:
  affinity: {nodeAffinity: {requiredDuringSchedulingIgnoredDuringExecution: {nodeSelectorTerms: [{matchExpressions: [{key: topology.kubernetes.io/zone, operator: In, values: [zone-d]}]}]}}}
  containers: [{name: c, image: $IMG}]
---
apiVersion: v1
kind: Pod
metadata: {name: preferred-zone-d}
spec:
  affinity: {nodeAffinity: {preferredDuringSchedulingIgnoredDuringExecution: [{weight: 100, preference: {matchExpressions: [{key: topology.kubernetes.io/zone, operator: In, values: [zone-d]}]}}]}}
  containers: [{name: c, image: $IMG}]
---
apiVersion: v1
kind: Pod
metadata: {name: preferred-zone-b}
spec:
  affinity: {nodeAffinity: {preferredDuringSchedulingIgnoredDuringExecution: [{weight: 100, preference: {matchExpressions: [{key: topology.kubernetes.io/zone, operator: In, values: [zone-b]}]}}]}}
  containers: [{name: c, image: $IMG}]
EOF
sleep 6
for p in required-zone-d preferred-zone-d preferred-zone-b; do echo "  $p: $(k get pod $p -o jsonpath='{.status.phase} {.spec.nodeName}')"; done | tee "$WORK/s3.txt"
M3=$(msg required-zone-d FailedScheduling); echo "  required-zone-d: $M3"
grep -q 'required-zone-d: Pending' "$WORK/s3.txt" && grep -q 'preferred-zone-d: Running c6-worker' "$WORK/s3.txt" && grep -q 'preferred-zone-b: Running c6-worker2' "$WORK/s3.txt" \
  && echo "$M3" | grep -q "didn't match Pod's node affinity/selector" \
  && ok "a required rule with no matching node left the pod Pending; a preferred rule with no match still scheduled; a preferred rule that could match landed in zone-b" \
  || bad "node affinity"

section "4. Taints: NoExecute evicts, tolerationSeconds delays it"
reset
for spec in "plain:" "tolerates-10s:,tolerationSeconds: 10" "tolerates-forever:"; do
  n=${spec%%:*}; extra=${spec#*:}
  tol=""; [ "$n" != plain ] && tol="tolerations: [{key: maintenance, operator: Exists, effect: NoExecute$extra}]"
  apply <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $n}
spec:
  nodeSelector: {topology.kubernetes.io/zone: zone-c}
  terminationGracePeriodSeconds: 0
  $tol
  containers: [{name: c, image: $IMG}]
EOF
done
k wait --for=condition=Ready pod --all --timeout=90s >/dev/null
T0=$(date -u +%s); kubectl taint node c6-worker3 maintenance=true:NoExecute >/dev/null
sleep 16
k get events --field-selector reason=TaintManagerEviction -o jsonpath='{range .items[*]}{.involvedObject.name} {.lastTimestamp} {.message}{"\n"}{end}' > "$WORK/s4.txt"
for p in plain tolerates-10s; do
  ts=$(grep "^$p .*Marking for deletion" "$WORK/s4.txt" | awk '{print $2}' | head -1)
  echo "  $p: marked for deletion $(( $(date -u -d "$ts" +%s) - T0 )) s after the taint" ; done | tee "$WORK/s4b.txt"
echo "  still running: $(k get pods --no-headers -o custom-columns=N:.metadata.name | tr '\n' ' ')"
d1=$(grep '^  plain:' "$WORK/s4b.txt" | grep -o '[0-9-]* s after' | cut -d' ' -f1); d2=$(grep '^  tolerates-10s:' "$WORK/s4b.txt" | grep -o '[0-9-]* s after' | cut -d' ' -f1)
[ "${d1:--1}" -ge 0 ] && [ "${d1:-99}" -le 2 ] && [ "${d2:-0}" -ge 9 ] && [ "${d2:-99}" -le 12 ] && [ "$(k get pods --no-headers | awk '{print $1}' | tr -d '\n')" = tolerates-forever ] \
  && ok "the pod without a toleration was evicted at once ($d1 s), the one with tolerationSeconds 10 after $d2 s, the one tolerating forever stayed" \
  || bad "NoExecute taint"
kubectl taint node c6-worker3 maintenance- >/dev/null

section "5. Topology spread: a tainted zone, and no rebalancing afterwards"
reset
kubectl taint node c6-worker3 maintenance=true:NoSchedule >/dev/null
dep() { apply <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1}
spec:
  replicas: 6
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      terminationGracePeriodSeconds: 0
      topologySpreadConstraints:
        - {maxSkew: 1, topologyKey: topology.kubernetes.io/zone, whenUnsatisfiable: $2, labelSelector: {matchLabels: {app: $1}}$3}
      containers: [{name: c, image: $IMG}]
EOF
}
dep strict DoNotSchedule ""; dep honor DoNotSchedule ", nodeTaintsPolicy: Honor"; dep soft ScheduleAnyway ""
sleep 10
echo "  zone-c tainted NoSchedule:"; for d in strict honor soft; do echo "    $d: $(zones $d)"; done | tee "$WORK/s5a.txt"
P5=$(k get pods -l app=strict --field-selector status.phase=Pending -o jsonpath='{.items[0].metadata.name}')
echo "    a Pending strict pod: $(msg "$P5" FailedScheduling)" | cut -c1-200
kubectl taint node c6-worker3 maintenance- >/dev/null; sleep 10
echo "  taint removed:"; for d in strict honor soft; do echo "    $d: $(zones $d)"; done | tee "$WORK/s5b.txt"
for d in honor soft; do k rollout restart deploy/$d >/dev/null; k rollout status deploy/$d --timeout=120s >/dev/null; done; sleep 3
echo "  after a plain rollout restart (no matchLabelKeys):"; for d in honor soft; do echo "    $d: $(zones $d)"; done | tee "$WORK/s5c.txt"
k patch deploy honor --type=json -p '[{"op":"add","path":"/spec/template/spec/topologySpreadConstraints/0/matchLabelKeys","value":["pod-template-hash"]}]' >/dev/null
k rollout status deploy/honor --timeout=120s >/dev/null; sleep 3
echo "  honor after a second rollout, with matchLabelKeys [pod-template-hash]: $(zones honor)" | tee "$WORK/s5d.txt"
grep -q 'strict: zone-a=1 zone-b=1 zone-c=0 pending=4' "$WORK/s5a.txt" && grep -q 'honor: zone-a=3 zone-b=3 zone-c=0 pending=0' "$WORK/s5a.txt" \
  && grep -q 'soft: zone-a=3 zone-b=3 zone-c=0 pending=0' "$WORK/s5a.txt" && grep -q 'strict: zone-a=2 zone-b=2 zone-c=2 pending=0' "$WORK/s5b.txt" \
  && grep -q 'honor: zone-a=3 zone-b=3 zone-c=0' "$WORK/s5b.txt" && grep -q 'soft: zone-a=3 zone-b=3 zone-c=0' "$WORK/s5b.txt" \
  && grep -q 'honor: zone-a=[0-9] zone-b=[0-9] zone-c=[1-9] pending=0' "$WORK/s5c.txt" && grep -q 'zone-a=2 zone-b=2 zone-c=2 pending=0' "$WORK/s5d.txt" \
  && ok "strict spread counted the tainted zone and left 4 pods Pending; Honor and ScheduleAnyway placed 3/3/0; when the zone came back only the Pending pods used it and the running ones never moved, until a rollout created new pods; a plain rollout used zone-c again but spread the new pods around the old ones, and with matchLabelKeys the new ReplicaSet came out 2/2/2" \
  || bad "topology spread"

section "6. Required pod anti-affinity: one per node, and the fourth waits"
reset
apply <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: anti}
spec:
  replicas: 4
  selector: {matchLabels: {app: anti}}
  template:
    metadata: {labels: {app: anti}}
    spec:
      terminationGracePeriodSeconds: 0
      affinity: {podAntiAffinity: {requiredDuringSchedulingIgnoredDuringExecution: [{topologyKey: kubernetes.io/hostname, labelSelector: {matchLabels: {app: anti}}}]}}
      containers: [{name: c, image: $IMG}]
EOF
sleep 8
echo "  anti: $(zones anti)"
P6=$(k get pods -l app=anti --field-selector status.phase=Pending -o jsonpath='{.items[0].metadata.name}'); M6=$(msg "$P6" FailedScheduling)
echo "  Pending pod: $M6" | cut -c1-200
[ "$(zones anti)" = "zone-a=1 zone-b=1 zone-c=1 pending=1" ] && echo "$M6" | grep -q "didn't match pod anti-affinity rules" \
  && ok "three replicas took one worker each and the fourth stayed Pending: required anti-affinity is a hard limit on replicas per node" \
  || bad "pod anti-affinity"

section "7. Priority and preemption"
reset
kubectl apply -f - >/dev/null <<'EOF'
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: {name: c6-low}
value: 100
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: {name: c6-high}
value: 1000
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: {name: c6-high-never}
value: 1000
preemptionPolicy: Never
EOF
apply <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: batch}
spec:
  replicas: 3
  selector: {matchLabels: {app: batch}}
  template:
    metadata: {labels: {app: batch}}
    spec:
      priorityClassName: c6-low
      terminationGracePeriodSeconds: 0
      containers: [{name: c, image: $IMG, resources: {requests: {cpu: 1500m}}}]
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: batch}
spec: {minAvailable: 3, selector: {matchLabels: {app: batch}}}
EOF
k rollout status deploy/batch --timeout=90s >/dev/null; sleep 2
echo "  batch (priority 100, 1500m each): $(zones batch); PDB allowed disruptions: $(k get pdb batch -o jsonpath='{.status.disruptionsAllowed}')"
apply <<EOF
apiVersion: v1
kind: Pod
metadata: {name: polite}
spec: {priorityClassName: c6-high-never, terminationGracePeriodSeconds: 0, containers: [{name: c, image: $IMG, resources: {requests: {cpu: 1500m}}}]}
EOF
sleep 6; echo "  polite (priority 1000, preemptionPolicy Never): $(k get pod polite -o jsonpath='{.status.phase}'); $(msg polite FailedScheduling | grep -o 'preemption: .*')"
apply <<EOF
apiVersion: v1
kind: Pod
metadata: {name: urgent}
spec: {priorityClassName: c6-high, terminationGracePeriodSeconds: 0, containers: [{name: c, image: $IMG, resources: {requests: {cpu: 1500m}}}]}
EOF
k wait --for=condition=Ready pod/urgent --timeout=60s >/dev/null; sleep 2
echo "  urgent (priority 1000): $(k get pod urgent -o jsonpath='{.status.phase} on {.spec.nodeName}')"
echo "  urgent's events: $(msg urgent FailedScheduling | grep -o 'preemption: .*')"
k get events --field-selector reason=Preempted -o jsonpath='{range .items[*]}{.involvedObject.name}: {.message}{"\n"}{end}' | sed 's/^/  Preempted: /' | tee "$WORK/s7.txt"
echo "  batch now: $(zones batch); polite: $(k get pod polite -o jsonpath='{.status.phase}')"
smetrics '^scheduler_(preemption_attempts_total|preemption_victims_(count|sum)) ' | sed 's/^/  /'
[ "$(k get pdb batch -o jsonpath='{.status.disruptionsAllowed}')" = 0 ] && [ "$(k get pod urgent -o jsonpath='{.status.phase}')" = Running ] && [ "$(grep -c 'Preempted by pod' "$WORK/s7.txt")" = 1 ] \
  && [ "$(k get pod polite -o jsonpath='{.status.phase}')" = Pending ] && echo "$(zones batch)" | grep -q 'pending=1' \
  && ok "urgent preempted exactly one low-priority pod although the PDB allowed 0 disruptions; polite, with the same priority but preemptionPolicy Never, kept waiting; the evicted replica went Pending" \
  || bad "preemption"

section "8. What the scheduler counted"
smetrics '^scheduler_schedule_attempts_total' | sed 's/^/  /' | tee "$WORK/s8.txt"
grep -q 'result="scheduled"' "$WORK/s8.txt" && grep -q 'result="unschedulable"' "$WORK/s8.txt" \
  && ok "the scheduler counts attempts (not pods) by result, cumulatively since it started, kube-system included" || bad "scheduler metrics"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
