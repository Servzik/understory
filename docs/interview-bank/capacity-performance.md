# Capacity and performance

Questions on load testing, queueing, capacity planning, bottlenecks and performance under limits. Each entry has a
spoken answer, a follow-up chain and the weak answer to avoid. Entries are added with chapter G12 and later
performance chapters.

---

### CP-01 Our load test shows a p99 of 10 ms, but users report multi-second pauses. How can both be true?

`SRE, Platform, DevOps · senior · load testing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Coordinated omission and generator design.

**Strong spoken answer.** Most likely the test is closed-loop: each virtual user waits for its answer before sending
the next request, so when the service stalls the test simply stops sending, and the stall appears as one slow sample
per user, too few to reach the p99. Gil Tene called this coordinated omission. In a lab with a 2-second stall, ten
closed-loop users reported a p99 of about 7.5 to 7.7 ms, while an open-loop test at 100 requests a second, which kept
sending as users would, reported about 1699.7 to 1703.0 ms. I would rerun with an arrival-rate executor (k6's
`constant-arrival-rate`, or wrk2, which measures from the intended send time), check that the generator dropped no
iterations (the lab's first open-loop run with too few pre-allocated virtual users dropped 76 and turned partly
closed), compare the achieved rate with the target over time, and look at server-side latency histograms for the
pauses' cause.

**Follow-up chain.**

1. *How would you see it in the closed test's data?* Throughput dips exactly when latency rises, and p99.9 or max
   shows the stall while p99 does not.
2. *What causes multi-second pauses?* Garbage collection, lock contention, a slow dependency, CPU throttling,
   failover; server-side histograms and traces narrow it down.

**Weak answer and red flags.** "Users must have slow networks." "Increase the number of virtual users."

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#open-and-closed-load-and-coordinated-omission-measured).

</details>

### CP-02 How do you find the knee of a service's latency curve, and what do you do with it?

`SRE, Platform · senior · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Load testing method and queueing intuition.

**Strong spoken answer.** First I measure capacity rather than compute it: in a lab, a pool configured for 400
requests a second really did about 376 to 387, because each worker was held longer than configured. Then I offer
open-model load in steps relative to that, long enough to settle, with a realistic request mix, and record client
latency percentiles, achieved throughput, dropped iterations and server-side saturation signals. Waiting time grows
roughly like utilisation over one minus utilisation: the lab's p99 rose 1.4 to 1.6 times between 30% and 90% of
capacity and 2.3 to 3.7 times by 95%, and a simulation of the same queue matched it within 35%; past capacity the median grew without limit. The "knee" I
care about is the highest load that still meets the latency objective, usable capacity, written as a range between
the steps, and I plan headroom, N+1 or N+2, and growth against it. Real traffic is burstier than a test's even
schedule, so I keep margin.

**Follow-up chain.**

1. *Why not just run at 90%?* The tail grows faster than linearly there, and any spike or lost instance pushes the
   service past capacity.
2. *How do you know which resource sets the knee?* The one whose queue grows: pool waits, throttling, locks.

**Weak answer and red flags.** "Increase load until it breaks." "We aim for 80% CPU." No latency objective.

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#where-the-latency-curve-bends-measured-against-a-simulation).

</details>

### CP-03 Explain Little's law and use it for something practical.

