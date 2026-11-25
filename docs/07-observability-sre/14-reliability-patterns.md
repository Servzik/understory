# G14 Reliability patterns

**Reading time:** 50 minutes · **Priority:** P0 · **Last verified:** 2026-11-25
**Prerequisites:** [G12](12-capacity-load-testing.md) (capacity, queueing, open-model load); [G11](11-incident-command-postmortems.md)
for what these patterns look like during an incident. Kubernetes probes and graceful shutdown are in
[C8](../03-kubernetes/08-kubelet.md).

**Progress**

- [ ] I can set a timeout from a dependency's latency distribution and the caller's deadline
- [ ] I can explain how retries turn a short glitch into a lasting outage, and which controls stop it
- [ ] I can say what backoff with jitter does and does not do, and what a retry budget is
- [ ] I can explain circuit breakers, bulkheads and load shedding, and where each belongs
- [ ] I can describe a metastable failure: the vulnerable state, the trigger and the sustaining loop
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Most large outages are not caused by the first failure but by how the rest of the system reacts to it: clients
retry, queues grow, servers work on requests nobody is waiting for, and a three-second hiccup becomes an hour-long
outage (practice). Timeouts, retries, backoff, budgets, circuit breakers and load shedding are the tools that decide
which way it goes, and each can make things worse when set without thought. Interviewers ask "how do retries cause
outages?", "how do you set a timeout?", "what is a retry budget?" and, more and more, "what is a metastable
failure?". The lab puts a gateway with configurable policies in front of the G12 service, measures what different
timeouts do at normal load, triggers a three-second stall at 70% of capacity under six policies, and overloads the
service with and without load shedding.

## Mental model

```text
 deadline        the user's total time budget; every attempt and every hop must fit inside what is left
 timeout         per attempt: above the dependency's normal tail (p99 or p99.9), well inside the deadline
 retry           a second chance for transient failures; also more load exactly when the dependency is weakest
 backoff+jitter  spreads retries in time so they do not arrive together; does not reduce how many there are
 retry budget    caps retries as a share of requests (for example 10%): amplification bounded by design
 circuit breaker stops calling a dependency that is mostly failing; probes it later (closed, open, half-open)
 load shedding   the server refuses work it cannot finish in time, cheaply and early (bounded queue, deadlines)
 bulkhead        separate pools per dependency or client class, so one cannot use up everything
 metastable      vulnerable state (fine, but high load) -> trigger -> overload kept alive by a feedback loop
 failure         (retries, timeouts, wasted work) even after the trigger is gone, until load is shed
```

## How it actually works

### The lab

The lab script ([lab page](../labs/load-and-chaos.md), `run-g14.sh` in `labs/15-load-and-chaos`) puts a Go gateway
(`gw/main.go`) in front of the G12 service (`svc/main.go`: 4 workers, exponential service times with a 10 ms mean).
Each user request to the gateway has a 1 s deadline and becomes one or more attempts against the service under a
policy set by environment variables: an attempt timeout, a number of retries, exponential backoff with full jitter
(25, 50, 100 ms caps), a retry budget (each request adds 0.1 tokens, each retry spends one, at most 10 kept: the
shape of Finagle's budget), and a circuit breaker (opens for 2 s when at least half of at least 20 attempts in the
last second failed; then lets 5 probes through). The service can shed load (`MAXQ`: refuse with 503 when that many
requests are already waiting) and honour cancellation (`HONOR_CANCEL`: a waiting request gives up when its caller
disconnects); it counts work done for callers who had already gone ("wasted work"). k6 2.4.0 sends open-model load
to the gateway (G12). The service's capacity is measured at saturation first (G12's method): 372 to 382 requests a
second. Figures are from runs 1 and 2 (5 checks, all passed in each); the lab page lists what the runs taught.

### Timeouts from the latency distribution (measured)

At half of capacity (186 to 191 requests a second), with one retry allowed, the gateway used three attempt timeouts:

| Attempt timeout | Attempts per request | Succeeded | User p50 / p99 (ms) |
|---|---|---|---|
| 200 ms | 1.00 | 100.0% | 8.8 to 8.9 / 48.2 to 48.3 |
| 50 ms | 1.01 | 100.0% | 8.5 to 8.7 / 46.4 to 46.6 |
| 15 ms | 1.48 to 1.84 | 19.7 to 66.3% | 15.3 to 31.5 / 32.6 to 32.7 |

The service's own latency has a median around 8 ms and a p99 near 48 ms (an exponential tail, G12). A 200 ms timeout
never fired. A 50 ms timeout, near the p99, retried about 1% of requests and lost none. A 15 ms timeout sits inside
the service's normal latencies: about a quarter of first attempts take longer than 15 ms, and if latency did not
depend on load, one retry would rescue all but about 6% (computed: 0.24 squared). It did much worse, and differently
in each run: the retries raised the load to 1.48 to 1.84 attempts per request, close to the service's capacity, and
the timed-out attempts were not cancelled at the service, so queues formed, latency rose, and more attempts timed
out. A timeout that is too short does not just fail requests; it adds load exactly where the latency comes from.

The rule: measure the dependency's latency distribution and set the attempt timeout above its normal tail. Amazon's
Builders' Library describes choosing an acceptable rate of false timeouts, such as 0.1%, and using the matching
percentile of the downstream latency, p99.9 in that case (documentation). Make sure retries fit inside the caller's
deadline, and propagate the remaining deadline downstream so nobody keeps working on a request whose caller has
given up; some gRPC implementations propagate deadlines from an incoming call to outgoing ones automatically
(documentation).

### A metastable failure (measured)

Bronson and co-authors describe metastable failures (HotOS 2021): a system runs in a vulnerable state, healthy but
at high enough load that a trigger can push it into a state where goodput stays low, kept there by a sustaining
effect such as work amplification, until a large corrective action is taken (documentation). The lab reproduced the
pattern. At 70% of capacity (260 to 267 requests a second), the service stalled for 3 s, 15 s into a 60 s test, under
six gateway policies (attempt timeout 100 ms, 3 retries where retries are on):

| Policy | Before the stall: goodput (offered) | 20 to 40 s after it: goodput (offered) | Attempts per request after | Wasted work at the service | Recovered |
|---|---|---|---|---|---|
| No retries | 246 to 260 (260 to 267) | 260 to 267 (260 to 267) | 1.00 | 2152 to 2813 | yes |
| 3 immediate retries | 260 to 267 (260 to 267) | 0 (260 to 267) | 4.02 | 16596 to 16661 | no |
| 3 retries, exponential backoff, full jitter | 260 to 267 (260 to 267) | 0 (260 to 267) | 4.02 | 16458 to 16932 | no |
| 3 retries, 10% retry budget | 260 to 267 (260 to 267) | 260 to 267 (260 to 267) | 1.00 | 3352 to 4272 | yes |
| 3 immediate retries, circuit breaker | 246 to 260 (260 to 267) | 260 to 267 (260 to 267) | 1.00 | 257 | yes |
| 3 immediate retries, service sheds load | 261 to 267 (260 to 267) | 260 to 267 (260 to 267) | 1.00 | 5 to 6 | yes |

Per-5-second timelines from one run (user requests / successful / attempts to the service, per second):

