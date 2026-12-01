# K4 Design: an observability platform at scale

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [G3](../07-observability-sre/03-prometheus-internals.md)
(what a series costs, limits, measured); [G2](../07-observability-sre/02-burn-rate-alerting.md) (SLO alerts);
[G7](../07-observability-sre/07-opentelemetry-tracing.md) (tracing and sampling, measured);
[G8](../07-observability-sre/08-logging-loki-elk.md) (logs, measured); [G10](../07-observability-sre/10-alert-design-on-call.md)
(alert routing).

**Progress**

- [ ] I can run prompt SD-10 ("a metrics and alerting platform for 2,000 services") in 45 minutes
- [ ] I can size a metrics platform from series, scrape interval and retention, and say which number decides it
- [ ] I can explain how one team's cardinality explosion is contained, and what happens without a limit
- [ ] I can explain what remote write does when the store is down, and how long it can wait
- [ ] I ran the lab and can explain every PASS line

## Why this exists

An observability platform is the system you need most when everything else is failing, and it fails in the same
incidents. Its load is set by what thousands of teams emit, not by user traffic. One label with a user ID in it can
multiply a team's series by thousands. The design questions are scale (series, samples a second, retention), tenancy
(one team must not break it for others), durability through outages, and keeping alerting alive when the platform
is stressed. Part G measured the parts. This chapter works prompt SD-10 of the
[design bank](../interview-bank/system-design.md) through K0's structure, and measures two platform-level behaviours
with Prometheus 3.16: a cardinality explosion with and without a per-scrape limit, and remote write through a 60-second
outage of the receiving store.

## Mental model

```text
 collection      scrape near the workloads (Prometheus or an agent per cluster); OpenTelemetry for traces
 transport       remote write from the WAL: queued, retried, sharded; data older than about 2 h is lost
 storage         horizontally scaled, replicated, multi-tenant store for metrics; object storage for long term
 the cost unit   active series (memory) and samples a second (CPU, ingest); churn adds series that stay in memory
 tenancy         limits per team: samples per scrape, series per tenant, ingestion rate; quotas visible to teams
 alerting        SLO burn-rate rules evaluated close to the data; Alertmanager routes by owner; meta-monitoring
                 of the platform from outside it
 three signals   metrics (cheap, aggregated), logs (volume), traces (sampling); linked by IDs and exemplars
```

## How it actually works

### The lab

`labs/21-system-design/run-k4.sh` runs, on an internal Docker network:

- **Exporters** (`k4/exporter.py`): one per team, serving a configurable number of series.
- **A sender Prometheus** (`k4/prometheus.yml`): scrapes every 2 s. Job `team-a` and job `team-b` each have
  `sample_limit: 1000`. Job `team-b-nolimit` scrapes the same exporter as `team-b` with no limit, as the control.
- **A receiver Prometheus** with the remote-write receiver enabled, standing in for a central store.

Section 1 stops the receiver for 60 s. Section 2 raises team-b's exporter from 200 to 20,000 series. Section 3 computes
SD-10's sizing. Figures are from runs 2 and 3 (3 checks, all passed in each). Run 4 also passed after a wording change.

### Clarify (minutes 0-5)

- **Users and uses**: alerting for on-call, dashboards, capacity planning, SLO reports, ad-hoc debugging.
- **Signals**: metrics only, or logs and traces too? Prompt SD-10 is metrics and alerting; SD-11 and SD-12 are the
  others.
- **Retention**: days at full resolution for operations, a year or more at lower resolution for trends?
- **Tenancy**: who pays, and must one team's mistake be unable to hurt another's alerting?
- **Build or buy**: a managed service is a valid answer if its limits and cost fit.

### Numbers (minutes 5-10, computed)

```text
active series          2,000 services x 10 instances x 1,000 series = 20,000,000 (assumption)
samples a second       20,000,000 / 15 s scrape = 1,333,333
local disk, 15 days    at 1-2 bytes a sample (Prometheus docs; 1.5 used): 2.6 TB
one server's head      G3 measured 1,476-2,068 bytes resident per head series: 30-41 GB before churn and queries
replicated store       Grafana Mimir's published ratios (rough, one tenant, default settings):
                       distributors 1 core and 1 GB per 25,000 samples a second -> 53
                       ingesters 1 core, 2.5 GB, 5 GB disk per 300,000 in-memory series, replication 3
                       -> 200 cores, 500 GB memory, 1,000 GB disk; Mimir advises 50% extra
(computed, run-k4.sh section 3)
```

