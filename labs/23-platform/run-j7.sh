#!/usr/bin/env bash
# J7 lab: showback for a shared node. Three tenants with different habits run on kind (pinned to 4 cores);
# requests come from the pod specs, usage from metrics-server (six samples over a minute), and
# j7/showback.py allocates an assumed node price by requests, by usage and by max(request, usage).
# Inputs are measured; costs are computed with ASSUMED prices (see j7/showback.py).
# Needs: Docker, kind, kubectl, helm, internet. About 4 minutes. KEEP=1 keeps the cluster `j7`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
K="kubectl --context kind-j7"
mkdir -p out
export HELM_REPOSITORY_CONFIG="$PWD/out/j7-helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/out/j7-helm-cache"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }

banner "Setup: kind cluster j7 on 4 cores, metrics-server, three tenants"
for i in 1 2 3; do kind get clusters | grep -qx j7 && break; kind create cluster --config j7/kind-config.yaml --wait 180s && break; sleep 10; done
docker update --cpuset-cpus 0-3 j7-control-plane >/dev/null
if ! helm --kube-context kind-j7 -n kube-system status metrics-server >/dev/null 2>&1; then
  for i in 1 2 3 4 5; do
    helm --kube-context kind-j7 install metrics-server metrics-server --repo https://kubernetes-sigs.github.io/metrics-server/ \
      --version 3.14.0 -n kube-system --set 'args={--kubelet-insecure-tls}' >out/j7-helm.log 2>&1 && break
    [ $i = 5 ] && fail "helm install"; sleep 5
  done
fi
$K -n kube-system rollout status deploy/metrics-server --timeout=300s >/dev/null
$K apply -f j7/tenants.yaml >/dev/null
for ns in team-reserve team-tight team-burst; do $K -n $ns rollout status deploy/app --timeout=300s >/dev/null; done
for i in $(seq 1 40); do $K top pods -n team-burst --no-headers 2>/dev/null | grep -q m && break; sleep 5; done
sleep 30   # let the usage settle before sampling
$K top pods -A --no-headers | grep team- | sed 's/^/  top: /'

banner "Sample usage, compute showback"
$K get pods -A -o json > out/j7-pods.json
$K get nodes -o json > out/j7-node.json
{ echo "["; for i in 1 2 3 4 5 6; do $K get --raw /apis/metrics.k8s.io/v1beta1/pods; [ $i -lt 6 ] && echo ","; sleep 10; done; echo "]"; } > out/j7-usage.json
"$PY" j7/showback.py out/j7-pods.json out/j7-usage.json out/j7-node.json 4 | tee out/j7-showback.txt
grep -E '^burst ' out/j7-showback.txt | grep -q '\$      0.00' || fail "burst should pay nothing by requests"
grep -E '^reserve ' out/j7-showback.txt | grep -q '\$     0.00' || fail "reserve should pay nothing by usage"
banner "J7 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name j7 >/dev/null 2>&1 && { echo "cluster j7 deleted"; break; }; sleep 5; done
fi
