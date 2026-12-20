#!/usr/bin/env bash
# C13 lab: cluster DNS and CoreDNS. On a three-node kind cluster: the resolv.conf each dnsPolicy gives a
# pod; the queries CoreDNS receives for one getaddrinfo() call (CoreDNS's log plugin, one replica);
# the records CoreDNS serves (Service, headless, StatefulSet pods, SRV, ExternalName, pod, PTR) and their
# TTLs; what happens when CoreDNS has no pods; and NodeLocal DNSCache (the upstream manifest at the
# v1.37.0 tag, c13-nodelocaldns.yaml) answering from a cache on each node, including while CoreDNS is gone.
# Needs Docker, kind and kubectl, and outbound DNS from Docker for example.com. Deletes the cluster at
# the end (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c13; CTX=kind-c13; NS=c13; SHOOT=nicolaka/netshoot:v0.9
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
k() { kubectl --context $CTX -n $NS "$@"; }
ks() { kubectl --context $CTX -n kube-system "$@"; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 1; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
cd_pod() { ks get pods -l k8s-app=kube-dns -o jsonpath='{.items[0].metadata.name}'; }
# The node's clock (log timestamps are the node's; the Windows host clock can differ).
nts() { docker exec c13-worker date -u +%Y-%m-%dT%H:%M:%SZ; }
# Queries CoreDNS logged since node time $2 from client address $1, as "TYPE name proto" lines.
queries() { sleep 2; ks logs "$(cd_pod)" --since-time="$2" --tail=-1 2>/dev/null | grep -E '^\[INFO\] [0-9.:]+ - ' | awk -v ip="$1:" 'index($0, ip)' | grep -oE '"[A-Z]+ IN [^ ]+ [a-z]+' | sed 's/"//; s/ IN / /'; }
# One getaddrinfo() lookup in pod $1 for name $2: "rc=N ms=M answer".
lookup() { k exec "$1" -- sh -c "S=\$(date +%s%N); A=\$(getent ahosts $2); R=\$?; echo \"rc=\$R ms=\$(( (\$(date +%s%N)-S)/1000000 )) \$(echo \"\$A\" | head -1)\""; }
dig1() { k exec shoot -- dig +noall +answer "$@"; }
# Logged queries for the exact name $1 since node time $2, from any client, as "client TYPE proto".
qname() { sleep 2; ks logs "$(cd_pod)" --since-time="$2" --tail=-1 2>/dev/null | grep -E '^\[INFO\] [0-9.:]+ - ' | grep -F " IN $1 " \
  | sed -E 's/^\[INFO\] ([0-9.]+):[0-9]+ - [0-9]+ "([A-Z]+) IN [^ ]+ ([a-z]+).*/\1 \2 \3/'; }

section "0. The cluster's DNS setup"
kind get clusters 2>/dev/null | grep -qx $CLUSTER || kind create cluster --config c13-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
kubectl --context $CTX wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
KDNS=$(ks get svc kube-dns -o jsonpath='{.spec.clusterIP}')
echo "  CoreDNS $(ks get deploy coredns -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'), $(ks get deploy coredns -o jsonpath='{.spec.replicas}') replicas, Service kube-dns $KDNS; kubelet clusterDNS $(ks get cm kubelet-config -o jsonpath='{.data.kubelet}' | grep -A1 clusterDNS | tail -1 | tr -d ' -'), clusterDomain $(ks get cm kubelet-config -o jsonpath='{.data.kubelet}' | awk '/clusterDomain/ {print $2}')" | tee "$WORK/s0.txt"
ks get cm coredns -o jsonpath='{.data.Corefile}' | sed 's/^/  | /' | tee -a "$WORK/s0.txt"
echo "  a node's /etc/resolv.conf: $(docker exec c13-worker grep -E '^(nameserver|options|search)' /etc/resolv.conf | tr '\n' ';')" | tee -a "$WORK/s0.txt"

section "1. What each dnsPolicy puts in /etc/resolv.conf"
kubectl --context $CTX delete ns $NS --wait=true >/dev/null 2>&1; kubectl --context $CTX create ns $NS >/dev/null
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: glibc, namespace: $NS}
spec: {containers: [{name: c, image: "debian:trixie-slim", command: [sleep, infinity]}]}
---
apiVersion: v1
kind: Pod
metadata: {name: shoot, namespace: $NS}
spec: {containers: [{name: c, image: "$SHOOT", command: [sleep, infinity]}]}
---
apiVersion: v1
kind: Pod
metadata: {name: ndots1, namespace: $NS}
spec:
  dnsConfig: {options: [{name: ndots, value: "1"}]}
  containers: [{name: c, image: "debian:trixie-slim", command: [sleep, infinity]}]
