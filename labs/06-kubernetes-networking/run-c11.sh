#!/usr/bin/env bash
# C11 lab: the pod network. Three kind clusters, one after another:
#   c11         kind's default CNI (kindnet: the ptp plugin, host-local IPAM, native routes between nodes):
#               the network model, what the plugin set up, a CNI ADD and DEL run by hand, packets on the wire
#               and the MTU;
#   c11-cilium  no default CNI, then Cilium in VXLAN tunnel mode: nodes NotReady without a CNI, the
#               overlay device, encapsulated packets and the smaller MTU;
#   c11-ipam    a /28 pod range per node: IPAM exhaustion.
# Needs Docker, kind, kubectl and helm (with network access to the Cilium chart repository and images).
# Deletes the clusters at the end (KEEP_CLUSTER=1 keeps them).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
NS=c11; SHOOT=nicolaka/netshoot:v0.9; CILIUM_VERSION=1.20.4
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || for c in c11 c11-cilium c11-ipam; do kind delete cluster --name $c >/dev/null 2>&1; done; rm -rf "$WORK"; }
trap cleanup EXIT
newcluster() { kind get clusters 2>/dev/null | grep -qx "$1" && kind delete cluster --name "$1" >/dev/null 2>&1
  kind create cluster --config "$2" ${3:-} >/dev/null 2>&1 || { bad "kind cluster $1"; exit 1; }; }
# Two netshoot pods, p1 on WORKER1 and p2 on WORKER2, in context $1.
two_pods() { local K="kubectl --context $1"; $K create ns $NS >/dev/null 2>&1
  for n in 1 2; do $K -n $NS run p$n --image=$SHOOT --overrides="{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$2$([ $n = 2 ] && echo 2)\"}}}" -- sleep infinity >/dev/null; done
  $K -n $NS wait --for=condition=Ready pod/p1 pod/p2 --timeout=300s >/dev/null; }
# tcpdump on a node's eth0 (from a netshoot container in the node container's network namespace),
# while p1 pings p2 twice. $1 context, $2 node, $3 filter.
capture() { local K="kubectl --context $1" ip2; ip2=$($K -n $NS get pod p2 -o jsonpath='{.status.podIP}')
  ( docker run --rm --net container:$2 $SHOOT timeout 10 tcpdump -i eth0 -n ${5:-} -c ${4:-4} $3 > "$WORK/cap.txt" 2>&1 & ); sleep 5
  $K -n $NS exec p1 -- ping -c 2 -W 1 "$ip2" >/dev/null; sleep 6
  grep -vE 'suppressed|listening on|captured|received by|dropped by' "$WORK/cap.txt" | grep -B1 'ICMP echo' | grep -v '^--'; }
dfping() { kubectl --context $1 -n $NS exec p1 -- sh -c "ping -c 1 -W 1 -M do -s $2 $3 2>&1 | grep -E 'transmitted|too long'" | tr '\n' ' '; }

docker pull -q $SHOOT >/dev/null 2>&1

########################################################################################################
section "1. The Kubernetes network model on kindnet"
newcluster c11 c11-kind.yaml "--wait 180s"
K="kubectl --context kind-c11"; $K wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
echo "  kindnet image: $($K -n kube-system get ds kindnet -o jsonpath='{.spec.template.spec.containers[0].image}')"
$K get nodes -o custom-columns='  NODE:.metadata.name,NODE_IP:.status.addresses[0].address,POD_CIDR:.spec.podCIDR' | tee "$WORK/s1n.txt"
two_pods kind-c11 c11-worker
P1=$($K -n $NS get pod p1 -o jsonpath='{.status.podIP}'); P2=$($K -n $NS get pod p2 -o jsonpath='{.status.podIP}')
echo "  p1 $P1 on c11-worker, p2 $P2 on c11-worker2"
$K -n $NS exec p2 -- sh -c 'timeout 15 nc -l -p 8080 -v 2>&1 | head -3' > "$WORK/nc.txt" & NP=$!; sleep 2
$K -n $NS exec p1 -- sh -c "echo hello | nc -w 2 $P2 8080"; wait $NP
echo "  p2's listener saw: $(tr '\n' ' ' < "$WORK/nc.txt")" | tee "$WORK/s1.txt"
echo "  node c11-control-plane -> p2: $(docker run --rm --net container:c11-control-plane $SHOOT ping -c 1 -W 1 $P2 | grep transmitted)" | tee -a "$WORK/s1.txt"
W1CIDR=$($K get node c11-worker -o jsonpath='{.spec.podCIDR}'); W2CIDR=$($K get node c11-worker2 -o jsonpath='{.spec.podCIDR}')
GW1=$(echo "$W1CIDR" | sed 's#0/24$#1#')   # host-local gives the gateway the first address
inside() { python3 -c "import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2]))" "$1" "$2" 2>/dev/null || "$HERE/../../.venv/Scripts/python.exe" -c "import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]) in ipaddress.ip_network(sys.argv[2]))" "$1" "$2"; }
echo "  p1 in c11-worker's podCIDR $W1CIDR: $(inside $P1 $W1CIDR); p2 in c11-worker2's $W2CIDR: $(inside $P2 $W2CIDR)" | tee -a "$WORK/s1.txt"
grep -q "listener saw: .*$P1" "$WORK/s1.txt" && grep -q 'control-plane -> p2: 1 packets transmitted, 1 received' "$WORK/s1.txt" \
  && grep -q 'podCIDR .*: True; p2 in .*: True' "$WORK/s1.txt" \
  && ok "pods on different nodes talked with their own IPs (the listener saw p1's address, no NAT), a node reached a pod on another node, and each pod's IP came from its node's podCIDR" \
  || bad "network model"

