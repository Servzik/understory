# G12 Capacity planning and load testing

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-11-25
**Prerequisites:** [G1](01-slis-slos-error-budgets.md) (latency objectives and percentiles);
[G4](04-promql.md) for histograms and quantiles. CPU limits in Kubernetes are [C9](../03-kubernetes/09-resources.md).

**Progress**

- [ ] I can explain open and closed load models and why a closed-loop test hides stalls (coordinated omission)
- [ ] I can predict where the latency curve bends, and why it bends long before 100% utilisation
- [ ] I can use Little's law to check a test and size a pool
- [ ] I can find the bottleneck resource and say why a CPU limit can hurt latency at half its average use
- [ ] I can turn a demand series and a measured capacity into a date and a headroom figure
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Capacity planning answers two questions: how much load can this service take while meeting its latency
objective, and when will demand reach that? Both answers come from measurements, and both are easy to get wrong:
a load generator that waits for each answer measures a gentler world than users live in, a service at 80% CPU is
not 20% away from trouble, and a CPU limit can slow a service that uses half of it. Interviewers ask "open or closed
load, and what is coordinated omission?", "how much headroom do you keep?" and "how do you find the knee?". The lab
drives a Go service with k6 2.4.0, measures the same stall with both load models, steps a four-worker pool from 30%
to 105% of its capacity against a queueing model, checks Little's law, compares Go's default GOMAXPROCS with an
oversized one under a CPU limit, and turns the measured capacity into a forecast.

## Mental model

```text
 closed model   N users: send, wait for the answer, think, send again   -> load falls when the system slows
 open model     arrivals on a schedule, whatever the answers do          -> load stays; queues show the stall
 coordinated    a closed-loop tester stops sending while the system stalls, so the stall is recorded once per
 omission       user instead of once per request that real users would have sent
 queueing       latency = service time + waiting; waiting grows like rho / (1 - rho): slow, then a knee, then
                unbounded past 100%; variable service times bend the curve earlier
 Little's law   in flight = arrival rate x time in the system (any stable system)
 bottleneck     the resource with the queue: a pool, CPU quota, a lock, a dependency's limit
 CPU limit      CFS quota per 100 ms period; parallel threads can spend it early and wait for the next period
 headroom       usable capacity = highest load that meets the latency objective; plan for peaks, failures (N+1,
                N+2) and the lead time to add capacity
```

## How it actually works

### The lab

The lab script ([lab page](../labs/load-and-chaos.md), `run-g12.sh` in `labs/15-load-and-chaos`) builds a small Go
service (`svc/main.go`, built with Go 1.27.4) whose capacity is known: `/work` waits for one of `POOL` workers and
holds it for a service time (exponential with mean `MEAN_MS`, or constant), `/stall` stops new work for a while, and
`/cpu` burns a fixed amount of CPU. The service also records every request's arrival time and its time-averaged
number of requests in flight, and reads its own cgroup `cpu.stat`. Load comes from k6 2.4.0 (`k6/load.js`) in a
container on the same Docker network: the closed model is k6's `constant-vus` executor, the open model its
`constant-arrival-rate` executor. `analyze.py` computes percentiles, the M/M/c queueing model and the forecast. The
host was Docker Desktop on Windows with WSL 2 (32 CPUs). Figures are from run 3 (4 checks, all passed
in each run); runs 1 to 2 were of earlier versions (the lab page lists what they taught).

### Open and closed load, and coordinated omission (measured)

k6's documentation puts the distinction simply: in the closed model a virtual user starts its next iteration only
when the last one finished; in the open model iterations arrive independently of completion (documentation). The
lab drove a service that answers every request in 5 ms (64 workers, far more than needed) for 30 s, and stopped all
work for 2 s in the middle:

| | Closed: 10 users, 95 ms think time | Open: 100 requests a second |
|---|---|---|
| Requests sent in 30 s | 2760 | 3001 |
| Requests that arrived at the service during the stall (and in the 2 s before) | 10 (190) | 200 (200) |
| Samples above 100 ms | 10 | 193 |
| p50 / p99 / p99.9 / max (ms) | 6.0 / 7.3 / 1978.5 / 1978.7 | 5.5 / 1703.8 / 1974.7 / 2004.3 |

Both tests saw the same stall. The closed-loop users each had one request stuck in it and sent nothing else until it
ended, so the stall appears as 10 slow samples, below the 99th percentile: the report says p99 7.3 ms, a
healthy service. The open-loop schedule kept sending, so every request that a user would have sent during those two
seconds waited, and the p99 was 1703.8 ms. Nothing about the service differed; only the tester's behaviour did.
This is what the k6 documentation, and Gil Tene's wrk2 before it, call coordinated omission: the tester coordinates
with the system it measures and omits exactly the samples that matter (documentation). Real users do not wait for
each other, so for user-facing latency the open model is the honest one; the closed model fits a fixed pool of
clients, such as batch workers, and it is what most simple tools and loops do.

The open model has a trap of its own: k6 needs a virtual user for every request in flight. With 50 pre-allocated
users in the lab's first run, k6 could not start iterations on schedule during the stall, recorded 76
`dropped_iterations` and sent only 125 requests during the stall instead of 200: an under-provisioned open-loop test
quietly becomes a closed one. With 400 pre-allocated users it dropped none. Always read `dropped_iterations`
(k6 counts the iterations it could not start, documentation).

### Where the latency curve bends (measured against M/M/4)

A pool of 4 workers with a mean service time of 10 ms can serve 400 requests a second. The lab offered it 120 to 420
requests a second (open model, 30 s per step) and compared each step with the M/M/4 queueing model (Poisson
arrivals, exponential service times, 4 servers; Erlang C), which `analyze.py` computes:

| Offered rate | Utilisation | p50 (ms) | p95 (ms) | p99 (ms) | Model mean (ms) | Model p99 (ms) | Dropped |
|---|---|---|---|---|---|---|---|
| 120 | 30% | 8.1 | 31.9 | 47.7 | 10.13 | 46.26 | 0 |
| 200 | 50% | 8.3 | 32.4 | 47.6 | 10.87 | 47.64 | 0 |
| 280 | 70% | 9.8 | 33.8 | 48.2 | 13.57 | 54.93 | 0 |
| 320 | 80% | 12.3 | 40.3 | 59.7 | 17.46 | 68.93 | 0 |
| 360 | 90% | 24.9 | 84.8 | 106.3 | 29.69 | 121.93 | 0 |
| 380 | 95% | 207.8 | 482.7 | 502.8 | 54.57 | 235.67 | 0 |
| 420 | 105% | 1306.8 | 2300.3 | 2391.6 | unbounded | unbounded | 481 |

Up to 80% utilisation the 99th percentile stayed near the service time's own tail (an exponential with a 10 ms mean
has a p99 of 46 ms, computed), within 35% of the model; at 90% it doubled and at 95% it was several times higher, and
it varied a lot between runs there (a 30-second step is short for a queue that slow to settle); past capacity the
queue grew for as long as the test ran, and the median itself was over a second. The model's numbers tell the same
story: waiting time grows roughly like rho / (1 - rho), so the step from 80% to 90% costs more than everything before
it, and from 90% to 95% more again (computed). Two practical consequences (practice): variable service times bend the
curve earlier than constant ones (the lab's are exponential on purpose; G2's error budgets are spent in the tail), and
"the knee" is not a utilisation number but the load where your latency objective fails. Here, with an example
objective of p99 at or under 100 ms, the usable capacity was 320 requests a second, 80% of the
theoretical 400.

The lab offered load with even spacing, not Poisson arrivals, and its service times are exponential, so the model is
a slightly pessimistic fit for the queueing part; it still predicted the shape and, up to 80%, the numbers.

### Little's law (measured)

