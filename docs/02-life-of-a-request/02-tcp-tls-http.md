# B2 TCP, TLS and HTTP

**Reading time:** 22 minutes · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B1 Client and DNS](01-client-and-dns.md)

## Why this exists

The browser has an address. IP will carry packets to it, but IP promises nothing: packets may be lost,
duplicated, reordered or read by anyone on the path. Three layers are stacked on top to fix that.
TCP makes a reliable, ordered byte stream. TLS makes that stream private and proves who is at the
other end. HTTP gives the bytes meaning. Each layer adds round trips and state, and each has a
characteristic way of failing that you can recognise from timing alone.

## TCP

### The handshake and what it negotiates

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: SYN seq=x (MSS, window scale, SACK permitted, timestamps)
    Note right of S: Entry in SYN queue
    S->>C: SYN-ACK seq=y ack=x+1 (its own options)
    C->>S: ACK ack=y+1
    Note right of S: Moved to accept queue, waits for accept()
```

Why three packets: each side must learn the other's initial sequence number and confirm it was
received. Two packets would leave the server unsure that its own sequence number arrived. The
sequence numbers start at random values so that an off-path attacker cannot forge segments.

The SYN packets also carry options that are fixed for the life of the connection:

- **MSS (maximum segment size):** the largest payload each side will accept in one segment. On
  Ethernet it is 1460 bytes: the 1500-byte MTU minus 20 bytes of IPv4 header and 20 of TCP header.
- **Window scale:** a multiplier that lets the receive window exceed 64 KB.
- **SACK permitted:** allows the receiver to report exactly which ranges arrived, so only the gaps
  are resent.

### What happens on the server: two queues

A listening socket has two kernel queues, and both can overflow.

| Queue | Holds | Size | When full |
|---|---|---|---|
| **SYN queue** | Half-open connections: SYN received, SYN-ACK sent, final ACK not yet seen | Related to `net.ipv4.tcp_max_syn_backlog` | With `net.ipv4.tcp_syncookies=1` (the default) the kernel stops storing state and encodes it in the SYN-ACK's sequence number instead. This is the defence against SYN floods. |
| **Accept queue** | Fully established connections that the application has not yet picked up with `accept()` | The smaller of the `listen()` backlog argument and `net.core.somaxconn` (default 4096 since Linux 5.4, 128 before) | New SYNs are dropped; a final ACK arriving while it is full is dropped too (or the connection reset, with `net.ipv4.tcp_abort_on_overflow=1`) |

The accept-queue case deserves a second "why". The application is slow to call `accept()`, usually
because its event loop is blocked or all workers are busy. The queue fills, and the kernel starts
dropping. A client whose SYN is dropped retries after a second; a client whose final ACK is dropped
believes it is connected and sends its request while the server keeps retransmitting its SYN-ACK.
Either way the client sees no error, just a request that is slower by whole seconds; if the queue stays
full, connects time out. In the A11 lab, a server with a backlog of 2 that never called `accept()`
admitted 3 connections and left 5 clients timing out, with `TcpExtListenOverflows` counting every
dropped attempt ([A11](../01-foundations/11-tcp.md#the-server-side-two-queues)).

```bash
ss -ltn                       # for LISTEN sockets: Recv-Q = current accept queue, Send-Q = its limit
nstat -az TcpExtListenOverflows TcpExtListenDrops   # counters that rise when the accept queue overflows
```

### Timing signatures worth memorising

| You observe | It means |
|---|---|
| Connect takes about 1 s, 2 s or 3 s longer than normal | One, two or three SYNs (or SYN-ACKs) were lost. The first retry is always after 1 s. Current Linux clients retry SYNs at 1-second intervals five times before doubling (measured in [A11](../01-foundations/11-tcp.md#retransmission-and-timers)); older kernels and other systems double straight away (1, 2, 4 s), giving +1, +3, +7 s. |
| Occasional extra 200 ms on a fast LAN | A lost segment at the tail of a response was recovered by a tail-loss probe or the retransmission timeout; on a fast LAN both are about 200 ms on Linux. |
| Immediate "connection refused" | A RST came back: nothing is listening on that port, or a firewall rejected it. |
| Connect hangs for the full timeout | Packets are being dropped silently: a firewall, security group or routing problem. |
| "Connection reset by peer" mid-request | The other end, or a middlebox, sent RST: process crashed, idle timeout fired, or state was lost. |

"Refused is a reset, hung is a drop" is one of the most useful distinctions in network debugging,
because it tells you whether the packet reached a machine that could reply.

### Flow control and congestion control

Two separate limits cap how much unacknowledged data a sender may have in flight. The sender uses the
smaller of the two.

- **Receive window (rwnd):** advertised by the receiver; how much buffer it has left. It protects the
  receiving application. If the application stops reading, the window falls to zero and the sender
  stalls. In a capture this shows as "zero window".
- **Congestion window (cwnd):** computed by the sender; its estimate of what the network can carry.
  It protects the network.

A new connection knows nothing about the path, so it starts cautiously. Linux starts cwnd at 10
segments (about 14.6 KB) and doubles it every round trip while no loss is seen. This is **slow start**.
The consequence for latency is direct:

| Round trip | Segments sent | Cumulative bytes |
|---|---|---|
| 1 | 10 | 14.6 KB |
| 2 | 20 | 43.8 KB |
| 3 | 40 | 102 KB |
| 4 | 80 | 219 KB |

A 100 KB response on a fresh connection needs three round trips of data, on top of the handshakes.
The same response on a warm connection needs one. This is why connection reuse matters more than
almost any other optimisation, and why the first requests after a deploy are slower.

After loss, the algorithm decides how to back off. **CUBIC**, the Linux default, treats loss as the
congestion signal and cuts the window. **BBR** builds a model of the path's bandwidth and round-trip
time instead and does not react to isolated loss, which helps on lossy long-haul links.

One setting that surprises people: `net.ipv4.tcp_slow_start_after_idle` defaults to 1, so a
connection that sits idle for longer than one retransmission timeout has its window halved for each
such period, down to the initial window. A keep-alive connection that is used once every few seconds
therefore never stays warm. The window measurements behind this are in
[A11](../01-foundations/11-tcp.md#congestion-control-the-congestion-window).

### Closing, and TIME_WAIT

Each direction closes separately: FIN, ACK, FIN, ACK. The side that closes first then holds the
connection in **TIME_WAIT** for 60 seconds on Linux. Two reasons:

1. If its final ACK is lost, the peer will resend its FIN, and something must be there to answer.
2. A delayed packet from the old connection must not be mistaken for part of a new connection that
   reuses the same four values (source IP, source port, destination IP, destination port).

TIME_WAIT entries cost little memory. The real cost is that the source port cannot be reused for a
connection to the same destination IP and port during that minute. A client that opens and closes
thousands of short connections per second to one destination runs out of ports. That is covered in
[B6](06-failures-and-timing.md#7-source-port-exhaustion).

### Keepalives

TCP keepalive probes exist, but the Linux defaults are 7200 seconds idle, then 9 probes 75 seconds
apart: over two hours to notice a dead peer. They are useless for failure detection unless tuned per
socket. Their practical use is the opposite: sending something periodically so that a middlebox with
an idle timeout does not forget the connection. Applications that need fast detection use their own
heartbeats (HTTP/2 PING, gRPC keepalive).

## TLS

### What it has to achieve

Three properties: the server is who the name says (authentication), nobody on the path can read the
bytes (confidentiality), and nobody can change them undetected (integrity).

### TLS 1.3 handshake

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    C->>S: ClientHello: versions, ciphers, key share, SNI, ALPN
    S->>C: ServerHello: chosen cipher, key share
    Note over C,S: Both derive handshake keys. Everything below is encrypted.
    S->>C: EncryptedExtensions (ALPN result), Certificate, CertificateVerify, Finished
    C->>S: Finished
    C->>S: HTTP request
```