`SRE, Platform, DevOps · fundamental · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A simple, assumption-free tool.

**Strong spoken answer.** For any stable system, the average number of items in it equals their arrival rate times
the average time each spends in it: L = lambda x W. It holds whatever the distributions, so it sizes pools and checks
load tests. A service doing 300 requests a second that holds a database connection for 20 ms per request keeps about 6
connections busy on average: a pool of 5 is over capacity and its queue grows without limit, a pool of 10 leaves room
for variance, and the hold time usually exceeds the database's own time because of round trips and code inside the
transaction. In a lab, the service's own time-averaged in-flight count matched throughput times mean latency within
about 4.8 to 5.6% at every step below capacity; a test where they disagree badly is measuring something other than
what you think, such as a saturated generator.

**Follow-up chain.**

1. *How many worker threads for a target throughput?* Throughput times time per request, plus headroom for variance.
2. *Does it hold past capacity?* Not as a steady state: in flight grows over time instead.

**Weak answer and red flags.** Not knowing it; using it for an unstable, overloaded system.

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#littles-law-measured).

</details>

### CP-04 A Kubernetes service has p99 spikes, yet its CPU usage averages 40% of its limit. Explain and fix.

`SRE, Platform · senior · performance`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** CFS bandwidth limits and runtime thread pools.

**Strong spoken answer.** A CPU limit is a quota per 100 ms period. If many threads run at once, a burst can spend the
whole quota in a few milliseconds and then wait for the next period, so requests stall even though the average is far
below the limit. I would check `nr_throttled` in the container's `cpu.stat` or
`container_cpu_cfs_throttled_periods_total`. In a lab, bursts averaging half of a 2-CPU limit were throttled in a few
periods with Go's container-aware default of 2 threads and in most periods with 32; the 32-thread run also spent more
CPU per request and tipped into overload. Fixes: match the runtime's parallelism to the limit (Go 1.25 and later do it
when the module's go.mod says 1.25 or later; older Go needs GOMAXPROCS or automaxprocs; JVMs and others have their
own settings), raise the limit, allow CFS burst, smooth the bursts, or use CPU requests without limits for
latency-sensitive services.

**Follow-up chain.**

1. *Why might throttled time exceed wall time?* It is summed over each CPU's run queue.
2. *Why not remove all limits?* Noisy neighbours and cost control; requests still guarantee a share.

**Weak answer and red flags.** "Add replicas." "CPU is fine, look elsewhere."

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#a-cpu-limit-that-slows-a-service-at-half-its-use-measured).

</details>

### CP-05 Ten load generators each report a p99. How do you get the p99 of the whole test, and why does it matter for fan-out?

`SRE, Platform · senior · latency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Percentile arithmetic and tail latency at scale.

**Strong spoken answer.** You cannot average percentiles: the p99 of the whole is not the mean of the parts' p99s,
because the parts have different traffic and different tails. Merge the underlying distributions instead: histograms
with the same buckets (Prometheus histograms, HdrHistogram) or the raw samples, then compute the percentile from the
merged data; the same rule applies across servers and across time windows on a dashboard. Tails matter more than
they look under fan-out: a request that waits for 100 backends sees at least one backend's p99 in 1 - 0.99^100, about
63% of cases, so the leaves' tail becomes the root's median (computed; Dean and Barroso's "The Tail at Scale").
Remedies are fewer dependencies on the critical path, hedged or tied requests, and keeping the leaves well below the
knee.

**Follow-up chain.**

1. *Why do dashboards show wrong p99s?* Averaging per-instance quantiles, or quantiles of rates over windows; use
   `histogram_quantile` over summed buckets (G4).
2. *Hedged requests cost?* Extra load; send the hedge only after the p95, so it adds a few percent.

**Weak answer and red flags.** "Average the p99s." "Use the max of the p99s."

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#production-concerns).

</details>

### CP-06 What kinds of load test do you run, and how do you decide the headroom when you also autoscale?

`SRE, Platform, DevOps · senior · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Test design and the limits of autoscaling.

**Strong spoken answer.** Each test answers a different question: a smoke test checks the script and the
environment; an average-load test checks normal behaviour; a stress test steps past expected peak to find the knee and
the bottleneck; a spike test checks a sudden jump and how autoscaling reacts; a soak test runs for hours to find
leaks and slow degradation; a breakpoint test finds where and how it fails. All of them use realistic request mixes,
an open model for user traffic, a warm-up, and production-like data, and a scaled-down environment is treated with
suspicion because scaling is not linear. With autoscaling, the steady headroom can be smaller, but the burst headroom
must cover the load growth during the time it takes to detect, provision and warm up new capacity, and the scaling
signal matters: concurrency or queue depth reacts to saturation earlier than CPU for I/O-bound services.

**Follow-up chain.**

1. *Spike test shows errors for 90 seconds?* That is the reaction time; add headroom, pre-scale for known events, or
   shed load meanwhile.
2. *Where do you run them?* A production-like environment, and carefully in production with guard rails and an abort
   condition.

**Weak answer and red flags.** "We run one load test before launch." "Autoscaling means we need no headroom."

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#production-concerns).

</details>
