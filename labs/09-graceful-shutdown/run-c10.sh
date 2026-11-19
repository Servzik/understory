#!/usr/bin/env bash
# C10 lab: workloads and rollouts. On a three-node kind cluster (pods on the two workers): errors during
# a rolling update under load with no readiness probe, with one, and with a preStop wait as well; what
# maxSurge and maxUnavailable do to pod counts; a rollout stuck on a bad image, its progress deadline and
# undo; StatefulSet order, identity, storage and DNS, Parallel start, and a broken rollout that a revert
# does not fix; Jobs (indexed completion, back-off, a pod failure policy, TTL); a DaemonSet's automatic
# tolerations; and a PodDisruptionBudget blocking, then pacing, a node drain.
# Needs Docker, kind and kubectl. Creates the kind cluster "c10" and deletes it at the end
# (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c10; NS=c10; W1=c10-worker
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
k() { kubectl -n $NS "$@"; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 0.5; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
# Load: one new connection per request to the Service, about 20 a second, for $1 seconds.
LOAD='end=$(( $(date +%s) + $1 )); ok=0; bad=0; while [ $(date +%s) -lt $end ]; do if wget -q -T 1 -O /dev/null http://web/ 2>/dev/null; then ok=$((ok+1)); else bad=$((bad+1)); fi; sleep 0.05; done; echo "ok=$ok failed=$bad"'
under_load() { k exec load -- sh -c "$LOAD" -- 45 > "$WORK/load.txt" & local lp=$!
  sleep 2; k rollout restart deploy/web >/dev/null; k rollout status deploy/web --timeout=180s >/dev/null; wait $lp; cat "$WORK/load.txt"; }
# Sample a rollout until `rollout status` returns (one kubectl call every few hundred ms, so short peaks
# can be missed): highest count of non-terminating pods, highest count including terminating ones, and
# lowest count of ready non-terminating pods.
sample() { k rollout status deploy/web --timeout=180s >/dev/null & local rp=$! maxp=0 maxall=0 minr=99 n=0 p a r
  while kill -0 $rp 2>/dev/null; do
    read -r p a r < <(k get pods -l app=web -o jsonpath='{range .items[*]}{.metadata.deletionTimestamp}|{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' | awk -F'|' '{a++} $1=="" {p++; if ($2=="True") r++} END{print p+0, a+0, r+0}')
    [ "$p" -gt $maxp ] && maxp=$p; [ "$a" -gt $maxall ] && maxall=$a; [ "$r" -lt $minr ] && minr=$r; n=$((n+1))
  done; echo "max pods=$maxp min ready=$minr (with terminating pods: max $maxall; $n samples)"; }

if ! kind get clusters 2>/dev/null | grep -qx $CLUSTER; then
  kind create cluster --config c10-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
fi
kubectl config use-context kind-$CLUSTER >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
kubectl uncordon $W1 >/dev/null 2>&1
kubectl delete ns $NS --wait=true >/dev/null 2>&1; kubectl create ns $NS >/dev/null
kubectl get --raw /metrics | grep '^kubernetes_feature_enabled' > "$WORK/gates.txt"
echo "  feature stages (API server): $(grep -E 'name="(MaxUnavailableStatefulSet|DeploymentReplicaSetTerminatingReplicas|DeploymentPodReplacementPolicy|StatefulSetRecreateStrategy|JobManagedBy)"' "$WORK/gates.txt" | sed 's/kubernetes_feature_enabled{name="\([A-Za-z]*\)",stage="\([A-Z]*\)"} \([01]\)/\1=\2:\3/' | tr '\n' ' ')"
echo "  Job gates not listed by this API server: $(for g in JobBackoffLimitPerIndex JobSuccessPolicy JobPodReplacementPolicy JobPodFailurePolicy; do grep -q "name=\"$g\"" "$WORK/gates.txt" || printf '%s ' $g; done)"

