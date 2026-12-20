# B9 Interview section, cheat sheet and self-check

**Reading time:** 20 minutes, plus practice aloud · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B0](index.md) to [B8](08-egress.md)

## Say it out loud: the 60-second answer

Read this aloud with a timer until you can say it without the page, in your own words. It is about
170 words.

> The browser first tries to avoid the network: HSTS, the HTTP cache, a service worker, an existing
> connection. If it needs a new connection it resolves the name, through the OS stub resolver to a
> recursive resolver, which returns the address of an edge, usually anycast. Then TCP, one round
> trip; TLS 1.3, one more, where SNI picks the certificate and ALPN picks HTTP/2. The edge
> terminates that connection, applies WAF rules, checks its cache, and on a miss opens its own
> connection to the cloud load balancer. The load balancer picks a healthy target and forwards to
> the cluster's gateway proxy, either directly to the pod IP or through a NodePort. The gateway
> terminates TLS, matches host and path, and opens a connection to a backend pod, which the CNI
> routes to the pod's veth and into its network namespace, where the app accepts it. The response
> returns through the same hops, each undoing its own NAT. I can go deeper on any of those: DNS,
> the Service layer and conntrack, or what goes wrong during deploys.

The last sentence matters. It hands the interviewer a menu and shows you know where the depth is.

## The five-minute version

Use the same spine and add one fact about state and one failure per hop. Aim for about thirty seconds
each.

1. **Client.** HSTS, caches, connection pool. *Failure:* a stale pooled connection, not DNS, is why
   traffic lingers after a cut-over.
2. **DNS.** Stub, recursive, authoritative; TTL caching; ECS for geo routing. *Failure:* caches hold
   old answers; failover is detection time plus TTL plus live connections.
3. **TCP.** Handshake, SYN and accept queues, slow start from 10 segments. *Failure:* a lost SYN costs
   exactly one second; a full accept queue gives whole-second delays or connect timeouts.
4. **TLS.** One round trip in 1.3; key exchange for forward secrecy, certificate and signature for
   identity. *Failure:* missing intermediate, no SNI, expiry.
5. **Edge.** Anycast, DDoS absorption, WAF, cache key. *Failure:* caching a personalised response.
6. **Load balancer.** L4 forwards flows, L7 terminates and balances requests; health checks; idle
   timeout. *Failure:* idle-timeout mismatch gives 502s at low traffic.
7. **Cluster entry.** Instance targets through NodePort, with SNAT under `Cluster` policy, or IP
   targets straight to the pod. Gateway proxy terminates TLS and routes by host and path.
8. **Service.** ClusterIP is a virtual address; kube-proxy writes DNAT rules; conntrack pins each
   connection. *Failure:* endpoint changes propagate at different speeds to different consumers.
9. **Pod network.** CNI, veth, overlay or native routing, NetworkPolicy, optional mesh proxy.
   *Failure:* MTU black hole; silent policy drop.
10. **Container.** Listening socket, accept queue, readiness. *Failure:* bound to localhost; killed
    before endpoints were removed.
11. **Return.** Every NAT reversed where it was applied; asymmetric paths break stateful devices.

## Where interviewers steer

| If the team is | Expect them to dig into |
|---|---|
| SRE or production engineering | Failure catalogue, timeouts, graceful shutdown, how you would debug a 502 |
| Platform or Kubernetes | Service layer, kube-proxy modes, conntrack, EndpointSlices, Gateway API |
| Network | DNS, TCP internals, anycast, BGP, MTU, load balancer internals |
| Security | TLS handshake, certificate validation, mTLS, WAF, client IP trust |
| Cloud infrastructure | ALB vs NLB, target types, VPC CNI and IP exhaustion, NAT limits |

## Interview questions

Six worked entries, two per level. Fourteen more are in the
[interview bank](../interview-bank/life-of-a-request.md), and troubleshooting walk-throughs are in
[troubleshooting scenarios](../interview-bank/troubleshooting-scenarios.md). Answer aloud before
opening each block.

### Fundamental

**Q1. What is a ClusterIP, and how does a packet sent to it reach a pod?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** whether you know a Service is a set of kernel rules and not a device.

