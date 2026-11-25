# G14 Reliability patterns

**Reading time:** 55 minutes · **Priority:** P0 · **Last verified:** 2026-11-25
**Prerequisites:** [G12](12-capacity-load-testing.md) (capacity, queueing, open-model load); [G11](11-incident-command-postmortems.md)
for what these patterns look like during an incident. Kubernetes probes and graceful shutdown are in
[C8](../03-kubernetes/08-kubelet.md).

**Progress**

- [ ] I can set a timeout from a dependency's latency distribution and the caller's deadline
- [ ] I can explain how retries turn a short glitch into a lasting outage, and which controls stop it
- [ ] I can say what backoff with jitter does and does not do, and what a retry budget is
- [ ] I can explain circuit breakers, bulkheads and load shedding, and where each belongs
- [ ] I can describe a metastable failure: the vulnerable state, the trigger, the sustaining loop and hidden capacity
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Many large outages are made worse, or kept going, by how the rest of the system reacts to a first failure: clients
retry, queues grow, servers work on requests nobody is waiting for, and a short hiccup becomes a long outage
(practice). Timeouts, retries, backoff, budgets, circuit breakers and load shedding decide which way it goes, and
each can make things worse when set without thought. Interviewers ask "how do retries cause outages?", "how do you
set a timeout?", "what is a retry budget?" and, more and more, "what is a metastable failure?". The lab puts a
gateway with configurable policies in front of the G12 service, measures what different timeouts do at normal load,
triggers a three-second stall at 70% of capacity under seven policies, and overloads the service with and without
load shedding.

## Mental model

```text
 deadline        the user's total time budget; every attempt and every hop must fit inside what is left
 timeout         per attempt: above the dependency's normal tail (p99 or p99.9), well inside the deadline
 retry           a second chance for transient failures; also more load exactly when the dependency is weakest
 backoff+jitter  spreads retries in time so they do not arrive together; with open-loop traffic it does not
                 reduce how many there are
 retry budget    caps retries as a share of requests (for example 10%): amplification bounded by design
 circuit breaker stops calling a dependency that is mostly failing; probes it later (closed, open, half-open)
 load shedding   the server refuses work it cannot finish in time, cheaply and early (bounded queue, deadlines)
 bulkhead        separate pools per dependency or client class, so one cannot use up everything
 metastable      vulnerable state (fine, but above hidden capacity) -> trigger -> overload kept alive by a
 failure         feedback loop (retries, timeouts, wasted work) after the trigger is gone, until load is shed
```

## How it actually works

### The lab

The lab script ([lab page](../labs/load-and-chaos.md), `run-g14.sh` in `labs/15-load-and-chaos`) puts a Go gateway
(`gw/main.go`) in front of the G12 service (`svc/main.go`: 4 workers, exponential service times with a 10 ms mean, a
first-in, first-out queue). Each user request to the gateway has a 1 s deadline and becomes one or more attempts
against the service under a policy set by environment variables: an attempt timeout, a number of retries,
exponential backoff with full jitter (caps of 25, 50 and 100 ms), a retry budget (each request adds 0.1 tokens, each
retry spends one, at most 10 kept: Finagle-like, without Finagle's time-to-live on deposits or its minimum rate), and
a circuit breaker (opens for 2 s when at least half of at least 20 attempts in the last second failed; then lets 5
probes through). The service can shed load (`MAXQ`: refuse with 503 when that many requests are already waiting) and
honour cancellation (`HONOR_CANCEL`: a waiting request gives up when its caller disconnects); it counts work done
for callers who had already gone ("wasted work"). An attempt that times out closes its HTTP/1.1 connection, which
Go's server notices and reports as a cancelled request context; the next attempt opens a new connection. k6 2.4.0
sends open-model load to the gateway (G12). The service's capacity is measured at saturation first (G12's method):
about 381 to 390 requests a second (the estimate from the mean hold time runs a few percent low). Figures are from
runs 4 and 5 (5 checks, all passed in each); runs 1 to 3 were of earlier versions, with a review after run 2 (the lab page lists what they taught).

### Timeouts from the latency distribution (measured)

At half of capacity (191 to 195 requests a second), with one retry allowed, the gateway used three attempt timeouts:

