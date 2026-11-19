# B6 Failure and timing catalogue

**Reading time:** 28 minutes · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B1](01-client-and-dns.md) to [B5](05-pod-network-and-container.md)

## Why this exists

The happy path is the easy half of the interview. The follow-up is always a failure: "users report
occasional 502s, where do you look?" The ten failures on this page account for most real incidents
on the request path, and they share one cause: **two neighbouring components hold different beliefs
about shared state** (whether a connection is open, whether a pod is serving, how big a packet may
be), and nothing synchronises them. For each one you need the mechanism, what the client sees, the
evidence that proves it and the fix.

## From symptom to suspect

Start here when you have a symptom and no theory.

| Symptom | First suspects |
|---|---|
| Sporadic 502s, worse when traffic is *low* | [1 Idle timeouts](#1-mismatched-idle-timeouts), [2 Reuse race](#2-the-keep-alive-reuse-race) |
| 502/503 only during deploys or scale-in | [3 Shutdown race](#3-graceful-shutdown-and-the-endpoint-removal-race) |
| 504 on long requests, at a suspiciously round duration | [1 Idle timeouts](#1-mismatched-idle-timeouts) |
| Pods restart under load; outage spreads | [4 Probes](#4-readiness-versus-liveness) |
| Slow calls to external hostnames; CoreDNS busy | [5 `ndots`](#5-ndots5-and-dns-storms) |
| Latency with a second peak at +5 s | [10 DNS race](#10-the-five-second-dns-delay) |
| Random connect timeouts for every pod on one node | [6 conntrack](#6-conntrack-table-exhaustion) |
| "Cannot assign requested address" or connect failures to one destination | [7 Ports](#7-source-port-exhaustion) |
| Small requests fine, large ones hang | [8 MTU](#8-mtu-black-holes) |
| p99 spike after every deploy or scale-out | [9 Cold start](#9-slow-start-and-cold-caches) |

## 1. Mismatched idle timeouts

**Mechanism.** A proxy keeps a pool of open connections to its upstream so that it does not pay for a
handshake per request. Both ends close connections that have been idle too long, each on its own
timer. Suppose the load balancer's idle timeout is 60 seconds and the application server's
keep-alive timeout is 5 seconds (the Node.js default).

```mermaid
sequenceDiagram
    participant LB as Load balancer (idle timeout 60 s)
    participant App as App server (keep-alive 5 s)
    LB->>App: Request 1
    App-->>LB: Response 1
    Note over LB,App: Connection idle
    Note right of App: 5 s pass. App closes: sends FIN
    LB->>App: Request 2 (sent before the FIN was processed)
    App-->>LB: RST: this connection no longer exists
    Note left of LB: Returns 502 to the client
```

The balancer still believed the connection was usable, because by its own timer it had 55 seconds
left. The application never saw request 2 as a request; it saw a packet for a closed socket.

**What the client sees.** A 502 with no matching entry in the application's logs. It happens more at
*low* traffic, because busy connections are never idle long enough to be closed. That inverse
relationship with load is the giveaway.

**The rule.** For every pair of neighbours, **the receiving side must keep idle connections longer
than the sending side.** Then the sender always closes first and never uses a connection the
receiver has dropped. Walk the chain and check each pair:

| Sender (holds the pool) | Receiver | Requirement |
|---|---|---|
| Browser | Edge | Edge's problem; handled by the provider |
| CDN (origin keep-alive, for example 5 s) | Load balancer (60 s) | Balancer longer than CDN: satisfied |
| Load balancer (60 s) | Gateway proxy | Proxy's client-side keep-alive above 60 s |
| Gateway proxy (upstream idle timeout) | Application | App keep-alive longer than the proxy's upstream idle timeout |

**The mirror-image failure: 504 on slow requests.** An idle timeout also applies to a connection that
has a request in progress but no bytes flowing. If the application takes 70 seconds to produce a
first byte and the balancer's idle timeout is 60, the balancer gives up and returns 504 at exactly 60
seconds. Long polls, server-sent events and large report downloads hit this. Either send data or
keep-alive frames within the window, raise the timeout for that route, or make the operation
asynchronous.

**The layer-4 version.** Network load balancers and NAT gateways forget a flow after their idle
timeout (350 seconds on AWS) without telling either end. The next packet is answered with a reset or
dropped. The usual victim is a database connection pool whose connections sit idle overnight: the
first query in the morning fails with "connection reset". Fix it with TCP keepalive set below the
timeout, or a maximum idle time in the pool.

**Evidence.** Balancer access log: 502 with a tiny upstream response time and no response bytes. A
capture on the target shows the FIN leaving before the request arrives. No application log line.

**Fix.** Set the application's keep-alive timeout above the balancer's idle timeout (65 to 75 seconds
for a 60-second balancer). Some servers also need a separate headers timeout raised to match.

## 2. The keep-alive reuse race

**Mechanism.** Number 1 is one instance of a general race: *any* pooled connection can be closed by
the peer at the same instant the client picks it for a request. Closing takes one network delay to
become visible, and a request sent inside that window is lost. Timeouts are one trigger. Others: the
server reaches its maximum requests per connection, the server restarts, or the pod is deleted.

**Why it cannot be fully removed.** HTTP/1.1 gives the server no way to say "I am about to close,
stop sending" on an idle connection. The specification's answer is that a client may automatically
retry a request if the connection closes before any response arrives, but only if the request is
idempotent (safe to repeat, such as `GET`). A `POST` cannot be retried blindly, because the client
cannot know whether the server acted on it, so the error surfaces.

**HTTP/2 is better here.** The server sends a `GOAWAY` frame naming the last stream it will process.
The client then knows exactly which requests were not handled and can retry them safely on a new
connection. This is a concrete reason to prefer HTTP/2 between proxy and backend.

**Fix.** Order the timeouts as in number 1; enable retries for idempotent requests at the proxy;
have servers close gracefully (`Connection: close` on the last response, or `GOAWAY`) rather than
dropping idle connections abruptly; make write operations idempotent with an idempotency key so that
retrying them is safe.

## 3. Graceful shutdown and the endpoint-removal race

This is the cause of "errors only during deploys", and the single most asked failure in Kubernetes
interviews.

**Mechanism.** When a pod is deleted, the API server sets a deletion timestamp. Two independent chains
of events start **at the same time**:

```mermaid
sequenceDiagram
    participant API as API server
    participant K as Kubelet
    participant App as Container
    participant EPS as EndpointSlice controller
    participant KP as kube-proxy, gateway, cloud LB
    API->>K: Pod has deletionTimestamp
    API->>EPS: Pod has deletionTimestamp
    par Chain A: stop the container
        K->>App: run preStop hook (if any)
        K->>App: SIGTERM
        Note right of App: default grace period 30 s
        K->>App: SIGKILL if still running
    and Chain B: stop sending traffic
        EPS->>API: endpoint ready=false, terminating=true
        API->>KP: watch event
        Note right of KP: each consumer updates on its own schedule:<br/>kube-proxy rules, gateway config, LB deregistration
    end
```

Nothing orders chain A after chain B. If the application exits the moment it receives `SIGTERM`,
chain A finishes in milliseconds. Chain B needs the controller to write the EndpointSlice, every
kube-proxy to rewrite its rules, the gateway's controller to push new configuration, and the cloud
controller to deregister the target and the balancer to stop using it. That takes from a fraction of
a second to tens of seconds. In the gap, traffic is still being sent to a pod that no longer exists.

**What the client sees.** Connection refused at the proxy, surfaced as 502 or 503, for a few seconds
at each pod replacement.

**The fix has three parts, and all three are needed.**

1. **Delay the shutdown until traffic has stopped arriving.** Add a `preStop` hook that waits. During
   the wait the container is fully alive and serving, while chain B propagates. Since Kubernetes
   1.34 this needs no `sleep` binary in the image:

    ```yaml
    spec:
      terminationGracePeriodSeconds: 45
      containers:
        - name: app
          lifecycle:
            preStop:
              sleep:
                seconds: 10
    ```

2. **Handle `SIGTERM` in the application.** Stop accepting new connections, let in-flight requests
   finish, close idle keep-alive connections (with `Connection: close` or `GOAWAY`), then exit.
3. **Give it enough time.** `terminationGracePeriodSeconds` must exceed the `preStop` wait plus the
   longest request you intend to let finish. The grace period counts both. When it expires the
   container is killed regardless.

**The trap inside part 2: PID 1.** If the container's entrypoint is a shell script that starts the
application as a child, the shell is process 1 and receives the `SIGTERM`. A shell does not forward
signals to children. The application never hears about the shutdown, keeps serving until the grace
period ends, and is then killed mid-request. Symptoms: every pod takes exactly 30 seconds to
terminate, and in-flight requests are cut. Fix: `exec` the application from the script so that it
replaces the shell, or use a minimal init process.

**The same race in the other direction.** A new pod becomes Ready in Kubernetes, the rolling update
counts it as available and removes an old pod, but the cloud load balancer has not yet finished
health-checking the new target. For a moment there may be no healthy targets. **Pod readiness gates**
solve this: the load balancer controller adds a condition to the pod that stays false until the
balancer reports the target healthy, and Kubernetes does not consider the pod Ready until then.

**Evidence.** Errors line up exactly with pod terminations. Proxy logs show "connection refused" to
the IP of a pod that was just deleted.

**What the lab measured, and why it matters.** In a three-node kind cluster, 45,000 requests through
Envoy during two rollouts produced **no errors** even without the fix, and Envoy's counters showed it
never sent a request to a dying pod: the endpoint update reached the in-cluster proxy before the
kubelet sent `SIGTERM`. The race only bites when a consumer is slower than the container's shutdown.
Modelling such a consumer (a pod that keeps calling one pod IP every 100 ms while that pod is
deleted) gave numbers you can quote:

| Pod spec | A slow consumer gets its last success | and its first failure |
|---|---|---|
| No `preStop` | before the delete | 0.5 to 1.3 s after it |
| `preStop` sleep 5 s | about 4.3 s after it | 4.4 to 5.2 s after it |

A cloud load balancer that takes seconds to deregister a target is exactly that slow consumer. So
"we tested rollouts in staging and saw no errors" proves little if staging has no external load
balancer in front.

## 4. Readiness versus liveness

**Mechanism.** The two probes have different consequences, and confusing them turns a small problem
into an outage.

| Probe | On failure | Use it to answer |
|---|---|---|
| **Readiness** | Pod's IP is removed from EndpointSlices; no Service traffic. The container is left alone. | "Can I serve a request right now?" |
| **Liveness** | The container is killed and restarted. | "Am I broken in a way only a restart will fix?" |
| **Startup** | Holds the other two off until it first succeeds. | "Have I finished starting?" |

Defaults: `periodSeconds` 10, `timeoutSeconds` 1, `failureThreshold` 3.

**Three ways this causes an outage:**

1. **Liveness checks a dependency.** The probe calls the database. The database has a 40-second
   blip. Every pod fails liveness three times and is restarted, all at once. When the database
   returns, no pods are up, and they all start cold together. A restart could never have fixed the
   database.
2. **Liveness is too tight under load.** The service is saturated and answers the probe in 1.2
   seconds against a 1-second timeout. Pods are killed. The remaining pods take more load, slow
   down further, and are killed in turn. Restarts remove capacity exactly when it is short.
3. **Readiness checks a shared dependency.** Every pod reports not-ready at the same moment, the
   Service has no endpoints, and all requests fail with 503, including those that did not need that
   dependency.

**Fix.** Liveness should test only that the process itself can still make progress (an endpoint that
touches no dependency), with generous timeouts. Readiness should reflect local ability to serve:
initialisation finished, caches warm, not overloaded. Use a startup probe for slow starters instead
of a long initial delay. Report dependency failures through metrics and errors, and handle them with
timeouts and circuit breakers, not probes.

## 5. `ndots:5` and DNS storms

**Mechanism.** Every pod gets a resolver configuration like this:

```text
search shop.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.96.0.10
options ndots:5
```

`ndots:5` means: if the name has fewer than five dots, try it with each search domain appended
*before* trying it as written. `api.stripe.com` has two dots. So the resolver asks, in order:

1. `api.stripe.com.shop.svc.cluster.local` : NXDOMAIN
2. `api.stripe.com.svc.cluster.local` : NXDOMAIN
3. `api.stripe.com.cluster.local` : NXDOMAIN
4. `api.stripe.com` : answer

Each is asked twice, for A and AAAA. That is eight queries for one lookup, six of them useless, and
cloud nodes often add their own search domains on top. A service that opens a new connection to an
external API per request multiplies its DNS load by four or more, and CoreDNS (the cluster DNS
server) becomes the bottleneck for the whole cluster.

**Why it is set to 5.** So that short internal names work from anywhere. `cart` and `cart.shop` must
be expanded with the search path, and so must SRV names such as `_http._tcp.cart.shop.svc`, which has
four dots. The setting makes in-cluster names convenient at the expense of external ones.

**Evidence.** CoreDNS metrics show a high share of NXDOMAIN responses
(`coredns_dns_responses_total` by `rcode`). CoreDNS logs, if enabled, show the suffixed names.

**Fixes, in order of preference.**

1. Reuse connections so that lookups are rare.
2. Write external names fully qualified with a trailing dot: `api.stripe.com.` is tried as written,
   once.
3. Lower `ndots` for pods that mostly call external names. This removes the waste for names that
   resolve; with glibc, a name that does **not** resolve still walks the whole search list
   ([A12](../01-foundations/12-udp-dns.md#the-stub-resolver-where-most-of-the-latency-is)):

    ```yaml
    spec:
      dnsConfig:
        options:
          - name: ndots
            value: "2"
    ```

4. Run NodeLocal DNSCache, which answers repeats (including the negative answers) from a cache on
   each node.

## 6. Conntrack table exhaustion

**Mechanism.** Every connection that passes through a node's packet filter, which is every Service
connection and every SNATed egress connection, occupies an entry in the node's conntrack table until
it closes and a timeout passes. The table has a fixed maximum, `net.netfilter.nf_conntrack_max`.
When it is full, the kernel cannot create an entry for a new connection and drops its first packet.

**What the client sees.** Connection timeouts that look random, affecting every pod on that node and
no pods on other nodes. Existing connections keep working, which makes it confusing.

**Why it fills.** Entries outlive connections. A closed TCP connection lingers in the table for
around two minutes. A UDP "connection" (one DNS query and its answer) lingers for 30 seconds or more.
An established TCP connection whose peer vanished without closing can stay for hours. High connection
churn, heavy DNS traffic (see number 5) and many short-lived outbound connections all fill it.

**Evidence.**

```bash
dmesg | grep 'nf_conntrack: table full'          # the kernel says so explicitly
sysctl net.netfilter.nf_conntrack_count net.netfilter.nf_conntrack_max
conntrack -S                                      # 'drop' and 'insert_failed' counters rising
```

In Prometheus: `node_nf_conntrack_entries / node_nf_conntrack_entries_limit` from node exporter.
Alert well before 1.0.

**Fix.** Raise the limit (kube-proxy sets it from `--conntrack-max-per-core`, default 32768 per core
with a floor of 131072; each entry costs a few hundred bytes of kernel memory). Reduce churn with
connection reuse. Take DNS out of conntrack with NodeLocal DNSCache. Then alert on the ratio so it
never surprises you again.

## 7. Source-port exhaustion

**Mechanism.** A TCP connection is identified by four values: source IP, source port, destination IP,
destination port. When one client connects repeatedly to one destination, three are fixed and only
the source port varies. Linux picks it from `net.ipv4.ip_local_port_range`, by default 32768 to
60999: **28,232 ports**. When all are in use for that destination, `connect()` fails with
`EADDRNOTAVAIL`, reported as "cannot assign requested address".

**The arithmetic interviewers like.** A closed connection holds its port in `TIME_WAIT` for 60
seconds. So the sustainable rate of *new* connections from one source IP to one destination IP and
port is about 28,232 / 60, roughly **470 per second**. It is easy to exceed with a proxy in front of
one upstream, or a client that does not reuse connections.

**Where it hides: shared source addresses.** Whenever many clients are SNATed to one address they
share that address's ports for any given destination:

- All pods on a node calling the same external API through the node's IP.
- A whole private subnet behind one NAT gateway (55,000 simultaneous connections per destination per
  gateway IP on AWS).

**Evidence.** `EADDRNOTAVAIL` in client errors. `ss -tan state time-wait | wc -l` in the tens of
thousands. On AWS, the NAT gateway's `ErrorPortAllocation` metric above zero.

**Fix.** Reuse connections (the real fix: one keep-alive connection replaces thousands of ports).
Spread across more destination or source addresses. Widen the port range. Enable
`net.ipv4.tcp_tw_reuse=1` so outgoing connections can reuse `TIME_WAIT` ports. Add IPs to the NAT
gateway.

## 8. MTU black holes

**Mechanism.** Every link has a maximum packet size (MTU), normally 1500 bytes. A tunnel, VPN or
overlay lowers the usable size on part of the path. Senders are supposed to find out through **path
MTU discovery**: they set the "do not fragment" flag, and a router that cannot forward a packet
replies with an ICMP "fragmentation needed" message stating the size that would fit. The sender
then lowers its segment size.

If a firewall or security group somewhere drops that ICMP message, the sender never learns. It keeps
sending full-size packets, and they keep vanishing. Small packets get through untouched. This is a
black hole.

**What the client sees.** The most confusing symptom on this page: the TCP handshake succeeds (small
packets), small requests and responses work, and anything large hangs forever. A TLS handshake often
hangs right after the ClientHello, because the server's certificate message is the first large
packet. A request works with a small body and stalls with a big one.

**Evidence.**

```bash
ping -M do -s 1472 10.244.2.15     # 1472 + 28 bytes of headers = 1500. Fails if the path MTU is lower.
ping -M do -s 1422 10.244.2.15     # 1450. Works on a VXLAN path.
tracepath 10.244.2.15              # reports the path MTU hop by hop
ip link show | grep mtu            # compare node, tunnel and pod interfaces
```

A capture shows the same full-size segment retransmitted again and again with no ACK.

**Fix.** Set the correct MTU on pod interfaces in the CNI configuration (physical MTU minus the
encapsulation overhead). Allow ICMP type 3 code 4 through firewalls. Where you cannot fix the path,
clamp the TCP MSS at the tunnel entrance so that both ends agree on a smaller segment, or enable
`net.ipv4.tcp_mtu_probing`.

## 9. Slow start and cold caches

**Mechanism.** A new pod is slower than an old one for reasons that stack:

- **Cold connections.** Every upstream connection needs a TCP handshake, a TLS handshake and then
  starts in TCP slow start ([B2](02-tcp-tls-http.md#flow-control-and-congestion-control)).
- **Cold pools.** Database and HTTP client pools are empty; each new connection also pays for
  authentication.
- **Cold code.** Runtimes with just-in-time compilation run slowly until hot paths are compiled.
  Lazy initialisation runs on the first request.
- **Cold caches.** In-process caches are empty, so every request goes to the backing store.

And it happens to many pods at once, because deploys and autoscaling create pods in groups. The same
effect at the edge: purge a CDN cache and every request becomes an origin request simultaneously.

**What the client sees.** A latency spike at the high percentiles after every deploy and scale-out.
In the worst case scaling out makes things briefly *worse*: new pods take an equal share of traffic
immediately and serve it slowly, timeouts trigger retries, and load rises.

**Fix.** Do the warm-up before reporting Ready: open pools, prime caches, exercise hot paths. Use a
startup probe so that a long warm-up is not mistaken for a hang. Ramp traffic to new targets
gradually (load balancer slow-start mode, or least-request balancing, which naturally favours fast
targets). Limit how many pods change at once (`maxSurge`, `maxUnavailable`, `minReadySeconds`). At
the CDN, use `stale-while-revalidate` and request coalescing so that one miss fetches and the rest
wait, and purge by path rather than everything.

## 10. The five-second DNS delay

**Mechanism.** A lookup takes almost exactly five seconds longer than normal, intermittently. Three
things combine:

1. The glibc resolver sends the A and AAAA queries at the same time from the same UDP socket, so the
   two packets have identical source and destination addresses and ports.
2. The cluster DNS address is a ClusterIP, so both packets need DNAT, and each tries to create a
   conntrack entry.
3. UDP has no handshake, so the entry is only confirmed when the first packet leaves. Two packets
   racing through this on different CPUs can both try to insert an entry for the same flow. One
   loses and is **dropped**.

The resolver waits for its timeout, which is 5 seconds by default, and retries. Hence the precise
five-second penalty.

**Evidence.** A latency histogram with a second peak 5 seconds above the first. `conntrack -S` on the
node shows `insert_failed` increasing.

**Fix.** Kernel fixes have removed most instances of this race on current kernels, so first check
how old the nodes' kernel is. The durable fix is **NodeLocal DNSCache**: pods query a cache on their
own node, with no DNAT and no conntrack entry, and the cache talks to CoreDNS over TCP. With
kube-proxy in iptables mode the cache answers the kube-dns Service IP itself, so pods keep their
nameserver (measured in [C13](../03-kubernetes/13-dns.md#nodelocal-dnscache-measured)); in IPVS mode
pods are pointed at its link-local address instead. Alternatives (glibc only): `options single-request`, which sends the two queries one
after the other and so avoids the race at the cost of a round trip; `single-request-reopen`, which keeps
them parallel and only switches to a fresh socket after a reply goes missing, so it softens the race
rather than avoiding it; or `use-vc` to force TCP. Images based on musl libc (Alpine) do not support
those options, which is one reason this problem was long associated with Alpine. Details and
measurements of the stub resolver's timeouts are in [A12](../01-foundations/12-udp-dns.md#the-stub-resolver-where-most-of-the-latency-is).

## Common misconceptions

- **"502s mean the application is failing."** Usually the application never saw the request.
- **"A `preStop` sleep is a hack."** It is the documented way to let endpoint removal propagate.
  There is no ordering guarantee without it.
- **"More aggressive liveness probes make the service more reliable."** They make it restart under
  load.
- **"Timeouts should be the same everywhere for consistency."** They must be staggered, with each
  receiver outlasting its sender.
- **"DNS is fast, so `ndots` does not matter."** It multiplies query volume for every external call.
- **"Scaling out always reduces latency."** Not in the first minute.

## Sources

- Kubernetes, Pod termination. <https://kubernetes.io/docs/concepts/workloads/pods/pod-termination/>
- Kubernetes, Pod lifecycle (probes, readiness gates). <https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/>
- Kubernetes, EndpointSlices (conditions). <https://kubernetes.io/docs/concepts/services-networking/endpoint-slices/>
- Kubernetes feature gates (`PodLifecycleSleepAction` GA in 1.34). <https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/>
- Kubernetes, DNS for Services and Pods. <https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/>
- Kubernetes, NodeLocal DNSCache. <https://kubernetes.io/docs/tasks/administer-cluster/nodelocaldns/>
- kubernetes/kubernetes issue 56903, DNS intermittent delays of 5 s. <https://github.com/kubernetes/kubernetes/issues/56903>
- `resolv.conf(5)`. <https://man7.org/linux/man-pages/man5/resolv.conf.5.html>
- musl libc, functional differences from glibc (resolver). <https://wiki.musl-libc.org/functional-differences-from-glibc.html>
- AWS, ALB attributes (idle timeout; keep-alive guidance). <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html>
- AWS, NAT gateway basics and troubleshooting (connection limits, idle timeout). <https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateway-troubleshooting.html>
- AWS Load Balancer Controller, Pod readiness gate. <https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/deploy/pod_readiness_gate/>
- RFC 9110, HTTP Semantics (idempotent methods and retries). <https://www.rfc-editor.org/rfc/rfc9110>
- RFC 1191, Path MTU Discovery. <https://www.rfc-editor.org/rfc/rfc1191>
- Linux kernel conntrack sysctls. <https://docs.kernel.org/networking/nf_conntrack-sysctl.html>
- kube-proxy command-line reference (conntrack flags). <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-proxy/>
