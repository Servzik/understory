# A18 Numbers: capacity maths, latency, queueing and percentiles

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** none beyond arithmetic. [A11](11-tcp.md) has the bandwidth-delay product; this
chapter is about load, latency and the maths interviewers expect you to do aloud.

**Progress**

- [ ] I can estimate capacity from a request rate and a latency without a calculator
- [ ] I can explain why latency explodes near full utilisation, and what headroom to keep
- [ ] I know why percentiles cannot be averaged and how fan-out multiplies tail latency
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Most capacity incidents are arithmetic done late: a service run at 90% utilisation "because the CPU
graph looked fine", a dashboard that averages p99s across hosts and hides the slow one, a load test
whose tool quietly stopped sending during the stall it should have measured, a request that fans out
to a hundred backends and inherits the worst of them. Senior interviews test this directly ("how many
servers do you need?", "why is p99 so much worse than p50?"), and the answers are a handful of rules
that are easy to state and easy to misapply.

## Mental model

A service is a queue in front of workers. Requests arrive at some rate, each needs some amount of work,
and when they arrive faster than workers finish, they wait. Three facts do most of the work:

- **Little's law**: the number of requests inside a system equals the arrival rate times the time each
  spends inside. It holds for any system in a steady state, whatever the patterns.
- **Waiting grows without limit as utilisation approaches 100%**, and steeply well before it.
- **Latency is a distribution**, and the interesting part (the tail) behaves differently from the
  average: it does not average, and it compounds when requests depend on many servers.

The lab is a Python script: sections 1 to 6 are **simulations** with fixed random seeds (fast and
repeatable; their output is labelled "simulated" below), and section 7 checks the shape against a real
single-worker HTTP server under real load.

## How it actually works

### Utilisation and latency

One server, requests arriving at random (Poisson) and needing on average 10 ms each (exponentially
distributed), at increasing load (simulated, 200,000 requests per row):

```text
   load  mean ms  theory  p50 ms  p99 ms
   0.50     20.1    20.0    13.9    92.9
   0.70     32.8    33.3    22.8   149.5
   0.80     51.2    50.0    35.1   245.7
   0.90    106.0   100.0    71.9   498.0
   0.95    195.7   200.0   138.9   947.4
```

For this simplest queue (M/M/1 in queueing notation), mean time in the system is
`service time / (1 − utilisation)`: twice the service time at 50% load, ten times at 90%, twenty times at
95%. The simulation matched the formula, and the p99 grew from 150 ms to 947 ms between 70% and 95%. The
curve is gentle up to about 70% and then turns nearly vertical, which is why:

- **Run request-serving systems at 50 to 70% of their capacity at peak**, not 90%. The rest is headroom
  for bursts, failures of a neighbour, and the tail.
- **Small changes near the top are large**: going from 80% to 90% load doubles mean latency.
- **"CPU at 60%" can still mean queueing**, if the bottleneck is something else (a lock, a connection
  pool, one hot thread, the disk), or if the 60% is an average over bursts that reach 100%.

In this M/M/1 queue every percentile scales by the same factor: time in the system is exponentially
distributed, so p99 is always about 4.6 times the mean (here 150 against 33 ms, 498 against 106 ms).
The tail grows *proportionally* faster than the mean where waiting is rare at low load, as with constant
service times (section 7) or pooled servers.

The exact numbers depend on how variable arrivals and work are. **Kingman's approximation** for one
server puts it in one line: waiting ≈ service time × ρ/(1 − ρ) × (ca² + cs²)/2, where ca and cs are the
coefficients of variation of the gaps between arrivals and of service times (1 for random, 0 for
perfectly regular). Constant service (cs = 0) halves the waiting of the random case; very uneven
requests or bursty arrivals multiply it. The 1/(1 − ρ) shape is the same in every case.

### More servers in one pool queue less

```text
  1 server : mean   98.6 ms  p99  485.8 ms
  8 servers: mean   18.5 ms  p99   72.5 ms
```

Both at 90% utilisation, simulated. With eight servers sharing one queue, a request still has to wait
fairly often (when all eight are busy: about 70% of the time at this load, against 90% for one server),
but when it waits, it waits only for the *first* of eight servers to free up, about an eighth as long.
Mean queueing fell from about 90 ms to about 9 ms. That is why large pools can safely run hotter than small
ones, why splitting one pool into many small dedicated ones (per tenant, per shard) costs latency at the
same total utilisation, and why a balancer that spreads well (least outstanding requests,
[A15](15-load-balancing.md)) behaves more like one shared queue than random assignment does.

### Little's law

```text
  arrival rate 80/s, mean time in system 50.8 ms -> lambda x W = 4.06
  time-averaged number of requests in the system, counted directly: 4.07
```

`L = λ × W`: requests in flight = rate × latency. It needs no assumption about distributions, which
makes it the most useful formula in capacity planning:

- **Threads, connections, pool sizes.** 2,000 requests per second at 50 ms each means 100 in flight on
  average; a pool of 100 has no room for a slow spell, so size for peak rate times *high-percentile*
  latency, plus margin.
- **Latency doubles, concurrency doubles.** If a dependency slows from 50 to 500 ms, the same traffic
  needs ten times the connections and threads. That is how a slow database exhausts the web tier's
  thread pools: the incident looks like "out of threads" but the cause is latency.
- **Queues**: a queue holding 1,000 messages drained at 100 per second means 10 s of waiting.

### When arrivals exceed capacity: overload

Above 100% utilisation the queue grows without limit, and the failure is worse than "slow". Once
requests wait longer than the client's timeout, the server spends all its capacity on work nobody is
waiting for: throughput stays high while *useful* throughput (goodput) falls to zero. Clients then retry,
adding load exactly when there is none to spare, and a system can stay stuck in this state after the
original trigger is gone (a metastable failure). The defences are part of capacity planning:

- **Bounded queues** and **load shedding**: reject early (HTTP 503 or 429) when the queue is long or the
  request has waited longer than its deadline, instead of queueing work that will time out.
- **Admission control and prioritisation**: drop low-priority work first.
- **Retry budgets** with exponential back-off and jitter ([A15](15-load-balancing.md)).
- **Deadlines propagated** to backends, so they abandon work for requests already given up on.

Scaling out does not help linearly either: contention and coordination make throughput flatten and
even fall as nodes are added (Amdahl's law, and Gunther's Universal Scalability Law).

### Percentiles do not average

Ten hosts, one of them five times slower (simulated):

```text
  per-host p99 (ms): 233 46 45 46 47 46 45 45 45 47
  average of the per-host p99s: 65 ms   p99 of all requests together: 116 ms
  share of all requests slower than 100 ms: 1.39%
```

The average of the hosts' p99s (65 ms) is not the p99 of the service (116 ms), and neither tells you
which host is the problem. Percentiles must be computed from the combined data: merge **histograms**, never average precomputed
percentiles. In Prometheus that is
`histogram_quantile(0.99, sum by (le) (rate(http_request_duration_seconds_bucket[5m])))`; native
histograms (exponential buckets, no bucket layout to choose) aggregate the same way. A Prometheus
*summary* computes quantiles in each process; its `_sum` and `_count` aggregate (giving the mean), but
its quantiles cannot. Outside Prometheus, HdrHistogram, t-digest and DDSketch are mergeable: DDSketch
with a guaranteed relative error, t-digest approximate but accurate in the tails. (Averaging can err
either way: here it understated; a quiet host with a huge p99 makes it overstate.)

Related habits: look at the distribution, not one number; say which percentile and over what window;
and remember fan-out from the user's side: if a page makes 50 requests, about two-thirds of page views
(1 − 0.98⁵⁰) include at least one response slower than your p98.

### Tail latency at scale: fan-out

A request that waits for N backends is as slow as the slowest one (simulated, each backend slow 1% of
the time):

```text
  N=  1: requests that hit at least one slow backend:   0.9%   (1 - 0.99^N =   1.0%)
  N= 10: requests that hit at least one slow backend:   9.8%   (1 - 0.99^N =   9.6%)
  N= 50: requests that hit at least one slow backend:  39.5%   (1 - 0.99^N =  39.5%)
  N=100: requests that hit at least one slow backend:  62.9%   (1 - 0.99^N =  63.4%)
```

With 100 backends, each backend's p99 becomes the *typical* experience: 63% of user requests hit at
least one slow response. This is the central point of Dean and Barroso's "The Tail at Scale". Defences:
reduce fan-out; set tight per-backend timeouts; **hedged requests** (send a second copy to another
replica if the first has not answered by, say, the p95, and use whichever answers first; costs a few
percent extra load, and only for idempotent requests such as reads); return partial results; and fix the causes of variance (garbage collection pauses,
noisy neighbours, background jobs, uneven partitions).

### Coordinated omission: load tests that hide stalls

The server answers in 2 ms but stalls completely for one second in the middle of a 10-second test.
Two ways to generate load (simulated):

```text
  closed loop (waits for each answer)    requests  902  p50    2.0 ms  p99     2.0 ms  max   992.0 ms
  open loop (fixed schedule)             requests 1000  p50    2.0 ms  p99   930.0 ms  max  1002.0 ms
```

The closed-loop tool sends the next request only after the previous answer, so during the stall it
sent nothing: one request recorded one slow response and the p99 stayed at 2 ms. Real users do not wait
for each other; 100 of them would have arrived during that second. The open-loop schedule, measured
from when each request *should* have been sent, shows the real p99 of 930 ms. Gil Tene named this
**coordinated omission**. Use load generators with an open model, a fixed arrival rate independent of
responses (k6's arrival-rate executors, Vegeta, Gatling's open injection profiles): they avoid it only
while they have enough workers to keep sending, so watch for dropped iterations (k6 reports
`dropped_iterations`). wrk2 also corrects its measured latency to the intended send time. Be suspicious
of any test whose throughput dropped while latency stayed flat.

### Reality check on a real server

A real single-worker HTTP server in its own process, 5 ms of CPU work per request, real Poisson
arrivals over HTTP, compared with a simulation fed exactly the same arrival times (real output):

```text
  server-side busy time per request (measured in the server): 5.11 ms
  target 50% (  98/s), measured busy 49%: real p50   6.6 ms p99   24.0 ms  | simulated, same arrivals: p50   5.1 p99   22.4
      simulated p99 for 10 other random arrival sequences of 2,000 requests: 20 to 29 ms
  target 90% ( 176/s), measured busy 87%: real p50  17.6 ms p99   48.9 ms  | simulated, same arrivals: p50  16.3 p99   47.5
      simulated p99 for 10 other random arrival sequences of 2,000 requests: 73 to 161 ms
```

Two lessons. First, the model works: fed the same arrivals, a one-line queue simulation predicted the
real server's p99 within 1.5 ms at both loads (the real p50 is about 1.5 ms higher because the model
leaves out connection setup and HTTP parsing). Going from half to about 90% busy multiplied p50 by 2.7
and p99 by 2.0. Second, **a p99 from a short test is noisy near saturation**: other random sequences of
the same 2,000 requests at the same load give a p99 anywhere from 73 to 161 ms. This test happened to
draw a calm sequence. Run load tests long enough, repeat them, and compare distributions rather than
single numbers. (The "measured busy" figure is approximate: it counts only time inside the request
handler, and its window includes the start and drain of the test.)

