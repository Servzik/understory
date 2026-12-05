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

### NE-17 Why do large data-centre fabrics run BGP rather than OSPF?

`Network · senior · routing design`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the real trade-offs, not "BGP scales".

**Strong spoken answer.** RFC 7938's reasons: a link-state protocol floods every change to the whole area and every
router reruns SPF, while BGP only propagates best-path changes and masks a failure as soon as an alternative exists;
BGP rides on TCP, with a simpler state machine than adjacencies and flooding; per-hop policy is natural; and the
shared spine ASN stops unwanted long paths that a single flooding domain can pick up. In my lab a spine link failure
made a leaf two hops away rerun SPF. OSPF or IS-IS remain fine for smaller fabrics and as underlays for iBGP or EVPN.

**Follow-up chain.**

1. *And convergence?* Both are dominated by detection. In my lab a silent spine failure cut flows for about 33
   seconds under OSPF's default 40-second dead interval, against about 9 with BGP's data-centre timers; BFD brought
   both to under a second or about one.

**Weak answer and red flags.** "OSPF can't do ECMP." It can.

**Chapter:** [I3](../09-network-engineering/03-ospf-isis-ecmp.md).

</details>

### NE-18 What is ECMP hash polarisation?

`Network · senior · ECMP`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Correlated hashing across stages.

**Strong spoken answer.** When consecutive tiers use the same hash function on the same fields, the second tier's
choice is determined by the first: a spine only receives flows whose hash already picked it, so it sends them all up
the same link. In my simulation of a four-way two-stage fabric, one hash everywhere used 4 of 16 spine uplinks.
Per-device seeds fix it only if they change the function: appending a seed to a CRC, which is linear, still used 4;
a keyed non-linear hash used all 16. Vendors expose hash seeds and field selection for this reason.

**Follow-up chain.**

1. *How would you spot it?* Uneven utilisation on one tier's uplinks while the tier below is balanced.

**Weak answer and red flags.** Confusing it with a single elephant flow.

**Chapter:** [I3](../09-network-engineering/03-ospf-isis-ecmp.md).

</details>

### NE-19 What are elephant flows, and why do they hurt?

`Network · senior · traffic engineering`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Flow-size mix and its effect on ECMP and latency.

**Strong spoken answer.** A few long, high-throughput flows (backups, replication, training traffic) among many
short "mice". ECMP places flows by hash without knowing their size, so an elephant fills one path and every mouse
hashed onto it queues behind it. In my lab an elephant on one 100 Mbit/s uplink raised the round-trip time of the
mice sharing its path by tens of milliseconds while mice on the other path stayed under a millisecond. Fixes:
flowlet switching, adaptive or congestion-aware load balancing, separate queues, or splitting elephants into many
flows.

**Follow-up chain.**

1. *Why are AI clusters worse?* Collective communication is almost all elephants, synchronised (I10).

**Weak answer and red flags.** "Add bandwidth."

**Chapter:** [I3](../09-network-engineering/03-ospf-isis-ecmp.md).

</details>

### NE-20 Explain OSPF areas and why they exist.

`Network · fundamental · OSPF`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Link-state scaling.

**Strong spoken answer.** Within an area every router has the same link-state database and runs SPF on it, so every
change floods across the area. Areas bound that: area border routers summarise into the backbone, area 0, so a change
inside one area doesn't make routers elsewhere recompute their topology, only update summaries. Stub and NSSA areas
cut external routes further. The cost is less optimal routing across areas and more design work.

**Follow-up chain.**

1. *IS-IS equivalent?* Levels: level 1 within an area, level 2 for the backbone; IS-IS runs directly on layer 2, not
   on IP.

**Weak answer and red flags.** "Areas are for security."

**Chapter:** [I3](../09-network-engineering/03-ospf-isis-ecmp.md).

</details>

### NE-21 OSPF vs IS-IS: when would you choose each?

`Network · senior · IGP`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Practical knowledge of both link-state protocols.

**Strong spoken answer.** Both are link-state with SPF. IS-IS runs directly over layer 2 with TLVs, so new address
families and features are added as new TLVs; it handles IPv4 and IPv6 in one instance and is the usual choice in
large service-provider cores. OSPF runs over IP, needs OSPFv3 for IPv6, and is more common in enterprises. In a data
centre either works as an underlay; at large scale many skip both for eBGP.

**Follow-up chain.**

