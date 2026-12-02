# G5 Scaling Prometheus: Thanos, Mimir, VictoriaMetrics

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-03
**Prerequisites:** [G3](03-prometheus-internals.md) (TSDB, WAL, cardinality, measured), [G4](04-promql.md),
[C25](../03-kubernetes/25-scale-limits.md) (scale is an envelope).

**Progress**

- [ ] I can compare federation, the Thanos sidecar model and remote write to a central store
- [ ] I can say what remote write does when the receiver is down, and what it drops
- [ ] I can enforce and explain per-tenant cardinality limits
- [ ] I can choose an architecture for hundreds of clusters and defend it

## Why this exists

One Prometheus per cluster is simple and reliable; global views, long retention and many tenants are not.
Interviews ask: *which architecture for 500 clusters? what does remote write lose under back-pressure? how do you
control tenant cardinality?* This chapter measures the remote write path in Docker: one Prometheus v3.16.0 writing to
Grafana Mimir 3.2.6 (multi-tenant, with a per-tenant series limit) and to VictoriaMetrics v1.156.0, then a tenant
that exceeds its limit and a receiver outage. Lab: `labs/14-slo-burn-rate/run-g5.sh`, 2026-12-03, runs 2 and 3 (run 1 passed too, with a lag figure that turned out to be misleading; below).

## Mental model

```text
 federation      a global Prometheus scrapes /federate of others: aggregates only, the global one is a bottleneck
 sidecar model   Thanos: Prometheus keeps recent data; a sidecar uploads 2 h blocks to object storage and serves queries;
                 Querier fans out to sidecars and Store Gateways; Compactor downsamples and applies retention
 remote write    Prometheus (or an agent) pushes samples from its WAL to a central store: Mimir, Thanos Receive,
                 VictoriaMetrics, Cortex, managed services
 the WAL is the buffer: queue -> shards -> HTTP; 5xx and timeouts are retried; 4xx are dropped
 tenancy         header (X-Scope-OrgID) per remote_write; limits per tenant (series, ingestion rate, labels)
```

## How it actually works

### The setup (measured)

Two exporters served `g5_items_total` with 2,000 series (job `big`) and 200 series (job `small`) every 5 s. Prometheus
had three `remote_write` blocks: two to Mimir, each with `write_relabel_configs` keeping one job and an
`X-Scope-OrgID` header for tenant `big` or `small`, and one to VictoriaMetrics with everything. Mimir's runtime
configuration overrode `max_global_series_per_user` to 300 for tenant `small` (default 10,000). After about 90 s of
ingest, Mimir held 2,000 series for `big` and 200 for `small`, VictoriaMetrics 2,200; memory was Mimir 84 to 85 MiB, VictoriaMetrics 101 to 115 MiB and Prometheus 46 to 47 MiB of working set (`docker stats`).

### A tenant over its series limit (measured)

The `small` exporter went from 200 to 500 series:

| Observation | Value |
|---|---|
| Series Mimir kept for the tenant | **295** of 500, and 300 in all: Prometheus's own `up` and `scrape_*` series for the target count against the limit |
| An existing series in the same requests | Still received 5 of 6 expected samples in 30 s: **partial ingestion** |
| Mimir's log | `per-user series limit of 300 exceeded`; the request "may have been partially ingested", HTTP 400 |
| Prometheus's queue | `samples_failed_total` 0 to **4,040**, `samples_retried_total` **0**; log `non-recoverable error ... failedSampleCount=505` |
| VictoriaMetrics (no limit configured) | All 500 series |

Two lessons. A 4xx is **not retried**: Prometheus counts the whole batch as failed, although the store kept part of
it, so `samples_failed_total` overstates the loss and dashboards built on the store show a tenant whose new series
silently never arrive. And the limit counts every series of the tenant, including the ones Prometheus adds per
target. Alert on the store's rejections per tenant (Mimir's log named the tenant and the limit) and on the sender's
failed counter, and tell teams what limit they are near before they hit it.

### The receiver down for 140 seconds (measured)

Mimir was stopped; Prometheus kept scraping:

| Time into the outage | Pending samples | Retried | Failed | Behind (newest WAL sample - newest sent) | Queue's own view |
|---|---|---|---|---|---|
| ~31 s | 12,059 to 13,999 | | 0 | 35 to 36 s | 30 to 35 s |
| ~67 s | 12,059 to 13,999 | | 0 | 71 to 73 s | 30 to 35 s |
| ~139 s | 12,059 to 13,999 | 1,140 to 44,000 (retries depend on back-off) by the end | 0 | 145 to 146 s | 30 to 35 s |
| After restart | | | 0 | caught up in **7 s** | |