**Strong answer.** A ClusterIP is a virtual address. No interface has it and nothing listens on it.
kube-proxy on every node watches Services and EndpointSlices and programs the kernel, with iptables
or nftables rules, so that the first packet of a connection to that IP and port has its destination
rewritten to one of the Service's ready pod IPs, chosen at random. conntrack records the choice, so
later packets of the same connection go to the same pod and replies are rewritten back to look as if
they came from the ClusterIP. From there the packet is routed like any pod-to-pod packet.

**Follow-ups.**

1. *Is kube-proxy in the data path?* No. It only writes rules. If it dies, existing rules keep working
   and stop being updated.
2. *Is the balancing per request?* No, per connection. A long-lived HTTP/2 connection sends all of its
   requests to one pod.
3. *Can you ping a ClusterIP?* In iptables mode generally not, since the rules match specific ports
   and protocols and nothing owns the address.

**Weak answer:** "The Service load-balances requests across pods", with no mechanism.
**A senior answer adds:** conntrack's role, per-connection balancing and its effect on gRPC, and that
entry proxies usually skip the ClusterIP and use pod IPs.

</details>

**Q2. How many round trips does it take to get the first byte of an HTTPS response on a new
connection, and why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** whether you can connect protocol design to latency.

**Strong answer.** With TLS 1.3 over TCP it is three round trips plus DNS: one for the TCP handshake,
one for TLS, one for the request and response. TLS 1.3 is one round trip because the client sends
its key share in the first message, guessing the group. TLS 1.2 needs two, so four in total. HTTP/3
combines the transport and TLS handshakes in QUIC, so it is two. A resumed connection with 0-RTT can
send the request in the first flight. After that, the size of the response matters: a new connection
starts with a congestion window of about ten segments, roughly 14 KB, and doubles per round trip.

**Follow-ups.**

1. *What is the risk with 0-RTT?* The early data can be replayed by an attacker, so it must only
   carry idempotent requests.
2. *Why does connection reuse matter so much?* It removes all the handshake round trips and keeps a
   warm congestion window.
3. *How would you measure where the time goes?* `curl -w` with `time_namelookup`, `time_connect`,
   `time_appconnect` and `time_starttransfer`; they are cumulative.

**Weak answer:** "TCP handshake then TLS handshake", with no count and no reason.
**A senior answer adds:** slow start, resumption, and a real measurement technique.

</details>

### Senior

**Q3. Users see occasional 502s. They are more frequent at night when traffic is low. Walk me
through it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** whether you reason from the symptom to a mechanism, and whether you know the idle-timeout
race.

**Strong answer.** A 502 is a proxy saying the next hop gave it an invalid response or closed the
connection. More errors at lower traffic points at idle connections, because busy connections never
sit idle. I would check the load balancer's access log: a 502 generated by the balancer, with no
target status and a near-zero target time, and no matching line in the application log, means the
application never saw a request. The likely cause is that the application's keep-alive timeout is
shorter than the balancer's idle timeout. The application closes an idle connection; the balancer,
which still considers it usable, sends a request on it at the same moment and gets a reset. The fix
is to make the application's keep-alive longer than the balancer's idle timeout, for example 65
seconds against 60, and to check the same ordering at every pair of hops.

**Follow-ups.**

1. *How would you prove it?* Capture on the target: a FIN from the application followed by a request
   from the balancer and an RST. Or compare the two configured timeouts.
2. *Why not just add retries?* Retries hide it for idempotent requests and are unsafe for
   non-idempotent ones. Fix the ordering, then add retries for idempotent requests as defence.
3. *The same errors appear only during deploys instead. What changes?* That is the endpoint-removal
   race: add a `preStop` delay, handle `SIGTERM`, and use readiness gates.
4. *What would a 504 at exactly 60 seconds mean?* The balancer's idle timeout expired while waiting
   for a slow response.

**Weak answer:** "Check the application logs for errors" and stopping when there are none.
**A senior answer adds:** the low-traffic correlation as the key clue, the general rule that the
receiver must outlast the sender, and how to verify from logs before capturing packets.

</details>

