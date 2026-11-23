# G2 Burn-rate alerting

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G1](01-slis-slos-error-budgets.md) (SLIs, error budgets, burn rate), PromQL `rate()`.
Alert design and on-call health in general are G10.

**Progress**

- [ ] I can derive the burn-rate thresholds (14.4x, 6x, 3x, 1x) from a budget fraction and a window
- [ ] I can explain why each alert uses a long and a short window, and what each window buys
- [ ] I can predict detection time and budget spent for fast and slow incidents
- [ ] I can say what multi-window alerts miss, especially for low-traffic services
- [ ] I can unit-test an alert rule with promtool
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Threshold alerts on error rate are noisy or late: too tight and they page on background noise; too loose
and a slow leak spends the month's budget before anyone notices. Burn-rate alerts tie paging to the SLO:
page when the budget is being spent fast enough that waiting would be expensive, open a ticket when it is
spent slowly. Interviewers ask "why does a 14.4x burn over one hour page?", "why two windows?" and "what
does this miss for low-traffic services?". The lab replays seven days of synthetic traffic with incidents
of different speeds through a real Prometheus and measures what each alerting scheme catches, how fast,
at what cost in budget, and how long it keeps paging after the incident ends.

## Mental model

```text
 burn rate      b = error ratio / (1 - SLO)        b = 1 spends the 30-day budget in 30 days
 threshold      page if the window spent fraction f of the budget:  b = f x (30 days / window)
                2% in 1 h  -> 14.4x        5% in 6 h -> 6x        10% in 1 d -> 3x       10% in 3 d -> 1x
 two windows    long window: enough evidence (significant spend, no flapping)
                short window (1/12 of it): the problem is still happening, so the alert clears soon after a fix
 page           (1h > 14.4 and 5m > 14.4)  or  (6h > 6 and 30m > 6)
 ticket         (1d > 3 and 2h > 3)        or  (3d > 1 and 6h > 1)
 misses         very low traffic (one error is a huge ratio); burns below 1x (budget lasts the window anyway)
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g1.sh` in `labs/14-slo-burn-rate`) generated
seven days of counters at one sample a minute for six scenarios, each 10 requests a second with 0.05%
background errors (half the 99.9% budget, with random noise): a baseline with no incident, and incidents
starting at day 4: a 10-minute outage (100% errors, 1000x), a 2-hour incident at 2% (20x), a 12-hour one
at 0.7% (7x) and a 2-day one at 0.2% (2x), plus a low-traffic service. It backfilled them into Prometheus
v3.16.0 and evaluated each alert expression with range queries at one-minute steps, which is what the rule
engine does at a one-minute evaluation interval (without `for:`). Figures are from runs 2 and 3 (the data
is seeded, so both runs gave identical results); run 1 had two script bugs.

### The thresholds, derived

A window that spends fraction f of a 30-day budget burns at `f x (30 days / window)`. The SRE workbook's
choices:

| Severity | Long window | Budget spent in it | Burn rate | Short window |
|---|---|---|---|---|
| Page | 1 h | 2% | 14.4x | 5 m |
| Page | 6 h | 5% | 6x | 30 m |
| Ticket | 1 d | 10% | 3x | 2 h |
| Ticket | 3 d | 10% | 1x | 6 h |

So "14.4x over an hour" is not magic: it is "an hour like this one spends 2% of the month's budget; fifty
such hours spend all of it".

### What each scheme caught (measured)

| Alert | Baseline, 6 days | 10 min at 1000x | 2 h at 20x | 12 h at 7x | 2 d at 2x |
|---|---|---|---|---|---|
| Naive: 5 m error ratio above 0.1% | **399 separate episodes** of firing on noise | fired at once | at once | at once | at once (all also firing on noise) |
| Single window: 1 h burn above 14.4 | 0 | 0 min; still firing **57 min** after it ended | 40 min (1.96% of budget spent); clears 15 min after | never | never |
| Two windows: 1 h and 5 m above 14.4 | 0 | 0 min; clears **2 min** after | 40 min; clears 0 min after | never | never |
| Page set (1h/5m 14.4x or 6h/30m 6x) | 0 | 0 min; clears 27 min after | 40 min (1.96%) | 306 min (4.97%) | never |
| Ticket set (1d/2h 3x or 3d/6h 1x) | 0 | 2 min | 107 min | 323 min | 1,392 min (6.47%) |

