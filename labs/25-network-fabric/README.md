# Lab 25: a leaf-spine network fabric

A small data-centre fabric of FRRouting routers in Docker, for Part I (network engineering). `fabric.sh` builds it:
two spines and four leaves by default, one Docker bridge network per link, a host LAN per leaf, a host container
(netshoot) on each LAN and a second host on leaf 1. `gen_frr.py` writes the FRR configuration for each router (eBGP
following RFC 7938, or OSPF). Links can be shaped with `tc` so that capacity is measurable. Every container and
network is named `f-*` and is removed when a script ends.

```text
   spine1 (AS 65000)            spine2 (AS 65000)        loopbacks 10.0.1.S/32
      |  \  \  \                 /  /  /  |
   leaf1   leaf2   leaf3   leaf4  (AS 65001 to 65004)    loopbacks 10.0.0.L/32
   host1   host2   host3   host4                         links 10.255.<L><S>.0/29, LANs 172.16.L.0/24
   host1b
```

Needs Docker. On Docker Desktop for Windows each `docker exec` takes about a second, so the scripts run slower there
than on Linux.

The shared helpers (`fabric.sh`, `udp_probe.py`, `fab_events.py`, `lb_tools.py`) gained options while later parts were
written. The labs that had run before those changes (I1, I2, I5, I7, I9) were rerun twice each with the final helpers on
2026-12-06 and passed every check; the reruns are recorded in `LABS.md`. On 2026-12-20 the networks were changed so that
the labs also work on Docker Engine on Linux, where all of Part I was then run; see `LABS.md`.

## Part I1: capacity, ECMP and failure domains (`run-i1.sh`)

**Status: tested.** 11/11 checks on runs 1 and 2 of the final script on 2026-12-05. What the earlier runs found:

- The first version pinged across the fabric while freezing a spine with `docker pause`, and lost nothing: pausing
  stops the routing process but not the kernel, which kept forwarding. That became its own test (3b), and the
  data-plane failure (3a) now takes the spine's interfaces down.
- The next version timed the failure from the Windows host; loss started about 4 s "after" it, because each
  `docker exec` takes about a second. `fab_events.py` now times events inside the containers.
- The final script first measured capacity with 8 flows. Its run 1 passed 8 of 11: all 8 flows hashed onto spine 2
  (spine 1 carried 4 KB), so they got 94.7 Mbit/s, and the after-failure comparison failed with them. Its run 2
  passed 11/11. With two paths that happens to 1 in 128 random sets of 8 flows; the script now uses 16 (1 in 32,768),
  and runs 1 and 2 of that version are the ones reported.

```bash
bash labs/25-network-fabric/run-i1.sh     # about 10 minutes on Docker Desktop for Windows
```

What it does:

0. Prints the sizing arithmetic for several real designs (`i1_size.py`; computed).
1. Builds the fabric, waits until every leaf has two next hops to every other leaf's LAN, and records the BGP summary,
   timers, ECMP routes and a traceroute.
2. Shapes leaf-spine links to 100 Mbit/s and host access to 300 Mbit/s, then measures 16 TCP flows and 1 TCP flow
   across the fabric, 8 flows within leaf 1, and the bytes each spine carried.
3. Fails spine 1 twice while 32 UDP flows (`udp_probe.py`) probe the fabric: first by taking its interfaces down (the
   leaves' side stays up, so only BGP's hold timer notices), then by freezing its processes with `docker pause` (the
   kernel keeps forwarding). `fab_events.py` times the failure and the route change inside the containers, so all
   timestamps come from one clock.
4. Freezes leaf 4 and checks which hosts lose the fabric.

