#!/usr/bin/env bash
# C24 lab: tenancy primitives that are not measured elsewhere (K1 measured the tenant bundle and RBAC, J4 noisy
# neighbours, C4 API Priority and Fairness, C6 preemption).
#
#   Part 1  ResourceQuota and LimitRange in a tenant namespace: missing requests, injected defaults, a Deployment
#           larger than the quota, ConfigMap counts, and which PriorityClasses a tenant may use by default
#   Part 2  The same PriorityClass test on an API server configured to limit that class to namespaces with a
#           matching quota ("limit PriorityClass consumption by default")
#   Part 3  A virtual cluster (vcluster) for a tenant: what it isolates (API, CRDs, namespaces, version) and what it
#           does not (node, network, privileged pods unless the host namespace enforces Pod Security)
#
# Needs: Docker, kind, kubectl, helm, internet. About 8 minutes. KEEP=1 keeps clusters c24 and c24-limited.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
VCLUSTER_CHART=0.38.0
mkdir -p out/c24-admission
cp c24/admission.yaml out/c24-admission/admission.yaml
export HELM_REPOSITORY_CONFIG="$PWD/out/c24-helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/out/c24-helm-cache"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
cluster() { for i in 1 2 3; do kind get clusters | grep -qx "$1" && return 0; kind create cluster --config "$2" --wait 0s >/dev/null 2>&1 && return 0; sleep 10; done; fail "could not create $1"; }
# try <cmd...>: "ok" or the API server's message
try() { local o; if o=$("$@" 2>&1); then echo ok; else echo "$o" | grep -m1 -oE '(Error from server.*|error: .*)' | sed -E 's/^Error from server \([A-Za-z]+\): //' | cut -c1-260; fi; }
pod() { # pod <name> <ns> [priorityClass] [cpu-request]: a pod manifest
  printf 'apiVersion: v1\nkind: Pod\nmetadata: {name: %s, namespace: %s}\nspec:\n' "$1" "$2"
  [ -n "${3:-}" ] && printf '  priorityClassName: %s\n' "$3"
  printf '  containers:\n  - name: c\n    image: fortio/fortio:1.69.5\n    args: [server]\n'
  [ -n "${4:-}" ] && printf '    resources: {requests: {cpu: %s, memory: 64Mi}, limits: {cpu: %s, memory: 128Mi}}\n' "$4" "$4"
  return 0
}
apply() { # apply <kubectl> <manifest-generating command...>: "ok" or the API server's message
  local K=$1 y o; shift; y=$(eval "$*")
  if o=$(printf '%s\n' "$y" | $K apply -f - 2>&1); then echo ok; else echo "$o" | grep -m1 -oE '(Error from server.*|error: .*)' | sed -E 's/^Error from server \([A-Za-z]+\): //' | cut -c1-260; fi
}
LIMITRANGE='apiVersion: v1
kind: LimitRange
metadata: {name: defaults, namespace: team-a}
spec:
  limits: [{type: Container, defaultRequest: {cpu: 100m, memory: 64Mi}, default: {cpu: 200m, memory: 128Mi}}]'

