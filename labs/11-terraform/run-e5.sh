#!/usr/bin/env bash
# E5 lab: configuration drift under four models, on one kind cluster. The same ConfigMap (colour: blue) is managed by
#   Terraform 1.17.1 (hashicorp/kubernetes ~> 3.0)              plan/apply, state file
#   Ansible (ansible-core 2.22.1, kubernetes.core 6.6.0)         procedural, idempotent tasks
#   Pulumi 3.277.0 (Python, pulumi-kubernetes 4.35.0, local backend)  general-purpose language, state file
#   Crossplane 2.5.0 + provider-kubernetes v1.4.1                continuous reconciliation: three Objects at the
#                                                                provider's default poll (10 m), a 30 s poll
#                                                                annotation, and watch mode (--enable-watches)
# then someone sets colour: red on all of them, and the lab records what each tool reports and repairs, and when.
#
# Needs: Docker, kind, kubectl, helm, internet. Terraform, Ansible and Pulumi run in containers on kind's Docker network
# (e5/tools.Dockerfile builds the Ansible and Pulumi image). About 20 minutes, most of it waiting for Crossplane's
# default poll. KEEP=1 keeps cluster e5.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
mkdir -p out
export HELM_REPOSITORY_CONFIG="$PWD/out/e5-helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/out/e5-helm-cache"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
wp() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
K="kubectl --context kind-e5"
W=out/e5-$(date +%Y%m%d-%H%M%S); mkdir -p "$W/kube" "$W/tf" "$W/pulumi" "$W/pstate"
cp e5/tf/main.tf "$W/tf/"; cp e5/pulumi/Pulumi.yaml e5/pulumi/__main__.py "$W/pulumi/"

banner "Setup: cluster, Crossplane, tools image"
for i in 1 2 3; do kind get clusters | grep -qx e5 && break; kind create cluster --name e5 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx e5 || fail "could not create e5"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
kind get kubeconfig --internal --name e5 >"$W/kube/config"
[ -s out/crossplane-2.5.0.tgz ] || for i in 1 2 3 4 5; do curl -4 -sfL -o out/crossplane-2.5.0.tgz https://charts.crossplane.io/stable/crossplane-2.5.0.tgz && break; sleep 5; done
helm --kube-context kind-e5 -n crossplane-system status crossplane >/dev/null 2>&1 \
  || helm --kube-context kind-e5 install crossplane out/crossplane-2.5.0.tgz -n crossplane-system --create-namespace --wait --timeout 10m >out/e5-helm.log 2>&1 \
  || fail "crossplane install"