1. *What is a DR?* On broadcast segments OSPF elects a designated router to reduce adjacencies; point-to-point links
   skip it, which is why fabric links are usually configured point-to-point.

**Weak answer and red flags.** "IS-IS is legacy."

**Chapter:** [I3](../09-network-engineering/03-ospf-isis-ecmp.md).

</details>

### NE-22 How does ECMP choose a path, and what happens when a path is added or removed?

`Network · fundamental · ECMP`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Hash-based selection and disruption.

**Strong spoken answer.** The router hashes header fields, usually the 5-tuple, and maps the result to one of the
equal-cost next hops, so a flow stays on one path and in order. With a plain modulo, changing the number of next hops
remaps most flows; hash-threshold and resilient (consistent) hashing remap only the flows of the changed path, as RFC
2992 discusses. Which fields go into the hash matters: with Linux's layer-3 hash, 16 flows between the same two hosts
all took one path in my lab and got one link's 95 Mbit/s.

**Follow-up chain.**

1. *Why does remapping matter?* Moved TCP flows reorder, and flows through stateful devices or load balancers break.

**Weak answer and red flags.** "Round-robin per packet."

**Chapter:** [I3](../09-network-engineering/03-ospf-isis-ecmp.md).

</details>

### NE-23 How do you make OSPF converge faster?

`Network · senior · convergence`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Detection, SPF and FIB timers.

**Strong spoken answer.** Detection first: the default dead interval is 40 seconds; a silent spine failure cut flows
for about 33 seconds in my lab, while a failure the spine could still announce converged in under 0.1 s. BFD brought the silent case to under a second. Alternatives are sub-second hellos (FRR's
`dead-interval minimal hello-multiplier`) and point-to-point network types so links don't wait for DR elections.
Then SPF and LSA throttling timers, incremental SPF, and pre-computed backups (loop-free alternates) so the FIB
switches before SPF finishes.

**Follow-up chain.**

1. *Risk of aggressive timers?* Flapping and CPU load; throttle SPF with exponential back-off.

**Weak answer and red flags.** "Lower the hello timer to 1 second" with no mention of detection versus computation.

**Chapter:** [I3](../09-network-engineering/03-ospf-isis-ecmp.md).

</details>

### NE-24 Unequal-cost or weighted multipath: when is it needed?

`Network · staff · traffic engineering`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Going beyond equal-cost hashing.

**Strong spoken answer.** ECMP splits flows equally across equal paths. After a partial failure, say a spine losing
half its links to one leaf, equal splitting overloads the weaker path. Weighted ECMP (for example BGP's link-bandwidth
community, or controller-set weights) splits in proportion to capacity. WAN traffic engineering goes further with
explicit paths (RSVP-TE, segment routing) and central controllers.

**Follow-up chain.**

1. *How does Linux do it?* Nexthop weights in a multipath route (`nexthop via X weight 2`).

**Weak answer and red flags.** "Just add more links."

**Chapter:** [I3](../09-network-engineering/03-ospf-isis-ecmp.md).

</details>

### NE-25 Why EVPN rather than flood-and-learn VXLAN?

`Network · senior · overlays`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Control-plane versus data-plane learning.

**Strong spoken answer.** Flood-and-learn needs a static list of every other VTEP on every VTEP, n times n minus one
entries, floods unknown traffic to all of them and learns MACs from what arrives. EVPN uses BGP: type-3 routes
announce VTEPs per VNI, so flood lists build themselves, and type-2 routes carry MACs and IPs, so forwarding tables are
filled from the control plane. In my lab a leaf built its flood list from two type-3 routes with no static entries and
installed remote tenant MACs as `extern_learn` entries. EVPN also brings MAC mobility, ARP suppression, multihoming
and type-5 routing.

**Follow-up chain.**

1. *What is ingress replication?* The source VTEP copies BUM traffic to each VTEP in the flood list, instead of
   using underlay multicast.

**Weak answer and red flags.** "EVPN is faster."

**Chapter:** [I4](../09-network-engineering/04-vxlan-evpn-sdn.md).

</details>

### NE-26 What does an overlay cost in MTU, and how do you handle it?

`Network · senior · overlays`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Encapsulation overhead and MTU black holes.

