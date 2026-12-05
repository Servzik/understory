# Interview bank: network engineering

Entries for Part I: data-centre fabrics, routing, overlays, load balancing, DNS, CDNs, zero trust, firewalls, AI
fabrics and troubleshooting. Answer aloud before opening each block. Tags use the format `track · level · topic`.
Questions worked inside a chapter's interview section are not repeated here.

Numbers marked measured come from the handbook's fabric lab (`labs/25-network-fabric`): FRR routers in Docker with
links shaped to 100 Mbit/s. Use them for their ratios and mechanisms, not as hardware benchmarks.

---

### NE-01 How many spines does a leaf-spine fabric need?

`Network · senior · Clos design`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Deriving the design from port counts instead of reciting a number.

**Strong spoken answer.** One per leaf uplink, because each leaf connects once to every spine. So the leaf's uplink
count and the oversubscription target decide it. A leaf with 48 × 25G down and 8 × 100G up is 1.5:1 with 8 spines
(computed). The spine's port count then caps the number of leaves: 64-port spines, 64 leaves, about 3,000 server ports
in a three-stage fabric. More spines also shrink what one failure costs: losing one of 8 leaves 87.5% of capacity, one
of 2 leaves half, which my two-spine lab showed when throughput fell from about 190 to 95 Mbit/s.

**Follow-up chain.**

1. *And when 64 leaves aren't enough?* Five stages: pods of leaves and spines joined by super-spines.
2. *Why not two big spines?* Each failure halves capacity, and upgrades take half the fabric out.

**Weak answer and red flags.** "Two, for redundancy."

**Chapter:** [I1](../09-network-engineering/01-clos-leaf-spine.md).

</details>

### NE-02 What is oversubscription, and where do you put it?