One round trip, because the client guesses which key-exchange group the server will accept and sends
its half (the key share) in the first message. Each part does a specific job:

| Message | What it proves or provides |
|---|---|
| Key shares (ECDHE, usually X25519) | A fresh shared secret for this connection only. Because the secret is not derived from the certificate's key, recording traffic today and stealing the key later does not decrypt it. This is **forward secrecy**. |
| Certificate | A claim: "this public key belongs to `shop.example.com`", signed by a certificate authority. |
| CertificateVerify | A signature over the handshake so far, made with the certificate's private key. This is the proof that the server actually holds the key. Without it, anyone could replay a copied certificate. |
| Finished | A keyed hash of the whole handshake. It proves nothing was altered in transit, including the list of ciphers the client offered, which stops downgrade attacks. |

**TLS 1.2** needs two round trips: the server's choice of parameters must arrive before the client
can send its key material. It also allowed key exchange without forward secrecy and exposed the
certificate in clear text. TLS 1.3 removed both. The current specification is RFC 9846, which
obsoleted RFC 8446 in 2026. It is still protocol version 1.3; if an interviewer cites RFC 8446 they
mean the same handshake.

A real handshake summary (ran on 2026-11-17):

```console
$ openssl s_client -connect kubernetes.io:443 -servername kubernetes.io -alpn h2,http/1.1 -brief </dev/null
CONNECTION ESTABLISHED
Protocol version: TLSv1.3
Ciphersuite: TLS_AES_128_GCM_SHA256
Peer certificate: CN=kubernetes.io
Hash used: SHA256
Signature type: ecdsa_secp256r1_sha256
Verification: OK
Peer Temp Key: X25519, 253 bits
```

