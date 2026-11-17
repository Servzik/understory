# A17 Packet capture with tcpdump and Wireshark

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A11](11-tcp.md) (TCP), [A13](13-tls-pki.md) (TLS). Every earlier networking lab
used captures; this chapter is about taking and reading them well.

**Progress**

- [ ] I can write a capture filter for the traffic I need and nothing else
- [ ] I can read a TCP conversation from tcpdump output and find the handshake, data, loss and close
- [ ] I know what a capture of TLS shows, and how to decrypt my own traffic
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Logs and metrics say what software *thinks* happened. A packet capture shows what actually crossed the
wire: whether the SYN left, whether the reply came back, who sent the reset, how long each side took,
which packets were lost. When teams disagree ("it's the network" against "it's the application"), a
capture taken at the right place settles it. It is also easy to take a capture that misleads: at the
wrong point, with the wrong filter, or read without knowing what the kernel did to the packets first.

## Mental model

A capture is a copy of packets taken at **one point**, at **one moment in their journey**. tcpdump and
Wireshark both use libpcap: the kernel hands a copy of each packet that passes your filter to the
capture program, with a timestamp taken at that point. Everything about reading a capture follows from
that:

- What you see depends on where you capture: client, server, a router, a node, inside a pod.
- Timing between two packets is measured at that point, so it includes only what happens on the far
  side of that point.
- On Linux, outgoing packets are copied as they are handed to the network device: after the host's
  own queueing (qdisc) but before the device splits large segments (TSO/GSO). Incoming packets are
  copied after software receive offload (GRO) may have merged them, but **before** the firewall
  (netfilter) and tc ingress see them.

The lab (every output below comes from it):

```text
  client 10.8.0.1 ── router (20 ms delay on each side: 40 ms round trip) ── server 10.8.1.2
                                                                          nginx: HTTP :80, HTTPS + HTTP/2 :443
  tcpdump 4.99.5, tshark 4.4.19, curl 8.14.1
```

## How it actually works

### Reading a TCP conversation

One HTTP request, captured on the client (real output; timestamps removed, and TCP options removed
after the handshake):

```text
  IP 10.8.0.1.58558 > 10.8.1.2.80: Flags [S], seq 337096348, win 64240, options [mss 1460,sackOK,TS val 4081741886 ecr 0,nop,wscale 10], length 0
  IP 10.8.1.2.80 > 10.8.0.1.58558: Flags [S.], seq 1394473876, ack 337096349, win 65160, options [mss 1460,sackOK,TS val 830160142 ecr 4081741886,nop,wscale 10], length 0
  IP 10.8.0.1.58558 > 10.8.1.2.80: Flags [.], ack 1, win 63, length 0
  IP 10.8.0.1.58558 > 10.8.1.2.80: Flags [P.], seq 1:73, ack 1, win 63, length 72: HTTP: GET / HTTP/1.1
  IP 10.8.1.2.80 > 10.8.0.1.58558: Flags [.], ack 73, win 64, length 0
  IP 10.8.1.2.80 > 10.8.0.1.58558: Flags [P.], seq 1:241, ack 73, win 64, length 240: HTTP: HTTP/1.1 200 OK
  IP 10.8.0.1.58558 > 10.8.1.2.80: Flags [.], ack 241, win 63, length 0
  IP 10.8.0.1.58558 > 10.8.1.2.80: Flags [F.], seq 73, ack 241, win 63, length 0
  IP 10.8.1.2.80 > 10.8.0.1.58558: Flags [F.], seq 241, ack 74, win 64, length 0
  IP 10.8.0.1.58558 > 10.8.1.2.80: Flags [.], ack 242, win 63, length 0
```

The flags: `S` SYN, `.` ACK, `P` push, `F` FIN, `R` reset. `[S.]` is SYN-ACK. After the handshake,
tcpdump shows sequence numbers relative to the start (`seq 1:73` is the first 72 bytes; `-S` shows
absolute ones); both SYNs carried `wscale 10`, so `win 63` means 63 × 1024 bytes ([A11](11-tcp.md)). The client closed first (its `F.`), so the client ends up
in `TIME_WAIT`. A refused connection looks like this instead:

