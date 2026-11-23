# G1 SLIs, SLOs, SLAs and error budgets

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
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
for the same outage, and measures how far a latency SLI read from histogram buckets is from the truth.

## Mental model

```text
 SLI  = good events / valid events, measured where users feel it (load balancer, client, synthetic probe)
        availability: non-5xx responses / all responses      latency: responses under T / all responses
 SLO  = target for the SLI over a window: 99.9% of requests good over 30 (or 28) rolling days
 budget = 1 - SLO = what you are allowed to fail: 0.1% of requests, or 43.2 minutes, per 30 days
 burn rate = observed error ratio / budgeted error ratio: 1x spends the budget in exactly 30 days
 SLA  = a contract with consequences (credits), set looser than the SLO so you notice before you pay
 policy = what happens when the budget is spent: freeze risky changes, fix reliability, review
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g1.sh` in `labs/14-slo-burn-rate`) computes the
budget arithmetic, then generates synthetic counters and histograms (seeded, so every run produces the same
data and the generator's own values are the ground truth), backfills them into a real Prometheus v3.16.0
TSDB with `promtool tsdb create-blocks-from openmetrics`, and queries them through the Prometheus HTTP API.
Figures are from runs 7 and 8, which passed 5 of 5 checks each with identical figures; runs 1 to 6 were of
earlier versions (the lab page lists what changed). Rows marked "computed" are arithmetic the script did,
not measurements of a system.

### Budget arithmetic (computed)

| SLO | Budget per 30 days | Per 7 days | Failed requests at 10 rps over 30 days | Highest possible burn |
|---|---|---|---|---|
| 99% | 432 min (7.2 h) | 100.8 min | 259,200 | 100x |
| 99.5% | 216 min (3.6 h) | 50.4 min | 129,600 | 200x |
| 99.9% | 43.2 min | 10.1 min | 25,920 | 1,000x |
| 99.95% | 21.6 min | 5.0 min | 12,960 | 2,000x |
| 99.99% | 4.32 min | 1.0 min | 2,592 | 10,000x |
| 99.999% | 26 s | 6 s | 259 | 100,000x |

Each extra nine divides the budget by ten. At 99.99% a single bad deploy that takes five minutes to roll
back spends the month; at 99.999% a total outage spends it in 26 seconds, faster than a human can be
paged, so such targets need automation and redundancy rather than alerting. The highest possible burn rate
is `1 / (1 - SLO)` (every request failing), which matters in G2: the standard 14.4x page threshold can only
ever be reached when the SLO is above 93.06%. The target must match what the users need and what the
dependencies can give: a service cannot be more reliable than the things it calls in series without
redundancy, and users on mobile networks rarely notice the difference between 99.9% and 99.99%. 100% is the
wrong target because it leaves no room for change: every deploy, migration and experiment carries risk,
and a budget of zero means none of them may happen.

### Request-based versus time-based budgets (computed)

The same 10-minute total outage, against a 30-day month averaging 200 requests per second:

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

A latency SLI counts requests faster than a threshold. With classic Prometheus histograms, an exact count
needs a bucket boundary at the threshold. The lab generated 30 minutes of requests (75% between 20 and
200 ms, 5% between 260 and 290 ms, 20% between 300 and 450 ms) into buckets of 0.1, 0.25, 0.5 and 1 s, and
asked for "under 300 ms". The truth is computed from the generated values:

| Query | Measured (runs 7 and 8) | Truth from the generator |
|---|---|---|
| Good = bucket `le="0.25"` over all requests | 0.754 | 0.805 |
| Good = bucket `le="0.5"` over all requests | 1.000 | 0.805 |
| `histogram_fraction(0, 0.3, ...)` | 0.803 | 0.805 |
| `histogram_quantile(0.8, ...)` | 0.296 s | 0.286 s |
| `histogram_quantile(0.9, ...)` | 0.398 s | 0.374 s |
| `histogram_quantile(0.99, ...)` | 0.490 s | 0.442 s |

There is no 300 ms bucket, so "under 300 ms" read as "under 250 ms" missed the 5% of requests between 260
and 290 ms (75% instead of 80%), and read as "under 500 ms" counted every slow request as good (100%).
`histogram_fraction` interpolates linearly inside the 0.25 to 0.5 bucket; here it landed within 0.002 of
the truth, but only because the requests inside that bucket happened to be spread roughly evenly, which
no one can know from the bucket counts. Quantiles are interpolated the same way, so the 99th percentile
came out at 0.490 s when the real one was 0.442 s. The practical rules:

- put a bucket boundary exactly at each SLO threshold;
- prefer "fraction of requests under T" (a ratio of counters, cheap and aggregatable) to percentiles for
  SLOs;
- remember that averaging percentiles across instances is meaningless, while summing bucket counters is
  fine.

Prometheus native histograms, with exponential buckets at much finer resolution, shrink the interpolation
error and work with `histogram_fraction` directly (G3, G4).

### Budget remaining, reporting and release gating (documentation, not run in the lab)

The number people act on is the budget left in the window: `1 - (error ratio over the window / (1 -
SLO))`. In PromQL, for a 30-day window (the lab's data covers only 7 days, so this was not run):

```promql
1 - (
  sum(increase(http_requests_total{code=~"5.."}[30d])) / sum(increase(http_requests_total[30d]))
) / 0.001
```

A 30-day range over raw series is expensive, so in production it is built from recording rules (G2, G3).
Put it on the service dashboard next to the burn rate, report it weekly to the team and product, and
let release tooling read it: a pipeline step (E10) can require approval for risky changes when the budget
is spent, which is the error-budget policy enforced by machinery rather than memory.

### Choosing SLIs and SLOs (documentation and practice)

- **Start from user journeys,** not from components: "a user can check out", "search returns results
  quickly".
- **Choose where to measure.** Server-side metrics are cheap and precise but miss failures before the
  service (load balancer, DNS, network, a crashed process that logs nothing). Load-balancer metrics see
  more. Client-side measurement (real-user monitoring, SDKs) sees what users see, including their own
  networks, but is noisy and delayed. Synthetic probes give steady coverage of low-traffic paths and
  catch total outages, but only of the paths they exercise. Most teams use a server or load-balancer SLI
  for alerting and compare it with client data and probes.
- **SLI types** (Google's SRE workbook): availability, latency and quality for request-driven services;
  freshness, correctness and coverage for pipelines; durability for storage.
- **Asynchronous work** (queues, batch jobs, event pipelines) has no request to time. Its SLIs are
  freshness (the share of items processed within T of arrival, or the age of the oldest unprocessed
  item), correctness (the share of outputs that pass validation) and completeness. A queue consumer that
  is up but stuck is green on availability and red on freshness.
- **Valid events** exclude what is not the service's fault, but carefully: 400 for malformed input and 404
  for unknown resources are usually excluded, while a 429 from your own rate limiter or a 401/403 caused
  by your authentication service may be your failure as the user sees it. Exclude a status only once you
  know who caused it, and alert on client errors separately so a broken client release is still noticed.
- **A few SLOs per service,** each with an owner, a window and an objective set from history and need,
  not aspiration. The workbook suggests a four-week rolling window as a general-purpose choice (it has
  the same number of weekends each time); calendar months reset abruptly. Tighten later.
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

Queries the lab ran (through the HTTP API, with Python's urllib):

```promql
sum(rate(req_seconds_bucket{le="0.25"}[30m])) / sum(rate(req_seconds_count[30m]))      # latency SLI
histogram_fraction(0, 0.3, sum by (le) (rate(req_seconds_bucket[30m])))
histogram_quantile(0.99, sum by (le) (rate(req_seconds_bucket[30m])))
sum(rate(http_requests_total{code="500"}[1h])) / sum(rate(http_requests_total[1h]))   # error ratio
```

Break-it exercises (predict first):

1. Add a bucket at 0.3 s to the generator. What do the bucket SLI and `histogram_fraction` return now?
2. Put all of the 5% slow-ish requests at 295 ms instead of spreading them over 260 to 290 ms. How far is
   `histogram_fraction(0, 0.3, ...)` from the truth now, and why?
3. Count 4xx responses as errors in the SLI. How much budget does a misbehaving client spend?
4. Compute the budget for a 99.9% SLO over a calendar month of 28 days and of 31 days.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| SLO always green while users complain | SLI measured inside the service; failures happen before it (LB, network, client) | Load balancer or client errors not in the SLI | Measure at the edge or the client; add probes |
| Latency SLI looks too good or too bad | The threshold is not a bucket boundary | Bucket list in the metric | Add a bucket at the threshold |
| p99 jumps between two values | Interpolation within a wide bucket | `histogram_quantile` on few buckets | More buckets near the threshold; native histograms; ratio SLI |
| Budget spent by a client's bad input | 4xx counted as errors | Error mix by status code | Exclude verified client errors from valid events, alert on them separately |
| Users throttled, SLO green | 429 from your own limiter excluded as a client error | 429 rate by client | Count self-inflicted 429s as bad, or give them their own SLO |
| Queue consumer stuck, SLO green | Availability SLI on an asynchronous system | Oldest-message age rising | Freshness SLI |
| SLO met, a key customer unhappy | Aggregate hides a segment | Per-tenant or per-endpoint SLI | Per-tier SLOs for important segments |
| Budget gone, nothing changes | No error-budget policy | Releases continue | Agree a policy; gate releases on budget remaining |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Request-based SLI | Matches user experience; weights peak traffic | Low-traffic services get noisy ratios (G2) |
| Time-based SLI | Simple, contract-friendly | Hides partial failures; needs a "bad minute" rule |
| Server-side SLI | Cheap, precise, good for alerting | Misses failures before the service |
| Client-side or probe SLI | Closer to the user | Noisy, delayed, or limited to probed paths |
| Rolling window (28 or 30 days) | Smooth; no reset cliff | Old incidents linger for a month |
| Calendar window | Matches reporting and SLAs | Budget resets abruptly; end-of-month risk taking |
| Ratio latency SLI | Cheap, aggregatable | Needs a bucket at the threshold |
| Percentile latency SLO | Familiar | Not aggregatable; interpolated |
| Tighter SLO | Better experience | Exponentially less room for change; more cost |

## Production concerns

- **Instrument at the edge** (load balancer, gateway, client SDK) as well as in the service; reconcile the
  two.
- **Buckets at SLO thresholds** (or native histograms), recording rules for the SLI ratios over the
  windows you alert on (G2), and dashboards that show budget remaining, not just current error rate.
- **Review SLOs quarterly** against incidents and complaints: an SLO that never burns is too loose or
  measures the wrong thing.
- **Write the error-budget policy down,** signed by engineering and product, including who can grant
  exceptions, and wire it into release tooling.
- **Dependencies:** know the SLOs of what you call; your SLO cannot exceed what they allow without
  redundancy.

## Common misconceptions

- **"99.9% means about 8 hours of downtime a month."** It is 43.2 minutes per 30 days; 8.76 hours is per
  year.
- **"A latency SLO of 300 ms can be read from any histogram."** Without a 300 ms bucket the lab read 0.754
  or 1.000 for a true 0.805; `histogram_fraction` came close only because the slow-ish requests happened to
  be spread evenly.
- **"Downtime is downtime."** The same 10 minutes cost 6.9% or 69.4% of a request budget depending on
  traffic.
- **"Higher SLOs are always better."** Each nine costs ten times the budget and blocks change.
- **"All 4xx are the client's fault."** A 429 from your own limiter or a 401 from your broken auth service
  is your failure as users see it.
- **"The SLA is the SLO."** The SLA is the external, looser promise.

## Interview section

### Say it out loud (about 60 seconds)

> An SLI is good events over valid events, measured where users feel it; an SLO is a target for it over a
> window, say 99.9% of requests over four or thirty days rolling; and the error budget is the remaining
> 0.1%, which is 43.2 minutes a month or, at ten requests a second, about 26,000 failed requests. I prefer
> request-based SLIs, because the same ten-minute outage costs almost 70% of the budget at peak and 7% at
> night, which matches what users felt. Latency SLIs are ratios of requests under a threshold, and the
> threshold must be a histogram bucket: in a lab without one, "under 300 ms" read 75% or 100% for a true
> 80%. Queues and pipelines get freshness SLIs instead. The SLA is the looser external promise. And the
> budget matters only with a policy: when it is spent, risky changes stop and reliability work starts,
> ideally enforced by the release pipeline; when it is not, we can ship faster. We never aim for 100%,
> because then nothing may change.

### Fundamental

**Q1. What makes a good SLI?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** User focus and precise definitions.

**Strong answer.** It measures what users experience on a journey they care about, as good events over
valid events, as close to the user as is practical. For a request-serving API: availability as non-5xx
responses over valid responses at the load balancer, and latency as the fraction of requests faster than
a threshold. "Valid" excludes events that are not the service's fault, such as 400s from malformed input,
but not self-inflicted ones such as 429s from your own limiter. It must be cheap and precise to compute:
for latency, a histogram with a bucket exactly at the threshold; in a lab without one, "under 300 ms" read
0.754 or 1.000 for a true 0.805. For queues and pipelines, freshness and correctness replace latency and
availability.

**Follow-ups.** *CPU usage as an SLI?* No: users do not feel CPU, they feel errors and slowness. *Where to
measure?* Server metrics for alerting, compared with load-balancer, client and probe data, which see
failures the service never logs.

</details>

**Q2. How many minutes is 99.9% over 30 days, and what does that mean in practice?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The arithmetic, and request-based versus time-based thinking.

**Strong answer.** 0.1% of 43,200 minutes is 43.2 minutes; 99.99% is 4.32 minutes; 99% is 7.2 hours;
99.999% is 26 seconds. In requests, at 10 per second, 99.9% allows 25,920 failures a month. The two
disagree: a 10-minute total outage is 23% of a time-based budget either way, but against a month averaging
200 requests a second it is 6.9% of the request-based budget at a quiet hour and 69.4% at peak. Request-based
budgets follow user impact; time-based ones are simpler and suit contracts and low-traffic services.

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
product. Exceptions need a named approver. The release pipeline can enforce it by reading budget remaining.
If the budget keeps running out, either the service or the SLO is wrong: fix the reliability problems, or
renegotiate the objective with the people who depend on it. The other side matters too: a budget that is
never spent says the SLO is too loose or the team is too cautious, and it can be spent on faster rollouts or
experiments.

**Follow-ups.** *Who decides?* Engineering and product together, written down; SRE enforces. *Does it
stop all deploys?* Usually not fixes; a freeze on everything blocks the fixes too.

</details>

**Q4. Why not aim for 100%?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Reliability as a trade-off.

**Strong answer.** Because 100% means a budget of zero: no deploy, migration or experiment may risk a
single failure, so change stops. It is unachievable anyway, since users' networks, devices and your own
dependencies fail. Each nine costs about ten times more: 99.99% is 4.32 minutes a month, less than one slow
rollback, and 99.999% is 26 seconds, less than the time to page anyone. The target should be what users
need and the business will pay for, within what the dependencies provide, and it should leave budget to
spend on change.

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
completing under a threshold, with a histogram bucket there. Set it from history and need, say 99.9% over
a four-week rolling window. Then check that the dependencies allow it: if the journey calls all six in
series and their failures are independent, the journey's availability is at most the product of theirs,
so five services at 99.95% alone cap it at about 99.75%, below the target. To support 99.9%, each of six
would need about 99.98% (0.999 to the power 1/6), or the design needs redundancy: retries within budget,
a second payment provider or an asynchronous path, graceful degradation for non-essential calls. Each
internal service gets its own SLO and owner; the payment provider's SLA is usually looser than you want,
so treat its declines as good outcomes but its timeouts and errors as bad. Write the error-budget policy,
alert on burn rates (G2), and report budget remaining per service and for the journey.

**Follow-ups.** *Request-based or time-based?* Request-based for checkout; a peak-hour outage costs ten
times a quiet-hour one. *Per-tenant SLOs?* For top customers, if contracts require it.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Budget, 30 days | 99% 432 min; 99.5% 216 min; 99.9% 43.2 min; 99.95% 21.6 min; 99.99% 4.32 min; 99.999% 26 s |
| Burn rate | error ratio / (1 - SLO); 1x lasts 30 days, 14.4x 50 h; highest possible 1/(1 - SLO), so 14.4x needs SLO above 93.06% |
| Request versus time (computed) | the same 10-minute outage: 6.9% (quiet) or 69.4% (peak) of a request budget; 23.1% of a time budget |
| Latency SLI (measured) | true share under 300 ms 0.805; buckets 0.25 and 0.5 read 0.754 and 1.000; `histogram_fraction` 0.803 |
| Quantile interpolation (measured) | p99 read 0.490 s against a true 0.442 s |
| Budget remaining | 1 - (error ratio over the window / (1 - SLO)); gate releases on it |
| SLI types | availability, latency; freshness, correctness, coverage (pipelines, queues); durability |
| Valid events | exclude verified client errors; self-inflicted 429s and auth failures may be yours |
| SLA | external, looser than the SLO |
| Policy | budget gone: stop risky change, fix, review; budget left: spend it |

## Self-check

<details markdown="1"><summary>1. Why did the same 10-minute outage cost 6.9% of the budget once and 69.4% once?</summary>

The budget was request-based: 0.1% of a month's requests. The outage failed 36,000 requests at 60 rps and
360,000 at 600 rps. A time-based budget would have counted 10 minutes either way (23.1%).

</details>

<details markdown="1"><summary>2. Why could the lab not measure "requests under 300 ms" exactly, and why was histogram_fraction close?</summary>

The histogram had buckets at 250 ms and 500 ms, not at 300 ms. Counting `le="0.25"` missed the requests
between 260 and 290 ms (0.754 against 0.805), and counting `le="0.5"` counted every request under 500 ms as
good (1.000). `histogram_fraction` assumes the requests inside the 0.25 to 0.5 bucket are spread evenly;
here they roughly were, which the buckets alone cannot tell you.

</details>

<details markdown="1"><summary>3. What is an error-budget policy, and why must it exist before the budget runs out?</summary>

The agreed consequences of spending the budget (stop risky releases, prioritise reliability work, review)
and of not spending it. Agreed afterwards, it becomes a negotiation during an incident.

</details>

<details markdown="1"><summary>4. Which 4xx responses should an availability SLI exclude?</summary>

Those the client verifiably caused, such as malformed input or unknown resources, so a broken client does
not spend the service's budget (alert on them separately). Not those the service caused: 429s from its own
rate limiter or 401/403 from its own failing authentication are failures as users see them.

</details>

<details markdown="1"><summary>5. Five dependencies at 99.95% each, called in series: what is the best the journey can do?</summary>

About 0.9995 to the power 5, or 99.75%, assuming independent failures and no redundancy, so a 99.9%
journey SLO would be unreachable without retries, fallbacks or tighter dependency SLOs.

</details>

## Sources

- Google, *Site Reliability Engineering* (2016), chapter "Service Level Objectives"; *The Site Reliability
  Workbook* (2018), chapters "Implementing SLOs" (SLI types, windows, error-budget policy) and "Alerting on
  SLOs". <https://sre.google/sre-book/service-level-objectives/>,
  <https://sre.google/workbook/implementing-slos/>, <https://sre.google/workbook/alerting-on-slos/>
- Prometheus documentation: histograms and summaries; `histogram_quantile` and `histogram_fraction`; native
  histograms; backfilling from OpenMetrics. <https://prometheus.io/docs/practices/histograms/>,
  <https://prometheus.io/docs/prometheus/latest/querying/functions/#histogram_quantile>,
  <https://prometheus.io/docs/prometheus/latest/querying/functions/#histogram_fraction>,
  <https://prometheus.io/docs/specs/native_histograms/>,
  <https://prometheus.io/docs/prometheus/latest/storage/#backfilling-from-openmetrics-format>