**Q4. What happens, in order, when you run `kubectl delete pod` on a pod that is serving traffic?
How do you make it lose zero requests?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** understanding that termination and endpoint removal are concurrent, not sequential.

**Strong answer.** The API server sets a deletion timestamp. Two things then happen in parallel. The
kubelet runs the `preStop` hook, sends `SIGTERM`, waits up to the grace period (30 seconds by
default) and sends `SIGKILL`. Separately, the EndpointSlice controller marks the endpoint as
terminating and not ready, and every consumer reacts on its own schedule: kube-proxy rewrites rules
on each node, the gateway controller reconfigures its proxy, the cloud controller deregisters the
target. Nothing makes the second chain finish before the first. If the app exits on `SIGTERM`
immediately, traffic is still arriving for a short time and is refused.

For zero loss: a `preStop` sleep of several seconds so that the pod keeps serving while removal
propagates; an application that on `SIGTERM` stops accepting, finishes in-flight requests and closes
keep-alive connections; a grace period longer than the sleep plus the longest request; and the load
balancer's deregistration delay aligned with that. For the start of the pod's life, readiness gates
so that a new pod is not counted as available before the balancer considers it healthy.

**Follow-ups.**

1. *Why do existing connections survive endpoint removal?* conntrack entries remain for established
   connections; only new connections are steered away.
2. *My pods always take exactly 30 seconds to terminate. Why?* The app is not receiving `SIGTERM`,
   usually because a shell is PID 1 and does not forward signals. Use `exec` or an init.
3. *Does failing the readiness probe on shutdown help?* It is unnecessary. A terminating pod is
   removed from ready endpoints regardless of its probe.
4. *What changes with a service mesh sidecar?* Ordering: the sidecar must outlive the app during
   shutdown. Native sidecar containers handle this.

**Weak answer:** "Kubernetes removes the pod from the Service and then stops it."
**A senior answer adds:** the concurrency, the number of independent consumers of endpoint data, the
PID 1 trap, and the start-up half of the race.

</details>

### Staff

**Q5. You run 300 services across several clusters. Deploy-time errors and timeout mismatches keep
recurring in different teams. What do you do about it as a platform owner?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** whether you move from fixing an instance to removing a class of failure, and how you get
many teams to adopt it.

**Strong answer.** These are not 300 separate bugs. They are one missing default. I would make the
correct behaviour what teams get without asking. Concretely: a base deployment template or chart
that includes a `preStop` delay, a grace period, readiness and startup probes with sane settings,
and topology spread; a mutating admission policy that injects the `preStop` delay where absent; a
validating policy in audit mode reporting workloads with a liveness probe identical to readiness or
with no readiness probe; and timeouts set once at the platform layer, with the gateway's upstream
idle timeout below a documented application minimum. For the application side I would publish a
small, tested shutdown handler per supported language, because the signal handling is where teams
get it wrong.

Then measure it. A per-service SLI of errors during rollouts, shown on a shared dashboard, turns it
from advice into something visible. I would roll out in audit first, fix the top offenders with
their owners, then enforce for new workloads and give existing ones a deadline with an exception
process.

The trade-off is between safe defaults and hiding things. Teams with unusual needs, such as
long-lived streams, must be able to override with a recorded reason. And I would not try to solve
it with a mesh alone: retries mask idempotent failures and leave the race in place.

**Follow-ups.**

1. *How do you pick the `preStop` value?* Measure propagation: time from deletion to the last
   request arriving at the pod, at the 99th percentile, across clusters, plus margin. On a cloud
   load balancer with IP targets this is larger than inside the cluster.
2. *What is the cost of a longer delay?* Slower rollouts and scale-in, multiplied by replica count.
   Tune `maxSurge` and `maxUnavailable` to compensate.
3. *How do you stop it regressing?* A rollout test in CI for the base chart that drives load through
   a deploy and fails on any error, and the audit policy kept on permanently.

**Weak answer:** "Tell every team to add a `preStop` hook" or "write a wiki page".
**A staff answer adds:** defaults over documentation, policy in audit before enforce, an SLI that
makes the problem visible, an exception path, and an honest account of cost.

</details>

**Q6. Design the request path for a public API that must survive the loss of a region. Where does
traffic steering live, and how fast is failover really?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** judgement about steering mechanisms, honesty about failover time, and awareness of state.

