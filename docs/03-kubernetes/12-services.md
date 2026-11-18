# C12 Services, kube-proxy and eBPF dataplanes

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [B4](../02-life-of-a-request/04-cluster-entry-and-services.md) (Services on the request
path; this chapter measures what B4 explains), [C11](11-cluster-networking.md) (the pod network),
[A10](../01-foundations/10-ip-routing-nat.md) (NAT and conntrack).

**Progress**

- [ ] I can trace a ClusterIP connection through kube-proxy's rules and conntrack, in iptables and nftables mode
- [ ] I can say what happens to existing and new connections when endpoints change
- [ ] I can predict the client IP a pod sees for each traffic policy
- [ ] I can explain why iptables mode stopped scaling and what nftables and eBPF change
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

A Service is a stable name and virtual IP in front of a changing set of pods. Everything about how traffic
reaches those pods is a dataplane choice made on each node: which pod a connection lands on, whether the
pod sees the client's real address, what happens to long-lived connections during a rollout, and how much
work each node does when one of ten thousand Services changes. Interviewers ask "how does a ClusterIP
work?" because the answer separates people who have read iptables rules and conntrack tables from people
who have not.

## Mental model

```text
Service (selector, ports, type, policies) ──▶ EndpointSlice controller ──▶ EndpointSlices (ready, serving, terminating)
                                                                                │ watched on every node by
                         kube-proxy (iptables or nftables rules)  or  Cilium / other eBPF dataplane (maps)
                                                                                │ programs the node's kernel
first packet to ClusterIP:port ──▶ pick an endpoint ──▶ DNAT to pod:targetPort ──▶ conntrack remembers it
later packets ──▶ conntrack rewrite only       (eBPF socket LB: rewrite at connect(), no DNAT at all)
```

No packet passes through the kube-proxy process; it only writes rules. Types build on each other:
`ClusterIP` (virtual IP inside the cluster), `NodePort` (plus a port on every node), `LoadBalancer` (plus
an external load balancer pointing at the node ports or, with some providers, at pods), `ExternalName`
(a DNS alias, no proxying), and headless (`clusterIP: None`, DNS returns pod IPs, no dataplane at all).

## How it actually works

### A ClusterIP in iptables mode (measured)

kind 1.37 runs kube-proxy 1.37.0 in **iptables mode** ("Using iptables Proxier"; the node's
`iptables v1.8.11 (nf_tables)` is the nftables-backed iptables tool, but the rules are iptables rules).
For a Service `web` (`10.96.181.43:80`) with three pods, the `nat` table held:

```text
-A KUBE-SERVICES -d 10.96.181.43/32 -p tcp -m comment --comment "c12/web:http cluster IP" -m tcp --dport 80 -j KUBE-SVC-ICIKGEKKVLAP6WTB
-A KUBE-SVC-ICIKGEKKVLAP6WTB ! -s 10.244.0.0/16 -d 10.96.181.43/32 ... -j KUBE-MARK-MASQ
-A KUBE-SVC-ICIKGEKKVLAP6WTB -m comment --comment "c12/web:http -> 10.244.1.2:8080" -m statistic --mode random --probability 0.33333333349 -j KUBE-SEP-DHBQWKBYZSSU5ITY
-A KUBE-SVC-ICIKGEKKVLAP6WTB -m comment --comment "c12/web:http -> 10.244.2.2:8080" -m statistic --mode random --probability 0.50000000000 -j KUBE-SEP-EWU4NHXZOWKLC2LE
-A KUBE-SVC-ICIKGEKKVLAP6WTB -m comment --comment "c12/web:http -> 10.244.2.3:8080" -j KUBE-SEP-ZDGX7TUDOBFVUCY6
-A KUBE-SEP-DHBQWKBYZSSU5ITY -s 10.244.1.2/32 ... -j KUBE-MARK-MASQ
-A KUBE-SEP-DHBQWKBYZSSU5ITY -p tcp ... -j DNAT --to-destination 10.244.1.2:8080
```

