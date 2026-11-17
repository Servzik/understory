# A10 IP, CIDR, ARP, routing and NAT

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** none. Read before Part B; [B4](../02-life-of-a-request/04-cluster-entry-and-services.md),
[B5](../02-life-of-a-request/05-pod-network-and-container.md) and [B8](../02-life-of-a-request/08-egress.md) build on it.

**Progress**

- [ ] I can say, for any packet, which address changes at each hop and which does not
- [ ] I can subnet in my head: hosts in a /27, does 10.0.1.0/24 overlap 10.0.0.0/22
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check without looking

## Why this exists

Every other networking topic in this handbook (Kubernetes Services, VPC design, load balancers, NAT
gateways, CNI plugins) is these five mechanisms in different clothes. When an interviewer asks why a
pod cannot reach a database, why two VPCs cannot be peered, or why a failover left traffic going to a
dead machine, the answer is almost always one of three questions: which route was chosen (addressing
and routing), which MAC address the packet was sent to (ARP), and what translated the addresses on the
way (NAT). If you can reason about
those three, you can debug networks you have never seen.

## Mental model

Think of a letter inside a courier bag. The **letter** carries the sender's and recipient's postal
addresses (IP addresses); they are written once and, normally, never change. The **courier bag**
carries the address of the next depot only (the MAC address); at every depot the letter is taken out
and put into a new bag addressed to the following depot. Each depot looks up the recipient's
postcode in its table and picks the most specific entry it has (routing, longest prefix wins).

**NAT** is a depot that rewrites the address on the letter itself, and keeps a ledger so it can
rewrite replies back.

Where the analogy breaks: depots do not remember letters, but a NAT device does (the ledger is
connection tracking), and it is only consulted for letters that come back the same way.

The lab's network, which every example below comes from:

```text
  client1 10.0.1.10 ─┐                           ┌─ server 10.0.2.20
                     ├─ br-lan ── router ────────┤
  client2 10.0.1.11 ─┘  10.0.1.1   10.0.2.1      └─
                                   192.0.2.1 ─── inet 192.0.2.254  (plays "the internet";
                                                  service 198.51.100.7:8080   no route to 10.x)
```

## How it actually works

### Refresher (skip if comfortable): addresses and prefixes

An IPv4 address is 32 bits, written as four bytes. A **prefix** (CIDR notation, `10.0.1.0/24`) says
how many leading bits identify the network; the rest identify hosts. A `/24` has 8 host bits:
2^8 = 256 addresses, of which the first (network address) and last (broadcast) cannot be given to
hosts, so 254 usable.

Mental shortcut: the block size is 2^(32 - prefix). Subnets of a given size always start on a
multiple of their block size.

| Prefix | Mask | Addresses | Usable | Block size in the last byte |
|---|---|---|---|---|
| /32 | 255.255.255.255 | 1 | 1 (a host route) | |
| /31 | 255.255.255.254 | 2 | 2 (point-to-point links, RFC 3021) | 2 |
| /30 | 255.255.255.252 | 4 | 2 | 4 |
| /28 | 255.255.255.240 | 16 | 14 | 16 |
| /27 | 255.255.255.224 | 32 | 30 | 32 |
| /24 | 255.255.255.0 | 256 | 254 | |
| /22 | 255.255.252.0 | 1,024 | 1,022 | 4 in the third byte |
| /16 | 255.255.0.0 | 65,536 | 65,534 | |

So `10.0.1.96/27` runs from .96 to .127, and `10.0.1.100/27` is not a valid network address (it is a
host inside `.96/27`). Every cloud adds its own reservations: AWS keeps five addresses per subnet.

**Do two ranges overlap?** Find the range of the larger one and see whether the smaller one's start
falls inside it. `10.0.0.0/22` has block size 4 in the third byte, so it covers `10.0.0.0` to
`10.0.3.255`; `10.0.1.0/24` starts inside it, so they overlap (one contains the other). Two CIDR
blocks either do not overlap at all or one contains the other; they never partly overlap.

Address ranges to recognise on sight:

| Range | Purpose | Standard |
|---|---|---|
| `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16` | Private, not routed on the internet | RFC 1918 |
| `100.64.0.0/10` | Carrier-grade NAT shared space; also used for EKS custom pod networking. Some ISPs and VPN products (Tailscale, for one) use it too, so check for clashes | RFC 6598 |
| `169.254.0.0/16` | Link-local; cloud metadata services live at `169.254.169.254` | RFC 3927 |
| `127.0.0.0/8` | Loopback | |
| `192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24` | Documentation only (used in this lab) | RFC 5737 |

### The sending decision: two questions, in order

When a host sends a packet to `10.0.2.20`, the kernel asks:

1. **Which route matches?** It looks for the entry in its routing table whose prefix matches the
   destination with the **most bits** (longest prefix match). The default route `0.0.0.0/0` matches
   everything with zero bits, so it is used only when nothing more specific matches.
