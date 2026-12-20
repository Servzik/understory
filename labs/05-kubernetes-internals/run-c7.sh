#!/usr/bin/env bash
# C7 lab: controllers and the reconcile loop. On a one-node kind cluster: the chain from a
# Deployment to its pods, a ReplicaSet replacing a deleted pod, what happens while the controller
# manager is stopped and how it catches up (and how its leader lease moves), garbage collection
# (orphan, adoption, foreground, background, dangling owner), finalizers and a namespace stuck in
# Terminating, and a tiny controller of our own (c7-mirror.py) that merges events on a work queue,
# catches up after downtime by listing, and repairs drift on resync.
# Needs Docker, kind and kubectl. Creates the kind cluster "c7" and deletes it at the end
# (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c7; NS=c7; NODE=c7-control-plane; IMG=registry.k8s.io/pause:3.10
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
k() { kubectl -n $NS "$@"; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}'; }
running() { k get pods -l app=$1 --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l | tr -d ' '; }
kcm_up() { docker exec $NODE crictl ps --name kube-controller-manager -q 2>/dev/null | grep -q .; }
ctl_log() { k logs deploy/mirror 2>/dev/null; }
# Pods with label app=$1, and how many of them have a deletionTimestamp.
podcount() { local all del; all=$(k get pods -l app=$1 --no-headers 2>/dev/null | wc -l | tr -d ' ')
  del=$(k get pods -l app=$1 -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}{"\n"}{end}' 2>/dev/null | grep -c .)
  echo "$all, $del with deletionTimestamp"; }
# "NotFound" or "still there". (With pipefail, `kubectl get | grep -o NotFound || echo` printed both.)
gone() { if "$@" >/dev/null 2>&1; then echo "still there"; else echo NotFound; fi; }

if ! kind get clusters 2>/dev/null | grep -qx $CLUSTER; then
  kind create cluster --config c7-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
fi
kubectl config use-context kind-$CLUSTER >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
kubectl create ns $NS >/dev/null 2>&1
k create sa metrics >/dev/null 2>&1
kubectl create clusterrolebinding c7-metrics --clusterrole=system:monitoring --serviceaccount=$NS:metrics >/dev/null 2>&1

section "1. How a Deployment becomes pods"
k create deploy web --image=$IMG --replicas=3 >/dev/null
k rollout status deploy/web --timeout=120s >/dev/null
k get deploy,rs,pods -l app=web -o custom-columns='KIND:.kind,NAME:.metadata.name,OWNER:.metadata.ownerReferences[0].kind,OWNER_NAME:.metadata.ownerReferences[0].name,CONTROLLER:.metadata.ownerReferences[0].controller' | sed 's/^/  /' | tee "$WORK/s1.txt"
echo "  events (one-second timestamps, so the order within a second is arbitrary):"
k get events --sort-by=.metadata.creationTimestamp -o custom-columns='FROM:.source.component,KIND:.involvedObject.kind,REASON:.reason,MESSAGE:.message' | grep -E 'deployment-controller|replicaset-controller|scheduler' | sed 's/^/    /' | tee "$WORK/s1e.txt"
P1=$(k get pods -l app=web -o jsonpath='{.items[0].metadata.name}')
echo "  managedFields of $P1 (who wrote it): $(k get pod $P1 -o jsonpath='{range .metadata.managedFields[*]}{.manager}/{.operation}/{.subresource} {end}')" | tee "$WORK/s1m.txt"
echo "  spec.nodeName: $(k get pod $P1 -o jsonpath='{.spec.nodeName}')" | tee "$WORK/s1n.txt"
[ "$(grep -c '^  ReplicaSet .* Deployment *web *true' "$WORK/s1.txt")" = 1 ] && [ "$(grep -c '^  Pod .* ReplicaSet .* true' "$WORK/s1.txt")" = 3 ] \
  && grep -q 'deployment-controller *Deployment *ScalingReplicaSet *Scaled up replica set web-[a-z0-9]* from 0 to 3' "$WORK/s1e.txt" \
  && [ "$(grep -c 'replicaset-controller *ReplicaSet *SuccessfulCreate' "$WORK/s1e.txt")" = 3 ] \
  && [ "$(grep -c 'default-scheduler *Pod *Scheduled' "$WORK/s1e.txt")" = 3 ] \
  && grep -q 'kube-controller-manager/Update/ ' "$WORK/s1m.txt" && grep -q 'kubelet/Update/status' "$WORK/s1m.txt" \
  && ! grep -q 'scheduler' "$WORK/s1m.txt" && grep -q "spec.nodeName: $NODE" "$WORK/s1n.txt" \
  && ok "Deployment -> ReplicaSet (controller owner) -> 3 Pods; the deployment controller only scaled a ReplicaSet, the ReplicaSet controller created the pods, the scheduler bound them (nodeName set, but no managedFields entry for the scheduler), the kubelet wrote their status" \
  || bad "deployment chain"