Little's law says that for any stable system the average number of items in it equals the arrival rate times the
average time each spends in it (L = lambda x W). It needs no assumptions about distributions, which makes it the
cheapest sanity check on a load test (documentation and practice). In every step below capacity, the service's own
time-averaged count of requests in flight matched k6's achieved rate times its mean latency within 9%
(for example 4.62 in flight against 4.98 at 320 requests a second); the service's figure was a few percent lower because k6's latency also includes the
network and the client. Turned around, the law sizes pools: a service doing 300 requests a second with 20 ms of
database time each holds 6 connections on average, before any queueing (computed).

### A CPU limit that slows a service at half its use (measured)

A container CPU limit is a CFS bandwidth quota: in each period (100 ms by default) the group may run for quota
microseconds of CPU, handed to each CPU's run queue in slices; when it is spent, the group's threads wait for the
next period (kernel documentation). A limit of 2 CPUs is 200 ms per 100 ms. The lab sent bursts of 30 CPU-bound
requests (10.2 ms of CPU each, measured without a limit) 196 times a minute, about 1 CPU on average,
half the limit, but 306 ms of CPU asked for at once:

| GOMAXPROCS | Periods throttled | Throttled time (summed over CPUs) | CPU-seconds used | p50 / p99 / max (ms) |
|---|---|---|---|---|
| default (Go set 2) | 16 of 305 | 37 ms | 32.8 | 102.8 / 177.7 / 193.3 |
| 32 (set by environment) | 229 of 306 | 354258 ms | 54.1 | 138.6 / 394.6 / 689.3 |

Since Go 1.25, GOMAXPROCS defaults to the container's CPU limit when it is lower than the number of CPUs (Go 1.25
release notes, documentation); the service saw 2. With 2 threads running Go code, a burst needs about 150 ms of wall
time to work through (30 requests x 10.2 ms / 2 threads, computed) and rarely exceeded the quota: requests queued inside the process, and the p99 was about the
burst's length. With GOMAXPROCS=32, the old default on this 32-CPU host, a burst ran on many CPUs at once, could spend the
200 ms quota within about 10 ms (computed) and then waited for the next period; the process was throttled in most periods
and the p99 was 2.2 times higher. The throttled time is summed over each CPU's run queue (the kernel adds
each run queue's throttled interval to the group's counter, Linux source), which is why it exceeds the test's wall
time. The oversized run also used 1.6 times the CPU time for the same work; the lab does not establish why
(spinning scheduler threads are one candidate), so treat it as an observation.

The lessons (practice): CPU limits cap bursts, not averages, so average utilisation far below the limit does not
rule out throttling; check `cpu.stat`'s `nr_throttled` (or `container_cpu_cfs_throttled_periods_total` in
Kubernetes) before raising replicas; set runtimes' thread pools to the limit (Go 1.25 and later do it themselves,
older Go needs `automaxprocs` or `GOMAXPROCS`, the JVM and Node.js have their own settings); and consider CPU requests
without limits for latency-sensitive services (C9).

### Finding the bottleneck (practice)

A system is as fast as its most saturated resource. The lab's pool was the bottleneck by construction, and the
service's own numbers showed it: the in-flight count grew far beyond the 4 workers as load rose (Little's law above). In a real service the same pattern points at the
bottleneck: utilisation near 100% and a growing queue for one resource (a connection pool's wait time, CPU throttling,
a lock's hold time, a dependency's rate limit), while the others have spare capacity. Brendan Gregg's USE method
(utilisation, saturation, errors for every resource) is a checklist for finding it. Two rules from the Google SRE book
(documentation): requests per second is a poor capacity model when requests cost different amounts, so measure the
resources they consume; and load test until failure, one component at a time, because components break at different
points and in different ways.

### Headroom and a forecast (computed)

