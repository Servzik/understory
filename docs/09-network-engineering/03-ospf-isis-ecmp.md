# I3 OSPF, IS-IS and ECMP

**Reading time:** 35 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [I1](01-clos-leaf-spine.md) (the fabric), [I2](02-bgp.md) (BGP and convergence).

**Progress**

- [ ] I can explain link-state routing: adjacencies, flooding, the database and SPF
- [ ] I can say why large fabrics prefer BGP, and where OSPF or IS-IS still fit
- [ ] I can explain how ECMP picks a path, and what hash polarisation and elephant flows do to it
- [ ] I can say what makes a link-state protocol converge fast or slowly

## Why this exists

Interviewers ask "Why BGP rather than OSPF in large fabrics?", "What is hash polarisation?" and "What are elephant
flows?" This chapter runs OSPF on the I1 fabric (FRR 10.6.2 in Docker), fails a spine in two ways, measures how far a
failure floods, and then looks at ECMP hashing: which fields go in, what one large flow does to small ones, and what
happens when two tiers hash the same way. Lab: `labs/25-network-fabric/run-i3.sh`, runs 1 and 2 on 2026-12-06,
10/10 checks each.

## Mental model

```text
 link-state (OSPF, IS-IS)                       path-vector (BGP)
   neighbours: hellos, dead interval              sessions over TCP, hold timer
   every router floods its links (LSAs)           each router sends only its best paths
   everyone holds the same map, runs SPF          each router decides from what it hears
   a change floods the whole area                 a change stops where an alternative exists

 ECMP: hash(header fields) mod N → next hop.  Same flow, same path.  Few big flows, uneven load.
```

## How it actually works

### Link-state routing (documentation, measured)

OSPF routers discover neighbours with hellos (every 10 s by default) and declare one dead when no hello arrives for
the dead interval (40 s). Neighbours synchronise their link-state databases, then every router floods link-state
advertisements (LSAs) describing its own links. All routers in an area hold the same database and run Dijkstra's
shortest-path-first (SPF) algorithm on it. On broadcast segments a designated router (DR) is elected to cut the
number of adjacencies; fabric links are normally configured point-to-point to skip the election.

The lab left FRR's defaults: broadcast network type with a DR on every link, hello 10 s, dead 40 s (measured).
Leaf 1 had two full adjacencies, one per spine, and two equal-cost next hops to every other leaf's LAN (12 of 12
routes). Its database held 6 router LSAs, one per router, and 8 network LSAs, one per fabric link, each originated by
that link's DR (measured).

IS-IS works the same way in principle but runs directly over layer 2 (not IP), encodes everything as TLVs, carries
IPv4 and IPv6 in one instance, and uses levels (1 and 2) where OSPF uses areas (0 as the backbone). It is the usual
choice in service-provider cores.

### Failures: announced and silent (measured)

Spine 1 failed under 32 UDP probe flows in three ways:

| Failure | Leaf 1 at one next hop after | Flows with loss | Longest loss on one flow |
|---|---|---|---|
| Links go down one by one (spine 1 can still flood the change), default timers | 38 and 64 ms | 24 and 22 of 32 | 0.06 s |
| Silent: 100% loss on all its interfaces at once, links up, default timers | 35.0 and 32.7 s | 24 and 22 of 32 | 32.2 and 33.0 s |
| Silent, with BFD on every OSPF interface | 0.66 and 0.72 s | 24 and 22 of 32 | 0.68 and 0.74 s |

The first case was a surprise in the lab's first run. Spine 1's interfaces went down a few milliseconds apart, and
after each one it flooded a new router LSA through the links still up. Leaf 1's SPF then saw that spine 1 no longer
listed the link back to leaf 1 (SPF requires a link in both directions) and dropped it in a fraction of a second,
without waiting for any timer. A failure that the failing router or its neighbours can announce converges at the speed
of flooding; a silent one waits for detection, here the 40-second dead interval, or about a second with BFD. In the
silent case all four leaves logged `Full -> Deleted (InactivityTimer)` for spine 1 within about a second of one
another.

Flooding also showed how far a change travels. Leaf 4, two hops from the failed links, ran SPF 3 more times
during the failure in both runs (measured): every router in the area recomputes for every topology change. BGP sends only changed
best paths, and a router with an alternative stops the propagation. That is RFC 7938's main argument for BGP in large
fabrics, along with its simpler TCP-based transport and per-hop policy.

