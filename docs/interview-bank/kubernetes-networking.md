# Kubernetes networking

Questions on the pod network, CNI plugins, Services, kube-proxy and eBPF dataplanes, cluster DNS,
ingress and network policy. Each entry has a spoken answer, a follow-up chain and the weak answer to
avoid. Entries are added with each chapter.

---

### KN-01 A pod is stuck in ContainerCreating with "no IP addresses available in range set". Explain and fix.

`SRE, Platform · senior · CNI, IPAM`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Where pod IPs come from, and the difference between the scheduler's
view of a node and the network plugin's.

**Strong spoken answer.** The pod was scheduled, the kubelet asked the runtime for a sandbox, and the
CNI plugin's IPAM step had no free address in the node's range. With per-node ranges (host-local IPAM
on `spec.podCIDR`), each node has a fixed block: a /24 gives about 250 usable addresses, a /28 only 13
once the gateway takes one. The scheduler does not know about IP addresses; it only checks the node's
`pods` allocatable (110 by default), so it keeps placing pods that the network cannot serve. In a lab, a
/28 per node gave 13 leases; of 20 new pods, 10 ran and 10 stayed in `ContainerCreating` with exactly
that message. Other causes: leaked leases after crashes (lease files that no running container owns),
cloud CNIs where the node's ENI or subnet has no free secondary IPs, or a cluster CIDR so small that
new nodes get no range at all. Fixes: set `maxPods` to fit the range, use larger per-node blocks or
prefix delegation, enlarge or add subnets and pod CIDRs, clean leaked leases.

**Follow-up chain.**

1. *How many nodes can a /16 cluster CIDR serve with /24 per node?* 256.
2. *Why does the AWS VPC CNI limit pods per node?* Secondary IPs per ENI and ENIs per instance type,
   unless prefix delegation is used.
3. *How would you notice before users do?* Alert on `FailedCreatePodSandBox` events and on IP pool or
   subnet utilisation.

**Weak answer and red flags.** "Increase maxPods." That makes it worse.

**Chapter:** [C11](../03-kubernetes/11-cluster-networking.md#ipam-where-pod-ips-come-from).

</details>

### KN-02 Pods on the same node can talk, but pods on different nodes cannot. How do you debug it?

`SRE, Network · senior · CNI, routing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** A layered path from pod to pod across nodes, and checks that split
hypotheses.

**Strong spoken answer.** Same-node works, so the pod's interface, address and the node's local routes
are fine; the problem is between nodes. First find out how the CNI crosses nodes: native routes or an
overlay (`ip -d link` on a node shows a `vxlan`, `geneve` or `ipip` (`tunl0`) device; `ip route` shows routes to other
nodes' pod ranges, either `via NODE_IP dev eth0` for native routing or through the tunnel device). Then
trace one packet: `traceroute` from the pod shows where it stops; `tcpdump` on both nodes' uplinks shows
whether it leaves and arrives. With native routing, check that each node has a route to every other
node's podCIDR, that the underlay or cloud route table carries the pod ranges, and that anti-spoofing
(source/destination check) is off. With an overlay, check that its encapsulation is allowed between
nodes: UDP 8472 (Flannel and Cilium VXLAN), 4789 (Calico VXLAN), 6081 (Geneve) or IP protocol 4 (Calico
IP-in-IP, the classic security-group miss), by security groups and host firewalls, and that the MTU leaves room for the
header. Also check the CNI agent on both nodes is healthy. In a lab, native routing showed the pod
addresses directly on the wire and a VXLAN overlay showed node-to-node UDP 8472 with the pod packet
inside, which is exactly what to look for.

**Follow-up chain.**

1. *Only some node pairs fail?* Usually per-zone or per-subnet firewall rules, or a node missing routes
   after it joined.
2. *Only large packets fail?* MTU, not routing.

**Weak answer and red flags.** "Restart CoreDNS" or "recreate the pods" without locating the hop.

**Chapter:** [C11](../03-kubernetes/11-cluster-networking.md#native-routing-measured).

</details>