banner "Part 1: quota and LimitRange in a tenant namespace (cluster c24, default API server)"
cluster c24 c24/kind.yaml
K="kubectl --context kind-c24"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
$K delete ns team-a platform other --ignore-not-found --wait=true >/dev/null
$K apply -f c24/tenants.yaml >/dev/null
q1=$(apply "$K" pod nolimits team-a)
echo "  pod without requests (quota on requests.cpu): $q1"
printf '%s\n' "$LIMITRANGE" | $K apply -f - >/dev/null
q2=$(apply "$K" pod defaulted team-a)
echo "  same pod after a LimitRange: $q2; injected: $($K -n team-a get pod defaulted -o jsonpath='{.spec.containers[0].resources}')"
$K -n team-a create deploy fill --image=fortio/fortio:1.69.5 --replicas=8 --dry-run=client -o yaml -- fortio server   | $K set resources --local -f - --requests=cpu=200m,memory=64Mi --limits=cpu=200m,memory=128Mi -o yaml | $K apply -f - >/dev/null
sleep 20
FILL=$($K -n team-a get deploy fill -o jsonpath='{.status.replicas}')
echo "  Deployment fill: 8 replicas x 200m against requests.cpu 1 (100m already used): $FILL pods created"
echo "    quota used: $($K -n team-a get resourcequota team-a -o jsonpath='{.status.used.requests\.cpu} of {.status.hard.requests\.cpu} CPU requested, {.status.used.pods} pods')"
echo "    ReplicaSet event: $($K -n team-a get events --field-selector reason=FailedCreate -o jsonpath='{.items[-1:].message}' | grep -oE 'exceeded quota.*' | cut -c1-200)"
cms=""; for i in 1 2 3 4 5; do r=$(try $K -n team-a create configmap "cm$i"); [ "$r" = ok ] && cms="$cms cm$i:ok" || { cms="$cms cm$i:refused"; last=$r; }; done
echo "  ConfigMaps against count/configmaps 5:$cms (the namespace already had $($K -n team-a get cm -o name | grep -c kube-root-ca) kube-root-ca.crt, which counts)"
echo "    $(echo "${last:-}" | grep -oE 'exceeded quota.*' | cut -c1-160)"
# free the quota so that the PriorityClass tests are not refused for CPU
$K -n team-a delete deploy fill --wait=true >/dev/null; $K -n team-a wait --for=delete pod -l app=fill --timeout=120s >/dev/null 2>&1 || true
prio() { local K=$1 n=$2 ns=$3 pc=$4 r; r=$(apply "$K" "pod $n $ns $pc 100m"); $K -n "$ns" delete pod "$n" --ignore-not-found --wait=false >/dev/null 2>&1; echo "$r"; }
p1=$(prio "$K" prio1 team-a platform-critical); p2=$(prio "$K" prio2 team-a system-cluster-critical); p3=$(prio "$K" prio3 team-a system-node-critical)
echo "  tenant pod with priorityClassName platform-critical: $p1"
echo "  tenant pod with system-cluster-critical: $p2"
echo "  tenant pod with system-node-critical: $p3"
case "$q1" in ok) fail "pod without requests admitted under a CPU quota" ;; esac
[ "$q2" = ok ] || fail "LimitRange defaults did not admit the pod"
[ "$FILL" -eq 4 ] || fail "expected 4 pods of 200m to fit beside the 100m pod in a 1 CPU quota, got $FILL"
[ "$p1" = ok ] && [ "$p2" = ok ] && [ "$p3" = ok ] || fail "default API server refused a tenant's use of a high PriorityClass"

banner "Part 2: an API server that limits platform-critical to namespaces with a matching quota (cluster c24-limited)"
cluster c24-limited c24/kind-limited.yaml
L="kubectl --context kind-c24-limited"
$L wait --for=condition=Ready node --all --timeout=300s >/dev/null
$L delete ns team-a platform --ignore-not-found --wait=true >/dev/null
$L apply -f c24/tenants.yaml >/dev/null
printf '%s\n' "$LIMITRANGE" | $L apply -f - >/dev/null
l1=$(prio "$L" prio1 team-a platform-critical); l2=$(prio "$L" prio1 platform platform-critical); l3=$(apply "$L" "pod plain team-a")
echo "  tenant pod with platform-critical in team-a: $l1"
echo "  the same in namespace platform (has a quota for that scope): $l2"
echo "  tenant pod without a priority class: $l3"
case "$l1" in ok) fail "limited PriorityClass admitted in a tenant namespace" ;; esac
[ "$l2" = ok ] && [ "$l3" = ok ] || fail "allowed pods were refused"

banner "Part 3: a virtual cluster (vcluster chart $VCLUSTER_CHART) for tenant team-b on cluster c24"
if ! helm --kube-context kind-c24 -n vc-team-b status team-b >/dev/null 2>&1; then
  for i in 1 2 3; do
    helm --kube-context kind-c24 install team-b vcluster --repo https://charts.loft.sh --version $VCLUSTER_CHART -n vc-team-b --create-namespace --wait --timeout 10m >out/c24-helm-vcluster.log 2>&1 && break
    helm --kube-context kind-c24 -n vc-team-b uninstall team-b >/dev/null 2>&1 || true; [ $i = 3 ] && fail "vcluster install"; sleep 10
  done