```text
  IP 10.8.0.1.56598 > 10.8.1.2.81: Flags [S], seq 3333314436, win 64240, length 0
  IP 10.8.1.2.81 > 10.8.0.1.56598: Flags [R.], seq 0, ack 3333314437, win 0, length 0
```

A `[R.]` straight after a SYN is "connection refused": nothing listening, or a firewall rule that
rejects with a TCP reset, which looks identical. A SYN with no answer at
all is a filter dropping it, or a dead host. A reset in the middle of a conversation means one side
gave up, or something in between (a firewall, a load balancer with an idle timeout) killed it; the
capture shows *who* sent it.

### Capture filters: take only what you need

Filters are compiled to BPF and run in the kernel, so unwanted packets are never copied. On a busy
server that decides whether a capture is possible at all. Five requests, and a filter that matches only
the first packet of each connection (a SYN without ACK):

```text
tcpdump -i eth0 -nn 'tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn'
  captured packets: 5
```

Filters worth knowing:

```text
host 10.8.1.2 and port 443                          one peer, one port
tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn        new connections only
tcp[tcpflags] & tcp-rst != 0                        resets only
icmp or icmp6                                       errors, including "fragmentation needed"
udp port 53                                         DNS
not port 22                                         everything except your own SSH session
```

**Capture filters** (BPF, used by tcpdump and when starting a Wireshark capture) decide what is
recorded. **Display filters** (Wireshark and tshark `-Y`, such as `tcp.analysis.retransmission`) decide
what is shown from a recording; they understand protocols far better but run after the fact, so you
cannot use them to keep a capture small.

### Timing, and why the capture point matters

curl's own timer and the client's capture agree on one connection (`curl ... TCP connect 0.040274 s`,
capture SYN to SYN-ACK `0.040144000`). Then one handshake captured at both ends at once (real output):

```text
  client capture: SYN -> SYN-ACK = 0.040508000 s (includes both directions of the path)
  server capture: SYN -> SYN-ACK = 0.000039 s (only the server's own processing)
```

At the client, the gap between SYN and SYN-ACK is the network round trip. At the server it is 39
microseconds: the time the server took to react. The same reasoning applies to requests: request to
response at the server is the server's processing time; at the client it is processing plus the
network. Capturing at both ends and comparing is the cleanest way to answer "is it the network or the
application?".

One trap the lab hit while being built: with the 20 ms delay applied on the *client's* own interface
instead of a router, the client's capture showed a 20 ms handshake on a 40 ms round-trip path. A host's
outgoing packets are copied after its own queueing, so delay added on the capturing host (netem,
traffic shaping, a full queue) does not appear in that host's capture.

### What the capture point means for firewalls and `-i any`

- **tcpdump sees incoming packets before the firewall.** A packet in your capture may still be dropped
  by nftables or iptables a moment later, so "tcpdump sees it arrive, so the firewall is not dropping
  it" is wrong. Outgoing packets dropped by the firewall's output rules, or by a full qdisc, never
  appear at all. Use rule counters or `nft monitor trace` to see the firewall's decision.
- **`-i any`** captures every interface, never in promiscuous mode, and records a "cooked" Linux header
  (SLL or SLL2) instead of Ethernet, which tells you the interface and direction of each packet but adds
  bytes before the IP header (allow for it in snap lengths).
- **Comparing captures from two hosts**: keep clocks in sync, use `--time-stamp-precision=nano` where
  supported, and combine files with `mergecap` (shift one with `editcap -t` if clocks differ).

### What a capture of TLS shows

Captured during an HTTPS request with HTTP/2 (real output):

```text
  SNI from the ClientHello:  web.lab.test
  ALPN offered:              h2,http/1.1
  certificates visible:      0
  HTTP/2 frames visible:     0
```

In TLS 1.3 an observer sees the ClientHello in clear, including the server name and the protocols
offered, and almost nothing after it: the certificate, the HTTP request and the response are encrypted
([A13](13-tls-pki.md)). (In TLS 1.2 the certificate was visible.) So a capture alone tells you *which
site* and *whether the handshake completed*, and timings, but not the request.

### Decrypting your own TLS: SSLKEYLOGFILE

Many clients write their TLS session secrets to the file named in the `SSLKEYLOGFILE` environment
variable: Firefox (NSS reads it itself), and applications that implement the key-log callback of
OpenSSL or BoringSSL, such as curl, Chrome and Python 3.8 and later. OpenSSL itself reads the variable
only when built with `enable-sslkeylog`, which is off by default; Go programs need `KeyLogWriter` set in
code. Wireshark and tshark read that file and decrypt
the capture:

