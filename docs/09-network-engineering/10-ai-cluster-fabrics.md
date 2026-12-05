# I10 Fabrics for AI clusters: InfiniBand, RoCE, congestion control

**Reading time:** 35 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [I1](01-clos-leaf-spine.md) and [I3](03-ospf-isis-ecmp.md) (Clos, ECMP), [H9](../08-ai-gpu-infra/09-storage-networking-training.md)
(training traffic).

**Progress**

- [ ] I can explain RDMA and why AI clusters use it
- [ ] I can compare InfiniBand and RoCE, and explain PFC, ECN and DCQCN
- [ ] I can explain why collective-communication traffic is hard for ECMP
- [ ] I can describe a rail-optimised fabric

## Why this exists

Training a large model spreads it over thousands of GPUs that exchange gradients or activations every step, in
collective operations (all-reduce, all-gather, reduce-scatter) where the step ends only when the slowest transfer does.
The network then decides how much of the GPU spend turns into training. Interviewers ask "InfiniBand or RoCE?", "What
is a PFC storm?" and "Why are AI flows hard for ECMP?" RDMA and lossless Ethernet cannot run in Docker, so this chapter
measures the two mechanisms underneath on the I1 fabric with four spines: ECMP collisions for a ring step with few
large flows, and incast into one port with and without ECN. Lab: `labs/25-network-fabric/run-i10.sh`, runs 1 and 2 on
2026-12-06, 6/6 checks each.

## Mental model

```text
 GPU ── NIC (RDMA: memory to memory, no kernel, no copies) ── leaf ── spine ── leaf ── NIC ── GPU
 collectives: every GPU sends large, equal, synchronised transfers; step time = slowest transfer
 InfiniBand:  credit-based link layer (lossless by design), subnet manager, adaptive routing
 RoCE v2:     RDMA over UDP/IP on Ethernet; wants no loss → PFC (pause per priority) + ECN marking + DCQCN (rate
              control at the sender)
 rail-optimised: GPU k of every server connects to leaf k ("rail k"), so most collective traffic stays one hop
```

## How it actually works

### RDMA, InfiniBand and RoCE (documentation)

Remote direct memory access lets a NIC read and write another host's memory (with GPUDirect RDMA, GPU memory)
without the CPU or kernel on the data path: low latency, little CPU and line-rate transfers. RDMA transports react
badly to loss (go-back-N retransmission in common RoCE NICs), so the network should not drop.

**InfiniBand** is a separate fabric built for this: credit-based flow control at the link layer means a sender only
transmits when the receiver has buffer, so there is no congestion loss; a subnet manager programs routes; switches
support adaptive routing. **RoCE v2** carries the same RDMA transport in UDP/IP over Ethernet, using data-centre
switches and the operational tools of an IP network. To approach losslessness it uses:

- **PFC** (priority flow control, IEEE 802.1Qbb): a switch whose queue for one traffic class fills sends a pause frame
  upstream for that class. It prevents drops but spreads congestion backwards; in the worst case pauses form a cycle
  or a misbehaving NIC keeps pausing its switch (a **PFC storm**), stalling unrelated traffic far away. PFC watchdogs
  that drop or ignore pauses after a while are standard protection.
- **ECN** marking: switches mark packets when queues grow, before they are full.
- **DCQCN**: the receiving NIC turns ECN marks into congestion notifications and the sending NIC cuts its rate, so
  queues stay short and PFC rarely triggers.

Newer designs (for example Ultra Ethernet, and NICs with packet spraying and selective retransmission) aim to tolerate
some loss and spread packets over all paths instead of relying on PFC.

### Why collective traffic is hard for ECMP (computed, measured)

ECMP hashes each flow onto one path (I1, I3). Collectives produce few, large, long flows of equal size, and a step
waits for the slowest. `i10_collide.py` computes what random placement does (equal flows, fair sharing):

| Uplinks | Flows | P(no two flows share an uplink) | Step efficiency |
|---|---|---|---|
| 4 | 4 | 0.093 | 47% |
| 4 | 16 | 0 | 65% |
| 8 | 8 | 0.002 | 38% |
| 64 | 64 | 0 | 25% |
| 64 | 512 | 0 | 52% |

The lab ran one step of a ring: each of four hosts sent to the next leaf's host at once, over 4 spines with every
leaf-spine link shaped to 100 Mbit/s (400 Mbit/s of uplinks per host):

| Ring step | Per-host throughput (Mbit/s), runs 1 and 2 | Slowest single flow |
|---|---|---|
| 4 TCP flows per host | 285.5, 190.7, 191.0, 272.0 and 188.1, 187.8, 188.6, 281.4 | 21.3 and 6.2 Mbit/s |
| 16 TCP flows per host | 365.0 to 376.8 and 373.6 to 380.3 | 5.4 and 5.8 Mbit/s |

