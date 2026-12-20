#!/usr/bin/env bash
# D2 lab, sections 4 to 6: Linux analogues, in network namespaces INSIDE one privileged container (run by
# run-d2.sh), so nothing touches the host's network. AWS implements peering, transit gateways and PrivateLink in its
# own infrastructure, not like this; what carries over is the routing behaviour the AWS documentation describes.
# Each "VPC" is a namespace whose instance address sits on lo and whose own routing table plays the VPC route table;
# links between namespaces are veth pairs with 169.254.x.x/30 addresses (AWS route targets have no addresses).
#   4. peering is not transitive:  A --pcx-ab-- B --pcx-bc-- C
#   5. transit gateway route tables (association and propagation) with policy routing in a hub namespace:
#      spokes s1, s2, s3 and a shared-services VPC sh, in AWS's "isolated VPCs with shared services" pattern
#   6. PrivateLink with overlapping CIDRs: consumer 10.0.1.0/24 --endpoint (10.0.1.50)-- [AWS side] --NLB (10.0.1.20)--
#      provider 10.0.1.0/24; both instances are 10.0.1.10
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
nsx() { local ns=$1; shift; ip netns exec "$ns" "$@"; }
# body NS URL: the response body (each server answers with its VPC's name), or nothing on failure
body() { nsx "$1" curl -s -m 3 "$2" 2>/dev/null || true; }
mkns() { ip netns add "$1"; nsx "$1" ip link set lo up
         nsx "$1" sysctl -qw net.ipv4.ip_forward=0 net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0; }
# link NS1 IF1 ADDR1 NS2 IF2 ADDR2
link() { ip link add "$2" type veth peer name "$5"; ip link set "$2" netns "$1"; ip link set "$5" netns "$4"
         nsx "$1" ip addr add "$3" dev "$2"; nsx "$1" ip link set "$2" up
         nsx "$4" ip addr add "$6" dev "$5"; nsx "$4" ip link set "$5" up; }
