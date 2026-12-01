#!/usr/bin/env bash
# K1 lab: a tenant onboarding bundle on a shared cluster, tested from the tenants' side. On a two-node kind cluster
# (Kubernetes 1.37), two tenants (team-a, team-b) get the same bundle (k1/tenant.yaml): a namespace with Pod Security
# "restricted", the built-in admin ClusterRole bound to the team's group, a ResourceQuota, a LimitRange, default-deny
# NetworkPolicies with same-namespace traffic and DNS allowed. The script then acts as each tenant (impersonation:
# alice in group team-a, bob in group team-b) and records what the bundle stops and what it does not:
#   1. RBAC: what the admin role lets a tenant do in its own namespace, and in the other's
#   2. Quota and LimitRange: defaults, a Deployment larger than the quota, a container above the maximum, a
#      LoadBalancer Service
#   3. Pod Security and namespace labels
#   4. Network: same namespace, across tenants, and DNS across tenants
#   5. A tenant removing its own isolation, then the same with a ValidatingAdmissionPolicy guarding platform objects
#   6. Computed: cluster sizing for prompt SD-01 (200 teams) against Kubernetes' documented scalability limits
# Needs Docker, kind, kubectl, bash and Python 3. Deletes the cluster at the end (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=k1; CTX=kind-k1; BB=busybox:1.37
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
K() { kubectl --context $CTX "$@"; }
A() { kubectl --context $CTX --as alice --as-group team-a "$@"; }   # tenant team-a
B() { kubectl --context $CTX --as bob --as-group team-b "$@"; }     # tenant team-b
one() { tr '\n' ' ' | sed 's/  */ /g; s/ $//'; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 1; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
est() { "$PYH" "$(winpath "$HERE/estimate.py")" "$@" | tr -d '\r'; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
# a restricted-compliant pod spec: non-root, no privilege escalation, all capabilities dropped, RuntimeDefault seccomp
SEC='securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}'
CSEC='securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}'
# app NS NAME REPLICAS [RESOURCES]: a Deployment of busybox httpd on 8080 and a Service, applied as the tenant ($3 runs it)
apply_as() { local who=$1; shift; "$who" apply -f "$(winpath "$1")" 2>&1 | one; }
app() {
  cat > "$WORK/$2.yaml" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: $2, namespace: $1}
spec:
  replicas: $3
  selector: {matchLabels: {app: $2}}
  template:
    metadata: {labels: {app: $2}}
    spec:
      terminationGracePeriodSeconds: 1
      $SEC
      containers:
        - name: c
          image: $BB
          command: [sh, -c, "echo $1 > /tmp/index.html; exec httpd -f -p 8080 -h /tmp"]
          $CSEC
          ${4:-}
---
apiVersion: v1
kind: Service
metadata: {name: $2, namespace: $1}
spec: {selector: {app: $2}, ports: [{port: 80, targetPort: 8080}]}
EOF
  echo "$WORK/$2.yaml"
}
# fetch FROM_NS TARGET: wget from the client pod in FROM_NS; prints the body or the error
fetch() { K -n "$1" exec client -- wget -q -T 3 -O - "http://$2/" 2>&1 | one; }

section "0. Cluster and two tenants"
[ -n "$PYH" ] || { bad "needs Python 3"; exit 1; }
kind get clusters 2>/dev/null | grep -qx $CLUSTER || kind create cluster --config k1/kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
K delete validatingadmissionpolicybinding platform-managed-objects >/dev/null 2>&1; K delete validatingadmissionpolicy platform-managed-objects >/dev/null 2>&1
for t in team-a team-b outside; do K delete ns $t --wait=true --timeout=120s >/dev/null 2>&1; done
for t in team-a team-b; do sed "s/TENANT/$t/g" k1/tenant.yaml > "$WORK/$t.yaml"; K apply -f "$(winpath "$WORK/$t.yaml")" >/dev/null || { bad "bundle for $t"; exit 1; }; done
echo "  Kubernetes $(K version -o json | tr -d ' \n' | grep -o '"serverVersion":{[^}]*' | grep -o '"gitVersion":"[^"]*' | sed 's/.*"//'), nodes: $(K get nodes --no-headers | wc -l | tr -d ' ')"
echo "  bundle per tenant: $(K -n team-a get rolebinding,resourcequota,limitrange,networkpolicy -l platform.example.com/managed=true --no-headers -o custom-columns=K:.kind,N:.metadata.name | awk '{print $1"/"$2}' | one)"

section "1. RBAC: the built-in admin role, bound to the team's group in its namespace"
can() { "$1" auth can-i "${@:2}" 2>/dev/null | tr -d '\r'; }
r1="own deployments=$(can A create deployments -n team-a); other's deployments=$(can A create deployments -n team-b); other's secrets=$(can A get secrets -n team-b)"
r2="own quota update=$(can A update resourcequotas -n team-a); own LimitRange delete=$(can A delete limitranges -n team-a); patch own namespace=$(can A patch namespaces/team-a)"
r3="own NetworkPolicy delete=$(can A delete networkpolicies -n team-a); own RoleBinding create=$(can A create rolebindings -n team-a); list namespaces=$(can A list namespaces)"
echo "  alice (team-a): $r1"; echo "  alice (team-a): $r2"; echo "  alice (team-a): $r3"
echo "$r1 $r2 $r3" > "$WORK/s1.txt"
grep -q "own deployments=yes; other's deployments=no; other's secrets=no" "$WORK/s1.txt" && grep -q "own quota update=no; own LimitRange delete=no; patch own namespace=no" "$WORK/s1.txt" \
   && grep -q "own NetworkPolicy delete=yes; own RoleBinding create=yes; list namespaces=no" "$WORK/s1.txt" \
  && ok "admin in its namespace: the tenant cannot touch the other tenant, its quota, its LimitRange or its namespace labels, but CAN delete its NetworkPolicies and create RoleBindings" \
  || bad "RBAC: $(cat "$WORK/s1.txt")"

section "2. Quota and LimitRange, from the tenant's side"
o=$(apply_as A "$(app team-a web 8)")
echo "  alice applies a Deployment of 8 replicas with no resources set: $o"
wait_for 90 sh -c "[ \"\$(kubectl --context $CTX -n team-a get deploy web -o jsonpath='{.status.readyReplicas}')\" = 5 ]"
sleep 3
ready=$(K -n team-a get deploy web -o jsonpath='{.status.readyReplicas}/{.spec.replicas}')
ev=$(K -n team-a get events --field-selector reason=FailedCreate -o jsonpath='{.items[-1:].message}' | cut -c1-170)
res=$(K -n team-a get pod -l app=web -o jsonpath='{.items[0].spec.containers[0].resources}')
used=$(K -n team-a get resourcequota compute -o jsonpath='{.status.used}')
echo "  ready replicas: $ready; ReplicaSet event: $ev"
echo "  a pod's resources (from the LimitRange): $res"
echo "  quota used: $used"
big=$(A -n team-a run big --image=$BB --restart=Never --overrides='{"spec":{"securityContext":{"runAsNonRoot":true,"runAsUser":1000,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"c","image":"'$BB'","command":["sleep","60"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}},"resources":{"limits":{"cpu":"2"}}}]}}' 2>&1 | one | cut -c1-200)
echo "  a pod with a 2-CPU limit: $big"
lb=$(A -n team-a create service loadbalancer pub --tcp=80:8080 2>&1 | one | cut -c1-200)
echo "  a LoadBalancer Service: $lb"
[ "$ready" = 5/8 ] && echo "$ev" | grep -q "exceeded quota" && echo "$res" | grep -q '"requests":{"cpu":"100m","memory":"64Mi"}' \
   && echo "$big" | grep -q "Forbidden" && echo "$big" | grep -qi "maximum cpu usage" && echo "$lb" | grep -q "exceeded quota" \
  && ok "the Deployment was accepted but stopped at 5 of 8 pods (the refusal is an event on the ReplicaSet, not an error to the tenant); defaults came from the LimitRange; a 2-CPU limit and a LoadBalancer Service were refused" \
  || bad "quota/LimitRange: ready=$ready ev=$ev res=$res big=$big lb=$lb"

section "3. Pod Security and the namespace's own labels"
priv=$(A -n team-a run priv --image=$BB --restart=Never --overrides='{"spec":{"containers":[{"name":"c","image":"'$BB'","command":["sleep","60"],"securityContext":{"privileged":true}}]}}' 2>&1 | one | cut -c1-220)
lab=$(A label ns team-a pod-security.kubernetes.io/enforce=privileged --overwrite 2>&1 | one | cut -c1-200)
echo "  alice, a privileged pod: $priv"
echo "  alice, relabel her namespace to privileged: $lab"
echo "$priv" | grep -q 'violates PodSecurity "restricted' && echo "$lab" | grep -q "forbidden" \
  && ok "restricted Pod Security refused a privileged pod, and the tenant cannot change the namespace label that sets the level" \
  || bad "pod security: $priv / $lab"

section "4. Network: same namespace, other tenant, DNS"
K -n team-a scale deploy web --replicas=2 >/dev/null
# terminating pods still count against the quota of 5: wait until they are gone before adding the client
wait_for 90 sh -c "[ \$(kubectl --context $CTX -n team-a get pods --no-headers 2>/dev/null | wc -l) -le 2 ]"
apply_as B "$(app team-b web 2)" >/dev/null
for t in team-a team-b; do
  "$( [ $t = team-a ] && echo A || echo B )" -n $t run client --image=$BB --restart=Never --overrides='{"spec":{"terminationGracePeriodSeconds":1,"securityContext":{"runAsNonRoot":true,"runAsUser":1000,"seccompProfile":{"type":"RuntimeDefault"}},"containers":[{"name":"client","image":"'$BB'","command":["sleep","3600"],"securityContext":{"allowPrivilegeEscalation":false,"capabilities":{"drop":["ALL"]}}}]}}' >/dev/null 2>&1
done
K -n team-a wait --for=condition=Ready pod/client --timeout=90s >/dev/null; K -n team-b wait --for=condition=Ready pod/client --timeout=90s >/dev/null
K -n team-a rollout status deploy/web --timeout=90s >/dev/null; K -n team-b rollout status deploy/web --timeout=90s >/dev/null
aa=$(fetch team-a web); ab=$(fetch team-a web.team-b); ba=$(fetch team-b web.team-a)
dns=$(K -n team-a exec client -- nslookup web.team-b.svc.cluster.local 2>&1 | grep -A1 "Name:" | grep Address | one)
echo "  team-a -> web (same namespace): '$aa'"
echo "  team-a -> web.team-b: '$ab'"
echo "  team-b -> web.team-a: '$ba'"
echo "  team-a resolves web.team-b.svc.cluster.local: '$dns'"
[ "$aa" = team-a ] && echo "$ab" | grep -qi "timed out\|timeout" && echo "$ba" | grep -qi "timed out\|timeout" && echo "$dns" | grep -q "Address" \
  && ok "same-namespace traffic works, cross-tenant traffic is dropped both ways, and DNS still answers for the other tenant's Service (names are not isolated)" \
  || bad "network: aa=$aa ab=$ab ba=$ba dns=$dns"

section "5. A tenant removing its own isolation, then a guard"
# a pod in a namespace the platform did not onboard (no bundle, so no egress policy): what team-a's ingress policy is for
K create ns outside >/dev/null 2>&1
K -n outside run client --image=$BB --restart=Never --overrides='{"spec":{"terminationGracePeriodSeconds":1}}' -- sleep 3600 >/dev/null 2>&1
K -n outside wait --for=condition=Ready pod/client --timeout=90s >/dev/null
oa=$(fetch outside web.team-a)
echo "  a pod in a namespace without the bundle -> web.team-a: '$oa'"
d1=$(A -n team-a delete networkpolicy default-deny allow-same-namespace 2>&1 | one)
sleep 2
ba2=$(fetch team-b web.team-a); oa2=$(fetch outside web.team-a)
echo "  alice deletes her namespace's NetworkPolicies: $d1"
echo "  team-b -> web.team-a now: '$ba2' (team-b's own egress policy still applies)"
echo "  outside -> web.team-a now: '$oa2'"
sed "s/TENANT/team-a/g" k1/tenant.yaml > "$WORK/team-a.yaml"; K apply -f "$(winpath "$WORK/team-a.yaml")" >/dev/null
K apply -f "$(winpath "$HERE/k1/guard.yaml")" >/dev/null
sleep 3
d2=$(A -n team-a delete networkpolicy default-deny 2>&1 | one | cut -c1-260)
d3=$(A -n team-a delete rolebinding team-a-admins 2>&1 | one | cut -c1-260)
d4=$(K -n team-a label networkpolicy default-deny reviewed=yes --overwrite 2>&1 | one)
sleep 2
oa3=$(fetch outside web.team-a)
echo "  with the ValidatingAdmissionPolicy: alice deletes default-deny: $d2"
echo "  alice deletes the platform's RoleBinding for her team: $d3"
echo "  the cluster admin updates the same policy: $d4"
echo "  outside -> web.team-a: '$oa3'"
echo "$oa" | grep -qi "timed out" && echo "$d1" | grep -q deleted && echo "$ba2" | grep -qi "timed out" && [ "$oa2" = team-a ] \
   && echo "$d2" | grep -q "owned by the platform team" && echo "$d3" | grep -q "owned by the platform team" \
   && echo "$d4" | grep -q "labeled" && echo "$oa3" | grep -qi "timed out" \
  && ok "with only RBAC the tenant deleted its own NetworkPolicies and a pod outside any tenant reached its pods (team-b's egress policy still stopped team-b); a ValidatingAdmissionPolicy keyed on a label refused those deletes and the RoleBinding's for tenant groups, and let the platform's admin through" \
  || bad "guard: oa=$oa d1=$d1 ba2=$ba2 oa2=$oa2 d2=$d2 d3=$d3 d4=$d4 oa3=$oa3"

section "6. Sizing prompt SD-01 (computed; interview assumptions, not measurements)"
# 200 teams x 15 services x 3 replicas; each pod requests 0.25 CPU; 16-CPU nodes packed to 80% of requests; 3 zones
v=$(est servers 9000 0.25 16 0.8 3)
echo "  pods: 9,000; CPU requested: $(echo "$v" | js 'round(d["cores_busy"])') cores; nodes at 80% packing: $(echo "$v" | js 'd["servers"]'); to lose one of 3 zones: $(echo "$v" | js 'd["servers_to_lose_one_az"]') ($(echo "$v" | js 'd["per_az"]') per zone)"
echo "  pods per node: $(echo "$v" | js 'round(9000 / d["servers_to_lose_one_az"], 1)'); documented limits: 110 pods per node, 5,000 nodes, 150,000 pods"
[ "$(echo "$v" | js '9000 / d["servers_to_lose_one_az"] < 110 and d["servers_to_lose_one_az"] < 5000')" = True ] \
  && ok "one cluster per Region fits the documented limits: $(echo "$v" | js 'd["servers_to_lose_one_az"]') nodes and 9,000 pods (6% of 150,000); the limits do not force a split, isolation and blast radius decide it" \
  || bad "sizing: $v"

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
