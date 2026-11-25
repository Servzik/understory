# G12 Capacity planning and load testing

**Reading time:** 50 minutes · **Priority:** P0 · **Last verified:** 2026-11-25
**Prerequisites:** [G1](01-slis-slos-error-budgets.md) (latency objectives, percentiles, error budgets);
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
a load generator that waits for each answer measures a gentler world than users live in, a service at 80% of its
capacity is not 20% away from trouble, and a CPU limit can slow a service that uses half of it (practice).
Interviewers ask "open or closed load, and what is coordinated omission?", "how much headroom do you keep?" and "how
do you find the knee?". The lab drives a Go service with k6 2.4.0, measures the same stall with both load models,
measures a four-worker pool's real capacity and steps it from 30% to 105% of it against a queueing simulation,
checks Little's law, compares Go's default GOMAXPROCS with an oversized one under a CPU limit, and turns the
measured capacity into a forecast.

## Mental model

```text
 closed model   N users: send, wait for the answer, think, send again   -> load falls when the system slows
 open model     arrivals on a schedule, whatever the answers do          -> load stays; queues show the stall
 coordinated    a closed-loop tester stops sending while the system stalls, so the stall is recorded once per
 omission       user instead of once per request that real users would have sent
 queueing       latency = service time + waiting; waiting grows like rho / (1 - rho): slow, then a knee, then
                unbounded past 100%; variable arrivals and service times bend the curve earlier
 Little's law   in flight = arrival rate x time in the system (any stable system)
 bottleneck     the resource with the queue: a pool, CPU quota, a lock, a dependency's limit
 CPU limit      CFS quota per 100 ms period; parallel threads can spend it early and wait for the next period
 headroom       usable capacity = highest load that meets the latency objective; plan for peaks, failures (N+1,
                N+2) and the lead time to add capacity
```

## How it actually works

### The lab

The lab script ([lab page](../labs/load-and-chaos.md), `run-g12.sh` in `labs/15-load-and-chaos`) builds a small Go
service (`svc/main.go`, Go 1.27.4) whose capacity can be measured: `/work` waits for one of `POOL` workers and holds it
for a service time (exponential with mean `MEAN_MS`, or constant), `/stall` stops new work for a while, and `/cpu`
burns a fixed amount of CPU. The service records every request's arrival time, its time-averaged number of requests
in flight, the mean time each worker is held, and its own cgroup `cpu.stat`. Load comes from k6 2.4.0 (`k6/load.js`)
in a container on the same Docker network: the closed model is k6's `constant-vus` executor, the open model its
`constant-arrival-rate` executor (k6 2.0 removed only the `externally-controlled` executor, documentation).
`analyze.py` computes percentiles, a queueing simulation, the M/M/c formula and the forecast. The host was Docker
Desktop with WSL 2 (kernel 6.18.58.1-microsoft-standard-WSL2) on a laptop CPU with 8 performance cores (with hyper-threading) and 16
efficiency cores, 32 logical CPUs, which matters for section 4. Figures are from runs 6 and 7 (4 checks, all
passed in each of them); runs 1 to 5 were of earlier versions, with a review after run 3 (the lab page lists what they taught).

### Open and closed load, and coordinated omission (measured)

k6's documentation puts the distinction simply: in the closed model a virtual user starts its next iteration only
when the last one finished; in the open model iterations arrive independently of completion (documentation). The
lab drove a service that answers every request in 5 ms (64 workers, far more than needed) for 30 s, and stopped all
work for 2 s in the middle:

| | Closed: 10 users, 95 ms think time | Open: 100 requests a second |
|---|---|---|
| Requests sent in 30 s | 2750 | 3001 |
| Requests that arrived at the service during the stall (and in the 2 s before) | 10 (190 to 200) | 199 to 200 (200) |
| Samples above 100 ms | 10 | 192 |
| p50 / p99 / p99.9 / max (ms) | 6.0 to 6.1 / 7.5 to 7.7 / 1933.2 to 2007.3 / 1933.5 to 2007.5 | 5.6 / 1699.7 to 1703.0 / 1969.1 to 1972.7 / 1999.0 to 2003.3 |

