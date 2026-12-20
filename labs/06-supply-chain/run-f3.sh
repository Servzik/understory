#!/usr/bin/env bash
# F3 lab: Kyverno 1.20 admission control on a fresh kind cluster.
#
#   Part 1  Audit -> Warn -> Deny rollout of a ValidatingPolicy, with background-scan reports
#   Part 2  What Deny does to a workload that already violates it (update, scale, pod replacement)
#   Part 3  PolicyException: allowed namespace, wrong namespace, expiresAt
#   Part 4  Legacy kyverno.io ClusterPolicy on 1.20 (create refused; an existing one not enforced)
#   Part 5  MutatingPolicy, autogen and ordering with validation
#   Part 6  GeneratingPolicy: generate, synchronize on and off
#   Part 7  DeletingPolicy: silent RBAC failure, then success with an aggregated ClusterRole
#   Part 8  Kyverno down: a generated native ValidatingAdmissionPolicy against a webhook-only policy
#   Part 9  Deleted webhook configurations: how fast Kyverno recreates them
#
# Needs: Docker, kind, kubectl, helm, internet (chart and images). About 12 minutes.
# KEEP=1 keeps the cluster `f3`; otherwise it is deleted at the end.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
CHART=3.10.0          # Kyverno 1.20.0
M=f3/manifests
K="kubectl --context kind-f3"
mkdir -p out
# A private Helm repository config: a stale entry in the user's own config (seen: a missing
# cilium index) makes `helm install --repo` fail before it even looks at the Kyverno repo.
export HELM_REPOSITORY_CONFIG="$PWD/out/f3-helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/out/f3-helm-cache"

banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
# expect_deny <label> <command...>: the command must fail with a Kyverno or VAP denial
expect_deny() {
  local l=$1; shift; local out
  if out=$("$@" 2>&1); then echo "$out"; fail "$l was admitted"; fi
  echo "$l: denied -> $(echo "$out" | grep -v '^Warning' | tail -1 | cut -c1-170)"
}
expect_allow() {
  local l=$1; shift; local out
  out=$("$@" 2>&1) || { echo "$out"; fail "$l was denied"; }
  echo "$l: admitted$(echo "$out" | grep '^Warning' | sed -n 1p | sed 's/^/ with /' | cut -c1-170)"
}
wait_for() { # wait_for <seconds> <command...>: poll once a second until the command succeeds
  local t=$1; shift; local i
  for i in $(seq 1 "$t"); do "$@" >/dev/null 2>&1 && return 0; sleep 1; done; return 1
}
secs_until() { # secs_until <limit> <command...>: print "N s" until the command succeeds, or "never (N s)"
  local lim=$1; shift; local t0; t0=$(date +%s)
  while ! "$@" >/dev/null 2>&1; do
    [ $(( $(date +%s) - t0 )) -ge "$lim" ] && { echo "never (waited $lim s)"; return 0; }; sleep 1
  done; echo "$(( $(date +%s) - t0 )) s"
}
reports() { $K -n "$1" get policyreports -o json | "$PY" f3/reports.py "${2:-}"; }
admission_replicas() {
  $K -n kyverno scale deploy/kyverno-admission-controller --replicas="$1" >/dev/null
  if [ "$1" = 0 ]; then
    $K -n kyverno wait --for=delete pod -l app.kubernetes.io/component=admission-controller --timeout=180s >/dev/null || true
  else
    $K -n kyverno rollout status deploy/kyverno-admission-controller --timeout=300s >/dev/null
    wait_for 120 $K get validatingwebhookconfigurations kyverno-resource-validating-webhook-cfg || fail "webhooks not back"
    sleep 5
  fi
}

banner "Setup: kind cluster f3, Kyverno chart $CHART"
kind get clusters | grep -qx f3 || kind create cluster --config f3/kind-config.yaml --wait 180s
if ! helm --kube-context kind-f3 -n kyverno status kyverno >/dev/null 2>&1; then
  for i in 1 2 3 4 5; do
    helm --kube-context kind-f3 install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version $CHART \
      -n kyverno --create-namespace \
      --set features.policyExceptions.enabled=true --set features.policyExceptions.namespace=kyverno \
      >out/f3-helm.log 2>&1 && break
    tail -2 out/f3-helm.log; [ $i = 5 ] && fail "helm install"; sleep 5
  done