```text
  key log lines written by curl: 5  (first field of each: CLIENT_HANDSHAKE_TRAFFIC_SECRET CLIENT_TRAFFIC_SECRET_0 EXPORTER_SECRET SERVER_HANDSHAKE_TRAFFIC_SECRET SERVER_TRAFFIC_SECRET_0 )
  decrypted HEADERS: :method,:scheme,:authority,:path,user-agent,accept	GET,https,web.lab.test,/index.html,curl/8.14.1,*/*
  decrypted HEADERS: :status,server,date,content-type,content-length,...	200,nginx/1.26.3,...
```

```bash
SSLKEYLOGFILE=/tmp/keys.log curl https://web.lab.test/
tshark -r tls.pcap -o tls.keylog_file:/tmp/keys.log -Y http2
```

This works with forward secrecy, because it records the per-session secrets rather than the server's
private key (which cannot decrypt TLS 1.3 or any ECDHE session anyway). Treat the key log like a
password: anyone with it and the capture can read the traffic. Never enable it in production clients
by default.

### Loss and retransmissions, as a capture sees them

5% loss was added on the router towards the client, and a 1 MB file downloaded (real output):

```text
  1 MB download: 3.601409 s
  server kernel counter TcpRetransSegs: +32
  tshark on the client: labelled retransmission 17, labelled out-of-order 3 (together 20), duplicate ACKs 81, ACKs with SACK blocks 88
  tcpdump: 726 packets captured
  tcpdump: 0 packets dropped by kernel
  expert:  16 Sequence TCP Previous segment(s) not captured (common at capture start)
  expert:  16 Sequence TCP Duplicate ACK (#1)
```

Three lessons:

- **A receiver's capture cannot count the sender's retransmissions.** The server's kernel counted 32
  retransmitted segments; the client's capture labelled 17 packets as retransmissions and 3 as
  out-of-order. Wireshark decides from what it sees: a segment that fills a hole arrives after
  higher-numbered data and is labelled a retransmission, or "out-of-order" if it arrives within about
  one round trip of the previous segment. The numbers also differ because the kernel counts
  MSS-sized segments while the capture sees larger offloaded units (below), and because some
  retransmissions were themselves lost. Count retransmissions at the *sender* (`nstat`, `ss -ti`, or a
  capture there) and use the receiver's capture for holes, duplicate ACKs and SACK blocks.
- **"Previous segment not captured" is not always a capture problem.** tshark cannot tell a packet
  lost on the path from one the capture missed. Here tcpdump reported 0 packets dropped and the capture
  started before the connection, so those 16 holes were losses on the path.
- **Duplicate ACKs and SACK** are the receiver telling the sender exactly what is missing; a burst of
  them followed by a retransmission is fast recovery working.

### Captures do not show the packets on the wire

```text
  5 MB downloaded. Full packets: 5328162 bytes (1019 packets). Snap length 96: 101212 bytes (1019 packets)
  server offloads: tcp-segmentation-offload: on generic-segmentation-offload: on
  client generic-receive-offload: off
  1 MB with server TSO/GSO on :  113 data packets from the server, largest 34752 bytes
  1 MB with server TSO/GSO off:  727 data packets from the server, largest 1448 bytes
```

5 MB in 1,019 "packets" is about 5 KB per packet, far above the 1,500-byte MTU. The client's receive
offload was off, so the merging happened at the sender: the server's TCP stack built segments of up to
34,752 bytes and left the splitting to the device (TSO/GSO). On virtual links (veth, bridges, Docker
networks) such super-packets travel whole, so even the receiver's capture shows them. With the server's
offloads turned off, the same 1 MB arrived as 727 packets of at most 1,448 bytes, the real MSS. On
physical NICs the receive side adds GRO, which merges incoming segments before the capture point.
Neither is a problem; to see real frames, capture on a switch port or router, or turn offloads off for
the test (`ethtool -K eth0 tso off gso off gro off`), knowing it changes performance.

The same output shows the **snap length**: recording only the first 96 bytes of each packet took about
2% of the space, enough for IPv4 and TCP headers here (IPv6 with options, tunnels, or the extra
header added by `-i any` need more).