Both tests saw the same stall. Each closed-loop user had one request stuck in it and sent nothing else until it
ended, so the stall appears as 10 slow samples out of about 2,760, too few to reach the 99th percentile (only the
p99.9 and the maximum show it): the report says p99 7.5 to 7.7 ms, a healthy service. The roughly 190 requests that
users would have sent during those two seconds were never sent, so they are missing from the data. The open-loop
schedule kept sending, so every one of those requests waited, and the p99 was 1699.7 to 1703.0 ms. Nothing about the
service differed; only the tester's behaviour did.

Gil Tene named this coordinated omission (the wrk2 README and his talks from 2013 on; k6's documentation mentions the
term too): the tester coordinates with the system it measures and omits exactly the samples that matter
(documentation). wrk2 measures each request's latency from the time it should have been sent by the schedule, so a
generator that falls behind still counts the delay; k6's arrival-rate executors start iterations on schedule and
measure from the actual send, which is equivalent only while k6 has free virtual users to start them, and iterations
it cannot start become `dropped_iterations`, which are omitted samples too (documentation and practice). Real users do
not wait for each other, so for user-facing latency the open model is the honest one; the closed model fits a fixed
pool of clients, such as batch workers.

That last point bit the lab's first run: with 50 pre-allocated virtual users, all of them were stuck in the stall,
k6 initialised extra users too slowly (it reached 126 of the 1,000 allowed), recorded 76 dropped iterations and sent
only 125 requests during the stall instead of 200: an under-provisioned open-loop test turns partly closed. With 400
pre-allocated users it dropped none. Read `dropped_iterations` after every open-model test.

### Where the latency curve bends (measured against a simulation)

A pool of 4 workers configured with a 10 ms mean service time holds each worker 10.34 to 10.63 ms on average in this VM
(measured by the service: sleeping overshoots, and goroutines take time to wake), so its real capacity is
4 x 1000 / 10.34 to 10.63 = 376 to 387 requests a second, not 400. The lab measured that first, then offered 30% to 105% of
it (open model, 30 s per step). k6's arrival-rate executor spaces requests evenly, so the right model is evenly
spaced arrivals with exponential service times, the D/M/4 queue, which `analyze.py` simulates (600 s, three seeds);
the M/M/4 formula, which assumes random (Poisson) arrivals, is shown for contrast:

| Offered rate | Utilisation | p50 (ms) | p95 (ms) | p99 (ms) | D/M/4 p99 (ms) | M/M/4 p99 (ms) | Dropped |
|---|---|---|---|---|---|---|---|
| 113 to 116 | 30% | 7.9 to 8.1 | 30.7 to 31.1 | 45.1 to 45.5 | 47.7 to 49.0 | 47.8 to 49.2 | 0 |
| 188 to 194 | 50% | 8.1 to 8.2 | 30.9 | 45.2 to 45.4 | 48.0 to 49.3 | 49.3 to 50.6 | 0 |
| 263 to 271 | 70% | 8.9 to 9.2 | 32.2 | 47.0 to 49.4 | 49.4 to 50.7 | 56.8 to 58.3 | 0 |
| 301 to 310 | 80% | 10.6 to 11.6 | 34.8 to 38.1 | 50.9 to 54.6 | 53.2 to 54.6 | 71.6 to 73.2 | 0 |
| 338 to 348 | 90% | 14.8 to 17.8 | 47.0 to 54.0 | 62.5 to 71.0 | 72.6 to 73.8 | 125.6 to 127.5 | 0 |
| 357 to 368 | 95% | 24.1 to 47.1 | 81.2 to 139.3 | 105.2 to 168.6 | 129.3 to 130.5 | 244.5 to 249.9 | 0 |
| 395 to 406 | 105% | 878.0 to 918.1 | 1164.5 to 1555.4 | 1213.0 to 1620.6 | unbounded | unbounded | 60 to 210 |

