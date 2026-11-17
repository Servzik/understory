# Interview bank: Life of a request

Fourteen entries here plus six worked in [B9](../02-life-of-a-request/09-interview.md#interview-questions),
for twenty in total. Every answer is in a collapsed block: answer aloud first.

Tags use the format `track · level · topic`.

---

### LOR-01 Walk me through what happens when I type a URL and press Enter.

`SRE, DevOps, Platform, Network · fundamental · overview`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Structure and judgement: can you give a complete, ordered answer in
about a minute, and then signal where you can go deep? Rambling through one layer for five minutes is
the usual failure.

**Strong spoken answer.** Use the 60-second script in
[B9](../02-life-of-a-request/09-interview.md#say-it-out-loud-the-60-second-answer). End with a menu:
"I can go deeper on DNS, on the Service layer and conntrack, or on what breaks during deploys."

**Deep answer.** The per-hop table in [B0](../02-life-of-a-request/index.md#per-hop-table): for each
hop, what it terminates, what state it holds and how it fails.

**Follow-up chain.**

1. *Which hops terminate TCP?* The edge, an L7 load balancer, the gateway proxy, and a mesh sidecar
   if present. An L4 balancer and the Service NAT do not.
2. *Where is the client IP lost?* At every terminating hop, and at the node if
   `externalTrafficPolicy: Cluster` SNATs.
3. *Where would you look first for a latency regression?* Measure per hop: `curl -w` timers at the
   client, upstream timings in each proxy's access log.

**Weak answer and red flags.** A list of protocols with no notion of termination or state; skipping
the cluster entirely; claiming the request "goes through the Service" without saying what a Service is.
**What a senior answer adds.** Termination points, state at each hop, and at least one failure mode
offered unprompted.

**Chapter:** [B0](../02-life-of-a-request/index.md).

</details>

---

### LOR-02 How does DNS resolution work, and why might a change I made an hour ago not be visible?

`SRE, Network · fundamental · DNS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you understand caching as the mechanism, not "propagation".

**Strong spoken answer.** The application asks the OS, which checks `/etc/hosts` and then sends the
question to a recursive resolver. The resolver answers from cache, or walks the hierarchy: a root
server refers it to the TLD servers, which refer it to the zone's authoritative servers, which
answer. Every answer carries a TTL, and every cache keeps it that long. Nothing is pushed when you
change a record; caches just expire. So an hour later you may still see the old value if the old TTL
was long, if a client or resolver keeps answers longer than the TTL, if the name was looked up before
it existed and the negative answer is cached, or, very commonly, if the client is still using a
connection it opened before the change.

**Deep answer.** CNAME chains add a lookup per link, each with its own TTL. Negative answers are
cached for the minimum of the SOA TTL and SOA `MINIMUM`. Large answers are truncated over UDP and
retried over TCP. Geo routing sees the resolver's address unless ECS is used.

**Follow-up chain.**

1. *How do you check which layer is stale?* Ask the authoritative server with `+norecurse`, then the
   client's recursive resolver, then the client's OS with `getent hosts`.
2. *How would you plan a DNS cut-over?* Lower the TTL at least one old-TTL period in advance, change
   the record, keep the old target serving until traffic drains, then raise the TTL again.
3. *What is the difference between NXDOMAIN and NODATA?* The name does not exist versus the name
   exists without a record of that type. Both are cached.

**Weak answer and red flags.** "It takes time to propagate", with no mechanism.
**What a senior answer adds.** Connection reuse as a reason, negative caching, and a cut-over plan.

**Chapter:** [B1](../02-life-of-a-request/01-client-and-dns.md).

</details>

---

### LOR-03 What do SNI and ALPN do, and what breaks without them?

`Network, Security · fundamental · TLS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Practical TLS knowledge that explains real misroutes and errors.

**Strong spoken answer.** Both are fields in the ClientHello that save a round trip. SNI carries the
hostname so that a server hosting many sites can present the right certificate before encryption
starts. Without it the client gets a default certificate and fails with a name mismatch, which is
the classic problem with old clients, some health checkers and `openssl s_client` run without
`-servername`. ALPN lists application protocols, such as `h2` and `http/1.1`, and the server picks
one; without it the connection falls back to HTTP/1.1. Because SNI is in clear text, a layer-4
proxy can route TLS by hostname without decrypting it, and anyone on the path can see which site you
visit, which is what Encrypted Client Hello addresses.

**Follow-up chain.**

1. *How does ECH hide SNI?* The client encrypts the inner ClientHello to a key the server publishes
   in its DNS HTTPS record, and sends an outer ClientHello with a public name.
2. *How would you route TLS by hostname without terminating it?* SNI-based passthrough, for example a
   Gateway API `TLSRoute`.
3. *Why might gRPC fail through a proxy that does not support ALPN?* gRPC requires HTTP/2; without
   ALPN negotiating `h2` the connection is HTTP/1.1.

**Weak answer and red flags.** Confusing SNI with the `Host` header, or saying SNI is encrypted.
**What a senior answer adds.** The passthrough routing use and the debugging trap.

**Chapter:** [B2](../02-life-of-a-request/02-tcp-tls-http.md#sni-and-alpn).

</details>

---

### LOR-04 Why did HTTP/3 move to UDP?

`Network · senior · HTTP`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you understand head-of-line blocking at the transport layer
and the practical constraints on deploying a new transport.

**Strong spoken answer.** HTTP/2 multiplexes many streams on one TCP connection, but TCP delivers one
ordered byte stream, so one lost packet stalls every stream until it is retransmitted. Fixing that
needs a transport that knows about streams. Changing TCP was not realistic: it lives in kernels that
update slowly and in middleboxes that drop anything unfamiliar. So QUIC was built on UDP, which
middleboxes already pass, in user space, so it ships with applications, and almost entirely
encrypted, so middleboxes cannot ossify it. It also merges the transport and TLS handshakes, saving
a round trip, and uses connection IDs so connections survive address changes.

**Follow-up chain.**

1. *What does this cost operators?* UDP 443 must be open, L4 balancers must route by connection ID,
   captures show little, and CPU per byte is higher.
2. *How does a browser discover HTTP/3?* `Alt-Svc` header or the DNS HTTPS record, with fallback to
   HTTP/2 if UDP fails.
3. *Would you use HTTP/3 between services in a data centre?* Usually not: loss is rare and kernel
   TCP is cheaper.

**Weak answer and red flags.** "UDP is faster."
**What a senior answer adds.** Ossification as the real reason, and the operational cost.

**Chapter:** [B2](../02-life-of-a-request/02-tcp-tls-http.md#http-on-the-wire).

</details>

---

### LOR-05 We use gRPC and new replicas get almost no traffic after scaling out. Why?

`SRE, Platform · senior · load balancing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you know that connection-level balancing does not balance
long-lived HTTP/2 connections.

**Strong spoken answer.** gRPC clients hold one HTTP/2 connection per backend address for a long
time and multiplex every call on it. A Kubernetes Service, and any layer-4 balancer, picks a backend
per connection, so each client is pinned to whichever pods it connected to at start-up. New pods
only receive connections from new clients or reconnecting ones. Fixes: balance per request with a
layer-7 proxy or mesh that understands HTTP/2; use client-side balancing over a headless Service so
the client sees all pod IPs; or set a maximum connection age on the server so clients reconnect
periodically and spread out.

**Follow-up chain.**

1. *What does maximum connection age do exactly?* The server sends `GOAWAY` after the age, the client
   finishes in-flight calls and opens a new connection, which may land elsewhere.
2. *Why does a headless Service help?* DNS returns every pod IP rather than one virtual IP, so the
   client can open connections to all of them.
3. *What is the downside of client-side balancing?* Every client needs the logic and its DNS
   refresh behaviour must be right.

**Weak answer and red flags.** "Increase the replicas" or "the HPA is broken".
**What a senior answer adds.** The precise reason (per-connection choice plus conntrack or pooling)
and at least two fixes with their costs.

**Chapter:** [B2](../02-life-of-a-request/02-tcp-tls-http.md#http-on-the-wire), [B4](../02-life-of-a-request/04-cluster-entry-and-services.md).

</details>

---

### LOR-06 Layer 4 or layer 7 load balancer in front of a Kubernetes cluster?

`Platform, Network · senior · load balancing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Trade-off reasoning with a defensible default.

**Strong spoken answer.** For HTTP services I default to layer 7. It balances per request, which
matters for HTTP/2 and gRPC; it can route by host and path, retry idempotent requests, terminate TLS
with managed certificates, and integrate a WAF. The cost is an extra proxy hop, another set of
timeouts, and the client IP moving into `X-Forwarded-For`. I choose layer 4 for non-HTTP protocols,
when I need static IPs, very high connection counts or the lowest latency, or when I want TLS passed
through to my own gateway proxy. A common pattern is layer 4 at the cloud edge and layer 7 in a
gateway inside the cluster, which keeps routing configuration in Kubernetes.

**Follow-up chain.**

1. *How does each preserve the client IP?* L7: `X-Forwarded-For`, trusting only entries your proxies
   appended. L4: keep the source address, or PROXY protocol.
2. *What breaks if you enable PROXY protocol on one side only?* Every connection, including health
   checks: the receiver sees an unexpected header where it expected TLS or HTTP.
3. *Instance or IP targets?* IP targets when pod IPs are routable: shorter path, pod-level health
   checks, no SNAT.

**Weak answer and red flags.** Choosing one without saying what it costs.
**What a senior answer adds.** Per-request balancing as the deciding factor for HTTP/2, and the
two-tier pattern.

**Chapter:** [B3](../02-life-of-a-request/03-edge-and-load-balancer.md#layer-4-and-layer-7).

</details>

---

### LOR-07 Explain `externalTrafficPolicy`.

`Platform · senior · Kubernetes networking`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Understanding of why SNAT is needed, not just what the field does.

**Strong spoken answer.** It controls what a node does with external traffic arriving on a NodePort or
LoadBalancer Service. With `Cluster`, the default, any node accepts traffic and may forward it to a
pod on another node. To make the reply come back through the node that did the DNAT, it also
rewrites the source to its own IP, so the pod loses the client IP and there may be an extra hop.
With `Local`, a node only sends to pods on itself and does not SNAT, so the client IP is preserved
and there is no extra hop; nodes without a local pod fail a dedicated health-check port so the load
balancer stops using them. The cost is uneven load, because the balancer splits traffic per node,
not per pod.

**Follow-up chain.**

1. *How do you fix the uneven load under `Local`?* Topology spread constraints so each node has a
   similar number of pods, or IP targets so the balancer addresses pods directly.
2. *What happens during a rolling update under `Local`?* A node whose last local pod is terminating
   keeps sending to it while it is still serving, rather than dropping traffic.
3. *Does `internalTrafficPolicy` do the same for in-cluster traffic?* Similar idea: `Local` keeps
   traffic on the node, with no fallback.

**Weak answer and red flags.** "Local is faster" with no mention of the client IP or SNAT.
**What a senior answer adds.** The reason SNAT is required, the health-check node port and the
load-skew trade-off.

**Chapter:** [B4](../02-life-of-a-request/04-cluster-entry-and-services.md#path-1-nodeport).

</details>

---

### LOR-08 Why did Kubernetes move away from iptables for Services, and why did IPVS lose?

`Platform · staff · Kubernetes networking`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Depth on the dataplane and the ability to reason about a project's
engineering choices.

**Strong spoken answer.** iptables was chosen because it was on every Linux machine. But Service
lookup in iptables is a linear walk of rules, and updates rewrite large parts of the table, so at tens
of thousands of Services and endpoints the first packet is slow and syncs take seconds, during which
rules are stale. IPVS fixed lookup with hash tables, but it could not do everything kube-proxy needs,
so the IPVS mode still depended on iptables and behaved subtly differently. That meant two code paths
with their own bugs. nftables, the kernel's successor to iptables, can do the whole job with verdict
maps, which give near-constant-time lookup and incremental updates. So nftables went GA in 1.33 and
IPVS was deprecated in 1.35. eBPF dataplanes such as Cilium go further by translating at the socket
on `connect()`, with no per-packet NAT for pod-to-Service traffic.

**Follow-up chain.**

1. *What are the costs of the eBPF approach?* Different debugging tools, kernel version
   requirements, and edge cases with components that expect to see the ClusterIP.
2. *What would you choose for a new cluster today?* nftables if staying with kube-proxy; an eBPF
   replacement if I am adopting Cilium for policy and observability anyway.
3. *What breaks first at 5,000 Services in iptables mode?* Sync duration and CPU on every node during
   endpoint churn; watch `kubeproxy_sync_proxy_rules_duration_seconds`.

**Weak answer and red flags.** "IPVS is better for big clusters" (outdated), or no idea why iptables
does not scale.
**What a staff answer adds.** Maintenance cost as a reason for the project's choice, not only
performance.

**Chapter:** [B4](../02-life-of-a-request/04-cluster-entry-and-services.md#why-iptables-stopped-scaling-and-what-replaced-it).

</details>

---

### LOR-09 How does a packet get from the node into a pod?

`Platform, Network · fundamental · pod networking`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Concrete knowledge of namespaces, veth pairs and CNI.

**Strong spoken answer.** Each pod has its own network namespace with an `eth0` that is one end of a
veth pair; the other end is on the node. When the pod is created, the runtime calls the CNI plugin,
which creates the pair, assigns the pod an IP and installs a route on the node: either a `/32` route
to the host end, or a bridge the host end is attached to. A packet for the pod IP arriving at the
node follows that route into the host end of the veth and comes out of the pod's `eth0`. Between
nodes the plugin either encapsulates pod packets in an overlay such as VXLAN, programs real routes
with BGP or a cloud route table, or, on clouds like AWS, gives pods real VPC addresses.

**Follow-up chain.**

1. *What does an overlay cost?* 50 bytes per packet for VXLAN, so a smaller pod MTU; CPU; harder
   captures.
2. *How would you see a pod's sockets if the image has no shell?* `nsenter -t <pid> -n ss -ltn` from
   the node, or an ephemeral debug container.
3. *Where is NetworkPolicy enforced?* By the CNI plugin on each node, at the veth or in the node's
   packet filter.

**Weak answer and red flags.** "Kubernetes gives the pod an IP" with no mechanism.
**What a senior answer adds.** The three inter-node models and when to choose each.

**Chapter:** [B5](../02-life-of-a-request/05-pod-network-and-container.md).

</details>

---

### LOR-10 Do we need a service mesh?

`Platform, SRE · staff · service mesh`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Judgement, and whether you can resist a fashionable answer.

**Strong spoken answer.** It depends on which problem we are solving. A mesh gives uniform mTLS with
workload identity, identity-based authorisation, traffic shifting and consistent telemetry without
code changes. It costs two extra proxy hops per call in sidecar mode, CPU and memory per pod, new
start-up and shutdown ordering problems, and a large new component on every request path that the
team must operate and upgrade. My default is no mesh until there is a requirement that is expensive
to meet otherwise, typically mTLS everywhere for compliance or traffic management across many
languages. If the need is only encryption in transit, I would first look at the CNI's node-to-node
encryption. If we adopt Istio now, I would start with ambient mode, which moves layer-4 work to a
per-node proxy and adds layer-7 proxies only where needed.

**Follow-up chain.**

1. *p99 doubled after enabling the mesh. Where do you look?* Proxy CPU throttling, connection pool
   settings causing new mTLS handshakes, retries, and the extra hops; see the troubleshooting
   scenarios.
2. *What does ambient's per-node proxy change about failure domains?* One ztunnel failure affects all
   pods on the node.
3. *How do you roll out mTLS without breaking traffic?* Permissive mode first, verify all clients
   speak mTLS from telemetry, then strict.

**Weak answer and red flags.** "Yes, for observability and security" with no costs.
**What a staff answer adds.** A requirement-driven decision, cheaper alternatives, an adoption path
and an exit cost.

**Chapter:** [B5](../02-life-of-a-request/05-pod-network-and-container.md#service-mesh-on-the-path).

</details>

---

### LOR-11 Readiness versus liveness: how do you decide what each should check?

`SRE, Platform · senior · probes`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you have seen probes cause outages.

**Strong spoken answer.** Readiness answers "can I serve a request right now"; failing it removes the
pod from endpoints without touching the container. Liveness answers "am I broken in a way only a
restart fixes"; failing it kills the container. So liveness should check only that the process can
still make progress, with generous timeouts, and never a dependency, because a dependency outage
would restart every pod at once and recover nothing. Readiness should reflect local readiness:
initialisation finished, warm, not overloaded. It should usually not check shared dependencies
either, or every pod goes unready together and the Service returns 503 even for requests that did not
need that dependency. Slow starters get a startup probe rather than a long initial delay.

**Follow-up chain.**

1. *What happens under load with a tight liveness timeout?* Slow responses fail the probe, pods are
   killed, remaining pods take more load and fail in turn: a restart cascade.
2. *Should readiness fail during shutdown?* Not necessary; terminating pods leave the ready
   endpoints automatically. A `preStop` delay is what matters.
3. *How do you report dependency failures then?* Errors and metrics, handled by timeouts and circuit
   breakers in the request path.

**Weak answer and red flags.** "Liveness checks the app is up, readiness checks it is ready", with no
consequences.
**What a senior answer adds.** The two cascade failures and why restarts remove capacity when it is
most needed.

**Chapter:** [B6](../02-life-of-a-request/06-failures-and-timing.md#4-readiness-versus-liveness).

</details>

---

### LOR-12 A service that calls a partner API starts failing with "cannot assign requested address". What is happening?

`SRE · senior · egress`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Port arithmetic and the habit of fixing the cause rather than the
limit.

**Strong spoken answer.** That is `EADDRNOTAVAIL` from `connect()`: no free source port for that
destination. A connection is identified by source IP and port and destination IP and port; to one
partner endpoint only the source port varies, and Linux has about 28,000 of them. Each closed
connection holds its port in `TIME_WAIT` for 60 seconds, so the ceiling is roughly 470 new
connections per second to one destination from one source IP. Behind SNAT, every pod on the node
shares the node's IP, and behind a NAT gateway the whole subnet shares a few addresses. The real fix
is connection reuse with a keep-alive pool, which removes the churn. Short-term mitigations are
widening the port range, `tcp_tw_reuse`, and more source addresses.

**Follow-up chain.**

1. *How would you confirm it?* Count `TIME_WAIT` sockets with `ss`; on AWS, the NAT gateway's
   `ErrorPortAllocation` metric.
2. *Why is `TIME_WAIT` on the client side?* The side that closes first holds it; most HTTP clients
   close first.
3. *What else does connection churn cost?* DNS lookups, conntrack entries and three round trips of
   handshakes per call.

**Weak answer and red flags.** "Increase file descriptors."
**What a senior answer adds.** The arithmetic, shared source addresses under NAT, and reuse as the fix.

**Chapter:** [B6](../02-life-of-a-request/06-failures-and-timing.md#7-source-port-exhaustion), [B8](../02-life-of-a-request/08-egress.md).

</details>

---

### LOR-13 On EKS, pods are stuck in ContainerCreating with "failed to assign an IP address". Why, and what do you do?

`DevOps, Platform · senior · AWS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowledge of the VPC CNI's address model.

**Strong spoken answer.** With the VPC CNI each pod takes a real VPC address from a secondary IP on
one of the node's network interfaces. Two limits apply: the instance type caps the number of
interfaces and addresses per interface, which caps pods per node, and the subnet has a fixed number of
addresses, and nodes keep a warm pool of spare ones. The usual cause is subnet exhaustion: warm pools
across many nodes hold the addresses. Immediate options: tune the warm pool settings so nodes hold
fewer spares, or add subnets. Structural options: prefix delegation, which assigns /28 prefixes per
interface slot and raises density; custom networking with a secondary CIDR for pods; or an IPv6
cluster.

**Follow-up chain.**

1. *How is max pods computed?* Interfaces times (addresses per interface minus one) plus two, without
   prefix delegation. An `m5.large` gives 29.
2. *What is the catch with prefix delegation?* It needs contiguous free /28 blocks; fragmented subnets
   fail to allocate even with free addresses.
3. *How would you size subnets for a new EKS cluster?* From peak pods plus warm pools, with room for
   rolling node replacement, which temporarily doubles the node count.

**Weak answer and red flags.** "Use bigger instances."
**What a senior answer adds.** The warm-pool explanation and the trade-offs between the remedies.

**Chapter:** [B7](../02-life-of-a-request/07-aws-variant.md#what-is-structurally-different-pods-are-vpc-citizens).

</details>

---

### LOR-14 Where can the client's IP address be lost on the way to a pod, and how do you get it back?

`Security, Platform · senior · client IP`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** A complete map of address rewriting, and a security-aware view of
headers.

**Strong spoken answer.** Every hop that terminates the connection replaces the source with its own
address: the CDN, an L7 load balancer, the gateway proxy and a mesh sidecar. The node can also
replace it with SNAT when `externalTrafficPolicy` is `Cluster`. To carry it through L7 hops, each
proxy appends the address it received from to `X-Forwarded-For`; through L4 hops you either keep the
source address on the packet, which needs a symmetric return path, or prepend a PROXY protocol
header. The security point: the client can send its own `X-Forwarded-For`, so the application must
take the entry appended by the outermost proxy you control, counting from the right, never the
leftmost value.

**Follow-up chain.**

1. *A rate limiter blocks everybody at once. Why might that be?* It is keying on a proxy's address
   instead of the client's.
2. *How does PROXY protocol differ from `X-Forwarded-For`?* It is a TCP-level header, works for any
   protocol and cannot be added by the client if the proxy rejects unexpected headers.
3. *What does an NLB do with client IPs for IP targets?* Preservation is off by default for TCP; turn
   it on or use PROXY protocol v2.

**Weak answer and red flags.** "Read `X-Forwarded-For`" without saying which entry.
**What a senior answer adds.** The trust rule and the L4 options.

**Chapter:** [B3](../02-life-of-a-request/03-edge-and-load-balancer.md#preserving-the-client-ip).

</details>
