# Prometheus

Questions on the Prometheus data model, TSDB internals, cardinality, PromQL and scaling. Each entry has a
spoken answer, a follow-up chain and the weak answer to avoid. Entries are added with chapters G3, G4 and G5.

---

### PROM-01 What is a series, and why does cardinality matter so much in Prometheus?

`SRE, Platform · fundamental · data model`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The cost model behind every Prometheus design decision.

**Strong spoken answer.** A series is a metric name plus one exact set of label values, including the
`job` and `instance` labels added at scrape time. Labels multiply: a four-bucket histogram is seven series
per label combination, so adding `code` with 5 values and `path` with 50 makes it 1,750 per instance. Memory
follows the series in the in-memory head: in a lab, heap grew by about a kilobyte and resident memory by
one and a half to two per series before any history, so a million series is several gigabytes. That
is why unbounded label values (user IDs, request IDs, raw
paths) are forbidden, and why the instrumentation guide asks to keep most metrics' cardinality under 10.

**Follow-up chain.**

1. *Where do you see it?* `/api/v1/status/tsdb` and `promtool tsdb analyze`, which list the labels and metrics
   with the most values.
2. *What if you need per-user detail?* Logs or traces (G7, G8), not metric labels.

**Weak answer and red flags.** "Prometheus stores metrics, labels are free." Counting metric names instead of
series.

