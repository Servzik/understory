# K8 Design: global load balancing

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [A15](../01-foundations/15-load-balancing.md)
(algorithms, L4 against L7, anycast and DNS-based balancing); [D6](../04-cloud/06-load-balancers.md) (ALB and NLB,
draining, cross-zone); [D7](../04-cloud/07-dns-edge.md) (DNS failover timing, measured);
[K2](02-multi-region-active-active.md) (capacity for a Region failover).

**Progress**

- [ ] I can run prompt SD-22 ("global traffic management for a service in four Regions") in 45 minutes
- [ ] I can compare DNS-based steering, anycast and a global proxy layer by failover time and control
- [ ] I can explain why long-lived connections ignore scale-out and traffic dials, and the two fixes
- [ ] I can design the edge for many teams' services without one team breaking the others (SD-23)
- [ ] I ran the lab and can explain every PASS line

## Why this exists

Global load balancing decides which Region, and then which server, each user reaches. It has to do that quickly
when something fails, and without breaking connections that are already open. It has three layers. Steering picks
the Region: DNS, anycast or a global proxy. The regional load balancer picks a zone and a target. The connections
themselves, once open, often outlive every decision above them. That third layer is where designs surprise their
owners: scaling out or turning a traffic dial changes where new connections go, not existing ones. This chapter works
prompt SD-22 of the [design bank](../interview-bank/system-design.md) through K0's structure. The lab measures what
eight long-lived clients do when a pool grows from two backends to four.

## Mental model

```text
 steering (which Region)   DNS: latency or geo answers with health checks; decision per resolver; failover waits
                           for detection plus caches (D7)
                           anycast: one IP announced from many sites; BGP picks the path; failover = withdraw route
                           global proxy / accelerator: static IP addresses at the edge at the edge, then the provider's network
                           to the Region; health checks and traffic dials per Region
 regional (which target)   L7 (per request) or L4 (per connection); zones, cross-zone, draining (D6)
 connections               a connection is pinned to the target chosen when it opened; L4 decisions, dial changes
                           and scale-outs reach only new connections; fixes: L7 per request, or a maximum
                           connection age so clients reconnect
 capacity                  every Region sized to absorb a failed Region's share (K2: R/(R-1) x Z/(Z-1))
```

## How it actually works

### The lab

`labs/21-system-design/run-k8.sh` runs four backends behind HAProxy 3.2.9 with two frontends:

- **L4**: mode tcp, balancing connections.
- **L7**: mode http, balancing each request.

Backends c and d start in maintenance. Eight clients each hold a keep-alive connection and send requests back to back
for 30 seconds. At 10 seconds, the client script enables c and d through HAProxy's runtime API: a scale-out. It runs
three cases: L4 with connections kept, L4 with each client reopening its connection every 5 seconds (a maximum
connection age), and L7. A15 measured the single-connection version of this; K8 measures a scale-out and the fix.
Figures are from runs 2 and 3 (one check, passed in each); run 1 gave the same.

### Clarify (minutes 0-5)

