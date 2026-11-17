# A15 Load balancing, proxies, CDNs and anycast

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A11](11-tcp.md), [A14](14-http.md). [B3](../02-life-of-a-request/03-edge-and-load-balancer.md)
follows one request through a real edge; this chapter measures the mechanisms behind it.

**Progress**

- [ ] I can choose a balancing algorithm for a workload and say why
- [ ] I can explain how a balancer notices a dead backend, and what fails in the meantime
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check without looking

## Why this exists

A load balancer decides, for every connection or request, which of many backends gets it, and notices
when one dies. Getting those two decisions wrong produces most capacity and availability incidents
that are not bugs in the application: one slow pod dragging the p99 of the whole service, errors for
the seconds between a crash and its detection, retries that turn a small failure into an outage,
caches that empty when one node is replaced, and logs full of the balancer's address instead of the
client's. The same ideas repeat at every scale, from kube-proxy choosing a pod to anycast choosing a
data centre.

## Mental model

Two kinds of balancer, by how much of the traffic they understand:

- **Layer 4** sees TCP or UDP flows. It picks a backend when a connection starts and then forwards
  bytes, either rewriting addresses (NAT) or proxying the stream. It cannot see requests inside the
  connection.
- **Layer 7** terminates the client's connection, parses HTTP, and opens its own connections to
  backends. It decides per request, can retry, route by path or header, and add headers, at the cost of
  more CPU and of being in the middle of every request.

A layer-7 proxy (and any proxying layer-4 balancer) means two TCP connections, so the backend sees the
balancer as its client. Everything about the real client (address, TLS details) has to be passed on
deliberately.

The lab, where every number below comes from:

```text
  client 10.7.0.1 ──── lb 10.7.0.2 | 10.7.1.1 ──bridge── b1 10.7.1.11
                       HAProxy 3.0.11 (one port per experiment)    b2 10.7.1.12
                       nginx 1.26.3 (:90, :91)                      b3 10.7.1.13
  backends: lb_backend.py (reports the TCP peer and X-Forwarded-For it saw); load: loadgen.py
```

## How it actually works

### Choosing a backend: algorithms, measured with one slow server

Backend b3 adds 300 ms to every request; b1 and b2 answer in about a millisecond. 600 requests, 20 at a
time, a new connection each (real output):

```text
  roundrobin   per backend: b1=200 b2=200 b3=200  errors: none  p50=0.003s p95=0.306s p99=0.343s  total 3.15s
  leastconn    per backend: b1=298 b2=295 b3=7  errors: none  p50=0.004s p95=0.023s p99=0.304s  total 1.22s
  random-2     per backend: b1=266 b2=253 b3=81  errors: none  p50=0.002s p95=0.302s p99=0.306s  total 2.00s
```

- **Round robin** gives each server its turn regardless of how it is doing, so a third of all
  requests waited 300 ms: the p95 *is* the slow server. Fine when servers and requests are uniform.
- **Least connections** sends each request to the server with the fewest in flight. A slow server
  accumulates open requests, so it stops being chosen: b3 got 7 of 600. This adapts to slowness
  without measuring latency, which is why it (or "least outstanding requests") is the better default
  for request-response traffic with uneven cost.
- **Random with two choices** ("power of two choices") picks two servers at random and sends to the
  less loaded one. It got most of the benefit (81 to b3 instead of 200) with no global view, which
  matters when many balancer instances each see only their own traffic: if they all ran "least
  connections" on stale data, they would all pick the same idle server at once. Envoy's
  `LEAST_REQUEST` works this way by default.
- **Weights** scale any of these for servers of different size; **slow start** ramps a new server's
  weight up so it is not flooded while its caches are cold.

### Noticing a dead backend: active health checks

HAProxy checked `GET /health` every second and needed 2 failures to mark a server down
(`check inter 1s fall 2 rise 2`). A probe sent a request every 50 ms while b2 was killed:

