# SRE and SLOs

Questions on SLIs, SLOs, error budgets, burn-rate alerting, alert design and incident response. Each entry
has a spoken answer, a follow-up chain and the weak answer to avoid. Entries are added with chapters G1,
G2, G10 and G11.

---

### SLO-01 Your team wants to alert when the error rate goes above 1%. What do you propose instead?

`SRE, DevOps · senior · alerting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Moving from thresholds to SLO-based alerting.

**Strong spoken answer.** A fixed error-rate threshold is either too tight, paging on noise, or too loose,
missing slow leaks, and it has no link to what users were promised. I would define an SLO first, say 99.9%
of requests succeed over four weeks, and page on burn rate: the error ratio divided by the 0.1% budget. Page
when 1 hour and 5 minutes both burn above 14.4x (2% of the budget in an hour) or 6 hours and 30 minutes
above 6x (5% in six hours), and ticket for 1x over three days, often also 3x over a day. In a lab that
replayed seven days of traffic at 10 requests a second, a naive five-minute threshold at the budget level
fired 388 to 422 separate times on Poisson background noise, depending on the seed; the burn-rate
expressions were never true without an incident, caught a 20x incident after 40 to 43 minutes with about
2% of the budget spent, and left a 2x leak to a ticket.

**Follow-up chain.**

1. *Why the short window?* So the alert stops soon after the fix: after a 10-minute outage the 1-hour rule
   alone stayed true for 59 more minutes, with the 5-minute window 4. It never makes detection earlier.
2. *Any downside?* Near a threshold it flaps: the 6 h/30 m pair was true in up to 13 episodes during a 7x
   incident; group in Alertmanager or use `keep_firing_for`.
3. *Low-traffic services?* One failure in a quiet hour read as a 123x burn; use artificial traffic,
   grouping, or a minimum error count matched on the same labels.

**Weak answer and red flags.** "Page on any 5xx." "Alert on CPU above 80%."

**Chapter:** [G2](../07-observability-sre/02-burn-rate-alerting.md#what-each-expression-did-measured-three-seeds).

</details>

### SLO-02 How do you choose SLIs and an SLO target for a new service?

`SRE, Platform · fundamental · SLOs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** User focus, measurement and target setting.

**Strong spoken answer.** Start from the user journeys the service supports and pick what users feel:
availability (good responses over valid requests) and latency (fraction of requests under a threshold);
for queues and pipelines, freshness and correctness. Measure on the server or load balancer for alerting,
and compare with client data and synthetic probes, which see failures the service never logs. Write each
SLI as good over valid events, excluding client errors you have verified, but not your own 429s or
authentication failures. For latency, make sure the histogram has a bucket at the threshold: in a lab,
"under 300 ms" with buckets at 250 and 500 ms read 0.754 or 1.000 for a true 0.805. Set the target from
history and need, not aspiration, over a rolling window of whole weeks, within what dependencies provide,
and agree an error-budget policy with product before it is needed. Each nine costs ten times the budget:
99.9% is 43.2 minutes a month, 99.99% is 4.32.

**Follow-up chain.**

1. *Request-based or time-based?* Request-based follows impact: the same 10-minute outage was 6.9% of the
   budget at a quiet hour and 69.4% at peak (computed).
2. *Percentile or ratio?* Ratios aggregate across instances; percentiles do not, and interpolation moved
   the p99 from 0.442 to 0.490 s in the lab.

**Weak answer and red flags.** "99.999% because we are important." "CPU and memory as SLIs."

**Chapter:** [G1](../07-observability-sre/01-slis-slos-error-budgets.md#choosing-slis-and-slos-documentation-and-practice).

</details>

### SLO-03 The error budget is exhausted halfway through the month. Walk me through what happens.

`SRE, Engineering management · senior · policy`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Error-budget policy and its organisational side.

**Strong spoken answer.** The pre-agreed policy applies: risky changes stop (fixes and security patches
continue), the team works on the causes the budget exposed, usually the postmortem actions from the
incidents that spent it, and engineering and product review whether the SLO and the service still match.
The release pipeline can enforce it by reading budget remaining. Exceptions need a named approver. If
budgets run out repeatedly, either reliability work is underfunded or the target is wrong. The opposite
case matters too: an unspent budget means room for faster releases or experiments, or an SLO that is too
loose to drive decisions.

**Follow-up chain.**

1. *Who enforces it?* SRE or the platform, but the policy is signed by product and engineering.
2. *What if a big customer demand cannot wait?* An explicit exception, recorded, with extra safeguards
   (canary, feature flag).

**Weak answer and red flags.** "We stop all deploys" (including fixes). "Nothing; it is just a metric."

**Chapter:** [G1](../07-observability-sre/01-slis-slos-error-budgets.md#budget-remaining-reporting-and-release-gating-documentation-not-run-in-the-lab).

</details>

### SLO-04 How would you make sure your SLO alerts actually work before an incident?

`SRE, Platform · senior · testing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Alerting as code.

**Strong spoken answer.** Unit-test the rules with `promtool test rules` in CI: input series for normal
traffic and for each incident shape, and assertions about which alerts fire when. In a lab, a fast-burn
rule fired at minute 61 without `for:` and 63 with `for: 2m`, and a test expecting it a minute early failed,
which is exactly the check that catches a broken threshold. Replay history: backfill synthetic or real data
into a Prometheus TSDB and evaluate the expressions with range queries to measure detection and reset
times across incident speeds, as the lab did over seven days; it also checked that promtool's rule engine
fired on exactly the same minutes. Test the gaps too: during a 30-minute gap in the data every burn
expression was empty, so add `absent_over_time` and a dead-man's switch. Then a game day that injects
errors and checks that a person is paged through Alertmanager.

**Follow-up chain.**

1. *What usually breaks?* Renamed recording rules or labels, so the alert evaluates to nothing, and `and`
   without matching labels: an unmatched minimum-count guard returned no series at all in the lab.
2. *How often to review?* After every incident the alert missed or over-fired, and quarterly.

**Weak answer and red flags.** "We will know when it pages." "We tested it once manually."

**Chapter:** [G2](../07-observability-sre/02-burn-rate-alerting.md#testing-the-rule-measured-promtool).

</details>
