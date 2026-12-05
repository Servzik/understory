# Part I cheat sheet: network engineering

Sections are added as each Part I chapter is written. Written so far: I1 and I2. Figures marked measured come from the
handbook's FRR fabric in Docker (`labs/25-network-fabric`), with links shaped to 100 Mbit/s; computed figures are
arithmetic.

## I1 Data-centre topologies: Clos and leaf-spine

**The 60-second version.** Every leaf connects to every spine; spines = leaf uplinks; leaves ≤ spine ports.
Oversubscription = leaf down ÷ leaf up, kept at the leaf. ECMP spreads flows, not packets. A spine failure costs 1/N
of capacity plus loss for its flows until detection (the BGP hold time without BFD); a leaf failure takes its
single-homed servers.

| | |
|---|---|
| Sizing | 48x25G down, 8x100G up: 1.5:1, 8 spines, 64-port spines: 64 leaves, 3,072 ports (computed) |
| Five stages | pods joined by super-spines: 98,304 ports from the same parts (computed) |
| ECMP | 16 flows ~190 Mbit/s over 2 x 100; 1 flow 95; 8 flows once all on one spine: 95 (measured) |
| Spine fails | throughput halves; flows via it lost ~9 s (hold time) (measured) |
| Control plane hangs | routes withdrawn, no loss (measured) |
| ASNs | spines share one, each leaf its own (RFC 7938) |

## I2 BGP

**The 60-second version.** Sessions on TCP 179, routes with attributes, a fixed best-path order after longest-prefix
match. Convergence is mostly detection: BFD about a second, the hold timer about 9 s in a DC profile. Drain with the
graceful-shutdown community or prepending, never by cutting sessions. Leaks are announcements beyond their scope;
filter inbound.

| | |
|---|---|
| Best path | weight, local pref, local, AS path, origin, MED, eBGP>iBGP, IGP cost, tie-breakers |
| Convergence | BFD 300 ms x 3: about 1 s of loss; hold 9 s: about 9 s (measured) |
| Drain | `bgp graceful-shutdown`: localpref 0, zero loss (measured) |
| Hijack | /25 beat /24; spine prefix lists fixed it (measured) |
| Defences | prefix filters, max-prefix, RPKI, peer-lock, BGP roles |