From 30% to 90% of capacity the measured 99th percentile stayed within 35% of the simulation. At 30% it is just the
service time's own tail (45.1 to 45.5 ms; an exponential with a 10.5 ms mean has a p99 of about 48 ms, computed); by 90%
queueing had raised it to 62.5 to 71.0 ms (1.4 to 1.6 times), and at 95% to 105.2 to 168.6 ms (2.3 to 3.7 times); past capacity the pool completed 378.3 to 378.8 requests a
second whatever was offered, the queue grew for as long as the test ran, and the median exceeded 878.0 to 918.1 ms.
k6 also dropped iterations there, because the requests waiting in the queue tied up its virtual users. The M/M/4
column is higher than both: random arrivals bunch up, evenly spaced ones do not, so the same pool waits less under
k6's schedule than under real users (computed). Real traffic is burstier than either model, which is one more
reason to keep headroom (practice). Waiting grows roughly like rho / (1 - rho), so the step from 80% to 90% costs more
than everything before it (computed). "The knee" is therefore not a utilisation number but the load where your
latency objective fails: here, with an example objective of p99 at or under 100 ms, the usable capacity was between
338 to 348 (the highest step that met it) and 357 to 368 requests a second (the next step), 90% or more of
the measured capacity.

### Little's law (measured)

Little's law says that for any stable system the average number of items in it equals the arrival rate times the
average time each spends in it (L = lambda x W); it holds whatever the distributions (documentation). Because it is
an identity, the useful test is whether two independent measurements agree: in every step below capacity, the
service's time-averaged count of requests in flight (scaled from its own averaging window to the test's duration)
matched k6's achieved rate times its mean latency within 4.8 to 5.6%; the service's figure is slightly lower
because k6's latency also includes the network and the client. A load test where they disagree badly is measuring
something else, such as a saturated generator. Turned around, the law sizes pools: a service doing 300 requests a
second that holds a database connection for 20 ms per request keeps 6 connections busy on average (computed), so a
pool of 5 is over capacity and its queue grows without limit, and a pool of 10 leaves room for variance; connection
hold time is usually longer than the database's own time (round trips, application code inside a transaction).

### A CPU limit that slows a service at half its use (measured)

A container CPU limit is a CFS bandwidth quota: in each period (100 ms by default) the group may run for quota
microseconds of CPU, handed to each CPU's run queue in slices; when it is spent, the group's threads wait for the
next period (kernel documentation). A limit of 2 CPUs is 200 ms per 100 ms. The lab sent bursts of 30 CPU-bound
requests (10.7 to 10.9 ms of CPU each, measured alone) 183 to 187 times a minute, about 1 CPU on average, half the limit, but
about 321 to 327 ms of CPU asked for at once, and ran the same load three ways:

| Setting | Periods throttled | CPU per request (ms) | Average CPUs | p50 / p99 / max (ms) |
|---|---|---|---|---|
| `--cpus=2`, GOMAXPROCS default (Go set 2) | 15 to 19 of 306 | 10.9 to 11.0 | 1.00 to 1.04 | 97.0 to 98.3 / 168.7 to 170.3 / 176.2 to 177.7 |
| `--cpus=2`, GOMAXPROCS=32 | 343 to 354 of 351 to 362 | 24.5 to 25.8 | 2.00 to 2.01 | 2217.0 to 2427.4 / 9848.9 to 19395.1 / 14368.8 to 22963.2 |
| no limit, GOMAXPROCS=32 | (no limit) | 17.2 to 17.5 | 1.59 to 1.64 | 20.3 to 20.4 / 43.1 to 51.0 / 51.8 to 56.2 |

Since Go 1.25, a program whose `go.mod` declares Go 1.25 or later sets GOMAXPROCS to the container's CPU limit when it
is lower than the number of CPUs, and updates it if the limit changes; setting GOMAXPROCS, or
`GODEBUG=containermaxprocs=0` and `updatemaxprocs=0`, turns that off (Go 1.25 release notes and GODEBUG documentation).
The lab's `go.mod` says `go 1.27`, and the service saw 2. With 2 threads, a burst needed about 160 ms of wall time
(30 x 10.7 to 10.9 ms / 2, computed), so requests queued inside the process, the quota was rarely exceeded, and the p99
was about a burst's length.

With GOMAXPROCS=32 two things happened at once, and the lab separates them only partly. A burst ran on many CPUs at
once and could spend the 200 ms quota within about 7 ms (200 ms / 30 threads, computed), then waited for the next
period: the service was throttled in most periods. And each request cost more CPU: without any limit, 32 threads took
17.2 to 17.5 ms per request instead of about 10.9 to 11.0 (on this hybrid CPU, threads also land on efficiency cores and
hyper-threading siblings, a likely cause the lab does not prove), and under the limit 24.5 to 25.8 ms, which pushed
the bursts' demand up to the whole limit, so the service was overloaded and its latency grew into seconds (it
varied a lot between runs: p99 9848.9 to 19395.1 ms). The throttled time the kernel reports is summed over each CPU's run
queue (`unthrottle_cfs_rq` adds each run queue's throttled interval to the group's counter, Linux source v6.12 and
v6.18), which is why it can exceed the test's wall time many times over.

