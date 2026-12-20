# Part I4 helpers (sourced after fabric.sh). Tenant segments over VXLAN on the leaves.
#   tenant <leaf> <vni> <learning:0|1>   a bridge br<vni> with vxlan<vni> (source: the leaf's loopback) and a tenant
#                                        host in network namespace t<vni> (veth), address 192.168.<vni>.<leaf number>
#   tx <leaf> <vni> <cmd...>             run a command in that tenant namespace
#   evpn_on                              BGP l2vpn evpn on every session; leaves advertise all VNIs; spines keep the
#                                        VTEP next hop unchanged
tenant() {
  local leaf=$1 vni=$2 learn=$3 n=${1#leaf}
  local nl="nolearning"; [ "$learn" = 1 ] && nl="learning"
  fx "$leaf" sh -c "ip link add br$vni type bridge && ip link set br$vni up &&
    ip link add vxlan$vni type vxlan id $vni dstport 4789 local 10.0.0.$n $nl &&
    ip link set vxlan$vni master br$vni && ip link set vxlan$vni up &&
    ip netns add t$vni && ip link add tv$vni type veth peer name tb$vni &&
    ip link set tv$vni netns t$vni && ip link set tb$vni master br$vni && ip link set tb$vni up &&
    ip netns exec t$vni ip addr add 192.168.$vni.$n/24 dev tv$vni && ip netns exec t$vni ip link set tv$vni up &&
    ip netns exec t$vni ip link set lo up"
}
tx() { local leaf=$1 vni=$2; shift 2; fx "$leaf" ip netns exec "t$vni" "$@"; }
evpn_on() {
  local r
  for r in spine1 spine2; do
    vty $r 'conf t' 'router bgp 65000' 'address-family l2vpn evpn' 'neighbor FABRIC activate' 'neighbor FABRIC attribute-unchanged next-hop' >/dev/null
  done
  for r in leaf1 leaf2 leaf3 leaf4; do
    vty $r 'conf t' "router bgp $((65000 + ${r#leaf}))" 'address-family l2vpn evpn' 'neighbor FABRIC activate' 'advertise-all-vni' >/dev/null
  done
}
