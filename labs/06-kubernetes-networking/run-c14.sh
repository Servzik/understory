#!/usr/bin/env bash
# C14 lab: Ingress and Gateway API. On a two-node kind cluster: Envoy Gateway (Helm chart v1.10.0, which
# installs the Gateway API CRDs) and ingress-nginx v1.15.1 (the retired project's last release,
# c14-ingress-nginx.yaml) side by side, the same echo backends behind both. Measures: Gateway status with
# and without an address; which routes a listener admits (namespace selector, hostname); path, header
# and weight matching; cross-namespace backends and ReferenceGrant; ingress-nginx behaviours that change
# on migration (regex, Exact paths, trailing slash, path normalisation); and ingress2gateway's
# conversion of the same Ingresses, replayed against the Gateway; and TLS with a certificate in another
# namespace plus an HTTP-to-HTTPS redirect (c14-tls.yaml).
# Needs Docker, kind, kubectl, helm, and Go (to build ingress2gateway) unless ingress2gateway is on PATH.
# Deletes the cluster at the end (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c14; CTX=kind-c14; EG_VERSION=v1.10.0; I2G_VERSION=v1.2.0
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
K() { kubectl --context $CTX "$@"; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 1; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
cond() { K -n "$1" get "$2" "$3" -o jsonpath="{.status.conditions[?(@.type==\"$4\")].status}/{.status.conditions[?(@.type==\"$4\")].reason}"; }
rcond() { K -n "$1" get httproute "$2" -o jsonpath="{.status.parents[0].conditions[?(@.type==\"$3\")].status}/{.status.parents[0].conditions[?(@.type==\"$3\")].reason}"; }
rmsg() { K -n "$1" get httproute "$2" -o jsonpath="{.status.parents[0].conditions[?(@.type==\"$3\")].message}"; }
attached() { K -n infra get gateway shared -o jsonpath='{.status.listeners[?(@.name=="http")].attachedRoutes}'; }
att_is() { [ "$(attached)" = "$1" ]; }
# Listener condition $2 of listener $1 on infra/shared, as status/reason.
lcond() { K -n infra get gateway shared -o jsonpath="{.status.listeners[?(@.name==\"$1\")].conditions[?(@.type==\"$2\")].status}/{.status.listeners[?(@.name==\"$1\")].conditions[?(@.type==\"$2\")].reason}"; }
# One request from the curl pod: HTTP status only.
code() { K exec curl -- curl -s -o /dev/null -m 5 -w '%{http_code}' -H "Host: $2" "http://$1$3"; }
# Replay "host path" lines (stdin) against address $1 with host prefix $2:
# "hostpath code backend seen-path location" (- where absent).
replay() { K exec -i curl -- sh /tmp/replay.sh "$1" "${2:-}"; }

section "0. Install, versions, and Gateway status"
kind get clusters 2>/dev/null | grep -qx $CLUSTER || kind create cluster --config c14-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
T_START=$(date +%s)
CHART=out/gateway-helm-$EG_VERSION.tgz
for i in 1 2 3 4 5; do [ -s $CHART ] && break; helm pull oci://docker.io/envoyproxy/gateway-helm --version $EG_VERSION -d out >/dev/null 2>&1; done
helm status eg -n envoy-gateway-system --kube-context $CTX >/dev/null 2>&1 \
  || helm install eg $CHART -n envoy-gateway-system --create-namespace --kube-context $CTX --wait --timeout 8m >/dev/null || { bad "Envoy Gateway install"; exit 1; }
K apply -f c14-ingress-nginx.yaml >/dev/null; K -n ingress-nginx wait --for=condition=Available deploy/ingress-nginx-controller --timeout=300s >/dev/null
K apply -f c14-apps.yaml >/dev/null; K apply -f c14-gateway.yaml >/dev/null
# The ingress-nginx admission webhook can refuse objects for a few seconds after the controller is ready.
wait_for 120 sh -c "kubectl --context $CTX apply -f c14-ingress.yaml >/dev/null 2>&1" || bad "Ingress objects"
K run curl --image=curlimages/curl:8.17.0 --restart=Never --command -- sleep infinity >/dev/null 2>&1
for d in v1 v2; do K -n app rollout status deploy/$d --timeout=180s >/dev/null || bad "deploy $d"; done; K -n other rollout status deploy/legacy --timeout=180s >/dev/null || bad "deploy legacy"
K wait --for=condition=Ready pod/curl --timeout=120s >/dev/null || bad "curl pod"
cat > "$WORK/replay.sh" <<'EOF'
IP=$1; PREFIX=$2
while read -r h p; do
  [ -z "$h" ] && continue
  o=$(curl -s --path-as-is -m 5 -w '\n%{http_code} %{redirect_url}' -H "Host: $PREFIX$h" "http://$IP$p")
  c=$(echo "$o" | tail -n 1 | cut -d' ' -f1); loc=$(echo "$o" | tail -n 1 | cut -s -d' ' -f2)
  pod=$(echo "$o" | grep -o '"pod": "[a-z0-9]*' | sed 's/.*"//')
  seen=$(echo "$o" | grep -o '"path": "[^"]*' | sed 's/.*"//')
  echo "$h$p $c ${pod:--} ${seen:--} ${loc:--}"
done
EOF
K exec -i curl -- sh -c 'cat > /tmp/replay.sh' < "$WORK/replay.sh"
{
echo "  Kubernetes $(K version -o json | tr -d ' 
' | grep -o '"serverVersion":{[^}]*' | grep -o '"gitVersion":"[^"]*' | sed 's/.*"//') (node image $(docker inspect -f '{{.Config.Image}}' c14-control-plane))"
echo "  Envoy Gateway $(K -n envoy-gateway-system get deploy envoy-gateway -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'); Gateway API CRDs bundle $(K get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/bundle-version}'), channel $(K get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations.gateway\.networking\.k8s\.io/channel}')"
for c in gatewayclasses gateways httproutes grpcroutes referencegrants listenersets tlsroutes tcproutes udproutes backendtlspolicies; do
  printf '    %s: %s\n' $c "$(K get crd $c.gateway.networking.k8s.io -o jsonpath='{range .spec.versions[?(@.served==true)]}{.name}{" "}{end}' 2>/dev/null)"
done
echo "  ingress-nginx $(K -n ingress-nginx get deploy ingress-nginx-controller -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*:\(v[0-9.]*\)@.*/\1/'), IngressClass $(K get ingressclass -o jsonpath='{.items[*].metadata.name}') ($(K get ingressclass nginx -o jsonpath='{.spec.controller}'))"
} | tee "$WORK/s0.txt"
wait_for 120 sh -c "[ \"\$(kubectl --context $CTX get gatewayclass eg -o jsonpath='{.status.conditions[?(@.type==\"Accepted\")].status}')\" = True ]" || bad "GatewayClass not Accepted"
gw_reason() { [ "$(cond infra gateway shared Programmed)" = "$1" ]; }
wait_for 120 gw_reason False/AddressNotAssigned || bad "Gateway did not report AddressNotAssigned"
EGSVC=$(K -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=shared -o jsonpath='{.items[0].metadata.name}')
{
echo "  GatewayClass eg: Accepted $(cond default gatewayclass eg Accepted)"
echo "  Gateway shared, default proxy Service: $(K -n envoy-gateway-system get svc $EGSVC -o jsonpath='{.spec.type}') with external IP '$(K -n envoy-gateway-system get svc $EGSVC -o jsonpath='{.status.loadBalancer.ingress[0].ip}')'; Accepted $(cond infra gateway shared Accepted), Programmed $(cond infra gateway shared Programmed): $(K -n infra get gateway shared -o jsonpath='{.status.conditions[?(@.type=="Programmed")].message}')"
} | tee -a "$WORK/s0.txt"
K apply -f - >/dev/null <<'EOF'
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata: {name: clusterip, namespace: envoy-gateway-system}
spec: {provider: {type: Kubernetes, kubernetes: {envoyService: {type: ClusterIP}}}}
EOF
K patch gatewayclass eg --type merge -p '{"spec":{"parametersRef":{"group":"gateway.envoyproxy.io","kind":"EnvoyProxy","name":"clusterip","namespace":"envoy-gateway-system"}}}' >/dev/null
wait_for 180 gw_reason True/Programmed || bad "Gateway not Programmed with a ClusterIP Service"
GW=$(K -n infra get gateway shared -o jsonpath='{.status.addresses[0].value}'); NG=$(K -n ingress-nginx get svc ingress-nginx-controller -o jsonpath='{.spec.clusterIP}')
EGSVC=$(K -n envoy-gateway-system get svc -l gateway.envoyproxy.io/owning-gateway-name=shared -o jsonpath='{.items[0].metadata.name}')
echo "  with an EnvoyProxy (envoyService type ClusterIP) as the class's parametersRef: Service $(K -n envoy-gateway-system get svc $EGSVC -o jsonpath='{.spec.type} {.spec.clusterIP}'); Programmed $(cond infra gateway shared Programmed): $(K -n infra get gateway shared -o jsonpath='{.status.conditions[?(@.type=="Programmed")].message}'); address $GW; Envoy $(K -n envoy-gateway-system get deploy -l gateway.envoyproxy.io/owning-gateway-name=shared -o jsonpath='{.items[0].spec.template.spec.containers[?(@.name=="envoy")].image}' | sed 's/@.*//; s/.*://')" | tee -a "$WORK/s0.txt"
grep -q 'GatewayClass eg: Accepted True/Accepted' "$WORK/s0.txt" && grep -q "LoadBalancer with external IP ''.*Programmed False/AddressNotAssigned" "$WORK/s0.txt" \
  && grep -q "Service ClusterIP $GW; Programmed True/Programmed" "$WORK/s0.txt" && grep -qE 'httproutes: v1 ' "$WORK/s0.txt" \
  && ok "the class was Accepted; with a LoadBalancer Service and no load balancer the Gateway stayed Programmed=False (AddressNotAssigned); with a ClusterIP proxy Service it was Programmed with that IP as its address" \
  || bad "Gateway status"

