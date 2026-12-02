# J6 Developer experience metrics: DORA and SPACE

**Reading time:** 20 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [J1](01-platform-as-a-product.md); [E10](../05-iac-cicd-gitops/10-trunk-based-release-safety.md)
(release safety and small batches).

**Progress**

- [ ] I can define DORA's five software delivery metrics and compute them from deployment data
- [ ] I can name SPACE's five dimensions and why it asks for several at once
- [ ] I can show how a metric gets gamed, and how pairing metrics exposes it
- [ ] I can choose what to report to leadership and what never to use the metrics for

## Why this exists

Platform teams are asked to prove they make delivery better (J1), and leaders ask for a dashboard. The
interview question is *which metrics would you report, and why?*, with a follow-up on how they could be
abused. This chapter takes DORA's and SPACE's definitions from their published sources and computes the
metrics on a **synthetic** deployment log, so the arithmetic and the gaming are visible. Lab:
`labs/23-platform/j6/dora.py` (computed; the event log is invented and labelled as such).

## Mental model

```text
 DORA (delivery, per service)   throughput: change lead time · deployment frequency · failed deployment recovery time
                                instability: change fail rate · deployment rework rate
 SPACE (people and teams)       Satisfaction and well-being · Performance · Activity
                                · Communication and collaboration · Efficiency and flow
 rule                           several metrics with tension between them · trends per service, not rankings
                                · never targets for individuals (Goodhart)
```

## How it actually works

### DORA's five metrics (documentation)

DORA's guide (dora.dev) now uses a five-metric model, having moved from the original four keys, including
replacing MTTR with failed deployment recovery time. Paraphrased:

| Metric | Measures | Group |
|---|---|---|
| Change lead time | Time from a change committed to version control to running in production | Throughput |
| Deployment frequency | Deployments in a period, or time between them | Throughput |
| Failed deployment recovery time | Time to recover from a deployment that fails and needs immediate intervention | Throughput |
| Change fail rate | Share of deployments needing immediate intervention (rollback or hotfix) | Instability |
| Deployment rework rate | Share of deployments that are unplanned, made because of a production incident | Instability |