section "2. A ReplicaSet replaces a deleted pod"
OLD=$(k get pods -l app=web -o jsonpath='{.items[*].metadata.name}')
T0=$(now); k delete pod "$P1" --wait=false >/dev/null
until [ "$(running web)" = 3 ] && ! k get pods -l app=web --no-headers | grep -q "^$P1 "; do sleep 0.5; done
NEW=$(k get pods -l app=web -o jsonpath='{.items[*].metadata.name}')
echo "  before: $OLD"; echo "  after:  $NEW  (3 Running again $(since $T0) s after the delete)"
echo "  $(k get events --field-selector reason=SuccessfulCreate --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].message}')" | tee "$WORK/s2.txt"
! echo "$NEW" | grep -qw "$P1" && [ "$(echo $NEW | wc -w)" = 3 ] && grep -q 'Created pod: web-' "$WORK/s2.txt" \
  && ok "the ReplicaSet saw 2 pods where it wanted 3 and created a new one with a new name (pods are replaced, not restarted)" \
  || bad "replacement"

section "3. Stop the controller manager, change things, start it again"
LEASE() { kubectl -n kube-system get lease kube-controller-manager -o jsonpath="{.spec.$1}"; }
H0=$(LEASE holderIdentity); X0=$(LEASE leaseTransitions)
echo "  lease kube-controller-manager: holder $H0, duration $(LEASE leaseDurationSeconds) s, transitions $X0"
docker exec $NODE mv /etc/kubernetes/manifests/kube-controller-manager.yaml /root/kcm.yaml
for i in $(seq 1 60); do kcm_up || break; sleep 1; done
R1=$(LEASE renewTime); sleep 4; R2=$(LEASE renewTime)
echo "  manifest moved out; controller manager container gone; lease renewTime $R1, 4 s later $R2"
k scale deploy web --replicas=6 >/dev/null; sleep 1; k scale deploy web --replicas=2 >/dev/null
VICTIM=$(k get pods -l app=web -o jsonpath='{.items[0].metadata.name}'); k delete pod "$VICTIM" --wait=false >/dev/null
sleep 8
D="$(k get deploy web -o jsonpath='spec.replicas={.spec.replicas} generation={.metadata.generation} observedGeneration={.status.observedGeneration}')"
RS="$(k get rs -l app=web -o jsonpath='{.items[0].spec.replicas}')"; RUN=$(running web)
echo "  scaled 3 -> 6 -> 2 and deleted $VICTIM: Deployment $D; ReplicaSet spec.replicas=$RS; running pods $RUN" | tee "$WORK/s3a.txt"
T0=$(now); docker exec $NODE mv /root/kcm.yaml /etc/kubernetes/manifests/kube-controller-manager.yaml
until [ "$(k get deploy web -o jsonpath='{.status.observedGeneration}')" = "$(k get deploy web -o jsonpath='{.metadata.generation}')" ] && [ "$(running web)" = 2 ]; do sleep 1; done
echo "  manifest back; Deployment observed and 2 pods running $(since $T0) s later"
k get events --field-selector involvedObject.kind=Deployment,involvedObject.name=web -o jsonpath='{range .items[*]}    {.reason}: {.message}{"\n"}{end}' | tee "$WORK/s3e.txt"
KLOG="$(kubectl -n kube-system logs kube-controller-manager-$NODE 2>/dev/null)"
A=$(echo "$KLOG" | grep -m1 'Attempting to acquire leader lease' | awk '{print $2}'); S=$(echo "$KLOG" | grep -m1 'Successfully acquired lease' | awk '{print $2}')
GAP=$(awk -v a="$A" -v s="$S" 'BEGIN{split(a,x,":"); split(s,y,":"); printf "%.1f", (y[1]*3600+y[2]*60+y[3])-(x[1]*3600+x[2]*60+x[3])}')
H1=$(LEASE holderIdentity); X1=$(LEASE leaseTransitions)
echo "  new process: attempting to acquire at $A, acquired at $S ($GAP s of waiting); holder now $H1, transitions $X1" | tee "$WORK/s3l.txt"
[ "$R1" = "$R2" ] && grep -q 'generation=3 observedGeneration=1' "$WORK/s3a.txt" && grep -q 'ReplicaSet spec.replicas=3; running pods 2' "$WORK/s3a.txt" \
  && grep -q 'from 3 to 2' "$WORK/s3e.txt" && ! grep -q 'to 6' "$WORK/s3e.txt" \
  && [ "$H1" != "$H0" ] && [ "$X1" = $((X0+1)) ] && awk -v g="$GAP" 'BEGIN{exit !(g>=10)}' \
  && ok "with no controller manager nothing reconciled (the deleted pod stayed gone); after restart it went straight from 3 to 2 (the 6 never happened); the new process waited ${GAP} s for the old lease" \
  || bad "controller manager restart"

