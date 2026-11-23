# G2 Burn-rate alerting

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G1](01-slis-slos-error-budgets.md) (SLIs, error budgets, burn rate), PromQL `rate()`.
Alert design and on-call health in general are G10.

**Progress**

- [ ] I can derive the burn-rate thresholds (14.4x, 6x, 1x) from a budget fraction and a window
- [ ] I can explain why each alert uses a long and a short window, and what each window buys
- [ ] I can predict detection time and budget spent for fast and slow incidents
- [ ] I can say what multi-window alerts miss, especially for low-traffic services
- [ ] I can unit-test an alert rule with promtool
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Threshold alerts on error rate are noisy or late: too tight and they fire on background noise; too loose
and a slow leak spends the month's budget before anyone notices. Burn-rate alerts tie paging to the SLO:
page when the budget is being spent fast enough that waiting would be expensive, open a ticket when it is
spent slowly. Interviewers ask "why does a 14.4x burn over one hour page?", "why two windows?" and "what
does this miss for low-traffic services?". The lab replays seven days of synthetic traffic with incidents
of different speeds through a real Prometheus and measures when each alert expression becomes true, how
much budget is gone by then, and how long it stays true after the incident ends.

## Mental model

```text
 burn rate      b = error ratio / (1 - SLO)        b = 1 spends the 30-day budget in 30 days
 threshold      alert if the window spent fraction f of the budget:  b = f x (30 days / window)
                2% in 1 h -> 14.4x       5% in 6 h -> 6x       10% in 3 d -> 1x  (10% in 1 d -> 3x is also common)
 detection      time for the long window's average to reach the threshold:
                about window x (threshold - background) / (burn - background)
 two windows    long window: enough evidence (significant spend, noise averaged out)
                short window (1/12 of it): the problem is still happening, so the alert stops soon after a fix
 page           (1h > 14.4 and 5m > 14.4)  or  (6h > 6 and 30m > 6)
 ticket         (3d > 1 and 6h > 1)        often with (1d > 3 and 2h > 3)
 misses         very low traffic (one error is a huge ratio); burns below 1x; what the SLI cannot see; missing series
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g1.sh` in `labs/14-slo-burn-rate`) generated
seven days of counters at one sample a minute, each sample holding the requests of the minute before it,
for eight scenarios with three random seeds each. Every scenario has 10 requests a second with 0.05%
background errors (half the 99.9% budget, Poisson noise), and incidents start at day 4: no incident
(baseline), a 10-minute outage (100% errors, 1000x), 2 hours at 2% (20x), 12 hours at 0.7% (7x), 2 days at
0.2% (2x), a one-minute blip of 100% errors, a 30-minute gap with no samples, and a low-traffic service
with about 10 requests an hour and one failed request. It backfilled them into Prometheus v3.16.0 and
evaluated each alert expression with range queries at one-minute steps. A range query gives an expression's
value at each step exactly as an instant query would; the lab checked that against promtool's rule engine
on a slice of the same samples (same minutes, below). What it does not exercise is alert state beyond
`for:` (tested separately), evaluation intervals offset from scrapes, and Alertmanager's grouping and
notification, so "true" here means "the alert would be firing", not "a person was paged". Figures are from
runs 7 and 8, which passed 5 of 5 checks each; because the data is seeded, both runs gave identical
figures, and the ranges are across the three seeds. Runs 1 to 6 were of earlier versions; the lab page
lists them.

### The thresholds, derived

A window that spends fraction f of a 30-day budget burns at `f x (30 days / window)`. Table 5-8 of the SRE
workbook's "Alerting on SLOs" chapter recommends, for a 99.9% SLO:

| Severity | Long window | Short window | Burn rate | Budget spent in the long window |
|---|---|---|---|---|
| Page | 1 h | 5 m | 14.4x | 2% |
| Page | 6 h | 30 m | 6x | 5% |
| Ticket | 3 d | 6 h | 1x | 10% |