# serve NS ADDR NAME: a web server on ADDR:80 whose /id answers NAME; its access log is /tmp/NS.log
serve() { local i; mkdir -p "/srv/$1"; echo "$3" > "/srv/$1/id"
          (cd "/srv/$1" && nsx "$1" python3 -u -m http.server 80 --bind "$2" > "/tmp/$1.log" 2>&1 &)
          for i in $(seq 1 50); do [ "$(body "$1" "http://$2/id")" = "$3" ] && return 0; sleep 0.2; done; return 1; }
# inst NS ADDR NAME: an instance address on lo and its server
inst() { nsx "$1" ip addr add "$2/32" dev lo; serve "$1" "$2" "$3"; }
cnt() { local v; v=$(nsx "$1" nstat -az "$2" 2>/dev/null | awk -v k="$2" '$1 == k {print $2}'); echo "${v:-0}"; }

section "4. Peering is not transitive"
for n in pa pb pc; do mkns $n; done
up4=0; inst pa 10.1.0.10 vpc-a || up4=1; inst pb 10.2.0.10 vpc-b || up4=1; inst pc 10.3.0.10 vpc-c || up4=1
link pa ab 169.254.12.1/30 pb ba 169.254.12.2/30       # pcx-ab
link pb bc 169.254.23.1/30 pc cb 169.254.23.2/30       # pcx-bc
# each side adds a route for its peer's CIDR, as AWS requires for each peering connection
nsx pa ip route add 10.2.0.0/16 via 169.254.12.2 src 10.1.0.10
nsx pb ip route add 10.1.0.0/16 via 169.254.12.1 src 10.2.0.10
nsx pb ip route add 10.3.0.0/16 via 169.254.23.2 src 10.2.0.10
nsx pc ip route add 10.2.0.0/16 via 169.254.23.1 src 10.3.0.10
ab=$(body pa http://10.2.0.10/id); bc=$(body pb http://10.3.0.10/id); ac0=$(body pa http://10.3.0.10/id)
echo "  A to B: ${ab:-failed}; B to C: ${bc:-failed}; A to C with no route: ${ac0:-failed}"
# A routes C's CIDR to pcx-ab, the only target it has towards B
nsx pa ip route add 10.3.0.0/16 via 169.254.12.2 src 10.1.0.10
e0=$(cnt pb IpInAddrErrors)
ac1=$(body pa http://10.3.0.10/id)
e1=$(cnt pb IpInAddrErrors)
echo "  A routes 10.3.0.0/16 to pcx-ab: A to C ${ac1:-failed}; B does not forward between links (IpInAddrErrors in B +$((e1 - e0)))"
# what transit would need, which a peering never provides: B forwarding, and a route back from C
nsx pb sysctl -qw net.ipv4.ip_forward=1
n0=$(cnt pc IpOutNoRoutes)
ac2=$(body pa http://10.3.0.10/id)
n1=$(cnt pc IpOutNoRoutes)
echo "  if B forwarded (a router, not a peering): A to C ${ac2:-failed}; C has no route back to 10.1.0.0/16 (IpOutNoRoutes in C +$((n1 - n0)))"
nsx pc ip route add 10.1.0.0/16 via 169.254.23.1 src 10.3.0.10
ac3=$(body pa http://10.3.0.10/id)
echo "  ... and C routes 10.1.0.0/16 back through B: A to C ${ac3:-failed}"
[ "$up4" = 0 ] && [ "$ab" = vpc-b ] && [ "$bc" = vpc-c ] && [ -z "$ac0" ] && [ -z "$ac1" ] && [ -z "$ac2" ] && [ "$ac3" = vpc-c ] \
  && ok "A reached B and B reached C, but A never reached C through B even with a route to it; it took a forwarder in the middle AND a route back on the far side, which is what a transit gateway provides and a peering does not" \
  || bad "peering: servers $up4; A-B ${ab:-x}, B-C ${bc:-x}, A-C none ${ac0:-x}, via B ${ac1:-x}, forwarding ${ac2:-x}, both ways ${ac3:-x}"

section "5. Transit gateway route tables: association and propagation"
mkns tgw; nsx tgw sysctl -qw net.ipv4.ip_forward=1
i=0
for v in sh:10.10.0.10:shared s1:10.11.0.10:spoke-1 s2:10.12.0.10:spoke-2 s3:10.13.0.10:spoke-3; do
  IFS=: read n a name <<< "$v"
  mkns $n; inst $n $a $name || echo "  server in $n did not start"
  link $n "v-$n" "169.254.10$i.1/30" tgw "t-$n" "169.254.10$i.2/30"   # the VPC attachment
  nsx $n ip route add 10.0.0.0/8 via "169.254.10$i.2" src $a           # VPC route table: a summary route to the TGW
  i=$((i+1))
done
# association: packets arriving from an attachment are looked up in ONE table (101 spokes, 102 shared)
for n in s1 s2 s3; do nsx tgw ip rule add iif "t-$n" lookup 101 pref 100; done
nsx tgw ip rule add iif t-sh lookup 102 pref 100
# propagation: an attachment's CIDR is installed in one or more tables
prop() { local n=$1 t=$2 c=$3 i=$4; nsx tgw ip route add "$c" via "169.254.10$i.1" dev "t-$n" table "$t"; }
prop sh 102 10.10.0.0/16 0; prop s1 102 10.11.0.0/16 1; prop s2 102 10.12.0.0/16 2; prop s3 102 10.13.0.0/16 3   # all to shared
prop sh 101 10.10.0.0/16 0                                                                                       # shared to spokes
echo "  spokes table (101): $(nsx tgw ip route show table 101 | awk '{print $1}' | paste -sd, -); shared table (102): $(nsx tgw ip route show table 102 | awk '{print $1}' | paste -sd, -)"
s1sh=$(body s1 http://10.10.0.10/id); shs1=$(body sh http://10.11.0.10/id); s1s2=$(body s1 http://10.12.0.10/id); s2s3=$(body s2 http://10.13.0.10/id)
echo "  spoke-1 to shared: ${s1sh:-failed}; shared to spoke-1: ${shs1:-failed}; spoke-1 to spoke-2: ${s1s2:-failed}; spoke-2 to spoke-3: ${s2s3:-failed}"
prop s2 101 10.12.0.0/16 2
r0=$(cnt s2 IpInReceives); h0=$(cnt tgw IpExtInNoRoutes)
s1s2b=$(body s1 http://10.12.0.10/id)
r1=$(cnt s2 IpInReceives); h1=$(cnt tgw IpExtInNoRoutes)
echo "  propagate spoke-2 into the spokes table only: spoke-1 to spoke-2 ${s1s2b:-failed}; packets reached spoke-2 (IpInReceives +$((r1 - r0))) but its replies, looked up in the spokes table, had no route to spoke-1 (IpExtInNoRoutes in the hub +$((h1 - h0)))"
prop s1 101 10.11.0.0/16 1
s1s2c=$(body s1 http://10.12.0.10/id); s1s3=$(body s1 http://10.13.0.10/id)
echo "  propagate spoke-1 too: spoke-1 to spoke-2 ${s1s2c:-failed}; spoke-1 to spoke-3 (not propagated): ${s1s3:-failed}"
[ "$s1sh" = shared ] && [ "$shs1" = spoke-1 ] && [ -z "$s1s2" ] && [ -z "$s2s3" ] && [ -z "$s1s2b" ] && [ $((h1 - h0)) -gt 0 ] && [ "$s1s2c" = spoke-2 ] && [ -z "$s1s3" ] \
  && ok "with spokes associated to a table that holds only the shared VPC's route, every spoke reached shared services and none reached another spoke; a route on one side only was not enough, both attachments had to propagate into the table the other is associated with" \
  || bad "TGW tables: s1-sh ${s1sh:-x}, sh-s1 ${shs1:-x}, s1-s2 ${s1s2:-x}, s2-s3 ${s2s3:-x}, one side ${s1s2b:-x}, both ${s1s2c:-x}, s1-s3 ${s1s3:-x}"

section "6. PrivateLink with overlapping CIDRs"
for n in cons vpce nlb prov; do mkns $n; done
link cons c-sub 10.0.1.10/24 vpce e-sub 10.0.1.50/24       # consumer subnet; the endpoint's network interface is 10.0.1.50
link vpce e-pl 100.64.0.1/30 nlb n-pl 100.64.0.2/30         # inside AWS: neither VPC sees these addresses
link nlb n-sub 10.0.1.20/24 prov p-sub 10.0.1.10/24          # provider subnet; an NLB node is 10.0.1.20
serve cons 10.0.1.10 consumer; up6a=$?; serve prov 10.0.1.10 provider; up6b=$?
# the endpoint forwards to the load balancer, which forwards to its target; each rewrites the source to its own address
nsx vpce sysctl -qw net.ipv4.ip_forward=1; nsx nlb sysctl -qw net.ipv4.ip_forward=1
nsx vpce iptables -t nat -A PREROUTING -d 10.0.1.50 -p tcp --dport 80 -j DNAT --to-destination 100.64.0.2:80
nsx vpce iptables -t nat -A POSTROUTING -o e-pl -j SNAT --to-source 100.64.0.1
nsx nlb iptables -t nat -A PREROUTING -d 100.64.0.2 -p tcp --dport 80 -j DNAT --to-destination 10.0.1.10:80
nsx nlb iptables -t nat -A POSTROUTING -o n-sub -j SNAT --to-source 10.0.1.20
self=$(body cons http://10.0.1.10/id)
echo "  the consumer asks for 10.0.1.10 (the provider's address): ${self:-failed} answered, $(nsx cons ip route get 10.0.1.10 | head -1 | awk '{print $1, $2}') route: in an overlapping network the address means itself"
via=$(body cons http://10.0.1.50/id)
src=$(grep '"GET /id' /tmp/prov.log | tail -1 | awk '{print $1}')
echo "  the consumer asks the endpoint 10.0.1.50: ${via:-failed} answered; the provider's server logged the client as ${src:-nothing}, the load balancer's address, not the consumer's"
back=$(body prov http://10.0.1.50/id)
echo "  the provider asks 10.0.1.50 (the consumer's endpoint address): ${back:-failed}; the provider has no route or address for the consumer at all"
[ "$up6a" = 0 ] && [ "$up6b" = 0 ] && [ "$self" = consumer ] && [ "$via" = provider ] && [ "$src" = 10.0.1.20 ] && [ -z "$back" ] \
  && ok "with both VPCs on 10.0.1.0/24, routing to the provider was impossible (its address was the consumer's own), yet the endpoint reached it; the provider saw the load balancer as the client and could not open a connection the other way" \
  || bad "PrivateLink: servers $up6a/$up6b, self ${self:-x}, via endpoint ${via:-x}, source ${src:-x}, reverse ${back:-x}"
echo "INNER $pass $fail"