### ECMP hashing (measured, computed)

Linux's `fib_multipath_hash_policy` chooses the fields: 0 hashes source and destination address only; 1 adds the
protocol and ports. With the I1 shaping (100 Mbit/s fabric links):

| 16 TCP flows from host 1 to host 4 | Runs 1 and 2 |
|---|---|
| Layer-4 hash (policy 1) | 190.4 and 190.2 Mbit/s |
| Layer-3 hash (policy 0), fabric rebuilt | 94.5 and 94.5 Mbit/s |

With the layer-3 hash every flow between the same two hosts has the same hash, so all 16 took one path. Storage
replication or a training job between a few hosts gets one link however many paths exist.

**Polarisation** is the multi-tier version. `labs/25-network-fabric/i3_polar.py` simulates 10,000 flows through a
leaf with 4 spines, each spine with 4 uplinks (computed):

| Hash at each device | Spine uplinks used of 16 | Busiest uplink's share (ideal 6.25%) |
|---|---|---|
| The same CRC-32 everywhere | 4 | 25.8% |
| CRC-32 with a per-device seed appended | 4 | 25.4% |
| A keyed hash (BLAKE2b) per device | 16 | 6.6% |

With one function everywhere, a spine only receives flows whose hash already chose it, so its own choice is
determined too. Appending a seed to a CRC does not help, because CRC is linear: a fixed seed XORs every result with
the same constant, permuting the buckets without decorrelating them. The seed has to change the function. Vendors
expose hash seeds and field selection; whether a seed decorrelates depends on how it is mixed in.

### Elephants and mice (measured)

One TCP flow from host 1 to host 4 filled its 100 Mbit/s uplink (95.4 and 95.6 Mbit/s) while 16 UDP "mice" between the same hosts
measured round-trip time:

| Mice | Runs 1 and 2 |
|---|---|
| Hashed onto the elephant's path: flows, median RTT | 10 and 10 flows; 46.9 and 47.0 ms |
| Hashed onto the other path: flows, median RTT | 6 and 6 flows; 0.33 and 0.36 ms |