Reading the table:

- **The naive threshold pages on noise.** With background errors at half the budget, a 5-minute window
  crossed 0.1% 399 times in six days without any incident. Short windows see random variation;
  that is why burn-rate alerts require the long window too.
- **The long window decides when to page, and it matches the design.** The 20x incident paged after
  40 minutes, when 1.96% of the budget was gone (the 1h/14.4x rule targets 2%); the
  7x incident paged after about five hours, at 4.97% (the 6h/6x rule targets 5%).
- **The short window decides when it stops.** After the 10-minute outage, the 1-hour window alone kept
  the alert firing for 57 minutes, because the outage stayed inside the hour; adding the 5-minute
  window cleared it 2 minutes after the outage ended. The full page set cleared later
  (27 min) because its 6h/30m pair held on for half an hour.
- **Slow burns are tickets, not pages.** The 2x incident never paged; the ticket set caught it after about
  a day, when 6.47% of the budget was spent. Nothing short of the 3-day window could see it
  without paging on noise.
- **Resolution matters.** With one sample a minute, the outage was detected in the first minute after it
  began, and that first minute had already spent 2.39% of the budget; at 1000x, every minute of
  delay costs about 2.3%.

### Low-traffic services (measured)

A service with about 10 requests an hour had one failed request: its 1-hour burn rate peaked at
**90 x**, far above the 14.4x page threshold, from a single error among 12 requests. Ratio
alerts on tiny denominators are meaningless. The workbook's options: generate synthetic traffic so the
ratio has enough events, combine small services into one SLO, require a minimum number of failed
requests in the window (`and sum(increase(errors[1h])) > 5`), or alert on the probe instead of the ratio.

### Testing the rule (measured, promtool)

`promtool test rules` replays input series and asserts which alerts fire at given times. The lab wrote a
recording-rule and alert pair (1h and 5m error ratio above 14.4x the budget) with and without `for: 2m`,
fed it 600 requests a minute with every request failing from minute 61, and found the first minute each
alert fired by testing each minute:

| Alert | First firing minute (runs 2 and 3) |
|---|---|
| Without `for:` | 61 |
| With `for: 2m` | 63 (pending until then) |
| A test expecting the `for: 2m` alert one minute early | failed, as it should |

That is how alert rules belong in CI: the expression, the thresholds and `for:` durations are tested
against the incidents they are meant to catch, so a refactor of recording rules cannot silently break
paging. `for:` adds delay on top of the windows and resets if the expression flickers; burn-rate rules
with a short window usually need little or no `for:`.

### Making it real in Prometheus (documentation)

- **Recording rules** compute each window's error ratio once (`slo:error_ratio:rate5m`, `...rate30m`,
  `...rate1h`, `...rate2h`, `...rate6h`, `...rate1d`, `...rate3d`), so the alert expressions stay cheap;
  long windows over raw data are expensive. Tools such as Sloth and Pyrra generate these rules and the
  alerts from an SLO definition.
- **Labels and routing:** `severity: page` goes to the on-call rotation through Alertmanager, `ticket` to
  a queue; both carry the SLO name, the current burn rate and a link to the dashboard and runbook.
- **Latency SLOs** use the same pattern with the "requests slower than T" ratio from histogram buckets.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g1.sh          # about 2 minutes
KEEP=1 bash labs/14-slo-burn-rate/run-g1.sh   # keep Prometheus with the seven days of data on :9093
```

Expressions and commands the lab ran:

```promql
(sum by (scenario) (rate(http_requests_total{code="500"}[1h])) / sum by (scenario) (rate(http_requests_total[1h]))) / 0.001 > 14.4
  and
