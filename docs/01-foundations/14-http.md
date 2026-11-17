# A14 HTTP/1.1, HTTP/2, HTTP/3 and QUIC

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A11](11-tcp.md), [A13](13-tls-pki.md). [B2](../02-life-of-a-request/02-tcp-tls-http.md#http-on-the-wire)
has the one-table summary; this chapter measures each claim in it and goes into the parts that cause
incidents.

**Progress**

- [ ] I can say what each HTTP version fixed, and what it broke or left unfixed
- [ ] I can predict time to first byte from the round-trip time for each version
- [ ] I ran the lab and can explain every PASS line and the loss table
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check without looking

## Why this exists

Every request a platform serves crosses at least one HTTP hop, usually three or four: browser to CDN,
CDN to load balancer, load balancer to ingress proxy, proxy to the application. Each hop can speak a
different version with different timeouts, and the version decides how many connections exist, how
they are balanced, what one lost packet costs, and how a request fails when a connection dies under
it. Most "random 502" incidents, gRPC load-balancing surprises and "HTTP/3 made it slower" reports are
explained by the mechanisms below.

## Mental model

HTTP itself is simple and has not changed much: a request (method, path, headers, optional body) and
a response (status, headers, body). RFC 9110 defines those **semantics** once for all versions. What
changed between versions is only how the messages travel:

- **HTTP/1.1** writes them as text on a TCP connection, one exchange at a time.
- **HTTP/2** cuts them into binary frames and interleaves many exchanges (streams) on one TCP connection.
- **HTTP/3** does the same on QUIC, a transport over UDP whose streams are independent of each other.

So the questions to ask of any version are: how many round trips before the first byte, how many
requests can be in flight on one connection, and what one lost packet stalls.

The lab, where every number below comes from:

```text
  client 10.6.0.1 ──veth── server 10.6.0.2        netem: 50 ms each way (100 ms round trip)
  curl 8.14.1 (OpenSSL 3.5.7, nghttp2, nghttp3;     nginx 1.26.3: HTTP/1.1 and h2c on :80,
    HTTP/3 on OpenSSL's own QUIC stack, which curl
    still labels experimental)
  nghttp 1.64                                       HTTP/1.1 + HTTP/2 over TLS 1.3 on TCP :443,
                                                    HTTP/3 on UDP :443, Alt-Svc: h3=":443"
```

## How it actually works

### Round trips before the first byte

Measured on new connections, median of five (real output):

```text
  plain-h1  http_version=1.1  connect=0.100726 appconnect=0.000000 ttfb=0.201346
  h1        http_version=1.1  connect=0.100642 appconnect=0.207801 ttfb=0.308651
  h2        http_version=2   connect=0.100485 appconnect=0.202742 ttfb=0.303367
  h3        http_version=3   connect=0.101689 appconnect=0.101926 ttfb=0.203106
```

| Version | Round trips to first byte | Why |
|---|---|---|
| HTTP/1.1, no TLS | 2 | TCP handshake, then request and response |
| HTTP/1.1 or HTTP/2 over TLS 1.3 | 3 | TCP, TLS, then request and response |
| HTTP/3 | 2 | QUIC carries the TLS 1.3 handshake inside its own first exchange |
| Any version, reused connection | 1 | measured: `num_connects=0 ttfb=0.100379` on the second request |

The last row is the important one. A reused connection costs one round trip; a new HTTPS connection
costs three. Connection reuse (keep-alive, connection pools) matters more than the protocol version for
most service-to-service traffic. HTTP/3's saving is one round trip per *new* connection, which matters
most to clients that connect often over long paths: mobile browsers, not pods talking inside a zone.

Reading curl's timers: they are cumulative from the start. For TCP, `time_connect` is the TCP
handshake and `time_appconnect - time_connect` is TLS. For HTTP/3 curl reports both at once (0.102 s),
because QUIC finishes the transport and TLS handshakes together.

### HTTP/1.1: one exchange at a time per connection

On one connection a client sends a request and must wait for the whole response before sending the
next. (Pipelining, sending several requests without waiting, is in the standard but browsers disabled
it: responses must still come back in order, and buggy intermediaries corrupted them.) A slow response
therefore blocks everything behind it on that connection: **head-of-line blocking at the request
level**. The workaround is more connections; browsers open about six per host.

Measured, thirty 10 KB objects over a 100 ms round trip (real output):

```text
  h1-serial                   3.25 s  new connections=1  transfers=30
  h1-parallel6                0.82 s  new connections=7  transfers=30
  h2-multiplexed              0.93 s  new connections=1  transfers=30
  h3-multiplexed              0.42 s  new connections=1  transfers=30
```

Serial HTTP/1.1 is about one round trip per object (30 × 0.1 s plus the handshakes). Parallel
connections cut it to under a second (0.73 to 0.94 s across four runs), at the cost of six or seven TCP
and TLS handshakes and as many sets of server state. (`--parallel-max 6` caps concurrent transfers, not
connections; curl opened a seventh connection in three of four runs, which the lab does not explain.)

**How HTTP/1.1 frames a body**, and why it matters for security: the end of a body is given either by
`Content-Length` or by `Transfer-Encoding: chunked`. If a front proxy and a back-end server disagree
about which one applies (both headers present, or a malformed one), the attacker's leftover bytes are
read by the back end as the start of the *next* request, which may belong to another user. That is
**request smuggling**. Defences: proxies that reject ambiguous messages (modern ones do by default),
the same software or strict parsing on both sides, and HTTP/2 end to end, which has explicit frame
lengths (though translating HTTP/2 back to HTTP/1.1 at a proxy reopens the problem).

### HTTP/2: streams, frames and one connection

HTTP/2 (RFC 9113) splits each message into **frames** (`HEADERS`, `DATA`, and control frames such as
`SETTINGS`, `WINDOW_UPDATE`, `RST_STREAM`, `PING`, `GOAWAY`) tagged with a **stream** ID, and
interleaves the frames of many streams on one TCP connection. In the lab thirty requests ran on one
connection and finished in 0.82 to 0.93 s across four runs, about as fast as six or seven HTTP/1.1
connections. (HTTP/3 took 0.42 s for the same set; why it beat HTTP/2 here but lost on bigger transfers
below is not isolated, V-024.)

What the server tells the client at the start, from nginx's `SETTINGS` frame (real output, see the
[lab](../labs/networking-fundamentals.md)):

