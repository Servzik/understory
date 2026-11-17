# B5 Pod network and the container

**Reading time:** 22 minutes · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B4 Cluster entry and the Service layer](04-cluster-entry-and-services.md)

## Why this exists

A packet is now addressed to a pod IP such as `10.244.2.15`. That address is not on any physical
network card. It belongs to an interface inside an isolated network namespace on some node. Something
has to get the packet to the right node, then into the right namespace, check that it is allowed,
and hand it to a process that is listening. Then the answer has to find its way back through every
rewrite made on the way in. This page covers that last stretch and the return journey.

## Mental model

Each pod is a room with one door. The door is one end of a virtual cable (a **veth pair**); the other
end is in the corridor, which is the node's own network stack. The node is a small router: it knows
which door leads to which room, and it knows that rooms in other buildings are reached through the
building's main entrance.

Where the analogy breaks: the "rooms" share one kernel. Isolation is a matter of the kernel keeping
separate tables per namespace, not of separate machines, and a packet moving from corridor to room
is a function call, not a transmission.

## The Kubernetes network model

Kubernetes does not implement pod networking. It states three requirements and leaves the rest to a
plugin:

1. Every pod has its own IP address.
2. Every pod can reach every other pod's IP without NAT.
3. Agents on a node can reach all pods on that node.

The plugin follows the **CNI** (Container Network Interface) contract. When the kubelet creates a
pod, the container runtime creates a new network namespace and calls the CNI plugin with `ADD`. The
plugin must create an interface in that namespace, assign an IP from its address pool (IPAM), and
set up whatever routing makes the IP reachable. On pod deletion it is called with `DEL` to undo it.

## How a packet gets into the pod

```mermaid
flowchart TB
    subgraph NodeA[Node A · 192.168.1.10]
      ethA[eth0]
      rA[Routing table<br/>10.244.2.0/24 via Node B]
    end
    subgraph NodeB[Node B · 192.168.1.11]
      ethB[eth0]
      rB[Routing table<br/>10.244.2.15 dev veth7c1a]
      vh[veth7c1a<br/>host end]
      subgraph Pod[Pod netns · 10.244.2.15]
        ve[eth0<br/>pod end]
        sock[Listening socket :8080]
      end
    end
    ethA -->|"packet to 10.244.2.15"| ethB
    ethB --> rB --> vh --> ve --> sock
```

**On the destination node.** The packet arrives on the node's real interface. The node's routing
table has an entry for the pod's IP that points at the host end of that pod's veth pair. The kernel
pushes the packet into the host end; it emerges from the pod end, named `eth0` inside the pod's
namespace, where the pod's own network stack delivers it to the socket.

Two common ways to attach the host end:

| Attachment | How | Used by |
|---|---|---|
| **Bridge** | Host ends are ports on a Linux bridge (a virtual switch); the node routes to the bridge's subnet and the bridge switches by MAC address | Classic bridge plugin, Flannel |
| **Routed, point-to-point** | No bridge. One `/32` route per pod pointing at its veth | kindnet, Calico, Cilium, AWS VPC CNI |

Routed is now more common: no layer-2 broadcast domain, no ARP flooding, and policy can be applied
per interface.

**Between nodes.** The harder question is how node A knows that `10.244.2.15` lives on node B. There
are three families of answer, and choosing between them is a standard design question.

| Model | How the packet crosses | Overhead | Pod IPs routable outside the cluster | Limits |
|---|---|---|---|---|
| **Overlay** (VXLAN, Geneve) | The whole pod packet is wrapped in a UDP packet addressed node to node, and unwrapped on arrival | 50 bytes per packet for VXLAN on IPv4; CPU for encapsulation | No | Works on any network; harder to capture and reason about; MTU must be reduced |
| **Native routing** | The underlying network is told the routes: a route per node's pod range, installed statically or advertised with BGP | None | Yes, if the network accepts the routes | Needs a network you control, or a cloud route table with its entry limits |
| **Cloud-native (ENI)** | Pods get real VPC addresses from secondary IPs or prefixes on the node's network interfaces | None | Yes: pods are first-class VPC citizens | Consumes VPC address space; pod density per node is capped by interface limits |