The chapter's example Prometheus rule, and tools such as Sloth by default, add a fourth: 1 d with 2 h at 3x
(10% in a day) as a ticket. "14.4x over an hour" is therefore "an hour like this one spends 2% of the
month's budget". Two limits follow from the arithmetic (computed in the lab): the highest possible burn is
`1 / (1 - SLO)`, so a 14.4x threshold can never fire for an SLO below 93.06%; and at 99.999% a total outage
spends the whole 30-day budget in 26 seconds, faster than any of these windows can react, which the
workbook discusses under extreme availability goals.

### What each expression did (measured, three seeds)

| Expression | Baseline, 6 days | 10 min at 1000x | 2 h at 20x | 12 h at 7x | 2 d at 2x |
|---|---|---|---|---|---|
| Naive: 5 m error ratio above 0.1% | **388 to 422 separate firing episodes** on noise | already firing on noise before onset | same | same | same |
| Naive: 1 h error ratio above 0.1% | 0 | 1 min; true until 59 min after | 2 min (0.08 to 0.12% spent) | 3 to 9 min | 22 to 28 min (0.10 to 0.11%) |
| Single window: 1 h above 14.4x | 0 | 1 min; true until **59 min** after | 40 to 43 min (1.93 to 2.02%); until 14 to 18 min after | never | never |
| Two windows: 1 h and 5 m above 14.4x | 0 | 1 min; true until **4 min** after | 40 to 43 min; until 1 to 2 min after; 1 to 3 episodes | never | never |
| Page set | 0 | 1 min (2.15 to 2.47% spent); until 29 min after | 40 to 43 min (1.93 to 2.02%) | 294 to 321 min (4.89 to 4.95%); **4 to 13 episodes** | never |
| Ticket set (with the 1 d/3x pair) | 0 | 2 to 3 min | 108 to 114 min | 320 to 360 min | 1,443 to 1,446 min (6.53 to 6.78%) |

"Spent" is the incident's errors from onset to the first true evaluation, as a share of the 30-day budget
(25,920 failed requests at 10 rps); note that the 0.05% background alone spends half the budget every
month. Reading the table:

- **The naive 5-minute threshold fires on noise.** With background errors at half the budget, a 5-minute
  window of about 3,000 requests often holds a random burst above 0.1%: 388 to 422 separate episodes in six
  days without an incident. That count depends on traffic: at 1,000 requests a second the same noise would
  rarely cross. The workbook's long windows average it out: none of the burn-rate expressions was ever true
  without an incident. That is a statement about Poisson noise; real noise is burstier, and the next
  section shows a single bad minute does page.
- **The naive 1-hour threshold catches everything, slowly and too eagerly.** No false positives, but it
  fired 22 to 28 minutes into the 2x leak that the budget could absorb for two weeks, and stayed true for
  59 minutes after a 10-minute outage: precision without the burn-rate notion of cost.
- **Detection follows the formula.** For the 20x incident on the 1 h/14.4x rule, `60 min x (14.4 - 0.5) /
  (20 - 0.5)` is 42.8 minutes (measured 40 to 43); for the 7x incident on the 6 h/6x rule, `360 x 5.5 /
  6.5` is 304.6 minutes (measured 294 to 321). The budget spent at that moment is then about the design
  fraction by construction (1.93 to 2.02% for the 2% rule, 4.89 to 4.95% for the 5% rule); the ticket
  set's 6.5 to 6.8% for the 2x leak is below the 10% design point because the 3-day window also held days
  of background.
- **The short window decides when it stops, and can make it flap.** After the 10-minute outage the 1-hour
  window alone stayed true for 59 minutes because the outage stayed inside the hour; with the 5-minute
  window it stopped 4 minutes after the outage. The price: when the burn is only a little above a
  threshold, the short window crosses back and forth on noise. During the 12-hour 7x incident the 6 h/30 m
  pair was true in 4 to 13 separate episodes. Alertmanager's grouping or `keep_firing_for` on the rule
  absorbs that; without them the on-call phone rings repeatedly.