```text
none       0-5s 245/244/245  5-10s 267/267/267  10-15s 267/267/267  15-20s 267/7/267  20-25s 267/0/267  25-30s 267/231/267
           30-35s 267/267/267  35-40s 267/267/267  40-45s 267/267/267  45-50s 267/267/267  50-55s 267/267/267  55-60s 267/267/267
immediate  0-5s 238/238/238  5-10s 267/267/267  10-15s 267/267/267  15-20s 267/8/1015  20-25s 267/0/1068  25-30s 267/0/1067
           30-35s 267/0/1069  35-40s 267/0/1068  40-45s 267/0/1068  45-50s 267/0/1068  50-55s 267/0/1091  55-60s 267/0/1063
breaker    0-5s 246/246/246  5-10s 267/267/267  10-15s 267/267/267  15-20s 267/26/77  20-25s 267/267/267  25-30s 267/267/267
           30-35s 267/267/267  35-40s 267/267/267  40-45s 267/267/267  45-50s 267/267/267  50-55s 267/267/267  55-60s 267/267/267
shed       0-5s 245/244/245  5-10s 267/268/267  10-15s 267/266/267  15-20s 267/109/746  20-25s 267/267/267  25-30s 267/267/267
           30-35s 267/266/267  35-40s 267/268/267  40-45s 267/266/267  45-50s 267/267/267  50-55s 267/267/267  55-60s 267/267/267
(run 1; each cell: seconds, then offered / goodput / attempts a second)
```

- **No retries:** the stall built a queue of about three seconds' requests, all of which timed out at the gateway;
  the service then worked through them for callers who had gone (2152 to 2813 wasted), and recovered within about 10 s,
  because 70% load leaves 30% to drain the queue.
