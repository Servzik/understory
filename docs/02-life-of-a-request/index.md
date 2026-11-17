# Part B: The Life of a Request

**Reading time:** 12 minutes for this page, about 2.5 hours for the whole part · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** none. Parts A10 to A14 go deeper on each protocol.

**Progress**

- [ ] I can draw the whole path from memory, naming what terminates TCP and TLS at each hop
- [ ] I can say where the client IP is lost and how it is recovered
- [ ] I did the lab and at least three "break it" exercises
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check on the [interview page](09-interview.md) without looking

## Why this exists

"What happens when you type a URL and press Enter?" is the most common opening question in
infrastructure interviews because it has no bottom. A junior answer is five steps. A staff answer can
run for an hour and never leave the truth. The interviewer steers you into whichever layer the team
cares about and watches where your knowledge stops.

It is also the map for nearly every production incident involving latency or errors. A 502 is not a
cause; it is one hop telling you that the next hop misbehaved. If you know what each hop does, what
state it keeps and which timeout it enforces, you can localise a fault from the symptom alone.

## Mental model

Think of a parcel sent across a country. It is handed between depots. Each depot reads the label,
decides the next depot, and sometimes puts the parcel inside a new box with a new label. Some depots
open the box, inspect the contents and repack it. Each one keeps a logbook so that a reply can be sent
back the same way.

The analogy holds for three ideas that matter:

- **Relabelling is NAT.** Several hops rewrite the destination or source address. Each one must keep
  a record (connection tracking) to undo the rewrite on the reply.
- **Opening the box is termination.** A hop that terminates TCP or TLS ends the client's connection
  and starts its own to the next hop. The two connections have separate timeouts, separate
  congestion state and separate failure modes.
- **The logbook is state.** State is what breaks. A hop with no state cannot run out of it.

Where the analogy breaks: a request is not one parcel. It is a stream of packets on a connection that
several hops may reuse for other requests, and the hops in the middle time out independently. Most
of the interesting failures come from two neighbours disagreeing about whether a connection is still
alive.

## The path on one page

The reference path used throughout this part: a browser calls `https://shop.example.com/cart`, served
by an application in a Kubernetes pod behind a CDN and a cloud load balancer.

```mermaid
sequenceDiagram
    autonumber
    participant B as Browser
    participant R as Recursive DNS
    participant E as Edge (CDN/WAF)
    participant L as Cloud LB
    participant G as Gateway proxy pod
    participant K as Node kernel (Service NAT)
    participant P as App pod

    B->>B: Parse URL, HSTS, cache, service worker, connection pool
    B->>R: DNS query (A, AAAA, HTTPS)
    R-->>B: Edge IP (anycast or geo-chosen), TTL
    B->>E: TCP handshake, TLS handshake (SNI, ALPN)
    B->>E: HTTP request
    E->>E: WAF rules, cache lookup (miss)
    E->>L: New or pooled TCP+TLS connection to origin
    L->>G: Forward to a healthy target (node port or pod IP)
    G->>G: Terminate TLS, match host and path to a route
    G->>K: Connect to backend pod IP (or ClusterIP)
    K->>P: DNAT if ClusterIP, route to pod veth, policy check
    P->>P: accept(), read request, run handler
    P-->>G: Response
    G-->>L: Response
    L-->>E: Response
    E-->>B: Response (and maybe store in cache)
```

Read it as four separate TCP connections in the common case: browser to edge, edge to load balancer,
load balancer to gateway (if the load balancer works at layer 7; a layer-4 balancer passes the edge's
connection through), and gateway to pod. Each arrow that crosses a participant boundary is a place
where a timeout, a connection pool and a retry policy live.

## Per-hop table

This is the table to be able to reproduce. "Terminates" tells you whose connection ends here.

