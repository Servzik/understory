#!/usr/bin/env bash
# C12 lab: Services and their dataplanes. Two kind clusters in turn:
#   c12      kindnet and kube-proxy (iptables mode, kind's default; switched to nftables in section 5):
#            the rules for a ClusterIP, how connections spread, conntrack, a live connection when its
#            endpoint goes, NodePort traffic policies and the client IP, internalTrafficPolicy, session
#            affinity, a Service with no endpoints, and 1,000 Services in iptables and nftables modes;
#   c12-kpr  no kube-proxy, Cilium with kubeProxyReplacement: no rules, translation at the socket.
# Needs Docker, kind, kubectl and helm (network access to the Cilium chart and images). Deletes the
# clusters at the end (KEEP_CLUSTER=1 keeps them).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
NS=c12; SHOOT=nicolaka/netshoot:v0.9; CURL=curlimages/curl:8.11.1; CILIUM_VERSION=1.20.4
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || for c in c12 c12-kpr; do kind delete cluster --name $c >/dev/null 2>&1; done; rm -rf "$WORK"; }
trap cleanup EXIT
newcluster() { kind get clusters 2>/dev/null | grep -qx "$1" && kind delete cluster --name "$1" >/dev/null 2>&1
  kind create cluster --config "$2" ${3:-} >/dev/null 2>&1 || { bad "kind cluster $1"; exit 1; }; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 1; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
# 1..n requests from the client pod to URL, one connection each; prints "count pod" lines on one line.
spread() { k exec client -- sh -c "for i in \$(seq 1 $2); do curl -s --max-time 2 $1 || echo FAIL; echo; done | sort | uniq -c" | tr -s ' ' | tr '\n' ';'; }
nat() { docker exec c12-worker iptables-save -t nat; }
kpm() { docker exec c12-worker sh -c "curl -s 127.0.0.1:10249/metrics" | grep -E "^$1\{ip_family=\"IPv4\"" | awk '{print $2}'; }
docker pull -q $SHOOT >/dev/null 2>&1; docker pull -q $CURL >/dev/null 2>&1

########################################################################################################
section "1. A ClusterIP Service in iptables mode"
newcluster c12 c12-kind.yaml "--wait 180s"
CTX=kind-c12; k() { kubectl --context $CTX -n $NS "$@"; }; kubectl --context $CTX wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
MODE=$(kubectl --context $CTX -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | awk '/^mode:/ {print $2}')
echo "  kube-proxy $(kubectl --context $CTX -n kube-system get ds kube-proxy -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'), mode '$MODE' ($(kubectl --context $CTX -n kube-system logs ds/kube-proxy 2>/dev/null | grep -o 'Using [a-z]* Proxier' | head -1)); node: $(docker exec c12-worker iptables --version)" | tee "$WORK/s1.txt"
kubectl --context $CTX create ns $NS >/dev/null; k apply -f c12-app.yaml >/dev/null
k rollout status deploy/web --timeout=300s >/dev/null; k wait --for=condition=Ready pod/client --timeout=300s >/dev/null
CIP=$(k get svc web -o jsonpath='{.spec.clusterIP}')
echo "  Service web $CIP:80 -> EndpointSlice: $(k get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[0].endpoints[*]}{.addresses[0]}@{.nodeName} {end}')" | tee -a "$WORK/s1.txt"
SVC=$(nat | grep '"c12/web:http cluster IP"' | grep -oE 'KUBE-SVC-[A-Z0-9]+' | head -1)
nat | grep -- "-A KUBE-SERVICES -d $CIP/32" | sed 's/^/  /' | tee -a "$WORK/s1r.txt"
nat | grep -- "-A $SVC " | sed 's/^/  /' | tee -a "$WORK/s1r.txt"
SEP=$(nat | grep -- "-A $SVC " | grep -oE 'KUBE-SEP-[A-Z0-9]+' | head -1); nat | grep -- "-A $SEP " | sed 's/^/  /' | tee -a "$WORK/s1r.txt"
echo "  300 connections from the client: $(spread http://$CIP/hostname 300)" | tee -a "$WORK/s1.txt"
k exec client -- curl -s -o /dev/null http://$CIP/hostname
echo "  conntrack on c12-worker: $(docker run --rm --privileged --net container:c12-worker $SHOOT conntrack -L -d $CIP 2>/dev/null | head -1)" | tee -a "$WORK/s1.txt"
k exec client -- sh -c "timeout 6 tcpdump -i eth0 -n -c 2 'tcp[tcpflags] & tcp-syn != 0' 2>/dev/null & sleep 1; curl -s -o /dev/null http://$CIP/hostname; wait" | sed 's/^/  in the client pod: /' | tee -a "$WORK/s1.txt"
MIN=$(grep -o '300 connections from the client: .*' "$WORK/s1.txt" | grep -oE ' [0-9]+ web-' | awk '{print $1}' | sort -n | head -1)
[ "$MODE" = iptables ] && grep -q 'probability 0.33333333349 -j KUBE-SEP' "$WORK/s1r.txt" && grep -q 'probability 0.50000000000 -j KUBE-SEP' "$WORK/s1r.txt" \
  && grep -q 'DNAT --to-destination 10.244' "$WORK/s1r.txt" && [ "$(grep -o '300 connections from the client: .*' "$WORK/s1.txt" | grep -oE ' [0-9]+ web-' | wc -l)" = 3 ] && [ "${MIN:-0}" -ge 60 ] \
  && grep -qE "conntrack on c12-worker: tcp .* dst=$CIP .* src=10\.244\.[0-9.]+ dst=" "$WORK/s1.txt" && grep -q "in the client pod: .* > $CIP.80: Flags \[S\]" "$WORK/s1.txt" \
  && ok "kind runs kube-proxy in iptables mode; the Service chain picks an endpoint with probabilities 1/3, then 1/2, then the rest, and DNATs to it; 300 connections spread over all three pods (smallest share $MIN); conntrack keeps the ClusterIP and the chosen pod for each connection; inside the client pod the packets still say ClusterIP" \
  || bad "ClusterIP in iptables mode"

section "2. A live connection when its endpoint is removed"
k exec client -- sh -c "rm -f /tmp/o; setsid sh -c '(while :; do printf \"GET /hostname HTTP/1.1\\r\\nHost: x\\r\\n\\r\\n\"; sleep 1; done) | nc $CIP 80 > /tmp/o 2>&1' < /dev/null > /dev/null 2>&1 &"
sleep 4; names() { k exec client -- sh -c "grep -aoE 'web-[a-z0-9]+-[a-z0-9]{5}' /tmp/o"; }
B=$(names | head -1); echo "  a keep-alive connection, one request a second, landed on $B" | tee "$WORK/s2.txt"
k label pod "$B" app=web-out --overwrite >/dev/null
gone_ep() { ! k get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name} {end}' | grep -qw "$B"; }; wait_for 30 gone_ep
BIP=$(k get pod "$B" -o jsonpath='{.status.podIP}')
gone_rule() { ! nat | grep -- "-A $SVC " | grep -q "$BIP:8080"; }; wait_for 30 gone_rule
echo "  c12-worker's rules for web no longer contain $BIP:8080: $(gone_rule && echo yes || echo no)" | tee -a "$WORK/s2.txt"
N0=$(names | wc -l); sleep 8; N1=$(names | wc -l)
echo "  $B relabelled out of the Service (still running): endpoints now $(k get endpointslice -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.targetRef.name} {end}')" | tee -a "$WORK/s2.txt"
SRCS=$(names | tr -d '\r' | sort -u); NSRC=$(echo "$SRCS" | grep -c .)
echo "  the old connection: $N0 -> $N1 responses in 8 s, from $NSRC pod(s): $(echo $SRCS)" | tee -a "$WORK/s2.txt"
echo "  60 new connections: $(spread http://$CIP/hostname 60)" | tee -a "$WORK/s2.txt"
k exec client -- sh -c 'pkill nc; true'; k delete pod "$B" --now >/dev/null 2>&1; k rollout status deploy/web --timeout=120s >/dev/null
[ "$N1" -ge $((N0 + 5)) ] && [ "$NSRC" = 1 ] && [ "$SRCS" = "$B" ] && ! grep -q "60 new connections: .*$B" "$WORK/s2.txt" \
  && grep -qE 'endpoints now (web-[a-z0-9-]+ ){3}' "$WORK/s2.txt" && grep -q 'no longer contain .*: yes' "$WORK/s2.txt" \
  && ok "removing the endpoint changed only the rules: the established connection kept being served by $B through its conntrack entry, while new connections went to the others (and the ReplicaSet, which released the pod when its labels stopped matching, created a replacement)" \
  || bad "live connection"

section "3. NodePort: externalTrafficPolicy Cluster and Local"
NODE_W=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' c12-worker); NODE_CP=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' c12-control-plane)
GWW=$(kubectl --context $CTX get node c12-worker -o jsonpath='{.spec.podCIDR}' | sed 's#0/24$#1#')
# From one container outside the cluster: its own address, then the client address the pod reports for
# 20 requests to each node's NodePort (distinct values with counts).
probe() { docker run --rm --network kind --entrypoint sh $CURL -c "echo self=\$(hostname -i); for n in $NODE_W $NODE_CP; do echo \"via \$n: \$(for i in \$(seq 1 20); do r=\$(curl -s --max-time 2 http://\$n:30080/clientip); if [ -n \"\$r\" ]; then echo \"\${r%%:*}\"; else echo FAILED; fi; done | sort | uniq -c | tr -s ' ' | tr '\n' ',')\"; done"; }
echo "  web pods on: $(k get pods -l app=web -o jsonpath='{range .items[*]}{.spec.nodeName} {end}'); c12-worker ($NODE_W, pod-network gateway $GWW) has a web pod, c12-control-plane ($NODE_CP) none" | tee "$WORK/s3.txt"
for p in Cluster Local; do
  k patch svc web-np -p "{\"spec\":{\"externalTrafficPolicy\":\"$p\"}}" >/dev/null; sleep 4
  probe | sed "s/^/  $p: /" | tee -a "$WORK/s3.txt"