Series count decides the memory and the cost, not request rate or user count. Churn adds to it: G3 measured that
memory follows every series seen in the last two to three hours, live or not
([G3](../07-observability-sre/03-prometheus-internals.md#churn-why-memory-grows-when-the-live-series-count-does-not-measured)).
Ask the interviewer how fast pods churn.

### Interface (minutes 10-15)

- **For teams**: a scrape annotation or a ServiceMonitor, a namespace label naming the owner, a series budget, and
  rules and dashboards in Git.
- **For the platform**: remote write into a store with a tenant header, PromQL for queries, and Alertmanager routes
  keyed on the owner label.
- **Published SLOs for the platform itself**: ingestion delay, query latency, alert delivery time.

### High-level design (minutes 15-27)

```text
 each cluster: Prometheus (or an agent) scrapes locally, evaluates critical alert rules locally,
               remote-writes everything with the tenant = owning team
       |
 central store (horizontally scaled, replicated 3x, multi-tenant): distributors -> ingesters -> object storage
       |                                    per-tenant limits: series, ingestion rate, samples per scrape
 queriers / query frontend (caching, splitting) <- Grafana, recording rules, SLO reports
 Alertmanager (HA) <- rules; routes by owner; meta-monitoring from a separate small stack
```

The reasons:

- **Scrape near the workloads.** A cluster's own Prometheus keeps working during a network partition, and alerts that
  must fire during an incident are evaluated there.
- **A horizontally scaled store** absorbs 1.33 million samples a second with replication and long retention. One server
  with a 30-41 GB head is a single failure domain and a single query bottleneck (practice).
- **Tenant limits at both layers**: per scrape at collection (measured below) and per tenant in the store.
- **Meta-monitoring** from a separate minimal stack, because the platform cannot alert on its own death (practice).

### Deep dive 1: one team's cardinality explosion (measured)

Team-b's exporter went from 200 to 20,000 series. Its job had `sample_limit: 1000`. The control job scraped the same
exporter without a limit:

```text
                          before    after 12 s
head series (sender)      615       21,215
up{job="team-a"}          1         1        (200 samples a scrape, unaffected)
up{job="team-b"}          1         0        (sample_limit 1000: the whole scrape refused; 200 series kept, stale)
up{job="team-b-nolimit"}  1         1        (20,000 series stored)
receiver (remote write)             20,000 series for team-b-nolimit
scrapes over the limit    0         7        (prometheus_target_scrapes_exceeded_sample_limit_total)
(measured, runs 2 and 3: identical)
```

The limit contained the explosion. The job without one added 20,000 series to the shared server, about 34 times the
whole server's previous head, and remote write carried them to the central store too. The configuration
documentation states the rule: over the limit, the entire scrape is treated as failed. G3 measured the same and showed
that relabelling runs before the limit
([G3](../07-observability-sre/03-prometheus-internals.md#limits-a-whole-scrape-fails-and-relabelling-comes-first-measured)).

The price of containment is that team-b lost all its metrics, not just the new ones. `up` was 0, so its alerts on
those metrics go stale. So:

- Alert the owning team on `up == 0` and on scrapes exceeding the limit, so they learn of it at once.
- Set limits from measured use with headroom, not as a guess.
- In the store, add per-tenant series and ingestion-rate limits for traffic that bypasses scrape limits (practice).

### Deep dive 2: remote write when the store is down (measured)

The receiver was stopped for 60 s:

```text
                       +20 s      +40 s      +60 s
sender lag             24 s       46-47 s    68-69 s
samples pending        7,585-8,200  13,434-13,639  13,434-13,639   (stops growing: queues full, WAL reading paused)
samples retried        14,350-16,400 at +20 s; 28,700-32,800 by the end
samples failed         0
after restart          caught up (lag under 5 s) in 4.1-6.7 s
receiver's data        5 samples of up{job="team-a"} in every 10-s window across the outage: no gap
(measured, runs 2 and 3)
```

This is the documented design. Each remote-write queue reads from the WAL. When a shard's queue fills, Prometheus
stops reading the WAL rather than dropping data, and failures are retried without loss unless the endpoint stays down
for more than about 2 hours, when the WAL is compacted and unsent data is lost. In the lab, pending samples levelled
off once the queues filled, and nothing was dropped. Two design consequences:

- **The central store's outage budget is about 2 hours** before data loss. Monitor remote-write lag and alert well
  before that.
- **Alerts evaluated only in the central store are blind during its outage**, and stale for the catch-up time
  afterwards. Evaluate critical alerts at the cluster Prometheus too (practice).

### Deep dive 3: logs and traces (earlier measurements)

The other two signals have their own cost drivers. Logs are about volume and indexing: G8 measured Loki against
Elasticsearch on the same data, what each refuses on cardinality, and a pipeline that survived an outage and a crash
([G8](../07-observability-sre/08-logging-loki-elk.md)). Traces are about sampling: tail sampling needs all spans of a
trace at the same collector, which needs trace-ID-aware routing, as G7 measured
([G7](../07-observability-sre/07-opentelemetry-tracing.md#agent-versus-gateway-and-why-tail-sampling-needs-trace-aware-routing-measured)).
Link the three by trace IDs in logs and exemplars on metrics.

### Failure analysis (minutes 37-42)

```text
 cardinality bomb      one tenant: scrape limit refuses its scrape (measured); store limits per tenant; alert owner
 store down            remote write queues from the WAL, no loss up to ~2 h (measured: 60 s, caught up in seconds)
 store down > 2 h      WAL compacted: data lost; local alerting still runs; meta-monitoring pages the platform team
 query of death        expensive query starves others: query frontend limits, per-tenant query limits, timeouts
 churn                 deploy storms create series that stay in memory for hours (G3): budget for churn
 Alertmanager down     HA pair; a dead-man's-switch alert that must always fire, watched from outside
 bad rule rollout      rules in Git, promtool tests (G2), staged rollout
 zone / Region         store replicated across zones; per-Region stores for Region independence
```

### Operations (minutes 42-45)

Platform SLOs: ingestion lag, query p99, alert delivery time, and the share of tenants within their limits. Usage
reports per team (series, samples, cost). Limits reviewed with teams. Recording rules for expensive dashboards. A
runbook for cardinality incidents: find the label, relabel or drop it, raise the limit only with the owner.

## Hands-on

```bash
bash labs/21-system-design/run-k4.sh       # about 3 minutes; Docker, bash, Python 3; prom/prometheus:v3.16.0
python3 labs/21-system-design/estimate.py storage 1333333 1.5 15 1
```

What the lab used:

```text
prometheus  3.16.0: scrape_configs with sample_limit, remote_write, --web.enable-remote-write-receiver;
            metrics up, scrape_samples_scraped, prometheus_tsdb_head_series,
            prometheus_target_scrapes_exceeded_sample_limit_total, prometheus_remote_storage_samples_pending,
            _samples_retried_total, _samples_failed_total, _highest_timestamp_in_seconds,
            _queue_highest_sent_timestamp_seconds; /api/v1/query_range with count_over_time
```

Break-it exercises (predict first):

1. Stop the receiver for 5 minutes. Does pending keep growing, and does catch-up take longer?
2. Set `sample_limit` to 250 for team-a. What happens to its 200-series scrape when one more metric is added?
3. Drop the offending label with `metric_relabel_configs` in team-b's job. Does the limit still trigger?
4. Restart the sender during the outage. Is anything lost?
5. Size SD-10 with a 60-second scrape interval. What changes, and what does not?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| A team's dashboards go blank at once | Its scrape exceeded `sample_limit`; whole scrape refused | `up == 0`, limit counter rising | Find and drop the label; then revisit the limit |
| Platform memory doubled overnight | A job without limits exploded, or churn from deploys | `prometheus_tsdb_head_series` by job | Limits per job and tenant; churn budget |
| Gaps in central data after a store outage | Outage longer than the WAL keeps unsent data (~2 h) | Remote-write lag before the gap | Alert on lag; shorten store outages |
| Alerts did not fire during the store's outage | Rules evaluated only centrally | Rule placement | Critical rules at the cluster |
| Remote write falls behind under normal load | Shards, network or receiver too slow | Lag growing, pending high | Tune shards and capacity; scale the receiver |
| Queries time out for everyone | One expensive query or dashboard | Query logs by tenant | Query limits, recording rules, caching |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| One Prometheus per cluster, federation | Simple, independent | Global queries hard; retention per server |
| Remote write to a scaled store (Mimir, Thanos, Cortex style) | Global view, long retention, tenancy | A distributed system to run |
| Managed metrics service | Nothing to operate | Cost per series or sample; limits; data leaves |
| Strict per-scrape limits | One team cannot break others | A team loses all its metrics when it crosses |
| Store-side tenant limits only | Teams keep partial data | Collection layer still exposed |
| Long retention at full resolution | Simple queries | Storage cost; downsample older data instead (practice) |

Default for SD-10: Prometheus or an agent per cluster with scrape limits and local critical alerts, remote write to a
replicated multi-tenant store with per-tenant limits, object storage for long retention, Alertmanager in HA with
owner routing, and meta-monitoring from outside.

## Production concerns

- **Series budgets per team**, visible on dashboards, with alerts before limits.
- **Remote-write lag** as a platform SLI; outages of the store measured against the WAL's window.
- **Churn** from deploys and autoscaling budgeted in memory.
- **Query protection**: frontend limits, timeouts, recording rules for heavy dashboards.
- **Cost attribution** by tenant: series and samples drive it.
- **Meta-monitoring** and a dead-man's switch outside the platform.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Metrics cost scales with traffic." | With series: labels and instances. One unbounded label multiplied a team's series by 100 in the lab. |
| "A sample limit drops the extra series." | It refuses the whole scrape: team-b's `up` went to 0 and all its metrics went stale. |
| "Remote write loses data when the store is down." | Not for about 2 h: the lab's 60-s outage left no gap and caught up in seconds. |
| "Central alerting is enough." | Rules evaluated only in the store are blind while it is down. |
| "Bytes per sample decides the size." | Disk, yes (1-2 bytes); memory follows series and churn. |

## Interview section

### Say it out loud (about 60 seconds)

> For 2,000 services I would estimate active series first: about 20 million at 15-second scrapes is 1.3 million
> samples a second, so a horizontally scaled, replicated store, plus a Prometheus or agent per cluster that scrapes
> locally, evaluates critical alerts locally, and remote-writes everything with the team as tenant. Limits at both
> layers. In a lab a 20,000-series explosion with a sample limit refused that team's whole scrape and spared the
> server; without the limit, 20,000 series landed in the server and the central store. Remote write reads from the WAL
> and retries: a 60-second store outage left no gap and caught up in seconds, and the documented window before loss is
> about two hours. Meta-monitoring runs outside the platform.

### Fundamental

**Q1. What drives the cost of a metrics platform?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Series as the unit.

**Strong answer.** Active series. Each is in memory (G3 measured about 1.5 to 2 KB resident per head series in
Prometheus), and series seen in the last few hours stay there, so churn counts too. Samples a second set ingest CPU,
and disk is about retention times samples a second times 1 to 2 bytes. Series come from labels times instances, so one
unbounded label, such as a user ID, multiplies them. That is why limits and budgets are per team.

**Follow-ups.** *How do you find the culprit?* Series by metric name and label from the TSDB status or a
`count by (__name__)` query (practice). *Scrape interval?* Halving it doubles samples, not series.

</details>

**Q2. What does `sample_limit` do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Exact behaviour of the guardrail.

**Strong answer.** Per scrape: if more samples than the limit remain after metric relabelling, the entire scrape is
treated as failed. In the lab, team-b's scrape was refused (`up` 0) when its exporter jumped to 20,000 series. The
server's head stayed put for that job, and team-a was unaffected. A control job without a limit added 20,000 series.
The team loses all its metrics, so alert the owner on `up == 0` and on the limit counter.

**Follow-ups.** *Does relabelling help?* Yes: dropping the bad label in `metric_relabel_configs` happens before the
limit check (G3 measured).

</details>

### Senior

**Q3. The central metrics store was down for an hour. What was lost?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Remote write semantics.

**Strong answer.** Probably nothing. Remote write reads from the WAL and retries. When queues fill it pauses reading
the WAL instead of dropping. Prometheus documents no loss unless the endpoint is down for more than about 2 hours,
when the WAL is compacted. In the lab, a 60-second outage left 5 samples in every 10-second window at the receiver,
and the sender caught up within seconds. What was affected: anything evaluated centrally (alerts, SLO reports) was
blind during the hour and briefly stale afterwards.

**Follow-ups.** *What would you alert on?* Remote-write lag per sender, well under two hours. *Sender restarts during
the outage?* The WAL persists across restarts if its volume does (practice; the break-it exercise tests it).

</details>

**Q4. One team's deploy added a user-ID label. Walk through the incident and the prevention.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Containment and process.

**Strong answer.** With limits: their scrape is refused, their dashboards go blank, other teams carry on. Find the
label from the limit counter and the exporter's output, drop it with relabelling or roll back, and the scrape
recovers. Without limits: the shared server's memory jumps (20,000 extra series in the lab) and series stay in memory
for hours even after the fix, so others are at risk. Prevention: limits per scrape and per tenant, a lint in CI for
label cardinality, series budgets on dashboards.

**Follow-ups.** *Why not just raise the limit?* It moves the problem to memory and cost for everyone.

</details>

### Staff

**Q5. Build or buy a metrics platform for 2,000 services?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cost and operating load as design inputs.

**Strong answer.** Start from the numbers: about 20 million series, 1.3 million samples a second, retention needs.
Building means running a distributed store. Mimir's published ratios suggest on the order of 200 ingester cores and
500 GB of memory with replication, plus headroom, object storage and a team to run it. Buying means paying per series
or sample, accepting the vendor's limits, and sending data out. The deciding factors are cost at your series count,
the team you have, data residency, and how much custom tenancy you need. Either way, collection stays in each cluster
with local alerting and limits. Those parts are yours regardless.

**Follow-ups.** *What would make you switch later?* Costs at a higher series count, or limits that block teams.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Units | active series (memory), samples a second (ingest), retention x samples x 1-2 B (disk) |
| SD-10 | 20 M series, 1.33 M samples/s, 2.6 TB per 15 days; one head 30-41 GB (G3 ratio) |
| Mimir ratios | distributor 1 core + 1 GB per 25 k samples/s; ingester 1 core, 2.5 GB, 5 GB disk per 300 k series, RF 3; +50% |
| sample_limit (measured) | over the limit the whole scrape fails (`up` 0); control job without it added 20,000 series |
| Remote write (measured) | 60-s outage: no gap, nothing failed, caught up in 4-7 s; documented loss after ~2 h |
| Design | collect and alert locally per cluster; remote write to a multi-tenant store; limits at both layers; meta-monitor outside |

## Self-check

1. A team's dashboards all went blank at once but their service is fine. What is the likely cause?
2. Why does series churn matter even when the number of live series is constant?
3. How long can the central store be down before remote-write data is lost, and why?
4. Why evaluate critical alerts in each cluster as well as centrally?
5. Which single number would you ask for first when sizing a metrics platform?

<details markdown="1"><summary>Answers</summary>

1. Their scrape exceeded `sample_limit`: the whole scrape is refused, `up` is 0, every metric goes stale.
2. Series seen in the last few hours stay in the head's memory (G3), so churn adds memory even when live series stay
   flat.
3. About 2 hours, per the documentation: unsent data stays in the WAL until it is compacted.
4. Central evaluation is blind while the store or the network to it is down, and stale while remote write catches up.
5. Active series (instances times series per instance), with churn.

</details>

## Sources

- Prometheus documentation: storage (1-2 bytes per sample, disk formula); configuration (`sample_limit`: the entire
  scrape treated as failed); remote write tuning (queues reading the WAL, blocking instead of dropping, retries without
  loss unless down for more than 2 hours, memory use).
  <https://prometheus.io/docs/prometheus/latest/storage/>,
  <https://prometheus.io/docs/prometheus/latest/configuration/configuration/>,
  <https://prometheus.io/docs/practices/remote_write/>
- Grafana Mimir documentation: planning capacity (per-component ratios, replication factor 3, 50% headroom); about
  tenant IDs. <https://grafana.com/docs/mimir/latest/manage/run-production-environment/planning-capacity/>,
  <https://grafana.com/docs/mimir/latest/configure/about-tenant-ids/>
- Handbook: [G3](../07-observability-sre/03-prometheus-internals.md) (bytes per series, churn, limits),
  [G2](../07-observability-sre/02-burn-rate-alerting.md), [G7](../07-observability-sre/07-opentelemetry-tracing.md),
  [G8](../07-observability-sre/08-logging-loki-elk.md), [G10](../07-observability-sre/10-alert-design-on-call.md).
- Lab: `labs/21-system-design/run-k4.sh`, `k4/exporter.py`, `k4/prometheus.yml`, `estimate.py`; runs 2 and 3.