2. **What is the next hop?** If the matching route is *on-link* (a connected subnet, `scope link`),
   the next hop is the destination itself. Otherwise it is the route's gateway (`via 10.0.1.1`).

The kernel then needs the **MAC address of the next hop**, not of the destination, because Ethernet
only delivers within one link. That is ARP's job.

From the lab's client1 (real output, ran on 2026-11-17):

```text
$ ip route
default via 10.0.1.1 dev eth0
10.0.1.0/24 dev eth0 proto kernel scope link src 10.0.1.10

$ ip route get 10.0.1.11       ->  10.0.1.11 dev eth0 src 10.0.1.10              (on-link: ARP for 10.0.1.11)
$ ip route get 10.0.2.20       ->  10.0.2.20 via 10.0.1.1 dev eth0 src 10.0.1.10 (via gateway: ARP for 10.0.1.1)
```

`ip route get` asks the kernel the question it asks itself for every packet. It is the single most
useful routing command, and the one candidates forget.

**The key invariant.** Across the whole path, without NAT, the IP source and destination never change;
the Ethernet source and destination change at **every** hop. The TTL (time to live, a hop counter in
the IP header that stops packets looping forever) drops by one at each router: the
lab's server received pings from client1 with TTL 63, which is 64 minus the one router in between.
That is also how `traceroute` works: it sends packets with TTL 1, 2, 3... and each router that drops a
packet for TTL expiry replies with an ICMP "time exceeded", revealing itself.

**Longest prefix match, demonstrated.** The lab gives the router a connected `10.0.2.0/24` and a
`blackhole 10.0.0.0/8` route. A packet for `10.0.2.20` matches both; the `/24` has more bits and wins.
A packet for `10.9.9.9` matches only the `/8` and is silently dropped (`ip route get` returns
`RTNETLINK answers: Invalid argument` for a blackhole). Blackhole routes are how you deliberately
discard traffic for address space you own but do not use, so it does not follow a default route out.

