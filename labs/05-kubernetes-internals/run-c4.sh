#!/usr/bin/env bash
# C4 lab: the API server. Follows requests through authentication, authorisation, mutating admission,
# schema validation and validating admission; watches with resourceVersion, a streaming list and a
# 410 after an API server restart; optimistic concurrency and server-side apply conflicts; API Priority
# and Fairness rejecting a burst with 429; and the audit log of it all.
# Needs Docker, kind and kubectl. Creates the kind cluster "c4" and deletes it at the end
# (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"                       # kind resolves the audit hostPath, kubectl the -f paths, from here
export MSYS_NO_PATHCONV=1
CLUSTER=c4; N=c4-control-plane
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK" out/bulk.yaml out/occ.json; }
trap cleanup EXIT
node() { docker exec $N sh -c "$1"; }
code() { curl -sk -o /dev/null -w '%{http_code}' "$@"; }

mkdir -p out/audit && cp audit-policy.yaml out/audit/
if ! kind get clusters 2>/dev/null | grep -qx $CLUSTER; then
  kind create cluster --config c4-kind.yaml --wait 120s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
fi
kubectl config use-context kind-$CLUSTER >/dev/null
SERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
echo "Kubernetes $(kubectl version -o json | grep -o '"gitVersion": *"[^"]*"' | tail -1 | cut -d'"' -f4), API server at $SERVER"
kubectl create ns c4 >/dev/null; kubectl -n c4 create sa reader >/dev/null; kubectl -n c4 create sa other >/dev/null
TOK=$(kubectl -n c4 create token reader --duration=1h); TOK2=$(kubectl -n c4 create token other --duration=1h)
URL="$SERVER/api/v1/namespaces/c4/configmaps"

section "1. Authentication, then authorisation"
c1=$(code "$URL"); c2=$(code -H "Authorization: Bearer not-a-token" "$URL"); c3=$(code -H "Authorization: Bearer $TOK" "$URL")
msg() { curl -sk "$@" | tr -d '\\' | grep -o '"message": "[^"]*"[^"]*"[^"]*' | cut -c13-; }
m1=$(msg "$URL"); m3=$(msg -H "Authorization: Bearer $TOK" "$URL")
kubectl -n c4 create role cm-rw --verb=get,list,watch,create,update,patch,delete --resource=configmaps >/dev/null
kubectl -n c4 create rolebinding reader-cm --role=cm-rw --serviceaccount=c4:reader --serviceaccount=c4:other >/dev/null
sleep 1; c4=$(code -H "Authorization: Bearer $TOK" "$URL")
echo "  no credentials:        $c1  $m1"
echo "  invalid bearer token:  $c2"
echo "  ServiceAccount token:  $c3  $m3"
echo "  after a RoleBinding:   $c4"
echo "  kubectl auth can-i list configmaps -n c4 --as system:serviceaccount:c4:reader: $(kubectl auth can-i list configmaps -n c4 --as system:serviceaccount:c4:reader)"
[ "$c1" = 403 ] && echo "$m1" | grep -q 'system:anonymous' && [ "$c2" = 401 ] && [ "$c3" = 403 ] && echo "$m3" | grep -q 'system:serviceaccount:c4:reader' && [ "$c4" = 200 ] \
  && ok "no token: 403 as system:anonymous; bad token: 401 (authentication failed); valid token: 403 until a RoleBinding allowed it, then 200" \
  || bad "authentication and authorisation"

section "2. Admission: mutate, validate the schema, then validate with policy"
kubectl label ns c4 c4-policy=on >/dev/null
kubectl apply -f c4-admission.yaml >/dev/null; sleep 3
d=$(kubectl -n c4 create configmap plain --from-literal=k=v --dry-run=server -o jsonpath='{.metadata.labels}')
g=$(kubectl -n c4 get cm plain 2>&1)
r=$(kubectl -n c4 create configmap plain --from-literal=k=v -o jsonpath='{.metadata.labels}')
o=$(kubectl -n c4 create configmap mine --from-literal=k=v --dry-run=client -o yaml | sed 's/^metadata:/metadata:\n  labels: {team: payments}/' | kubectl apply -f - -o jsonpath='{.metadata.labels}')
p=$(kubectl -n c4 create configmap bad --from-literal=password=hunter2 2>&1)
s=$(kubectl -n c4 create configmap Bad_Name --from-literal=password=x 2>&1)
echo "  dry-run=server, no label given:  labels $d; then get: $g"
echo "  real create, no label given:     labels $r"
echo "  create with team=payments:       labels $o"
echo "  data key password:               ${p:0:160}"
echo "  invalid name and password key:   ${s:0:110}..."
[ "$d" = '{"team":"unassigned"}' ] && echo "$g" | grep -q NotFound && [ "$r" = '{"team":"unassigned"}' ] && [ "$o" = '{"team":"payments"}' ] \
  && echo "$p" | grep -q "ValidatingAdmissionPolicy 'c4-configmap-rules'.*no passwords" && echo "$s" | grep -q 'metadata.name: Invalid value' && ! echo "$s" | grep -q ValidatingAdmissionPolicy \
  && ok "the mutating policy added team=unassigned (also on dry run, which stored nothing) and kept an explicit label; the validating policy ran after it and refused the password key; a bad name failed schema validation before the policy ran" \
  || bad "admission order"

section "3. Watch: events after a resourceVersion, and a streaming list"
RV=$(curl -sk -H "Authorization: Bearer $TOK" "$URL" | grep -o '"resourceVersion": *"[0-9]*"' | head -1 | grep -o '[0-9]*')
( sleep 1; kubectl -n c4 create configmap w1 --from-literal=a=1 >/dev/null; kubectl -n c4 patch configmap w1 -p '{"data":{"a":"2"}}' >/dev/null; kubectl -n c4 delete configmap w1 >/dev/null ) &
curl -skN --max-time 5 -H "Authorization: Bearer $TOK" "$URL?watch=1&resourceVersion=$RV" > "$WORK/watch.txt"; wait
echo "  list resourceVersion $RV; watch from it:"
grep -o '^{"type":"[A-Z]*".*"name":"w1"[^}]*"resourceVersion":"[0-9]*"' "$WORK/watch.txt" | sed -E 's/^\{"type":"([A-Z]+)".*"resourceVersion":"([0-9]+)"/    \1 w1 resourceVersion \2/' | tee "$WORK/w.txt"
kubectl get --raw "/api/v1/namespaces/c4/configmaps?watch=1&sendInitialEvents=true&resourceVersionMatch=NotOlderThan&allowWatchBookmarks=true&timeoutSeconds=3" > "$WORK/wl.txt"
echo "  streaming list (sendInitialEvents=true): $(grep -c '^{"type":"ADDED"' "$WORK/wl.txt") ADDED, then: $(grep -o '{"type":"BOOKMARK".*' "$WORK/wl.txt" | cut -c1-150)"
types=$(awk '{print $1}' "$WORK/w.txt" | tr '\n' ' '); rvs=$(awk '{print $4}' "$WORK/w.txt" | tr '\n' ' ')
[ "$types" = "ADDED MODIFIED DELETED " ] && [ "$(echo $rvs | awk '{print ($1>'$RV' && $2>$1 && $3>$2)}')" = 1 ] && grep -q '"k8s.io/initial-events-end":"true"' "$WORK/wl.txt" \
  && ok "the watch delivered ADDED, MODIFIED, DELETED with rising resourceVersions ($rvs) after $RV; the streaming list ended its initial events with a BOOKMARK" \
  || bad "watch"

section "4. Restart the API server: an old resourceVersion gets 410 Gone"
OLD=$(node 'crictl ps --name kube-apiserver -q')
node "crictl stop $OLD >/dev/null"
for i in $(seq 1 90); do NEW=$(node 'crictl ps --name kube-apiserver -q' 2>/dev/null); [ -n "$NEW" ] && [ "$NEW" != "$OLD" ] && kubectl get --raw /readyz >/dev/null 2>&1 && break; sleep 1; done
echo "  kube-apiserver container ${OLD:0:13} -> ${NEW:0:13}, ready again after about ${i} s"
W410=$(curl -sk --max-time 5 -H "Authorization: Bearer $TOK" "$URL?watch=1&resourceVersion=$RV")
echo "  watch from $RV: $W410"
echo "$W410" | grep -q '"type":"ERROR".*too old resource version: '"$RV"'.*"reason":"Expired","code":410' \
  && ok "after the restart the watch cache started at a newer revision, so resuming at $RV returned 410 Expired: the client must list again" \
  || bad "410 after restart"

section "5. Optimistic concurrency: a write with a stale resourceVersion"
r1=$(kubectl -n c4 create configmap occ --from-literal=n=0 -o jsonpath='{.metadata.resourceVersion}')
kubectl -n c4 get cm occ -o json > out/occ.json
r2=$(kubectl -n c4 patch cm occ -p '{"data":{"n":"1"}}' -o jsonpath='{.metadata.resourceVersion}')
sed -i 's/"n": "0"/"n": "stale"/' out/occ.json
e=$(kubectl replace -f out/occ.json 2>&1)
echo "  created at $r1, changed by someone else to $r2, then replace with $r1: ${e:0:150}"
echo "$e" | grep -q 'Conflict.*the object has been modified' && [ "$(kubectl -n c4 get cm occ -o jsonpath='{.data.n}')" = 1 ] \
  && ok "the update carrying resourceVersion $r1 was refused with 409 Conflict and the newer value stayed" \
  || bad "optimistic concurrency"

section "6. Server-side apply: field ownership and conflicts"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: ssa, namespace: c4, labels: {team: lab}}\ndata: {replicas: "3"}\n' > out/ssa-a.yaml
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: ssa, namespace: c4}\ndata: {replicas: "5"}\n' > out/ssa-b.yaml
kubectl apply --server-side --field-manager=team-a -f out/ssa-a.yaml >/dev/null
c=$(kubectl apply --server-side --field-manager=autoscaler -f out/ssa-b.yaml 2>&1 | head -1)
f=$(kubectl apply --server-side --field-manager=autoscaler --force-conflicts -f out/ssa-b.yaml 2>&1)
echo "  second manager: $c"
echo "  with --force-conflicts: $f; data.replicas=$(kubectl -n c4 get cm ssa -o jsonpath='{.data.replicas}')"
kubectl -n c4 get cm ssa -o jsonpath='{range .metadata.managedFields[*]}{.manager} {.operation} {.fieldsV1}{"\n"}{end}' | sed 's/^/  managedFields: /' | tee "$WORK/mf.txt"
echo "$c" | grep -q 'conflict with "team-a": .data.replicas' && grep -q '^  managedFields: autoscaler Apply .*f:replicas' "$WORK/mf.txt" && ! grep -q '^  managedFields: team-a.*f:replicas' "$WORK/mf.txt" \
  && ok "applying another value for a field owned by team-a was a conflict; forcing it moved ownership of .data.replicas to autoscaler, team-a kept the label" \
  || bad "server-side apply"