**Strong answer.** I would separate three decisions. First, how users reach a healthy region. DNS
steering is simple and widely supported, but failover time is health-check detection plus TTL plus
however long clients hold connections and cached answers: realistically one to several minutes, with
a long tail. Anycast, through a CDN or a service such as Global Accelerator, moves traffic in
seconds because nothing is cached, and it also gives DDoS absorption. For an API with an
availability target I would use an anycast edge in front of regional load balancers, with DNS as a
slower outer layer.

Second, what the health signal is. It must reflect the region's ability to serve end to end, but not
depend on something shared by both regions, or both fail the check together. And the failover must
not depend on the control plane of the failed region.

Third, state, which is the real problem. Stateless services fail over by rerouting. Data needs a
decision: active-passive with asynchronous replication gives a non-zero RPO and a promotion step;
active-active needs conflict handling or a globally consistent store with its latency cost. I would
ask for the RPO and RTO before choosing.

Then capacity: the surviving region must take the full load, so either run at half utilisation or
accept degraded service with load shedding. And test it: scheduled failovers, because an untested
failover path does not work when needed.

**Follow-ups.**

1. *Why not just lower the DNS TTL to 5 seconds?* Many resolvers and clients enforce a minimum or
   ignore TTLs, query volume and resolution latency rise, and open connections still do not move.
2. *What happens to in-flight requests during failover?* They fail. Clients need retries with
   backoff, and writes need idempotency keys.
3. *What breaks first when the second region takes all the traffic?* Cold caches, connection limits
   on the database, autoscaling lag and quotas. Pre-provision or pre-warm.

**Weak answer:** "Use Route 53 failover routing" and nothing about state, capacity or time.
**A staff answer adds:** honest failover arithmetic, the data decision framed by RPO and RTO,
capacity headroom, and regular testing.

</details>

## One-screen cheat sheet

**The path:** browser checks, DNS, TCP, TLS, edge, load balancer, node or pod entry, gateway proxy,
Service NAT, pod network, container, and back.

**Numbers**

| Thing | Value |
|---|---|
| First byte on a new TLS 1.3 connection | 3 round trips + DNS (TLS 1.2: 4; HTTP/3: 2) |
| Initial congestion window | 10 segments, about 14.6 KB |
| SYN retransmit | first retry after 1 s; current Linux: 1,1,1,1,1,2,4 s; older: 1,2,4,8 s |
| Minimum retransmission timeout | 200 ms |
| `TIME_WAIT` | 60 s |
| Ephemeral ports | 32768 to 60999 = 28,232; about 470 new connections/s to one destination |
| `somaxconn` | 4096 (128 before Linux 5.4) |
| TCP keepalive defaults | 7200 s idle, 75 s interval, 9 probes |
| glibc resolver | 5 s timeout, 2 attempts |
| Pod DNS | `ndots:5`; three cluster search domains |
| Pod termination grace period | 30 s |
| Probe defaults | period 10 s, timeout 1 s, failure threshold 3 |
| VXLAN overhead | 50 bytes: pod MTU 1450 on a 1500 network |
| ALB / NLB / NAT gateway idle | 60 s / 350 s / 350 s |
| ALB deregistration delay | 300 s |
| NAT gateway | 55,000 connections per destination per IP |
| conntrack, established TCP | 5 days in the kernel; kube-proxy sets 24 h |
| NodePort range | 30000 to 32767 |
| EndpointSlice size | 100 endpoints by default |

**Rules**

- A status code from a proxy describes the next hop: 502 invalid or closed, 503 nowhere to send,
  504 too slow.
- Receiver keeps idle connections longer than sender.
- Refused means something answered. A hang means a drop.
- NAT replies must return through the device that translated.
- Termination and endpoint removal run in parallel: delay shutdown with `preStop`.
- Liveness: only what a restart fixes. Readiness: can I serve now.
- Services balance connections, not requests.

**Commands**