**Strong spoken answer.** VXLAN over IPv4 adds 50 bytes. On a 1,500-byte underlay a tenant can send 1,450-byte
packets; in my lab the first 1,451-byte packet with DF set was dropped, the VTEP sent back "fragmentation needed", and
the sender then refused larger packets with a learned path MTU of 1,450. If ICMP is filtered, big packets just vanish.
So: jumbo frames in the underlay (9,000 or more) so tenants keep 1,500, or a 1,450 tenant MTU plus TCP MSS clamping,
and DF probes to verify.

**Follow-up chain.**

1. *Why not let routers fragment?* RFC 7348 forbids VTEPs to; fragments cost CPU and are often dropped.

**Weak answer and red flags.** "Fragmentation handles it."

**Chapter:** [I4](../09-network-engineering/04-vxlan-evpn-sdn.md).

</details>

### NE-27 What can the underlay see of overlay traffic?

`Network · senior · visibility`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Troubleshooting across two layers.

**Strong spoken answer.** Only tunnels: UDP 4789 between VTEP loopbacks, plus the VNI. A capture on my lab's spines
showed loopback-to-loopback VXLAN; tenant addresses appear only if a tool decodes VXLAN, which tcpdump does. Flow
logs, ACLs and ECMP hashing on the underlay act on outer headers, so the outer UDP source port carries a hash of the
inner flow for entropy. You need VNI-to-tenant mapping, overlay-aware monitoring and the VTEP's own counters.

**Follow-up chain.**

1. *Did the entropy spread traffic in your lab?* Across switches that hash the outer header it would; the sending
   Linux VTEP itself sent about 99% of one VTEP pair's packets over one spine, apparently from a cached route.

**Weak answer and red flags.** "The network can see everything."

**Chapter:** [I4](../09-network-engineering/04-vxlan-evpn-sdn.md).

</details>

### NE-28 How does EVPN handle a virtual machine moving between racks?

`Network · senior · EVPN`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** MAC mobility.

**Strong spoken answer.** The new leaf learns the MAC locally when the host sends a frame and advertises a type-2 route
with a higher sequence number in the MAC mobility extended community; every VTEP prefers the higher sequence and
repoints the MAC. In my lab a tenant host moved from leaf 4 to leaf 2 with the same MAC and IP; leaf 1 repointed it
about 4 seconds later (including tooling delays), FRR showed the remote sequence as 3, and pings worked again. If a MAC
flips back and forth too often, EVPN declares a duplicate and freezes it.

**Follow-up chain.**

1. *Why must the host speak first?* The new leaf learns it from a frame; hypervisors send a gratuitous ARP or RARP
   after migration for this reason.

**Weak answer and red flags.** "BGP reconverges."

**Chapter:** [I4](../09-network-engineering/04-vxlan-evpn-sdn.md).

</details>

### NE-29 What are EVPN route types 2, 3 and 5 for?

`Network · fundamental · EVPN`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** EVPN vocabulary.

**Strong spoken answer.** Type 2, MAC/IP advertisement: a MAC, optionally with its IP, behind a VTEP, used for
forwarding and ARP suppression. Type 3, inclusive multicast: "I am a VTEP for this VNI", used to build the BUM flood
list. Type 5, IP prefix: a prefix in a tenant VRF, for routing between subnets and to external networks. Types 1 and 4
serve multihoming: auto-discovery and designated-forwarder election.

**Follow-up chain.**

1. *What carries the VNI and VRF?* Route targets and the label field; the RD keeps routes from different VTEPs
   distinct.

**Weak answer and red flags.** Not knowing type 3 builds the flood list.

**Chapter:** [I4](../09-network-engineering/04-vxlan-evpn-sdn.md).

</details>

### NE-30 Controller-based SDN or BGP EVPN?

`Network · staff · architecture`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Centralised against distributed control planes.

**Strong spoken answer.** A controller gives one place for policy and a global view, and can program hypervisor
switches directly; cloud VPCs work this way. But it is a dependency for every change, has to scale and survive
partitions, and often ties you to a vendor. EVPN is a standard, distributed protocol that keeps forwarding if
management fails and interoperates across vendors. Many networks combine them: EVPN in the fabric, a controller or
intent system generating its configuration.

**Follow-up chain.**

1. *What happens to a controller-based network when the controller is down?* Existing state usually keeps
   forwarding; new workloads and changes stop.

**Weak answer and red flags.** "SDN replaces routing protocols."

**Chapter:** [I4](../09-network-engineering/04-vxlan-evpn-sdn.md).

</details>

### NE-31 How do connections survive the failure of an L4 load balancer?