section "7. API Priority and Fairness: a burst from one identity gets 429"
kubectl apply -f c4-apf.yaml >/dev/null; sleep 3
for i in $(seq 1 200); do printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: bulk-%s, labels: {team: lab}}\ndata: {v: "%0400d"}\n---\n' $i $i; done > out/bulk.yaml
kubectl -n c4 apply -f out/bulk.yaml >/dev/null
kubectl get --raw /metrics | grep -E '^apiserver_flowcontrol_nominal_limit_seats\{priority_level="(c4-tiny|workload-low)"' | sed 's/^/  /'
burst() { docker exec -e T="$1" $N bash -c 'mkdir -p /tmp/h; for i in $(seq 1 300); do curl -sk -o /dev/null -D /tmp/h/$i -w "%{http_code}\n" -H "Authorization: Bearer $T" https://127.0.0.1:6443/api/v1/namespaces/c4/configmaps & done | sort | uniq -c | tr -s " " | tr "\n" ";"; wait'; }
B1=$(burst "$TOK"); H=$(node 'grep -l "^HTTP/[0-9.]* 429" /tmp/h/* | head -1 | xargs cat | grep -i -E "^HTTP|^retry-after|^x-kubernetes-pf-prioritylevel" | tr -d "\r" | tr "\n" ";"')
B2=$(burst "$TOK2")
echo "  300 parallel lists as c4:reader (FlowSchema c4-reader -> c4-tiny): $B1"
echo "  a 429 response: $H"
echo "  300 parallel lists as c4:other (default FlowSchema service-accounts -> workload-low): $B2"
kubectl get --raw /metrics | grep -E '^apiserver_flowcontrol_rejected_requests_total\{flow_schema="c4-reader"' | sed 's/^/  /' | tee "$WORK/rej.txt"
n429=$(echo "$B1" | grep -o '[0-9]* 429' | cut -d' ' -f1); o429=$(echo "$B2" | grep -o '[0-9]* 429' | cut -d' ' -f1)
[ "${n429:-0}" -gt 0 ] && [ -z "$o429" ] && echo "$B2" | grep -q '^ *300 200;$' && echo "$H" | grep -qi 'retry-after' && grep -q 'reason="concurrency-limit"' "$WORK/rej.txt" \
  && ok "${n429} of 300 requests from c4:reader were rejected with 429 (Retry-After set, reason concurrency-limit) while the same burst from c4:other got no 429" \
  || bad "API Priority and Fairness"

