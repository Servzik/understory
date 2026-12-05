# I5 Load balancer internals: Maglev and DSR

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [A15](../01-foundations/15-load-balancing.md) (load balancing basics), [I1](01-clos-leaf-spine.md)
and [I3](03-ospf-isis-ecmp.md) (ECMP).

**Progress**

- [ ] I can explain how an L4 balancer tier scales out behind ECMP
- [ ] I can explain consistent hashing, Maglev in particular, and what it buys when balancers or backends change
- [ ] I can explain how connections survive a balancer failure
- [ ] I can explain direct server return and when to use it

## Why this exists

Large services put a tier of layer-4 balancers behind routers: the routers spread packets over the balancers with
ECMP, and each balancer picks a backend. Interviewers ask "How do connections survive a balancer failure?" and "Why
DSR?" This chapter answers with Linux's in-kernel balancer, IPVS, which includes a Maglev scheduler: three backends,
three balancers, a 50 MB download through NAT and through direct server return, and nine long-lived connections that
move from one balancer to another. Lab: `labs/25-network-fabric/run-i5.sh`, runs 1 and 2 on 2026-12-06, 9/9 checks
each.

## Mental model

```text
 clients ─► router (ECMP over balancers announcing the VIP) ─► balancer 1..n ─► backend 1..m
                                                         (DSR) backends answer clients directly ◄──────┘

 a balancer's choice must be the same on every balancer and stable when the backend set changes:
   hash(5-tuple) → consistent-hash table (Maglev) → backend
 connection table on each balancer = an optimisation, not the source of truth
```

## How it actually works

### The balancer tier (documentation)

The balancers announce the service's virtual IP (VIP) to the routers with BGP, and the routers spread flows over them
with ECMP (I3). Adding or losing a balancer changes the ECMP set, so some flows arrive at a balancer that has never
seen them. Google's Maglev paper (NSDI 2016) made this safe in two steps: every balancer uses the same consistent hash
of the 5-tuple to pick a backend, and a balancer forwards a packet of an unknown connection by that hash instead of
dropping it. Connection tables then only smooth over backend changes.

### Maglev hashing (computed)

Maglev gives each backend a permutation of a lookup table's M slots (M prime), built from an offset and a skip derived
from the backend's name; backends take turns claiming their next preferred free slot until the table is full. A flow
hashes to a slot. `labs/25-network-fabric/i5_maglev.py` compares it with hash-mod-N and a ring with 100 virtual nodes
per backend, M = 65,537, over 100,000 flows:

| Backends | Method | Busiest / mean | Emptiest / mean | Flows moved when one backend is removed |
|---|---|---|---|---|
| 3 | Maglev | 1.000 | 1.000 | 33.5% |
| 3 | mod N | 1.003 | 0.998 | 66.6% |
| 3 | ring | 1.073 | 0.952 | 35.8% |
| 100 | Maglev | 1.001 | 0.999 | 1.6% |
| 100 | mod N | 1.089 | 0.893 | 99.0% |
| 100 | ring | 1.292 | 0.798 | 1.1% |

The minimum possible is 1/N, the flows of the removed backend. Mod-N moves almost everything; the ring moves little but
balances poorly; Maglev balances almost perfectly at the cost of a little extra movement, which is the trade-off the
paper chose.

### IPVS and its Maglev scheduler (measured)

IPVS is the kernel balancer behind kube-proxy's IPVS mode. Its `mh` scheduler implements Maglev hashing. Three
findings from the lab:

| 300 short connections from one client | Runs 1 and 2 |
|---|---|
| `mh` (default) | 300 to one backend, both runs |
| `mh` with the `mh-port` flag | 101 / 91 / 108 and 100 / 128 / 72 |
| `rr` (round robin) | 100 / 100 / 100 |

By default IPVS's `mh` hashes the source address only, so one client, or everything behind one NAT, lands on one
backend. `mh-port` adds the source port.

### Connections moving between balancers (measured)