### Availability arithmetic

| Target | Downtime per 30 days | Per year |
|---|---|---|
| 99% | 7.2 hours | 3.65 days |
| 99.9% | 43.2 minutes | 8.8 hours |
| 99.95% | 21.6 minutes | 4.4 hours |
| 99.99% | 4.3 minutes | 53 minutes |

- **Dependencies in series multiply**: a request needing three services at 99.9% each succeeds about
  0.999³ ≈ 99.7% of the time if their failures are independent (between 99.7% if outages never overlap
  and 99.9% if they always coincide). You cannot build 99.99% on top of a 99.9% dependency without redundancy or caching.
- **Redundancy in parallel**: two independent replicas at 99% give 1 − 0.01² = 99.99%, *if* failures are
  independent; shared dependencies (the same zone, the same deployment, the same config push) break that
  assumption, which is why correlated failures dominate real outages.
- **Error budget**: 99.9% over 30 days with 10 million requests allows 10,000 failed requests; spending
  it faster than planned (the burn rate) is what alerts should page on.

### Numbers to carry in your head

Rough orders of magnitude (illustrative; real values vary by hardware and generation):

| Operation | Order of magnitude |
|---|---|
| L1 cache / main memory reference | about 1 ns / about 100 ns |
| Read 1 MB sequentially from memory | tens of µs |
| NVMe SSD random read | tens to about 100 µs |
| Read 1 MB sequentially from SSD | about 0.1 to 1 ms |
| Round trip within a data centre / availability zone | 0.1 to 0.5 ms |
| Round trip between zones in one region | about 1 to 2 ms |
| Round trip across a continent / an ocean | 30 to 80 ms / 70 to 150 ms |
| TCP + TLS 1.3 handshake | 2 round trips ([A14](14-http.md)) |
| 1 Gbit/s / 10 Gbit/s / 100 Gbit/s | about 125 MB/s / 1.25 GB/s / 12.5 GB/s |