**Several tables, and rules to choose between them.** Linux actually has several routing tables and a
list of rules (`ip rule`) that says which table to consult for which packet: by default the `local`
table (the host's own addresses), then `main` (what `ip route` shows), then `default`. Longest prefix
match applies *within* a table; a rule that sends a packet to an earlier table wins even if a later
table has a longer prefix. That is **policy routing**, and the classic use is a host with two network
interfaces (on AWS, two elastic network interfaces, ENIs): replies sourced from the second interface's
address must leave by the second interface, so you add a rule "from 10.0.5.20 lookup table 2" with
its own default route. Without it, replies leave by the first interface and are dropped by
reverse-path filtering or the cloud's anti-spoofing check.

**Equal-cost multipath (ECMP).** Several routes with the same prefix and metric can be used together;
the kernel or switch hashes each flow (addresses, ports) onto one path so a flow keeps its order. It
spreads load per flow, not per packet, which is why one large flow cannot use more than one path.

### ARP: from IP address to MAC address

ARP (RFC 826) asks the local link "who has 10.0.1.1?" and the owner answers with its MAC. Real
capture from the lab, with `tcpdump -e` to show the Ethernet header:

```text
d6:1b:65:4d:f9:8d > ff:ff:ff:ff:ff:ff, ARP, Request who-has 10.0.1.1 tell 10.0.1.10
42:d3:7c:9d:94:b8 > d6:1b:65:4d:f9:8d, ARP, Reply 10.0.1.1 is-at 42:d3:7c:9d:94:b8
```

The request goes to the broadcast MAC, so **every** host on the link receives it: client2, which was
not involved, captured the same request. The reply is unicast. Both sides cache the answer.

The cache (the neighbour table, `ip neigh`) has states worth knowing:

| State | Meaning |
|---|---|
| `INCOMPLETE` | An ARP request was sent; no answer yet. Packets wait in a small queue |
| `REACHABLE` | Confirmed recently; used without asking |
| `STALE` | Not confirmed for a while. **Still used**; the next packet moves it to `DELAY` |
| `DELAY`, `PROBE` | Waiting briefly for upper-layer confirmation (a TCP ACK counts), then re-checking with **unicast** ARP requests to the cached MAC |
| `FAILED` | Nobody answered. The lab's client1 got `10.0.1.55 dev eth0 FAILED` for an unused address |
| `PERMANENT` | Configured by hand |

The detail in `PROBE` matters: the re-check is sent to the *old* MAC. If that machine is still alive
and still answers for the address, the stale mapping survives indefinitely.

**Why ARP matters in production.**

- **Failover of a shared IP.** When a virtual IP moves to another machine (keepalived, a database
  failover), every neighbour still has the old MAC cached. The new owner sends a **gratuitous ARP**,
  an unsolicited announcement of its own mapping, to update them. The lab shows it: the router's entry
  for `10.0.1.10` pointed at client1's MAC, and after client2 sent a gratuitous ARP for the same
  address it pointed at client2's. On Linux a gratuitous ARP updates an *existing* entry whatever the
  `arp_accept` setting (that setting only controls whether it creates new entries). If the
  announcement is lost or filtered: when the old machine is dead, neighbours recover on their own in
  tens of seconds (their `PROBE` gets no answer, so they fall back to a broadcast request); when the
  old machine is alive but its service is not (the usual half-failed failover), it keeps answering the
  unicast probes and traffic keeps going to it. Switches have the same problem with their MAC tables,
  which the gratuitous ARP frame also refreshes.
- **Duplicate addresses.** Two hosts with one IP fight over every neighbour's cache: connections break
  intermittently, depending on who answered last. IPv4 address conflict detection (RFC 5227,
  `arping -D`) asks before using an address; in the lab it got
  `Unicast reply from 10.0.1.10 [D6:1B:...]` and exited 1.
- **Neighbour table limits.** The kernel caps neighbour entries (`net.ipv4.neigh.default.gc_thresh3`,
  default 1024). A node that talks to thousands of IPs on one flat link, such as a large Kubernetes node
  on a routed or bridged pod network, can hit `neighbour table overflow` in the kernel log and start
  dropping traffic to new peers. Raise `gc_thresh1/2/3` on such nodes.
- **In the cloud there is no real ARP on the wire.** AWS and GCP virtual networks answer ARP from the
  hypervisor using their own mapping, which is why you cannot simply move an IP between instances by
  sending gratuitous ARP; you must call the cloud API to move the address.

IPv6 replaces ARP with **Neighbor Discovery** (ICMPv6 neighbour solicitation and advertisement). The
idea is the same, but requests go to a per-address multicast group rather than broadcast (so switches
that filter multicast badly can break it), duplicate address detection is built in, router
advertisements add their own spoofing risk, and it has its own limits (`net.ipv6.neigh.*.gc_thresh*`).

### Forwarding: a router is a host that forwards

A Linux machine only forwards packets between interfaces if `net.ipv4.ip_forward=1`. With it off, the
lab's client1 could reach the router but not the server behind it; with it on, the path worked and
`traceroute` showed one hop through `10.0.1.1`. Kubernetes nodes, Docker hosts and VPN gateways all
need forwarding on; a hardening baseline that sets it to 0 breaks every pod on the node.

Forwarding being on is necessary, not sufficient. Two other gates sit on the forwarding path:

- **The firewall's `FORWARD` chain.** Docker sets the `iptables` `FORWARD` policy to `DROP` and adds
  its own allow rules; anything else you want routed through such a host needs an explicit rule.
- **The cloud's source/destination check.** AWS drops packets an instance sends or receives that are
  not addressed from or to its own IP. A self-built NAT or router instance must have that check turned
  off, or forwarded packets disappear with no trace on the instance.

**Reverse-path filtering.** `net.ipv4.conf.*.rp_filter` checks, for each arriving packet, whether the
route back to its source would leave by the same interface it arrived on. It drops spoofed source
addresses, and it also drops legitimate packets on **asymmetric paths**. Values: 0 off, 1 strict,
2 loose (any route back to the source is enough); the kernel uses the higher of the `all` and
per-interface values. The kernel default is 0, but distributions often set it in startup files
(systemd's defaults set 2), so check rather than assume. Loose mode on a host with a default route
accepts almost any source, so it is barely anti-spoofing; it mainly guards against sources with no
route at all.

The lab builds the asymmetry deliberately: requests from client1 reach the server through the
router's server interface, and the server sends replies to a second "back door" link. With strict
filtering the router drops the replies (ping fails); with loose filtering they pass; with the
asymmetric route removed, strict filtering works again. Hosts with several interfaces and policy
routing setups trip over this, and the symptom is that requests arrive and replies vanish. To prove it
is reverse-path filtering, set `net.ipv4.conf.all.log_martians=1` (dropped packets are logged as
"martian source") and watch the `IPReversePathFilter` counter in `nstat -az`.

### MTU at the IP layer

Each link has a maximum packet size, the MTU (1500 bytes on standard Ethernet; 9001 inside an AWS VPC,
1500 on paths through an internet gateway). A router that receives a packet larger than the next
link's MTU either fragments it or, if the sender set the **Don't Fragment** bit (as TCP does), drops it
and returns an ICMP "fragmentation needed" message (type 3, code 4) stating the MTU that would fit.
The sender lowers its packet size: path MTU discovery. Firewalls that drop all ICMP break this, and
large packets vanish while small ones work; NAT devices must translate those ICMP errors too, which
conntrack does by treating them as `RELATED` to the connection. `tracepath` reports the path MTU hop by
hop. How TCP avoids the problem in the first place (the MSS) is in A11; the black-hole failure is in
[B6](../02-life-of-a-request/06-failures-and-timing.md#8-mtu-black-holes).

### NAT: rewriting the letter

Private addresses are not routed on the internet. In the lab, client1's SYNs reached the internet side
with source `10.0.1.10`, and the internet side had no route back:

```text
10.0.1.10.45350 > 198.51.100.7.8080: Flags [S] ...          (and the same SYN again a second later)
inet's route to 10.0.1.10: RTNETLINK answers: Network unreachable
```

The client retransmitted its SYN after one second, exactly as described in [B2](../02-life-of-a-request/02-tcp-tls-http.md#timing-signatures-worth-memorising).

**Source NAT (SNAT)** rewrites the source address of outgoing packets to one the outside can reply to.
**Masquerade** is SNAT to whatever address the outgoing interface has, convenient when that address is
dynamic. One rule on the router fixed the lab:

```bash
iptables -t nat -A POSTROUTING -o r-wan -j MASQUERADE
```

After that, the internet service logged its callers as `192.0.2.1`, the router, for both clients. The
router's connection-tracking table shows how replies are mapped back (real output):

```text
tcp 6 119 TIME_WAIT src=10.0.1.10 dst=198.51.100.7 sport=59516 dport=8080 src=198.51.100.7 dst=192.0.2.1 sport=8080 dport=59516 [ASSURED]
tcp 6 119 TIME_WAIT src=10.0.1.11 dst=198.51.100.7 sport=52756 dport=8080 src=198.51.100.7 dst=192.0.2.1 sport=8080 dport=52756 [ASSURED]
```

Reading the line: `tcp 6` is the protocol name and number; `119` is the seconds left before the entry
expires; `TIME_WAIT` is conntrack's own copy of the TCP state (the connection has closed and the entry
is lingering); the first `src/dst/sport/dport` group is the connection as the client sent it; the
second group is the reply the router expects; `[ASSURED]` means traffic was seen in both directions,
which protects the entry from early eviction when the table is full. A reply arriving for
`192.0.2.1:59516` is rewritten to `10.0.1.10:59516` and routed to client1.

**How many connections fit through one address.** If two clients choose the same source port, the NAT
changes one of the ports too (port address translation). The limit is about 64,000 source ports **per
destination** (destination IP, port and protocol), not per public address in total: an AWS NAT gateway
allows up to 55,000 simultaneous connections to each unique destination per gateway address, with up
to eight addresses per gateway. Many clients talking to one busy partner API exhaust it; the same
clients talking to many destinations do not. Details and arithmetic:
[B6](../02-life-of-a-request/06-failures-and-timing.md#7-source-port-exhaustion).

**Destination NAT (DNAT)** rewrites the destination of incoming packets: publishing a private server
on a public address ("port forwarding"). The lab forwards `192.0.2.1:80` to `10.0.2.20:8080`, and the
private server logs the real caller, `192.0.2.254`, because only the destination was rewritten.
kube-proxy in iptables or nftables mode implements a ClusterIP the same way, as DNAT to one of
several backends chosen at random, which makes it a simple load balancer
([B4](../02-life-of-a-request/04-cluster-entry-and-services.md#what-a-clusterip-is)); eBPF dataplanes
such as Cilium rewrite at `connect()` time instead, with no per-packet DNAT.

**Where in the packet path.** In netfilter, DNAT for packets arriving from outside happens in
`PREROUTING` (before the routing decision, so the new destination is routed), and DNAT for packets the
host itself sends happens in `OUTPUT`; that is why kube-proxy hooks its Service rules into both, so a
ClusterIP works from pods and from the node itself. SNAT happens in `POSTROUTING` (after routing, when
the outgoing interface is known).

**Only the first packet of a connection traverses the NAT rules**; conntrack applies the same
translation to every later packet and the reverse to replies. The consequence surprises people: when
you change or delete a NAT rule, connections that already exist keep their old translation until their
entries expire. For TCP that is when the connection closes. For a busy UDP flow (a client sending
DNS or syslog to an address continuously) the entry is refreshed by every packet and **never** expires,
so traffic keeps going to the old backend. Delete the stale entries with
`conntrack -D -d <old destination>`; kube-proxy does exactly this for UDP Services when a backend
disappears.

**When the table is full**, new connections cannot be tracked and their first packet is dropped
(`nf_conntrack: table full, dropping packet` in the kernel log). This is the classic outage on any
busy NAT device. Size `nf_conntrack_max`, and remember that Linux keeps an established TCP entry for
five days of idleness by default, against 350 seconds on an AWS NAT gateway.

**What NAT costs.**

| Cost | Why |
|---|---|
| State | Every connection is an entry; the table can fill and entries time out |
| The reply must come back through the same device | Only it has the entry. Asymmetric return paths break NAT |
| Hidden source | The far end sees the translator, not the client; logs and allowlists need care |
| Inbound needs explicit rules | Nothing outside can start a connection to a private host without DNAT |
| Protocols that carry addresses in payloads | FTP, SIP and similar need helpers |
| Hairpinning | A private client reaching a private server by the public DNAT address needs the router to translate both ways; many NATs do not, so it fails only from inside |

### IPv6 in one paragraph

128-bit addresses; subnets are normally `/64`; hosts can configure themselves (SLAAC); Neighbor
Discovery replaces ARP; and there is normally **no NAT**, because there is no shortage of addresses.
Firewalls do the job NAT did by accident (blocking unsolicited inbound connections). For Kubernetes on
clouds, IPv6 is the structural answer to pod IP exhaustion ([B7](../02-life-of-a-request/07-aws-variant.md#what-is-structurally-different-pods-are-vpc-citizens)).

## Hands-on

The lab runs in a throwaway privileged container and needs only Docker:

```bash
bash labs/03-networking-fundamentals/run-a10.sh
```

It builds the topology with network namespaces, runs nine sections, and prints PASS or FAIL for each
expectation (11 checks, all passing on 2026-11-17). Details: [lab page](../labs/networking-fundamentals.md).

Commands worth having in muscle memory:

```bash
ip -br addr ; ip route ; ip route get 10.0.2.20 ; ip neigh
ip -s link                         # per-interface packet and error counters
sysctl net.ipv4.ip_forward net.ipv4.conf.all.rp_filter
traceroute -n 10.0.2.20 ; tracepath 10.0.2.20
arping -I eth0 10.0.1.1 ; arping -D -I eth0 10.0.1.10
tcpdump -eni eth0 arp              # -e shows MAC addresses
iptables -t nat -S ; nft list ruleset ; conntrack -L
python3 -c "import ipaddress as i; n=i.ip_network('10.0.1.96/27'); print(n.num_addresses, n[1], n[-2])"
```

## How it breaks and how to debug it

Debug in this order: **route** (is there a route, and is it the one you expect: `ip route get`),
**neighbour** (does the next hop resolve: `ip neigh`), **filter** (is something dropping:
`iptables -S`, security groups, NACLs, `rp_filter`), **translation** (is NAT rewriting what you think:
`conntrack -L`), **return path** (can the far end route back, through the same NAT).

Two error messages are worth telling apart. `Network is unreachable` means the local host has **no
route** at all. `No route to host` (or ping's `Destination Host Unreachable`) means there was a route,
but either local ARP for the next hop failed or a router or firewall sent back an ICMP host-unreachable
or a `REJECT`.

| Symptom | Likely cause | Evidence | Fix | Prevention |
|---|---|---|---|---|
| `Network is unreachable` immediately | No matching route | `ip route get` fails | Add the route or default route | Routes managed as code, checked after change |
| Ping to the gateway works, beyond it fails | Forwarding off; `FORWARD` chain policy `DROP` (Docker hosts); cloud source/destination check on a self-built router; far side has no route back | `sysctl net.ipv4.ip_forward`; `iptables -S FORWARD`; instance network settings; capture on both sides of the router | Enable forwarding; add a `FORWARD` rule; disable the source/destination check; add the return route or SNAT | Baselines that know which hosts route |
| Requests arrive, replies never do | Asymmetric return path hitting `rp_filter` or a stateful firewall; missing return route | Capture in both directions; `log_martians`; `IPReversePathFilter` in `nstat` | Make the path symmetric (policy routing), or loose `rp_filter` where justified | Design symmetric paths; test failover paths |
| `Destination Host Unreachable` from the local host | ARP for the next hop fails | `ip neigh` shows `FAILED` | Wrong gateway address, wrong VLAN, host down | DHCP or IPAM, not hand-typed gateways |
| Connectivity flaps between two machines | Duplicate IP address | `arping -D`; MAC in neighbour tables changing | Remove the duplicate | Central IPAM; conflict detection at boot |
| After failover, traffic still goes to the old node | Gratuitous ARP lost or filtered, and the old node still answers probes | Neighbour table on the client shows the old MAC | Send gratuitous ARP (several times); stop the old node answering; in the cloud, move the address through the API | Fence the old node; test failover from the client side |
| New connections fail on a busy node, `neighbour table overflow` in `dmesg` | Neighbour table at `gc_thresh3` | Count the entries `ip neigh` lists | Raise `gc_thresh*` | Size for the number of directly connected peers |
| New connections through a NAT device fail, existing ones fine; `nf_conntrack: table full` | conntrack table full | `conntrack -C` against `nf_conntrack_max` | Raise the limit; shorten timeouts; reduce churn | Alert on table occupancy |
| Traffic still goes to the old backend after a NAT rule change | Existing conntrack entries keep the old translation (UDP flows that never go idle) | `conntrack -L -d <old>` | `conntrack -D -d <old>` | Flush related entries as part of the change |
| Two networks cannot be connected | Overlapping CIDRs | Compare prefixes | Expose services privately, NAT at the boundary, or renumber | Company-wide address plan |
| Works from outside, fails from inside the same network | Hairpin NAT not supported | Inside clients resolve the public address | Split-horizon DNS (inside clients get the private address), or enable hairpin NAT | Same |

## Trade-offs and alternatives

**Subnet sizing.** Too small and you renumber later, which is painful; too large and you waste space
you will need for peering. For cloud VPCs that host Kubernetes, size for pods, not machines: with a
CNI that gives pods real VPC addresses (the AWS VPC CNI, GKE VPC-native clusters), every pod takes an
address ([B7](../02-life-of-a-request/07-aws-variant.md)). Where opinions differ: one camp gives every
VPC a uniform `/16` for simplicity; the other sizes each VPC to need (`/18` to `/20`) and adds secondary
ranges later, to conserve space. A defensible default: size to need from a company-wide plan with no
overlaps, keep room to add a secondary range next to each VPC, and use `100.64.0.0/10` for pods if they
would otherwise exhaust the primary. Uniform `/16`s win when the organisation is small enough that the
space never runs short.

**Plan for no overlaps across the company.** Two networks with the same range can never be routed
together without NAT. Every acquisition, peering and VPN makes overlaps expensive. Keep a central
allocation (an IPAM tool, or even a spreadsheet with an owner).

**NAT or routable addresses?** NAT conserves addresses and hides internal structure; it costs state,
debuggability and end-to-end addressing. IPv6 removes the need. A sensible position: use NAT at the
edge where IPv4 forces it, avoid NAT inside your own network (it makes logs, policy and debugging
worse), and start new large-scale designs dual-stack.

## Production concerns

- **Scale.** Neighbour tables (`gc_thresh3`), conntrack tables for any device doing NAT, route-table
  limits in clouds (an AWS route table holds 50 non-propagated routes by default, adjustable), which is
  one reason large estates route between VPCs through a hub such as Transit Gateway rather than a mesh
  of peerings.
- **Cost.** NAT is rarely free. An AWS NAT gateway charges per hour and per gigabyte processed, traffic
  to it from another availability zone adds cross-zone transfer charges, and pulling container images
  or reading object storage through it is the usual surprise on the bill. VPC endpoints for those
  services and one NAT gateway per zone are the standard answers ([B8](../02-life-of-a-request/08-egress.md#cost-and-resilience)).
- **Security.** Anti-spoofing (`rp_filter`, cloud source/destination checks), and remember NAT is not
  a firewall: it blocks unsolicited inbound by accident, not by design.
- **Observability.** Interface counters (`ip -s link`), conntrack occupancy, ARP failures, and flow
  logs in clouds.
- **Change risk.** Route changes are the classic way to take down a network. Change one prefix at a
  time, check with `ip route get` from both ends before and after, and know how to roll back.

## Common misconceptions

- **"The packet is sent to the destination's MAC address."** To the next hop's MAC. The destination's
  MAC is only used when the destination is on the same link.
- **"Routers change the IP addresses."** They change the MAC addresses and decrement TTL. Only NAT
  changes IP addresses.
- **"The most specific route wins only if its metric is lower."** Within a table, prefix length is
  compared first and metrics only break ties between routes of the same length. Policy routing can
  override this: an `ip rule` that selects another table wins before longest prefix is considered.
- **"NAT is a security feature."** It is an address-conservation mechanism with a side effect.
- **"A /24 has 256 hosts."** 256 addresses, 254 usable, fewer in clouds.
- **"ARP works across routers."** ARP is link-local. A router answers for its own address only (unless
  proxy ARP is configured).

## Interview section

### Say it out loud (about 60 seconds)

> To send a packet, the host looks up the destination in its routing table and takes the longest
> matching prefix. If that route is on-link, the next hop is the destination; otherwise it is the
> route's gateway. It then needs the next hop's MAC address, so it checks its neighbour cache and, if
> needed, broadcasts an ARP request on the link. The IP addresses stay the same end to end; the MAC
> addresses change at every hop and the TTL drops by one per router. A router only forwards if
> forwarding is enabled, and with reverse-path filtering it will drop packets whose return route
> would use a different interface. Private addresses need NAT to reach the internet: SNAT rewrites the
> source on the way out and connection tracking reverses it on the way back, which is why replies must
> return through the same device. DNAT does the opposite for inbound traffic; kube-proxy implements a
> ClusterIP as DNAT to one of several backends.

### Fundamental

**Q1. A host has `10.0.1.10/24` and default gateway `10.0.1.1`. Walk me through sending a packet to
`8.8.8.8`, then to `10.0.1.20`.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the two-step decision and the next-hop MAC.

**Strong answer.** For `8.8.8.8`, the only matching route is the default `0.0.0.0/0`, via `10.0.1.1`.
The host needs the gateway's MAC, so it checks its neighbour cache and, if needed, broadcasts an ARP
request for `10.0.1.1`. The packet goes out with destination IP `8.8.8.8` and destination MAC of the
gateway. For `10.0.1.20`, the connected `10.0.1.0/24` route matches with more bits than the default, so
it is on-link: the host ARPs for `10.0.1.20` itself and sends directly. `ip route get` shows both
decisions.

**Follow-ups.** *What if the gateway does not answer ARP?* The neighbour entry goes to `FAILED` and
ping prints `From 10.0.1.10 icmp_seq=1 Destination Host Unreachable` (seen in the lab with a wrong
gateway). The error comes from the sending host's own address, which tells you the failure is local
ARP, not a router further away. *What changes at the next router?* New source and
destination MACs, TTL minus one, same IP addresses.

**Weak answer:** "It sends it to the router" with no mention of ARP or how the route is chosen.

</details>

**Q2. How many usable addresses in `10.20.30.64/26`, and what are the first and last?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** fluent subnet arithmetic, which interviewers use as a quick filter.

**Strong answer.** A `/26` leaves 6 host bits: 64 addresses, `10.20.30.64` to `10.20.30.127`. Network
`.64`, broadcast `.127`, usable `.65` to `.126`, so 62. In an AWS subnet 59, because the cloud reserves
the first four and the last.

**Follow-ups.** *Does `10.20.30.64/26` overlap `10.20.30.0/25`?* Yes: the `/25` covers `.0` to `.127`.
*How many `/26`s fit in a `/22`?* 2^(26-22) = 16.

**Weak answer:** counting on fingers, or "64 hosts".

</details>

### Senior

**Q3. A service behind a NAT works for most clients, but one partner reports that their connections
are reset after a few minutes of inactivity. Explain.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** NAT state as a resource with lifetimes.

**Strong answer.** A NAT keeps one entry per connection and forgets idle ones after a timeout (AWS NAT
gateway and NLB: 350 seconds). When the partner sends on an idle connection after the entry expired,
the NAT has no translation, so the packet is dropped or answered with a reset. Long-lived but quiet
connections (database pools, message consumers) are the usual victims. Fix with application or TCP
keepalives below the NAT's idle timeout, or by limiting idle time in the pool. Note that turning on
TCP keepalive alone does nothing here: Linux waits 7200 seconds of idleness before the first probe, so
the idle time must be tuned per socket or system-wide. On an NLB the 350 seconds is only a default and
can be raised. I would confirm with the NAT's idle-timeout setting and a capture showing the reset
right after a quiet period.

**Follow-ups.** *Why does it affect one partner?* Their client holds idle connections; others reconnect
per request. *Would IPv6 have this problem?* Not from NAT, but stateful firewalls have the same
timeouts.

**Weak answer:** "The partner's network is unstable."

</details>

**Q4. After a database failover the virtual IP moved, but some application servers kept failing for
minutes. Why, and how do you prevent it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** ARP caches and gratuitous ARP; cloud differences.

**Strong answer.** The application servers had the old node's MAC cached for the virtual IP. The new
owner should send a gratuitous ARP, which on Linux updates existing entries immediately. If it was
lost or filtered, what happens next depends on the old node. A cached entry is still used when stale;
the kernel re-checks it with unicast ARP requests to the old MAC. If the old machine is dead, those go
unanswered, the entry fails and is re-resolved by broadcast within tens of seconds. If the old machine
is alive but its database is not (a half-failed failover), it keeps answering and clients keep sending
to it for as long as that lasts, which is how "minutes" happens. Prevention: send gratuitous ARP
several times, fence the old node so it stops answering for the address, check switch settings, and
test failover by measuring recovery from the client side. In a cloud VPC, ARP is answered by the
hypervisor, so an IP must be moved through the cloud API (secondary private IP reassignment, or a load
balancer in front), not by ARP.

**Follow-ups.** *How would you see it?* `ip neigh` on an affected server shows the old MAC. *Better
design?* Put a load balancer or DNS with health checks in front, so clients do not depend on ARP.

**Weak answer:** "DNS caching" (there is no DNS change in a VIP failover), or "wait for the ARP cache
to time out" without knowing why it might not.

</details>

### Staff

**Q5. You are planning address space for a company that will run 40 VPCs across three regions, peer
with a few partners, and run Kubernetes with VPC-native pod networking. What do you decide and why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** long-term thinking about scarce, hard-to-change resources.

**Strong answer.** Address space is one of the few decisions that is almost impossible to change
later, so I would plan centrally and do the arithmetic first. Forty VPCs over three regions is about
14 per region today; I would plan for two to three times that. A `/16` per VPC would need about 40
`/16`s per region, and a `/12` holds only 16, so uniform `/16`s do not fit the growth. Two ways out:
give each region a `/11` (32 `/16`s) or, better, size VPCs to need, `/18` to `/20` each, which puts 64 to
256 VPCs in a regional `/12` and keeps a summary route per region. I would record every allocation in
one IPAM system with owners. Because pods take VPC addresses, I would plan secondary ranges from
`100.64.0.0/10` for pod networking where the primary would run out, and evaluate IPv6 for new
clusters. Partners commonly use `10.x` too, so I would expose services to them through private
endpoint services (on AWS, PrivateLink: a service published into another VPC without routing between
the networks) or NAT at a dedicated boundary, rather than routing their ranges internally.
Connectivity between VPCs goes through a transit hub with route tables per environment. The trade-off
is some wasted space against never having to renumber.

**Follow-ups.** *What if an acquisition overlaps?* NAT at the boundary in the short term, renumber
incrementally in the long term. *Why summarise per region?* Fewer routes, smaller blast radius for
route mistakes, and room for growth.

**Weak answer:** "Give each VPC a /24."

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Usable hosts | 2^(32-prefix) - 2 for /30 and shorter; /31 gives 2 (RFC 3021), /32 is one host; AWS reserves 5 per subnet |
| Private ranges | 10/8, 172.16/12, 192.168/16; CGNAT 100.64/10; link-local 169.254/16 |
| Route selection | Longest prefix first, then metric |
| Next hop MAC | Gateway's for remote destinations; destination's only if on-link |
| Per hop | MACs change, TTL -1, IPs unchanged (unless NAT) |
| ARP | Request broadcast, reply unicast; STALE is still used, then re-probed by unicast; FAILED = no answer |
| Neighbour table cap | `gc_thresh3`, default 1024 |
| Forwarding | `net.ipv4.ip_forward=1` |
| rp_filter | 0 off, 1 strict, 2 loose; max of `all` and interface |
| NAT hooks | DNAT in PREROUTING (arriving) and OUTPUT (locally sent); SNAT/MASQUERADE in POSTROUTING; first packet only, conntrack for the rest; `conntrack -D` after rule changes |

```bash
ip route get IP ; ip neigh ; ip -s link ; traceroute -n IP ; tcpdump -eni IF arp
arping -D -I IF IP ; iptables -t nat -S ; conntrack -L ; sysctl net.ipv4.ip_forward
```

## Self-check

<details markdown="1"><summary>1. Which addresses in a packet change at a router, and which do not?</summary>

Ethernet source and destination change at every hop; the TTL drops by one; IP source and destination
stay the same unless the router does NAT.

</details>

<details markdown="1"><summary>2. A host has routes for 10.0.0.0/8 via A and 10.1.0.0/16 via B. Where does 10.1.2.3 go, and 10.2.2.3?</summary>

`10.1.2.3` matches both; the `/16` is longer, so via B. `10.2.2.3` matches only the `/8`, so via A.

</details>

<details markdown="1"><summary>3. Why did every host on the lab's LAN see client1's ARP request?</summary>

ARP requests are sent to the broadcast MAC `ff:ff:ff:ff:ff:ff`; only the reply is unicast.

</details>

<details markdown="1"><summary>4. Requests reach a server but replies never reach the client. Name three causes.</summary>

The server has no route back (or a default route that leads elsewhere); an asymmetric return path
dropped by `rp_filter` or a stateful firewall; the reply bypasses the NAT that translated the request.

</details>

<details markdown="1"><summary>5. What is in a conntrack entry for a masqueraded connection?</summary>

Two tuples: the original direction as the client sent it (private source), and the expected reply
direction (from the server to the router's public address and the translated port). Replies are
matched against the second tuple and rewritten back.

</details>

<details markdown="1"><summary>6. What does a gratuitous ARP do, and when is it needed?</summary>

It announces the sender's own IP-to-MAC mapping without being asked, so neighbours update their caches.
It is needed when an IP moves to another machine, such as a virtual IP during failover.

</details>

## Sources

- RFC 791, Internet Protocol. <https://www.rfc-editor.org/rfc/rfc791>
- RFC 4632, Classless Inter-domain Routing (CIDR). <https://www.rfc-editor.org/rfc/rfc4632>
- RFC 1918, Address Allocation for Private Internets. <https://www.rfc-editor.org/rfc/rfc1918>
- RFC 6598, Shared Address Space (100.64.0.0/10). <https://www.rfc-editor.org/rfc/rfc6598>
- RFC 3021, Using 31-Bit Prefixes on IPv4 Point-to-Point Links. <https://www.rfc-editor.org/rfc/rfc3021>
- RFC 5737, IPv4 Address Blocks Reserved for Documentation. <https://www.rfc-editor.org/rfc/rfc5737>
- RFC 826, An Ethernet Address Resolution Protocol. <https://www.rfc-editor.org/rfc/rfc826>
- RFC 5227, IPv4 Address Conflict Detection. <https://www.rfc-editor.org/rfc/rfc5227>
- RFC 4861, Neighbor Discovery for IPv6. <https://www.rfc-editor.org/rfc/rfc4861>
- RFC 3022, Traditional IP Network Address Translator. <https://www.rfc-editor.org/rfc/rfc3022>
- Linux kernel IP sysctl documentation (`ip_forward`, `rp_filter`, `neigh/default/gc_thresh*`). <https://docs.kernel.org/networking/ip-sysctl.html>
- AWS, Subnet CIDR blocks (reserved addresses). <https://docs.aws.amazon.com/vpc/latest/userguide/subnet-sizing.html>
