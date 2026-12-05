# I9 Firewall and WAF design

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [A16](../01-foundations/16-vpn-firewalls.md) (firewalls and NAT), [I8](08-zero-trust.md) (zero
trust), [C15](../03-kubernetes/15-networkpolicy.md) (network policy).

**Progress**

- [ ] I can design segmentation and say where stateful inspection belongs
- [ ] I can explain where stateful firewalls fail at scale
- [ ] I can explain how a WAF decides, and how to tune it without blocking customers
- [ ] I can say what a WAF can and cannot protect against

## Why this exists

Firewalls and web application firewalls (WAFs) sit in front of almost everything, and both fail in ways that look like
outages. Interviewers ask "Where do firewalls fail at scale?" and "How do you run a WAF without blocking customers?"
This chapter answers with two measurements: a Linux stateful firewall's connection table under 20,000 abandoned
connection attempts, and the OWASP Core Rule Set (CRS) on ModSecurity scoring 8 attacks and 10 unusual but legitimate
requests at three paranoia levels and in detection-only mode. Lab: `labs/25-network-fabric/run-i9.sh`, runs 1 and 2
on 2026-12-06, 7/7 checks each.

## Mental model

```text
 segmentation:   zones (internet, edge, app, data, management) and allowed flows between them; default deny
 stateful FW:    every flow gets a table entry (5-tuple, state, timeout); replies match the entry
                 cost: memory and lookups per flow; the table is a shared, finite resource
 stateless ACL:  per-packet rules, no table; must allow both directions explicitly
 WAF:            HTTP request ─► rules add anomaly points ─► score ≥ threshold ─► block (or log only)
                 paranoia level = how many, and how strict, the rules are
```

## How it actually works

### Segmentation (documentation)

Group systems into zones by trust and function and allow only the flows a service needs, with default deny between
zones. Inside data centres the trend is identity-based policy (I8) and host or pod level rules (Kubernetes network
policy, cloud security groups) rather than a few large chokepoint firewalls, which keeps east-west traffic off central
boxes. Chokepoints remain at the edge and between environments, where inspection, logging and DDoS protection pay off.

### Stateful firewalls and their tables (measured)

A stateful firewall (here Linux netfilter with `conntrack`) creates an entry for every new flow and matches return
traffic against it. The lab's firewall allowed new TCP connections to port 80 and replies to established ones; the
server behind it silently dropped SYNs, as a slow or attacked server would:

| 20,000 abandoned connection attempts through the firewall | Runs 1 and 2 |
|---|---|
| Stateful rules: entries added | 20,000 (all `SYN_SENT`), in both runs |
| Same flow marked `NOTRACK` in the raw table (stateless) | 0 |
| Table limit (`nf_conntrack_max`) / `SYN_SENT` timeout | 262,144 entries / 120 s |

One Python client produced those attempts in 1.3 to 1.7 s, about 12,000 to 15,000 per second (measured). At that rate a
262,144-entry table fills in roughly 20 seconds (computed), and every entry lives 120 seconds, so a modest SYN flood
or a scanner exhausts it; after that the firewall drops new connections for everyone, including legitimate users.
That is the main way stateful firewalls fail at scale, alongside throughput limits of deep inspection, asymmetric
routing (replies taking another path that has no state, so they are dropped) and failover of an active/standby pair
that does not synchronise state.

Mitigations: keep high-volume, stateless-friendly traffic (DNS, public web on anycast front ends) out of connection
tracking (`NOTRACK`, or stateless ACLs), SYN cookies and SYN proxies at the edge, shorter timeouts for half-open
states, sizing and monitoring of table use, and symmetric routing through stateful devices.

### WAF: anomaly scoring and paranoia levels (measured)

CRS rules each add points to an inbound anomaly score; a request is blocked when the score reaches the threshold (5 by
default, one critical match). The paranoia level (PL1 to PL4) switches on more and stricter rules. The lab sent each
request through CRS 4.25.2 to a stand-in application:

| Configuration | Attacks blocked (of 8) | Legitimate requests blocked (of 10) |
|---|---|---|
| PL1, blocking | 8 | 0 |
| PL2, blocking | 8 | 6 |
| PL3, blocking | 8 | 6 |
| PL3, DetectionOnly | 0 (14 requests logged as over the threshold) | 0 |

Same results in both runs. The attacks were SQL injection (tautology and UNION), script injection, path traversal,
command injection, a Log4Shell header, the sqlmap user agent and a PHP stream wrapper. At PL2 and PL3 the WAF also
blocked six legitimate requests: prose containing "select ... from" and "drop the table", a comparison `a+b<c and
c>d`, a URL as a parameter, `<b>` markup in a profile field and JSON in a query string. An apostrophe in "O'Reilly",
semicolons, an email address and plain search text passed at every level. In this small sample, raising the level
bought no extra detection and cost six false positives; on real traffic the trade-off has to be measured, not assumed.

### Running a WAF without blocking customers (documentation, measured)

1. Start in detection-only mode on real traffic: in the lab DetectionOnly at PL3 blocked nothing and logged the 14
   requests it would have blocked (the 8 attacks and the 6 false positives).
2. Review what would have been blocked, write targeted exclusions (a rule for a parameter on one path, not a global
   disable), and keep them in version control with tests.
3. Switch to blocking at PL1 with a high threshold, then lower the threshold and raise the paranoia level gradually,
   watching block rates per path and customer complaints.
4. Keep a fast way to switch a rule or path back to detection, and alert on sudden rises in blocks.

A WAF reduces exposure to common, known attack patterns; it does not fix vulnerable code. It can be bypassed by
encodings it does not normalise, by payloads in parts of the request it does not inspect (bodies over the inspection
limit, unusual content types), and by routes that reach the application without passing it. Keep it as one layer:
parameterised queries, output encoding and patching still matter.

## Hands-on

```bash
bash labs/25-network-fabric/run-i9.sh     # Docker; about 2 minutes
```

Exercises:

1. Write a CRS exclusion that lets `bio` contain `<b>` and `<i>` at PL2 without disabling the XSS rules elsewhere.
2. Send the SQL injection in a POST body padded beyond the request body limit. What does the WAF do?
3. On the firewall, lower `nf_conntrack_tcp_timeout_syn_sent` (outside a container, on a test VM) and repeat part A.
   How long do the entries last?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| New connections fail for everyone during a scan or flood | Connection table full (measured: 20,000 entries from one client in under 2 s) | NOTRACK for suitable traffic, SYN cookies, timeouts, monitoring |
| Replies dropped intermittently | Asymmetric routing through stateful devices | Symmetric paths; state sync |
| Customers blocked after a WAF change | Higher paranoia level (measured: 0 to 6 of 10 legitimate blocked) | Detection first, targeted exclusions |
| Attack passes the WAF | Unnormalised encoding, uninspected body, bypass route | Inspection limits; origin locked to the WAF; fix the code |
| Firewall rules nobody understands | Years of exceptions | Rules as code, owners, expiry, flow logs to prune |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Central stateful firewalls | Inspection and logging at chokepoints | Table and throughput limits; east-west bottleneck |
| Distributed host or pod rules | Scale with the workload | Many rule sets to manage |
| Stateless ACLs | No table to exhaust (measured: 0 entries) | Must allow both directions; no protocol awareness |
| WAF at PL1 | Few false positives (measured: 0 of 10) | Misses subtler attacks |
| WAF at PL2 and above | More rules | False positives (measured: 6 of 10) and tuning work |
| Managed WAF and DDoS service | Capacity and rule updates | Less control; vendor dependency |

## Production and senior notes

- **Monitor connection-table use** like disk space, with alerts well before full.
- **Keep stateless traffic stateless** at the edge; put state where flows are few and valuable.
- **Treat WAF configuration as code:** exclusions reviewed and tested, changes staged through detection.
- **Lock the origin** so traffic cannot bypass the WAF or CDN.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A firewall only costs CPU for allowed traffic." | Abandoned attempts filled 20,000 table entries (measured). |
| "A stricter WAF is a safer WAF." | PL2 blocked no more attacks here and 6 legitimate requests (measured). |
| "A WAF fixes SQL injection." | It filters known patterns; the code still needs parameterised queries. |
| "Detection mode is useless." | It shows exactly what blocking would break (measured: 14 flagged, 0 blocked). |