(sum by (scenario) (rate(http_requests_total{code="500"}[5m])) / sum by (scenario) (rate(http_requests_total[5m]))) / 0.001 > 14.4
```

```bash
promtool tsdb create-blocks-from openmetrics data.om tsdb/
promtool test rules rules_test.yml
curl 'http://localhost:9093/api/v1/query_range?query=...&start=...&end=...&step=60'
```

Break-it exercises (predict first):

1. Raise the background error rate to 0.09%. Which rules start firing on noise?
2. Add `for: 15m` to the page rule. How much later does the 10-minute outage page, and how much budget is
   gone by then?
3. Change the 2-hour incident to 1%. Which rule catches it, and when?
4. Add `and sum(increase(http_requests_total{code="500"}[1h])) > 5` to the low-traffic alert. Does the
   single error still page?
5. Shorten the short windows to 1 minute. What happens to false pages with one sample a minute?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Pages at night that resolve themselves | Short-window or naive threshold on noisy ratios | Alert history; burn rate on the long window low | Multi-window burn-rate rules |
| A slow leak spent the budget without an alert | Only fast-burn rules | Budget graph falling steadily | Ticket rules on 1d and 3d windows |
| Alert keeps paging after the fix | Only a long window | Long-window burn still above threshold | Add the short window |
| Single errors page a low-traffic service | Tiny denominators | Requests per hour in the alert | Minimum event count, synthetic traffic, grouped SLOs |
| Alert evaluation slow or expensive | Long-range `rate()` over raw series in every rule | Rule evaluation duration | Recording rules per window |
| Refactored rules, paging silently broken | Untested expressions | No alert during a real incident | `promtool test rules` in CI |
| Page fires late | `for:` stacked on long windows | Pending state in Alertmanager | Drop or shorten `for:` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Naive error-rate threshold | Trivial | Noise pages or late detection; unrelated to the budget |
| Single long window | Few false pages | Slow to clear; slow to detect fast burns |
| Multi-window, multi-burn-rate | Precise, tied to budget, clears quickly | More rules; recording rules needed |
| Paging on burn, ticketing slow burns | Matches urgency to cost | Slow burns rely on ticket follow-up |
| `for:` durations | Damp flapping | Adds delay; burn windows already damp |
| Generated rules (Sloth, Pyrra) | Consistent across services | Another tool and format |

## Production concerns

- **Generate SLO rules from one definition** per service (Sloth, Pyrra or a template) so every team uses the
  same windows and thresholds, and review the definitions with the service owners.
- **Test alert rules in CI** with `promtool test rules`, including an incident that must page and noise that
  must not.
- **Route by severity:** pages only for fast burns; tickets for slow ones, with an owner and a due date.
- **Watch the watcher:** an alert that Prometheus cannot evaluate (missing series, scrape failures) never
  fires; add `absent()` checks or a dead-man's switch (G10).
- **Low-traffic services** get synthetic probes or minimum-event conditions before they get paging.

## Common misconceptions

- **"Alert when the error rate is above the SLO."** In the lab that paged 399 times in six days of
  normal traffic.
- **"14.4x is an arbitrary number."** It is 2% of a 30-day budget in one hour.
- **"The short window is there to detect faster."** It mainly makes the alert stop: 2 minutes
  after the outage instead of 57.
- **"Burn-rate alerts catch everything."** The 2x burn never paged, and a single error in a low-traffic hour
  looked like a 90 x burn.
- **"`for:` makes alerts more reliable."** It delayed the page by its own length.

## Interview section

### Say it out loud (about 60 seconds)

> Burn rate is the error ratio divided by the budget, so 1x spends a 30-day budget in exactly 30 days. I page
> when an hour spends 2% of the budget, which is 14.4x, or six hours spend 5%, which is 6x, and I open a
> ticket for 10% over one or three days. Each alert needs a long window for evidence and a short one, a
> twelfth as long, to prove it is still happening. In a lab with seven days of replayed traffic, a naive
> five-minute threshold paged hundreds of times on background noise, while the multi-window rules never
> paged without an incident; the 20x incident paged after forty minutes with 2% of the budget spent, the
> 7x one after five hours with 5% spent, and the 2x one only raised a ticket after a day. The short window
> made the outage alert clear minutes after the fix instead of an hour. It misses low-traffic services,
> where one failed request looked like a 90x burn, so those need synthetic traffic or minimum counts.
> And I unit-test the rules with promtool.

### Fundamental

**Q1. Why does a 14.4x burn over one hour page?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The arithmetic behind the threshold.

**Strong answer.** Burn rate is the error ratio over the budgeted ratio, so 1x spends a 30-day budget in
30 days. A window of length w at burn b spends `b x w / 30 days` of the budget. One hour at 14.4x spends
`14.4 / 720 = 2%`: fifty hours like it would spend the whole month. Paging at 2% in an hour catches fast
incidents while the budget is mostly intact; in a lab, a 20x incident paged after 40 minutes
with 1.96% spent. The same logic gives 6x over 6 hours (5%), 3x over a day and 1x over three days
(10% each).

**Follow-ups.** *What does 1000x mean?* A total outage at 99.9%: the budget lasts 43 minutes, about 2.3% a
minute. *Different SLO?* The thresholds stay the same; the error ratio they correspond to changes.

</details>

**Q2. Why two windows?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Precision versus reset time.

**Strong answer.** The long window provides evidence: enough budget has been spent that the alert is
worth a human, and noise averages out (a naive 5-minute threshold paged 399 times in six days of
normal traffic in a lab). But a long window keeps the alert firing long after the problem is fixed,
because the bad period stays inside it: after a 10-minute outage, the 1-hour rule alone kept firing for
57 minutes. The short window, a twelfth of the long one, requires that the burn is still
happening, so the alert cleared 2 minutes after the outage instead.

**Follow-ups.** *Why a twelfth?* Short enough to reset quickly, long enough not to flap; it is the
workbook's choice. *Does the short window detect faster?* Only marginally; the long window gates detection.

</details>

### Senior

**Q3. What does a multi-window, multi-burn-rate setup miss?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Limits of ratio-based alerting.

**Strong answer.** Three things. Low-traffic services: one failed request in an hour with ten requests is
a 10% error ratio; in a lab it read as a 90 x burn and would page. Fixes are synthetic traffic,
grouping small services into one SLO, a minimum error count in the condition, or alerting on probes.
Slow burns below 1x, which spend the budget but not within the window, and burns between the ticket and
page thresholds, which are tickets by design (a 2x incident in the lab only raised a ticket after a day).
And anything the SLI does not measure: an SLI inside the service misses load balancer and client failures.
Plus the meta-failure: if the series disappear, the expression is empty and never fires, so add `absent()`
or a dead-man's switch.

**Follow-ups.** *Latency SLOs?* Same pattern on the slow-requests ratio. *Batch jobs?* Freshness SLIs
with their own alerts.

</details>

**Q4. How would you test that your alert rules actually page?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Alerts as code.

**Strong answer.** Unit tests with `promtool test rules` in CI: input series describing normal traffic and
each incident shape, and assertions about which alerts fire at which times. In a lab, testing each minute
found the rule firing at minute 61 without `for:` and 63 with `for: 2m`, and a test expecting it a
minute early failed. Add tests for noise that must not page and for missing series. Beyond unit tests:
replay real or synthetic history through Prometheus (backfill and range queries, as the lab did) to see
detection and reset times across many incidents, and run game days that inject errors in staging and check
the page arrives through Alertmanager to a phone.

**Follow-ups.** *What breaks most often?* Recording rules renamed or labels changed, so alerts evaluate to
nothing; tests catch that. *Who owns the tests?* The service team, with the SLO definition.

</details>

### Staff

**Q5. You run 200 services. Design SLO-based alerting for all of them.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Standardisation, scale and humane on-call.

**Strong answer.** One SLO definition format per service (journey, SLI query, objective, window, owner),
reviewed with the owners, and a generator (Sloth, Pyrra or an internal template) that produces the
recording rules for each window and the standard alerts: pages for 14.4x over 1h/5m and 6x over 6h/30m,
tickets for 3x over 1d/2h and 1x over 3d/6h. In a lab those caught fast incidents in minutes to hours at
2% to 5% budget spent, never fired on normal noise, and left slow burns to tickets. Recording rules keep
evaluation cheap; long windows can come from downsampled data if retention requires. Low-traffic services
get probes or minimum-count conditions, and every rule set has unit tests in CI. Alertmanager routes pages
to the owning rotation with runbook links; tickets go to the team queue with a due date. Dashboards show
budget remaining per service, and the error-budget policy (G1) is tied to it. Review noisy alerts monthly
(G10).

**Follow-ups.** *Thousands of services?* The same generator; the cost is in rule evaluation and series
counts (G3, G5). *Dependencies paging for each other?* Page on the user-facing SLOs, inhibit downstream
alerts during an upstream incident.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Thresholds (workbook) | page 14.4x 1h + 5m (2%), 6x 6h + 30m (5%); ticket 3x 1d + 2h (10%), 1x 3d + 6h (10%) |
| Formula | budget fraction spent = burn x window / 30 days |
| Noise (measured) | naive 5m threshold: 399 firing episodes in six days of normal traffic; multi-window rules: 0 |
| Detection (measured) | 20x: 40 min at 1.96% spent; 7x: 306 min at 4.97%; 2x: ticket after 1,392 min |
| Reset (measured) | after a 10-minute outage: 1h window alone 57 min, with the 5m window 2 min |
| Low traffic (measured) | one error in about 12 requests: 90 x burn |
| promtool (measured) | fired at minute 61, with `for: 2m` at 63 |
| Misses | low traffic, burns below 1x, what the SLI does not see, missing series |

## Self-check

<details markdown="1"><summary>1. Derive the 6x threshold for the 6-hour window.</summary>

Spending 5% of a 30-day budget in 6 hours: burn x 6 h / 720 h = 0.05, so burn = 6.

</details>

<details markdown="1"><summary>2. Why did the naive 5-minute threshold page so often, and why did the multi-window rules not?</summary>

Background errors at half the budget fluctuate; a 5-minute window often sees a burst above 1x. The
multi-window rules also require a long window above 14.4x or 6x, which noise at about 0.5x never reaches.

</details>

<details markdown="1"><summary>3. What did the 5-minute window change after the 10-minute outage?</summary>

The 1-hour burn stayed above 14.4x while the outage was inside the hour (57 minutes after it
ended). Requiring the 5-minute window too made the alert clear 2 minutes after the outage.

</details>

<details markdown="1"><summary>4. Why did the 2x burn never page, and is that right?</summary>

2x is below both page thresholds; it spends the budget in 15 days, slow enough for a ticket. The ticket set
caught it after about a day at 6.47% spent. Paging on it would wake people for something that can
wait until morning.

</details>

<details markdown="1"><summary>5. How do you stop a low-traffic service from paging on one failed request?</summary>

Add a minimum error count to the condition, generate synthetic traffic, group it with other small services
under one SLO, or alert on probes instead of the ratio.

</details>

## Sources

- Google, *The Site Reliability Workbook* (2018), chapter "Alerting on SLOs" (burn rates, the
  multi-window, multi-burn-rate table, low-traffic services). <https://sre.google/workbook/alerting-on-slos/>
- Prometheus documentation: recording rules; alerting rules (`for`); unit testing rules with promtool;
  backfilling. <https://prometheus.io/docs/prometheus/latest/configuration/recording_rules/>,
  <https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/>,
  <https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/>,
  <https://prometheus.io/docs/prometheus/latest/storage/#backfilling-from-openmetrics-format>
- Sloth. <https://sloth.dev/>; Pyrra. <https://github.com/pyrra-dev/pyrra>