| Attempt timeout | Attempts per request | Succeeded | Successful requests' p50 / p99 (ms) | Seconds of 25 with goodput under 10% | Attempts completed for callers who had gone |
|---|---|---|---|---|---|
| 200 ms | 1.00 | 100.0% | 8.6 to 8.7 / 47.6 to 48.1 | 0 | 0 |
| 50 ms | 1.01 | 100.0% | 8.4 to 8.8 / 47.1 to 48.2 | 0 | 36 to 39 |
| 15 ms | 1.99 | 1.1% | 8.9 to 9.4 / 28.4 to 30.6 | 25 | 11344 to 11587 |

Through the gateway at this load, requests take a median of about 9 ms and a p99 near 48 ms (the service's
exponential tail, G12). A 200 ms timeout never fired. A 50 ms timeout, near that p99, retried about 1% of requests
and lost none. A 15 ms timeout sits inside the service's normal latencies: about a fifth of first attempts take
longer (e^-1.5 = 0.22 for the exponential service time alone, computed), and if latency did not depend on load, one
retry would rescue all but about 5% (computed: 0.22 squared). The measurements were far worse, and they show a
metastable failure with no outside trigger. Every timed-out attempt still occupied a worker until it finished (the
service does not interrupt work, and the work was completed for nobody), and its retry added an attempt, so the
attempt rate rose towards 2 x 50% = 100% of capacity: exactly the worst case for one retry at half load, an edge the
lab chose. Once queues formed, almost every attempt took longer than 15 ms and failed, which kept the attempt rate at
capacity. In some runs the service fell into that state within seconds and stayed there; in others it flipped in
and out of it. A timeout that is too short does not just fail requests; it adds load exactly where the latency
comes from.

The rule: measure the dependency's latency distribution and set the attempt timeout above its normal tail. Amazon's
Builders' Library describes choosing an acceptable rate of false timeouts, such as 0.1%, and using the matching
percentile of the downstream latency, p99.9 in that case (documentation). Make sure retries fit inside the caller's
deadline, and propagate the remaining deadline downstream so nobody keeps working on a request whose caller has
given up; gRPC's deadline guide notes that some implementations propagate deadlines from an incoming call to
outgoing ones automatically (documentation).

### A metastable failure (measured)

Bronson and co-authors describe metastable failures (HotOS 2021): a system runs in a vulnerable state, healthy but
above its hidden capacity (the boundary between the stable and vulnerable states), so that a trigger can push it into
a state where goodput stays low, kept there by a sustaining effect such as work amplification, until a large
corrective action is taken (documentation). With R retries per request and no other limit, the hidden capacity for a
retry loop is about capacity / (1 + R) (computed): 25% of capacity with 3 retries, 50% with one. The lab ran at 70% of
capacity (267 to 273 requests a second), well into the vulnerable state, and stalled the service for 3 s, 15 s into a
60 s test, under seven gateway policies (attempt timeout 100 ms; 3 retries where retries are on):

| Policy | Before the stall: goodput (offered) | During the stall: goodput | 20 to 40 s after: goodput (offered) | Attempts per request after | Wasted work (attempts) | Back after the stall (s) |
|---|---|---|---|---|---|---|
| No retries | 267 to 273 (267 to 273) | 9 to 10 | 267 to 273 (267 to 273) | 1.00 | 2707 to 3020 | 7 to 8 |
| 3 immediate retries | 267 to 273 (267 to 273) | 8 | 0 (267 to 273) | 4.01 to 4.02 | 16425 to 16778 | never |
| 3 retries, exponential backoff, full jitter | 267 to 273 (267 to 273) | 10 to 12 | 0 (267 to 273) | 4.02 | 16693 to 16853 | never |
| 3 retries, 10% retry budget | 267 to 273 (267 to 273) | 7 to 9 | 267 to 273 (267 to 273) | 1.00 | 3836 to 4160 | 10 |
| 3 immediate retries, circuit breaker | 267 to 273 (267 to 273) | 9 to 11 | 267 to 273 (267 to 273) | 1.00 | 253 to 266 | 1 |
| 3 immediate retries, bounded queue at the service | 267 to 272 (267 to 273) | 65 to 68 | 267 to 273 (267 to 273) | 1.00 | 12 to 14 | 0 |
| the same, cancellation honoured too | 267 to 273 (267 to 273) | 68 to 69 | 267 to 273 (267 to 273) | 1.00 | 4 to 6 | 0 |

