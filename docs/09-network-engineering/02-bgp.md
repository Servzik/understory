# I2 BGP

**Reading time:** 35 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [I1](01-clos-leaf-spine.md) (the fabric), [A10](../01-foundations/10-ip-routing-nat.md) (routing
tables).

**Progress**

- [ ] I can explain BGP sessions, path attributes and the best-path order
- [ ] I can use communities, local preference and filters to steer and protect routing
- [ ] I can explain how BGP converges after a failure, and what makes it faster
- [ ] I can drain a device with BGP and explain how a route leak happens

## Why this exists

BGP carries the internet's routes and, since RFC 7938, most large data-centre fabrics too. Interviewers ask three
things: "How does a route leak happen?", "How do you drain a device with BGP?" and "How does convergence work?" This
chapter answers them on the I1 fabric (FRR 10.6.2 in Docker): it measures convergence with and without BFD, drains a
spine with the graceful-shutdown community, and lets a leaf hijack another leaf's servers with a more-specific route
until filters stop it. Lab: `labs/25-network-fabric/run-i2.sh`, runs 1 and 2 on 2026-12-05, 8/8 checks each.

## Mental model

```text
 session      TCP 179 between two speakers; OPEN, then UPDATEs (announce/withdraw), KEEPALIVEs; hold timer
 route        prefix + attributes: AS_PATH, NEXT_HOP, LOCAL_PREF, MED, ORIGIN, COMMUNITIES
 decision     per prefix, compare paths in a fixed order; best path (and equal ones, with multipath) to the FIB
 policy       inbound and outbound filters and route maps change what is accepted, sent and preferred
 convergence  detect (link, BFD, hold timer) → withdraw/announce → recompute → reprogram the FIB
```

## How it actually works

### Sessions and messages (documentation)

Two BGP speakers open a TCP session on port 179 and exchange OPEN messages (AS number, router ID, hold time,
capabilities such as address families). After that, UPDATE messages announce prefixes with their attributes or
withdraw them, and KEEPALIVEs prove the peer is alive. If no message arrives within the hold time, the session is torn
down and every route learned over it is withdrawn. eBGP runs between different AS numbers; iBGP inside one AS, where
routes learned from one iBGP peer are not passed to another, hence full meshes or route reflectors.

In the lab fabric FRR's `datacenter` defaults negotiated a 3-second keepalive and a 9-second hold time (measured in
I1); FRR's traditional default is 60 and 180 seconds (documentation).

### Choosing a path (documentation)

For each prefix FRR compares paths in this order, stopping at the first difference: weight (local to the router),
local preference, locally originated, AS-path length, origin, MED (between paths from the same neighbouring AS),
eBGP over iBGP, IGP cost to the next hop, then tie-breakers (oldest external path, router ID, cluster list, peer
address). With multipath enabled, paths still equal after the IGP-cost step are all installed: the ECMP of I1.
Longest-prefix match happens before any of this, in the forwarding table: a /25 beats a /24 whatever its attributes.

### Communities and policy (documentation, measured)