```text
  b2 killed; HAProxy marked it DOWN after 1.3 s
  after DOWN 200: 94
  before 200: 24
  kill->DOWN 000: 1
  kill->DOWN 200: 1
  b2 restarted; back UP after 1.8 s (rise 2)
```

Detection takes between `(fall − 1) × inter` and `fall × inter` plus the check timeout, depending on
where in the cycle the failure lands. In that window the balancer still sends traffic to the dead
server; here one request failed (curl got no response at all), the others were sent to live servers by
the rotation. The trade-off is direct: faster checks detect sooner but cost backend load and flap on a
single slow response. `rise` stops a recovering server from receiving full traffic after one lucky
check.

Health checks test what they test: a `/health` endpoint that returns 200 while the database is
unreachable keeps a broken server in rotation, and one that checks every dependency takes the whole
fleet out when a shared dependency blips. Check the server's own ability to serve; let dependency
failures show up as errors that the caller handles.

### Noticing a dead backend from real traffic: passive checks and retries

nginx has no active checks in its open-source version; it marks a server unavailable after real
requests fail (`max_fails`, default 1, for `fail_timeout`, default 10 s) and can retry a failed request
on the next server (`proxy_next_upstream`, default `error timeout`). Backend b2 read each request and
closed the connection without answering:

```text
  a) default upstream (max_fails=1, fail_timeout=10s), 10 GETs:
     status codes: 200 200 200 200 200 200 200 200 200 200
     requests that reached b2: 1
  b) passive marking off (max_fails=0), 10 GETs then 10 POSTs:
     GET x10: 200 200 200 200 200 200 200 200 200 200
     POST x10: 200 502 200 502 200 502 200 502 200 502
     requests that reached b2: 10
     nginx error log: 11 upstream prematurely closed connection while reading response header
```

Three behaviours in one table:

1. **Passive marking.** With defaults, the first failure took b2 out for 10 seconds; only one request
   ever reached it, and that one was retried on b1, so the client saw no error.
2. **Retries of idempotent requests.** With marking off, every GET that hit b2 was retried on b1:
   ten 200s.
3. **No retry for non-idempotent requests once sent.** nginx does not pass a `POST` to another server
   after it has sent it to one, because the first server may have acted on it (charged the card). So
   every POST that hit b2 became a 502 (`proxy_next_upstream non_idempotent` would override it, at
   the risk of doing the work twice). This is correct behaviour, and it is why "add retries at the
   load balancer" does not fix errors for writes: the client must retry with an idempotency key.

**Retries multiply load.** If each of three layers retries three times, one user request can become 27
backend requests exactly when the backends are already failing. Retry at one layer, with a budget (a
cap on retries as a share of requests, as Envoy and gRPC support) and exponential back-off with jitter.

### Taking a server out gracefully: draining

```text
  s1 status: DRAIN
  12 new requests while s1 drains:  6 b2  6 b3
```

Through HAProxy's runtime API (`set server be_rr/s1 state drain`), s1 stopped receiving new requests
while keeping the ones in progress. Every deployment needs this step: stop sending new work, let
in-flight work finish, then stop the process. In Kubernetes the same idea is the endpoint being marked
terminating plus the pod's `preStop` delay, with the race between the two described in
[B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race).
Cloud balancers call it deregistration delay or connection draining.

### Hashing: keeping a key on the same server

Some workloads want the same key (user, session, URL) to land on the same server every time: caches,
in-memory sessions, sharded state. Hashing does that, and the question is what happens when the set of
servers changes. HAProxy balanced 300 URLs by hash, then one of three servers was removed:

```text
  cons         keys on b3 before:  93   other keys that moved anyway:   0 of 207
  map          keys on b3 before:  99   other keys that moved anyway: 101 of 201
```

- **Map-based** (`hash mod number of servers`): removing one server changes the divisor, so half of
  the keys that lived on the *surviving* servers moved as well. For a cache tier that means a sudden
  miss storm on the origin.
- **Consistent hashing** places servers and keys on a ring; a key belongs to the next server on the
  ring. Removing a server moves only its own keys (here 0 of the other 207 moved). Variants:
  ring hashes with many virtual nodes per server (nginx `hash $key consistent`, HAProxy
  `hash-type consistent`), Maglev (Envoy, Google), rendezvous hashing.