- **The short window never makes detection earlier.** Adding a condition with `and` can only delay; here
  it changed nothing (1 and 40 to 43 minutes with or without it).
- **Slow burns are tickets.** The 2x incident never paged; the ticket set saw it after about a day.
- **Resolution.** With one sample a minute, every rule needed at least one sample after onset (the lab's
  "1 min"); a real pipeline adds the scrape interval, the evaluation interval and Alertmanager's
  `group_wait`. At 1000x every minute of delay costs about 2.3% of the budget (2.15 to 2.47% was gone at
  the first evaluation).

### The edges: a blip, a gap, and low traffic (measured)

| Case (seed 1) | Result |
|---|---|
| One minute of 100% errors | the page set was true from minute 1 to minute 4 after it: a single bad minute pages, by design (a 1000x minute spends 2.3% of the budget) |
| No samples for 30 minutes | the 5 m burn expression returned values for only 43 of 70 minutes, i.e. it went **empty** during the gap, so no burn alert can fire; `absent_over_time(http_requests_total{...}[5m])` returned 1 from minute 4 to 29 |
| About 10 requests an hour, one failed | 1 h burn peaked at **123x**; the page set was true for 29 minutes |
| The same with `and on (scenario, seed) (sum by (scenario, seed) (increase(...code="500"[1h])) > 5)` | true for 0 minutes |
| The same guard without matching labels (`and sum(increase(...)) > 5`) | returned **no series at all**: the alert silently disabled itself |

The gap is the quiet failure of all metric alerting: when the scrape breaks or the service disappears,
ratios are empty and burn-rate rules evaluate to nothing, so every SLO needs an `absent()` or
`absent_over_time()` companion and a dead-man's switch for the alerting pipeline itself (G10). Low-traffic
services make ratios meaningless: one error among a handful of requests is a huge burn. The workbook's
options are to generate artificial traffic, combine small services into one monitored service, change the
service or infrastructure so one failure matters less, or lower the SLO or lengthen the window. A common
practice that is not in the workbook is a minimum-count guard like the one above, which must match labels
on both sides of `and`.

### Testing the rule (measured, promtool)

`promtool test rules` runs the real rule manager over input series and asserts which alerts are firing at
given times. The lab wrote a recording-rule and alert pair (1 h and 5 m error ratio above 14.4x the
budget) with and without `for: 2m`, fed it 600 requests a minute with every request failing from minute 61,
and found the first firing minute by testing each minute:

| Test | Result (runs 7 and 8) |
|---|---|
| Without `for:` | first fired at minute 61; a test expecting no alert at minute 60 passed |
| With `for: 2m` | first fired at minute 63 |
| A test expecting the `for: 2m` alert at minute 62 | `FAILED`, as it should |
| Cross-check: the two-window expression on 101 minutes of the outage scenario's own samples | the rule engine fired from 1 to 13 minutes after onset, exactly the minutes the range queries reported |

That is how alert rules belong in CI: the expressions, thresholds and `for:` durations are tested against
the incidents they must catch and the noise they must not, so a refactor of recording rules or labels
cannot silently break paging. `for:` adds its own delay on top of the windows; the workbook does not
recommend durations for its burn-rate rules, and `keep_firing_for` is the newer way to hold an alert
through brief dips.

### Making it real in Prometheus and Alertmanager (documentation)

- **Recording rules** compute each window's error ratio once (`slo:error_ratio:rate5m`, `...rate30m`,
  `...rate1h`, `...rate2h`, `...rate6h`, `...rate1d`, `...rate3d`), so the alert expressions stay cheap;
  3-day windows over raw series are expensive. Sloth and Pyrra generate the rules and alerts from an SLO
  definition; Pyrra's defaults differ from the workbook table (its windows scale with the SLO window and
  its alerts carry `for:` durations), so read what a generator emits.
