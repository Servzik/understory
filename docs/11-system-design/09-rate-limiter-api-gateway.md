# K9 Design: a rate limiter and an API gateway

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [G14](../07-observability-sre/14-reliability-patterns.md)
(timeouts, retries, load shedding, a metastable failure, measured); [A15](../01-foundations/15-load-balancing.md)
(balancing algorithms, hashing); [K8](08-global-load-balancing.md) (L4 and L7, connections);
[C14](../03-kubernetes/14-ingress-gateway.md) (Gateway API).

**Progress**

- [ ] I can run prompt SD-25 ("a rate limiter for a public API with 10,000 customers") in 45 minutes
- [ ] I can explain token buckets and windows, and what each lets through
- [ ] I can compare local, split and shared limits across gateway replicas, with measured numbers
- [ ] I can choose fail-open or fail-closed for a limiter's dependency, and say what each costs
- [ ] I ran the lab and can explain every PASS line

## Why this exists

A rate limiter protects a service from any one client, and protects clients from each other. It sounds like a counter
and an `if`, and the design question is where the counter lives. The gateway runs as several replicas, so a limit has
to be shared, split or approximated, and each choice lets through a different amount. The counter, if central, is a
dependency in the request path. When it fails, the limiter either lets everything through or refuses everything. An
API gateway adds authentication, routing and observability in the same place, and it is shared by every team that
exposes an API. This chapter works prompt SD-25 of the [design bank](../interview-bank/system-design.md) through K0's
structure, and measures one customer's limit across three gateway replicas, including a counter outage.

## Mental model

```text
 algorithms     token bucket (rate r, burst b: refills r a second, spends 1 per request);
                fixed window (count per second or minute: bursts at window edges);
                sliding window (smoother, more state)
 where          local per replica (fast, no dependency; total = limit x replicas unless split)
                split (limit / replicas each: exact only if traffic spreads evenly)
                shared counter (exact, one extra hop, a dependency that can fail)
                two stages: local coarse + shared fine (Envoy's documentation describes this)
 answer         HTTP 429 Too Many Requests, optionally with Retry-After (RFC 6585)
 dependency     fail open (admit when the counter is down) or fail closed (refuse)
 gateway        thin: authentication, routing, limits, telemetry; business logic stays in services
```

## How it actually works

### The lab

`labs/21-system-design/run-k9.sh` runs three gateway replicas (`k9/gateway.py`) behind HAProxy 3.2.9. Two frontends:
round robin, and source hashing, which pins each client address to one replica. A counter service (`k9/counter.py`)
counts in fixed one-second windows. A client sends 200 requests a second, open loop, as one customer whose limit is 100
a second, for 11 seconds; the first second is ignored. Each replica is restarted in turn in each mode: a local bucket
with the full limit, a local bucket with a third of it, or the shared counter with a 50 ms timeout, failing open or
closed. Figures are from runs 2 and 3 (one check, passed in each; identical figures).

### Clarify (minutes 0-5)

- **Limit per what**: API key, customer, IP address, endpoint? Several at once?
- **How strict**: is 10% over the limit acceptable for a moment, or never (billing, abuse)?
- **Burst**: may a client save up and spend a burst?
- **Scale**: requests a second at peak, gateway replicas, Regions. Is the limit per Region or global?
- **Failure**: if the limiter cannot decide, should requests go through or not?

### Numbers (minutes 5-10, computed)

```text
10,000 customers x a few limits each   tens of thousands of counters: fits in memory on one node
peak requests                          e.g. 50,000 a second (assumption): one counter check per request
counter store budget                   50,000 checks a second, each under a few ms, or the limiter is the bottleneck
local-only error                       limit x replicas (measured below: 3x with three replicas)
```

The counter state is small. The request rate to the counter is what has to be designed: batching, local
pre-filtering, or splitting by customer across counter shards.

### Interface (minutes 10-15)

Limits are configuration per customer and plan, in Git or an admin API. Responses carry 429 with `Retry-After`. RFC
6585 says a 429 should explain the condition and may include `Retry-After`. Headers report remaining quota where
useful. Metrics are per customer and per limit: admitted, limited, and limiter errors.

### High-level design (minutes 15-27)

```text
 clients -> L4/L7 load balancer -> gateway replicas (authn, route, limit, telemetry)
                                      | stage 1: local token bucket per replica, generous (absorbs bursts,
                                      |          protects the counter store)
                                      | stage 2: shared counter per customer (exact limit), timeout 10-50 ms,
                                      |          sharded by customer; fail open or closed per endpoint
                                      v
                                   services (their own concurrency limits and load shedding, G14)
```