| Measurement (runs 1 and 2) | Result |
|---|---|
| BGP timers (FRR `datacenter` defaults) | keepalive 3 s, hold 9 s |
| ECMP next hops, every leaf to every other leaf's LAN | 2 (12 of 12 routes) |
| Path host 1 to host 4 | 4 hops: leaf 1, a spine, leaf 4, host 4 |
| 16 TCP flows across the fabric | 190.1 and 190.3 Mbit/s |
| 1 TCP flow across the fabric | 95.7 and 95.5 Mbit/s |
| 8 TCP flows within leaf 1 | 286.4 and 285.7 Mbit/s |
| Bytes through spine 1 / spine 2 in the 16-flow test | 97.6 / 97.5 MB and 97.5 / 97.5 MB |
| Spine 1's links down: leaf 1 at one next hop after | 7.5 and 8.8 s |
| Spine 1's links down: UDP flows with loss, longest loss | 14 and 24 of 32; 8.7 and 9.0 s |
| 16 TCP flows after the spine failure | 94.4 and 94.5 Mbit/s |
| Spine 1's processes frozen: routes withdrawn after, flows with loss | about 11 s (timed before `docker pause`); 0 of 32 |
| Leaf 4 frozen | host 4 unreachable from host 1; host 1 to host 2 unaffected |

Output in `out/i1-<timestamp>/`: `sizing.txt`, `bgp-*.txt`, `ecmp.txt`, `traceroute.txt`, `capacity.txt`,
`failure.txt`, `probe-*.json`, `probes.txt`, `leaf-failure.txt`, `checks.txt`, and the generated FRR configuration in
`cfg/`.

## Part I2: BGP convergence, draining and a bad advertisement (`run-i2.sh`)

**Status: tested.** 8/8 checks on runs 1 and 2 of the final script on 2026-12-05.

```bash
bash labs/25-network-fabric/run-i2.sh     # about 12 minutes on Docker Desktop for Windows
```

The I1 fabric without link shaping, with BFD on every BGP session (FRR defaults: 300 ms, multiplier 3). What it does:

1. Takes spine 1's links down while 32 UDP flows probe the fabric, with BFD; restores them; removes BFD from every
   router and repeats.
2. Runs `bgp graceful-shutdown` on spine 1 under the same probes, records how leaf 1 sees the path, then takes the
   drained spine's links down; then undoes the drain.