The SRE book's capacity planning needs an organic demand forecast that reaches beyond the lead time for new capacity,
the inorganic demand from launches and campaigns, and regular load tests that tie raw capacity to service capacity;
its chapter on cascading failures sizes an example service for N + 2 clusters from each cluster's measured breaking
point (documentation), commonly read as surviving one planned and one unplanned outage at peak (practice). The lab's forecast is computed on a synthetic series (26 weeks of daily peaks that grow 3% a week,
with quieter weekends and noise, fixed seed): a log-linear fit on weekly peaks estimated 2.97% a week, and the
fitted peak reaches the usable capacity measured above (320 requests a second) in about 20 weeks.
With three instances and N + 1, each instance must be able to take half again its share when one fails, so the
planning limit per instance is two thirds of its usable capacity (computed). The date that matters is the crossing
date minus the lead time to add capacity, and the forecast should be redone as data arrives (practice).

## Hands-on

```bash
bash labs/15-load-and-chaos/run-g12.sh          # about 6 minutes; needs Docker and Python
KEEP=1 bash labs/15-load-and-chaos/run-g12.sh   # keep the network for your own k6 runs
```

What the lab used:

```text
k6 2.4.0   executors constant-vus (closed) and constant-arrival-rate (open); options preAllocatedVUs, maxVUs,
           summaryTrendStats, batch and batchPerHost (default 6 per host); handleSummary; --out json
metrics    http_req_duration, http_reqs, dropped_iterations, vus_max
service    GET /work, /stall?ms=, /cpu?n=, /arrivals, /stats (in-flight average, GOMAXPROCS, cgroup cpu.stat, cpu.max)
docker     --cpus=2 (cpu.max "200000 100000"); GOMAXPROCS environment variable
```

Break-it exercises (predict first):

1. Run the open-loop stall test with `PREVUS=10 MAXVUS=20`. What happens to `dropped_iterations` and the p99?
2. Change the closed test to 100 users with no think time. Does the p99 now show the stall? Why?
3. Run the knee with `DIST=const`. Where does the p99 bend now, and how far is it from M/D/4 intuition?
4. Set `POOL=8` and offer 600 requests a second. What does Little's law predict for the in-flight count?
5. Repeat the CPU test with `--cpus=4`. Do the throttled periods disappear for GOMAXPROCS=32?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Load test p99 fine, users see seconds | Closed-loop tester; coordinated omission | Throughput dipped during slow periods; few slow samples | Open-model load (arrival rate); compare sent rate with target |
| Open-loop test reports fewer requests than scheduled | Not enough virtual users or connections | `dropped_iterations` > 0; VUs at max | More pre-allocated VUs; check the generator's own CPU |
| Latency jumps at "only" 85% utilisation | Queueing: waiting grows like rho / (1 - rho); variable service times | p99 against load curve | Plan to the latency objective, not to a utilisation figure |
| Latency spikes under a CPU limit at low average CPU | CFS quota spent by bursts | `nr_throttled`, `throttled_usec`, `container_cpu_cfs_throttled_periods_total` | Thread pool sized to the limit; higher limit or no limit; smaller bursts |
| Throughput flat, latency rising, CPU idle | A pool or lock is the bottleneck | Pool wait time, in-flight count above pool size | Bigger pool if the resource behind it has capacity; fix the hold time |
| Test results do not reproduce | Short steps near saturation; noisy host; generator saturated | Run-to-run spread at high utilisation | Longer steps, repeated runs, a generator with spare capacity |
| Capacity planned on requests per second breaks | Request mix changed | Per-request cost by type | Model resources per request type; load test with realistic mixes |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Open model (arrival rate) | Measures what users see, including stalls | Needs enough generator capacity; can overload the target by design |
| Closed model (fixed users) | Models a fixed client pool; self-limiting, safe | Hides stalls; throughput depends on the system's speed |
| Run at high utilisation | Fewer machines | Tail latency, no room for failures or spikes |
| Headroom for N+1 or N+2 | Survives failures and maintenance at peak | Idle capacity most of the time |
| Autoscaling instead of headroom | Pays for capacity when needed | Reaction time; cold starts; scaling on the wrong signal |
| CPU limits | Protect neighbours, predictable cost | Throttling of bursts; latency |
| Production load tests | Real request mix and dependencies | Risk to users; needs guard rails and abort conditions |