section "1. Which routes a listener admits"
K apply -f c14-refused.yaml >/dev/null
settled() { for r in other/outsider app/wronghost app/crossns app/missing; do [ "$(rcond ${r%/*} ${r#*/} Accepted)" != / ] || return 1; done; }
wait_for 60 settled || bad "refused routes got no status"
# Routes the listener should count: every HTTPRoute whose first parent status says Accepted=True.
ACC=$(K get httproute -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}={.status.parents[0].conditions[?(@.type=="Accepted")].status}{"\n"}{end}' | grep '=True$' | sed 's/=True//' | sort | tr '\n' ' ')
wait_for 60 att_is "$(echo $ACC | wc -w)" || bad "attachedRoutes $(attached), expected $(echo $ACC | wc -w)"
A0=$(attached)
{
echo "  match (namespace app, labelled):       Accepted $(rcond app match Accepted), ResolvedRefs $(rcond app match ResolvedRefs)"
echo "  outsider (namespace other, no label):  Accepted $(rcond other outsider Accepted): $(rmsg other outsider Accepted); request: $(code $GW outsider.example.com /)"
echo "  wronghost (app.example.org):           Accepted $(rcond app wronghost Accepted): $(rmsg app wronghost Accepted); request: $(code $GW app.example.org /)"
echo "  listener http attachedRoutes: $A0 (the Accepted routes: $ACC)"
} | tee "$WORK/s1.txt"
K label ns other gateway-access=true >/dev/null; T0=$(date +%s)
admitted() { [ "$(code $GW outsider.example.com /)" = 200 ]; }; wait_for 60 admitted || bad "outsider not served after labelling"
TA=$(( $(date +%s) - T0 )); wait_for 60 att_is $((A0+1)) || bad "attachedRoutes stayed $(attached)"
echo "  after labelling namespace other: outsider Accepted $(rcond other outsider Accepted), first 200 after $TA s (1 s polling, whole seconds); attachedRoutes $(attached)" | tee -a "$WORK/s1.txt"
grep -q 'match .*Accepted True/Accepted, ResolvedRefs True/ResolvedRefs' "$WORK/s1.txt" && grep -q 'outsider (namespace other, no label):  Accepted False/NotAllowedByListeners: .*request: 404' "$WORK/s1.txt" \
  && grep -q 'wronghost .*Accepted False/NoMatchingListenerHostname: .*request: 404' "$WORK/s1.txt" \
  && grep -qE "after labelling namespace other: outsider Accepted True/Accepted, first 200 after [0-9]+ s .*attachedRoutes $((A0+1))$" "$WORK/s1.txt" \
  && ok "a route from a namespace outside the listener's selector got NotAllowedByListeners and a hostname outside *.example.com NoMatchingListenerHostname (both 404); labelling the namespace attached the route" \
  || bad "route attachment"