section "8. The audit log"
node 'wc -l < /var/log/kubernetes/audit.log' | sed 's/^/  events in the audit log (namespace c4 only): /'
node 'jq -c "select(.objectRef.namespace==\"c4\" and .user.username==\"system:serviceaccount:c4:reader\" and .responseStatus.code==403) | {stage, verb, user: .user.username, code: .responseStatus.code, decision: .annotations[\"authorization.k8s.io/decision\"]}" /var/log/kubernetes/audit.log | head -1' | sed 's/^/  forbidden: /' | tee "$WORK/a1.txt"
node 'jq -c "select(.objectRef.name==\"plain\" and .verb==\"create\") | {dryRun: (.requestURI|contains(\"dryRun\")), code: .responseStatus.code, sent: .requestObject.metadata.labels, stored: .responseObject.metadata.labels}" /var/log/kubernetes/audit.log' | sed 's/^/  create plain: /' | tee "$WORK/a2.txt"
node 'jq -c "select(.objectRef.name==\"bad\") | {code: .responseStatus.code, reason: .responseStatus.reason, message: .responseStatus.message[0:60]}" /var/log/kubernetes/audit.log | head -1' | sed 's/^/  create bad: /' | tee "$WORK/a3.txt"
node 'jq -r ".stage" /var/log/kubernetes/audit.log | sort | uniq -c | tr -s " "' | sed 's/^/  stages:/'
grep -q '"decision":"forbid"' "$WORK/a1.txt" && grep -q '"dryRun":true,"code":201,"sent":null,"stored":{"team":"unassigned"}' "$WORK/a2.txt" \
  && grep -q '"dryRun":false,"code":201,"sent":null,"stored":{"team":"unassigned"}' "$WORK/a2.txt" && grep -q '"code":422,"reason":"Invalid"' "$WORK/a3.txt" \
  && ok "the audit log recorded the forbidden list, the request body without a label next to the stored object with the mutated label (dry run included), and the policy refusal as 422 Invalid" \
  || bad "audit log"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
