# B4 Cluster entry and the Service layer

**Reading time:** 24 minutes · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B3 Edge and cloud load balancer](03-edge-and-load-balancer.md)

## Why this exists

Pods are disposable. They are created, moved and destroyed constantly, and each gets a new IP. Nothing
outside a pod can be told its address and expect it to stay valid. Kubernetes therefore puts two
stable things in front of pods: a **Service** (a fixed virtual address inside the cluster) and an
**entry proxy** (a fixed place where outside traffic comes in and is routed by hostname and path).
This page follows the request from the cloud load balancer to the moment a packet is addressed to a
specific pod IP. Almost every interview question about kube-proxy, conntrack and client IP comes
from here.

## Mental model

A Service is a phone number that is not attached to any phone. When you dial it, the exchange on
your own street looks up which real phones are currently on duty, picks one, and connects you. It
remembers the choice for the length of the call. Nobody ever answers "the Service"; there is no such
device.

Where the analogy breaks: there is no central exchange. Every node holds its own copy of the lookup
table and translates locally, and the copies update at slightly different times. That delay is the
root of the deploy-time failures in [B6](06-failures-and-timing.md).

## Two ways in

```mermaid
flowchart LR
    LB[Cloud load balancer]
    subgraph Cluster
      subgraph NodeA[Node A]
        NP[NodePort 31080<br/>NAT rules]
        GW1[Gateway proxy pod]
      end
      subgraph NodeB[Node B]
        GW2[Gateway proxy pod]
        APP[App pod]
      end
    end
    LB -- "instance target: nodeIP:31080" --> NP
    NP -- "DNAT, maybe SNAT" --> GW2
    LB -- "IP target: pod IP directly" --> GW1
    GW1 -- "new connection to pod IP" --> APP
    GW2 -- "new connection to pod IP" --> APP
```