"Peer Temp Key: X25519" is the ephemeral key exchange. "Signature type" is the CertificateVerify
signature. "Verification: OK" means the chain validated against the local trust store.

### SNI and ALPN

Both are fields in the ClientHello and both exist to avoid a round trip.

- **SNI (Server Name Indication)** carries the hostname. One IP address commonly serves thousands of
  sites, and the server must choose a certificate before anything is encrypted. SNI is sent in clear
  text, which is why a layer-4 load balancer can route by hostname without decrypting (TLS
  passthrough), and also why it leaks which site you visit. Encrypted Client Hello (RFC 9849) hides
  it using a key published in the DNS HTTPS record.
- **ALPN (Application-Layer Protocol Negotiation)** lists the protocols the client speaks, such as
  `h2` and `http/1.1`. The server picks one. Without it, HTTP/2 would need an upgrade round trip.

A client that sends no SNI gets whatever default certificate the server has. That is the usual reason
for "certificate name mismatch" from old clients, health checkers and `openssl s_client` without
`-servername`.

### How the client decides to trust the certificate

1. **Chain.** The server sends its certificate and the intermediates. The client builds a path to a
   root it already trusts. A server that forgets to send an intermediate works in browsers that have
   it cached and fails in `curl`, Java and Go. This is among the most common TLS misconfigurations.
2. **Name.** The hostname must match a Subject Alternative Name entry. The Common Name is ignored by
   modern clients.
3. **Validity period.** This is why clock skew breaks TLS. Maximum lifetimes for public certificates
   are shrinking by rule: 200 days since March 2026, 100 days from March 2027, 47 days from March
   2029. Manual renewal is no longer workable.
4. **Revocation.** Online checking (OCSP) was slow, leaked browsing history to the CA and failed
   open, so it is being retired; Let's Encrypt switched its OCSP responders off in 2025. Browsers now
   ship compressed revocation lists instead (CRLSets in Chrome, CRLite in Firefox). OCSP stapling,
   where the server attaches a signed "still valid" statement, is a legacy topic you should be able
   to explain but will rarely configure.
5. **Certificate Transparency.** Browsers require proof that the certificate was published in public
   logs, so mis-issued certificates can be detected.

### Resumption and 0-RTT

After a full handshake the server gives the client a session ticket. On the next connection the
client presents it and both sides skip the certificate exchange. TLS 1.3 also allows **0-RTT**: the
client sends the HTTP request in its very first flight, encrypted with a key derived from the ticket.

The cost: the server has not yet contributed anything fresh to that key, so an attacker who captures
the first flight can send it again and the server will accept it again. 0-RTT data is **replayable**
and not forward secret. The rule is to accept it only for requests that are safe to repeat. Edges
that support it typically restrict it to `GET` requests, add an `Early-Data: 1` header so the origin
can refuse with `425 Too Early`, or leave it off.

