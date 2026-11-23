# G1 SLIs, SLOs, SLAs and error budgets

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** basic Prometheus queries (rates, histograms; G3 and G4 go deeper). Alerting on the
budget is G2.

**Progress**

- [ ] I can choose SLIs from user journeys and write them as good events over valid events
- [ ] I can turn an SLO into an error budget in minutes and in requests, and say why they differ
- [ ] I can explain why a latency SLI depends on histogram bucket boundaries
- [ ] I can say what happens when the budget is gone, and why the target is not 100%
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Every team says its service must be "highly available"; an SLO turns that into a number that decides
things. It tells on-call when to wake up (G2), tells product when to stop shipping features, and gives an
honest answer to "is the service good enough?". The interview questions are concrete: "what is a good
SLI?", "how many minutes is 99.9% over 30 days?" (43.2), "what do you do when the budget is gone?", "why
not 100%?". The lab computes the arithmetic, shows that a request-based and a time-based budget disagree
for the same outage, and shows that a latency SLI is only as precise as the histogram behind it.

## Mental model

```text
 SLI  = good events / valid events, measured where users feel it (load balancer, client, synthetic probe)
        availability: non-5xx responses / all responses      latency: responses under T / all responses
 SLO  = target for the SLI over a window: 99.9% of requests good over 30 rolling days
 budget = 1 - SLO = what you are allowed to fail: 0.1% of requests, or 43.2 minutes, per 30 days
 burn rate = observed error ratio / budgeted error ratio: 1x spends the budget in exactly 30 days
 SLA  = a contract with consequences (credits), set looser than the SLO so you notice before you pay
 policy = what happens when the budget is spent: freeze risky changes, fix reliability, review
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g1.sh` in `labs/14-slo-burn-rate`) computes the
budget arithmetic, then generates synthetic counters and histograms (seeded, so every run produces the same
data), backfills them into a real Prometheus v3.16.0 TSDB with `promtool tsdb create-blocks-from
openmetrics`, and queries them through the Prometheus HTTP API. Figures are from runs 2 and 3, which passed
4 of 4 checks each (run 1 had two script bugs; the lab page lists them).

### Budget arithmetic (computed)

| SLO | Budget per 30 days | Per 7 days | Failed requests at 10 rps over 30 days |
|---|---|---|---|
| 99% | 432 min (7.2 h) | 100.8 min | 259,200 |
| 99.5% | 216 min (3.6 h) | 50.4 min | 129,600 |
| 99.9% | 43.2 min | 10.1 min | 25,920 |
| 99.95% | 21.6 min | 5.0 min | 12,960 |
| 99.99% | 4.3 min | 1.0 min | 2,592 |

Each extra nine divides the budget by ten. At 99.99% a single bad deploy that takes five minutes to roll
back spends the month, which is why the target must match what the users need and what the dependencies
can give: a service cannot be more reliable than the things it calls without redundancy, and users on
mobile networks rarely notice the difference between 99.9% and 99.99%. 100% is the wrong target because
it leaves no room for change: every deploy, migration and experiment carries risk, and a budget of zero
means none of them may happen.

### Request-based versus time-based budgets (computed)

The same 10-minute total outage, against a month of 200 requests per second:

| When | Failed requests | Share of a request-based budget (518,400) | Share of a time-based budget (43.2 min) |
|---|---|---|---|
| A quiet hour, 60 rps | 36,000 | 6.9% | 23.1% |
| A peak hour, 600 rps | 360,000 | 69.4% | 23.1% |

A request-based SLI ("99.9% of requests succeed") counts what users experienced, so an outage at peak
costs ten times as much as the same outage at night. A time-based SLI ("99.9% of minutes are good")
treats them alike, and has to define what makes a minute bad (more than 1% errors? no successful probe?),
which hides partial failures below the threshold. Request-based is usually the better default for
request-serving systems; time-based fits batch systems, low-traffic services and contracts that speak in
minutes of downtime.

### Latency SLIs and histogram buckets (measured)

A latency SLI counts requests faster than a threshold. With Prometheus histograms, the threshold has to be
a bucket boundary. The lab generated 72,000 requests where 80% took under 200 ms and 20% took 300 to
450 ms, into buckets of 0.1, 0.25, 0.5 and 1 s, and asked for "under 300 ms":

| Query | Result (runs 2 and 3) |
|---|---|
| Good = bucket `le="0.25"` over all requests | 0.806 (true share under 300 ms: 0.80) |
| Good = bucket `le="0.5"` over all requests | 1.000 |
| `histogram_quantile(0.8, ...)` | 0.248 s |
| `histogram_quantile(0.9, ...)` | 0.371 s |
| `histogram_quantile(0.99, ...)` | 0.487 s (true value about 0.44 s) |