- **Three immediate retries:** the same stall made every attempt time out, so each request became four attempts:
  about four times the load, well past capacity. The queue never drained, every attempt waited longer than its
  timeout, so every attempt failed and was retried. Forty seconds after the stall ended, goodput was still zero, the
  service was busy at full capacity, and almost everything it did was wasted (16596 to 16661 requests' work). Nothing was
  broken any more; the failure kept itself alive. That is the metastable state.
- **Exponential backoff with full jitter** behaved the same. Backoff and jitter spread retries out in time, which
  helps when many clients would otherwise retry in lockstep, but with three retries each request still produced four
  attempts. In AWS's architecture blog, jitter cut both calls and time in a simulation of clients colliding on one
  resource, because it stopped them from colliding again and again (documentation); in the lab the extra attempts
  came from timeouts on an overloaded queue, not from collisions, so spreading them out did not reduce them. The lab's backoff was short (25 to 100 ms) compared with the overload; longer backoff lowers the
  rate of attempts but also delays every retry.
- **A 10% retry budget** let the same 3-retry policy retry only about one request in ten once the tokens were spent,
  so attempts stayed near one per request and the service recovered as fast as with no retries. Budgets keep the
  benefit of retries for occasional failures and remove the amplification under widespread failure; Finagle's
  default allows about 20% plus 10 retries a second, gRPC throttles retries when its ratio of failures to successes
  passes a threshold, and Envoy recommends retry budgets (documentation).
- **A circuit breaker** in front of the 3 immediate retries opened during the stall, rejected requests at the gateway
  instead of sending them, let the service's queue drain, and closed after its probes succeeded: recovery within
  seconds, and the least wasted work of the retrying policies.
- **Load shedding at the service** (at most 8 requests waiting, cancellation honoured), with the same 3
  immediate retries: during the stall the service refused the excess at once (2871 to 2954 requests with 503) and stopped
  waiting for 232 requests whose callers had gone, so its queue never filled with dead work, and it recovered as
  soon as the stall ended.

### Overload: goodput with and without shedding (measured)

At 150% of capacity (558 to 573 requests a second, no retries), an unbounded queue let every request wait longer than
the 1 s deadline: after the first seconds, goodput was 0.0 requests a second, the service was fully busy, and
10913 to 10948 of its 12017 to 12056 completed requests were for callers who had gone. With at most 8 requests waiting and
cancellation honoured, the service refused the excess quickly and kept goodput at 378.2 to 381.9 requests a second, about
its capacity. This is the shape Amazon's load-shedding article asks for: goodput rises with offered load, then
plateaus, and stays flat beyond capacity instead of collapsing (documentation).

### The patterns, and where they belong (documentation and practice)

- **Timeouts and deadlines:** every remote call has a timeout; the user-facing deadline is passed down so each hop
  knows how much time is left (some gRPC implementations do it automatically, documentation). Servers check the deadline before starting
  expensive work.
- **Retries:** only for transient and idempotent failures (or with idempotency keys), at one layer of the stack
  (Amazon retries at a single point, documentation: three layers of three retries each can multiply load 64 times,
  computed as 4 x 4 x 4), with backoff and jitter, within a budget, never for overload signals such as 429 or 503
  with Retry-After unless the server says when.
- **Circuit breakers:** Michael Nygard's pattern (in "Release It!", as Martin Fowler describes it): fail fast when a
  dependency is mostly failing, probe later. Envoy's "circuit breakers" are different: limits on connections,
  pending requests, active requests and active retries per upstream cluster, enabled by default with modest values
  (documentation); both are useful.
- **Load shedding:** the server decides what it can finish in time: bounded queues, dropping requests whose deadline
  has passed, cheap rejection, priority classes so health checks and critical traffic are kept (Amazon's article
  covers these, documentation). The Google SRE book's chapters on overload and cascading failures recommend the same:
  serve degraded responses and reject early rather than let queues grow (documentation).
- **Bulkheads:** separate pools, threads or connection limits per dependency or per client class, so one slow
  dependency or noisy client cannot use up the service's capacity for everything else.
- **Backpressure:** let a producer slow down when the consumer is full (bounded queues, flow control, 429 with
  Retry-After) instead of buffering without limit.
- **Idempotency:** retries are only safe if repeating the request does no harm; idempotency keys make writes safe to
  retry.

## Hands-on

```bash
bash labs/15-load-and-chaos/run-g14.sh                   # about 10 minutes; needs Docker and Python
LOADF=0.6 STALL_MS=5000 MAXQ=4 bash labs/15-load-and-chaos/run-g14.sh   # other load, trigger and queue limit
```

What the lab used:

```text
gateway   DEADLINE_MS, TIMEOUT_MS, RETRIES, BACKOFF=exp, BASE_MS, JITTER=full, BUDGET, BREAKER=on;
          GET /api, /series (per-second user requests, successes, attempts, retries, breaker rejections,
          budget denials), /stats, /reset
service   MAXQ (bounded queue, 503 beyond it), HONOR_CANCEL=1 (stop waiting when the caller disconnects);
          /stats: waiting, shed, cancelled, completed, wasted; /stall?ms=
k6 2.4.0  constant-arrival-rate (open model) against the gateway
```

Break-it exercises (predict first):

1. Run with `LOADF=0.4`. Does three immediate retries still cause a lasting failure after the stall? Why not?
2. Give the backoff policy `BASE_MS=500` (edit the scenario). Does it recover now, and what happens to latency?
3. Set `BUDGET=0.5` for the budget scenario. Where between "no retries" and "immediate retries" does it land?
4. Run the shedding scenario with `HONOR_CANCEL=0` (edit `se=`). How much wasted work comes back?
5. Run section 3 with `MAXQ=200`. Is a queue of 200 still load shedding at a 1 s deadline?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Outage outlives its trigger | Metastable failure: retries or timeouts keep the service overloaded | Attempts per request well above 1; server busy, goodput near 0; wasted work | Shed load (drop retries, budgets, breakers, server-side shedding) until it recovers |
| Load on a dependency multiplies during its incident | Retries at several layers | Attempts per user request; retries metrics per hop | Retry at one layer; budgets; respect Retry-After |
| Many requests fail although the dependency is healthy | Timeout inside the dependency's normal latency | Timeout rate at normal load; latency histogram | Timeout above the dependency's p99 or p99.9, within the deadline |
| Server busy, users still failing | Work done for callers who gave up (no deadline propagation, unbounded queues) | Completed requests whose client had disconnected | Propagate deadlines, honour cancellation, bound queues |
| Breaker flaps open and closed | Thresholds too tight, too few probes, shared breaker for different endpoints | Breaker state changes | Tune window and thresholds; breaker per dependency and endpoint |
| One slow dependency stalls everything | No bulkheads: shared thread or connection pool | Pool exhausted by calls to one dependency | Separate pools and limits per dependency |
| Duplicate side effects after retries | Non-idempotent retried writes | Duplicate records | Idempotency keys; retry only idempotent calls |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| More retries | Masks transient errors | Amplification under widespread failure; latency |
| Retry budget | Retries for occasional failures, bounded amplification | Some requests fail that a retry would have saved |
| Backoff and jitter | Avoids synchronised retries; smoother load | Longer latency; does not cap volume by itself |
| Circuit breaker | Fast failure, recovery time for the dependency | Rejects requests that might have succeeded; tuning |
| Server-side load shedding | Keeps goodput at capacity under overload | Some users see errors early; must be cheap |
| Short timeouts | Fail fast, free resources | Failures and retries at normal load if inside the tail |
| Long timeouts | Fewer spurious failures | Resources held by stuck calls; deadlines blown |
| Hedged requests | Cut tail latency | Extra load; needs a budget too |

## Production concerns

- **Measure amplification.** Attempts per user request, per hop, as a metric with an alert; it is the earliest sign
  of a retry storm.
- **One retry layer.** Decide where retries happen (usually the client closest to the user or the service mesh,
  not every hop), and turn the others off.
- **Defaults in libraries and meshes.** Know what your HTTP clients, SDKs and service mesh do by default (retries,
  timeouts, breakers); the defaults are often several retries with no budget.
- **Overload tests.** Load test past capacity and inject stalls (G12, G13): goodput should plateau, and the system
  should recover by itself when the trigger ends.
- **Recovery playbook.** When a metastable failure is suspected, reduce load first: disable retries, shed at the edge,
  scale up, block a noisy client; then restore gradually.
- **Cancellation and deadlines.** Propagate them through every hop, and check them before expensive work and when
  taking requests off queues.
- **Priorities.** Shed low-priority work first; keep health checks and control traffic out of the user queue.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Retries make a service more reliable." | For occasional failures; under widespread failure they multiply load (4 attempts per request in the lab) and can keep the service down. |
| "Exponential backoff with jitter prevents retry storms." | It spreads retries in time; in the lab it changed nothing, because each request still made four attempts. |
| "When the trigger is fixed, the outage ends." | Not in a metastable failure: the lab's service stayed at zero goodput 40 s after the stall ended. |
| "A short timeout protects us." | Inside the dependency's normal latency it causes failures and, with retries, extra load. |
| "Queues absorb overload." | Unbounded queues turn overload into latency for everyone; at 150% the lab's goodput fell to zero. |
| "Envoy circuit breakers open on errors." | Envoy's are concurrency and retry limits; error-based ejection is outlier detection. |

## Interview section

### Say it out loud (about 60 seconds)

> Every remote call gets a timeout set from the dependency's latency distribution, above its normal tail and inside
> the caller's deadline, and the deadline is passed downstream. Retries help with occasional failures but multiply
> load under widespread failure. In a lab, a three-second stall at 70% load turned three immediate retries into four
> attempts per request, the service stayed overloaded, and goodput was still zero forty seconds after the stall
> ended, with the service busy on requests nobody was waiting for: a metastable failure. Backoff with jitter didn't
> change that, because it spreads retries rather than reducing them. What recovered was a retry budget of 10%, a
> circuit breaker, and server-side load shedding with a bounded queue and cancellation. And under plain overload at
> 150% of capacity, an unbounded queue gave zero goodput while shedding kept it at capacity. So: one retry layer, with
> budgets, breakers, bounded queues, deadlines and idempotency.

### Fundamental

**Q1. How do you choose a timeout for a call to another service?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Timeouts from data, and their interaction with retries.

**Strong answer.** From the dependency's latency distribution under normal load: above its normal tail, say its p99
or p99.9 plus a margin, so healthy calls do not time out; and inside the caller's own deadline, leaving room for a
retry if there is one. In a lab, a timeout near the dependency's p99 retried about 1% of requests; one inside its
normal latency (15 ms against a 10 ms mean) made 1.48 to 1.84 attempts per request and only 20 to 66% of requests
succeeded, because the extra attempts pushed the dependency towards its capacity. I also propagate the remaining
deadline, so downstream services stop working on requests nobody waits for, and revisit timeouts when latency
changes.

**Follow-ups.** *Same timeout for every call?* No: per dependency and operation. *Why not very long?* Stuck calls hold
threads and connections, and the user's deadline passes anyway.

</details>

**Q2. What is exponential backoff with jitter, and why is it not enough on its own?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing what each control does.

**Strong answer.** Backoff makes each retry wait longer than the last, and jitter randomises the wait, so clients do
not retry in lockstep and hammer the dependency at the same moments. It spreads load in time; it does not reduce how
many attempts there are. In a lab where a stall triggered a retry storm, three retries with exponential backoff and
full jitter still produced four attempts per request and the service stayed down, exactly like immediate retries. To
cap the amount you need a retry budget, a circuit breaker, or both, and the server needs to shed load.

**Follow-ups.** *Full versus equal versus decorrelated jitter?* AWS's comparison found plain exponential backoff the
clear loser, equal jitter slower and slightly more work than full jitter, and full jitter less work than decorrelated
jitter but slightly more time. *When are retries pointless?* For overload or non-transient errors.

</details>

### Senior

**Q3. How do retries cause outages, and how do you prevent it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Amplification and metastability.

**Strong answer.** When a dependency slows or fails broadly, every caller retries, so the dependency gets several
times its normal load exactly when it is weakest; across layers the multiplication compounds (three layers of three
retries is up to 64 times, computed). If the extra load keeps it overloaded, the retries keep failing and the
overload sustains itself after the original cause is gone. In a lab, a 3-second stall at 70% load left a service
with three immediate retries at zero goodput for the rest of the test, busy on wasted work. Prevention: retry at one
layer, only idempotent and transient failures, with backoff and jitter, within a retry budget (10% recovered in the
lab), behind a circuit breaker; servers shed load with bounded queues and honour deadlines and cancellation; and
amplification is a monitored metric.

**Follow-ups.** *How do you get out once it happens?* Reduce load below capacity: turn off retries, shed at the edge,
scale up, then restore. *Why does the service not recover on its own?* Its queue is full of requests that will time
out; serving them produces nothing.

</details>

**Q4. Circuit breakers, bulkheads and load shedding: what does each do, and where does it live?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Distinguishing client-side and server-side protection.

**Strong answer.** A circuit breaker lives in the caller: when most calls to a dependency fail, it stops calling for
a while and probes later, giving the dependency room to recover and failing fast for the caller; in a lab a breaker
in front of aggressive retries recovered within seconds of a stall. Envoy uses the name for concurrency limits per
upstream (connections, pending requests, requests, retries), which bound the damage rather than react to errors. A
bulkhead partitions resources (threads, connections, quotas) per dependency or client class so one cannot exhaust
the rest. Load shedding lives in the server: it refuses what it cannot finish in time, cheaply and early, keeping
goodput at capacity; in the lab, at 150% of capacity, shedding kept goodput at about capacity while an unbounded
queue fell to zero.

**Follow-ups.** *Which first?* Server-side shedding protects against every client; client controls protect the
client and help the server. *How do you shed fairly?* Per-client quotas and priority classes.

</details>

### Staff

**Q5. What is a metastable failure, and how would you design a system to resist one?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Systems thinking about feedback loops.

**Strong answer.** Bronson and colleagues describe a system that runs fine in a vulnerable state, usually at high
utilisation, until a trigger (a stall, a deploy, a cache flush, a failover) pushes it into a bad state that a
sustaining effect keeps alive: retries, timeouts that cause more work, cache misses that overload the database, or
lost efficiency. The trigger can be small and gone; the loop remains. In a lab, three seconds of stall at 70% load
gave a permanent failure with immediate retries and a quick recovery without them. Design: know the sustaining loops
(work amplification per request, cache dependence, retry policies), bound them (retry budgets, breakers, bounded
queues, deadlines, cancellation, priority shedding), keep headroom where a loop exists, test triggers on purpose
(stalls, cold caches, failovers) and check that the system recovers by itself, and have a load-reduction playbook.

**Follow-ups.** *How do you detect it?* Goodput falls while utilisation stays high, and attempts per request or
cache miss rates rise. *Why do teams run in the vulnerable state?* It is more efficient; the cost is the tail risk.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Timeout | above the dependency's normal tail (p99/p99.9 + margin), inside the deadline; propagate deadlines |
| Retries | transient and idempotent only; one layer; backoff + jitter; within a budget |
| Retry storm (measured) | 3 s stall at 70% load + 3 immediate retries: 4 attempts per request, goodput 0 forty seconds later |
| Backoff + jitter (measured) | same as immediate: spreads retries, does not reduce them |
| Retry budget (measured) | 10%: attempts about 1 per request, recovered |
| Circuit breaker (measured) | opened, let the queue drain, recovered within seconds |
| Load shedding (measured) | bounded queue + cancellation: recovered; at 150% load goodput 378.2 to 381.9 against 0.0 unbounded |
| Metastable | vulnerable state + trigger + sustaining loop; fix by shedding load until it recovers |

## Self-check

1. A dependency's p50 is 20 ms and its p99 120 ms; your deadline is 500 ms. Pick an attempt timeout and a retry
   policy.
2. Three services in a chain each retry failed calls three times. How many attempts can one user request cause at the
   last service?
3. Why did exponential backoff with full jitter not help in the lab's retry storm?
4. A service recovers from a 3 s stall at 50% load but not at 80%, with the same retry policy. Why?
5. Why does an unbounded queue give zero goodput under sustained overload, even though the server is fully busy?

<details markdown="1"><summary>Answers</summary>

1. About 150 to 250 ms (above the p99 with margin), at most one retry so that two attempts fit within 500 ms, with
   jitter and a retry budget.
2. 4 x 4 x 4 = 64 at the third service (each layer makes up to 4 attempts) (computed).
3. Each request still made four attempts; backoff and jitter only changed when they arrived. The load stayed above
   capacity.
4. At 50% the spare capacity drains the queue even with the extra attempts; at 80% the amplified load exceeds
   capacity, so the queue never drains and the timeouts and retries keep it full.
5. Every request waits behind the backlog longer than its deadline; the server completes requests whose callers have
   already given up.

</details>

## Sources

- N. Bronson, A. Aghayev, A. Charapko, T. Zhu, "Metastable Failures in Distributed Systems", HotOS 2021.
  <https://sigops.org/s/conferences/hotos/2021/papers/hotos21-s11-bronson.pdf>
- Amazon Builders' Library: "Timeouts, retries, and backoff with jitter" and "Using load shedding to avoid overload".
  <https://aws.amazon.com/builders-library/timeouts-retries-and-backoff-with-jitter/>,
  <https://aws.amazon.com/builders-library/using-load-shedding-to-avoid-overload/>
- Marc Brooker, "Exponential Backoff And Jitter", AWS Architecture Blog. <https://aws.amazon.com/blogs/architecture/exponential-backoff-and-jitter/>
- gRPC proposal A6, client retries (retry throttling with maxTokens and tokenRatio).
  <https://github.com/grpc/proposal/blob/master/A6-client-retries.md>
- Finagle client documentation (RetryBudget). <https://twitter.github.io/finagle/guide/Clients.html>
- Envoy documentation: circuit breaking. <https://www.envoyproxy.io/docs/envoy/latest/intro/arch_overview/upstream/circuit_breaking>
- Martin Fowler, "CircuitBreaker" (on Michael Nygard's pattern from "Release It!"). <https://martinfowler.com/bliki/CircuitBreaker.html>
- Google SRE book: "Handling Overload" and "Addressing Cascading Failures". <https://sre.google/sre-book/handling-overload/>,
  <https://sre.google/sre-book/addressing-cascading-failures/>
- Lab: `labs/15-load-and-chaos/run-g14.sh`, `gw/main.go`, `svc/main.go`, `analyze.py`, runs 1 and 2.