Per-5-second timelines from one run (offered / successful / attempts to the service, per second):

```text
none       0-5s 234/234/234  5-10s 267/267/267  10-15s 267/267/267  15-20s 267/8/267  20-25s 267/0/267  25-30s 267/251/267
           30-35s 267/267/267  35-40s 267/267/267  40-45s 267/267/267  45-50s 267/267/267  50-55s 267/267/267  55-60s 267/267/267
immediate  0-5s 238/237/238  5-10s 267/267/267  10-15s 267/267/267  15-20s 267/6/1018  20-25s 267/0/1068  25-30s 267/0/1068
           30-35s 267/0/1068  35-40s 267/0/1068  40-45s 267/0/1068  45-50s 267/0/1068  50-55s 267/0/1068  55-60s 267/0/1090
breaker    0-5s 245/245/245  5-10s 267/267/267  10-15s 267/267/267  15-20s 267/27/77  20-25s 267/267/267  25-30s 267/267/267
           30-35s 267/268/267  35-40s 267/267/267  40-45s 267/266/267  45-50s 267/267/267  50-55s 267/267/267  55-60s 267/267/267
shedq      0-5s 246/245/246  5-10s 267/267/267  10-15s 267/267/267  15-20s 267/105/753  20-25s 267/267/267  25-30s 267/267/267
           30-35s 267/266/267  35-40s 267/268/267  40-45s 267/266/267  45-50s 267/268/267  50-55s 267/267/267  55-60s 267/267/268
(run 4; each cell: seconds, then offered / goodput / attempts a second)
```

The collapse needs conditions, and the lab sets all of them on purpose: an unbounded first-in, first-out queue at the
service; no dropping of abandoned work (the service does not honour cancellation, and its service time cannot be
interrupted); retries whose total, (1 + retries) x load, exceeds capacity (4 x 0.7 = 2.8 times); and a deadline long
enough to allow every attempt (4 x 100 ms plus backoff fits in 1 s). Remove any one and the loop breaks, which is why
each of the fixes below works.

- **No retries:** the stall built a queue of about three seconds' requests, all of which timed out at the gateway;
  the service worked through them and the arrivals during the drain for callers who had gone (2707 to 3020 attempts
  wasted), and was back 7 to 8 s after the stall ended, because 70% load leaves 30% to drain the queue.
- **Three immediate retries:** the same stall made every attempt time out, so each request became four attempts, about
  2.8 times capacity. The queue never drained: it kept growing, so every attempt waited longer than its timeout,
  failed and was retried. Twenty to forty seconds after the stall ended, goodput was still zero, the service was busy
  at full capacity, and nearly all its work was wasted (16425 to 16778 attempts). Nothing was broken any more; the failure
  kept itself alive, and because the queue only grows, it gets harder to escape the longer it lasts: without
  cancellation, the backlog has to be flushed or the service restarted.
- **Exponential backoff with full jitter** behaved the same. In an open-loop system (new users keep arriving at the
  same rate), the attempt rate in steady state is arrivals times attempts per request whatever the delay between
  them, so backoff lowers it only if retries run out of deadline. Marc Brooker's AWS blog post shows jitter cutting
  calls and time in a simulation of a fixed set of clients colliding on one resource, a closed loop where waiting does
  lower the rate (documentation); real systems have both kinds of clients (practice).
- **A 10% retry budget** let the same 3-retry policy retry only about one request in ten once the tokens were spent,
  so attempts stayed near one per request; the service came back 10 s after the stall (no retries:
  7 to 8 s), with somewhat more wasted work. Budgets keep the benefit of retries for occasional failures and remove
  most of the amplification under widespread failure. Finagle's default budget allows about 20% of requests plus 10
  retries a second; gRPC throttles retries when its ratio of failures to successes passes a threshold; Envoy recommends
  retry budgets; the Google SRE book combines up to three attempts per request with a per-client retry ratio of 10%
  (documentation).