With 4 flows, hosts whose flows collided used only two or three of their four uplinks: about 190 Mbit/s instead of
400. With 16 flows every host used all four uplinks. But the slowest flow, which would finish a collective step last,
was far below a fair share in both cases: on top of hash collisions, TCP flows sharing a shaped link did not share it
fairly. Real collectives see the same two effects (uneven paths, uneven congestion control), which is why NCCL spreads
each transfer over several channels and queue pairs, and why AI fabrics use adaptive routing, packet spraying,
rail-optimised topologies and job placement that keeps traffic within as few switches as possible.

### Incast and ECN (measured)

All-to-all and reduce steps make many senders converge on one receiver: incast. Hosts 1, 2 and 3 each sent 4 TCP
flows to host 4 through a 100 Mbit/s port while 16 small UDP flows from another host measured round-trip time through
the same port:

| Port queue | Goodput | Sender retransmits | Small flows' median RTT | Drops / ECN marks at the port |
|---|---|---|---|---|
| Drop-tail (50 ms buffer) | 97.0 and 105.1 Mbit/s | 942 and 1,201 | 53.6 and 53.8 ms | 142 and 154 / 0 |
| fq_codel, no ECN | 95.4 Mbit/s, both runs | 5,835 and 5,869 | 0.75 and 0.73 ms | 3,540 and 3,630 / 0 |
| fq_codel with ECN, senders request ECN | 95.4 and 96.8 Mbit/s | 2 and 1 | 0.73 and 0.74 ms | 0 / 1,750 and 1,774 |

Goodput is iperf3's receiver figure; drop-tail's 105.1 Mbit/s slightly above the 100 Mbit/s shaper is probably
the shaper's burst allowance and measurement windows (inferred). A deep drop-tail queue filled up, and every small flow behind it waited about 50 ms. An active queue manager kept the
queue short but did so by dropping, thousands of retransmissions. With ECN the switch marked packets instead and the
senders slowed down: short queues, near-zero loss and full goodput. That is the job ECN and DCQCN do for RoCE, with the
NIC instead of TCP reacting to marks; PFC is the safety net underneath.

### Rail-optimised fabrics (documentation)

An 8-GPU server has 8 NICs, one per GPU. In a rail-optimised design NIC k of every server connects to leaf (rail) k,
so traffic between GPU k of different servers, most of a well-placed collective, crosses one switch. Traffic between
rails goes through the spines or uses NVLink inside the server to change rails first. Fabrics are built 1:1 (no
oversubscription; I1), often with separate front-end (storage, management) and back-end (GPU) networks.

## Hands-on

```bash
bash labs/25-network-fabric/run-i10.sh     # Docker; about 12 minutes on Docker Desktop for Windows
```

Exercises:

1. Use `i10_collide.py` for 8 uplinks and 8, 32 and 128 flows. How many flows does a step need to reach 80%?
2. Change the incast to 6 senders. What happens to the drop-tail RTT and the ECN marks?
3. Rebuild with `HASH=0` and repeat part A. What does the layer-3 hash do to a ring step?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Training step time varies, GPUs idle in collectives | ECMP collisions of large flows (measured: ~190 of 400 Mbit/s) | More channels, adaptive routing, spraying, rail-optimised placement |
| Latency spikes for small RPCs during training | Deep queues from incast (measured: ~50 ms) | AQM, ECN, separate traffic classes |
| Throughput collapses, retransmissions soar | Drops on RDMA or AQM without ECN (measured: thousands) | ECN/DCQCN, lossless class |
| Whole fabric stalls from one NIC | PFC storm or pause deadlock | PFC watchdog, deadlock-free routing, limit PFC classes |
| One job slows others | Shared fabric without isolation | Separate classes, job placement, dedicated back-end network |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| InfiniBand | Lossless by design, mature RDMA, adaptive routing | Separate fabric, skills and tooling; vendor concentration |
| RoCE v2 | Ethernet economics and operations | PFC, ECN and DCQCN tuning; PFC risks |
| Loss-tolerant Ethernet (spraying, selective retransmit) | No PFC, uses all paths | Newer NICs and switches |
| Rail-optimised topology | One hop for most collective traffic | Cabling; placement constraints |
| Shared front end and back end | Fewer networks | Interference between storage and training traffic |

## Production and senior notes

- **Measure step time and bus bandwidth** (NCCL tests) per job; the network is visible in GPU utilisation only as
  idle time in collectives (H18).