`Network · fundamental · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Capacity arithmetic and where contention belongs.

**Strong spoken answer.** The ratio of downstream to upstream capacity at a layer: 1,200 Gb/s of server ports over 800
of uplinks is 1.5:1. Traffic within a leaf isn't limited by it; traffic between leaves is. In my lab each leaf had 300
Mbit/s down and 2 × 100 up: eight flows got about 280 Mbit/s within a leaf, and sixteen got about 190 across the
fabric. RFC 7938
recommends putting oversubscription only at the leaf (the ToR), so there is one place to reason about contention. AI
training fabrics are built 1:1 because all-reduce traffic is all east-west.

**Follow-up chain.**

1. *What ratio for general compute?* 2:1 to 3:1 is common; storage and AI clusters go 1:1.

**Weak answer and red flags.** Defining it without saying which traffic it limits.

**Chapter:** [I1](../09-network-engineering/01-clos-leaf-spine.md).

</details>

### NE-03 Why did Clos replace the three-tier core, aggregation and access design?

`Network · senior · Clos design`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** History tied to traffic patterns and protocols.

**Strong spoken answer.** Three-tier was built for north-south traffic and relied on spanning tree, which blocks
redundant links, and on a pair of large core boxes. Traffic became mostly east-west between servers. A Clos fabric
gives every leaf pair the same number of equal-cost paths through identical small switches, uses all of them with
ECMP, scales out by adding spines and leaves, and runs layer 3 to the rack, so a failure takes away a fraction of
capacity rather than a whole aggregation block.

**Follow-up chain.**

1. *What did you give up?* Stretched layer 2 across racks; overlays (VXLAN and EVPN, I4) bring it back where needed.

**Weak answer and red flags.** "Clos is faster."

**Chapter:** [I1](../09-network-engineering/01-clos-leaf-spine.md).

</details>

### NE-04 What is the failure domain of a spine, a leaf and a link?

`Network · senior · reliability`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Reasoning about blast radius.

**Strong spoken answer.** A spine: 1/N of the fabric's capacity, and every flow hashed through it is lost until the
leaves notice. In my lab that was the BGP hold time, about 9 seconds, for the flows on that spine only. A leaf: every
single-homed server under it, which is why racks are a failure domain and why replicas spread across racks or servers
dual-home. A link: one leaf loses 1/N of its uplink capacity. Detection time, not redundancy, decides how much traffic
is lost.

**Follow-up chain.**

1. *How do you cut the 9 seconds?* BFD, or physical link-down detection where the link really goes down (I2, I3).

**Weak answer and red flags.** "It's redundant, so nothing happens."

**Chapter:** [I1](../09-network-engineering/01-clos-leaf-spine.md).

</details>

### NE-05 A single large transfer between two racks gets only one link's bandwidth. Why?

`Network · senior · ECMP`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that ECMP balances flows, not packets.

**Strong spoken answer.** ECMP hashes each flow's 5-tuple onto one path, so packets stay in order. One flow uses one
spine. In my lab one TCP flow got 95 Mbit/s, one 100 Mbit/s path, while sixteen flows got about 190 across two
spines. In one run eight flows all hashed onto the same spine and got 95 between them.
Fixes: more parallel flows (multiple streams), flowlet or packet spraying where the endpoints tolerate reordering, or
fatter links.

**Follow-up chain.**

1. *Why is this worse for AI training?* Few, huge, long-lived flows: hash collisions put two on one link (I10).

**Weak answer and red flags.** "ECMP splits traffic evenly."

**Chapter:** [I1](../09-network-engineering/01-clos-leaf-spine.md).

</details>

### NE-06 Why do all spines share one AS number in an eBGP fabric?

`Network · senior · BGP design`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The RFC 7938 numbering scheme and path hunting.

**Strong spoken answer.** With one ASN on every spine, a route that went leaf to spine can't come back up through
another spine, because the spine would see its own ASN in the path and drop it. That stops "path hunting", where after
a failure routers try ever-longer paths through the fabric before withdrawing. Each leaf gets its own ASN so its routes
are distinguishable. In my lab each leaf sent each spine its whole table, 10 prefixes, and received 7 from each; a
spine discards on arrival any route whose AS path already holds 65000.

**Follow-up chain.**

1. *Why do leaves need `as-path multipath-relax`?* Paths through different spines may have different AS paths in
   larger designs; relax lets them count as equal for ECMP.

**Weak answer and red flags.** "To save AS numbers."

**Chapter:** [I1](../09-network-engineering/01-clos-leaf-spine.md).

</details>

### NE-07 A spine's routing process hangs but its forwarding keeps working. What happens?

`Network · staff · failure modes`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Separating control plane from data plane.

**Strong spoken answer.** The leaves stop hearing keepalives and withdraw the spine's routes when the hold timer
expires, so traffic moves to the other spines and capacity drops, although nothing was dropping packets. In my lab a
frozen routing process cost no probe packets, and the leaves still took the spine out. The opposite case is worse: a
box that stops forwarding but keeps its sessions up blackholes traffic until something notices, so you need data-plane
checks too: BFD, probes across every path, interface error counters.

**Follow-up chain.**

1. *What does graceful restart change?* Neighbours keep forwarding through a restarting router for a while, which
   helps a clean restart and hurts if the data plane is actually dead.

**Weak answer and red flags.** "If BGP is down the box is down."

**Chapter:** [I1](../09-network-engineering/01-clos-leaf-spine.md).

</details>

### NE-08 Size a fabric for 2,000 servers at 25G with 3:1 oversubscription.

`Network · senior · sizing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Back-of-envelope fabric sizing.

**Strong spoken answer.** With 48-port 25G leaves, 2,000 servers need about 42 leaves. Each leaf has 1,200 Gb/s down, so
3:1 needs 400 up: four 100G uplinks, so four spines. Each spine needs a port per leaf, 42, so 64-port spines leave
room to grow to 64 leaves, about 3,000 servers. Losing a spine costs a quarter of the capacity between racks. I'd
check whether six spines are worth it to keep a failure at a sixth (computed).