And the conversions interviewers use: one day is 86,400 s, so 1 million requests per day is about 12
per second on average, and peaks are typically several times the average. 1 KB × 1 billion = 1 TB.

### Back-of-the-envelope capacity planning, worked

"10 million daily users, 20 requests each, 50 ms of CPU per request; how many 8-core servers?"

1. Average rate: 10M × 20 / 86,400 ≈ 2,300 requests per second. Peak, say 3× average: about 7,000/s.
2. CPU needed at peak: 7,000 × 0.05 s = 350 CPU-seconds per second, so 350 cores fully busy.
3. Target 60% utilisation: 350 / 0.6 ≈ 580 cores, about 73 servers of 8 cores.
4. Survive a zone failure (three zones): the remaining two must carry peak, so ×1.5: about 110 servers.
5. Check other limits with Little's law: 7,000/s × 0.1 s (a p99-ish latency, so a conservative
   figure) = 700 requests in flight, about 6 per server: fine for threads and connections.

Say the assumptions aloud; the interviewer cares about the method and the checks, not the third digit.

## Hands-on

```bash
bash labs/03-networking-fundamentals/run-a18.sh     # about 1 minute; reuses the A15 image
```

Formulas to keep:

```text
Little's law:        in flight = rate × latency               L = λW
Utilisation:         ρ = rate × service time / workers
M/M/1 mean latency:  S / (1 − ρ)                               (M/D/1 waiting is half of M/M/1's)
Kingman (G/G/1):     wait ≈ S × ρ/(1 − ρ) × (ca² + cs²)/2
Fan-out:             P(at least one slow) = 1 − (1 − p)^N
Series availability: A1 × A2 × …        Parallel (independent): 1 − (1 − A)^n
Error budget:        (1 − SLO) × requests (or × minutes)
```

