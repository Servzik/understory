# C11 Cluster networking and CNI models

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A10](../01-foundations/10-ip-routing-nat.md) (routing, ARP, NAT),
[C2](02-runtimes.md) (the pause sandbox and CRI), [B5](../02-life-of-a-request/05-pod-network-and-container.md)
(the last hop into a pod).

**Progress**

- [ ] I can state the Kubernetes network model and who implements it
- [ ] I can say exactly what a CNI plugin does on ADD and DEL, and what it returns
- [ ] I can compare bridge, routed, overlay and cloud-native pod networks and pick one
- [ ] I can explain how IPAM runs out and what the MTU has to be, with numbers
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Kubernetes defines what the pod network must do and leaves building it to a plugin. Most "the network is
broken" incidents in a cluster are plugin behaviour: pods stuck in `ContainerCreating` because a node ran
out of addresses, large responses that hang because of an MTU mismatch, traffic between nodes dropped
because a security group does not allow the overlay's UDP port, or a cluster that cannot grow because the
pod CIDR was sized for a demo. Choosing a design (overlay or native routing, node-local or VPC
addresses) is a decision that is very hard to change later, which is why interviewers ask about it.

## Mental model

**The network model**, as Kubernetes specifies it:

- every pod gets its own IP address, shared by its containers;
- pods can reach all other pods, on any node, without NAT: the address a pod sees for its peer is the
  peer's own address;
- agents on a node (the kubelet, system daemons) can reach every pod on that node (in practice, on all
  nodes).

**Who implements it**: the kubelet asks the container runtime (CRI) for a pod sandbox; the runtime creates
the network namespace and runs the **CNI** plugin chain from the lexically first configuration file in
`/etc/cni/net.d` (containerd loads one file by default, `max_conf_num = 1`; it also sets up `lo` itself,
which is why the `loopback` plugin sits in `/opt/cni/bin`):

```text
kubelet ──CRI RunPodSandbox──▶ containerd ──▶ new netns ──▶ exec /opt/cni/bin/<plugin>
                                                              env: CNI_COMMAND=ADD, CNI_CONTAINERID,
                                                                   CNI_NETNS, CNI_IFNAME=eth0, CNI_PATH,
                                                                   CNI_ARGS (K8S_POD_NAMESPACE, K8S_POD_NAME,
                                                                   K8S_POD_INFRA_CONTAINER_ID, K8S_POD_UID)
                                                              stdin: the network configuration (JSON)
                                                              stdout: the result (interfaces, IPs, routes)
                                     plugin: create the interface in the netns ─▶ ask IPAM for an address
                                             ─▶ set the address and routes ─▶ make the node route to it
```

`DEL` undoes it when the sandbox is removed. `CHECK` (spec 0.4.0 and later) verifies an attachment;
`STATUS` (spec 1.1.0) reports whether the plugin is ready for ADDs; `GC` (1.1.0) passes the attachments
the runtime still knows so the plugin can release the rest, such as leaked leases; `VERSION` lists the
spec versions a plugin supports. kindnet's configuration declares `cniVersion` 0.3.1, which predates
CHECK. The runtime also injects `runtimeConfig` for capabilities a plugin declares (port mappings for
`portmap`), and `CNI_ARGS` carries the pod's namespace and name, which is how plugins such as Cilium and
Calico tie an address to a pod. Until a network configuration exists, the runtime reports the network as
not ready and the kubelet keeps the node `NotReady`. A leftover file that sorts before the intended one
(for example after a CNI migration) silently wins; Cilium names its file `05-cilium.conflist` for that
reason.

## How it actually works

### What kindnet's plugin did (measured)

kind's default CNI is kindnet (the `kindest/kindnetd` image built in the kind repository; the separate
kubernetes-sigs/kindnet project ships its own plugin and IPAM instead). Its daemon writes
`/etc/cni/net.d/10-kindnet.conflist` on each node: a
chain of two standard plugins, **`ptp`** (a veth pair, one end in the pod, the other on the node, and a
point-to-point route) with **`host-local`** IPAM over the node's `spec.podCIDR`, then **`portmap`** for
`hostPort`. The node had only `host-local`, `loopback`, `portmap` and `ptp` in `/opt/cni/bin`.