---
apiVersion: v1
kind: Pod
metadata: {name: default, namespace: $NS}
spec: {dnsPolicy: Default, containers: [{name: c, image: "debian:trixie-slim", command: [sleep, infinity]}]}
---
apiVersion: v1
kind: Pod
metadata: {name: none, namespace: $NS}
spec:
  dnsPolicy: None
  dnsConfig: {nameservers: [192.0.2.53], searches: [example.internal], options: [{name: timeout, value: "1"}]}
  containers: [{name: c, image: "debian:trixie-slim", command: [sleep, infinity]}]
---
apiVersion: v1
kind: Pod
metadata: {name: hostnet, namespace: $NS}
spec: {hostNetwork: true, containers: [{name: c, image: "debian:trixie-slim", command: [sleep, infinity]}]}
---
apiVersion: v1
kind: Pod
metadata: {name: hostnet-cf, namespace: $NS}
spec: {hostNetwork: true, dnsPolicy: ClusterFirstWithHostNet, containers: [{name: c, image: "debian:trixie-slim", command: [sleep, infinity]}]}
EOF
k wait --for=condition=Ready pod --all --timeout=300s >/dev/null
NODE_NS=$(docker exec c13-worker awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf)
for p in glibc ndots1 default none hostnet hostnet-cf; do
  echo "  $p ($(k get pod $p -o jsonpath='{.spec.dnsPolicy}')): $(k exec $p -- grep -E '^(nameserver|search|options)' /etc/resolv.conf | tr '\n' ';')"
done | tee "$WORK/s1.txt"
grep -q "glibc (ClusterFirst): search $NS.svc.cluster.local svc.cluster.local cluster.local;nameserver $KDNS;options ndots:5;" "$WORK/s1.txt" \
  && grep -q "ndots1 (ClusterFirst): .*options ndots:1" "$WORK/s1.txt" && grep -q "default (Default): nameserver $NODE_NS" "$WORK/s1.txt" \
  && grep -q 'none (None): search example.internal;nameserver 192.0.2.53;options timeout:1;' "$WORK/s1.txt" \
  && grep -q "hostnet (ClusterFirst): nameserver $NODE_NS" "$WORK/s1.txt" && grep -q "hostnet-cf (ClusterFirstWithHostNet): search $NS.svc.cluster.local .*nameserver $KDNS" "$WORK/s1.txt" \
  && ok "ClusterFirst gave the three cluster search domains, the kube-dns IP and ndots:5; dnsConfig merged ndots:1; Default and a hostNetwork pod with ClusterFirst got the node's resolv.conf; None used only dnsConfig; ClusterFirstWithHostNet gave a hostNetwork pod the cluster settings" \
  || bad "dnsPolicy"

section "2. The queries behind one lookup"
ks get cm coredns -o yaml | sed 's/^        errors$/        errors\n        log/' | kubectl --context $CTX apply -f - >/dev/null 2>&1
ks scale deploy coredns --replicas=1 >/dev/null; ks rollout status deploy/coredns --timeout=120s >/dev/null
logging() { local t; t=$(nts); k exec glibc -- getent ahosts logcheck.example. >/dev/null 2>&1; [ -n "$(qname logcheck.example. "$t")" ]; }
wait_for 300 logging || bad "CoreDNS log plugin did not load"
k apply -f c13-records.yaml >/dev/null; k rollout status deploy/web --timeout=180s >/dev/null; k rollout status sts/db --timeout=180s >/dev/null
GIP=$(k get pod glibc -o jsonpath='{.status.podIP}'); NIP1=$(k get pod ndots1 -o jsonpath='{.status.podIP}')
for case in "glibc example.com" "glibc example.com." "glibc web.$NS.svc.cluster.local" "glibc web.$NS.svc.cluster.local." "glibc web" "ndots1 example.com"; do
  set -- $case; sleep 2; TS=$(nts); sleep 1; k exec $1 -- getent ahosts $2 >/dev/null 2>&1
  IP=$GIP; [ $1 = ndots1 ] && IP=$NIP1
  Q=$(queries $IP "$TS"); echo "  $1 getaddrinfo(\"$2\"): $(echo "$Q" | grep -c .) queries: $(echo "$Q" | tr '\n' ';')"