ECMP does not know flow sizes. The mice behind the elephant waited in its queue (the shaper's 50 ms bound); the
others did not notice it. Remedies: flowlet switching (move a flow between bursts), congestion-aware or adaptive
load balancing, separate queues for latency-sensitive traffic, or splitting the elephant into many flows.

## Hands-on

```bash
bash labs/25-network-fabric/run-i3.sh     # Docker; about 25 minutes on Docker Desktop for Windows
```

Exercises:

1. Configure the fabric interfaces as `ip ospf network point-to-point`. What happens to the DR lines in
   `show ip ospf neighbor`, and to start-up time?
2. Replace BFD with `ip ospf dead-interval minimal hello-multiplier 4`. Predict the silent-failure loss.
3. Change `i3_polar.py` to 8 spines and 8 uplinks. How many of 64 uplinks does the shared hash use?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Tens of seconds of loss when a router dies | Silent failure, OSPF dead interval 40 s (measured) | BFD (measured: about 1 s); fast hellos |
| CPU spikes on every router after a flap | Area-wide flooding and SPF (measured on a leaf two hops away) | Areas or levels; SPF throttling; BGP for large fabrics |
| One link of many carries a host pair's traffic | Layer-3 hash (measured) | Include ports in the hash |
| One tier balanced, the next tier lopsided | Hash polarisation (computed) | Per-device hash seeds that change the function |
| Latency spikes for small requests | Mice behind an elephant (measured) | Flowlets, adaptive balancing, queues |
| Slow start-up and extra adjacencies | DR election on point-to-point links | `ip ospf network point-to-point` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| OSPF or IS-IS fabric | Fast flooding of announced changes, no per-device ASNs | Area-wide flooding and SPF; harder policy |
| eBGP fabric (RFC 7938) | Contained propagation, policy per hop | Slower detection without BFD; more configuration |
| IGP underlay plus BGP (EVPN) overlay | Each protocol does one job | Two protocols to run (I4) |
| Layer-4 hash | Spreads flows between the same hosts | Fragments and some tunnels lack ports |
| Adaptive load balancing | Handles elephants | Hardware support; reordering risk |

## Production and senior notes

- **Configure fabric links point-to-point** in OSPF and IS-IS.
- **Detection is still the whole story for silent failures.** BFD everywhere it is supported.
- **Check the hash fields and seeds** on every tier; look for polarisation when one tier is balanced and the next is
  not.
- **Watch for elephants** in storage and AI traffic; plain ECMP is a poor fit (I10).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "OSPF converges in 40 seconds." | An announced failure converged in under a second; a silent one took about the dead interval (measured). |
| "BGP is preferred because OSPF is slow." | The reasons are flooding scope, simplicity and policy (RFC 7938). |
| "More paths always mean more bandwidth." | Not for one host pair under a layer-3 hash (measured). |
| "A per-device seed fixes polarisation." | Not if the hash is linear in the seed (computed). |

## Interview section

### Say it out loud (about 60 seconds)

> OSPF and IS-IS flood every router's links to the whole area, and every router runs SPF on the same map. BGP sends
> only best paths, and a router with an alternative stops the change spreading. That, plus TCP transport and per-hop
> policy, is why RFC 7938 fabrics use eBGP. In my lab OSPF converged in under a second when the failing spine could
> still announce its link changes, but a silent failure took about the 40-second dead interval until I added BFD.
> A leaf two hops away reran SPF on every change. ECMP hashes header fields, so with only addresses in the hash, 16
> flows between two hosts used one link. An elephant flow raised the latency of small flows sharing its path by
> about 47 milliseconds. And when two tiers use the same hash, the second tier's choice is decided by the first:
> polarisation, which a seed fixes only if it really changes the function.

### Fundamental

**Q1. What does SPF compute, and when does it run?** Shortest paths from this router to every destination in the
area's database; after any change to the database.

### Senior

**Q2. Why BGP rather than OSPF in large fabrics?** Contained propagation, simpler transport, per-hop policy and
controlled path hunting (RFC 7938); detection is equal with BFD.

**Q3. What is hash polarisation, and how do you fix it?** Correlated hashing across tiers leaving links unused; use
per-device seeds or different fields so each tier's choice is independent.

### Staff

**Q4. A storage cluster sees latency spikes during backups. Network angle?** Backup elephants hashed onto shared
links; check per-link utilisation and queue drops, then adaptive balancing, separate queues, rate-limiting backups,
or more flows per backup.

## One-screen cheat sheet

| | |
|---|---|
| OSPF defaults | hello 10 s, dead 40 s; DR on broadcast links |
| Announced failure | under 1 s (measured) |
| Silent failure | about the dead interval; about 1 s with BFD (measured) |
| Flooding scope | whole area; a leaf two hops away reran SPF (measured) |
| Hash fields | layer-3 hash: 16 flows, one link (measured) |
| Polarisation | same hash: 4 of 16 uplinks; keyed per device: 16 (computed) |
| Elephants | mice on its path ~47 ms vs ~0.3 ms (measured) |

## Self-check

1. Why did the announced failure converge without waiting for the dead interval?
2. Why did appending a seed to CRC-32 not fix polarisation?
3. Two hosts replicate over 16 TCP connections and get one link's bandwidth. Why?

<details markdown="1"><summary>Answers</summary>

1. The spine flooded LSAs that no longer listed its links; SPF's two-way check dropped it as soon as they arrived.
2. CRC is linear: a fixed seed XORs a constant into every hash, which only relabels the buckets.
3. The ECMP hash uses addresses only, so every connection between the pair hashes to the same path.

</details>

## Sources

- RFC 2328, OSPF Version 2. <https://www.rfc-editor.org/rfc/rfc2328>
- RFC 7938, Use of BGP for Routing in Large-Scale Data Centers (section on BGP versus link-state IGPs).
  <https://www.rfc-editor.org/rfc/rfc7938>
- RFC 2992, Analysis of an Equal-Cost Multi-Path Algorithm. <https://www.rfc-editor.org/rfc/rfc2992>
- FRRouting documentation: OSPFv2 (timers, BFD, fast hellos). <https://docs.frrouting.org/en/latest/ospfd.html>
- Linux kernel documentation: `fib_multipath_hash_policy`. <https://docs.kernel.org/networking/ip-sysctl.html>
- Handbook lab: `labs/25-network-fabric/run-i3.sh` with `i3_polar.py`, runs 1 and 2 on 2026-12-06 (FRR 10.6.2 by
  digest).