On a three-node cluster each node got a /24 out of `10.244.0.0/16`: that is kind's default pod subnet,
which kubeadm passes to the controller manager as `--cluster-cidr` (which has no default of its own)
together with `--allocate-node-cidrs`; /24 is the default `--node-cidr-mask-size` for IPv4
(`--node-cidr-mask-size-ipv4` and `-ipv6` for dual stack). For a pod `p1` on `c11-worker`:

- **In the pod**: `eth0` is the pod end of a veth with `10.244.2.2/24`; routes: `default via
  10.244.2.1`, the /24 via the same gateway, and the gateway itself as a link route. All traffic goes to
  the node.
- **On the node**: `10.244.2.2 dev vethc1b8bd13 scope host`, a /32 route to the host end of that veth,
  so the node can deliver to the pod without a bridge.
- **IPAM**: `host-local` keeps one file per leased address in `/run/cni-ipam-state/kindnet/`, named by
  the IP and holding the pod sandbox's ID (the lab compared it with `crictl pods`) and the interface
  name, plus `last_reserved_ip.0` and a lock file.
- **Beyond the plugin**: the conflist has `"ipMasq": false` because the kindnet daemon installs its own
  masquerade rules for traffic leaving the cluster's pod range (the run counted them on the node:
  three `masquerade` lines in nftables, none in iptables). This kindnet also enforces NetworkPolicy: with a deny-all-ingress policy on `p2`, nothing reached its listener and `p1`'s connection failed (exit 1); without that, a CNI that ignores policies accepts them silently.

### A CNI call by hand (measured)

The lab ran the `ptp` plugin directly on a node, with the same configuration and the CNI environment
variables (`CNI_COMMAND=ADD`, `CNI_CONTAINERID=handmade-1`, `CNI_NETNS=/var/run/netns/handmade`,
`CNI_IFNAME=eth0`, `CNI_PATH=/opt/cni/bin`). It exited 0 and printed the result a runtime records:
`interfaces` (the host-side veth and `eth0` in the sandbox), `ips` (`10.244.2.3/24`, gateway
`10.244.2.1`) and `routes`. The namespace had `eth0` with that address, the node a new /32 route to it,
and a pod on another node could ping it. `CNI_COMMAND=DEL` with the same input removed the address, the
node's route and the lease file. That is the whole contract: a plugin is a program with environment
variables and JSON in, JSON out, called once per sandbox.

### Native routing (measured)