- **Users**: where are they, and how much does latency matter?
- **Service shape**: stateless HTTP, long-lived connections (WebSockets, gRPC streams), or UDP?
- **Failover target**: seconds, or minutes?
- **Data**: may any Region serve any user (K2's data choices), or are users homed?
- **Who owns the edge**: one team, or many teams adding routes?

### Numbers (minutes 5-10, measured and computed)

```text
DNS failover          detection (interval x threshold) + resolver and client caches up to the TTL (D7 measured
                      18-19 s with TTL 20 in its analogue; Route 53 defaults give a minute or two)
capacity per Region   four Regions, three zones: provision 4/3 x 3/2 = 2x the load in total (K2's formula)
connections           new backends got 0% of eight long-lived connections' traffic 20 s after a scale-out (L4),
                      50% with a 5-second maximum age, and 50% at once with per-request L7 balancing (measured)
```

### Interface (minutes 10-15)

One or more global entry points (hostnames, or static IP addresses at the edge), per-Region health endpoints that test what users
need rather than only "process up", a per-Region weight or dial for draining and canaries, and an API through which
teams add routes under review.

### High-level design (minutes 15-27)

```text
 users -> global entry: static IPs at the edge (accelerator / global proxy) or latency-based DNS
            | per-Region health checks; traffic dial per Region (drain, canary)
            v
 Region: L7 load balancer (per request) across 3 zones -> gateway (team routes) -> services
            | long-lived connections: max connection age, so draining and scale-outs take effect
 each Region provisioned to take its share of a failed Region (2x total for four Regions of three zones)
```

The choices and the evidence:

- **A global proxy or accelerator with static IP addresses at the edge** for fast failover that does not wait for DNS caches.
  AWS's Global Accelerator documentation describes static IP addresses as fixed entry points that take traffic onto
  AWS's network at the edge location closest to the user, routing it to endpoints by location, health and weights
  (practice for alternatives such as global HTTP load balancers or a CDN's load balancing).
- **DNS steering** as the simpler alternative, accepting D7's measured failover time.
- **L7 balancing per request in each Region**, because per-connection balancing cannot rebalance existing traffic
  (deep dive 1).
- **Capacity**: each Region must absorb its neighbour's share. Draining a Region moves its users onto the others
  (K2).

### Deep dive 1: connections outlive decisions (measured)

```text
share of requests on the two new backends (c, d), per 5-second window, scale-out at 10 s
L4, connections kept            0.0  0.0 | 0.0  0.0  0.0  0.0      last 10 s: 0%   (a 760, b 760, c 0, d 0)
L4, 5-s max connection age      0.0  0.0 | 0.49 0.5  0.5  0.5      last 10 s: 49-50%
L7, connections kept            0.0  0.0 | 0.49-0.5 0.5 0.5 0.5    last 10 s: 50%
(measured, runs 2 and 3; 0 errors in every case)
```

With L4, each client's connection was pinned to the backend chosen when it opened. Enabling two more backends changed
nothing for the 20 seconds that remained: they would have received traffic only from new connections. A
connection-level dial behaves the same way. AWS documents that a Global Accelerator traffic dial change applies only
to new connections, and existing connections are not terminated. The two fixes:

- **Balance per request (L7).** HAProxy in HTTP mode picked a backend for every request on the same client
  connection, so the new backends took half of the load within the first five seconds. gRPC's load-balancing guide
  draws the same line: an L7 balancer can spread one client's HTTP/2 streams across backends, while an L4 balancer
  copies the whole connection to one.
- **Bound connection lifetime.** With a 5-second maximum age, clients reopened their connections and reached the new
  backends within one window. Envoy's `max_connection_duration` does this from the proxy side: when it is reached,
  the connection is drained and closed.

The same mechanism decides how fast a Region drain or a canary weight takes effect for long-lived clients such as
mobile apps, WebSockets and gRPC streams. Without a maximum age they can stay on a drained Region until something
breaks the connection. Add jitter to the age, or every client reconnects at once (practice; Envoy offers
`max_connection_duration_jitter`).

### Deep dive 2: the edge for 100 services (SD-23)

TLS termination, WAF and routing for many teams' services in one shared layer. Gateway API splits ownership: the
platform owns the Gateway and listeners, teams own their routes, attached with permission
([C14](../03-kubernetes/14-ingress-gateway.md)). Certificates are automated. Edge configuration changes go through
review and staged rollout, because one bad rule affects everyone. New WAF rules start in count mode (D7).

### Deep dive 3: DNS against anycast failover (earlier measurements)

DNS failover is detection plus caching: D7 measured 18-19 s with a TTL of 20 s in its analogue, and computed Route 53's
windows ([D7](../04-cloud/07-dns-edge.md#how-fast-dns-failover-really-is-documentation-measured-analogue-computed)).
Anycast failover is a route withdrawal, which affects new and existing flows at the routing level. TCP connections
that land at a different site are reset, as A15 explains
([A15](../01-foundations/15-load-balancing.md#anycast-and-global-load-balancing)). A global proxy layer at the edge
gets fast failover for new connections (practice), while existing connections follow the rules of deep dive 1.

### Failure analysis (minutes 37-42)

```text
 Region down              steering moves new traffic in seconds (proxy) or after caches (DNS); existing
                          connections to the dead Region break; other Regions absorb the load (capacity)
 Region degraded          health checks must test user-facing behaviour; otherwise a half-broken Region keeps
                          its traffic
 scale-out, long-lived    new capacity idle until connections recycle (measured): L7 or a maximum connection age
 drain ignored            the same: dials apply to new connections; max age with jitter
 reconnect storm          every client reconnecting at once after a failover: jitter, backoff (G14)
 bad edge config          one change breaks every team: review, staged rollout, quick rollback
 certificate expiry       automation with alerts well before expiry
```

### Operations (minutes 42-45)

Per-Region dashboards of traffic share, error rate and latency. Region evacuation drills that measure how long
traffic, including long-lived connections, takes to leave. Certificate expiry alerts. A runbook for draining a Region
and for a reconnect storm.

## Hands-on

```bash
bash labs/21-system-design/run-k8.sh       # about 2 minutes; Docker, Python 3; haproxy:3.2.9
```

What the lab used:

```text
haproxy    3.2.9: mode tcp and mode http frontends, balance roundrobin, servers declared "disabled", runtime API
           "set server BACKEND/NAME state ready|maint", http-reuse safe
python     a keep-alive HTTP/1.1 backend (protocol_version HTTP/1.1), clients with http.client keeping or recycling
           connections
```

Break-it exercises (predict first):

1. Set the maximum connection age to 20 s. How long until the new backends get half the traffic?
2. Use 2 clients instead of 8 with L4 and a 5-second age. What share do the new backends get, and why?
3. Change the L7 backend to `balance source`. What happens to the new backends?
4. Take backend a to maintenance in the L4 case. What happens to its clients, and how fast?
5. Drop `http-reuse safe`. Does anything change for the clients?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| New instances idle after scale-out | Long-lived connections pinned by an L4 balancer | Per-backend request counts (measured: 0 on the new ones) | L7 per request, or a maximum connection age |
| Region drain "does nothing" for some users | Dial or weight applies only to new connections | Connections still open to the drained Region | Max connection age with jitter; close on drain |
| gRPC load all on one pod | HTTP/2 multiplexes on one connection; L4 balancing | One backend busy | L7 proxy or client-side balancing (A15) |
| DNS failover takes minutes | Detection plus caches | Remaining TTLs (D7) | Lower TTLs ahead; a global proxy layer |
| Everything reconnects at once | Same max age, or a failover | Connection spikes | Jitter, backoff |
| A half-working Region keeps traffic | Shallow health checks | Errors in one Region, checks green | Health checks on user-facing behaviour |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Latency-based DNS | Simple, cheap | Per-resolver decisions; failover after caches |
| Anycast / global accelerator | Fast failover for new connections, static IPs | Provider dependence; connections reset if routes move |
| Global L7 proxy | Per-request control, edge features | Cost; another layer to operate |
| L4 regional balancing | Cheap, simple, any protocol | No rebalancing of existing connections (measured) |
| L7 regional balancing | Per-request decisions, retries | Terminates TLS; more CPU |
| Maximum connection age | Rebalancing for long-lived clients | Reconnect cost; storms without jitter |

Default for SD-22: a global entry with static IP addresses at the edge (or latency DNS if minutes of failover are acceptable),
health checks on user-facing behaviour, L7 balancing in each Region, a maximum connection age with jitter for
long-lived protocols, and Regions provisioned to absorb a neighbour.

## Production concerns

- **Measure drains**: how long until a Region's traffic, long-lived connections included, is gone?
- **Health checks** that reflect users, per Region, from outside.
- **Capacity**: each Region's share after a neighbour fails, tested.
- **Edge changes** reviewed and staged; certificates automated with alerts.
- **Reconnect behaviour** of clients: backoff and jitter, or a failover becomes an overload.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Scaling out spreads load at once." | With L4 and long-lived connections the new backends got 0% for 20 s. |
| "Turning the traffic dial to 0 drains the Region." | Dials apply to new connections only (AWS documents this for Global Accelerator). |
| "L4 and L7 balance the same, L4 is just faster." | L4 picks a backend per connection; L7 per request (A15, K8 measured). |
| "DNS failover is instant." | Detection plus caches: 18-19 s with TTL 20 in D7's analogue. |
| "Anycast moves existing connections smoothly." | A TCP connection routed to another site is reset (A15). |

## Interview section

### Say it out loud (about 60 seconds)

> Three layers: steering to a Region, balancing within it, and the connections themselves. For steering, a global
> entry with static IP addresses at the edge fails over in seconds for new connections, while latency DNS is simpler but waits for
> caches: D7 measured 18 to 19 seconds with a 20-second TTL. Within a Region I balance per request at L7. In a lab
> with eight keep-alive clients, adding two backends behind an L4 balancer gave them nothing for 20 seconds, a
> five-second maximum connection age moved half the traffic within five seconds, and L7 per-request balancing did it
> at once. AWS documents the same for traffic dials: only new connections follow them. So drains and scale-outs need
> L7 or bounded connection lifetimes with jitter, and every Region is sized to take a neighbour's load.

### Fundamental

**Q1. DNS-based or anycast global load balancing?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Failover mechanics.

**Strong answer.** DNS answers per resolver with a Region's address; failover is detection plus caching up to the TTL
and beyond for clients that cache longer. D7 measured 18 to 19 seconds with a 20-second TTL in an analogue. Anycast
announces the same IP from many sites; failover is a route withdrawal, which is fast but resets TCP connections that
end up at another site. Global accelerators combine static IP addresses at edge locations with a provider network and per-Region health
checks and dials. I would use DNS when minutes are acceptable, anycast or an accelerator when not.

**Follow-ups.** *EDNS Client Subnet?* It lets DNS steer by the user's network rather than the resolver's (A15).

</details>

**Q2. What is the difference between L4 and L7 load balancing for a kept-alive client?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Per-connection against per-request decisions.

**Strong answer.** L4 chooses a backend when the connection opens and every request on it goes there. L7 parses
requests and chooses per request. A15 measured 60 requests on one connection: all to one backend with L4, spread
evenly with L7. It matters most for HTTP/2 and gRPC, which multiplex many requests on few connections, and for
scale-out: new backends got no traffic from existing L4 connections in my lab.

**Follow-ups.** *Why use L4 at all?* Cheaper, protocol-agnostic, no TLS termination.

</details>

### Senior

**Q3. We scaled out from 2 to 4 backends, but the new ones sit idle. Why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Long-lived connections.

**Strong answer.** Clients hold long-lived connections, and the balancer chose a backend per connection. New
backends only get new connections. In a lab with eight keep-alive clients behind HAProxy in TCP mode, the two new
backends got 0% for the 20 seconds after scale-out. Two fixes: balance per request at L7 (50% at once in the lab), or
bound connection lifetime so clients reconnect. A 5-second maximum age moved half the traffic within five seconds;
Envoy's `max_connection_duration` does it from the proxy, with jitter to avoid reconnect storms.

**Follow-ups.** *Same for draining?* Yes: dials and drains reach new connections only.

</details>

**Q4. How do you drain a Region for maintenance without user errors?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The drain sequence end to end.

**Strong answer.** Check the other Regions can absorb the share. Set the Region's dial or weight to zero, so new
connections go elsewhere. Then deal with existing ones: requests in flight finish under the regional balancer's
deregistration delay (D6), and long-lived connections need a maximum age or a server-initiated close with jitter, or
they stay. Watch the Region's remaining traffic fall to zero before the maintenance starts, and measure how long that
took for next time.

**Follow-ups.** *What breaks?* Clients without reconnect logic; storms without jitter.

</details>

### Staff

**Q5. Design global traffic management for a service in four Regions with users everywhere.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Steering, capacity, connection behaviour and operations together.

**Strong answer.** Global entry through static IP addresses at the edge on an accelerator or global proxy, routing to the nearest
healthy Region with per-Region dials; latency DNS as a cheaper fallback where minutes of failover are acceptable.
Health checks on user-facing behaviour. Data per K2: users homed or replicated appropriately. Each Region provisioned
so three can carry four's load, with three zones: 2x the load in total. Inside each Region, L7 balancing, and for
long-lived protocols a maximum connection age with jitter so dials, drains and scale-outs take effect. Operations:
evacuation drills that measure drain time including connections, per-Region SLOs, staged edge changes.

**Follow-ups.** *What would you measure first?* How long a full Region drain takes with real clients.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Steering | DNS (per resolver, caches; D7: 18-19 s at TTL 20) · anycast (route withdrawal; TCP reset if moved) · accelerator (static IPs, dials) |
| Connections (measured) | scale-out 2 -> 4: L4 kept 0% to new; L4 5-s max age 49-50%; L7 50% at once |
| Dials | apply to new connections only (AWS Global Accelerator docs) |
| Fixes | L7 per request; max connection age with jitter (Envoy `max_connection_duration`) |
| Capacity | R/(R-1) x Z/(Z-1): 4 Regions x 3 zones = 2x |

## Self-check

1. Why did the new backends get no traffic with L4 balancing?
2. What did a 5-second maximum connection age change, and what does it cost?
3. Why does a traffic dial set to zero not empty a Region at once?
4. When is DNS-based steering good enough?
5. How much capacity do four Regions of three zones need in total to survive a Region and then a zone?

<details markdown="1"><summary>Answers</summary>

1. Each client's connection was pinned to the backend chosen when it opened; only new connections could reach the
   new backends.
2. Clients reconnected and spread over all four within five seconds; the cost is reconnects, and storms without
   jitter.
3. It applies to new connections only; existing connections stay until they close.
4. When failover can take minutes (detection plus caches) and steering per resolver is acceptable.
5. 4/3 x 3/2 = 2 times the load.

</details>

## Sources

- AWS Global Accelerator Developer Guide: how it works (static IP addresses, edge locations, health and weights);
  traffic dials (apply to new connections only).
  <https://docs.aws.amazon.com/global-accelerator/latest/dg/introduction-how-it-works.html>,
  <https://docs.aws.amazon.com/global-accelerator/latest/dg/about-endpoint-groups-traffic-dial.html>
- Envoy API reference: HTTP protocol options (`max_connection_duration`, `max_connection_duration_jitter`).
  <https://www.envoyproxy.io/docs/envoy/latest/api-v3/config/core/v3/protocol.proto>
- gRPC blog: gRPC load balancing (L3/L4 against L7). <https://grpc.io/blog/grpc-load-balancing/>
- Handbook: [A15](../01-foundations/15-load-balancing.md), [D6](../04-cloud/06-load-balancers.md),
  [D7](../04-cloud/07-dns-edge.md), [C14](../03-kubernetes/14-ingress-gateway.md), [K2](02-multi-region-active-active.md),
  [G14](../07-observability-sre/14-reliability-patterns.md).
- Lab: `labs/21-system-design/run-k8.sh`, `k8/backend.py`, `k8/client.py`, `k8/haproxy.cfg`; runs 2 and 3.