fi
for d in admission-controller background-controller cleanup-controller reports-controller; do
  $K -n kyverno rollout status deploy/kyverno-$d --timeout=400s >/dev/null
done
$K -n kyverno get deploy kyverno-admission-controller -o jsonpath='admission controller image: {.spec.template.spec.containers[0].image}{"\n"}'
echo "webhook configurations before any policy: $($K get validatingwebhookconfigurations -o name | wc -l) validating, $($K get mutatingwebhookconfigurations -o name | wc -l) mutating"

banner "Part 1: Audit -> Warn -> Deny"
$K apply -f $M/old-web.yaml >/dev/null
$K -n team-a rollout status deploy/old-web --timeout=180s >/dev/null
$K apply -f $M/require-requests.yaml >/dev/null
wait_for 60 sh -c "$K get validatingpolicy require-requests -o jsonpath='{.status.conditionStatus.ready}' | grep -q true"
echo "background report for the pre-existing pod after $(secs_until 180 sh -c "$K -n team-a get policyreports -o json | $PY f3/reports.py require-requests | grep -q 'Pod .*old-web.* fail'"):"
reports team-a require-requests
expect_allow "Audit: new-web without requests" $K apply -f $M/new-web.yaml
$K -n team-a delete deploy new-web --wait=true >/dev/null
$K patch validatingpolicy require-requests --type=merge -p '{"spec":{"validationActions":["Warn"]}}' >/dev/null
wait_for 60 sh -c "$K apply --dry-run=server -f $M/new-web.yaml 2>&1 | grep -q '^Warning: Policy require-requests'" || fail "Warn never took effect"
expect_allow "Warn: new-web without requests" $K apply -f $M/new-web.yaml
$K -n team-a delete deploy new-web --wait=true >/dev/null
$K patch validatingpolicy require-requests --type=merge -p '{"spec":{"validationActions":["Deny"]}}' >/dev/null
wait_for 60 sh -c "! $K apply --dry-run=server -f $M/new-web.yaml" || fail "Deny never took effect"
expect_deny "Deny: new-web without requests" $K apply -f $M/new-web.yaml

banner "Part 2: Deny and a workload that already violates it"
expect_deny "update old-web's pod template" $K -n team-a patch deploy old-web --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"lab/restart":"1"}}}}}'
expect_allow "scale old-web to 2 (deployments/scale)" $K -n team-a scale deploy/old-web --replicas=2
sleep 15
echo "old-web after 15 s: replicas wanted 2, ready $($K -n team-a get deploy old-web -o jsonpath='{.status.readyReplicas}')"
$K -n team-a get events --field-selector reason=FailedCreate -o jsonpath='{.items[-1:].message}' | cut -c1-150; echo
$K -n team-a scale deploy/old-web --replicas=1 >/dev/null
$K -n team-a delete pod -l app=old-web --wait=true >/dev/null
sleep 20
n=$($K -n team-a get pods -l app=old-web --no-headers 2>/dev/null | wc -l)
echo "old-web pods 20 s after its only pod was deleted: $n"
[ "$n" = 0 ] || fail "old-web pod was replaced"

banner "Part 3: PolicyException"
sed 's/namespace: kyverno$/namespace: team-a/; s/name: old-web-requests$/name: old-web-requests-teamns/' \
  $M/exception-kyverno-ns.yaml > out/f3-exception-team-ns.yaml
