#!/usr/bin/env bash
# C19 lab: RBAC, ServiceAccounts and tokens. On a two-node kind cluster: what a ServiceAccount can do by
# default; RBAC rules evaluated by hand and checked with `kubectl auth can-i` and real requests; aggregated
# ClusterRoles; the privilege-escalation paths (escalate, bind, creating pods, minting tokens,
# impersonation, wildcards), each refused and then allowed by one extra rule; projected ServiceAccount
# tokens decoded and invalidated with their pod; TokenRequest audiences and durations; legacy Secret
# tokens; and what a workload-identity webhook would mount (a token for an external audience, verified
# against the API server's OIDC discovery document).
# Needs Docker, kind and kubectl. Requests "as" a ServiceAccount use only its token (an empty kubeconfig),
# because kubectl prefers the admin client certificate otherwise. Deletes the cluster at the end
# (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c19; CTX=kind-c19; NS=team-a; BB=busybox:1.37
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
K() { kubectl --context $CTX "$@"; }
k() { kubectl --context $CTX -n $NS "$@"; }
printf 'apiVersion: v1\nkind: Config\n' > out/empty.kubeconfig
# T TOKEN args...: kubectl with nothing but this bearer token.
T() { local t=$1; shift; kubectl --kubeconfig out/empty.kubeconfig --server "$SRV" --insecure-skip-tls-verify --token "$t" "$@"; }
tok() { k create token "$1" --duration 30m; }
# Decode a JWT's payload (base64url, unpadded).
jwt() { local p; p=$(echo "$1" | cut -d. -f2 | tr '_-' '/+'); while [ $(( ${#p} % 4 )) -ne 0 ]; do p="$p="; done; echo "$p" | base64 -d 2>/dev/null; }
claim() { jwt "$1" | grep -o "\"$2\":[^,}]*" | head -1 | cut -d: -f2- | tr -d '"'; }
# Result of a real request: "allowed" or the API server's error, trimmed.
try() { local out; out=$("$@" 2>&1) && echo "allowed" || echo "$out" | grep -o 'Error from server.*\|error: .*' | head -1 | sed 's/(groups=\[[^]]*\]) //' | cut -c1-320; }
# retry_allowed CMD...: repeat a try (RBAC changes take a moment to reach the authorizer) until allowed or 30 s.
retry_allowed() { local out s; s=$(date +%s); out=$(try "$@"); until [ "$out" = allowed ] || [ $(( $(date +%s) - s )) -ge 30 ]; do sleep 1; out=$(try "$@"); done; echo "$out"; }
# (No pipe into grep -q here: with pipefail, grep exiting early makes kubectl die of SIGPIPE and the test fail.)
unauth() { local o; o=$(T "$1" auth whoami 2>&1); [[ "$o" == *Unauthorized* ]]; }
# until_unauth TOKEN: seconds until the API server answers Unauthorized for TOKEN (max 120).
until_unauth() { local s; s=$(date +%s); until unauth "$1" || [ $(( $(date +%s) - s )) -ge 120 ]; do sleep 1; done; echo $(( $(date +%s) - s )); }
role() { # role NAME 'verbs' 'resources' [group] [resourceNames]
  k create role "$1" --verb="$2" --resource="$3" ${5:+--resource-name=$5} --dry-run=client -o yaml | k apply -f - >/dev/null; }
grant() { k create rolebinding "$1-$2" --role="$2" --serviceaccount=$NS:$1 --dry-run=client -o yaml | k apply -f - >/dev/null; }

section "0. Cluster and what a new ServiceAccount can do"
kind get clusters 2>/dev/null | grep -qx $CLUSTER || kind create cluster --config c19-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
SRV=$(kubectl config view -o jsonpath="{.clusters[?(@.name==\"$CTX\")].cluster.server}")
K delete ns $NS --wait=true --timeout=120s >/dev/null 2>&1; K create ns $NS >/dev/null
K delete clusterrole c19-agg c19-agg-piece c19-widgets-view c19-impersonate-powerful --ignore-not-found >/dev/null
K apply -f - >/dev/null <<'EOF'
apiVersion: apiextensions.k8s.io/v1
kind: CustomResourceDefinition
metadata: {name: widgets.example.com}
spec:
  group: example.com
  names: {kind: Widget, plural: widgets}
  scope: Namespaced
  versions: [{name: v1, served: true, storage: true, schema: {openAPIV3Schema: {type: object, x-kubernetes-preserve-unknown-fields: true}}}]
EOF
K wait --for=condition=Established crd/widgets.example.com --timeout=60s >/dev/null
for s in app reader roler creator minter imp wild powerful; do k create sa $s >/dev/null; done
k create secret generic db-password --from-literal=password=s3cr3t >/dev/null
k create rolebinding powerful-admin --clusterrole=admin --serviceaccount=$NS:powerful >/dev/null
APP=$(tok app); sleep 5
{
echo "  Kubernetes $(K version -o json | tr -d ' \n' | grep -o '"serverVersion":{[^}]*' | grep -o '"gitVersion":"[^"]*' | sed 's/.*"//'); API server: $(docker exec c19-control-plane grep -oE -- '--(authorization-mode|service-account-issuer)=[^ ]*' /etc/kubernetes/manifests/kube-apiserver.yaml | tr '\n' ' ')"
echo "  Secrets in $NS 5 s after creating 8 ServiceAccounts: $(k get secrets -o jsonpath='{range .items[*]}{.metadata.name}({.type}) {end}'); ServiceAccounts listing secrets: $(k get sa -o jsonpath='{range .items[*]}{.secrets}{end}' | grep -c name)"
echo "  default ClusterRoleBindings for broad groups:"
K get clusterrolebindings -o custom-columns=BINDING:.metadata.name,ROLE:.roleRef.name,GROUPS:.subjects[*].name --no-headers | grep -E 'system:(authenticated|unauthenticated|serviceaccounts)( |,|$)' | sed 's/^/    /'
echo "  kubectl --token with the admin kubeconfig (it holds a client certificate): $(K --token="$APP" auth whoami 2>&1 | grep -o 'kubernetes-admin\|system:serviceaccount:[^ ]*' | head -1)"
echo "  a new ServiceAccount (app): list pods $(T "$APP" auth can-i list pods -n $NS), get secrets $(T "$APP" auth can-i get secrets -n $NS), list namespaces $(T "$APP" auth can-i list namespaces); rules it does have:"
T "$APP" auth can-i --list -n $NS | sed 's/^/    /'
} | tee "$WORK/s0.txt"
grep -q 'Secrets in team-a 5 s after creating 8 ServiceAccounts: db-password(Opaque) ; ServiceAccounts listing secrets: 0' "$WORK/s0.txt" && grep -q 'admin kubeconfig (it holds a client certificate): kubernetes-admin' "$WORK/s0.txt" \
  && grep -q 'list pods no, get secrets no, list namespaces no' "$WORK/s0.txt" && grep -q 'selfsubjectaccessreviews.authorization.k8s.io .*\[create\]' "$WORK/s0.txt" \
  && ok "ServiceAccounts got no token Secrets, and a new one could do nothing but discovery and self-reviews" \
  || bad "defaults"

section "1. RBAC by hand, can-i, and the real request"
role pod-reader get,list,watch pods; grant reader pod-reader
RD=$(tok reader)
{
echo "  Role pod-reader: $(k get role pod-reader -o jsonpath='{.rules}'), bound to ServiceAccount reader"
echo "  by hand: list pods -> allowed (verb list, resource pods, core group, namespace team-a); list pods in default -> no binding there; get secrets -> no rule"
echo "  can-i: list pods $(T "$RD" auth can-i list pods -n $NS), list pods in default $(T "$RD" auth can-i list pods -n default), get secrets $(T "$RD" auth can-i get secrets -n $NS), delete pods $(T "$RD" auth can-i delete pods -n $NS)"
echo "  as the admin with --as: list pods $(K auth can-i list pods -n $NS --as=system:serviceaccount:$NS:reader)"
echo "  real requests: list pods $(try T "$RD" get pods -n $NS); get secrets: $(try T "$RD" get secret db-password -n $NS)"
} | tee "$WORK/s1.txt"
grep -q 'can-i: list pods yes, list pods in default no, get secrets no, delete pods no' "$WORK/s1.txt" && grep -q 'with --as: list pods yes' "$WORK/s1.txt" \
  && grep -q 'real requests: list pods allowed; get secrets: Error from server (Forbidden): secrets "db-password" is forbidden: User "system:serviceaccount:team-a:reader" cannot get resource "secrets" in API group "" in the namespace "team-a"' "$WORK/s1.txt" \
  && ok "the hand evaluation, can-i and the real requests agreed; the 403 names the user, verb, resource, group and namespace" \
  || bad "evaluation"

section "2. Aggregated ClusterRoles"
K apply -f - >/dev/null <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: c19-agg}
aggregationRule:
  clusterRoleSelectors: [{matchLabels: {example.com/aggregate-to-c19-agg: "true"}}]
rules: []
EOF
sleep 2; R0=$(K get clusterrole c19-agg -o jsonpath='{.rules}')
K apply -f - >/dev/null <<'EOF'
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: c19-agg-piece, labels: {example.com/aggregate-to-c19-agg: "true"}}
rules: [{apiGroups: [""], resources: [configmaps], verbs: [get, list]}]
---
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata: {name: c19-widgets-view, labels: {rbac.authorization.k8s.io/aggregate-to-view: "true"}}
rules: [{apiGroups: [example.com], resources: [widgets], verbs: [get, list, watch]}]
EOF
agg() { [ -n "$(K get clusterrole c19-agg -o jsonpath='{.rules[0].resources}')" ]; }
viewagg() { K get clusterrole view -o jsonpath='{.rules}' | grep -q '"widgets"'; }
s=$(date +%s); until { agg && viewagg; } || [ $(( $(date +%s) - s )) -ge 30 ]; do sleep 1; done
k create rolebinding viewer-view --clusterrole=view --user=viewer@example.com >/dev/null
{
echo "  c19-agg before any labelled role: rules '$R0'; after: $(K get clusterrole c19-agg -o jsonpath='{.rules}')"
echo "  view aggregates: $(K get clusterrole view -o jsonpath='{.aggregationRule.clusterRoleSelectors}'); widgets.example.com now in view: $(K get clusterrole view -o jsonpath='{.rules}' | grep -o '"widgets"')"
echo "  user viewer@example.com bound to view in $NS: list widgets.example.com $(K auth can-i list widgets.example.com -n $NS --as=viewer@example.com), get secrets $(K auth can-i get secrets -n $NS --as=viewer@example.com), list configmaps $(K auth can-i list configmaps -n $NS --as=viewer@example.com)"
} | tee "$WORK/s2.txt"
grep -qE "before any labelled role: rules '(\[\]|null|)'; after: .*configmaps" "$WORK/s2.txt" && grep -q 'widgets.example.com now in view: "widgets"' "$WORK/s2.txt" \
  && grep -q 'list widgets.example.com yes, get secrets no, list configmaps yes' "$WORK/s2.txt" \
  && ok "the aggregation controller copied the rules of every ClusterRole matching the selector into the aggregate (an empty rules list became configmaps); a role labelled aggregate-to-view extended the built-in view role, which still excludes secrets" \
  || bad "aggregation"

section "3. Escalation paths, each refused and then allowed by one rule"
# escalate: create a Role with permissions the creator does not hold.
role manage-roles create,get roles; grant roler manage-roles; RO=$(tok roler)
mkrole() { T "$RO" -n $NS create role secret-reader --verb=get --resource=secrets; }
E1=$(try mkrole); k create role roler-escalate --verb=escalate --resource=roles --dry-run=client -o yaml | k apply -f - >/dev/null; grant roler roler-escalate; E2=$(retry_allowed mkrole)
# bind: bind a role whose permissions the binder does not hold.
role manage-bindings create,get rolebindings; grant roler manage-bindings
mkbind() { T "$RO" -n $NS create rolebinding roler-admin --clusterrole=admin --serviceaccount=$NS:roler; }
B1=$(try mkbind); k create role roler-bind --verb=bind --resource=clusterroles.rbac.authorization.k8s.io --resource-name=admin --dry-run=client -o yaml | k apply -f - >/dev/null; grant roler roler-bind; B2=$(retry_allowed mkbind)
s=$(date +%s); B3=$(T "$RO" auth can-i get secrets -n $NS); until [ "$B3" = yes ] || [ $(( $(date +%s) - s )) -ge 30 ]; do sleep 1; B3=$(T "$RO" auth can-i get secrets -n $NS); done
# create pods: run a pod as a more powerful ServiceAccount and read its token from the logs.
role pod-maker create,get,list pods; grant creator pod-maker; CR=$(tok creator)
role log-reader get pods/log;
cat > "$WORK/steal.yaml" <<EOF
apiVersion: v1
kind: Pod
metadata: {name: steal, namespace: $NS}
spec:
  serviceAccountName: powerful
  containers: [{name: c, image: $BB, command: [sh, -c, "cat /var/run/secrets/kubernetes.io/serviceaccount/token; echo; sleep 3600"]}]
EOF
P1=$(try T "$CR" create -f "$(cygpath -w "$WORK/steal.yaml" 2>/dev/null || echo "$WORK/steal.yaml")")
k wait --for=condition=Ready pod/steal --timeout=120s >/dev/null 2>&1
L1=$(try T "$CR" -n $NS logs steal); grant creator log-reader
s=$(date +%s); STOLEN=""; until [ -n "$STOLEN" ] || [ $(( $(date +%s) - s )) -ge 30 ]; do STOLEN=$(T "$CR" -n $NS logs steal 2>/dev/null | head -1); [ -n "$STOLEN" ] || sleep 1; done
P2=$(try T "$STOLEN" -n $NS get secret db-password)
# serviceaccounts/token: mint a token for another ServiceAccount.
k create role token-minter --verb=create --resource=serviceaccounts/token --resource-name=powerful --dry-run=client -o yaml | k apply -f - >/dev/null
MI=$(tok minter); M1=$(try T "$MI" -n $NS create token powerful); grant minter token-minter
s=$(date +%s); MINTED=""; until [ -n "$MINTED" ] || [ $(( $(date +%s) - s )) -ge 30 ]; do MINTED=$(T "$MI" -n $NS create token powerful 2>/dev/null); [ -n "$MINTED" ] || sleep 1; done
M2=$( [ -n "$MINTED" ] && try T "$MINTED" -n $NS get secret db-password || echo "no token")
# impersonate.
IM=$(tok imp); I1=$(try T "$IM" -n $NS get secret db-password --as=system:serviceaccount:$NS:powerful)
K create clusterrole c19-impersonate-powerful --verb=impersonate --resource=serviceaccounts --resource-name=powerful --dry-run=client -o yaml | K apply -f - >/dev/null
k create rolebinding imp-impersonate --clusterrole=c19-impersonate-powerful --serviceaccount=$NS:imp --dry-run=client -o yaml | k apply -f - >/dev/null
I2=$(retry_allowed T "$IM" -n $NS get secret db-password --as=system:serviceaccount:$NS:powerful)
# wildcard verbs on roles include escalate and bind.
k create role all-roles --verb='*' --resource=roles,rolebindings --dry-run=client -o yaml | k apply -f - >/dev/null; grant wild all-roles; WI=$(tok wild)
W1=$(retry_allowed T "$WI" -n $NS create role wild-secrets --verb=get,list --resource=secrets)
W2=$(retry_allowed T "$WI" -n $NS create rolebinding wild-secrets --role=wild-secrets --serviceaccount=$NS:wild)
W3=$(try T "$WI" -n $NS create rolebinding wild-admin --clusterrole=admin --serviceaccount=$NS:wild)
s=$(date +%s); W4=$(T "$WI" auth can-i get secrets -n $NS); until [ "$W4" = yes ] || [ $(( $(date +%s) - s )) -ge 30 ]; do sleep 1; W4=$(T "$WI" auth can-i get secrets -n $NS); done
{
echo "  escalate: roler (create roles) creates a Role granting get secrets: $E1"
echo "            after adding verb escalate on roles: $E2"
echo "  bind:     roler (create rolebindings) binds ClusterRole admin to itself: $B1"
echo "            after adding verb bind on clusterroles/admin: $B2; roler can now get secrets: $B3"
echo "  pods:     creator (create pods) runs a pod as ServiceAccount powerful: $P1; reads its logs: $L1"
echo "            after adding get pods/log: token read ($(claim "$STOLEN" sub)); with it, get secret db-password: $P2"
echo "  token:    minter creates a token for powerful: $M1"
echo "            after adding create serviceaccounts/token (resourceName powerful): token for $(claim "$MINTED" sub); get secret: $M2"
echo "  impersonate: imp gets the secret --as powerful: $I1"
echo "            after adding impersonate serviceaccounts/powerful: $I2"
echo "  wildcard: wild (verbs '*' on roles, rolebindings) creates a Role granting secrets: $W1; binds that Role to itself: $W2 (can now get secrets: $W4); binds ClusterRole admin: $W3"
echo "  built-in edit: secrets verbs $(K get clusterrole edit -o json | tr -d ' \n' | grep -o '{[^{}]*"resources":\[[^]]*"secrets"[^]]*\][^{}]*}' | grep -o '"verbs":\[[^]]*\]' | sort -u | tr '\n' ' '); impersonate rule: $(K get clusterrole edit -o json | tr -d ' \n' | grep -o '{[^{}]*"verbs":\["impersonate"\][^{}]*}' | grep -o '"resources":\[[^]]*\]')"
echo "  impersonation feature gates on the API server: $(K get --raw /metrics | grep '^kubernetes_feature_enabled' | grep -i 'impersonat' | sed 's/kubernetes_feature_enabled{name="\([^"]*\)",stage="\([^"]*\)"} \(.*\)/\1(\2)=\3/' | tr '\n' ' ')"
} | tee "$WORK/s3.txt"
grep -q 'creates a Role granting get secrets: Error from server (Forbidden): .*is attempting to grant RBAC permissions not currently held' "$WORK/s3.txt" \
  && grep -q 'after adding verb escalate on roles: allowed' "$WORK/s3.txt" \
  && grep -q 'binds ClusterRole admin to itself: .*forbidden: .*is attempting to grant RBAC permissions not currently held' "$WORK/s3.txt" \
  && grep -q 'after adding verb bind on clusterroles/admin: allowed; roler can now get secrets: yes' "$WORK/s3.txt" \
  && grep -q 'runs a pod as ServiceAccount powerful: allowed; reads its logs: Error from server (Forbidden)' "$WORK/s3.txt" \
  && grep -q 'token read (system:serviceaccount:team-a:powerful); with it, get secret db-password: allowed' "$WORK/s3.txt" \
  && grep -q 'minter creates a token for powerful: .*forbidden: User "system:serviceaccount:team-a:minter" cannot create resource "serviceaccounts/token"' "$WORK/s3.txt" && grep -q 'token for system:serviceaccount:team-a:powerful; get secret: allowed' "$WORK/s3.txt" \
  && grep -q 'imp gets the secret --as powerful: Error from server (Forbidden): .*cannot impersonate' "$WORK/s3.txt" \
  && grep -q 'after adding impersonate serviceaccounts/powerful: allowed' "$WORK/s3.txt" \
  && grep -q "wild (verbs '\*' on roles, rolebindings) creates a Role granting secrets: allowed; binds that Role to itself: allowed (can now get secrets: yes); binds ClusterRole admin: .*forbidden: .*attempting to grant RBAC permissions not currently held" "$WORK/s3.txt" \
  && ok "RBAC refused granting what the creator lacks until it held escalate or bind; creating pods as another ServiceAccount, minting its token or impersonating it each gave that ServiceAccount's power; '*' on roles and rolebindings included escalate and bind for Roles, but not bind on ClusterRole admin (bind is checked on the role being bound)" \
  || bad "escalation"

section "4. Projected ServiceAccount tokens"
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: p1}
spec:
  serviceAccountName: app
  terminationGracePeriodSeconds: 1
  containers: [{name: c, image: $BB, command: [sleep, "3600"]}]
---
apiVersion: v1
kind: Pod
metadata: {name: nomount}
spec:
  serviceAccountName: app
  automountServiceAccountToken: false
  containers: [{name: c, image: $BB, command: [sleep, "3600"]}]
EOF
k wait --for=condition=Ready pod/p1 pod/nomount --timeout=120s >/dev/null || bad "pods not ready"
PT=$(k exec p1 -- cat /var/run/secrets/kubernetes.io/serviceaccount/token)
IAT=$(claim "$PT" iat); EXP=$(claim "$PT" exp); WARN=$(claim "$PT" warnafter)
{
echo "  volume: $(k get pod p1 -o jsonpath='{.spec.volumes[?(@.projected)].name}') = $(k get pod p1 -o jsonpath='{.spec.volumes[?(@.projected)].projected.sources[*]}' | grep -o '"serviceAccountToken":{[^}]*}\|"name":"kube-root-ca.crt"\|"fieldPath":"metadata.namespace"' | tr '\n' ' ')"
echo "  payload: $(jwt "$PT")"
echo "  lifetime: exp - iat = $((EXP - IAT)) s; warnafter - iat = $((WARN - IAT)) s"
echo "  whoami with it: $(T "$PT" auth whoami -o json | tr -d ' \n' | grep -o '"username":"[^"]*"\|"authentication.kubernetes.io/[a-z-]*":\["[^"]*"\]' | tr '\n' ' ')"
echo "  pod nomount (automountServiceAccountToken false): $(k exec nomount -- sh -c 'ls /var/run/secrets/kubernetes.io/serviceaccount 2>&1')"
} | tee "$WORK/s4.txt"
INV0=$(docker exec c19-control-plane sh -c 'cat /var/log/containers/kube-apiserver*.log | grep -c "service account token has been invalidated"')
T0=$(date +%s); k delete pod p1 --wait=false >/dev/null; gone() { ! k get pod p1 >/dev/null 2>&1; }; until gone || [ $(( $(date +%s) - T0 )) -ge 60 ]; do sleep 1; done; TG=$(( $(date +%s) - T0 ))
TU=$(until_unauth "$PT")
INV1=$(docker exec c19-control-plane sh -c 'cat /var/log/containers/kube-apiserver*.log | grep -c "service account token has been invalidated"')
echo "  the same token after its pod was deleted: $(try T "$PT" auth whoami); pod object gone ${TG} s after the delete, token rejected ${TU} s after that; new 'service account token has been invalidated' log lines: $((INV1 - INV0))" | tee -a "$WORK/s4.txt"
grep -q '"serviceAccountToken":{"expirationSeconds":3607,"path":"token"}' "$WORK/s4.txt" \
  && grep -q '"kubernetes.io":{"namespace":"team-a","node":{"name":"c19-worker' "$WORK/s4.txt" && grep -q '"pod":{"name":"p1"' "$WORK/s4.txt" \
  && grep -q '"aud":\["https://kubernetes.default.svc.cluster.local"\]' "$WORK/s4.txt" \
  && grep -q 'lifetime: exp - iat = 31536000 s; warnafter - iat = 3607 s' "$WORK/s4.txt" \
  && grep -q '"authentication.kubernetes.io/pod-name":\["p1"\]' "$WORK/s4.txt" && grep -q '"authentication.kubernetes.io/credential-id":\["JTI=' "$WORK/s4.txt" \
  && grep -q 'nomount (automountServiceAccountToken false): ls: /var/run/secrets/kubernetes.io/serviceaccount: No such file or directory' "$WORK/s4.txt" \
  && grep -qE "after its pod was deleted: error: You must be logged in to the server \(Unauthorized\); pod object gone [0-9]+ s after the delete, token rejected [0-9]+ s after that; new 'service account token has been invalidated' log lines: [1-9]" "$WORK/s4.txt" \
  && ok "the kubelet mounted a projected token bound to the pod and node (asked for 3607 s, issued for a year with warnafter at 3607 s), whoami showed the binding, automount false removed it, and deleting the pod invalidated the token" \
  || bad "projected token"

section "5. TokenRequest, audiences and legacy Secret tokens"
A10=$(k create token app --duration 10m); AST=$(k create token app --duration 1h --audience sts.amazonaws.com)
k apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: Secret
metadata: {name: app-legacy-token, annotations: {kubernetes.io/service-account.name: app}}
type: kubernetes.io/service-account-token
EOF
filled() { [ -n "$(k get secret app-legacy-token -o jsonpath='{.data.token}')" ]; }; s=$(date +%s); until filled || [ $(( $(date +%s) - s )) -ge 30 ]; do sleep 1; done
LT=$(k get secret app-legacy-token -o jsonpath='{.data.token}' | base64 -d)
{
echo "  create token --duration 10m: exp - iat = $(( $(claim "$A10" exp) - $(claim "$A10" iat) )) s, bound object: $(jwt "$A10" | grep -o '"pod"' || echo none); whoami: $(T "$A10" auth whoami 2>&1 | grep -o 'system:serviceaccount:[^ ]*' | head -1)"
echo "  --duration 5m: $(k create token app --duration 5m 2>&1 | grep -o 'spec.expirationSeconds.*')"
echo "  --audience sts.amazonaws.com: aud $(claim "$AST" aud); used against the API server: $(try T "$AST" auth whoami)"
echo "  legacy Secret token for app: populated $(filled && echo yes || echo no); claims $(jwt "$LT" | tr -d '\n' | cut -c1-260); exp claim present: $(jwt "$LT" | grep -q '"exp"' && echo yes || echo no); whoami: $(T "$LT" auth whoami 2>&1 | grep -o 'system:serviceaccount:[^ ]*' | head -1)"
} | tee "$WORK/s5.txt"
sleep 2; echo "  label on the legacy Secret after use: $(k get secret app-legacy-token -o jsonpath='{.metadata.labels}')" | tee -a "$WORK/s5.txt"
k delete secret app-legacy-token >/dev/null; TL=$(until_unauth "$LT")
echo "  legacy token after its Secret was deleted (used just before): $(try T "$LT" auth whoami), ${TL} s after the delete" | tee -a "$WORK/s5.txt"
# The same, but idle for 15 s before the delete: does the delay come from caching recent successful authentications?
k apply -f - >/dev/null <<'EOF'
apiVersion: v1
kind: Secret
metadata: {name: app-legacy-token2, annotations: {kubernetes.io/service-account.name: app}}
type: kubernetes.io/service-account-token
EOF
s=$(date +%s); until [ -n "$(k get secret app-legacy-token2 -o jsonpath='{.data.token}')" ] || [ $(( $(date +%s) - s )) -ge 30 ]; do sleep 1; done
LT2=$(k get secret app-legacy-token2 -o jsonpath='{.data.token}' | base64 -d); T "$LT2" auth whoami >/dev/null 2>&1; sleep 15
k delete secret app-legacy-token2 >/dev/null; TL2=$(until_unauth "$LT2")
echo "  second legacy token, idle 15 s before its Secret was deleted: rejected ${TL2} s after the delete" | tee -a "$WORK/s5.txt"
# A TokenRequest token bound to a Secret, and ServiceAccount deletion.
k create secret generic anchor --from-literal=x=1 >/dev/null
BT=$(k create token app --bound-object-kind Secret --bound-object-name anchor --duration 1h)
B0=$(T "$BT" auth whoami 2>&1 | grep -o 'system:serviceaccount:[^ ]*' | head -1); k delete secret anchor >/dev/null; TB=$(until_unauth "$BT")
k create sa doomed >/dev/null; DT=$(k create token doomed --duration 1h); D0=$(T "$DT" auth whoami 2>&1 | grep -o 'system:serviceaccount:[^ ]*' | head -1); k delete sa doomed >/dev/null; TD=$(until_unauth "$DT")
{
echo "  token bound to Secret anchor: works as $B0 ($(jwt "$BT" | grep -o '"secret":{"name":"[^"]*"')); rejected ${TB} s after deleting the Secret"
echo "  token for ServiceAccount doomed: works as $D0; rejected ${TD} s after deleting the ServiceAccount"
} | tee -a "$WORK/s5.txt"
grep -q 'duration 10m: exp - iat = 600 s, bound object: none; whoami: system:serviceaccount:team-a:app' "$WORK/s5.txt" \
  && grep -q 'duration 5m: spec.expirationSeconds: Invalid value: 300: may not specify a duration less than 10 minutes' "$WORK/s5.txt" \
  && grep -q 'audience sts.amazonaws.com: aud \[sts.amazonaws.com\]; used against the API server: error: You must be logged in to the server (Unauthorized)' "$WORK/s5.txt" \
  && grep -q 'legacy Secret token for app: populated yes; claims .*"kubernetes.io/serviceaccount/secret.name":"app-legacy-token".*exp claim present: no; whoami: system:serviceaccount:team-a:app' "$WORK/s5.txt" \
  && grep -qE 'after its Secret was deleted \(used just before\): error: You must be logged in to the server \(Unauthorized\), [0-9]+ s after the delete' "$WORK/s5.txt" \
  && grep -qE 'idle 15 s before its Secret was deleted: rejected [0-9]+ s' "$WORK/s5.txt" \
  && grep -qE 'token bound to Secret anchor: works as system:serviceaccount:team-a:app \("secret":\{"name":"anchor"\); rejected [0-9]+ s' "$WORK/s5.txt" \
  && grep -qE 'token for ServiceAccount doomed: works as system:serviceaccount:team-a:doomed; rejected [0-9]+ s' "$WORK/s5.txt" \
  && ok "TokenRequest gave a 10-minute token (5 minutes was refused) and one for another audience that the API server rejected; a manually created Secret still got a legacy token with no expiry, valid until the Secret was deleted; tokens bound to a Secret, and tokens of a deleted ServiceAccount, were rejected once the object was gone" \
  || bad "token requests"

section "6. What a workload-identity webhook mounts (the local half of IRSA-style federation)"
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: cloud}
spec:
  serviceAccountName: app
  containers:
    - name: c
      image: $BB
      command: [sleep, "3600"]
      env: [{name: AWS_WEB_IDENTITY_TOKEN_FILE, value: /var/run/secrets/eks.amazonaws.com/serviceaccount/token}]
      volumeMounts: [{name: aws-iam-token, mountPath: /var/run/secrets/eks.amazonaws.com/serviceaccount, readOnly: true}]
  volumes:
    - name: aws-iam-token
      projected: {sources: [{serviceAccountToken: {audience: sts.amazonaws.com, expirationSeconds: 86400, path: token}}]}
EOF
k wait --for=condition=Ready pod/cloud --timeout=120s >/dev/null || bad "cloud pod not ready"
CT=$(k exec cloud -- sh -c 'cat $AWS_WEB_IDENTITY_TOKEN_FILE')
KID=$(echo "$CT" | cut -d. -f1 | tr '_-' '/+' | { read -r h; while [ $(( ${#h} % 4 )) -ne 0 ]; do h="$h="; done; echo "$h" | base64 -d; } | grep -o '"kid":"[^"]*' | cut -d'"' -f4)
{
echo "  token file: aud $(claim "$CT" aud), iss $(claim "$CT" iss), sub $(jwt "$CT" | grep -o '"sub":"[^"]*' | cut -d'"' -f4), exp - iat $(( $(claim "$CT" exp) - $(claim "$CT" iat) )) s, header kid $KID"
echo "  the issuer's discovery document: $(K get --raw /.well-known/openid-configuration)"
echo "  JWKS has the token's kid: $(K get --raw /openid/v1/jwks | grep -c "\"kid\":\"$KID\"")"
echo "  the API server itself: $(try T "$CT" auth whoami)"
} | tee "$WORK/s6.txt"
grep -q 'token file: aud \[sts.amazonaws.com\], iss https://kubernetes.default.svc.cluster.local, sub system:serviceaccount:team-a:app, exp - iat 86400 s' "$WORK/s6.txt" \
  && grep -q '"issuer":"https://kubernetes.default.svc.cluster.local","jwks_uri":"https://.*/openid/v1/jwks"' "$WORK/s6.txt" \
  && grep -q 'JWKS has the token.s kid: 1' "$WORK/s6.txt" && grep -q 'the API server itself: error: You must be logged in to the server (Unauthorized)' "$WORK/s6.txt" \
  && ok "a projected token for audience sts.amazonaws.com was mounted where AWS SDKs look; anyone can verify it from the issuer's discovery document and JWKS, and the API server itself refused it" \
  || bad "workload identity token"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