### Deep dive 1: where the counter lives (measured)

One customer, limit 100 a second, offered 200 a second across three replicas:

```text
local bucket, full limit on each replica       admitted 200/s  (3 x 100, capped by the 200 offered)
local bucket, a third on each, round robin     admitted 100/s
local bucket, a third on each, pinned          admitted 33.3/s (the customer reached one replica only)
shared counter                                 admitted 100/s; p50 2.7 ms against 2.3-2.4 ms locally
(measured, runs 2 and 3; 0 errors)
```

- **A local limit multiplies by the replica count.** Three replicas admitted twice the limit here; with ten they
  would admit ten times it.
- **Splitting the limit works only if traffic spreads evenly.** With source hashing, or sticky sessions, or one
  long-lived connection under L4 balancing (K8), the customer reached one replica and got a third of its limit. In
  practice traffic is rarely perfectly even, so a split limit errs both ways.
- **A shared counter is exact** and cost about 0.3 ms per request here, on one machine. Across a network it costs a
  round trip and a dependency.

Envoy's documentation describes the usual production shape: a local token bucket absorbs large bursts so they never
reach the global rate-limit service, and the global service applies the fine-grained limit.

### Deep dive 2: when the counter is down (measured)

```text
counter stopped, fail open      admitted 200/s (no limit at all); admitted p50 52.7 ms, p99 53.5 ms
counter stopped, fail closed    admitted 0/s (all 429)
(measured, runs 2 and 3)
```

Neither is free:

- **Fail open** keeps the API available but removes the limit. Every request also waited the full 50 ms counter
  timeout before being admitted: p50 52.7 ms against 2.7 ms. A short timeout and a circuit breaker that stops asking a
  dead counter are part of fail-open (practice; G14 measured how a slow dependency can hold a system in overload).
- **Fail closed** keeps the limit and makes the limiter an outage for every customer.

The usual choice is per endpoint: fail open for ordinary traffic, with the local bucket as a backstop, and fail closed
where the limit protects money or abuse-prone actions (practice).

The first version of the lab found a trap here. The gateway looked the counter up by name on every request, and its
50 ms timeout covered connecting, not the DNS lookup. When the counter's container was gone, lookups hung for seconds
and every request failed, whichever mode was set. A dependency timeout must cover name resolution, or resolve ahead
of time.

### Deep dive 3: the API gateway for 150 services (SD-26)

Keep it thin: authentication, routing, limits, telemetry, and per-route timeouts. Business logic stays in services.
Teams own their routes through delegated configuration, such as Gateway API routes attached to a platform-owned
Gateway ([C14](../03-kubernetes/14-ingress-gateway.md)). Configuration is reviewed and validated, and rolled out in
stages, because a bad route or a broken plugin affects every API at once. Replicas spread across zones, with L7
balancing so scale-outs take effect (K8).

### Failure analysis (minutes 37-42)

```text
 counter store down       fail open (no limit, +timeout latency) or closed (no API), measured; per endpoint;
                          local bucket as a backstop; circuit breaker on the counter
 counter store slow       every request pays it: short timeouts, local first stage
 hot customer             one key's counter on one shard: local pre-limit, shard by customer
 uneven balancing         split limits under- or over-admit (measured 33/s pinned); prefer shared or two-stage
 retry storm              limited clients retrying at once: Retry-After, jittered client backoff (G14)
 bad gateway config       every API affected: validation, staged rollout, quick rollback
 gateway replica loss     capacity across zones; L7 balancing
```

### Operations (minutes 42-45)

Per-customer dashboards of admitted and limited requests. Alerts on limiter errors and fail-open activations: a
silent fail-open is an unlimited API. Limits reviewed with plans and abuse data. Gateway configuration changes tracked
as deploys.

## Hands-on

```bash
bash labs/21-system-design/run-k9.sh       # about 3 minutes; Docker, Python 3; haproxy:3.2.9
```

What the lab used:

```text
haproxy    3.2.9: balance roundrobin, balance source
python     gateway replicas with a token bucket (rate, burst = one second's worth) or a call to a counter service
           (fixed one-second windows) with a 50 ms timeout, failing open or closed; an open-loop client at 200/s
```

Break-it exercises (predict first):

1. Use ten gateway replicas with the full limit on each. What is admitted at 200 and at 2,000 requests a second?
2. Send 100 requests in the first 100 ms of each second with the counter's fixed window. What happens at window edges?
3. Set the counter timeout to 500 ms with fail open and the counter down. What happens to latency and to the
   gateway's capacity?