Which path is used depends on the balancer's target type (see
[B3](03-edge-and-load-balancer.md#target-types-where-the-balancer-sends-the-packet)).

### Path 1: NodePort

A Service of type `LoadBalancer` is a `NodePort` Service plus a cloud controller that creates the
external balancer and registers nodes in it. A NodePort is a port from the range 30000 to 32767 that
is opened on **every** node. "Opened" is loose wording: no process listens there. The node's packet
filter has a rule that matches the port and rewrites the destination.

The balancer picks a node, any node. What that node does next is set by `externalTrafficPolicy`:

| | `Cluster` (default) | `Local` |
|---|---|---|
| Which nodes accept the traffic | All | Only nodes that run a ready pod of this Service |
| Where the packet goes | Any pod of the Service, on any node | A pod on the same node |
| Source address the pod sees | The node's IP (SNAT applied) | The real client or balancer IP |
| Extra network hop | Possible | Never |
| How the balancer knows which nodes to use | All nodes pass the health check | A dedicated `healthCheckNodePort` reports whether the node has local endpoints |
| Risk | Client IP lost; cross-node hop | Uneven load: traffic is split per node, so a node with one pod gets the same share as a node with five |

Some controllers choose for you: Envoy Gateway v1.10 creates its proxy Service with
`externalTrafficPolicy: Local`, so in the lab only the node running an Envoy pod answered on the
NodePort and the other node timed out. With `Local`, if a node's only local endpoint is terminating
but still serving, traffic still goes to it rather than being dropped; the lab showed this during a
pod's `preStop` window.

**Why `Cluster` must rewrite the source address.** Suppose node A receives the packet and forwards
it, destination rewritten, to a pod on node B, leaving the client's address as the source. The pod
replies to that client address. The reply leaves through node B and reaches the client (or balancer)
from the pod's IP, not from node A's address and port. The client has no connection with that
address and discards it. To make the reply come back through node A, where the record of the
rewrite lives, node A replaces the source with its own address (masquerade). The price is that the
pod never sees who the client was. `Local` avoids the problem by never forwarding to another node.

### Path 2: straight to the pod

With IP targets the balancer sends to the gateway proxy pod's own IP. No NodePort, no Service NAT,
no source rewriting. The balancer health-checks the pod itself. This is the shorter, simpler path
and the default choice where the CNI gives pods addresses the balancer can route to.

## The entry proxy: Gateway API and Ingress

The first thing inside the cluster that understands HTTP is a reverse proxy running as ordinary pods:
Envoy, NGINX, HAProxy or Traefik, depending on the implementation. A controller next to it watches the
Kubernetes API and turns routing resources into proxy configuration.

**What the proxy does for our request:**

1. Accepts the connection from the balancer and completes TLS, choosing the certificate by SNI from
   Secrets it has been granted.
2. Parses the HTTP request and matches the `Host` header and path against its routes.
3. Selects a backend pod and sends the request over a connection from its upstream pool, opening a
   new one if none is idle.
4. Adds `X-Forwarded-For`, `X-Forwarded-Proto` and usually a request id.
5. Writes an access log line with the upstream chosen, status and timings.

**The detail that matters: most entry proxies bypass the ClusterIP.** They watch EndpointSlices and
connect to pod IPs directly. Reasons: the proxy balances per request, so it wants to choose the pod
itself; it can retry a failed request on a *different* pod; it can do cookie-based affinity; and it
avoids a pointless NAT. The consequence is that the proxy holds its own copy of the endpoint list,
updated by its own controller on its own schedule. When a pod is removed, kube-proxy, the cloud
balancer and the entry proxy each find out at a different moment.

### Ingress and Gateway API

`Ingress` was the first API for this. It describes host and path rules for HTTP and little else, so
every implementation added its own annotations for everything it lacked (timeouts, rewrites,
authentication, canaries). Manifests stopped being portable, and one object mixed concerns that
belong to different people.

**Gateway API** replaces it with resources split by role:

| Resource | Owned by | Says |
|---|---|---|
| `GatewayClass` | Infrastructure provider | "This kind of gateway is implemented by this controller" |
| `Gateway` | Cluster or platform team | "Listen on these ports and hostnames with these certificates; routes from these namespaces may attach" |
| `HTTPRoute`, `GRPCRoute`, `TLSRoute` | Application team | "Requests matching this host and path go to this Service" |
| `ReferenceGrant` | Owner of the target namespace | "Resources in that other namespace may refer to mine" |

An application team's part looks like this:

```yaml
apiVersion: gateway.networking.k8s.io/v1
kind: HTTPRoute
metadata:
  name: cart
  namespace: shop
spec:
  parentRefs:
    - name: public            # the Gateway this route attaches to
      namespace: gateway-system
  hostnames:
    - shop.example.com
  rules:
    - matches:
        - path:
            type: PathPrefix
            value: /cart
      backendRefs:
        - name: cart          # a Service; the proxy resolves it to pod IPs
          port: 8080
```

The widely used community controller **ingress-nginx was retired**: maintenance ended in March 2026
and the repository is archived. Existing clusters still run it, so you must be able to read an
Ingress, but new designs should use Gateway API with a maintained implementation, and you should say
so in a design interview. The `ingress2gateway` tool converts existing Ingress resources.

## The Service layer

A request from the gateway proxy usually goes straight to a pod IP. But the same request made by
another pod inside the cluster (`http://cart.shop.svc.cluster.local:8080`) goes through the Service's
ClusterIP, and so does NodePort traffic. This is the mechanism to understand in depth.

### What a ClusterIP is

A ClusterIP is an address from a range reserved for Services. **No network interface anywhere has
it.** Nothing answers ARP for it. There is no route to it. It exists only as a rule, present on every
node, that says: a packet addressed to this IP and port must have its destination rewritten to one of
these pod addresses.

Why a virtual IP instead of just publishing pod IPs in DNS? Because clients cache DNS answers and
many ignore TTLs, and because pods change far too often for DNS caching to keep up. A virtual IP
gives clients one address that never changes while the set behind it changes continuously, and the
rewrite happens on the client's own node with no extra hop.

### Who maintains the list: EndpointSlices

The EndpointSlice controller watches pods. For each Service it writes **EndpointSlice** objects listing
the IPs of pods that match the Service's selector, with three conditions per endpoint:

| Condition | Meaning |
|---|---|
| `serving` | The pod's readiness probe is passing |
| `terminating` | The pod has a deletion timestamp |
| `ready` | `serving` and not `terminating`. This is what normal traffic uses. |

The older `Endpoints` API kept every address of a Service in one object. Any single pod change
rewrote the whole object and sent it to every node. For a Service with thousands of pods during a
rolling update that meant megabytes sent to thousands of nodes, hundreds of times. EndpointSlices
split the list into chunks of at most 100 endpoints by default, so one pod change updates one small
object.

### kube-proxy: the rule writer

kube-proxy runs on every node. It watches Services and EndpointSlices and programs the node's kernel
so that packets to a ClusterIP are redirected. Despite the name it is **not in the data path**: no
packet passes through the kube-proxy process. (The name dates from its first implementation, which
really was a user-space proxy.) If kube-proxy crashes, existing rules keep working; they just stop
being updated.

#### iptables mode, step by step

A pod sends a SYN to `10.96.14.7:8080`, the ClusterIP of `cart`.

1. The packet leaves the pod and enters the node's network stack, where netfilter (the kernel's
   packet-filtering framework) runs the `nat` table's `PREROUTING` chain.
