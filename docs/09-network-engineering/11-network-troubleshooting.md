# I11 Network troubleshooting methodology

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [A10](../01-foundations/10-ip-routing-nat.md) to [A17](../01-foundations/17-packet-capture.md)
(the tools), [C27](../03-kubernetes/27-troubleshooting.md) (Kubernetes troubleshooting), I1 to I10.

**Progress**

- [ ] I can work through "A cannot reach B" layer by layer and say what each tool proves
- [ ] I can tell a name, route, filter, MTU and service failure apart from their symptoms
- [ ] I can bisect a path and know which device to look at next
- [ ] I can explain my reasoning aloud while doing it

## Why this exists

"Service A cannot reach service B: walk me through it" is the most common network interview question, and the most
common real incident. Strong answers are methodical: each step proves something and narrows the search. This chapter
gives the method and tests it: five faults injected one at a time into the I1 fabric (a wrong name, a route filtered
out of BGP, a firewall drop, an MTU black hole and a stopped service), each diagnosed by the same layered script from
the client. Lab: `labs/25-network-fabric/run-i11.sh` with `i11_diag.py`, runs 1 and 2 on 2026-12-06, 10/10 checks
each.

## Mental model

```text
 1 scope      who is affected? one client, one service, one zone, everyone?  since when? what changed?
 2 name       does the client resolve B to the right address?                (getent / dig)
 3 route      does the client have a route? does each hop?                   (ip route get, on each device)
 4 reach      do packets get there and back?                                 (ping, traceroute, mtr)
 5 port       does the transport connect? refused (RST) or silence?          (nc, curl, ss)
 6 size/time  do large or slow transfers work?                               (curl a big object, DF probes)
 7 app        TLS, HTTP status, application logs
 at every step: the first layer that fails is where to look; bisect the path from both ends; check what changed
```

## How it actually works

### Start with scope and change (documentation)

Before any tool: who is affected (one client, one service, a zone, everyone), since when, and what changed (deploys,
configuration, certificates, routing, DNS). Scope points at the layer: everyone failing to reach one service suggests
the service or its front end; one client failing to reach everything suggests that client's network. Recent changes
are the most likely cause of most incidents.

### Layer by layer (measured)

`i11_diag.py` runs the layers in order from the client and names the first one that fails. Each fault was injected
alone and repaired before the next:

| Injected fault | What the layers showed (both runs) | Verdict |
|---|---|---|
| None | name right, route, ping, traceroute to the host, port open, 3-byte and 100 kB responses | none |
| `/etc/hosts` points the name at 172.16.4.99 | name resolved to the wrong address; TCP timed out | name |
| Host 4's LAN filtered out of BGP on the spines | client had a default route, but no ping answer and no traceroute hop answered; leaf 1: "Network unreachable" | network path |
| Host 4 drops TCP 8080 | ping and traceroute fine; TCP connection timed out after 3 s | filter |
| Leaf 1's LAN interface at MTU 1300, host 4 blocks ICMP "fragmentation needed" | 3-byte response fine; 100 kB response: HTTP 200 header, then 0 bytes of body in 5 s | MTU |
| Service stopped | host reachable; connection refused immediately | service |
| All repaired | as the baseline | none |

What each symptom says:

- **Wrong answer from the name layer** makes every later layer test the wrong host; always check the address first.
- **No answer at all versus "refused".** A refused connection (an RST, at once) proves the path and host are fine and
  nothing is listening. A timeout means something drops packets: a filter, a dead route, or a dead host. Ping and
  traceroute decide which.
- **Traceroute stopping** tells you where to look next, not what is wrong. With the route filtered, not even the first
  router answered the traceroute; the next step was to ask that router itself, which had no route to the destination.
- **Small works, large fails** is the signature of an MTU problem: handshakes and headers fit, full-size data packets
  do not, and with ICMP blocked nobody is told. It also appears with overlays (I4) and VPNs.

### Bisecting the path (documentation)

When the client's view is not enough, test from both ends and the middle: from the server back to the client (the
return path can differ: asymmetric routing through a stateful firewall, I9), from each hop (`ip route get`, interface
counters, ACL counters), and with captures at two points (`tcpdump` on both sides of a device shows whether it drops,
rewrites or delays). In a fabric, compare a working and a failing flow: if only some flows fail, think ECMP (one bad
path, I1 and I3) or a balancer's hashing (I5).

### Saying it out loud (documentation)

In an interview, narrate the hypothesis and what each step proves: "the name resolves correctly, so not DNS; ping
works but the port times out, so something filters TCP 8080 between here and the service; let me check security
groups and the host firewall, then capture on the server to see if the SYN arrives." Interviewers grade the method as
much as the answer.

## Hands-on

```bash
bash labs/25-network-fabric/run-i11.sh     # Docker; about 3 minutes
```

Exercises:

1. Add a fault where only some flows fail: blackhole one spine (`fab_events.py blackhole` on spine 2 only). What does
   the diagnosis say, and how would you notice?