Each kindnet daemon adds a route on its node for every other node's podCIDR, via that node's IP:
`10.244.1.0/24 via 172.18.0.4 dev eth0`. All nodes are on one Docker network, so plain routes are enough.
(Figures in this section are from the first run; kind assigns ranges to nodes in no fixed order.)
A traceroute from `p1` to `p2` on the other node showed three hops: the pod's gateway `10.244.2.1`, the
other node `172.18.0.4`, then `p2`. On the node's `eth0`, `tcpdump` showed `IP 10.244.2.2 > 10.244.1.2:
ICMP echo request`. The capture filter `icmp` matches only the outermost IP header's protocol, so seeing
the pod addresses there rules out any encapsulation. Consequently the pod MTU equals the
node's: 1500, and a ping with the don't-fragment bit carried 1472 bytes of data (1500 − 20 IP − 8 ICMP)
while 1473 failed with "message too long, mtu=1500".

Native routing needs the network between nodes to know the pod ranges: same L2 segment (kindnet, Flannel
`host-gw`), BGP announcements (Calico, Cilium's BGP control plane, kube-router), or cloud route tables.
Cloud firewalls must allow pod addresses, and anti-spoofing (AWS source/destination check) must be off
for routes that point at instances.

### An overlay (measured)

A second cluster started with `disableDefaultCNI: true`. Before any CNI, every node was `NotReady`:
"container runtime network not ready: NetworkReady=false reason:NetworkPluginNotReady message:Network
plugin returns error: cni plugin not initialized". Installing Cilium 1.20.4 with Helm in VXLAN tunnel mode
(`routingMode=tunnel`, `tunnelProtocol=vxlan`, `ipam.mode=kubernetes` so it used the same per-node
ranges) made them `Ready` about two minutes later, mostly image pulls. Then:

- the node had a `cilium_vxlan` device, `dstport 8472`, and routes to other nodes' pod ranges
  `via ... dev cilium_host ... mtu 1450`; the pod's default route also carried `mtu 1450` (its `eth0`
  stayed 1500);
- on the node's `eth0`, each ping left as UDP from node to node port 8472 (`172.18.0.2.53205 >
  172.18.0.3.8472`) with the pod packet inside (`IP 10.244.1.84 > 10.244.2.125: ICMP echo request`).
  Without help `tcpdump` decodes port 8472 as "OTV", a different protocol with the same header layout;
  `-T vxlan` makes it say VXLAN. Cilium carries the source endpoint's security identity in the VXLAN
  network identifier: in the first run the requests from `p1` carried 2160 and the replies from `p2`
  23400 (the two pods have different labels, so different identities), and Cilium's own traffic carried
  6 (remote node) and 4 (health), its reserved identities; with `tcpdump -T vxlan` a third run showed `vni 1811` for one pod, `vni 31397` for the other, and `vni 6` and `4` for Cilium's own traffic;
- the largest unfragmented ping data fell to **1422 bytes**. VXLAN over IPv4 costs 50 bytes of the
  underlay MTU: the inner Ethernet header 14, outer IPv4 20, UDP 8, VXLAN 8 (the outer Ethernet header
  is outside the MTU); over an IPv6 underlay it is 70. These limits are the sender's own route MTU
  ("local error"), not a probe of the path.

Overlays work on any underlay that connects the nodes, keep pod addresses out of the infrastructure, and
cost an encapsulation header, some CPU (less with NIC offloads), a smaller MTU, and packets that
firewalls and flow logs see as node-to-node UDP.

### IPAM: where pod IPs come from

With node-local IPAM, the controller manager (`--allocate-node-cidrs`, `--cluster-cidr`,
`--node-cidr-mask-size`) gives each node a block in `spec.podCIDR`, and the plugin's IPAM hands out
addresses from it. Other designs: Calico allocates small blocks to nodes on demand; Cilium has its own
cluster pool or uses the node's podCIDR; cloud CNIs (AWS VPC CNI, Azure CNI, GKE alias IPs) give pods
addresses from the VPC itself, with provider-specific limits: the AWS VPC CNI (and Cilium's ENI mode)
by network interfaces per instance type and secondary addresses per interface (prefix delegation hands
out /28 prefixes instead), GKE by a per-node secondary range of twice `maxPods` (a /24 for 110), and
classic Azure CNI by pre-allocating `maxPods` addresses per node from the subnet (Azure CNI Overlay keeps
pods off the virtual network).

**It runs out.** The lab built a cluster whose controller manager used `--node-cidr-mask-size=28`:
the node's podCIDR was `10.250.0.0/28` while its allocatable pod count stayed 110. `host-local`'s range
was `10.250.0.1-10.250.0.14`, the gateway took one address, and three system pods held three more. Of 20
new pause pods, **10 ran and 10 stayed in `ContainerCreating`**, each with `FailedCreatePodSandBox`:
"plugin type="ptp" failed (add): failed to allocate for range 0: no IP addresses available in range set:
10.250.0.1-10.250.0.14". `host-local` held 13 leases. The scheduler never knew: it checks the pods
allocatable, not addresses. In the third run 29 pods were bound to that node (system pods with host networking count too) against 110 allowed.

Planning arithmetic: a /16 cluster CIDR with /24 per node serves 256 nodes of about 250 addresses each
(pods per node are capped by `maxPods`); when the cluster CIDR has no free block, a new node gets no
podCIDR and a `CIDRNotAvailable` event;
`maxPods` must fit the node's block (110 fits a /24); IPv4 VPC designs need subnets sized for nodes ×
pods; leaked leases (a lease file whose container no longer exists) eat ranges silently.

### MTU

The pod MTU must be the underlay MTU minus the encapsulation: 1500 for native routing on a 1500 network,
1450 for VXLAN over IPv4, less for Geneve with options, WireGuard (60 or 80 bytes) or IPsec, and more with
jumbo frames (9001 on AWS inside a VPC). Too large, and packets above the real path MTU are dropped or
need fragmentation; if the ICMP "fragmentation needed" messages are filtered, path MTU discovery fails
and connections hang on large transfers while small requests work
([TS-04](../interview-bank/troubleshooting-scenarios.md)). Plugins usually detect the MTU from the node's
interface; set it explicitly when the underlay differs between node pools or when encrypting.

## Hands-on

```bash
bash labs/06-kubernetes-networking/run-c11.sh                  # about 12 minutes; three kind clusters in turn
KEEP_CLUSTER=1 bash labs/06-kubernetes-networking/run-c11.sh   # keep them to explore
```

Commands to know:

```bash
cat /etc/cni/net.d/*; ls /opt/cni/bin                    # on a node: which plugins, which config
kubectl get nodes -o custom-columns=NAME:.metadata.name,POD_CIDR:.spec.podCIDR
ip route; ip -d link show                                  # on a node: routes to other nodes' pods, tunnel devices
kubectl exec POD -- ip route; kubectl exec POD -- cat /sys/class/net/eth0/mtu
ping -M do -s 1472 POD_IP                                  # path MTU test (data size = MTU − 28)
tcpdump -ni eth0 udp port 8472                             # VXLAN on the wire (Flannel and Cilium use 8472)
kubectl get events -A --field-selector reason=FailedCreatePodSandBox
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-networking.md) lists the files):

1. In the Cilium cluster, set the MTU of one node's `eth0` to 1400. What happens to a 1422-byte ping
   between pods on different nodes, and to a 1300-byte one?
2. On a kindnet node, delete the route to another node's podCIDR. Which pod-to-pod paths break, and how
   long until kindnet puts it back?
3. In the /28 cluster, delete five running `fill` pods. Which pending pods start, and how fast?
4. Run the hand-made ADD twice with the same container ID. What does host-local do?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| New node stays `NotReady` | No CNI configuration yet (plugin not installed, or its DaemonSet cannot run there) | Node condition "cni plugin not initialized" | Fix the CNI DaemonSet (tolerations, image, permissions) |
| Pods stuck `ContainerCreating` | IPAM exhausted, or the plugin failing | `FailedCreatePodSandBox` with the plugin's error | Bigger ranges, `maxPods` to fit, clean leaked leases, more subnet space |
| Pod-to-pod fails only across nodes | Missing routes (native), blocked encapsulation (overlay), anti-spoofing | traceroute stops at the node; tcpdump on both nodes | Routes or BGP (TCP 179); allow the encapsulation: UDP 8472 (Flannel and Cilium VXLAN), 4789 (Calico VXLAN, the IANA port), 6081 (Geneve), IP protocol 4 (Calico IP-in-IP, `tunl0`); disable source/destination checks |
| Small requests work, large ones hang | Pod MTU above the path MTU, ICMP filtered | DF ping succeeds below, fails above a size; TCP retransmissions of full segments | Set the CNI MTU to underlay minus overhead; allow ICMP fragmentation-needed |
| Pod sees the wrong source address | SNAT where the model says none (a misconfigured masquerade rule) | Peer's view of the source IP | Fix the masquerade exclusions for the pod and service ranges |
| Cluster cannot add nodes | Cluster CIDR has no free node blocks | Node without `spec.podCIDR`; `CIDRNotAvailable` event | Add a pod CIDR or plan larger from the start |

## Trade-offs and alternatives

| Design | How packets cross nodes | Pros | Cons | Examples |
|---|---|---|---|---|
| Bridge + host routes | node bridge, plain routes, shared L2 | simple | needs L2 adjacency or routes | Flannel `host-gw`, the `bridge` plugin |
| Routed (BGP) | pod ranges announced to the network | no encapsulation, full MTU, visible pod IPs | network team must accept BGP; route scale | Calico BGP, Cilium BGP, kube-router |
| Overlay (VXLAN, Geneve) | encapsulated node to node | works on any underlay, pods hidden from it | MTU and CPU cost, harder to see in flow logs | Flannel VXLAN, Calico VXLAN, Cilium tunnel, OVN-Kubernetes, Antrea |
| Cloud-native (VPC IPs) | the cloud network routes pod IPs | no overlay, pods are first-class in the VPC | consumes VPC addresses, per-node limits | AWS VPC CNI, Azure CNI, GKE VPC-native |

Defaults: overlay when you do not control the underlay; native or cloud-native routing when you need
full MTU, pod IPs visible to the network, or lowest latency, and can plan addresses.

## Production concerns

- **Address planning** is the decision that is hardest to change: cluster CIDR, per-node block,
  `maxPods`, Service CIDR, and for VPC CNIs subnet sizes, prefix delegation and secondary CIDRs. Leave
  room for growth and for a second cluster.
- **MTU** set deliberately per environment, especially with encryption or mixed node pools.
- **Firewalls and security groups** between nodes must allow the overlay port or pod ranges; test
  cross-node and cross-zone pod traffic after every network change.
- **Monitoring**: `FailedCreatePodSandBox` events, IPAM pool usage, CNI DaemonSet health, node
  `NetworkUnavailable` and Ready conditions.
- **Upgrading or replacing a CNI** is a disruptive operation: plan node-by-node migrations.

## Common misconceptions

- **"Kubernetes does the pod networking."** It defines the model; the CNI plugin builds it.
- **"Pods talk to each other through NAT."** Measured: the listener saw the sender's own pod IP.
- **"maxPods protects the node's IP range."** Measured: 10 pods stuck with 29 of 110 pods used.
- **"An overlay is always slower."** It costs an encapsulation header and some CPU; whether that matters
  depends on the workload and offloads.
- **"The MTU only matters for jumbo frames."** A 50-byte overlay header breaks large transfers if the pod
  MTU is not reduced.

## Interview section

### Say it out loud (about 60 seconds)

> Kubernetes only defines the network model: every pod has its own IP and reaches every other pod
> without NAT. The CNI plugin builds it: when the runtime creates a pod sandbox it runs the plugin with
> CNI_COMMAND=ADD, the namespace path and the interface name, config on stdin; the plugin creates the
> interface, gets an address from IPAM, sets routes and prints the result. In a lab, running kindnet's
> ptp plugin by hand created a veth, leased an address and a node route, and DEL removed them. Between
> nodes, packets are either routed natively, as kindnet does with a route per node's pod range and full
> 1500 MTU, or encapsulated, as Cilium's VXLAN did, UDP 8472 with a 50-byte header that drops the pod MTU
> to 1450. Per-node ranges run out: a /28 left 10 of 20 pods stuck in ContainerCreating.

### Fundamental

**Q1. What does a CNI plugin do when a pod starts?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the CNI contract and who calls it.

**Strong answer.** The kubelet asks the container runtime for a pod sandbox; the runtime creates the
network namespace and executes the plugins listed in `/etc/cni/net.d`, passing `CNI_COMMAND=ADD`, the
container ID, the namespace path, the interface name and the plugin path as environment variables and the
network configuration as JSON on stdin; `CNI_ARGS` adds the pod's namespace and name, and the runtime
injects `runtimeConfig` such as port mappings. Only the lexically first config file is used by default.
The plugin creates an interface in the namespace (a veth, or
something more specialised), calls its IPAM plugin for an address, configures address and routes,
makes the node able to reach the pod, and prints a result with interfaces, IPs and routes; chained
plugins such as `portmap` then run with that result. DEL reverses it. In a lab I ran kindnet's `ptp`
plugin by hand with those variables: it created the veth, leased `10.244.2.3` from `host-local`, added a
node route, and DEL removed all three.

**Follow-ups.** *What if no CNI is configured?* The runtime reports the network not ready and the node
stays `NotReady`. *Where are leases kept with host-local?* One file per IP under its data directory.

**Weak answer:** "kube-proxy assigns pod IPs."

</details>

**Q2. What is the Kubernetes network model, and why no NAT?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the requirements and their rationale.

**Strong answer.** Every pod has its own IP; pods reach all pods on all nodes without NAT; node agents
reach pods. Without NAT, a pod's address is the same everywhere, so applications, service discovery,
logs and policies can use it directly, and ports never collide between pods because each has its own
namespace. In a lab, a listener in one pod saw the connecting pod's own IP from another node. NAT still
appears at the edges: Services (DNAT to a pod, C12) and egress to outside the cluster (usually SNAT to
the node's address).

**Follow-ups.** *Does the model require overlays?* No; any design that delivers pod IPs works.

**Weak answer:** "Pods share the node's IP and use different ports."

</details>

### Senior

**Q3. Overlay or native routing for a new cluster? Argue it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** trade-offs with numbers.

**Strong answer.** An overlay (VXLAN or Geneve) needs only node-to-node connectivity, keeps pod ranges
out of the network, and is the easy default; it costs a header (50 bytes for VXLAN over IPv4, measured as
the largest DF ping falling from 1472 to 1422 bytes), CPU for encapsulation where offloads are missing,
and observability, since firewalls and flow logs see node-to-node UDP 8472. Native routing (BGP,
cloud routes, or a shared L2 like kindnet's per-node routes) gives full MTU and pod IPs visible to the
network, at the price of the network having to carry the pod ranges. On a cloud, VPC-native CNIs give
pods real VPC addresses and make security groups and load balancers target pods directly, but consume
subnet space. I pick overlay when I do not control the underlay, VPC-native on a cloud where addresses
are planned, BGP in data centres where the network team will peer.

**Follow-ups.** *Can you mix?* Calico (`CrossSubnet` modes) and Flannel (VXLAN with `DirectRouting`)
route natively within a subnet and encapsulate across subnets. *Encryption?* WireGuard or IPsec adds more overhead and lowers the MTU again.

**Weak answer:** "Overlays are slow, never use them."

</details>

**Q4. After moving to a new network, small API calls work but large responses hang. What is wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** MTU reasoning and a proof.

**Strong answer.** Packets above the real path MTU are dropped, and path MTU discovery is failing because
the ICMP "fragmentation needed" messages are filtered, so TCP keeps retransmitting full-size segments. It
shows only for transfers that fill segments. Prove it with don't-fragment pings of increasing size
between pods (and nodes) to find the largest that passes, and compare with the pod's route MTU: in a lab,
native routing passed 1472 bytes of data (MTU 1500) and the VXLAN overlay 1422 (MTU 1450). Fix by setting
the CNI's MTU to the underlay MTU minus encapsulation and encryption overhead, and allowing ICMP type 3
code 4; MSS clamping helps at network edges.

**Follow-ups.** *Why does curl of a small endpoint work?* Its packets are below the limit.

**Weak answer:** "Increase the timeouts."

</details>

### Staff

**Q5. Design pod addressing for 40 clusters on AWS that must reach each other and on-premises systems.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** address planning, CNI choice and growth.

**Strong answer.** Decide first whether pods need routable addresses outside their cluster. If yes, use
the VPC CNI with prefix delegation (more pods per node from /28 prefixes) and plan non-overlapping VPC
and secondary CIDRs per cluster, possibly from the 100.64.0.0/10 shared space for pods to save RFC 1918
space, with Transit Gateway routing; if pods only need to be reached through load balancers, an overlay (for example
Cilium cluster-pool with VXLAN) or EKS custom networking on a 100.64.0.0/10 secondary CIDR with
overlapping per-cluster pod ranges saves addresses, with SNAT or a private NAT gateway at egress (Cilium's
ENI mode, like the VPC CNI, uses VPC addresses and cannot overlap). Size
per-node blocks to `maxPods`, leave room to add nodes and clusters, keep a central IP plan, monitor
subnet and IPAM usage, and set the MTU deliberately (9001 inside a VPC, 8500 through Transit Gateway, 1500 over VPN,
inter-region peering and the internet, minus encapsulation). Plan network policy and observability with the same CNI.

**Follow-ups.** *What breaks first as the fleet grows?* Address space and per-node IP limits. *IPv6?*
Removes exhaustion, adds dual-stack complexity.

**Weak answer:** "Use the default 10.244.0.0/16 everywhere."

</details>

More entries: [interview bank, Kubernetes networking](../interview-bank/kubernetes-networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Model | pod IP per pod; pod-to-pod without NAT; nodes reach pods |
| CNI ADD (measured by hand) | env `CNI_COMMAND`, `CNI_CONTAINERID`, `CNI_NETNS`, `CNI_IFNAME`, `CNI_PATH` (+ `CNI_ARGS` from the runtime); config on stdin (+ `runtimeConfig`); result JSON out |
| kindnet (measured) | `ptp` + `host-local` + `portmap`; pod /24 address, default via `.1`; node /32 route per pod; route per other node's podCIDR |
| Native routing (measured) | pod IPs on the wire; MTU 1500; DF ping 1472 ok, 1473 "message too long" |
| VXLAN overlay (measured) | Cilium, UDP 8472 node to node; route MTU 1450; DF ping 1422 ok, 1423 fails; 50 bytes (inner Ethernet 14 + IP 20 + UDP 8 + VXLAN 8) |
| No CNI (measured) | nodes `NotReady`: "cni plugin not initialized" |
| IPAM (measured) | /28: 13 leases; 10 of 20 pods `ContainerCreating`, "no IP addresses available in range set"; maxPods 110 |
| Defaults | /24 per node from the cluster CIDR; maxPods 110 |

## Self-check

<details markdown="1"><summary>1. Why did the pod's route table send everything, even its own /24, via 10.244.2.1?</summary>

With `ptp` the pod's only neighbour is the node end of the veth; the node routes each pod by a /32, so
even pods on the same node are reached through the node.

</details>

<details markdown="1"><summary>2. Why were the largest unfragmented pings 1472 and 1422 bytes?</summary>

1500 minus 20 (IP) and 8 (ICMP) is 1472; the VXLAN overlay's route MTU is 1450, minus 28 is 1422.

</details>

<details markdown="1"><summary>3. Why did the scheduler place pods the network could not serve?</summary>

It only checks the node's pods allocatable (110), not the IP range (13 usable addresses).

</details>

<details markdown="1"><summary>4. What did the CNI plugin need from its caller, and what did it return?</summary>

The command, container ID, network namespace path, interface name and plugin path in environment
variables (a runtime also passes `CNI_ARGS` with the pod's identity) and the network configuration on
stdin; it returned interfaces, IPs and routes as JSON.

</details>

<details markdown="1"><summary>5. Why were the nodes NotReady before Cilium was installed?</summary>

The runtime reported its network not ready because no CNI configuration existed, and the kubelet
reflects that in the node's Ready condition.

</details>

## Sources

- Kubernetes documentation: cluster networking (the network model); network plugins. <https://kubernetes.io/docs/concepts/cluster-administration/networking/>, <https://kubernetes.io/docs/concepts/extend-kubernetes/compute-storage-net/network-plugins/>
- CNI specification. <https://github.com/containernetworking/cni/blob/main/SPEC.md>
- CNI reference plugins (ptp, host-local, portmap, bridge). <https://www.cni.dev/plugins/current/>
- kind's kindnetd image (the CNI measured here). <https://github.com/kubernetes-sigs/kind/tree/main/images/kindnetd>
- containerd CRI configuration (`max_conf_num`, CNI). <https://github.com/containerd/containerd/blob/main/docs/cri/config.md>
- Calico network requirements (ports). <https://docs.tigera.io/calico/latest/getting-started/kubernetes/requirements>
- Cilium documentation: routing (encapsulation and native routing); MTU. <https://docs.cilium.io/en/stable/network/concepts/routing/>
- RFC 7348, Virtual eXtensible Local Area Network (VXLAN). <https://www.rfc-editor.org/rfc/rfc7348>
- kube-controller-manager reference (`--cluster-cidr`, `--node-cidr-mask-size`, `--allocate-node-cidrs`). <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/>
- AWS VPC CNI (secondary IPs, prefix delegation). <https://github.com/aws/amazon-vpc-cni-k8s>