done
echo "  healthCheckNodePort of the NodePort Service with Local: '$(k get svc web-np -o jsonpath='{.spec.healthCheckNodePort}')'" | tee -a "$WORK/s3.txt"
SELF=$(grep -m1 'Local: self=' "$WORK/s3.txt" | sed 's/.*self=//' | tr -d ' ')
CLW=$(grep "Cluster: via $NODE_W:" "$WORK/s3.txt"); CLC=$(grep "Cluster: via $NODE_CP:" "$WORK/s3.txt"); LOW=$(grep "Local: via $NODE_W:" "$WORK/s3.txt"); LOC=$(grep "Local: via $NODE_CP:" "$WORK/s3.txt")
seen() { echo "$1" | sed 's/.*: //' | tr ',' '\n' | awk 'NF==2 {print $2}' | sort -u | tr '\n' ' '; }
OK3=1
for a in $(seen "$CLW"); do [ "$a" = "$NODE_W" ] || [ "$a" = "$GWW" ] || OK3=0; done
for a in $(seen "$CLC"); do [ "$a" = "$NODE_CP" ] || OK3=0; done
[ "$(seen "$LOW" | tr -d ' ')" = "$SELF" ] || OK3=0
[ "$(seen "$LOC" | tr -d ' ')" = FAILED ] || OK3=0
[ -n "$SELF" ] && [ "$OK3" = 1 ] && grep -q "healthCheckNodePort .*: ''" "$WORK/s3.txt" \
  && ok "Cluster: the pod saw a node address, never the client: via c12-worker its pod-network gateway $GWW when the local pod was picked, the node IP $NODE_W when a remote pod was; via the control plane its IP $NODE_CP; Local: every request showed the client's own $SELF, and the node with no endpoint answered none; a NodePort Service gets no healthCheckNodePort" \
  || bad "externalTrafficPolicy"