2. Make the return path fail instead: drop replies on leaf 4 for packets to host 1. Which layer reports it?
3. Extend `i11_diag.py` with a TLS layer that checks the certificate's name and expiry.

## How it breaks

| Symptom | Likely layer | Next step |
|---|---|---|
| Wrong IP in the client's resolution | Name (measured) | Which resolver, which record, TTLs (I6) |
| Timeout, ping fails, traceroute stops | Network path (measured) | Look at the last answering hop's route table |
| Timeout, ping works | Filter (measured) | Security groups, host firewall, NetworkPolicy; capture at the server |
| Refused at once | Service (measured) | Is it listening (`ss -ltn`), on which address and port? |
| Small requests work, large hang | MTU (measured) | DF probes, MSS clamping, ICMP allowed (I4) |
| Some flows fail, others fine | One ECMP path or one backend | Compare 5-tuples; check each path and backend |

## Trade-offs and alternatives

| Approach | Gains | Costs |
|---|---|---|
| Bottom-up (layer 1 upwards) | Systematic | Slow when the fault is high up |
| Top-down (application first) | Fast for application faults | Misses network causes |
| Divide and conquer (middle layer first, then bisect) | Fastest on average | Needs judgement about where to start |
| Automated checks (like `i11_diag.py`) | Repeatable, fast first pass | Only the checks you wrote |

## Production and senior notes

- **Keep a first-pass script** like the lab's for each environment, and synthetic probes that run it continuously.
- **Record what changed:** most incidents follow a change; make changes visible next to network metrics.
- **Capture early** when the answer isn't obvious: two captures settle arguments faster than hypotheses.
- **Write down the timeline** as you go; it becomes the postmortem (G11).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Ping works, so the network is fine." | The filter fault answered pings and dropped the port (measured). |
| "Connection refused means a firewall." | Refused is an RST from a reachable host with nothing listening (measured). |
| "Traceroute shows where the problem is." | It shows the last hop that answered; the problem may be the next device (measured). |
| "Big transfers are slow because of bandwidth." | An MTU black hole delivered headers and no data (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> First scope and change: who's affected, since when, what changed. Then layer by layer from the client. Does the
> name resolve to the right address? Is there a route? Do pings come back, and where does traceroute stop? Does the
> port connect, get refused, or time out? Do large transfers work? The first failing layer tells me where to look. I
> tested this on a small fabric with five injected faults: a wrong DNS answer, a route filtered out of BGP, a
> firewall dropping the port, an MTU black hole and a stopped service, and each showed a different signature. Refused
> means the host is fine and nothing listens; a timeout with working ping means a filter; small responses working
> while large ones hang means MTU. When the client's view isn't enough I test from the server back and from the
> hops in between, and capture on both sides of a suspect device.

### Fundamental

**Q1. Connection refused versus timeout?** Refused is an immediate RST: reachable host, no listener. Timeout is
silence: something dropped the SYN or the reply.

### Senior

**Q2. "Service A cannot reach service B": walk me through it.** Scope and change; name; route; reachability and path;
port; size; application; then bisect from both ends and capture.

**Q3. What does "small requests work, large ones hang" suggest?** An MTU problem with ICMP blocked: check DF probes,
overlay overhead, MSS clamping.

### Staff

**Q4. How would you make network incidents faster to resolve across a company?** Layered first-pass tooling,
synthetic probes between every pair of zones, change records next to metrics, flow logs and capture points,
runbooks per symptom, and practice through game days.

## One-screen cheat sheet

| Symptom | Layer (measured in the lab) |
|---|---|
| Wrong address | name |
| No ping, traceroute stops; router "Network unreachable" | network path |
| Ping fine, TCP times out | filter |
| Refused immediately | service |
| Small fine, large hangs | MTU |
| Some flows only | one path or backend |

## Self-check

1. Ping works and TCP 443 times out. What are your next two steps?
2. Why is "the traceroute stops at hop 3" not a diagnosis?
3. A 100 kB download returns headers and then nothing. What do you test?

<details markdown="1"><summary>Answers</summary>

1. Check filters on the path and at the server (security groups, host firewall, NetworkPolicy), and capture on the
   server to see whether the SYN arrives and whether a reply leaves.
2. It only shows the last device that answered; the fault may be in the next device, in a filter dropping traceroute
   probes, or on the return path.
3. The path MTU: DF probes of decreasing size, overlay or VPN overhead, whether ICMP "fragmentation needed" reaches
   the sender, and MSS clamping.

</details>

## Sources

- Handbook chapters A10 to A17 (the tools), C27 (Kubernetes troubleshooting), I1 to I10.
- RFC 1191, Path MTU Discovery. <https://www.rfc-editor.org/rfc/rfc1191>
- RFC 4821, Packetization Layer Path MTU Discovery. <https://www.rfc-editor.org/rfc/rfc4821>
- Handbook lab: `labs/25-network-fabric/run-i11.sh` with `i11_diag.py` and `lb_tools.py`, runs 1 and 2 on
  2026-12-06 (FRR 10.6.2, netshoot v0.17, by digest).