2. That chain jumps to `KUBE-SERVICES`, which has one rule per Service port. The rule for
   `10.96.14.7:8080` jumps to that Service's chain, `KUBE-SVC-...`.
3. The Service chain has one rule per endpoint, each with a probability, jumping to an endpoint chain
   `KUBE-SEP-...`.
4. The endpoint chain performs **DNAT** (destination NAT): the destination becomes `10.244.2.15:8080`,
   a pod IP.
5. The packet is routed to that pod as if it had been addressed to it all along.

```text
# iptables-save -t nat, trimmed (illustrative)
-A KUBE-SERVICES -d 10.96.14.7/32 -p tcp -m tcp --dport 8080 -j KUBE-SVC-4N57TFCL4MD7ZTDA
-A KUBE-SVC-4N57TFCL4MD7ZTDA -m statistic --mode random --probability 0.33333333349 -j KUBE-SEP-AAAAAAAAAAAAAAAA
-A KUBE-SVC-4N57TFCL4MD7ZTDA -m statistic --mode random --probability 0.50000000000 -j KUBE-SEP-BBBBBBBBBBBBBBBB
-A KUBE-SVC-4N57TFCL4MD7ZTDA -j KUBE-SEP-CCCCCCCCCCCCCCCC
-A KUBE-SEP-AAAAAAAAAAAAAAAA -p tcp -m tcp -j DNAT --to-destination 10.244.1.9:8080
```

The probabilities look odd until you see that rules are tried in order: the first is taken one time
in three; of the remaining two-thirds, the second is taken half the time; the last takes whatever is
left. Each endpoint gets a third. The choice is random per **connection**, not per request and not
by load.

#### Why only the first packet is translated: conntrack

The `nat` table is consulted only for the first packet of a connection. The kernel's
connection-tracking system (**conntrack**) then stores an entry holding both directions:

```text
# conntrack -L -d 10.96.14.7 (illustrative)
tcp 6 86389 ESTABLISHED src=10.244.1.4 dst=10.96.14.7 sport=41234 dport=8080
                        src=10.244.2.15 dst=10.244.1.4 sport=8080 dport=41234 [ASSURED]
```

The first line is the connection as the client sees it. The second is the reply the kernel expects,
which reveals the real backend. Every later packet is matched against this entry and rewritten
without touching the rules. Replies are rewritten in reverse, so the client sees answers from
`10.96.14.7` and never learns the pod's address.

This single fact answers a string of follow-up questions:

**What happens to existing connections when a pod is added?** Nothing. They stay on the pod they were
given. Only new connections can land on the new pod. A client with long-lived HTTP/2 connections
never spreads onto new replicas until it reconnects.

**What happens when a pod is removed gracefully?** Its rules are deleted, so no new connection is sent
to it. Connections already open still have conntrack entries and keep working until they close,
provided the pod is still running. This is what makes graceful shutdown possible.

**What happens when a pod dies abruptly?** Packets on existing connections are still rewritten to an
address where nobody is listening. For TCP the client gets resets or retransmits until it times out.
For UDP it is worse: there is no connection close to clear the entry, and a client that keeps sending
keeps refreshing it, so packets would go to the dead address for as long as it kept trying. kube-proxy
therefore deletes UDP conntrack entries for endpoints that disappear.