Afterwards, one series had **12 of 12** expected samples in the 60 s in the middle of the outage: no gap. The
Prometheus remote write documentation explains why: each queue reads from the WAL, and when a shard's queue is full
Prometheus stops reading the WAL rather than dropping samples; failures are retried without loss **unless the
endpoint stays down for more than 2 hours**, after which the WAL is compacted and unsent data is lost. The pending
count stopped at about 12,000 to 14,000 (the queue's capacity) and stayed there.

A monitoring trap, found in the first run: the queue's own highest timestamp also stops advancing while it is
blocked, so lag computed from it stayed flat at about 35 s through the whole outage. Lag must be measured against
`prometheus_remote_storage_highest_timestamp_in_seconds` (the newest sample appended at all), which grew from 35 s
to 145 s as expected. Alert on that difference.

### The architectures (documentation and practice)

| | Federation | Thanos (sidecar) | Remote write to Mimir / Thanos Receive / VictoriaMetrics cluster |
|---|---|---|---|
| Data path | Global Prometheus scrapes aggregates | Blocks uploaded from each Prometheus to object storage | Samples pushed continuously |
| Recent data | In each Prometheus | In each Prometheus (Querier fans out to sidecars) | In the central store's ingesters or storage nodes |
| Long-term | Retention of the global server | Object storage, Compactor downsamples | Object storage (Mimir, Thanos Receive) or the store's disks (VictoriaMetrics) |
| Failure of the edge | Global view loses that cluster | Recent data of that cluster unavailable to queries | Central data complete up to the outage; WAL buffers up to ~2 h |
| Multi-tenancy | No | Via external labels and query tenancy | First-class (Mimir tenants, limits per tenant) |
| Cost of operation | Low | Sidecars + Querier + Store + Compactor | A distributed system (Mimir: distributor, ingester, querier, store-gateway, compactor) or VictoriaMetrics cluster (vminsert, vmstorage, vmselect) |

Thanos's own documentation describes its components: the sidecar reads Prometheus's data for queries and uploads it
to object storage, the Store Gateway serves the bucket, the Compactor compacts, downsamples and applies retention, and
the Receiver ingests remote write.

**For 500 clusters (practice):** a Prometheus (or agent) per cluster for local alerting, remote write to a central,
multi-tenant store (Mimir, Thanos Receive, VictoriaMetrics cluster or a managed service), tenants per team or
environment with series and ingestion limits, recording rules that pre-aggregate before sending, and object storage
for retention. Keep alerting that must survive the network local; send what needs a global view centrally.

### Controlling cardinality (practice, with G3)

Limits are the last line; design is the first: drop high-cardinality labels at the source (`metric_relabel_configs`)
or before sending (`write_relabel_configs`), keep request IDs and user IDs out of labels, pre-aggregate with
recording rules, set per-tenant series and label limits in the store, and show teams their usage. G3 measured how
cardinality drives Prometheus memory; the same series count drives the central store's cost per tenant.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g5.sh   # about 6 minutes; Docker; KEEP=1 keeps the containers
```

Exercises:

1. Add a `write_relabel_configs` rule that drops `shard` values above 250 for tenant `small`. Do the failures stop?
2. Stop Mimir for 5 minutes. How does pending behave, and how long does catch-up take?
3. Set `queue_config.max_shards: 1` and `capacity: 500` and repeat the outage. What changes?

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| A team's new metrics never appear centrally | Tenant series limit; 4xx not retried | Watch the store's rejections per tenant; raise the limit or cut labels |
| Gaps after a long outage | Receiver down longer than the WAL keeps data (~2 h) | Shorter outages, larger WAL retention where supported, local alerting |
| Lag dashboard says "35 s" during an outage | Queue's own highest timestamp stops while blocked | Lag from `highest_timestamp_in_seconds` - `queue_highest_sent_timestamp_seconds` |
| Prometheus memory grows after enabling remote write | Series cache and shard queues (about 25% per the docs) | Tune shards and capacity; fewer series |
| Global Prometheus overloaded | Federation of raw series | Federate aggregates only, or move to remote write / Thanos |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Federation | Simple, no new systems | Aggregates only; global server is a single point |
| Thanos sidecar | Keeps Prometheus as source of truth; object storage | Queries depend on every sidecar for recent data |
| Remote write to Mimir / Thanos Receive | Central, multi-tenant, limits | A distributed system to run |
| VictoriaMetrics | Efficient single node; cluster mode for scale | Different query extensions (MetricsQL); its own operations |
| Managed (Grafana Cloud, AMP, ...) | No store to run | Per-series pricing; limits set by the provider |

## Production and senior notes

- **Alert on the pipeline**: failed and retried samples, lag from the global newest timestamp, store rejections per
  tenant.
- **Local alerting stays local**: the central store is for global views and history.
- **Cardinality is a budget**: per tenant, visible, enforced.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Remote write loses data when the receiver is down." | Not within ~2 h: a 140 s outage left no gap (measured, docs). |
| "A rejected batch is lost entirely." | Mimir partially ingested it; Prometheus counted all 505 samples as failed (measured). |
| "The queue's lag metric shows the outage." | It stayed flat at ~35 s; lag from the global newest timestamp grew to 145 s (measured). |
| "The series limit counts my metrics." | It counted Prometheus's `up` and `scrape_*` series too (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> For hundreds of clusters I keep a Prometheus or agent per cluster for local alerting and remote-write to a central
> multi-tenant store such as Mimir, Thanos Receive or VictoriaMetrics, with tenants per team and per-tenant series and
> ingestion limits. Remote write reads from the WAL: in a lab a 140-second receiver outage left no gap, because
> Prometheus stops reading the WAL when its queue is full and retries, and the docs say data is safe for about two
> hours. What it does not retry is a 4xx: a tenant over its series limit had batches dropped on the sender while the
> store kept part of them. I alert on lag measured from the newest WAL sample, because the queue's own metric stayed
> flat during the outage, and I control cardinality at the source with relabelling and recording rules.

### Fundamental

**Q1. Federation versus remote write?** Federation pulls aggregates from other Prometheus servers on a schedule;
remote write pushes every sample from the WAL to a central store as it is written.

### Senior

**Q2. What does remote write lose under back-pressure?** Nothing within about two hours of WAL; 4xx responses are not
retried and their batches are dropped.

**Q3. How do you control tenant cardinality?** Per-tenant series and label limits in the store, relabelling at source
or before sending, recording rules, visibility for teams.

### Staff

**Q4. Design metrics for 500 clusters across three regions.** Agents or Prometheus per cluster, remote write to a
regional or global multi-tenant store on object storage, tenants and limits, recording rules at the edge, local
alerting, pipeline SLOs (lag, failed samples), and a cost model per series.

## One-screen cheat sheet

| | |
|---|---|
| Remote write path | WAL -> queue -> shards -> HTTP; full queue blocks WAL reading |
| Retries | 5xx and timeouts retried; 4xx dropped; ~2 h of WAL before loss |
| Lab outage (140 s) | pending ~12-14k, failed 0, caught up in 7 s, no gap |
| Lab over-limit | Mimir kept 300 series incl. up/scrape_*; sender failed 4,040, retried 0; partial ingestion |
| Lag | `highest_timestamp_in_seconds - queue_highest_sent_timestamp_seconds` |
| Tenancy | `X-Scope-OrgID` header per remote_write; per-tenant overrides in runtime config |
| Thanos | sidecar, Querier, Store Gateway, Compactor, Receiver |

## Self-check

1. Why was there no gap after the outage?
2. Why did `samples_failed_total` overstate the loss for the tenant over its limit?

<details markdown="1"><summary>Answers</summary>

1. Prometheus stopped reading the WAL when the queue filled and retried; the data stayed in the WAL until Mimir
   came back, well within the ~2 h before compaction.
2. Mimir ingested the samples for existing series and rejected only the new ones, but returned 400 for the request,
   and Prometheus counted the whole batch as failed.

</details>

## Sources

- Prometheus docs: Remote write tuning (WAL-based queues, 2-hour loss window, memory). <https://prometheus.io/docs/practices/remote_write/>;
  Configuration (`remote_write`, `write_relabel_configs`, headers). <https://prometheus.io/docs/prometheus/latest/configuration/configuration/>
- Grafana Mimir docs: Get started (monolithic mode). <https://grafana.com/docs/mimir/latest/get-started/>; Runtime
  configuration (per-tenant overrides). <https://grafana.com/docs/mimir/latest/configure/about-runtime-configuration/>;
  Authentication and authorisation (`X-Scope-OrgID`). <https://grafana.com/docs/mimir/latest/manage/secure/authentication-and-authorization/>
- Thanos docs: Quick tutorial (components). <https://thanos.io/tip/thanos/quick-tutorial.md/>
- VictoriaMetrics docs: Single-node and cluster versions. <https://docs.victoriametrics.com/victoriametrics/single-server-victoriametrics/>
- Handbook lab: `labs/14-slo-burn-rate/run-g5.sh` (Prometheus v3.16.0, Mimir 3.2.6, VictoriaMetrics v1.156.0; 2026-12-03).