## Interview section

### Say it out loud (about 60 seconds)

> Stateful firewalls keep an entry per flow, and that table is where they fail at scale. In a lab, one client sent
> 20,000 connection attempts to a server that ignored them, and the firewall held 20,000 half-open entries for two
> minutes each; at that rate a default-sized table fills in about twenty seconds, after which nobody can connect. The
> same traffic marked stateless left no entries. So I keep high-volume public traffic stateless, use SYN cookies, and
> monitor table use. For a WAF, the risk is blocking customers: the OWASP Core Rule Set at paranoia level 1 blocked all
> eight of my attack requests and none of ten odd but legitimate ones; level 2 blocked six of the legitimate ones. I'd
> start in detection-only mode, which flagged the same fourteen requests without blocking, tune targeted exclusions,
> then block at level 1 and tighten gradually.

### Fundamental

**Q1. Stateful or stateless filtering?** Stateful tracks flows and allows replies automatically; stateless decides per
packet with no table, so both directions must be allowed explicitly.

### Senior

**Q2. Where do firewalls fail at scale?** Connection tables (floods, scans, long timeouts), inspection throughput,
asymmetric routing and unsynchronised failover.

**Q3. How do you run a WAF without blocking customers?** Detection first on real traffic, targeted exclusions as code,
block at PL1 with a high threshold, tighten gradually, monitor block rates per path.

### Staff

**Q4. Design network security for a new multi-tenant platform.** Zones with default deny; identity-based service policy
(I8) and pod or host rules for east-west; stateful inspection only at the edge and between environments; stateless,
anycast front ends with DDoS protection; a WAF in front of web entry points, tuned through detection; flow logs and
rule ownership with expiry.

## One-screen cheat sheet

| | |
|---|---|
| Stateful table | 20,000 attempts → 20,000 SYN_SENT entries for 120 s; NOTRACK → 0 (measured) |
| Fill time | 262,144 entries at ~15,000/s ≈ 20 s (computed) |
| WAF PL1 | 8/8 attacks, 0/10 legitimate blocked (measured) |
| WAF PL2, PL3 | 8/8 attacks, 6/10 legitimate blocked (measured) |
| DetectionOnly | 0 blocked, 14 flagged (measured) |
| Rollout | detect → exclusions → block PL1 → tighten |

## Self-check

1. Why did the stateless path add no table entries?
2. Why did prose like "please select the red one from the list" trip the WAF at PL2?
3. What must you do so attackers cannot simply bypass the WAF?

<details markdown="1"><summary>Answers</summary>

1. `NOTRACK` in the raw table tells netfilter not to create connection-tracking entries; the forward rule accepted
   untracked packets explicitly.
2. Higher paranoia levels add SQL keyword rules that match common words in sequence; free text containing them
   scores enough to cross the threshold.
3. Lock the origin to accept traffic only from the WAF or CDN (allow-lists, mTLS or signed headers), so no path
   reaches the application directly.

</details>

## Sources

- OWASP Core Rule Set documentation: anomaly scoring and paranoia levels. <https://coreruleset.org/docs/>
- OWASP ModSecurity CRS container images (environment variables). <https://github.com/coreruleset/modsecurity-crs-docker>
- Linux kernel documentation: netfilter conntrack sysctls. <https://docs.kernel.org/networking/nf_conntrack-sysctl.html>
- NIST SP 800-41 Rev. 1, Guidelines on Firewalls and Firewall Policy. <https://csrc.nist.gov/pubs/sp/800/41/r1/final>
- Handbook lab: `labs/25-network-fabric/run-i9.sh` with `fw_syn.py` and `lb_tools.py`, runs 1 and 2 on 2026-12-06
  (CRS 4.25.2 nginx-alpine and netshoot v0.17, by digest).
