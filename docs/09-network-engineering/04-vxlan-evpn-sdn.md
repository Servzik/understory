# I4 VXLAN, EVPN and SDN

**Reading time:** 35 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [I1](01-clos-leaf-spine.md) and [I2](02-bgp.md) (the fabric and BGP), [C11](../03-kubernetes/11-cluster-networking.md)
(overlays in Kubernetes).

**Progress**

- [ ] I can explain what an overlay is and why routed fabrics need one
- [ ] I can describe VXLAN encapsulation and what it costs in MTU and visibility
- [ ] I can explain EVPN's route types and why EVPN replaced flood-and-learn
- [ ] I can compare BGP EVPN with controller-based SDN

## Why this exists

I1 to I3 built a routed fabric: layer 3 to every rack. Some workloads still want layer 2 across racks: virtual
machines that keep their IP when they move, tenants with overlapping addresses, legacy clustering. An overlay gives
them that on top of the routed underlay. Interviewers ask "Why EVPN over flood-and-learn?" and "What does the overlay
cost in MTU and visibility?" This chapter answers with EVPN running on the I1 fabric: a tenant subnet stretched over
three leaves, a capture on the spines, an MTU test and a host moving between racks. Lab:
`labs/25-network-fabric/run-i4.sh`, runs 1 and 2 on 2026-12-20, 9/9 checks each. The host move is
measured from those runs; the other figures are from 2026-12-06.

## Mental model

```text
 tenant host ── bridge ── VTEP (leaf) ═══ VXLAN over the routed fabric (UDP 4789) ═══ VTEP (leaf) ── bridge ── host
 inner frame:  [Ethernet | IP | payload]
 on the wire:  [outer Ethernet | outer IP (VTEP loopbacks) | UDP (src port = hash of inner flow) | VXLAN (24-bit VNI) | inner frame]
               +50 bytes

 control plane:  flood-and-learn: static flood lists, MACs learned from flooded data
                 BGP EVPN:        type 3 routes build flood lists, type 2 routes carry MAC (and IP) addresses
```

## How it actually works

### VXLAN (documentation, measured)

RFC 7348 wraps an Ethernet frame in UDP: an 8-byte VXLAN header with a 24-bit VXLAN network identifier (VNI, about 16
million segments against 4,094 VLANs), UDP to port 4789, outer IP between the two tunnel endpoints (VTEPs), and an
outer Ethernet header: 50 bytes for IPv4. The outer UDP source port should be a hash of the inner flow so the
underlay's ECMP spreads tunnelled traffic.

In the lab each VTEP is a Linux `vxlan` device sourced from the leaf's loopback and attached to a bridge with the
tenant's port. A capture on both spines while 16 tenant flows ran showed packets from 10.0.0.1 to 10.0.0.4 on UDP
port 4789, `VXLAN, flags [I] (0x08), vni 100`, with the tenant packet inside, and the 16 flows used 19 different
outer source ports (measured). Nearly all of them crossed spine 1, though: 646 and 648 leaf-1-to-leaf-4 tunnel
packets on spine 1 against 0 and 4 on spine 2. Varying source ports help switches that hash the outer header; leaf 1's
own Linux VXLAN device appears to send everything for one remote VTEP over one cached route (inferred from the
per-destination route cache in the kernel's VXLAN driver; the lab did not test it further). The spines forward
on outer addresses alone and hold no tenant state: no VNI and no VXLAN device (measured).

### EVPN (documentation, measured)

Flood-and-learn VXLAN needs every VTEP to be configured with every other VTEP's address (a static flood list:
n × (n − 1) entries for n VTEPs, computed), floods broadcast, unknown-unicast and multicast (BUM) traffic to all of
them, and learns remote MACs from the data it receives. BGP EVPN (RFC 7432, adapted to VXLAN by RFC 8365) puts this in
the control plane:

| Route type | Carries | Used for |
|---|---|---|
| 1 Ethernet auto-discovery | Ethernet segment, aliasing | Multihoming, fast withdrawal |
| 2 MAC/IP advertisement | A MAC (and optionally IP) behind a VTEP | Forwarding tables without flooding; ARP suppression |
| 3 Inclusive multicast | "I am a VTEP for this VNI" | Building the BUM flood list |
| 4 Ethernet segment | Designated forwarder election | Multihoming |
| 5 IP prefix | A prefix in a tenant VRF | Routing between subnets |

In the lab, leaf 1 learned the two other VTEPs from their type-3 routes and built its flood list from them, 2
entries with no static configuration, and installed the remote tenants' MACs from type-2 routes as `extern_learn`
entries pointing at each VTEP's loopback (measured). Tenant pings crossed the routed fabric at layer 2
(3 of 3 pings to leaf 4's and leaf 2's tenants in both runs). The spines simply relayed the EVPN routes with the next hop unchanged.