section "2. What the CNI plugin set up"
echo "  /etc/cni/net.d on c11-worker: $(docker exec c11-worker ls /etc/cni/net.d); plugins in /opt/cni/bin: $(docker exec c11-worker ls /opt/cni/bin | tr '\n' ' ')"
docker exec c11-worker cat /etc/cni/net.d/10-kindnet.conflist | tr -d ' \t' | tr '\n' ' ' | sed 's/  */ /g' | cut -c1-330 | sed 's/^/  conflist: /'
echo
A1=$($K -n $NS exec p1 -- ip -br addr show eth0 | tr -s ' '); T1=$($K -n $NS exec p1 -- ip -d link show eth0 | grep -o '^ *veth' | tr -d ' ')
R1=$($K -n $NS exec p1 -- ip route | tr '\n' ';')
echo "  in p1: $A1; type $T1; routes: $R1" | tee "$WORK/s2.txt"
SB1=$(docker exec c11-worker crictl pods -q --name p1 --namespace $NS)
LEASE=$(docker exec c11-worker cat /run/cni-ipam-state/kindnet/$P1 | tr '\r\n' '  ' | tr -s ' ')
echo "  on c11-worker: $(docker exec c11-worker sh -c "ip route | grep '^$P1 '"); IPAM files: $(docker exec c11-worker ls /run/cni-ipam-state/kindnet | tr '\n' ' ')" | tee -a "$WORK/s2.txt"
echo "  lease $P1 holds: '${LEASE}'; p1's sandbox ID: ${SB1}" | tee -a "$WORK/s2.txt"
CL=$(docker exec c11-worker cat /etc/cni/net.d/10-kindnet.conflist | tr -d ' \t\n')
echo "  NAT rules for kindnet on the node: $(docker exec c11-worker sh -c 'iptables-save -t nat 2>/dev/null | grep -ciE "kindnet.*masq|masq.*kindnet"') iptables lines; $(docker exec c11-worker sh -c 'nft list ruleset 2>/dev/null | grep -ciE "masquerade"') nftables masquerade lines" | tee -a "$WORK/s2.txt"
echo "$CL" | grep -q '"plugins":\[{"type":"ptp"' && echo "$CL" | grep -q '"ipam":{"type":"host-local"' && echo "$CL" | grep -q '{"type":"portmap"' \
  && grep -q "eth0@if[0-9]* UP $P1/24" "$WORK/s2.txt" && grep -q 'type veth' "$WORK/s2.txt" \
  && grep -q "default via $GW1 dev eth0" "$WORK/s2.txt" && grep -qE "on c11-worker: $P1 dev veth[0-9a-f]+ scope host" "$WORK/s2.txt" && grep -q "IPAM files: .*$P1 .*last_reserved_ip.0" "$WORK/s2.txt" \
  && [ -n "$SB1" ] && grep -q "lease $P1 holds: '$SB1 eth0" "$WORK/s2.txt" \
  && ok "kindnet's conflist chains ptp (with host-local IPAM) and portmap; the pod got a veth eth0 with a /24 address and a default route via the gateway $GW1 (the first address of the node's range); the node got a /32 route to the pod over the host end of the veth; host-local's lease file for the IP holds the pod sandbox's ID and the interface name" \
  || bad "what the plugin set up"