section "4. internalTrafficPolicy, session affinity, a Service with no endpoints"
echo "  web pods: $(k get pods -l app=web -o jsonpath='{range .items[*]}{.metadata.name}@{.spec.nodeName} {end}'); client on c12-worker" | tee "$WORK/s4.txt"
LOCALPODS=$(k get pods -l app=web --field-selector spec.nodeName=c12-worker -o jsonpath='{.items[*].metadata.name}')
k patch svc web -p '{"spec":{"internalTrafficPolicy":"Local"}}' >/dev/null; sleep 3
echo "  internalTrafficPolicy Local, 30 connections: $(spread http://$CIP/hostname 30)" | tee -a "$WORK/s4.txt"
k patch svc web -p '{"spec":{"internalTrafficPolicy":"Cluster"}}' >/dev/null
all3() { [ "$(nat | grep -- "-A $SVC " | grep -c 'DNAT\|KUBE-SEP')" -ge 3 ]; }; wait_for 30 all3; sleep 2
echo "  back to Cluster, no affinity, 30 connections: $(spread http://$CIP/hostname 30)" | tee -a "$WORK/s4.txt"
k patch svc web -p '{"spec":{"sessionAffinity":"ClientIP"}}' >/dev/null
aff_on() { nat | grep -- "-A $SVC " | grep -q 'recent'; }; wait_for 30 aff_on; sleep 1
echo "  sessionAffinity ClientIP (timeout $(k get svc web -o jsonpath='{.spec.sessionAffinityConfig.clientIP.timeoutSeconds}') s), 30 connections: $(spread http://$CIP/hostname 30)" | tee -a "$WORK/s4.txt"
echo "  affinity rule: $(nat | grep -m1 -- "-A $SVC .*recent" | grep -o 'recent.*' | cut -c1-140)" | tee -a "$WORK/s4.txt"
k patch svc web -p '{"spec":{"sessionAffinity":"None"}}' >/dev/null
k create svc clusterip empty --tcp=80:8080 >/dev/null; sleep 3; EIP=$(k get svc empty -o jsonpath='{.spec.clusterIP}')
echo "  Service with no endpoints: $(k exec client -- curl -sS --max-time 3 -o /dev/null -w '%{time_total}' http://$EIP/ 2>&1 | tr '\n' ' ')" | tee -a "$WORK/s4.txt"
echo "  its rule (filter table): $(docker exec c12-worker iptables-save -t filter | grep 'c12/empty' | grep -o '\-m comment.*' | head -1)" | tee -a "$WORK/s4.txt"
ITP=$(grep 'internalTrafficPolicy Local' "$WORK/s4.txt"); AFF=$(grep 'sessionAffinity ClientIP' "$WORK/s4.txt")
OKITP=1; for pn in $(echo "$ITP" | grep -oE 'web-[a-z0-9]+-[a-z0-9]{5}'); do echo " $LOCALPODS " | grep -q " $pn " || OKITP=0; done
[ "$OKITP" = 1 ] && [ -n "$LOCALPODS" ] && [ "$(grep 'no affinity, 30 connections' "$WORK/s4.txt" | grep -oE 'web-[a-z0-9]+-[a-z0-9]{5}' | wc -l)" = 3 ] && [ "$(echo "$AFF" | grep -oE 'web-[a-z0-9]+-[a-z0-9]{5}' | wc -l)" = 1 ] && echo "$AFF" | grep -q 'timeout 10800 s' \
  && grep -q 'affinity rule: recent.*rcheck' "$WORK/s4.txt" && grep -q 'affinity rule: recent.*10800' "$WORK/s4.txt" && grep -q "Couldn't connect to server" "$WORK/s4.txt" && grep -q 'has no endpoints" -m tcp --dport 80 -j REJECT --reject-with icmp-port-unreachable' "$WORK/s4.txt" \
  && ok "internalTrafficPolicy Local kept every connection on the client's node; without affinity 30 connections reached all three pods, with ClientIP affinity all 30 went to one (an iptables 'recent' match, 10800 s by default); a Service with no endpoints is a REJECT rule, so connections fail at once instead of timing out" \
  || bad "traffic policy, affinity, no endpoints"