done | tee "$WORK/s2.txt"
n() { grep "$1" "$WORK/s2.txt" | sed 's/.*): \([0-9]*\) queries.*/\1/'; }
[ "$(n 'glibc getaddrinfo("example.com")')" = 8 ] && [ "$(n 'glibc getaddrinfo("example.com.")')" = 2 ] \
  && [ "$(n "glibc getaddrinfo(\"web.$NS.svc.cluster.local\")")" = 8 ] && [ "$(n "glibc getaddrinfo(\"web.$NS.svc.cluster.local.\")")" = 2 ] \
  && [ "$(n 'glibc getaddrinfo("web")')" = 2 ] && [ "$(n 'ndots1 getaddrinfo("example.com")')" = 2 ] \
  && grep 'glibc getaddrinfo("example.com")' "$WORK/s2.txt" | grep -q "A example.com.$NS.svc.cluster.local." \
  && ok "with ndots:5 an external name cost 8 queries (three search domains then the name, each A and AAAA), and so did a Service's full name without a trailing dot (4 dots < 5); a trailing dot or ndots:1 made it 2; a short Service name matched the first search domain in 2" \
  || bad "query expansion"

section "3. The records CoreDNS serves"
P=$(k get pod -l app=web -o jsonpath='{.items[0].status.podIP}')
{
echo "  Service web: $(dig1 web.$NS.svc.cluster.local | tr -s '\t ' ' ') (ClusterIP $(k get svc web -o jsonpath='{.spec.clusterIP}'))"
echo "  headless web-headless: $(dig1 web-headless.$NS.svc.cluster.local | awk '{print $NF}' | sort | tr '\n' ' ') (pods $(k get pods -l app=web -o jsonpath='{.items[*].status.podIP}' | tr ' ' '\n' | sort | tr '\n' ' '))"
echo "  StatefulSet pod db-0: $(dig1 db-0.db.$NS.svc.cluster.local | awk '{print $NF}') (pod $(k get pod db-0 -o jsonpath='{.status.podIP}'))"
echo "  SRV _http._tcp.web: $(dig1 SRV _http._tcp.web.$NS.svc.cluster.local | awk '{print $5,$6,$7,$8}')"
echo "  SRV _pg._tcp.db: $(dig1 SRV _pg._tcp.db.$NS.svc.cluster.local | awk '{print $8}' | sort | tr '\n' ' ')"
echo "  ExternalName docs: $(dig1 docs.$NS.svc.cluster.local | head -1 | tr -s '\t ' ' '); then $(dig1 docs.$NS.svc.cluster.local | grep -c 'IN.A') A records for kubernetes.io"
echo "  pod record $(echo $P | tr . -).$NS.pod.cluster.local: $(dig1 $(echo $P | tr . -).$NS.pod.cluster.local | awk '{print $NF}')"
echo "  PTR for $P: $(dig1 -x $P | awk '{print $NF}' | sort | tr '\n' ' ')"
echo "  NXDOMAIN: $(k exec shoot -- dig nosuch.$NS.svc.cluster.local | grep -o 'status: [A-Z]*')"
echo "  example.com TTL via CoreDNS: $(dig1 example.com A | head -1 | awk '{print $2}'), 5 s later $(sleep 5; dig1 example.com A | head -1 | awk '{print $2}'); straight from the node's resolver $(docker exec c13-worker awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf): $(k exec shoot -- dig +noall +answer @$(docker exec c13-worker awk '/^nameserver/ {print $2; exit}' /etc/resolv.conf) example.com A | head -1 | awk '{print $2}')"
} | tee "$WORK/s3.txt"
SIP=$(k get svc web -o jsonpath='{.spec.clusterIP}')
grep -qE "Service web: web.$NS.svc.cluster.local. 30 IN A $SIP" "$WORK/s3.txt" && [ "$(grep '^  headless web-headless' "$WORK/s3.txt" | sed 's/.*web-headless: \(.*\) (pods \(.*\))/\1|\2/' | awk -F'|' '{print ($1==$2)}')" = 1 ] \
  && grep -qE 'StatefulSet pod db-0: ([0-9.]+) \(pod \1\)' "$WORK/s3.txt" && grep -q "SRV _http._tcp.web: 0 100 80 web.$NS.svc.cluster.local." "$WORK/s3.txt" \
  && grep -q "SRV _pg._tcp.db: db-0.db.$NS.svc.cluster.local. db-1.db.$NS.svc.cluster.local." "$WORK/s3.txt" && grep -q 'ExternalName docs: .* CNAME kubernetes.io.' "$WORK/s3.txt" \
  && grep -qE "pod record .*: $P$" "$WORK/s3.txt" && grep -q 'status: NXDOMAIN' "$WORK/s3.txt" \
  && grep -q "PTR for $P: $(echo $P | tr . -).web-headless.$NS.svc.cluster.local. $(echo $P | tr . -).web.$NS.svc.cluster.local." "$WORK/s3.txt" \
  && grep -qE 'then [1-9] A records for kubernetes.io' "$WORK/s3.txt" \
  && ok "a Service name gave its ClusterIP with TTL 30; a headless Service gave every pod IP; StatefulSet pods got their own names; named ports became SRV records (to the Service, or to each StatefulSet pod); ExternalName became a CNAME; pods had dashed-IP records and PTRs" \
  || bad "records"

section "4. CoreDNS with no pods"
echo "  with CoreDNS: $(lookup glibc web.$NS.svc.cluster.local.)" | tee "$WORK/s4.txt"
ks scale deploy coredns --replicas=0 >/dev/null; ks wait --for=delete pod -l k8s-app=kube-dns --timeout=120s >/dev/null; sleep 3
echo "  no CoreDNS pods: $(lookup glibc web.$NS.svc.cluster.local.); dig: $(k exec shoot -- dig +tries=1 +time=2 web.$NS.svc.cluster.local 2>&1 | grep -o 'no servers could be reached\|timed out' | head -1)" | tee -a "$WORK/s4.txt"
echo "  rule on c13-worker: $(docker exec c13-worker iptables-save -t filter | grep 'kube-system/kube-dns:dns has no endpoints' | grep -o 'j REJECT.*')" | tee -a "$WORK/s4.txt"
ks scale deploy coredns --replicas=1 >/dev/null; ks rollout status deploy/coredns --timeout=120s >/dev/null
MS=$(grep 'no CoreDNS pods' "$WORK/s4.txt" | sed 's/.*ms=\([0-9]*\).*/\1/')
grep -q 'with CoreDNS: rc=0' "$WORK/s4.txt" && grep -qE 'no CoreDNS pods: rc=2 ' "$WORK/s4.txt" && [ "${MS:-9999}" -lt 1000 ] && grep -q 'no servers could be reached' "$WORK/s4.txt" \
  && grep -q 'REJECT --reject-with icmp-port-unreachable' "$WORK/s4.txt" \
  && ok "with no CoreDNS pods the kube-dns Service had no endpoints, so kube-proxy rejected DNS packets and lookups failed in $MS ms instead of timing out" \
  || bad "CoreDNS down"

section "5. NodeLocal DNSCache"
sed "s/__PILLAR__LOCAL__DNS__/169.254.20.10/g; s/__PILLAR__DNS__DOMAIN__/cluster.local/g; s/__PILLAR__DNS__SERVER__/$KDNS/g" c13-nodelocaldns.yaml | kubectl --context $CTX apply -f - >/dev/null
ks rollout status ds/node-local-dns --timeout=300s >/dev/null
NODE=$(k get pod glibc -o jsonpath='{.spec.nodeName}'); NIP=$(docker inspect -f '{{.NetworkSettings.Networks.kind.IPAddress}}' $NODE)
rules() { [ "$(docker exec $NODE sh -c "iptables-save -t raw 2>/dev/null | grep -c 'NodeLocal DNS Cache'")" -ge 8 ]; }; T0=$(date +%s); wait_for 180 rules || bad "NodeLocal's raw-table rules did not appear"
echo "  node-cache $(ks get ds node-local-dns -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://') on $NODE: interface $(docker exec $NODE ip -4 -br addr show nodelocaldns | tr -s ' '); NOTRACK rules in the raw table: $(docker exec $NODE sh -c "iptables-save -t raw 2>/dev/null | grep -c 'NodeLocal DNS Cache'") (present $(( $(date +%s) - T0 )) s after the DaemonSet was ready)" | tee "$WORK/s5.txt"
cnt() { printf '%s\n' "$1" | grep -c .; }
D=db.$NS.svc.cluster.local.
sleep 3; TS1=$(nts); sleep 1; k exec glibc -- getent ahosts $D >/dev/null; L1=$(date +%s)
sleep 2; TS2=$(nts); k exec glibc -- getent ahosts $D >/dev/null; L2=$(( $(date +%s) - L1 ))
until [ $(( $(date +%s) - L1 )) -ge 8 ]; do sleep 1; done; TS3=$(nts); k exec glibc -- getent ahosts $D >/dev/null
ALL=$(qname $D "$TS1"); AFTER2=$(qname $D "$TS2"); THIRD=$(qname $D "$TS3")
FIRST=$(printf '%s\n' "$ALL" | head -n $(( $(cnt "$ALL") - $(cnt "$AFTER2") )))
SECOND=$(printf '%s\n' "$AFTER2" | head -n $(( $(cnt "$AFTER2") - $(cnt "$THIRD") )))
echo "  first lookup of $D: CoreDNS saw $(echo "$FIRST" | tr '\n' ';') ($(echo "$FIRST" | grep -c ' tcp$') over TCP, $(echo "$FIRST" | grep -c "^$GIP ") from the pod $GIP; node $NIP)" | tee -a "$WORK/s5.txt"
echo "  second lookup ($L2 s after the first): CoreDNS saw $(cnt "$SECOND") queries" | tee -a "$WORK/s5.txt"
echo "  third lookup (8 s after the first): CoreDNS saw $(cnt "$THIRD") queries: $(echo "$THIRD" | tr '\n' ';') (A $(echo "$THIRD" | grep -c ' A '), AAAA $(echo "$THIRD" | grep -c ' AAAA '))" | tee -a "$WORK/s5.txt"
TS=$(nts); sleep 1; k exec glibc -- getent ahosts example.org. >/dev/null
echo "  an external name (example.org.) through the node cache: CoreDNS saw $(qname example.org. "$TS" | grep -c .) queries for it (the cache's '.' block forwards to the node's resolvers)" | tee -a "$WORK/s5.txt"
k exec glibc -- getent ahosts web.$NS.svc.cluster.local. >/dev/null; T0=$(date +%s)
ks scale deploy coredns --replicas=0 >/dev/null; ks wait --for=delete pod -l k8s-app=kube-dns --timeout=120s >/dev/null
echo "  CoreDNS gone $(( $(date +%s) - T0 )) s after a cached lookup; cached name: $(lookup glibc web.$NS.svc.cluster.local.)" | tee -a "$WORK/s5.txt"
echo "  a name not in the cache: $(lookup glibc web-headless.$NS.svc.cluster.local.); dig: $(k exec shoot -- dig +tries=1 +time=3 web-headless.$NS.svc.cluster.local | grep -o 'status: [A-Z]*')" | tee -a "$WORK/s5.txt"
until [ $(( $(date +%s) - T0 )) -ge 40 ]; do sleep 2; done
echo "  40 s after caching: $(lookup glibc web.$NS.svc.cluster.local.)" | tee -a "$WORK/s5.txt"
ks scale deploy coredns --replicas=2 >/dev/null
CMS=$(grep 'cached name:' "$WORK/s5.txt" | sed 's/.*ms=\([0-9]*\).*/\1/')
grep -qE 'NOTRACK rules in the raw table: ([89]|[1-9][0-9])' "$WORK/s5.txt" && grep -q "interface nodelocaldns .*169.254.20.10/32 $KDNS/32" "$WORK/s5.txt" \
  && grep -qE "first lookup of .*\((2|[3-9]) over TCP, 0 from the pod" "$WORK/s5.txt" && grep -q 'CoreDNS saw 0 queries for it' "$WORK/s5.txt" \
  && grep -qE 'second lookup \([0-9]+ s after the first\): CoreDNS saw 0 queries' "$WORK/s5.txt" && grep -q 'third lookup .*(A 0, AAAA' "$WORK/s5.txt" && grep -qE "cached name: rc=0 ms=[0-9]+ $SIP" "$WORK/s5.txt" \
  && grep -q 'not in the cache: rc=2' "$WORK/s5.txt" && grep -q 'status: SERVFAIL' "$WORK/s5.txt" && grep -qE '40 s after caching: rc=2' "$WORK/s5.txt" \
  && ok "pods kept nameserver $KDNS, but the node's cache answered it: CoreDNS saw the first lookup over TCP from the node, none of a repeat 2 s later, only the AAAA half 8 s later (the 5 s negative entry had expired), and none of an external name; with CoreDNS gone, a cached name still resolved (in $CMS ms), an uncached one got SERVFAIL, and the cached one failed once its 30 s had passed" \
  || bad "NodeLocal DNSCache"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
