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