k delete svc empty >/dev/null

section "5. 1,000 Services: iptables, then nftables"
for i in $(seq 1 1000); do printf 'apiVersion: v1\nkind: Service\nmetadata: {name: s%04d, namespace: %s}\nspec: {selector: {app: web}, ports: [{port: 80, targetPort: 8080}]}\n---\n' $i $NS; done > out/c12-1000.yaml
routed() { [ "$(nat | grep -cE '^-A KUBE-SERVICES -d .* -m comment --comment "c12/s[0-9]{4} cluster IP"')" -ge 1000 ]; }
T0=$(date +%s); k apply -f out/c12-1000.yaml >/dev/null 2>&1; TA=$(( $(date +%s) - T0 )); wait_for 300 routed; TR=$(( $(date +%s) - T0 ))
ES=$(k get endpointslice -o jsonpath='{range .items[*]}{.metadata.labels.kubernetes\.io/service-name} {.metadata.creationTimestamp}{"\n"}{end}' | awk '$1 ~ /^s[0-9]{4}$/ {print $2}' | sort)
ESN=$(echo "$ES" | grep -c .); ES1=$(date -d "$(echo "$ES" | head -1)" +%s); ES2=$(date -d "$(echo "$ES" | tail -1)" +%s)
echo "  applied in $TA s; all 1,000 had KUBE-SERVICES rules $TR s after the apply started; their $ESN EndpointSlices were created over $((ES2 - ES1)) s, about $(awk -v n=$ESN -v d=$((ES2 - ES1)) 'BEGIN{ if (d>0) printf "%.0f", n/d; else print "?" }') per second" | tee "$WORK/s5.txt"
kubectl --context $CTX -n kube-system rollout restart ds/kube-proxy >/dev/null; kubectl --context $CTX -n kube-system rollout status ds/kube-proxy --timeout=120s >/dev/null
synced() { [ "$(kpm kubeproxy_sync_full_proxy_rules_duration_seconds_count)" = 1 ]; }; wait_for 120 synced; sleep 10
echo "  iptables: $(nat | wc -l) nat lines ($(nat | grep -c '^-A KUBE-SERVICES') in KUBE-SERVICES, checked in order); kube-proxy's full resync after a restart: $(kpm kubeproxy_sync_full_proxy_rules_duration_seconds_sum) s (count $(kpm kubeproxy_sync_full_proxy_rules_duration_seconds_count))" | tee -a "$WORK/s5.txt"
kubectl --context $CTX -n kube-system get cm kube-proxy -o yaml | sed 's/^    mode: iptables$/    mode: nftables/' | kubectl --context $CTX apply -f - >/dev/null 2>&1
kubectl --context $CTX -n kube-system rollout restart ds/kube-proxy >/dev/null; kubectl --context $CTX -n kube-system rollout status ds/kube-proxy --timeout=120s >/dev/null
wait_for 120 synced; sleep 10
NFT=$(docker exec c12-worker nft list table ip kube-proxy)
echo "  nftables ($(kubectl --context $CTX -n kube-system logs ds/kube-proxy 2>/dev/null | grep -o 'Using [a-z]* Proxier' | head -1)): $(echo "$NFT" | wc -l) lines in table ip kube-proxy; service-ips map elements: $(docker exec c12-worker nft list map ip kube-proxy service-ips | grep -c ' : goto '); iptables KUBE- nat rules left: $(nat | grep -c '^-A KUBE-'); full resync: $(kpm kubeproxy_sync_full_proxy_rules_duration_seconds_sum) s (count $(kpm kubeproxy_sync_full_proxy_rules_duration_seconds_count))" | tee -a "$WORK/s5.txt"
CH=$(docker exec c12-worker nft list map ip kube-proxy service-ips | grep "$CIP . tcp . 80 " | grep -oE 'service-[A-Za-z0-9/_-]+')
echo "  web in nftables: $(docker exec c12-worker nft list map ip kube-proxy service-ips | grep "$CIP . tcp . 80 " | tr -s ' \t' ' '); $(docker exec c12-worker nft list chain ip kube-proxy $CH | grep -o 'dnat ip to numgen random mod 3 .*')" | tee -a "$WORK/s5.txt"
echo "  through nftables: $(spread http://$CIP/hostname 30)" | tee -a "$WORK/s5.txt"
IPT_LINES=$(grep -o 'iptables: [0-9]* nat lines' "$WORK/s5.txt" | awk '{print $2}'); NFT_LINES=$(grep -o 'nftables (.*): [0-9]* lines' "$WORK/s5.txt" | grep -oE '[0-9]+ lines' | awk '{print $1}')
grep -q 'nftables (Using nftables Proxier)' "$WORK/s5.txt" && grep -qE 'service-ips map elements: 10[0-9]{2};' "$WORK/s5.txt" && grep -q 'iptables KUBE- nat rules left: 0' "$WORK/s5.txt" \
  && grep -q 'numgen random mod 3' "$WORK/s5.txt" && [ "$(grep 'through nftables' "$WORK/s5.txt" | grep -oE ' [0-9]+ web-' | wc -l)" = 3 ] && [ "${NFT_LINES:-99999}" -lt "${IPT_LINES:-0}" ] \
  && ok "1,000 Services took $TR s to become routable; iptables mode held them in $IPT_LINES nat lines with a KUBE-SERVICES list checked in order; nftables mode used $NFT_LINES lines, one verdict map from ClusterIP to chain, a numgen DNAT per Service, and removed the iptables rules" \
  || bad "scale"