# Information only: does kindnet enforce NetworkPolicy? Deny all ingress to p2 and try p1 -> p2:8080.
$K -n $NS apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny-p2, namespace: $NS}
spec: {podSelector: {matchLabels: {run: p2}}, policyTypes: [Ingress]}
EOF
sleep 5
$K -n $NS exec p2 -- sh -c 'timeout 8 nc -l -p 8080 2>&1 | head -1' > "$WORK/np.txt" & NP=$!; sleep 2
$K -n $NS exec p1 -- sh -c "echo blocked-test | nc -w 3 $P2 8080; echo exit=\$?" > "$WORK/npc.txt" 2>&1; wait $NP
echo "  (information) with a deny-all-ingress NetworkPolicy on p2: p2 received '$(cat "$WORK/np.txt")', p1's nc $(tr '\n' ' ' < "$WORK/npc.txt")" | tee -a "$WORK/s2.txt"
$K -n $NS delete networkpolicy deny-p2 >/dev/null

section "3. A CNI ADD and DEL by hand"
docker exec -i c11-worker sh -c 'cat > /root/cni-test.json' <<EOF
{"cniVersion": "0.3.1", "name": "kindnet", "type": "ptp", "ipMasq": false, "mtu": 1500,
 "ipam": {"type": "host-local", "dataDir": "/run/cni-ipam-state", "routes": [{"dst": "0.0.0.0/0"}], "ranges": [[{"subnet": "$W1CIDR"}]]}}
EOF
CNIENV='export CNI_CONTAINERID=handmade-1 CNI_NETNS=/var/run/netns/handmade CNI_IFNAME=eth0 CNI_PATH=/opt/cni/bin'
docker exec c11-worker sh -c "ip netns del handmade 2>/dev/null; ip netns add handmade; $CNIENV CNI_COMMAND=ADD; /opt/cni/bin/ptp < /root/cni-test.json" > "$WORK/add.json"; AR=$?
HIP=$(grep -o '"address": "[0-9.]*' "$WORK/add.json" | grep -o '[0-9.]*$')
echo "  ADD exit $AR; result: $(tr -d ' \n' < "$WORK/add.json" | cut -c1-260)..." | tee "$WORK/s3.txt"
echo "  inside the namespace: $(docker exec c11-worker ip netns exec handmade ip -br addr show eth0 | tr -s ' '); node route: $(docker exec c11-worker sh -c "ip route | grep '^$HIP '")" | tee -a "$WORK/s3.txt"
echo "  p2 (other node) -> $HIP: $($K -n $NS exec p2 -- ping -c 1 -W 1 $HIP | grep transmitted)" | tee -a "$WORK/s3.txt"
docker exec c11-worker sh -c "$CNIENV CNI_COMMAND=DEL; /opt/cni/bin/ptp < /root/cni-test.json"; DR=$?
echo "  DEL exit $DR; namespace now: $(docker exec c11-worker ip netns exec handmade ip -br addr | tr -s ' ' | tr '\n' ';'); node route left: $(docker exec c11-worker sh -c "ip route | grep -c '^$HIP '"); lease file left: $(docker exec c11-worker sh -c "ls /run/cni-ipam-state/kindnet | grep -c '^$HIP\$'")" | tee -a "$WORK/s3.txt"
docker exec c11-worker ip netns del handmade
[ "$AR" = 0 ] && [ -n "$HIP" ] && grep -q '"interfaces":\[{"name":"veth' "$WORK/s3.txt" && grep -q "eth0@if[0-9]* UP $HIP/24" "$WORK/s3.txt" && grep -q "node route: $HIP dev veth" "$WORK/s3.txt" \
  && grep -q "p2 (other node) -> $HIP: 1 packets transmitted, 1 received" "$WORK/s3.txt" && [ "$DR" = 0 ] && grep -q 'node route left: 0; lease file left: 0' "$WORK/s3.txt" \
  && ok "run by hand with the CNI environment variables, ptp created the veth pair, leased $HIP from host-local, configured eth0 and routes in the namespace and a host route on the node, and printed the result JSON the runtime would record; a pod on another node reached it; DEL removed the address, the route and the lease" \
  || bad "CNI by hand"