**Follow-up chain.**

1. *Dual-homed servers?* Double the leaf ports per server or halve the servers per leaf: about 84 leaves, which
   needs bigger spines or five stages.

**Weak answer and red flags.** Not dividing by leaf ports, or forgetting the spine port count.

**Chapter:** [I1](../09-network-engineering/01-clos-leaf-spine.md).

</details>

### NE-09 How does BGP convergence work, and how do you make it faster?

`Network · senior · BGP`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Breaking convergence into phases and knowing which one dominates.

**Strong spoken answer.** Detect the failure, withdraw the routes, let neighbours recompute best paths, and reprogram
forwarding tables. In a fabric the last three take milliseconds; detection is the long part. With only the BGP hold
timer, a spine whose links died cost the flows through it about 9 seconds in my lab. With BFD at FRR's defaults,
300 ms times three, it was about a second. Other levers: link-down detection where the interface really drops,
pre-installed backup paths (ECMP or BGP PIC), and keeping update timers at zero inside the fabric.

**Follow-up chain.**

1. *Why not just set the hold timer to 1 second?* Keepalives are processed by the control plane; under load sessions
   would flap. BFD is lighter and can run in hardware.
2. *What is path hunting?* After a withdrawal, routers try progressively longer alternative paths before giving up;
   the shared spine ASN prevents it in a Clos fabric.

**Weak answer and red flags.** "BGP is just slow."

**Chapter:** [I2](../09-network-engineering/02-bgp.md).

</details>

### NE-10 How do you drain a router with BGP before maintenance?