`Network · senior · load balancing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The Maglev design: consistent hashing over connection state.

**Strong spoken answer.** The routers' ECMP moves the failed balancer's flows to the others, which never saw those
connections. They survive if every balancer computes the same backend from the same consistent hash of the 5-tuple
and forwards mid-connection packets rather than dropping them; connection tables just cover backend changes. I tested
it with IPVS's Maglev scheduler: nine connections moved to a second balancer and all nine continued on the same
backends. With the default that only accepts SYNs, all nine were reset; with round robin on the new balancer, most
broke.

**Follow-up chain.**

1. *What about backend changes?* Consistent hashing keeps most flows; connection tables or draining protect the
   rest.

**Weak answer and red flags.** "Use an active-passive pair and sync the state." It works at small scale only.

**Chapter:** [I5](../09-network-engineering/05-load-balancer-internals.md).

</details>

### NE-32 Why use direct server return?

`Network · senior · load balancing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Asymmetric traffic and balancer capacity.

**Strong spoken answer.** Responses are usually much bigger than requests. With DSR the balancer forwards only the
inbound packets, rewriting the destination MAC or tunnelling, and the backend replies to the client directly from the
VIP. For a 50 MB download in my lab the balancer carried about 100 MB with NAT and a few tens of kilobytes with DSR.
Costs: backends must hold the VIP on loopback without answering ARP for it, the balancer can't do L7 work or see
responses, and plain DR needs layer-2 adjacency.

**Follow-up chain.**

1. *How do you health-check DSR backends?* Separately, from the balancer or a checker, since response traffic is
   invisible.

**Weak answer and red flags.** "DSR is faster" without saying why.

**Chapter:** [I5](../09-network-engineering/05-load-balancer-internals.md).

</details>

### NE-33 Explain Maglev hashing.

`Network · senior · algorithms`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Consistent hashing trade-offs.

**Strong spoken answer.** Each backend gets a permutation of a prime-sized lookup table from an offset and a skip
derived from its name; backends take turns taking their next preferred free slot until the table is full. A flow's
hash indexes the table. Each backend owns almost exactly M/N slots, so balance is near perfect, and when one
backend goes, most slots keep their owner. In my simulation with 100 backends Maglev moved 1.6% of flows against a 1%
minimum, hash mod N moved 99%, and a 100-virtual-node ring moved 1.1% but its busiest backend got 29% more than the
mean.

**Follow-up chain.**

1. *Why a prime table size?* So every skip value generates a full permutation of the slots.

**Weak answer and red flags.** "It's a hash ring."

**Chapter:** [I5](../09-network-engineering/05-load-balancer-internals.md).

</details>

### NE-34 All traffic from one office goes to a single backend. Why?

`Network · fundamental · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Hash inputs and NAT.

**Strong spoken answer.** The balancer hashes on the source address only, and the whole office is behind one NAT
address. IPVS's Maglev scheduler does exactly that by default: in my lab 300 connections from one client all went to
one backend; with the `mh-port` flag they spread over all three. Fix the hash inputs, or balance at L7 where the
client is identifiable.

**Follow-up chain.**

1. *Why would anyone hash on source only?* Session affinity without cookies, and it keeps working across connections.

**Weak answer and red flags.** "The backend is faster."

**Chapter:** [I5](../09-network-engineering/05-load-balancer-internals.md).

</details>

### NE-35 L4 or L7 load balancing?

`Network · senior · architecture`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Placing each layer where it belongs.

**Strong spoken answer.** L4 balancers forward packets by the 5-tuple: very fast, stateless with consistent hashing,
and with DSR they never carry responses; they can't route by URL, terminate TLS or retry. L7 proxies terminate
connections and can do all of that, at a CPU cost per request. Large systems layer them: ECMP to L4 balancers, L4 to a
fleet of L7 proxies, proxies to services. In Kubernetes, kube-proxy (iptables, IPVS or eBPF) is the L4 layer and
ingress or Gateway controllers are L7.

**Follow-up chain.**

1. *Where does TLS terminate?* At the L7 tier, or pass through L4 to backends that terminate it themselves.

**Weak answer and red flags.** "Always use L7."

**Chapter:** [I5](../09-network-engineering/05-load-balancer-internals.md).

</details>

### NE-36 How do you make DNS survive a region loss?

`Network · senior · DNS`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Where DNS state lives and how long caches carry you.

**Strong spoken answer.** Authoritative servers in several regions and networks, anycast, ideally two providers, so the
zone stays answerable. Resolvers in every region with serve-stale, so cached names keep answering if authoritatives
become unreachable. In my lab, with both authoritative servers gone, a resolver without serve-stale stopped answering
as soon as the 20-second TTL expired, while one with serve-stale kept answering at TTL 0; names nobody had cached
failed either way. Then health-checked records steer traffic away from the lost region.

**Follow-up chain.**

1. *Why two providers?* A provider outage or a mistaken push takes out every zone it hosts.

**Weak answer and red flags.** "DNS is highly available by design."

**Chapter:** [I6](../09-network-engineering/06-dns-at-scale.md).

</details>

### NE-37 What is your TTL strategy?

`Network · senior · DNS`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Trade-offs behind one number.

**Strong spoken answer.** TTL is failover time against query load and outage tolerance. In my lab clients behind a
resolver kept a changed record's old answer for 16 of its 20 seconds. I use 30 to 60 seconds for names used for
failover or steering, hours for stable names and NS records, and I lower a TTL one full old-TTL period before a
planned change, then raise it again after.

**Follow-up chain.**

1. *Why not 5 seconds everywhere?* Query load on resolvers and authoritatives, more dependence on DNS uptime, and
   many clients enforce minimums anyway.

**Weak answer and red flags.** "Changes propagate in a few minutes."

**Chapter:** [I6](../09-network-engineering/06-dns-at-scale.md).

</details>

### NE-38 A record was created but some clients still get NXDOMAIN. Why?

`Network · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Negative caching.