section "1. Errors during a rolling update under load"
k apply -f c10-web.yaml >/dev/null
k rollout status deploy/web --timeout=180s >/dev/null; k wait --for=condition=Ready pod/load --timeout=120s >/dev/null; sleep 5
echo "  steady state, 5 s: $(k exec load -- sh -c "$LOAD" -- 5)" | tee "$WORK/s1.txt"
echo "  app starts listening 4 s after the container starts and exits at once on SIGTERM; 4 replicas, maxSurge 1, maxUnavailable 0" | tee -a "$WORK/s1.txt"
echo "  no readiness probe:            $(under_load)" | tee -a "$WORK/s1.txt"
k patch deploy web --type=json -p='[{"op":"add","path":"/spec/template/spec/containers/0/readinessProbe","value":{"tcpSocket":{"port":8080},"periodSeconds":1,"failureThreshold":1}}]' >/dev/null
k rollout status deploy/web --timeout=180s >/dev/null; sleep 3
echo "  readiness probe:               $(under_load)" | tee -a "$WORK/s1.txt"
k patch deploy web --type=json -p='[{"op":"add","path":"/spec/template/spec/containers/0/lifecycle","value":{"preStop":{"sleep":{"seconds":3}}}}]' >/dev/null
k rollout status deploy/web --timeout=180s >/dev/null; sleep 3
echo "  readiness probe + preStop 3 s: $(under_load)" | tee -a "$WORK/s1.txt"
F() { grep "^  $1" "$WORK/s1.txt" | sed 's/.*failed=\([0-9]*\).*/\1/'; }
[ "$(F 'steady state')" = 0 ] && [ "$(F 'no readiness')" -ge 10 ] && [ "$(F 'readiness probe: ')" -lt "$(F 'no readiness')" ] && [ "$(F 'readiness probe + preStop')" -le 1 ] \
  && ok "no readiness probe: $(F 'no readiness') failed requests (new pods were in the Service before they listened); a readiness probe: $(F 'readiness probe: ') (consistent with pods exiting on SIGTERM before kube-proxy stopped sending; the load test counts totals only); with a 3 s preStop wait as well: $(F 'readiness probe + preStop') (at most 1 allowed: 3 s is usually, not always, enough)" \
  || bad "deploy under load"

section "2. maxSurge and maxUnavailable (4 replicas)"
: > "$WORK/s2.txt"
for s in '1 0' '0 1' '"25%" "25%"' '2 2'; do
  set -- $s
  k patch deploy web -p "{\"spec\":{\"strategy\":{\"rollingUpdate\":{\"maxSurge\":$1,\"maxUnavailable\":$2}}}}" >/dev/null
  k rollout status deploy/web --timeout=180s >/dev/null; sleep 2
  T0=$(date +%s); k rollout restart deploy/web >/dev/null; R=$(sample)
  echo "  maxSurge=$(echo $1 | tr -d '"') maxUnavailable=$(echo $2 | tr -d '"'): $R; rollout took $(( $(date +%s) - T0 )) s" | tee -a "$WORK/s2.txt"
done
grep -q 'maxSurge=1 maxUnavailable=0: max pods=5 min ready=4' "$WORK/s2.txt" && grep -q 'maxSurge=0 maxUnavailable=1: max pods=4 min ready=3' "$WORK/s2.txt" \
  && grep -q 'maxSurge=25% maxUnavailable=25%: max pods=5 min ready=3' "$WORK/s2.txt" && grep -q 'maxSurge=2 maxUnavailable=2: max pods=6 min ready=2' "$WORK/s2.txt" \
  && ok "sampled non-terminating pods reached replicas + maxSurge and ready pods fell to replicas - maxUnavailable, no further (25% of 4 = 1 each way); terminating pods came on top" \
  || bad "rollout strategy"
k patch deploy web -p '{"spec":{"strategy":{"rollingUpdate":{"maxSurge":1,"maxUnavailable":0}}}}' >/dev/null; k rollout status deploy/web --timeout=180s >/dev/null

