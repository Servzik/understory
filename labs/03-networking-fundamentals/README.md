# Lab: networking fundamentals with network namespaces

**Status: tested.** Part A10 (`run-a10.sh`, 11 checks), part A11 (`run-a11.sh`, 14 checks) part A12
(`run-a12.sh`, 15 checks) part A13 (`run-a13.sh`, 12 checks) part A14 (`run-a14.sh`, 7 checks) part A15 (`run-a15.sh`, 9 checks) part A16 (`run-a16.sh`, 7 checks) part A17 (`run-a17.sh`, 9 checks) and part A18 (`run-a18.sh`, 7 checks) ran end to end on 2026-11-17 with every check passing (Docker Desktop 29.9.3,
WSL2 kernel 6.18; A10, A11 and A13 in `nicolaka/netshoot:v0.9` with iptables 1.8.9 legacy and OpenSSL 3.0.8, A12 in a locally
built Debian 13 image with BIND 9.20.30, Unbound 1.26.2 and glibc 2.41; A14 in a second local Debian 13
image with nginx 1.26.3, curl 8.14.1 (OpenSSL 3.5.7, nghttp3; HTTP/3 on OpenSSL's QUIC stack, which curl
labels experimental) and nghttp 1.64; A15 in a third local Debian 13 image with HAProxy 3.0.11 and nginx 1.26.3; A16 in a fourth with
wireguard-tools, nftables 1.1.3 and conntrack-tools, using the host kernel's WireGuard module; A17 in a fifth with tcpdump 4.99.5 and tshark 4.4.19). Every part from A10 to A18 is here. **Time:** 30 minutes per part to run and read; double that with the break-it exercises.
**Teaches:** A10 to A18.

## Goal

Build a small network out of Linux network namespaces and watch each mechanism from chapter A10 work
and fail: CIDR arithmetic, ARP, the routing decision and longest-prefix match, IP forwarding,
masquerade (SNAT), port forwarding (DNAT), duplicate addresses and asymmetric routing.

## Prerequisites

Docker. Nothing else: everything runs inside one throwaway privileged container, so your own
machine's network configuration is never touched.

## Topology

```text
  client1 10.0.1.10 ─┐                           ┌─ server 10.0.2.20 (HTTP :8080)
                     ├─ br-lan ── router ────────┤
  client2 10.0.1.11 ─┘  10.0.1.1   10.0.2.1      └─
                                   192.0.2.1 ─── inet 192.0.2.254
                                                  service 198.51.100.7:8080
```

`inet` plays the internet: it only knows `192.0.2.0/24`, so it cannot answer private addresses unless
the router translates them. All addresses come from documentation or private ranges.

## Run it

```bash
bash labs/03-networking-fundamentals/run-a10.sh
```

The script is `a10-routing-nat.sh`; `run-a10.sh` starts the container and runs it. Each section prints
real command output and PASS or FAIL lines. The run ends with `passed: 11  failed: 0`.

## What each section shows (with excerpts from the tested run)

| Section | You should see |
|---|---|
| 1. CIDR arithmetic | `10.0.1.96/27`: 32 addresses, usable `.97` to `.126`, broadcast `.127` |
| 2. ARP | `d6:1b:... > ff:ff:ff:ff:ff:ff ... Request who-has 10.0.1.1 tell 10.0.1.10`, a unicast reply, and the **same request captured by client2**, which was not involved |
| 3. Routing decision | `10.0.1.11 dev eth0` (on-link) vs `10.0.2.20 via 10.0.1.1` (gateway); a blackhole `/8` loses to the connected `/24`; an unused LAN address ends `FAILED` in the neighbour table |
| 4. Forwarding | Server unreachable with `ip_forward=0`, reachable with `1`; traceroute shows one hop; the server sees TTL 63 |
| 5. No NAT | The internet side receives SYNs from `10.0.1.10` (retransmitted after 1 s) and has `Network unreachable` back to it |
| 6. Masquerade | The service logs callers as `192.0.2.1`; conntrack shows original and reply tuples |
| 7. DNAT | The internet reaches the private server through `192.0.2.1:80`; the server logs the real caller |
| 8. Duplicate IP | `arping -D` gets `Unicast reply from 10.0.1.10`; a gratuitous ARP from client2 flips the router's neighbour entry to client2's MAC |
| 9. Asymmetric path | Strict `rp_filter` drops replies that arrive on the "wrong" interface; loose mode passes them; restoring a symmetric path fixes strict mode |

## Break it yourself

The script already breaks sections 4, 5, 8 and 9. To explore further, start an interactive container
and run the script's setup part by hand:

```bash
docker run --rm -it --privileged -v "$PWD/labs/03-networking-fundamentals:/lab:ro" nicolaka/netshoot:v0.9 bash
sed -n '1,/^section "1\./p' /lab/a10-routing-nat.sh | head -n -1 > /tmp/setup.sh && bash /tmp/setup.sh
```

Then try, predicting each result first:

1. Delete client1's default route. What exactly does `curl http://198.51.100.7:8080/` print, and how
   fast?
2. Give client1 the wrong gateway (`10.0.1.99`). Which state does the neighbour entry reach, and what
   error does ping print?
3. Add a more specific route on the router, `10.0.2.0/25 via 192.0.2.254`. Which server addresses
   still work?
4. Remove the masquerade rule while a `curl` loop is running from client1. Do established connections
   keep working? Why (hint: conntrack)?
5. From client1, try `curl http://192.0.2.1/` (the DNAT address). Does hairpin NAT work here? What would
   you add to make it work?

## Part A11: TCP, measured

```bash
bash labs/03-networking-fundamentals/run-a11.sh
```

Two namespaces, `client` 10.1.0.1 and `server` 10.1.0.2, on one veth link; `netem` adds 50 ms of delay
each way (100 ms round trip) and loss where a section needs it. Results from the tested run:

| Section | Measured |
|---|---|
| 1. Handshake | SYN options `mss 1460, sackOK, TS, wscale 10`; the client's `win 63` means 63 x 1024 bytes |
| 2. Refused vs dropped | Closed port: refused in 0 ms. Filtered port: `Connection timeout after 3001 ms` |
| 3. SYN retransmissions | Gaps `[1.02, 1.02, 1.02, 1.02, 1.02, 2.02]` s with `tcp_syn_linear_timeouts = 4` |
| 4. Slow start and reuse | Sender's cwnd 10, 20, 40, 80, 146 at 100 ms intervals. 200 KB: 0.603 s on a new connection (4 round trips after the first byte), 0.503 s (3 round trips) when the client's receive buffer is raised to 1 MB; 0.201 s on a reused connection. Ignore the first cwnd sample if it shows a large value: it belongs to the previous connection |
| 5. Loss | 3% loss each way: 200 KB took 0.71 to 1.43 s instead of 0.60 s across runs; 2 to 5 segments retransmitted |
| 6. Accept queue | Backlog 2, no `accept()`: 3 connected, 5 timed out; `Recv-Q 3`, `Send-Q 2`; 35 listen overflows |
| 7. TIME_WAIT | 10 ports allowed 10 connections, then `[Errno 99] Address not available`; `tcp_tw_reuse=1` recovered after 1.5 s |
| 8. Zero window | A receiver that stops reading advertises `win 0` |
| 9. Keepalive | Idle 2 s, 3 probes 1 s apart: dead peer detected in 4.6 s; defaults would take 7,875 s |
| 10. Nagle | Server without `TCP_NODELAY`: 2 KB in 0.304 s, the body sent 101 ms after the 202-byte header segment; with `TCP_NODELAY`: 0.203 s |

Break it further (predict first): raise the loss to 10% and time the 200 KB download; set
`net.ipv4.tcp_slow_start_after_idle=0` and compare two requests 2 s apart on one connection; give the
accept-queue server a backlog of 128 and repeat section 6; set `tcp_syn_linear_timeouts` to 0 and
re-time section 3.

## Part A12: UDP and DNS, offline

```bash
bash labs/03-networking-fundamentals/run-a12.sh     # builds handbook-dns-lab:1 once (Debian, BIND, Unbound)
```

Three namespaces on a bridge: `auth` (BIND 9.20, authoritative for `lab.test`, recursion off),
`resolver` (Unbound 1.26, recursive and caching, sending `lab.test` questions to `auth`) and `client`
(glibc 2.41 stub resolver configured through `/etc/netns/client/resolv.conf`). Results from the tested
run (15 checks):

| Section | Measured |
|---|---|
| 1. Authoritative | `flags: qr aa`, TTL 60 |
| 2. Cache | Through the resolver `qr rd ra`, TTL 60 then 57 three seconds later, 0 ms query time |
| 3. Stale after a change | Resolver kept the old `www` (TTL 60) after the source changed; a 5-second record updated within 6 s |
| 4. Negative caching | NXDOMAIN kept for 20.4 s after the name was created (SOA negative TTL 20) |
| 5. NODATA vs NXDOMAIN | AAAA for an A-only name: `NOERROR`, 0 answers; missing name: `NXDOMAIN` |
| 6. Search path | `ndots:5`: three queries for `www.lab.test`; `ndots:1`: one. With `ndots:1`, `nope.lab.test` (NXDOMAIN) still tried both search domains; `api.partner.test` (SERVFAIL, outside the lab) was asked twice, then the search domains: glibc retries SERVFAIL |
| 7. Dead first nameserver | Silent: 5.01 s. Address nobody owns on the subnet: 3.07 s (ARP gives up). ICMP refusal: 0.00 s. Silent with `timeout:1`: 1.01 s |
| 8. Truncation | 2 KB TXT over 512-byte UDP: `tc`; with TCP 53 blocked the big name fails and small names still work |

First-run lessons kept in the script: Unbound answers the special-use `.test` domain itself unless
configured with `local-zone: "test." nodefault`; and a "dead" nameserver address on the local subnet
fails in 3 seconds (ARP), not 5, so the 5-second case needs a host that silently drops.

## Part A13: TLS, PKI and mutual TLS

```bash
bash labs/03-networking-fundamentals/run-a13.sh
```

Two namespaces, `client` 10.5.0.1 and `server` 10.5.0.2, with 50 ms of `netem` delay each way. The
script builds a private PKI with `openssl` (root CA, intermediate CA with `pathlen:0`, leaves for
`shop.lab.test` and `other.lab.test`, an expired `shop.lab.test` dated January 2024 with
`openssl ca -startdate/-enddate`, and a `clientAuth` certificate for `alice`), then starts small Python
TLS servers (`tls_server.py`) on ports 8443 to 8447. Results from the tested run (12 checks):

| Section | Measured |
|---|---|
| 1. PKI | `openssl verify` builds `shop.lab.test` ← `Lab Intermediate CA` ← `Lab Root CA` |
| 3. Good case | Server sends two certificates (leaf, intermediate); `Verify return code: 0 (ok)` |
| 4. Missing intermediate | `curl: (60) SSL certificate problem: unable to get local issuer certificate`; the same server works for a client that already holds the intermediate |
| 5. Name and date | `no alternative certificate subject name matches target host name 'wrong.lab.test'`; `certificate has expired` |
| 6. SNI | One port served `shop.lab.test` or `other.lab.test` by SNI, and `shop.lab.test` without SNI |
| 7. Round trips | TLS 1.3 handshake 0.105 s, TLS 1.2 0.207 s on a 100 ms path, timed in Python's `ssl` from TCP connected to handshake complete |
| 8. Resumption | Second connection `Reused, TLSv1.3`; the first client stays open 1 s so it receives the post-handshake tickets |
| 9. mTLS | No certificate: `curl: (56) ... tlsv13 alert certificate required`; leaf only: `tlsv1 alert unknown ca`; leaf plus intermediate: `client_cert_cn=alice` |

First-run lessons kept in the script: OpenSSL 3.0 `req` has no `-extfile`, so extensions come from a
config section; `openssl s_client` must stay open (`sleep 1 |`) to receive TLS 1.3 tickets; and curl
7.87's `time_appconnect`, even minus `time_connect`, showed one round trip more than the wire for both
versions (V-023; curl 8.14 in the A14 lab does not), so the handshake is timed in Python instead.

Break it further (predict first): issue a leaf with `extendedKeyUsage = clientAuth` only and serve it;
put the root in the server's chain file; issue `*.lab.test` and try `a.lab.test`, `lab.test` and
`a.b.lab.test`; start the mTLS server with `--max-tls 1.2` and compare where the rejection appears.

## Part A14: HTTP/1.1, HTTP/2 and HTTP/3

```bash
bash labs/03-networking-fundamentals/run-a14.sh     # builds handbook-http-lab:1 once (Debian, nginx, curl)
```

Two namespaces, `client` 10.6.0.1 and `server` 10.6.0.2, 50 ms of `netem` delay each way. nginx serves
HTTP/1.1 and h2c on port 80 and HTTP/1.1, HTTP/2 (TLS 1.3) and HTTP/3 (QUIC) on port 443, with
`Alt-Svc: h3=":443"; ma=60` and `keepalive_timeout 5s`. Results from the tested runs (7 checks; the
loss section is recorded, not checked):

| Section | Measured |
|---|---|
| 1. New connection | Time to first byte: plain HTTP/1.1 0.20 s, HTTP/1.1 and HTTP/2 over TLS 0.30 to 0.31 s, HTTP/3 0.20 s |
| 2. Reuse | Second request on the same connection: `num_connects=0`, 0.10 s |
| 3. Thirty 10 KB objects | HTTP/1.1 serial 3.24 to 3.26 s; HTTP/1.1 parallel 0.73 to 0.94 s (curl opened 6 or 7 connections); HTTP/2 0.82 to 0.93 s and HTTP/3 0.42 s on one connection |
| 4. HPACK and SETTINGS | Second request's HEADERS frame 18 bytes instead of 43 (13 and 38 without the priority fields); nginx advertises 128 concurrent streams, a 65,536-byte stream window, and raises the connection window to the maximum |
| 5. Alt-Svc | First request HTTP/2, second HTTP/3 |
| 6. h2c | `Upgrade: h2c` ignored (HTTP/1.1); prior knowledge gives HTTP/2 |
| 7. Idle timeout | Reusing a connection after 6 s: `RemoteDisconnected` |
| 8. 30 x 100 KB, 2% loss each way | Without loss: HTTP/1.1 x6 0.61 s, HTTP/2 1.3 to 1.7 s, HTTP/3 2.1 to 2.5 s. With loss, nine runs: HTTP/1.1 x6 0.8 to 3.1 s, HTTP/2 5.9 to 22.6 s, HTTP/3 2.4 to 2.9 s |

First-run lessons kept in the script: nginx logged a different `$connection` for each HTTP/3 request on one QUIC connection, so
connections are counted from curl's `num_connects`; and the loss comparison needs a no-loss baseline,
because nginx's HTTP/3 was slower than HTTP/2 even without loss (V-024).

Break it further (predict first): `http2_max_concurrent_streams 4;` and the thirty-object test; block
UDP 443 on the server and repeat the Alt-Svc test; `keepalive_timeout 0;` and the reuse test; 5% loss.

## Part A15: load balancing and proxies

```bash
bash labs/03-networking-fundamentals/run-a15.sh     # builds handbook-lb-lab:1 once (Debian, HAProxy, nginx)
```

Five namespaces: `client` 10.7.0.1, `lb` 10.7.0.2 / 10.7.1.1 running HAProxy (one frontend port per
experiment) and nginx, and backends `b1` to `b3` (10.7.1.11 to .13) running `lb_backend.py`, which
reports the TCP peer and `X-Forwarded-For` it saw and can be slow, drop requests or expect the PROXY
protocol. `loadgen.py` sends concurrent requests and counts them per backend. Results from the tested
run (9 checks):

| Section | Measured |
|---|---|
| 1. Round robin | b1, b2, b3, b1, b2, b3; backend's peer `10.7.1.1`, `X-Forwarded-For: 10.7.0.1` |
| 2. Slow backend (b3 +300 ms), 600 requests, 20 concurrent | round robin b3=200, p95 0.31 s; least connections b3=7, p95 0.03 s; `random(2)` b3=54 to 81 across five runs, p95 unchanged |
| 3. Active health check, `inter 1s fall 2 rise 2` | b2 killed: DOWN after 1.1 to 1.7 s. In the window, default config: 11 of 33 requests got 503 after 3.0 s (3 retries to the same server); `option redispatch`: 0 of 23 failed. UP again after 2.1 s |
| 4. nginx passive checks and retries | Defaults: one request reached the broken server, all 10 GETs 200. Marking off: GETs all 200 (retried), POSTs alternate 200 and 502 |
| 5. Drain | 12 new requests went 6 to b2, 6 to b3, none to the draining b1 |
| 6. Hashing, remove 1 of 3 | consistent: 0 of 207 other keys moved; map-based: 101 of 201 |
| 7. One kept-alive connection | layer 4: b1=60; layer 7: 20/20/20 |
| 8. PROXY protocol | `PROXY TCP4 10.7.0.1 10.7.0.2 53014 87` |

First-run lessons kept in the script: a backend started through a shell function cannot be killed by
`$!` (it is the subshell's PID), so backends are started with `ip netns exec` directly; and nginx's
default passive check (`max_fails=1`) took the broken server out after one failure, hiding the POST
behaviour until a second upstream with `max_fails=0` was added; and the first health-check probe sent
requests one after another, so a request stuck in HAProxy's 3-second retry blocked the probe and hid
how many requests the window really affects (now each probe request runs independently). Separately verified: the 44 ms per
request over one kept-alive layer-4 connection was Nagle and delayed ACK in the toy backend (0.01 s for
60 requests with `TCP_NODELAY`).

Break it further (predict first): `inter 5s fall 3`; `retries 0` on the `:80` backend; section 2
with 2 concurrent requests; PROXY protocol sent to a backend that does not expect it.

## Part A16: VPNs and firewalls

```bash
bash labs/03-networking-fundamentals/run-a16.sh     # builds handbook-vpn-lab:1 once; needs the host's WireGuard module
```

Two sites (`a1` behind `gwA`, `b1` behind `gwB`) joined through `inet`, a router that knows only the
public ranges. The script builds a WireGuard tunnel between the gateways, then a default-drop nftables
firewall on gwB. Results from the tested run (7 checks):

| Section | Measured |
|---|---|
| 1. No VPN | a1 cannot reach 10.20.1.10 (100% loss) |
| 2. WireGuard | Ping works, TTL 62; the internet router saw only UDP 51820: 148 and 92 bytes (handshake), then 128-byte data packets |
| 3. AllowedIPs | With only gwA's tunnel address allowed on gwB, a1's packets were dropped after decryption; restoring the range fixed it |
| 4. MTU | wg0 MTU 1420; a 1,421-byte DF ping got `Frag needed and DF set (mtu = 1420`, then failed locally with `Message too long`; outer packet 1,480 bytes without DF |
| 5. PMTUD black hole | 1 MB in 2.5 ms with ICMP; with ICMP frag-needed dropped on the sender, `200 0 bytes in 5.0 s` (7 ICMP dropped); MSS clamped to 1360 on the router: 1 MB again |
| 6. Stateful firewall | Allowed port 200; dropped port timed out (3.0 s); rejected port refused in 0.02 s; b1 could not open a connection back to a1 |
| 7. Rule deletion | Existing connection answered 16 of 16 messages after its allow rule was deleted; a new connection timed out |

First-run lessons kept in the script: a bare `wait` also waits for the background servers (the run
hung); the narrow link for the black hole must be in the middle of the path, because a sender whose own
interface is narrow simply uses a smaller MSS and never needs PMTUD; and `fwd` is a keyword in
nftables (observed with 1.1.3), so the chain is named `clamp`.

Break it further (predict first): remove a range from one side's allowed IPs; move the `established`
rule to the end; shrink the WAN MTU under the tunnel; drop ICMP frag-needed in gwA's output chain and
download a large file through the tunnel.

## Part A17: packet capture

```bash
bash labs/03-networking-fundamentals/run-a17.sh     # builds handbook-cap-lab:1 once (Debian, tcpdump, tshark, nginx)
```

`client` 10.8.0.1, a `router` that adds 20 ms in each direction, and `server` 10.8.1.2 running nginx
(HTTP on 80, HTTPS with HTTP/2 on 443). Captures run on the client unless a section says otherwise.
Results from the tested run (9 checks):

| Section | Measured |
|---|---|
| 1. A conversation | `[S]`, `[S.]`, `[.]`, request, response, `[F.]` both ways |
| 2. Handshake timing | curl connect 0.0403 s; capture SYN to SYN-ACK 0.0401 s (same connection) |
| 3. BPF filter | 5 requests, 5 SYN-only packets captured |
| 4. TLS 1.3 without keys | SNI `web.lab.test`, ALPN `h2,http/1.1`; 0 certificates, 0 HTTP/2 frames visible |
| 5. SSLKEYLOGFILE | 5 secrets logged by curl; tshark decrypted the HTTP/2 request and response headers |
| 6. 5% loss, 1 MB | Server `TcpRetransSegs` +32; client capture labelled 17 retransmissions and 3 out-of-order, 81 duplicate ACKs, 16 "previous segment not captured"; tcpdump dropped 0 |
| 7. Refused | SYN answered by `[R.]` |
| 8. Capture point | SYN to SYN-ACK: 40.5 ms at the client, 0.039 ms at the server |
| 9. Snap length, ring, offloads | 5 MB: 5.3 MB full capture in 1,019 "packets", 101 KB at snap length 96; ring of 3 files of about 1 MB. 1 MB with the server's TSO/GSO on: 113 packets up to 34,752 bytes; off: 727 packets of 1,448 bytes (client GRO off) |

First-run lessons kept in the script: tcpdump started from a backgrounded shell function cannot be
stopped with `$!`, so it is started with `ip netns exec` directly; netem on the capturing host is
invisible in that host's capture (outgoing packets are copied after the qdisc), so the delay sits on a
router; tcpdump needs about a second to start before traffic, or the first packets are missed; and
Debian's tcpdump needs `-Z root` (or a directory its `tcpdump` user can write) for rotating files.

Break it further (predict first): capture section 6 on the server; download 5 MB with the server's
offloads off; allow TLS 1.2 in nginx and capture a TLS 1.2 handshake; write a filter for TCP packets
that carry payload.

## Part A18: numbers, queueing and percentiles

```bash
bash labs/03-networking-fundamentals/run-a18.sh     # about 1 minute; reuses the A15 image (Python)
```

`a18-numbers.py`. Sections 1 to 6 are discrete-event **simulations** with fixed random seeds (fast and
repeatable); section 7 runs a real single-worker HTTP server in its own process under open-loop Poisson
load. Results from the tested run (7 checks):

| Section | Result |
|---|---|
| 1. Load vs latency, M/M/1, 10 ms service (simulated) | mean 20.1 / 32.8 / 51.2 / 106.0 / 195.7 ms at 50 / 70 / 80 / 90 / 95% load (theory S/(1−ρ)); p99 149.5 ms at 70%, 947.4 ms at 95% |
| 2. Pooling at 90% load (simulated) | 1 server p99 485.8 ms; 8 servers p99 72.5 ms |
| 3. Little's law (simulated) | λ × W = 4.06; counted 4.07 |
| 4. Percentiles (simulated) | average of 10 hosts' p99s 65 ms; true p99 116 ms |
| 5. Fan-out (simulated) | 0.9%, 9.8%, 39.5%, 62.9% of requests slow at N = 1, 10, 50, 100 |
| 6. Coordinated omission (simulated) | closed loop p99 2.0 ms; open loop p99 930 ms (1 s stall) |
| 7. Real server, 5.11 ms busy per request | 49% busy: p50 6.6, p99 24.0 ms; 87% busy: p50 17.6, p99 48.9 ms. A simulation fed the same arrival times: p99 22.4 and 47.5 ms. Other 2,000-request sequences at 90%: p99 73 to 161 ms |

First-run lessons kept in the script: the first real-server version ran client and server in one
Python process (sharing the GIL) and estimated the service time from the client side, so "90% load"
was really about 70%; the server now runs in its own process and reports its own busy time. A
reviewer then showed that comparing with a simulation of *different* random arrivals was misleading: a
p99 from 2,000 requests near saturation varies two-fold between sequences, so the lab now simulates
the same arrival times (V-025, closed).

Break it further: a bimodal service time in section 1; hedging in section 5; a 10-connection closed
loop in section 6; 95% load in section 7.

## Teardown

Nothing to do: the container and every namespace in it are removed when the script ends.

## What you should now be able to explain

- Why the destination MAC is the gateway's, and the destination IP never changes.
- How `ip route get` predicts the kernel's decision, and why the longest prefix wins.
- Why the ARP request reached a host that was not involved.
- Why private addresses cannot get replies from the internet without SNAT, and what conntrack stores.
- How DNAT publishes a private server, and how that relates to a Kubernetes ClusterIP.
- Why a duplicate IP causes flapping, and why failover needs gratuitous ARP.
- Why asymmetric return paths break under strict reverse-path filtering.
- Why a missing intermediate fails in curl but can work in a browser, and why mTLS rejections in
  TLS 1.3 appear on the client's first read.
- Why HTTP/3 saves a round trip, why one HTTP/2 connection suffers under loss, and why idle timeouts
  must be shorter on the sending side.
- Why least connections protects the tail from a slow server, what fails during health-check
  detection, and why a balancer will not retry a POST.
- Why a tunnel needs a smaller MTU, why blocking ICMP turns that into a hang, and why deleting a
  firewall rule does not cut an established connection.
- Why the same handshake looks 40 ms long at the client and 39 microseconds at the server, and why
  a receiver's capture under-counts retransmissions.
- Why latency explodes near full utilisation, why percentiles cannot be averaged, and why a
  closed-loop load test hides stalls.