4. Put the counter on a different network path with 20 ms of added delay (`tc netem`). What does every admitted
   request now cost?
5. Add a local bucket of 150 a second in front of the shared counter. What does it change during a counter outage?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Customers exceed their limit by a multiple | Local limits on each replica | Admitted = limit x replicas (measured 2x, capped by offer) | Shared counter or split plus a shared stage |
| One customer limited far below its plan | Split limit, traffic pinned to one replica | Admitted = limit / replicas (measured 33/s) | Shared counter; L7 balancing |
| API slow everywhere, limits ignored | Counter down, fail open, waiting the timeout | Latency = timeout (measured +50 ms) | Short timeout, circuit breaker, alert on fail-open |
| API down for everyone | Counter down, fail closed | All 429 (measured) | Fail open where safe; redundant counter store |
| Limiter hangs when its dependency disappears | Timeout not covering DNS resolution | Requests stuck far beyond the timeout | Resolve ahead, or include lookup in the deadline |
| Thundering retries after limits | Clients retry immediately | Spikes after 429s | Retry-After, jittered backoff |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Local bucket per replica | No dependency, fastest | Total = limit x replicas |
| Split local bucket | No dependency, right on average | Wrong when traffic is uneven (measured 3x under) |
| Shared counter | Exact | Extra hop; a dependency that fails |
| Two stages (local + shared) | Bursts absorbed locally, exact overall | Two systems to tune |
| Fail open | API stays up | No limit while down; timeout latency |
| Fail closed | Limit always holds | Limiter outage = API outage |
| Token bucket | Bursts allowed up to b | Burst size must be chosen |
| Fixed window | Simplest | Up to twice the limit across a window edge (practice) |

Default for SD-25: a two-stage limiter (a generous local bucket, then a shared counter sharded by customer with a short
timeout), fail open with an alert for ordinary endpoints and fail closed for sensitive ones, 429 with `Retry-After`,
and per-customer dashboards.

## Production concerns

- **Know your replica count** in every limit calculation; autoscaling changes it.
- **Alert on fail-open**: it is an outage of the limit.
- **Shard counters by customer**; watch hot keys.
- **Clients**: document `Retry-After` and backoff; SDKs should implement them.
- **Gateway changes are deploys**: validated, staged, reversible.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Each replica enforces the limit, so the limit holds." | Three replicas admitted twice the limit (capped only by the offered rate). |
| "Divide the limit by the replica count." | A customer pinned to one replica got a third of its limit (measured). |
| "Fail open costs nothing." | No limit, and every request waited the 50 ms counter timeout. |
| "A 50 ms timeout bounds the wait." | Not if name resolution is outside it: the first version of the lab hung for seconds. |
| "429 is just an error." | It should explain and may carry Retry-After (RFC 6585), so clients back off. |

## Interview section

### Say it out loud (about 60 seconds)

> A rate limit is a counter, and the design is where it lives. In a lab with one customer limited to 100 a second
> across three gateway replicas, a local limit on each admitted 200 a second. A third on each admitted 100 when
> traffic spread evenly but 33 when the customer was pinned to one replica. A shared counter admitted exactly 100 for
> about 0.3 ms more per request. So I use two stages: a generous local token bucket to absorb bursts, and a shared
> counter sharded by customer with a short timeout. With the counter down, fail-open admitted everything and added the
> 50-millisecond timeout to every request, and fail-closed refused everything. So fail-open is chosen per endpoint and
> alerted on, and the timeout covers name resolution too.

### Fundamental

**Q1. Token bucket or fixed window?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Algorithm behaviour.

**Strong answer.** A token bucket refills at rate r up to a burst b and spends a token per request: it allows bursts
up to b and a steady r. A fixed window counts per interval: simple, but a client can send a full window's worth at the
end of one window and again at the start of the next, up to twice the limit in a short span (practice). A sliding
window smooths that with more state. I use token buckets locally and windows or buckets in the shared store, and
answer 429 with Retry-After.

**Follow-ups.** *Burst size?* From what the service behind can absorb, not from the customer's wishes.

</details>

**Q2. Why can't each gateway replica just enforce the limit?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Distributed counting.

**Strong answer.** Each replica sees only its share, so the total allowed is the limit times the replica count. In a
lab, three replicas each enforcing 100 a second admitted 200 a second, all that was offered. Dividing the limit by
the replica count is right only when traffic spreads evenly: pinned to one replica, the customer got 33 a second.
Exact limits need a shared counter, usually behind a local first stage.

