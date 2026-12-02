#!/usr/bin/env bash
# F4 lab: one rule ("every container sets CPU and memory requests") in Kyverno, Gatekeeper (Rego and
# CEL templates) and Kubernetes' own ValidatingAdmissionPolicy, plus three ways to mutate a default.
#
#   Part 1  Install: Kyverno 1.20.0 and Gatekeeper 3.23.1 on Kubernetes 1.37; read their webhook defaults
#   Part 2  Same bad pod against each engine: who denies it and with what message
#   Part 3  Mutation: Kyverno MutatingPolicy, Gatekeeper Assign, native MutatingAdmissionPolicy
#   Part 4  Audit of a pre-existing violation: Gatekeeper constraint status against Kyverno reports
#   Part 5  Engine down: each engine's controller scaled to zero
#   Part 6  Admission latency per engine from the API server's own metrics
#
# Needs: Docker, kind, kubectl, helm, internet. About 15 minutes. KEEP=1 keeps the cluster `f4`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
KYVERNO_CHART=3.10.0    # Kyverno 1.20.0
GK_CHART=3.23.1         # Gatekeeper 3.23.1
M=f4/manifests
K="kubectl --context kind-f4"
mkdir -p out
export HELM_REPOSITORY_CONFIG="$PWD/out/f4-helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/out/f4-helm-cache"

banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
wait_for() { local t=$1; shift; local i; for i in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }
# try_pod <namespace> <name> [image]: create a pod with no requests; print the outcome on one line
try_pod() {
  local ns=$1 name=$2 img=${3:-registry.k8s.io/pause:3.10} out
  if out=$($K -n "$ns" run "$name" --image="$img" --restart=Never -o jsonpath='{.spec.containers[0].resources}' 2>&1); then
    echo "admitted, resources=${out:-{\}}"
  else
    echo "denied: $(echo "$out" | grep -v '^Warning' | tail -1 | sed 's/^Error from server[^:]*: //' | cut -c1-150)"
  fi
}
helm_install() { # helm_install <release> <chart> <repo> <version> <namespace> [args...]
  local rel=$1 chart=$2 repo=$3 ver=$4 ns=$5 i; shift 5
  helm --kube-context kind-f4 -n "$ns" status "$rel" >/dev/null 2>&1 && return 0
  for i in 1 2 3 4 5; do
    helm --kube-context kind-f4 install "$rel" "$chart" --repo "$repo" --version "$ver" -n "$ns" --create-namespace "$@" \
      >"out/f4-helm-$rel.log" 2>&1 && return 0
    tail -2 "out/f4-helm-$rel.log"; sleep 5
  done
  fail "helm install $rel"
}

banner "Part 1: install"
kind get clusters | grep -qx f4 || kind create cluster --config f4/kind-config.yaml --wait 180s
# Images are pulled inside the cluster; the kubelet retries failed pulls by itself. (`kind load` of
# these images failed on Docker Desktop's containerd image store: "content digest ... not found",
# because kind imports all platforms and only one was present locally.)
helm_install kyverno kyverno https://kyverno.github.io/kyverno/ $KYVERNO_CHART kyverno
helm_install gatekeeper gatekeeper https://open-policy-agent.github.io/gatekeeper/charts $GK_CHART gatekeeper-system
for d in kyverno/kyverno-admission-controller kyverno/kyverno-reports-controller gatekeeper-system/gatekeeper-controller-manager gatekeeper-system/gatekeeper-audit; do
  $K -n "${d%%/*}" rollout status "deploy/${d#*/}" --timeout=400s >/dev/null
done
banner "Part 2: one bad pod per engine"
$K apply -f $M/namespaces.yaml >/dev/null
echo "pre-existing bad pods, created before any policy (for Part 4):"
for ns in ky gk-rego gk-cel native; do echo "  $ns/old: $(try_pod $ns old)"; done
$K apply -f $M/kyverno-requests.yaml >/dev/null
wait_for 120 $K apply -f $M/gk-rego.yaml || fail "gatekeeper rego template"
wait_for 120 $K apply -f $M/gk-cel.yaml || fail "gatekeeper cel template"
$K apply -f $M/native-vap.yaml >/dev/null
# Wait until each engine actually denies, using server-side dry runs (no objects are created).
for ns in ky gk-rego gk-cel native; do
  wait_for 120 sh -c "! $K -n $ns run probe --image=registry.k8s.io/pause:3.10 --restart=Never --dry-run=server" \
    || fail "$ns never started denying"