section "3. A stuck rollout: progress deadline and undo"
k patch deploy web -p '{"spec":{"progressDeadlineSeconds":20}}' >/dev/null; k rollout status deploy/web >/dev/null
k set image deploy/web web=busybox:1.37-does-not-exist >/dev/null; T0=$(date +%s)
RS=$(k rollout status deploy/web --timeout=120s 2>&1 | tail -1); RC=$?
echo "  bad image: rollout status after $(( $(date +%s) - T0 )) s: $RS" | tee "$WORK/s3.txt"
echo "  $(k get deploy web -o jsonpath='{range .status.conditions[?(@.type=="Progressing")]}Progressing={.status} {.reason}{end}; replicas={.status.replicas} ready={.status.readyReplicas} updated={.status.updatedReplicas}')" | tee -a "$WORK/s3.txt"
echo "  new pod: $(k get pods -l app=web -o jsonpath='{range .items[?(@.status.containerStatuses[0].ready==false)]}{.status.containerStatuses[0].state.waiting.reason} {end}')" | tee -a "$WORK/s3.txt"
echo "  during the stuck rollout: $(k exec load -- sh -c "$LOAD" -- 5)" | tee -a "$WORK/s3.txt"
k rollout undo deploy/web >/dev/null 2>&1; k rollout status deploy/web --timeout=120s >/dev/null
echo "  after rollout undo: image $(k get deploy web -o jsonpath='{.spec.template.spec.containers[0].image}'), $(k get deploy web -o jsonpath='{range .status.conditions[?(@.type=="Progressing")]}Progressing={.status} {.reason}{end}')" | tee -a "$WORK/s3.txt"
grep -q 'exceeded its progress deadline' "$WORK/s3.txt" && grep -q 'Progressing=False ProgressDeadlineExceeded; replicas=5 ready=4 updated=1' "$WORK/s3.txt" \
  && grep -qE 'new pod: (ImagePullBackOff|ErrImagePull)' "$WORK/s3.txt" && grep -q 'during the stuck rollout: ok=[0-9]* failed=0' "$WORK/s3.txt" \
  && grep -q 'after rollout undo: image busybox:1.37, Progressing=True NewReplicaSetAvailable' "$WORK/s3.txt" \
  && ok "the bad image stopped the rollout at one new pod; after 20 s the Deployment reported ProgressDeadlineExceeded while the 4 old pods kept serving (maxUnavailable 0); undo restored the old template" \
  || bad "stuck rollout"

