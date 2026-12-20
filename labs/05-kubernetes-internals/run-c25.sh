#!/usr/bin/env bash
# C25 lab: what grows and what slows as a cluster gets bigger, with KWOK fake nodes and pods against a real control
# plane (kind, one node). Everything here is the control plane's view: no kubelets, no containers, no networking.
#
#   Part 1  Baseline: objects, etcd size, control plane memory, idle write rate
#   Part 2  500 KWOK nodes: creation, DaemonSet fan-out, etcd and memory growth, idle write rate from heartbeats
#   Part 3  3,000 pods from one Deployment with the controller manager's default client limits (QPS 20, burst 30)
#   Part 4  The same after raising them to QPS 200, burst 400 (static pod manifest edited on the node)
#   Part 5  LIST cost with about 4,000 pods: full list, paginated, from the watch cache, one object, kubectl table
#   Part 6  One Service over 3,000 pods: EndpointSlices against the legacy Endpoints object
#
# Needs: Docker, kind, kubectl, internet (KWOK v0.8.0 manifests and image). About 12 minutes. KEEP=1 keeps c25.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
KWOK=v0.8.0 NODES=500 PODS=3000
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
mkdir -p out/kwok
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
ms() { date +%s%3N; }
for f in kwok.yaml stage-fast.yaml; do
  [ -s "out/kwok/$f" ] || for i in 1 2 3 4 5 6; do curl -4 -sfL -o "out/kwok/$f" "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/$f" && break; sleep 5; done
  [ -s "out/kwok/$f" ] || fail "download $f"