Break-it exercises (predict first; details on the [lab page](../labs/networking-fundamentals.md)):

1. In section 1, replace exponential service times with a mix: 99% take 5 ms, 1% take 500 ms (same
   mean?). What happens to p99 at 70% load?
2. In section 5, add hedging: if a backend is slow, a second copy answers in 10 ms. What fraction of
   requests stays slow at N=100?
3. In section 6, make the closed-loop client use 10 concurrent connections. Does it hide the stall
   less?
4. In section 7, raise the load to 95% busy. How far do p50 and p99 move?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Latency jumps although the CPU graph looks fine | Another resource is saturated, or bursts reach 100% inside the averaging window | Queue lengths, pool waits, per-second CPU, run-queue length | Find the real bottleneck (USE method); add headroom |
| Thread or connection pools exhausted | Little's law: a dependency slowed, so more requests are in flight | In-flight count rose with latency, not rate | Timeouts, circuit breakers, bulkheads; size pools for peak × high-percentile latency |
| Dashboard p99 fine, users complain | Averaged percentiles or a summary per instance | One host's histogram far worse | Aggregate histograms; per-host views |
| Load test passed, production fell over | Closed-loop tool hid stalls (coordinated omission), or unrealistic traffic | Throughput dropped during the test while latency stayed flat | Open-loop, arrival-rate tools that keep up; production-shaped traffic |
| Overload does not recover after the spike | Queues longer than client timeouts plus retries (metastable failure) | High throughput, near-zero goodput, retry rate up | Shed load, bound queues, retry budgets |
| p99 of a page far worse than any backend's | Fan-out | Many backend calls per request | Fewer calls, hedging, timeouts, partial results |
| Latency fine until a small traffic increase, then terrible | Operating near the knee | Utilisation above about 80% at peak | Capacity to 50 to 70% at peak; autoscale on utilisation or queue length |
| Availability below every component's | Serial dependencies multiply; correlated failures | Error budget burn traced to dependencies | Redundancy across failure domains, caching, graceful degradation |