echo "exception created in team-a (not the allowed namespace):"
$K apply -f out/f3-exception-team-ns.yaml 2>&1 | sed 's/^/  /'
sleep 5
expect_deny "update old-web, exception in team-a" $K -n team-a patch deploy old-web --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"lab/restart":"2"}}}}}'
$K delete -f out/f3-exception-team-ns.yaml >/dev/null
$K apply -f $M/exception-kyverno-ns.yaml >/dev/null
sleep 5
expect_allow "update old-web, exception in kyverno" $K -n team-a patch deploy old-web --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"lab/restart":"2"}}}}}'
$K -n team-a rollout status deploy/old-web --timeout=120s >/dev/null && echo "old-web has a running pod again"
EXC="$K -n kyverno patch policyexception.policies.kyverno.io old-web-requests --type=merge"
$EXC -p '{"spec":{"expiresAt":"2026-01-01T00:00:00Z"}}' >/dev/null; sleep 5
expect_deny "update old-web, exception expiresAt in the past" $K -n team-a patch deploy old-web --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"lab/restart":"3"}}}}}'
$EXC -p '{"spec":{"expiresAt":"2099-01-01T00:00:00Z"}}' >/dev/null; sleep 5
expect_allow "update old-web, expiresAt in the future" $K -n team-a patch deploy old-web --type=merge \
  -p '{"spec":{"template":{"metadata":{"annotations":{"lab/restart":"3"}}}}}'

banner "Part 4: legacy kyverno.io ClusterPolicy"
$K create namespace team-b >/dev/null
expect_deny "create a legacy ClusterPolicy" $K apply -f $M/legacy-clusterpolicy.yaml
echo "scale the admission controller to 0 (simulates objects that existed before an upgrade)"
admission_replicas 0
echo "  webhook configurations left: $($K get validatingwebhookconfigurations -o name | sed 's/.*\///' | tr '\n' ' ')"
$K apply -f $M/legacy-clusterpolicy.yaml 2>&1 | grep -v '^Warning' | sed 's/^/  /'
admission_replicas 1
wait_for 60 sh -c "$K get clusterpolicy legacy-require-team-label -o jsonpath='{.status.conditions[*].message}' | grep -q 'not enforced'" \
  || fail "legacy policy status"
echo "status: $($K get clusterpolicy legacy-require-team-label -o jsonpath='{.status.conditions[*].message}' | cut -c1-100)"
expect_allow "pod without the team label in team-b" $K -n team-b run nolabel --image=registry.k8s.io/pause:3.10 --restart=Never

banner "Part 5: MutatingPolicy"
$K apply -f $M/default-requests.yaml >/dev/null
wait_for 60 sh -c "$K get mutatingpolicy default-requests -o jsonpath='{.status.conditionStatus.ready}' | grep -q true"
echo "autogen targets: $($K get mutatingpolicy default-requests -o jsonpath='{.status.autogen.configs.defaults.targets[*].kind}')"
wait_for 60 sh -c "$K apply --dry-run=server -f $M/new-web.yaml" || fail "mutation never took effect"
expect_allow "Deny still on: new-web without requests" $K apply -f $M/new-web.yaml
echo "new-web template after admission: $($K -n team-a get deploy new-web -o jsonpath='{.spec.template.spec.containers[0].resources}')"

banner "Part 6: GeneratingPolicy"
$K apply -f $M/default-deny.yaml >/dev/null
wait_for 60 sh -c "$K get generatingpolicy default-deny -o jsonpath='{.status.conditionStatus.ready}' | grep -q true"
$K create namespace tenant-1 --dry-run=client -o yaml | $K label --local -f - tenant=true -o yaml | $K apply -f - >/dev/null
echo "NetworkPolicy in new namespace tenant-1 after $(secs_until 60 $K -n tenant-1 get networkpolicy default-deny)"
uid1=$($K -n tenant-1 get networkpolicy default-deny -o jsonpath='{.metadata.uid}')
$K -n tenant-1 delete networkpolicy default-deny >/dev/null
echo "synchronize on: deleted, back after $(secs_until 60 $K -n tenant-1 get networkpolicy default-deny) (new uid: $([ "$($K -n tenant-1 get networkpolicy default-deny -o jsonpath='{.metadata.uid}')" != "$uid1" ] && echo yes || echo no))"
$K -n tenant-1 patch networkpolicy default-deny --type=merge -p '{"spec":{"policyTypes":["Ingress"]}}' >/dev/null
echo "synchronize on: edited to Ingress only, reverted after $(secs_until 60 sh -c "$K -n tenant-1 get networkpolicy default-deny -o jsonpath='{.spec.policyTypes}' | grep -q Egress")"
$K patch generatingpolicy default-deny --type=merge -p '{"spec":{"evaluation":{"synchronize":{"enabled":false}}}}' >/dev/null
sleep 5
$K -n tenant-1 delete networkpolicy default-deny >/dev/null
r=$(secs_until 45 $K -n tenant-1 get networkpolicy default-deny); echo "synchronize off: deleted, back after $r"
case "$r" in never*) ;; *) fail "recreated with synchronize off" ;; esac
$K create namespace tenant-2 --dry-run=client -o yaml | $K label --local -f - tenant=true -o yaml | $K apply -f - >/dev/null
echo "synchronize off: new namespace tenant-2 gets one after $(secs_until 60 $K -n tenant-2 get networkpolicy default-deny)"
for v in "create networkpolicies" "create configmaps" "create secrets"; do
  echo "background controller can $v: $($K auth can-i $v -A --as=system:serviceaccount:kyverno:kyverno-background-controller || true)"