The lessons (practice): CPU limits cap bursts, not averages, so average use far below the limit does not rule out
throttling; check `nr_throttled` in the container's `cpu.stat` (or `container_cpu_cfs_throttled_periods_total` in
Kubernetes) before adding replicas; size runtimes' thread pools to the limit (Go 1.25 and later with a current
`go.mod`; older Go needs `GOMAXPROCS` or `automaxprocs`; the JVM and Node.js have their own settings); consider CFS
burst (`cpu.max.burst`) or CPU requests without limits for latency-sensitive services (C9); and measure CPU per
request under the real thread count, because parallel work can cost more per unit than the same work alone.

### Finding the bottleneck (practice)

A system is as fast as its most saturated resource. The lab's pool was the bottleneck by construction, and the
service's own numbers showed it: the count of requests in flight grew far beyond the 4 workers as load rose
(Little's law above), and past capacity throughput stopped at the pool's rate. In a real service the same pattern
points at the bottleneck: utilisation near 100% and a growing queue for one resource (a connection pool's wait time,
CPU throttling, a lock's hold time, a dependency's rate limit), while the others have spare capacity. Brendan Gregg's
USE method (utilisation, saturation, errors for every resource) is a checklist for finding it. Two points from the
Google SRE book (documentation): requests per second is a poor capacity model when requests cost different amounts,
so measure the resources they consume; and load test each component separately, to its breaking point, because
components break at different points and in different ways.

### Headroom and a forecast (computed)

The SRE book's capacity planning needs an organic demand forecast that reaches beyond the lead time for new
capacity, the inorganic demand from launches and campaigns, and regular load tests that tie raw capacity to service
capacity; its chapter on cascading failures sizes an example service for N + 2 clusters from each cluster's measured
breaking point (documentation), commonly read as surviving one planned and one unplanned outage at peak (practice).
The lab's forecast is computed on a synthetic fleet demand series (26 weeks of daily peaks that grow 3% a week, with
quieter weekends and noise, fixed seed). A fleet of 3 instances planned for N + 1 must carry the peak on 2 of them,
so its planning limit is 2 x 338 to 348 = 676 to 696 requests a second. A log-linear fit on the weekly peaks
estimated 2.97% a week; the fitted peak reaches the limit in about 11 to 12 weeks, and the upper 95%
prediction bound in about 9 to 10 weeks, which is the date to plan on. Recovering a growth rate from data
generated with that rate only demonstrates the arithmetic; real demand has launches, seasons and step changes, so
the forecast is redone each cycle and compared with actuals (practice). The order date is the crossing date minus
the lead time to add capacity.

## Hands-on

```bash
bash labs/15-load-and-chaos/run-g12.sh                       # about 7 minutes; needs Docker and Python
CO_PREVUS=10 bash labs/15-load-and-chaos/run-g12.sh          # an under-provisioned open-loop test (break-it 1)
POOL=8 DIST=const CPUS=4 bash labs/15-load-and-chaos/run-g12.sh   # other parameters; KEEP=1 keeps the network
```

What the lab used:

```text
k6 2.4.0   executors constant-vus (closed) and constant-arrival-rate (open); options preAllocatedVUs, maxVUs,
           summaryTrendStats, batch and batchPerHost (default 6 per host); handleSummary; --out json
metrics    http_req_duration, http_reqs, http_req_failed, dropped_iterations, vus_max; state.testRunDurationMs
service    GET /work, /stall?ms=, /cpu?n=, /arrivals, /stats (in-flight average, mean hold time, GOMAXPROCS,
           cgroup cpu.stat and cpu.max)
docker     --cpus=2 (cpu.max "200000 100000"); GOMAXPROCS environment variable
```

Break-it exercises (predict first):