```text
[SETTINGS_MAX_CONCURRENT_STREAMS(0x03):128]
[SETTINGS_INITIAL_WINDOW_SIZE(0x04):65536]
[SETTINGS_MAX_FRAME_SIZE(0x05):16777215]
recv WINDOW_UPDATE frame <length=4, flags=0x00, stream_id=0>  (window_size_increment=2147418112)
```

- **Concurrency limit.** `SETTINGS_MAX_CONCURRENT_STREAMS` caps streams in flight per connection:
  nginx allows 128. Requests beyond it queue in the client.
- **Flow control.** Each stream and the connection as a whole have a receive window, 65,535 bytes at
  the start. `SETTINGS_INITIAL_WINDOW_SIZE` changes the starting window of *streams* only; the
  connection window grows only through `WINDOW_UPDATE`. nginx advertised 65,536 bytes per stream (its
  `http2_body_preread_size`: how much request body a client may send before nginx starts reading it and
  opens the window further) and raised its connection window to the maximum, 2^31 − 1. A receiver that does not raise its windows limits
  throughput on long paths exactly like a small TCP window ([A11](11-tcp.md)).
- **Header compression (HPACK, RFC 7541).** Headers are encoded against a static table of 61 common
  entries plus a dynamic table both sides build up during the connection, so a header repeated on the
  next request is sent as a small index. Measured on one connection:

```text
[  0.212] send HEADERS frame <length=43, flags=0x25, stream_id=13>
[  0.212] send HEADERS frame <length=18, flags=0x25, stream_id=15>
```

  (The stream IDs start at 13 because nghttp first creates idle streams 3 to 11 as priority anchors.)
  These are frame lengths; `flags=0x25` includes the PRIORITY flag, so 5 bytes of each are priority
  fields and the header blocks themselves were 38 and 13 bytes. The first request's headers were
  already compressed by the static table and Huffman coding; the second, nearly identical, needed a
  third as many bytes. HPACK avoids general-purpose compression on purpose:
  compressing secrets together with attacker-controlled text leaks them through the compressed size
  (the CRIME attack).
- **Graceful shutdown.** A server sends `GOAWAY` with the last stream ID it will process; the client
  retries later streams on a new connection. Done carefully it is two steps: a first `GOAWAY` with the
  maximum stream ID, a `PING` round trip so requests already in flight arrive, then the final `GOAWAY`.
  Streams above the last stream ID, or refused with `REFUSED_STREAM`, were guaranteed not processed, so
  a client may retry them even if they are `POST`s. Proxies that close HTTP/2 connections without
  `GOAWAY` cause errors on in-flight requests.
- **Server push** let a server send responses before they were requested. It rarely helped, Chrome
  removed it in 2022 and nginx 1.25.1 dropped its `http2_push` directives; use `103 Early Hints`
  instead.