## Trade-offs and alternatives

- **Utilisation versus latency.** Higher utilisation saves money and costs tail latency. Default:
  50 to 70% at peak for latency-sensitive services, higher for batch work where queueing is fine.
- **Big shared pools versus isolation.** Pooling queues less; isolation (bulkheads, per-tenant pools)
  stops one tenant hurting others. Default: pool by default, isolate the noisy or critical.
- **Hedging versus load.** Hedged requests cut the tail for a few percent more load; they make overload
  worse, so stop hedging when the system is busy.
- **Precision versus cost of metrics.** Histograms with fixed buckets are cheap and aggregatable but
  coarse; sketches (DDSketch, t-digest) are precise and mergeable at more cost.

## Production concerns

- **Measure the right latency**: from the client's point of view, including queueing, with the
  start time taken when the request arrives, not when a worker picks it up.
- **SLOs on percentiles and error rates**, with burn-rate alerts on the error budget.
- **Capacity reviews**: peak-to-average ratios, growth, and the failure scenario (a zone, a region)
  the capacity must survive.
- **Load tests** with open-loop arrival rates, realistic payloads and fan-out, run against
  production-like data volumes.

## Common misconceptions

- **"We have capacity until 100% CPU."** Latency rises steeply long before.
- **"The average latency tells us how users feel."** Users feel the tail, often many times per page.
- **"p99 across hosts is the average of their p99s."** Percentiles do not average.
- **"Our load test showed p99 of 20 ms."** Only if the tool kept sending during the stalls.
- **"Three services at 99.9% give 99.9%."** Serial dependencies multiply: about 99.7% with
  independent failures.
- **"Two replicas square the reliability."** Only for independent failures.

## Interview section

### Say it out loud (about 60 seconds)

> A service is a queue: requests in flight equal arrival rate times latency, Little's law, which sizes
> pools and explains why a slow dependency exhausts threads. Latency grows like service time over one
> minus utilisation, gently to about 70% and steeply after: in a simulation, mean latency was twice the
> service time at 50% load and ten times at 90%, and on a real server p99 doubled from half to nearly
> 90% busy, matching a simulation of the same arrivals. So I plan for 50 to 70% at peak and more headroom for small pools. Latency is a
> distribution: percentiles do not average, so I aggregate histograms; and fan-out turns a 1% slow
> backend into 63% slow requests at a hundred calls, which hedging and timeouts address. Load tests must
> be open-loop or they hide stalls. For availability, series dependencies multiply and redundancy only
> helps when failures are independent.

### Fundamental

**Q1. A service handles 2,000 requests per second with 50 ms average latency. How many requests are in
flight, and how big should its database connection pool be?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** Little's law, applied with judgment.

**Strong answer.** On average 2,000 × 0.05 = 100 requests in flight. If every request holds a database
connection for the whole time, the pool needs about 100 on average; but I would size for peak rate and
a high-percentile latency (say 3,000/s at 100 ms is 300), and check the database can take that many
connections, or use a pooler. If only part of each request uses the database (say 10 ms), it is
2,000 × 0.01 = 20 connections on average. The trap is sizing for average latency: when the database
slows down, the same traffic needs proportionally more connections, so a timeout and a circuit breaker
matter as much as the pool size.

**Follow-ups.** *Why not make the pool huge?* The database's own capacity is the limit; more connections
add contention. *What is Little's law's assumption?* A steady state; it does not care about
distributions.

**Weak answer:** "Use the default pool size."

</details>