1. Run with `CO_PREVUS=10`. What happens to `dropped_iterations`, the requests sent during the stall and the p99?
2. Change the closed test to 100 users with no think time (edit section 1). Does the p99 now show the stall? Why?
3. Run with `DIST=const`. With evenly spaced arrivals and constant service times, when does anyone wait at all?
4. Run with `POOL=8`. What does Little's law predict for the in-flight count at 90% of the new capacity?
5. Run with `CPUS=4`. Do the throttled periods disappear for GOMAXPROCS=32, and does the CPU per request change?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Load test p99 fine, users see seconds | Closed-loop tester; coordinated omission | Throughput dipped during slow periods; few slow samples | Open-model load (arrival rate); compare sent rate with target |
| Open-loop test sends fewer requests than scheduled | Too few pre-allocated virtual users: k6 adds more too slowly, even below maxVUs | `dropped_iterations` > 0 | More pre-allocated VUs; check the generator's own CPU |
| Latency jumps at "only" 85% of capacity | Queueing: waiting grows like rho / (1 - rho) | p99 against load curve | Plan to the latency objective, not to a utilisation figure |
| Capacity lower than the configuration implies | Real service time longer than nominal (scheduling, sleep overshoot, contention) | Measured hold time; throughput past saturation | Measure capacity; never compute it from configuration |
| Latency spikes under a CPU limit at low average CPU | CFS quota spent by bursts | `nr_throttled`, `throttled_usec`, `container_cpu_cfs_throttled_periods_total` | Thread pool sized to the limit; higher limit, CFS burst or no limit; smaller bursts |
| Throughput flat, latency rising, CPU idle | A pool or lock is the bottleneck | Pool wait time, in-flight count above pool size | Bigger pool if the resource behind it has capacity; fix the hold time |
| Test results do not reproduce | Steps near saturation; noisy or hybrid-CPU host; generator saturated | Run-to-run spread at high utilisation | Longer steps, repeated runs, a generator with spare capacity |
| Capacity planned on requests per second breaks | Request mix changed | Per-request cost by type | Model resources per request type; load test with realistic mixes |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Open model (arrival rate) | Measures what users see, including stalls | Needs enough generator capacity; can overload the target by design |
| Closed model (fixed users) | Models a fixed client pool; self-limiting, safe | Hides stalls; throughput depends on the system's speed |
| Run at high utilisation | Fewer machines | Tail latency, no room for failures or spikes |
| Headroom for N+1 or N+2 | Survives failures and maintenance at peak | Idle capacity most of the time |
| Autoscaling instead of headroom | Pays for capacity when needed | Reaction time (detect, provision, warm up); scaling on the wrong signal |
| One shared pool of c servers | Less waiting than c separate pools at the same load | A slow request class can starve the others |
| CPU limits | Protect neighbours, predictable cost | Throttling of bursts; latency |
| Production load tests | Real request mix and dependencies | Risk to users; needs guard rails and abort conditions |

## Production concerns

- **Test what users do.** Realistic request mixes, payload sizes, cache hit rates and think times; an open model for
  user traffic; data volumes like production; a warm-up (JIT, caches, connection pools) before measuring.
- **Different tests answer different questions (practice).** A smoke test checks the script; an average-load test
  checks normal behaviour; a stress test finds the knee; a spike test checks sudden jumps and autoscaling; a soak test
  finds leaks and slow degradation over hours; a breakpoint test finds where it fails.
- **Watch the generator.** Its CPU, connection limits, dropped iterations and network; a saturated generator
  measures itself. Generate from several machines for large tests, and merge their histograms, never their
  percentiles (percentiles cannot be averaged).
- **Measure the system too.** Server-side latency histograms, pool waits, queue lengths, CPU throttling; a client
  number alone does not say where the time went.
- **Steps long enough to settle.** Near saturation a short step mostly measures how the queue started; repeat runs
  and report the spread.
- **Plan to an objective.** Usable capacity is the highest load that meets the latency objective, measured, with the
  failure case (N+1 or N+2) and the lead time to add capacity on top.
- **Fan-out amplifies tails.** A request that waits for 100 backends sees at least one backend's p99 in
  1 - 0.99^100 = 63% of cases (computed); tail latency at the leaves becomes median latency at the root.
- **Overload behaviour.** Past capacity, queues grow without limit: test what happens there (load shedding,
  timeouts, retries, backpressure) as well as below it (G14).
