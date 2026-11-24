# G4 PromQL mastery

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G3](03-prometheus-internals.md) (series, samples, staleness). SLO expressions built
from these pieces are in [G1](01-slis-slos-error-budgets.md) and [G2](02-burn-rate-alerting.md).

**Progress**

- [ ] I can explain `rate`, `irate` and `increase`, including extrapolation and left-open ranges
- [ ] I can say why `rate` must come before `sum`, and show what goes wrong otherwise
- [ ] I can write joins with `on`, `ignoring` and `group_left`, and predict when they fail
- [ ] I can explain how histogram quantiles mislead and what native histograms change
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Most wrong dashboards and silent alerts are not bugs in Prometheus but PromQL that does something other
than what its author believed: an `increase()` that returns 1.33 for a counter that only counts whole
requests, a `sum` before a `rate` that turns one restart into a spike, a ratio that returns nothing because
one side has an extra label, a p90 that is the edge of a bucket. Interviewers probe exactly these. The lab
backfills two hours of hand-built series with exact values, so every result can be checked by hand, and
adds a live scrape to compare classic and native histograms against the true values.

## Mental model

```text
 instant vector   one sample per series at the evaluation time (newest within the 5-minute lookback)
 range vector     samples per series in (t - range, t]   <- left-open in Prometheus 3
 rate(x[r])       per-second increase over the range, reset-aware, extrapolated towards the range edges
 increase(x[r])   rate x range (so also extrapolated: not necessarily an integer)   irate: last two samples only
 order            rate per series first, then aggregate:  sum by (job) (rate(x[5m]))
 aggregation      sum/avg/max/count/topk ... by (labels) | without (labels)
 binary ops       match series with identical labels; on(...) / ignoring(...) choose the labels;
                  group_left/group_right allow many-to-one; duplicates on the "one" side are an error
 histograms       classic: one series per bucket (le), quantiles interpolated inside a bucket
                  native: one series, exponential buckets: fewer series, finer resolution, larger samples
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g4.sh` in `labs/14-slo-burn-rate`) writes two hours of
series with exact values, one sample every 15 seconds unless stated, backfills them into Prometheus v3.16.0
with `promtool tsdb create-blocks-from openmetrics`, and runs instant queries at chosen evaluation times
relative to the start of the data (T0). The last section starts a second Prometheus that scrapes the G3
exporter with native histograms enabled. Figures are from runs 4 and 5, which passed 7 of 7 checks each with
identical results; runs 1 to 3 were of earlier versions, and run 1 failed one check on a wrong expectation in the script (the lab page lists what they taught). Because the data is backfilled, it has no staleness markers: a series that
"stops" in the data simply has no more samples.

### rate, irate and increase (measured)

A counter that grows by 1 every 15 seconds, at T0+3000 (a sample exactly at the evaluation time):

| Expression | Result |
|---|---|
| `count_over_time(steady_total[1m])` | 4 |
| `rate(steady_total[1m])` | 0.0667 |
| `irate(steady_total[1m])` | 0.0667 |
| `increase(steady_total[1m])` | 4 |
| `rate(steady_total[5m])`, `increase(steady_total[5m])` | 0.0667, 20 |

A one-minute range held 4 samples, not 5: in Prometheus 3 ranges are left-open, so a sample exactly at the
left edge is excluded (Prometheus 2 included it). Those 4 samples span 45 seconds with 3 increments. `rate`
takes the increase between the first and last sample in the range (adding back any resets), extrapolates it
towards the range boundaries, never below zero for a counter, and divides by the range: here 3 over 45 s
extrapolated to 4 over 60 s. In the source code the extrapolation goes all the way to a boundary when the gap
to it is under 1.1 times the average sample interval, and otherwise by half an interval (from the
implementation, not the documentation).

The extrapolation shows when the counter moves less often than it is scraped. A counter that grows by 1
every 60 seconds, sampled every 15:

| Evaluation time | `increase(slow_total[1m])` | `increase(slow_total[1m] anchored)` |
|---|---|---|
| T0+3000 | 1.333 | 1 |
| T0+3015 | 1.333 | 1 |
| T0+3030 | 1.333 | 1 |
| T0+3045 | 0 | 1 |