### MAC mobility (measured)

When a MAC appears behind a new VTEP, that VTEP advertises it with a higher sequence number in the MAC mobility
extended community, and everyone switches to it. The lab moved leaf 4's tenant host to leaf 2 as a live migration does:
the old host fell silent while its switch port stayed up, and a host with the same MAC and IP appeared on leaf 2. Leaf 1
pointed the MAC at leaf 2 2.8 and 2.7 s after the move began (including `docker exec` time), FRR showed
`Remote VTEP: 10.0.0.2` with `Remote Seq: 1`, and the host answered again (3 of 3 pings).

Two variations are worth knowing. When the old host's link was cut instead, leaf 4 withdrew the MAC before leaf 2
advertised it, so nothing had to outbid anything and the sequence stayed at 0. And when an earlier version of the lab left
the old host running by mistake, the two copies took the MAC from each other: the sequence reached 3 or 4, and in one run
leaf 1 ended up pointing at the old leaf. A sequence number that keeps climbing means a duplicate MAC or a loop, not a move.

### The cost: MTU and visibility (measured)

VXLAN adds 50 bytes. With a 1,500-byte underlay, tenant packets with the don't-fragment bit set behaved like this:

| Tenant IP packet, DF set | Result (both runs) |
|---|---|
| 1,450 bytes | delivered |
| 1,451 bytes, first attempt | lost |
| 1,451 bytes, next attempt | `EMSGSIZE` at the sender: its route to the remote tenant now had `mtu 1450` |

RFC 7348 forbids VTEPs from fragmenting. Linux's VXLAN device dropped the oversized packet and sent the sender an ICMP
"fragmentation needed", so the second attempt failed locally with a learned path MTU of 1,450. That works only when
ICMP reaches the sender; where it is filtered, large packets vanish while small ones work, the classic MTU black hole.
The fixes are to raise the underlay MTU (jumbo frames, 9,000 or more, so tenants keep 1,500), or to give tenants a
1,450-byte MTU and clamp TCP's MSS.

Visibility: the underlay sees loopback-to-loopback UDP. Flow logs, ACLs, NetFlow and ECMP hashing on the spines work
on outer headers; tenant addresses are visible only to tools that decode VXLAN (tcpdump does on port 4789). Troubleshooting
needs both views and a mapping from VNI to tenant.

### SDN and controllers (documentation)