- **Forecast regularly.** Organic growth from history, inorganic from launches and marketing; compare forecast with
  actuals each cycle; plan on an upper bound, not the median.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Our load test had a p99 of 7 ms, so users see 7 ms." | A closed-loop test hid a 2 s stall in the lab; the open model showed a p99 of about 1.7 s. |
| "Capacity is workers / configured service time." | The lab's pool did about 376 to 387 a second, not 400: measure it. |
| "80% utilisation means 20% spare capacity." | Waiting grows non-linearly; the lab's p99 rose 1.4 to 1.6 times between 30% and 90% of capacity and 2.3 to 3.7 times by 95%, and real traffic is burstier than the lab's. |
| "An open-loop test is always open." | Without enough virtual users it drops iterations and turns partly closed; check `dropped_iterations`. |
| "Using half the CPU limit means no throttling." | Bursts spend the quota early in a period; GOMAXPROCS=32 under a 2-CPU limit was throttled in most periods. |
| "You can average percentiles across servers." | You cannot; merge the histograms and compute the percentile from the merged data. |
| "Capacity is requests per second." | Requests differ in cost; model the resources they use. |

## Interview section

### Say it out loud (about 60 seconds)

> A load generator can wait for answers, the closed model, or send on a schedule, the open model. Users behave like
> the open model, and a closed-loop test hides stalls: in a lab, the same 2-second stall gave a p99 of about 7
> milliseconds with ten waiting users and about 1.7 seconds with an arrival-rate test, because the waiting users simply
> stopped sending. That is coordinated omission. Latency is service time plus waiting, and waiting grows roughly like
> rho over one minus rho, so a 4-worker pool's p99 rose by about half between 30% and 90% of its measured capacity, was
> several times higher at 95%, and past capacity the queue grew without limit; the usable capacity is the highest load that meets the latency objective. And
> capacity has to be measured: the pool's real capacity was about 3 to 6% below what its configuration implied. Little's
> law checks a test: in-flight requests equal throughput times latency. I look for the bottleneck as the resource with
> a queue; CPU limits are a classic one, since bursts can be throttled at half the average limit if the runtime runs
> too many threads. Then I forecast demand, plan on its upper bound, add headroom for failures and the lead time, and
> retest.

### Fundamental

**Q1. Open versus closed load models: what is the difference, and what is coordinated omission?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Whether you can trust a load test's latency numbers.