**What if the conntrack table fills?** New connections cannot be tracked and their packets are
dropped. See [B6](06-failures-and-timing.md#6-conntrack-table-exhaustion).

#### Why iptables stopped scaling, and what replaced it

iptables was chosen because it existed on every Linux machine. It was designed for firewalls with
tens of rules written by hand, and it shows at scale:

- **Lookup is linear.** `KUBE-SERVICES` is a list checked top to bottom. With 10,000 Services the
  first packet of a connection may be compared against thousands of rules.
- **Updates are heavy.** Rules are replaced by rewriting large parts of the table. In clusters with
  tens of thousands of endpoints a sync can take seconds, during which the rules are out of date.
  Partial syncs (since Kubernetes 1.28) reduced this but did not change the design.

| Mode | Lookup | Updates | Status in Kubernetes 1.37 |
|---|---|---|---|
| **iptables** | Linear in number of Services | Large rewrites; partial syncs help | Default |
| **IPVS** | Hash table, constant time | Incremental | Deprecated since 1.35; to be disabled by default in 1.40 and removed in 1.43 |
| **nftables** | One map lookup, about constant time | Incremental, proportional to the change | GA since 1.33; needs kernel 5.13+; will become the default |
| **eBPF** (for example Cilium, replacing kube-proxy) | Hash map; translation at the socket | Incremental map updates | Not part of Kubernetes; provided by the CNI |

**Why IPVS lost.** IPVS is a real in-kernel load balancer with hash tables and several balancing
algorithms, and for years it was the answer for large clusters. But it could not do everything
kube-proxy needs (masquerading, NodePort filtering), so the IPVS mode still depended on iptables for
part of its work and behaved subtly differently from iptables mode. Maintaining a third backend with
its own bugs was judged not worth it once nftables could do the whole job well.

**What nftables changes.** nftables is the successor to iptables in the kernel. Its key feature here
is the *verdict map*: a hash from (destination IP, protocol, port) straight to the chain to run. One
lookup replaces the linear scan, and adding a Service is one map insertion. Real rules from the lab
cluster (kube-proxy 1.37 in nftables mode, ran on 2026-11-17):

```text
# nft list map ip kube-proxy service-ips  (one element shown)
10.96.170.233 . tcp . 8080 : goto service-242WI43H-shop/cart/tcp/http

# nft list chain ip kube-proxy service-242WI43H-shop/cart/tcp/http
meta l4proto tcp dnat ip to numgen random mod 3 map { 0 : 10.244.1.4 . 8080, 1 : 10.244.2.2 . 8080, 2 : 10.244.2.3 . 8080 }
```

Compare with the iptables version above: the per-endpoint chains and probability ladder have become
a single rule that draws a random number and looks the endpoint up in an inline map.

**What eBPF changes.** With Cilium's kube-proxy replacement, a program attached at the socket layer
runs when the application calls `connect()`. It rewrites the destination from ClusterIP to a pod IP
*before any packet is built*. For pod-to-Service traffic there is no per-packet NAT and no conntrack
entry for the translation. The cost is a different debugging model (`cilium` and `bpftool` instead
of `iptables-save`) and a few edge cases, such as sidecar proxies that expect to see the original
ClusterIP.

### Other Service behaviours on the path

- **Session affinity.** `sessionAffinity: ClientIP` sends a client IP to the same pod for a timeout
  (three hours by default). It is useless behind anything that rewrites the source address, because
  every client then appears to be the same node or proxy.
- **Traffic distribution.** `trafficDistribution: PreferSameZone` keeps traffic in the client's zone
  when endpoints exist there, saving cross-zone latency and cost; `PreferSameNode` prefers the same
  node. Both fall back to cluster-wide.
- **Headless Services.** `clusterIP: None` creates no virtual IP. DNS returns the pod IPs themselves
  and the client chooses. Used for StatefulSets and for clients that do their own balancing, such as
  gRPC.

## Hands-on

```bash
kubectl get svc cart -n shop -o wide
kubectl get endpointslices -n shop -l kubernetes.io/service-name=cart -o yaml | grep -E 'addresses|ready|serving|terminating' -A1

# On a node (kind: docker exec -it <node> bash)
iptables-save -t nat | grep -E 'KUBE-SERVICES.*10\.96\.14\.7|KUBE-SVC-|KUBE-SEP-' | head -20   # iptables mode
nft list table ip kube-proxy | head -60                                                          # nftables mode
conntrack -L -d 10.96.14.7            # live translations for this ClusterIP
conntrack -S                          # per-CPU counters: watch insert_failed and drop
sysctl net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max

# Which mode is kube-proxy in?
kubectl -n kube-system get cm kube-proxy -o yaml | grep -m1 'mode:'
```

The lab walks through each of these against a running request.

## How it breaks and how to debug it

| Symptom | Hypotheses, most likely first | Check |
|---|---|---|
| 503 from the gateway, or "connection refused" on the ClusterIP | Service has no ready endpoints: selector does not match pod labels, pods not Ready, wrong `targetPort` | `kubectl get endpointslices`; compare `kubectl get pods --show-labels` with the selector |
| Works by pod IP, fails by ClusterIP | kube-proxy not running or stuck on that node; rules missing | `kubectl -n kube-system get pods -l k8s-app=kube-proxy -o wide`; `iptables-save -t nat` and search for the ClusterIP |
| Works from some nodes only | kube-proxy unhealthy on the others; or a NetworkPolicy | Test from a pod on each node |
| Pod sees node IP instead of client IP | `externalTrafficPolicy: Cluster` | Switch to `Local` or use IP targets; read `X-Forwarded-For` |
| After `Local`, some nodes time out | Those nodes have no local endpoint and the balancer is not using the health-check port | Check the balancer's health-check configuration against `healthCheckNodePort` |
| New replicas get no traffic | Long-lived connections never rebalance | Per-pod request rate; add max connection age or L7 balancing |
| Intermittent connect failures under load | conntrack full, or source ports exhausted | `conntrack -S`; `dmesg` for "table full" |
| Service changes take many seconds to apply | iptables sync slow at scale | `kubeproxy_sync_proxy_rules_duration_seconds` metric |

## Trade-offs

- **`Cluster` or `Local`?** `Local` when you need the client IP at layer 4 or want to avoid the
  extra hop, and you can keep pods spread evenly across nodes (topology spread constraints).
  `Cluster` when even load matters more. With IP targets the question disappears, which is one reason
  to prefer them.
- **Which kube-proxy mode?** For a new cluster on a current kernel, set `nftables` explicitly: it is
  GA, it scales, and it is where the project is going. Keep `iptables` if a component in your stack
  still depends on reading or writing iptables rules. Choose an eBPF replacement when you are already
  running Cilium for policy and observability, since you get the faster path for free. Do not start
  anything new on IPVS.
- **Entry proxy to pod IPs or to the ClusterIP?** Pod IPs for HTTP (per-request balancing, retries).
  The ClusterIP is acceptable for plain TCP passthrough.

## Common misconceptions

- **"kube-proxy proxies traffic."** It writes kernel rules. Packets never enter the process.
- **"A Service load-balances requests."** It picks a backend per connection, at random.
- **"The ClusterIP is assigned to something."** No interface has it.
- **"Removing a pod from the endpoints cuts its connections."** Existing connections continue through
  their conntrack entries.
- **"The ingress controller sends traffic through the Service."** Usually it reads the Service only to
  find the pod IPs.
- **"IPVS is the mode for big clusters."** It was. It is deprecated.

## Sources

- Kubernetes, Virtual IPs and Service Proxies. <https://kubernetes.io/docs/reference/networking/virtual-ips/>
- Kubernetes, EndpointSlices. <https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/>
- Kubernetes blog, NFTables mode for kube-proxy. <https://kubernetes.io/blog/2025/02/28/nftables-kube-proxy/>
- KEP-3866, nftables kube-proxy backend. <https://github.com/kubernetes/enhancements/blob/master/keps/sig-network/3866-nftables-proxy/README.md>
- kube-proxy iptables proxier source (chain names). <https://github.com/kubernetes/kubernetes/blob/master/pkg/proxy/iptables/proxier.go>
- Kubernetes, Using Source IP. <https://kubernetes.io/docs/tutorials/services/source-ip/>
- Kubernetes blog, Ingress NGINX retirement. <https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/>
- Gateway API documentation. <https://gateway-api.sigs.k8s.io/>
- Cilium, Kubernetes without kube-proxy. <https://docs.cilium.io/en/stable/network/kubernetes/kubeproxy-free/>
- Linux conntrack sysctls. <https://docs.kernel.org/networking/nf_conntrack-sysctl.html>