fi
$K label ns vc-team-b pod-security.kubernetes.io/enforce- >/dev/null 2>&1 || true
for i in $(seq 1 60); do $K -n vc-team-b get secret vc-team-b >/dev/null 2>&1 && break; sleep 2; done
# reach the virtual API server from inside the kind node (kubectl is in kindest/node), through its Service IP
CIP=$($K -n vc-team-b get svc team-b -o jsonpath='{.spec.clusterIP}')
$K -n vc-team-b get secret vc-team-b -o jsonpath='{.data.config}' | base64 -d | sed "s#server: .*#server: https://$CIP:443#" >out/c24-vc.kubeconfig
docker cp out/c24-vc.kubeconfig c24-control-plane:/root/vc.kubeconfig >/dev/null
V="docker exec -i c24-control-plane kubectl --kubeconfig /root/vc.kubeconfig"
for i in $(seq 1 60); do $V get ns >/dev/null 2>&1 && break; sleep 2; done
echo "  host API server $($K get --raw /version | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | sed -n 1p); virtual API server $($V get --raw /version | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' | sed -n 1p)"
echo "  tenant identity inside: $($V auth whoami -o jsonpath='{.status.userInfo.username} {.status.userInfo.groups}')"
echo "  node as the tenant sees it: $($V get nodes -o jsonpath='{.items[0].metadata.name} os={.items[0].status.nodeInfo.osImage} kernel={.items[0].status.nodeInfo.kernelVersion}')"
$V apply -f - <../12-controller/crd-widget.yaml >/dev/null
$V create ns shop --dry-run=client -o yaml | $V apply -f - >/dev/null
$V -n shop create deploy web --image=fortio/fortio:1.69.5 --replicas=2 -- fortio server >/dev/null 2>&1 || true
$V -n shop rollout status deploy/web --timeout=300s >/dev/null
echo "  inside: namespaces $($V get ns -o jsonpath='{.items[*].metadata.name}'); CRDs $($V get crd -o jsonpath='{.items[*].metadata.name}')"
echo "  host: CRD widgets $($K get crd widgets.handbook.example.com -o name 2>/dev/null || echo 'not found'); namespace shop $($K get ns shop -o name 2>/dev/null || echo 'not found')"
echo "  host pods in vc-team-b: $($K -n vc-team-b get pods -o jsonpath='{.items[*].metadata.name}')"
$K create ns other --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n other run secret-svc --image=fortio/fortio:1.69.5 -- server >/dev/null 2>&1 || true
$K -n other wait --for=condition=Ready pod/secret-svc --timeout=300s >/dev/null
OIP=$($K -n other get pod secret-svc -o jsonpath='{.status.podIP}')
net=$($V -n shop exec deploy/web -- fortio curl -timeout 3s "http://$OIP:8080/echo" 2>&1 | grep -oE 'HTTP/1.1 [0-9]+' | sed -n 1p || true)
echo "  tenant pod -> a pod in host namespace 'other' ($OIP): ${net:-no answer}"
PRIV='apiVersion: v1
kind: Pod
metadata: {name: NAME, namespace: shop}
spec:
  hostPID: true
  containers: [{name: c, image: "fortio/fortio:1.69.5", args: [server], securityContext: {privileged: true}}]'
printf '%s\n' "${PRIV/NAME/priv}" | $V apply -f - >/dev/null
for i in $(seq 1 60); do [ "$($K -n vc-team-b get pod priv-x-shop-x-team-b -o jsonpath='{.status.phase}' 2>/dev/null)" = Running ] && break; sleep 2; done
echo "  privileged hostPID pod created inside, host namespace without Pod Security: on the host $($K -n vc-team-b get pod priv-x-shop-x-team-b -o jsonpath='phase={.status.phase} privileged={.spec.containers[0].securityContext.privileged} hostPID={.spec.hostPID}' 2>&1)"
$K label ns vc-team-b pod-security.kubernetes.io/enforce=baseline --overwrite >/dev/null 2>&1
printf '%s\n' "${PRIV/NAME/priv2}" | $V apply -f - >/dev/null
for i in $(seq 1 30); do s=$($V -n shop get events --field-selector involvedObject.name=priv2,reason=SyncError -o jsonpath='{.items[0].message}' 2>/dev/null); [ -n "$s" ] && break; sleep 2; done
echo "  after enforce=baseline on the host namespace: inside $($V -n shop get pod priv2 -o jsonpath='{.status.phase}'), event: $(echo "$s" | cut -c1-200)"
echo "  control plane cost: $(docker exec c24-control-plane crictl stats -o json | "$PY" -c "
import json, sys
for s in json.load(sys.stdin)['stats']:
    l = s['attributes']['labels']; m = (s.get('memory') or {}).get('workingSetBytes')
    if l.get('io.kubernetes.pod.name') == 'team-b-0' and m: print(s['attributes']['metadata']['name'], round(int(m['value']) / 2**20), 'MiB working set')
" | tr -d '\r' | tr '\n' ' ')"
[ "$($K get crd widgets.handbook.example.com -o name 2>/dev/null)" = "" ] || fail "tenant CRD leaked to the host"
[ "$net" = "HTTP/1.1 200" ] || fail "expected the tenant pod to reach the host namespace (no NetworkPolicy)"
case "$s" in *PodSecurity*) ;; *) fail "Pod Security did not stop the privileged pod" ;; esac

banner "C24 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for c in c24 c24-limited; do for i in 1 2 3; do kind delete cluster --name $c >/dev/null 2>&1 && { echo "cluster $c deleted"; break; }; sleep 5; done; done
fi