section "4. StatefulSet: order, identity, storage, DNS, and a broken rollout"
k apply -f c10-db.yaml >/dev/null; k rollout status sts/db --timeout=300s >/dev/null
k get pods -l app=db -o custom-columns='NAME:.metadata.name,CREATED:.metadata.creationTimestamp,READY_AT:.status.conditions[?(@.type=="Ready")].lastTransitionTime' --no-headers | sed 's/^/  /' | tee "$WORK/s4o.txt"
ORDERED=$(awk '{c[NR]=$2; r[NR]=$3} END{ok=1; for (i=2;i<=NR;i++) if (c[i] < r[i-1]) ok=0; print ok}' "$WORK/s4o.txt")
echo "  each pod created only after the previous one was Ready: $([ "$ORDERED" = 1 ] && echo yes || echo no); PVCs: $(k get pvc -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase} {end}')" | tee -a "$WORK/s4.txt"
echo "  DNS db-1.db.$NS.svc.cluster.local -> $(k exec load -- nslookup db-1.db.$NS.svc.cluster.local 2>/dev/null | awk '/^Address/ && !/#53/ {print $2}' | tail -1); pod IP $(k get pod db-1 -o jsonpath='{.status.podIP}')" | tee -a "$WORK/s4.txt"
B=$(k exec db-1 -- cat /data/id); U=$(k get pod db-1 -o jsonpath='{.metadata.uid}'); k delete pod db-1 >/dev/null; k wait --for=condition=Ready pod/db-1 --timeout=120s >/dev/null
echo "  db-1 deleted: same name, new uid $([ "$U" != "$(k get pod db-1 -o jsonpath='{.metadata.uid}')" ] && echo yes || echo no); volume still says '$(k exec db-1 -- cat /data/id)' (before: '$B')" | tee -a "$WORK/s4.txt"
sed 's/name: db,/name: par,/; s/serviceName: db/serviceName: par/; s/app: db/app: par/g; s/  replicas: 3/  replicas: 3\n  podManagementPolicy: Parallel/' c10-db.yaml | sed '1,/^---$/d' | k apply -f - >/dev/null
k rollout status sts/par --timeout=300s >/dev/null
echo "  Parallel policy: creation times $(k get pods -l app=par -o jsonpath='{range .items[*]}{.metadata.name}@{.metadata.creationTimestamp} {end}')" | tee -a "$WORK/s4.txt"
k set env sts/db MODE=crash >/dev/null; sleep 30
echo "  broken update (crash on start): $(k get pods -l app=db -o jsonpath='{range .items[*]}{.metadata.name}:ready={.status.containerStatuses[0].ready},rev={.metadata.labels.controller-revision-hash} {end}'); sts updated=$(k get sts db -o jsonpath='{.status.updatedReplicas}')" | tee -a "$WORK/s4b.txt"
GOOD=$(k get sts db -o jsonpath='{.status.currentRevision}')
k set env sts/db MODE=ok >/dev/null; sleep 60
echo "  60 s after reverting the template: updateRevision=$(k get sts db -o jsonpath='{.status.updateRevision}') (good=$GOOD); db-2 rev=$(k get pod db-2 -o jsonpath='{.metadata.labels.controller-revision-hash}') ready=$(k get pod db-2 -o jsonpath='{.status.containerStatuses[0].ready}') restarts=$(k get pod db-2 -o jsonpath='{.status.containerStatuses[0].restartCount}')" | tee -a "$WORK/s4b.txt"
k delete pod db-2 >/dev/null; k wait --for=condition=Ready pod/db-2 --timeout=120s >/dev/null
echo "  after deleting db-2 by hand: rev=$(k get pod db-2 -o jsonpath='{.metadata.labels.controller-revision-hash}') ready=$(k get pod db-2 -o jsonpath='{.status.containerStatuses[0].ready}')" | tee -a "$WORK/s4b.txt"
PC=$(k get pods -l app=par -o jsonpath='{range .items[*]}{.metadata.creationTimestamp}{"\n"}{end}' | sort -u | wc -l)
grep -q 'previous one was Ready: yes; PVCs: data-db-0=Bound data-db-1=Bound data-db-2=Bound' "$WORK/s4.txt" \
  && [ "$(grep -o 'cluster.local -> [0-9.]*' "$WORK/s4.txt" | awk '{print $3}')" = "$(grep -o 'pod IP [0-9.]*' "$WORK/s4.txt" | awk '{print $3}')" ] \
  && grep -q "db-1 deleted: same name, new uid yes; volume still says 'db-1 first started" "$WORK/s4.txt" && [ "$(grep -o "'db-1 first started [0-9]*'" "$WORK/s4.txt" | sort -u | wc -l)" = 1 ] \
  && [ "$PC" -le 2 ] && grep -q 'db-2:ready=false' "$WORK/s4b.txt" && grep -q 'db-0:ready=true' "$WORK/s4b.txt" \
  && grep -q "updateRevision=$GOOD (good=$GOOD); db-2 rev=[-0-9a-z]* ready=false" "$WORK/s4b.txt" && ! grep -q "60 s after.*db-2 rev=$GOOD " "$WORK/s4b.txt" \
  && grep -q "after deleting db-2 by hand: rev=$GOOD ready=true" "$WORK/s4b.txt" \
  && ok "OrderedReady created db-0, db-1, db-2 one after another, Parallel all at once; db-1 came back with its name, DNS record and volume; a crashing update stopped at db-2, and reverting the template did not replace db-2 until it was deleted by hand" \
  || bad "StatefulSet"