- **A circuit breaker** in front of the 3 immediate retries opened during the stall and rejected requests at the
  gateway instead of sending them (1179 to 1208 requests in all). Users got failures during the stall exactly as without
  retries, but the service's queue stayed short, and it was back 1 s after the stall, with less wasted work
  than no retries or the budget.
- **A bounded queue at the service** (at most 8 waiting), with the same 3 immediate retries: the longest wait
  in the queue is about 8 x 10.5 ms / 4 = 21 ms (computed), well under the 100 ms attempt timeout, so admitted attempts
  rarely timed out, and the excess was refused at once with a cheap 503 (3238 to 3309 attempts). The gateway retried
  those 503s immediately, which the cheap refusal made survivable here, but it is the wrong client behaviour (see
  below). It was back 0 s after the stall. Honouring cancellation as well changed little (0 s),
  because the bounded queue had already removed most of the dead work. The sizing rule: queue limit x service time /
  workers should stay below the attempt timeout (practice).

### Overload: goodput with and without shedding (measured)

At 150% of capacity (572 to 585 requests a second, no retries), an unbounded queue let every request wait longer than
the 1 s deadline: after the first seconds, goodput was 0.0 requests a second, the service was fully busy, and by
the end of the load 10520 to 10676 of its 11607 to 11804 completed requests had been for callers who had gone. With at most
8 requests waiting and cancellation honoured, the service refused the excess quickly and kept goodput at
376.3 to 379.6 requests a second, about its capacity. This is the shape Amazon's load-shedding article asks for: goodput
rises with offered load, then plateaus, and stays flat beyond capacity instead of collapsing (documentation).

### The patterns, and where they belong (documentation and practice)

- **Timeouts and deadlines:** every remote call has a timeout; the user-facing deadline is passed down so each hop
  knows how much time is left. Servers check the deadline before starting expensive work.