Nine long-lived TCP connections went through balancer 1 (Maglev with `mh-port`, DR mode); after 5 seconds the client's
route to the VIP switched to another balancer, as an ECMP change after a balancer failure would do:

| The second balancer | Connections that carried on, same backend |
|---|---|
| Same scheduler, `net.ipv4.vs.sloppy_tcp=1` | 9 of 9, both runs |
| Same scheduler, `sloppy_tcp=0` (default) | 0 of 9: all reset |
| Round robin, sloppy | 2 of 9, both runs; the rest reset |

All three conditions matter. The new balancer has to forward a mid-connection packet at all: by default IPVS only
creates a connection entry from a SYN, so the packets fell through to the balancer's own TCP stack, which holds the VIP
and answered with resets. With sloppy TCP it creates the entry from any packet, and because both balancers ran the
same Maglev table, it chose the same backend. With round robin, the new choice was usually a different backend, which
had no such connection and reset it.

### NAT against direct server return (measured)

| 50 MB download through balancer 1 | Bytes through the balancer (in + out) |
|---|---|
| NAT (`-m`, masquerade): replies return through the balancer | 100.2 MB, both runs |
| Direct server return (`-g`, gatewaying) | 87.7 and 85.9 KB |

With DSR the balancer rewrites only the destination MAC address and forwards requests to a backend that holds the VIP
on its loopback; the backend replies straight to the client from the VIP. Responses, usually far larger than requests,
never touch the balancer, so the balancer tier is sized for request traffic. The costs: backends must be configured
with the VIP (and must not answer ARP for it), the balancer cannot see responses (no L7 features, no TCP termination,
health checks must be separate), and plain DR needs the backends on the same layer-2 segment; tunnelling modes (IPIP,
GUE) lift that.

## Hands-on

```bash
bash labs/25-network-fabric/run-i5.sh     # Docker on a kernel with IPVS; about 5 minutes
```

Exercises:

1. Remove one backend from balancer 2 only, then repeat the move with Maglev. Which connections survive?
2. Change `i5_maglev.py`'s table size to 251. What happens to balance with 100 backends?
3. Try IPVS's `sh` (source hashing) scheduler in the move test.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Connections reset when a balancer is added or removed | New balancer refuses or re-hashes mid-flow packets (measured) | Same consistent hash everywhere; accept mid-flow packets (sloppy TCP) |
| One backend hot | Hash on source address only, many clients behind one NAT (measured: 300 of 300) | Hash the 5-tuple (`mh-port`) |
| Most connections reset when a backend changes | mod-N hashing (computed: 99% moved) | Consistent hashing; connection draining |
| Balancer tier saturated by downloads | NAT or proxy mode carries responses (measured: 100 MB for 50) | DSR |
| DSR backends ignore traffic | VIP missing on loopback, or ARP for the VIP answered | VIP on lo; `arp_ignore=1`, `arp_announce=2` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| L4 with DSR (Maglev, IPVS DR, Katran) | Scales to line rate; responses bypass | No L7, backend configuration, asymmetric paths |
| L4 NAT | Backends unchanged; sees both directions | Balancer carries responses |
| L7 proxy (Envoy, HAProxy) | Routing, retries, TLS, observability | CPU per request; connections terminate at the proxy |
| Connection tables only | Exact | State lost with the balancer |
| Consistent hashing plus tables | Survives balancer changes | Some flows move on backend changes |

## Production and senior notes

- **Layer the tiers:** routers ECMP to L4 balancers (DSR, consistent hashing), L4 to L7 proxies, proxies to services.
- **Make every balancer compute the same answer:** same hash, same backend list, same weights, rolled out together.
- **Drain, don't delete:** set a backend's weight to zero and wait for connections to finish before removing it.
- **Health-check from outside the data path** with DSR, since the balancer never sees responses.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Each balancer must share connection state." | A shared consistent hash let all 9 connections survive without it (measured). |
| "Maglev hashing spreads one client's connections." | IPVS's default hashed the source address only: 300 of 300 to one backend (measured). |
| "DSR is only about latency." | It removes the response bytes from the balancer: tens of kilobytes instead of 100 MB (measured). |
| "Consistent hashing moves nothing." | Removing 1 of 100 backends moved 1.6% of flows with Maglev (computed), more than the 1% minimum. |

