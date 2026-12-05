# I1 Data-centre topologies: Clos and leaf-spine

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [A10](../01-foundations/10-ip-routing-nat.md) (routing), [A15](../01-foundations/15-load-balancing.md)
(hashing). BGP itself is I2; this chapter uses it.

**Progress**

- [ ] I can draw a leaf-spine fabric and size it from port counts
- [ ] I can compute oversubscription and say which traffic it limits
- [ ] I can say how many spines a design needs and what one failure costs
- [ ] I can explain why Clos replaced the three-tier design

## Why this exists

Every large data centre built in the last fifteen years is some form of Clos fabric. Interviews for network,
platform and AI-infrastructure roles ask you to size one and to reason about its failures: "How many spines?" and
"What is the failure domain?" This chapter answers both with arithmetic and with a small fabric you can run: six FRR
routers in Docker with eBGP, ECMP and links shaped to 100 Mbit/s, where capacity and failures can be measured. Lab:
`labs/25-network-fabric/run-i1.sh`, runs 1 and 2 on 2026-12-05, 11/11 checks each.

## Mental model

```text
          spine1          spine2                 every leaf connects once to every spine
          /  |  \ \      / / |  \                spines = uplinks per leaf
     leaf1 leaf2 leaf3 leaf4                     leaves  <= ports per spine
       |     |     |     |                       any leaf to any leaf: 2 hops up/down, N equal-cost paths
     hosts hosts hosts hosts

  oversubscription = leaf down capacity / leaf up capacity        (contention between racks, not within one)
  one spine lost   = 1/N of capacity + loss for its flows until detection
  one leaf lost    = its single-homed servers
```

## How it actually works

### From three tiers to Clos (documentation)

The older design had access switches, an aggregation pair and a core pair, built for traffic entering and leaving the
data centre. Spanning tree blocked redundant layer-2 links, and the aggregation and core boxes were large, expensive and
few. Traffic became mostly east-west, server to server. A folded Clos network (named after Charles Clos's 1950s
telephone-switch design) gives every pair of leaves the same number of equal-cost paths through identical switches.
RFC 7938 describes how large operators run it: layer 3 to the rack, eBGP on every link, ECMP across all paths.

### Sizing (computed)

`labs/25-network-fabric/i1_size.py` does the arithmetic:

| Design | Oversubscription | Spines | Max leaves | Max server ports | Capacity left after one spine fails |
|---|---|---|---|---|---|
| 48 × 25G down, 8 × 100G up, 64-port spines | 1.5:1 | 8 | 64 | 3,072 | 87.5% |
| 48 × 25G down, 6 × 100G up, 64-port spines | 2:1 | 6 | 64 | 3,072 | 83% |
| 32 × 100G down, 8 × 400G up, 64-port spines | 1:1 | 8 | 64 | 2,048 | 87.5% |
| 32 × 400G down, 32 × 400G up (AI-style, 1:1) | 1:1 | 32 | 64 | 2,048 | 97% |
| The lab: 1 host × 300M down, 2 × 100M up | 1.5:1 | 2 | 4 | 4 | 50% |

The rules behind it:

- **Spines = uplinks per leaf**, since each leaf connects once to each spine. More spines mean finer failure
  granularity and more paths.
- **Leaves ≤ ports per spine.** The spine's radix caps a three-stage fabric.
- **Five stages** go further: each spine gives half its ports to leaves and half to a super-spine layer, and pods of
  leaves and spines hang off the super-spines. From the first design with 64-port super-spines: 64 pods of 1,536
  ports, 98,304 server ports (computed).
- **Oversubscription belongs at the leaf.** RFC 7938 puts it there so contention has one place: within a rack the
  servers get full speed, between racks they share the uplinks.

### The lab fabric (measured)

Two spines (AS 65000), four leaves (AS 65001 to 65004), eBGP on every link with FRR's `datacenter` defaults, a host
per leaf and a second host on leaf 1. Every leaf learned every other leaf's host prefix with two next hops, one per
spine (12 of 12), and a packet from host 1 to host 4 crossed leaf, spine and leaf in four hops. Spines share one AS so
a route cannot go back up through another spine: a spine discards any route whose AS path already contains 65000. The
negotiated BGP timers were a 3-second keepalive and a 9-second hold time.

### Capacity and ECMP (measured)

Links shaped with `tc`: 100 Mbit/s each way on every leaf-spine link, 300 Mbit/s on host access.