- **Tune ECN thresholds before relying on PFC**, enable PFC watchdogs, and alert on pause frames.
- **Place jobs topology-aware** (H6): same rail group, same pod.
- **Separate traffic classes** for storage, management and collectives.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "More bandwidth fixes training slowness." | Collisions left half the uplinks idle for some hosts (measured). |
| "PFC makes Ethernet lossless, problem solved." | It moves congestion upstream and can deadlock; ECN/DCQCN must keep queues short. |
| "AQM alone is enough." | fq_codel cut latency but dropped thousands of packets without ECN (measured). |
| "Many flows always balance." | All four uplinks were used with 16 flows, yet the slowest flow was far below fair share (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> AI training does collectives: every GPU sends large, synchronised transfers and the step waits for the slowest one.
> RDMA moves that data NIC to NIC without the CPU, over InfiniBand, which is lossless by design, or over RoCE on
> Ethernet, which uses ECN and DCQCN to keep queues short and PFC pauses as a safety net, with the risk of pause storms
> and deadlocks. ECMP struggles because a few large flows collide: in a small lab with four 100-megabit uplinks, a ring
> step with four flows per host left some hosts on two uplinks, about 190 megabits instead of 400; sixteen flows used
> all four. For incast, a deep drop-tail queue made small flows wait 50 milliseconds, an AQM without ECN fixed latency
> but caused thousands of retransmissions, and with ECN the switch marked instead of dropping: two retransmissions. So
> AI fabrics are 1:1, rail-optimised, use adaptive routing or spraying, and tune ECN carefully.

### Fundamental

**Q1. What is RDMA?** NIC-to-NIC transfers between application (or GPU) memory without the kernel or extra copies.

### Senior

**Q2. InfiniBand or RoCE?** InfiniBand for lossless-by-design performance and mature tooling; RoCE for Ethernet
economics and operations, at the cost of PFC/ECN/DCQCN tuning.

**Q3. What is a PFC storm?** Pause frames propagating or persisting (a faulty NIC, a pause cycle) so that queues stop
draining across the fabric; watchdogs and deadlock-free designs prevent it.

### Staff

**Q4. Design the network for a 16,000-GPU training cluster.** Separate back-end fabric, 1:1, rail-optimised leaves,
spines or a third tier sized for the GPU count; RoCE with ECN/DCQCN tuned and PFC watchdogs, or InfiniBand; adaptive
routing; topology-aware scheduling; NCCL tests in acceptance; telemetry on pauses, ECN marks and per-job bus bandwidth.

## One-screen cheat sheet

| | |
|---|---|
| Collectives | step = slowest transfer |
| ECMP collisions | 4 flows on 4 uplinks: 9% chance no collision; ~47% efficiency (computed) |
| Measured ring step | 4 flows: some hosts ~190 of 400 Mbit/s; 16 flows: all ~375 |
| Incast | drop-tail ~50 ms RTT; fq_codel 0.7 ms but thousands of retransmits; + ECN: 2 retransmits (measured) |
| RoCE | PFC (no drop, risk of storms) + ECN + DCQCN |
| Rail-optimised | NIC k → leaf k |

## Self-check

1. Why does a collective step's time depend on the slowest flow?
2. What did ECN change compared with fq_codel alone?
3. Why can PFC hurt traffic that is not congested?

<details markdown="1"><summary>Answers</summary>

1. Every participant must receive its data before the next step can start; the operation is synchronous.
2. The queue signalled congestion by marking instead of dropping, so senders slowed without losing packets:
   retransmissions fell from thousands to almost none.
3. A pause stops a whole traffic class on a link, including flows only passing through on their way elsewhere, and
   pauses can propagate hop by hop.

</details>

## Sources

- IEEE 802.1Qbb, Priority-based Flow Control. <https://1.ieee802.org/dcb/802-1qbb/>
- Zhu et al., "Congestion Control for Large-Scale RDMA Deployments" (DCQCN), SIGCOMM 2015.
  <https://conferences.sigcomm.org/sigcomm/2015/pdf/papers/p523.pdf>
- Guo et al., "RDMA over Commodity Ethernet at Scale", SIGCOMM 2016.
  <https://www.microsoft.com/en-us/research/publication/rdma-over-commodity-ethernet-at-scale/>
- RFC 3168, The Addition of Explicit Congestion Notification (ECN) to IP. <https://www.rfc-editor.org/rfc/rfc3168>
- NVIDIA NCCL documentation (channels, environment variables). <https://docs.nvidia.com/deeplearning/nccl/user-guide/docs/>
- Handbook lab: `labs/25-network-fabric/run-i10.sh` with `i10_collide.py`, runs 1 and 2 on 2026-12-06 (FRR 10.6.2,
  netshoot v0.17, by digest).