**Strong spoken answer.** Someone queried the name before it existed and resolvers cached the NXDOMAIN for the
negative TTL, min of the SOA record's TTL and its minimum field, as the server sent it. In my lab, with an SOA TTL of
3600 and a minimum of 15, the server sent the SOA with TTL 3600 and the resolver cached the NXDOMAIN for about an
hour; with the SOA TTL at 15, the new name appeared after 15 seconds. Fix the SOA values, flush the resolver caches
you control, and stop deployment scripts polling before creating.

**Follow-up chain.**

1. *How do you check?* Query the resolver and read the SOA TTL in the authority section of its NXDOMAIN.

**Weak answer and red flags.** "Propagation delay."

**Chapter:** [I6](../09-network-engineering/06-dns-at-scale.md).

</details>

### NE-39 Authoritative or recursive DNS: what's the difference, and who runs which?

`Network · fundamental · DNS`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** DNS architecture basics.

**Strong spoken answer.** Authoritative servers answer for zones they hold; recursive resolvers answer clients by
walking from the root down and caching. Companies usually buy authoritative service from providers with global
anycast and run or rent recursive resolvers close to their clients, plus node-local caches in Kubernetes. They
secure resolvers with DNSSEC validation and rate limits, and keep them away from the internet as open resolvers.

**Follow-up chain.**

1. *What did one authoritative server failing cost in your lab?* Two of twenty lookups took about 2 seconds; none
   failed.

**Weak answer and red flags.** Mixing the two roles.

**Chapter:** [I6](../09-network-engineering/06-dns-at-scale.md).

</details>

### NE-40 What is split-horizon DNS, and what goes wrong with it?

`Network · senior · DNS`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Views and their failure modes.

**Strong spoken answer.** The same name answers differently by who asks: internal clients get private addresses, the
internet public ones. It's done with views, separate internal zones such as cloud private hosted zones, or resolver
policy. It goes wrong when answers leak between views, when laptops move between networks with cached answers, and
when engineers debug from the wrong view. Keep separate resolvers per view and document which one each network uses.

**Follow-up chain.**

1. *Alternative?* Distinct internal names (an internal subdomain) avoid most of the confusion.

**Weak answer and red flags.** Not knowing it exists.

**Chapter:** [I6](../09-network-engineering/06-dns-at-scale.md).

</details>

### NE-41 Anycast or DNS-based steering for a CDN?

`Network · senior · CDN`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Trade-offs between two steering mechanisms.

**Strong spoken answer.** DNS steering answers each resolver with a chosen PoP: fine control and capacity awareness,
but decisions are per resolver and changes wait for TTLs. Anycast announces the same prefix everywhere and lets BGP
deliver: failover in seconds and DDoS absorption, but BGP policy decides where users land and route changes can move
live connections. In my lab one client's connections split between two anycast PoPs on equal-cost paths. Most large
CDNs use both: anycast at the edge and for DNS, DNS steering between groups of PoPs.