## Production concerns

- **Test what users do.** Realistic request mixes, payload sizes, cache hit rates and think times; an open model for
  user traffic; data volumes like production.
- **Watch the generator.** Its CPU, connection limits, dropped iterations and network; a saturated generator
  measures itself. Generate from several machines for large tests.
- **Measure the system too.** Server-side latency histograms, pool waits, queue lengths, CPU throttling; a client
  number alone does not say where the time went.
- **Steps long enough to settle.** Near saturation a short step mostly measures how the queue started; repeat
  runs and report the spread.
- **Plan to an objective.** Usable capacity is the highest load that meets the latency objective, measured, with
  the failure case (N+1 or N+2) and the lead time to add capacity on top.
- **Overload behaviour.** Past capacity, queues grow without limit: test what happens there (load shedding,
  timeouts, retries) as well as below it (G14).
- **Forecast regularly.** Organic growth from history, inorganic from launches and marketing; compare forecast with
  actuals each cycle.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Our load test had a p99 of 8 ms, so users see 8 ms." | A closed-loop test hid a 2 s stall in the lab; only the open model showed it (p99 in the seconds). |
| "80% utilisation means 20% spare capacity." | Waiting time grows non-linearly; in the lab the p99 doubled from 80% to 90% and kept climbing. |
| "An open-loop test is always open." | Without enough virtual users it drops iterations and turns closed; check `dropped_iterations`. |
| "Using half the CPU limit means no throttling." | Bursts spend the quota early in a period; GOMAXPROCS=32 under a 2-CPU limit was throttled in most periods. |
| "Capacity is requests per second." | Requests differ in cost; model the resources they use. |
| "We have N+1, so we can lose any instance at peak." | Only if each instance can take the extra load within the latency objective. |

## Interview section

### Say it out loud (about 60 seconds)

> A load generator can wait for answers, the closed model, or send on a schedule, the open model. Users behave like
> the open model, and a closed-loop test hides stalls: in a lab, the same 2-second stall gave a p99 of about 7
> milliseconds with ten waiting users and over 1.6 seconds with an arrival-rate test, because the waiting users simply
> stopped sending. That is coordinated omission. Latency is service time plus waiting, and waiting grows roughly like
> rho over one minus rho, so a 4-worker pool kept its p99 near 50 ms up to 80% load, doubled it at 90% and was in the
> hundreds of milliseconds at 95%; the usable capacity is the highest load that meets the latency objective, not
> 100%. Little's law checks a test: in-flight requests equal throughput times latency. I look for the bottleneck as
> the resource with a queue, and CPU limits are a classic one: bursts can be throttled at half the average limit if
> the runtime runs too many threads. Then I forecast demand, add headroom for failures and the lead time, and retest.

### Fundamental

**Q1. Open versus closed load models: what is the difference, and what is coordinated omission?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Whether you can trust a load test's latency numbers.

**Strong answer.** In a closed model a fixed number of virtual users each send a request, wait for the answer and
think, so the offered load drops when the system slows; in an open model requests arrive on a schedule whatever the
system does, as real users' requests do. A closed-loop tester stuck behind a stall stops sending, so the stall shows
up once per user instead of once per request users would have sent: the tester coordinates with the system and
omits the bad samples. In a lab with a 2-second stall, ten closed-loop users reported a p99 of 7.3 ms; an
open-loop test at 100 requests a second reported 1703.8 ms. I use the open model (k6's arrival-rate executors,
wrk2) for user-facing latency and check that the generator did not drop iterations.

**Follow-ups.** *When is the closed model right?* For a fixed set of clients, such as batch workers or a connection
pool. *How do you know the open test stayed open?* `dropped_iterations` is zero and the achieved rate equals the
target.

</details>

**Q2. Why does latency rise sharply before a service reaches 100% utilisation?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Queueing intuition.