- **Retries:** only for transient and idempotent failures (or with idempotency keys); with backoff and jitter; within a
  budget. Amazon's best practice for low-cost control-plane and data-plane operations is to retry at a single point in
  the stack, and its example of five layers each trying three times is 243 times the load at the bottom
  (documentation; 3 to the 5th power, computed). Honour Retry-After (or gRPC's pushback) when a server sends it;
  otherwise treat 429 and 503 as overload: retry only within the budget, with backoff. The SRE book has overloaded
  servers return an "overloaded; don't retry" error once retries are already common, so that callers do not multiply
  them up the stack (documentation).
- **Client-side throttling:** the SRE book's adaptive throttling has each client compare the requests it attempted with
  those the backend accepted over the last two minutes, and reject locally, with rising probability, once requests
  exceed K times accepts; Google generally prefers K = 2 (documentation).
- **Circuit breakers:** a pattern popularised by Michael Nygard ("Release It!", as Martin Fowler describes it): fail
  fast when a dependency is mostly failing, probe later. Amazon warns that breakers introduce modal behaviour that is
  hard to test and can add recovery time, and prefers limiting retries locally with a token bucket, which the AWS SDK
  has done since 2016 (documentation). Envoy's "circuit breakers" are different: limits on connections, pending
  requests, active requests and active retries per upstream cluster, enabled by default with modest values; error-based
  ejection of hosts is its separate outlier detection, a form of passive health checking (documentation).
- **Load shedding:** the server decides what it can finish in time: bounded queues, dropping requests whose deadline
  has passed, cheap rejection, priority classes so that health checks and critical traffic are kept. Amazon's article
  covers these, and both it and the SRE book's cascading-failures chapter suggest last-in, first-out queueing or CoDel
  so that a backlog of stale requests does not starve fresh ones (documentation). The SRE book's overload chapter tags
  requests with criticality and sheds the least critical first (documentation).
- **Rate limiting versus shedding:** rate limits enforce per-client quotas whatever the server's state; load shedding
  reacts to the server's own state. Both are needed: quotas stop one client from taking everything, shedding protects
  the server from everyone at once (practice).
- **Bulkheads:** separate pools, threads or connection limits per dependency or per client class, so one slow
  dependency or noisy client cannot use up the service's capacity for everything else.
- **Adaptive concurrency:** instead of a fixed queue limit, a limiter that raises the allowed concurrency while
  latency stays low and cuts it when latency rises (AIMD or gradient algorithms; Envoy has an adaptive concurrency
  filter, and Netflix published a concurrency-limits library) (practice).
- **Hedged requests:** send a second copy after the usual latency (for example the p95) and use whichever answers
  first, which cuts the tail at a small cost in load (Dean and Barroso, "The Tail at Scale"); gRPC throttles hedges with
  the same tokens as retries (documentation).
- **Stampedes:** many clients reloading the same expired cache entry or reconnecting at once after a failover;
  request coalescing, jittered expiry and staggered reconnects prevent it (practice).
- **Idempotency:** retries are only safe if repeating the request does no harm; idempotency keys make writes safe to
  retry.

## Hands-on

```bash
bash labs/15-load-and-chaos/run-g14.sh                   # about 11 minutes; needs Docker and Python
LOADF=0.2 bash labs/15-load-and-chaos/run-g14.sh         # below the hidden capacity of 3 retries (break-it 1)
```

What the lab used:

```text
gateway   DEADLINE_MS, TIMEOUT_MS, RETRIES, BACKOFF=exp, BASE_MS, JITTER=full, BUDGET, BREAKER=on;
          GET /api, /series (per-second user requests, successes, attempts, retries, breaker rejections,
          budget denials), /stats, /reset (returns the reset time)
service   MAXQ (bounded queue, 503 beyond it), HONOR_CANCEL=1 (stop waiting when the caller disconnects);
          /stats: waiting, shed, cancelled, completed, wasted; /stall?ms= (returns the stall's start)
k6 2.4.0  constant-arrival-rate (open model) against the gateway; http_req_duration{expected_response:true}
```

Break-it exercises (predict first):

1. Predict the highest load at which three immediate retries still recover from the stall, then run with `LOADF=0.2`
   and `LOADF=0.3` to check it.
2. Give the backoff scenario `BASE_MS=500` (edit its `ge=`). Does it recover? Count the attempts per request: how many
   retries still fit in the 1 s deadline?
3. Set `BUDGET=0.5` for the budget scenario. Where between "no retries" and "immediate retries" does it land?
4. Run with `MAXQ=200`. Is a queue of 200 still load shedding with a 100 ms attempt timeout? Use the sizing rule.
5. In section 1, change the 15 ms run to `HONOR_CANCEL=1` on the service (edit `start`). Does the collapse go away?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Outage outlives its trigger | Metastable failure: retries or timeouts keep the service overloaded | Attempts per request well above 1; server busy, goodput near 0; wasted work | Shed load (drop retries, budgets, breakers, server-side shedding); flush queues of abandoned work |
| Load on a dependency multiplies during its incident | Retries at several layers | Attempts per user request; retries per hop | Retry at one layer; budgets; Retry-After and "don't retry" signals |
| Many requests fail although the dependency is healthy | Timeout inside the dependency's normal latency | Timeout rate at normal load; latency histogram | Timeout above the dependency's p99 or p99.9, within the deadline |
| Server busy, users still failing | Work done for callers who gave up (no deadline propagation, unbounded FIFO queues) | Completed requests whose client had disconnected | Propagate deadlines, honour cancellation, bound queues, LIFO or CoDel |
| Breaker flaps open and closed | Thresholds too tight, too few probes, shared breaker for different endpoints | Breaker state changes | Tune window and thresholds; breaker per dependency and endpoint |
| One slow dependency stalls everything | No bulkheads: shared thread or connection pool | Pool exhausted by calls to one dependency | Separate pools and limits per dependency |
| Health checks fail under load and capacity shrinks | Health checks queue behind user traffic | Instances ejected during load peaks | Answer health checks first; separate priority |
| Duplicate side effects after retries | Non-idempotent retried writes | Duplicate records | Idempotency keys; retry only idempotent calls |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| More retries | Masks transient errors | Amplification under widespread failure; latency; lower hidden capacity |
| Retry budget | Retries for occasional failures, bounded amplification | Some requests fail that a retry would have saved |
| Backoff and jitter | Avoids synchronised retries; smoother load | Longer latency; does not cap volume under open-loop traffic |
| Circuit breaker | Fast failure, recovery time for the dependency | Rejects requests that might have succeeded; modal behaviour, tuning |
| Server-side load shedding | Keeps goodput at capacity under overload | Some users see errors early; must be cheap |
| Short timeouts | Fail fast, free resources | Failures and retries at normal load if inside the tail |
| Long timeouts | Fewer spurious failures | Resources held by stuck calls; deadlines blown |
| Hedged requests | Cut tail latency | Extra load; needs a budget too |

## Production concerns

- **Measure amplification.** Attempts per user request, per hop, as a metric with an alert; it is the earliest sign
  of a retry storm.
- **One retry layer.** Decide where retries happen (usually close to the user, or in the service mesh), and turn the
  others off.
- **Defaults in libraries and meshes.** Know what your HTTP clients, SDKs and service mesh do by default (retries,
  timeouts, breakers); some retry several times with no budget, while others, such as the AWS SDK, use a token bucket
  (practice and documentation).
- **Overload tests.** Load test past capacity and inject stalls (G12, G13): goodput should plateau, and the system
  should recover by itself when the trigger ends. Find the hidden capacity, not only the advertised one.
- **Recovery playbook.** When a metastable failure is suspected, reduce load first: disable retries, shed at the edge,
  block a noisy client, flush or restart queues full of abandoned work, scale up; then restore gradually.
- **Cancellation and deadlines.** Propagate them through every hop, and check them before expensive work and when
  taking requests off queues.
- **Priorities.** Shed low-priority work first; keep health checks and control traffic out of the user queue.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Retries make a service more reliable." | For occasional failures; under widespread failure they multiply load (4 attempts per request in the lab) and can keep the service down. |
| "Exponential backoff with jitter prevents retry storms." | It spreads retries in time; with open-loop traffic in the lab it changed nothing, because each request still made four attempts. |
| "When the trigger is fixed, the outage ends." | Not in a metastable failure: the lab's service stayed at zero goodput 20 to 40 s after the stall ended. |
| "A short timeout protects us." | Inside the dependency's normal latency it causes failures and, with retries, extra load: the lab collapsed at half load. |
| "Queues absorb overload." | Unbounded queues turn overload into latency for everyone; at 150% the lab's goodput fell to zero. |
| "Envoy circuit breakers open on errors." | Envoy's are concurrency and retry limits; error-based ejection is outlier detection. |

## Interview section

### Say it out loud (about 60 seconds)

> Every remote call gets a timeout set from the dependency's latency distribution, above its normal tail and inside
> the caller's deadline, and the deadline is passed downstream. Retries help with occasional failures but multiply
> load under widespread failure. In a lab, a three-second stall at 70% load turned three immediate retries into four
> attempts per request; the service stayed overloaded, and goodput was still zero twenty to forty seconds after the
> stall ended, with the service busy on requests nobody was waiting for: a metastable failure. With three retries the
> hidden capacity is only a quarter of the real one. Backoff with jitter didn't change that, because new users keep
> arriving and each still makes four attempts. What recovered was a retry budget, a circuit breaker, and a bounded
> queue at the service. Under plain overload at 150% of capacity, an unbounded queue gave zero goodput while shedding
> kept it at capacity. So: one retry layer with a budget, breakers or client-side throttling, bounded queues,
> deadlines, cancellation and idempotency.

### Fundamental

**Q1. How do you choose a timeout for a call to another service?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Timeouts from data, and their interaction with retries.

**Strong answer.** From the dependency's latency distribution under normal load: pick an acceptable rate of false
timeouts and use the matching percentile, so healthy calls do not time out (Amazon describes 0.1%, so p99.9); and
inside the caller's own deadline, leaving room for a retry if there is one. In a lab, a timeout near the dependency's
p99 retried about 1% of requests; one inside its normal latency (15 ms against a 10 ms mean) made 1.99 attempts
per request and only 1% of requests succeeded, because the timed-out attempts still used the service and
their retries pushed it to capacity. I also propagate the remaining deadline, so downstream services stop working on
requests nobody waits for, and revisit timeouts when latency changes.

**Follow-ups.** *Same timeout for every call?* No: per dependency and operation. *Why not very long?* Stuck calls hold
threads and connections, and the user's deadline passes anyway.

</details>

**Q2. What is exponential backoff with jitter, and why is it not enough on its own?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing what each control does.

**Strong answer.** Backoff makes each retry wait longer than the last, and jitter randomises the wait, so clients do
not retry in lockstep and hit the dependency at the same moments. With a fixed set of clients that retry until they
succeed, waiting also lowers the rate. But with open-loop traffic, where new users keep arriving, the attempt rate is
arrivals times attempts per request whatever the waits. In a lab where a stall triggered a retry storm, three retries
with exponential backoff and full jitter still produced four attempts per request and the service stayed down,
exactly like immediate retries. To cap the amount you need a retry budget, a circuit breaker or client-side
throttling, and the server needs to shed load.

**Follow-ups.** *Full versus equal versus decorrelated jitter?* AWS's comparison found plain exponential backoff the
clear loser, equal jitter slower and slightly more work than full jitter, and full jitter less work than decorrelated
jitter but slightly more time. *When are retries pointless?* For overload or non-transient errors.

</details>

### Senior

**Q3. How do retries cause outages, and how do you prevent it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Amplification and metastability.

**Strong answer.** When a dependency slows or fails broadly, every caller retries, so the dependency gets several times
its normal load exactly when it is weakest; across layers the multiplication compounds (Amazon's example of five
layers of three tries is 243 times). If the extra load keeps it overloaded, the retries keep failing and the overload
sustains itself after the original cause is gone. In a lab, a 3-second stall at 70% load left a service with three
immediate retries at zero goodput for the rest of the test, busy on wasted work; it needed an unbounded queue, no
cancellation and retries worth more than its spare capacity, which real systems often have. Prevention: retry at one
layer, only idempotent and transient failures, with backoff and jitter, within a retry budget, honouring Retry-After;
servers shed load with bounded queues and honour deadlines and cancellation; and amplification is a monitored metric.

**Follow-ups.** *How do you get out once it happens?* Reduce load below capacity: turn off retries, shed at the edge,
flush the backlog, scale up, then restore. *Why does the service not recover on its own?* Its queue is full of requests
that will time out; serving them produces nothing.

</details>

**Q4. Circuit breakers, bulkheads and load shedding: what does each do, and where does it live?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Distinguishing client-side and server-side protection.

**Strong answer.** A circuit breaker lives in the caller: when most calls to a dependency fail, it stops calling for
a while and probes later, failing fast for the caller and giving the dependency room; in a lab a breaker in front of
aggressive retries recovered within seconds of a stall. Amazon cautions that breakers add modal behaviour and prefers
a local retry token bucket. Envoy uses the name for concurrency limits per upstream (connections, pending requests,
requests, retries). A bulkhead partitions resources (threads, connections, quotas) per dependency or client class so
one cannot exhaust the rest. Load shedding lives in the server: it refuses what it cannot finish in time, cheaply and
early, keeping goodput at capacity; in the lab at 150% of capacity, shedding kept goodput at about capacity while an
unbounded queue fell to zero.

**Follow-ups.** *Which first?* Server-side shedding protects against every client; client controls protect the client
and help the server. *How do you shed fairly?* Per-client quotas and priority classes.

</details>

### Staff

**Q5. What is a metastable failure, and how would you design a system to resist one?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Systems thinking about feedback loops.

**Strong answer.** Bronson and colleagues describe a system that runs fine in a vulnerable state, above its hidden
capacity, until a trigger (a stall, a deploy, a cache flush, a failover) pushes it into a bad state that a sustaining
effect keeps alive: retries, timeouts that cause more work, cache misses that overload the database, or lost
efficiency. The trigger can be small and gone; the loop remains. In a lab, three seconds of stall at 70% load gave a
lasting failure with immediate retries and a quick recovery without them; with three retries, hidden capacity is about
a quarter of capacity. Design: know the sustaining loops (work amplification per request, cache dependence, retry
policies), bound them (retry budgets, breakers, bounded queues, deadlines, cancellation, priority shedding), keep
headroom where a loop exists, test triggers on purpose (stalls, cold caches, failovers) and check that the system
recovers by itself, and have a load-reduction playbook.

**Follow-ups.** *How do you detect it?* Goodput falls while utilisation stays high, and attempts per request or cache
miss rates rise. *Why do teams run in the vulnerable state?* It is more efficient; the cost is the tail risk.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Timeout | above the dependency's normal tail (false-timeout rate -> percentile), inside the deadline; propagate deadlines |
| Retries | transient and idempotent only; one layer; backoff + jitter; within a budget; honour Retry-After |
| Hidden capacity | with R retries and no other limit, about capacity / (1 + R): 25% with 3 retries |
| Retry storm (measured) | 3 s stall at 70% load + 3 immediate retries: 4 attempts per request, goodput 0 twenty to forty seconds later |
| Backoff + jitter (measured) | the same with open-loop traffic: spreads retries, does not reduce them |
| Fixes (measured) | 10% retry budget, circuit breaker, bounded queue at the service: all recovered |
| Overload (measured) | 150%: unbounded queue goodput 0.0; bounded queue with cancellation 376.3 to 379.6 |
| Layers | Amazon's example: 5 layers x 3 tries = 243 times the load at the bottom |

## Self-check

1. A dependency's p50 is 20 ms and its p99.9 120 ms; your deadline is 500 ms. Pick an attempt timeout and a retry
   policy.
2. A client calls A, A calls B, B calls C; the client, A and B each make up to four attempts per call. How many attempts
   can one user request cause at C?
3. Why did exponential backoff with full jitter not help in the lab's retry storm?
4. With 3 immediate retries and no other limit, below what share of capacity can the lab's service still recover from
   the stall, and why?
5. Why does an unbounded queue give zero goodput under sustained overload, even though the server is fully busy?

<details markdown="1"><summary>Answers</summary>

1. About 150 to 200 ms (above the p99.9 with a little margin), at most one retry, given only the time left in the
   deadline, with jitter and a retry budget.
2. 4 x 4 x 4 = 64 (computed).
3. New requests kept arriving at the same rate and each still made four attempts; backoff only changed when they
   arrived. The load stayed above capacity.
4. Below about 25% (capacity / (1 + 3), computed): there, even when every attempt fails, four attempts per request do
   not exceed capacity, so the queue drains.
5. Every request waits behind the backlog longer than its deadline; the server completes requests whose callers have
   already given up.

</details>

## Sources

- N. Bronson, A. Aghayev, A. Charapko, T. Zhu, "Metastable Failures in Distributed Systems", HotOS 2021 (vulnerable
  state, sustaining effect, hidden capacity). <https://sigops.org/s/conferences/hotos/2021/papers/hotos21-s11-bronson.pdf>
- Amazon Builders' Library: "Timeouts, retries, and backoff with jitter" (false-timeout rate, retrying at a single
  point, the 243x example, circuit breakers' modal behaviour, the SDK's token bucket) and "Using load shedding to avoid
  overload". <https://aws.amazon.com/builders-library/timeouts-retries-and-backoff-with-jitter/>,
  <https://aws.amazon.com/builders-library/using-load-shedding-to-avoid-overload/>