**Chapter:** [G3](../07-observability-sre/03-prometheus-internals.md#what-a-series-is-measured).

</details>

### PROM-02 Memory on our Prometheus doubles after every deploy and then falls back hours later. Explain.

`SRE, Platform · senior · TSDB`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Churn and head truncation.

**Strong spoken answer.** That is churn. A deploy replaces pods, so every series with a `pod` label (or a
container ID) gets new label values: new series. The old ones are marked stale, so they disappear from
queries, but they stay in the head, with their index entries and chunks, until the head is compacted into a
block and truncated, about every two hours. In a lab, four changes of label values left 20,000 live series
but added about 80,000 series to the head, and only the compaction removed them. (Prometheus 3.16 also has
an experimental `stale_series_compaction_threshold` that compacts stale series early.) Fixes: drop
pod-level labels where they add nothing, aggregate in recording rules, and watch
`rate(prometheus_tsdb_head_series_created_total[5m])` as well as head series.

**Follow-up chain.**

1. *Would a restart help?* No: the WAL replay rebuilds the same head.
2. *Why do rejected scrapes matter?* A scrape refused by `sample_limit` still created up to the limit's
   worth of new series in the head in the lab before it was rejected.

**Weak answer and red flags.** "It is a memory leak." "Add more memory" with no cause.

**Chapter:** [G3](../07-observability-sre/03-prometheus-internals.md#churn-why-memory-grows-when-the-live-series-count-does-not-measured).

</details>

### PROM-03 Walk me through what happens to a sample from scrape to disk, and on restart.

`SRE, Platform · senior · TSDB`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The storage engine end to end.

**Strong spoken answer.** The scrape is parsed, relabelled and appended to the head: the in-memory series
gets the sample in its open chunk, and the append is written to the write-ahead log in 128 MB segments.
Full chunks are memory-mapped to `chunks_head/`. Every two hours of data, the head's oldest range is
compacted into an immutable block (index, chunks, `meta.json`, tombstones) and the head is truncated; blocks
are merged later, up to 10% of retention or 31 days, and retention deletes whole blocks. On restart,
Prometheus replays the mmapped chunks and the WAL to rebuild the head before it becomes ready; in a lab even
a SIGKILL kept every sample up to the kill and lost only the scrapes missed while it was down. The
memory-snapshot-on-shutdown feature writes the chunks on a clean stop so the next start replays less of the
WAL; at the lab's small scale it made no measurable difference.

**Follow-up chain.**

1. *Disk sizing?* About 1 to 2 bytes per sample in blocks. Size-based retention counts the WAL and head
   chunks but deletes only blocks, so leave room for their two-hourly peak and for compaction (the
   documentation suggests a retention size of at most 80 to 85% of the disk).
2. *Out-of-order samples?* Rejected unless `out_of_order_time_window` is set.

**Weak answer and red flags.** "It writes every sample to a file per metric." "It keeps everything in memory."

**Chapter:** [G3](../07-observability-sre/03-prometheus-internals.md#on-disk-and-what-happens-on-restart-measured).

</details>

### PROM-04 Why must `rate` come before `sum`, and what is the difference between `rate`, `irate` and `increase`?

`SRE, DevOps · fundamental · PromQL`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Counter semantics.

**Strong spoken answer.** `rate` computes the per-second increase per series, detecting resets when a value
drops. Summing counters first hides one series' restart inside the sum, and `rate` then reads the drop as a
reset of the sum: in a lab one restart turned a true 1.33 per second into 9.68, while `sum(rate(...))` gave
1.30. `increase` is `rate` times the range, extrapolated, so a counter that grows one at a time gave 1.333
and 0 over one minute; Prometheus 3's `anchored` modifier gives exact differences. `irate` uses only the
last two samples, so it is responsive but a 60-second graph step missed a spike entirely. Use `rate` over at
least four scrape intervals for alerts and graphs.

**Follow-up chain.**

1. *Why did a one-minute range at 15-second scrapes hold 4 samples?* Ranges are left-open in Prometheus 3.
2. *Rate over a 1-minute range with a 60-second scrape?* Empty: one sample.

**Weak answer and red flags.** "`irate` is more accurate." "`increase` counts events exactly."

**Chapter:** [G4](../07-observability-sre/04-promql.md#counter-resets-and-why-rate-comes-before-sum-measured).

</details>

### PROM-05 Our p99 latency panel shows exactly 0.5 s most of the time. What is going on, and what would you change?

`SRE, Performance · senior · histograms`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Histogram quantile mechanics and native histograms.

**Strong spoken answer.** First check whether 0.5 s is the largest finite bucket: when a quantile falls in
the `+Inf` bucket, `histogram_quantile` returns the upper bound of the highest finite bucket, so a p99 pinned
at exactly 0.5 s means the real p99 is somewhere above it, and the service is slower than the panel says; add
buckets above. Otherwise, the function only knows bucket counts and interpolates linearly inside the bucket
where the quantile falls. In a lab, requests all at 50 ms
in a 0 to 100 ms bucket read as a p90 of 99 ms, and a p99 of 0.442 s read as 0.490 s with four buckets. Check
the bucket layout, aggregate correctly (`sum by (le)` of rates, never the average of per-instance
quantiles, which gave 0.52 s for a true 0.05 s), add buckets around the values that matter, or move to native
histograms: one series with exponential buckets, which stayed within 1.4% of the exact quantiles in the lab
against up to 14.5% off for four classic buckets. For SLOs, use the fraction of requests under a threshold.

**Follow-up chain.**

1. *What do native histograms need?* Client support and a protobuf scrape (`scrape_native_histograms`), and
   dashboards that no longer use `_bucket`.
2. *Summaries instead?* Accurate per instance within their configured error, but not aggregatable.

**Weak answer and red flags.** "The service is just consistently at 500 ms." Averaging p99s across pods.

**Chapter:** [G4](../07-observability-sre/04-promql.md#classic-histogram-quantiles-measured-exact-data).

</details>

### PROM-06 A ratio alert never fired during an outage. What PromQL mistakes would you look for?

`SRE, DevOps · senior · PromQL`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Silent failures in expressions.

**Strong spoken answer.** PromQL fails silently by returning nothing, and nothing never fires. Label
mismatches: in a lab, dividing errors (with a `code` label) by requests returned an empty result until
`ignoring(code)` and `group_left` were added. NaN: with zero traffic the ratio was 0/0, NaN, and every
comparison with NaN except `!=` is false. Missing series: a scrape that fails or a renamed metric leaves the
selector empty. Too-short ranges: `rate` over a window with one sample is empty. Missing `le`: an empty result
with only a warning. Joins: an info-metric join failed outright when two versions overlapped for one
instance (synthetic data); `topk by (instance) (1, ...)` on the info side fixed it. So I test alert rules with `promtool test rules`
against those cases, lint them (Pint), and add `absent()` companions.

**Follow-up chain.**

1. *How do you find such rules in production?* Rules whose selectors match no series, or that have never
   been pending.
2. *Is `or vector(0)` the fix?* Sometimes for dashboards; in alerts it can hide missing data.

**Weak answer and red flags.** "The threshold was too high" without checking whether the expression returned
anything.

**Chapter:** [G4](../07-observability-sre/04-promql.md#vector-matching-measured).

</details>

### PROM-07 The central metrics store was down for an hour. Which data was lost, and what else went wrong?

`SRE, Platform · senior · remote write`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Remote write semantics and where alerts are evaluated.

**Strong spoken answer.** Probably no data. Remote write reads from the WAL, queues per shard and retries. When the
queues fill, Prometheus pauses reading the WAL rather than dropping samples. The documentation says data is lost only if
the endpoint stays down for more than about 2 hours, when the WAL is compacted. In a lab, stopping the receiver for 60
seconds left five samples in every 10-second window at the receiver, no failed samples, and catch-up within a few
seconds. What did go wrong: rules and SLO reports evaluated only in the central store were blind for the hour and
stale while it caught up. So critical alerts should also be evaluated in each cluster's Prometheus, and remote-write
lag should page well before two hours.

**Follow-up chain.**

1. *Which metrics show the lag?* The sender's highest WAL timestamp against the queue's highest sent timestamp.
2. *Pending samples stopped growing during the outage. Why?* The queues were full; WAL reading paused.

**Weak answer and red flags.** "Everything during the outage is gone." "Remote write buffers in memory only."

**Chapter:** [K4](../11-system-design/04-observability-platform.md#deep-dive-2-remote-write-when-the-store-is-down-measured).

</details>

### PROM-08 One team added a user-ID label. How does a shared metrics platform stop that from hurting everyone?

`SRE, Platform · senior · cardinality`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Guardrails and their cost.

**Strong spoken answer.** With a per-scrape `sample_limit`, a scrape that returns more samples than the limit after
metric relabelling is refused as a whole. In a lab, a team's exporter went from 200 to 20,000 series. With the limit,
its job went to `up` 0 and added nothing. A control job without a limit, scraping the same exporter, added 20,000
series to the shared server and, through remote write, to the central store; another team kept scraping normally. The
cost is that the offending team loses all its metrics at once, so alert the owner on `up == 0` and on the limit
counter. Add per-tenant limits in the store, a cardinality lint in CI, and series budgets on dashboards.

**Follow-up chain.**

1. *Fix in place?* Drop the label with `metric_relabel_configs`; relabelling happens before the limit check.
2. *Why not raise the limit?* Memory and cost move to everyone; series stay in memory for hours (churn).

**Weak answer and red flags.** "Prometheus drops the extra series." "Add more memory."

**Chapter:** [K4](../11-system-design/04-observability-platform.md#deep-dive-1-one-teams-cardinality-explosion-measured).

</details>

### PROM-09 The central metrics store was down for an hour. Did you lose data?

`SRE · senior · remote write`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** How remote write buffers.

**Strong spoken answer.** Probably not. Remote write reads samples from the WAL; when a queue fills, Prometheus stops
reading the WAL rather than dropping samples, and retries 5xx and timeouts. The Prometheus docs say data is safe
unless the endpoint stays down for more than two hours, when the WAL is compacted. In a handbook lab a 140-second
Mimir outage left no gap: pending samples capped near the queue's capacity, nothing failed, and the queue caught up
in seconds. I would confirm with the failed-samples counter and by querying the window, and watch Prometheus's disk
and memory during long outages.

**Follow-up chain.**

1. *What is not retried?* 4xx responses such as limit violations: those batches are dropped.

**Weak answer and red flags.** "Everything during the outage is gone."

**Chapter:** [G5](../07-observability-sre/05-scaling-prometheus.md).

</details>

### PROM-10 How do you measure remote write lag?

`SRE · senior · pipeline monitoring`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing which timestamp to trust.

**Strong spoken answer.** As the newest sample appended to the WAL minus the newest sample sent:
`prometheus_remote_storage_highest_timestamp_in_seconds - prometheus_remote_storage_queue_highest_sent_timestamp_seconds`.
Using the queue's own highest timestamp is a trap: while the queue is blocked it stops reading the WAL, so that
timestamp stops too. In a lab, the queue-based lag stayed flat at about 35 seconds through a 140-second outage while
the correct one grew to 145 seconds.

**Follow-up chain.**

1. *What else do you alert on?* `samples_failed_total` (non-retried), `samples_retried_total`, shards at maximum.

**Weak answer and red flags.** Only checking that the receiver is up.

**Chapter:** [G5](../07-observability-sre/05-scaling-prometheus.md).

</details>

### PROM-11 One tenant keeps blowing up the shared metrics store. What do you do?

`Platform · senior · cardinality`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Limits and design.

**Strong spoken answer.** Immediately, a per-tenant series limit in the store (Mimir's `max_global_series_per_user` in
runtime overrides). Know what it does: in a lab, Mimir kept the tenant at 300 series, including Prometheus's own `up`
and `scrape_*` series, ingested the samples for existing series and rejected the new ones with a 400; the sender
counted the whole batch as failed and did not retry. Then fix the cause with the team: drop the offending label at
the source or with `write_relabel_configs`, pre-aggregate with recording rules, and show them their usage against
the limit.

**Follow-up chain.**

1. *How do they notice?* Alerts on the store's rejections for their tenant and on the sender's failed samples.

**Weak answer and red flags.** "Give them a bigger limit."

**Chapter:** [G5](../07-observability-sre/05-scaling-prometheus.md), [G3](../07-observability-sre/03-prometheus-internals.md).

</details>