Two costs: hashing ignores load, so one hot key overloads one server (consistent hashing *with bounded
loads* caps any server's share); and "sticky" routing makes servers stateful, which makes draining
and scaling harder. Prefer shared state (Redis, the database) unless the locality is the point.

### Layer 4 or layer 7: what one kept-alive connection does

A client sent 60 requests over a single kept-alive connection:

```text
  layer 4 (mode tcp):   per backend: b1=60  errors: none  p50=0.044s p95=0.048s p99=0.048s  total 2.61s
  layer 7 (mode http):  per backend: b1=20 b2=20 b3=20  errors: none  p50=0.001s p95=0.045s p99=0.049s  total 0.88s
```

The layer-4 balancer chose b1 when the connection opened, and all 60 requests followed it. The layer-7
balancer balanced each request. This is the mechanism behind gRPC and HTTP/2 imbalance behind a
Kubernetes Service ([A14](14-http.md#how-it-breaks-and-how-to-debug-it)).

An aside on the 44 ms: it is not a cost of layer 4. The toy backend writes response headers and body
in two writes, and over one kept-alive connection the second write waited for the client's delayed
ACK (Nagle's algorithm, [A11](11-tcp.md)). Rerun against the backend with `TCP_NODELAY` set, the same
60 requests took 0.01 s. Through the layer-7 proxy the median was 1 ms, but the p95 of 45 ms shows
some requests still waited; the lab did not trace which.

### Who is the client? X-Forwarded-For and the PROXY protocol

```text
  b1  peer=10.7.1.1  x-forwarded-for=10.7.0.1
```

Through a proxy the backend's TCP peer is the proxy (10.7.1.1). The client's address survives only if
the proxy passes it:

- **`X-Forwarded-For`** (or the standard `Forwarded`, RFC 7239), added by layer-7 proxies. Each proxy
  *appends* the address it received from, so the header is a list, and the leftmost entries can be
  forged by the client. Trust only entries added by your own proxies: take the address that your
  outermost trusted proxy appended, counting from the right. Rate limiters and audit logs that use the
  leftmost value can be fooled with one header.
- **The PROXY protocol**, for layer-4 proxies that cannot add headers: the proxy sends one line (v1,
  text) or a binary block (v2) before the client's bytes. Real output from the lab:

```text
  backend received first line: PROXY TCP4 10.7.0.1 10.7.0.2 37628 87
```

  Source address, destination address, source port, destination port. Both sides must agree to use it:
  a backend not expecting it sees garbage before the request, and a backend that accepts it from
  anyone lets clients forge their address.
- **Not proxying at all**: some layer-4 balancers forward packets without terminating TCP and keep the
  client's address (AWS NLB with client IP preservation, kube-proxy for local traffic, Direct Server
  Return designs where the backend replies straight to the client).

### CDNs: a cache and a proxy close to users

A content delivery network is a fleet of reverse proxies in many locations. For a request it terminates
TLS near the user (so the TCP and TLS round trips are short), serves the response from its cache if it
can, and otherwise fetches from your origin over a warm, long-lived connection. What controls caching:

- `Cache-Control` from the origin: `max-age` for everyone, `s-maxage` for shared caches only,
  `private` or `no-store` to forbid caching. `stale-while-revalidate` and `stale-if-error` let the CDN
  serve old content while it refreshes, or while the origin is down.
- The **cache key**: by default host, path and query; `Vary` adds request headers to it. A `Vary` on a
  header with many values (`User-Agent`, a cookie) splits the cache until it is useless.
- **Purge** for changes that cannot wait for expiry, and versioned file names for static assets so they
  can be cached for a year.
- An **origin shield**, one CDN tier in front of the origin, so a cache miss in 200 locations becomes
  one request to the origin, not 200.

The classic incident: something personal (a session cookie, an account page) is cached and served to
other users because a response lacked `private`. The other classic: a purge or expiry of a hot object
sends every location to the origin at once.

### Anycast and global load balancing

**Anycast** announces the same IP prefix through BGP from many locations; each network routes packets
to the "closest" location by its BGP path selection, which approximates but does not equal lowest
latency. CDNs, public DNS resolvers and DDoS protection use it: traffic spreads automatically, and an
attack is absorbed by many sites. Failover is withdrawing the route from a site. It works for TCP
because routes rarely change during a connection; when they do, the connection lands at another site
that has no state for it and is reset, which is why anycast suits short connections and UDP best.

**DNS-based global balancing (GSLB)** answers with a different address per user region or per
health. Its limits come from DNS ([A12](12-udp-dns.md)): the decision is made per *resolver*, not per
user (a user of a distant public resolver is sent to the wrong region unless the resolver sends EDNS
Client Subnet), and failover waits for TTLs and for clients that ignore them.

## Hands-on

```bash
bash labs/03-networking-fundamentals/run-a15.sh     # builds handbook-lb-lab:1 once (Debian, HAProxy, nginx)
```

Commands to know:

```bash
echo "show stat" | socat stdio unix-connect:/run/haproxy/admin.sock | cut -d, -f1,2,18     # HAProxy status per server
echo "set server be_app/s1 state drain" | socat stdio unix-connect:/run/haproxy/admin.sock  # drain one server
curl -s -D - -o /dev/null https://H/ | grep -iE 'x-cache|age|cache-control'                 # is the CDN caching it?
for i in $(seq 1 20); do curl -s https://H/whoami; done | sort | uniq -c                     # how requests spread
ss -tni dst <backend>                                                                       # connections per backend
```

(The socket path depends on your `stats socket` line; the lab uses `/tmp/haproxy.sock`.)

Break-it exercises (predict first; details on the [lab page](../labs/networking-fundamentals.md)):

1. Change `inter 1s fall 2` to `inter 5s fall 3` and repeat section 3. How long is the failure window,
   and how many requests fail?
2. Add `retries 3` and `option redispatch` to HAProxy's defaults and repeat section 3.
3. Run section 2 with 2 concurrent requests instead of 20. Does least connections still help?
4. Send the PROXY-protocol port's traffic to a backend that does not expect it. What does it see?

## How it breaks and how to debug it

Debug in this order: **which hop** answered (balancer logs with upstream address and timing), **how
traffic is spread** (requests and connections per backend), **what the balancer believes** about each
backend (health state), **what the backend believes** about the client (peer address, headers).

| Symptom | Mechanism | Evidence | Fix | Prevention |
|---|---|---|---|---|
| p95/p99 high, one backend slow | Round robin keeps feeding the slow one | Per-backend latency; equal request counts | Least connections / least requests, outlier ejection | Per-backend latency alerts |
| Errors for seconds after a crash | Health-check detection window | Errors to one backend until it is marked down | Faster checks, passive ejection, retries for idempotent requests | Size `inter × fall` to the error budget |
| Whole fleet marked down at once | Health check depends on a shared dependency | All backends fail checks together | Check only local readiness | Review what `/health` tests |
| 502s on writes only | Balancer will not retry non-idempotent requests | 502s are `POST`s to one backend | Fix the backend; client retries with idempotency keys | Idempotency keys for writes |
| Outage made worse by retries | Retries at several layers multiply load | Backend request rate above client rate | Retry at one layer with a budget and jitter | Retry budgets |
| New pods get no traffic | Long-lived connections pinned at layer 4 | Connection counts per pod | Layer-7 balancing or maximum connection age | Per-pod request metrics |
| Cache hit ratio collapses after scaling a cache tier | Map-based hashing reshuffled keys | Miss rate spike when membership changes | Consistent hashing | Use consistent hashing for caches |
| One server hot with hashing | Hot key | One key dominates its server's traffic | Bounded-load hashing, split the key | Monitor top keys |
| Logs and rate limits see the balancer's IP | Proxy terminated TCP | Backend peer is the balancer | `X-Forwarded-For` or PROXY protocol, configured to trust only your proxies | Test with a forged header |
| Garbage at the start of requests, or 400s | PROXY protocol mismatch | Backend logs `PROXY TCP4 ...` as a request line | Enable it on both sides or neither | Configure it as one change |
| Users get another user's page | CDN cached a personal response | Response lacked `private` / `no-store` | Fix headers, purge | Default to `private` for authenticated pages |
| Users in one region sent far away | DNS GSLB decides by resolver location | Users on public resolvers | EDNS Client Subnet, anycast | Measure from real users |

## Trade-offs and alternatives

- **Layer 4 or layer 7.** Layer 4: cheaper, protocol-agnostic, TLS passthrough possible, but no
  per-request decisions. Layer 7: per-request balancing, retries, routing, observability, but it
  terminates TLS and adds a hop. Default: layer 4 at the outer edge for scale and DDoS absorption, layer
  7 (ingress, gateway or mesh) where HTTP is understood.
- **Algorithm.** Default: least outstanding requests (or two random choices across many balancers);
  round robin only for uniform work; consistent hashing only when locality is the point.
- **Active or passive health checks.** Active checks find dead servers with no traffic and can test
  readiness; passive checks see real failures but only after users hit them. Default: both.
- **Client-side or proxy balancing.** Client libraries (gRPC, service mesh sidecars) remove a hop and
  balance per request, but every client must be configured and updated. Default: a proxy layer unless
  latency or scale demands otherwise.
- **Anycast or DNS for global traffic.** Anycast: fast failover, per-packet path choice, needs BGP and
  your own network or a provider. DNS: works anywhere, but decides per resolver and fails over at TTL
  speed. Most large platforms use anycast at the edge and DNS behind it.

## Production concerns

- **Capacity of the balancer itself**: connections, new connections per second, TLS handshakes per
  second, bandwidth. A layer-7 tier is a service with its own scaling and failure modes.
- **Timeouts and idle timeouts** lined up hop by hop ([A14](14-http.md#idle-connections-and-the-stale-connection-race)).
- **Draining in every deployment path**, including node replacement and autoscaler scale-in.
- **Per-backend metrics**: requests, errors, latency and health state for each backend, not only totals.
- **Security**: trust boundaries for `X-Forwarded-For` and the PROXY protocol; never pass client
  certificates' details in headers a client can also send.

## Common misconceptions

- **"Round robin spreads load evenly."** It spreads *requests* evenly; load depends on request cost
  and server speed.
- **"Health checks prevent errors."** They limit errors to the detection window.
- **"The load balancer will retry failed requests."** Not non-idempotent ones that were already sent,
  and you would not want it to.
- **"Sticky sessions are free."** They make servers stateful and draining slow.
- **"X-Forwarded-For is the client's IP."** Its leftmost value is whatever the client wrote.
- **"Anycast sends you to the nearest site."** To the site BGP prefers, which is usually but not always
  the nearest.

## Interview section

### Say it out loud (about 60 seconds)

> A load balancer chooses a backend and detects failures. Layer 4 chooses per connection and forwards
> bytes; layer 7 terminates the connection and chooses per request, so it can retry and route, at more
> cost. For uneven request cost, least connections or two random choices beat round robin: in a lab
> with one server 300 ms slow, round robin sent it a third of the requests and the p95 was 300 ms;
> least connections sent it 7 of 600. Health checks limit failures to a detection window of about
> interval times fall count; passive checks and retries cover the window, but only idempotent requests
> can be retried. Consistent hashing keeps keys in place when servers change; map-based hashing moved
> half the other keys. Through a proxy the client address must be passed on, with X-Forwarded-For or
> the PROXY protocol, and trusted only from your own proxies. CDNs are caching proxies near users;
> anycast routes users to sites by BGP.

### Fundamental

**Q1. Round robin or least connections: when does it matter?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** understanding why algorithms differ, not their names.

**Strong answer.** When requests vary in cost or servers vary in speed. Round robin ignores both, so
a slow server keeps getting its share and the slow requests set the tail latency. Least connections
uses in-flight requests as a free signal: a slow server accumulates them and stops being chosen. In a
lab with one server 300 ms slow, round robin sent it 200 of 600 requests and p95 was 0.31 s; least
connections sent it 7 and p95 was 0.02 s. With many independent balancers, two random choices gets most
of the benefit without them all piling onto the same idle server.

**Follow-ups.** *When is round robin fine?* Uniform, short requests on identical servers. *What about
new servers?* Slow start, so a cold server is not flooded.

**Weak answer:** "Least connections is better because it is smarter."

</details>

**Q2. A backend crashes. What do users see, and for how long?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** health-check mechanics and the failure window.

**Strong answer.** Until the balancer notices, it keeps sending that backend its share: with active
checks every `inter` seconds and `fall` failures needed, detection takes up to about `inter × fall`
plus the check timeout. In a lab with 1 s and 2, HAProxy marked the server down after 1.3 s and one
request failed. Requests in flight on the crashed server fail outright. Passive detection and retries
shrink the impact: nginx marked a failing server out after one failure and retried GETs on another
server, so clients saw no errors, but POSTs that reached it returned 502.

**Follow-ups.** *Why not check every 100 ms?* Load on backends and flapping on one slow response.
*What should `/health` check?* The server's own ability to serve, not shared dependencies.

**Weak answer:** "The load balancer removes it immediately."

</details>

### Senior

**Q3. Your rate limiter and audit logs show the load balancer's IP for every request. How do you fix it
safely?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** client identity through proxies, and its security trap.

**Strong answer.** The balancer terminates TCP, so the backend's peer is the balancer. At layer 7, the
balancer adds `X-Forwarded-For`; at layer 4, the PROXY protocol prepends a line with the client address
(in a lab the backend received `PROXY TCP4 10.7.0.1 10.7.0.2 37628 87`). The safe part: the header is a
list and clients can send their own, so the application must only trust entries appended by proxies it
controls, counting from the right, and only accept the PROXY protocol from the balancer's addresses.
Otherwise anyone can bypass the rate limiter with one forged header.

**Follow-ups.** *What if there are two proxy layers?* Take the address added by the outermost trusted
one, the second from the right. *Alternatives?* Balancers that preserve the source IP (NLB), at the cost
of backends seeing clients directly.

**Weak answer:** "Read the first IP in X-Forwarded-For."

</details>

**Q4. You add a node to a cache cluster and the database load spikes. Why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** hashing and its consequences.

**Strong answer.** The clients probably map keys to cache nodes with `hash mod N`. Changing N moves
most keys to a different node, so most lookups miss at once and fall through to the database. In a
lab, removing one of three servers with map-based hashing moved 101 of the 201 keys that were on the
surviving servers; consistent hashing moved none of them, only the removed server's keys. The fix is
consistent hashing (ring with virtual nodes, or Maglev or rendezvous hashing), plus warming new nodes
or changing membership gradually, and protecting the database with request coalescing.

**Follow-ups.** *What does consistent hashing not fix?* Hot keys; bounded-load variants cap a server's
share. *Removing a node?* Its keys still miss; only its own.

**Weak answer:** "The new node was slow to start."

</details>

### Staff

**Q5. Design global traffic management for a service in three regions.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** layered design, failure modes, trade-offs.

**Strong answer.** Users reach an anycast edge (a CDN or global load balancer) that terminates TLS
close to them and absorbs attacks; it routes to the nearest healthy region over a private backbone and
fails over by health, in seconds rather than at DNS TTL speed. If anycast is not available, DNS-based
balancing with short TTLs and health checks, accepting that it decides per resolver and that some
clients cache longer. Inside each region a layer-4 tier for scale, then layer-7 gateways that balance
per request with least outstanding requests, retries with a budget at one layer only, outlier ejection,
and draining in every deploy. I would design for one region's loss: the others need the headroom, and
failover must not shift all traffic in one step, or the surviving regions fall over from cold caches
and connection storms. State is the hard part: which data can be served from any region, and how writes
are routed. And I would test failover regularly, because untested failover usually fails.

**Follow-ups.** *Why not active-active everywhere?* Write conflicts and data residency. *What breaks
during failover?* Caches, connection pools and autoscalers that lag the traffic shift.

**Weak answer:** "Route 53 latency routing."

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Slow backend (300 ms), 600 requests | round robin: b3 got 200, p95 0.31 s; least connections: 7, p95 0.02 s; random(2): 81 |
| Health check `inter 1s fall 2 rise 2` | down after 1.3 s (one request failed), up after 1.8 s |
| nginx passive defaults | `max_fails=1`, `fail_timeout=10s`; retries `error timeout`; no retry of a sent `POST` |
| Hashing, remove 1 of 3 | consistent: 0 of 207 other keys moved; map-based: 101 of 201 |
| One kept-alive connection | layer 4: all 60 requests to one backend; layer 7: 20/20/20 |
| Client address | `X-Forwarded-For` (trust from the right), PROXY v1 `PROXY TCP4 src dst sport dport` |
| CDN caching | `Cache-Control` (`s-maxage`, `private`, `stale-while-revalidate`), cache key and `Vary`, origin shield |
| Anycast | same prefix from many sites via BGP; failover by withdrawal; best for short flows |

```text
echo "show stat" | socat stdio unix-connect:SOCK | cut -d, -f1,2,18     echo "set server BE/S state drain" | socat ...
```

## Self-check

<details markdown="1"><summary>1. Why did least connections send the slow server only 7 requests?</summary>

A slow server holds each request longer, so it always had more in flight than the others and was
rarely the least loaded.

</details>

<details markdown="1"><summary>2. Why did nginx return 502 for POSTs but not for GETs to the same broken server?</summary>

It retries a request on another server only if it is safe: a POST already sent may have been acted on,
so nginx does not resend it.

</details>

<details markdown="1"><summary>3. Why did map-based hashing move keys that were not on the removed server?</summary>

The server is chosen as hash mod N; when N changes, the result changes for most keys.

</details>

<details markdown="1"><summary>4. Why did the layer-4 balancer send all 60 requests to one server?</summary>

It chooses per connection, and all 60 requests used one kept-alive connection.

</details>

<details markdown="1"><summary>5. Which X-Forwarded-For entry can you trust?</summary>

Only the ones appended by your own proxies: count from the right, past your trusted hops.

</details>

<details markdown="1"><summary>6. Why is anycast less suited to long-lived TCP connections?</summary>

If routing changes during the connection, packets reach another site that has no state for it, and
the connection is reset.

</details>

## Sources

- HAProxy 3.0 configuration manual: `balance`, `hash-type`, `check`, `inter`, `fall`, `rise`, `send-proxy`. <https://docs.haproxy.org/3.0/configuration.html>
- HAProxy management guide: runtime API (`show stat`, `set server`). <https://docs.haproxy.org/3.0/management.html>
- HAProxy, PROXY protocol specification. <https://www.haproxy.org/download/3.0/doc/proxy-protocol.txt>
- nginx `ngx_http_upstream_module` (`max_fails`, `fail_timeout`, `hash ... consistent`) and `proxy_next_upstream`. <https://nginx.org/en/docs/http/ngx_http_upstream_module.html>
- Envoy load balancers (least request, ring hash, Maglev). <https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/upstream/load_balancing/load_balancers>
- Mitzenmacher, The Power of Two Choices in Randomized Load Balancing (2001).
- Karger et al., Consistent Hashing and Random Trees (1997); Mirrokni et al., Consistent Hashing with Bounded Loads (2016).
- RFC 7239, Forwarded HTTP Extension. <https://www.rfc-editor.org/rfc/rfc7239>
- RFC 9111, HTTP Caching; RFC 5861, stale-while-revalidate and stale-if-error. <https://www.rfc-editor.org/rfc/rfc9111>
- RFC 7871, EDNS Client Subnet. <https://www.rfc-editor.org/rfc/rfc7871>