The `KUBE-MARK-MASQ` rules mark traffic that must also be source-NATed: traffic to the ClusterIP from
outside the pod range (the `! -s 10.244.0.0/16` rule), a pod reaching itself through its own Service
(hairpin, the `KUBE-SEP` rule), and, in a separate chain, external NodePort and load balancer traffic
under `externalTrafficPolicy: Cluster` (below). `KUBE-POSTROUTING` then applies `MASQUERADE` to marked
packets. The probability ladder (1/3, then 1/2 of the rest,
then everything left) gives each endpoint a third **per connection**: 300 connections, each a new curl,
landed 109, 96 and 95 on the three pods.

**conntrack** holds the decision for the rest of the connection:
`tcp 6 119 TIME_WAIT src=10.244.1.3 dst=10.96.181.43 sport=54400 dport=80 src=10.244.2.2 dst=10.244.1.3
sport=8080 dport=54400 [ASSURED]`: the original direction says ClusterIP, the reply direction names the
pod (the entry is in `TIME_WAIT`, kept 120 s by default, since curl had already closed). Inside the
client pod, `tcpdump` saw the SYN go to `10.96.181.43.80` and the SYN-ACK come back from it: the client
never sees the pod address; the node rewrites both directions.

### Endpoint changes and live connections (measured)

