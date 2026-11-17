# A11 TCP in depth

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A10](10-ip-routing-nat.md). [B2](../02-life-of-a-request/02-tcp-tls-http.md) and
[B6](../02-life-of-a-request/06-failures-and-timing.md) apply this chapter to the request path.

**Progress**

- [ ] I can draw the TCP state machine and say which side ends up in `TIME_WAIT` and why
- [ ] I can explain from first principles why a fresh connection is slow and a warm one is fast
- [ ] I ran the lab, did at least two break-it exercises, and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check without looking

## Why this exists

IP delivers packets one at a time with no promises: they can be lost, duplicated, reordered, and sent
faster than the receiver or the network can absorb. Applications want a reliable, ordered byte stream
that adapts to whatever path it runs over. TCP provides that, and the mechanisms it uses (handshakes,
acknowledgements, retransmission timers, windows) are behind most latency and reliability problems
you will debug: slow first requests, stalls that last exactly one second, connection resets after
idle periods, servers that "hang" under load, and clients that run out of ports.

## Mental model

Two people copy a book to each other over a bad postal service. Every page is numbered (sequence
numbers). The receiver sends back "I have everything up to page 41" (cumulative acknowledgement). The
sender keeps copies of unacknowledged pages and resends any that seem lost (retransmission). The
receiver says how many more pages its desk can hold (receive window, flow control). The sender also
guesses how many pages the post office can carry without losing them, starts small and grows until
pages go missing (congestion window). They agree to start (handshake) and to stop (close), and the one
who stops first keeps the mailbox open a while in case a late page arrives (`TIME_WAIT`).

Where the analogy breaks: the "post office capacity" is shared with every other conversation on the
path, and TCP's congestion control is a cooperative agreement between strangers not to overload it.

```mermaid
stateDiagram-v2
    [*] --> LISTEN: server listen()
    [*] --> SYN_SENT: client connect()
    SYN_SENT --> ESTABLISHED: got SYN-ACK, send ACK
    LISTEN --> SYN_RECV: got SYN, send SYN-ACK
    SYN_RECV --> ESTABLISHED: got ACK (enters accept queue)
    ESTABLISHED --> FIN_WAIT_1: we close(), send FIN
    FIN_WAIT_1 --> FIN_WAIT_2: our FIN acknowledged
    FIN_WAIT_1 --> CLOSING: peer's FIN arrives first (simultaneous close)
    CLOSING --> TIME_WAIT: our FIN acknowledged
    FIN_WAIT_1 --> TIME_WAIT: FIN and ACK of our FIN together
    FIN_WAIT_2 --> TIME_WAIT: peer's FIN arrives, send ACK
    TIME_WAIT --> [*]: 60 s on Linux
    ESTABLISHED --> CLOSE_WAIT: peer's FIN arrives
    CLOSE_WAIT --> LAST_ACK: we close(), send FIN
    LAST_ACK --> [*]: our FIN acknowledged
```

The left path is the side that closes first (active close); the right path is the side that closes
second. Two states matter most in production: **`TIME_WAIT`**, which the active closer always passes
through, and **`CLOSE_WAIT`**, where a socket sits after the peer closed until *our application* calls
`close()`. A few `CLOSE_WAIT` sockets are normal for an application that is busy; thousands that keep
growing mean the application is not closing connections the other side has finished with, which is
almost always a bug (a leaked response body, a connection never returned to a pool). An orphaned socket
in `FIN_WAIT_2` (we closed, the peer never sent its FIN) is cleaned up after `tcp_fin_timeout`
(60 s); `CLOSE_WAIT` has no such timer.

## How it actually works

All measurements below come from the lab: two network namespaces joined by a virtual Ethernet link,
with `netem` adding 50 ms of delay in each direction (a 100 ms round trip) where noted. Kernel 6.18,
congestion control CUBIC, ran on 2026-11-17.

### The handshake, and what it negotiates

Real capture (sequence numbers are random 32-bit values chosen per connection, so that off-path
attackers cannot guess them):

```text
10.1.0.1.48924 > 10.1.0.2.8080: Flags [S],  seq 4013771351, win 64240, options [mss 1460,sackOK,TS val 44587472 ecr 0,nop,wscale 10]
10.1.0.2.8080 > 10.1.0.1.48924: Flags [S.], seq 1215639975, ack 4013771352, win 65160, options [mss 1460,sackOK,TS val 1704676605 ecr 44587472,nop,wscale 10]
10.1.0.1.48924 > 10.1.0.2.8080: Flags [.],  ack 1, win 63, options [nop,nop,TS val 44587473 ecr 1704676605]
```

Three messages because each side must choose an initial sequence number and see it acknowledged; with
two, the server could not know its own number arrived. Each SYN carries options that can only be
agreed now:

| Option | Meaning | Why it matters |
|---|---|---|
| `mss 1460` | Largest payload I can receive per segment | 1500 MTU minus 20 bytes IP and 20 bytes TCP. With timestamps on, each segment carries a 12-byte timestamp option, so the real payload is 1448, which is what `ss` reports. Tunnels and overlays must lower it ([A10](10-ip-routing-nat.md#mtu-at-the-ip-layer)) |
| `wscale 10` | Multiply my advertised window by 2^10 | The window field is 16 bits (max 65,535 bytes). The third packet's `win 63` really means 63 x 1024 = 64,512 bytes. A middlebox that strips this option caps every connection at 64 KB in flight: about 6.5 Mbit/s at an 80 ms RTT |
| `sackOK` | Selective acknowledgement allowed | The receiver can report exactly which ranges arrived, so only the gaps are resent |
| `TS` | Timestamps | Precise round-trip measurement, and PAWS (protection against wrapped sequence numbers): rejecting old segments whose sequence numbers have come round again on fast links |

### The server side: two queues

A listening socket has two kernel queues: half-open connections waiting for the final ACK (the SYN
queue) and fully established connections waiting for the application to call `accept()` (the accept
queue). The `listen()` backlog, capped by `net.core.somaxconn` (4096 in the lab's namespace), bounds
**both** in current kernels; `tcp_max_syn_backlog` only matters when SYN cookies are disabled. When the
SYN queue fills during a SYN flood, the kernel switches to **SYN cookies**: it stores nothing and
encodes the connection's parameters in the SYN-ACK's sequence number, rebuilding them when the ACK
arrives. The cost is that only a few MSS values can be encoded and some options survive only if
timestamps are on, so connections set up from cookies can perform worse. SYN cookies do nothing for a
full **accept** queue.

The lab's server called `listen(2)` and never called `accept()`. Eight clients connected at once:

```text
connect times (s) for 8 simultaneous clients: [0.0, 0.0, 0.0, 'TimeoutError', 'TimeoutError', ...]
server listen socket (Recv-Q = queued, Send-Q = limit): LISTEN 3  2  10.1.0.2:7000
TcpExtListenOverflows increased by 35
```

Three connections completed (Linux admits one more than the backlog) and waited in the queue,
`Recv-Q 3` against `Send-Q 2`. The other five never completed: while the accept queue is full, Linux
**drops new SYNs**, so those clients sat in `SYN_SENT` retransmitting until their 10-second timeout,
and the kernel counted each dropped attempt in `TcpExtListenOverflows`. When the queue is only briefly
full, the symptom is milder: a SYN or a final ACK is dropped, the client retries a second later, and
requests are slower by whole seconds with no error. Either way the cause is an application that is not
accepting fast enough (a blocked event loop, an exhausted worker pool), and raising the backlog only
hides it for a while. Setting `net.ipv4.tcp_abort_on_overflow=1` makes the server reset such
connections instead of dropping, so clients fail fast rather than wait; it suits a client that will
retry elsewhere, and hurts a burst the application would have absorbed a moment later.

When several processes accept on one port, `SO_REUSEPORT` gives each its own listen socket and accept
queue and spreads new connections by hash. It avoids one queue serving many workers unevenly, at the
cost that one slow worker's queue fills while the others are idle.

### Refused versus dropped

| Situation | What came back | Client experience (lab) |
|---|---|---|
| Nothing listening on the port | An RST | `Couldn't connect to server` immediately (under 1 ms) |
| A firewall silently drops the SYN | Nothing | `Connection timeout after 3001 ms`, i.e. the client's own timeout |
| A firewall rejects (`iptables -j REJECT`) | An ICMP port-unreachable by default, or an RST with `--reject-with tcp-reset` | Also an immediate refusal |

A refusal proves the packet reached a host that could answer. A timeout proves only that nothing
answered. That one distinction splits most connectivity problems in half.

### Retransmission and timers

The sender keeps a **retransmission timeout (RTO)**, computed from a smoothed round-trip time and its
variation (RFC 6298: RTO = SRTT + 4 x RTTVAR, starting at 1 second before any measurement, with a
Linux minimum of 200 ms). When it expires without an acknowledgement, the segment is resent and the
timer doubles (exponential backoff), so a congested or broken path is not flooded.

**SYN retransmissions on current Linux are not "1, 2, 4, 8".** The lab dropped every SYN and timed the
retries:

```text
SYNs sent: 7; gaps between them (s): [1.02, 1.02, 1.02, 1.02, 1.02, 2.02]
net.ipv4.tcp_syn_linear_timeouts = 4
```

Since Linux 6.5 (2023), the kernel retransmits SYNs at a fixed 1-second interval for the first
`tcp_syn_linear_timeouts` attempts (default 4) before switching to exponential backoff; the kernel
documentation gives the sequence 1, 1, 1, 1, 1, 2, 4... The linear retries are **added** to
`tcp_syn_retries` (default 6), so ten retransmissions in all: the last SYN goes out after 67 seconds
and `connect()` gives up after 131. Kernels before 6.5, which includes RHEL 9 (5.14) and Ubuntu 22.04
(5.15), and other operating systems use 1, 2, 4, 8... So a lost SYN costs **one second** everywhere,
but two lost SYNs cost 2 seconds on a 6.5+ client and 3 seconds on an older one. Know which kernel
you are looking at before reading meaning into a latency histogram.

**Established connections** do not wait for the timer in the common case. Three duplicate
acknowledgements ("I still only have up to page 41") trigger **fast retransmit**; SACK tells the sender
exactly which segments are missing. Linux uses RACK-TLP (RFC 8985): RACK declares a segment lost when a
later one has been acknowledged and enough time has passed, instead of counting duplicates, and TLP
(tail loss probe) resends the last segment after a short probe timeout when nothing comes back, so a
loss at the very end of a response is recovered in roughly two round trips instead of a full RTO. On a
fast LAN that probe timeout, like the minimum RTO, is about 200 ms, which is where unexplained +200 ms
outliers usually come from. The full RTO path, with its doubling, is what you see when a path is badly
broken.

**Giving up.** `tcp_retries2` (default 15) is not a simple count: the kernel models 15 retransmissions
with exponential backoff from the 200 ms minimum, which gives about 924.6 seconds, and treats that as a
lower bound on how long an established connection keeps retransmitting unacknowledged data. So a
connection whose peer vanished mid-transfer hangs for around a quarter of an hour. The per-socket fix
is **`TCP_USER_TIMEOUT`**: the maximum time sent data may stay unacknowledged before the kernel kills
the connection. It applies even where keepalive does not (keepalive only probes idle connections), and
it is the right tool for clients that must fail over quickly. Note also that a connection stalled on a
**zero window** keeps sending probes that are answered, so it never hits `tcp_retries2`; only an
application timeout or `TCP_USER_TIMEOUT` ends it.

**Loss costs latency variance.** With 3% random loss in both directions on the 100 ms path, the same
200 KB took 0.71 s instead of 0.60 s with 2 retransmitted segments in one run, 0.81 s with 4 and 1.43 s
with 5 in others. A 200 KB transfer never leaves slow start, so this shows the latency cost of
recovery, not the steady-state throughput cost, which is larger: loss-based algorithms cut the window
on every loss, so long transfers over even slightly lossy paths run far below the bandwidth.

### Flow control: the receive window

The receiver advertises how much more data it can buffer. The sender may not have more unacknowledged
data in flight than that. When the receiving application stops reading, the window shrinks to zero
and the sender stops. The lab's receiver accepted a connection and never read from it:

```text
client managed to send 59,368 bytes in 6 s, then its send buffer filled and send() would block
10.1.0.2.7100 > 10.1.0.1.39408: Flags [.], ack 934822017, win 0, ...
```

The receiver advertised `win 0`. The sender then sends small **window probes** periodically, so it
learns when space opens. In a capture, a zero window is the signature of a **slow consumer**: the
network is fine, the receiving application is not keeping up.

**Bandwidth-delay product.** A sender can have at most one window of data in flight per round trip,
so throughput is at most window / RTT. To fill a 1 Gbit/s path with a 100 ms round trip you need about
12.5 MB in flight. Linux grows socket buffers automatically (autotuning) up to the maximum in
`net.ipv4.tcp_rmem` and `tcp_wmem`: the receive default is 128 KB, which advertises about a 64 KB
window at first, and the maximum is between 128 KB and 32 MB depending on the machine's memory. An
application that sets `SO_RCVBUF` itself turns autotuning off for that socket and usually ends up with
a smaller window than the kernel would have chosen. On long, fast paths (cross-region replication,
backups) those limits cap throughput regardless of bandwidth.

### Congestion control: the congestion window

The receive window protects the receiver. The **congestion window (cwnd)** protects the network: it is
the sender's estimate of how much it can have in flight without causing loss. The sender uses the
smaller of the two.

**Slow start.** A new connection does not know the path, so it starts with a cwnd of 10 segments
(RFC 6928) and roughly doubles it every round trip while nothing is lost. The lab sampled the
**sender's** (the server's) window every 100 ms during a fresh 200 KB transfer on the 100 ms path:

```text
t=0.2s cwnd:10    t=0.3s cwnd:20    t=0.4s cwnd:40    t=0.5s cwnd:80    t=0.6s cwnd:146
```

Doubling per round trip, exactly as the algorithm says. Now the timing:

```text
200 KB, new connection, default 128 KB receive buffer: first byte 0.201 s, total 0.603 s  (4 round trips after the first byte)
200 KB, new connection, 1 MB receive buffer:           first byte 0.202 s, total 0.503 s  (3 round trips)
```

200 KB is about 142 segments of 1448 bytes. The first flight of 10 arrives together with the first
byte, then flights of 20, 40 and 80 bring the total to 150: **three** more round trips, which is what
the transfer took once the client had a large receive buffer. With the default buffer it took four,
because the client's advertised window (seen from the server at 64 to 95 KB during the transfer) was
smaller than the congestion window: flow control, not congestion control, was the limit for one round
trip. Both windows start small on a new connection, and either can be the bottleneck.

**Why reuse matters, measured.** The same 200 KB twice in one `curl` run:

```text
first 0.603 s (new connections: 1), second 0.201 s (new connections: 0)
```

The second transfer skipped the handshake and started with the windows the first transfer had grown:
a third of the time. One round trip of that is the request itself; the rest is the 200 KB leaving the
server, which Linux likely paces out over roughly a round trip rather than sending as one burst (not
verified separately; `VERIFY.md` V-020). This is the main argument for connection pools and
keep-alive, and the reason the first requests after a deploy are slow
([B6](../02-life-of-a-request/06-failures-and-timing.md#9-slow-start-and-cold-caches)).

**Slow start after idle.** With `net.ipv4.tcp_slow_start_after_idle=1` (the default), a connection
that has been idle for longer than its RTO has its congestion window cut: halved for each RTO of
idleness, down to the initial window. A connection used once every few seconds therefore keeps
dropping back towards slow start. Turning it off is common for long-lived internal connections.

**After slow start.** On loss the algorithm cuts the window and grows it more carefully (congestion
avoidance). **CUBIC**, the Linux default (and the lab's: `available: reno cubic`), treats loss as the
signal of congestion and regrows along a cubic curve. **BBR** instead estimates the path's bottleneck
bandwidth and minimum round-trip time and paces sending to match; it does not treat isolated loss as
congestion, so it does much better on lossy long-distance paths, but it can take more than its share
from CUBIC flows on shared bottlenecks. BBR needs the `tcp_bbr` module, which the lab's WSL2 kernel
did not have loaded. Inside data centres, **ECN** (explicit congestion notification: switches mark
packets instead of dropping them) with **DCTCP** (which reacts to the fraction of marked packets) keeps
queues short and latency low; it needs every switch on the path configured for it, so it is used inside
controlled networks, not on the internet.

### Small writes: Nagle and delayed ACK

**Nagle's algorithm** (RFC 896) holds back a small segment while earlier data is still
unacknowledged, so that many tiny writes do not each become a packet. Linux applies a variant that
holds a sub-MSS segment only while a previous *small* segment is unacknowledged.

The lab's section 10 runs the same Python HTTP/1.1 server with and without `TCP_NODELAY`. The handler
writes the headers and the body in separate calls, so with Nagle on, the 2 KB body waited for the
202-byte header segment to be acknowledged:

```text
TCP_NODELAY off: 2 KB, first byte 0.203 s, total 0.304 s
TCP_NODELAY on : 2 KB, first byte 0.203 s, total 0.203 s
  server sent a 202-byte segment at +0.000 s
  server sent a 600-byte segment at +0.101 s     (the rest of the body follows in the same flight)
```

Exactly one extra round trip: Nagle waiting for an ACK. It can be worse when the other side uses
**delayed ACK**, waiting 40 to 200 ms on Linux before acknowledging in the hope of piggybacking the ACK
on a reply; then a held segment waits for the delayed ACK timer rather than a round trip.
`TCP_QUICKACK` asks the kernel to acknowledge immediately for a while. Most RPC frameworks, proxies and
servers set `TCP_NODELAY` by default, and an application that writes a response in several pieces
should build it and write once (or use `TCP_CORK` to hold and release explicitly).

### Closing, `TIME_WAIT`, and source ports

Each direction closes independently with a FIN, so a connection can be half closed (one side has
finished sending, the other has not). An **RST** aborts immediately: sent by a host with no matching
socket, by an application that closes with unread data, or by middleboxes that have forgotten the
connection.

**The keep-alive race.** A server closing an idle kept-alive connection and a client sending a new
request on it at the same moment is unavoidable: the request arrives at a closed socket and gets an RST.
The client cannot know whether the server processed anything, so only idempotent requests may be retried
automatically. This is the mechanism behind the low-traffic 502s in
[B6](../02-life-of-a-request/06-failures-and-timing.md#2-the-keep-alive-reuse-race).

**An anti-pattern: `SO_LINGER` with a zero timeout.** Some code "avoids `TIME_WAIT`" by setting linger
to 0, which makes `close()` send an RST instead of a FIN. Unsent data is discarded, the peer sees
"connection reset by peer", and the protection `TIME_WAIT` provides is lost. Reuse connections instead.

The side that closes first holds the connection in **`TIME_WAIT`** for 60 seconds on Linux, so a
retransmitted FIN can still be answered and stray segments of the old connection cannot be mistaken
for a new one with the same four-tuple. The cost is that the **source port** cannot be reused for the
same destination for that minute.

The lab narrowed the client's ephemeral port range to 10 ports and made the client close first:

```text
10 of 14 connected; errors: ['[Errno 99] Address not available']
1.5 s later, still tcp_tw_reuse=0:     0 of 3 connected
with tcp_tw_reuse=1:                   3 of 3 connected
```

Ten connections fit, one per port, then `EADDRNOTAVAIL`. With the default range of 28,232 ports that
is about 470 new connections per second to one destination
([B6](../02-life-of-a-request/06-failures-and-timing.md#7-source-port-exhaustion)).
`net.ipv4.tcp_tw_reuse=1` lets a *new outgoing* connection take over a `TIME_WAIT` port when TCP
timestamps on both ends make it safe and the old socket has been in `TIME_WAIT` for at least
`net.ipv4.tcp_tw_reuse_delay` (default 1000 ms; older kernels used whole-second ticks, so reuse could
happen anywhere after 0 to 1 s). The lab's reuse worked 1.5 s after exhaustion; it did not test the
exact threshold. The default (2) enables reuse for loopback only. It does nothing for a server's
listening port, and the long-gone `tcp_tw_recycle` (removed in Linux 4.12) must not be confused with
it: it broke clients behind NAT.

Which side holds `TIME_WAIT` depends on who closes first. An HTTP/1.0 server closes after every
response, so the *server* collects them; a client that closes first collects them on the client. A
load-test client that opens a connection per request runs out of ports long before the server does.
Server-side `TIME_WAIT` sockets on a listening port do not consume the server's ephemeral ports; their
only limit is `net.ipv4.tcp_max_tw_buckets`, beyond which the kernel destroys new `TIME_WAIT` sockets
early and logs "TCP: time wait bucket table overflow".

### Keepalive

TCP keepalive sends empty probes on an idle connection to find out whether the peer is still there.
The defaults in the lab kernel:

```text
keepalive_time=7200 s, intvl=75 s, probes=9
```

So detecting a vanished peer takes 7,200 + 9 x 75 = 7,875 seconds, over two hours, and only for sockets
that enabled `SO_KEEPALIVE` at all. With per-socket settings (`TCP_KEEPIDLE=2`, `TCP_KEEPINTVL=1`,
`TCP_KEEPCNT=3`) the lab's client declared a silently dropped peer dead in **4.6 seconds**
(`[Errno 110] Operation timed out`). Keepalive has two real uses: detecting dead peers on long-lived
connections, and keeping NAT and load-balancer entries alive (an AWS NAT gateway forgets idle flows
after 350 seconds). Both need the idle time tuned below the relevant timeout. Protocols with their own
heartbeats (HTTP/2 PING, gRPC keepalive, database protocol pings) are usually the better place.
Keepalive never fires on a connection that has unacknowledged data outstanding; that case is
`TCP_USER_TIMEOUT`'s job.

**Network namespaces start from defaults.** Most TCP settings in this chapter are per network
namespace, and a new namespace (a container or pod) starts with the kernel's defaults, **not** the
node's tuned values: a node with `tcp_keepalive_time=300` still runs pods at 7200 unless the pod sets
it. Kubernetes allows a few of these as "safe sysctls" in the pod's security context; others must be
allowed explicitly on the kubelet.

## Hands-on

```bash
bash labs/03-networking-fundamentals/run-a11.sh        # needs only Docker; 14 checks
```

Break-it exercises (predict each result first, then change the script or run the commands in an
interactive container; details on the [lab page](../labs/networking-fundamentals.md)):

1. Set `net.ipv4.tcp_slow_start_after_idle=0` on the server, make two requests 2 seconds apart on one
   connection, and compare the second request's time with the default setting.
2. Set `net.ipv4.tcp_abort_on_overflow=1` on the accept-queue server in section 6. What do the five
   waiting clients see now, and how fast?
3. Raise the loss to 10% in section 5 and watch the retransmissions and the latency spread.
4. Set `tcp_syn_linear_timeouts=0` and re-time section 3.

Commands to know:

```bash
ss -tan state time-wait | wc -l            # TIME_WAIT count
ss -tan state close-wait                   # CLOSE_WAIT: application not closing
ss -ltn                                    # listen sockets: Recv-Q queued, Send-Q limit
ss -tin dst 10.1.0.2                       # per-connection rtt, cwnd, retransmits, congestion algorithm
nstat -az TcpRetransSegs TcpExtListenOverflows TcpExtListenDrops TcpExtTCPTimeouts
sysctl net.ipv4.tcp_congestion_control net.ipv4.tcp_syn_retries net.ipv4.tcp_syn_linear_timeouts
sysctl net.ipv4.ip_local_port_range net.ipv4.tcp_tw_reuse net.ipv4.tcp_keepalive_time
tc qdisc add dev eth0 root netem delay 50ms loss 1%   # simulate a bad path (lab only)
tcpdump -ni eth0 'tcp[tcpflags] & (tcp-syn|tcp-fin|tcp-rst) != 0'
```

## How it breaks and how to debug it

A hypothesis tree for "TCP is slow or failing":

```text
Does the connection establish?
├─ No, immediate refusal ........ nothing listening, or a REJECT rule (A10 filters)
├─ No, timeout .................. dropped SYN: firewall, routing, full accept queue, conntrack full
└─ Yes
   ├─ Slow to establish (whole seconds) ... lost SYN/SYN-ACK, accept queue briefly full
   ├─ Slow first byte ...................... server slow, or a held segment (Nagle, delayed ACK)
   ├─ Slow transfer
   │   ├─ retransmissions rising ........... loss on the path → congestion window kept small
   │   ├─ no retransmissions, win 0 seen .. slow receiver application
   │   └─ neither ........................... window-limited: buffers vs bandwidth-delay product,
   │                                          slow start on a fresh or idle connection
   └─ Breaks later
       ├─ reset after idle .................. middlebox forgot the flow
       ├─ hangs for many minutes ............ peer gone, data unacknowledged (tcp_retries2)
       └─ sockets pile up ................... CLOSE_WAIT (our bug) or TIME_WAIT (who closes first)
```

| Symptom | Mechanism | Evidence | Fix | Prevention |
|---|---|---|---|---|
| Connects take an extra 1, 2 or 3 s, no errors | SYN or SYN-ACK lost; or accept queue briefly full | Latency histogram with peaks at whole seconds; `TcpExtListenOverflows` | Find the loss or the slow `accept()` | Alert on listen overflows and retransmits |
| Clients time out connecting, server CPU idle | Accept queue full: application stuck, not accepting | `ss -ltn` Recv-Q at the limit; overflows rising | Unblock the accept loop or add workers | Saturation metrics on the worker pool |
| Thousands of `CLOSE_WAIT` sockets, file descriptors running out | Application never closes connections the peer closed | `ss -tan state close-wait`, grouped by process | Fix the code path that leaks | Connection-leak tests; FD alerts |
| `EADDRNOTAVAIL` / "Cannot assign requested address" | Source ports held in `TIME_WAIT` to one destination | `TIME_WAIT` count; errors only to one destination | Reuse connections; `tcp_tw_reuse=1`; more source IPs | Connection pooling by default |
| Throughput far below bandwidth on a long path | Window-limited: buffers too small for the bandwidth-delay product, or loss | `ss -ti` shows small `cwnd` or `rwnd` limits; retransmit counters | Raise `tcp_rmem`/`tcp_wmem` max; fix loss; consider BBR | Test with realistic RTT |
| Transfer stalls, no retransmissions, sender blocked | Receiver advertises a zero window: slow consumer | Capture shows `win 0` and window probes | Fix the receiving application | Consumer-lag metrics |
| Small request/response adds one RTT, or 40 to 200 ms | Nagle on split writes, worse with delayed ACK | Gap between header and body segments | `TCP_NODELAY`; write responses in one call | Frameworks with `TCP_NODELAY` |
| Connection hangs for ~15 minutes after the peer disappears | Unacknowledged data retransmits until the `tcp_retries2` bound | Socket in `ESTABLISHED` with growing retransmit timer (`ss -to`) | Application timeouts; `TCP_USER_TIMEOUT` | Timeouts on every network call |
| Every transfer to one partner capped near 64 KB per RTT | A middlebox strips the window-scale option | Capture: no `wscale` in the peer's SYN-ACK | Fix or bypass the middlebox | Test throughput across new paths |
| "Connection reset by peer" on close, data lost | `SO_LINGER` 0 used to avoid `TIME_WAIT` | Capture shows RST instead of FIN | Remove it; reuse connections | Code review |
| Resets after idle periods | A NAT or load balancer forgot the flow | RST right after a quiet period | Keepalive below the middlebox idle timeout | Pool idle limits |
| SYN flood; legitimate clients cannot connect | SYN queue full | `TcpExtSyncookiesSent` rising | SYN cookies (on by default), upstream DDoS protection | Edge protection |

## Trade-offs and alternatives

- **CUBIC or BBR?** CUBIC is the safe default inside data centres and is what most peers use. BBR
  helps on long, lossy paths (users on mobile networks, cross-continent transfers) and is widely
  used at the edge. Default: leave CUBIC in the data centre, test BBR for internet-facing servers and
  bulk transfer, and measure fairness on shared links before rolling out.
- **Kernel keepalive or application heartbeats?** Application heartbeats see application liveness, not
  just the kernel; kernel keepalive works for protocols without heartbeats. Use protocol heartbeats
  where they exist, tuned keepalive otherwise.
- **`tcp_tw_reuse`?** Safe for outgoing connections with timestamps on; it treats the symptom.
  Connection reuse fixes the cause. Turn it on for clients that must make many short connections to
  one destination.
- **Raise `somaxconn` and backlogs?** It buys burst tolerance, not capacity. A queue that is always full
  will be full at any size.
- **QUIC instead of TCP.** QUIC moves loss recovery and congestion control into user space per stream,
  avoiding TCP's head-of-line blocking (A14). TCP remains the default between services.

## Production concerns

- **Observability.** Export and alert on `TcpRetransSegs` (rate relative to segments sent),
  `TcpExtListenOverflows`, `TcpExtListenDrops`, `TCPTimeouts`, socket counts by state, and file
  descriptors. node_exporter exposes most of these from `/proc/net/netstat` and `/proc/net/snmp`.
- **Timeouts everywhere.** TCP's own give-up times are minutes to hours. Every network call needs an
  application timeout shorter than the caller's patience.
- **Per-namespace settings.** Most TCP sysctls are per network namespace and new namespaces start at
  kernel defaults, so a node's tuning does not reach its pods (see Keepalive above).
- **Do not tune blind.** Every sysctl in this chapter has a reason to be at its default; change one at
  a time against a measured problem.

## Common misconceptions

- **"SYN retries always back off 1, 2, 4, 8 seconds."** True before Linux 6.5 and on most other
  systems; on 6.5 and later the first five are 1 second apart.
- **"`tcp_max_syn_backlog` sizes the SYN queue."** In current kernels the `listen()` backlog (capped by
  `somaxconn`) bounds both queues; `tcp_max_syn_backlog` matters only with SYN cookies off.
- **"`TIME_WAIT` is a server problem."** It belongs to whichever side closes first.
- **"`CLOSE_WAIT` will clear itself."** It will not; the application must close.
- **"Enabling SO_KEEPALIVE detects dead peers quickly."** With defaults it takes over two hours.
- **"More bandwidth fixes slow transfers."** On a long path the window, not the bandwidth, is often the
  limit.
- **"A reset means the network dropped packets."** A reset means something answered.
- **"`tcp_tw_recycle` fixes port exhaustion."** It was removed in Linux 4.12 because it broke NAT.

## Interview section

### Say it out loud (about 60 seconds)

> TCP turns IP's unreliable packets into a reliable ordered stream. The handshake agrees on starting
> sequence numbers and options: maximum segment size, window scaling, selective acknowledgement and
> timestamps. The server holds new connections in an accept queue until the application accepts them;
> when that queue is full, new SYNs are dropped and clients see delays or timeouts. Every byte is
> acknowledged; lost segments are recovered by fast retransmit or, worst case, a timer that backs off.
> The sender is limited by two windows: the receive window, so the receiver is not overwhelmed, and the
> congestion window, which starts at ten segments and grows each round trip. That is why a new
> connection is slow and a reused one is fast: in my lab the same 200 KB took 600 ms on a new connection
> and 200 ms on a warm one at 100 ms RTT. The side that closes first holds TIME_WAIT for a minute, which
> is how clients run out of source ports, and default keepalives take over two hours to notice a dead
> peer.

### Fundamental

**Q1. Why does TCP need three packets to open a connection, and what is negotiated?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** understanding of sequence numbers, not just the diagram.

**Strong answer.** Each side picks a random initial sequence number and must know the other received
it. The SYN carries the client's, the SYN-ACK acknowledges it and carries the server's, the final ACK
acknowledges the server's. Two packets would leave the server unsure its number arrived. The SYNs also
negotiate options that cannot change later: MSS, window scaling, SACK and timestamps.

**Follow-ups.** *Why random sequence numbers?* So an off-path attacker cannot inject segments into the
connection. *What is a SYN cookie?* When the SYN queue is full, the server encodes the connection state
in its sequence number instead of storing it, and rebuilds it when the ACK arrives. *What do SYN
cookies cost?* Only a few MSS values can be encoded and some options survive only with timestamps, so
those connections may perform worse; and they do nothing for a full accept queue.

**Weak answer:** "SYN, SYN-ACK, ACK" with no reason.

</details>

**Q2. What is the difference between a connection refused and a connection timeout?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** a basic but decisive debugging distinction.

**Strong answer.** Refused means an RST came back: the packet reached a host and nothing was listening,
or something rejected it. It is immediate. A timeout means nothing came back: the packet or its reply
was dropped, typically by a firewall, a security group or a routing problem. In the lab, a closed port
failed in under a millisecond and a filtered port took exactly the client's 3-second timeout.

**Follow-ups.** *What sends an RST besides a closed port?* A firewall `REJECT` with tcp-reset, an
application closing with unread data, a middlebox that lost the connection's state. *Can "refused"
come without an RST?* Yes: an ICMP port-unreachable from a `REJECT` rule gives the same error.

**Weak answer:** "Both mean the server is down."

</details>

### Senior

**Q3. A new service's first requests after each deploy are slow, then it settles. What TCP effects
contribute, and what do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** connecting slow start and connection reuse to a real symptom.

**Strong answer.** Every new connection pays a handshake round trip, a TLS handshake if used, and
starts in slow start with a 10-segment window, so a large response takes several extra round trips. A
fresh pod has empty connection pools, so all of its first requests pay that. In the lab, 200 KB took
600 ms on a new connection and 200 ms on a reused one at 100 ms RTT, and part of the new connection's
cost was the client's receive window, which also starts small. Fixes: pre-warm pools before reporting
ready, keep connections alive with pool idle limits and keepalive intervals **below** the shortest
middlebox idle timeout, disable slow start after idle for long-lived internal connections, and ramp
traffic to new pods gradually.

**Follow-ups.** *Why might a connection used every few seconds still be slow?* Slow start after idle
halves the window for each idle RTO. *How would you see it?* `ss -ti` on the sender shows a small
`cwnd` on fresh connections.

**Weak answer:** "JIT warm-up" alone, with nothing about connections.

</details>

**Q4. Production servers show 30,000 sockets in `CLOSE_WAIT` and are running out of file descriptors.
What is happening?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** reading the state machine to find the guilty party.

**Strong answer.** `CLOSE_WAIT` means the peer has closed its side and our kernel acknowledged it, but
our application has not called `close()` on the socket. The kernel cannot finish the connection
without the application, so these never time out. It is an application bug: a code path that returns
without closing a response body, a client library whose connections are not returned to the pool, or
an exception handler that skips cleanup. I would group `ss -tanp state close-wait` by process and peer
to find which code path, fix it, and in the meantime restart to recover file descriptors.

**Follow-ups.** *How is this different from `TIME_WAIT`?* `TIME_WAIT` is normal and clears after 60
seconds; it belongs to the side that closed first. *Which peer address pattern helps?* If all
`CLOSE_WAIT` sockets point at one upstream, look at the client code for that upstream.

**Weak answer:** "Tune `tcp_fin_timeout`" (it does not affect `CLOSE_WAIT`).

</details>

**Q5. A cross-region database replication link has 1 Gbit/s of bandwidth but replicates at 40 Mbit/s.
Network team says there is no packet loss. Explain.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the bandwidth-delay product.

**Strong answer.** TCP can have at most one window of data in flight per round trip, so throughput is
at most window divided by RTT. At, say, 80 ms RTT, 40 Mbit/s corresponds to about 400 KB in flight.
Filling 1 Gbit/s at 80 ms needs about 10 MB. So something limits the window. First candidates: the
receive buffer maximum (`tcp_rmem`, 128 KB to 32 MB depending on memory), the send buffer (`tcp_wmem`),
or an application that sets its own `SO_RCVBUF` and thereby turns autotuning off. Second, I would not
take "no packet loss" at face value: even 0.01% random loss caps a loss-based algorithm far below
1 Gbit/s on an 80 ms path, and `ss -ti` shows retransmits per connection where interface counters
might not. Third, check the SYN-ACK for a window-scale option: a middlebox that strips it limits the
window to 64 KB, which at 80 ms is about 6.5 Mbit/s. Then raise buffer maximums, fix the loss, or use
parallel streams.

**Follow-ups.** *Would BBR help?* Only if loss is what keeps the window small; it does not raise buffer
limits. *Why does setting SO_RCVBUF hurt?* It fixes the buffer and turns off the kernel's automatic
sizing.

**Weak answer:** "Get more bandwidth."

</details>

### Staff

**Q6. Your company runs a fleet of services that call each other millions of times per minute. Write
the TCP-level standards you would set for every service, and justify each.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning mechanism knowledge into organisation-wide defaults.

**Strong answer.** Five standards. First, connection reuse is mandatory: shared HTTP/2 or keep-alive
pools per destination, because a new connection costs at least one round trip, a TLS handshake and a
cold congestion window, and churn exhausts ports and conntrack tables. Second, idle timeouts ordered
along every path: each receiver keeps idle connections longer than its sender, and every pool's idle
limit sits below the shortest middlebox timeout (NAT, load balancer). Third, explicit timeouts on every
call (connect, request, overall) much shorter than TCP's own give-up times, with retries budgeted.
Retries happen only for idempotent requests, because a reset on a reused connection does not say
whether the server acted. Fourth, `TCP_NODELAY` on request-response protocols, and `TCP_USER_TIMEOUT`
on long-lived connections so that a vanished peer is detected in seconds, not fifteen minutes. Fifth,
observability: retransmit rate, listen overflows, socket states and file descriptors per service,
alerting on `CLOSE_WAIT` growth. I would
implement these in the shared client libraries and the service mesh or gateway configuration rather
than in documents, and leave kernel sysctls at defaults unless a measured problem says otherwise.

**Follow-ups.** *Which one would you check first in an incident review?* Timeout ordering; mismatches
cause the most confusing failures. *Where would you not use keep-alive?* Very low-volume callers where
idle connections cost more than handshakes, and behind middleboxes you cannot configure.

**Weak answer:** a list of sysctls to tune.

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Handshake options | MSS (1460 on 1500 MTU), window scale, SACK, timestamps |
| Accept queue | min(backlog, `somaxconn` = 4096); full → new SYNs dropped, `ListenOverflows` |
| Initial RTO / min RTO | 1 s / 200 ms (Linux) |
| SYN retries (Linux 6.5+) | 1,1,1,1,1,2,4... s; 6 retries + 4 linear = 10; connect gives up ~131 s. Older: 1,2,4,8 |
| Established give-up | `tcp_retries2` = 15 → modelled 924.6 s lower bound; `TCP_USER_TIMEOUT` per socket |
| Delayed ACK | 40 to 200 ms on Linux; `TCP_QUICKACK` |
| Payload per segment | 1448 bytes with timestamps on a 1500 MTU |
| Initial cwnd | 10 segments; ~doubles per RTT in slow start |
| Throughput ceiling | window / RTT; 1 Gbit/s at 100 ms needs ~12.5 MB in flight |
| `TIME_WAIT` | 60 s, on the side that closes first; `tcp_tw_reuse` 0/1/2 (default 2 = loopback) |
| `CLOSE_WAIT` | Application has not closed; steady growth is a bug |
| Keepalive defaults | 7200 s idle, 75 s interval, 9 probes = 7875 s |
| Default congestion control | CUBIC; BBR optional |
| Nagle | Holds small writes while data is unacknowledged; `TCP_NODELAY` disables |

```bash
ss -tan state time-wait | wc -l ; ss -tan state close-wait ; ss -ltn ; ss -tin dst IP
nstat -az TcpRetransSegs TcpExtListenOverflows ; tcpdump 'tcp[tcpflags] & (tcp-syn|tcp-rst) != 0'
```

## Self-check

<details markdown="1"><summary>1. A server has 5,000 sockets in TIME_WAIT. Is that a problem?</summary>

Usually not: it means the server closes connections first and they clear after 60 seconds. Server-side
`TIME_WAIT` sockets on the listening port do not consume ephemeral ports. It matters if their number
approaches `tcp_max_tw_buckets` (the kernel then drops them early and logs an overflow), or if it shows
the server closing connections that clients wanted to reuse (HTTP/1.0 style).

</details>

<details markdown="1"><summary>2. In the lab, a 200 KB response took three round trips after the first byte with a large client receive buffer, and four with the default one. Explain both numbers.</summary>

Slow start: the first flight of 10 segments arrives with the first byte, then flights of 20, 40 and 80
deliver the rest of the ~142 segments, three more round trips. With the default 128 KB receive buffer
the client advertised only 64 to 95 KB, so for one round trip the receive window, not the congestion
window, limited the flight, adding a fourth.

</details>

<details markdown="1"><summary>3. Clients connecting to a busy server see connect timeouts while the server's CPU is idle. What do you check?</summary>

The listen socket's accept queue (`ss -ltn`: Recv-Q at the limit) and `TcpExtListenOverflows`. The
application is not calling `accept()` fast enough, often a blocked event loop or exhausted workers.

</details>

<details markdown="1"><summary>4. What does `win 0` in a capture tell you?</summary>

The receiver's buffer is full because its application is not reading. The network is not the problem.

</details>

<details markdown="1"><summary>5. How long does a current Linux client wait before its third SYN, and how long on an older kernel?</summary>

Two seconds (1 + 1) with linear SYN timeouts; three seconds (1 + 2) with classic exponential backoff.

</details>

<details markdown="1"><summary>6. Why does turning on SO_KEEPALIVE not stop a NAT gateway from dropping idle connections?</summary>

The default first probe comes after 7200 seconds of idleness; the NAT forgets the flow after 350. The
idle time must be set below the middlebox timeout.

</details>

## Sources

- RFC 9293, Transmission Control Protocol. <https://www.rfc-editor.org/rfc/rfc9293>
- RFC 6298, Computing TCP's Retransmission Timer. <https://www.rfc-editor.org/rfc/rfc6298>
- RFC 5681, TCP Congestion Control. <https://www.rfc-editor.org/rfc/rfc5681>
- RFC 6928, Increasing TCP's Initial Window. <https://www.rfc-editor.org/rfc/rfc6928>
- RFC 7323, TCP Extensions for High Performance (window scaling, timestamps). <https://www.rfc-editor.org/rfc/rfc7323>
- RFC 2018, TCP Selective Acknowledgment Options. <https://www.rfc-editor.org/rfc/rfc2018>
- RFC 8985, The RACK-TLP Loss Detection Algorithm for TCP. <https://www.rfc-editor.org/rfc/rfc8985>
- RFC 9438, CUBIC for Fast and Long-Distance Networks. <https://www.rfc-editor.org/rfc/rfc9438>
- RFC 896, Congestion Control in IP/TCP Internetworks (Nagle's algorithm). <https://www.rfc-editor.org/rfc/rfc896>
- Cardwell et al., BBR: Congestion-Based Congestion Control, ACM Queue, 2016. <https://queue.acm.org/detail.cfm?id=3022184>
- Linux kernel IP sysctl documentation (`tcp_syn_retries`, `tcp_syn_linear_timeouts`, `tcp_tw_reuse`, `tcp_keepalive_*`, `tcp_retries2`, `tcp_slow_start_after_idle`). <https://docs.kernel.org/networking/ip-sysctl.html>
