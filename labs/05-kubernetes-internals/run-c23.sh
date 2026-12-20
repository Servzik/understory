#!/usr/bin/env bash
# C23 lab: a real minor-version upgrade, v1.36.4 to v1.37.0, with kubeadm, on a three-node kind cluster
# (kind cannot upgrade a cluster itself; the v1.37.0 kubeadm and kubelet binaries are copied from the
# kindest/node:v1.37.0 image). While a client outside the cluster (a container on kind's Docker network)
# sends a request to a NodePort every 0.2 s, the script: checks API deprecations and a removed API;
# upgrades the control plane (kubeadm upgrade plan/apply, timing the API server's outage), drains it and
# replaces its kubelet; shows what blocks a drain (unmanaged pods, emptyDir, DaemonSets, a
# PodDisruptionBudget); drains, upgrades (kubeadm upgrade node, kubelet) and uncordons each worker; and
# tries a downgrade.
# Needs Docker, kind and kubectl, and network access to pull the v1.37.0 control-plane images.
# Deletes the cluster at the end (KEEP_CLUSTER=1 keeps it; a kept cluster is upgraded, so delete it
# before running again).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out/bin137
export MSYS_NO_PATHCONV=1
CLUSTER=c23; CTX=kind-c23; CP=c23-control-plane; W1=c23-worker; W2=c23-worker2; FROM=v1.36.4; TO=v1.37.0
ECHO=registry.k8s.io/gateway-api/conformance/echo-basic:v0.1.0; LOAD=c23-load; LOAD2=c23-load-w2
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
POLLER=""
cleanup() { touch "$WORK/stop-poll"; [ -n "$POLLER" ] && kill $POLLER 2>/dev/null; docker rm -f $LOAD $LOAD2 >/dev/null 2>&1; [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
K() { kubectl --context $CTX "$@"; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 1; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
win() { cygpath -w "$1" 2>/dev/null || echo "$1"; }
now() { docker exec $CP date +%s; }    # the Docker VM's clock, the same one the load container uses
nodever() { K get nodes -o jsonpath='{range .items[*]}{.metadata.name}={.status.nodeInfo.kubeletVersion}{" "}{end}'; }
node_ready() { [ "$(K get node "$1" -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = True ]; }
kubelet_is() { [ "$(K get node "$1" -o jsonpath='{.status.nodeInfo.kubeletVersion}' 2>/dev/null)" = "$2" ] && node_ready "$1"; }
# The API server answers /readyz three times in a row, one second apart.
api_stable() { local i; for i in 1 2 3; do K get --raw /readyz --request-timeout=3s >/dev/null 2>&1 || return 1; sleep 1; done; }
# Replace a node's kubelet binary with the v1.37.0 one and restart it (copied outside /tmp: in a kind
# node /tmp is a tmpfs, and docker cp writes underneath it).
new_kubelet() { docker exec "$1" systemctl stop kubelet; docker cp out/bin137/kubelet "$1":/usr/bin/kubelet; docker exec "$1" sh -c 'chmod +x /usr/bin/kubelet; systemctl start kubelet'; }

section "0. A $FROM cluster, and the $TO binaries"
kind get clusters 2>/dev/null | grep -qx $CLUSTER && { bad "cluster $CLUSTER exists (an earlier KEEP_CLUSTER run may have upgraded it); delete it and run again"; exit 1; }
trap cleanup EXIT    # installed only now, so the refusal above never deletes an existing cluster
for img in kindest/node:$FROM kindest/node:$TO; do for i in 1 2 3; do docker image inspect $img >/dev/null 2>&1 && break; docker pull -q $img >/dev/null 2>&1; done; done
kind create cluster --config c23-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
docker rm -f c23-bin >/dev/null 2>&1; docker create --name c23-bin kindest/node:$TO >/dev/null
for b in kubeadm kubelet; do docker cp c23-bin:/usr/bin/$b out/bin137/$b; done; docker rm c23-bin >/dev/null
for n in $CP $W1 $W2; do docker cp out/bin137/kubeadm $n:/usr/local/bin/kubeadm-new; docker exec $n chmod +x /usr/local/bin/kubeadm-new; done
docker cp out/bin137/kubelet $CP:/usr/local/bin/kubelet-new; docker exec $CP chmod +x /usr/local/bin/kubelet-new
{
echo "  nodes: $(nodever)"
echo "  this host's kubectl: $(kubectl version --client -o json | tr -d ' \n' | grep -o '"gitVersion":"[^"]*' | head -1 | cut -d'"' -f4) against API server $(K version -o json | tr -d ' \n' | grep -o '"serverVersion":{[^}]*' | grep -o '"gitVersion":"[^"]*' | cut -d'"' -f4)"
echo "  copied binaries: kubeadm $(docker exec $CP /usr/local/bin/kubeadm-new version -o short), kubelet $(docker exec $CP /usr/local/bin/kubelet-new --version)"
} | tee "$WORK/s0.txt"

section "1. A workload, a PodDisruptionBudget, and traffic from outside the cluster"
K apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: default}
spec:
  replicas: 4
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      terminationGracePeriodSeconds: 5
      topologySpreadConstraints: [{maxSkew: 1, topologyKey: kubernetes.io/hostname, whenUnsatisfiable: ScheduleAnyway, nodeTaintsPolicy: Honor, labelSelector: {matchLabels: {app: web}}}]
      containers:
        - name: echo
          image: $ECHO
          env: [{name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}, {name: NAMESPACE, valueFrom: {fieldRef: {fieldPath: metadata.namespace}}}]
          ports: [{containerPort: 3000}]
          readinessProbe: {httpGet: {path: /, port: 3000}, periodSeconds: 2}
          lifecycle: {preStop: {sleep: {seconds: 3}}}
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: default}
spec: {type: NodePort, selector: {app: web}, ports: [{port: 80, targetPort: 3000, nodePort: 30080}]}
---
apiVersion: policy/v1
kind: PodDisruptionBudget
metadata: {name: web, namespace: default}
spec: {minAvailable: 3, selector: {matchLabels: {app: web}}}
EOF
K rollout status deploy/web --timeout=180s >/dev/null || bad "web not ready"
docker rm -f $LOAD $LOAD2 >/dev/null 2>&1
# A second client targets a worker's NodePort, to see what a client of a node being drained sees.
docker run -d --name $LOAD2 --network kind --entrypoint sh curlimages/curl:8.17.0 -c "while true; do echo \"\$(date +%s) \$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 http://$W2:30080/)\"; sleep 0.2; done > /tmp/log" >/dev/null
docker run -d --name $LOAD --network kind --entrypoint sh curlimages/curl:8.17.0 -c "while true; do echo \"\$(date +%s) \$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 http://$CP:30080/)\"; sleep 0.2; done > /tmp/log" >/dev/null
sleep 5
echo "  web pods per node: $(K get pods -l app=web -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{end}' | tr ' ' '\n' | grep . | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}'); PDB allowed disruptions: $(K get pdb web -o jsonpath='{.status.disruptionsAllowed}'); client $LOAD (outside the cluster) to $CP:30080: $(docker exec $LOAD sh -c 'wc -l < /tmp/log') requests so far, last code $(docker exec $LOAD sh -c 'tail -1 /tmp/log' | cut -d' ' -f2)" | tee "$WORK/s1.txt"
grep -qE "web pods per node: $W1=[0-9] $W2=[0-9] ; PDB allowed disruptions: 1; .* last code 200" "$WORK/s1.txt" && [ "$(K get pods -l app=web --field-selector status.phase=Running --no-headers | wc -l)" = 4 ] \
  && ok "four web pods on the workers, a PDB allowing one disruption, and a client outside the cluster getting 200s" \
  || bad "workload"
P_START=$(now)

section "2. Deprecated and removed APIs"
printf 'apiVersion: policy/v1beta1\nkind: PodDisruptionBudget\nmetadata: {name: old, namespace: default}\nspec: {minAvailable: 1, selector: {matchLabels: {app: x}}}\n' > "$WORK/old-pdb.yaml"
{
echo "  kubectl get endpoints: $(K get endpoints -n default 2>&1 >/dev/null | grep Warning)"
echo "  a manifest with policy/v1beta1 PodDisruptionBudget (removed in 1.25): $(K apply -f "$(win "$WORK/old-pdb.yaml")" 2>&1 | grep -o 'no matches for kind.*')"
echo "  apiserver_requested_deprecated_apis: $(K get --raw /metrics | grep '^apiserver_requested_deprecated_apis' | sed 's/apiserver_requested_deprecated_apis//' | tr '\n' ' ')"
echo "  served alpha or beta API versions: '$(K api-versions | grep -E 'alpha|beta' | tr '\n' ' ')'"
} | tee "$WORK/s2.txt"
grep -q 'kubectl get endpoints: Warning: v1 Endpoints is deprecated in v1.33+; use discovery.k8s.io/v1 EndpointSlice' "$WORK/s2.txt" \
  && grep -q 'no matches for kind "PodDisruptionBudget" in version "policy/v1beta1"' "$WORK/s2.txt" && grep -q 'resource="endpoints"' "$WORK/s2.txt" \
  && ok "a deprecated API (v1 Endpoints) answered with a Warning and showed up in apiserver_requested_deprecated_apis; a removed API version failed with 'no matches for kind'" \
  || bad "deprecations"

section "3. Upgrade the control plane"
docker exec $CP /usr/local/bin/kubeadm-new upgrade plan $TO > "$WORK/plan.txt" 2>&1
grep -E '^(kube-apiserver|kube-controller-manager|kube-scheduler|kube-proxy|CoreDNS|etcd|kubelet) ' "$WORK/plan.txt" | sed 's/^/    /' | tee "$WORK/s3.txt"
( while [ ! -f "$WORK/stop-poll" ]; do t=$(date +%s); K get --raw /readyz --request-timeout=2s >/dev/null 2>&1 && echo "$t ok" || echo "$t fail"; sleep 1; done > "$WORK/readyz.log" ) &
POLLER=$!
P_CP0=$(now); T0=$(date +%s)
docker exec $CP /usr/local/bin/kubeadm-new upgrade apply $TO -y > "$WORK/apply.txt" 2>&1; RC=$?; TA=$(( $(date +%s) - T0 ))
touch "$WORK/stop-poll"; wait $POLLER 2>/dev/null
WINDOWS=$(awk -v s=$T0 '$2=="fail" {t=$1-s; if (n && t>p+4) {printf "%d-%ds ", a, p; a=t} if (!n) a=t; n=1; p=t} END {if (n) printf "%d-%ds", a, p}' "$WORK/readyz.log")
wait_for 120 api_stable || bad "API not stable after the upgrade"
K -n kube-system rollout status ds/kube-proxy --timeout=180s >/dev/null && KP=rolled || KP=not-rolled; K -n kube-system rollout status deploy/coredns --timeout=180s >/dev/null || bad "coredns rollout"
{
echo "  kubeadm upgrade apply $TO: exit $RC after $TA s; '$(grep -o 'SUCCESS!.*' "$WORK/apply.txt")'; backups kept: $(docker exec $CP sh -c 'ls /etc/kubernetes/tmp/ | grep -o "kubeadm-backup-[a-z]*" | sort -u | tr "\n" " "')"
echo "  /readyz polls during it: $(grep -c . "$WORK/readyz.log"), failed: $(grep -c fail "$WORK/readyz.log"); failure windows (seconds after start; a failed poll takes up to 3 s, so failures less than 4 s apart count as one window): $WINDOWS; first to last failure: $(awk -v s=$T0 '{t=$1-s} $2=="fail" {if (!f) f=t; l=t} END {print l-f+1}' "$WORK/readyz.log") s"
echo "  versions now: apiserver $(K -n kube-system get pod kube-apiserver-$CP -o jsonpath='{.spec.containers[0].image}' | sed 's/.*://'), etcd $(K -n kube-system get pod etcd-$CP -o jsonpath='{.spec.containers[0].image}' | sed 's/.*://'), kube-proxy DaemonSet $(K -n kube-system get ds kube-proxy -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'), CoreDNS $(K -n kube-system get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://')"
echo "  kube-proxy DaemonSet rollout: $KP, pods by image: $(K -n kube-system get pods -l k8s-app=kube-proxy -o jsonpath='{range .items[*]}{.spec.containers[0].image}{" "}{end}' | tr ' ' '\n' | grep . | sed 's/.*://' | sort | uniq -c | awk '{printf "%s x%s ", $2, $1}')"
echo "  kubeadm's own log of the apply, in order: $(grep -oE 'Pulling images required|Renewing [a-z-]+ certificate|Component "[a-z-]+" upgraded successfully|Applied essential addon: [A-Za-z-]+|kubelet configuration for this node was successfully upgraded' "$WORK/apply.txt" | sed 's/Component "\([a-z-]*\)" upgraded successfully/\1 upgraded/; s/Applied essential addon: /addon /; s/Renewing \([a-z-]*\) certificate/renewed \1/; s/Pulling images required/pulled images/; s/kubelet configuration.*/kubelet config/' | tr '\n' ',' | sed 's/,/, /g')"
echo "  nodes (kubelets not upgraded yet): $(nodever)"
} | tee -a "$WORK/s3.txt"
T0=$(date +%s); K drain $CP --ignore-daemonsets --delete-emptydir-data --timeout=120s > "$WORK/drain-cp.txt" 2>&1; DCP=$?
new_kubelet $CP; wait_for 120 kubelet_is $CP $TO || bad "control-plane kubelet not $TO"; wait_for 120 api_stable || bad "API not stable after the kubelet"
K uncordon $CP >/dev/null; P_CP1=$(now)
echo "  control plane drained (exit $DCP, evicted: $(grep -o 'pod/[a-z0-9-]* evicted' "$WORK/drain-cp.txt" | sed 's/ evicted//; s#pod/##' | tr '\n' ' ')), kubelet replaced, uncordoned in $(( $(date +%s) - T0 )) s: $(nodever)" | tee -a "$WORK/s3.txt"
grep -q "kube-apiserver .*$FROM *$TO" "$WORK/s3.txt" && grep -q "etcd .*3.6" "$WORK/s3.txt" \
  && grep -q "kubeadm upgrade apply $TO: exit 0 .*SUCCESS! A control plane node of your cluster was upgraded to \"$TO\"" "$WORK/s3.txt" \
  && grep -qE 'polls during it: [0-9]+, failed: [1-9]' "$WORK/s3.txt" && grep -q "versions now: apiserver $TO, etcd 3.7.0-0, kube-proxy DaemonSet $TO" "$WORK/s3.txt" && grep -q "kube-proxy DaemonSet rollout: rolled, pods by image: $TO x3" "$WORK/s3.txt" \
  && grep -q "own log of the apply, in order: pulled images, .*etcd upgraded, .*kube-apiserver upgraded, .*kube-controller-manager upgraded, .*kube-scheduler upgraded, .*kubelet config, .*addon CoreDNS, addon kube-proxy" "$WORK/s3.txt" \
  && grep -q "nodes (kubelets not upgraded yet): $CP=$FROM $W1=$FROM $W2=$FROM" "$WORK/s3.txt" \
  && grep -qE "control plane drained \(exit 0, .*uncordoned in [0-9]+ s: $CP=$TO $W1=$FROM $W2=$FROM" "$WORK/s3.txt" \
  && ok "kubeadm upgraded etcd, the API server, controller manager, scheduler, CoreDNS and kube-proxy in $TA s, keeping backups; the single API server was unavailable for a stretch; kubelets stayed at $FROM until the drained control plane got the new one" \
  || bad "control-plane upgrade"

section "4. What blocks a drain"
K run bare --image=$ECHO --restart=Never --overrides="{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$W1\"}}}" >/dev/null || bad "bare pod"
K apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: scratch, namespace: default}
spec:
  replicas: 1
  selector: {matchLabels: {app: scratch}}
  template:
    metadata: {labels: {app: scratch}}
    spec:
      nodeSelector: {kubernetes.io/hostname: $W1}
      containers: [{name: c, image: $ECHO, volumeMounts: [{name: tmp, mountPath: /tmp}]}]
      volumes: [{name: tmp, emptyDir: {}}]
EOF
K wait --for=condition=Ready pod/bare --timeout=120s >/dev/null || bad "bare not ready"; K rollout status deploy/scratch --timeout=120s >/dev/null
D1=$(K drain $W1 --timeout=30s 2>&1 | grep -oE 'cannot delete [^,]*\(use [^)]*\)' | sort -u | tr '\n' ';')
D2=$(K drain $W1 --ignore-daemonsets --delete-emptydir-data --timeout=30s 2>&1 | grep -oE 'cannot delete [^,]*\(use [^)]*\)' | sort -u | tr '\n' ';')
pdb_is() { [ "$(K get pdb web -o jsonpath='{.status.observedGeneration}')" = "$(K get pdb web -o jsonpath='{.metadata.generation}')" ] && [ "$(K get pdb web -o jsonpath='{.status.disruptionsAllowed}')" = "$1" ]; }
K patch pdb web --type merge -p '{"spec":{"minAvailable":4}}' >/dev/null; wait_for 60 pdb_is 0 || bad "PDB did not reach 0 allowed"
T0=$(date +%s); K drain $W1 --ignore-daemonsets --delete-emptydir-data --force --timeout=25s > "$WORK/drain3.txt" 2>&1; D3RC=$?; D3T=$(( $(date +%s) - T0 ))
K patch pdb web --type merge -p '{"spec":{"minAvailable":3}}' >/dev/null; wait_for 60 pdb_is 1 || bad "PDB did not reach 1 allowed"
{
echo "  drain $W1 with no flags: $D1"
echo "  with --ignore-daemonsets --delete-emptydir-data: $D2"
echo "  with --force as well, PDB minAvailable 4 (no disruption allowed), --timeout=25s: exit $D3RC after $D3T s; $(grep -c 'Cannot evict pod as it would violate the pod.s disruption budget' "$WORK/drain3.txt") eviction retries refused by the PDB (web pods evicted: $(grep -c '^pod/web-.* evicted' "$WORK/drain3.txt")); '$(grep -o 'global timeout reached: [0-9a-z]*' "$WORK/drain3.txt" | head -1)'; unmanaged pod: '$(grep -o 'deleting Pods that declare no controller: default/bare' "$WORK/drain3.txt" | head -1)'"
echo "  node $W1 after the failed drain: unschedulable=$(K get node $W1 -o jsonpath='{.spec.unschedulable}'); taints $(K get node $W1 -o jsonpath='{.spec.taints[*].key}')"
} | tee "$WORK/s4.txt"
grep -q 'cannot delete Pods that declare no controller (use --force to override)' "$WORK/s4.txt" \
  && grep -q 'cannot delete Pods with local storage (use --delete-emptydir-data to override)' "$WORK/s4.txt" \
  && grep -q 'cannot delete DaemonSet-managed Pods (use --ignore-daemonsets to ignore)' "$WORK/s4.txt" \
  && grep -q 'with --ignore-daemonsets --delete-emptydir-data: cannot delete Pods that declare no controller (use --force to override);$' "$WORK/s4.txt" \
  && grep -qE 'PDB minAvailable 4 .*exit 1 after [0-9]+ s; [1-9][0-9]* eviction retries refused by the PDB \(web pods evicted: 0\); .global timeout reached: 25s.' "$WORK/s4.txt" \
  && grep -q "after the failed drain: unschedulable=true; taints node.kubernetes.io/unschedulable" "$WORK/s4.txt" \
  && ok "drain refused unmanaged pods, emptyDir pods and DaemonSet pods until told otherwise, retried evictions the PDB refused until its timeout, and left the node cordoned" \
  || bad "drain blockers"

section "5. Drain and upgrade each worker"
for N in $W1 $W2; do
  wait_for 120 pdb_is 1 || bad "PDB not at 1 allowed before draining $N"
  ( while [ ! -f "$WORK/stop-avail" ]; do K get deploy web -o jsonpath='{.status.availableReplicas}{"\n"}' 2>/dev/null; sleep 0.5; done > "$WORK/avail-$N.txt" ) & AV=$!
  T0=$(date +%s); K drain $N --ignore-daemonsets --delete-emptydir-data --force --timeout=180s > "$WORK/drain-$N.txt" 2>&1; DRC=$?; DT=$(( $(date +%s) - T0 ))
  touch "$WORK/stop-avail"; wait $AV 2>/dev/null; rm -f "$WORK/stop-avail"; MINAV=$(grep . "$WORK/avail-$N.txt" | sort -n | head -1)
  docker exec $N /usr/local/bin/kubeadm-new upgrade node > "$WORK/node-$N.txt" 2>&1; URC=$?
  new_kubelet $N; wait_for 120 kubelet_is $N $TO || bad "$N kubelet not $TO"
  K uncordon $N >/dev/null; TT=$(( $(date +%s) - T0 ))
  echo "  $N: drain exit $DRC in $DT s ($(grep -c 'Cannot evict pod as it would violate' "$WORK/drain-$N.txt") PDB refusals, $(grep -c '^pod/web-.* evicted' "$WORK/drain-$N.txt") web pods and $(grep -c '^pod/.* evicted' "$WORK/drain-$N.txt") pods in all evicted, web available replicas never below $MINAV); kubeadm upgrade node exit $URC ('$(grep -vE '^\s*$' "$WORK/node-$N.txt" | tail -1 | cut -c1-120)'); kubelet $TO and uncordoned $TT s after the drain began" | tee -a "$WORK/s5.txt"
  K rollout status deploy/web --timeout=180s >/dev/null
done
P_END=$(now)
echo "  nodes: $(nodever); web pods per node: $(K get pods -l app=web -o jsonpath='{range .items[*]}{.spec.nodeName}{" "}{end}' | tr ' ' '\n' | grep . | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}')" | tee -a "$WORK/s5.txt"
grep -qE "$W1: drain exit 0 .*never below [34]\).*kubeadm upgrade node exit 0" "$WORK/s5.txt" && grep -qE "$W2: drain exit 0 .*never below [34]\).*kubeadm upgrade node exit 0" "$WORK/s5.txt" \
  && grep -q "nodes: $CP=$TO $W1=$TO $W2=$TO" "$WORK/s5.txt" \
  && ok "each worker was drained with web never below 3 available replicas (the PDB's minimum), upgraded with kubeadm upgrade node and a new kubelet, and uncordoned; all three nodes now run $TO" \
  || bad "worker upgrades"

section "6. Downgrade, and what the client saw"
DG0=$(docker exec $CP kubeadm version -o short)
# --dry-run: if a check ever passed, nothing would be changed.
docker exec $CP kubeadm upgrade apply $FROM -y --dry-run > "$WORK/dg-old.txt" 2>&1; DGRC2=$?
docker exec $CP /usr/local/bin/kubeadm-new upgrade apply $FROM -y --dry-run > "$WORK/dg-new.txt" 2>&1; DGRC=$?
DG2="exit $DGRC2; $(grep -E 'ERROR|error|can only|lower|downgrade' "$WORK/dg-old.txt" | grep -v 'stack trace' | tr '\n' ' ' | tr -s ' \t' '  ' | cut -c1-400)"
DG="exit $DGRC; $(grep -E 'ERROR|error|can only|lower|downgrade' "$WORK/dg-new.txt" | grep -v 'stack trace' | tr '\n' ' ' | tr -s ' \t' '  ' | cut -c1-400)"
docker exec $LOAD cat /tmp/log > "$WORK/traffic.txt"; docker exec $LOAD2 cat /tmp/log > "$WORK/traffic2.txt"
phase() { awk -v a=$1 -v b=$2 '$1>=a && $1<b {n++; if ($2!="200") f++} END {printf "%d requests, %d not 200", n, f+0}' "${3:-$WORK/traffic.txt}"; }
{
echo "  kubeadm $TO asked to 'upgrade' to $FROM: $DG"
echo "  the node's original kubeadm ($DG0) asked to apply $FROM to the $TO cluster: $DG2"
echo "  client traffic: control-plane upgrade $(phase $P_CP0 $P_CP1); drain tests and worker upgrades $(phase $P_CP1 $P_END); whole run $(phase $P_START $P_END)"
echo "  second client, to $W2:30080 (a node that is drained and gets a new kubelet): whole run $(phase $P_START $P_END "$WORK/traffic2.txt"); non-200 by code: '$(awk -v a=$P_START -v b=$P_END '$1>=a && $1<b && $2!="200" {print $2}' "$WORK/traffic2.txt" | sort | uniq -c | awk '{printf "%s x%s ", $2, $1}')'"
echo "  non-200 answers by code: '$(awk -v a=$P_START -v b=$P_END '$1>=a && $1<b && $2!="200" {print $2}' "$WORK/traffic.txt" | sort | uniq -c | awk '{printf "%s x%s ", $2, $1}')'"
} | tee "$WORK/s6.txt"
grep -qE "asked to .upgrade. to $FROM: exit [1-9].*can only be used to upgrade to Kubernetes version 1.37" "$WORK/s6.txt" && grep -qE "original kubeadm \($FROM\) asked to apply $FROM to the $TO cluster: exit [1-9]" "$WORK/s6.txt" \
  && grep -qE 'whole run [0-9]{3,} requests, 0 not 200' "$WORK/s6.txt" && grep -qE 'second client.*whole run [0-9]{3,} requests' "$WORK/s6.txt" \
  && ok "neither kubeadm $TO nor the original $FROM one would take the cluster back to $FROM (dry runs); the client of the control-plane NodePort got only 200s" \
  || bad "downgrade and traffic"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
