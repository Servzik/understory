# Reliability patterns

Questions on timeouts, retries, backoff, retry budgets, circuit breakers, bulkheads, load shedding, idempotency and
metastable failures. Each entry has a spoken answer, a follow-up chain and the weak answer to avoid. Entries are
added with chapters G13 to G15.

---

### RP-01 A dependency had a 30-second blip, and we were down for an hour. What probably happened?

`SRE, Platform · senior · resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Recognising a metastable failure and its sustaining loop.

**Strong spoken answer.** The blip was the trigger; something kept the failure going after it ended. Usually that
is work amplification: during the blip requests timed out and every caller retried, so the dependency got several
times its normal load; it could not catch up, so its queue stayed full of requests that would time out, which were
retried again. In a lab, a 3-second stall at 70% load left a service with three immediate retries at zero goodput for
the rest of the test, busy on requests whose callers had already given up, while the same service without retries
recovered within seconds. Such a loop needs retries worth more than the spare capacity (with three retries, any
load above about a quarter of capacity), an unbounded queue and no cancellation. Other loops have the same shape: a cache emptied by the blip sends every read to the
database, or a failover makes clients reconnect at once. To get out, reduce load below capacity: turn off retries,
shed at the edge, scale up, then restore gradually. To prevent it, bound the loops: retry budgets, circuit breakers,
bounded queues, deadlines and cancellation.

**Follow-up chain.**

1. *How would you have seen it?* Attempts per user request well above one, the dependency at full utilisation with
   goodput near zero, and errors that did not fall when the trigger ended.
2. *Why did nobody see it coming?* The system ran fine in a vulnerable state for a long time; the risk appears only
   with a trigger.

**Weak answer and red flags.** "The dependency must have been down for an hour." "Add more retries."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#a-metastable-failure-measured).

</details>

### RP-02 What is a retry budget, and why is it better than a fixed retry count?

`SRE, Platform, DevOps · senior · retries`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Bounding amplification by design.

**Strong spoken answer.** A retry count limits retries per request, so in a widespread failure every request uses all
of them and load multiplies by count plus one. A budget limits retries as a share of traffic: each request earns a
fraction of a retry, say 0.1, and each retry spends one, so retries stay near 10% of requests whatever happens.
Occasional failures still get retried, but a widespread failure cannot multiply load. In a lab, the same policy of
three retries made four attempts per request without a budget and stayed down after a stall; with a 10% budget it
stayed near one attempt per request and recovered. Finagle's default budget allows about 20% of requests plus 10
retries a second; gRPC throttles retries when its ratio of failures to successes passes a threshold; Envoy
recommends retry budgets over static limits; the Google SRE book combines three attempts per request with a 10%
per-client retry ratio; and the AWS SDK has limited retries with a local token bucket since 2016.

**Follow-up chain.**

1. *Budget per what?* Per client and per destination, so one bad dependency does not use up retries for others.
2. *What about hedged requests?* They are retries made in advance and need a budget too.

**Weak answer and red flags.** "We retry three times with exponential backoff, so we're safe."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#a-metastable-failure-measured).

</details>

### RP-03 How do you make retries safe for operations that change data?

`Backend, SRE, Platform · fundamental · idempotency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Idempotency, and why a timeout does not mean "it did not happen".

**Strong spoken answer.** A timeout tells the caller nothing about whether the operation ran: the server may have
completed it after the caller gave up (in a lab, a service kept completing work for callers who had already left,
thousands of requests during an overload). So a retried write can happen twice. The fix is idempotency: the client
sends an idempotency key with the request, the server records the key with the result and returns the stored result
for repeats; or the operation is naturally idempotent (set a value rather than add to it, a conditional write with a
version). Retries are then safe; without that, retry only reads and operations known to be idempotent, and surface
the uncertainty to the user rather than guessing.

**Follow-up chain.**

1. *How long do you keep keys?* At least as long as clients may retry, plus margin; 24 hours is common (practice).
2. *Two requests with the same key at once?* Serialise them on the key; the second waits for or returns the first's
   result.

**Weak answer and red flags.** "We retry only if there was no response." "Timeouts mean the write failed."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#the-patterns-and-where-they-belong-documentation-and-practice).