########################################################################################################
section "6. No kube-proxy: Cilium's kube-proxy replacement"
[ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name c12 >/dev/null 2>&1
newcluster c12-kpr c12-kpr-kind.yaml
CTX=kind-c12-kpr
helm repo add cilium https://helm.cilium.io >/dev/null 2>&1; helm repo update cilium >/dev/null 2>&1
helm --kube-context $CTX install cilium cilium/cilium --version $CILIUM_VERSION -n kube-system --set kubeProxyReplacement=true \
  --set k8sServiceHost=c12-kpr-control-plane --set k8sServicePort=6443 --set ipam.mode=kubernetes --set routingMode=tunnel \
  --set tunnelProtocol=vxlan --set image.pullPolicy=IfNotPresent --wait --timeout 10m >/dev/null 2>&1 || bad "cilium install"
kubectl --context $CTX wait --for=condition=Ready nodes --all --timeout=300s >/dev/null
if kubectl --context $CTX -n kube-system get ds kube-proxy >/dev/null 2>&1; then KPDS=present; else KPDS=NotFound; fi
echo "  kube-proxy DaemonSet: $KPDS; $(kubectl --context $CTX -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status 2>/dev/null | grep -o 'KubeProxyReplacement: *[A-Za-z]*')" | tee "$WORK/s6.txt"
sed 's/c12-worker}/c12-kpr-worker}/' c12-app.yaml > out/c12-kpr-app.yaml
kubectl --context $CTX create ns $NS >/dev/null; k apply -f out/c12-kpr-app.yaml >/dev/null
k rollout status deploy/web --timeout=300s >/dev/null; k wait --for=condition=Ready pod/client --timeout=300s >/dev/null
CIP=$(k get svc web -o jsonpath='{.spec.clusterIP}')
echo "  Service web $CIP; kube-proxy's KUBE-SERVICES/SVC/SEP/NODEPORTS rules on a node: $(docker exec c12-kpr-worker sh -c 'iptables-save | grep -cE "^-A KUBE-(SERVICES|SVC-|SEP-|NODEPORTS|EXT-)"'); nft table kube-proxy: $(docker exec c12-kpr-worker sh -c 'nft list tables | grep -c kube-proxy')" | tee -a "$WORK/s6.txt"
kubectl --context $CTX -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg service list 2>/dev/null | grep -A3 " $CIP:80/TCP" | tr -s ' ' | sed 's/^/  cilium service: /' | tee -a "$WORK/s6.txt"
echo "  30 connections: $(spread http://$CIP/hostname 30)" | tee -a "$WORK/s6.txt"
k exec client -- sh -c "timeout 6 tcpdump -i eth0 -n -c 2 'tcp[tcpflags] & tcp-syn != 0' 2>/dev/null & sleep 1; curl -s -o /dev/null http://$CIP/hostname; wait" | sed 's/^/  in the client pod: /' | tee -a "$WORK/s6.txt"
grep -q 'kube-proxy DaemonSet: NotFound; KubeProxyReplacement: *True' "$WORK/s6.txt" && grep -q 'NODEPORTS rules on a node: 0; nft table kube-proxy: 0' "$WORK/s6.txt" \
  && grep -q "cilium service: .*$CIP:80/TCP ClusterIP" "$WORK/s6.txt" && [ "$(grep '30 connections' "$WORK/s6.txt" | grep -oE ' [0-9]+ web-' | wc -l)" = 3 ] \
  && grep -qE 'in the client pod: .* > 10\.244\.[0-9.]+\.8080: Flags \[S\]' "$WORK/s6.txt" && ! grep -q "in the client pod: .* > $CIP" "$WORK/s6.txt" \
  && ok "with no kube-proxy and no KUBE- rules, Cilium balanced the Service from eBPF maps; inside the client pod the SYN already went to a backend pod's IP and port 8080, because the address was rewritten at connect() time, before any packet existed" \
  || bad "kube-proxy replacement"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
