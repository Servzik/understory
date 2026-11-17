# A16 VPNs and firewalls

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A10](10-ip-routing-nat.md) (routing, NAT, conntrack), [A11](11-tcp.md) (MSS),
[A13](13-tls-pki.md) (keys and authentication).

**Progress**

- [ ] I can explain how a site-to-site tunnel routes private addresses across the internet
- [ ] I can predict what a tunnel does to MTU and fix the resulting black hole
- [ ] I can write a default-drop stateful rule set and say what conntrack does for it
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Private networks have to talk to each other across networks nobody trusts: offices to clouds, VPCs to
data centres, engineers to production. VPNs do that, and firewalls decide what may talk at all. Both
are simple in principle and produce some of the most confusing incidents in practice: tunnels that
pass `ping` but hang on real traffic, firewall changes that "did not take effect", rules that block
the ICMP everyone forgot was needed, and connections that survive the rule meant to kill them. This
chapter measures each of those.

## Mental model

A **tunnel** puts a whole packet inside another packet. The inner packet keeps its private addresses;
the outer packet carries the public addresses of the two tunnel endpoints, so the internet routes it
like any other traffic. A **VPN** is a tunnel whose inner packets are encrypted and authenticated, so
the networks in between can neither read nor forge them.

A **firewall** is a list of rules the kernel checks for each packet. A **stateful** firewall remembers
connections (Linux's conntrack table, [A10](10-ip-routing-nat.md)), so it can allow "replies to
connections we started" without opening a port for them.

The lab (every output below comes from it):

```text
 a1 10.10.1.10 ── gwA 10.10.1.1 | 192.0.2.2 ── inet 192.0.2.1 | 198.51.100.1 ── 198.51.100.2 gwB | 10.20.1.1 ── b1 10.20.1.10
   site A                WireGuard endpoint        "the internet": routes only          WireGuard endpoint,     site B
                                                    public addresses                    stateful firewall
```

## How it actually works

### Why a tunnel is needed at all

```text
  2 packets transmitted, 0 received, 100% packet loss, time 1007ms
```

Without a VPN, a1 cannot reach 10.20.1.10: the internet router has no route for private addresses,
and must not have one, since every company uses the same ranges. Something has to carry the private
packet inside a public one.

### WireGuard: a site-to-site tunnel in four commands

Each gateway has a key pair. Each lists the other as a peer, with the peer's public key, its public
endpoint, and the private ranges behind it (`allowed-ips`):

```bash
wg genkey > gwA.key; wg pubkey < gwA.key > gwA.pub
ip link add wg0 type wireguard
wg set wg0 private-key gwA.key listen-port 51820 \
  peer <gwB public key> endpoint 198.51.100.2:51820 allowed-ips 10.99.0.2/32,10.20.1.0/24
ip route add 10.20.1.0/24 dev wg0
```

Then a1 pinged b1, and the internet router captured what crossed it (real output):

```text
  64 bytes from 10.20.1.10: icmp_seq=1 ttl=62 time=2.35 ms
  what the internet router saw:
    IP 192.0.2.2.51820 > 198.51.100.2.51820: UDP, length 148
    IP 198.51.100.2.51820 > 192.0.2.2.51820: UDP, length 92
    IP 192.0.2.2.51820 > 198.51.100.2.51820: UDP, length 128
    IP 198.51.100.2.51820 > 192.0.2.2.51820: UDP, length 128
  gwA's view of the peer:
    endpoint: 198.51.100.2:51820
    allowed ips: 10.99.0.2/32, 10.20.1.0/24
    latest handshake: 2 seconds ago
```

The internet saw only UDP between the two gateways. The first two packets are WireGuard's handshake
(the 148-byte initiation and 92-byte response), which happens on first use, not when the interface is
configured; then the encrypted ping and its reply, each 128 bytes: the 84-byte inner packet padded to
a multiple of 16 (but never beyond the interface MTU, so a 1,420-byte packet gets no padding), plus
32 bytes of WireGuard header and authentication tag. TTL 62 shows two routed
hops (gwA and gwB); the internet router is invisible from inside the tunnel.

What makes WireGuard simple to operate:

- **Keys are identities.** A peer is its public key; there are no certificates, user names or
  negotiation of algorithms (it uses one fixed modern set, so there is nothing to misconfigure, and
  upgrading the cryptography means a new protocol version).
- **It is quiet.** Without a keepalive it sends nothing until there is traffic (so in the lab the
  handshake happened on the first ping), it does not answer unauthenticated packets, and it re-keys
  every two minutes while in use. Behind NAT, a `PersistentKeepalive` (commonly 25 s) keeps the NAT
  mapping open so the far side can reach you; with it set, the peer sends a keepalive, and so
  handshakes, as soon as the interface is up.
- **Roaming.** A peer's endpoint is updated to wherever its latest authenticated packet came from, so a
  laptop that changes networks keeps its tunnel.

### AllowedIPs is a routing table and an access list

```text
  gwB allows only 10.99.0.1/32 from gwA: 2 packets transmitted, 0 received, 100% packet loss
  10.10.1.0/24 allowed again:           2 packets transmitted, 2 received, 0% packet loss
```

WireGuard calls this **cryptokey routing**. Outgoing, `allowed-ips` decides which peer a packet is
encrypted for. Incoming, after decrypting a packet from a peer, WireGuard drops it unless its source
address is in that peer's `allowed-ips`. When gwB allowed only gwA's tunnel address, packets from a1
arrived, decrypted correctly, and were dropped. So a compromised peer cannot claim to be another
network. The most common WireGuard misconfiguration is a range missing from `allowed-ips` on one
side, and it breaks **both** directions for that range: inbound packets are dropped after decryption,
and outbound packets to it have no peer to be encrypted for. The tell-tale sign is a healthy handshake
and working gateway-to-gateway pings while every flow between the uncovered subnets fails.

### Tunnels cost bytes: MTU

Every tunnel adds headers. WireGuard adds 20 (IPv4) + 8 (UDP) + 32 (its own) = 60 bytes over IPv4,
80 over IPv6, so it sets its interface MTU to 1500 − 80 = 1420 to be safe either way:

```text
  ping -M do -s 1392 (packet 1420 bytes) a1 -> b1: 1 received
  ping -M do -s 1393 (packet 1421 bytes) a1 -> b1: Frag needed and DF set (mtu = 1420
  outer packet for a 1420-byte inner packet (tcpdump -v on gwA's WAN):
    flags [none], proto UDP (17), length 1480)
  the same ping again, now that a1 has cached the path MTU: ping: sendmsg: Message too long
  a1's route cache for 10.20.1.10: mtu 1420
```

a1's own interface is 1500, so it sent a 1421-byte packet with "don't fragment"; gwA could not fit it
into wg0 and answered with ICMP "fragmentation needed, MTU 1420". a1 cached that, and the next attempt
failed locally. This is **path MTU discovery** (PMTUD) working. Note the outer packet: 1,480 bytes
with no DF flag, so if the path between the gateways is narrower than 1,480 the outer packet is
fragmented rather than dropped, which works but costs performance.

Typical overheads to know: WireGuard 60/80, VXLAN 50, GRE 24, IPsec ESP in tunnel mode about 50 to 73
depending on cipher and NAT traversal, and cloud overlays that already reduce the MTU (AWS uses 9001 inside a VPC and over intra-region peering, 8500 through Transit Gateway,
and 1500 through internet gateways and VPN connections; GCP's default VPC MTU is 1460).

### When ICMP is blocked: the PMTUD black hole

PMTUD depends on one ICMP message reaching the sender. The lab removed it, on a plain routed path
(no tunnel, to isolate the mechanism; a tunnel's smaller MTU creates exactly the same situation). gwA
downloaded 1 MB from gwB; every interface was 1500 except the router's side of the link to gwA, which
was 1400:

```text
  ICMP allowed:                                200 1048576 bytes in 0.002510 s
    gwB (the sender) learned from ICMP: mtu 1400
  ICMP 'fragmentation needed' dropped on gwB:  200 0 bytes in 5.002672 s
    ICMP messages dropped: packets 7
  still dropped, MSS clamped to 1360 on inet:  200 1048576 bytes in 0.001560 s
```

With ICMP blocked, the TCP handshake and the small HTTP headers got through (`200`), and then the
transfer **hung with 0 bytes of body** until curl gave up: every full-size segment was dropped at the
narrow link, the "fragmentation needed" replies were dropped by the sender's firewall, and TCP kept
retransmitting the same too-big segments (Linux does not rate-limit "fragmentation needed", so the 7
dropped ICMP messages are 7 oversized segments). That is the signature of an MTU black hole: small things
work, big things hang, no error.

Two fixes, in order of preference:

1. **Allow the ICMP that PMTUD needs**: IPv4 type 3 code 4 ("fragmentation needed") and IPv6 type 2
   ("packet too big"). Blocking all ICMP "for security" is the usual cause. IPv6 routers never
   fragment, so for IPv6 this ICMP is not optional.
2. **Clamp the TCP MSS** on the router or tunnel endpoint, rewriting the maximum segment size in SYN
   packets so neither side ever sends a segment too big for the path. The lab set it to 1360 (1400
   minus 40 bytes of IP and TCP headers) and the transfer worked with ICMP still blocked. nftables:
   `tcp flags syn tcp option maxseg size set 1360` (or `set rt mtu` to derive it from the route);
   iptables: `-j TCPMSS --clamp-mss-to-pmtu`. It only helps TCP; UDP and QUIC need correct MTUs or
   their own probing (packetization-layer PMTUD, RFC 8899). Linux can also probe for TCP
   (`net.ipv4.tcp_mtu_probing`).

### IPsec and other VPNs

- **IPsec** is the standard for site-to-site VPNs between different vendors and to clouds (AWS
  Site-to-Site VPN, Azure VPN Gateway, Google Cloud VPN are all IPsec). IKEv2 on UDP 500 authenticates
  the peers (pre-shared keys or certificates) and agrees keys; ESP (IP protocol 50) carries the
  encrypted packets, wrapped in UDP 4500 when NAT is in the way (NAT traversal). Many more options than
  WireGuard, so most failures are mismatched proposals (cipher, integrity, Diffie-Hellman group), mismatched
  traffic selectors (the "allowed ranges") or authentication (in IKEv2 each side enforces its own
  lifetimes, so lifetime mismatches mattered mostly in IKEv1); cloud VPNs typically run two tunnels and BGP over them for failover.
- **TLS-based VPNs** (OpenVPN, most commercial remote-access VPNs) use TLS to authenticate and agree
  keys. OpenVPN defaults to UDP 1194, and is often run on TCP or UDP 443 to get through restrictive
  networks; over TCP they suffer when TCP is tunnelled inside TCP (both layers
  retransmit on loss).
- **Mesh overlays** (Tailscale, Netbird, Nebula) build a WireGuard or similar mesh between every
  device, with a coordination service distributing keys and access rules. To connect two devices that
  are both behind NAT, each discovers its public address and port (STUN-style), both send UDP to each
  other at the same time so their NATs open a mapping ("hole punching"), and when a NAT rewrites ports
  unpredictably (symmetric NAT) traffic goes through a relay (Tailscale's DERP servers, Netbird's TURN,
  Nebula's relays).
- **Full or split tunnel.** A remote-access client either sends everything through the tunnel
  (`AllowedIPs = 0.0.0.0/0`) or only company ranges. Full tunnels need a routing trick so the tunnel's
  own encrypted packets do not loop back into it: `wg-quick` marks them (fwmark 51820) and routes all
  other traffic through a separate table with `ip rule`. Split tunnels risk DNS leaks: company names
  resolved by the local network's resolver, or private names failing to resolve.
- **Zero-trust access** replaces "on the VPN means trusted" with per-request checks of user and device
  identity at an identity-aware proxy (Google's BeyondCorp model). Many companies now use VPNs only for
  network-level links (sites, VPCs) and identity-aware proxies for people.

### A stateful firewall with nftables

gwB's forward chain: drop by default, allow replies, allow one service from site A:

```text
  table inet fw {
  	chain forward {
  		type filter hook forward priority filter; policy drop;
  		ct state established,related accept
  		ct state invalid drop
  		iifname "wg0" oifname "lan" ip daddr 10.20.1.10 tcp dport { 7000, 8080 } accept comment "allow-app"
  		iifname "wg0" oifname "lan" ip daddr 10.20.1.10 tcp dport 9091 reject with tcp reset
  		iifname "wg0" oifname "lan" icmp type echo-request accept
  	}
  }
  a1 -> b1:8080 (allowed):            200 exit=0  (0.01 s)
  a1 -> b1:9090 (dropped by policy):  000 exit=28  (3.01 s)
  a1 -> b1:9091 (rejected with RST):  000 exit=7  (0.02 s)
  b1 -> a1:8080 (new, from inside):   000 exit=28  (3.01 s)
  conntrack: tcp      6 113 TIME_WAIT src=10.10.1.10 dst=10.20.1.10 sport=37476 dport=8080 src=10.20.1.10 dst=10.10.1.10 sport=8080 dport=37476 [ASSURED] ...
```

How to read it:

- **Order matters, first match wins** within a chain. A `drop` is final; an `accept` only ends this
  base chain, and other base chains on the same hook (other tables or priorities, such as Docker's,
  kube-proxy's or firewalld's) still run and may drop the packet. `ct state established,related
  accept` comes first, so the bulk of traffic (packets of connections already allowed) is accepted
  after one cheap lookup, and only the first packet of each connection walks the rest.
- **Replies need no rules.** b1's responses to a1 were accepted as `established`; there is no rule
  allowing traffic from `lan` to `wg0`, so b1 could not *start* a connection to a1 (timed out).
- **Drop or reject.** Dropping made the client wait for its timeout (3 s here, much longer by default
  for TCP connects, [A11](11-tcp.md)); rejecting with a TCP reset failed in 20 ms ("connection
  refused", curl exit 7). Reject inside your own network, where fast failure helps callers; drop at the
  internet edge, where answering helps scanners.
- **conntrack** recorded the flow both ways (original and reply tuples) and marked it `[ASSURED]` (for
  TCP, once the handshake completed); assured entries are not dropped early when the table fills. The
  entry stays in `TIME_WAIT` for up to 120 s after the close.

### Changing rules does not cut existing connections

```text
  allow rule deleted after 1 s (handle 5)
  a NEW connection after the change: TimeoutError: timed out
    echoes answered on the existing connection: 16 of 16
```

A client held a connection to b1 open and sent a message every 250 ms. After one second the allow rule
was deleted. New connections failed at once; the existing one kept working for all 16 messages,
because its packets matched `ct state established` before reaching the deleted rule. This surprises
people during incidents: blocking an attacker's port does not stop a session already open. To cut
existing flows, delete their conntrack entries as well (`conntrack -D -s <address>`) or add a drop rule
*before* the established rule.

### Firewall traps worth knowing

- **IPv6.** A host with IPv6 needs IPv6 rules too: an iptables rule set with no `ip6tables`
  equivalent leaves the IPv6 path open. In an nftables `inet` table one rule set covers both, but
  `icmp` matches only IPv4 (`icmpv6` is separate), and IPv6 needs ICMPv6 neighbour discovery (types 133
  to 136) and packet-too-big allowed or it stops working (RFC 4890 lists what to permit).
- **Docker published ports bypass host input rules.** A published port is DNATed and then *forwarded*
  to the container, so rules in the host's INPUT chain (and tools such as ufw that write there) do not
  apply. Filter in Docker's `DOCKER-USER` chain, or publish on `127.0.0.1` only.
- **Egress filtering.** Default-allow outbound traffic is how malware calls home and data leaves.
  Restricting egress to known destinations (proxies, allow-lists, Kubernetes egress policies) is a
  real control, and one that breaks things that were never documented, so roll it out in log-only mode
  first.
- **Logging drops** with a rate limit (`log prefix "fw-drop " limit rate 5/second`) so a scan does not
  fill the disk.

### Firewalls in the cloud and in Kubernetes

- **AWS security groups** are stateful (replies are allowed automatically) and only allow, never deny.
  **Network ACLs** are stateless and ordered: a rule allowing a request does not allow its reply, so
  outbound rules must also allow the client's ephemeral ports (1024 to 65535 to be safe, since clients
  differ; Linux uses 32768 to 60999 by default). Forgetting the return rule on a NACL is a classic
  half-working network.
- **Kubernetes NetworkPolicy**: all pod traffic is allowed until a policy selects a pod; then only
  what some policy allows is permitted, in the directions (`Ingress`, `Egress`) that policy lists. It
  is enforced by the CNI plugin; with a CNI that does not implement it, policies are silently ignored.
  An egress policy that forgets DNS (UDP and TCP 53 to the cluster DNS) breaks every name lookup.
- **Managed tiers.** Beyond security groups, clouds offer stateful inspection firewalls for whole
  networks (AWS Network Firewall, Azure Firewall alongside network security groups, Google Cloud NGFW
  with hierarchical policies) for egress filtering, domain filtering and central rules.
- **Host firewalls on Kubernetes nodes** share the kernel's netfilter tables with kube-proxy and the
  CNI, so hand-written rules can be overwritten or can break Service traffic; manage node rules with
  the same tooling that manages the cluster.

## Hands-on

```bash
bash labs/03-networking-fundamentals/run-a16.sh     # builds handbook-vpn-lab:1 once; needs the WireGuard kernel module
```

Commands to know:

```bash
wg show                                   # peers, endpoints, allowed ips, latest handshake, bytes
ip route get <dest>                       # which interface, and any cached path MTU
ping -M do -s 1472 <dest>                 # largest unfragmented IPv4 packet on a 1500 path (1472 + 28)
tracepath <dest>                          # path MTU hop by hop
nft list ruleset                          # all nftables rules; add -a to see rule handles
nft add rule inet fw forward ... counter  # counters show which rule matched
conntrack -L                              # entries
conntrack -C                              # count
conntrack -S                              # per-CPU statistics (insert_failed, drop)
conntrack -D -s <address>                 # cut existing flows from an address
```

Break-it exercises (predict first; details on the [lab page](../labs/networking-fundamentals.md)):

1. Remove `10.20.1.0/24` from gwA's `allowed-ips` but keep the route via wg0. Which direction breaks,
   and what does `wg show` say?
2. Put the `ct state established,related accept` rule last. What still works?
3. Reduce gwA's `wan` MTU to 1400 and send 1,400-byte pings through the tunnel. What happens to the
   outer packets?
4. Drop ICMP type 3 code 4 in gwA's *output* chain (gwA generates the "fragmentation needed" itself,
   so a forward-chain rule never sees it), then download a large file from b1 through the tunnel.
   What happens, and why does `ping` alone not show it?

## How it breaks and how to debug it

Debug in this order: **is the tunnel up** (`wg show` handshake time, IPsec SA status), **is traffic
routed into it** (`ip route get`), **is it accepted at the far end** (allowed IPs or traffic
selectors), **does it fit** (MTU), **is a firewall dropping it** (counters, conntrack).

| Symptom | Mechanism | Evidence | Fix | Prevention |
|---|---|---|---|---|
| Tunnel "up", no traffic | No handshake yet (no traffic, wrong endpoint, UDP blocked) | `latest handshake` missing or old | Fix endpoint or firewall for UDP 51820 / 500 / 4500 | Monitor handshake age |
| Handshake fine, site-to-site traffic fails | Range missing from AllowedIPs or traffic selectors on one side | Gateway tunnel addresses ping; hosts behind them do not, in either direction | Make both sides list both ranges | Generate configs from one source |
| Connections work only when started from one site | Stateful firewall or NAT on one gateway | Replies pass, new inbound connections time out | Add the rule, or remove the NAT | Write firewall intent per direction |
| ping works, SSH or HTTPS hangs | MTU black hole: big packets dropped, ICMP blocked | `ping -M do` large sizes fail; transfers stall at 0 bytes | Allow ICMP frag-needed / packet-too-big; clamp MSS | Set tunnel MTUs explicitly; test with large packets |
| Slow throughput through a tunnel | Outer packets fragmented | Fragments in a capture on the WAN | Lower the tunnel MTU | Plan MTU for every overlay |
| Behind NAT, far side cannot reach you after idle | NAT mapping expired | Works only after you send first | `PersistentKeepalive` | Keepalive on NATed peers |
| Firewall change "did nothing" | Existing flows matched `established` | Old connections still working | `conntrack -D`, or a drop before the established rule | Plan cutovers with conntrack in mind |
| Calls hang for seconds before failing | Firewall drops instead of rejecting | Client timeouts, no RST in a capture | Reject inside trusted networks | Agree drop vs reject per zone |
| Replies blocked on a stateless filter | NACL missing return rule for ephemeral ports | Requests reach the server, replies never arrive | Allow ephemeral ports outbound | Prefer stateful security groups |
| Pods cannot resolve names after a policy | Egress policy forgot DNS | Lookups time out | Allow UDP/TCP 53 to cluster DNS | Policy templates with DNS included |
| Random drops on a busy gateway | conntrack table full | `nf_conntrack: table full` in `dmesg` | Raise `nf_conntrack_max`; reduce churn | Alert on conntrack usage |

## Trade-offs and alternatives

- **WireGuard or IPsec.** WireGuard: small, fast, few options, easy to reason about; not a standard
  that appliances and clouds speak. IPsec: interoperable everywhere, many knobs and many ways to
  misconfigure. Default: IPsec where the other side is a cloud gateway or appliance, WireGuard (or a
  WireGuard-based mesh) between machines you control.
- **VPN or zero-trust access for people.** A VPN puts the user on the network; an identity-aware proxy
  grants access per application and per request. Default: identity-aware access for people,
  VPNs for network-to-network links.
- **Drop or reject.** Reject inside, drop at the internet edge.
- **Stateful or stateless filtering.** Stateful is easier and safer to write; stateless is cheaper per
  packet and has no table to fill. Default: stateful, with conntrack sized and monitored; stateless for
  very high-rate edges.
- **MSS clamping or correct MTUs.** Clamping is a quick fix for TCP only; correct MTUs everywhere fix
  every protocol. Do both on tunnels.

## Production concerns

- **Key and secret rotation** for VPN peers, and removal of peers when people or sites leave.
- **Redundancy**: two tunnels per site with dynamic routing (BGP) or health-based failover.
- **Monitoring**: handshake age, bytes per peer, tunnel up/down, firewall drop counters, conntrack usage.
- **Rule management** as code, reviewed, with comments and counters; periodic removal of unused rules.
- **Logging drops** with rate limits, so a scan does not fill the disk.

## Common misconceptions

- **"Blocking ICMP is safer."** It breaks path MTU discovery; allow the types that matter.
- **"The firewall change applies to everything immediately."** Not to established connections.
- **"The VPN is up, so traffic flows."** Without a keepalive WireGuard handshakes only when there is
  traffic, and allowed ranges must match on both sides.
- **"A VPN makes the network trusted."** It authenticates a device or site, not each request.
- **"Security groups and NACLs work the same way."** One is stateful, the other is not.
- **"NetworkPolicy blocks traffic by default."** Only once a policy selects the pod, and only if the CNI
  enforces it.

## Interview section

### Say it out loud (about 60 seconds)

> A VPN tunnel wraps each private packet in a public one between two gateways, encrypted and
> authenticated. In a lab with WireGuard, the internet saw only UDP between the gateways: a 148-byte
> handshake, then 128-byte encrypted packets. WireGuard's allowed IPs are both its routing table and its
> access list: a peer's decrypted packets are dropped unless their source is in its range. Tunnels add
> headers, 60 to 80 bytes for WireGuard, so the inner MTU drops to 1420. Path MTU discovery needs ICMP
> "fragmentation needed"; when a firewall blocks it, small requests work and big transfers hang with no
> error, which the lab reproduced and fixed with MSS clamping. A stateful firewall accepts established
> traffic first and filters only new connections, which is also why deleting a rule does not cut a
> connection that is already open: in the lab the old connection kept working while new ones failed.

### Fundamental

**Q1. SSH to a server across a VPN connects, but the session freezes as soon as you run a command with
lots of output. What is going on?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** recognising an MTU black hole from symptoms.

**Strong answer.** Small packets (handshake, prompt) pass, full-size packets do not: an MTU problem.
The tunnel adds headers, so full-size packets from the server no longer fit somewhere on the path, and
the ICMP "fragmentation needed" that should tell the sender to shrink them is being blocked, so the
sender retransmits the same oversized segments forever. I would confirm with `ping -M do -s` at
decreasing sizes and `tracepath`. Fix: allow ICMP type 3 code 4 (and ICMPv6 packet-too-big), and clamp
the TCP MSS on the tunnel endpoints. In a lab (a plain routed path with a 1,400-byte link, which a tunnel
mimics), a 1 MB transfer went from complete, to stalled at 0 bytes with ICMP dropped, to complete
again with an MSS of 1360.

**Follow-ups.** *Why does MSS clamping not help a UDP application?* MSS is a TCP option; UDP needs a
correct MTU or its own probing. *Why is IPv6 stricter?* Routers never fragment IPv6.

**Weak answer:** "The VPN is unstable; restart it."

</details>

**Q2. Stateful versus stateless firewalls: what is the practical difference?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** connection tracking and its consequences.

**Strong answer.** A stateful firewall tracks connections, so one rule allowing a request also allows
its replies, and traffic of established connections is accepted early and cheaply. A stateless
filter judges each packet alone, so you must also allow the replies, which for TCP means the client's
ephemeral port range. AWS security groups are stateful and NACLs stateless, which is why NACLs need
outbound rules for ports 1024 to 65535. State has costs: a table that can fill up, and the surprise
that removing a rule does not affect connections already in the table.

**Follow-ups.** *What does `ct state invalid drop` catch?* Packets conntrack cannot place: segments
outside the TCP window, malformed packets, ICMP errors that match no connection. (A stray ACK is not
invalid by default: Linux picks it up as a new connection, so hardened rule sets also drop new TCP
connections that do not start with a SYN.) *Drop or reject?* Reject inside for fast failures, drop at the edge.

**Weak answer:** "Stateful firewalls are more secure."

</details>

### Senior

**Q3. During an incident you block an attacker's IP on the firewall, but their session keeps working.
Why, and what do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** how rule order and conntrack interact.

**Strong answer.** Most stateful rule sets accept `established,related` traffic first. My new rule
only applies to packets that reach it, which are the first packets of new connections; the attacker's
existing connection matches the established rule and never sees the block. I measured exactly this:
after deleting an allow rule, a held-open connection answered 16 of 16 messages while new connections
failed. To cut it, delete the conntrack entries (`conntrack -D -s <ip>`) or insert the block before the
established rule (in nftables, a rule at the top of the chain or a set of blocked addresses checked
first), and on cloud firewalls check how existing flows are treated.

**Follow-ups.** *Does the same apply to Kubernetes NetworkPolicy changes?* The Kubernetes
documentation leaves existing connections implementation-defined. *And cloud firewalls?* Removing a
security-group rule leaves tracked connections alone, while network ACL changes apply to the next
packet. *How do you find which rule matched?* Rule counters, or `nft monitor trace` for packets marked
with `meta nftrace set 1`.

**Weak answer:** "The firewall needs a restart."

</details>

**Q4. A site-to-site WireGuard tunnel shows a recent handshake and the two gateways can ping each
other's tunnel addresses, but hosts at site A cannot reach hosts at site B. What do you check?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** cryptokey routing and asymmetric configuration.

**Strong answer.** A recent handshake proves the keys and endpoints are right, so look at the ranges and
routes. On each gateway: is the other site's network in that peer's `allowed-ips`, and is there a route
for it into wg0? A missing range breaks both directions: inbound packets from it are dropped after
decryption, and outbound packets to it have no peer to be encrypted for. In a lab, removing site A's
range from gwB's allowed IPs made host-to-host pings fail completely while the tunnel stayed up. Then
forwarding (`ip_forward`), the gateways' forward-chain firewalls, and the hosts' routes back to the
other site. If instead A can reach B but B cannot start connections to A, suspect a stateful firewall
that allows only connections started from A, or NAT on A's gateway hiding site A behind its tunnel
address.

**Follow-ups.** *What is cryptokey routing?* AllowedIPs used as a routing table outbound and a source
filter inbound. *Why not allow 0.0.0.0/0 everywhere?* A prefix belongs to one peer per interface, so
the one peer holding 0.0.0.0/0 receives all traffic and may send with any source address.

**Weak answer:** "Regenerate the keys."

</details>

### Staff

**Q5. Design connectivity between 40 offices, three cloud regions and a data centre, plus remote access
for 2,000 engineers.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** architecture, failure domains, operations.

**Strong answer.** Separate network links from people. For networks: a hub-and-spoke or regional-hub
design using each cloud's transit service (AWS Transit Gateway, Azure Virtual WAN, Google Network
Connectivity Center), with dedicated interconnects for the data centre and two IPsec tunnels with BGP
per office as primary or backup, so failover is routing, not people. An address plan with no overlaps,
decided first, because overlaps force NAT everywhere. Explicit MTUs for every tunnel and MSS clamping
at the edges. For people, identity-aware access per application (SSO, device posture, short-lived
credentials) instead of a flat VPN; where a network-level tunnel is unavoidable, a WireGuard-based mesh
with access rules by group. Firewalls as code at each boundary, default deny between zones, logs and
counters exported. Operations: monitoring of tunnel and BGP state, handshake age, drop counters,
automated key rotation and peer removal on leave, and regular failover tests.

**Follow-ups.** *Why BGP over the tunnels?* Automatic failover and route propagation instead of static
routes in 40 places. *What breaks first at scale?* Address overlaps and manual rule sprawl.

**Weak answer:** "One VPN concentrator everyone connects to."

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| WireGuard on the wire | UDP (51820 by convention); handshake 148 + 92 bytes on first traffic (or at once with a keepalive); data = inner padded to 16 (capped at MTU) + 32 |
| WireGuard overhead and MTU | 60 bytes over IPv4, 80 over IPv6; interface MTU 1420; outer packet sent without DF (measured) |
| AllowedIPs | outbound routing + inbound source filter (cryptokey routing) |
| Other overheads | VXLAN 50, GRE 24, IPsec ESP about 50 to 73 |
| PMTUD needs | ICMPv4 type 3 code 4, ICMPv6 type 2 |
| Black hole, measured (routed path, 1,400-byte link) | ICMP allowed: 1 MB in 2.5 ms; blocked: 0 bytes in 5 s; MSS 1360 clamp: fixed |
| MSS clamp | nft `tcp flags syn tcp option maxseg size set rt mtu`; iptables `TCPMSS --clamp-mss-to-pmtu` |
| Drop vs reject (measured) | drop 3.0 s (client timeout); reject with RST 0.02 s |
| Rule change | existing flows survive (16 of 16 messages); `conntrack -D` to cut |
| IPsec ports | IKE UDP 500, NAT-T UDP 4500, ESP protocol 50 |
| AWS | security groups stateful; NACLs stateless, allow ephemeral 1024-65535 outbound |

```text
wg show    ip route get D    ping -M do -s 1472 D    tracepath D    nft -a list ruleset    conntrack -L / -D -s IP
```

## Self-check

<details markdown="1"><summary>1. Why could the internet router not see the ICMP pings between a1 and b1?</summary>

They were encrypted inside UDP packets between the gateways; the router saw only the outer headers.

</details>

<details markdown="1"><summary>2. Why did gwB drop a1's packets when only gwA's tunnel address was allowed?</summary>

After decrypting, WireGuard checks that the source address is in the sending peer's allowed IPs; a1's
address was not.

</details>

<details markdown="1"><summary>3. Why did the 1 MB download stall at 0 bytes instead of failing?</summary>

Small packets passed, full-size ones were dropped at the narrow link, and the ICMP telling the sender
to shrink them was blocked, so it retransmitted the same oversized segments until curl timed out.

</details>

<details markdown="1"><summary>4. Why did MSS clamping fix it without ICMP?</summary>

The router rewrote the MSS in the SYN, so the sender never built segments larger than the narrow link
could carry.

</details>

<details markdown="1"><summary>5. Why did b1 fail to connect to a1 while a1's connections to b1 got replies?</summary>

Replies matched `ct state established`; there was no rule allowing new connections from b1's side.

</details>

<details markdown="1"><summary>6. Why did the existing connection survive the rule deletion?</summary>

Its packets matched the `established` rule before reaching the deleted rule; only new connections are
checked against the rest of the chain.

</details>

## Sources

- WireGuard: Next Generation Kernel Network Tunnel (Donenfeld, NDSS 2017), and the protocol page. <https://www.wireguard.com/protocol/>
- `wg(8)` manual. <https://man7.org/linux/man-pages/man8/wg.8.html>
- nftables wiki: tables, chains, rules, `ct state`, `reject`, maxseg mangling. <https://wiki.nftables.org/>
- RFC 1191 (Path MTU discovery), RFC 8201 (IPv6), RFC 4821 and RFC 8899 (packetization-layer PMTUD). <https://www.rfc-editor.org/rfc/rfc8899>
- RFC 7296 (IKEv2), RFC 4303 (ESP), RFC 3948 (UDP encapsulation of ESP). <https://www.rfc-editor.org/rfc/rfc7296>
- conntrack-tools manual. <https://conntrack-tools.netfilter.org/manual.html>
- AWS VPC documentation: security groups and network ACLs. <https://docs.aws.amazon.com/vpc/latest/userguide/infrastructure-security.html>
- Kubernetes documentation: Network Policies. <https://kubernetes.io/docs/concepts/services-networking/network-policies/>
- Linux kernel documentation, `ip-sysctl` (`tcp_mtu_probing`, `ip_local_port_range`). <https://docs.kernel.org/networking/ip-sysctl.html>
