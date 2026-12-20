#!/usr/bin/env bash
# C21 lab: extending Kubernetes. A CRD with schema rules, a controller-runtime operator, conversion and admission
# webhooks, and what happens when the webhook is down or slow.
#
#   Part 1  CRD schema: unknown fields (strict, warn, ignore), defaults, bounds, CEL rules, a transition rule,
#           the status subresource and metadata.generation
#   Part 2  The website-controller (controller/main.go, controller-runtime v0.25.3): owned objects, status,
#           drift repair, leader election and failover, a finalizer with the controller stopped, metrics
#   Part 3  Two CRD versions: conversion strategy None, then a conversion webhook
#   Part 4  A validating webhook: deny, then down (failurePolicy Fail and Ignore), then slow (timeoutSeconds)
#
# Needs: Docker, kind, kubectl, openssl, internet (images, Go modules). About 10 minutes. KEEP=1 keeps cluster c21.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
mkdir -p out
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
ms() { date +%s%3N; }
K="kubectl --context kind-c21"
doc() { awk -v k="$1" 'BEGIN{RS="---\n"} $0 ~ "\nkind: "k"\n" || $0 ~ "^kind: "k"\n" {printf "%s---\n", $0}' "$2"; }
# try <cmd...>: run, print "ok" or the first error line (the API server's message)
try() { local o; if o=$("$@" 2>&1); then echo "ok"; else echo "$o" | grep -m1 -oE '(error|Error|admission webhook|The [A-Za-z]+ ").*' | cut -c1-300; fi; }
# tryapply <yaml>: kubectl apply from a pipe (a Windows kubectl cannot open bash's <(...) paths)
tryapply() { local o; if o=$(printf '%s
' "$1" | $K apply -f - 2>&1); then echo "ok"; else echo "$o" | grep -m1 -oE '(error|Error|admission webhook|The [A-Za-z]+ ").*' | cut -c1-300; fi; }

for i in 1 2 3; do kind get clusters | grep -qx c21 && break; kind create cluster --name c21 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx c21 || fail "could not create c21"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
# a kept cluster (KEEP=1): start from a clean slate. The webhook must be up first: deleting Widgets needs their
# conversion webhook (an earlier failed run once left it scaled to 0 and namespace deletion hung).
# The controller must be running too, to remove its finalizers; then it goes, so Part 1 sees no controller.
if $K -n hooks get deploy webhook >/dev/null 2>&1; then $K -n hooks scale deploy webhook --replicas 1 >/dev/null; $K -n hooks rollout status deploy/webhook --timeout=300s >/dev/null; fi
if $K -n website-system get deploy website-controller >/dev/null 2>&1; then $K -n website-system scale deploy website-controller --replicas 1 >/dev/null; $K -n website-system rollout status deploy/website-controller --timeout=300s >/dev/null; fi
$K delete validatingwebhookconfiguration c21-configmaps --ignore-not-found >/dev/null
$K delete ns schema web conv cmtest --ignore-not-found --wait=true --timeout=300s >/dev/null 2>&1 || fail "cleanup of a kept cluster"
$K -n website-system delete deploy website-controller --ignore-not-found --wait=true >/dev/null
$K delete crd widgets.handbook.example.com --ignore-not-found >/dev/null   # a patched-in webhook would block re-applying strategy None

banner "Part 1: CRD schema"
$K apply -f crd-website.yaml >/dev/null
$K wait --for=condition=Established crd/websites.handbook.example.com --timeout=60s >/dev/null
$K create ns schema >/dev/null
ws() { printf 'apiVersion: handbook.example.com/v1\nkind: Website\nmetadata: {name: %s, namespace: schema}\nspec: %s\n' "$1" "$2"; }
s1=$(tryapply "$(ws colour '{replicas: 1, colour: blue}')")
s2=$(ws colour2 '{replicas: 1, colour: blue}' | $K apply --validate=warn -f - 2>&1 | grep -oE 'Warning: .*' | cut -c1-160 || true)
$K delete website colour --ignore-not-found -n schema >/dev/null
ws colour3 '{replicas: 1, colour: blue}' | $K apply --validate=false -f - >/dev/null
echo "  unknown field spec.colour, kubectl default (strict): $s1"
echo "  --validate=warn: '$s2'; stored spec: $($K -n schema get website colour2 -o jsonpath='{.spec}')"
echo "  --validate=false: stored spec: $($K -n schema get website colour3 -o jsonpath='{.spec}')"
$K -n schema get website colour3 -o jsonpath='{.spec}' | grep -q colour && fail "unknown field was stored"
ws plain '{}' | $K apply -f - >/dev/null
echo "  created with spec {}: stored spec $($K -n schema get website plain -o jsonpath='{.spec}')"
[ "$($K -n schema get website plain -o jsonpath='{.spec.replicas}/{.spec.tier}')" = "1/dev" ] || fail "defaults not applied"
b1=$(tryapply "$(ws big '{replicas: 20, tier: prod}')")
b2=$(tryapply "$(ws devbig '{replicas: 5, tier: dev}')")
b3=$(tryapply "$(ws prodbig '{replicas: 5, tier: prod}')")
b4=$(try $K -n schema patch website plain --type=merge -p '{"spec":{"tier":"prod"}}')
echo "  replicas 20 (maximum 10): $b1"
echo "  dev with replicas 5 (CEL rule): $b2"
echo "  prod with replicas 5: $b3"
echo "  change tier dev -> prod (transition rule): $b4"
[ "$b3" = ok ] || fail "valid prod website refused"
for x in "$b1" "$b2" "$b4"; do [ "$x" != ok ] || fail "an invalid website was accepted"; done
g0=$($K -n schema get website plain -o jsonpath='{.metadata.generation}')
$K -n schema patch website plain --type=merge -p '{"spec":{"replicas":2}}' >/dev/null
g1=$($K -n schema get website plain -o jsonpath='{.metadata.generation}')
$K -n schema patch website plain --subresource=status --type=merge -p '{"status":{"readyReplicas":2}}' >/dev/null
g2=$($K -n schema get website plain -o jsonpath='{.metadata.generation}')
$K -n schema patch website plain --type=merge -p '{"status":{"readyReplicas":9}}' >/dev/null
r9=$($K -n schema get website plain -o jsonpath='{.status.readyReplicas}')
echo "  generation: created $g0, after a spec change $g1, after a status write $g2"
echo "  status written through the main resource (readyReplicas 9): stored readyReplicas $r9"
[ "$g1" -gt "$g0" ] && [ "$g2" = "$g1" ] && [ "$r9" = 2 ] || fail "generation or status subresource behaviour"
echo "  kubectl get websites:"; $K -n schema get websites | sed 's/^/    /'
# validation ratcheting: tighten the schema under an existing object (prodbig has replicas 5)
$K patch crd websites.handbook.example.com --type=json -p '[{"op":"replace","path":"/spec/versions/0/schema/openAPIV3Schema/properties/spec/properties/replicas/maximum","value":4}]' >/dev/null; sleep 3
r1=$(try $K -n schema patch website prodbig --type=merge -p '{"spec":{"image":"fortio/fortio:1.69.5","tier":"prod","replicas":5},"metadata":{"labels":{"touched":"yes"}}}')
r2=$(try $K -n schema patch website prodbig --type=merge -p '{"spec":{"replicas":6}}')
r3=$(tryapply "$(ws prodnew '{replicas: 5, tier: prod}')")
echo "  maximum lowered 10 -> 4; existing prodbig (replicas 5): update leaving replicas unchanged: $r1"
echo "    change replicas 5 -> 6: $r2"
echo "    new website with replicas 5: $r3"
[ "$r1" = ok ] && [ "$r2" != ok ] && [ "$r3" != ok ] || fail "validation ratcheting results"
$K apply -f crd-website.yaml >/dev/null
$K delete ns schema --wait=true >/dev/null   # before the controller exists, so no finalizers are added here

banner "Part 2: the website-controller"
docker build --load -q -t website-controller:c21 controller >/dev/null
kind load docker-image website-controller:c21 --name c21 >/dev/null
echo "  image: $(docker image inspect website-controller:c21 --format '{{.Size}}' | awk '{printf "%.1f MB", $1/1e6}'), controller-runtime $(grep 'sigs.k8s.io/controller-runtime ' controller/go.mod | awk '{print $2}')"
$K apply -f controller.yaml >/dev/null
$K -n website-system rollout status deploy/website-controller --timeout=300s >/dev/null
$K create ns web >/dev/null
t0=$(ms)
printf 'apiVersion: handbook.example.com/v1\nkind: Website\nmetadata: {name: shop, namespace: web}\nspec: {replicas: 2}\n' | $K apply -f - >/dev/null
$K -n web wait --for=condition=Ready website/shop --timeout=300s >/dev/null
echo "  Website shop (replicas 2) Ready after $(( ($(ms) - t0) / 1000 )) s: $($K -n web get website shop --no-headers)"
echo "  owned: $($K -n web get deploy,svc -o jsonpath='{range .items[*]}{.kind}/{.metadata.name} owner={.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name} controller={.metadata.ownerReferences[0].controller}  {end}')"
echo "  registry entry: $($K -n registry get cm web-shop -o jsonpath='{.data.url}'), finalizers: $($K -n web get website shop -o jsonpath='{.metadata.finalizers}')"
holder() { $K -n website-system get lease website-controller.handbook.example.com -o jsonpath='{.spec.holderIdentity}' | cut -d_ -f1; }
LEADER=$(holder)
for p in $($K -n website-system get pod -l app=website-controller -o name); do
  echo "  $p: reconcile log lines $($K -n website-system logs "$p" | grep -c '"msg":"reconcile"' || true)$( [ "${p#pod/}" = "$LEADER" ] && echo ' (lease holder)')"
done
other=$($K -n website-system get pod -l app=website-controller -o name | grep -v "$LEADER" | sed -n 1p)
[ "$($K -n website-system logs "$other" | grep -c '"msg":"reconcile"' || true)" = 0 ] || fail "the standby replica reconciled"

uid1=$($K -n web get deploy shop -o jsonpath='{.metadata.uid}'); t0=$(ms)
$K -n web delete deploy shop --wait=false >/dev/null
until u=$($K -n web get deploy shop -o jsonpath='{.metadata.uid}' 2>/dev/null) && [ -n "$u" ] && [ "$u" != "$uid1" ]; do sleep 0.2; done
echo "  drift: Deployment deleted, recreated by the controller after $(( $(ms) - t0 )) ms"
t0=$(ms); $K -n web scale deploy shop --replicas 5 >/dev/null
until [ "$($K -n web get deploy shop -o jsonpath='{.spec.replicas}')" = 2 ]; do sleep 0.2; done
echo "  drift: Deployment scaled to 5 by hand, back to 2 after $(( $(ms) - t0 )) ms"
$K -n web patch website shop --type=merge -p '{"spec":{"replicas":3}}' >/dev/null
for i in $(seq 1 120); do [ "$($K -n web get website shop -o jsonpath='{.status.readyReplicas}/{.status.observedGeneration}/{.metadata.generation}')" = "3/2/2" ] && break; sleep 1; done
echo "  spec.replicas 2 -> 3: readyReplicas/observedGeneration/generation = $($K -n web get website shop -o jsonpath='{.status.readyReplicas}/{.status.observedGeneration}/{.metadata.generation}')"
METRICS=$($K get --raw "/api/v1/namespaces/website-system/pods/$LEADER:8080/proxy/metrics")
echo "  leader metrics: $(echo "$METRICS" | grep '^controller_runtime_reconcile_total{' | sed -E 's/.*result="([a-z_]+)".* ([0-9]+)$/\1=\2/' | tr '\n' ' ')"
ERRS=$($K -n website-system logs "$LEADER" | { grep '"msg":"Reconciler error"' || true; })
echo "  reconcile errors in the leader's log: $(printf '%s' "$ERRS" | grep -c . || true) in all, $(printf '%s' "$ERRS" | grep -c 'the object has been modified' || true) of them 409 Conflict (\"the object has been modified\"); each is retried"

t0=$(ms); $K -n website-system delete pod "$LEADER" --wait=false >/dev/null
until h=$(holder) && [ -n "$h" ] && [ "$h" != "$LEADER" ]; do sleep 0.2; done
echo "  leader $LEADER deleted; lease taken by $h after $(( ($(ms) - t0) / 1000 )) s (lease duration $($K -n website-system get lease website-controller.handbook.example.com -o jsonpath='{.spec.leaseDurationSeconds}') s)"
$K -n website-system rollout status deploy/website-controller --timeout=300s >/dev/null

$K -n website-system scale deploy website-controller --replicas 0 >/dev/null
$K -n website-system wait --for=delete pod -l app=website-controller --timeout=120s >/dev/null 2>&1 || true
$K -n web delete website shop --wait=false >/dev/null; sleep 5
echo "  controller stopped, Website deleted: deletionTimestamp=$($K -n web get website shop -o jsonpath='{.metadata.deletionTimestamp}'), finalizers=$($K -n web get website shop -o jsonpath='{.metadata.finalizers}'), registry entry $($K -n registry get cm web-shop -o name 2>/dev/null || echo gone), deployment $($K -n web get deploy shop -o name 2>/dev/null || echo gone)"
$K -n web get website shop >/dev/null 2>&1 || fail "Website vanished without its finalizer running"
t0=$(ms); $K -n website-system scale deploy website-controller --replicas 1 >/dev/null
until ! $K -n web get website shop >/dev/null 2>&1; do sleep 0.5; done
echo "  controller started: Website gone after $(( ($(ms) - t0) / 1000 )) s; registry entry $($K -n registry get cm web-shop -o name 2>/dev/null || echo gone)"
for i in $(seq 1 60); do $K -n web get deploy shop >/dev/null 2>&1 || break; sleep 1; done
echo "  owned Deployment and Service after garbage collection: $($K -n web get deploy,svc -o name 2>/dev/null | tr '\n' ' ')(none means collected)"
$K -n registry get cm web-shop >/dev/null 2>&1 && fail "finalizer did not clean the registry entry"
$K -n web get deploy shop >/dev/null 2>&1 && fail "owned Deployment not garbage collected"

banner "Part 3: CRD versions and conversion"
$K create ns hooks --dry-run=client -o yaml | $K apply -f - >/dev/null
openssl req -x509 -newkey rsa:2048 -nodes -keyout out/ca.key -out out/ca.crt -days 2 -subj "/CN=c21-webhook-ca" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes -keyout out/tls.key -out out/tls.csr -subj "/CN=webhook.hooks.svc" >/dev/null 2>&1
printf 'subjectAltName=DNS:webhook.hooks.svc\n' >out/san.ext
openssl x509 -req -in out/tls.csr -CA out/ca.crt -CAkey out/ca.key -CAcreateserial -out out/tls.crt -days 2 -extfile out/san.ext >/dev/null 2>&1
CA=$(base64 -w0 out/ca.crt)
$K -n hooks create secret tls webhook-tls --cert=out/tls.crt --key=out/tls.key --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n hooks create configmap webhook-app --from-file=server.py=webhook/server.py --dry-run=client -o yaml | $K apply -f - >/dev/null
{ doc Deployment webhook.yaml; doc Service webhook.yaml; } | $K apply -f - >/dev/null
$K -n hooks rollout restart deploy/webhook >/dev/null; $K -n hooks rollout status deploy/webhook --timeout=300s >/dev/null
$K apply -f crd-widget.yaml >/dev/null
$K wait --for=condition=Established crd/widgets.handbook.example.com --timeout=60s >/dev/null
$K create ns conv >/dev/null
printf 'apiVersion: handbook.example.com/v1\nkind: Widget\nmetadata: {name: w1, namespace: conv}\nspec: {count: 5}\n' | $K apply -f - >/dev/null
printf 'apiVersion: handbook.example.com/v2\nkind: Widget\nmetadata: {name: w2, namespace: conv}\nspec: {size: 7}\n' | $K apply -f - >/dev/null
v() { $K -n conv get "widgets.$1.handbook.example.com" "$2" -o jsonpath='{.spec}'; echo; }
echo "  strategy None:    w1 (created as v1 count 5): as v1 $(v v1 w1)  as v2 $(v v2 w1)"
echo "                    w2 (created as v2 size 7):  as v1 $(v v1 w2)  as v2 $(v v2 w2)"
n1=$(v v2 w1); n2=$(v v2 w2)
$K patch crd widgets.handbook.example.com --type=merge -p "{\"spec\":{\"conversion\":{\"strategy\":\"Webhook\",\"webhook\":{\"conversionReviewVersions\":[\"v1\"],\"clientConfig\":{\"caBundle\":\"$CA\",\"service\":{\"name\":\"webhook\",\"namespace\":\"hooks\",\"path\":\"/convert\",\"port\":443}}}}}}" >/dev/null
for i in $(seq 1 30); do case "$(v v2 w1)" in *size*) break ;; esac; sleep 1; done
printf 'apiVersion: handbook.example.com/v2\nkind: Widget\nmetadata: {name: w3, namespace: conv}\nspec: {size: 9}\n' | $K apply -f - >/dev/null
echo "  strategy Webhook: w1 as v2 $(v v2 w1)  w2 as v2 $(v v2 w2)"
echo "                    w3 (created as v2 size 9 with the webhook): as v1 $(v v1 w3)  as v2 $(v v2 w3)"
case "$n1" in *size*) fail "None strategy converted a field" ;; esac
case "$(v v2 w1)|$(v v1 w3)" in *'"size":5'*'|'*'"count":9'*) ;; *) fail "webhook conversion results" ;; esac

