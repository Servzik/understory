# Interview bank: Networking fundamentals

Entries for Part A, chapters A10 to A17, added as each chapter is written. NET-01 to NET-06 cover A10
(five more are worked inside [A10](../01-foundations/10-ip-routing-nat.md#interview-section));
NET-07 to NET-11 cover A11 (six more inside [A11](../01-foundations/11-tcp.md#interview-section)).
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

---

### NET-07 Your p99 latency histogram has a bump at exactly +1 second. What is it?

`SRE, Network · senior · TCP`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Recognising a retransmission timer from its signature.

**Strong spoken answer.** A spike at one second is almost always a lost SYN or SYN-ACK: the first
retransmission of a connection attempt happens after the initial retransmission timeout of one second.
It points at connection setup, so the first questions are whether these requests open new connections
(a missing or broken connection pool) and where SYNs are being dropped: a full accept queue on the
server, a conntrack table that is full, packet loss, or a rate limiter. I would check
`TcpExtListenOverflows` and `ListenDrops` on the servers, conntrack occupancy on nodes and NAT devices,
and compare with retransmit counters. A second bump at +2 s on current Linux, or +3 s on older kernels,
confirms it: current Linux retries SYNs at 1-second intervals before backing off.

**Follow-up chain.**

1. *What if the bump is at +200 ms on a LAN?* A lost segment in an established connection that waited
   for the minimum retransmission timeout.
2. *At +5 s?* The glibc resolver's DNS timeout, not TCP.
3. *How do you make this rare?* Reuse connections, so few requests pay for setup.

**Weak answer and red flags.** "The service is slow sometimes."
**What a senior answer adds.** Mapping exact delays to specific timers.

**Chapter:** [A11](../01-foundations/11-tcp.md#retransmission-and-timers).

</details>

---

### NET-08 Explain flow control versus congestion control.

`Network, SRE · fundamental · TCP`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Two windows, two purposes.

**Strong spoken answer.** Flow control protects the receiver: it advertises a receive window, the free
space in its buffer, and the sender may not have more unacknowledged data in flight than that. If the
application stops reading, the window drops to zero and the sender waits. Congestion control protects
the network: the sender keeps its own congestion window, an estimate of what the path can carry,
starting at ten segments and growing until loss or delay signals congestion. The sender is limited by
the smaller of the two, so throughput is at most the effective window divided by the round-trip time.

**Follow-up chain.**

1. *How do you tell which one is limiting?* `ss -ti` shows `cwnd` and the windows; a capture shows zero
   windows.
2. *Why does a long-distance transfer need big buffers?* The bandwidth-delay product: 1 Gbit/s at
   100 ms needs about 12.5 MB in flight.

**Weak answer and red flags.** Treating them as the same thing.

**Chapter:** [A11](../01-foundations/11-tcp.md#flow-control-the-receive-window).

</details>

---

### NET-09 A load-test client fails with "Cannot assign requested address" at 600 requests per second, but the server is fine. Explain.

`SRE, DevOps · senior · TCP`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** `TIME_WAIT` ownership and port arithmetic.

**Strong spoken answer.** The client opens a new connection per request and closes it first, so each
closed connection sits in `TIME_WAIT` on the client for 60 seconds holding its source port. To one
destination IP and port the client has about 28,000 ephemeral ports, so it can sustain roughly 470 new
connections per second before every port is held. Beyond that, `connect()` fails with `EADDRNOTAVAIL`.
The fix is to reuse connections (keep-alive), which also makes the test more realistic; failing that,
enable `tcp_tw_reuse` for outgoing connections, widen the port range, or spread the load over more
client IPs or destination ports.

**Follow-up chain.**

1. *Why not on the server?* The server keeps one listening port; its sockets are identified by the
   client's address and port, so it does not run out the same way.
2. *Is the load test valid?* Probably not: real clients reuse connections, so it is measuring
   handshake cost.

**Weak answer and red flags.** "Increase the file descriptor limit."
**What a senior answer adds.** The 60-second arithmetic and doubting the test design.

**Chapter:** [A11](../01-foundations/11-tcp.md#closing-time_wait-and-source-ports).

</details>

---

### NET-10 What is the bandwidth-delay product and when does it matter?

`Network, SRE · senior · TCP performance`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Translating a formula into real decisions.

**Strong spoken answer.** It is the amount of data that must be in flight to keep a path full:
bandwidth times round-trip time. A single TCP connection can have at most one window outstanding per
round trip, so if its window is smaller than the bandwidth-delay product it cannot fill the path, no
matter how much bandwidth there is. It matters for cross-region replication, backups and large object
transfers: 1 Gbit/s at 80 ms needs about 10 MB in flight, while default buffer maximums or an
application that pins `SO_RCVBUF` can cap the window far lower. The remedies are larger buffer limits,
parallel streams, or reducing loss so the congestion window can grow.

**Follow-up chain.**

1. *Why does setting `SO_RCVBUF` explicitly often hurt?* It disables receive-buffer autotuning.
2. *Would moving to BBR help?* Only if loss is what keeps the window small.

**Weak answer and red flags.** Quoting the formula with no example of where it bites.

**Chapter:** [A11](../01-foundations/11-tcp.md#flow-control-the-receive-window).

</details>

---

### NET-11 Should every service set TCP_NODELAY?

`Platform, SRE · staff · TCP tuning`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Judgement on a classic default.

**Strong spoken answer.** For request-response traffic, yes, and most RPC frameworks, proxies and HTTP
servers already do. Nagle's algorithm holds a small write while earlier data is unacknowledged; when an
application writes headers and body separately, or a request in pieces, the second piece waits a full
round trip, and combined with delayed ACK on the other side it can wait tens of milliseconds more. In
the A11 lab a 2 KB response took one extra round trip, gone with `TCP_NODELAY`. Nagle still helps for
streams of tiny writes, such as interactive terminals over slow links, but there the better fix is to
buffer in the application and write once. So: `TCP_NODELAY` on by default in shared client and server
libraries, and applications write complete messages.

**Follow-up chain.**

1. *What is delayed ACK and why does it interact badly?* The receiver waits briefly to piggyback ACKs;
   the sender is waiting for that ACK to release its held data.
2. *Is there a middle ground?* `TCP_CORK` on Linux: the application corks while assembling a response
   and uncorks to send.

**Weak answer and red flags.** "Nagle is always bad," or not knowing what it does.

**Chapter:** [A11](../01-foundations/11-tcp.md#small-writes-nagle-and-delayed-ack).

</details>