## Interview section

### Say it out loud (about 60 seconds)

> Routers spread flows over a tier of L4 balancers with ECMP, so when a balancer dies, its flows land on others that
> never saw them. They survive if every balancer picks the backend with the same consistent hash of the 5-tuple and
> forwards mid-connection packets instead of dropping them; connection tables are only an optimisation. I tested that
> with IPVS's Maglev scheduler: nine long-lived connections moved to a second balancer and all nine carried on, on the
> same backends. Without accepting mid-flow packets all nine were reset, and with round robin most broke. Maglev also
> balances almost perfectly and moves few flows when a backend changes. Direct server return lets backends answer
> clients directly: for a 50 MB download the balancer carried 100 MB in NAT mode and tens of kilobytes with DSR.

### Fundamental

**Q1. What does a load balancer's consistent hash protect against?** Remapping flows that did not need to move when the
set of balancers or backends changes.

### Senior

**Q2. How do connections survive a balancer failure?** ECMP moves them to other balancers, which compute the same
backend from the same consistent hash and accept mid-flow packets.

**Q3. Why DSR?** Responses bypass the balancer, so the tier scales with requests, not responses.

### Staff

**Q4. Design the edge load-balancing tier for 10 Tb/s.** Anycast VIPs (I7) to many sites; at each site routers ECMP
to L4 balancers with Maglev and DSR or tunnelling; L7 proxies behind for TLS and routing; health checks and draining
automated; consistent configuration rollout to all balancers.

## One-screen cheat sheet

| | |
|---|---|
| Tier | routers ECMP → L4 (Maglev, DSR) → L7 → services |
| Survive balancer loss | same consistent hash + forward mid-flow packets (measured 9/9) |
| Maglev (computed) | balance ~1.00; 1.6% moved removing 1 of 100 |
| mod N (computed) | 99% moved |
| IPVS mh | source address only by default; `mh-port` adds the port (measured) |
| DSR | 50 MB download: balancer carried tens of KB vs 100 MB with NAT (measured) |

## Self-check

1. Why were all nine connections reset when the second balancer did not have sloppy TCP?
2. Why does a Maglev table need to be much larger than the number of backends?
3. What does a DSR backend need that a NAT backend does not?

<details markdown="1"><summary>Answers</summary>

1. IPVS created no entry for a non-SYN packet, so the packet went to the balancer's own TCP stack, which owns the VIP
   and had no such socket.
2. Balance comes from each backend owning about M/N slots; with M only a little larger than N some backends get one
   slot more than others, a large relative difference.
3. The VIP on a loopback interface, ARP settings so it does not answer for the VIP, and a route back to clients that
   does not go through the balancer.

</details>

## Sources

- Eisenbud et al., "Maglev: A Fast and Reliable Software Network Load Balancer", NSDI 2016.
  <https://research.google/pubs/maglev-a-fast-and-reliable-software-network-load-balancer/>
- Linux Virtual Server documentation (IPVS forwarding methods: NAT, direct routing, tunnelling).
  <http://www.linuxvirtualserver.org/>
- Linux kernel documentation: IPVS sysctls (`sloppy_tcp`). <https://docs.kernel.org/networking/ipvs-sysctl.html>
- `ipvsadm(8)` (schedulers including `mh` and the `mh-port` flag).
- Handbook lab: `labs/25-network-fabric/run-i5.sh` with `lb_tools.py` and `i5_maglev.py`, runs 1 and 2 on 2026-12-06
  (netshoot v0.17 by digest; IPVS in the Docker Desktop WSL 2 kernel 6.18).