3. Makes leaf 3 originate 172.16.4.0/25 (half of leaf 4's LAN) to a blackhole, pings host 4 from host 1, then adds
   prefix lists on both spines that accept only each leaf's own /24 and loopback, and pings again.

| Measurement (runs 1 and 2) | Result |
|---|---|
| BFD sessions on leaf 1 | 2, both up |
| Spine 1's links down, with BFD: leaf 1 at one next hop; flows with loss; longest loss | 0.91 and 0.80 s; 14 and 14 of 32; 0.88 and 1.0 s |
| The same without BFD | 7.2 and 8.8 s; 14 and 14 of 32; 9.1 and 9.0 s |
| Graceful shutdown on spine 1: leaf 1 at one next hop; probes lost | 6.6 and 5.8 s after the command (includes `docker exec`); 0 of 48,000 |
| Leaf 1's view of spine 1's path while drained | `localpref 0`, `Community: graceful-shutdown`; spine 2's path best |
| Drained spine 1's links then go down: probes lost | 0 of 48,000 |
| Leaf 3 originates 172.16.4.0/25: host 1 to host 4 | 0 of 5 replies; the /25 best on leaf 1 through both spines |
| After prefix lists on the spines | 5 of 5 replies |
| Prefixes each spine accepted from each leaf | 2 (its LAN and loopback), before and after the filters |

Output in `out/i2-<timestamp>/`: `bfd-peers*.txt`, `spine1-summary*.txt`, `events.txt`, `probe-*.json`,
`drain-path.txt`, `hijack-path.txt`, `hijack.txt`, `summary.txt`, `facts.json`, `checks.txt`.

## Part I3: OSPF, failures, ECMP hashing and elephant flows (`run-i3.sh`)

**Status: tested.** 10/10 checks on runs 1 and 2 of the final script on 2026-12-06. What the earlier runs found:

- The first version failed spine 1 only by taking its links down, expecting OSPF's 40-second dead interval. Leaf 1
  dropped spine 1 in 0.27 s instead: the interfaces went down a few milliseconds apart and spine 1 flooded each change
  through the links still up (8/9). That became test 2a, and test 2b adds a silent failure.
- With both tests, one run passed 10/10 and the next 9/10: in the silent test flows recovered after 13 to 25 s while
  every leaf logged its adjacency timing out at about 37 s. The leaves' adjacencies with spine 1 had not finished
  re-forming after the previous test (still `Init`), so the test began from a half-repaired fabric. The repair step now
  waits until every leaf has two `Full` adjacencies, and the script saves the adjacency log.
- One attempt of the final script stopped while building the fabric because a second copy of the script, started by
  mistake, was building the same `f-*` networks at the same time. The runs reported below ran alone.

```bash
bash labs/25-network-fabric/run-i3.sh     # about 25 minutes on Docker Desktop for Windows
```

The I1 fabric running OSPF (area 0, FRR's default broadcast network type and timers) with BFD daemons running. What
it does:

0. Simulates hash polarisation in a two-stage fabric (`i3_polar.py`; computed).
1. Records OSPF adjacencies, timers, the link-state database and the ECMP routes.
2. Fails spine 1 under 32 UDP probe flows: (a) its links go down one by one, counting SPF runs on leaf 4; (b)
   silently, with `tc netem loss 100%` on every fabric interface at once (`fab_events.py blackhole`).
3. Enables `ip ospf bfd` on every fabric interface and repeats the silent failure.
4. Shapes the links as in I1, measures 16 TCP flows, then runs one elephant TCP flow while 16 UDP flows measure
   round-trip time.
5. Rebuilds the fabric with `HASH=0` (Linux's layer-3 ECMP hash) and measures 16 TCP flows again.

| Measurement (runs 1 and 2) | Result |
|---|---|
| OSPF timers; leaf 1's adjacencies | hello 10 s, dead 40 s; 2 Full (spines as DR) |
| Link-state database on leaf 1 | 6 router LSAs, 8 network LSAs |
| ECMP next hops, every leaf to every other leaf's LAN | 2 (12 of 12) |
| Announced failure: leaf 1 at one next hop; flows with loss; longest loss | 38 and 64 ms; 24 and 22 of 32; 0.06 s |
| SPF runs on leaf 4 during the announced failure | 3 more in both runs |
| Silent failure: leaf 1 at one next hop; flows with loss; longest loss | 35.0 and 32.7 s; 24 and 22 of 32; 32.2 and 33.0 s |
| Silent failure: adjacency log on all four leaves | `Full -> Deleted (InactivityTimer)` within about 1 s of one another |
| Silent failure with BFD | 0.66 and 0.72 s; 24 and 22 of 32; 0.68 and 0.74 s |
| 16 TCP flows, layer-4 hash / layer-3 hash | 190.4 and 190.2 / 94.5 and 94.5 Mbit/s |
| Elephant (1 TCP flow) | 95.4 and 95.6 Mbit/s |
| Mice on the elephant's path: flows, median RTT | 10 and 10; 46.9 and 47.0 ms |
| Mice on the other path | 6 and 6; 0.33 and 0.36 ms |
| Polarisation simulation (computed) | same CRC 4 of 16 uplinks; CRC with seed 4; keyed hash 16 |

Output in `out/i3-<timestamp>/`: `polarisation.txt`, `ospf-*.txt`, `lsdb-counts.txt`, `ecmp.txt`, `events.txt`,
`spf.txt`, `adjchg-silent.txt`, `bfd-peers.txt`, `probe-*.json`, `elephant.json`, `hash.txt`, `summary.txt`,
`facts.json`, `checks.txt`.

## Part I4: VXLAN with BGP EVPN (`run-i4.sh`)

**Status: tested.** 9/9 checks on runs 1 and 2 of the final script on 2026-12-20. Versions before that date left the old
tenant host running during the move, because a network namespace with a process inside outlives `ip netns del`. The MAC
then bounced between the leaves, and one run failed. The other results are from 2026-12-06. Before the script, a manual
prototype on the same fabric found that BusyBox `ping` has no don't-fragment option (hence `vx_mtu.py`) and showed the
output of `show evpn mac`, which the MAC-move check reads.

```bash
bash labs/25-network-fabric/run-i4.sh     # about 8 minutes on Docker Desktop for Windows
```

The I1 BGP fabric with the l2vpn evpn address family on every session (`evpn.sh`): leaves advertise all VNIs, spines
keep the EVPN next hop unchanged. Leaves 1, 2 and 4 get a bridge `br100` with `vxlan100` (VNI 100, sourced from the
leaf's loopback, no data-plane learning) and a tenant host in a network namespace, 192.168.100.<leaf>/24. What it
does:

1. Records EVPN sessions, leaf 1's view of VNI 100 (remote VTEPs), type-3 routes and the flood list, and the spines'
   view.
2. Pings leaf 4's and leaf 2's tenants from leaf 1's and records leaf 1's forwarding table and type-2 routes.
3. Captures UDP 4789 on both spines (tcpdump from netshoot in each spine's network namespace) during 16 tenant UDP
   flows.
4. Sends DF-marked datagrams of 1,450 and 1,451 bytes (twice) from leaf 1's tenant to leaf 4's.
5. Moves leaf 4's tenant host to leaf 2 with the same MAC and IP, leaving the old switch port up as in a live migration,
   and watches leaf 1's forwarding table and EVPN.

| Measurement (runs 1 and 2) | Result |
|---|---|
| Leaf 1's remote VTEPs for VNI 100; flood list | 10.0.0.2 and 10.0.0.4; 2 entries, from type-3 routes |
| Spines | EVPN routes relayed; no VNI, no VXLAN device |
| Tenant pings, leaf 1 to leaves 4 and 2 | 3 of 3 each |
| Leaf 1's FDB for remote tenants | `dst 10.0.0.4 self extern_learn`, `dst 10.0.0.2 self extern_learn` |
| Capture on the spines | `10.0.0.1.<port> > 10.0.0.4.4789: VXLAN ... vni 100`; 19 outer source ports for 16 flows |
| Leaf 1 to leaf 4 tunnel packets per spine | 648 / 4 and 646 / 0 (spine 1 / spine 2) |
| DF datagrams 1,450 / 1,451 / 1,451 again | delivered / lost / `EMSGSIZE`, route `mtu 1450` |
| MAC move from leaf 4 to leaf 2 | leaf 1 repointed after 2.8 and 2.7 s (incl. `docker exec`); `Remote Seq: 1`; 3 of 3 pings |

Output in `out/i4-<timestamp>/`: `evpn-summary.txt`, `vni-leaf1.txt`, `type2.txt`, `type3.txt`, `floodlist.txt`,
`spine-*.txt`, `ping.txt`, `fdb-leaf1.txt`, `cap-spine1.txt`, `cap-spine2.txt`, `probe-tenant.json`, `mtu.txt`,
`move.txt`, `checks.txt`.

## Part I5: an L4 balancer with Maglev hashing and DSR (`run-i5.sh`)

**Status: tested.** 9/9 checks on runs 1 and 2 of the final script on 2026-12-06. Earlier versions found that IPVS's
`mh` scheduler hashes the source address only (all 300 connections from one client to one backend; the script now also
tests `mh-port`); that `net.ipv4.vs.sloppy_tcp` cannot be changed inside a running container (`/proc/sys` is
read-only), so it is now set when each balancer is created; and that nine Windows processes appending to one file
overwrote each other's results, so each connection now writes its own file.

```bash
bash labs/25-network-fabric/run-i5.sh     # Docker on a kernel with IPVS; about 5 minutes
```

A Docker network `f-lb` (10.98.0.0/24) with a client, three IPVS balancers (lb2 created with `sloppy_tcp=1`) and three
backends running `lb_tools.py` (HTTP on 8080, a line echo on 8081). The VIP 10.98.1.100 sits on each balancer's and
backend's loopback; the client routes it to a balancer. What it does:

0. Simulates Maglev, mod-N and ring hashing (`i5_maglev.py`; computed).
1. Sends 300 short connections through lb1 with `mh`, `mh` plus `mh-port`, and `rr`.
2. Downloads 50 MB through lb1 in NAT mode and in DR (direct server return) mode, reading lb1's interface counters.
3. Opens 9 long-lived connections through lb1 (`mh`, `mh-port`, DR) and after 5 s routes the client's VIP traffic to
   another balancer: lb2 with the same scheduler (sloppy TCP), lb3 with the same scheduler (no sloppy TCP), lb2 with
   round robin.

| Measurement (runs 1 and 2) | Result |
|---|---|
| Maglev: flows moved removing 1 of 100 backends; balance (computed) | 1.6%; 1.001 / 0.999 of the mean |
| mod N / ring, same test (computed) | 99.0% / 1.1% (ring balance 1.292 / 0.798) |
| 300 connections, `mh` | all to one backend |
| 300 connections, `mh` + `mh-port` | 101 / 91 / 108 and 100 / 128 / 72 |
| 300 connections, `rr` | 100 / 100 / 100 |
| 50 MB download: bytes through lb1, NAT / DSR | 100.2 MB / 87.7 and 85.9 KB |
| 9 connections moved, same Maglev table + sloppy TCP | 9 of 9 continued on the same backend |
| Same, without sloppy TCP | 0 of 9 (all reset) |
| Round robin on the new balancer | 2 of 9 continued; 7 reset |

Output in `out/i5-<timestamp>/`: `maglev.txt`, `spread.txt`, `ipvs-lb1.txt`, `bytes.txt`, `*-curl.txt`,
`hold-*.json*`, `move.txt`, `checks.txt`.

## Part I6: DNS caching, outages and negative answers (`run-i6.sh`)

**Status: tested.** 8/8 checks on runs 1 and 2 of the final script on 2026-12-06. Earlier versions found that a
resolver with no reachable authoritative returned nothing within dig's 4 s rather than SERVFAIL (now reported as
TIMEOUT), that the authoritative sent the SOA in NXDOMAIN answers with its full 3600 s TTL (now measured as its own
case), and, in two runs that passed 8/8, that the script's `grep -q FAIL` matched "SERVFAIL" in a passing check's
description and exited 1; it now matches `^FAIL`.

```bash
bash labs/25-network-fabric/run-i6.sh     # Docker; about 2 minutes
```

CoreDNS 1.15.0 on the Docker network `f-dns`: `auth1` and `auth2` serve `example.test` from one zone file (reloaded
every second); `res1` and `res2` forward to both with a cache, `res1` with `serve_stale`; a netshoot client runs `dig`.

| Measurement (runs 1 and 2) | Result |
|---|---|
| Cached TTL after 4 s | 20 → 16 |
| `www` changed: authoritative / resolver answered new after | 2.0 and 1.9 s / 16.4 and 16.1 s |
| auth1 down: 20 uncached queries | all NOERROR; 2 took about 2 s in each run |
| Both down, expired name: res1 (serve_stale) / res2 | NOERROR with TTL 0 / no answer in 4 s |
| Both down, never-cached name via res1 | no answer in 4 s |
| NXDOMAIN with SOA TTL 3600, minimum 15: SOA TTL sent / cached | 3600 / 3,597 s |
| SOA TTL 15: name looked up, then created: visible after | 14.8 and 15.1 s |

Output in `out/i6-<timestamp>/`: `ttl.txt`, `change.txt`, `one-down.txt`, `region-loss.txt`, `negative.txt`,
`checks.txt`, and the zone and Corefiles.

## Part I7: anycast PoPs, drains and a dead service behind a live route (`run-i7.sh`)

**Status: tested.** 6/6 checks on runs 1 and 2 of the final script on 2026-12-20. Earlier: the first run failed one
check that expected leaf 1 to lose a next hop when a PoP withdrew (leaf 1's two next hops are the spines; the split
between PoPs happens at the spines), so the check now reads spine 1's BGP paths. Two later runs sent all 100 connections
from both clients to one PoP although both spines listed both. The second, on 2026-12-20, had recorded the spines' kernel
routes (`fib-spines.txt`): the spines listed the PoPs in opposite orders. Forcing that order reproduced it, because leaves
and spines used the same hash (polarisation, I3). The spines now hash on ports only (`SPINE_HASH=ports` in `fabric.sh`),
and the connections split in either order.

```bash
bash labs/25-network-fabric/run-i7.sh     # about 8 minutes on Docker Desktop for Windows
```

The I1 BGP fabric with BFD. host2 and host3 hold 10.200.0.1 on loopback and run `lb_tools.py` (HTTP on 8080, echo on
8081) and `udp_probe.py echo` (9000); leaves 2 and 3 announce 10.200.0.1/32 (a static route to their host plus a
`network` statement).

| Measurement (runs 1 and 2) | Result |
|---|---|
| Spine 1's BGP paths to 10.200.0.1/32; spines' FIB | 2 (AS 65002 and 65003), both installed on both spines |
| 100 connections, PoP 2 / PoP 3: host 1 | 45 / 55 and 51 / 49 |
| 100 connections, PoP 2 / PoP 3: host 4 | 65 / 35 and 50 / 50 |
| 9 TCP connections when leaf 3 withdrew: kept / reset | 3 / 6 and 3 / 6 |
| Spine 1's paths after the withdrawal | 1 |
| PoP 3's service killed, route kept 15 s: lossy flows host 1 / host 4 | 7 of 16 / 7 of 16 (both runs) |
| Loss began after the kill / ended after the withdrawal | 0.3 s / 0.5 s (both runs) |

Output in `out/i7-<timestamp>/`: `route-leaf1.txt`, `bgp-spine1.txt`, `fib-spines.txt`, `spread.txt`, `hold-*.json`,
`drain.txt`, `probe-*.json`, `blackhole.*`, `summary.txt`, `checks.txt`.

## Part I8: network trust against identity trust (`run-i8.sh`)

**Status: tested.** 8/8 checks on runs 1 and 2 of the final script on 2026-12-06, with identical results.

```bash
bash labs/25-network-fabric/run-i8.sh     # Docker; about 3 minutes
```

Four netshoot containers on the flat network `f-zt` (server, frontend, batch, intruder). OpenSSL 3.5.9 creates a
private CA and SPIFFE-style certificates (URI SAN `spiffe://lab.test/<name>`), a 90-second frontend certificate and a
"rogue" self-signed certificate claiming the frontend identity. `zt_server.py` serves `/orders` and `/health` on :8080
(plain HTTP) and :8443 (mutual TLS; `/orders` only for the frontend identity) and logs each decision.

| Request (runs 1 and 2) | Result (HTTP code, curl exit) |
|---|---|
| Intruder, :8080 /orders | 200 |
| Intruder without certificate, :8443 | refused in the handshake (000, exit 56) |
| Intruder with the rogue certificate | refused in the handshake (000, exit 56) |
| Intruder with a copy of the frontend key and certificate | 200 |
| Batch: /health / /orders | 200 / 403 |
| Frontend: /orders | 200 |
| 90-second certificate: valid / after expiry | 200 / refused in the handshake |
| Decision log lines | 6: the requests that reached the application; none for the 3 handshake refusals |

Output in `out/i8-<timestamp>/`: `certs.txt`, `results.txt`, `decisions.jsonl`, `checks.txt` and the certificates.

## Part I9: firewall state and WAF tuning (`run-i9.sh`)

**Status: tested.** 7/7 checks on runs 1 and 2 of the final script on 2026-12-06, with identical results. Earlier
versions found that closing each abandoned socket let source ports be reused (11,206 entries for 20,000 attempts; the
generator now keeps sockets open), that a syntax error in the stand-in application made every request through the WAF
return 502, that a failing `curl` stopped the script under `set -e`, and that a check compared unstripped lines.

```bash
bash labs/25-network-fabric/run-i9.sh     # Docker; about 2 minutes
```

Part A: client → firewall (iptables with conntrack, netshoot) → server that drops SYNs to port 80; `fw_syn.py` opens
20,000 attempts and holds them. Part B: OWASP CRS 4.25.2 (ModSecurity, nginx) in front of `lb_tools.py ok`; the 18
requests are in `out/i9-*/requests.tsv`.

| Measurement (runs 1 and 2) | Result |
|---|---|
| `nf_conntrack_max`; SYN_SENT timeout | 262,144; 120 s |
| 20,000 attempts, stateful: entries | 20,000, all SYN_SENT (sent in 1.3 to 1.7 s) |
| Same, NOTRACK | 0 |
| PL1: attacks / legitimate blocked | 8 of 8 / 0 of 10 |
| PL2 and PL3 | 8 of 8 / 6 of 10 (prose with SQL words, a comparison, a URL parameter, HTML, JSON) |
| PL3 DetectionOnly | 0 blocked; 14 "Inbound Anomaly Score Exceeded" log lines (two per blocked request in blocking mode: 16, 28, 28) |

Output in `out/i9-<timestamp>/`: `firewall.txt`, `requests.tsv`, `waf.tsv`, `waf-log.txt`, `summary.txt`, `checks.txt`.

## Part I10: ring steps over ECMP, and incast with ECN (`run-i10.sh`)

**Status: tested.** 6/6 checks on runs 1 and 2 of the final script on 2026-12-06 (no earlier versions were run).

```bash
bash labs/25-network-fabric/run-i10.sh     # about 12 minutes on Docker Desktop for Windows
```

A 4-spine, 4-leaf version of the fabric with every leaf-spine link shaped to 100 Mbit/s. Part A: each host sends to
the next leaf's host with iperf3, all at once, with 4 and then 16 flows per host. Part B: hosts 1, 2 and 3 send 4 flows
each to host 4 through leaf 4's 100 Mbit/s port to host 4, while host1b's 16 UDP flows measure round-trip time; the
port's queue is drop-tail, then fq_codel without ECN, then fq_codel with ECN (senders use `ip route ... features ecn`).

| Measurement (runs 1 and 2) | Result |
|---|---|
| 4 flows per host: per-host Mbit/s | 285.5, 190.7, 191.0, 272.0 / 188.1, 187.8, 188.6, 281.4 |
| 16 flows per host | 365.0 to 376.8 / 373.6 to 380.3 |
| Slowest single flow, 4 / 16 flows | 21.3 and 6.2 / 5.4 and 5.8 Mbit/s |
| Drop-tail incast: goodput, retransmits, mice RTT, drops | 97.0 and 105.1 Mbit/s; 942 and 1,201; 53.6 and 53.8 ms; 142 and 154 |
| fq_codel without ECN | 95.4 Mbit/s; 5,835 and 5,869; 0.75 and 0.73 ms; 3,540 and 3,630 |
| fq_codel with ECN | 95.4 and 96.8 Mbit/s; 2 and 1; 0.73 and 0.74 ms; 0 drops, 1,750 and 1,774 marks |

Output in `out/i10-<timestamp>/`: `collide.txt`, `ring-*.json`, `incast-*.json`, `mice-*.json`, `qdisc-*.txt`,
`summary.txt`, `facts.json`, `checks.txt`.

## Part I11: diagnosing injected faults layer by layer (`run-i11.sh`)

**Status: tested.** 10/10 checks on runs 1 and 2 of the final script on 2026-12-06. Earlier: the first run passed
9/10, because `i11_diag.py` counted traceroute's `*` as a hop; it now ignores them. With that fixed, two runs passed
9/10 on a check expecting the route-filter traceroute to stop at leaf 1: no hop answered at all (leaf 1, with no
route, apparently rate-limited its ICMP after the pings). The script now records leaf 1's own `ip route get`, the
next step a person would take, and checks that instead. The diagnoses themselves were the same in every run.

```bash
bash labs/25-network-fabric/run-i11.sh     # about 3 minutes on Docker Desktop for Windows
```

The I1 BGP fabric; host 4 runs `lb_tools.py sizes` on 8080 (/small 3 bytes, /big 100 kB); host 1 resolves
`svc.lab.test` from `/etc/hosts` and runs `i11_diag.py svc.lab.test 8080 172.16.4.10` after each fault.

| Fault (runs 1 and 2) | Verdict | Evidence |
|---|---|---|
| none | none | all layers fine; 3 B and 100 kB responses |
| `/etc/hosts` → 172.16.4.99 | name | resolved to 172.16.4.99 |
| BGP prefix list on spines denies 172.16.4.0/24 from leaf 4 | network path | no ping, no traceroute hop; leaf 1: "Network unreachable" |
| host 4 drops TCP 8080 | filter | ping fine; TCP timeout after 3 s |
| leaf 1 LAN MTU 1300, host 4 drops ICMP frag-needed | MTU | 3 B fine; 100 kB: "200 0" (header, no body) in 5 s |
| service stopped | service | refused at once |
| all repaired | none | as baseline |

Output in `out/i11-<timestamp>/`: `diag.txt` (one JSON per fault), `route-leaf1.txt`, `checks.txt`.