- **Alertmanager:** route `severity: page` to the on-call rotation and `ticket` to a queue; group by SLO so
  the two page pairs and repeated firings arrive as one notification; use `inhibit_rules` so a page
  suppresses the ticket for the same SLO, and an upstream outage suppresses its dependants; tune
  `group_wait`, `group_interval` and `repeat_interval`. Every alert carries the SLO, the current burn
  rate, and links to the dashboard and runbook.
- **Latency SLOs** use the same pattern on the slow-request ratio, which needs a bucket at the threshold
  (G1): `(sum(rate(req_seconds_count[1h])) - sum(rate(req_seconds_bucket{le="0.3"}[1h]))) /
  sum(rate(req_seconds_count[1h])) > 14.4 * 0.001`, and the same with `[5m]`.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g1.sh          # about 2 minutes
KEEP=1 bash labs/14-slo-burn-rate/run-g1.sh   # keep Prometheus with the seven days of data on :9093
```

What the lab ran:

```promql
((sum by (scenario, seed) (rate(http_requests_total{code="500"}[1h])) / sum by (scenario, seed) (rate(http_requests_total[1h]))) / 0.001) > 14.4
  and
((sum by (scenario, seed) (rate(http_requests_total{code="500"}[5m])) / sum by (scenario, seed) (rate(http_requests_total[5m]))) / 0.001) > 14.4
absent_over_time(http_requests_total{scenario="gap",seed="1"}[5m])
```

```bash
promtool tsdb create-blocks-from openmetrics data.om tsdb/                  # backfill
promtool test rules t-FastBurn-63-fire.yml                                 # one test per minute and expectation
# range queries through the HTTP API (the lab's q.py): /api/v1/query_range?query=...&start=...&end=...&step=60
```

Break-it exercises (predict first):

1. Raise the background error rate to 0.09%. Which expressions start firing on noise?
2. Add `keep_firing_for: 10m` to the page rule. How many episodes does the 7x incident produce now?
3. Change the 2-hour incident to 1%. Which rule catches it, and when, by the detection formula?
4. Generate the baseline at 1,000 requests a second. How many naive 5-minute episodes remain?
5. Shorten the short windows to 1 minute. With one sample a minute, what does `rate(...[1m])` return?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Pages at night that resolve themselves | Short-window or naive threshold on noisy ratios | Alert history; long-window burn low | Multi-window burn-rate rules |
| The same incident pages again and again | Short window hovering near the threshold | Many short firing episodes | Alertmanager grouping, `keep_firing_for`, `repeat_interval` |
| A slow leak spent the budget without an alert | Only fast-burn rules | Budget graph falling steadily | Ticket rules on 1 d and 3 d windows |
| Alert keeps firing after the fix | Only a long window | Long-window burn still above threshold | Add the short window |
| No alert during an outage of the metrics pipeline | Series missing, ratios empty | `up == 0`; empty expressions | `absent_over_time` companions; dead-man's switch |
| Single errors page a low-traffic service | Tiny denominators | Requests per hour in the alert | Artificial traffic, grouping, a label-matched minimum-count guard |
| A guard silently disabled the alert | `and` without matching labels returns nothing | The rule never has series | `on (...)` or the same `by (...)` on both sides; test it |
| Alert evaluation slow or expensive | Long-range `rate()` over raw series in every rule | Rule evaluation duration | Recording rules per window |
| Refactored rules, paging silently broken | Untested expressions | No alert during a real incident | `promtool test rules` in CI |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Naive 5 m threshold | Trivial, fast | Fires on noise at moderate traffic |
| Naive 1 h threshold | Few false positives | Pages for slow leaks; slow to stop |
| Single long burn window | Tied to budget | Slow to stop |
| Multi-window, multi-burn-rate | Precise, tied to budget, stops quickly | More rules; can flap near thresholds |
| Paging on burn, ticketing slow burns | Urgency matches cost | Slow burns rely on ticket follow-up |
| `for:` or `keep_firing_for` | Damp flapping | Delay, or alerts that outlive the problem |
| Generated rules (Sloth, Pyrra) | Consistent across services | Their defaults may differ from the workbook |

## Production concerns

- **Generate SLO rules from one definition** per service so every team uses the same windows and
  thresholds; review what the generator emits.
- **Test alert rules in CI** with `promtool test rules`: an incident that must page, noise that must not,
  and a missing-series case.
- **Route and group in Alertmanager:** pages only for fast burns, tickets for slow ones, grouping by SLO,
  inhibition of tickets by pages and of dependants by upstream outages.
- **Watch the watcher:** `absent_over_time` per SLO and a dead-man's switch for the whole pipeline.
- **Low-traffic services** get artificial traffic, grouping or label-matched minimum counts before they
  get paging.

## Common misconceptions

- **"Alert when the error rate is above the SLO."** On a 5-minute window that fired 388 to 422 times in six
  days of normal traffic at 10 requests a second.
- **"14.4x is an arbitrary number."** It is 2% of a 30-day budget in one hour.
- **"The short window detects faster."** It can only delay detection; what it buys is an alert that stops
  4 minutes after an outage instead of 59.
- **"Burn-rate alerts catch everything."** The 2x leak never paged, a gap in the data made every ratio
  empty, and one error in a quiet hour looked like a 123x burn.
- **"Multi-window alerts never flap."** The 6 h/30 m pair was true in up to 13 separate episodes during a 7x
  incident.

## Interview section

### Say it out loud (about 60 seconds)

> Burn rate is the error ratio over the budget, so 1x spends a 30-day budget in 30 days. I page when an hour
> spends 2% of the budget, 14.4x, or six hours spend 5%, 6x, and open a ticket for 10% over three days, 1x,
> often also over one day at 3x. Each alert has a long window for evidence and a short one, a twelfth as
> long, to show it is still happening. In a lab replaying seven days of traffic, a naive five-minute
> threshold fired hundreds of times on background noise, while the burn-rate expressions were never true
> without an incident; a 20x incident was caught after about 40 minutes with 2% spent, a 7x one after five
> hours with 5% spent, and a 2x leak only raised a ticket after a day. The short window made the outage
> alert stop four minutes after the fix instead of an hour, at the price of some flapping near the
> threshold, which Alertmanager grouping absorbs. The gaps: low-traffic services, where one error looked
> like a 123x burn, and missing data, which makes every ratio empty, so I add absent checks and test every
> rule with promtool.

### Fundamental

**Q1. Why does a 14.4x burn over one hour page?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The arithmetic behind the threshold.

**Strong answer.** Burn rate is the error ratio over the budgeted ratio, so 1x spends a 30-day budget in
30 days. A window of length w at burn b spends `b x w / 30 days` of the budget. One hour at 14.4x spends
`14.4 / 720 = 2%`: fifty hours like it would spend the month. Paging at 2% catches fast incidents while most
of the budget is intact; in a lab, a 20x incident crossed it after 40 to 43 minutes, as `60 x (14.4 - 0.5) /
(20 - 0.5)` predicts, with 1.93 to 2.02% spent. The same logic gives 6x over 6 hours (5%) and 1x over three
days (10%).

**Follow-ups.** *Different SLO?* The thresholds still mean the same budget fractions, but the highest
possible burn is `1/(1 - SLO)`, so below 93.06% a 14.4x burn cannot happen, and at 99.999% a full outage
spends the month in 26 seconds. *What is 1000x?* A total outage at 99.9%: about 2.3% of the budget a minute.

</details>

**Q2. Why two windows?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Precision versus reset time.

**Strong answer.** The long window provides evidence: enough budget has been spent to be worth a human,
and noise averages out (a naive 5-minute threshold fired 388 to 422 times in six days of normal traffic in
a lab; the burn-rate expressions never did). But a long window stays true after the fix, because the bad
period stays inside it: after a 10-minute outage the 1-hour rule alone stayed true for 59 minutes. The short
window, a twelfth of the long one, requires that the burn is still happening, so the alert stopped 4
minutes after the outage. The workbook cites the same effect for its single-window example.

**Follow-ups.** *Does the short window detect faster?* No: an extra `and` condition can only delay; here it
changed nothing. *Any downside?* Near the threshold it flaps: the 6 h/30 m pair was true in up to 13
episodes during a 7x incident, which Alertmanager grouping or `keep_firing_for` absorbs.

</details>

### Senior

**Q3. What does a multi-window, multi-burn-rate setup miss?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Limits of ratio-based alerting.

**Strong answer.** Low-traffic services: one failed request among a handful is a huge ratio; in a lab it read
as a 123x burn and the page set was true for 29 minutes. The workbook's options are artificial traffic,
combining services, changing the service so one failure matters less, or a lower SLO or longer window; a
label-matched minimum-count guard is a common practice too (without matching labels it silently disabled
the alert in the lab). Missing data: during a 30-minute gap the burn expression was simply empty, so it
cannot fire; add `absent_over_time` and a dead-man's switch. Slow burns between the ticket and page
thresholds are tickets by design (a 2x leak raised one after a day). And anything the SLI does not measure,
such as failures before the load balancer.

**Follow-ups.** *Bursty errors?* A single minute of 100% errors paged for four minutes, by design, because it
spent 2.3% of the budget. *Latency SLOs?* The same rules on the slow-request ratio, with a bucket at the
threshold.

</details>

**Q4. How would you test that your alert rules actually work?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Alerts as code.

**Strong answer.** Unit tests with `promtool test rules` in CI: input series for normal traffic and each
incident shape, assertions about which alerts fire when. In a lab, testing each minute found a rule firing
at minute 61 without `for:` and 63 with `for: 2m`, and a test expecting it at 62 failed. Add tests for noise
that must not page and for missing series. Replay history: backfill synthetic or real data into a
Prometheus TSDB and evaluate the expressions with range queries across many incident shapes; the lab
checked that this gives exactly the minutes the rule engine fires on. Then a game day that injects errors
and confirms a person is paged through Alertmanager.

**Follow-ups.** *What breaks most often?* Renamed recording rules or labels, so expressions evaluate to
nothing, and `and` without matching labels. *Who owns the tests?* The service team, with the SLO
definition.

</details>

### Staff

**Q5. You run 200 services. Design SLO-based alerting for all of them.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Standardisation, scale and humane on-call.

**Strong answer.** One SLO definition per service (journey, SLI query, objective, window, owner), reviewed
with the owners, and a generator (Sloth, Pyrra or an internal template) that produces the recording rules
for each window, the standard pages (14.4x over 1 h/5 m, 6x over 6 h/30 m) and tickets (1x over 3 d/6 h,
often 3x over 1 d/2 h), `absent_over_time` companions and unit tests. In a lab those rules never fired on
Poisson noise, caught fast incidents within minutes to hours at 2% to 5% of the budget, and left slow leaks
to tickets. Alertmanager groups by SLO, inhibits tickets when the page fires and dependants during an
upstream outage, and routes pages to the owning rotation with runbook links. Low-traffic services get
artificial traffic or grouping first. Dashboards show budget remaining; the error-budget policy (G1) acts
on it; noisy or flapping alerts are reviewed monthly (G10).

**Follow-ups.** *Thousands of services?* Rule evaluation cost and series counts (G3, G5). *How do you roll out
a threshold change?* Through the generator, with the tests updated, never by hand.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Workbook Table 5-8 (99.9%) | page 14.4x 1 h + 5 m (2%), 6x 6 h + 30 m (5%); ticket 1x 3 d + 6 h (10%); common addition 3x 1 d + 2 h |
| Formulas | budget spent = burn x window / 30 days; detection about window x (threshold - background) / (burn - background); max burn 1/(1 - SLO) |
| Noise (measured) | naive 5 m threshold: 388 to 422 episodes in six normal days at 10 rps; burn-rate expressions: 0 |
| Detection (measured) | 20x: 40 to 43 min at 1.93 to 2.02% spent; 7x: 294 to 321 min at 4.89 to 4.95%; 2x: ticket after about 1,445 min |
| Reset and flapping (measured) | after a 10-minute outage: 1 h alone 59 min, with 5 m 4 min; 6 h/30 m pair 4 to 13 episodes during a 7x incident |
| Edges (measured) | one-minute blip pages; a data gap empties the ratios (use `absent_over_time`); one error in a quiet hour: 123x |
| promtool (measured) | fired at minute 61, with `for: 2m` at 63; rule engine and range queries agreed minute for minute |

## Self-check

<details markdown="1"><summary>1. Derive the 6x threshold for the 6-hour window, and its detection time for a 7x incident over 0.5x background.</summary>

5% of a 30-day budget in 6 hours: burn x 6 / 720 = 0.05, so burn = 6. The 6-hour average reaches 6 after
about 360 x (6 - 0.5) / (7 - 0.5) = 305 minutes; the lab measured 294 to 321.

</details>

<details markdown="1"><summary>2. Why did the naive 5-minute threshold fire so often, and the burn-rate expressions not at all?</summary>

Background errors at half the budget fluctuate; a 5-minute window of about 3,000 requests often holds a
burst above 1x. The burn-rate expressions also require a long window above 14.4x, 6x or 1x, which Poisson
noise at 0.5x never reaches at this traffic.

</details>

<details markdown="1"><summary>3. What did the 5-minute window change after the 10-minute outage, and what did it cost during the 7x incident?</summary>

The 1-hour burn stayed above 14.4x while the outage was inside the hour (59 minutes); requiring the 5-minute
window made the alert stop 4 minutes after the outage. Near a threshold the short window crosses back and
forth: the 6 h/30 m pair was true in 4 to 13 separate episodes.

</details>

<details markdown="1"><summary>4. Why did a 30-minute gap in the data not trigger any burn alert?</summary>

With no samples, the rates and ratios are empty, and an empty expression never fires. `absent_over_time`
fired instead, from about 4 minutes into the gap (after the 5-minute window emptied).

</details>

<details markdown="1"><summary>5. Why did the minimum-count guard without matching labels disable the alert?</summary>

`and` keeps left-hand series only where the right-hand side has a series with the same labels. The left
side had `scenario` and `seed`; `sum(...)` without `by` has none, so nothing matched and the result was
empty. Use `on (scenario, seed)` or the same `by` on both sides.

</details>

## Sources

- Google, *The Site Reliability Workbook* (2018), chapter "Alerting on SLOs" (Table 5-8, the 1/12 short
  window, the example rule, low-traffic services, extreme availability goals).
  <https://sre.google/workbook/alerting-on-slos/>
- Prometheus documentation: recording rules; alerting rules (`for`, `keep_firing_for`); unit testing rules;
  backfilling; `absent_over_time`. <https://prometheus.io/docs/prometheus/latest/configuration/recording_rules/>,
  <https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/>,
  <https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/>,
  <https://prometheus.io/docs/prometheus/latest/storage/#backfilling-from-openmetrics-format>,
  <https://prometheus.io/docs/prometheus/latest/querying/functions/#aggregation_over_time>
- Alertmanager: grouping, inhibition, configuration. <https://prometheus.io/docs/alerting/latest/alertmanager/>,
  <https://prometheus.io/docs/alerting/latest/configuration/>
- Sloth. <https://sloth.dev/>; Pyrra. <https://github.com/pyrra-dev/pyrra>
