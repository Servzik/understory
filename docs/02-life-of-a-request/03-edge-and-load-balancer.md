# B3 Edge and cloud load balancer

**Reading time:** 18 minutes · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B2 TCP, TLS and HTTP](02-tcp-tls-http.md)

## Why this exists

A single server in a single place has three problems: it is far from most users, it is one flood away
from being unreachable, and it is one failure away from being down. The edge solves the first two by
putting many small copies of the front door close to users. The load balancer solves the third by
spreading traffic across many backends and hiding the ones that are broken. Both do it by sitting in
the path and making decisions per packet or per request, which means both add their own timeouts,
their own health opinions and their own view of who the client is.

## The edge

"Edge" means the provider's points of presence (PoPs): hundreds of small sites around the world that
terminate the user's connection. Four functions usually live there. They are taken in the order a
packet meets them.

### Anycast: getting to the nearest PoP

The address the browser received is often an **anycast** address. The same IP prefix is announced with
BGP (the internet's routing protocol) from every PoP. Each network on the internet forwards packets
towards whichever announcement is closest in routing terms, so a user in Sydney and a user in Paris
send packets to the same IP and reach different buildings.

Why this works with TCP, which needs every packet of a connection to reach the same machine: routing
is stable over the life of a typical connection, and routers that have several equal paths pick one
by hashing the connection's addresses and ports, so one flow stays on one path.

Where it fails: if a route changes mid-connection, later packets arrive at a different PoP that has
never heard of the connection, and it answers with a reset. Providers reduce this by keeping
announcements stable and by having PoPs forward unknown flows to the PoP that owns them. It is rare,
and it is the honest answer to "what is the downside of anycast?".

Anycast also gives a property DNS cannot: failover with no cache to expire. When a PoP withdraws its
announcement, the network reroutes within seconds.

### DDoS absorption

Attacks split into two kinds, handled in different places.

| Kind | Example | Where it is stopped | How |
|---|---|---|---|
| Volumetric, layers 3 and 4 | UDP amplification, SYN flood | Network edge | Sheer capacity spread by anycast (an attack from everywhere is divided among all PoPs), filtering of protocols the service never uses, SYN cookies |
| Application, layer 7 | Floods of expensive but valid-looking HTTP requests | After TLS termination | Rate limits, bot detection, challenge pages, caching |

The second kind is the harder one, because each request looks legitimate and the cost is at your
origin, not on the wire.

### WAF

A web application firewall inspects decrypted HTTP requests against rules: signatures for injection
and traversal attacks (commonly the OWASP Core Rule Set), rate limits, IP reputation, and custom
rules. It must sit after TLS termination because it needs to read the request.

What matters operationally is false positives. A WAF switched straight to blocking will block real
customers, typically those posting unusual but valid content. The standard rollout is count-only
mode first, tune or exclude the rules that fire on legitimate traffic, then block. Decide in advance
what happens if the WAF itself is unavailable or times out: fail open (traffic passes uninspected)
or fail closed (traffic is refused). For most public sites availability wins and it fails open.

### CDN cache

For each request the CDN computes a **cache key**, by default the host, path and query string, and
looks for a stored response.

- **Hit:** the response is served from the PoP. The request never reaches your infrastructure.
- **Miss:** the PoP forwards the request to your origin over a connection from its pool, relays the
  response, and stores it if the headers allow.

Whether and how long a response is stored comes from the origin's `Cache-Control` header:
`max-age` (browsers and shared caches), `s-maxage` (shared caches only, overrides `max-age`),
`private` (browser only), `no-store` (nobody), and `stale-while-revalidate` (serve the old copy while
fetching a new one). The `Vary` header adds request headers to the cache key.

You can see the result in response headers. From a real request (ran on 2026-11-17):

```console
$ curl -sv -o /dev/null https://kubernetes.io/ 2>&1 | grep -iE '^< (age|cache|server|strict)'
< Age: 2827
< Cache-Control: public,max-age=0,must-revalidate
< Cache-Status: "Netlify Edge"; hit; ttl=31533173
< Server: Netlify
< Strict-Transport-Security: max-age=31536000
```

`Age: 2827` says the object has been in the cache for 47 minutes. `Cache-Status` (RFC 9211) says it
was a hit at the edge. `max-age=0,must-revalidate` is addressed to the browser: do not reuse this
without checking. The edge keeps its own much longer lifetime. Different rules for browser and edge
are normal and deliberate, because you can purge the edge but not a browser.

The two cache mistakes that cause incidents:

1. **Caching something personal.** If a response that depends on a cookie or `Authorization` header
   is stored under a key that ignores them, one user is served another user's page. Mark such
   responses `private` or `no-store`.
2. **A cache key that is too fine.** Including a tracking parameter or an unnormalised header in the
   key makes every request a miss, and the origin takes full load.

### Edge to origin

On a miss the edge opens (or reuses) its own TCP and TLS connection to your origin. This is a second
connection with its own handshake, congestion window and timeouts. Your origin sees the PoP's address
as the source, not the user's. And since the origin has a public address, anyone can bypass the edge
and its WAF unless you restrict the origin to the provider: mutual TLS with the provider's client
certificate, the provider's published IP ranges, or a secret header.

## The cloud load balancer

### Layer 4 and layer 7

"Layer 4" means the balancer makes decisions using only IP addresses and ports. "Layer 7" means it
reads the HTTP request.

| | Layer 4 (for example AWS NLB) | Layer 7 (for example AWS ALB) |
|---|---|---|
| Unit of balancing | Connection (flow) | Request |
| Terminates TCP | No: forwards packets | Yes: two connections |
| Terminates TLS | Only if given a TLS listener | Yes |
| Routes on | IP, port, protocol (and SNI for TLS) | Host, path, headers, method |
| Client IP at the backend | Can be preserved | Replaced; passed in `X-Forwarded-For` |
| HTTP/2 and gRPC streams | Whole connection goes to one backend | Each request balanced separately |
| Retries, redirects, WAF, auth | No | Yes |
| Typical scale | Millions of connections, very low added latency | Lower; adds a proxy hop |

**How a layer-4 balancer works inside.** For each new flow it hashes the five values that identify it
(protocol, source IP, source port, destination IP, destination port), picks a healthy target, and
records the choice in a flow table so that later packets of that flow go to the same target. It
rewrites addresses or encapsulates the packet and forwards it. It never holds a socket. That is why
it scales so well and why it cannot retry a request: it does not know what a request is.

**How a layer-7 balancer works inside.** It is a fleet of proxies. Each accepts the client's
connection, completes TLS, parses each HTTP request, chooses a target per request, and sends it over
a separate connection to the target, usually one kept open and reused. Two connections means two idle
timeouts, which is the source of the most famous failure in this part.

### Target types: where the balancer sends the packet

This choice changes the rest of the path.

| Target type | Balancer sends to | Path inside the cluster | Requires |
|---|---|---|---|
| **Instance** | A node's IP on a NodePort | Node, then Service NAT, then possibly another node, then pod | Nothing special |
| **IP** | The pod's IP directly | Straight to the pod | Pod IPs routable from the balancer: a VPC-native CNI |

Instance targets add a hop and a NAT, and the balancer's health check tests a node rather than a pod.
IP targets are shorter and health-check the pod itself, but now the balancer's list of pods and
Kubernetes' list of pods are two systems that must be kept in step. [B4](04-cluster-entry-and-services.md)
continues from here for both cases.

### Health checks

The balancer probes each target on a schedule and stops sending to targets that fail. Four numbers
define its behaviour: interval, timeout, unhealthy threshold and healthy threshold. Worst-case time
to stop sending traffic to a dead target is roughly interval times unhealthy threshold. With an ALB's
defaults (30 seconds, 2 failures) that is up to a minute. Tighten them deliberately; do not leave
defaults on a service with an availability target.

Two things candidates miss:

- **The balancer's health check and the pod's readiness probe are different mechanisms** run by
  different systems, on different schedules, possibly against different paths. A pod can be Ready in
  Kubernetes and not yet healthy at the balancer, or the reverse. Deploy races live in that gap.
- **If every target is unhealthy, many balancers send traffic to all of them anyway** ("fail open"),
  on the reasoning that a possibly broken backend is better than a certain error. A health check
  that depends on a shared dependency, such as the database, can therefore mark everything unhealthy
  at once and gain nothing.

### Cross-zone balancing

A balancer has nodes in each availability zone, and DNS returns one address per zone. With
cross-zone balancing **on**, each balancer node spreads requests over targets in all zones. With it
**off**, each node sends only to targets in its own zone. Off is cheaper (no cross-zone data
transfer) and keeps a zone's failure contained, but if zone A has two targets and zone B has eight,
the two in A each receive four times the load of those in B, because DNS splits clients evenly
between zones. On AWS the default is on for ALB and off for NLB.

### Idle timeout

Every hop that tracks connections drops ones that have been silent too long, to reclaim memory. The
important ones:

| Hop | Default | Notes |
|---|---|---|
| AWS ALB | 60 s | Configurable 1 to 4000 s |
| AWS NLB, TCP | 350 s | Configurable 60 to 6000 s on TCP listeners; sends RST after timeout |
| AWS NAT gateway | 350 s | Fixed; sends RST if the connection is used afterwards |
| Linux conntrack, established TCP | 5 days (kube-proxy sets 24 h) | |
| Typical application server keep-alive | 5 to 75 s | NGINX `keepalive_timeout` 75 s, Node.js 5 s |

**The rule: the side that receives requests must keep idle connections open longer than the side
that sends them.** If the receiver closes first, the sender may pick that connection for a new
request at the same instant. The mechanism and fix are in
[B6](06-failures-and-timing.md#1-mismatched-idle-timeouts).

### Connection draining

When a target is removed (scale-in, deploy, failed health check), a well-behaved balancer stops
giving it new requests but lets requests already in flight finish, for up to a configured
**deregistration delay** (300 seconds by default on AWS). Too short and long requests are cut off.
Too long and deploys and scale-in crawl, because old instances cannot be removed until it elapses.
Set it just above your longest normal request.

### Preserving the client IP

Every terminating or address-rewriting hop hides the real client from the next one. Three ways to get
it back:

| Method | Works at | How | Catch |
|---|---|---|---|
| `X-Forwarded-For` header | Layer 7 | Each proxy appends the address it received the request from | The client can send its own `X-Forwarded-For`. Only entries appended by proxies you control are trustworthy: count from the right by the number of trusted proxies. Taking the leftmost value is a spoofing bug. |
| **PROXY protocol** | Layer 4 | The balancer prepends a small header to the TCP stream stating the original source and destination | Both ends must be configured for it. If only one is, the backend sees garbage where it expected TLS or HTTP, and every connection fails, health checks included. |
| Do not rewrite at all | Layer 4 | The balancer keeps the client's source address on the packet | The backend replies to the client's address, so the return path must go back through the balancer, and security rules must allow client addresses. |

`X-Forwarded-Proto` and `X-Forwarded-Host` do the same job for the original scheme and hostname. The
standardised `Forwarded` header (RFC 7239) combines them but is less widely used.

## Hands-on

```bash
# Which edge answered, was it cached, how old?
curl -sI https://shop.example.com/ | grep -iE '^(age|cache-status|x-cache|via|server|cf-ray|x-amz-cf-pop):'

# Bypass the edge to test the origin directly while keeping the right Host and SNI
curl -sv --resolve shop.example.com:443:198.51.100.20 https://shop.example.com/healthz -o /dev/null

# Speak PROXY protocol to a backend that expects it
curl --haproxy-protocol -sv http://10.0.1.15:8080/

# See what the backend thinks the client address is
kubectl logs deploy/gateway | tail -1      # check the remote address and X-Forwarded-For fields
```

`--resolve` is the single most useful flag here: it pins a hostname to an IP for one command so that
you can aim at a specific hop while TLS and routing still see the real name.

## How it breaks and how to debug it

A status code from a proxy describes what the proxy experienced with the *next* hop.

| Code | The proxy is saying | Usual causes |
|---|---|---|
| **502** Bad Gateway | "The next hop gave me something invalid or hung up on me" | Target closed an idle connection that the proxy then reused; target crashed mid-response; target reset the connection; protocol mismatch such as HTTP sent to an HTTPS port |
| **503** Service Unavailable | "I have nowhere to send this" | No healthy targets; no endpoints behind the Service; a circuit breaker or connection limit hit |
| **504** Gateway Timeout | "The next hop did not answer in time" | Target too slow; packets silently dropped by a firewall or policy; target overloaded |

Method: find the outermost hop that logged the error, read its log line for which upstream it tried
and how long it waited, then go one hop inward and look at the same moment. Access logs at each
terminating hop, with a request id passed along in a header, turn this from guesswork into a lookup.

| Symptom | Mechanism | Fix |
|---|---|---|
| Sporadic 502s at low traffic, none at high | Idle-timeout mismatch | Make the upstream's keep-alive longer than the balancer's idle timeout |
| 502/503 burst on every deploy | Pod removed before the balancer stopped sending, or added before it was healthy | Readiness gates, `preStop` delay; see [B6](06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race) |
| Everything fails after enabling PROXY protocol | Only one side configured | Enable on both, including the health-check listener |
| One zone's backends overloaded | Cross-zone off with uneven targets | Balance targets per zone or turn cross-zone on |
| Rate limiter blocks everyone at once | Limiting on the proxy's address rather than the client's | Read the correct `X-Forwarded-For` entry |
| Users see another user's data | Personalised response cached | `Cache-Control: private`; fix the cache key; purge |

## Trade-offs

- **Layer 4 or layer 7 in front of the cluster?** Default to layer 7 for HTTP services: per-request
  balancing, routing and a managed TLS endpoint are worth the extra hop. Choose layer 4 when you need
  non-HTTP protocols, static IPs, extreme connection counts, TLS passed through to your own proxy, or
  the lowest possible latency. It flips for gRPC with long-lived streams only if your own gateway
  proxy does the layer-7 work behind the layer-4 balancer.
- **A CDN in front of an API?** Even with nothing cacheable you gain TLS termination close to the
  user, connection reuse to the origin and DDoS absorption. The costs are another hop to debug,
  another set of timeouts, and another party that can have an outage.
- **Fail open or fail closed** at the WAF and at health checks: availability against safety. State
  which one you chose and why.

## Common misconceptions

- **"The load balancer forwards my connection to the server."** A layer-7 balancer ends your
  connection and makes its own.
- **"A 502 means the application returned an error."** It means the proxy could not get a valid
  response at all. An application error would be a 500 passed through.
- **"`X-Forwarded-For` tells me the client IP."** Only the part your own proxies appended.
- **"Healthy at the load balancer means ready in Kubernetes."** Two independent checks.
- **"Anycast is load balancing."** It is routing to the nearest site. It balances nothing by load.

## Sources

- AWS, Application Load Balancer attributes (idle timeout, keepalive). <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html>
- AWS, ALB target group health checks. <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/target-group-health-checks.html>
- AWS, ALB target group attributes (deregistration delay, cross-zone). <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-target-group-attributes.html>
- AWS, Network Load Balancers (idle timeouts, cross-zone). <https://docs.aws.amazon.com/elasticloadbalancing/latest/network/network-load-balancers.html>
- AWS, NLB target group attributes (client IP preservation, proxy protocol). <https://docs.aws.amazon.com/elasticloadbalancing/latest/network/edit-target-group-attributes.html>
- RFC 9111, HTTP Caching. <https://www.rfc-editor.org/rfc/rfc9111>
- RFC 9211, The Cache-Status HTTP Response Header Field. <https://www.rfc-editor.org/rfc/rfc9211>
- RFC 7239, Forwarded HTTP Extension. <https://www.rfc-editor.org/rfc/rfc7239>
- The PROXY protocol specification (HAProxy). <https://www.haproxy.org/download/1.8/doc/proxy-protocol.txt>
- RFC 4786, Operation of Anycast Services. <https://www.rfc-editor.org/rfc/rfc4786>