**Follow-up chain.**

1. *How do you control an anycast PoP's load?* Prepend or withdraw towards some peers, use communities, or move users
   with DNS.

**Weak answer and red flags.** "Anycast always picks the nearest PoP."

**Chapter:** [I7](../09-network-engineering/07-cdn-anycast.md).

</details>

### NE-42 How do you drain an anycast PoP?

`Network · senior · operations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that a withdrawal is not graceful for TCP.

**Strong spoken answer.** Not by just withdrawing the route: in my lab that reset every connection that was on the
PoP, because the next PoP had no state for them. Steer new traffic away first, with DNS or by prepending, stop
accepting new connections at the PoP, let existing ones finish or reconnect at the application level, then withdraw,
do the work, restore and watch. Make sure the other PoPs have capacity and warm caches.

**Follow-up chain.**

1. *How do QUIC or long-lived connections change this?* QUIC can migrate, but the server side still needs state;
   long sessions need shared state or tolerance for reconnects.

**Weak answer and red flags.** "Withdraw the BGP route; traffic shifts instantly."

**Chapter:** [I7](../09-network-engineering/07-cdn-anycast.md).

</details>

### NE-43 Some users of an anycast service time out while others are fine. Why?

`Network · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Health-tied announcements.

**Strong spoken answer.** One PoP is announcing the route while its service is broken, so everyone whose traffic routes
there fails. I reproduced it: a PoP's service died, its leaf kept announcing, and the flows hashed to it were lost
until a health check withdrew the route; within half a second of that, all flows answered again. Fix: announcements
driven by local health checks, alarms on per-PoP error rates, and probes from many networks.

**Follow-up chain.**

1. *Why didn't BFD catch it?* BFD checks the network path, which was fine.

**Weak answer and red flags.** "Restart the service everywhere."

**Chapter:** [I7](../09-network-engineering/07-cdn-anycast.md).

</details>

### NE-44 What is origin shielding?

`Network · fundamental · CDN`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cache hierarchies.

**Strong spoken answer.** A middle cache tier between edge PoPs and the origin: edge misses go to the shield, and only
the shield's misses reach the origin, so the origin sees roughly one request per object per shield instead of one per
PoP. Combined with request coalescing, which turns many simultaneous misses for the same object into one fetch, it
protects the origin during purges, drains and traffic spikes.

**Follow-up chain.**

1. *Cost?* An extra hop on misses and another tier to operate.

**Weak answer and red flags.** "A firewall in front of the origin."

**Chapter:** [I7](../09-network-engineering/07-cdn-anycast.md).

</details>

### NE-45 What does zero trust change in practice?

`Security · senior · zero trust`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Moving from concepts to concrete changes.

**Strong spoken answer.** Being on the network stops granting access. Every request carries an identity, a user with
SSO and device posture or a workload with a short-lived certificate, and a policy decides per resource. In my lab an
intruder on the same network read data from a network-trusted endpoint but couldn't complete the TLS handshake on the
identity endpoint, and a valid batch identity was still denied the orders path. Concretely: SSO and device checks in
front of apps instead of a VPN, mTLS between services, policy as code, short credential lifetimes and decision logs.

**Follow-up chain.**

1. *What still needs network controls?* Legacy protocols, blast-radius limits and DDoS, but as defence in depth
   (I9).

**Weak answer and red flags.** "Buy a zero trust product."

**Chapter:** [I8](../09-network-engineering/08-zero-trust.md).

</details>

### NE-46 Where does the policy decision live in a zero trust architecture?

`Security · senior · zero trust`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** PDP and PEP separation.

**Strong spoken answer.** In a policy decision point that evaluates who, what, device state and context, written as
code and reviewed like code (OPA, Cedar, mesh authorization policies). It is enforced at policy enforcement points
next to the resources: an access proxy, a sidecar, a gateway or a library. One place to decide keeps policy
consistent; enforcement next to the resource means nothing bypasses it. Decisions get logged with identity, including
rejections at the TLS layer, which in my lab never reached the application's own log.

**Follow-up chain.**

1. *What if the PDP is down?* Enforcement points cache decisions or policies and fail closed for sensitive resources.

**Weak answer and red flags.** "In the firewall."

**Chapter:** [I8](../09-network-engineering/08-zero-trust.md).

</details>

### NE-47 Why short-lived certificates instead of revocation?