### mTLS

In mutual TLS the server also asks for a certificate and the client proves possession of its key the
same way. It authenticates workloads to each other without shared secrets. Service meshes automate
it; see [B5](05-pod-network-and-container.md#service-mesh-on-the-path).

## HTTP on the wire

| | HTTP/1.1 | HTTP/2 (RFC 9113) | HTTP/3 (RFC 9114) |
|---|---|---|---|
| Transport | TCP | TCP | QUIC over UDP |
| Framing | Text | Binary frames | Binary frames |
| Concurrency | One request at a time per connection; browsers open about six connections per host | Many streams multiplexed on one connection | Many streams on one connection |
| Header compression | None | HPACK | QPACK |
| Head-of-line blocking | At the request: a slow response blocks the connection | At TCP: one lost packet stalls every stream until it is resent | Per stream only: loss on one stream does not stall the others |
| Handshake round trips | TCP 1 + TLS 1 | TCP 1 + TLS 1 | 1 (transport and TLS combined) |
| Graceful shutdown signal | `Connection: close` | `GOAWAY` frame | `GOAWAY` frame |

**Why HTTP/2 did not finish the job.** HTTP/2 fixed request-level head-of-line blocking by
multiplexing. But all streams share one TCP byte stream, and TCP delivers bytes strictly in order.
If one packet is lost, the kernel holds back everything after it, for every stream, until the
retransmission arrives. On a lossy mobile link one HTTP/2 connection can perform worse than six
HTTP/1.1 connections.

**Why QUIC moved to UDP and user space.** The fix needed a transport that understands streams, so
that loss on one does not block the others. Changing TCP was impractical: it lives in operating
system kernels and in middleboxes that drop anything unfamiliar. QUIC is a new transport built on UDP
(which middleboxes already pass), implemented in user space so that it ships with the browser and
server rather than with the OS, and encrypted almost entirely so that middleboxes cannot depend on
its internals. It folds the TLS 1.3 handshake into its own, and identifies connections by a
connection ID rather than by addresses, so a connection survives a switch from Wi-Fi to mobile data.

**What that costs operators.** UDP 443 must be open end to end. Layer-4 load balancers must route by
connection ID. Packet captures show almost nothing. CPU cost per byte is higher than kernel TCP.
Clients discover HTTP/3 through the `Alt-Svc` response header or the DNS HTTPS record and fall back
to HTTP/2 if UDP is blocked, so a broken HTTP/3 path usually shows up as slower connections, not errors.

**The consequence interviewers ask about: long-lived connections and load balancing.** With HTTP/2
or gRPC, a client holds one connection for hours and sends every request down it. A layer-4 load
balancer balances connections, not requests, so all of that client's traffic lands on one backend.
New backends added by an autoscaler receive nothing until clients reconnect. The fixes are
request-level (layer-7) balancing, client-side balancing, or a maximum connection age on the server
so that clients reconnect periodically.

## Hands-on

```bash
# Where does the time go? Timers are cumulative.
curl -s -o /dev/null -w 'dns=%{time_namelookup} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} total=%{time_total} http=%{http_version}\n' https://shop.example.com/

# TLS: negotiated version, cipher, chain, ALPN. Always pass -servername.
openssl s_client -connect shop.example.com:443 -servername shop.example.com -alpn h2,http/1.1 </dev/null
openssl s_client -connect shop.example.com:443 -servername shop.example.com -showcerts </dev/null \
  | openssl x509 -noout -subject -issuer -dates -ext subjectAltName

# Force a protocol version to compare behaviour
curl -sI --http1.1 https://shop.example.com/ ; curl -sI --http2 https://shop.example.com/ ; curl -sI --http3 https://shop.example.com/

# Per-connection TCP state on a host: cwnd, rtt, retransmits
ss -ti dst 203.0.113.10

# Only handshakes and resets
tcpdump -ni any 'host 203.0.113.10 and tcp[tcpflags] & (tcp-syn|tcp-fin|tcp-rst) != 0'
```

## How it breaks and how to debug it

| Symptom | Hypotheses, most likely first | Check |
|---|---|---|
| Connect time is high, TLS and TTFB normal | Lost SYNs (drops, overloaded accept path), distant server | `curl -w` breakdown; `nstat` on the server; capture SYN retransmits |
| Latency in whole-second steps, or connect timeouts, under load | Accept queue overflow | `nstat -az TcpExtListenOverflows`; `ss -ltn`; fix the slow accept loop before raising backlog |
| TLS error only from some clients | Missing intermediate; no SNI; client too old for the server's TLS versions | `openssl s_client -showcerts`; test without `-servername` |
| Certificate error on all clients, suddenly | Expired certificate; clock skew on the client | `openssl x509 -noout -dates`; check NTP |
| High TTFB, fast connect and TLS | The server or something behind it is slow | Move one hop inward and measure again |
| Throughput low on large responses | Small cwnd after loss; receiver window closing | `ss -ti` for `cwnd`, `retrans`; capture for zero-window |
| All of one client's requests hit one backend | HTTP/2 or gRPC through an L4 balancer | Per-backend request counts; fix with L7 balancing or max connection age |

## Trade-offs

- **Terminate TLS at the edge, or carry it to the pod?** Terminating early is simpler, cheaper and lets
  the edge route and cache. Carrying TLS to the pod (re-encrypting at each hop, or mTLS in a mesh)
  protects traffic inside your network and is often a compliance requirement. Default: terminate at
  the edge and at the cluster gateway, re-encrypt between them, and add in-cluster mTLS when you
  have a stated threat or requirement rather than by habit.
- **HTTP/3 or not?** At a public edge serving browsers and mobile clients, yes: it measurably helps
  on lossy networks and CDNs provide it for free. Between services in a data centre, loss is rare
  and kernel TCP is cheaper, so HTTP/2 remains the default.
- **0-RTT?** Leave it off unless you have measured the benefit and can guarantee only idempotent
  requests use it.

## Common misconceptions

- **"TLS encrypts with the certificate's key."** The certificate's key only signs the handshake.
  Traffic keys come from the ephemeral key exchange.
- **"HTTP/2 removed head-of-line blocking."** It moved it from HTTP down to TCP.
- **"The backlog argument to `listen()` is the SYN queue size."** On Linux it limits the accept queue.
- **"TIME_WAIT sockets are a leak."** They are correct behaviour on the side that closed first.
  They only matter when they exhaust ports.
- **"TCP keepalive detects dead peers quickly."** With defaults it takes over two hours.
- **"A reset and a timeout are the same kind of failure."** A reset means something answered.

## Sources

- RFC 9293, Transmission Control Protocol. <https://www.rfc-editor.org/rfc/rfc9293>
- RFC 6928, Increasing TCP's Initial Window. <https://datatracker.ietf.org/doc/html/rfc6928>
- Linux kernel IP sysctl documentation. <https://docs.kernel.org/networking/ip-sysctl.html>
- Linux `include/net/tcp.h` (`TCP_TIMEWAIT_LEN`, `TCP_INIT_CWND`). <https://github.com/torvalds/linux/blob/master/include/net/tcp.h>
- RFC 9846, The Transport Layer Security (TLS) Protocol Version 1.3. <https://www.rfc-editor.org/rfc/rfc9846.html>
- RFC 9849, TLS Encrypted Client Hello. <https://datatracker.ietf.org/doc/draft-ietf-tls-esni/>
- RFC 8470, Using Early Data in HTTP. <https://www.rfc-editor.org/rfc/rfc8470>
- RFC 9113, HTTP/2. <https://datatracker.ietf.org/doc/html/rfc9113>
- RFC 9114, HTTP/3. <https://datatracker.ietf.org/doc/html/rfc9114>
- RFC 9000, QUIC. <https://datatracker.ietf.org/doc/html/rfc9000>
- CA/Browser Forum ballot SC-081v3 on certificate lifetimes. <https://cabforum.org/2025/04/11/ballot-sc081v3-introduce-schedule-of-reducing-validity-and-data-reuse-periods/>
- Let's Encrypt, Ending OCSP support. <https://letsencrypt.org/2024/12/05/ending-ocsp/>
- Chromium CRLSets. <https://www.chromium.org/Home/chromium-security/crlsets/>
