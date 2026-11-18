# Lab: Kubernetes networking

**Status: tested.** Part C11 (`run-c11.sh`, 6 checks) ran end to end on 2026-11-18 and passed every check
on its second run (the first failed two checks on a pod gateway address the script had hard-coded) and
again on a third run after review fixes that tightened several checks and added measurements.
It uses three kind clusters in turn, all `kindest/node:v1.37.0` on Docker Desktop 29.9.3: `c11` with
kind's default CNI (kindnet `v20260820-69b56db7`), `c11-cilium` with Cilium 1.20.4 installed by Helm in
VXLAN tunnel mode, and `c11-ipam` with a /28 pod range per node. C12 and C13 will add their parts.
**Time:** about 12 minutes to run (most of it Cilium image pulls), 45 minutes to read and try the
break-it exercises.
**Teaches:** C11.

## Prerequisites

Docker, `kind`, `kubectl`, `helm` (with access to `https://helm.cilium.io` and the Cilium images on
`quay.io`), and Python 3 for one address check (the handbook's `.venv` is used when present). Packet
captures run `nicolaka/netshoot:v0.9` in a node container's network namespace with
`docker run --net container:NODE`. The script deletes its clusters at the end; set `KEEP_CLUSTER=1` to
keep them.

## Part C11: the pod network

```bash
bash labs/06-kubernetes-networking/run-c11.sh
```

Files: `c11-kind.yaml` (three nodes, kindnet); `c11-cilium-kind.yaml` (three nodes, `disableDefaultCNI`);
`c11-ipam-kind.yaml` (one node, `podSubnet 10.250.0.0/24` and the controller manager's
`node-cidr-mask-size` set to 28). Results (two runs):

| Section | Measured |
|---|---|
| 1. Network model | p2's listener saw p1's own pod IP (no NAT); a node pinged a pod on another node; each pod IP inside its node's podCIDR (/24s of `10.244.0.0/16`) |
| 2. What the plugin set up | `10-kindnet.conflist`: `ptp` (host-local IPAM) then `portmap`; `/opt/cni/bin`: host-local, loopback, portmap, ptp; pod `eth0` a veth with a /24 address, default via the node range's `.1`; node `/32` route to the veth; one host-local lease file per IP holding the pod sandbox ID (equal to `crictl pods -q`) and `eth0`; kindnet's masquerade rules in nftables (3 lines, none in iptables); a deny-all-ingress NetworkPolicy on p2 blocked p1 (kindnet enforces policies) |
| 3. CNI by hand | `ptp` with `CNI_COMMAND=ADD` in a new netns: exit 0, result JSON (veth, `10.244.2.3/24`, gateway, routes), node /32 route, reachable from a pod on another node; `DEL`: address, route and lease gone |
| 4. Native routing | route per other node's podCIDR via its node IP; traceroute gateway → other node → pod; tcpdump on the node: pod IPs, no outer header; MTU 1500, DF ping 1472 ok, 1473 "message too long, mtu=1500" |
| 5. Overlay | before a CNI all nodes `NotReady` ("cni plugin not initialized"); Cilium Ready about 2 minutes after install; `cilium_vxlan` `dstport 8472`; routes `dev cilium_host ... mtu 1450`; tcpdump (`-T vxlan`): UDP node → node 8472 with the pod packet inside, `vni` one per pod plus 6 and 4 for Cilium's own traffic; DF ping 1422 ok, 1423 "mtu=1450" |
| 6. IPAM exhaustion | podCIDR `10.250.0.0/28`, allocatable pods 110; range `10.250.0.1-10.250.0.14`; 13 leases; of 20 pause pods 10 Running, 10 `ContainerCreating` with "no IP addresses available in range set"; 29 of 110 pods bound to the node |

Lessons kept in the script: kind does not give the first worker the first pod range, so the pod gateway
is derived from the node's podCIDR; review fixes made the NotReady check look for `NetworkPluginNotReady`
on every node, dropped a check that could not fail, compared the lease with the sandbox ID, and replaced
a fixed wait with a poll.

Break it further: a smaller node MTU under the overlay; delete a node route on kindnet; free addresses in
the /28 cluster; run the hand-made ADD twice.

## Teardown

Nothing to do: the script deletes its clusters (unless `KEEP_CLUSTER=1`; then
`kind delete cluster --name c11`, `c11-cilium` and `c11-ipam`).

## What you should now be able to explain

- What the network model requires, and what a CNI plugin does on ADD and DEL.
- How packets cross nodes with native routing and with an overlay, and what each does to the MTU.
- Why a node can run out of pod addresses while the scheduler still places pods.