`Security · senior · PKI`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Credential lifetime as a security control.

**Strong spoken answer.** Revocation (CRLs, OCSP) is slow, often not checked, and fails open in practice. A certificate
that lives minutes or hours stops working on its own: in my lab a 90-second workload certificate worked, then was
refused during the handshake after it expired, with no revocation step. That bounds the use of a stolen key, which in
the lab worked perfectly from an intruder's machine while valid. It requires automated issuance and rotation, and
alarms when rotation fails.

**Follow-up chain.**

1. *Risk?* A broken CA or rotation pipeline becomes an outage; monitor certificate expiry everywhere.

**Weak answer and red flags.** "Revocation lists handle it."

**Chapter:** [I8](../09-network-engineering/08-zero-trust.md).

</details>

### NE-48 How would you replace a corporate VPN?

`Security · staff · migration`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Planning a realistic migration.

**Strong spoken answer.** Inventory applications and their users first. Put web applications behind an identity-aware
proxy with SSO, phishing-resistant MFA and device posture; move service traffic to mTLS with workload identities;
handle SSH and databases with brokered, short-lived access; keep a small, monitored VPN for what can't be proxied;
then remove broad network access, application by application, watching denied-request logs. Most of the effort is
identity, inventory and change management.

**Follow-up chain.**

1. *How do you measure progress?* Share of applications behind the proxy, VPN users and traffic over time, denied
   requests by reason.

**Weak answer and red flags.** "Switch it off on Monday."

**Chapter:** [I8](../09-network-engineering/08-zero-trust.md).

</details>

### NE-49 Where do stateful firewalls fail at scale?

`Network · senior · firewalls`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the connection table is the weak point.

**Strong spoken answer.** Every flow needs a table entry, so the table is a shared, finite resource. In my lab one
client sent 20,000 connection attempts to a server that ignored them, in under two seconds, and the firewall held
20,000 half-open entries for 120 seconds each; a default 262,144-entry table would fill in about twenty seconds at that
rate, and then new connections fail for everyone. Other failure modes: inspection throughput, asymmetric routing that
sends replies through a device with no state, and failover without state sync. Fixes: NOTRACK or stateless ACLs for
high-volume public traffic (zero entries in the lab), SYN cookies, shorter half-open timeouts, and table monitoring.

**Follow-up chain.**

1. *Why not just raise the table size?* Memory and lookup cost grow; an attacker can still fill it, just later.

**Weak answer and red flags.** "Buy a bigger firewall."

**Chapter:** [I9](../09-network-engineering/09-firewall-waf.md).

</details>

### NE-50 How do you run a WAF without blocking customers?

`Security · senior · WAF`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Tuning discipline.

**Strong spoken answer.** Measure before blocking. The OWASP Core Rule Set at paranoia level 1 blocked all eight of my
attack requests and none of ten odd but legitimate ones; level 2 still blocked the eight attacks and also six
legitimate requests, such as prose with "select ... from" and HTML in a profile field. So: run detection-only on real
traffic first (it flagged the same fourteen requests without blocking), write targeted exclusions for specific
parameters and paths, version and test them, block at PL1, then tighten gradually while watching block rates and
complaints, with a quick switch back to detection.

**Follow-up chain.**

1. *What about APIs?* Schema validation at the gateway often beats generic rules for JSON APIs.

**Weak answer and red flags.** "Turn on the highest paranoia level."

**Chapter:** [I9](../09-network-engineering/09-firewall-waf.md).

</details>

### NE-51 What can a WAF not protect you from?

`Security · senior · WAF`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Limits of signature-based filtering.

**Strong spoken answer.** Vulnerabilities in business logic (broken access control, IDOR), novel payloads and encodings
the rules don't normalise, payloads in parts of the request it doesn't inspect such as bodies beyond its limit, and
any route that reaches the application without passing through it. It reduces exposure to known patterns; secure
code, authorisation checks and patching still do the real work. Lock the origin so the WAF can't be bypassed.

**Follow-up chain.**

1. *How do you lock the origin?* Allow only the WAF or CDN's addresses, or require mTLS or a signed header from it.

**Weak answer and red flags.** "With a WAF we don't need to fix the SQL injection."

**Chapter:** [I9](../09-network-engineering/09-firewall-waf.md).

</details>

### NE-52 How do you segment a data-centre network?