```bash
curl -s -o /dev/null -w 'dns=%{time_namelookup} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer}\n' URL
curl -sv --resolve host:443:IP https://host/            # aim at one hop, keep SNI and Host
dig +trace name ; dig @auth-ns name +norecurse           # source of truth vs cache
openssl s_client -connect host:443 -servername host -alpn h2,http/1.1 </dev/null
ss -ltn ; nstat -az TcpExtListenOverflows                # accept queue
ss -ti dst IP                                            # cwnd, rtt, retransmits
kubectl get endpointslices -l kubernetes.io/service-name=NAME -o yaml
iptables-save -t nat | grep KUBE-SVC ; nft list table ip kube-proxy
conntrack -L -d CLUSTERIP ; conntrack -S
nsenter -t PID -n ss -ltnp                               # pod's sockets with node's tools
tcpdump -ni any 'tcp[tcpflags] & (tcp-syn|tcp-rst) != 0 and port 8080'
ping -M do -s 1472 IP ; tracepath IP                     # MTU
```

## Self-check

Answer from memory, then open.

<details markdown="1"><summary>1. Name four things that can satisfy a request before any packet leaves the machine.</summary>

HSTS (rewrites the scheme without a request), the HTTP cache, a service worker, and the connection
pool (which removes DNS and handshakes rather than the request itself). The browser's DNS cache is a
fifth.

</details>

<details markdown="1"><summary>2. You changed a DNS record with a 60-second TTL ten minutes ago and some clients still use the old address. Give two reasons.</summary>

They are still using connections opened before the change, since DNS only affects new connections.
Or the client or an intermediate resolver holds answers longer than the TTL, for example a process
that resolved once at start-up.

</details>

<details markdown="1"><summary>3. What does the client observe when a server's accept queue is full, and why?</summary>

Requests slower by whole seconds with no error, or connect timeouts if the queue stays full. The
kernel drops new SYNs (the client retries after a second) and drops final ACKs that arrive while the
queue is full (the client thinks it is connected while the server keeps resending its SYN-ACK).
`TcpExtListenOverflows` counts the drops.

</details>

<details markdown="1"><summary>4. Why does <code>externalTrafficPolicy: Cluster</code> lose the client IP?</summary>

A node may forward the packet to a pod on another node. To force the reply back through itself,
where the conntrack entry for the DNAT lives, it rewrites the source to its own address. The pod
therefore sees the node.

</details>

<details markdown="1"><summary>5. A pod is added to a Service that has long-lived client connections. When does it start receiving traffic?</summary>

Only when clients open new connections. Existing connections are pinned to their pods by conntrack
(or by the proxy's connection pool). Balancing is per connection.

</details>

<details markdown="1"><summary>6. Small requests succeed and large ones hang. What is the mechanism and how do you confirm it?</summary>

An MTU black hole: a link on the path has a smaller MTU, and the ICMP "fragmentation needed" replies
are being filtered, so the sender never reduces its segment size. Confirm with
`ping -M do -s 1472 <ip>` failing while a smaller size succeeds, or with `tracepath`.

</details>

<details markdown="1"><summary>7. One external lookup from a pod produces eight DNS queries. Explain.</summary>

`ndots:5` makes the resolver try each of the three cluster search domains before the name as
written, because the name has fewer than five dots. That is four names, each queried for A and AAAA.

</details>

<details markdown="1"><summary>8. Why is a liveness probe that checks the database dangerous?</summary>

When the database is briefly unavailable every pod fails liveness and is restarted at once. Restarts
cannot fix the database, and they remove all capacity so that recovery starts cold.

</details>

<details markdown="1"><summary>9. What is the sustainable rate of new connections from one IP to one destination IP and port, and what sets it?</summary>

About 470 per second: 28,232 ephemeral ports divided by the 60 seconds each closed connection holds
its port in `TIME_WAIT`. Connection reuse removes the limit in practice.

</details>

<details markdown="1"><summary>10. In one sentence each: what does a 502, a 503 and a 504 from a proxy tell you?</summary>

502: the next hop returned something invalid or closed the connection. 503: the proxy had no
available backend to send to. 504: the next hop did not respond within the proxy's timeout.

</details>

## Sources

Each page in this part lists its own primary sources. The versions and feature states relied on are
recorded in [versions](../about/versions.md), and open doubts in [open questions](../about/open-questions.md).