`increase()` saw one increment within 45 seconds of samples and scaled it to 60: 1.333. A quarter of the
time the single increment fell outside the window: 0. The average is right; each value is not. Prometheus
3.x has `anchored` and `smoothed` range modifiers (enabled by default in 3.16): `anchored` uses the last
sample before the range as the starting point and does no extrapolation, so it returned whole numbers.

A counter scraped every 60 seconds: `rate(sparse_total[1m])` returned **nothing** (the left-open minute held
one sample, and a rate needs two), `rate(sparse_total[2m])` returned 1. The usual rule is a range of at least
four scrape intervals (Grafana's `$__rate_interval` is built on the same idea), so one missed scrape does not empty it.

### Counter resets, and why rate comes before sum (measured)

`reset_total{instance="a"}` restarted from 0 at T0+3600 while `{instance="b"}` kept counting; both grow by 10
every 15 seconds, so the true combined rate is 1.333 per second. At T0+3720:

| Expression | Result |
|---|---|
| `resets(reset_total[5m])` | a: 1, b: 0 |
| `sum(rate(reset_total[5m]))` | **1.298** |
| `rate(sum(reset_total)[5m:15s])` | **9.684** |

`rate` handles a reset per series: when a value drops, it assumes the counter restarted from zero. The
result was slightly low (1.298) because the 10 requests between the last sample before the restart and the
restart itself were never seen. Summing first destroyed that information: the sum dropped by about 2,400
when instance a restarted, `rate` over the subquery took the drop for a reset of the sum and added the whole
new value as an increase, giving 9.684, more than seven times the truth. So aggregate *after* `rate`:
`sum by (job) (rate(x[5m]))`. The same applies to recording rules: record per-series rates, then sums.

### A spike, irate, and graph resolution (measured)

`spiky_total` grows by 1 every 15 seconds, plus 300 in the 15 seconds before T0+5400:

| Expression | Result |
|---|---|
| `irate(spiky_total[1m])` at T0+5400 | 20.07 |
| `irate(spiky_total[1m])` at T0+5415 | 0.067 |
| `rate(spiky_total[5m])` at T0+5415 | 1.119 |
| Range query of `irate(spiky_total[1m])`, T0+5355 to T0+5895, step 60 s: maximum | **0.067** |
| The same with step 15 s: maximum | 20.07 |
| `max_over_time(irate(spiky_total[1m])[10m:15s])` at T0+5895 | 20.07 |

`irate` uses only the last two samples: very responsive, but the spike existed for exactly one evaluation.
A graph evaluates the expression once per step; with a 60-second step the evaluations fell at T0+5355,
5415, 5475 and so on, never at 5400, so the spike was **invisible**. `rate` over five minutes spread it into a
plateau: a range query of `rate(spiky_total[5m])` with a 60-second step read 1.119 at every step for the
five minutes after the spike. Use `rate` for graphs and alerts; if you need peaks, use a subquery at the
scrape interval with `max_over_time`, as in the last row.

### Vector matching (measured)

`http_errors_total` has a `code` label that `http_requests_total` lacks. At T0+3000:

| Expression | Result |
|---|---|
| `rate(http_errors_total[5m]) / rate(http_requests_total[5m])` | empty |
| `rate(http_errors_total{code="500"}[5m]) / ignoring(code) rate(http_requests_total[5m])` | 0.02 |
| `rate(http_errors_total[5m]) / ignoring(code) rate(http_requests_total[5m])` | error: "many-to-one matching must be explicit (group_left/group_right)" |
| `... / ignoring(code) group_left rate(http_requests_total[5m])` | code 500: 0.02; code 503: 0.01 |
| `sum by (job, instance) (rate(http_errors_total[5m])) / sum by (job, instance) (rate(http_requests_total[5m]))` | 0.03 |
| `rate(http_requests_total[5m]) * on (instance) group_left (version) build_info` | 6.667 with `version="1.2.3"` |
| The same at T0+6600, when `build_info` had versions 1.2.3 and 1.2.4 for the instance | error: "found duplicate series for the match group" |
| `... * on (instance) group_left (version) topk by (instance) (1, build_info)` at T0+6600 | one result, one version |

A binary operator matches series whose labels are identical, so the plain ratio silently returned nothing,
which is the worst failure: an alert built on it never fires. `ignoring` or `on` choose the matching labels;
`group_left` allows several left-hand series per right-hand one and keeps the extra labels; aggregating both
sides `by` the same labels is often simpler. The info-metric join (`* on (...) group_left (labels) info`)
copies labels such as `version` onto a metric, and fails whenever the "one" side has two series for a
matching key. In this backfilled data both versions simply overlapped for one instance. In a live server a
target that changes version in place marks the old series stale at the same scrape, and a rolling deploy
usually creates new instances, so the real causes are matching on labels coarser than the series (`on (job)`
or a deployment label), explicitly timestamped or federated series, and range or subquery windows that hold
both. Reducing the info side to one series per key, `topk by (instance) (1, build_info)`, made the join work
again; `max by (instance, version)` would not, since it still keeps one series per version.

### A ratio with no traffic (measured)

With no requests and no errors in the window, `rate(idle_errors_total[5m]) / rate(idle_requests_total[5m])`
returned **NaN** (0/0), and `(...) > 0.0144` returned nothing, because every comparison with NaN except `!=` is
false. An error-ratio alert is therefore silent when traffic stops, which is one more reason for the
`absent` and traffic checks in G2. `x != x` is true only for NaN, which is how to select it.

### Classic histogram quantiles (measured, exact data)

Instance i1 serves 250 requests per 15 seconds, all at 50 ms; i2 serves 25, all at 900 ms. Of 275 requests,
the fastest 90% (247.5) all come from i1, so the true p90 is 0.050 s. Buckets: 0.1, 0.25, 0.5, 1 s.

| Expression at T0+3000 | Result |
|---|---|
| `histogram_quantile(0.9, sum by (le) (rate(lat_seconds_bucket[5m])))` | **0.099** |
| `histogram_quantile(0.9, sum by (instance, le) (rate(lat_seconds_bucket[5m])))` | i1 0.090, i2 0.950 |
| `avg(histogram_quantile(0.9, sum by (instance, le) (rate(lat_seconds_bucket[5m]))))` | **0.52** |
| `histogram_quantile(0.9, sum(rate(lat_seconds_bucket[5m])))` | empty, with the warning "bucket label "le" is missing or has a malformed value" |
| `sum(rate(lat_seconds_sum[5m])) / sum(rate(lat_seconds_count[5m]))` (mean) | 0.127 |

Three ways to lie. Interpolation: `histogram_quantile` assumes requests are spread evenly inside a bucket, so
every request at 50 ms became "between 0 and 100 ms" and the p90 landed at 99 ms, twice the truth.
Averaging quantiles: the mean of the two instances' p90s, 0.52 s, describes no request at all; aggregate
the buckets (`sum by (le)`), then take the quantile. Dropping `le`: summing without `by (le)` removes the
label the function needs, and the query returned an empty result with only a PromQL warning, which most
dashboards and every alert rule ignore. The mean is a different statistic altogether. One more rule from the
functions documentation: when the quantile falls in the `+Inf` bucket, `histogram_quantile` returns the upper
bound of the highest finite bucket, so a p99 pinned exactly at the largest boundary means "somewhere above
it", not that value.

### Native histograms (measured, live scrape)

The exporter observed 100,000 latencies from a known distribution into one histogram with classic buckets
(0.1, 0.25, 0.5, 1) and a native bucket factor of 1.1; Prometheus scraped it with
`scrape_native_histograms: true` and `always_scrape_classic_histograms: true`, so both forms were stored:

| | Exact | Classic (5 bucket series) | Native (1 series, 35 populated buckets) |
|---|---|---|---|
| p50 | 0.1395 | 0.1597 | 0.1394 |
| p90 | 0.3752 | 0.3998 | 0.3748 |
| p99 | 0.4421 | 0.4900 | 0.4483 |
| Share under 0.3 s (`histogram_fraction`) | 0.8008 | 0.8004 | 0.8041 |

For this one seeded distribution the native histogram's quantiles were within 1.4% of the exact values,
and the four classic buckets were off by up to 14.5%; that classic error comes from having only four
buckets, not from classic histograms as such. The fraction under 300 ms was close for both. The classic
estimate came out right because of how the lab's distribution was built: the (0.25, 0.5] bucket holds 25% of
requests, unevenly, but exactly a fifth of them (5% of all) lies below 0.3, which is what linear
interpolation assumes; the native one was off by 0.4%. A native histogram is a single series whose buckets
grow exponentially, stored sparsely; the lab measured each populated bucket's upper bound at 1.0905
times its lower bound (a bucket factor of 1.1 in client_golang gives schema 3, 2^(1/8)), so the error of a
quantile is bounded by about half a bucket width, roughly ±4.5%, and the functions documentation notes that
native histograms with standard schemas interpolate exponentially within a bucket, which fits such
distributions better. Its queries need no `le` (`histogram_quantile(0.9, rate(x[5m]))`). Costs and caveats
from the documentation: the client library and the scrape must use a format that carries them (the protobuf
format, negotiated when `scrape_native_histograms` is on); each sample carries all its populated buckets (35
here), so samples are much larger than one float; and dashboards and recording rules written for `_bucket`
series need updating. `convert_classic_histograms_to_nhcb` can store classic histograms as native histograms
with custom buckets, which saves series but not resolution.

### Other tools worth knowing (documentation)

- **Subqueries** `expr[range:resolution]` evaluate an instant expression at steps and return a range
  vector, as in the spike example; they are expensive, so prefer recording rules for anything repeated.
- **`offset 1w`** compares with the past (week-over-week); **`@ <timestamp>`**, `@ start()` and `@ end()` pin
  the evaluation time of a selector, useful for "top 10 at the end of the range" in graphs.
- **`absent(x)` and `absent_over_time(x[5m])`** turn a missing series into an alertable 1 (G2).
- **`or vector(0)`** fills an empty result so a sum shows 0 instead of nothing; use deliberately, since it also
  hides missing data.
- **`label_replace`** and **`label_join`** fix labels so that two sides can match.
- **`predict_linear(node_filesystem_avail_bytes[6h], 4 * 3600) < 0`** is the classic "disk full in four hours"
  alert; **`deriv`** is the slope of a gauge; **`changes`** and **`resets`** count value changes and counter
  resets; **`topk by (label) (k, x)`** keeps the top k per group.
- **Newer and experimental (3.x, documentation):** PromQL warnings and infos returned with results (as above);
  `info()` for info-metric joins and `fill()` modifiers for binary operators behind feature flags; start
  timestamps (`created-timestamp-zero-ingestion`, `use-start-timestamps`) so the first increment of a new
  counter is not lost.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g4.sh          # under a minute; needs Docker and Python; builds on the G3 exporter image
KEEP=1 bash labs/14-slo-burn-rate/run-g4.sh   # keep the backfilled Prometheus on :9096 and the live one on :9097
```

Every query in the tables above ran as an instant query through `/api/v1/query?query=...&time=T`, plus two
range queries through `/api/v1/query_range` with steps of 60 and 15 seconds.

Break-it exercises (predict first):

1. Query `increase(slow_total[1m] smoothed)` at the four times. What does it need that alert rules do not
   have, according to the documentation?
2. Make instance i2 serve 250 requests too. What does the p90 become, and is it right?
3. Replace `group_left (version) build_info` with `group_left (version) max by (instance, version) (build_info)`.
   Does the deploy-time failure go away? Why or why not?
4. Graph `rate(spiky_total[1m])` with a 60-second step. Is the spike visible?
5. Add a bucket at 0.05 to the classic histogram data. What does the global p90 become?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Huge spikes after restarts | `rate` of a `sum`, or `sum` of counters graphed raw | Spikes align with pod restarts | `sum(rate(...))`; record per-series rates first |
| Ratio or alert returns nothing | Labels differ between the sides | Each side alone has results | `on`/`ignoring`, or aggregate both sides by the same labels |
| "many-to-one matching must be explicit" | Several series on one side per match | Error in the UI or rule evaluation | `group_left`/`group_right`, or aggregate |
| "found duplicate series for the match group" during deploys | Two `build_info` series per instance | Error only during rollouts | Reduce the info metric first, or match on more labels |
| `increase()` shows fractions, or 0 on a slow counter | Extrapolation over the samples in the range | Small range relative to the scrape interval | Longer ranges; `anchored` where exact differences matter |
| Empty `rate()` panels | Range shorter than two scrape intervals | Scrape interval versus range | Range at least four scrape intervals (`$__rate_interval`) |
| Graph misses incidents seen in alerts | Step larger than the spike; `irate` | Different results at different zoom levels | `rate`, or `max_over_time` subqueries |
| Error-ratio alert silent at zero traffic | 0/0 is NaN, comparisons with NaN are false | Ratio shows NaN | Traffic and `absent` checks alongside |
| p99 looks like a bucket boundary | Interpolation in a wide bucket | Few buckets around the value | Buckets near thresholds, native histograms |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| `rate` | Stable, averages noise | Smooths spikes; extrapolated |
| `irate` | Responsive | Depends on the step; misses or exaggerates spikes |
| `increase` | Readable totals | Extrapolated, not necessarily integers |
| `anchored` / `smoothed` | Exact differences / better edge estimates | Newer; `smoothed` needs future samples (documentation) |
| Classic histograms | Universal support, aggregatable | One series per bucket, interpolation error |
| Native histograms | Fine resolution in one series | Larger samples, protobuf scrape, tooling changes |
| Summaries (client quantiles) | Accurate per instance within the configured error and window | Cannot be aggregated across instances |
| Subqueries | Flexible | Expensive; prefer recording rules |

## Production concerns

- **Recording rules** for every expression used by alerts and popular dashboards, named `level:metric:operations`
  (for example `job:http_requests:rate5m`), with rates recorded before aggregation.
- **Review alert expressions for empty results:** test them with `promtool test rules` against data where the
  labels differ, the traffic is zero and the series is missing (G2).
- **Rate windows:** at least four scrape intervals, consistent across a team's dashboards and rules.
- **Plan the move to native histograms** per service: client library support, scrape protocol, and the
  queries and dashboards that use `_bucket`.

## Common misconceptions

- **"`increase()` counts events."** It returned 1.333 and 0 for a counter that only ever grows by whole
  numbers.
- **"A p99 at exactly the top bucket boundary is the p99."** It means the quantile is in `+Inf`: somewhere
  above.
- **"`sum` then `rate` is the same as `rate` then `sum`."** One restart turned 1.3 per second into 9.7.
- **"`irate` is a more precise `rate`."** It showed a spike for one evaluation, and a 60-second graph step
  missed it entirely.
- **"A query that returns nothing means zero."** Mismatched labels, NaN comparisons and dropped `le` labels all
  returned nothing (the last with only a warning).
- **"The p90 of the service is the average of the instances' p90s."** That gave 0.52 s for a true 0.050 s.

## Interview section

### Say it out loud (about 60 seconds)

> `rate` is the per-second increase of a counter over a range, handling resets per series and extrapolating
> to the range edges; `increase` is the same times the range, so it is not an integer: in a lab a counter
> that grows one at a time gave 1.33 and 0 over one minute, and Prometheus 3's `anchored` modifier gave whole
> numbers. `irate` uses only the last two samples, so it is responsive but a 60-second graph step missed a spike
> completely. Ranges should cover at least four scrapes; with one sample a rate is empty. Always rate first,
> then sum: summing first turned one pod restart into a rate seven times too high. Binary operators need
> identical labels, so a ratio with an extra label on one side returns nothing; `ignoring`, `on` and
> `group_left` fix it, and an info join fails during deploys when two versions exist. Histogram quantiles
> interpolate inside buckets, so a true 50 ms read as 99 ms, and averaging per-instance quantiles is
> meaningless; native histograms, one series with exponential buckets, were within 1.4% of the truth where
> four classic buckets were off by 14%.

### Fundamental

**Q1. `rate` versus `irate` versus `increase`?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Counter functions and their edge cases.

**Strong answer.** All three handle counter resets. `rate(x[5m])` is the average per-second increase over the
samples in the range, extrapolated towards the range edges; it is what alerts and recording rules use.
`increase(x[5m])` is `rate` times the range, so it is extrapolated too and not necessarily an integer: in a lab, a counter growing by one
per minute gave 1.333 or 0 over one minute; Prometheus 3's `anchored` modifier gives exact differences.
`irate(x[5m])` uses only the last two samples in the range, so it follows fast changes but is noisy and
depends on the graph step: a 60-second step missed a spike that a 15-second step showed at 20 per second.
Ranges must hold at least two samples, and four scrape intervals is the safe minimum.

**Follow-ups.** *Why is the 1-minute window 4 samples, not 5, at 15 s scrapes?* Ranges are left-open in
Prometheus 3. *`rate` on a gauge?* Meaningless; use `deriv` or `delta`.

</details>

**Q2. Why must `rate` come before `sum`?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Counter resets and aggregation order.

**Strong answer.** `rate` detects resets per series: a value that drops means the process restarted from
zero. Once you sum several counters, a restart of one shows up as a drop in the sum, which `rate` reads as
a reset of the whole sum and adds the entire new total as an increase. In a lab, one instance restarting
turned a true 1.33 per second into 9.68 with `rate(sum(...))`, while `sum(rate(...))` gave 1.30, slightly low
only because requests between the last sample and the restart are never seen. So: `sum by (job)
(rate(x[5m]))`, and recording rules record per-series rates before aggregating.

**Follow-ups.** *Is `sum(increase())` fine?* Yes, the same order. *What about `max` across instances?* Also
after `rate`.

</details>

### Senior

**Q3. How do histogram quantiles lie?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Understanding of histogram_quantile.

**Strong answer.** Four ways. Interpolation: within a bucket, requests are assumed evenly spread, so in a lab
every request at 50 ms became "somewhere up to 100 ms" and the p90 read 99 ms. Bucket layout: the answer can
only be as good as the buckets around it; a p99 between 0.5 and 1 s is a guess in that range, and a quantile
in the `+Inf` bucket is reported as the highest finite boundary, so it hides how slow the tail is. Aggregation:
quantiles cannot be averaged; the mean of two instances' p90s gave 0.52 s for a true 0.050 s. Correct
aggregation sums the bucket rates `by (le)` first; forgetting `le` returned nothing but a warning. For SLOs prefer the
fraction of requests under a threshold, with a bucket at the threshold (G1).

**Follow-ups.** *Summaries?* Accurate per instance within their configured error, impossible to aggregate. *How do you choose buckets?*
Around the SLO thresholds and the expected range.

</details>

**Q4. How do native histograms help, and what do they cost?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Current Prometheus features and their trade-offs.

**Strong answer.** A native histogram is one series with sparse, exponentially growing buckets, instead of
one series per fixed bucket. In a lab with 100,000 observations from one distribution, its p50, p90 and p99
were within 1.4% of the exact values, while four classic buckets were off by up to 14.5%; it stored 35
populated buckets, each about 9% wider than the last, in one series against five series for the classic
form, so the quantile error is bounded by about half a bucket width. Queries need no `le`. Costs: client
library support, the protobuf scrape format (`scrape_native_histograms`), larger samples (each carries all
its buckets), and rewriting dashboards and rules that use `_bucket`; during migration both forms can be
scraped, which adds the classic series back.

**Follow-ups.** *Can old classic histograms benefit?* `convert_classic_histograms_to_nhcb` stores them as
native histograms with custom buckets: fewer series, same resolution. *Federation and remote write?*
Check every hop supports them.

</details>

### Staff

**Q5. Your organisation's alerts are written by many teams. How do you keep PromQL from failing silently?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Making query correctness a property of the platform.

**Strong answer.** Most PromQL failures are silent: mismatched labels, NaN at zero traffic, dropped `le`,
missing series all return nothing, and nothing never fires. So: shared recording rules for the common
building blocks (per-series rates, then aggregates, named by convention), so teams compose tested pieces;
`promtool test rules` in CI for every alert, with cases for normal traffic, the incident it must catch,
zero traffic and a missing series; a linter such as Pint in CI to catch selectors that match no series and
expensive queries; `absent()` companions generated with SLO alerts; standard rate windows tied to the scrape
interval; and reviews of the queries behind dashboards that people make decisions from. Version the rules
in Git and deploy them like code.

**Follow-ups.** *How do you find existing broken alerts?* Query each alert expression's selectors for
series; rules that have never been in pending state are suspects. *Cost control?* Rule evaluation duration
per group, query limits.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Ranges | left-open in Prometheus 3: 1 m at 15 s scrapes = 4 samples (measured) |
| `increase` | extrapolated: 1.333 and 0 for a +1-per-minute counter; `anchored` gave 1 (measured) |
| Too few samples | `rate(x[1m])` at 60 s scrapes: empty; use at least 4 scrape intervals |
| Order | `sum(rate())` 1.30 (true 1.33); `rate(sum())` 9.68 after one restart (measured) |
| `irate` | spike visible at 15 s step (20.07/s), invisible at 60 s (0.067) (measured) |
| Matching | extra label: empty; many-to-one needs `group_left`; duplicate "one" side: error (measured) |
| No traffic | 0/0 = NaN; `NaN > x` is false; `x != x` selects NaN |
| Classic quantiles | true p90 0.050 s read 0.099; average of p90s 0.52; no `le`: empty (measured) |
| Native histograms | within 1.4% of exact vs classic 14.5% off; 1 series, 35 buckets (measured) |

## Self-check

<details markdown="1"><summary>1. Why did increase(slow_total[1m]) return 1.333 three times and 0 once?</summary>

The counter grows by 1 every 60 s; a one-minute range of 15-second samples covers 45 s between its first
and last sample. When the increment was inside, `increase` extrapolated 1 over 45 s to 1.333 over 60 s; when
it fell just outside the left-open range, the samples showed no change: 0.

</details>

<details markdown="1"><summary>2. Where did 9.684 come from in rate(sum(reset_total)[5m:15s])?</summary>

When instance a restarted, the sum dropped by about 2,400. `rate` treated the drop as a counter reset of the
sum and counted the sum's whole new value as an increase within the window, inflating the rate.

</details>

<details markdown="1"><summary>3. Why did the 60-second graph show no spike?</summary>

`irate` reflected the burst only at the evaluation exactly at T0+5400; the 60-second steps fell at 5355,
5415 and so on, and at each of those the last two samples showed the normal increase.

</details>

<details markdown="1"><summary>4. Why did the info join fail at T0+6600?</summary>

`build_info` had two series for `instance="i1"` (versions 1.2.3 and 1.2.4), so the "one" side of the
many-to-one match had duplicates for the match group, which PromQL refuses.

</details>

<details markdown="1"><summary>5. Why was the classic p90 0.099 s when every fast request took exactly 0.050 s?</summary>

`histogram_quantile` only knows the bucket counts. The 90th percentile is the 247.5th of 275 requests, which
falls in the 0 to 0.1 s bucket holding 250; linear interpolation put it at 247.5/250 of the way through the
bucket, 0.099 s.

</details>

## Sources

- Prometheus documentation: querying basics (range selectors, left-open ranges, `anchored` and `smoothed`,
  staleness, subqueries, `offset`, `@`); functions (`rate`, `irate`, `increase`, `histogram_quantile`,
  `histogram_fraction`, `absent_over_time`); operators (vector matching, `group_left`); native histograms;
  configuration (`scrape_native_histograms`, `always_scrape_classic_histograms`,
  `convert_classic_histograms_to_nhcb`); recording rule naming.
  <https://prometheus.io/docs/prometheus/latest/querying/basics/>,
  <https://prometheus.io/docs/prometheus/latest/querying/functions/>,
  <https://prometheus.io/docs/prometheus/latest/querying/operators/>,
  <https://prometheus.io/docs/specs/native_histograms/>,
  <https://prometheus.io/docs/prometheus/latest/configuration/configuration/>,
  <https://prometheus.io/docs/practices/rules/>
- Prometheus 3.0 migration guide (range selector change). <https://prometheus.io/docs/prometheus/latest/migration/>
- Pint (Prometheus rule linter). <https://github.com/cloudflare/pint>
- client_golang native histogram options (`NativeHistogramBucketFactor`).
  <https://pkg.go.dev/github.com/prometheus/client_golang/prometheus#HistogramOpts>