| # | Hop | What it does | Terminates | State it holds | Classic failure | Inspect with |
|---|---|---|---|---|---|---|
| 1 | Browser | Parses URL, applies HSTS, checks caches, picks a pooled connection | n/a | HSTS list, HTTP cache, DNS cache, connection pool, TLS session tickets | Stale cache, stale pooled connection | DevTools Network tab, `chrome://net-internals` |
| 2 | OS resolver | `/etc/hosts`, then stub resolver to the configured recursive | n/a | Small cache (systemd-resolved, nscd) | Wrong search path, slow fallback between resolvers | `getent hosts`, `resolvectl query`, `cat /etc/resolv.conf` |
| 3 | Recursive resolver | Walks root, TLD, authoritative; caches by TTL | n/a | Answer cache, negative cache | Serves stale answer until TTL expires | `dig +trace`, `dig @1.1.1.1` |
| 4 | Authoritative DNS | Returns records; may pick by geography, latency or health | n/a | Zone data, health state | Health check lag, wrong geo answer | `dig @ns-host name +norecurse` |
| 5 | Client TCP stack | Three-way handshake, congestion control | n/a | Socket, cwnd, RTT estimate | SYN retransmits (1 s, 2 s, 4 s...) | `ss -ti`, `curl -w '%{time_connect}'` |
| 6 | Edge: anycast, DDoS, WAF, CDN | Absorbs floods, filters, serves from cache, forwards misses | TCP, TLS, HTTP | Cache, WAF counters, origin connection pool | Cache key mistakes, origin timeouts | Response headers (`age`, `cache-status`, `via`) |
| 7 | Cloud load balancer | Picks a healthy target; L4 forwards packets, L7 proxies requests | L7: TCP, TLS, HTTP. L4: nothing (or TLS on a TLS listener) | Flow table, target health, connection pool (L7) | Idle-timeout mismatch, slow deregistration | LB access logs, target health, metrics |
| 8 | Node entry | NodePort or direct pod IP, depending on target type | nothing | conntrack entry | Extra hop and SNAT with `Cluster` policy | `conntrack -L`, `iptables-save`, `nft list ruleset` |
| 9 | Gateway or ingress proxy | Terminates TLS, routes by host and path, pools upstream connections | TCP, TLS, HTTP | Route table, upstream pools, endpoint list | Sends to a pod that is shutting down | Proxy access log, admin endpoint |
| 10 | Service layer | ClusterIP to pod IP translation | nothing | NAT rules, conntrack | Stale conntrack, table full | `kubectl get endpointslices`, `conntrack -S` |
| 11 | Pod network | Routes or encapsulates the packet to the right node and veth | nothing | Routes, ARP/FDB, tunnel endpoints | MTU black hole, policy drop | `ip route`, `ip -d link`, `tcpdump` |
| 12 | NetworkPolicy and mesh | Allows or drops; a mesh proxy terminates and re-originates with mTLS | Mesh: TCP, TLS | Policy maps, identities, certificates | Silent drop, added latency | CNI tooling, proxy stats |
| 13 | Container | Listening socket, accept queue, application workers | TCP (and TLS if end to end) | Accept queue, worker pool | Queue overflow, not ready, slow start | `ss -ltn`, `nsenter -n`, app logs |

## A timing budget

Numbers to keep in your head for a first request with nothing cached. They are orders of magnitude,
not promises.

| Step | Round trips | Typical cost |
|---|---|---|
| DNS, cold | 1 to the recursive, which may do several upstream | 10 to 100 ms; under 1 ms when cached locally |
| TCP handshake | 1 | One RTT: about 1 ms in a zone, 20 to 40 ms to a nearby edge, 150 ms across an ocean |
| TLS 1.3 handshake | 1 | One RTT plus a few ms of CPU for the key exchange and signature |
| TLS 1.2 handshake | 2 | Two RTTs |
| HTTP request and first byte | 1 | One RTT plus server time |
| **First byte, TLS 1.3, HTTP/1.1 or HTTP/2** | **3 plus DNS** | Three RTTs plus server time |
| First byte, HTTP/3 (QUIC) | 2 plus DNS | Transport and TLS handshakes are combined |
| Resumed connection with 0-RTT | 1 to 2 | Request rides in the first flight, with replay risk |

A real measurement, taken from a laptop on a home connection (ran on 2026-11-17):

```console
$ curl -s -o /dev/null -w 'dns=%{time_namelookup}s tcp=%{time_connect}s tls=%{time_appconnect}s ttfb=%{time_starttransfer}s total=%{time_total}s\n' https://kubernetes.io/
dns=0.014831s tcp=0.045345s tls=0.111499s ttfb=0.155664s total=0.198267s
```

Each `curl` timer is cumulative from the start. Subtract neighbours to get the cost of a step: the
TCP handshake took about 30 ms (one RTT), TLS took about 66 ms, and the request to first byte took
about 44 ms. The first byte arrived after roughly three round trips plus DNS, as the table predicts.

## Three questions to ask at every hop

When you debug or when you answer in an interview, ask these of each hop in turn:

1. **Does it terminate the connection or pass packets through?** If it terminates, there are two
   connections and two sets of timeouts to compare.
2. **What state does it keep, and what happens when that state is full or stale?**
3. **What does it do to the addresses?** Any rewrite must be undone on the way back, and may hide the
   client's IP from everything behind it.

## Pages in this part

| Page | Covers |
|---|---|
| [B1 Client and DNS](01-client-and-dns.md) | Browser checks before the network, the resolution path, caching, geo routing, Happy Eyeballs |
| [B2 TCP, TLS and HTTP](02-tcp-tls-http.md) | Handshakes, SYN and accept queues, congestion control, TLS 1.2 and 1.3, HTTP/1.1, 2 and 3 |
| [B3 Edge and cloud load balancer](03-edge-and-load-balancer.md) | Anycast, CDN, WAF, DDoS, L4 vs L7, health checks, timeouts, client IP |
| [B4 Cluster entry and the Service layer](04-cluster-entry-and-services.md) | NodePort, Gateway API and ingress, ClusterIP, kube-proxy, conntrack, EndpointSlices |
| [B5 Pod network and the container](05-pod-network-and-container.md) | CNI, veth, overlays, MTU, NetworkPolicy, mesh, the listening socket, the return path |
| [B6 Failure and timing catalogue](06-failures-and-timing.md) | Ten failures interviewers love, each with mechanism, evidence and fix |
| [B7 AWS variant](07-aws-variant.md) | Route 53, CloudFront, ALB and NLB, AWS Load Balancer Controller, VPC CNI |
| [B8 Egress](08-egress.md) | A pod calls the internet: DNS, SNAT, NAT gateway, port exhaustion |
| [B9 Interview section](09-interview.md) | Say-it-out-loud scripts, questions by level, cheat sheet, self-check, sources |
| [Lab](../labs/life-of-a-request.md) | Trace one request hop by hop on a local cluster, then break it nine ways |