section "2. Matching, precedence, rewrite and weights"
printf '%s\n' "match.example.com /api/x" "match.example.com /api/health" "match.example.com /apifoo" "match.example.com /API/x" "match.example.com /old/thing" > "$WORK/q2.txt"
replay $GW < "$WORK/q2.txt" | sed 's/^/  /' | tee "$WORK/s2.txt"
echo "  match.example.com/api/x with x-canary: yes -> $(K exec curl -- curl -s -H 'Host: match.example.com' -H 'x-canary: yes' http://$GW/api/x | grep -o '"pod": "[a-z0-9]*' | sed 's/.*"//')" | tee -a "$WORK/s2.txt"
SPLIT=$(K exec curl -- sh -c "for i in \$(seq 1 1000); do curl -s -H 'Host: split.example.com' http://$GW/ | grep -o '\"pod\": \"v[12]'; done" | sed 's/.*"//' | sort | uniq -c | awk '{printf "%s %s ", $2, $1}')
echo "  split.example.com, weights 80/20, 1000 requests: $SPLIT" | tee -a "$WORK/s2.txt"
V2=$(echo "$SPLIT" | sed -n 's/.*v2 \([0-9]*\).*/\1/p')
grep -q 'match.example.com/api/x 200 v1 /api/x' "$WORK/s2.txt" && grep -q 'match.example.com/api/health 200 v2 ' "$WORK/s2.txt" \
  && grep -q 'match.example.com/apifoo 404' "$WORK/s2.txt" && grep -q 'match.example.com/API/x 404' "$WORK/s2.txt" \
  && grep -q 'match.example.com/old/thing 200 v1 /new/thing' "$WORK/s2.txt" && grep -q 'x-canary: yes -> v2' "$WORK/s2.txt" \
  && [ "${V2:-0}" -ge 150 ] && [ "${V2:-0}" -le 250 ] \
  && ok "an Exact match beat a PathPrefix, a header match beat the same prefix without one, /api did not match /apifoo, matching was case-sensitive, ReplacePrefixMatch rewrote /old to /new, and weights 80/20 gave $V2 of 1000 to v2" \
  || bad "matching"