There is no 300 ms bucket, so "under 300 ms" can only be read as "under 250 ms" (which happened to be
right here, because no request fell between 200 and 300 ms) or "under 500 ms" (which counted every slow
request as good: 100%). Quantiles are interpolated linearly inside a bucket, so the 99th percentile came
out at 0.487 s when the real one was about 0.44 s. The practical rules: put a bucket boundary exactly at
each SLO threshold, prefer "fraction of requests under T" (a ratio of counters, cheap and aggregatable)
to percentiles for SLOs, and remember that averaging percentiles across instances is meaningless while
summing bucket counters is fine. Prometheus native histograms reduce the bucket problem with exponential
buckets (G3, G4).

### Choosing SLIs and SLOs (documentation and practice)

- **Start from user journeys,** not from components: "a user can check out", "search returns results
  quickly". Measure as close to the user as possible: the load balancer or the client sees failures the
  application never logs (timeouts, connection resets). Synthetic probes add coverage for low-traffic
  paths.
- **SLI types** (Google's SRE workbook): availability, latency and quality for request-driven services; freshness,
  correctness and coverage for pipelines; durability for storage. Each is written as good events over
  valid events, and "valid" excludes what is not the service's fault (4xx from bad client input, health
  checks).
- **A few SLOs per service,** each with an owner, a window (30 rolling days is common; calendar months
  reset abruptly) and an objective set from history and need, not aspiration. Tighten later.
- **The error-budget policy** is agreed in advance: when the budget is spent, the team stops risky
  releases (or all but fixes), spends engineering time on the reliability problems the budget revealed,
  and reviews; when budget is left over, it can take more risk (faster rollouts, experiments, planned
  maintenance). The policy is what makes the SLO matter; without it the number is decoration.
- **SLA, SLO, SLI:** the SLA is the external promise with penalties, set below the internal SLO (99.5%
  SLA, 99.9% SLO), so the team reacts long before credits are owed.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g1.sh          # about 2 minutes; needs Docker and Python