**Strong answer.** Latency is service time plus waiting time, and with variable arrivals and service times the
waiting grows roughly like rho / (1 - rho): from 50% to 80% utilisation it barely matters, from 80% to 90% it doubles
or more, and towards 100% it is unbounded. In a lab with a 4-worker pool and a 10 ms mean service time, the p99 stayed
near 50 ms up to 80%, roughly doubled at 90%, was several hundred milliseconds at 95%, and past capacity the median
grew for as long as the test ran; an M/M/4 model predicted it within 35% up to 80%. So I plan to the load where the
latency objective fails, not to a utilisation figure, and more servers in one pool bend later than many small pools.

**Follow-ups.** *Constant service times?* The curve bends later (about half the waiting of the exponential case for a
single server, computed), but it still bends. *What about past capacity?* The queue grows without bound; only
shedding load or adding capacity helps.

</details>

### Senior

**Q3. How much headroom do you keep, and how do you decide?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Turning measurements into a plan.

**Strong answer.** I measure usable capacity per instance: the highest load at which the service still meets its
latency objective, with a realistic request mix and an open-model test; in a lab that was about 80% of
the pool's theoretical capacity for a p99 objective of 100 ms. Then I size for peak demand, not average, with enough
instances that losing one or two (N+1, N+2 as in the Google SRE book's cascading-failures example) still keeps each
below that usable capacity; with three instances and N+1, each may run at two thirds of it. On top comes the lead time to add capacity
against the growth rate from the forecast, and a margin for inorganic events such as launches. Autoscaling reduces
the steady headroom but not the burst headroom needed while it reacts.

**Follow-ups.** *Cost pressure?* Show the latency curve: the cheap utilisation is where the tail explodes. *How
often?* Re-forecast each cycle and re-test after significant changes.

</details>

**Q4. A service's p99 is bad but its CPU usage is 40% of its limit. What do you check?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Bottlenecks that averages hide.

**Strong answer.** First CPU throttling: a CFS limit is a quota per 100 ms period, and bursts can spend it in a few
milliseconds and then wait; `cpu.stat`'s `nr_throttled` or `container_cpu_cfs_throttled_periods_total` shows it. In a
lab, bursts averaging half of a 2-CPU limit were throttled in most periods when Go ran 32 threads and in few with Go's
container-aware default of 2, and the p99 differed by a factor of 2.2. The fix is a runtime thread count
that matches the limit, a higher limit, or requests without limits. Then the other queues: connection pool waits,
lock contention, a dependency's latency or rate limit, garbage collection pauses; the bottleneck is the resource with
a growing queue, and Little's law tells me how many requests are in flight compared with the pool size.

**Follow-ups.** *Why is throttled time bigger than wall time?* It is summed over each CPU's run queue. *Older Go?*
Set GOMAXPROCS or use automaxprocs; Go 1.25 and later read the limit themselves.

</details>

### Staff

**Q5. Design the capacity planning process for a growing product.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Process, data and judgement across teams.

**Strong answer.** Demand: an organic forecast from traffic history per region and service (trend and seasonality,
redone monthly and compared with actuals), plus inorganic demand from launches and campaigns collected from product
teams, as the Google SRE book describes. Supply: regular open-model load tests that turn raw resources into service
capacity per request mix, run to failure per component, with server-side metrics to name the bottleneck. The plan:
usable capacity at the latency objective, sized for peak with N+1 or N+2 per failure domain, ordered ahead of the
forecast crossing by the lead time, with a cost view per service. Guard rails: load shedding and graceful degradation
for when the forecast is wrong, and autoscaling where the signal and reaction time fit. Ownership: each service owns
its capacity model; a central team owns the process, the tooling and the cross-service view.

**Follow-ups.** *The forecast was wrong by 2x?* That is what the overload design and the margin are for; then improve
the inorganic inputs. *Who pays for headroom?* Make it visible per service; the alternative cost is outages.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Closed model | users send, wait, think: load falls when the system slows; hides stalls (lab p99 7.3 ms) |
| Open model | arrivals on schedule: shows stalls (lab p99 1703.8 ms); check `dropped_iterations` |
| Queueing | waiting grows like rho / (1 - rho); lab p99 near 50 ms to 80%, doubled at 90%, hundreds of ms at 95% |
| Usable capacity | highest load meeting the latency objective (lab: 320 of 400 for p99 <= 100 ms) |
| Little's law | in flight = rate x time; checks tests, sizes pools |
| CPU limit | quota per 100 ms; bursts throttle at low average use; thread pools to the limit (Go 1.25+ default) |
| Bottleneck | the resource with the queue; USE method; model resources, not requests per second |
| Headroom | peak, N+1 / N+2, lead time, inorganic demand; re-forecast every cycle |

## Self-check

1. A closed-loop test with 20 users reports p99 = 30 ms; the service stalls for 1 s twice a minute. Roughly what does
   an open-loop test at the same throughput report?
2. A service does 500 requests a second with a mean latency of 40 ms. How many requests are in flight on average?
3. Why can a container at 40% of its CPU limit be throttled?
4. A pool of 4 workers, 10 ms each, measured p99 50 ms at 300 requests a second. Should you plan to run it at 380?
5. Demand grows 3% a week; usable capacity is 1.4 times today's peak; adding capacity takes 6 weeks. When must you
   order?

<details markdown="1"><summary>Answers</summary>

1. Much higher: the stalls are 2 s of every 60 (3.3% of the time), so 3.3% of requests sent on schedule arrive during
   one and wait 0 to 1 s; the slowest 1% of all requests are the slowest 30% of those, so the p99 is about 0.7 s
   (computed estimate).
2. 500 x 0.04 = 20 (Little's law).
3. The quota is per 100 ms period; parallel bursts can spend it early and wait for the rest of the period.
4. No: 380 is 95% utilisation; the lab's p99 there was several times the objective-friendly value and unstable.
5. 1.03^n = 1.4 gives n = ln 1.4 / ln 1.03, about 11.4 weeks to the crossing; order within about 5 weeks (computed).

</details>

## Sources

- k6 documentation: open and closed models (coordinated omission), dropped iterations, the constant-arrival-rate
  executor, options (batch, batchPerHost). <https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/open-vs-closed/>,
  <https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/dropped-iterations/>,
  <https://grafana.com/docs/k6/latest/using-k6/k6-options/reference/>; k6 v2.0.0 release notes (removed executor and
  flags). <https://github.com/grafana/k6/releases>
- Gil Tene, wrk2 README (coordinated omission and constant-throughput load). <https://github.com/giltene/wrk2>
- Go 1.25 release notes (container-aware GOMAXPROCS). <https://go.dev/doc/go1.25>
- Linux kernel documentation: CFS bandwidth control (`Documentation/scheduler/sched-bwc.rst`) and cgroup v2 `cpu.stat`
  (`Documentation/admin-guide/cgroup-v2.rst`); `kernel/sched/fair.c` (v6.12, `unthrottle_cfs_rq`).
  <https://docs.kernel.org/scheduler/sched-bwc.html>, <https://docs.kernel.org/admin-guide/cgroup-v2.html>
- Google SRE book: introduction (demand forecasting and capacity planning), "Handling Overload" (requests per second
  as a capacity model), "Addressing Cascading Failures" (load testing, N + 2). <https://sre.google/sre-book/introduction/>,
  <https://sre.google/sre-book/handling-overload/>, <https://sre.google/sre-book/addressing-cascading-failures/>
- J. D. C. Little, "A Proof for the Queuing Formula L = lambda W", Operations Research 9(3), 1961; Erlang C for M/M/c
  queues (standard queueing theory; computed in `analyze.py`).
- Brendan Gregg, the USE method. <https://www.brendangregg.com/usemethod.html>
- Lab: `labs/15-load-and-chaos/run-g12.sh`, `svc/main.go`, `k6/load.js`, `analyze.py`, run 3.