`Network · senior · segmentation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Designing zones and flows.

**Strong spoken answer.** Define zones by trust and function, such as edge, application, data and management, with
default deny and explicit allowed flows. Enforce east-west close to workloads with security groups, host firewalls
or Kubernetes network policy, increasingly on identity rather than addresses (I8). Keep stateful chokepoints at the
edge and between environments where inspection pays off, and manage rules as code with owners, expiry dates and flow
logs to prune unused ones.

**Follow-up chain.**

1. *Management network?* Separate, reachable only through bastions or access proxies, heavily logged.

**Weak answer and red flags.** "One big internal network behind the perimeter firewall."

**Chapter:** [I9](../09-network-engineering/09-firewall-waf.md).

</details>

### NE-53 InfiniBand or RoCE for a GPU cluster?

`AI-infra · senior · fabrics`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Trade-offs, not brand loyalty.

**Strong spoken answer.** Both carry RDMA. InfiniBand is lossless by design through credit-based flow control, has a
subnet manager and adaptive routing, and is the proven choice for the largest training clusters, at the cost of a
separate fabric, skills and supplier. RoCE v2 runs RDMA over UDP/IP on Ethernet switches the team already operates,
but needs ECN with DCQCN tuned so queues stay short, and PFC as a safety net with its risks of pause storms and
deadlock. Newer Ethernet designs add packet spraying and loss tolerance to close the gap.

**Follow-up chain.**

1. *What would you measure in acceptance?* NCCL all-reduce bus bandwidth at scale, tail step time, pause and ECN
   counters.

**Weak answer and red flags.** "Ethernet is always cheaper and just as good."

**Chapter:** [I10](../09-network-engineering/10-ai-cluster-fabrics.md).

</details>

### NE-54 Why are AI training flows hard for ECMP?

`AI-infra · senior · fabrics`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Flow size distribution and synchronous steps.

**Strong spoken answer.** Collectives produce few, large, long-lived flows of equal size, and the step waits for the
slowest. ECMP hashes flows blindly, so collisions are almost certain: with four flows on four uplinks there's about a
9% chance none collide (computed). In my lab a ring step with four flows per host left three of four hosts on two
uplinks, about 188 of 400 Mbit/s; sixteen flows used all four uplinks, but the slowest flow was still far below a fair
share. Mitigations: many channels per transfer, adaptive routing, packet spraying, rail-optimised topologies and
topology-aware job placement.

**Follow-up chain.**

1. *Why do mice suffer too?* They queue behind the elephants on the same paths (I3).

**Weak answer and red flags.** "ECMP balances everything."

**Chapter:** [I10](../09-network-engineering/10-ai-cluster-fabrics.md).

</details>

### NE-55 What is a PFC storm, and how do you prevent one?

`AI-infra · staff · lossless Ethernet`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Understanding PFC's failure modes.

**Strong spoken answer.** PFC pauses a traffic class on a link when a queue fills. A NIC or switch that keeps sending
pauses, for example a stuck receiver, stops its upstream, which fills and pauses its own upstream, until traffic
across the fabric stalls, including flows not going near the fault. Cyclic buffer dependencies can deadlock the same
way. Prevention: PFC watchdogs that drop or ignore pauses after a timeout, deadlock-free routing, as few lossless
classes as possible, ECN and DCQCN tuned so PFC rarely fires, and alerts on pause counters.

**Follow-up chain.**

1. *Why not just turn PFC off?* RoCE with go-back-N retransmission degrades badly with loss, unless the NICs support
   selective retransmission.

**Weak answer and red flags.** "PFC makes the network lossless, so there are no problems."

**Chapter:** [I10](../09-network-engineering/10-ai-cluster-fabrics.md).

</details>

### NE-56 What does ECN do that dropping doesn't?

`Network · senior · congestion control`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Congestion signalling.

**Strong spoken answer.** It signals congestion by marking packets instead of discarding them, so senders slow down
without losing data or waiting for timeouts. In my incast test, an AQM queue without ECN kept latency under a
millisecond but forced thousands of retransmissions; with ECN the same port marked about 1,750 packets and the senders
retransmitted once or twice, at the same goodput and latency. DCQCN applies the same idea to RoCE in the NICs.

**Follow-up chain.**

1. *What needs to support it?* Both endpoints negotiate it, and switches must mark rather than drop at the
   configured thresholds.

**Weak answer and red flags.** "ECN is a QoS priority."

**Chapter:** [I10](../09-network-engineering/10-ai-cluster-fabrics.md).

</details>
