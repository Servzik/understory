# I7 CDN and anycast design

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [I2](02-bgp.md) (BGP), [I5](05-load-balancer-internals.md) (balancers behind ECMP),
[I6](06-dns-at-scale.md) (DNS TTLs).

**Progress**

- [ ] I can explain how a CDN picks a PoP for a client: anycast and DNS-based steering
- [ ] I can explain cache hierarchies and origin shielding
- [ ] I can explain what makes anycast unstable for long connections, and how to drain a PoP safely
- [ ] I can tie route announcements to service health

## Why this exists

A content delivery network puts copies of content in points of presence (PoPs) near users and has to send each user
to a good one. Interviewers ask "Anycast or DNS-based steering?" and "How do you drain a PoP?" This chapter answers
with two PoPs on the I1 fabric announcing the same address in BGP: how clients split between them, what withdrawing
one does to open TCP connections, and what happens when a PoP's service dies but its route stays. Lab:
`labs/25-network-fabric/run-i7.sh`, runs 1 and 2 on 2026-12-20, 6/6 checks each.

## Mental model

```text
 DNS steering:  client ─► resolver ─► CDN's DNS picks a PoP (geo, latency, load) ─► PoP's own address
                control per resolver, changes limited by TTL (I6)
 anycast:       every PoP announces the same prefix; BGP routes each client to the "nearest" by routing policy
                changes in seconds, no per-client control, a route change can move a live connection

 inside a PoP:  edge caches ─► (shield / mid-tier cache) ─► origin
```

## How it actually works

### Choosing a PoP (documentation)

**DNS-based steering:** the CDN's authoritative DNS answers each resolver with a nearby, healthy PoP's address, using
the resolver's location (or the client subnet, EDNS Client Subnet), measured latency and PoP load. It gives fine
control and per-PoP capacity management, but decisions are per resolver, not per client, and changes take a TTL to
take effect (I6). **Anycast:** every PoP announces the same prefix and BGP delivers each packet to whichever PoP the
routing system prefers. It reacts in seconds, absorbs DDoS across all PoPs and needs no DNS tricks, but "nearest" means
BGP's choice, not lowest latency, and capacity control is coarse (prepending, withdrawing, communities). Many CDNs
combine them: anycast for DNS itself and for the edge, DNS steering between regions or anycast groups.

### Where clients landed (measured)

PoP 2 (behind leaf 2) and PoP 3 (behind leaf 3) both served 10.200.0.1; each leaf announced it with a static route to
its PoP. Each spine held two BGP paths to the /32, one through each PoP's leaf (AS 65002 and AS 65003), and
installed both as multipath next hops, so flows split between PoPs at the spines:

| 100 HTTP connections to 10.200.0.1 | Runs 1 and 2 |
|---|---|
| From host 1 (PoP 2 / PoP 3) | 45 / 55 and 51 / 49 |
| From host 4 (PoP 2 / PoP 3) | 65 / 35 and 50 / 50 |

In a real network a client's ISP usually prefers one PoP, but equal-cost paths inside providers produce exactly this
split, which is why anycast services must treat any packet arriving at any PoP as possible.

The split needs the leaves and the spines to hash differently. With the same hash on both, each spine sees only the flows
that the leaf already hashed one way. When the two spines also listed the PoPs in opposite orders, all 100 connections
from a client went to one PoP although BGP and the kernel listed both (measured). This is the hash polarisation of I3;
the lab's spines hash on ports only, so the split no longer depends on that order.

### Draining a PoP (measured)

Nine long-lived TCP connections from host 1 were open when leaf 3 withdrew the anycast route:

| Connections | Runs 1 and 2 |
|---|---|
| On PoP 2: carried on | 3 and 3 |
| On PoP 3: reset | 6 and 6 |

Withdrawing the route moved PoP 3's connections to PoP 2, whose TCP stack had never seen them and answered with
resets. Anycast plus a route change breaks stateful connections unless both sites share connection state or the
balancers hash consistently across PoPs (I5). A graceful drain therefore runs in stages: stop accepting new
connections at the PoP (or steer new users away with DNS or prepending), let existing connections finish or move at
the application level, then withdraw the route, then do the work.

### A dead service behind a live route (measured)

PoP 3's UDP service was stopped while its leaf kept announcing the anycast address, as happens when the route is not
tied to service health. For 15 seconds, until a "health check" withdrew the route:

| UDP probe flows to 10.200.0.1 (16 per client) | Flows lost | Loss started after the service died | Loss ended after the withdrawal |
|---|---|---|---|
| From host 1 | 7, both runs | 0.3 s | 0.5 s, both runs |
| From host 4 | 7, both runs | 0.3 s | 0.5 s, both runs |

Every flow hashed to PoP 3 was blackholed for as long as the route stayed, and recovered within about half a second of
the withdrawal (BFD and BGP were not involved: the network was healthy, only the service was not). The fix is
health-checked announcements: the PoP's own health checks control whether it announces (for example with BIRD or
ExaBGP driven by a checker, or a load balancer that withdraws when its backends fail).

### Caches and origin shielding (documentation)