</details>

### RP-04 Design overload protection for an API that sometimes receives three times its capacity.

`SRE, Platform · staff · overload`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Layered protection that keeps goodput at capacity.

**Strong spoken answer.** Goal: under any offered load, serve about capacity's worth of requests successfully and
refuse the rest quickly. At the edge: per-client rate limits and quotas, so one client cannot take everything, and
priority classes. In each service: bounded queues sized from the deadline (no request waits longer than it can
afford), shedding with a cheap 503 or 429 with Retry-After when the queue is full, dropping requests whose deadline
has passed, honouring cancellation, and keeping health checks off the user queue. In callers: deadlines propagated,
one retry layer with a budget, circuit breakers or the SRE book's client-side adaptive throttling, and
respect for Retry-After. Capacity side: autoscaling on a
saturation signal, with headroom for its reaction time. In a lab at 150% of capacity, an unbounded queue gave zero
goodput while a bounded queue with cancellation kept goodput at about capacity. I would load test far past capacity
and check that goodput plateaus.

**Follow-up chain.**

1. *What if shedding itself becomes expensive?* Shed earlier and cheaper (at the load balancer or the edge), before
   parsing or authentication work.
2. *How do you choose what to shed?* By priority: background and retries first, then low-value traffic, never health
   checks.

**Weak answer and red flags.** "Autoscale." "Add a bigger queue."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#overload-goodput-with-and-without-shedding-measured).

</details>

### RP-05 Besides retries, what can a client do to protect itself and its dependencies?

`SRE, Platform, Backend · senior · resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Client-side controls beyond retry counts.

**Strong spoken answer.** Several things, each bounded. Deadlines on every call, propagated downstream. A retry budget
rather than a fixed count, and honouring Retry-After or "overloaded; don't retry" signals. Client-side adaptive
throttling, as in the Google SRE book: each client tracks the requests it attempted and those the backend accepted,
and starts rejecting locally once attempts exceed about twice the accepts, so the backend never sees the excess. A
circuit breaker per dependency, accepting that it adds modal behaviour Amazon warns is hard to test. Adaptive
concurrency limits that shrink when latency rises. Hedged requests to cut tail latency, sent after the usual latency
and throttled like retries (gRPC applies the same tokens). And bulkheads: separate pools per dependency, so one slow
dependency cannot take all of the client's threads or connections. In a lab, a breaker in front of aggressive retries
recovered within seconds of a stall that left the same retries without a breaker at zero goodput.

**Follow-up chain.**

1. *Throttling versus breaker?* Throttling rejects a growing share smoothly; a breaker switches between all and
   nothing.
2. *Where should this live?* In a shared client library or the service mesh, so every service gets it.

**Weak answer and red flags.** "Retry with exponential backoff." Nothing about the server's view.

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#the-patterns-and-where-they-belong-documentation-and-practice).

</details>

### RP-06 A cache cluster restarted and the database fell over. What happened, and how do you design against it?

`SRE, Platform, Backend · senior · resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cache stampedes, thundering herds and dependence on a capacity cache.

**Strong spoken answer.** The cache was carrying load the database could not: with the cache empty, every read went
to the database at once, it slowed, requests timed out and were retried, and the cache could not refill because the
reads that would fill it were failing. That is a thundering herd, and a metastable failure if it sustains itself;
Bronson and colleagues use exactly this example, where the hidden capacity is what the database can serve on its own.
Defences: know whether the cache is a latency cache or a capacity cache (the SRE book's distinction) and plan
capacity for an empty one; request coalescing so only one request per key goes to the database; jittered expiry so
keys do not expire together; warming before taking traffic; staggered restarts; load shedding at the database and
retry budgets in the callers; and graceful degradation (serve stale data or a reduced page) while it recovers.

**Follow-up chain.**

1. *How do you test it?* Restart a cache node in staging under production-like load and watch database load and
   recovery.
2. *What if the database must serve the full load?* Then the cache is a latency cache and can be lost; otherwise it is
   critical infrastructure and needs redundancy.

**Weak answer and red flags.** "Make the database bigger." "Restart it again."

**Chapter:** [G14](../07-observability-sre/14-reliability-patterns.md#a-metastable-failure-measured).

</details>