| Traffic (iperf3, 8 s) | Runs 1 and 2 |
|---|---|
| 16 TCP flows, host 1 to host 4 (across the fabric) | 190.1 and 190.3 Mbit/s |
| 1 TCP flow, same hosts | 95.7 and 95.5 Mbit/s |
| 8 TCP flows, host 1 to its neighbour on leaf 1 | 286.4 and 285.7 Mbit/s |
| Bytes carried by spine 1 and spine 2 during the 16-flow test | 97.6 and 97.5 MB in run 1; 97.5 and 97.5 MB in run 2 |

Across the fabric the leaf's two uplinks are the limit: 1.5:1 oversubscription in action. Within the leaf, traffic
never touches an uplink. One flow uses one spine: ECMP hashes the 5-tuple (Linux with
`fib_multipath_hash_policy=1`) so packets of a flow stay in order on one path.

The hash also means few flows can collide. An earlier version of the script used 8 flows, and in one of its runs
all 8 hashed onto spine 2: spine 1 carried 4 KB, spine 2 carried 96 MB, and the 8 flows together got 94.7 Mbit/s,
one link's worth. With two equal paths, 8 random flows all land on the same one with probability 2 × (1/2)⁸ = 1/128
(computed); with 16 flows, 1 in 32,768. Few large flows are the normal case for storage replication and AI
training, which is why those fabrics need more than plain ECMP (I10).

### Failures (measured)

Thirty-two UDP flows (16 source ports from each of two hosts, 50 packets per second each) probed the fabric while
spine 1 failed in two different ways:

| | Spine 1's links go down (data plane dead) | Spine 1's routing process frozen (kernel still forwarding) |
|---|---|---|
| Time until leaf 1 dropped to one next hop | 7.5 and 8.8 s | 11.1 and 11.6 s (approximate: timed before `docker pause`, which itself takes a second or two) |
| Flows that lost packets | 14 and 24 of 32 | 0 of 32 |
| Longest loss on one flow | 8.7 and 9.0 s | none |
| 16-flow throughput afterwards | 94.4 and 94.5 Mbit/s | |

When the spine's interfaces went down, the leaves' side of each link stayed up (Docker bridges sit in between), so the
leaves only noticed when BGP's hold timer expired. Every flow hashed through spine 1 was blackholed for about the
hold time, and the others never noticed. On a real cable cut the leaf's interface usually goes down too, and FRR's
`bgp fast-external-failover` (on by default, documentation) drops the eBGP session at once; the hold timer decides
when the link stays up, as with a hung ASIC or a fault behind an intermediate device. When only the routing process froze, the kernel kept forwarding, so not a
packet was lost; the leaves still withdrew the spine at hold expiry and capacity halved anyway. Real switches fail
both ways: a dead ASIC with sessions up, or a crashed control plane with forwarding intact.

A leaf failure (its container frozen) took host 4 off the fabric while host 1 and host 2 kept talking: the leaf is
the failure domain of every server attached only to it.

## Hands-on

```bash
bash labs/25-network-fabric/run-i1.sh     # Docker; about 10 minutes on Docker Desktop for Windows
```

Exercises:

1. Change `fabric_up ... 2 4` to three spines and three leaves. Predict the 8-flow throughput before and after a
   spine failure.
2. Set `net.ipv4.fib_multipath_hash_policy=0` (layer-3 hash) in `fabric.sh`. What happens to the 16-flow test?
3. Use `i1_size.py` for 2,000 servers at 25G with 3:1 oversubscription.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Traffic lost for seconds after a spine fails, only for some flows | Failure detected by BGP hold timer (measured: about 9 s) | BFD; link-down detection; shorter timers (I2, I3) |
| One big transfer limited to one link's speed | ECMP is per flow (measured) | More flows; flowlet or packet spraying (I10) |
| Capacity drops though nothing is dropping packets | Control plane down, data plane fine (measured) | Monitor both; graceful restart decisions |
| Uneven spine load | Few large flows hashed together | Check hash inputs; more flows; adaptive routing |
| Rack outage | Single-homed servers on a failed leaf (measured) | Spread replicas across racks; dual-homing |
| Fabric full at 64 leaves | Spine radix | Bigger spines or five stages |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Few large spines | Fewer boxes and cables | Each failure or upgrade takes a large share |
| Many small spines | Fine failure granularity | More cabling and optics |
| 1:1 fabric | No contention between racks | Twice the uplinks of 2:1 |
| Oversubscribed fabric | Cheaper | Contention for east-west traffic |
| Three stages | Simple, one hop through the spine | Size capped by spine radix |
| Five stages | Very large | More hops, more ASN planning |
| Dual-homed servers (MLAG or EVPN multihoming) | A leaf failure is not a server outage | Twice the leaf ports; more complex |

## Production and senior notes