Each PoP caches content; a miss goes to a parent tier (a regional "shield" or mid-tier cache) before the origin, so
the origin sees one request per object per shield rather than one per PoP. Cache keys, TTLs and purge mechanisms
decide hit ratio and freshness; request coalescing stops a popular miss from sending thousands of requests to the
origin at once. Draining a PoP shifts its load and its misses to the others, so drains need capacity headroom and a
warm cache elsewhere.

## Hands-on

```bash
bash labs/25-network-fabric/run-i7.sh     # Docker; about 8 minutes on Docker Desktop for Windows
```

Exercises:

1. Prepend leaf 3's announcement twice instead of withdrawing it. Where do new connections go, and what happens to
   existing ones?
2. Write a 10-line health checker that withdraws the route when `udp_probe.py echo` stops answering locally.
3. Announce the anycast /32 from three PoPs and lose one. What share of flows moves?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| A share of users time out, the rest fine | PoP announcing while its service is dead (measured) | Health-checked announcements |
| Long downloads or WebSockets reset during maintenance | Route withdrawal moves live connections (measured) | Staged drain; shared state or consistent hashing |
| Users far from their nearest PoP | BGP policy, not latency, picks the path | Communities, prepending, DNS steering between groups |
| One PoP overloaded | Anycast catchment larger than its capacity | Prepend or withdraw from some peers; DNS steering |
| Origin overloaded after a purge or drain | Misses from many PoPs | Shield tier, request coalescing, staged purges |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Anycast | Fast failover, DDoS absorption, simple clients | Coarse control; route changes move connections |
| DNS steering | Per-resolver control, capacity-aware | TTL-limited reaction (I6); resolver, not client, location |
| Both | Each where it fits | Two systems to run |
| Shield tier | Origin protection | Extra hop on misses |

## Production and senior notes

- **Announce only while healthy:** the announcement is the health check's output, never static configuration.
- **Drain in stages:** steer new traffic, wait, withdraw, work, restore, watch.
- **Plan catchments:** know which networks reach which PoP and how much traffic each brings.
- **Keep long connections in mind:** anycast suits short request/response traffic best; long sessions need state
  sharing or tolerance for resets.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Anycast always picks the closest PoP." | BGP picks by policy; equal paths even split one client's flows (measured). |
| "Withdrawing a route is a graceful drain." | It reset every connection on that PoP (measured). |
| "If the network is up, anycast is up." | A dead service behind a live route blackholed its share of flows (measured). |
| "DNS steering is slow, anycast is instant." | Anycast reacted within about a second here, but only when someone withdrew the route. |

## Interview section

### Say it out loud (about 60 seconds)

> A CDN sends users to PoPs with DNS steering, anycast or both. DNS gives per-resolver control but reacts at the
> speed of TTLs; anycast reacts in seconds and absorbs attacks, but BGP decides where users land. I tested anycast
> with two PoPs on a small fabric: one client's connections split roughly half and half between them. Withdrawing one
> PoP's route reset every connection that was on it, because the other PoP had no state for them, so a real drain
> steers new traffic away first, lets connections finish, then withdraws. And when a PoP's service died but its route
> stayed, the flows routed to it were blackholed until a health check withdrew the route, so announcements must be
> tied to service health.

### Fundamental

**Q1. What is anycast?** The same prefix announced from several locations; routing delivers each packet to one of
them according to BGP's choice.

### Senior

**Q2. Anycast or DNS-based steering?** Anycast for fast failover and DDoS absorption with short-lived traffic; DNS
steering for capacity control and per-region decisions; often both.

**Q3. How do you drain a PoP?** Steer new traffic away (DNS or prepending), let existing connections finish, withdraw
the route, do the work, restore and watch.

### Staff

**Q4. Design a global CDN edge.** Anycast PoPs with health-checked announcements, L4 balancers with consistent hashing
(I5), L7 caches with a shield tier, DNS steering between anycast groups, catchment and capacity monitoring, staged
drains and purges in runbooks.

## One-screen cheat sheet

| | |
|---|---|
| DNS steering | per resolver, TTL-limited, capacity-aware |
| Anycast | BGP picks; seconds to move; flows split on equal paths (measured) |
| Withdraw = reset | connections on the withdrawn PoP were reset (measured) |
| Dead service, live route | its flows blackholed until withdrawal (measured) |
| Drain | steer new → wait → withdraw → work → restore |
| Caches | edge → shield → origin; coalesce misses |

## Self-check

1. Why were the drained PoP's connections reset rather than continued at the other PoP?
2. Why did BFD not help when PoP 3's service died?
3. When would you choose DNS steering over anycast?

<details markdown="1"><summary>Answers</summary>

1. The other PoP had no TCP state for them; its stack answered their packets with resets.
2. The network path was healthy; only the service had stopped. BFD watches links and routers, not applications.
3. When you need per-region capacity control or cannot tolerate route changes moving long-lived connections, and can
   accept TTL-limited reaction.

</details>

## Sources

- RFC 4786, Operation of Anycast Services. <https://www.rfc-editor.org/rfc/rfc4786>
- RFC 7094, Architectural Considerations of IP Anycast. <https://www.rfc-editor.org/rfc/rfc7094>
- RFC 7871, Client Subnet in DNS Queries. <https://www.rfc-editor.org/rfc/rfc7871>
- Handbook lab: `labs/25-network-fabric/run-i7.sh`, runs 1 and 2 on 2026-12-20 (FRR 10.6.2 by digest).