section "5. Jobs: indexed completion, back-off, pod failure policy, TTL"
cat > out/c10-jobs.yaml <<EOF
apiVersion: batch/v1
kind: Job
metadata: {name: indexed, namespace: $NS}
spec:
  completions: 3
  parallelism: 3
  completionMode: Indexed
  ttlSecondsAfterFinished: 30
  template:
    spec:
      restartPolicy: Never
      containers: [{name: c, image: busybox:1.37, command: [sh, -c, 'echo "index \$JOB_COMPLETION_INDEX on \$HOSTNAME"']}]
---
apiVersion: batch/v1
kind: Job
metadata: {name: retry, namespace: $NS}
spec:
  backoffLimit: 2
  template:
    spec:
      restartPolicy: Never
      containers: [{name: c, image: busybox:1.37, command: [sh, -c, 'exit 1']}]
---
apiVersion: batch/v1
kind: Job
metadata: {name: policy, namespace: $NS}
spec:
  backoffLimit: 6
  podFailurePolicy:
    rules:
      - action: FailJob
        onExitCodes: {containerName: c, operator: In, values: [42]}
  template:
    spec:
      restartPolicy: Never
      containers: [{name: c, image: busybox:1.37, command: [sh, -c, 'exit 42']}]
EOF
k apply -f out/c10-jobs.yaml >/dev/null
k wait --for=condition=Complete job/indexed --timeout=120s >/dev/null; TC=$(date +%s)
echo "  indexed: completedIndexes=$(k get job indexed -o jsonpath='{.status.completedIndexes}') succeeded=$(k get job indexed -o jsonpath='{.status.succeeded}'); logs: $(for p in $(k get pods -l job-name=indexed -o name); do k logs $p; done | sort | tr '\n' ';')" | tee "$WORK/s5.txt"
k wait --for=condition=Failed job/policy --timeout=120s >/dev/null
echo "  policy: pods $(k get pods -l job-name=policy --no-headers | wc -l | tr -d ' '); $(k get job policy -o jsonpath='{range .status.conditions[?(@.type=="Failed")]}{.reason}: {.message}{end}')" | tee -a "$WORK/s5.txt"
k wait --for=condition=Failed job/retry --timeout=180s >/dev/null
echo "  retry (backoffLimit 2): pods $(k get pods -l job-name=retry --no-headers | wc -l | tr -d ' '), started $(k get pods -l job-name=retry -o jsonpath='{range .items[*]}{.status.startTime}{"\n"}{end}' | sort | while read t; do date -d "$t" +%s; done | awk 'NR==1{f=$1} {printf "+%ds ", $1-f}'); $(k get job retry -o jsonpath='{range .status.conditions[?(@.type=="Failed")]}{.reason}{end}')" | tee -a "$WORK/s5.txt"
gone_job() { ! k get job indexed >/dev/null 2>&1; }; wait_for 90 gone_job
echo "  indexed Job deleted $(( $(date +%s) - TC )) s after it completed (ttlSecondsAfterFinished 30)" | tee -a "$WORK/s5.txt"
GT=$(grep -o 'deleted [0-9]* s after' "$WORK/s5.txt" | awk '{print $2}')
grep -q 'completedIndexes=0-2 succeeded=3; logs: index 0 on indexed-0;index 1 on indexed-1;index 2 on indexed-2;' "$WORK/s5.txt" \
  && grep -q 'policy: pods 1; PodFailurePolicy: Container c for pod .* failed with exit code 42 matching FailJob rule at index 0' "$WORK/s5.txt" \
  && grep -qE 'retry \(backoffLimit 2\): pods 3, started \+0s \+(9|10|11)s \+(29|30|31|32)s ; BackoffLimitExceeded' "$WORK/s5.txt" \
  && [ "$GT" -ge 25 ] && [ "$GT" -le 45 ] \
  && ok "indexed pods got JOB_COMPLETION_INDEX 0 to 2 and the hostnames indexed-0 to indexed-2; a FailJob rule ended the Job after one pod; backoffLimit 2 gave 3 pods, retried after 10 s then 20 s more; the finished Job was deleted by its TTL" \
  || bad "Jobs"