The guide says the metrics are best applied to one application or service at a time, that speed and
stability are correlated rather than traded off for most teams, and lists pitfalls: setting metrics as goals
(Goodhart's law), relying on one metric, comparing very different applications, siloed ownership,
competing, and measuring at the expense of improving. Its main improvement lever is smaller batches.

### Computing them (computed, synthetic data)

`j6/events.csv` is an invented log of 14 deployments of one service over four weeks, with the first commit
of each change, deploy time, whether it needed intervention, recovery time, and whether it was an
unplanned fix. `j6/dora.py` computed:

| Metric | Value |
|---|---|
| Deployments per week | 3.5 |
| Change lead time, median | 22 hours |
| Change fail rate | 0.21 (3 of 14) |
| Failed deployment recovery time, median | 42 minutes |
| Deployment rework rate | 0.21 (3 unplanned fixes) |

The decisions hidden in "computing" them are where teams disagree: which commit starts lead time (first or
last of the change), what counts as a deployment (per service, per environment), what counts as a failure
(a rollback, a hotfix, an incident, a degraded SLO), and when recovery ends. Write the definitions down once,
per service, and keep them.

### How the numbers get gamed (computed)

Two "improvements" applied to the same log, with nothing different shipped:

| Change | Deployments per week | Change fail rate | Rework rate | Recovery median |
|---|---|---|---|---|
| Baseline | 3.5 | 0.21 | 0.21 | 42 min |
| Split each healthy deploy into three (code, config, flag flip) | **7.5** | **0.10** | **0.10** | 42 min |
| Call automatic rollbacks "not failures" | 3.5 | **0.00** | 0.21 | 0 |

The first doubled frequency and halved the failure rates by inflating the denominator. The second zeroed the
fail rate, but the rework rate still showed three incident-driven deployments: **the tension between metrics
exposed the relabelling**, which is exactly why DORA recommends several metrics with tension between them.
Neither change made users' experience better.

### SPACE: productivity is more than activity (documentation)

The SPACE framework (Forsgren, Storey and colleagues, ACM Queue, 2021) describes developer productivity in
five dimensions: **Satisfaction and well-being**, **Performance** (outcomes of a system or process),
**Activity** (counts of actions, the most common and most misused measure), **Communication and
collaboration**, and **Efficiency and flow**. Its core argument is that productivity cannot be captured by one
metric or one dimension. GitHub's summary of the paper recommends using at least three dimensions together.
In practice that means pairing system data (DORA, build times, review latency) with perceptual data (surveys
of satisfaction and friction).

### What to report to leadership (practice)

| Report | Why |
|---|---|
| The five DORA metrics per key service, as trends | Delivery capability, with built-in tension |
| Time to first production deploy for a new service (J1) | The platform's own product measure |
| Developer satisfaction and top friction points (survey) | SPACE's perceptual side; leading indicator |
| Platform adoption and capability fulfilment time (J1) | Whether the platform is used and fast |
| Reliability outcomes: SLO attainment (G-part) | Speed without stability is not progress |

Never: rankings of teams or individuals, activity counts (commits, lines, PRs) as performance, or targets set
on a single metric.

## Hands-on

```bash
python labs/23-platform/j6/dora.py labs/23-platform/j6/events.csv
```

Exercises:

1. Change lead time to use the last commit of each change. How much does the median move?
2. Add an "incident" column and compute a failure rate based on incidents instead of interventions. Which is
   harder to game?
3. Write the one-page definitions for your own service: start and end of each metric, data source, owner.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Frequency up, nothing faster for users | Deploys split or counted per environment | Fix the definition; watch lead time and outcomes |
| Fail rate zero, incidents continue | Failures relabelled | Pair with rework rate and incidents |
| Teams compare scores | Metrics used for ranking | Report trends per service; DORA's guidance |
| Developers distrust the dashboard | Activity metrics on individuals | Remove them; add surveys |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Automated DORA from CI/CD data | Cheap, continuous | Definitions baked into tooling; easy to game |
| Surveys | Perception and friction | Effort, response bias |
| Both (SPACE) | Balanced view | More to explain |

## Production and senior notes

- **Instrument once in the platform**: deployment events with service, commit range and outcome, so every team
  gets the metrics without building them.
- **Use metrics to find the constraint**, then improve it (DORA's process), not to grade teams.
- **Publish definitions and data quality** next to every number.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "DORA is four metrics." | The current model has five (dora.dev). |
| "More deployments is better." | Splitting deploys doubled the number without changing delivery (computed). |
| "One productivity metric is enough." | SPACE argues productivity cannot be reduced to one dimension. |

## Interview section

### Say it out loud (about 60 seconds)

> DORA's five metrics, per service: change lead time, deployment frequency and failed deployment recovery time
> for throughput; change fail rate and deployment rework rate for instability. On a synthetic log, splitting
> healthy deploys three ways doubled frequency and halved the fail rate without shipping anything new, and
> relabelling rollbacks zeroed the fail rate while rework rate still showed the incidents, which is why I report
> metrics with tension between them, as trends, never as targets or rankings. SPACE adds satisfaction,
> collaboration and flow from surveys, because productivity is not one number.

### Fundamental

**Q1. Name DORA's metrics.** Change lead time, deployment frequency, failed deployment recovery time, change
fail rate, deployment rework rate.

### Senior

**Q2. Which metrics would you report to leadership and why?** DORA trends per key service, time to first deploy,
developer satisfaction and friction, platform adoption, SLO attainment; with definitions and without rankings.

### Staff

**Q3. A VP wants a target of daily deploys for every team by year end. Respond.** Explain Goodhart with an
example (split deploys), propose improvement goals tied to each team's constraint, and report balanced metrics
as trends.

## One-screen cheat sheet

| | |
|---|---|
| DORA 5 | lead time · deploy frequency · failed deployment recovery · change fail rate · rework rate |
| SPACE | Satisfaction · Performance · Activity · Communication · Efficiency and flow; use 3+ together |
| Gaming (computed) | split deploys: 3.5 → 7.5 per week, fail rate 0.21 → 0.10; relabel rollbacks: fail rate 0, rework still 0.21 |
| Rules | per service, trends, tension, definitions written, no individual targets |

## Self-check

1. How did splitting deployments change the fail rate without changing failures?
2. Which metric exposed the relabelled rollbacks?

<details markdown="1"><summary>Answers</summary>

1. It added healthy deployments to the denominator: same failures, more deployments, lower rate.
2. Deployment rework rate: the unplanned fix deployments were still there.

</details>

## Sources

- DORA: Software delivery performance metrics (five-metric model, definitions, pitfalls).
  <https://dora.dev/guides/dora-metrics-four-keys/>
- Forsgren, N., Storey, M.-A., et al. (2021). The SPACE of Developer Productivity. ACM Queue.
  <https://queue.acm.org/detail.cfm?id=3454124> (not fetched: the site's bot check blocked automated reading;
  the dimensions are from GitHub's summary and the paper's Microsoft Research page);
  GitHub: Measuring enterprise developer productivity. <https://github.blog/news-insights/research/measuring-enterprise-developer-productivity/>;
  Microsoft Research publication page. <https://www.microsoft.com/en-us/research/publication/the-space-of-developer-productivity-theres-more-to-it-than-you-think/>
- Handbook lab: `labs/23-platform/j6/` (computed from a synthetic log; 2026-12-02).
