# Interview bank: Networking fundamentals

Entries for Part A, chapters A10 to A17, added as each chapter is written. A10 entries are below;
five more are worked inside [A10](../01-foundations/10-ip-routing-nat.md#interview-section).
Tags use the format `track · level · topic`.

---

### NET-01 What is the difference between a switch and a router, in terms of what they look at?

`Network, SRE · fundamental · L2/L3`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you know which header each device uses.

**Strong spoken answer.** A switch forwards Ethernet frames within one link by destination MAC
address, learning which port each MAC lives on from the source addresses it sees, and flooding when it
does not know. It does not change the frame. A router forwards IP packets between links by destination
IP address using a routing table and longest-prefix match; it builds a new Ethernet frame for the next
link, with new MAC addresses, and decrements the TTL. Broadcasts, such as ARP requests, stop at a
router.

**Follow-up chain.**

1. *What is a VLAN?* A way to split one physical switch into several layer-2 broadcast domains; moving
   between VLANs needs routing.
2. *What does a layer-3 switch do?* Routes between VLANs in hardware; same logic as a router.
3. *Where is the "switch" in a Kubernetes node?* A Linux bridge in bridged CNIs, or no switch at all in
   routed CNIs, where each pod veth gets a `/32` route.

**Weak answer and red flags.** "Routers are smarter switches."
**What a senior answer adds.** What each rewrites, and how the concepts map onto virtual networks.

**Chapter:** [A10](../01-foundations/10-ip-routing-nat.md).

</details>

---

### NET-02 Why is longest prefix match the rule, rather than first match or lowest metric?

`Network · senior · routing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Understanding of route aggregation.

**Strong spoken answer.** Because routing tables are built from summaries plus exceptions. A router
learns a large aggregate, say `10.0.0.0/8` towards the core, and more specific routes for the networks
it knows better, say `10.20.0.0/16` towards a particular site. Longest prefix match lets the specific
route override the summary without anyone ordering the table, and lets the default route `0.0.0.0/0`
act as the last resort automatically. Metrics only break ties between routes of the same length,
such as two paths to the same `/16`.

**Follow-up chain.**

1. *How can longest prefix match cause an outage?* Someone advertises a more specific prefix by mistake
   and attracts the traffic (a route leak or hijack); blackholes and leaks on the internet work this way.
2. *How do you see the decision on Linux?* `ip route get <address>`.
3. *What is ECMP?* Several equal-length, equal-cost routes; traffic is spread by hashing each flow's
   addresses and ports so one flow keeps one path.

**Weak answer and red flags.** "The router takes the best route."
**What a senior answer adds.** Aggregation as the reason, and the hijack failure mode.

**Chapter:** [A10](../01-foundations/10-ip-routing-nat.md#the-sending-decision-two-questions-in-order).

</details>

---

### NET-03 Two VPCs both use 10.0.0.0/16 and now need to talk. What are your options?

`Network, Platform · senior · addressing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Practical handling of overlapping address space.

**Strong spoken answer.** They cannot be routed together directly, because a packet for `10.0.1.5` has
two possible destinations. Options, from least to most invasive: expose only the specific services
across the boundary with a private endpoint service (on AWS, PrivateLink), so no routing between the
ranges is needed; put NAT at the boundary so each side sees the other through a non-overlapping range,
accepting the cost in state, debuggability and broken client IPs; or renumber one side, which is the
real fix but expensive. I would choose service exposure for a few services, NAT as a stopgap, and plan
renumbering if the integration is permanent, and I would set up central address management so it does
not happen again.

**Follow-up chain.**

1. *Why can't peering just work?* Route tables cannot hold two routes for the same prefix to different
   places; peering rejects overlapping ranges outright.
2. *What breaks with NAT in the middle?* Client IPs in logs and allowlists, protocols that embed
   addresses, connection-state limits.

**Weak answer and red flags.** "Peer them and add routes."
**What a senior answer adds.** Ranking options by invasiveness and preventing a repeat.

**Chapter:** [A10](../01-foundations/10-ip-routing-nat.md#trade-offs-and-alternatives).

</details>

---

### NET-04 What does conntrack store for a NATed connection, and why does it matter for reliability?

`SRE, Network · senior · NAT`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** NAT as stateful, with capacity and timeout limits.

**Strong spoken answer.** For each connection, two tuples: the original direction as the client sent
it, and the reply direction the device expects after translation, plus a state and a timeout. The
first packet of a connection goes through the NAT rules; every later packet and every reply is
matched against the entry and rewritten. That makes NAT fast, but it means the table can fill, idle
entries expire and then replies are dropped, replies must come back through the same device, and a
failover to another NAT device loses all entries unless state is synchronised. Those are the four ways
NAT causes outages.

**Follow-up chain.**

1. *How do you see the table?* `conntrack -L`, `conntrack -C`, and `nf_conntrack_max`.
2. *What happens to established connections if you delete the NAT rule?* They keep working until their
   entries expire, because later packets never consult the rules.
3. *Where does this show up in Kubernetes?* Service DNAT and egress SNAT on every node.

**Weak answer and red flags.** "NAT translates addresses" with no notion of state.
**What a senior answer adds.** The four failure modes.

**Chapter:** [A10](../01-foundations/10-ip-routing-nat.md#nat-rewriting-the-letter).

</details>

---

### NET-05 Requests reach the server but the client never gets a reply. How do you find out why?

`SRE, Network · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** A methodical way to debug the return path.

**Strong spoken answer.** I would capture on the server to confirm the request arrives and the reply
leaves, and note which interface and source address the reply uses. Then I would follow the reply:
`ip route get <client>` on the server shows where it goes. Common causes are a missing or wrong route
back, a reply leaving by a different interface or device than the request arrived on (asymmetric
routing) which a stateful firewall, NAT or strict reverse-path filtering then drops, or a security
group or firewall that allows the request but not the reply direction because it is stateless. A
capture at each hop in both directions finds the hop where the reply disappears.

**Follow-up chain.**

1. *What is reverse-path filtering?* Dropping packets whose source would be routed back through a
   different interface; strict mode (1) breaks asymmetric paths, loose mode (2) only requires some route.
2. *Why does a stateless filter cause this?* NACLs must allow the reply traffic explicitly, including the
   client's ephemeral port range.

**Weak answer and red flags.** "Check the firewall" without a method.
**What a senior answer adds.** Following the reply hop by hop, and naming asymmetric routing.

**Chapter:** [A10](../01-foundations/10-ip-routing-nat.md#forwarding-a-router-is-a-host-that-forwards).

</details>

---

### NET-06 How does traceroute work, and why do some hops show stars?

`Network, SRE · fundamental · tools`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Understanding TTL and ICMP.

**Strong spoken answer.** It sends probes with TTL 1, 2, 3 and so on. Each router decrements the TTL;
the one that reduces it to zero drops the probe and sends back an ICMP "time exceeded" message from its
own address, revealing that hop. Stars mean no reply arrived for that TTL: the router does not send
ICMP, rate-limits it, or a firewall drops it. That does not mean the path is broken if later hops
answer. Linux traceroute uses UDP to high ports by default; `-I` uses ICMP echo and `-T` TCP SYN, which
pass some firewalls better.

**Follow-up chain.**

1. *Why can the path look different each time?* ECMP: each probe can hash onto a different path.
2. *What does `tracepath` add?* It also discovers the path MTU.

**Weak answer and red flags.** "It pings each router."
**What a senior answer adds.** Stars are not failures, and ECMP effects.

**Chapter:** [A10](../01-foundations/10-ip-routing-nat.md#the-sending-decision-two-questions-in-order).

</details>