`Network · senior · operations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Safe change practice in routed networks.

**Strong spoken answer.** Make its paths less preferred while they still work, so traffic moves before anything goes
down. The standard way is the graceful-shutdown community from RFC 8326: in FRR, `bgp graceful-shutdown` re-announces
routes with it, and receivers set local preference to 0. In my lab the leaves switched to the other spine without
losing a probe, and taking the drained spine's links down afterwards lost nothing. Alternatives are AS-path
prepending, MED, or raising local preference elsewhere. Then confirm traffic has moved by counters, not by config,
check the remaining capacity, do the work, undo and confirm ECMP comes back.

**Follow-up chain.**

1. *Peer doesn't honour the community?* Prepend, or configure the inbound policy on the peer.

**Weak answer and red flags.** "Shut the BGP sessions." That is a failure, with loss until neighbours converge.

**Chapter:** [I2](../09-network-engineering/02-bgp.md).

</details>

### NE-11 How does a route leak happen?

`Network · senior · BGP security`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** RFC 7908's taxonomy and the filters that prevent it.

**Strong spoken answer.** A leak is an announcement beyond its intended scope. The classic is a multihomed customer
passing one provider's routes to another, so the second provider sends traffic through the customer. Others: leaking
peer routes, re-originating someone else's prefixes, or announcing internal more-specifics. Usually two mistakes
combine: no outbound filter at the leaker and no inbound filter at its neighbour. In my lab a leaf announcing a /25
of another leaf's subnet pulled that traffic into a blackhole, because longest prefix wins; per-leaf prefix lists on
the spines stopped it.

**Follow-up chain.**

1. *Internet-scale defences?* Customer prefix filters built from IRR data, max-prefix limits, RPKI origin
   validation, peer-lock, and BGP roles (RFC 9234) that mark sessions as customer, peer or provider.

**Weak answer and red flags.** "Someone hacked BGP."

**Chapter:** [I2](../09-network-engineering/02-bgp.md).

</details>

### NE-12 Walk through BGP best-path selection.

`Network · fundamental · BGP`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The decision order and what each step is for.

**Strong spoken answer.** For FRR: highest weight (local to the router), highest local preference (the AS's own
choice of exit), locally originated, shortest AS path, lowest origin, lowest MED (a neighbour's hint, compared within
one neighbouring AS), eBGP over iBGP, lowest IGP cost to the next hop (hot potato), then tie-breakers: oldest
external path, lowest router ID, cluster list, peer address. With multipath, paths equal down to the IGP cost are
all installed. Before any of this the forwarding table does longest-prefix match.

**Follow-up chain.**

1. *How do you make inbound traffic prefer one link?* You can only ask: prepend or MED on the other link, or more
   specific announcements on the preferred one.

**Weak answer and red flags.** Starting with "shortest AS path".

**Chapter:** [I2](../09-network-engineering/02-bgp.md).

</details>

### NE-13 What are BGP communities for?

`Network · senior · BGP`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Using tags for policy at scale.

**Strong spoken answer.** Communities tag routes so policy can act on the tag rather than on prefix lists: where a
route came from (region, customer, peer), and requests to neighbours: don't export, lower my preference, blackhole
this prefix. Well-known ones include no-export and graceful-shutdown; providers publish their own for customers to
steer traffic. In my lab leaf 1 saw spine 1's paths with the graceful-shutdown community and local preference 0, and
moved its traffic off.

**Follow-up chain.**

1. *Large communities?* RFC 8092: three 32-bit fields, so 4-byte ASNs fit.

**Weak answer and red flags.** "Metadata, not used much."

**Chapter:** [I2](../09-network-engineering/02-bgp.md).

</details>

### NE-14 Why route reflectors, and what do they cost?

`Network · senior · iBGP`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** iBGP scaling and its side effects.

**Strong spoken answer.** iBGP doesn't pass routes learned from one iBGP peer to another, so without help every router
needs a session with every other: n(n−1)/2. Route reflectors re-advertise to their clients, so each router needs a
session or two. The cost is visibility: a client sees only the reflector's best path, which can break ECMP, choose
an exit by the reflector's IGP view instead of the client's, and slow failover. Add-path and optimal route
reflection address that. Fabrics avoid it with eBGP everywhere.

**Follow-up chain.**

1. *How do you avoid loops between reflectors?* ORIGINATOR_ID and CLUSTER_LIST attributes.

**Weak answer and red flags.** "They make BGP faster."

**Chapter:** [I2](../09-network-engineering/02-bgp.md).

</details>

### NE-15 Traffic for some servers in one rack went to another rack. How do you find out why?

`Network · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Using longest-prefix match and BGP show commands.

**Strong spoken answer.** Ask the router for the address, not the subnet: `show ip bgp 172.16.4.10` and `ip route get`.
In my lab that showed a /25 from the wrong leaf's AS winning over the right /24, because the longest match wins before
any BGP attribute. Then find who originates it and why, withdraw it, and fix the missing filter that let it through:
the spines should accept only each leaf's own prefixes.

**Follow-up chain.**

1. *How would you catch it before users do?* Alert on new or more-specific prefixes inside your own ranges and on
   prefix counts per peer.

**Weak answer and red flags.** Looking only at the /24 route.

**Chapter:** [I2](../09-network-engineering/02-bgp.md).

</details>

### NE-16 What is BFD, and what are its risks?

`Network · fundamental · convergence`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Fast failure detection and its trade-offs.

**Strong spoken answer.** Bidirectional Forwarding Detection: a lightweight hello between two forwarding planes at
short intervals, declaring the path down after a few missed packets, and telling clients such as BGP or OSPF to drop
the adjacency. FRR's defaults are 300 ms and three misses; in my lab that cut loss after a spine failure from about 9
seconds to about one. The risk is false positives: software BFD on a busy CPU can miss packets and flap sessions, so
aggressive timers belong in hardware, with dampening.

**Follow-up chain.**

1. *Echo mode?* The peer loops packets back through its forwarding plane, testing the data path rather than the
   control plane.

**Weak answer and red flags.** "Set it to 10 ms everywhere."

**Chapter:** [I2](../09-network-engineering/02-bgp.md).

</details>
