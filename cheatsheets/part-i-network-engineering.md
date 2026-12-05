# Part I cheat sheet: network engineering

Sections are added as each Part I chapter is written. Written so far: I1 to I11 (Part I complete). Figures marked measured come from the
handbook's FRR fabric in Docker (`labs/25-network-fabric`), with links shaped to 100 Mbit/s; computed figures are
arithmetic.

## I1 Data-centre topologies: Clos and leaf-spine

**The 60-second version.** Every leaf connects to every spine; spines = leaf uplinks; leaves ≤ spine ports.
Oversubscription = leaf down ÷ leaf up, kept at the leaf. ECMP spreads flows, not packets. A spine failure costs 1/N
of capacity plus loss for its flows until detection (the BGP hold time without BFD); a leaf failure takes its
single-homed servers.

| | |
|---|---|
| Sizing | 48x25G down, 8x100G up: 1.5:1, 8 spines, 64-port spines: 64 leaves, 3,072 ports (computed) |
| Five stages | pods joined by super-spines: 98,304 ports from the same parts (computed) |
| ECMP | 16 flows ~190 Mbit/s over 2 x 100; 1 flow 95; 8 flows once all on one spine: 95 (measured) |
| Spine fails | throughput halves; flows via it lost ~9 s (hold time) (measured) |
| Control plane hangs | routes withdrawn, no loss (measured) |
| ASNs | spines share one, each leaf its own (RFC 7938) |

## I2 BGP

**The 60-second version.** Sessions on TCP 179, routes with attributes, a fixed best-path order after longest-prefix
match. Convergence is mostly detection: BFD about a second, the hold timer about 9 s in a DC profile. Drain with the
graceful-shutdown community or prepending, never by cutting sessions. Leaks are announcements beyond their scope;
filter inbound.

| | |
|---|---|
| Best path | weight, local pref, local, AS path, origin, MED, eBGP>iBGP, IGP cost, tie-breakers |
| Convergence | BFD 300 ms x 3: about 1 s of loss; hold 9 s: about 9 s (measured) |
| Drain | `bgp graceful-shutdown`: localpref 0, zero loss (measured) |
| Hijack | /25 beat /24; spine prefix lists fixed it (measured) |
| Defences | prefix filters, max-prefix, RPKI, peer-lock, BGP roles |

## I3 OSPF, IS-IS and ECMP

**The 60-second version.** Link-state protocols flood every change to the whole area and every router runs SPF;
BGP sends only best paths. An announced failure converges at flooding speed, a silent one at detection speed (dead
interval 40 s, BFD under 1 s). ECMP hashes header fields: addresses-only hashing pins a host pair to one link, shared
hashes across tiers polarise, and elephants delay the mice that share their path.

| | |
|---|---|
| OSPF defaults | hello 10 s, dead 40 s, DR on broadcast |
| Failures | announced < 0.1 s; silent ~33 s (dead 40 s); BFD ~0.7 s (measured) |
| Flooding | leaf two hops away reran SPF (measured) |
| Hash | L3: 16 flows one link, 94 Mbit/s; L4: 188 (measured) |
| Polarisation | same hash 4 of 16 uplinks; keyed per device 16 (computed) |
| Elephants | mice on its path ~47 ms vs ~0.3 ms (measured) |

## I4 VXLAN, EVPN and SDN

**The 60-second version.** VXLAN carries tenant frames in UDP between VTEPs (+50 bytes, 24-bit VNI); EVPN is the BGP
control plane that builds flood lists (type 3) and MAC tables (type 2) and tracks moves. The costs are MTU, visibility
and another control plane.

| | |
|---|---|
| Encapsulation | outer Eth + IP + UDP 4789 + VXLAN = 50 bytes |
| EVPN | type 3 flood list (2 entries, auto); type 2 MACs `extern_learn` (measured) |
| Spines | relay routes, no tenant state (measured) |
| MTU | 1,450 ok; 1,451 dropped then PMTU 1,450 (measured) |
| Entropy | 19 outer ports for 16 flows, yet ~99% on one spine from the Linux VTEP (measured) |
| Mobility | higher sequence number wins; Remote Seq 3 after a move (measured) |

## I5 Load balancer internals: Maglev and DSR

**The 60-second version.** Routers ECMP to L4 balancers; each balancer hashes the 5-tuple with the same consistent
hash (Maglev) and forwards even packets of connections it never saw, so losing a balancer breaks nothing. DSR keeps
responses off the balancers.

