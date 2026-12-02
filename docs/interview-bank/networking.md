# Interview bank: Networking fundamentals

Entries for Part A, chapters A10 to A17, added as each chapter is written. NET-01 to NET-06 cover A10
(five more are worked inside [A10](../01-foundations/10-ip-routing-nat.md#interview-section));
NET-07 to NET-11 cover A11 (six more inside [A11](../01-foundations/11-tcp.md#interview-section)); NET-12 to NET-15 cover A12 (five more inside [A12](../01-foundations/12-udp-dns.md#interview-section)).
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

---

### NET-12 How would you debug "DNS is slow" in a containerised service?

`SRE, Platform · senior · DNS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** A method that separates the stub, the resolver and the path.

**Strong spoken answer.** First I would measure the shape: a fixed extra delay (5 s, 3 s, 1 s) points at
timeouts; a general slowdown points at load. Then I would compare `getent ahosts name` inside the
container with `dig @resolver name`: if `dig` is fast and `getent` is slow, the stub is the problem: the
search list and `ndots` turning one lookup into several, or a dead first nameserver. A capture on port 53
shows exactly which names are queried and which go unanswered. If the resolver itself is slow, I check
its CPU, cache hit ratio and upstream latency, and on Kubernetes nodes the conntrack `insert_failed`
counter for the parallel A/AAAA race. Fixes range from a trailing dot or lower `ndots`, through
`timeout:1`, to a node-local caching resolver, and above all connection reuse so lookups are rare.

**Follow-up chain.**

1. *Why might Alpine-based images behave differently?* musl queries all servers in parallel, ignores
   most options and lacked TCP fallback before 1.2.4.
2. *What exactly does `ndots:5` cost for an external name?* With three search domains, up to eight
   queries (four names, A and AAAA) instead of two.

**Weak answer and red flags.** "Add more CoreDNS replicas" as the first step.
**What a senior answer adds.** Distinguishing stub from resolver with `getent` versus `dig`.

**Chapter:** [A12](../01-foundations/12-udp-dns.md#the-stub-resolver-where-most-of-the-latency-is).

</details>

---

### NET-13 Why does DNS use UDP, and when does it use TCP?

`Network · fundamental · DNS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Protocol trade-offs, and a classic firewall mistake.

**Strong spoken answer.** A typical query and answer each fit in one small packet, so UDP avoids a
handshake and connection state on servers that answer millions of queries; the client handles loss by
retrying after a timeout. TCP is used when an answer is too big for the advertised UDP size (the server
sets the truncation flag and the client retries over TCP), for zone transfers, and for encrypted DNS
(DoT, and DoH over HTTPS). TCP support is mandatory, so firewalls must allow TCP 53 as well; blocking it
breaks only the names with large answers, which makes it hard to diagnose.

**Follow-up chain.**

1. *Why ~1232 bytes rather than larger UDP answers?* Larger datagrams are fragmented, and fragments are
   often dropped or exploited.
2. *What risk does UDP create?* Spoofed source addresses enable reflection and amplification attacks.

**Weak answer and red flags.** "DNS only uses UDP."

**Chapter:** [A12](../01-foundations/12-udp-dns.md#big-answers-truncation-and-tcp).

</details>

---

### NET-14 What is negative caching, and how has it bitten teams?

`SRE, DevOps · senior · DNS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing that "does not exist" is cached too.

**Strong spoken answer.** Resolvers cache NXDOMAIN and NODATA answers for the zone's negative TTL, the
smaller of the SOA record's TTL and its minimum field. The usual incident: a deployment creates a DNS
record and a client looks the name up a moment too early, gets NXDOMAIN, and keeps getting it for the
negative TTL even though the record now exists; with a large SOA minimum that can be an hour. In my lab a
20-second negative TTL kept a newly created name invisible for 20.4 seconds. Prevention: create records
before anything resolves them (make the deploy wait), keep the negative TTL modest, and do not have
health checks resolve names that do not exist yet.

**Follow-up chain.**

1. *How do you see the negative TTL?* The SOA record in the authority section of the NXDOMAIN answer.
2. *Can you flush it?* On resolvers you control (`unbound-control flush`, `rndc flushname`); not in
   anyone else's.

**Weak answer and red flags.** "DNS takes time to propagate."

**Chapter:** [A12](../01-foundations/12-udp-dns.md#caching-ttls-and-why-changes-are-slow).

</details>

---

### NET-15 A domain works from your laptop but returns SERVFAIL from the corporate resolver. Walk me through it.

`Network, Security · senior · DNS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Telling DNSSEC failures from delegation problems.

**Strong spoken answer.** SERVFAIL means the resolver could not produce an answer. Two broad causes:
it could not reach or understand the authoritative servers (broken delegation, missing glue, servers
down, a firewall blocking the resolver's queries or TCP fallback), or it is a validating resolver and
the DNSSEC chain fails while my laptop's resolver does not validate. I would run `dig @corporate name
+cd`: if checking-disabled succeeds, it is DNSSEC (an expired signature or a DS record that no longer
matches the key). If it still fails, `dig +trace` from the resolver's network shows where the referral
chain breaks. The owner of the zone fixes DNSSEC; we can only add a temporary negative trust anchor on
our resolver, with a ticket to remove it.

**Follow-up chain.**

1. *What is a negative trust anchor?* A resolver setting that skips validation for one domain.
2. *Why is DNSSEC breakage so total?* Validating resolvers refuse to return unverifiable data, so the
   whole zone disappears for their users.

**Weak answer and red flags.** "Their DNS is down."

**Chapter:** [A12](../01-foundations/12-udp-dns.md#dnssec-in-one-section).

</details>

---

### NET-16 Walk me through what a client checks before it trusts a server certificate.

`SRE, Network, Security · fundamental · TLS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you know validation as separate checks, each with its own
failure message, rather than "the certificate is valid".

**Strong spoken answer.** First it builds a chain: from the server's certificate, through the
intermediates the server sent (or that the client already has), to a root in its own trust store.
Each issuer must match the next certificate's subject, and each certificate above the leaf must be a
CA within its path-length limit. Then it verifies every signature in the chain. Then the name: the
hostname must match a Subject Alternative Name entry, and a wildcard covers exactly one label. Then
dates on every certificate, so the client's clock matters, and the key usage: the leaf must allow
`serverAuth`. Finally the server proves it owns the key by signing the handshake (CertificateVerify).
Each check has a different error: "unable to get local issuer certificate" for the chain, "no
alternative certificate subject name" for the name, "certificate has expired" for dates. I have
reproduced all three in a lab with a private CA.

**Follow-up chain.**

1. *Does the client check the Common Name?* Browsers and Go never do; some OpenSSL-based clients fall
   back to it only when there is no DNS SAN. Never rely on it.
2. *Where does revocation fit?* After the chain; in practice it is soft-fail or list-based, so it is
   the weakest check.
3. *Why does the client's clock matter?* A clock far off makes valid certificates "not yet valid" or
   "expired".

**Weak answer and red flags.** "It checks the certificate is signed by a CA." No name check, no
chain, no dates.

**Chapter:** [A13](../01-foundations/13-tls-pki.md#what-the-client-checks).

</details>

---

### NET-17 After a certificate renewal, half your API clients fail with "unable to get local issuer certificate", but browsers are fine. What happened?

`SRE, Platform · senior · TLS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The missing-intermediate failure and why browsers hide it.

**Strong spoken answer.** The renewal deployed the leaf certificate without its intermediate, or the
new certificate comes from a different intermediate than the old chain file. Browsers often still
succeed: Chrome and Safari fetch the missing one using the issuer URL in the certificate, and Firefox
ships known public intermediates; curl, Java, Go and Python clients do not, so they cannot build a chain to a root. I would
confirm with `openssl s_client -connect host:443 -servername host -showcerts`: a single certificate
in the output, or an intermediate whose subject does not match the leaf's issuer. The fix is to serve
the full chain, leaf then intermediates, without the root. "Half the clients" fits too: clients that
already had the intermediate from an earlier connection or their own store succeed.

**Follow-up chain.**

1. *How do you stop it recurring?* A deployment check that verifies the served chain with a client
   that has only the roots, for example `openssl verify` or a curl from a minimal image.
2. *Could it be something else?* A private or new CA the clients do not trust gives the same message;
   compare the chain's root with the client's trust store.

**Weak answer and red flags.** "Tell clients to disable verification." That removes authentication.

**Chapter:** [A13](../01-foundations/13-tls-pki.md#what-the-client-checks).

</details>

---

### NET-18 How do you find out why mutual TLS between two services is failing?

`Platform, SRE · senior · mTLS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Practical mTLS debugging, including the TLS 1.3 timing quirk.

**Strong spoken answer.** I look at both sides, because the server decides and the client only sees
an alert. On the client, the error often appears on the first read rather than in the handshake: in
TLS 1.3 the client finishes its handshake before the server has judged its certificate, so curl
reports error 56 with `alert certificate required` or `alert unknown ca` instead of a handshake
failure. "Certificate required" means the client sent no certificate: wrong path, wrong key, or a
library that only sends one when asked for a matching CA. "Unknown CA" means the server could not
build a chain to a CA it trusts: commonly the client sent its leaf without the intermediate (fix on
the client, or add the intermediate to the server's client-CA bundle), or the two sides use different
roots. Then I check expiry and the key usage (`clientAuth`), and finally
authorisation: the server may accept the certificate but reject the identity in its SAN. Commands:
`openssl s_client -cert -key -CAfile` from the client host, and the server's handshake logs.

**Follow-up chain.**

1. *Why did adding the intermediate fix it?* The server trusted only the root; without the
   intermediate it had no path from the leaf to the root.
2. *How does a mesh hide this?* The sidecar handles certificates; failures show as proxy logs and
   connection resets, so read the proxy's TLS error counters.

**Weak answer and red flags.** "Turn off mTLS and see if it works." It may confirm the layer but
tells you nothing about which side is wrong.

**Chapter:** [A13](../01-foundations/13-tls-pki.md#mutual-tls).

</details>

---

### NET-19 Why does TLS 1.3 take one round trip and TLS 1.2 two, and how would you measure it?

`SRE, Network · senior · TLS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Understanding the handshake shape, and measuring honestly.

**Strong spoken answer.** In TLS 1.3 the client guesses the key-exchange group and sends its key
share in the ClientHello, so after one round trip both sides have the shared secret; the server sends
its certificate, signature and Finished in the same flight, and the client can send data with its
Finished. TLS 1.2 used one round trip to agree parameters and exchange the server's certificate and
key material, and a second for the client's key exchange and both Finished messages. If the server
does not support the guessed group, a HelloRetryRequest adds a round trip back. On top sits the TCP
handshake, so a new HTTPS connection over TLS 1.3 costs two round trips before the request. To
measure, I time from TCP connected to handshake complete in a client library, or read it from a packet
capture. On a 100 ms path I measured 0.105 s for 1.3 and 0.207 s for 1.2. With curl, remember
`time_appconnect` includes the TCP handshake, so subtract `time_connect`; and check any tool's timer
against a capture once: curl 7.87 still reported an extra round trip that the wire did not show.

**Follow-up chain.**

1. *How do you get to zero?* Resumption with 0-RTT early data, only for idempotent requests because it
   can be replayed; or avoid new connections with reuse.
2. *What about QUIC?* It combines the transport and TLS 1.3 handshakes, so one round trip in total.

**Weak answer and red flags.** "TLS 1.3 is faster because the ciphers are faster."

**Chapter:** [A13](../01-foundations/13-tls-pki.md#the-handshake-what-each-piece-proves).

</details>

---

### NET-20 What did HTTP/2 fix over HTTP/1.1, and what did it make worse?

`SRE, Platform, Network · fundamental · HTTP`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** A balanced view instead of "newer is better".

**Strong spoken answer.** HTTP/1.1 handles one request at a time per connection, so clients open
several connections, each with its own TCP and TLS handshake, and a slow response blocks the requests
behind it. HTTP/2 multiplexes many streams over one connection with binary framing, compresses headers
with HPACK so repeated headers cost a few bytes, and has flow control per stream. In a lab, thirty small
objects took 3.2 s serially over HTTP/1.1 and 0.8 to 0.9 s over one HTTP/2 connection. What got worse:
one TCP connection now carries everything, so a lost packet stalls every stream and shrinks the only
congestion window; with 2% loss one HTTP/2 connection took 6 to 23 s for 3 MB where six HTTP/1.1
connections took 1 to 3 s. And long-lived connections are balanced per connection by layer-4 load
balancers, which pins clients to one backend.

**Follow-up chain.**

1. *What did HTTP/3 change?* Independent streams over QUIC, one round trip less per new connection.
2. *Is server push worth using?* No: Chrome removed it in 2022; use 103 Early Hints.

**Weak answer and red flags.** "HTTP/2 is faster because it is binary."

**Chapter:** [A14](../01-foundations/14-http.md#http2-streams-frames-and-one-connection).

</details>

---

### NET-21 Your load balancer returns occasional 502s, more at night. The backends look healthy. What do you check?

`SRE, Platform · senior · HTTP, load balancing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The keep-alive race, and reading which hop produced the error.

**Strong spoken answer.** A 502 is generated by a proxy that could not get a valid response, so first I
find which proxy produced it and what its log says about the upstream: upstream status, bytes and time.
A 502 with no upstream response and almost no upstream time, to a healthy backend, at low traffic,
points at idle connections: the backend closes a kept-alive connection just as the balancer reuses it.
Low traffic makes it worse because connections sit idle long enough to hit the timeout. I compare the
balancer's idle timeout with the backend's keep-alive timeout; the backend's must be longer. I have
reproduced the client side: reusing a connection six seconds after nginx's five-second keep-alive
closed it failed with "remote end closed connection without response".

**Follow-up chain.**

1. *Which way round must the timeouts be?* The side that sends requests times out first.
2. *Would retries fix it?* They hide it for idempotent requests; a `POST` cannot be retried blindly.
3. *How do you prove it?* A capture on the backend: FIN from the backend, then a request from the
   balancer on the same connection, then a reset.

**Weak answer and red flags.** "Scale up the backends."

**Chapter:** [A14](../01-foundations/14-http.md#idle-connections-and-the-stale-connection-race).

</details>

---

### NET-22 Why does gRPC traffic not balance evenly behind a Kubernetes Service?

`Platform, SRE · senior · HTTP/2, Kubernetes`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Connection-level versus request-level balancing.

**Strong spoken answer.** gRPC uses HTTP/2, so a client opens one long-lived connection and sends all
its requests on it. A ClusterIP Service is implemented by kube-proxy rules that choose a backend when a
connection is created, not per request. So each client stays on one pod, the spread depends on how few
clients there are, and pods added by an autoscaler get nothing until clients reconnect. Fixes: a
layer-7 proxy or mesh that balances each request, client-side balancing over a headless Service (with
the `round_robin` policy; the default `pick_first` uses one address), or a maximum connection age on the
gRPC server (for example grpc-go `MaxConnectionAge`) so clients reconnect regularly: the server sends
`GOAWAY`, in-flight calls finish, and the client re-resolves DNS and finds new pods.

**Follow-up chain.**

1. *Why not open many connections per client?* It helps, but is still per-connection balancing.
2. *What is the cost of a short maximum age?* More handshakes; minutes, not seconds, is typical.

**Weak answer and red flags.** "Use a LoadBalancer Service instead." Still layer 4.

**Chapter:** [A14](../01-foundations/14-http.md#how-it-breaks-and-how-to-debug-it).

</details>

---

### NET-23 How does a browser find out it can use HTTP/3, and what happens if UDP is blocked?

`Network, SRE · senior · HTTP/3`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Discovery and graceful fallback, and what that means for monitoring.

**Strong spoken answer.** HTTP/3 runs over UDP, so the client cannot just try it on the TCP connection.
The server advertises it: an `Alt-Svc: h3=":443"; ma=…` header on an HTTP/1.1 or HTTP/2 response, which
the client remembers for `ma` seconds, or a DNS `HTTPS` record with `alpn=h3`, which works before the
first connection. In a lab the first request went over HTTP/2 and the second, after Alt-Svc, went
straight to HTTP/3. If UDP 443 is blocked, browsers fall back to TCP, so users see slower first
connections, not errors, and HTTP/3 quietly goes unused. So I monitor the share of HTTP/3 traffic and
run synthetic HTTP/3 checks, and make sure UDP 443 is open end to end and the layer-4 balancer routes
QUIC by connection ID.

**Follow-up chain.**

1. *Why does QUIC need connection-ID routing?* Connections survive client address changes; routing by
   address would send the migrated connection to another server.
2. *Why does the client's first QUIC packet carry padding?* Anti-amplification: the server may send at
   most three times what it received until the address is validated, and the first flight must be at
   least 1,200 bytes.

**Weak answer and red flags.** "Browsers only use HTTP/3 now" (no discovery, no fallback).

**Chapter:** [A14](../01-foundations/14-http.md#http3-and-quic).

</details>

---

### NET-24 How does a load balancer decide a backend is unhealthy, and what happens to requests in the meantime?

`SRE, Platform · fundamental · load balancing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** That health checking is a detection delay, not a guarantee.

**Strong spoken answer.** Two ways. Active checks: the balancer probes each backend every `inter`
seconds and marks it down after `fall` consecutive failures and up after `rise` successes, so a crash
is noticed after roughly `inter × fall` (longer for a hung server, whose checks wait for their
timeout). Passive checks: the balancer watches
real traffic and ejects a backend after errors, like nginx's `max_fails` or Envoy's outlier detection.
Until detection, the dead backend keeps receiving its share; requests to it fail unless the balancer
retries them elsewhere, which is only safe for idempotent requests. In a lab with checks every second
and `fall 2`, HAProxy marked a killed backend down after 1.1 to 1.7 s; in that window a third of the
requests went to it and, with the default retries to the same server, failed with 503 after 3 s. With
`option redispatch` the retries went elsewhere and none failed. nginx retried GETs on a healthy server
but returned 502 for POSTs it had already sent.

**Follow-up chain.**

1. *What should a health endpoint check?* The instance's own ability to serve, not shared
   dependencies, or one database blip takes out the whole fleet.
2. *Why `rise` greater than 1?* So a flapping server does not receive full traffic after one success.

**Weak answer and red flags.** "Health checks mean users never hit a dead server."

**Chapter:** [A15](../01-foundations/15-load-balancing.md#noticing-a-dead-backend-active-health-checks).

</details>

---

### NET-25 Why is round robin a poor default when one backend becomes slow?

`SRE, Platform · senior · load balancing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Linking algorithm choice to tail latency.

**Strong spoken answer.** Round robin gives every backend the same number of requests regardless of
how fast it answers, so a slow backend keeps receiving a full share and its latency becomes the
service's tail. Least connections (or least outstanding requests) uses in-flight requests as a free
signal: the slow backend accumulates them and stops being chosen. I measured it with one backend 300 ms
slow: round robin sent it 200 of 600 requests and p95 was 305 ms; least connections sent it 7 and p95
was 26 ms. With many balancer instances, two random choices avoids them all piling onto the same
server; in the three-server lab it sent the slow one 54 to 81 and did not improve the p95. On top, outlier detection ejects a backend whose
error rate or latency stands out.

**Follow-up chain.**

1. *When is round robin right?* Identical servers and uniform, cheap requests.
2. *What does kube-proxy do?* In iptables and nftables modes it picks a backend at random per
   connection, with no load signal; IPVS mode (deprecated) defaults to round robin.

**Weak answer and red flags.** "Add more replicas so the slow one matters less."

**Chapter:** [A15](../01-foundations/15-load-balancing.md#choosing-a-backend-algorithms-measured-with-one-slow-server).

</details>

---

### NET-26 What is consistent hashing, and when would you use it?

`SRE, Platform · senior · load balancing, caching`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Understanding why `hash mod N` fails when N changes.

**Strong spoken answer.** When requests for the same key should go to the same server (a cache node,
a shard, in-memory session state), you hash the key. With `hash mod N`, changing the number of servers
changes the answer for most keys; removing one of three servers in a lab moved 101 of the 201 keys that
lived on the surviving servers, which for a cache is a miss storm on the database. Consistent hashing
puts servers and keys on a ring, usually with many virtual points per server, and gives each key to the
next server on the ring, so removing a server moves only that server's keys: 0 of 207 in the same lab.
Rendezvous hashing gets the same minimal movement; Maglev trades a little extra movement for
near-perfect balance. It does not fix hot keys,
which bounded-load variants address, and it makes servers stateful, so use it when locality is the
point.

**Follow-up chain.**

1. *What do virtual nodes fix?* Uneven arcs on the ring, and spreading a removed server's keys over
   all remaining servers instead of one neighbour.
2. *Where is it built in?* nginx `hash $key consistent`, HAProxy `hash-type consistent`, Envoy ring
   hash and Maglev.

**Weak answer and red flags.** "It is a hash that always gives the same result."

**Chapter:** [A15](../01-foundations/15-load-balancing.md#hashing-keeping-a-key-on-the-same-server).

</details>

---

### NET-27 A user complains your rate limiter blocks them although they sent few requests, while an attacker gets through. What might be wrong?

`Security, Platform · senior · proxies`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Client identity behind proxies, and trusting headers.

**Strong spoken answer.** The limiter probably keys on the wrong address. If it uses the TCP peer, every
client behind the same proxy, load balancer or corporate NAT shares one bucket, so innocent users are
blocked together. If it uses the leftmost `X-Forwarded-For` value, an attacker sets that header to a new
random address on every request and is never limited, because proxies append to the header rather
than replace it. The fix is to take the client address from the entry appended by the outermost proxy
you control, counting from the right, or to receive it through the PROXY protocol from known balancer
addresses only, and to key limits on authenticated identity where possible.

**Follow-up chain.**

1. *How do you test it?* Send a request with a forged `X-Forwarded-For` and check what the application
   logs.
2. *What about IPv6 and NAT?* Limit per /64 for IPv6, and expect many users per IPv4 address behind
   carrier NAT.

**Weak answer and red flags.** "Use the first IP in X-Forwarded-For."

**Chapter:** [A15](../01-foundations/15-load-balancing.md#who-is-the-client-x-forwarded-for-and-the-proxy-protocol).

</details>

---

### NET-28 Small requests through a VPN work, large transfers hang with no error. Explain and fix.

`Network, SRE · senior · VPN, MTU`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Path MTU discovery and why blocking ICMP breaks it.

**Strong spoken answer.** The tunnel's headers shrink the space for the inner packet: WireGuard takes
60 to 80 bytes, so its MTU is 1420. TCP endpoints that think the path is 1500 send full-size segments
with "don't fragment" set; a router that cannot fit them drops them and should send back ICMP
"fragmentation needed". If a firewall drops that ICMP, the sender never learns, retransmits the same
segments and the connection hangs after the small packets. I reproduced the mechanism on a routed path with a 1,400-byte link (a tunnel
creates the same situation): a 1 MB download completed in milliseconds with ICMP allowed, returned the
headers and then 0 bytes for 5 s with ICMP dropped at the sender, and completed again once the router
clamped the TCP MSS to 1360. Fix: allow ICMP type 3
code 4 and ICMPv6 packet-too-big, set tunnel MTUs explicitly, clamp MSS at tunnel endpoints.

**Follow-up chain.**

1. *How do you find the path MTU?* `ping -M do -s` with decreasing sizes, or `tracepath`.
2. *Does MSS clamping fix QUIC?* No, it is a TCP option; UDP protocols need correct MTUs or their own
   probing.

**Weak answer and red flags.** "Increase the timeout."

**Chapter:** [A16](../01-foundations/16-vpn-firewalls.md#when-icmp-is-blocked-the-pmtud-black-hole).

</details>

---

### NET-29 What does WireGuard's AllowedIPs do?

`Network, Platform · senior · VPN`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Understanding cryptokey routing rather than copying configs.

**Strong spoken answer.** It does two jobs. Outbound, it is the routing table inside WireGuard: a
packet whose destination is in a peer's allowed IPs is encrypted for that peer. Inbound, it is an
access list: after decrypting a packet from a peer, WireGuard drops it unless its source address is in
that peer's allowed IPs. So a peer cannot pretend to be a network it was not given. In a lab, allowing
only the remote gateway's tunnel address made traffic from the hosts behind it disappear after
decryption, with the tunnel and handshake perfectly healthy. A range missing on one side is the most
common WireGuard fault, and it breaks both directions: inbound packets are dropped after decryption,
and outbound packets to that range have no peer.

**Follow-up chain.**

1. *Why can two peers not share an allowed range?* Outbound routing needs one owner per address.
2. *What about 0.0.0.0/0?* Sends everything to that peer: full-tunnel mode for a client.

**Weak answer and red flags.** "It is the list of IPs allowed to connect."

**Chapter:** [A16](../01-foundations/16-vpn-firewalls.md#allowedips-is-a-routing-table-and-an-access-list).

</details>

---

### NET-30 You removed a firewall rule but the connection it allowed is still working. Why?

`SRE, Security · senior · firewalls`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Connection tracking and rule ordering.

**Strong spoken answer.** Stateful rule sets accept packets of established connections first, so only
the first packet of a connection is checked against the specific allow rules. Removing an allow rule
stops new connections but not ones already in the conntrack table, which keep matching the established
rule. In a lab, a connection kept answering 16 of 16 messages after its allow rule was deleted, while a
new connection timed out. To cut existing flows, delete their conntrack entries (`conntrack -D` with the
address or port) or put a drop before the established rule.

**Follow-up chain.**

1. *When would you still want this behaviour?* Rule reloads during normal operations should not break
   users' sessions.
2. *How long would the old flow live otherwise?* Until it closes or its conntrack entry times out (five
   days by default for an idle established TCP connection on Linux).

**Weak answer and red flags.** "The firewall did not reload."

**Chapter:** [A16](../01-foundations/16-vpn-firewalls.md#changing-rules-does-not-cut-existing-connections).

</details>

---

### NET-31 Security groups or network ACLs: what is the difference, and what goes wrong?

`Cloud, SRE · fundamental · firewalls, AWS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Stateful versus stateless filtering in the cloud.

**Strong spoken answer.** Security groups attach to network interfaces, are stateful (allowing a request
allows its reply), and only contain allow rules. Network ACLs attach to subnets, are stateless, ordered,
and can deny. Because NACLs are stateless, allowing inbound 443 is not enough: the replies leave from
443 to the client's ephemeral port, so outbound rules must allow ports 1024 to 65535 to the clients, and
the reverse for connections the instances start. Forgetting that gives a half-working network where
requests arrive and replies vanish. I use security groups for almost everything and NACLs only for
coarse subnet-level denies.

**Follow-up chain.**

1. *Can a security group reference another?* Yes, allowing traffic from members of that group, which
   avoids hard-coding addresses.
2. *Kubernetes equivalent?* NetworkPolicy, enforced by the CNI; default allow until a policy selects a
   pod.

**Weak answer and red flags.** "NACLs are just another layer of security groups."

**Chapter:** [A16](../01-foundations/16-vpn-firewalls.md#firewalls-in-the-cloud-and-in-kubernetes).

</details>

---

### NET-32 How do you read a TCP connection in tcpdump output?

`SRE, Network · fundamental · packet capture`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Fluency with the most common debugging artefact.

**Strong spoken answer.** Each line is one packet: time, source address and port, destination, flags,
sequence and acknowledgement numbers, window and length. The flags tell the story: `[S]` the client's
SYN, `[S.]` the server's SYN-ACK, `[.]` the ACK, then data packets with `[P.]`, and the close with
`[F.]` from each side, or `[R.]` for a reset. Who sends the first FIN is who ends up in TIME_WAIT. A SYN
followed directly by `[R.]` is "connection refused" (or a firewall rejecting with a reset); a SYN repeated with no answer is a filter or a dead
host; a reset in the middle shows who gave up. Time between packets, at that capture point, tells you
where time is spent; in a lab the handshake gap was 40 ms at the client and 39 microseconds at the
server.

**Follow-up chain.**

1. *What does `win 63` mean?* The advertised window after scaling, here 63 × 1024 bytes.
2. *Why do sequence numbers start at 1?* tcpdump shows them relative to the initial sequence number.

**Weak answer and red flags.** "I open it in Wireshark and look for red lines."

**Chapter:** [A17](../01-foundations/17-packet-capture.md#reading-a-tcp-conversation).

</details>

---

### NET-33 Where would you capture to decide whether slowness is the network or the application?

`SRE, Platform · senior · packet capture`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Understanding that timings belong to a capture point.

**Strong spoken answer.** At both ends at once, with clocks in sync and filtered to the same
connections. On the client, request-to-response time is network plus server; on the server it is only
the server. The handshake shows the network round trip from the client side and almost nothing from the
server side: 40 ms against 39 microseconds in a lab. If the server's own gap is large, it is the
application; if it is small and the client's is large, look at the path, with retransmissions,
duplicate ACKs and window sizes in the client capture. Beware of capturing on a host that adds its own
queueing: delay added there is invisible in its own capture.

**Follow-up chain.**

1. *And without client access?* The proxy or load balancer logs split request time from upstream time.
2. *Does TLS stop this analysis?* No, record timings are visible without decrypting.

**Weak answer and red flags.** "Run tcpdump on the server and look."

**Chapter:** [A17](../01-foundations/17-packet-capture.md#timing-and-why-the-capture-point-matters).

</details>

---

### NET-34 How do you see the contents of HTTPS traffic you are debugging?

`SRE, Security · senior · TLS, packet capture`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** How TLS decryption works and its limits.

**Strong spoken answer.** For clients I control, set `SSLKEYLOGFILE` so the client writes the
per-session secrets to a file (Firefox, curl, Chrome and Python support it; Go needs `KeyLogWriter`), capture as usual, and give Wireshark or tshark the file
(`tls.keylog_file`). In a lab, curl wrote five secrets for one TLS 1.3 connection and tshark decrypted
the HTTP/2 request and response headers. The server's private key does not work for TLS 1.3 or any
ECDHE session, because it only signs; traffic keys come from the ephemeral exchange. Alternatives: log
at the application, or put a debugging proxy (mitmproxy) in front with a trusted test CA. The key log
is as sensitive as a password: anyone with it and the capture can read the traffic.

**Follow-up chain.**

1. *What is visible without keys?* The ClientHello: SNI and ALPN; then only sizes and timings.
2. *Server side?* Some servers can write key logs too (for example through OpenSSL's key log callback),
   but enabling it in production is a security decision.

**Weak answer and red flags.** "Import the server's private key into Wireshark."

**Chapter:** [A17](../01-foundations/17-packet-capture.md#decrypting-your-own-tls-sslkeylogfile).

</details>

---

### NET-35 Why might a capture show packets bigger than the MTU, or miss retransmissions?

`Network, SRE · staff · packet capture`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing that a host capture is not a wire capture.

**Strong spoken answer.** On a host, the capture point sits inside the network stack. A sender hands
large segments to the device to split (TSO/GSO), and on virtual links they travel whole; a receiver's
GRO merges incoming segments before the capture. In a lab, 1 MB arrived as 113 packets of up to 34,752
bytes with the server's offloads on, and 727 packets of 1,448 bytes with them off. And a receiver's
capture only infers retransmissions: the server's kernel counted 32 retransmitted segments while the
client's capture labelled 17 as retransmissions and 3 as out-of-order. So I count retransmissions at the
sender, disable offloads only when I need real frames, and capture on a switch or router to see the
wire.

**Follow-up chain.**

1. *How do you disable offloads?* `ethtool -K eth0 gro off gso off tso off`, knowing it changes
   performance.
2. *What does "previous segment not captured" mean?* A gap the capture never saw: real loss upstream or
   a capture that started late.

**Weak answer and red flags.** "The capture is corrupted."

**Chapter:** [A17](../01-foundations/17-packet-capture.md#captures-do-not-show-the-packets-on-the-wire).

</details>

---

### NET-36 What is Little's law, and how do you use it in capacity planning?

`SRE, Platform · fundamental · capacity`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Turning a rate and a latency into resource needs.

**Strong spoken answer.** The average number of requests inside a system equals the arrival rate
times the average time each spends inside: L = λW. It holds for any stable system, whatever the
distributions; in a simulation, λ × W came to 4.06 and the directly counted average to 4.07. I use it to
size anything that holds a request: threads, connections, pool slots, queue lengths. 2,000 requests per
second at 50 ms is 100 in flight. Its sharpest consequence is during incidents: if a dependency slows
from 50 to 500 ms at the same traffic, ten times as many requests are in flight, which is why a slow
database shows up as an exhausted thread pool in the web tier.

**Follow-up chain.**

1. *Average or peak?* Size for peak rate and a high-percentile latency, with margin.
2. *How does it apply to a queue?* 1,000 messages drained at 100 per second wait 10 s.

**Weak answer and red flags.** "It says queues are bad."

**Chapter:** [A18](../01-foundations/18-numbers.md#littles-law).

</details>

---

### NET-37 Why should a service not run at 90% utilisation?

`SRE, Platform · senior · capacity, queueing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The non-linear queueing curve.

**Strong spoken answer.** Waiting time grows like 1 / (1 − utilisation): for a simple queue, mean
latency is twice the service time at 50% load, ten times at 90% and twenty times at 95%, and the tail
grows with it. In a simulation with 10 ms of work per request, p99 went from 150 ms at 70% to 500 ms at
90% and 950 ms at 95%; on a real single-worker server, going from 49% to 87% busy multiplied p50 by 2.7
and p99 by 2, matching a simulation fed the same arrivals. Near the knee, a small traffic increase or one failed replica produces a large latency
increase. So I plan for 50 to 70% at peak for latency-sensitive services; larger pools can run hotter,
because a request waits only when every worker is busy.

**Follow-up chain.**

1. *Does it apply to batch jobs?* Less: queueing is acceptable when nobody waits interactively.
2. *Why does pool size matter?* At 90% load, 8 pooled servers had a p99 of 73 ms against 486 ms for one:
   a waiting request waits only for the first of eight to free up.

**Weak answer and red flags.** "Because CPU at 100% crashes the server."

**Chapter:** [A18](../01-foundations/18-numbers.md#utilisation-and-latency).

</details>

---

### NET-38 What is coordinated omission?

`SRE, Performance · senior · load testing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you can trust a load test's percentiles.

**Strong spoken answer.** A closed-loop load generator sends the next request only after the previous
one returns. When the server stalls, the generator stops sending, so the stall is recorded once instead
of for every request real users would have sent during it, and the percentiles look healthy. In a
simulation with a one-second stall in a 10-second test, the closed-loop tool reported p99 of 2 ms and an
open-loop schedule, measuring from each request's intended send time, reported 930 ms. The fix is an
open-model, constant-arrival-rate tool (k6 arrival-rate executors, Vegeta, Gatling open injection) that
keeps up (watch k6's `dropped_iterations`), or wrk2, which also measures from the intended send time;
and suspicion of any test whose throughput dropped while latency stayed flat.

**Follow-up chain.**

1. *Do more connections fix a closed-loop tool?* They reduce the effect but do not remove it.
2. *Where else does it appear?* Monitoring that measures from when work started rather than when the
   request arrived.

**Weak answer and red flags.** "When two load generators send at the same time."

**Chapter:** [A18](../01-foundations/18-numbers.md#coordinated-omission-load-tests-that-hide-stalls).

</details>

---

### NET-39 A request fans out to 100 backends. Each is slow 1% of the time. What does the user see?

`SRE, Platform · staff · tail latency`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Tail at scale and the responses to it.

**Strong spoken answer.** If the request waits for all of them, it is slow whenever any one is slow:
1 − 0.99^100, about 63% of requests; a simulation gave 62.9%. The backends' p99 becomes the user's
median. Responses: reduce fan-out; set per-call deadlines and return partial results; hedge idempotent
requests (send a second copy to another replica after about the p95, costing a few percent of extra
load);
propagate deadlines so backends stop work nobody waits for; and remove sources of variance such as GC
pauses, noisy neighbours and hot partitions. Then measure the user-facing latency, not each service's.

**Follow-up chain.**

1. *When is hedging harmful?* Under overload; disable it when the system is busy.
2. *Sequential calls?* Latencies add, and the tail adds too.

**Weak answer and red flags.** "Each backend's p99 is fine, so the page is fine."

**Chapter:** [A18](../01-foundations/18-numbers.md#tail-latency-at-scale-fan-out).

</details>

### NET-40 We added backends, and even set the old Region's traffic dial to zero, but traffic did not move. Why?

`SRE, Network · senior · load balancing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Decisions that apply only to new connections.

**Strong spoken answer.** Clients hold long-lived connections, and a connection-level balancer or dial decides only
when a connection opens. In a lab with eight keep-alive clients behind HAProxy in TCP mode, two backends added after
10 seconds got 0% of the traffic for the next 20 seconds. AWS documents the same for Global Accelerator: a traffic
dial change applies only to new connections, and existing ones are not terminated. Fixes: balance per request at L7
(the same lab moved half the traffic to the new backends at once), or bound connection lifetime. A 5-second maximum
age moved half within five seconds; Envoy's `max_connection_duration` does it from the proxy. Add jitter so clients do
not all reconnect together.

**Follow-up chain.**

1. *gRPC?* HTTP/2 multiplexes on few connections, so it is the worst case; use L7 or client-side balancing.
2. *How do you know it is happening?* Per-backend request counts and connection ages.

**Weak answer and red flags.** "The load balancer is broken." "Restart the clients."

**Chapter:** [K8](../11-system-design/08-global-load-balancing.md#deep-dive-1-connections-outlive-decisions-measured).

</details>