$K apply -f e5/crossplane.yaml >/dev/null
$K wait --for=condition=Healthy provider/provider-kubernetes --timeout=600s >/dev/null
for i in $(seq 1 60); do $K -n crossplane-system get deploy -o name | grep -q provider-kubernetes && break; sleep 2; done
$K -n crossplane-system rollout status "$($K -n crossplane-system get deploy -o name | grep provider-kubernetes)" --timeout=300s >/dev/null
docker build -q -t e5-tools:lab -f e5/tools.Dockerfile e5 >/dev/null
TF="docker run --rm --network kind -v $(wp "$PWD/$W/kube"):/kube -v $(wp "$PWD/$W/tf"):/work -w /work hashicorp/terraform:1.17.1"
AN="docker run --rm --network kind -v $(wp "$PWD/$W/kube"):/kube -v $(wp "$PWD/e5/ansible"):/play e5-tools:lab"
PU="docker run --rm --network kind -v $(wp "$PWD/$W/kube"):/kube -v $(wp "$PWD/$W/pulumi"):/proj -v $(wp "$PWD/$W/pstate"):/state -w /proj e5-tools:lab"
pu() { $PU sh -c "pulumi login file:///state >/dev/null && (pulumi stack select dev 2>/dev/null || pulumi stack init dev >/dev/null) && $*" 2>&1 | tr -d '\r'; }
echo "  Crossplane $(helm --kube-context kind-e5 -n crossplane-system list -o json | grep -o '"app_version":"[^"]*"' | cut -d'"' -f4), provider args $($K -n crossplane-system get "$($K -n crossplane-system get deploy -o name | grep provider-kubernetes)" -o jsonpath='{.spec.template.spec.containers[0].args}')"

banner "1. Create the same ConfigMap with each tool"
$K delete ns drift --ignore-not-found --wait=true >/dev/null 2>&1 || true
$K create ns drift >/dev/null
$TF init -input=false -no-color 2>&1 | tr -d '\r' | grep -E "Installed hashicorp" | sed 's/^/  terraform: /'
$TF apply -auto-approve -input=false -no-color 2>&1 | tr -d '\r' | grep -E "^Apply complete" | sed 's/^/  terraform: /'
$AN ansible-playbook /play/playbook.yaml 2>&1 | tr -d '\r' | grep -oE 'ok=[0-9]+ +changed=[0-9]+' | sed 's/^/  ansible: /'
pu "pulumi up --yes --non-interactive" | grep -E "created|Duration" | tr '\n' ' ' | sed 's/^/  pulumi: /'; echo
$K apply -f e5/crossplane-objects.yaml >/dev/null
for i in $(seq 1 60); do [ "$($K -n drift get cm --no-headers 2>/dev/null | grep -vc kube-root)" -ge 6 ] && break; sleep 2; done
echo "  ConfigMaps in drift: $($K -n drift get cm -o jsonpath='{range .items[*]}{.metadata.name}={.data.colour} {end}' | sed 's/kube-root-ca.crt= //')"

$K -n drift wait --for=condition=Synced objects.kubernetes.m.crossplane.io --all --timeout=300s >/dev/null
# let the provider's follow-up reconciles after creation pass: in two runs a change made shortly after creation was
# reverted within seconds by all three Objects, which measures the creation flow, not drift detection
echo "  waiting 150 s so that Crossplane's Objects are in their steady polling state"; sleep 150

banner "2. Someone changes colour to red on all six"
CMS="tf-cm ans-cm pu-cm xp-default xp-fast xp-watch"
col() { $K -n drift get cm "$1" -o jsonpath='{.data.colour}'; }
T0=$(date +%s)
for c in $CMS; do $K -n drift patch cm "$c" --type=merge -p '{"data":{"colour":"red"}}' >/dev/null; done
( while [ $(( $(date +%s) - T0 )) -le 780 ]; do echo "$(( $(date +%s) - T0 )) $(for c in $CMS; do printf '%s=%s ' "$c" "$(col "$c")"; done)"; sleep 5; done ) >"$W/watch.log" 2>&1 &
WATCH=$!
set +e
$TF plan -detailed-exitcode -input=false -no-color >"$W/tfplan.txt" 2>&1; TFX=$?
set -e
echo "  terraform plan: exit code $TFX; $(tr -d '\r' <"$W/tfplan.txt" | grep -E '"colour"' | sed 's/^ *//')"
AC=$($AN ansible-playbook /play/playbook.yaml --check --diff 2>&1 | tr -d '\r')
echo "  ansible --check --diff: $(echo "$AC" | grep -oE 'changed=[0-9]+'); diff: $(echo "$AC" | grep -E '^[-+] +"colour"' | tr -s ' ' | tr '\n' ' ')"
P1=$(pu "pulumi preview --non-interactive --diff")
echo "  pulumi preview: $(echo "$P1" | grep -E 'unchanged|to update' | tr -s ' ' | tr '\n' ' ')"
P2=$(pu "pulumi preview --refresh --non-interactive --diff")
echo "  pulumi preview --refresh: $(echo "$P2" | grep -E 'colour' | sed -n 1p | tr -s ' ')"
P3=$(pu "pulumi up --yes --non-interactive")
echo "  pulumi up (no --refresh): $(echo "$P3" | grep -E 'unchanged|updated' | tr -s ' ' | tr '\n' ' '); pu-cm is now $(col pu-cm)"
[ "$TFX" = 2 ] || fail "terraform plan did not report drift"
echo "$AC" | grep -q 'changed=1' || fail "ansible --check did not report drift"
echo "$P1" | grep -q 'unchanged' || fail "pulumi preview without refresh reported changes"
echo "$P2" | grep -q 'colour' || fail "pulumi preview --refresh did not show the drift"
[ "$(col pu-cm)" = red ] || fail "pulumi up without refresh repaired the drift"

banner "3. Who repairs it on their own? (watching for 13 minutes)"
wait "$WATCH" || true
first() { { grep -m1 "$1=blue" "$W/watch.log" || true; } | awk '{print $1}'; }
for c in $CMS; do f=$(first "$c"); echo "  $c: $( [ -n "$f" ] && echo "back to blue after $f s" || echo "still red after $(tail -1 "$W/watch.log" | awk '{print $1}') s")"; done
XW=$(first xp-watch); XF=$(first xp-fast); XD=$(first xp-default)
[ -n "$XW" ] && [ "$XW" -le 15 ] || fail "watch-mode Object did not revert within 15 s"
[ -n "$XF" ] && [ "$XF" -le 60 ] || fail "30 s poll Object did not revert within 60 s"
[ -n "$XD" ] && [ "$XD" -ge 30 ] && [ "$XD" -le 700 ] || fail "default-poll Object reverted after ${XD:-never} s; expected between 30 s and the 10 min poll plus jitter"
for c in tf-cm ans-cm pu-cm; do [ -z "$(first $c)" ] || fail "$c reverted on its own"; done

banner "4. Each non-reconciling tool repairs it when run"
$TF apply -auto-approve -input=false -no-color 2>&1 | tr -d '\r' | grep -E "^Apply complete" | sed 's/^/  terraform apply: /'
$AN ansible-playbook /play/playbook.yaml 2>&1 | tr -d '\r' | grep -oE 'ok=[0-9]+ +changed=[0-9]+' | sed 's/^/  ansible-playbook: /'
pu "pulumi up --refresh --yes --non-interactive" | grep -oE '[0-9]+ (updated|unchanged)' | sort -u | tr '\n' ' ' | sed 's/^/  pulumi up --refresh: /'; echo
echo "  colours now: $(for c in $CMS; do printf '%s=%s ' "$c" "$(col "$c")"; done)"
for c in $CMS; do [ "$(col "$c")" = blue ] || fail "$c not repaired"; done

banner "E5 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name e5 >/dev/null 2>&1 && { echo "cluster e5 deleted"; break; }; sleep 5; done
fi