section "4. Garbage collection: orphan, adoption, foreground, background, dangling owner, a Job's default"
k delete deploy web --cascade=orphan >/dev/null; sleep 2
echo "  Deployment deleted with --cascade=orphan: ReplicaSet $(k get rs -l app=web -o jsonpath='{.items[*].metadata.name}') owners [$(k get rs -l app=web -o jsonpath='{.items[*].metadata.ownerReferences}')]" | tee "$WORK/s4r.txt"
k delete rs -l app=web --cascade=orphan >/dev/null; sleep 3
BEFORE=$(k get pods -l app=web -o jsonpath='{.items[*].metadata.name}')
echo "  after deleting the Deployment and the ReplicaSet with --cascade=orphan: pods $BEFORE, owners [$(k get pods -l app=web -o jsonpath='{.items[*].metadata.ownerReferences}')]" | tee "$WORK/s4a.txt"
k create deploy web --image=$IMG --replicas=2 >/dev/null; sleep 5
AFTER=$(k get pods -l app=web -o jsonpath='{.items[*].metadata.name}')
echo "  the same Deployment created again: pods $AFTER, owned by $(k get pods -l app=web -o jsonpath='{.items[*].metadata.ownerReferences[0].name}')" | tee "$WORK/s4b.txt"
k delete deploy web >/dev/null; k delete pod -l app=web --now >/dev/null 2>&1
cat > out/c7-slow.yaml <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: slow, namespace: $NS}
spec:
  replicas: 2
  selector: {matchLabels: {app: slow}}
  template:
    metadata: {labels: {app: slow}}
    spec:
      terminationGracePeriodSeconds: 8
      containers: [{name: c, image: busybox:1.37, command: [sleep, "3600"]}]