banner "Part 4: a validating webhook, healthy, down and slow"
vwc() { doc ValidatingWebhookConfiguration webhook.yaml | sed "s#CABUNDLE#$CA#; s#FAILURE#$1#; s#TIMEOUT#$2#; s#PATH#$3#" | $K apply -f - >/dev/null; sleep 3; }
$K create ns cmtest >/dev/null; $K label ns cmtest c21-webhook=on >/dev/null
cm() { local t0 r; t0=$(ms); r=$(try $K -n "$1" create configmap "c$t0$RANDOM"); echo "$r ($(( $(ms) - t0 )) ms)"; }
mk() { printf 'apiVersion: v1
kind: ConfigMap
metadata: {name: %s, namespace: cmtest, labels: {forbidden: "yes"}}
' "$1"; }
vwc Fail 2 /validate
for i in $(seq 1 20); do cm cmtest | grep -q '^ok' && break; sleep 1; done
d1=$(t0=$(ms); r=$(tryapply "$(mk deny1)"); echo "$r ($(( $(ms) - t0 )) ms)")
echo "  healthy, Fail:     plain ConfigMap $(cm cmtest)"
echo "                     labelled forbidden=yes: $d1"
$K -n hooks scale deploy webhook --replicas 0 >/dev/null; $K -n hooks wait --for=delete pod -l app=webhook --timeout=120s >/dev/null 2>&1 || true; sleep 3
f1=$(cm cmtest); f2=$(cm default)
rd1=$(try $K -n conv get widgets.v1.handbook.example.com w1); rd2=$(try $K -n conv get widgets.v2.handbook.example.com w1)
rd3=$(try $K -n conv get widgets.v1.handbook.example.com)
echo "  down, Fail:        cmtest $f1"
echo "                     default namespace (not selected) $f2"
echo "  conversion webhook down too: get widget w1 as v1 (storage version): $rd1"
echo "                               as v2: $rd2"
echo "                               list as v1: $rd3"
# the counter has no series until the first fail-open, so an empty grep is expected here
failopen() { $K get --raw /metrics | { grep '^apiserver_admission_webhook_fail_open_count' || true; } | awk '{s+=$2} END{print s+0}'; }
before=$(failopen)
vwc Ignore 2 /validate
i1=$(cm cmtest)
after=$(failopen)
echo "  down, Ignore:      cmtest $i1; apiserver_admission_webhook_fail_open_count $before -> $after"
$K -n hooks scale deploy webhook --replicas 1 >/dev/null; $K -n hooks rollout status deploy/webhook --timeout=300s >/dev/null
vwc Fail 2 /slow
for i in $(seq 1 20); do $K -n hooks get endpointslices -l kubernetes.io/service-name=webhook -o jsonpath='{.items[*].endpoints[*].conditions.ready}' | grep -q true && break; sleep 1; done
sl1=$(cm cmtest)
vwc Ignore 2 /slow
sl2=$(cm cmtest)
vwc Fail 10 /slow
sl3=$(cm cmtest)
echo "  slow (5 s), Fail, timeout 2 s:    $sl1"
echo "  slow (5 s), Ignore, timeout 2 s:  $sl2"
echo "  slow (5 s), Fail, timeout 10 s:   $sl3"
case "$d1" in ok*) fail "forbidden label allowed" ;; esac
case "$f1" in ok*) fail "Fail policy allowed while the webhook was down" ;; esac
case "$f2|$i1|$sl2|$sl3" in "ok ("*"|ok ("*"|ok ("*"|ok ("*) ;; *) fail "requests that should pass were refused" ;; esac
case "$sl1" in ok*) fail "slow webhook passed under Fail with a 2 s timeout" ;; esac
[ "$after" -gt "$before" ] || fail "fail-open counter did not move"
echo "  apiserver_admission_webhook_rejection_count:"
$K get --raw /metrics | { grep '^apiserver_admission_webhook_rejection_count{.*c21' || true; } | sed -E 's/.*error_type="([a-z_]+)".*rejection_code="([0-9]+)".* ([0-9]+)$/    error_type=\1 code=\2: \3/'
$K delete validatingwebhookconfiguration c21-configmaps >/dev/null

banner "C21 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name c21 >/dev/null 2>&1 && { echo "cluster c21 deleted"; break; }; sleep 5; done
fi