section "6. DaemonSet: one pod per eligible node, with tolerations added"
k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: agent, namespace: $NS}
spec:
  selector: {matchLabels: {app: agent}}
  template:
    metadata: {labels: {app: agent}}
    spec:
      terminationGracePeriodSeconds: 1
      containers: [{name: c, image: busybox:1.37, command: [sh, -c, 'trap "exit 0" TERM; while :; do sleep 1; done']}]
EOF
k rollout status ds/agent --timeout=120s >/dev/null
echo "  pods on: $(k get pods -l app=agent -o jsonpath='{range .items[*]}{.spec.nodeName} {end}'); desired=$(k get ds agent -o jsonpath='{.status.desiredNumberScheduled}') (control-plane taint not tolerated)" | tee "$WORK/s6.txt"
P=$(k get pods -l app=agent -o jsonpath='{.items[0].metadata.name}')
echo "  tolerations added (key:effect:tolerationSeconds): $(k get pod $P -o jsonpath='{range .spec.tolerations[*]}{.key}:{.effect}:{.tolerationSeconds} {end}')" | tee -a "$WORK/s6.txt"
echo "  node affinity added: $(k get pod $P -o jsonpath='{.spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms[0].matchFields[0]}')" | tee -a "$WORK/s6.txt"
grep -q 'desired=2' "$WORK/s6.txt" && grep -q 'node.kubernetes.io/not-ready:NoExecute: ' "$WORK/s6.txt" && grep -q 'node.kubernetes.io/unreachable:NoExecute: ' "$WORK/s6.txt" \
  && grep -q 'node.kubernetes.io/unschedulable:NoSchedule:' "$WORK/s6.txt" \
  && grep -q '"key":"metadata.name","operator":"In","values":\["c10-worker' "$WORK/s6.txt" \
  && ok "the DaemonSet controller pinned each pod to its node with matchFields affinity, added not-ready and unreachable NoExecute tolerations with no tolerationSeconds (no taint-based eviction from failing nodes), and NoSchedule tolerations for pressure and unschedulable (so they start on cordoned nodes)" \
  || bad "DaemonSet"

section "7. A PodDisruptionBudget and kubectl drain"
k apply -f - >/dev/null <<EOF
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: web, namespace: $NS}
spec:
  minAvailable: 4
  selector: {matchLabels: {app: web}}