EOF
k apply -f out/c7-slow.yaml >/dev/null; k rollout status deploy/slow --timeout=180s >/dev/null
T0=$(now); k delete deploy slow --cascade=foreground --wait=false >/dev/null; sleep 2
echo "  foreground, 2 s in: Deployment deletionTimestamp=$(k get deploy slow -o jsonpath='{.metadata.deletionTimestamp}') finalizers=$(k get deploy slow -o jsonpath='{.metadata.finalizers}'); pods $(podcount slow)" | tee "$WORK/s4c.txt"
until ! k get deploy slow >/dev/null 2>&1; do sleep 0.5; done; FG=$(since $T0)
echo "  foreground: Deployment gone $FG s after the delete; pods left $(k get pods -l app=slow --no-headers 2>/dev/null | wc -l | tr -d ' ')" | tee -a "$WORK/s4c.txt"
k apply -f out/c7-slow.yaml >/dev/null; k rollout status deploy/slow --timeout=120s >/dev/null
T0=$(now); k delete deploy slow --wait=false >/dev/null; sleep 2
echo "  background (the default), 2 s in: Deployment $(gone k get deploy slow); pods $(podcount slow)" | tee "$WORK/s4d.txt"
until [ "$(k get pods -l app=slow --no-headers 2>/dev/null | wc -l | tr -d ' ')" = 0 ]; do sleep 0.5; [ "${T0%.*}" -lt $(( $(date +%s) - 60 )) ] && break; done
echo "  background: pods gone $(since $T0) s after the delete (remaining: $(k get pods -l app=slow --no-headers 2>/dev/null | wc -l | tr -d ' '))" | tee -a "$WORK/s4d.txt"
k create job j --image=busybox:1.37 -- sleep 3600 >/dev/null
k wait --for=condition=Ready pod -l job-name=j --timeout=120s >/dev/null
JP=$(k get pods -l job-name=j -o jsonpath='{.items[0].metadata.name}')
WARN=$(kubectl delete --raw /apis/batch/v1/namespaces/$NS/jobs/j 2>&1 >/dev/null | tr '\n' ' '); sleep 5
echo "  Job deleted through the API with no propagationPolicy: Job $(gone k get job j); its pod $JP $(gone k get pod $JP), phase $(k get pod $JP -o jsonpath='{.status.phase}'), owners [$(k get pod $JP -o jsonpath='{.metadata.ownerReferences}')]" | tee "$WORK/s4j.txt"
echo "    API warning: ${WARN:-none}" | tee -a "$WORK/s4j.txt"
k patch pod $JP --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null 2>&1; k delete pod $JP --now --wait=false >/dev/null 2>&1
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: dangling
  namespace: $NS
  ownerReferences: [{apiVersion: apps/v1, kind: Deployment, name: ghost, uid: 00000000-0000-0000-0000-000000000001}]
EOF
T0=$(now); until ! k get cm dangling >/dev/null 2>&1; do sleep 0.5; [ "${T0%.*}" -lt $(( $(date +%s) - 60 )) ] && break; done
echo "  ConfigMap whose owner uid does not exist: $(gone k get cm dangling) after $(since $T0) s" | tee "$WORK/s4e.txt"
[ "$BEFORE" = "$AFTER" ] && grep -q 'owners \[\]' "$WORK/s4a.txt" && grep -q 'owned by web-[a-z0-9]* web-' "$WORK/s4b.txt" \
  && grep -q 'owners \[\]' "$WORK/s4r.txt" \
  && grep -q 'finalizers=\["foregroundDeletion"\]; pods 2, 2 with deletionTimestamp' "$WORK/s4c.txt" && grep -q 'pods left 0' "$WORK/s4c.txt" \
  && grep -q 'Deployment NotFound; pods 2, 2 with deletionTimestamp' "$WORK/s4d.txt" && grep -q 'remaining: 0' "$WORK/s4d.txt" \
  && grep -q 'NotFound after' "$WORK/s4e.txt" \
  && grep -q 'Job NotFound; its pod .* still there, phase Running, owners \[\]' "$WORK/s4j.txt" \
  && ok "orphan cut the owner links (ReplicaSet, then pods) and the pods kept running; a new ReplicaSet with the same template hash adopted the same pods; foreground kept the Deployment (finalizer foregroundDeletion) until its terminating pods were gone (${FG} s); background removed it at once and the pods after; a dependent of a nonexistent owner was collected; a Job deleted through the API with no policy orphaned its pod" \
  || bad "garbage collection"

