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
per user. In a lab with a 2-second stall, ten closed-loop users reported a p99 of about 7.3 ms, while an
open-loop test at 100 requests a second, which kept sending as users would, reported about 1703.8 ms. I would
rerun with an arrival-rate executor (k6's `constant-arrival-rate`, wrk2), check that the generator did not drop
iterations (the lab's first open-loop run with too few virtual users dropped 76 and behaved half closed), compare
the achieved rate with the target over time, and look at server-side latency histograms for the pauses' cause.

**Follow-up chain.**

1. *How would you see it in the closed test's data?* Throughput dips exactly when latency rises.
2. *What causes multi-second pauses?* Garbage collection, lock contention, a slow dependency, CPU throttling,
   failover; server-side histograms and traces narrow it down.

**Weak answer and red flags.** "Users must have slow networks." "Increase the number of virtual users."

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#open-and-closed-load-and-coordinated-omission-measured).

</details>

### CP-02 How do you find the knee of a service's latency curve, and what do you do with it?

`SRE, Platform · senior · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Load testing method and queueing intuition.

**Strong spoken answer.** I offer open-model load in steps, long enough to settle, from well below to past expected
capacity, with a realistic request mix, and record client latency percentiles, achieved throughput, dropped
iterations and server-side saturation signals at each step. Waiting time grows roughly like utilisation over one
minus utilisation, so the curve is flat, then bends, then explodes: in a lab with a 4-worker pool the p99 stayed
near 50 ms to 80% utilisation and was several times that at 95%, close to an M/M/4 model up to 80%. The "knee" I care
about is the highest load that still meets the latency objective; that is usable capacity, and I plan headroom, N+1
or N+2, and growth against it, not against the theoretical maximum. Repeated runs show the spread, which is large
near saturation.

**Follow-up chain.**

1. *Why not just run at 90%?* The tail grows faster than linearly there, and any spike or lost instance pushes the
   service past capacity.
2. *How do you know which resource sets the knee?* The one whose queue grows: pool waits, throttling, locks.

**Weak answer and red flags.** "Increase load until it breaks." "We aim for 80% CPU." No latency objective.

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#where-the-latency-curve-bends-measured-against-mm4).

</details>

### CP-03 Explain Little's law and use it for something practical.

`SRE, Platform, DevOps · fundamental · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A simple, assumption-free tool.

**Strong spoken answer.** For any stable system, the average number of items in it equals their arrival rate times
the average time each spends in it: L = lambda x W. It holds whatever the distributions, so it checks load tests and
sizes pools. A service doing 300 requests a second with 20 ms of database time per request holds about 6
connections on average, so a pool of 10 leaves room for variance while a pool of 5 will queue. In a lab the service's
own time-averaged in-flight count matched throughput times mean latency within about 9% at every step
below capacity; a load test where they disagree badly is measuring something other than what you think, such as a
saturated generator.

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
whole quota in a few milliseconds and then wait for the next period, so requests stall even though the average is
far below the limit. I would check `nr_throttled` in the container's `cpu.stat` or
`container_cpu_cfs_throttled_periods_total`. In a lab, bursts that averaged half of a 2-CPU limit were throttled in
most periods when Go ran 32 threads, and rarely with Go's container-aware default of 2 threads, and the p99 was about
2.2 times lower with the default. Fixes: match the runtime's parallelism to the limit (Go 1.25 and later do
it; older Go needs GOMAXPROCS or automaxprocs; JVMs and others have their own settings), raise the limit, smooth the
bursts, or use CPU requests without limits for latency-sensitive services.

**Follow-up chain.**

1. *Why might throttled time exceed wall time?* It is summed over each CPU's run queue.
2. *Why not remove all limits?* Noisy neighbours and cost control; requests still guarantee a share.

**Weak answer and red flags.** "Add replicas." "CPU is fine, look elsewhere."

**Chapter:** [G12](../07-observability-sre/12-capacity-load-testing.md#a-cpu-limit-that-slows-a-service-at-half-its-use-measured).

</details>