| | |
|---|---|
| Survive balancer loss | 9/9 with shared Maglev + sloppy TCP; 0/9 without; 2/9 with rr (measured) |
| Maglev (computed) | 1.6% moved removing 1 of 100; balance ~1.00 |
| mod N (computed) | 99% moved |
| IPVS mh | source address only by default; `mh-port` adds the port (measured) |
| DSR | 50 MB: ~86 KB through the balancer vs 100 MB with NAT (measured) |

## I6 DNS architecture at scale

**The 60-second version.** TTLs are failover time; caches outlive changes and outages. Spread authoritative servers
across regions and providers, run resolvers near clients with serve-stale, and mind negative caching.

| | |
|---|---|
| Change visible via resolver | after the remaining TTL: 16 s of 20 (measured) |
| One authoritative down | slower lookups (2 of 20 at ~2 s), no failures (measured) |
| All authoritatives down | serve-stale answers at TTL 0; otherwise nothing after TTL (measured) |
| Negative TTL | min(SOA TTL, minimum) as sent: 3,597 s vs 15 s (measured) |

## I7 CDN and anycast design

**The 60-second version.** Anycast lets BGP pick the PoP: fast and attack-resistant, but route changes move live
connections and a dead service behind a live route blackholes its catchment. DNS steering is controllable but
TTL-bound. Drain in stages; announce only while healthy; shield the origin.

| | |
|---|---|
| Split | 100 connections ~50/50 between two PoPs on equal paths (measured) |
| Withdraw | connections on the PoP reset (4 and 6 of 9) (measured) |
| Dead service, live route | 11 and 8 of 16 flows lost until withdrawal; recovered 0.4-0.5 s after (measured) |
| Drain | steer new → wait → withdraw → work → restore |

## I8 Zero trust networking

**The 60-second version.** Reachability is not authorisation: identity (users with SSO and device posture, workloads
with short-lived certificates) and per-request policy decide. Decide in one place, enforce next to the resource, log
everything including TLS refusals.

| | |
|---|---|
| Network-trusted door | intruder 200 (measured) |
| Identity door | intruder, foreign CA: refused in handshake; batch /orders 403; frontend 200 (measured) |
| Stolen key | worked; 90 s certificate expired on its own (measured) |
| PDP / PEP | policy as code centrally; proxies, sidecars, gateways enforce |

## I9 Firewall and WAF design

**The 60-second version.** Stateful firewalls fail when their flow tables fill; keep high-volume public traffic
stateless and monitor table use. WAFs fail by blocking customers; measure in detection mode, exclude narrowly, block at
low paranoia and tighten slowly.

| | |
|---|---|
| Table | 20,000 attempts → 20,000 entries × 120 s; NOTRACK → 0 (measured) |
| CRS PL1 | 8/8 attacks, 0/10 legitimate blocked (measured) |
| CRS PL2-3 | 8/8 attacks, 6/10 legitimate blocked (measured) |
| DetectionOnly | 14 flagged, 0 blocked (measured) |

## I10 Fabrics for AI clusters

**The 60-second version.** Collectives are few, large, synchronised flows: the slowest sets the step. ECMP collides
them; incast builds queues. RDMA runs on InfiniBand (lossless by design) or RoCE (PFC + ECN + DCQCN). Build 1:1,
rail-optimised fabrics, spread transfers over many channels, and prefer marking to dropping.

| | |
|---|---|
| Collisions (computed) | 4 flows/4 uplinks: 9% no collision, ~47% efficiency |
| Ring step (measured) | 4 flows: ~188 of 400 Mbit/s on 3 of 4 hosts; 16 flows: ~375 |
| Incast (measured) | drop-tail 54 ms; fq_codel 0.7 ms + ~5,800 retransmits; + ECN 1-2 retransmits |
| PFC | prevents drops, risks storms and deadlock; watchdogs |

## I11 Network troubleshooting methodology

**The 60-second version.** Scope and change first; then name, route, reach, port, size, application; the first failing
layer is where to look; bisect from both ends and capture on both sides of a suspect device.

| Symptom | Layer (measured) |
|---|---|
| Wrong address | name |
| No ping, traceroute stops, router has no route | network path |
| Ping fine, TCP times out | filter |
| Refused at once | service |
| Small fine, large hangs | MTU |