- **Priorities.** The original HTTP/2 priority tree was deprecated in RFC 9113 as poorly implemented;
  RFC 9218 replaced it with a simple `Priority` header and a `PRIORITY_UPDATE` frame for HTTP/2 and
  HTTP/3.

**h2c.** HTTP/2 without TLS has no ALPN to agree on the protocol. The lab shows the consequence:

```text
  --http2 (Upgrade: h2c offered):   http_version=1.1
  --http2-prior-knowledge:          http_version=2
```

nginx ignored the HTTP/1.1 `Upgrade: h2c` offer but accepted a client that simply started speaking
HTTP/2 ("prior knowledge"). RFC 9113 deprecated the Upgrade mechanism. Inside clusters, gRPC uses h2c
with prior knowledge; a proxy in between that only speaks HTTP/1.1 breaks it.

**Rapid Reset (CVE-2023-44487).** A client opens a stream and immediately cancels it with
`RST_STREAM`, over and over. Cancelled streams do not count against the concurrency limit, but the
server has already started work for each, so one connection can generate enormous load; it powered
record-breaking DDoS attacks in 2023. Servers now limit the rate of resets and close abusive connections.

**What HTTP/2 left unfixed: head-of-line blocking moved down to TCP.** All streams share one TCP byte
stream, which is delivered strictly in order. One lost packet holds back every stream behind it until
the retransmission arrives, and the loss also shrinks the congestion window of the only connection
(to 0.7 times with Linux's default CUBIC, to half with Reno; once per loss event, not per packet).

### HTTP/3 and QUIC

QUIC (RFC 9000, with TLS in RFC 9001 and loss recovery in RFC 9002) is a transport built on UDP and
usually implemented in user space, inside the application or its library (Windows also has an in-kernel
implementation). HTTP/3 (RFC 9114) is HTTP's mapping onto it, with QPACK (RFC 9204) instead
of HPACK because QUIC streams can arrive out of order.

- **Streams are independent at the transport.** A lost packet only stalls the stream whose data it
  carried.
- **One combined handshake**: 2 round trips to first byte in the lab instead of 3, and 0-RTT on
  resumption (replayable, so idempotent requests only, as in [A13](13-tls-pki.md#resumption-and-0-rtt)).
- **Connection IDs** instead of the address-and-port 4-tuple, so a connection survives a client's
  address change (Wi-Fi to mobile) and NAT rebinding.
- **Encrypted almost entirely**, including most of the transport headers, so middleboxes cannot
  interfere and packet captures show little.
- **Anti-amplification.** Until a server has validated the client's address it may send at most three
  times the bytes it received, so a spoofed source address cannot turn it into an amplifier
  ([A12](12-udp-dns.md)). The client pads its first packets to at least 1,200 bytes, which proves the
  path carries datagrams that large and gives the server a big enough budget to send its certificates.

**Discovery and fallback.** A client does not know a server speaks HTTP/3 until told. The usual way is
the `Alt-Svc` response header on an HTTP/1.1 or HTTP/2 response (RFC 7838); a DNS `HTTPS` record
(RFC 9460) can advertise it before the first connection. In the lab:

```text
alt-svc: h3=":443"; ma=60
  request 1: http_version=2
  request 2: http_version=3
```

The first request used HTTP/2 and learned the alternative; the next went straight to HTTP/3. `ma` is
how many seconds the client may remember it. If UDP 443 is blocked, browsers race or fall back to TCP,
so a broken HTTP/3 path usually appears as *slower* first connections rather than errors.

### Under packet loss: what the lab actually showed

Thirty 100 KB objects (3 MB), all at once, without loss and then with 2% random loss each way (real
output from the final run; loss is random, so the numbers vary between runs):

```text
  no loss:
  h1.1 x6 connections            all done   0.61 s  median object   0.10 s  new connections=7
  h2 one connection              all done   1.32 s  median object   1.22 s  new connections=1
  h3 one connection              all done   2.12 s  median object   1.72 s  new connections=1
  2% loss each way, run 1:
  h1.1 x6 connections            all done   1.62 s  median object   0.20 s  new connections=6
  h2 one connection              all done  15.25 s  median object  10.96 s  new connections=1
  h3 one connection              all done   2.83 s  median object   2.43 s  new connections=1
  2% loss each way, run 2:
  h1.1 x6 connections            all done   2.05 s  median object   0.20 s  new connections=6
  h2 one connection              all done  22.56 s  median object  17.23 s  new connections=1
  h3 one connection              all done   2.88 s  median object   2.62 s  new connections=1
  2% loss each way, run 3:
  h1.1 x6 connections            all done   0.92 s  median object   0.20 s  new connections=6
  h2 one connection              all done  13.07 s  median object   9.45 s  new connections=1
  h3 one connection              all done   2.93 s  median object   2.43 s  new connections=1
```

Across all nine loss runs in three lab passes: HTTP/1.1 with six connections 0.8 to 3.1 s, one HTTP/2
connection 5.9 to 22.6 s, HTTP/3 2.4 to 2.9 s. Without loss: 0.61 s, 1.3 to 1.7 s and 2.1 to 2.5 s.

What this does and does not show:

- **One TCP connection collapsed under loss**: HTTP/2 went from about 1.5 s to between 5.9 and 22.6 s. TCP
  treats every loss as congestion and cuts the window of its only connection; with 2% loss the window
  never grows large. The textbook estimate for one Reno-style connection (rate ≈ segment size ÷ RTT ×
  1.22 ÷ √loss, the Mathis formula) gives about 125 KB/s here; HTTP/2 managed 130 to 500 KB/s (3 MB in 6 to 23 s), the same order,
  since CUBIC with SACK recovers better than Reno
  ([A11](11-tcp.md)). Six HTTP/1.1 connections suffered far less (0.8 to 3.1 s): each loss shrinks only
  one of six windows, they started with six initial windows, and each 500 KB share finishes mostly in
  slow start. This is the effect behind "HTTP/2 can be worse than
  HTTP/1.1 on lossy mobile links".
- **HTTP/3 barely changed with loss** (2.1 to 2.5 s without, 2.4 to 2.9 s with), but was *slower*
  than HTTP/2 without loss. Both ends are suspects. nginx's QUIC code used NewReno congestion control
  until 1.27.5, whose release notes say it "reduced congestion algorithm aggressiveness", so 1.26's
  indifference to loss is more likely an implementation artefact than an HTTP/3 property; its
  per-stream buffer (`http3_stream_buffer_size`, 64k by default) may cap bulk throughput. The client
  ran HTTP/3 on OpenSSL's QUIC stack, which curl still calls experimental. So this lab does not isolate
  head-of-line blocking, and it shows why "HTTP/3 is faster" is a claim to measure on your own stack,
  not to assume. (Open question V-024 in `VERIFY.md`.)

### Idle connections and the stale-connection race

Every HTTP hop keeps idle connections open for reuse, and each side has its own idle timeout. When
the server's is shorter, it closes a connection that the client still considers usable. In the lab
(nginx `keepalive_timeout 5s`, a Python client that waited 6 s; `200 11` is the status and HTTP/1.1):

```text
  first request: 200 11
  second request after 6 s: RemoteDisconnected Remote end closed connection without response
```

The client wrote its request into a connection the server had already closed. Here the gap was
obvious; in production the close and the next request cross in flight, a few times a day per pair of
hosts, and the result is a reset or a `502` from the proxy in front. The rule: **the side that sends
requests must time out idle connections before the side that receives them**: the load balancer's
idle timeout shorter than the backend's keep-alive, the client pool's idle time shorter than the
server's. (Idempotent requests can also be retried safely on a new connection; RFC 9110 allows a client
to retry them automatically. Non-idempotent ones, such as `POST`, cannot be retried blindly.)

### What breaks when a proxy translates between versions

- **Hop-by-hop headers.** `Connection`, `Keep-Alive`, `Transfer-Encoding`, `Upgrade` and any header
  named in `Connection` describe one hop only and must not be forwarded (RFC 9110). HTTP/2 and HTTP/3
  forbid them outright: a request carrying one is malformed. A proxy that copies them from an HTTP/1.1
  side to an HTTP/2 side produces protocol errors.
- **WebSockets.** They start with an HTTP/1.1 `Upgrade`. Over HTTP/2 and HTTP/3 they need extended
  `CONNECT` (RFC 8441 and RFC 9220), which both the proxy and the backend must support, so a proxy
  that speaks HTTP/2 upstream breaks WebSockets unless it handles this.
- **QUIC on servers.** Throughput depends on UDP segmentation offload (GSO/GRO) and larger socket
  buffers (`net.core.rmem_max`, `wmem_max`); a server that restarts must answer stray packets with a
  stateless reset so clients stop waiting.

### Status codes a platform engineer must read correctly

| Code | Who usually generated it | Meaning for debugging |
|---|---|---|
| `502 Bad Gateway` | a proxy | The upstream connection failed or returned something invalid: refused, reset, closed early, malformed |
| `503 Service Unavailable` | a proxy or the app | No healthy upstream, overload, or a deliberate rejection; `Retry-After` may say when to retry |
| `504 Gateway Timeout` | a proxy | A proxy timeout fired: usually the upstream took the request and did not answer in time, but nginx also returns 504 when connecting to the upstream times out (`proxy_connect_timeout`) |
| `499` (nginx only) | nginx's log | The *client* closed the connection before nginx answered: the client's timeout is shorter than yours |
| `421 Misdirected Request` | a server | A reused HTTP/2 connection reached a server that does not serve that host name |
| `429 Too Many Requests` | a rate limiter | Back off; respect `Retry-After` |

Always ask *which hop* produced a status. The access log of each proxy, with upstream address, upstream
status and upstream time, answers it.

## Hands-on

```bash
bash labs/03-networking-fundamentals/run-a14.sh     # builds handbook-http-lab:1 once (Debian, nginx, curl)
```

Commands to know:

```bash
curl -s -o /dev/null -w 'v=%{http_version} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} total=%{time_total} new=%{num_connects}\n' https://H/
curl --http2 -v https://H/ 2>&1 | grep -iE 'ALPN|using HTTP'       # which protocol was negotiated
curl --http3-only -sI https://H/                                    # HTTP/3 only (needs a curl built with it)
curl -sI https://H/ | grep -i alt-svc                               # does the server advertise HTTP/3?
dig +short H HTTPS                                                  # HTTPS DNS record (alpn, hints)
nghttp -nv https://H/                                               # HTTP/2 frames, SETTINGS, HEADERS sizes
curl --parallel --parallel-max 30 -o '/tmp/#1' 'https://H/obj/[1-30]'  # many requests, multiplexed
```

Break-it exercises (predict first; details on the [lab page](../labs/networking-fundamentals.md)):

1. Set `http2_max_concurrent_streams 4;` in nginx and repeat the thirty-object test over HTTP/2.
2. Block UDP 443 on the server (`iptables -A INPUT -p udp --dport 443 -j DROP`) and repeat the
   Alt-Svc test. What does the second request do, and how long does it take?
3. Set `keepalive_timeout 0;` and repeat the reuse test. What happens to `num_connects`?
4. Raise the loss to 5% and repeat section 8. Which version degrades most?

## How it breaks and how to debug it

Debug in this order: **which hop** returned the error (each proxy's access log), **which protocol**
each hop negotiated, **timeouts** on both sides of each hop, then **connection counts and reuse**.

| Symptom | Mechanism | Evidence | Fix | Prevention |
|---|---|---|---|---|
| Occasional 502 or reset, more at low traffic | Upstream closed an idle connection the proxy reused | 502 with zero upstream bytes; upstream keep-alive shorter than proxy idle timeout | Upstream keep-alive longer than the proxy's idle timeout | Audit idle timeouts on every hop |
| 504 after exactly N seconds | Proxy timeout shorter than the slow request | Upstream time equals the timeout | Raise for that route, or make the work asynchronous | Timeouts set per route with a budget |
| Many `499` in nginx logs | Clients give up first | Request time equals the client's timeout | Fix the slowness or align timeouts | Client timeouts above server p99 |
| One backend overloaded after scaling out | HTTP/2 or gRPC connections are long-lived; layer-4 balancing pins them | Connections per backend uneven; new pods idle | Layer-7 (per-request) balancing, client-side balancing, or a maximum connection age | Request-level metrics per backend |
| gRPC fails through a proxy | The hop downgraded to HTTP/1.1 (no `h2` in ALPN, or h2c not enabled) | Proxy logs HTTP/1.1; gRPC status "unavailable" | Enable HTTP/2 to the upstream | Protocol tests through every proxy |
| Mobile users slower after enabling HTTP/2 | One connection under loss | Higher tail latency on lossy networks | HTTP/3 for clients, or keep HTTP/1.1 fallback | Measure by network type |
| HTTP/3 enabled, no clients use it | UDP 443 blocked, or no `Alt-Svc` / HTTPS record | `curl --http3-only` fails; header missing | Open UDP 443 end to end; advertise | Synthetic HTTP/3 checks |
| Requests appear for the wrong user | Request smuggling between proxy and server | Mismatched `Content-Length` and `Transfer-Encoding` handling | Reject ambiguous requests; patch | Same parser rules on every hop |
| Server CPU high from a few connections | HTTP/2 Rapid Reset or stream abuse | Many `RST_STREAM` per connection | Patched server with reset limits | Keep proxies patched; per-connection limits |
| `421 Misdirected Request` | Browser reused an HTTP/2 connection for another host on the same certificate and IP | Host differs from the connection's original | Serve both names on that server, or separate certificates or IPs | Know which names share certificates |

## Trade-offs and alternatives

- **Which version between services.** HTTP/1.1 with connection pooling is simple and balances well per
  request; HTTP/2 gives multiplexing and is required by gRPC, at the cost of long-lived connections that
  layer-4 balancers pin. Default inside a cluster: HTTP/2 where the client library supports it, behind a
  layer-7 proxy or client-side balancing.
- **HTTP/3 at the edge.** Helps clients on long, lossy or changing paths (mobile), costs more server
  CPU per byte, needs UDP 443 through every firewall and connection-ID-aware layer-4 balancing. Default:
  enable it at the CDN or edge, which already handles it; rarely worth it inside a data centre.
- **More connections or more streams.** More connections spread loss and load across backends; more
  streams save handshakes and memory. Default: a small pool of HTTP/2 connections per client and backend
  set, with a maximum connection age.
- **Retries.** Automatic retries hide transient failures but multiply load during outages. Default:
  retry idempotent requests once on a new connection, with a budget and jittered back-off.

## Production concerns

- **Timeouts on every hop**, written down: client, CDN, load balancer, proxy, application, each idle
  and each request timeout, with the sender's idle timeout shorter than the receiver's.
- **Connection limits and draining**: `GOAWAY` on shutdown, maximum connection age so long-lived HTTP/2
  connections rebalance, limits on concurrent streams and reset rates.
- **Observability**: per-hop access logs with upstream status, upstream time and protocol version;
  metrics on connection reuse.
- **Header and body size limits** consistent across hops; a smaller limit on an inner proxy gives
  confusing `400` or `431` errors.

## Common misconceptions

- **"HTTP/2 is always faster."** It saves handshakes and helps with many small requests; on one lossy
  connection it can be slower than several HTTP/1.1 connections (the lab: 5.9 to 22.6 s against 0.8 to
  3.1 s).
- **"HTTP/3 is always faster."** It saves a round trip on new connections and avoids TCP head-of-line
  blocking, but throughput depends on the implementation (the lab's nginx was slower without loss).
- **"HTTP/2 removed head-of-line blocking."** It removed it at the request level and moved it to TCP.
- **"A layer-4 load balancer balances requests."** It balances connections.
- **"Keep-alive is a server setting."** Both sides have idle timeouts; the mismatch is the bug.
- **"502 means the application crashed."** It means a proxy could not get a valid response; the cause is
  often a connection problem, not the application.

## Interview section

### Say it out loud (about 60 seconds)

> HTTP's semantics are the same in every version; what changes is transport. HTTP/1.1 runs one request
> at a time per TCP connection, so clients open several connections, and a new HTTPS connection costs
> three round trips before the first byte. HTTP/2 multiplexes many streams over one TCP connection with
> binary frames, header compression and flow control, which saves handshakes, but one lost packet
> stalls every stream and shrinks the only congestion window, so on lossy links it can lose to several
> HTTP/1.1 connections. HTTP/3 runs on QUIC over UDP: streams are independent, the transport and TLS
> handshakes are combined into one round trip, and connections survive address changes. Clients find it
> through Alt-Svc or a DNS HTTPS record and fall back to TCP if UDP is blocked. Operationally, the
> things that bite are idle-timeout mismatches between hops, long-lived HTTP/2 connections pinned by
> layer-4 balancers, and proxies that downgrade gRPC to HTTP/1.1.

### Fundamental

**Q1. How many round trips before the first response byte for HTTPS over HTTP/2, and over HTTP/3?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** knowing where latency comes from.

**Strong answer.** Over HTTP/2: one for the TCP handshake, one for TLS 1.3, one for the request and
response, so three. Over HTTP/3: QUIC combines the transport and TLS handshakes, so two. On a reused
connection it is one either way, which is why connection reuse matters more than the version for most
internal traffic. I measured exactly that on a 100 ms path: 0.30 s, 0.20 s, and 0.10 s reused.

**Follow-ups.** *And TLS 1.2?* One more. *0-RTT?* A resumed QUIC or TLS 1.3 connection can send the
request with the handshake, for idempotent requests only.

**Weak answer:** "HTTP/3 is faster because it uses UDP."

</details>

**Q2. What is head-of-line blocking, and how does each HTTP version handle it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** precision about which layer blocks.

**Strong answer.** Work stuck behind other work on the same connection. In HTTP/1.1 it is at the
request level: a slow response blocks the requests behind it, so clients open more connections. HTTP/2
multiplexes requests, which removes that, but all streams share one TCP byte stream delivered in order,
so a lost packet stalls all of them until it is retransmitted. HTTP/3 uses QUIC streams that are
independent at the transport, so a loss stalls only the stream it belongs to.

**Follow-ups.** *Does QUIC remove all of it?* Within one stream data is still in order, and congestion
control is per connection, so loss still slows the whole connection down.

**Weak answer:** "HTTP/2 fixed head-of-line blocking."

</details>

### Senior

**Q3. You moved service-to-service traffic to gRPC and now one backend pod is overloaded while new pods
get nothing. Why, and what do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** HTTP/2 connection behaviour meeting load balancing.

**Strong answer.** gRPC runs on HTTP/2, so each client opens one long-lived connection and sends every
request down it. A Kubernetes Service (kube-proxy) or any layer-4 balancer picks a backend per
*connection*, so each client stays pinned to whichever pod it first reached, and pods added later
receive no traffic until clients reconnect. Fixes: per-request balancing in a layer-7 proxy or mesh,
client-side balancing (gRPC's balancer over a headless Service's DNS, with the `round_robin` policy set
in the service config, because the default `pick_first` uses one address), or a maximum connection age
on the server (grpc-go `keepalive.ServerParameters{MaxConnectionAge}`, C-core
`GRPC_ARG_MAX_CONNECTION_AGE_MS`, Java `maxConnectionAge`) so clients reconnect, re-resolve DNS and
rebalance periodically. I would also
check the client pool size, since one connection per client also caps concurrency at the server's
stream limit.

**Follow-ups.** *Why not just more connections?* It helps but still balances per connection; a maximum
age is what makes new pods receive traffic. *What does the server send when it closes for age?*
`GOAWAY`, so in-flight requests finish and new ones move.

**Weak answer:** "Add more replicas."

</details>

**Q4. After moving behind a new load balancer, a few requests per hour fail with 502. Nothing else is
wrong. Walk me through it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the idle-timeout race and evidence-driven debugging.

**Strong answer.** Rare 502s with healthy backends point at connections, not the application. The
classic cause is the backend closing an idle keep-alive connection at the moment the balancer reuses
it: the request hits a closed socket and the balancer returns 502. I would check the balancer's log for
the upstream status and time (a 502 with no upstream response and near-zero time), then compare idle
timeouts: the backend's keep-alive must be longer than the balancer's idle timeout. In a lab with
nginx's keep-alive at 5 s, a client reusing a connection after 6 s got "remote end closed connection
without response". The fix is raising the backend's keep-alive above the balancer's idle timeout, and
checking every hop the same way.

**Follow-ups.** *Why more at low traffic?* Connections sit idle long enough to hit the timeout.
*Can retries hide it?* For idempotent requests, yes, but fix the timeouts.

**Weak answer:** "The backend is flaky; add retries."

</details>

### Staff

**Q5. Should we enable HTTP/3, and where?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** judgment that weighs user benefit against operational cost.

**Strong answer.** HTTP/3 helps users on long, lossy or changing networks: one round trip less per new
connection, no TCP head-of-line blocking, and connection migration. It costs more CPU per byte than
kernel TCP, needs UDP 443 open through every firewall, and needs layer-4 balancing that routes by QUIC
connection ID, not by address, or connections break when clients move. So I would enable it at the edge,
usually the CDN, which already runs it, advertise it with Alt-Svc and an HTTPS DNS record, and measure
real-user latency by network type before and after, because the gain depends on the implementation: in
a lab I saw HTTP/3 faster on many small objects and slower than HTTP/2 on bulk transfer. Inside the data
centre, with short paths and little loss, I would keep HTTP/2 or HTTP/1.1.

**Follow-ups.** *What breaks if UDP is blocked?* Clients fall back to TCP; it shows up as slower first
connections, not errors, so monitor HTTP/3 usage. *Observability?* Packet captures show little; rely on
qlog or endpoint metrics.

**Weak answer:** "Yes, it is the newest version."

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Round trips to first byte (measured, 100 ms RTT) | h1 plain 0.20 s (2); h1/h2 + TLS 1.3 0.30 to 0.31 s (3); h3 0.20 s (2); reused 0.10 s (1) |
| 30 × 10 KB | h1 serial 3.24 to 3.26 s; h1 ×6 0.73 to 0.94 s (6 or 7 connections); h2 0.82 to 0.93 s (1); h3 0.42 s (1) |
| 30 × 100 KB, 2% loss | h1 ×6 0.8 to 3.1 s; h2 one connection 5.9 to 22.6 s; h3 2.4 to 2.9 s (nginx 1.26 artefact likely) |
| nginx 1.26 HTTP/2 SETTINGS | 128 concurrent streams; stream window 65,536; connection window max |
| HPACK | second similar request: 13-byte header block instead of 38 (frames 18 vs 43) |
| HTTP/2 frames | HEADERS, DATA, SETTINGS, WINDOW_UPDATE, RST_STREAM, PING, GOAWAY |
| h2c | no ALPN; prior knowledge works, `Upgrade: h2c` deprecated and ignored by nginx |
| HTTP/3 discovery | `Alt-Svc: h3=":443"; ma=…` or DNS HTTPS record; falls back to TCP |
| Idle timeouts | sender's idle timeout < receiver's keep-alive, on every hop |
| 502 / 504 / 499 | upstream failed / upstream too slow / client gave up (nginx) |
| RFCs | 9110 semantics, 9112 HTTP/1.1, 9113 HTTP/2, 9114 HTTP/3, 9000 QUIC, 7541 HPACK, 9204 QPACK |

## Self-check

<details markdown="1"><summary>1. Why did HTTP/3 reach the first byte one round trip sooner in the lab?</summary>

QUIC carries the TLS 1.3 handshake inside its own handshake, so transport and encryption are set up in
one round trip instead of TCP's one plus TLS's one.

</details>

<details markdown="1"><summary>2. Why did one HTTP/2 connection do worse than six HTTP/1.1 connections under 2% loss?</summary>

All streams shared one TCP connection: every loss stalled all of them and shrank the only congestion
window. With six connections each loss affected one window out of six, and the six started with six
initial windows.

</details>

<details markdown="1"><summary>3. Why did the second request in the HPACK test need fewer header bytes?</summary>

Both sides keep a dynamic table of headers sent earlier on the connection; repeated headers are sent as
small table indexes.

</details>

<details markdown="1"><summary>4. Which side's idle timeout must be shorter, and why?</summary>

The side that sends requests (the client or proxy). Otherwise the receiver may close a connection at
the moment the sender reuses it, and the request fails.

</details>

<details markdown="1"><summary>5. Why can a Kubernetes Service not balance gRPC traffic evenly?</summary>

It balances connections, and gRPC sends all requests on one long-lived HTTP/2 connection per client.

</details>

<details markdown="1"><summary>6. A proxy returns 504. What do you know, and what do you not know?</summary>

A proxy timeout fired: usually while waiting for the response, sometimes while connecting (nginx
`proxy_connect_timeout`). You do not know whether the upstream received and finished the work later;
for non-idempotent requests it may have.

</details>

## Sources

- RFC 9110, HTTP Semantics. <https://www.rfc-editor.org/rfc/rfc9110>
- RFC 9112, HTTP/1.1. <https://www.rfc-editor.org/rfc/rfc9112>
- RFC 9113, HTTP/2. <https://www.rfc-editor.org/rfc/rfc9113>
- RFC 9114, HTTP/3. <https://www.rfc-editor.org/rfc/rfc9114>
- RFC 9000, 9001, 9002, QUIC transport, TLS and recovery. <https://www.rfc-editor.org/rfc/rfc9000>
- RFC 7541, HPACK; RFC 9204, QPACK. <https://www.rfc-editor.org/rfc/rfc7541>
- RFC 7838, HTTP Alternative Services; RFC 9460, SVCB and HTTPS records. <https://www.rfc-editor.org/rfc/rfc9460>
- RFC 9218, Extensible Prioritization Scheme for HTTP. <https://www.rfc-editor.org/rfc/rfc9218>
- RFC 8441 and RFC 9220, WebSockets over HTTP/2 and HTTP/3. <https://www.rfc-editor.org/rfc/rfc8441>
- RFC 9438, CUBIC. <https://www.rfc-editor.org/rfc/rfc9438>
- nginx blog, Congestion control enhancements for QUIC. <https://blog.nginx.org/blog/congestion-control-enhancements-for-quic>
- curl, HTTP/3 backends. <https://github.com/curl/curl/blob/curl-8_14_1/docs/HTTP3.md>
- gRPC load balancing. <https://github.com/grpc/grpc/blob/master/doc/load-balancing.md>
- CVE-2023-44487, HTTP/2 Rapid Reset. <https://nvd.nist.gov/vuln/detail/CVE-2023-44487>
- nginx documentation: `ngx_http_v2_module`, `ngx_http_v3_module`, `keepalive_timeout`. <https://nginx.org/en/docs/>
- curl `--write-out` variables. <https://curl.se/docs/manpage.html#-w>