done

banner "Part 7: DeletingPolicy"
$K apply -f $M/delete-expired.yaml >/dev/null
$K -n team-b run expire --image=registry.k8s.io/pause:3.10 --restart=Never -l lab/expired=true >/dev/null
echo "cleanup controller can list pods: $($K auth can-i list pods -A --as=system:serviceaccount:kyverno:kyverno-cleanup-controller || true)"
r=$(secs_until 130 sh -c "! $K -n team-b get pod expire"); echo "without RBAC: expired pod gone after $r"
case "$r" in never*) ;; *) fail "deleted without RBAC" ;; esac
echo "policy status: $($K get deletingpolicy delete-expired -o jsonpath='{.status}')"
echo "cleanup controller log: $($K -n kyverno logs deploy/kyverno-cleanup-controller --since=3m 2>/dev/null | grep -o 'pods is forbidden[^,]*' | sed -n 1p | cut -c1-120)"
$K apply -f $M/cleanup-rbac.yaml >/dev/null
r=$(secs_until 130 sh -c "! $K -n team-b get pod expire"); echo "with the aggregated ClusterRole: expired pod gone after $r"
case "$r" in never*) fail "not deleted with RBAC" ;; esac
$K -n team-b get pod nolabel >/dev/null && echo "unlabelled pod nolabel still there"

banner "Part 8: Kyverno down, native ValidatingAdmissionPolicy vs webhook"
$K create namespace team-c >/dev/null
$K apply -f $M/no-latest-vap.yaml >/dev/null
wait_for 60 $K get validatingadmissionpolicybinding vpol-no-latest-binding || fail "no VAP generated"
echo "generated: $($K get validatingadmissionpolicies,validatingadmissionpolicybindings -o name | tr '\n' ' ')"
sleep 5
expect_deny "Kyverno up: :latest in team-c" $K -n team-c run t1 --image=registry.k8s.io/pause:latest --restart=Never
admission_replicas 0
expect_deny "Kyverno at 0 replicas: :latest in team-c (VAP)" $K -n team-c run t2 --image=registry.k8s.io/pause:latest --restart=Never
out=$($K -n team-a run t3 --image=registry.k8s.io/pause:3.10 --restart=Never -o jsonpath='{.spec.containers[0].resources}' 2>&1) \
  || fail "webhook-only policy denied while Kyverno was down"
echo "Kyverno at 0 replicas: pod without requests in team-a (webhook policies): admitted, resources=$out"
admission_replicas 1

banner "Part 9: deleted webhook configurations"
for w in validatingwebhookconfigurations/kyverno-resource-validating-webhook-cfg mutatingwebhookconfigurations/kyverno-resource-mutating-webhook-cfg; do
  $K delete "$w" >/dev/null
  echo "$w recreated after $(secs_until 120 $K get "$w")"
done

banner "F3 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name f3 >/dev/null 2>&1 && echo "cluster f3 deleted"; fi