### Long-running captures without filling the disk

```text
tcpdump -i eth0 -Z root -s 0 -C 1 -W 3 -w ring.pcap 'tcp port 80'
  ring file ring.pcap0: 1021326 bytes
  ring file ring.pcap1: 1021572 bytes
  ring file ring.pcap2: 224880 bytes
```

`-C 1` starts a new file every million bytes, `-W 3` keeps three and then overwrites the oldest, so a
capture can run for days waiting for an intermittent fault and use a fixed amount of disk. `-G` rotates
by time instead; on its own it never deletes anything, and `-G` with `-W` but without `-C` stops after
`-W` files rather than wrapping. In the lab the rotating capture exited at once until `-Z root` was
added: Debian's tcpdump switches to an unprivileged `tcpdump` user before opening rotating files, which
could not write in the root-owned working directory. A directory that user can write to is the safer
fix.

### Capturing in containers and Kubernetes

- A pod has its own network namespace. Capture inside it with an ephemeral container
  (`kubectl debug -it <pod> --image=nicolaka/netshoot --profile=netadmin`; the ephemeral container
  already shares the pod's network namespace, `--target` only adds its process namespace, and the
  `netadmin` profile adds the capabilities tcpdump needs), or from the node with
  `nsenter -t <pid> -n tcpdump`, or on the node's host side of the pod's veth.
- On the node, `tcpdump -i any` sees every interface, but the same packet may appear several times
  (pod veth, bridge, node interface, tunnel), and overlay traffic (VXLAN, Geneve, WireGuard) appears
  encapsulated on the physical interface.
- Service traffic is DNATed by kube-proxy, so captured before and after the node's netfilter rules it
  carries different destination addresses ([B4](../02-life-of-a-request/04-cluster-entry-and-services.md)).
  With Cilium's socket-level load balancing the ClusterIP is replaced at `connect()` and never appears
  in any capture.
- Tools built for this: Cilium's Hubble shows flows (not packets) with pod names; Retina and
  Inspektor Gadget can take packet captures in Kubernetes; the older `ksniff` krew plugin does too.

## Hands-on

```bash
bash labs/03-networking-fundamentals/run-a17.sh     # builds handbook-cap-lab:1 once (Debian, tcpdump, tshark, nginx)
```

Commands to know:

```bash
tcpdump -i any -nn -s 0 -w /tmp/cap.pcap 'host 10.0.0.5 and port 443'    # record; read later in Wireshark
tcpdump -nn -r /tmp/cap.pcap 'tcp[tcpflags] & tcp-rst != 0'               # filter a recording again
tcpdump -i eth0 -nn -c 20 'tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn'   # watch new connections live
tcpdump -i eth0 -Z root -C 100 -W 10 -w /var/tmp/ring.pcap 'port 5432'     # ring buffer, 10 x 100 MB
tshark -r cap.pcap -Y 'tcp.analysis.retransmission' -T fields -e frame.time_relative -e ip.src
tshark -r cap.pcap -q -z conv,tcp                                           # conversations, bytes, durations
tshark -r cap.pcap -q -z expert                                             # problems Wireshark noticed
tshark -r cap.pcap -o tls.keylog_file:keys.log -Y http2                     # decrypt with SSLKEYLOGFILE
```

Wireshark features worth knowing: Statistics → Conversations; Analyze → Expert Information; Follow →
TCP Stream; Statistics → TCP Stream Graphs → Stevens (sequence number over time shows stalls and
retransmissions at a glance); and the `tcp.analysis.*` display filters.

Break-it exercises (predict first; details on the [lab page](../labs/networking-fundamentals.md)):

1. Capture section 6 on the server instead of the client. How many retransmissions does tshark count
   now?
2. Turn the server's TSO and GSO off and download 5 MB. How do packet count, file size and transfer
   time change?
3. Allow TLS 1.2 in the lab's nginx (`ssl_protocols TLSv1.2 TLSv1.3;`), then capture with curl
   `--tls-max 1.2`. Which handshake messages become visible?