EOF
sleep 3
echo "  minAvailable 4 of 4: disruptionsAllowed=$(k get pdb web -o jsonpath='{.status.disruptionsAllowed}'); web pods on $W1: $(k get pods -l app=web --field-selector spec.nodeName=$W1 --no-headers | wc -l | tr -d ' ')" | tee "$WORK/s7.txt"
DBW1=$(k get pods -l app=db --field-selector spec.nodeName=$W1 --no-headers | wc -l | tr -d ' ')
T0=$(date +%s); kubectl drain $W1 --ignore-daemonsets --delete-emptydir-data --timeout=20s > "$WORK/drain1.txt" 2>&1; DR=$?
echo "  drain (20 s timeout): exit $DR after $(( $(date +%s) - T0 )) s; $(grep -c 'violate the pod.s disruption budget' "$WORK/drain1.txt") refusals; node unschedulable=$(kubectl get node $W1 -o jsonpath='{.spec.unschedulable}')" | tee -a "$WORK/s7.txt"
P=$(k get pods -l app=web --field-selector spec.nodeName=$W1 -o jsonpath='{.items[0].metadata.name}')
echo "  eviction API directly: $(printf '{"apiVersion":"policy/v1","kind":"Eviction","metadata":{"name":"%s","namespace":"%s"}}' "$P" $NS | k create --raw "/api/v1/namespaces/$NS/pods/$P/eviction" -f - 2>&1 | head -1)" | tee -a "$WORK/s7.txt"
k patch pdb web --type=json -p '[{"op":"remove","path":"/spec/minAvailable"},{"op":"add","path":"/spec/maxUnavailable","value":1}]' >/dev/null; sleep 3
T0=$(date +%s); kubectl drain $W1 --ignore-daemonsets --delete-emptydir-data --timeout=180s > "$WORK/drain2.txt" 2>&1; DR=$?; TD=$(( $(date +%s) - T0 ))
k wait deploy/web --for=jsonpath='{.status.readyReplicas}'=4 --timeout=120s >/dev/null
echo "  StatefulSet right after the drain: $(k get pods -l app=db -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase} {end}'); ready $(k get sts db -o jsonpath='{.status.readyReplicas}')/3" | tee -a "$WORK/s7.txt"
echo "  maxUnavailable 1: drain exit $DR after $TD s; $(grep -c 'evicted$' "$WORK/drain2.txt") pods evicted, $(grep -c 'violate the pod.s disruption budget' "$WORK/drain2.txt") refusal(s) on the way; web ready $(k get deploy web -o jsonpath='{.status.readyReplicas}')/4 once the replacements started" | tee -a "$WORK/s7.txt"
sleep 10
echo "  StatefulSet pods: $(k get pods -l app=db -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase}@{.spec.nodeName} {end}')" | tee -a "$WORK/s7.txt"
PEND=$(k get pods -l app=db --field-selector status.phase=Pending -o jsonpath='{.items[0].metadata.name}')
[ -n "$PEND" ] && echo "  $PEND: $(k get events --field-selector involvedObject.name=$PEND,reason=FailedScheduling -o jsonpath='{.items[-1:].message}' | cut -c1-150); its volume is pinned to $(kubectl get pv $(k get pvc data-$PEND -o jsonpath='{.spec.volumeName}') -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')" | tee -a "$WORK/s7.txt"
kubectl uncordon $W1 >/dev/null; k rollout status sts/db --timeout=180s >/dev/null
echo "  after uncordon: $(k get pods -l app=db -o jsonpath='{range .items[*]}{.metadata.name}={.status.phase}@{.spec.nodeName} {end}')" | tee -a "$WORK/s7.txt"
grep -q 'minAvailable 4 of 4: disruptionsAllowed=0' "$WORK/s7.txt" && grep -qE 'drain \(20 s timeout\): exit [1-9][0-9]* after 2[0-9] s; [1-9][0-9]* refusals; node unschedulable=true' "$WORK/s7.txt" \
  && grep -q 'TooManyRequests.*Cannot evict pod as it would violate the pod.s disruption budget' "$WORK/s7.txt" \
  && grep -qE 'maxUnavailable 1: drain exit 0 .*; [1-9] pods evicted' "$WORK/s7.txt" && grep -q 'web ready 4/4' "$WORK/s7.txt" \
  && { [ "$DBW1" = 0 ] || grep -q "is pinned to $W1" "$WORK/s7.txt"; } && ! grep -q 'after uncordon: .*Pending' "$WORK/s7.txt" \
  && ok "a PDB allowing 0 disruptions blocked the drain (eviction API 429) after cordoning the node; with maxUnavailable 1 it evicted the web pods within the budget and finished; $DBW1 StatefulSet pod(s) had been on the node (no PDB), and an evicted one stays Pending while its local volume is pinned there" \
  || bad "PDB and drain"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