EVPN is a distributed control plane: every VTEP runs BGP. Controller-based software-defined networking centralises
it: a controller programs forwarding (OpenFlow in early designs, or OVSDB and vendor APIs) in switches or in
hypervisor virtual switches. Cloud networks are the largest examples: VPCs are overlays programmed by the provider's
controller, with encapsulation at the host (for instance AWS's Nitro cards). Trade-offs: a controller has a global
view and can enforce policy centrally, but it is a dependency for every change and must scale; EVPN is standard and
vendor-neutral, and keeps working when a management system fails.

Kubernetes CNIs make the same choice (C11): Flannel's VXLAN backend and Calico's VXLAN mode are overlays, Calico in
BGP mode and Cilium's native routing are not.

## Hands-on

```bash
bash labs/25-network-fabric/run-i4.sh     # Docker; about 8 minutes on Docker Desktop for Windows
```

Exercises:

1. Add leaf 3 as a VTEP for VNI 100. Which routes appear, and which configuration did you not have to change?
2. Raise every fabric interface's MTU to 9,000. What is the largest DF packet a tenant can send now?
3. Remove `attribute-unchanged next-hop` from the spines. What happens to the tunnels, and why?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Small requests work, large ones hang | Overlay MTU black hole (measured: 1,451 bytes lost) | Jumbo underlay; tenant MTU 1,450; MSS clamping; allow ICMP |
| A VTEP gets no BUM traffic | Missing type-3 route or static flood entry | `show evpn vni`; flood list in `bridge fdb` |
| Traffic goes to a host's old rack | MAC move not advertised, or sequence numbers wrong | `show evpn mac`; host must send a frame after moving |
| Tunnels point at a spine | eBGP changed the EVPN next hop | `attribute-unchanged next-hop` on spines |
| Uneven fabric load for tunnelled traffic | Outer source port not derived from the inner flow, or a VTEP that caches one route per remote (measured: ~99% on one spine) | Check source-port entropy and the VTEP's own path choice |
| Underlay tools blind to tenants | Encapsulation | VXLAN-aware capture; VNI-to-tenant mapping |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Pure layer 3 (no overlay) | Simplest, full visibility | No layer 2 across racks; IPs tied to racks |
| VXLAN flood-and-learn | No control plane | Static flood lists (n(n−1)), flooding, slow learning |
| VXLAN with BGP EVPN | Standard control plane, MAC mobility, ARP suppression, multihoming | BGP EVPN to operate |
| Controller SDN | Central policy and view | Controller dependency and scale |
| Geneve | Extensible options | Less hardware support than VXLAN |

## Production and senior notes

- **Raise the underlay MTU first** so tenants keep 1,500; verify end to end with DF probes.
- **Keep layer 2 domains small** even in an overlay: broadcast storms and loops travel through tunnels too.
- **Use type-5 routes and distributed gateways** so routing between tenant subnets happens at the first leaf.
- **Monitor both layers:** underlay health and per-VNI MAC counts, moves and flaps.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "VXLAN needs multicast in the underlay." | Only for multicast-based BUM; EVPN builds ingress-replication lists (measured: 2 entries, no static config). |
| "The fabric routes tenant traffic." | The spines saw only loopback-to-loopback UDP and held no tenant state (measured). |
| "Big packets just get fragmented." | VTEPs must not fragment; the first oversized packet was dropped (measured). |
| "EVPN is only for data centres." | It started as an MPLS VPN technology for carriers (RFC 7432). |

## Interview section

### Say it out loud (about 60 seconds)

> An overlay gives tenants layer 2 on top of a routed fabric. VXLAN wraps each frame in UDP with a 24-bit VNI,
> between tunnel endpoints on the leaves: 50 bytes of overhead, and the outer source port is a hash of the inner flow
> so ECMP still spreads it. Flood-and-learn needs static flood lists and learns MACs by flooding. EVPN replaces that
> with BGP: type-3 routes build the flood lists, type-2 routes carry MACs and IPs, sequence numbers handle moves. I ran
> it on a small FRR fabric: leaves learned each other as VTEPs and each other's tenant MACs from BGP, the spines saw
> only loopback-to-loopback UDP, and a host that moved racks was followed through a mobility sequence number. The
> cost showed up in MTU: on a 1,500-byte underlay, 1,450-byte packets crossed and the first 1,451 was dropped, so I'd
> run jumbo frames underneath.

### Fundamental

**Q1. What does VXLAN add to a packet?** Outer Ethernet, outer IP, UDP and the VXLAN header with the VNI: 50 bytes
for IPv4.

### Senior

**Q2. Why EVPN over flood-and-learn?** No static flood lists, MACs learned before traffic floods, MAC mobility,
ARP suppression, multihoming and type-5 routing, all with a standard protocol.

**Q3. What does the overlay cost?** 50 bytes of MTU (measured), visibility (underlay tools see tunnels), another
control plane to run, and harder troubleshooting across two layers.

### Staff

**Q4. Would you build a new data centre with an overlay?** Only for workloads that need layer 2 mobility or tenant
isolation; otherwise pure layer 3 with routing on the host. If yes: EVPN with distributed gateways, jumbo underlay,
small segments, and tooling that maps VNIs to tenants.

## One-screen cheat sheet

| | |
|---|---|
| VXLAN | UDP 4789, 24-bit VNI, +50 bytes, source port = inner-flow hash |
| EVPN types | 1 AD, 2 MAC/IP, 3 inclusive multicast (flood list), 4 ES, 5 IP prefix |
| Measured | flood list from type 3 (2 entries); MACs from type 2 (`extern_learn`); spines no tenant state |
| MTU | 1,450 crossed; first 1,451 dropped; then PMTU 1,450 (measured) |
| Mobility | moved MAC followed, `Remote Seq` 1 after one move (measured); climbing = duplicate |
| SDN | central controller vs distributed EVPN |

## Self-check

1. Why must the outer UDP source port vary?
2. What did leaf 1 have to be configured with to know where leaf 4's tenant lived?
3. Why did the second 1,451-byte packet fail at the sender instead of on the wire?

<details markdown="1"><summary>Answers</summary>

1. The underlay hashes outer headers for ECMP; with a fixed source port every tunnel between two VTEPs would use one
   path.
2. Nothing about leaf 4: EVPN on the BGP sessions it already had; the type-2 and type-3 routes did the rest.
3. The VXLAN device sent ICMP "fragmentation needed" for the first one, and the sender cached a path MTU of 1,450.

</details>

## Sources

- RFC 7348, Virtual eXtensible Local Area Network (VXLAN). <https://www.rfc-editor.org/rfc/rfc7348>
- RFC 7432, BGP MPLS-Based Ethernet VPN. <https://www.rfc-editor.org/rfc/rfc7432>
- RFC 8365, A Network Virtualization Overlay Solution Using EVPN. <https://www.rfc-editor.org/rfc/rfc8365>
- FRRouting documentation: EVPN (`advertise-all-vni`). <https://docs.frrouting.org/en/latest/evpn.html>
- Handbook lab: `labs/25-network-fabric/run-i4.sh` with `evpn.sh` and `vx_mtu.py`, runs on 2026-12-06 and 2026-12-20 (FRR
  10.6.2 by digest).