4. Write a filter that captures only TCP packets with a payload (hint: IP total length minus both
   header lengths).

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Capture shows nothing | Wrong interface, wrong namespace, or a filter too strict | `tcpdump -D`; capture without a filter briefly | Capture on `any`, inside the right namespace |
| `packets dropped by kernel` at the end | Capture could not keep up | tcpdump's summary line | Tighter filter, smaller snap length, `-B` bigger buffer, write to fast disk |
| Packets "larger than the MTU" | Sender's TSO/GSO (seen whole on virtual links) or receiver's GRO | Packet sizes of several KB | Normal; capture elsewhere or disable offloads for the test |
| Packet in the capture, but the application never got it | Incoming capture happens before the firewall | Firewall counters or trace | Fix the rule; do not trust the capture alone |
| "Previous segment not captured" everywhere | Loss before the capture point, or the capture started mid-flow | Expert info | Capture at the sender too; start before the connection |
| Timings do not match the application's | Capture point after local queueing, or on the other side | Compare client and server captures | Capture at both ends |
| TLS content unreadable | Encryption working as intended | Only `Application Data` records | `SSLKEYLOGFILE` for clients you control |
| Disk fills during a long capture | No rotation | File size | Ring buffer `-C -W`, snap length |
| The capture itself causes problems | Full packet capture on a busy host | CPU, disk I/O | Filter in the kernel, short captures, snap length |

## Trade-offs and alternatives

- **Full capture or headers only.** Full packets let you see payloads (and decrypt them); headers
  (`-s 96` to `-s 128`) are enough for TCP behaviour and much cheaper. Default: headers only, unless the
  question is about content.
- **Capture or metrics.** Captures are precise and expensive; kernel counters (`nstat`, `ss -ti`) and
  eBPF tools (`tcpretrans`, `tcplife`) are cheap and always on. Default: counters first, capture when
  you need to know which packet.
- **Where to capture.** Client side shows what the user experienced; server side shows what the server
  did; a middle box shows what the network did. For "who is at fault", capture at both ends at once.

## Production concerns

- **Privacy and security**: captures contain credentials, tokens and personal data. Restrict who may
  capture, store captures encrypted, delete them, and never paste them into tickets unredacted.
- **Access**: capturing needs `CAP_NET_RAW` (and `CAP_NET_ADMIN` for some options); keep it off by
  default in containers.
- **Clock sync** across hosts when comparing captures, and note that timestamps are taken in software
  at different points on each host.

## Common misconceptions

- **"The capture shows what is on the wire."** It shows what passed one point in one host's stack,
  with offloaded super-packets and after local queueing.
- **"tcpdump saw the packet, so the firewall let it in."** Incoming capture happens before netfilter.
- **"No retransmissions in my capture means no loss."** A receiver's capture labels retransmissions by
  heuristics and cannot see what the sender sent; count at the sender.
- **"Wireshark can decrypt TLS with the server's private key."** Not for TLS 1.3 or any session using
  ephemeral key exchange; you need the session secrets.
- **"tcpdump on a busy server is free."** Unfiltered full captures cost CPU and disk, and drop packets.
- **"`Previous segment not captured` means the capture is broken."** Often it means real loss upstream.

## Interview section

### Say it out loud (about 60 seconds)

> A packet capture is a copy of the packets that passed one point, timestamped there, so I choose the
> point to answer the question: at the client to see what the user saw, at the server to see what the
> server did, at both to split network from application time. In a lab, the same handshake took 40 ms
> at the client and 39 microseconds at the server. I filter in the kernel with BPF so busy hosts stay
> safe, record headers only unless I need payloads, and use ring buffers for intermittent problems. I
> read TCP by its flags: SYN, SYN-ACK, ACK, data, FIN or RST, and who sent each. Captures hide things:
> offloads produce multi-kilobyte "packets", incoming packets are copied before the firewall, a
> receiver cannot count the sender's retransmissions, and TLS 1.3 shows only the ClientHello unless I
> decrypt my own traffic with SSLKEYLOGFILE.

### Fundamental

**Q1. Users say a service times out. How would you use tcpdump to find out whether the request even
reaches the server?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** capture placement and reading the handshake.

**Strong answer.** Capture on the server's interface with a filter for the client and port, for
example `tcpdump -i any -nn 'host <client> and port 443'`, while reproducing. If no SYN arrives, the
problem is before the server: DNS, routing, a firewall or the load balancer. If SYNs arrive and the
server answers SYN-ACK but the client keeps retransmitting SYNs, the replies are lost on the way back.
If the server answers RST, nothing is listening. If the handshake completes and the request arrives but
the response is slow, it is the application, and the gap between request and response on the server
says how slow. Capturing on the client at the same time shows what is lost in between.