done
for ns in ky gk-rego gk-cel native control; do printf '  %-8s %s\n' "$ns" "$(try_pod $ns bad)"; done
echo "generated native objects:"
$K get validatingadmissionpolicies,validatingadmissionpolicybindings -o name | sed 's/^/  /'
[ "$($K -n control get pod bad -o name 2>/dev/null)" ] || fail "control pod was denied"
c=$($K get k8srequiredrequestscel.constraints.gatekeeper.sh requests-gk-cel -o jsonpath='{.metadata.creationTimestamp}')
echo "Gatekeeper VAP binding for requests-gk-cel: waiting (constraint created $c)"
t0=$(date +%s)
wait_for 180 $K get validatingadmissionpolicybinding gatekeeper-k8srequiredrequestscel-requests-gk-cel || fail "no Gatekeeper VAP binding"
b=$($K get validatingadmissionpolicybinding gatekeeper-k8srequiredrequestscel-requests-gk-cel -o jsonpath='{.metadata.creationTimestamp}')
"$PY" -c "import datetime as d,sys; f=lambda x: d.datetime.fromisoformat(x.replace('Z','+00:00')); print(f'  binding created {sys.argv[2]}, {int((f(sys.argv[2])-f(sys.argv[1])).total_seconds())} s after the constraint')" "$c" "$b"
echo "webhook defaults (failurePolicy, timeoutSeconds):"
$K get validatingwebhookconfigurations -o json | "$PY" -c "
import json, sys
for w in json.load(sys.stdin)['items']:
    for h in w['webhooks']:
        if h['name'].startswith(('validation.gatekeeper', 'mutation.gatekeeper', 'vpol.validate.kyverno', 'mpol.')):
            print(f\"  {h['name']:<45} {h.get('failurePolicy')} {h.get('timeoutSeconds')}s\")"


banner "Part 3: three ways to add default requests"
$K apply -f $M/kyverno-mutate.yaml >/dev/null
wait_for 120 $K apply -f $M/gk-assign.yaml || fail "gatekeeper assign"
$K apply -f $M/native-map.yaml >/dev/null
sleep 10
for ns in ky-mut gk-mut native-mut; do printf '  %-10s %s\n' "$ns" "$(try_pod $ns defaulted)"; done

banner "Part 4: audit of pods that existed before the policies"
gk_violations() { $K get "$1" "$2" -o jsonpath='{.status.totalViolations}' 2>/dev/null; }
t0=$(date +%s)
until [ -n "$(gk_violations k8srequiredrequests.constraints.gatekeeper.sh requests-gk-rego)" ] || [ $(( $(date +%s) - t0 )) -gt 180 ]; do sleep 2; done
echo "Gatekeeper audit after $(( $(date +%s) - t0 )) s: requests-gk-rego totalViolations=$(gk_violations k8srequiredrequests.constraints.gatekeeper.sh requests-gk-rego), requests-gk-cel totalViolations=$(gk_violations k8srequiredrequestscel.constraints.gatekeeper.sh requests-gk-cel)"
$K get k8srequiredrequests.constraints.gatekeeper.sh requests-gk-rego -o jsonpath='{range .status.violations[*]}  {.namespace}/{.name}: {.message}{"\n"}{end}'
echo "Kyverno PolicyReport in ky:"
$K -n ky get policyreports -o json | "$PY" f3/reports.py require-requests | sed 's/^/  /'
echo "native VAP: no audit of existing objects; pods in native: $($K -n native get pods -o name | tr '\n' ' ')"

banner "Part 5: each engine scaled to zero"
$K -n gatekeeper-system scale deploy/gatekeeper-controller-manager --replicas=0 >/dev/null
$K -n gatekeeper-system wait --for=delete pod -l control-plane=controller-manager --timeout=180s >/dev/null || true
echo "Gatekeeper webhook configuration still present: $($K get validatingwebhookconfigurations gatekeeper-validating-webhook-configuration -o name 2>/dev/null || echo no)"
for ns in gk-rego gk-cel; do
  t0=$(date +%s%N); r=$(try_pod $ns down-gk); t1=$(date +%s%N)
  printf '  Gatekeeper down, %-8s %s (%d ms)\n' "$ns" "$r" $(( (t1 - t0) / 1000000 ))
done
$K -n gatekeeper-system scale deploy/gatekeeper-controller-manager --replicas=3 >/dev/null
$K -n gatekeeper-system rollout status deploy/gatekeeper-controller-manager --timeout=300s >/dev/null
$K -n kyverno scale deploy/kyverno-admission-controller --replicas=0 >/dev/null
$K -n kyverno wait --for=delete pod -l app.kubernetes.io/component=admission-controller --timeout=180s >/dev/null || true
printf '  Kyverno down,    %-8s %s\n' ky "$(try_pod ky down-ky)"
printf '  (native, any)    %-8s %s\n' native "$(try_pod native down-native)"
$K -n kyverno scale deploy/kyverno-admission-controller --replicas=1 >/dev/null
$K -n kyverno rollout status deploy/kyverno-admission-controller --timeout=300s >/dev/null
wait_for 120 $K get validatingwebhookconfigurations kyverno-resource-validating-webhook-cfg || fail "kyverno webhooks not back"
sleep 10

banner "Part 6: admission latency from the API server's metrics (denied requests)"
N=${N:-40}
for ns in control ky gk-rego gk-cel native; do
  $K get --raw /metrics | "$PY" f4/admission_metrics.py snapshot > out/f4-before.json
  for i in $(seq 1 "$N"); do $K -n "$ns" create --dry-run=server -f $M/bad-pod.yaml -o name >/dev/null 2>&1 || true; done
  $K get --raw /metrics | "$PY" f4/admission_metrics.py snapshot > out/f4-after.json
  echo "$N pods without requests (server-side dry run) in $ns:"
  "$PY" f4/admission_metrics.py diff out/f4-before.json out/f4-after.json
done

banner "F4 lab: done"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name f4 >/dev/null 2>&1 && echo "cluster f4 deleted"; fi