section "5. Finalizers, and a namespace stuck in Terminating"
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata: {name: held, namespace: $NS, finalizers: [handbook.example/hold]}
data: {a: "1"}
EOF
echo "  kubectl delete says: $(k delete cm held --wait=false 2>&1)"
echo "  but the object is still there: deletionTimestamp=$(k get cm held -o jsonpath='{.metadata.deletionTimestamp}') finalizers=$(k get cm held -o jsonpath='{.metadata.finalizers}')" | tee "$WORK/s5a.txt"
k patch cm held --type=merge -p '{"data":{"a":"2"}}' >/dev/null && echo "  an update while deleting: allowed, a=$(k get cm held -o jsonpath='{.data.a}')" | tee -a "$WORK/s5a.txt"
echo "  adding a second finalizer: $(k patch cm held --type=json -p '[{"op":"add","path":"/metadata/finalizers/-","value":"handbook.example/second"}]' 2>&1 | cut -c1-150)" | tee -a "$WORK/s5a.txt"
k patch cm held --type=json -p '[{"op":"remove","path":"/metadata/finalizers/0"}]' >/dev/null; sleep 1
echo "  after removing the finalizer: $(k get cm held 2>&1)" | tee -a "$WORK/s5a.txt"
kubectl create ns c7-stuck >/dev/null
kubectl -n c7-stuck apply -f - >/dev/null <<EOF
apiVersion: v1
kind: ConfigMap
metadata: {name: held, finalizers: [handbook.example/hold]}
EOF
kubectl delete ns c7-stuck --wait=false >/dev/null; sleep 8
echo "  namespace c7-stuck 8 s after delete: phase $(kubectl get ns c7-stuck -o jsonpath='{.status.phase}')" | tee "$WORK/s5b.txt"
kubectl get ns c7-stuck -o jsonpath='{range .status.conditions[?(@.status=="True")]}    {.type}: {.message}{"\n"}{end}' | tee -a "$WORK/s5b.txt"
echo "    creating a new ConfigMap there: $(kubectl -n c7-stuck create cm new 2>&1 | cut -c1-220)" | tee -a "$WORK/s5b.txt"
kubectl -n c7-stuck patch cm held --type=merge -p '{"metadata":{"finalizers":null}}' >/dev/null
T0=$(now); until ! kubectl get ns c7-stuck >/dev/null 2>&1; do sleep 0.5; done
echo "  finalizer removed: namespace gone $(since $T0) s later"
grep -q 'finalizers=\["handbook.example/hold"\]' "$WORK/s5a.txt" && grep -q 'allowed, a=2' "$WORK/s5a.txt" \
  && grep -q 'no new finalizers can be added if the object is being deleted' "$WORK/s5a.txt" && grep -q 'NotFound' "$WORK/s5a.txt" \
  && grep -q 'phase Terminating' "$WORK/s5b.txt" && grep -q 'NamespaceFinalizersRemaining: .*handbook.example/hold in 1 resource instances' "$WORK/s5b.txt" \
  && grep -q 'because it is being terminated' "$WORK/s5b.txt" \
  && ok "delete only set deletionTimestamp while a finalizer remained (kubectl still printed \"deleted\"); no new finalizers once deleting; the namespace stayed Terminating and named the finalizer; removing it finished both" \
  || bad "finalizers"