done
for i in 1 2 3; do kind get clusters | grep -qx c25 && break; kind create cluster --name c25 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx c25 || fail "could not create c25"
K="kubectl --context kind-c25"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
ETCD="$K -n kube-system exec etcd-c25-control-plane -- etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key"
estat() { $ETCD endpoint status -w json | "$PY" -c 'import json,sys; s=json.load(sys.stdin)[0]["Status"]; print(s["header"]["revision"], s["dbSize"], s.get("dbSizeInUse", 0))'; }
mem() { docker exec c25-control-plane crictl stats -o json | "$PY" -c '
import json, sys
want = {"kube-apiserver", "etcd", "kube-controller-manager", "kube-scheduler"}
out = {}
for s in json.load(sys.stdin)["stats"]:
    n = s["attributes"]["metadata"]["name"]; m = (s.get("memory") or {}).get("workingSetBytes")
    if n in want and m: out[n] = round(int(m["value"]) / 2**20)
print(" ".join("%s=%sMiB" % (k, out[k]) for k in sorted(out)))'; }
# Pod counts come from the API itself (server-side table, no headers). The API server's apiserver_resource_objects
# metric was tried first: it is refreshed periodically and lagged by tens of seconds, too slow to time creation.
podcount() { $K get pods ${1:--A} --no-headers 2>/dev/null | wc -l; }
writes60() { local r1 r2; r1=$(estat | awk '{print $1}'); sleep 60; r2=$(estat | awk '{print $1}'); echo $(( r2 - r1 )); }
snapshot() { local rev db inuse; read -r rev db inuse < <(estat | tr -d '\r'); echo "  nodes $($K get nodes --no-headers | wc -l), pods $(podcount); etcd revision $rev, db $(( db / 1048576 )) MiB (in use $(( inuse / 1048576 )) MiB); $(mem | tr -d '\r')"; }

banner "Part 1: baseline"
$K apply --server-side -f out/kwok/kwok.yaml >/dev/null
$K apply --server-side -f out/kwok/stage-fast.yaml >/dev/null
$K -n kube-system rollout status deploy/kwok-controller --timeout=300s >/dev/null
snapshot
W0=$(writes60); echo "  etcd revisions per minute at idle: $W0"

banner "Part 2: $NODES KWOK nodes"
"$PY" - "$NODES" >out/c25-nodes.yaml <<'EOF'
import sys
for i in range(int(sys.argv[1])):
    print(f"""---
apiVersion: v1
kind: Node
metadata:
  name: kwok-node-{i}
  annotations: {{node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}}
  labels: {{kubernetes.io/hostname: kwok-node-{i}, kubernetes.io/os: linux, kubernetes.io/arch: amd64, type: kwok}}
spec:
  taints: [{{effect: NoSchedule, key: kwok.x-k8s.io/node, value: fake}}]
status:
  allocatable: {{cpu: "32", memory: 256Gi, pods: "110"}}
  capacity: {{cpu: "32", memory: 256Gi, pods: "110"}}""")
EOF
t0=$(ms); $K apply -f out/c25-nodes.yaml >/dev/null
until [ "$($K get nodes -l type=kwok --no-headers 2>/dev/null | grep -cw Ready)" -ge "$NODES" ]; do sleep 2; done
echo "  $NODES nodes created and Ready after $(( ($(ms) - t0) / 1000 )) s (one kubectl apply)"
echo "  node leases: $($K -n kube-node-lease get leases --no-headers | wc -l)"
# wait for both DaemonSets (a run that waited only for kube-proxy caught kindnet at 405 of 501)
for i in $(seq 1 120); do
  [ "$($K -n kube-system get pods -l k8s-app=kube-proxy --no-headers | wc -l)" -ge $(( NODES + 1 )) ] \
    && [ "$($K -n kube-system get pods -l app=kindnet --no-headers | wc -l)" -ge $(( NODES + 1 )) ] && break
  sleep 2
done
DS=$(( $($K -n kube-system get pods -l k8s-app=kube-proxy --no-headers | wc -l) + $($K -n kube-system get pods -l app=kindnet --no-headers | wc -l) ))
echo "  DaemonSet pods: $($K -n kube-system get pods -l k8s-app=kube-proxy --no-headers | wc -l) kube-proxy and $($K -n kube-system get pods -l app=kindnet --no-headers | wc -l) kindnet (both tolerate every taint, so one per fake node too)"
snapshot
W1=$(writes60); echo "  etcd revisions per minute at idle with $NODES nodes: $W1"
[ "$W1" -gt $(( W0 * 10 )) ] || fail "nodes did not add the expected write load ($W0 -> $W1)"
[ "$DS" -ge $(( NODES * 2 )) ] || fail "DaemonSets did not fan out to the fake nodes"

podrun() { # podrun <label>: scale deploy/load to $PODS; sample pods created and Running, counted through the API
  # (not from ReplicaSet or Deployment status: those are written by the same rate-limited client and lagged 30 s+)
  local t0 t c r done_c="" done_r="" out="out/c25-pods-$1.log"; : >"$out"
  t0=$(ms); $K -n scale scale deploy/load --replicas=$PODS >/dev/null
  while :; do
    t=$(( ($(ms) - t0) / 1000 ))
    c=$(podcount "-n scale"); r=$($K -n scale get pods --field-selector=status.phase=Running --no-headers 2>/dev/null | wc -l)
    echo "$t $c $r" >>"$out"
    [ -z "$done_c" ] && [ "$c" -ge $PODS ] && done_c=$t
    [ -z "$done_r" ] && [ "$r" -ge $PODS ] && { done_r=$t; break; }
    [ "$t" -gt 900 ] && break
    sleep 3
  done
  # both counts can complete in the same sample, the created count read a moment before the Running count
  [ -z "$done_c" ] && [ -n "$done_r" ] && done_c=$done_r
  echo "  $PODS pods: all created after ${done_c:-?} s (about $(( PODS / ${done_c:-1} )) per second), all Running after ${done_r:-?} s (about $(( PODS / ${done_r:-1} )) per second)"
  eval "${1}_C=${done_c:-9999} ${1}_R=${done_r:-9999}"
}
banner "Part 3: $PODS pods, controller manager at its default client limits"
$K create ns scale --dry-run=client -o yaml | $K apply -f - >/dev/null
cat <<EOF | $K apply -f - >/dev/null
apiVersion: apps/v1
kind: Deployment
metadata: {name: load, namespace: scale}
spec:
  replicas: 0
  selector: {matchLabels: {app: load}}
  template:
    metadata: {labels: {app: load}}
    spec:
      tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
      nodeSelector: {type: kwok}
      containers: [{name: c, image: fake-image, resources: {requests: {cpu: 100m, memory: 64Mi}}}]
EOF
echo "  kube-controller-manager client flags: $(docker exec c25-control-plane grep -E 'kube-api-(qps|burst)' /etc/kubernetes/manifests/kube-controller-manager.yaml | tr -d ' ' | tr '\n' ' ' || true)(none: defaults QPS 20, burst 30)"
podrun default
snapshot

banner "Part 4: the same with the controller manager at QPS 200, burst 400"
$K -n scale scale deploy/load --replicas=0 >/dev/null
until [ "$(podcount "-n scale")" -eq 0 ]; do sleep 5; done
docker exec c25-control-plane sh -c "grep -q kube-api-qps /etc/kubernetes/manifests/kube-controller-manager.yaml || sed -i 's/    - --use-service-account-credentials=true/    - --use-service-account-credentials=true\n    - --kube-api-qps=200\n    - --kube-api-burst=400/' /etc/kubernetes/manifests/kube-controller-manager.yaml"
for i in $(seq 1 90); do
  $K -n kube-system get pod kube-controller-manager-c25-control-plane -o jsonpath='{.spec.containers[0].command}' 2>/dev/null | grep -q 'kube-api-qps=200' \
    && [ "$($K -n kube-system get pod kube-controller-manager-c25-control-plane -o jsonpath='{.status.containerStatuses[0].ready}')" = true ] && break
  sleep 2
done
sleep 20   # leader election after the restart
echo "  kube-controller-manager client flags: $(docker exec c25-control-plane grep -E 'kube-api-(qps|burst)' /etc/kubernetes/manifests/kube-controller-manager.yaml | tr -d ' ' | tr '\n' ' ')"
podrun tuned
snapshot
[ "$default_C" -ge 120 ] || fail "default creation took $default_C s; expected about $PODS/20 s"
[ "$tuned_C" -le 45 ] || fail "tuned creation took $tuned_C s"
[ "$tuned_R" -ge $(( tuned_C + 20 )) ] || fail "expected scheduling to become the limit after tuning ($tuned_C s created, $tuned_R s running)"

banner "Part 5: LIST cost with $(podcount) pods"
lt() { # lt <path>: median of 3 client-side timings (ms) and the response size
  local a=() t s
  for i in 1 2 3; do t=$(ms); s=$($K get --raw "$1" | wc -c); a+=($(( $(ms) - t ))); done
  printf '%s ms (median of 3: %s, %s, %s), %s KB' "$(printf '%s\n' "${a[@]}" | sort -n | sed -n 2p)" "${a[0]}" "${a[1]}" "${a[2]}" "$(( s / 1024 ))"
}
echo "  GET /api/v1/pods (all, JSON):                $(lt /api/v1/pods)"
echo "  GET /api/v1/pods?limit=500 (first page):     $(lt '/api/v1/pods?limit=500')"
echo "  GET /api/v1/pods?resourceVersion=0:          $(lt '/api/v1/pods?resourceVersion=0')"
echo "  GET one pod:                                 $(lt "/api/v1/namespaces/scale/pods/$($K -n scale get pods -o jsonpath='{.items[0].metadata.name}')")"
t=$(ms); $K get pods -A >/dev/null; echo "  kubectl get pods -A (server-side table, chunks of 500): $(( $(ms) - t )) ms"

banner "Part 6: one Service over $PODS pods"
$K -n scale expose deploy/load --port 80 >/dev/null 2>&1 || true
n=0; for i in $(seq 1 60); do n=$($K -n scale get endpointslices -l kubernetes.io/service-name=load -o jsonpath='{range .items[*]}{range .endpoints[*]}x{end}{end}' | wc -c); [ "$n" -ge $PODS ] && break; sleep 2; done
SL=$($K -n scale get endpointslices -l kubernetes.io/service-name=load --no-headers | wc -l)
EP=$($K -n scale get endpoints load -o jsonpath='{range .subsets[*]}{range .addresses[*]}x{end}{end}' 2>/dev/null | wc -c)
echo "  EndpointSlices: $SL slices holding $n endpoints (default maximum 100 per slice)"
echo "  legacy Endpoints object: $EP addresses, annotation endpoints.kubernetes.io/over-capacity=$($K -n scale get endpoints load -o jsonpath='{.metadata.annotations.endpoints\.kubernetes\.io/over-capacity}' 2>/dev/null)"
snapshot
[ "$SL" -ge 30 ] && [ "$EP" -eq 1000 ] || fail "EndpointSlice or Endpoints results differ ($SL slices, $EP addresses)"

banner "C25 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name c25 >/dev/null 2>&1 && { echo "cluster c25 deleted"; break; }; sleep 5; done
fi