**Follow-ups.** *How do you avoid drowning in traffic?* Kernel filters, snap length, `-c`. *In
Kubernetes?* Inside the pod's namespace with `kubectl debug` or `nsenter`.

**Weak answer:** "Run Wireshark and look for errors."

</details>

**Q2. What can you learn from a capture of TLS 1.3 traffic without the keys?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** knowing what encryption hides and what it does not.

**Strong answer.** The ClientHello is in clear: the server name (SNI), the TLS versions and ALPN
protocols offered. After that everything is encrypted in TLS 1.3, including the certificate, so I see
record sizes and timings but not the request. That is still useful: whether the handshake completed,
how long it took, who closed the connection (from TCP FIN or RST, since TLS's own close is encrypted),
alerts sent in clear early in the handshake, and retransmissions. To read the content I need
the session secrets, for example from a client run with `SSLKEYLOGFILE`; in a lab, tshark decrypted
the HTTP/2 headers that way. The server's private key does not help with ephemeral key exchange.

**Follow-ups.** *What changes with Encrypted Client Hello?* The SNI is hidden too. *TLS 1.2?* The
certificate is visible.

**Weak answer:** "Nothing, it is encrypted."

</details>

### Senior

**Q3. The application team says the network is slow; the network team says the application is slow.
How do you settle it with captures?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** capture placement and time attribution.

**Strong answer.** Capture at both ends at the same time, with synchronised clocks, filtered to the
same connections. At the client, the handshake gap is the network round trip and the request-to-response
gap is network plus server; at the server, the request-to-response gap is only the server. In a lab the
same handshake measured 40 ms at the client and 39 microseconds at the server. If the server's own gap
is large, it is the application; if it is small and the client's is large, it is the path, and the
client capture will show retransmissions, window problems or slow handshakes. I would also check that
neither capture is fooled by local queueing or offloads.

**Follow-ups.** *What if you cannot capture on the client?* Use the load balancer's logs, which split
request and upstream time. *What about TLS?* The record timings are enough; no decryption needed.

**Weak answer:** "Run a speed test."

</details>

**Q4. A capture taken on the receiving host shows no retransmissions, but the sender's counters show
hundreds. How can both be true?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** what a capture point can and cannot see.

**Strong answer.** The receiver's capture never sees what the sender decided; Wireshark infers
retransmissions from sequence numbers and timing. A segment that fills a hole may be labelled
"out-of-order" instead of a retransmission when it arrives soon after the previous one, a retransmission
lost on the way is invisible, and the kernel counts MSS-sized segments while the capture may see larger
offloaded units. In a lab with 5% loss, the server's kernel counted 32 retransmitted segments while the
client's capture labelled 17 retransmissions and 3 out-of-order. So I count retransmissions at the
sender (`nstat`, `ss -ti`, or a capture there) and use the receiver's capture for holes, duplicate ACKs
and SACK blocks.

**Follow-ups.** *Which counter on Linux?* `TcpRetransSegs` in `nstat`, per connection in `ss -ti`.
*An eBPF tool?* `tcpretrans` (bcc) prints each retransmission with addresses.

**Weak answer:** "The capture dropped packets."

</details>

### Staff

**Q5. Design a way to capture traffic for intermittent production failures across a fleet without
risking the fleet or customer data.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** operational design: cost, privacy, access.

**Strong answer.** Prefer always-on, cheap signals first: kernel and eBPF counters for retransmissions,
resets and drops, and flow logs (VPC flow logs, Hubble) to find where and when. For packet detail,
on-demand capture through a controlled tool rather than shell access: scoped to specific hosts or pods,
with kernel filters, headers-only snap length by default, ring buffers with a time and size limit, and
automatic stop. Triggered capture for intermittent issues: keep a short ring running on suspect hosts
and preserve it when an alert fires. Treat captures as sensitive data: encrypted storage, short
retention, audited access, payload capture only with approval. Make the tool understand the platform
(pod names, namespaces, overlay decapsulation) so engineers do not need privileged node access.

**Follow-ups.** *Why headers only?* Privacy and cost; TCP behaviour needs only headers. *What do flow
logs miss?* Timing inside connections and anything below their aggregation interval.

**Weak answer:** "Give engineers root and tcpdump."

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Flags | `[S]` SYN, `[S.]` SYN-ACK, `[.]` ACK, `[P.]` push, `[F.]` FIN, `[R.]` reset |
| New-connection filter | SYN without ACK (the filter in "Capture filters"); 5 requests, 5 packets |
| Capture point (measured) | client SYN to SYN-ACK 40.5 ms; server 0.039 ms |
| Incoming tap | before netfilter: a captured packet can still be dropped by the firewall |
| TLS 1.3 without keys | SNI and ALPN visible; certificate and HTTP not |
| Decrypt | `SSLKEYLOGFILE` + `tls.keylog_file`; 5 secrets per TLS 1.3 connection in the lab |
| Loss (5%) | sender counted 32 retransmitted segments; receiver's capture labelled 17 retransmission + 3 out-of-order |
| Offloads | server TSO/GSO on: 1 MB in 113 packets up to 34,752 bytes; off: 727 of 1,448 bytes |
| Snap length 96 | 102 KB instead of 5.3 MB, every header kept |
| Ring buffer | `-C 1 -W 3` wraps; `-G` alone never deletes; Debian's tcpdump user must be able to write the directory |
| Display filters | `tcp.analysis.retransmission`, `tcp.analysis.duplicate_ack`, `tls.handshake.type==1` |

```text
tcpdump -i any -nn -s 0 -w f.pcap 'FILTER'    tshark -r f.pcap -q -z conv,tcp    tshark -r f.pcap -q -z expert
```

## Self-check

<details markdown="1"><summary>1. Why did the server's capture show a 39-microsecond handshake?</summary>

At the server, the gap between the arriving SYN and the departing SYN-ACK is only the server's own
reaction time; the network delay is on the other side of that capture point.

</details>

<details markdown="1"><summary>2. Why did the client's capture label only 17 of the sender's 32 retransmissions?</summary>

The receiver only infers retransmissions from what arrives: some hole-filling segments were labelled
out-of-order, lost retransmissions never arrived, and the kernel counts MSS-sized segments while the
capture saw larger offloaded units.

</details>

<details markdown="1"><summary>3. Why were captured "packets" up to 34,752 bytes on a 1,500-byte MTU link?</summary>

The server's TCP stack handed large segments to the device for splitting (TSO/GSO), and on virtual
links they travelled whole; with the server's offloads off, packets were at most 1,448 bytes.

</details>

<details markdown="1"><summary>4. What did the TLS 1.3 capture reveal without keys?</summary>

The server name and ALPN list from the ClientHello, plus timings and record sizes; no certificate, no
HTTP.

</details>

<details markdown="1"><summary>5. Why can SSLKEYLOGFILE decrypt traffic that the server's private key cannot?</summary>

It holds the per-session secrets derived from the ephemeral key exchange; the private key only signs.

</details>

<details markdown="1"><summary>6. Why did delay added on the client's own interface not appear in the client's capture?</summary>

Outgoing packets are copied after the host's own queueing, so delay added there happens before the
capture timestamp.

</details>

## Sources

- tcpdump(1) and pcap-filter(7) manual pages. <https://www.tcpdump.org/manpages/tcpdump.1.html>
- Wireshark User's Guide and display filter reference (`tcp.analysis`). <https://www.wireshark.org/docs/>
- Wireshark wiki: TLS decryption with key log files. <https://wiki.wireshark.org/TLS>
- NSS key log format. <https://firefox-source-docs.mozilla.org/security/nss/legacy/key_log_format/index.html>
- Linux kernel documentation: segmentation offloads (GRO, GSO, TSO). <https://docs.kernel.org/networking/segmentation-offloads.html>
- Wireshark User's Guide, TCP analysis (retransmission and out-of-order heuristics). <https://www.wireshark.org/docs/wsug_html_chunked/ChAdvTCPAnalysis.html>
- OpenSSL environment variables (`SSLKEYLOGFILE`, `enable-sslkeylog`). <https://docs.openssl.org/3.5/man7/openssl-env/>
- Kubernetes documentation: debugging running pods (`kubectl debug`). <https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/>