section "3. Backends in other namespaces, and missing backends"
{
echo "  crossns (backendRef other/legacy): Accepted $(rcond app crossns Accepted), ResolvedRefs $(rcond app crossns ResolvedRefs): $(rmsg app crossns ResolvedRefs); request: $(code $GW legacy.example.com /)"
echo "  missing (backendRef nosuch):       Accepted $(rcond app missing Accepted), ResolvedRefs $(rcond app missing ResolvedRefs); request: $(code $GW missing.example.com /)"
} | tee "$WORK/s3.txt"
K apply -f - >/dev/null <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata: {name: app-routes-to-legacy, namespace: other}
spec:
  from: [{group: gateway.networking.k8s.io, kind: HTTPRoute, namespace: app}]
  to: [{group: "", kind: Service, name: legacy}]
EOF
granted() { [ "$(code $GW legacy.example.com /)" = 200 ]; }; wait_for 60 granted || bad "grant did not take effect"
echo "  after a ReferenceGrant in namespace other (from HTTPRoutes in app, to Service legacy): ResolvedRefs $(rcond app crossns ResolvedRefs); request: $(code $GW legacy.example.com /), served by $(K exec curl -- curl -s -H 'Host: legacy.example.com' http://$GW/ | grep -o '"namespace": "[a-z]*' | sed 's/.*"//')/$(K exec curl -- curl -s -H 'Host: legacy.example.com' http://$GW/ | grep -o '"pod": "[a-z]*' | sed 's/.*"//')" | tee -a "$WORK/s3.txt"
K -n other scale deploy legacy --replicas=0 >/dev/null; K -n other wait --for=delete pod -l app=legacy --timeout=120s >/dev/null
no_eps() { [ "$(code $GW legacy.example.com /)" != 200 ]; }; wait_for 60 no_eps || bad "legacy still served at 0 replicas"
echo "  legacy scaled to 0 replicas (Service exists, no ready endpoints): request $(code $GW legacy.example.com /), ResolvedRefs $(rcond app crossns ResolvedRefs)" | tee -a "$WORK/s3.txt"
grep -q 'crossns .*Accepted True/Accepted, ResolvedRefs False/RefNotPermitted: .*request: 500' "$WORK/s3.txt" && grep -q 'no ready endpoints): request 503, ResolvedRefs True/ResolvedRefs' "$WORK/s3.txt" \
  && grep -q 'missing .*Accepted True/Accepted, ResolvedRefs False/BackendNotFound; request: 500' "$WORK/s3.txt" \
  && grep -q 'after a ReferenceGrant .*ResolvedRefs True/ResolvedRefs; request: 200, served by other/legacy' "$WORK/s3.txt" \
  && ok "a backend in another namespace was refused (RefNotPermitted, 500) until the target namespace granted it; a missing Service gave BackendNotFound and 500, with the route still Accepted; a Service with no ready endpoints gave 503" \
  || bad "cross-namespace references"