A community is a tag on a route (`65000:100`, or well-known values such as `no-export`). Operators use them to mark
where a route came from and to ask neighbours to act on it: lower its preference, do not export it, blackhole it.
RFC 8326 defines `GRACEFUL_SHUTDOWN` (65535:0): routes carrying it should get the lowest preference. FRR's `bgp
graceful-shutdown` re-announces a router's routes with that community, and FRR receivers apply it automatically by
setting local preference to 0; other stacks need an inbound policy (documentation).

### Convergence (measured)

After a failure: detection, then the detecting router withdraws the routes and its neighbours recompute and
reprogram their forwarding tables. In a fabric the second half takes milliseconds; detection dominates. Spine 1's
links went down while 32 UDP flows (16 source ports from each of two hosts) probed the fabric:

| Spine 1's links go down | Leaf 1 at one next hop after | Flows with loss | Longest loss on one flow |
|---|---|---|---|
| With BFD (FRR defaults: 300 ms intervals, multiplier 3) | 0.91 and 0.80 s | 14 and 14 of 32 | 0.88 and 1.0 s |
| Without BFD (BGP hold timer, 9 s) | 7.2 and 8.8 s | 14 and 14 of 32 | 9.1 and 9.0 s |

BFD (bidirectional forwarding detection) sends small packets every 300 ms and declares the path down after three
missed ones, 900 ms, independently of BGP; BGP then drops the session at once. The loss matched: about a second with
BFD, about the hold time without. On real hardware BFD often runs in the line card at 50 ms or less. Where a cable cut
takes the interface down, FRR's `bgp fast-external-failover` (on by default) drops the session immediately.

### Draining a device (measured)

Before maintenance you move traffic off a device gracefully instead of letting the failure detection above do it.
Running `bgp graceful-shutdown` on spine 1 made it re-announce its routes with the community; leaf 1 then held both
paths to leaf 4's LAN but marked spine 1's with `localpref 0` and `Community: graceful-shutdown`, chose spine 2's
and installed a single next hop, 6.6 and 5.8 s after the command was issued (measured, including about a second of
`docker exec`). No probe was lost while traffic moved (0 of 48,000 in both runs), and when spine 1's links then went down, nothing was lost either. Undoing it (`no bgp graceful-shutdown`)
brought spine 1 back into the ECMP set.

Other ways to drain: AS-path prepending on the device's announcements (works with any peer), lowering MED, raising
the local preference of the alternatives, or shutting sessions one at a time. Whatever the method, check that the
alternatives can carry the load first: draining one of two spines halves capacity (I1).

### Route leaks and hijacks (documentation, measured)

RFC 7908 defines a route leak as an announcement that goes beyond its intended scope, and lists types: a customer
passing one provider's routes to another (a "hairpin"), leaking peer routes, re-originating someone else's prefixes,
and accidentally announcing internal or more-specific prefixes. The usual cause is a missing or wrong outbound
filter at the leaker plus a missing inbound filter at its neighbour.

The lab reproduced the more-specific case. Leaf 3 originated 172.16.4.0/25, half of leaf 4's /24, pointing at a
blackhole. Every other leaf learned the /25 through both spines, and longest-prefix match sent host 1's traffic for
172.16.4.10 to leaf 3: 0 ping replies of 5 in both runs. Prefix lists on the spines that accept only each leaf's own
/24 and loopback dropped the /25, and host 4 answered again (5 of 5 in both runs). The spines' session table showed 2
prefixes accepted from each leaf before and after the filters: the same-AS design of I1 already discards everything
else a leaf sends back.

On the internet the defences are the same in spirit: prefix filters per customer, maximum-prefix limits, RPKI origin
validation (a signed statement of which AS may originate a prefix, and how specific), and peer-lock style filters
that refuse a large network's routes from anyone but that network.

### Route reflectors and iBGP (documentation)

iBGP speakers do not pass iBGP-learned routes to other iBGP peers, so an AS needs a full mesh, n(n−1)/2 sessions, or
route reflectors that re-advertise to their clients. Reflectors hide paths: each client sees only the reflector's
best path unless add-path is used, which can break ECMP and slow failover. Data-centre fabrics avoid the problem by
running eBGP everywhere (I1).

## Hands-on

```bash
bash labs/25-network-fabric/run-i2.sh     # Docker; about 12 minutes on Docker Desktop for Windows
```

Exercises:

1. Drain spine 1 with AS-path prepending instead (`route-map PREPEND permit 10` / `set as-path prepend 65000 65000`
   outbound to each leaf). Does the result differ from graceful shutdown?
2. Set BFD to 100 ms × 3 with a profile. Predict the loss, then measure.
3. Replace the spines' prefix lists with a `maximum-prefix 2` limit. What happens to leaf 3's session?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Seconds of loss after a device fails | Detection by hold timer (measured: about 9 s) | BFD (measured: about 1 s); link-down detection |
| Traffic for some servers goes to the wrong rack | A more-specific announcement elsewhere (measured) | `show ip bgp <address>`; inbound prefix filters |
| Internet-scale outage from a customer | Route leak: customer re-announces provider routes | Customer prefix filters, max-prefix, RPKI, peer-lock |
| Maintenance causes loss | Device taken down without a drain | Graceful shutdown or prepending first (measured: zero loss) |
| Uneven or no ECMP | Different AS paths without multipath-relax, or route reflectors hiding paths | `bgp bestpath as-path multipath-relax`; add-path |
| Sessions flap under load | Hold timer too short for a busy control plane | Longer timers plus BFD in hardware |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| eBGP everywhere (RFC 7938) | Simple, one protocol, per-hop policy | Many ASNs; no IGP for next hops |
| OSPF or IS-IS underlay with iBGP | Fast IGP convergence, familiar | Flooding domain size; two protocols (I3) |
| BFD | Detection in under a second, loss of about one (measured) | False positives under CPU load if run in software |
| Short BGP timers | No extra protocol | Seconds, not milliseconds; more keepalive load |
| Graceful shutdown | Standard, zero loss (measured) | Receivers must honour it |
| Prepending | Works with any peer | Coarse; others may ignore it on the internet |

## Production and senior notes

- **Filter every session in both directions.** Accept only what a peer may announce; send only what you mean to.
- **Drain before work, verify after.** Graceful shutdown or prepending, check traffic has moved, then work; undo and
  verify ECMP returns.
- **Detection time is a design parameter.** Pick BFD intervals the hardware can sustain.
- **Monitor the control plane:** session state, prefix counts per peer against expectations, and changes in best
  paths for critical prefixes.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "BGP is slow to converge." | Detection is slow by default; with BFD the fabric moved in about a second (measured). |
| "Local preference decides everything." | Longest-prefix match comes first: a /25 beat the /24 (measured). |
| "Route leaks are attacks." | Most are configuration mistakes plus missing filters on the receiving side. |
| "Draining means shutting the session." | That is a failure with loss; graceful shutdown moved traffic first (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> BGP routers keep TCP sessions, exchange routes with attributes, and pick a best path per prefix: local preference,
> AS-path length, origin, MED, eBGP over iBGP, IGP cost, then tie-breakers, with equal paths used for ECMP.
> Convergence is detection plus propagation, and detection dominates: in a small FRR fabric, a spine whose links died
> cost the flows through it about 9 seconds with the BGP hold timer and about one second with BFD. To drain a device
> I announce its routes with the graceful-shutdown community or prepend, check traffic has moved, then work. In the
> lab the drain lost nothing. A route leak is an announcement beyond its intended scope, usually a missing filter on
> both sides. I made one leaf announce a /25 of another leaf's subnet: longest-prefix match sent the traffic into a
> blackhole until prefix lists on the spines dropped it.

### Fundamental

**Q1. What does the hold timer do?** If no keepalive or update arrives within it, the session is torn down and its
routes withdrawn. It bounds detection when nothing else notices a failure.

### Senior

**Q2. How do you drain a device with BGP?** Graceful-shutdown community or AS-path prepend on its announcements (or
MED, or local preference on neighbours), confirm traffic has moved, do the work, undo, confirm ECMP returns.

**Q3. How does a route leak happen and how do you stop it?** Someone announces routes beyond their intended scope,
often more-specifics or one provider's routes to another, and the neighbour accepts them. Prefix filters, max-prefix,
RPKI origin validation and peer-lock on the receiving side.

### Staff

**Q4. Design BGP for a multi-region network.** eBGP fabrics per site, a backbone with clear communities for origin
and region, policy written as code and tested, prefix filters and max-prefix on every external session, RPKI, BFD on
internal links, graceful shutdown in every maintenance runbook, and alerting on prefix-count and best-path changes.

## One-screen cheat sheet

| | |
|---|---|
| Session | TCP 179; OPEN, UPDATE, KEEPALIVE; hold timer (DC profile 3/9 s; traditional 60/180) |
| Best path | weight, local pref, local, AS path, origin, MED, eBGP>iBGP, IGP cost, tie-breakers |
| Before all that | longest-prefix match in the FIB |
| Convergence | BFD about 1 s, hold timer about 9 s of loss (measured) |
| Drain | `bgp graceful-shutdown` (RFC 8326): localpref 0 at receivers, zero loss (measured) |
| Leak | beyond intended scope (RFC 7908); more-specific hijack measured; fix with inbound filters |
| iBGP | full mesh or route reflectors; reflectors hide paths |

## Self-check

1. Why does BFD shorten convergence when BGP already has keepalives?
2. Leaf 1 had two paths to 172.16.4.0/24 with equal attributes and still sent traffic for 172.16.4.10 to leaf 3. Why?
3. Why did draining spine 1 lose nothing while failing it lost seconds?

<details markdown="1"><summary>Answers</summary>

1. BFD runs at hundreds of milliseconds (or less, in hardware) with a small multiplier; BGP keepalives run at seconds
   with a hold time of three keepalives. BFD tells BGP to drop the session at once.
2. Leaf 3's /25 is more specific than the /24, and the forwarding table uses the longest match before any BGP
   attribute matters.
3. With the drain, both paths kept forwarding while leaf 1 switched to spine 2; with the failure, flows kept going
   to spine 1 until detection.

</details>

## Sources

- RFC 4271, A Border Gateway Protocol 4 (BGP-4). <https://www.rfc-editor.org/rfc/rfc4271>
- RFC 7908, Problem Definition and Classification of BGP Route Leaks. <https://www.rfc-editor.org/rfc/rfc7908>
- RFC 8326, Graceful BGP Session Shutdown. <https://www.rfc-editor.org/rfc/rfc8326>
- RFC 5880, Bidirectional Forwarding Detection. <https://www.rfc-editor.org/rfc/rfc5880>
- FRRouting documentation: BGP (route selection, graceful shutdown, fast external failover) and BFD (defaults).
  <https://docs.frrouting.org/en/latest/bgp.html>, <https://docs.frrouting.org/en/latest/bfd.html>
- Handbook lab: `labs/25-network-fabric/run-i2.sh`, runs 1 and 2 on 2026-12-05 (FRR 10.6.2 by digest).