section "6. A tiny controller: list, watch, work queue"
kubectl apply -f c7-controller.yaml >/dev/null
k create configmap mirror-code --from-file=c7-mirror.py >/dev/null
k rollout status deploy/mirror --timeout=240s >/dev/null || bad "controller did not start"
T0=$(now); k create cm s1 --from-literal=v=0 >/dev/null; k label cm s1 mirror=yes >/dev/null
until [ "$(kubectl -n c7-mirror get cm s1 -o jsonpath='{.data.v}' 2>/dev/null)" = 0 ]; do sleep 0.5; done
echo "  s1 labelled mirror=yes: copy in c7-mirror after $(since $T0) s; finalizers on s1 $(k get cm s1 -o jsonpath='{.metadata.finalizers}')" | tee "$WORK/s6a.txt"
sleep 5; L0=$(ctl_log | wc -l)
T0=$(now); for i in $(seq 1 20); do k patch cm s1 --type=merge -p "{\"data\":{\"v\":\"$i\"}}" >/dev/null; done; BURST=$(since $T0)
until [ "$(kubectl -n c7-mirror get cm s1 -o jsonpath='{.data.v}')" = 20 ]; do sleep 0.5; done; sleep 5
ctl_log | tail -n +$((L0+1)) > "$WORK/s6log.txt"
EV=$(grep -c '"event", "type": "MODIFIED", "name": "s1"' "$WORK/s6log.txt"); RC=$(grep -c '"name": "s1", "result": "updated copy"' "$WORK/s6log.txt")
echo "  20 updates in $BURST s: $EV watch events for s1, reconciles that changed the copy: $RC; copy now v=$(kubectl -n c7-mirror get cm s1 -o jsonpath='{.data.v}')" | tee "$WORK/s6b.txt"
grep '"reconcile"' "$WORK/s6log.txt" | sed 's/^/    /'
grep -q 'finalizers on s1 \["handbook.example/mirror"\]' "$WORK/s6a.txt" && [ "$EV" -ge 20 ] && [ "$RC" -ge 1 ] && [ "$(grep -c '"name": "s1", "result"' "$WORK/s6log.txt")" -le 3 ] && grep -q 'copy now v=20' "$WORK/s6b.txt" \
  && ok "the controller added its finalizer and made the copy; $EV events gave $RC reconcile(s) that changed the copy: the worker took s1 at once and read it after its 2 s delay, events during that time queued s1 once more, and the rest were dropped as duplicates" \
  || bad "tiny controller"

section "7. The tiny controller misses everything, then catches up"
k create cm s3 --from-literal=v=keep >/dev/null; k label cm s3 mirror=yes >/dev/null
until kubectl -n c7-mirror get cm s3 >/dev/null 2>&1; do sleep 0.5; done; sleep 3
k scale deploy mirror --replicas=0 >/dev/null; k wait --for=delete pod -l app=mirror --timeout=60s >/dev/null
k create cm s2 --from-literal=v=new >/dev/null; k label cm s2 mirror=yes >/dev/null
k patch cm s1 --type=merge -p '{"data":{"v":"while-down"}}' >/dev/null
k delete cm s3 --wait=false >/dev/null; sleep 5
echo "  controller stopped; created s2, changed s1, deleted s3. 5 s later: s3 deletionTimestamp=$(k get cm s3 -o jsonpath='{.metadata.deletionTimestamp}') finalizers=$(k get cm s3 -o jsonpath='{.metadata.finalizers}')" | tee "$WORK/s7a.txt"
echo "  copies: $(kubectl -n c7-mirror get cm -l mirror=yes -o jsonpath='{range .items[*]}{.metadata.name}={.data.v} {end}')" | tee -a "$WORK/s7a.txt"
T0=$(now); k scale deploy mirror --replicas=1 >/dev/null; k rollout status deploy/mirror --timeout=120s >/dev/null
until ! k get cm s3 >/dev/null 2>&1 && [ "$(kubectl -n c7-mirror get cm s2 -o jsonpath='{.data.v}' 2>/dev/null)" = new ] \
  && [ "$(kubectl -n c7-mirror get cm s1 -o jsonpath='{.data.v}')" = while-down ]; do sleep 0.5; done