section "4. The same requests through ingress-nginx and the Gateway"
cat > "$WORK/q4.txt" <<'EOF'
regex.example.com /ABC
regex.example.com /abc
regex.example.com /abcdef
regex.example.com /ab
shared.example.com /v12
shared.example.com /Header
shared.example.com /headers
shared.example.com /HEADER
slash.example.com /my-path/
slash.example.com /my-path
plain.example.com /api/x
plain.example.com /static/../api/x
plain.example.com //api/x
EOF
replay $NG < "$WORK/q4.txt" > "$WORK/ng.txt"; replay $GW < "$WORK/q4.txt" > "$WORK/gw.txt"
NQ=$(grep -c . "$WORK/q4.txt"); [ "$(grep -c . "$WORK/ng.txt")" = $NQ ] && [ "$(grep -c . "$WORK/gw.txt")" = $NQ ] || bad "replay returned a different number of lines than requests"
paste -d'|' "$WORK/ng.txt" "$WORK/gw.txt" | awk -F'|' '{split($1, n, " "); split($2, g, " "); printf "  %-36s ingress-nginx: %s %s %-16s %-36s gateway: %s %s %s %s\n", n[1], n[2], n[3], n[4], n[5], g[2], g[3], g[4], g[5]}' | tee "$WORK/s4.txt"
echo "  ingress-nginx's generated locations for shared.example.com: $(K -n ingress-nginx exec deploy/ingress-nginx-controller -- sh -c 'nginx -T 2>/dev/null' | awk '/server_name "shared.example.com"/ {on=1} on && /server_name "/ && !/shared/ {on=0} on && /^\t\tlocation / {sub(/^\t\t/, ""); sub(/ \{$/, ""); printf "%s; ", $0}')" | tee -a "$WORK/s4.txt"
V1IP=$(K -n app get svc v1 -o jsonpath='{.spec.clusterIP}')
echo "  ingress-nginx access log for it: $(K -n ingress-nginx logs deploy/ingress-nginx-controller --tail=500 | grep -F '"GET /static/../api/x HTTP/1.1"' | tail -1 | grep -o '"GET .*' | sed 's/"[^"]*" "[^"]*" //')" | tee -a "$WORK/s4.txt"
echo "  the echo backend asked directly for /static/../api/x: $(K exec curl -- curl -s --path-as-is -o /dev/null -w '%{http_code} Location %{redirect_url}' http://$V1IP:8080/static/../api/x)" | tee -a "$WORK/s4.txt"
row() { grep "^  $1 " "$WORK/s4.txt"; }
row regex.example.com/abcdef | grep -q 'ingress-nginx: 200 v1 /abcdef .*gateway: 404' && row regex.example.com/ABC | grep -q 'gateway: 200 v1 /ABC' \
  && row regex.example.com/abc | grep -q 'ingress-nginx: 200 v1 /abc .*gateway: 404' \
  && row shared.example.com/headers | grep -q 'ingress-nginx: 200 v2 /headers .*gateway: 404' && row shared.example.com/HEADER | grep -q 'ingress-nginx: 200 v2' \
  && row shared.example.com/Header | grep -q 'gateway: 200 v2 /Header' && grep -q 'location ~\* "^/Header"' "$WORK/s4.txt" \
  && row slash.example.com/my-path | grep -q 'ingress-nginx: 301 - - *http://slash.example.com/my-path/ .*gateway: 404' \
  && row 'plain.example.com//api/x' | grep -q 'ingress-nginx: 200 v1 //api/x .*gateway: 200 v1 /api/x' \
  && row 'plain.example.com/static/../api/x' | grep -q 'ingress-nginx: 307 .*gateway: 200 v1 /api/x' && grep -q 'asked directly for /static/../api/x: 307 Location http://.*/api/x' "$WORK/s4.txt" \
  && grep -qE 'access log for it: "GET /static/\.\./api/x HTTP/1.1" 307 .*\[app-v1-8080\]' "$WORK/s4.txt" \
  && ok "ingress-nginx matched regex paths as case-insensitive prefixes (the Gateway refused /abc as well as /abcdef), turned another Ingress's Exact /Header into the regex ~* ^/Header because the host had use-regex, redirected /my-path to /my-path/, and sent /static/../api/x unnormalised to v1 (its access log shows the upstream and the backend's 307); the Gateway matched exactly, returned 404 for each of those, and forwarded normalised paths" \
  || bad "ingress-nginx versus Gateway API"

section "5. ingress2gateway on the same Ingresses"
I2G=$(command -v ingress2gateway || true)
if [ -z "$I2G" ]; then
  [ -x out/bin/ingress2gateway ] || [ -x out/bin/ingress2gateway.exe ] || GOBIN="$(cygpath -w "$HERE/out/bin" 2>/dev/null || echo "$HERE/out/bin")" go install github.com/kubernetes-sigs/ingress2gateway@$I2G_VERSION >/dev/null 2>&1
  I2G=$(ls out/bin/ingress2gateway* 2>/dev/null | head -1)
fi
if [ -z "$I2G" ]; then bad "ingress2gateway not available (needs Go or ingress2gateway on PATH)"; else
"$I2G" print --input-file c14-ingress.yaml --providers=ingress-nginx --no-color > out/c14-i2g.yaml 2> out/c14-i2g.log; RC=$?
echo "  ingress2gateway $(go version -m "$I2G" 2>/dev/null | awk '$1=="mod" {print $3}') (built from $(go version -m "$I2G" 2>/dev/null | awk '$1=="path" {print $2}')) exit $RC; $(grep -c 'kind: HTTPRoute' out/c14-i2g.yaml) HTTPRoutes, $(grep -c 'kind: Gateway$' out/c14-i2g.yaml) Gateway (class $(grep -m1 gatewayClassName out/c14-i2g.yaml | awk '{print $2}'))" | tee "$WORK/s5.txt"
echo "  notices:" | tee -a "$WORK/s5.txt"
grep -E '^│  ' out/c14-i2g.log | grep -v 'source:\|object:' | sed 's/^│  /    /' | sort | uniq -c | sed 's/^ */    /' | tee -a "$WORK/s5.txt"
echo "  translated paths: $(grep -A2 'path:' out/c14-i2g.yaml | grep -E 'type:|value:' | awk '{printf "%s ", $2} /value/ {printf "; "}')" | tee -a "$WORK/s5.txt"
echo "  added rules: $(grep -B1 -A6 'requestRedirect' out/c14-i2g.yaml | grep -E 'replaceFullPath|statusCode' | tr -s ' ' | tr '\n' ' ')$(grep -q 'type: CORS' out/c14-i2g.yaml && echo '; a CORS filter')" | tee -a "$WORK/s5.txt"
# Attach the converted routes to the lab's Gateway under i2g- hostnames, then replay section 4's requests.
awk 'BEGIN {RS="---\n"} !/\nkind: Gateway\n/ && NF {printf "---\n%s", $0}' out/c14-i2g.yaml \
  | sed -e 's/^  - name: nginx$/  - name: shared\n    namespace: infra/' -e 's/^  - \([a-z]*\.example\.com\)$/  - i2g-\1/' -e 's/^  name: \(.*\)$/  name: i2g-\1/' > out/c14-i2g-attached.yaml
[ "$(grep -c '^    namespace: infra$' out/c14-i2g-attached.yaml)" = "$(grep -c '^kind: HTTPRoute$' out/c14-i2g-attached.yaml)" ] && [ "$(grep -c '^  - i2g-' out/c14-i2g-attached.yaml)" -ge 4 ] \
  || bad "the converted routes were not rewritten to attach to infra/shared (did ingress2gateway's output format change?)"
K apply -f out/c14-i2g-attached.yaml > "$WORK/apply.txt" 2>&1 || cat "$WORK/apply.txt"
i2g_ready() { [ "$(code $GW i2g-plain.example.com /api/x)" = 200 ] && [ "$(code $GW i2g-slash.example.com /my-path/)" = 200 ]; }; wait_for 60 i2g_ready || bad "converted routes not serving"
replay $GW i2g- < "$WORK/q4.txt" > "$WORK/i2g.txt"; [ "$(grep -c . "$WORK/i2g.txt")" = $NQ ] || bad "replay of converted routes returned a different number of lines"
echo "  converted routes Accepted: $(for r in $(K -n app get httproute -o name | grep i2g-); do K -n app get $r -o jsonpath='{.status.parents[0].conditions[?(@.type=="Accepted")].status} '; done)" | tee -a "$WORK/s5.txt"
paste -d'|' "$WORK/ng.txt" "$WORK/i2g.txt" | awk -F'|' '{split($1, n, " "); split($2, g, " "); sub(/\/\/i2g-/, "//", g[5]); same = (n[2]==g[2] && n[3]==g[3] && n[4]==g[4] && n[5]==g[5]) ? "same" : "DIFFERENT"; printf "  %-36s ingress-nginx: %s %s %-14s %-34s converted: %s %s %-12s %-34s %s\n", n[1], n[2], n[3], n[4], n[5], g[2], g[3], g[4], g[5], same}' | tee -a "$WORK/s5.txt"
DIFF=$(grep -c ' DIFFERENT$' "$WORK/s5.txt")
pre() { K exec curl -- curl -s -o /dev/null -D - -X OPTIONS -H "Host: $2" -H 'Origin: https://web.test' -H 'Access-Control-Request-Method: PUT' "http://$1/api/x" | tr -d '\r' | awk 'NR==1 {printf "%s", $2} tolower($1) ~ /^access-control-allow-(origin|credentials|methods):/ {h=tolower($1); sub(/^[^:]*: */, ""); printf "; %s %s", h, $0}'; }
NGC=$(pre $NG plain.example.com); GWC=$(pre $GW i2g-plain.example.com)
echo "  CORS preflight (OPTIONS /api/x, Origin https://web.test): ingress-nginx $NGC; converted route $GWC" | tee -a "$WORK/s5.txt"
echo "  $DIFF of $(grep -c . "$WORK/q4.txt") requests answered differently" | tee -a "$WORK/s5.txt"
grep -q 'proxy-body-size' "$WORK/s5.txt" && grep -q 'URL normalization' "$WORK/s5.txt" && grep -q 'RegularExpression (?i)/Header.\*' "$WORK/s5.txt" \
  && grep -q 'replaceFullPath: /my-path/ .*statusCode: 301' "$WORK/s5.txt" \
  && grep -q '^  shared.example.com/headers .* same$' "$WORK/s5.txt" && grep -q '^  regex.example.com/abcdef .* same$' "$WORK/s5.txt" && grep -q '^  slash.example.com/my-path .* same$' "$WORK/s5.txt" \
  && grep -q '^  plain.example.com//api/x .* DIFFERENT$' "$WORK/s5.txt" \
  && echo "$NGC" | grep -q '^204' && echo "$NGC" | grep -qE 'access-control-allow-origin: \*(;|$)' && echo "$NGC" | grep -qE 'access-control-allow-credentials: true(;|$)' \
  && echo "$GWC" | grep -qE '^20[04]' && echo "$GWC" | grep -qE 'access-control-allow-origin: https://web.test(;|$)' && echo "$GWC" | grep -qE 'access-control-allow-credentials: true(;|$)'   && ok "ingress2gateway kept ingress-nginx's matching (case-insensitive regex with .*, an explicit 301 for the trailing slash) and warned about what it could not carry (proxy-body-size, URL normalisation); replayed, $DIFF of $NQ requests still answered differently (status, backend, path seen, redirect target), all from path normalisation; the CORS preflight changed from '*' with credentials (which browsers refuse) to echoing the caller's origin with credentials" \
  || bad "ingress2gateway"
fi

section "6. TLS: a certificate in another namespace, and HTTP to HTTPS"
WW=$(cygpath -w "$WORK" 2>/dev/null || echo "$WORK")   # native openssl and kubectl on Windows cannot use /tmp paths
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WW/tls.key" -out "$WW/tls.crt" -days 2 -subj "/CN=secure.example.com" -addext "subjectAltName=DNS:secure.example.com" >/dev/null 2>&1 || bad "openssl"
K -n app create secret tls secure-cert --cert="$WW/tls.crt" --key="$WW/tls.key" >/dev/null || bad "TLS Secret"
K apply -f c14-tls.yaml >/dev/null
K -n infra patch gateway shared --type json -p '[{"op":"add","path":"/spec/listeners/-","value":{"name":"https","protocol":"HTTPS","port":443,"hostname":"*.example.com","tls":{"mode":"Terminate","certificateRefs":[{"kind":"Secret","name":"secure-cert","namespace":"app"}]},"allowedRoutes":{"namespaces":{"from":"Selector","selector":{"matchLabels":{"gateway-access":"true"}}}}}}]' >/dev/null
lstatus() { [ "$(lcond https ResolvedRefs)" != / ]; }; wait_for 60 lstatus || bad "https listener has no status"; sleep 3
tls_get() { K exec curl -- curl -sk -v -m 5 -w '
HTTPCODE %{http_code} %{http_version}
' --resolve secure.example.com:443:$GW https://secure.example.com/x 2>&1 | awk '/subject:/ {sub(/.*subject: /, ""); s=$0} /^HTTPCODE / && $2 != "000" {c=$2 " (HTTP/" $3 ")"} /"pod":/ {gsub(/[",]/, ""); p=$2} END {printf "%s %s %s", c ? c : "no-response", s ? s : "-", p ? p : "-"}'; }
{
echo "  listener https with certificateRefs app/secure-cert, no grant: ResolvedRefs $(lcond https ResolvedRefs): $(K -n infra get gateway shared -o jsonpath='{.status.listeners[?(@.name=="https")].conditions[?(@.type=="ResolvedRefs")].message}'); Programmed $(lcond https Programmed); Gateway Programmed $(cond infra gateway shared Programmed); HTTPS request: $(tls_get)"
} | tee "$WORK/s6.txt"
K apply -f - >/dev/null <<'EOF'
apiVersion: gateway.networking.k8s.io/v1
kind: ReferenceGrant
metadata: {name: infra-gateways-to-cert, namespace: app}
spec:
  from: [{group: gateway.networking.k8s.io, kind: Gateway, namespace: infra}]
  to: [{group: "", kind: Secret, name: secure-cert}]
EOF
tls_ok() { tls_get | grep -q '^200 '; }; wait_for 60 tls_ok || bad "HTTPS not served after the grant"
{
echo "  after a ReferenceGrant in app (from Gateways in infra, to Secret secure-cert): ResolvedRefs $(lcond https ResolvedRefs), Programmed $(lcond https Programmed); HTTPS request: $(tls_get)"
echo "  plain HTTP to secure.example.com/x (route on sectionName http with a RequestRedirect): $(code $GW secure.example.com /x) $(K exec curl -- curl -s -o /dev/null -m 5 -w '%{redirect_url}' -H 'Host: secure.example.com' http://$GW/x)"
echo "  listeners' attachedRoutes: $(K -n infra get gateway shared -o jsonpath='{range .status.listeners[*]}{.name}={.attachedRoutes} {end}')"
} | tee -a "$WORK/s6.txt"
grep -q 'no grant: ResolvedRefs False/RefNotPermitted' "$WORK/s6.txt" && grep -qE 'no grant: .*HTTPS request: (no-response|000)' "$WORK/s6.txt" \
  && grep -q 'after a ReferenceGrant .*ResolvedRefs True/ResolvedRefs, Programmed True/Programmed; HTTPS request: 200 (HTTP/[0-9.]*) CN=secure.example.com v1' "$WORK/s6.txt" \
  && grep -q 'RequestRedirect): 301 https://secure.example.com/x' "$WORK/s6.txt" \
  && ok "a listener certificate in another namespace was refused (RefNotPermitted) until that namespace granted Gateways in infra access to the Secret; then HTTPS served the certificate, and plain HTTP redirected to HTTPS" \
  || bad "TLS"

echo; echo "  total time after the cluster existed: $(( $(date +%s) - T_START )) s"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