- Marc Brooker, "Exponential Backoff And Jitter", AWS Architecture Blog. <https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/>
- gRPC proposal A6, client retries (retry throttling, hedging). <https://github.com/grpc/proposal/blob/master/A6-client-retries.md>;
  gRPC deadlines guide. <https://grpc.io/docs/guides/deadlines/>
- Finagle client documentation (RetryBudget). <https://twitter.github.io/finagle/guide/Clients.html>
- Envoy documentation: circuit breaking, outlier detection.
  <https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/upstream/circuit_breaking>,
  <https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/upstream/outlier>
- Martin Fowler, "CircuitBreaker" (on the pattern Michael Nygard popularised in "Release It!").
  <https://martinfowler.com/bliki/CircuitBreaker.html>
- Google SRE book: "Handling Overload" (adaptive throttling, criticality, retry budgets, "overloaded; don't retry")
  and "Addressing Cascading Failures" (LIFO, CoDel, load shedding). <https://sre.google/sre-book/handling-overload/>,
  <https://sre.google/sre-book/addressing-cascading-failures/>
- Jeffrey Dean and Luiz André Barroso, "The Tail at Scale", Communications of the ACM 56(2), 2013 (hedged requests).
- Lab: `labs/15-load-and-chaos/run-g14.sh`, `gw/main.go`, `svc/main.go`, `analyze.py`, runs 4 and 5.