**Follow-ups.** *Autoscaling?* The replica count changes, so split limits drift.

</details>

### Senior

**Q3. The rate-limit counter store went down. What should the gateway do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Fail-open and fail-closed, with their costs.

**Strong answer.** It depends on the endpoint. Fail open keeps the API up but removes the limit. In a lab, it also
added the counter timeout, 50 ms, to every request until something stopped asking the dead store, so a circuit
breaker matters. Fail closed keeps the limit and turns the counter outage into an API outage: everything got 429. I
fail open for ordinary traffic with a local bucket still applying a coarse limit, fail closed for money or abuse-prone
endpoints, and alert whenever fail-open is active.

**Follow-ups.** *What else can hang?* Name resolution: the timeout must include it.

</details>

**Q4. One customer says they are limited far below their plan. How do you investigate?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Connecting limiter design to balancing.

**Strong answer.** Check how the limit is enforced. If each replica holds a share (limit divided by replicas), a
customer whose traffic lands on one replica gets only that share. In the lab, source hashing gave 33 a second of a
100 limit. Causes: sticky or hash balancing, one long-lived connection under L4 balancing, a NAT making many clients
one address. Fix with a shared counter, or L7 balancing that spreads requests.

**Follow-ups.** *How do you show it?* Per-replica admitted counts for that customer.

</details>

### Staff

**Q5. Design rate limiting for a public API: 10,000 customers, 50,000 requests a second, three Regions.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Accuracy, latency, failure and cost together.

**Strong answer.** Limits per customer and plan in configuration. In each Region: gateway replicas with a local token
bucket that absorbs bursts and caps damage if the shared layer fails, then a shared counter store sharded by customer
with a timeout of tens of milliseconds and a circuit breaker. Decide whether limits are per Region (simple) or global
(needs cross-Region synchronisation, which is slower and approximate). Fail open with alerts for ordinary endpoints,
closed for sensitive ones. 429 with Retry-After; SDKs with backoff. Dashboards per customer. Capacity: the counter
store must handle every request's check, about 50,000 a second, or the local stage must filter first.

**Follow-ups.** *Global limits across Regions?* Allocate each Region a share and rebalance periodically (practice).

</details>

## One-screen cheat sheet

| | |
|---|---|
| Algorithms | token bucket (r, b) · fixed window (edge bursts) · sliding window |
| Measured (limit 100, offered 200, 3 replicas) | local full 200/s · split 100/s even, 33/s pinned · shared 100/s (+0.3 ms) |
| Counter down (measured) | fail open 200/s and +50 ms per request · fail closed 0/s |
| Design | local bucket first, shared counter by customer, short timeout + circuit breaker, per-endpoint fail mode |
| Response | 429, Retry-After (RFC 6585) |

## Self-check

1. Three replicas each enforce 100 a second. Offered 200, how many are admitted, and offered 1,000?
2. Why did a split limit give a customer 33 a second?
3. What did fail-open cost besides the limit?
4. When should a limiter fail closed?
5. Why did the first version of the lab fail in both modes when the counter disappeared?

<details markdown="1"><summary>Answers</summary>

1. 200 (all offered), and up to 300 at 1,000 offered: the limit times the replica count.
2. Source hashing sent all its traffic to one replica, which held a third of the limit.
3. Every admitted request waited the counter timeout (p50 52.7 ms against 2.7 ms).
4. Where exceeding the limit costs money or enables abuse; elsewhere fail open with alerts.
5. The gateway resolved the counter's name per request, outside its 50 ms timeout, and the lookup hung.

</details>

## Sources

- Envoy documentation: global rate limiting (a global service; local token buckets in front to absorb bursts); local
  rate limiting. <https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/other_features/global_rate_limiting>,
  <https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/other_features/local_rate_limiting>
- RFC 6585: Additional HTTP Status Codes, section 4 (429 Too Many Requests, Retry-After).
  <https://www.rfc-editor.org/rfc/rfc6585>
- Token bucket, Wikipedia. <https://en.wikipedia.org/wiki/Token_bucket>
- Handbook: [G14](../07-observability-sre/14-reliability-patterns.md), [A15](../01-foundations/15-load-balancing.md),
  [K8](08-global-load-balancing.md), [C14](../03-kubernetes/14-ingress-gateway.md).
- Lab: `labs/21-system-design/run-k9.sh`, `k9/gateway.py`, `k9/counter.py`, `k9/client.py`, `k9/haproxy.cfg`; runs 2
  and 3.