**Q2. Why can you not average p99 latencies across hosts?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** understanding percentiles as order statistics.

**Strong answer.** A percentile is a position in the sorted data, and positions do not add. The average of per-host p99s can be wrong in either direction: in a
simulation with one slow host out of ten, it was 65 ms while the true p99 of all requests was 116 ms;
a quiet host with a huge p99 would push the average the other way. The fix is to aggregate the distributions, not the percentiles: sum histogram
buckets across hosts and compute the percentile from that (`histogram_quantile(0.99, sum by (le) (rate(..._bucket[5m])))` in
Prometheus), or use mergeable sketches.

**Follow-ups.** *Prometheus summaries?* Their quantiles are computed per process and cannot be
aggregated (`_sum` and `_count` can, giving the mean). *What else
hides the tail?* Long averaging windows and sampling.

**Weak answer:** "Because the hosts have different traffic."

</details>

### Senior

**Q3. Your service is at 85% CPU at peak and p99 has tripled since last quarter, with traffic up only
20%. Explain.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the non-linear relationship between load and latency.

**Strong answer.** Queueing delay grows like 1 / (1 − utilisation). Going from about 70% to 85%
utilisation, a 20% traffic increase, roughly doubles waiting time in the simplest model; in a
simulation, p99 grew from 150 ms at 70% load to 250 ms at 80% and 500 ms at 90%. Tripling suggests more
than that: burstier traffic, more variable requests (Kingman's formula), or a different resource
saturating. Either way a modest traffic increase near the knee produces a large latency increase
without any code change. I would
confirm with queue-length and per-second CPU data, add capacity to bring peak utilisation to 60 to 70%,
and autoscale on utilisation or queue length before the knee, not after.

**Follow-ups.** *Could it be something else?* Yes: a different saturated resource, GC, or a slower
dependency; check before buying servers. *Does the tail grow faster than the mean?* In the simple M/M/1 model every
percentile scales together; with regular service or many servers, the tail grows proportionally faster
because waiting is rare at low load and common at high load.

**Weak answer:** "The code must have regressed."

</details>

**Q4. Your load test reports p99 of 20 ms, but production p99 is 800 ms at the same rate. What might the
test have got wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** coordinated omission and test realism.

**Strong answer.** The usual culprit is a closed-loop load generator: it waits for each response before
sending the next, so when the server stalls it stops sending, records one slow request and keeps the
percentile low. In a simulation with a one-second stall, the closed-loop tool reported p99 of 2 ms and
the open-loop schedule 930 ms. I would rerun with an open-model, fixed arrival-rate tool (k6
arrival-rate executors, Vegeta, Gatling open injection) with enough workers that it never falls behind
(k6 reports `dropped_iterations`), or wrk2, which also measures from the intended send time. Other gaps: unrealistic payloads and
cache hit rates, missing fan-out, smaller data volumes than production, and a test shorter than the
stalls (GC, compaction, cron jobs) that cause the tail.

**Follow-ups.** *A sign of the problem in test output?* Throughput falling while latency stays flat.
*How long should a test run?* Long enough to include the periodic events.

**Weak answer:** "Production has more traffic."

</details>

### Staff

**Q5. A page calls 60 backend services. Each has a p99 of 100 ms and a p50 of 10 ms. What does the user
see, and what would you change?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** tail at scale, and architecture-level responses.

**Strong answer.** If the calls are in parallel and the page waits for all of them, the chance that at
least one is above its p99 is 1 − 0.99^60, about 45%; a simulation gives 63% at 100 backends. So nearly
half the page loads see at least 100 ms from the slowest call, and the backends' tails become the page's
median. If calls are sequential, latencies add. Changes, in order: reduce fan-out (aggregate data,
cache, combine calls); set per-call deadlines and return partial results for non-essential parts;
hedge idempotent requests to replicated backends after the p95, budgeted to a few percent extra
load; propagate
deadlines so backends drop work nobody is waiting for; and attack the variance itself (GC, noisy
neighbours, hot partitions). Then measure the page's latency distribution, not each service's.

**Follow-ups.** *Why does hedging not double load?* It only fires for the slow 5%. *When is hedging
dangerous?* Under overload; disable it when the system is busy.

**Weak answer:** "Make every service faster."

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Little's law | in flight = rate × latency (simulated: 4.06 vs 4.07 counted) |
| Latency vs load (M/M/1, simulated) | mean 2× service at 50%, 3.3× at 70%, 10× at 90%, 20× at 95%; p99 150 → 947 ms from 70% to 95% |
| Pooling (90% load, simulated) | 1 server p99 486 ms; 8 servers p99 73 ms |
| Real server, 5 ms work | 49% busy: p50 6.6, p99 24.0 ms; 87% busy: p50 17.6, p99 48.9 ms (simulation of the same arrivals: 47.5 ms; other sequences 73 to 161 ms) |
| Percentiles | do not average: 65 ms averaged vs 116 ms true |
| Fan-out | 1 − 0.99^N: 10% at 10, 39% at 50, 63% at 100 |
| Coordinated omission | closed loop p99 2 ms vs open loop 930 ms for a 1 s stall |
| Overload | bound queues, shed load, retry budgets; goodput collapses when waits exceed timeouts |
| Headroom | 50 to 70% utilisation at peak |
| Availability | 99.9% = 43.2 min / 30 days; series multiply (if independent); parallel helps only if independent |
| Kingman (G/G/1) | wait ≈ S · ρ/(1−ρ) · (ca² + cs²)/2 |
| Conversions | 1M/day ≈ 12/s; 1 Gbit/s ≈ 125 MB/s; 86,400 s/day |

## Self-check

<details markdown="1"><summary>1. Why did mean latency at 90% load come out ten times the service time?</summary>

For an M/M/1 queue mean time in the system is S / (1 − ρ); with ρ = 0.9 that is 10 S.

</details>

<details markdown="1"><summary>2. Why did 8 pooled servers queue so much less than one at the same utilisation?</summary>

A waiting request waits only for the first of eight servers to free up, about an eighth as long; it
also has to wait somewhat less often (all eight busy is rarer than one busy).

</details>

<details markdown="1"><summary>3. A dependency's latency goes from 20 ms to 200 ms at the same request rate. What happens to the connections it needs?</summary>

By Little's law, ten times as many are in flight; pools sized for the old latency run out.

</details>

<details markdown="1"><summary>4. Why did the closed-loop load generator report a 2 ms p99 despite a one-second stall?</summary>

It stopped sending while waiting, so only one request measured the stall; the requests real users
would have sent during it were never made.

</details>

<details markdown="1"><summary>5. What is the availability of three serial dependencies at 99.9% each?</summary>

About 99.7% (0.999³) if their failures are independent, before counting your own.

</details>

<details markdown="1"><summary>6. How many requests per second is 50 million requests a day, on average?</summary>

About 580 (50M / 86,400); plan for a peak several times higher.

</details>

## Sources

- Little, A Proof for the Queuing Formula L = λW, Operations Research (1961).
- Harchol-Balter, Performance Modeling and Design of Computer Systems (2013), chapters on M/M/1 and M/M/k.
- Dean and Barroso, The Tail at Scale, Communications of the ACM (2013). <https://research.google/pubs/the-tail-at-scale/>
- Gil Tene, How NOT to Measure Latency (talk, 2015), and HdrHistogram. <https://hdrhistogram.github.io/HdrHistogram/>
- Google SRE Workbook, Alerting on SLOs (burn rates). <https://sre.google/workbook/alerting-on-slos/>
- Prometheus documentation: histograms and summaries. <https://prometheus.io/docs/practices/histograms/>
- Brendan Gregg, The USE Method. <https://www.brendangregg.com/usemethod.html>
- Kingman, The single server queue in heavy traffic, Proceedings of the Cambridge Philosophical Society (1961).
- Google SRE book, Handling Overload and Addressing Cascading Failures. <https://sre.google/sre-book/handling-overload/>
- Bronson et al., Metastable Failures in Distributed Systems, HotOS (2021).
- k6 documentation: open and closed models, `dropped_iterations`. <https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/open-vs-closed/>
- wrk2 (constant-throughput load generator, coordinated-omission correction). <https://github.com/giltene/wrk2>