The lab opened one keep-alive HTTP connection to the Service, sending a request a second, and noted the
pod that answered. It then removed that pod from the Service by changing its label, so the pod kept
running but left the EndpointSlice, and waited until the client node's rules no longer mentioned the
pod. The old connection went on being answered by the same pod (5 → 13
responses in the next 8 s), because its conntrack entry still rewrote packets there; 60 new connections
went only to the remaining pods. (The ReplicaSet released the pod when its labels stopped matching, the reverse of adoption in
[C7](07-controllers.md#owner-references-and-garbage-collection), and created a replacement.)

Consequences: a new pod receives only new connections, so clients with long-lived connections (HTTP/2,
gRPC, database pools) do not spread onto it until they reconnect; a removed but still running pod keeps
serving its existing connections, which is what makes graceful shutdown work
([C8](08-kubelet.md#what-kubectl-delete-pod-does)); a pod that dies abruptly leaves conntrack entries
pointing at nothing, and TCP clients see resets or time out. kube-proxy flushes UDP conntrack entries for
removed endpoints, because UDP has no close to end them.

**Terminating endpoints.** An EndpointSlice keeps a pod that is shutting down with `ready: false,
terminating: true` and `serving` still reflecting its readiness. kube-proxy ignores such endpoints while
ready ones exist, and falls back to serving-but-terminating ones when there are none (GA since 1.28),
which keeps a `Local` load balancer node answering while its last pod drains.

### NodePort and the client's address (measured)

A client container outside the cluster, on the kind network, sent 20 requests to NodePort `30080` on
each of two nodes; the pod's `/clientip` endpoint reported the address it saw. 

In the fourth run (node IPs differ between runs):

| `externalTrafficPolicy` | Via `c12-worker` (`172.18.0.3`, one of the three pods) | Via the control plane (`172.18.0.2`, no pod) |
|---|---|---|
| `Cluster` (default) | 6 × `10.244.1.1` (local pod picked), 14 × `172.18.0.3` (a remote pod picked) | 20 × `172.18.0.2` |
| `Local` | 20 × `172.18.0.5`, the client's own address | none answered (timeouts) |

About a third of the `Cluster` requests through the worker reached its local pod, as the ladder over
three endpoints predicts.

With `Cluster`, any node accepts the connection, picks among **all** endpoints with its usual ladder, and
may forward it to a pod on another node, so `KUBE-EXT-*` marks every external connection for masquerade
and the pod never sees the client. The masquerade source is the address of the interface the packet
leaves by: the host end of the veth (which carries the node's pod-network gateway address, `10.244.x.1`)
when the local pod was picked, the node's own IP when a remote pod was. With `Local`, only nodes with a local
endpoint serve the port and no SNAT is needed, so the client address survives; the cost is uneven load
(per node, not per pod) and nodes that drop traffic. For `type: LoadBalancer` with `Local`, the Service
gets a `healthCheckNodePort`, answered by kube-proxy, that the cloud load balancer probes so it only
sends to nodes with endpoints (the lab's NodePort Service had none). Traffic from pods inside the
cluster to a NodePort or load balancer address is treated as `Cluster` even under `Local`, and kube-proxy
short-circuits a load balancer IP to the Service instead of sending it out, unless the load balancer
status sets `ipMode: Proxy`.

### internalTrafficPolicy, affinity, empty Services (measured)

- `internalTrafficPolicy: Local` restricted cluster-internal traffic to endpoints on the client's node:
  all 30 connections from the client went to the one pod on its node. With no local endpoint the
  traffic is dropped, which suits node-local agents (a log collector DaemonSet) and little else.
  `trafficDistribution: PreferSameZone` or `PreferSameNode` (see B4) prefer near endpoints without
  dropping.
- `sessionAffinity: ClientIP` (default timeout 10800 s): with the policy back at `Cluster` and no
  affinity, 30 connections reached all three pods; once the affinity rules were in place, all 30 went to
  one pod, through an iptables `recent` match per endpoint (`--rcheck --seconds 10800 --reap --name
  KUBE-SEP-...`). It matches before kube-proxy's own SNAT, so it keys on the real client address; its
  table is per node, so a client entering through different nodes can land on different pods, and an
  SNAT before the node (a proxy, another load balancer) makes all clients one.
- A Service with **no endpoints** got a rule in the `filter` table, commented "has no endpoints",
  `REJECT --reject-with icmp-port-unreachable`: curl failed after 0 ms with "Couldn't connect to server".
  Clients fail fast instead of timing out, a useful signal when a selector matches nothing.

### Scale: 1,000 Services, iptables then nftables (measured)

The lab created 1,000 more Services selecting the same three pods. The API accepted them in 8 s, but it
took **49 to 51 s** until every one had a `KUBE-SERVICES` rule on a node. The EndpointSlice controller
creates one slice per Service, and its API writes are limited by the controller manager's client rate
limit (`--kube-api-qps`, default 20, burst 30), which fits the measured rate: 1,000 EndpointSlices created over 48 s, about 21 a second. Its
worker count (`--concurrent-service-endpoint-syncs`, default 5) was not the limit. In the meantime the
new Services had no slices, so kube-proxy would have installed REJECT rules for them (not measured
here).

| Mode | Rules for 1,000 Services × 3 endpoints | Full resync after a kube-proxy restart |
|---|---|---|
| iptables | 15,114 `nat` lines; `KUBE-SERVICES` has 1,007 rules, matched in order | 0.46 to 0.82 s |
| nftables | 5,664 lines in `table ip kube-proxy`; one `service-ips` verdict map with 1,006 elements | 0.13 to 0.16 s |

(Five runs; each resync figure is the single full sync after a kube-proxy restart, so they vary with load on
the machine, but nftables was 3 to 5 times faster every time.)

In nftables mode the web Service became one map element, `10.96.181.43 . tcp . 80 : goto
service-UUGGDYMD-c12/web/tcp/http`, and one rule, `dnat ip to numgen random mod 3 map { 0 : 10.244.1.4 .
8080, 1 : 10.244.2.2 . 8080, 2 : 10.244.2.3 . 8080 }`; switching modes removed the iptables rules
(0 left). Connections still spread over all three pods.

**Why iptables stopped scaling**, and what fails at 5,000 Services: `KUBE-SERVICES` is a list, so the
first packet of every new connection is compared against Service rules in order (iptables mode cannot
jump straight to the right one); a connection that is not to a ClusterIP at all walks the whole list
before reaching `KUBE-NODEPORTS`; and every sync rewrites large parts of the table (even a partial sync
rewrites all of `KUBE-SERVICES`, 1,007 rules here); both grow with
Services × endpoints. At thousands of Services with many endpoints, syncs take seconds, endpoint changes
reach the dataplane late (traffic to pods that are gone, new pods idle), kube-proxy uses noticeable CPU,
and the first packet of each connection costs more. Partial syncs (`MinimizeIPTablesRestore`, on by default since 1.27, GA in 1.28) help small changes. IPVS
mode solved lookups with hash tables but kept iptables for other duties and is deprecated (B4); nftables
mode uses verdict maps (one lookup) and incremental updates. eBPF dataplanes keep Services in hash maps
too. The same scale also loads the EndpointSlice controller and every watcher of EndpointSlices.

### eBPF: Cilium's kube-proxy replacement (measured)

A second cluster had no kube-proxy at all (`kubeProxyMode: none`) and Cilium 1.20.4 with
`kubeProxyReplacement=true` (it then needs the API server's address, `k8sServiceHost`, since no
`kubernetes` Service rules exist when it starts). `cilium-dbg status` reported `KubeProxyReplacement:
True`; the nodes had no kube-proxy rules (`KUBE-SERVICES`, `KUBE-SVC-`, `KUBE-SEP-` and friends: 0) and
no `kube-proxy` nftables table. `cilium-dbg service list` showed the ClusterIP as a frontend with its
three backends, and connections spread over all three pods.

Inside the client pod, `tcpdump` saw the SYN go **straight to a backend pod's IP and port 8080**
(`10.244.2.15.35224 > 10.244.1.167.8080`), not to the ClusterIP. Cilium's socket-level load balancer
runs at `connect()` and rewrites the destination before any packet exists, so there is no per-packet
DNAT and no netfilter conntrack entry for pod-to-Service traffic (Cilium still tracks the flow in its own
BPF conntrack map, for policy; UDP is translated per `sendmsg` and `recvmsg`). A `getpeername` hook
returns the ClusterIP to the application, so the application sees the Service address while the packets
carry the pod's. Traffic from outside (NodePort, LoadBalancer)
is translated by eBPF programs on the network interface instead. The trade-offs: much less per-node work
at scale and a different debugging toolset (`cilium-dbg`, `bpftool`, Hubble) instead of `iptables-save`
and `conntrack`, and edge cases with software that expects to see the ClusterIP in packets.

## Hands-on

```bash
bash labs/06-kubernetes-networking/run-c12.sh                  # about 13 minutes; two kind clusters in turn
KEEP_CLUSTER=1 bash labs/06-kubernetes-networking/run-c12.sh   # keep them to explore
```

Commands to know:

```bash
kubectl -n kube-system get cm kube-proxy -o jsonpath='{.data.config\.conf}' | grep ^mode
kubectl get endpointslice -l kubernetes.io/service-name=SVC -o yaml     # addresses, conditions
iptables-save -t nat | grep -E 'KUBE-SERVICES.*CLUSTER_IP|KUBE-SVC-XXXX'  # iptables mode, on a node
nft list map ip kube-proxy service-ips; nft list chain ip kube-proxy CHAIN # nftables mode
conntrack -L -d CLUSTER_IP                                               # needs CAP_NET_ADMIN in the node's netns
curl -s 127.0.0.1:10249/metrics | grep kubeproxy_sync                    # on a node: kube-proxy sync timings
cilium-dbg service list; cilium-dbg status | grep KubeProxyReplacement   # in a Cilium agent pod
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-networking.md) lists the files):

1. Delete a web pod (do not relabel it) while the keep-alive connection is on it. What does the client
   see, and how fast?
2. Set `externalTrafficPolicy: Local` and scale web to one replica. Which node ports answer?
3. Point a Service's selector at nothing and curl it, then add a matching pod. How long until it works?
4. In nftables mode, add Services one at a time and watch `kubeproxy_sync_proxy_rules_duration_seconds`.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| "Connection refused" at once to a ClusterIP | No ready endpoints: REJECT rule | `kubectl get endpointslice`; selector and readiness | Fix the selector, labels or readiness |
| Timeouts to a ClusterIP | Endpoints exist but are unreachable (pod network, policy) | curl the pod IP directly | Debug the pod network (C11) or NetworkPolicy |
| New pods get no traffic after scale-up | Long-lived connections stay where they are | Connections per pod; client keep-alive | Client-side balancing, max connection age, GOAWAY |
| Errors after a pod died abruptly | Stale conntrack entries | conntrack entries to the dead IP | Graceful shutdown; client retries |
| App sees node IPs, not clients | `externalTrafficPolicy: Cluster` SNAT | `/clientip`-style logging | `Local` (with health checks), or proxy protocol / `X-Forwarded-For` at the edge |
| Traffic to only some nodes, or dropped | `Local` policy with endpoints on few nodes | Which nodes have endpoints | Spread pods, or use `Cluster` |
| New Services slow to work at scale | EndpointSlice controller and kube-proxy sync backlog | Time to first rule; `kubeproxy_sync_proxy_rules_duration_seconds` | nftables or eBPF dataplane; controller tuning |
| conntrack table full | Many short connections | `nf_conntrack: table full` in dmesg; conntrack count | Raise `nf_conntrack_max` (kube-proxy's conntrack settings), reuse connections |

## Trade-offs and alternatives

- **iptables, nftables or eBPF.** iptables mode is the familiar default and fine for small clusters;
  nftables mode (kernel 5.13+) is the Kubernetes successor with maps and incremental updates; an eBPF
  dataplane (Cilium) removes per-packet NAT for pod traffic and scales best but changes your tooling and
  ties you to that CNI.
- **`Cluster` or `Local`.** Even load and any-node entry versus client IP preservation and node-level
  imbalance.
- **Session affinity.** Simple stickiness for stateful apps, but per source IP and with no awareness of
  load; prefer stateless services or application-level routing.
- **Headless Services and client-side balancing.** For gRPC and other long-lived connections, a headless
  Service lets the client (or a mesh) balance per request.

## Production concerns

- **Know your mode**: read it from the kube-proxy configuration and logs, not from assumptions; migrations
  between modes rewrite every rule on every node.
- **Watch the dataplane**: `kubeproxy_sync_proxy_rules_duration_seconds`, time from endpoint change to
  rule, conntrack usage, and EndpointSlice controller queue depth (C7's work queue metrics).
- **Long-lived connections** defeat connection-level balancing; set maximum connection ages and use HTTP/2
  `GOAWAY` on servers.
- **Client IP**: decide per edge whether you need it, and how (`Local`, proxy protocol, headers).
- **Large clusters**: plan for nftables or eBPF before Service counts reach the thousands.

## Common misconceptions

- **"kube-proxy proxies the traffic."** It only writes rules; packets never pass through it.
- **"A ClusterIP balances requests."** It balances connections (measured: one keep-alive connection stayed
  on one pod).
- **"Removing a pod from a Service cuts its connections."** Measured: they continued.
- **"A Service with no pods times out."** Measured: an immediate REJECT.
- **"eBPF is just faster iptables."** With socket LB there is no packet-level translation at all for pod
  traffic (measured: the SYN left the pod addressed to the backend).

## Interview section

### Say it out loud (about 60 seconds)

> A Service's selector becomes EndpointSlices, and on every node a dataplane turns the ClusterIP into a
> pod. kube-proxy in iptables mode writes a chain per Service with a probability ladder, a third each for
> three pods, and DNATs the first packet; conntrack then rewrites the rest of the connection, which is why
> a connection stays on its pod even after the pod leaves the Service, as I measured. NodePort with
> externalTrafficPolicy Cluster SNATs, so the pod sees a node address; Local keeps the client IP but only
> nodes with endpoints answer. iptables scales badly because KUBE-SERVICES is a list and syncs rewrite the
> table: at 1,000 Services it was 15,000 nat lines and a 0.5 to 0.8 s resync, against 5,700 lines and
> about 0.15 s in nftables mode. Cilium's kube-proxy replacement translates at connect(), so the SYN leaves the pod
> already addressed to the backend.

### Fundamental

**Q1. How does a packet to a ClusterIP reach a pod?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the dataplane, concretely.

**Strong answer.** The ClusterIP exists only as rules. In iptables mode, the first packet of a connection
hits `KUBE-SERVICES` in the `nat` table, jumps to the Service's `KUBE-SVC-` chain, which picks an endpoint
with random probabilities (1/3, 1/2, rest for three endpoints), and the endpoint's `KUBE-SEP-` chain
DNATs to pod IP and target port. conntrack records the translation, so later packets and replies are
rewritten without the rules; the client sees the ClusterIP throughout. In nftables mode a verdict map
goes from ClusterIP, protocol and port straight to the Service chain, which does `dnat ... numgen random
mod N map {...}`. In a lab, 300 connections split 109, 96 and 95 across three pods.

**Follow-ups.** *Is it per request?* Per connection. *What if kube-proxy crashes?* Existing rules keep
working; changes stop.

**Weak answer:** "kube-proxy receives the packet and forwards it."

</details>

**Q2. What do externalTrafficPolicy Cluster and Local change?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** SNAT and the client IP.

**Strong answer.** With `Cluster`, every node accepts the NodePort or load balancer traffic, picks among
all endpoints and may forward to a pod on another node, so it masquerades the source to get replies back:
the pod sees a node address. With `Local`, only nodes with a local endpoint serve it and there is no SNAT,
so the pod sees the client's real IP, but nodes without endpoints drop the traffic and load is spread per
node. Cloud load balancers use the Service's `healthCheckNodePort` to avoid those nodes. Measured with 20
requests per path: through a node with a pod, `Cluster` showed either the node's pod-network gateway
(local pod picked) or its node IP (remote pod); `Local` showed the client's own address every time and the
node without a pod answered none.

**Follow-ups.** *Other ways to keep the client IP?* Proxy protocol or `X-Forwarded-For` at an L7 proxy.

**Weak answer:** "Local means the Service is only reachable inside the cluster."

</details>

### Senior

**Q3. We scaled from 3 to 10 replicas, but the new pods get almost no traffic. Why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** connection-level balancing and conntrack.

**Strong answer.** Service load balancing happens once per connection; conntrack keeps every established
connection on the pod it was given. Clients with long-lived connections (HTTP/2, gRPC, database or HTTP
keep-alive pools) never open new connections, so they never reach the new pods. In a lab a keep-alive
connection stayed on its pod even after that pod was removed from the Service, while new connections
spread over the others. Fixes: client-side balancing per request (gRPC with a headless Service and
round-robin, or a mesh), server-side maximum connection age so clients reconnect, HTTP/2 `GOAWAY` on
servers, or a proxy that balances requests.

**Follow-ups.** *Does nftables or eBPF change this?* No, they also choose per connection (Cilium's
socket LB per `connect()`).

**Weak answer:** "The readiness probe on the new pods must be failing."

</details>

**Q4. What breaks at 5,000 Services in iptables mode, and what would you change?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** dataplane scaling with evidence.

**Strong answer.** Rules grow with Services times endpoints, `KUBE-SERVICES` is matched in order for the
first packet of every connection, and syncs rewrite large parts of the table. In a lab, 1,000 Services
with three endpoints each were 15,114 `nat` lines and a 0.46 to 0.82 s full resync; the same in nftables
mode was 5,664 lines and 0.13 to 0.16 s, with one verdict map lookup instead of a list. At five times that and more
endpoints, iptables syncs take seconds, so endpoint changes reach the dataplane late and kube-proxy burns
CPU on every node. The EndpointSlice controller is a second bottleneck: the lab's 1,000 new Services took
about 50 s to all become routable, its API writes limited to about 20 a second by the controller
manager's client rate limit. I would move to nftables mode or an eBPF dataplane, keep an eye on
`kubeproxy_sync_proxy_rules_duration_seconds` and endpoint propagation time, and raise the controller manager's
`--kube-api-qps` and `--kube-api-burst` if Service churn is high.

**Follow-ups.** *Why not IPVS?* Deprecated; it still needed iptables for parts of the job. *Kernel
requirement for nftables mode?* 5.13 or later.

**Weak answer:** "Nothing; iptables is in the kernel so it is fast."

</details>

### Staff

**Q5. Choose the Service dataplane for a 3,000-node platform and justify it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** trade-offs across scale, operations and features.

**Strong answer.** At that size iptables mode is out: its rule count and sync cost on every node, and
endpoint propagation delay, grow with the cluster. The options are kube-proxy in nftables mode, which
stays upstream, keeps familiar debugging (`nft`, `conntrack`) and needs kernel 5.13+, or an eBPF dataplane
such as Cilium's kube-proxy replacement, which also removes per-packet NAT for pod traffic (the SYN leaves
the pod addressed to the backend), can add Maglev hashing and DSR, brings observability, and ties networking,
policy and Services to one CNI with its own tools and upgrade risk; it can add Maglev consistent hashing
and direct server return for north-south traffic (both opt-in, DSR needing native routing or Geneve). I would choose by team skills and
existing CNI: Cilium if we already run it and want its policy and observability, nftables kube-proxy
otherwise. Either way: measure endpoint-change-to-rule latency, set conntrack limits, handle client IPs
explicitly at the edge, test long-lived-connection behaviour, and plan the migration node pool by node
pool.

**Follow-ups.** *How do you migrate without downtime?* New node pools with the new dataplane, drain the
old. *What about Services across clusters?* Multi-cluster Services or a mesh.

**Weak answer:** "eBPF is always better; just enable it."

</details>

More entries: [interview bank, Kubernetes networking](../interview-bank/kubernetes-networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| iptables mode (measured) | `KUBE-SERVICES` → `KUBE-SVC-` (probability 0.333, 0.5, rest) → `KUBE-SEP-` DNAT; 300 connections 109/96/95 |
| conntrack (measured) | original dir: ClusterIP; reply dir: the pod; inside the client pod packets say ClusterIP |
| Endpoint removed (measured) | live connection kept on the removed pod; new connections elsewhere |
| NodePort (measured) | `Cluster`: pod sees a node address (gateway `10.244.x.1` or node IP, by which pod was picked); `Local`: client IP, node without endpoint does not answer |
| Other policies (measured) | `internalTrafficPolicy: Local` node-only; `ClientIP` affinity one pod, 10800 s; no endpoints: REJECT, 0 ms |
| Scale (measured) | 1,000 Services: about 50 s to all routable (EndpointSlice writes at about 20 per second); iptables 15,114 nat lines, 0.46 to 0.82 s resync; nftables 5,664 lines, 0.13 to 0.16 s |
| eBPF (measured) | Cilium KPR: no kube-proxy rules; SYN from the pod goes straight to a backend pod |
| Metrics | `kubeproxy_sync_proxy_rules_duration_seconds`, `kubeproxy_sync_full_proxy_rules_duration_seconds`, `kubeproxy_sync_proxy_rules_iptables_total` |

## Self-check

<details markdown="1"><summary>1. Why did the probabilities read 0.333 and 0.5 for three equal pods?</summary>

Rules are tried in order: the first takes a third; of the remaining two thirds, the second takes half;
the last takes the rest. Each pod gets a third.

</details>

<details markdown="1"><summary>2. Why did the keep-alive connection keep reaching a pod that had left the Service?</summary>

Only the first packet goes through the rules; conntrack kept rewriting the established connection to
the pod it was assigned.

</details>

<details markdown="1"><summary>3. Why did the pod see sometimes the node's 10.244.x.1 and sometimes the node IP under Cluster?</summary>

`KUBE-EXT` marked the external connection for masquerade; `MASQUERADE` uses the address of the outgoing
interface: the veth (gateway address) when the local pod was picked, `eth0` (node IP) when a remote one
was.

</details>

<details markdown="1"><summary>4. Why did a Service with no endpoints fail in 0 ms?</summary>

kube-proxy installs a REJECT rule for it, which answers with ICMP port unreachable at once.

</details>

<details markdown="1"><summary>5. Why did the SYN leave the client pod addressed to a pod IP with Cilium?</summary>

Cilium's socket load balancer rewrote the destination in the `connect()` system call, before the packet
was built.

</details>

## Sources

- Kubernetes documentation: Services; virtual IPs and service proxies (iptables, IPVS, nftables modes). <https://kubernetes.io/docs/concepts/services-networking/service/>, <https://kubernetes.io/docs/reference/networking/virtual-ips/>
- Kubernetes documentation: EndpointSlices; service traffic policies (internal and external). <https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/>, <https://kubernetes.io/docs/concepts/services-networking/service-traffic-policy/>
- Kubernetes documentation: source IP with Services. <https://kubernetes.io/docs/tutorials/services/source-ip/>
- KEP-3866 nftables kube-proxy backend. <https://github.com/kubernetes/enhancements/tree/master/keps/sig-network/3866-nftables-proxy>
- kube-proxy reference and configuration (modes, conntrack settings, metrics port 10249). <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-proxy/>
- kube-controller-manager reference (`--concurrent-service-endpoint-syncs`). <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/>
- Cilium documentation: kube-proxy replacement (socket LB, NodePort). <https://docs.cilium.io/en/stable/network/kubernetes/kubeproxy-free/>
