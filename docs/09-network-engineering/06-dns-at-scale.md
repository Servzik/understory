# I6 DNS architecture at scale

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [A12](../01-foundations/12-udp-dns.md) (DNS resolution), [I5](05-load-balancer-internals.md)
(anycast VIPs behind ECMP).

**Progress**

- [ ] I can design authoritative and recursive DNS for a large organisation
- [ ] I can choose TTLs knowing what they cost in failover time and query load
- [ ] I can explain what happens to clients when authoritative servers or a whole region disappear
- [ ] I can explain negative caching and split-horizon DNS

## Why this exists

DNS is in front of almost every request, and its caches decide how fast traffic moves when something fails.
Interviewers ask "How do you make DNS survive a region loss?" and "What is your TTL strategy?" This chapter answers
with measurements from two CoreDNS authoritative servers and two caching resolvers: how long a change takes to reach
clients, what one or both authoritative servers going away does, what serve-stale buys, and how negative caching can
hide a new name. Lab: `labs/25-network-fabric/run-i6.sh`, runs 1 and 2 on 2026-12-06, 8/8 checks each.

## Mental model

```text
 client (stub) ─► recursive resolver (cache) ─► root ─► TLD ─► authoritative (your zone)
                     │ caches answers for their TTL,       answers from zone data; several servers, often anycast
                     │ NXDOMAIN for the SOA's negative TTL
 failover speed  ≈ TTL left in caches          authoritative outage → resolvers serve from cache until TTL ends,
 query load      ≈ 1 / TTL per resolver        then fail, unless they serve stale
```

## How it actually works

### Two halves (documentation)

**Authoritative** servers hold the zone and answer for it. They are spread for availability: several name servers in
different networks, usually anycast (I7), often with a managed provider and a second provider for independence.
**Recursive** resolvers answer clients by walking the hierarchy and caching. A large organisation runs resolver fleets
near clients (in each region or data centre, anycast addresses, plus node-local caches in Kubernetes) and protects them
from cache poisoning (DNSSEC validation, randomised ports and IDs).

The lab's resolvers are CoreDNS forwarders with a cache, standing in for recursive resolvers: they send queries to the
two authoritative servers and cache the answers, which is the behaviour the measurements need.

### TTL: failover speed against load (measured)

`www` had a TTL of 20 seconds. A resolver's cached answer counted down (20, then 16 four seconds later). When `www`
moved to a new address, the authoritative servers answered with it after 2.0 and 1.9 s (the zone file reload), but
clients behind the resolver kept getting the old address for 16.4 and 16.1 s, the TTL left in the cache (measured).

So a record's TTL is its failover time, and every resolver re-asks once per TTL. Common practice: short TTLs (30 to 60
s) on names used for failover and traffic steering, long TTLs (hours) on names that rarely change and on NS records.
Lower a TTL a full old-TTL period before a planned move. Some clients and resolvers also enforce minimum TTLs or keep
connections open, so DNS failover is never instant.

### Losing authoritative servers (measured)

| Authoritative servers up | 20 uncached queries through the resolver | Cached name past its TTL | Name never cached |
|---|---|---|---|
| 2 of 2 | answered | refreshed | answered |
| 1 of 2 | all 20 answered; 2 took about 2 s each (both runs) | refreshed | answered |
| 0 of 2, resolver with `serve_stale` | | answered, TTL 0 | no answer within 4 s |
| 0 of 2, resolver without | | no answer within 4 s | no answer within 4 s |

With one server gone, the resolver still tried it first for a couple of queries, waited about 2 s, and moved on once
its health check marked the server down: users see occasional slow lookups, not failures. With every authoritative
server gone, a region-loss scenario if they all lived in that region, cached names lived only as long as their TTL,
unless the resolver served stale data (RFC 8767), which kept them answering with TTL 0. Names nobody had asked for
recently failed either way.

How to make DNS survive a region loss, then: authoritative servers in several regions and networks, anycast, ideally
two providers; resolvers in every region with serve-stale; health-checked records that steer away from the lost region
(I7); TTLs short enough to steer and long enough that caches ride out short outages.

### Negative caching (measured)

An NXDOMAIN carries the zone's SOA record, and resolvers cache the negative answer for min(SOA TTL, SOA minimum field)
(RFC 2308). The lab found that this depends on the server sending it. With the SOA's own TTL at 3600 and its minimum at
15, the authoritative server sent the SOA in its NXDOMAIN with TTL 3600, and the resolver cached the "no such name"
with a TTL of 3,597 s. A record created just after someone looked it up would have stayed invisible for about an
hour. With the SOA's TTL set to 15, the same sequence (look up, then create) made the name visible after 14.8 and 15.1 s
(measured). Lesson: check what your servers put in negative answers, and avoid querying names before you create them
(deployment scripts that poll for a record do exactly that).

### Split horizon (documentation)

The same name answers differently by asker: internal clients get private addresses, the internet gets public ones.
Implemented with views on the authoritative server, separate internal zones (private hosted zones in clouds), or
resolver policy. Risks: answers leaking across views, clients that move between networks with cached answers, and
confusing debugging; document which view each resolver uses.

## Hands-on

```bash
bash labs/25-network-fabric/run-i6.sh     # Docker; about 2 minutes
```

Exercises:

1. Set `www`'s TTL to 300 and predict the change test's result before running it.
2. Add `prefetch 2 1m 20%` to res1's cache block. What happens to the first query after expiry?
3. Make `auth1` answer slowly instead of not at all (add a delay with `tc netem`). What do clients see?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Failover "doesn't work" for minutes | TTLs too long, or clients pinning answers | TTL a period ahead; short TTL on steering names |
| New record invisible after creation | Negative answer cached (measured: 3,597 s with SOA TTL 3600) | Correct SOA TTL and minimum; don't query before creating |
| Occasional 2-second lookups | One authoritative or upstream down (measured) | Health checks; remove dead servers; anycast |
| Everything fails after a region outage | All authoritatives or resolvers in one place | Spread servers; serve-stale (measured) |
| Internal names leak or fail outside | Split-horizon views crossed | Separate resolvers per view; audits |
| Resolver overload | Very short TTLs at high query rates | Raise TTLs; caches near clients |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Short TTL (30 to 60 s) | Fast steering and failover | More queries; more dependence on DNS uptime |
| Long TTL (hours) | Load and outage tolerance | Slow changes |
| Serve-stale | Survives authoritative outages (measured) | Possibly outdated answers |
| Managed authoritative DNS | Global anycast, DDoS capacity | Vendor dependency; use two |
| Self-hosted resolvers | Control, logging, policy | Operations and security work |

## Production and senior notes

- **Treat TTL as a design parameter:** failover time, query load and outage tolerance in one number.
- **Two authoritative providers** for anything critical, with zone synchronisation tested.
- **Resolvers close to clients**, with serve-stale and prefetch, and monitored for SERVFAIL and latency.
- **Plan migrations by TTL:** lower, wait the old TTL, change, verify, raise.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "DNS changes propagate." | Caches expire: clients kept the old answer for the remaining TTL (measured: 16 s of 20). |
| "One authoritative server down means failures." | Lookups were slower for a moment, not failed (measured). |
| "Negative answers are cached for the SOA minimum." | For min(SOA TTL, minimum), as sent: 3,597 s in the lab (measured). |
| "Resolvers keep working while authoritatives are down." | Only until TTLs expire, unless they serve stale (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> DNS has two halves: authoritative servers that own the zone, and resolvers that cache answers for their TTL. The
> TTL is the failover time: in my lab, when a record changed, clients behind a resolver kept the old answer for 16 of
> its 20 seconds. Losing one of two authoritative servers cost a couple of 2-second lookups, not failures. Losing
> both, as in a region loss with everything in one place, kept cached names working only until their TTL ran out,
> unless the resolver served stale answers, which it did with TTL 0. Negative caching can surprise you: with an SOA
> TTL of an hour, a name looked up before it existed stayed cached as nonexistent for an hour. So I spread
> authoritative servers across regions and providers with anycast, run resolvers near clients with serve-stale, keep
> steering names at 30 to 60 seconds and everything else long.

### Fundamental

**Q1. What does a TTL control?** How long resolvers and clients may reuse an answer before asking again: failover
speed against query load.

### Senior

**Q2. How do you make DNS survive a region loss?** Authoritative servers in several regions, networks and providers
(anycast); resolvers in each region with serve-stale; health-checked steering away from the lost region; TTLs chosen
for both failover and outage tolerance.

**Q3. Why might a new record be invisible?** Negative caching from an earlier lookup: for min(SOA TTL, minimum) as
sent by the server.

### Staff

**Q4. Design DNS for a company with 20 regions.** Anycast authoritative service from two providers with automated
zone sync; regional anycast resolver fleets with serve-stale, prefetch and DNSSEC validation; node-local caches in
Kubernetes; split horizon with separate internal zones; TTL policy per record class; monitoring of resolution latency,
SERVFAIL and NXDOMAIN rates from every region.

## One-screen cheat sheet

| | |
|---|---|
| TTL | failover time and load: old answer kept 16 s of a 20 s TTL (measured) |
| One authoritative down | 2 of 20 lookups ~2 s, none failed (measured) |
| All down | cached until TTL; with serve-stale answered at TTL 0 (measured) |
| Negative TTL | min(SOA TTL, minimum) as sent: 3,597 s with SOA TTL 3600; 15 s with 15 (measured) |
| Region-proof | multi-region, multi-provider anycast authoritatives; regional resolvers with serve-stale |
| TTL policy | 30 to 60 s for steering names; hours for stable names and NS |

## Self-check

1. A record has a 300 s TTL and you must fail over in under a minute. What do you do, and when?
2. Why did the resolver without serve-stale fail even for a name it had just cached?
3. A deployment creates `svc.example.test` and immediately polls for it. What can go wrong?

<details markdown="1"><summary>Answers</summary>

1. Lower the TTL to under a minute at least 300 s before the planned move (or keep it low permanently for failover
   names).
2. Its cached copy had expired (TTL 20 s, outage longer), and with no authoritative server reachable it had nothing
   fresh to return.
3. If anything queries the name before it exists, resolvers cache the NXDOMAIN for the negative TTL, so the new
   record stays invisible to them for that long.

</details>

## Sources

- RFC 1034 and 1035, Domain Names. <https://www.rfc-editor.org/rfc/rfc1034>
- RFC 2308, Negative Caching of DNS Queries. <https://www.rfc-editor.org/rfc/rfc2308>
- RFC 8767, Serving Stale Data to Improve DNS Resiliency. <https://www.rfc-editor.org/rfc/rfc8767>
- CoreDNS plugin documentation: file, forward, cache (`serve_stale`, `prefetch`). <https://coredns.io/plugins/cache/>
- Handbook lab: `labs/25-network-fabric/run-i6.sh`, runs 1 and 2 on 2026-12-06 (CoreDNS 1.15.0 by digest).