section "4. Native routing on the wire, and the MTU"
docker exec c11-worker ip route | grep -E '^10\.244' | sed 's/^/  c11-worker route: /' | tee "$WORK/s4r.txt"
echo "  traceroute p1 -> p2: $($K -n $NS exec p1 -- traceroute -n -w 1 -q 1 $P2 | tail -n +2 | awk '{print $2}' | tr '\n' ' ')" | tee "$WORK/s4.txt"
# The filter icmp matches the outermost IP protocol only, so seeing the pod IPs here rules out any encapsulation.
capture kind-c11 c11-worker icmp | sed 's/^/  eth0: /' | tee -a "$WORK/s4.txt"
echo "  pod eth0 mtu $($K -n $NS exec p1 -- cat /sys/class/net/eth0/mtu); node eth0 mtu $(docker exec c11-worker cat /sys/class/net/eth0/mtu)" | tee -a "$WORK/s4.txt"
echo "  ping with DF, 1472 bytes of data: $(dfping kind-c11 1472 $P2)" | tee -a "$WORK/s4.txt"
echo "  ping with DF, 1473 bytes of data: $(dfping kind-c11 1473 $P2)" | tee -a "$WORK/s4.txt"
W2IP=$($K get node c11-worker2 -o jsonpath='{.status.addresses[0].address}')
grep -q "route: $W2CIDR via $W2IP dev eth0" "$WORK/s4r.txt" && grep -q "traceroute p1 -> p2: $GW1 $W2IP $P2" "$WORK/s4.txt" \
  && grep -q "eth0: .* IP $P1 > $P2: ICMP echo request" "$WORK/s4.txt" \
  && grep -q 'pod eth0 mtu 1500; node eth0 mtu 1500' "$WORK/s4.txt" && grep -q '1472 bytes of data: 1 packets transmitted, 1 received' "$WORK/s4.txt" && grep -q '1473 bytes of data: .*message too long, mtu=1500' "$WORK/s4.txt" \
  && ok "each node routes every other node's podCIDR to that node's IP; on the wire the packet carries the pod IPs with no outer header; with no encapsulation the pod MTU equals the node's 1500" \
  || bad "native routing"

########################################################################################################
section "5. An overlay: Cilium in VXLAN tunnel mode"
[ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name c11 >/dev/null 2>&1
newcluster c11-cilium c11-cilium-kind.yaml
K="kubectl --context kind-c11-cilium"; sleep 20
echo "  before any CNI: $($K get nodes -o jsonpath='{range .items[*]}{.metadata.name}={.status.conditions[?(@.type=="Ready")].status} {end}')" | tee "$WORK/s5.txt"
echo "  reason: $($K get node c11-cilium-worker -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' | cut -c1-170)" | tee -a "$WORK/s5.txt"
helm repo add cilium https://helm.cilium.io >/dev/null 2>&1; helm repo update cilium >/dev/null 2>&1
T0=$(date +%s)
helm --kube-context kind-c11-cilium install cilium cilium/cilium --version $CILIUM_VERSION -n kube-system \
  --set ipam.mode=kubernetes --set routingMode=tunnel --set tunnelProtocol=vxlan --set image.pullPolicy=IfNotPresent --wait --timeout 10m >/dev/null 2>&1 || bad "cilium install"
$K wait --for=condition=Ready nodes --all --timeout=300s >/dev/null
echo "  Cilium $CILIUM_VERSION installed; all nodes Ready $(( $(date +%s) - T0 )) s later" | tee -a "$WORK/s5.txt"
two_pods kind-c11-cilium c11-cilium-worker
P1=$($K -n $NS get pod p1 -o jsonpath='{.status.podIP}'); P2=$($K -n $NS get pod p2 -o jsonpath='{.status.podIP}')
echo "  p1 $P1, p2 $P2; CNI config: $(docker exec c11-cilium-worker ls /etc/cni/net.d | tr '\n' ' ')" | tee -a "$WORK/s5.txt"
echo "  in p1: routes $($K -n $NS exec p1 -- ip route | tr '\n' ';'); eth0 mtu $($K -n $NS exec p1 -- cat /sys/class/net/eth0/mtu)" | tee -a "$WORK/s5.txt"
echo "  on c11-cilium-worker: $(docker exec c11-cilium-worker ip -d link show cilium_vxlan | grep -o 'vxlan id [0-9]* .*dstport [0-9]*' | cut -c1-60); route to the other worker's pods: $(docker exec c11-cilium-worker sh -c "ip route | grep \"^$($K get node c11-cilium-worker2 -o jsonpath='{.spec.podCIDR}')\"")" | tee -a "$WORK/s5.txt"
capture kind-c11-cilium c11-cilium-worker 'udp port 8472' 60 '-T vxlan' | sed 's/^/  eth0: /' | tee -a "$WORK/s5.txt"
echo "  ping with DF, 1422 bytes of data: $(dfping kind-c11-cilium 1422 $P2)" | tee -a "$WORK/s5.txt"
echo "  ping with DF, 1423 bytes of data: $(dfping kind-c11-cilium 1423 $P2)" | tee -a "$WORK/s5.txt"
grep -q 'before any CNI: .*c11-cilium-worker=False' "$WORK/s5.txt" && ! grep -q 'before any CNI: .*=True' "$WORK/s5.txt" && grep -q 'reason:NetworkPluginNotReady' "$WORK/s5.txt" \
  && grep -q 'mtu 1450' "$WORK/s5.txt" && grep -q 'dstport 8472' "$WORK/s5.txt" && grep -q 'dev cilium_host .*mtu 1450' "$WORK/s5.txt" \
  && grep -qE 'eth0: .*\.8472: ' "$WORK/s5.txt" && grep -q "IP $P1 > $P2: ICMP echo request" "$WORK/s5.txt" \
  && grep -q '1422 bytes of data: 1 packets transmitted, 1 received' "$WORK/s5.txt" && grep -q '1423 bytes of data: .*mtu=1450' "$WORK/s5.txt" \
  && ok "without a CNI every node was NotReady (NetworkPluginNotReady); with Cilium's VXLAN overlay the pods' traffic left the node as UDP to port 8472 between node IPs, with the pod packet inside; routes carry mtu 1450, so the largest unfragmented ping payload fell from 1472 to 1422 bytes (50 bytes of VXLAN overhead)" \
  || bad "overlay"