**Strong answer.** In a closed model a fixed number of virtual users each send a request, wait for the answer and
think, so the offered load drops when the system slows; in an open model requests arrive on a schedule whatever the
system does, as real users' requests do. A closed-loop tester stuck behind a stall stops sending, so the stall shows
up once per user instead of once per request users would have sent: the tester coordinates with the system and omits
the bad samples, which Gil Tene named coordinated omission. In a lab with a 2-second stall, ten closed-loop users
reported a p99 of 7.5 to 7.7 ms; an open-loop test at 100 requests a second reported 1699.7 to 1703.0 ms. I use the open model
(k6's arrival-rate executors, or wrk2, which measures from the intended send time) for user-facing latency, and check
that the generator did not drop iterations.

**Follow-ups.** *When is the closed model right?* For a fixed set of clients, such as batch workers or a connection
pool. *How do you know the open test stayed open?* `dropped_iterations` is zero and the achieved rate equals the
target.

</details>

**Q2. Why does latency rise sharply before a service reaches 100% utilisation?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Queueing intuition.

**Strong answer.** Latency is service time plus waiting time, and with variable arrivals and service times the
waiting grows roughly like rho / (1 - rho): from 30% to 70% it barely matters, from 80% to 90% it grows quickly, and
towards 100% it is unbounded. In a lab with a 4-worker pool, the p99 went from the service time's own tail at 30% of
capacity to 1.4 to 1.6 times that at 90% and 2.3 to 3.7 times at 95%, and past capacity the median grew for as long as the test
ran; a simulation of the
same queue predicted it within 35%. Burstier arrivals than the test's even spacing make it worse, which is why random
(Poisson) arrivals give higher numbers than the lab saw. So I plan to the load where the latency objective fails, not
to a utilisation figure. One shared pool of c servers waits less than c separate pools at the same load (computed,
standard queueing).

**Follow-ups.** *Constant service times?* The curve bends later (for a single server, half the mean waiting of the
exponential case, computed); with perfectly even arrivals too, nothing waits until saturation. *Past capacity?* The
queue grows without bound; only shedding load or adding capacity helps.

</details>

### Senior

**Q3. How much headroom do you keep, and how do you decide?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Turning measurements into a plan.

**Strong answer.** I measure usable capacity per instance: the highest load at which the service still meets its
latency objective, with a realistic request mix and an open-model test; in a lab that was between 338 to 348 and
357 to 368 requests a second for a p99 objective of 100 ms, against a measured capacity of 376 to 387. Then I size for
peak demand, not average, with enough instances that losing one or two still keeps each below that usable capacity:
with three instances and N+1, two must carry the peak (the Google SRE book's cascading-failures example uses N+2).
On top comes the lead time to add capacity against the growth rate from the forecast, planned on its upper bound,
and a margin for inorganic events such as launches. Autoscaling reduces the steady headroom but not the burst
headroom needed while it detects, provisions and warms up: that headroom must cover growth rate times reaction time.

**Follow-ups.** *Cost pressure?* Show the latency curve: the cheap utilisation is where the tail explodes. *How
often?* Re-forecast each cycle and re-test after significant changes.

</details>

**Q4. A service's p99 is bad but its CPU usage is 40% of its limit. What do you check?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Bottlenecks that averages hide.

**Strong answer.** First CPU throttling: a CFS limit is a quota per 100 ms period, and bursts can spend it in a few
milliseconds and then wait; `cpu.stat`'s `nr_throttled` or `container_cpu_cfs_throttled_periods_total` shows it. In a
lab, bursts averaging half of a 2-CPU limit were throttled in a few periods with Go's container-aware default of 2
threads, and in most periods with 32 threads, where each request also cost more CPU and the service tipped into
overload. The fix is a runtime thread count that matches the limit, a higher limit, CFS burst, or requests without
limits. Then the other queues: connection pool waits, lock contention, a dependency's latency or rate limit, garbage
collection pauses; the bottleneck is the resource with a growing queue, and Little's law tells me how many requests
are in flight compared with the pool size.

**Follow-ups.** *Why is throttled time bigger than wall time?* It is summed over each CPU's run queue. *Older Go, or a
module whose go.mod says an older Go?* Set GOMAXPROCS or use automaxprocs; Go 1.25 and later read the limit themselves.

</details>

### Staff

**Q5. Design the capacity planning process for a growing product.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Process, data and judgement across teams.

**Strong answer.** Demand: an organic forecast from traffic history per region and service (trend and seasonality,
redone monthly and compared with actuals, planned on an upper bound), plus inorganic demand from launches and
campaigns collected from product teams, as the Google SRE book describes. Supply: regular open-model load tests that
turn raw resources into service capacity per request mix, run to the breaking point per component, with server-side
metrics to name the bottleneck; scaling is not linear (contention and coordination costs, as Amdahl's law and the
Universal Scalability Law describe), so I test at production scale or close to it. The plan: usable capacity at the
latency objective, sized for peak with N+1 or N+2 per failure domain, ordered ahead of the forecast crossing by the
lead time, with a cost and efficiency view per service. Guard rails: load shedding and graceful degradation for when
the forecast is wrong, and autoscaling where the signal (concurrency or queue depth often beats CPU) and reaction time
fit. Ownership: each service owns its capacity model; a central team owns the process, the tooling and the
cross-service view.

**Follow-ups.** *The forecast was wrong by 2x?* That is what the overload design and the margin are for; then improve
the inorganic inputs. *Who pays for headroom?* Make it visible per service; the alternative cost is outages.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Closed model | users send, wait, think: load falls when the system slows; hides stalls (lab p99 7.5 to 7.7 ms) |
| Open model | arrivals on schedule: shows stalls (lab p99 1699.7 to 1703.0 ms); check `dropped_iterations` |
| Capacity | measure it: the lab's 4 x 10 ms pool did about 376 to 387 a second, not 400 |
| Queueing | waiting grows like rho / (1 - rho); lab p99 rose 1.4 to 1.6x from 30% to 90% of capacity, 2.3 to 3.7x by 95% |
| Usable capacity | highest load meeting the latency objective (lab: 338 to 348 to 357 to 368 a second for p99 <= 100 ms) |
| Little's law | in flight = rate x time; checks tests, sizes pools |
| CPU limit | quota per 100 ms; bursts throttle at low average use; thread pools to the limit (Go 1.25+ default) |
| Bottleneck | the resource with the queue; USE method; model resources, not requests per second |
| Headroom | peak, N+1 / N+2, lead time, inorganic demand; forecast on an upper bound |
| Percentiles | never average them; merge histograms |

## Self-check

1. A closed-loop test with 20 users reports p99 = 30 ms; the service stalls for 1 s twice a minute. Roughly what does
   an open-loop test at the same throughput report?
2. A service does 500 requests a second with a mean latency of 40 ms. How many requests are in flight on average?
3. Why can a container at 40% of its CPU limit be throttled?
4. A pool's measured capacity is 380 requests a second, and its p99 meets the objective at 340 but not at 360. What do
   you write down as its usable capacity, and what do you plan for a fleet of 4 under N+1?
5. Demand grows 3% a week; usable capacity is 1.4 times today's peak; adding capacity takes 6 weeks. When must you
   order?

<details markdown="1"><summary>Answers</summary>

1. Much higher: the stalls are 2 s of every 60 (3.3% of the time), so 3.3% of requests sent on schedule arrive during
   one and wait 0 to 1 s; the slowest 1% of all requests are the slowest 30% of those, so the p99 is about 0.7 s
   (computed estimate).
2. 500 x 0.04 = 20 (Little's law).
3. The quota is per 100 ms period; parallel bursts can spend it early and wait for the rest of the period.
4. At least 340, less than 360 (a lower bound from the steps; test between them for more); the fleet's planning
   limit is 3 x 340 = 1,020 requests a second at peak.
5. 1.03^n = 1.4 gives n = ln 1.4 / ln 1.03, about 11.4 weeks to the crossing; order within about 5 weeks, sooner if
   you plan on an upper bound (computed).

</details>

## Sources

- k6 documentation: open and closed models, dropped iterations, the constant-arrival-rate executor, options (batch,
  batchPerHost). <https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/open-vs-closed/>,
  <https://grafana.com/docs/k6/latest/using-k6/scenarios/concepts/dropped-iterations/>,
  <https://grafana.com/docs/k6/latest/using-k6/k6-options/reference/>; k6 v2.0.0 release notes (removed the
  externally-controlled executor and old flags). <https://github.com/grafana/k6/releases>
- Gil Tene, wrk2 README (coordinated omission, latency from the intended send time). <https://github.com/giltene/wrk2>
- Go 1.25 release notes (container-aware GOMAXPROCS) and GODEBUG documentation (`containermaxprocs`,
  `updatemaxprocs`, defaults by the go.mod version). <https://go.dev/doc/go1.25>, <https://go.dev/doc/godebug>
- Linux kernel documentation: CFS bandwidth control (`Documentation/scheduler/sched-bwc.rst`) and cgroup v2 `cpu.stat`
  (`Documentation/admin-guide/cgroup-v2.rst`); `kernel/sched/fair.c` (v6.12 and v6.18, `unthrottle_cfs_rq`).
  <https://docs.kernel.org/scheduler/sched-bwc.html>, <https://docs.kernel.org/admin-guide/cgroup-v2.html>
- Google SRE book: introduction (demand forecasting and capacity planning), "Handling Overload" (requests per second
  as a capacity model), "Addressing Cascading Failures" (load testing each component, N + 2).
  <https://sre.google/sre-book/introduction/>, <https://sre.google/sre-book/handling-overload/>,
  <https://sre.google/sre-book/addressing-cascading-failures/>
- J. D. C. Little, "A Proof for the Queuing Formula L = lambda W", Operations Research 9(3), 1961; Erlang C for M/M/c
  queues and the D/M/c queue (standard queueing theory; computed and simulated in `analyze.py`).
- Brendan Gregg, the USE method. <https://www.brendangregg.com/usemethod.html>
- Jeffrey Dean and Luiz André Barroso, "The Tail at Scale", Communications of the ACM 56(2), 2013 (fan-out and tail
  latency).
- Lab: `labs/15-load-and-chaos/run-g12.sh`, `svc/main.go`, `k6/load.js`, `analyze.py`, runs 6 and 7.