KEEP=1 bash labs/14-slo-burn-rate/run-g1.sh   # keep Prometheus with the data on http://localhost:9093
```

Queries the lab ran:

```promql
sum(rate(req_seconds_bucket{le="0.25"}[30m])) / sum(rate(req_seconds_count[30m]))      # latency SLI
histogram_quantile(0.99, sum by (le) (rate(req_seconds_bucket[30m])))
sum(rate(http_requests_total{code="500"}[1h])) / sum(rate(http_requests_total[1h]))   # error ratio
```

Break-it exercises (predict first):

1. Add a bucket at 0.3 s to the generator. What do the two SLI queries return now?
2. Make 5% of requests take 260 ms. What does the `le="0.25"` SLI report, and is it right?
3. Count 4xx responses as errors in the SLI. How much budget does a misbehaving client spend?
4. Compute the budget for a 99.9% SLO over a calendar month of 28 days and of 31 days.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| SLO always green while users complain | SLI measured inside the service; failures happen before it (LB, network, client) | Load balancer or client errors not in the SLI | Measure at the edge or the client; add probes |
| Latency SLI looks too good or too bad | The threshold is not a bucket boundary | Bucket list in the metric | Add a bucket at the threshold |
| p99 jumps between two values | Interpolation within a wide bucket | `histogram_quantile` on few buckets | More buckets near the threshold; native histograms; ratio SLI |
| Budget spent by a client's bad input | 4xx counted as errors | Error mix by status code | Exclude client errors from valid events, alert on them separately |
| SLO met, a key customer unhappy | Aggregate hides a segment | Per-tenant or per-endpoint SLI | Per-tier SLOs for important segments |
| Budget gone, nothing changes | No error-budget policy | Releases continue | Agree and enforce a policy |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Request-based SLI | Matches user experience; weights peak traffic | Low-traffic services get noisy ratios (G2) |
| Time-based SLI | Simple, contract-friendly | Hides partial failures; needs a "bad minute" rule |
| 30-day rolling window | Smooth; no reset cliff | Old incidents linger for a month |
| Calendar window | Matches reporting and SLAs | Budget resets abruptly; end-of-month risk taking |
| Ratio latency SLI | Cheap, aggregatable | Needs a bucket at the threshold |
| Percentile latency SLO | Familiar | Not aggregatable; interpolated |
| Tighter SLO | Better experience | Exponentially less room for change; more cost |

## Production concerns

- **Instrument at the edge** (load balancer, gateway, client SDK) as well as in the service; reconcile the
  two.
- **Buckets at SLO thresholds,** recording rules for the SLI ratios over the windows you alert on (G2), and
  dashboards that show budget remaining, not just current error rate.
- **Review SLOs quarterly** against incidents and complaints: an SLO that never burns is too loose or
  measures the wrong thing.
- **Write the error-budget policy down,** signed by engineering and product, including who can grant
  exceptions.
- **Dependencies:** know the SLOs of what you call; your SLO cannot exceed theirs without redundancy.

## Common misconceptions

- **"99.9% means about 8 hours of downtime a month."** It is 43.2 minutes per 30 days; 8.76 hours is per
  year.
- **"A latency SLO of 300 ms can be read from any histogram."** Without a 300 ms bucket the lab could only
  read 250 ms or 500 ms, and the 500 ms reading called every slow request good.
- **"Downtime is downtime."** The same 10 minutes cost 6.9% or 69.4% of a request budget depending on
  traffic.
- **"Higher SLOs are always better."** Each nine costs ten times the budget and blocks change.
- **"The SLA is the SLO."** The SLA is the external, looser promise.

## Interview section

### Say it out loud (about 60 seconds)

> An SLI is good events over valid events, measured where users feel it; an SLO is a target for it over a
> window, say 99.9% of requests over 30 days; and the error budget is the remaining 0.1%, which is 43.2
> minutes or, at ten requests a second, about 26,000 failed requests a month. I prefer request-based SLIs,
> because the same ten-minute outage cost almost 70% of the budget at peak and 7% at night, which matches
> what users felt. Latency SLIs are ratios of requests under a threshold, and the threshold must be a
> histogram bucket: in a lab, "under 300 ms" could only be read as 250 or 500 milliseconds, and the second
> called every slow request good. The SLA is the looser external promise. And the budget matters only with
> a policy: when it is spent, risky changes stop and reliability work starts; when it is not, we can ship
> faster. We never aim for 100%, because then nothing may change.

### Fundamental

**Q1. What makes a good SLI?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** User focus and precise definitions.

**Strong answer.** It measures what users experience on a journey they care about, as good events over
valid events, as close to the user as possible. For a request-serving API: availability as non-5xx
responses over all valid responses at the load balancer, and latency as the fraction of requests faster
than a threshold. "Valid" excludes events that are not the service's fault, like 4xx from bad input. It
must be cheap and precise to compute: for latency, a histogram with a bucket exactly at the threshold; in
a lab, without one, "under 300 ms" read 80% or 100% depending on which neighbouring bucket was used. For
pipelines, freshness and correctness replace latency and availability.

**Follow-ups.** *CPU usage as an SLI?* No: users do not feel CPU, they feel errors and slowness. *Where
to measure?* The edge or the client sees failures the service never logs.

</details>

**Q2. How many minutes is 99.9% over 30 days, and what does that mean in practice?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The arithmetic, and request-based versus time-based thinking.

**Strong answer.** 0.1% of 43,200 minutes is 43.2 minutes; 99.99% is 4.3 minutes; 99% is 7.2 hours. In
requests, at 10 per second, 99.9% allows 25,920 failures a month. The two disagree: a 10-minute total
outage is 23% of a time-based budget either way, but in a lab against a month of 200 requests a second it
was 6.9% of the request-based budget at a quiet hour and 69.4% at peak. Request-based budgets follow user
impact; time-based ones are simpler and suit contracts and low-traffic services.

**Follow-ups.** *What is burn rate?* The observed error ratio divided by the budgeted one; 1x spends the
budget in 30 days, 14.4x in 50 hours (G2). *Per year?* 99.9% is about 8.76 hours.

</details>

### Senior

**Q3. The error budget is gone with two weeks left in the window. What happens?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Error-budget policy as an engineering and organisational tool.

**Strong answer.** Whatever the agreed policy says, which is why it has to be agreed before. Typically:
risky releases stop (only fixes and security patches ship), the team spends its time on the causes the
budget revealed (the incidents that spent it, their postmortem actions), and there is a review with
product. Exceptions need a named approver. If the budget keeps running out, either the service or the SLO
is wrong: fix the reliability problems, or renegotiate the objective with the people who depend on it.
The other side matters too: a budget that is never spent says the SLO is too loose or the team is too
cautious, and it can be spent on faster rollouts or experiments.

**Follow-ups.** *Who decides?* Engineering and product together, written down; SRE enforces. *Does it
stop all deploys?* Usually not fixes; a freeze on everything blocks the fixes too.

</details>

**Q4. Why not aim for 100%?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Reliability as a trade-off.

**Strong answer.** Because 100% means a budget of zero: no deploy, migration or experiment may risk a
single failure, so change stops, and it is unachievable anyway, since users' networks, devices and your
own dependencies fail. Each nine costs about ten times more: 99.99% is 4.3 minutes a month, less than one
slow rollback. The target should be what users need and the business will pay for, below what the
dependencies provide, and it should leave budget to spend on change.

**Follow-ups.** *What about life-critical systems?* Different engineering entirely (redundancy, formal
methods), still with explicit failure budgets. *How do you pick the number?* From history, user research
and the cost of each nine.

</details>

### Staff

**Q5. Design SLOs for a checkout flow that depends on five internal services and one payment provider.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Journey-level SLOs, dependencies and ownership.

**Strong answer.** Start with the journey: "a signed-in user completes checkout", measured at the edge as
good outcomes (order confirmed, or a deliberate decline) over valid attempts, plus latency as the fraction
completing under a threshold with a histogram bucket there. Set it from history and need, say 99.9% over
30 rolling days. Each internal service gets its own SLO, tighter than the journey's share, owned by its
team; the payment provider has its own SLA, usually looser than you want, so add retries to a second
provider or an asynchronous path, and exclude its declines from your errors but not its timeouts. Budget
the journey: the product of dependency availabilities bounds the journey's, so five services at 99.95%
cap it at about 99.75% without redundancy. Write the error-budget policy, alert on burn rates (G2), and
report budget remaining per service and for the journey.

**Follow-ups.** *Request-based or time-based?* Request-based for checkout; the lab showed peak outages
cost ten times more. *Per-tenant SLOs?* For top customers, if contracts require it.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Budget, 30 days | 99% 432 min; 99.5% 216 min; 99.9% 43.2 min; 99.95% 21.6 min; 99.99% 4.3 min |
| Burn rate | error ratio / (1 - SLO); 1x lasts 30 days, 14.4x 50 h, 1000x 43 min |
| Request versus time (computed) | the same 10-minute outage: 6.9% (quiet) or 69.4% (peak) of a request budget; 23.1% of a time budget |
| Latency SLI (measured) | threshold 300 ms with buckets 0.25 and 0.5: 0.806 or 1.000; put a bucket at the threshold |
| Quantile interpolation (measured) | p99 read 0.487 s against a true 0.44 s |
| SLI types | availability, latency; freshness, correctness, coverage (pipelines); durability |
| SLA | external, looser than the SLO |
| Policy | budget gone: stop risky change, fix, review; budget left: spend it |

## Self-check

<details markdown="1"><summary>1. Why did the same 10-minute outage cost 6.9% of the budget once and 69.4% once?</summary>

The budget was request-based: 0.1% of a month's requests. The outage failed 36,000 requests at 60 rps and
360,000 at 600 rps. A time-based budget would have counted 10 minutes either way (23.1%).

</details>

<details markdown="1"><summary>2. Why could the lab not measure "requests under 300 ms" exactly?</summary>

The histogram had buckets at 250 ms and 500 ms, not at 300 ms. Counting `le="0.25"` measured "under
250 ms" and counting `le="0.5"` counted every request under 500 ms as good (100%).

</details>

<details markdown="1"><summary>3. What is an error-budget policy, and why must it exist before the budget runs out?</summary>

The agreed consequences of spending the budget (stop risky releases, prioritise reliability work, review)
and of not spending it. Agreed afterwards, it becomes a negotiation during an incident.

</details>

<details markdown="1"><summary>4. Why is 4xx usually excluded from an availability SLI?</summary>

Valid events should be those the service is responsible for; a client sending bad input would otherwise
spend the service's budget. Client errors still deserve their own alerting.

</details>

<details markdown="1"><summary>5. Why should an SLA be looser than the SLO?</summary>

So that the team sees the SLO burning and reacts before the external promise, with its penalties, is
broken.

</details>

## Sources

- Google, *Site Reliability Engineering* (2016), chapter "Service Level Objectives"; *The Site Reliability
  Workbook* (2018), chapters "Implementing SLOs" and "Alerting on SLOs". <https://sre.google/sre-book/service-level-objectives/>,
  <https://sre.google/workbook/implementing-slos/>, <https://sre.google/workbook/alerting-on-slos/>
- Prometheus documentation: histograms and summaries; `histogram_quantile`; backfilling from OpenMetrics.
  <https://prometheus.io/docs/practices/histograms/>,
  <https://prometheus.io/docs/prometheus/latest/querying/functions/#histogram_quantile>,
  <https://prometheus.io/docs/prometheus/latest/storage/#backfilling-from-openmetrics-format>