echo "  controller started again: converged $(since $T0) s after the scale-up (pod start included)"
echo "  copies: $(kubectl -n c7-mirror get cm -l mirror=yes -o jsonpath='{range .items[*]}{.metadata.name}={.data.v} {end}'); s3 $(gone k get cm s3)" | tee "$WORK/s7b.txt"
ctl_log | head -8 | sed 's/^/    /' | tee "$WORK/s7log.txt"
grep -q 'finalizers=\["handbook.example/mirror"\]' "$WORK/s7a.txt" && grep -q 's3=keep' "$WORK/s7a.txt" \
  && grep -q 's1=while-down s2=new ; s3 NotFound' "$WORK/s7b.txt" && grep -q '"listed", .*"objects": 3' "$WORK/s7log.txt" \
  && ! grep -B99 '"name": "s1", "result": "updated copy"' "$WORK/s7log.txt" | grep -q '"event".*"s1"' \
  && ok "while the controller was down s3 could not finish deleting (its finalizer); on start it listed 3 sources and fixed all three from current state, with no event for s1 at all" \
  || bad "catch up after downtime"

section "8. Drift nobody announced: the periodic resync"
# Wait for the first resync and the reconciles it queued, so the queue is idle before the edit.
until ctl_log | grep -q '"msg": "resync"'; do sleep 1; done; sleep 10
L0=$(ctl_log | wc -l)
T0=$(now); kubectl -n c7-mirror patch cm s1 --type=merge -p '{"data":{"v":"tampered"}}' >/dev/null
until [ "$(kubectl -n c7-mirror get cm s1 -o jsonpath='{.data.v}')" = while-down ]; do sleep 0.5; [ "${T0%.*}" -lt $(( $(date +%s) - 40 )) ] && break; done
echo "  copy of s1 edited by hand; back to while-down after $(since $T0) s (resync every 15 s, 2 s per reconcile)" | tee "$WORK/s8.txt"
ctl_log | tail -n +$((L0+1)) | sed 's/^/    /' | tee "$WORK/s8log.txt"
grep -q 'back to while-down' "$WORK/s8.txt" && grep -A99 '"msg": "resync"' "$WORK/s8log.txt" | grep -q '"s1", "result": "updated copy"' \
  && ! grep -q '"event".*"s1"' "$WORK/s8log.txt" \
  && ok "the controller does not watch its copies, so no event announced the edit; the next resync re-queued s1 and the reconcile put the data back" \
  || bad "resync"

section "9. The controller manager's own work queues"
T=$(k create token metrics)
docker exec -e T="$T" $NODE sh -c 'curl -sk -H "Authorization: Bearer $T" https://127.0.0.1:10257/metrics' > "$WORK/kcm.txt"
grep -E '^(workqueue_(adds_total|depth|retries_total)\{name="(deployment|replicaset|garbage_collector_attempt_to_delete|namespace)"\}|leader_election_master_status)' "$WORK/kcm.txt" | sed 's/^/  /' | tee "$WORK/s9.txt"
grep -q 'leader_election_master_status{name="kube-controller-manager"} 1' "$WORK/s9.txt" \
  && grep -qE 'workqueue_adds_total\{name="replicaset"\} [1-9]' "$WORK/s9.txt" && [ "$(grep -c '^  workqueue_depth' "$WORK/s9.txt")" = 4 ] \
  && ! grep -qE 'workqueue_depth\{.*\} [1-9]' "$WORK/s9.txt" \
  && grep -qE 'workqueue_adds_total\{name="garbage_collector_attempt_to_delete"\} [1-9]' "$WORK/s9.txt" \
  && ok "this process holds the lease (master status 1); every controller has its own named queue, all empty now" \
  || bad "work queue metrics"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