########################################################################################################
section "6. IPAM exhaustion: a /28 per node"
[ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name c11-cilium >/dev/null 2>&1
newcluster c11-ipam c11-ipam-kind.yaml "--wait 180s"
K="kubectl --context kind-c11-ipam"; $K wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
N=c11-ipam-control-plane
echo "  node podCIDR $($K get node $N -o jsonpath='{.spec.podCIDR}'), allocatable pods $($K get node $N -o jsonpath='{.status.allocatable.pods}'); pods already on the pod network: $($K get pods -A -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}' | grep -c '^10\.250\.')" | tee "$WORK/s6.txt"
$K create deploy fill --image=registry.k8s.io/pause:3.10 --replicas=20 >/dev/null
all_placed() { [ "$($K get pods -l app=fill --no-headers 2>/dev/null | grep -cE "Running|ContainerCreating")" = 20 ]; }; for i in $(seq 1 60); do all_placed && break; sleep 2; done; sleep 15
echo "  20 replicas: $($K get pods -l app=fill --no-headers | awk '{print $3}' | sort | uniq -c | tr -s ' ' | tr '\n' ';')" | tee -a "$WORK/s6.txt"
PP=$($K get pods -l app=fill -o jsonpath='{range .items[?(@.status.phase=="Pending")]}{.metadata.name}{"\n"}{end}' | head -1)
echo "  $PP: $($K get events --field-selector involvedObject.name=$PP,reason=FailedCreatePodSandBox -o jsonpath='{.items[-1:].message}' | grep -o 'plugin type=.*')" | tee -a "$WORK/s6.txt"
echo "  leases held by host-local: $(docker exec $N sh -c 'ls /run/cni-ipam-state/kindnet | grep -c "^10\."')" | tee -a "$WORK/s6.txt"
RUN=$($K get pods -l app=fill --field-selector status.phase=Running --no-headers | wc -l | tr -d ' ')
echo "  pods bound to the node (maxPods counts all of them, hostNetwork included): $($K get pods -A --field-selector spec.nodeName=$N --no-headers | wc -l | tr -d " ") of $($K get node $N -o jsonpath={.status.allocatable.pods})" | tee -a "$WORK/s6.txt"
grep -q 'podCIDR 10.250.0.0/28, allocatable pods 110' "$WORK/s6.txt" && grep -q 'no IP addresses available in range set: 10.250.0.1-10.250.0.14' "$WORK/s6.txt" \
  && grep -q 'ContainerCreating' "$WORK/s6.txt" && grep -q 'leases held by host-local: 13' "$WORK/s6.txt" && [ "$RUN" -ge 5 ] && [ "$RUN" -lt 20 ] \
  && ok "a /28 gave host-local 14 addresses, one of them the gateway, so 13 pods; the scheduler (110 allowed) kept placing pods, and $(( 20 - RUN )) sat in ContainerCreating with \"no IP addresses available in range set\"" \
  || bad "IPAM exhaustion"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