- **Size from the leaf outwards:** server ports, oversubscription target, uplinks, spines, spine radix.
- **Detection time is the real failure cost.** Redundancy decides capacity after a failure; detection decides how
  much traffic is lost before it.
- **Drain before maintenance.** Move traffic off a spine with BGP before touching it (I2), rather than relying on
  failure detection.
- **Treat racks as failure domains** in schedulers and replica placement (topology spread, H6).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "ECMP balances packets." | It balances flows; one flow got one path's 100 Mbit/s, and 8 flows once all hashed onto one spine (measured). |
| "Two spines is enough redundancy." | One failure halves capacity (measured) and blackholes its flows until detection. |
| "If BGP is down, the switch is down." | A frozen routing process lost no packets while the leaves withdrew it (measured). |
| "Oversubscription limits all traffic." | Only traffic between leaves; within a leaf is unaffected (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> A leaf-spine fabric connects every leaf to every spine, so any two racks are two hops apart over as many
> equal-cost paths as there are spines. The leaf's uplinks set the spine count, the spine's ports set the leaf count,
> and the ratio of server ports to uplinks is the oversubscription, which I keep at the leaf. In a small FRR fabric I
> built, sixteen flows across the fabric got about 190 Mbit/s over two 100-Mbit uplinks, one flow got one path's 95,
> and traffic within the rack wasn't limited. In one run eight flows all hashed onto the same spine and got 95. When a spine's data plane died, only the flows hashed to it were lost,
> for about the 9-second BGP hold time, and capacity halved. When only its routing process froze, nothing was lost
> but the leaves still took it out. So the failure domain of a spine is 1/N of capacity plus whatever traffic is
> lost before detection, and a leaf is a rack.

### Fundamental

**Q1. What limits traffic between two servers on different leaves?** The source leaf's uplinks, shared by everything
on that leaf; ECMP spreads flows over them, and one flow gets at most one link.

### Senior

**Q2. How many spines?** As many as uplinks per leaf, chosen from the oversubscription target and how much capacity
you can lose in one failure; spine ports cap the leaves.

**Q3. What is the failure domain of a spine, a leaf, a link?** Spine: 1/N of capacity, its flows until detection.
Leaf: its single-homed servers. Link: 1/N of that leaf's uplink capacity.

### Staff

**Q4. Design the fabric for a 4,000-GPU training cluster.** 1:1 throughout, rail-optimised leaves (I10), enough
spine radix or a third stage for the GPU count, dual planes if possible, BFD or fast link detection, and placement
that keeps a job's traffic within as few leaves as possible.

## One-screen cheat sheet

| | |
|---|---|
| Spines | = uplinks per leaf |
| Leaves | ≤ ports per spine |
| Oversubscription | leaf down ÷ leaf up; at the leaf only |
| Measured | 16 flows ~190 Mbit/s on 2 × 100; 1 flow 95; within leaf ~280; 8 flows once all on one spine: 95 |
| Spine fails | capacity ÷ 2 (with 2 spines); its flows lost ~9 s (hold time) |
| Control plane hangs | routes withdrawn, no loss |
| ASNs | spines share one; one per leaf (RFC 7938) |
| Five stages | super-spines over pods: 98,304 ports from 64-port parts (computed) |

## Self-check

1. A leaf has 32 × 100G down and 4 × 400G up. Oversubscription and spines?
2. Why did one TCP flow get only 95 Mbit/s with 200 Mbit/s of uplinks?
3. Why did a frozen spine routing process cost no packets?

<details markdown="1"><summary>Answers</summary>

1. 3,200 ÷ 1,600 = 2:1, four spines.
2. ECMP hashes each flow onto one path; one path is one 100 Mbit/s link.
3. Forwarding is done by the kernel (or ASIC), which kept running; only the routing process stopped. The leaves
   withdrew the spine when the hold timer expired, so traffic moved without loss.

</details>

## Sources

- RFC 7938, Use of BGP for Routing in Large-Scale Data Centers. <https://www.rfc-editor.org/rfc/rfc7938>
- FRRouting documentation: BGP (`frr defaults datacenter`, multipath). <https://docs.frrouting.org/en/latest/bgp.html>
- Linux kernel documentation: `fib_multipath_hash_policy` in ip-sysctl.
  <https://docs.kernel.org/networking/ip-sysctl.html>
- Handbook lab: `labs/25-network-fabric/run-i1.sh` with `fabric.sh`, `gen_frr.py`, `i1_size.py`, `udp_probe.py` and
  `fab_events.py`, runs 1 and 2 on 2026-12-05 (FRR 10.6.2 and netshoot v0.17 by digest).