**Why overlays exist.** The physical network knows how to deliver packets between nodes. It knows
nothing about pod ranges, and on a network you do not control (or do not want to reconfigure) you
cannot teach it. Encapsulation hides pod addresses inside ordinary node-to-node packets, so the
underlying network needs no changes.

**What an overlay costs.** A VXLAN header adds an outer IP header (20 bytes), UDP header (8), VXLAN
header (8) and the inner Ethernet header (14): 50 bytes. On a 1500-byte network the pod interface's
MTU must be set to 1450 or the encapsulated packet will not fit. Get this wrong and you have the
failure in [B6](06-failures-and-timing.md#8-mtu-black-holes). There is also CPU cost, and captures on
the node's interface show UDP between nodes unless your tool decodes the inner packet.

## NetworkPolicy: where the packet may be dropped

By default every pod can talk to every pod. A `NetworkPolicy` selects pods and lists what may connect
to them (ingress) and what they may connect to (egress). Once any policy selects a pod for a
direction, everything not explicitly allowed in that direction is denied.

Three facts that matter on the request path:

- **The API server does not enforce policy.** The CNI plugin does, on each node, with iptables or
  nftables rules, or with eBPF programs attached to the pod's veth. A cluster whose plugin does not
  implement NetworkPolicy accepts the objects and silently ignores them.
- **Enforcement is stateful.** Policy is evaluated when a connection is established. Replies on an
  allowed connection are allowed automatically.
- **A denied packet is dropped, not rejected.** The client sees a hang and then a timeout, not
  "connection refused". A timeout on a path that used to work, after someone applied a policy, is the
  signature.

The most common self-inflicted outage: applying a default-deny egress policy and forgetting DNS.
Every lookup then times out and every dependency appears to be down. Always allow UDP and TCP port 53
to the cluster DNS first.

## Service mesh on the path

If the pod is in a service mesh, a proxy is inserted that the application does not know about.

### Sidecar mode

An Envoy proxy runs as an extra container in the pod. A set of iptables rules in the pod's network
namespace, installed by an init container or by a CNI plugin, redirects traffic so that it passes
through the proxy:

1. The inbound packet for port 8080 arrives in the pod's namespace.
2. A `PREROUTING` rule redirects it to the sidecar's inbound port (15006 in Istio).
3. The sidecar terminates mutual TLS, checks the peer's identity against authorisation policy,
   records metrics and traces, and opens a new plain connection to `127.0.0.1:8080`.
4. The application sees a connection from localhost.

Outbound traffic from the application is redirected the same way (to port 15001), and the sidecar
chooses a destination pod, opens an mTLS connection to that pod's sidecar and applies retries and
timeouts.

So one application-to-application request now crosses two extra proxies and is two additional
TCP connections. The costs are concrete: latency added at each proxy (commonly a few milliseconds at
p99, more under CPU throttling), memory and CPU per pod, start-up ordering problems (the app starts
before the proxy is ready) and shutdown ordering (the proxy exits before the app has drained).
Native sidecar containers, GA in Kubernetes 1.33, fix the ordering by starting sidecars before and
stopping them after the main containers.

### Ambient mode

Istio's ambient mode (GA since Istio 1.24) removes the per-pod proxy. A per-node proxy called
**ztunnel** handles layer 4: mTLS, identity and simple authorisation. Traffic is still redirected
inside the pod's network namespace, but to ztunnel rather than to a sidecar, and is carried between
nodes in an mTLS tunnel (HBONE, port 15008). Layer-7 features (routing by header, retries, HTTP
authorisation) are provided only for workloads that opt in, by sending their traffic through a
shared Envoy called a **waypoint**.

The trade: far less overhead and no pod restarts to join the mesh, in exchange for a shared per-node
component whose failure affects every pod on the node, and a more involved path when layer-7
features are on.

## Inside the container

The packet has reached the pod's network namespace. "Container networking" is nothing more than a
process that was started inside that namespace. All containers in a pod share it, which is why they
can reach each other on `localhost` and cannot both bind the same port.

What must be true for the request to be served:

1. **A socket is listening on the right address.** A process bound to `127.0.0.1:8080` accepts
   connections only from inside the pod. Kubernetes sends traffic to the pod IP, so the application
   must bind `0.0.0.0` (or the pod IP). This is the most common cause of "works with port-forward,
   fails through the Service", because port-forward connects from inside the namespace.
2. **The handshake completes and the connection enters the accept queue**
   ([B2](02-tcp-tls-http.md#what-happens-on-the-server-two-queues)). The kernel does this with no
   help from the application.
3. **The application calls `accept()`.** How quickly depends on its concurrency model:

    | Model | Examples | What saturation looks like |
    |---|---|---|
    | Event loop, single thread | Node.js, NGINX worker | One slow synchronous operation blocks everything; accept queue grows |
    | Thread or process pool | Gunicorn sync workers, classic Java servlet containers | All workers busy; new connections wait in the accept queue |
    | Lightweight threads | Go, Java virtual threads | Scales with memory; saturates on a downstream pool (database connections) instead |

4. **The pod is Ready.** Readiness is not checked per request. It decides whether the pod's IP is in
   the EndpointSlices at all. A pod that is running but not Ready simply receives no Service traffic.

Because the kernel completes handshakes on its own, a connection can succeed against an application
that is completely stuck. TCP-level health checks therefore prove very little; an HTTP check that
exercises the request path is the minimum.

## The return path

The response retraces the path, and every rewrite is undone by the hop that made it, using the state
it stored:

| Hop | On the way in | On the way back |
|---|---|---|
| Sidecar or ztunnel | Terminated mTLS, opened a local connection | Relays the response on the original connection |
| Service NAT on the node | DNAT ClusterIP to pod IP; maybe SNAT client to node | conntrack reverses both: source becomes the ClusterIP again, destination the original client |
| Gateway proxy | Terminated the balancer's connection, opened one to the pod | Relays the response downstream |
| Load balancer (L7) | Terminated, opened upstream connection | Relays |
| Load balancer (L4) | Rewrote or encapsulated | Reverses using its flow table, or is skipped with direct server return |
| Edge | Terminated the user's connection | Relays, possibly storing the response in cache |

**The rule that makes NAT work: the reply must pass through the same device that did the
translation**, because that is where the conntrack entry is. This is why `externalTrafficPolicy:
Cluster` has to SNAT (see [B4](04-cluster-entry-and-services.md#path-1-nodeport)).

**Asymmetric routing** is when the reply takes a different path from the request. It breaks anything
stateful on the path:

- A stateful firewall or security group that sees a reply for a connection it never saw start will
  drop it.
- Linux's reverse-path filter (`net.ipv4.conf.*.rp_filter=1`) drops a packet if the route back to its
  source does not go out of the interface it arrived on. Pods or nodes with two interfaces hit this.
- A NAT device that sees only the reply has no entry to reverse.

The symptom is usually that SYNs arrive and SYN-ACKs leave, yet the connection never establishes.
Capture on both ends to see which direction is lost.

## Hands-on

```bash
# Find the pod's node, IP and the host-side veth
kubectl get pod cart-7d9c -n shop -o wide
PID=$(crictl inspect --output go-template --template '{{.info.pid}}' "$(crictl ps --name cart -q | head -1)")

# Enter only the network namespace: node tools, pod's network
nsenter -t "$PID" -n ip addr                 # eth0@ifNN: NN is the ifindex of the host end
nsenter -t "$PID" -n ss -ltnp                # what is listening, and on which address
nsenter -t "$PID" -n ip route
ip -o link | grep "^NN:"                     # on the node: the matching host veth

# How does this node reach other nodes' pods?
ip route | grep 10.244                       # plain routes = native; a vxlan/geneve device = overlay
ip -d link show type vxlan                   # overlay parameters, if any
ip link show eth0 | grep -o 'mtu [0-9]*'     # compare with the pod's eth0 MTU

# Watch the request arrive at the pod's veth and at its socket
tcpdump -ni vethXXXX 'tcp port 8080 and tcp[tcpflags] & tcp-syn != 0'
nsenter -t "$PID" -n tcpdump -ni eth0 -A 'tcp port 8080' | head -40

# Is policy in the way?
kubectl get networkpolicy -n shop
```

`nsenter -t <pid> -n` is the key technique: it runs a command from the node (so every debugging tool
is available) inside the pod's network namespace (so you see exactly what the pod sees). It works for
distroless images that contain no shell.

## How it breaks and how to debug it

| Symptom | Hypotheses, most likely first | Check |
|---|---|---|
| Timeout to the pod IP from another node, works on the same node | Cross-node routing or overlay broken; node firewall or security group blocks the overlay port or pod range | `ip route`; capture on both nodes' `eth0` for the encapsulated packet |
| Timeout after a policy change | NetworkPolicy drop | Remove or widen the policy on a test pod; CNI flow logs |
| Everything "down" after default-deny egress | DNS blocked | `nslookup` from the pod; allow port 53 |
| Small requests work, large ones hang | MTU mismatch | `ping -M do -s 1472 <podIP>`; compare MTUs |
| Connection refused on the pod IP, works via port-forward | App bound to `127.0.0.1` | `nsenter ... ss -ltnp` |
| Connects, then hangs with no response | App not calling `accept()` or stuck; sidecar not ready | `ss -ltn` for accept-queue depth; app thread dump; proxy readiness |
| SYN arrives, SYN-ACK leaves, never established | Asymmetric return path; `rp_filter` | Capture at both ends; check routes back to the source |
| p99 latency up after enabling a mesh | Proxy CPU throttled; extra connection setup; mTLS handshakes on cold connections | Proxy CPU limits and throttling metrics; connection pool settings |
| `kubectl exec` works but pod has no IP or "failed to set up sandbox" events | CNI failure, IP pool exhausted | `kubectl describe pod`; CNI plugin logs |

## Trade-offs

- **Overlay or native routing?** Native (including cloud-native ENI) when the platform supports it:
  no encapsulation cost, real addresses that load balancers and firewalls understand, simpler
  captures. Overlay when you do not control the network, are short of routable address space, or
  want one design that runs identically everywhere. It flips towards overlay again at very large
  scale on clouds where address space or route-table limits bite.
- **Do you need a mesh?** A mesh gives uniform mTLS, identity-based authorisation, traffic shifting
  and telemetry without touching application code. It costs latency, resources and a large increase
  in what can go wrong on every request. Default: no mesh until you have a requirement that is
  expensive to meet otherwise, typically mTLS everywhere for compliance or traffic management across
  many languages. If the requirement is only encryption in transit, look first at what the CNI offers
  (WireGuard node-to-node encryption in Cilium or Calico). If you do adopt Istio now, ambient mode is
  the lower-overhead starting point.
- **NetworkPolicy by default?** Yes: default-deny ingress per namespace with explicit allows is cheap
  and limits lateral movement. Default-deny egress is more valuable and much harder to roll out;
  introduce it in audit mode with flow logs first.

## Common misconceptions

- **"Containers have their own network stack."** A pod's network namespace is shared by all of its
  containers.
- **"NetworkPolicy is enforced by Kubernetes."** By the CNI plugin, or not at all.
- **"A blocked connection is refused."** Policy drops are silent; the client times out.
- **"If the TCP health check passes, the app is healthy."** The kernel completes handshakes without
  the application.
- **"A mesh encrypts traffic for free."** It adds two proxy hops per call.
- **"Overlay networks are slow."** The per-packet cost is small on modern kernels. The real costs are
  the MTU reduction and harder debugging.

## Sources

- Kubernetes, Cluster Networking (the network model). <https://kubernetes.io/docs/concepts/cluster-administration/networking/>
- CNI specification. <https://www.cni.dev/docs/spec/>
- RFC 7348, Virtual eXtensible Local Area Network (VXLAN). <https://www.rfc-editor.org/rfc/rfc7348>
- Kubernetes, Network Policies. <https://kubernetes.io/docs/concepts/services-networking/network-policies/>
- Istio, Application requirements (ports used by the proxy). <https://istio.io/latest/docs/ops/deployment/application-requirements/>
- Istio, Ambient mode overview. <https://istio.io/latest/docs/ambient/overview/>
- Istio, Ambient traffic redirection. <https://istio.io/latest/docs/ambient/architecture/traffic-redirection/>
- Istio blog, Ambient mode reaches GA. <https://istio.io/latest/blog/2024/ambient-reaches-ga/>
- Kubernetes, Sidecar containers. <https://kubernetes.io/docs/concepts/workloads/pods/sidecar-containers/>
- kind, Configuration (default CNI and subnets). <https://kind.sigs.k8s.io/docs/user/configuration/>
- Linux kernel IP sysctl documentation (`rp_filter`). <https://docs.kernel.org/networking/ip-sysctl.html>
