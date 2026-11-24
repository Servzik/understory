# G3 Prometheus internals

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G1](01-slis-slos-error-budgets.md) for why the metrics matter; basic PromQL. Querying in
depth is [G4](04-promql.md); scaling beyond one server (Thanos, Mimir, remote write) is G5.

**Progress**

- [ ] I can say what a series is and roughly what one costs in memory
- [ ] I can explain the head block, the WAL, head chunks, blocks and compaction, and what happens on restart
- [ ] I can explain staleness, and why explicitly timestamped and pushed metrics behave differently
- [ ] I can diagnose "Prometheus ran out of memory" and name the controls (limits, relabelling, analysis)
- [ ] I can argue pull versus push, including when the Pushgateway is right
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Prometheus is the default metrics system in Kubernetes shops, and the questions about it are rarely about
syntax. They are "what is a series and what does one cost?", "why did Prometheus run out of memory after
someone added a label?", "pull or push?" and "what happens when it restarts?". Each has a mechanical answer
in the TSDB: an in-memory head that holds every series seen recently, a write-ahead log that makes it
durable, and two-hour blocks that make it cheap. The lab drives a real Prometheus with an exporter whose
series count and labels can be changed on demand, and measures memory per series, churn, staleness,
restarts and compaction.

## Mental model

```text
 target /metrics --scrape every N s--> parse --> relabel --> append to the HEAD (in memory)
                                                       |          one series per unique (metric name + label set)
                                                       |          open chunk per series, older chunks mmapped (chunks_head/)
                                                       +--> WAL (wal/, 128 MB segments): replayed on restart
 every 2 h of data: head --compact--> immutable BLOCK (index + chunks + meta.json + tombstones), head truncated
 blocks --compact--> larger blocks (up to 10% of retention or 31 d) --> deleted by retention (15 d default)
 staleness: a series missing from a scrape (or a failed scrape) gets a marker; queries stop returning it at once
 memory  ~ series in the head (all seen in the last ~2-3 h, live or not) x bytes per series, plus queries
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g3.sh` in `labs/14-slo-burn-rate`) builds
a small Go exporter (`exporter/main.go`, client_golang v1.25.0) that exposes as many `demo_series{id="..."}`
gauges as it is told to, starts it with a Pushgateway v1.11.4 and Prometheus v3.16.0 (scrape interval 5 s)
on a Docker network, and drives them through the HTTP API. Figures are from runs 6 and 6, which passed 9 of 9
checks each (runs 1 to 5 were of earlier versions or failed on script bugs; the lab page lists what they taught). Memory figures are Go heap in use after a forced garbage collection
(`/debug/pprof/heap?gc=1`), read from Prometheus's own `go_memstats_heap_inuse_bytes`.

### What a series is (measured)

A series is one metric name plus one exact set of label values. After a scrape of 1,000 gauges and one
classic histogram, the target's job had 1,007 samples per scrape: 1,000 `demo_series`, five
`demo_latency_seconds_bucket` (one per `le` value, including `+Inf`), `_sum` and `_count`. Prometheus attached
`job="demo"` and `instance="g3-exp:8080"` to each and added five series of its own per target: `up`,
`scrape_duration_seconds`, `scrape_samples_scraped`, `scrape_samples_post_metric_relabeling` and
`scrape_series_added`. A histogram with four buckets is therefore seven series per label combination, and
every label you add multiplies: a `code` label with 5 values and a `path` label with 50 turns one histogram
into 1,750 series per instance. The Prometheus instrumentation guide advises keeping most metrics' label
cardinality below 10.

### What a series costs (measured)

| demo_series exposed | Head series | Heap in use (after GC) | Resident memory | Scrape duration |
|---|---|---|---|---|
| | 0 | 2,887 | 33 MiB | 99 MiB | 0.00 s |
| 25,000 | 27,891 | 56 MiB | 141 MiB | 0.04 s |
| 50,000 | 52,891 | 92 MiB | 205 MiB | 0.05 s |
| 100,000 | 102,891 | 145 MiB | 280 MiB | 0.11 s |
| 200,000 | 203,781 | 263 MiB | 512 MiB | 0.27 s |

The heap grew linearly with head series, about **1,205 bytes per series** (least-squares fit, R²
0.999), so 200,000 series cost about 230 MiB of heap before any history; resident memory, which is
what a container limit sees, was roughly twice the heap. That figure is for series holding a few samples in
one open chunk. Each series also accumulates samples (compressed to about 1 to 2 bytes each, by the storage
documentation) in chunks of up to 120 samples, and each query that touches many series allocates on top, so
production servers plan with several kilobytes per active series plus headroom for queries and compaction.
The order of magnitude to remember: **about a kilobyte or more per series, before samples and queries**, so
a million series is gigabytes.

### Churn: why memory grows when the live series count does not (measured)

The exporter kept 20,000 live series but changed one label's values every three scrapes (as a new `pod`
label does on every rollout, or a request ID would on every request):

| Label values | Live series (`count(demo_series)`) | Head series | Heap |
|---|---|---|---|
| | first set | 20,000 | 224,774 | 266 MiB |
| second | 20,000 | 245,767 | 271 MiB |
| third | 20,000 | 266,760 | 283 MiB |
| fourth | 20,000 | 287,753 | 299 MiB |
| fifth | 20,000 | 308,746 | 368 MiB |

Four changes added 83,972 head series while the live count stayed at 20,000. A series that stops
receiving samples is marked stale (it disappears from queries) but stays in the head, with its labels in
the index and its chunk in memory, until the head is compacted and truncated (about every two hours with
default settings), so memory tracks *series seen in the last two to three hours*, not series alive now.
Each change added 20,993 head series rather than 20,000: by `/api/v1/series`, the extra came from
`demo_series` of the limited job, created by its rejected scrapes (see limits below). This is the usual answer to "Prometheus ran out of memory after a deploy": not more
traffic, but a high-churn label (pod names, container IDs, user or request IDs, unbounded paths) or a new
target with many series. Find it with the TSDB status page (`/api/v1/status/tsdb`, which in the lab named
`id` as the label with the most values) or `promtool tsdb analyze`, then drop or rewrite the label with
`metric_relabel_configs`, aggregate with recording rules, or cap targets with `sample_limit`.

### Staleness, explicit timestamps and targets that disappear (measured)

| Event (scrape interval 5 s) | What queries saw |
|---|---|
| `demo_flag` stopped being exposed | gone from instant queries after 5.1 s (one scrape: Prometheus wrote a staleness marker) |
| `demo_ts_gauge` (exposed with an explicit timestamp) stopped | still returned; at its timestamp + 299 s still 1, at + 301 s empty: it lived for the 5-minute lookback delta |
| The exporter container stopped | `up` became 0 after 6.2 s, and the target's series were already gone (a failed scrape marks all of them stale) |

Without staleness markers (Prometheus 1.x) every vanished series lingered for the 5-minute lookback, which
made `count()` and `sum()` wrong for minutes after every rollout. Samples with explicit timestamps (some
exporters, federation, pushed metrics with timestamps) do not get markers by default, so they still linger;
the `track_timestamps_staleness` scrape option changes that.

### Pull versus push, and the Pushgateway (measured)

| Step | Result |
|---|---|
| A batch job pushed `batch_last_success_timestamp_seconds` to the Pushgateway and exited | value visible after one scrape |
| 30 s later | unchanged, `up{job="pushgateway"}` = 1, age by query (`time() - ...`) 42 s: nothing marks it stale |
| `DELETE` of the job's group on the Pushgateway | gone from queries after 3.6 s |

Pull gives Prometheus control of the rate, a free health signal (`up`, which is the scrape itself), and
staleness when a target goes away; it needs service discovery and network reachability to every target.
Push suits short-lived jobs and targets behind NAT, but through the Pushgateway the pushed value is cached
forever, `up` describes the Pushgateway rather than the job, and the gateway is a single point of failure.
The Prometheus documentation recommends it essentially only for service-level batch jobs, whose result
should be a "last success" timestamp alerted on by age. For fleets that cannot be scraped, the modern
alternatives are remote write from an agent (Prometheus in agent mode, the OpenTelemetry Collector) or OTLP
ingestion (G5, G7).

### Limits: a whole scrape fails (measured)

With `sample_limit: 1000` and 20,000 series exposed, the target's scrape failed as a whole: `up` was 0, no
`demo_series` from that job were stored (not the first 1,000), the target's last error read
`sample limit exceeded`, and `prometheus_target_scrapes_exceeded_sample_limit_total` counted every failed scrape.
The limit does not make a rejected scrape free, though: when 20,000 new label values appeared, head series
grew by 20,993, which is 20,000 for the unlimited job plus 993 created by the rejected
attempts of the limited one before they reached the limit (1,000 minus the seven histogram samples the
exporter lists first). Those series hold no samples and leave at the next head truncation. When the exporter
dropped to 500 series, `up` went back to 1. That all-or-nothing behaviour is the point: a
limit protects the server from one bad deploy, and `up == 0` with that error is the alert. `label_limit`,
`label_name_length_limit` and `label_value_length_limit` work the same way, and `body_size_limit` caps the
response size.

### On disk, and what happens on restart (measured)

With 100,000 live series (and about 330,000 in the head after the churn and the limit test), the data directory held `wal/`
(22.3 MB in 1 segment segment), `chunks_head/` and a lock file; no blocks yet, because nothing was two
hours old. The lab restarted Prometheus three ways:

| Restart | WAL replay (from the log) | Ready after `docker start` returned | Data before the restart | Gap in `up` |
|---|---|---|---|---|
| | Graceful stop (SIGTERM) | 0.47 s | 0.5 s | all kept | 10 s |
| SIGKILL | 0.48 s | 0.5 s | all kept | 15 s |
| Graceful, with memory-snapshot-on-shutdown | 0.48 s | 0.5 s | all kept | 15 s |

All three kept every sample written before them: the WAL holds each appended sample, so even SIGKILL lost
only the scrapes that did not happen while the server was down (one or two 5-second intervals). Replay time
grows with the series and samples in the head; with real servers holding millions of series and two hours
of samples, start-up takes minutes, and during that time nothing is scraped and alerts do not evaluate. The
`memory-snapshot-on-shutdown` feature writes the in-memory chunks on a clean shutdown (the
`chunk_snapshot.*` directory appeared, and the log reported "Chunk snapshot loading time") so the next start
loads them instead of replaying the WAL; at the lab's scale the replay times did not differ consistently
(all about half a second to a second). The feature documentation says the snapshot reduces start-up time
because only the part of the WAL after the snapshot is replayed; it helps only after a graceful stop. Retention size and disk planning must include `wal/` and `chunks_head/`, which
the storage documentation notes are not counted by retention but peak every two hours.

### Compaction, blocks and head truncation (measured, with shortened block ranges)

Waiting two hours for the first block is impractical in a lab, so the last section restarted Prometheus with
the hidden test flags `--storage.tsdb.min-block-duration=2m --storage.tsdb.max-block-duration=2m` (the
default is two hours). Because the head already spanned more than one and a half block ranges, the first
compaction ran 11.4 s after start. Prometheus wrote 3 blocks, each a directory with
`chunks/`, `index`, `meta.json` and `tombstones`, and truncated the head from 330,292 to 143,450 series:
the churned series that no longer received samples were gone from memory. `promtool tsdb analyze` on the
newest block listed `id` (100,000 values) as the highest-cardinality label and `demo_series` as the
largest metric. In production the same thing happens every two hours, blocks are later merged into larger
ones (up to 10% of the retention time or 31 days), deletes through the admin API are tombstones until
compaction, and retention removes whole blocks.

### What the documentation adds

- **Sample format and size.** Samples are float64 values with millisecond timestamps (or native
  histograms), compressed with delta-of-delta timestamps and XOR values to about 1 to 2 bytes per sample;
  disk need is roughly retention × samples per second × bytes per sample.
- **Out-of-order samples** are rejected by default; `out_of_order_time_window` in the `tsdb` section of the
  configuration accepts them within a window (for remote write and backfill cases), at some cost.
- **Retention** is 15 days by default. In 3.16 the `--storage.tsdb.retention.*` flags are marked deprecated in
  favour of `storage.tsdb.retention.time` and `.size` in the configuration file (from `--help`).
- **Memory limits (measured in the lab's last section).** With a 512 MiB container limit, Prometheus 3.16
  set `GOMEMLIMIT` to 483,183,820 bytes, 90% of the limit (`--auto-gomemlimit`, on by default, ratio 0.9);
  with `--no-auto-gomemlimit` it stayed at Go's default of no limit. The garbage collector then works harder
  as the heap nears the limit instead of letting the kernel kill the process early; it does not make a server
  with too many series fit.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g3.sh          # about 7 minutes; needs Docker and Python
KEEP=1 bash labs/14-slo-burn-rate/run-g3.sh   # keep Prometheus on :9094, the exporter on :18081, the Pushgateway on :9095
```

What the lab used (all from the shell, through the HTTP API with Python's urllib):

```text
GET  /set?n=200000&gen=0                    (exporter: how many series, which label values)
GET  /api/v1/query?query=prometheus_tsdb_head_series
GET  /debug/pprof/heap?gc=1, then /metrics  (Prometheus: force a GC, read go_memstats_heap_inuse_bytes)
GET  /api/v1/status/tsdb, /api/v1/targets, /api/v1/series?match[]=...
PUT/DELETE /metrics/job/nightly             (Pushgateway)
promtool tsdb list /prometheus ; promtool tsdb analyze --limit=3 /prometheus
```

Break-it exercises (predict first):

1. Give the Prometheus container `--memory=300m` and step the exporter to 200,000 series. What fails first,
   and what does `GOMEMLIMIT` change?
2. Add `metric_relabel_configs` that drop the `id` label. What happens to the scrape, and why is that an
   error rather than a fix?
3. Churn 20,000 series ten times with the 2-minute block flags. How does head memory behave now?
4. Set `track_timestamps_staleness: true` on the demo job. How long does `demo_ts_gauge` linger?
5. Kill Prometheus with SIGKILL in the middle of a compaction. What does the next start log?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| OOM-killed after a deploy | New high-cardinality or high-churn label | `prometheus_tsdb_head_series` jump; `/api/v1/status/tsdb` top labels | Drop or rewrite the label (`metric_relabel_configs`), `sample_limit`, fix the instrumentation |
| Memory climbs every rollout, live series flat | Churn: old series stay in the head until truncation | `prometheus_tsdb_head_series_created_total` rate | Remove pod-level labels where not needed; aggregate |
| Target `up == 0`, error "sample limit exceeded" | Scrape over `sample_limit` rejected entirely | `/api/v1/targets` last error | Raise deliberately or reduce the target's series |
| Slow start, gap in data and alerts after restart | WAL replay of a large head | "WAL replay completed" duration in the log | Fewer series; graceful stops with memory snapshot; HA pairs |
| Disk full although retention is set | WAL, head chunks and in-progress compaction not counted | `du` of `wal/`, `chunks_head/` | Size retention at 80 to 85% of the disk (documentation) |
| Values linger 5 minutes after a target disappears | Explicit timestamps, no staleness markers | Metric exposed with timestamps | `track_timestamps_staleness`, or do not expose timestamps |
| A batch job's metric looks healthy for days after it stopped running | Pushgateway caches the last push | `time() - push_time_seconds` | Alert on the age of a last-success timestamp |
| Queries time out or OOM | Query touches too many series or samples | Query log, `--query.max-samples` errors | Recording rules, narrower selectors |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Pull (scrape) | `up` for free, rate control, staleness | Needs discovery and reachability |
| Push through the Pushgateway | Works for batch jobs | Values never expire, no per-job `up`, single point |
| Remote write from agents | Push-style collection at scale | Another system to run (G5); back-pressure handling |
| More labels | Richer slicing | Multiplicative series and memory |
| `sample_limit` per job | Protects the server | A whole target goes dark when exceeded |
| Short scrape interval | Finer resolution | More samples, more disk and CPU (series count unchanged) |
| Longer local retention | Fewer moving parts | Disk, slower compaction; long-term storage belongs in G5 systems |

## Production concerns

- **Watch the watcher:** alert on `prometheus_tsdb_head_series` growth, scrape failures, rule evaluation
  failures, WAL corruption counters and the Prometheus container's memory against its limit.
- **Budget cardinality** per team or job with `sample_limit` and label limits, and review
  `/api/v1/status/tsdb` regularly.
- **Run pairs** (two identical Prometheus servers) for availability; deduplicate in Thanos or Mimir (G5).
- **Size memory** from measured bytes per head series on your own data, plus room for queries and
  compaction; set the container limit and let `GOMEMLIMIT` follow it.
- **Graceful shutdown** (a long enough termination grace period) and the memory snapshot feature to shorten
  restarts.

## Common misconceptions

- **"A metric is a series."** One metric name with labels is many series; one histogram with four buckets
  is seven per label combination.
- **"Memory follows live series."** In the lab 20,000 live series held about 308,746 head series after four
  label changes.
- **"Prometheus loses data on a crash."** SIGKILL lost only the scrapes missed while it was down; the WAL had
  the rest.
- **"`sample_limit` keeps the first N samples."** It rejected the whole scrape.
- **"Pushing to the Pushgateway is like scraping."** The pushed value stayed, with `up` = 1, after the job was
  gone.
- **"A vanished series lingers for five minutes."** Only without staleness markers, as with explicit
  timestamps; a normal series vanished within one scrape.

## Interview section

### Say it out loud (about 60 seconds)

> Prometheus scrapes each target, and every unique metric name plus label set becomes a series in the
> in-memory head, backed by a write-ahead log. Every two hours the head is compacted into an immutable block
> with an index and chunks, and the head is truncated; blocks are merged later and deleted by retention.
> Memory follows the series in the head, not traffic: in a lab, heap grew by about a kilobyte per series,
> and changing one label's values every few scrapes left 20,000 live series but over 300,000 in the head
> until compaction. So when Prometheus runs out of memory I look for a new high-cardinality or high-churn
> label in the TSDB status page and fix it with relabelling, recording rules and sample limits; a scrape
> over its limit fails entirely, which shows up as `up` equal to 0. On restart it replays the WAL, so even
> a SIGKILL lost only the missed scrapes. Series that disappear get staleness markers and vanish at once,
> except explicitly timestamped ones. I prefer pull for services and keep the Pushgateway for batch jobs'
> last-success timestamps, because pushed values never go stale.

### Fundamental

**Q1. What is a time series in Prometheus, and what does one cost?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The data model and its cost.

**Strong answer.** A series is a metric name plus a unique set of label values, including the `job` and
`instance` labels Prometheus attaches at scrape time; it holds a stream of (timestamp, value) samples. Every
label multiplies: a histogram with four buckets is seven series per label combination. Each series in the
head costs memory for its labels, index entries and open chunk; in a lab the heap grew by about
1,205 bytes per series with only a few samples each, and samples add about 1 to 2 bytes each compressed
on disk. So budgeting is in series: a million series is gigabytes of memory.

**Follow-ups.** *What is not a series?* A metric name on its own, or a label name; only concrete label values
create series. *How do you see the biggest offenders?* `/api/v1/status/tsdb` or `promtool tsdb analyze`.

</details>

**Q2. What happens when Prometheus restarts?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The WAL and head recovery.

**Strong answer.** The head is in memory, but every sample is first written to the WAL (128 MB segments,
with checkpoints) and full chunks are memory-mapped to `chunks_head/`. On start, Prometheus loads blocks,
replays the WAL and mmapped chunks to rebuild the head, and only then becomes ready, scrapes and evaluates
rules. In a lab with about 330,000 head series, a graceful stop and a SIGKILL both replayed in 0.5 s
and lost only the scrapes missed while down; with the memory-snapshot-on-shutdown feature a graceful
restart loaded a chunk snapshot instead. On big servers replay takes minutes, which is a gap in data and in
alerting, so run pairs.

**Follow-ups.** *Storage corrupted so it will not start?* The documented last resort is to remove the
corrupted block directories or WAL files, losing that time range; keep it off NFS. *Why not write blocks
directly?* Two hours of samples per series compress far better in one go.

</details>

### Senior

**Q3. Prometheus is OOM-killed after a deploy. How do you find and fix the cause?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cardinality and churn diagnosis.

**Strong answer.** Memory follows head series, which include everything seen in the last two to three hours.
I check `prometheus_tsdb_head_series` and `rate(prometheus_tsdb_head_series_created_total[5m])` around the
deploy, then `/api/v1/status/tsdb` (or `promtool tsdb analyze`) for the label and metric with the most values;
in a lab it named the culprit label directly. Typical causes: a label with pod names, user IDs, request
IDs or raw URL paths, or a new target exposing many series. Churn counts too: a label whose values change
every few scrapes left 20,000 live series but added about 21,000 head series per change. Fixes: drop or
rewrite the label with `metric_relabel_configs`, fix the instrumentation, aggregate with recording rules,
and set `sample_limit` per job so one target cannot do this again (a scrape over the limit fails entirely,
`up` 0). Restarting alone does not help: WAL replay rebuilds the same head.

**Follow-ups.** *Raise the memory limit?* As a stopgap; `GOMEMLIMIT` follows it in 3.x. *How do you stop it
recurring?* Limits per job, review of new metrics, cardinality dashboards.

</details>

**Q4. Pull or push?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Trade-offs, not dogma.

**Strong answer.** Pull gives Prometheus control of the rate, a free health signal in `up`, and automatic
staleness: in a lab a stopped target's series vanished within a scrape. It needs discovery and network
reachability. Push suits short-lived batch jobs and targets that cannot be reached. Through the Pushgateway,
though, values never expire: a pushed value stayed with `up` = 1 long after the job ended, until the group
was deleted. So I use the Pushgateway only for service-level batch jobs, pushing a last-success timestamp
and alerting on its age, and use remote write from agents or OTLP for fleets that cannot be scraped.

**Follow-ups.** *Firewalls?* Agents pushing outward with remote write. *Per-instance pushes?* They accumulate
forever in the gateway; avoid.

</details>

### Staff

**Q5. Design metrics collection for 200 clusters with very different teams. What do you put in place so that
one team cannot take down monitoring for everyone?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Isolation and guardrails at scale.

**Strong answer.** Collection close to the workloads: a Prometheus pair or agent per cluster, so a failure is
contained; remote write to a horizontally scalable, multi-tenant store with per-tenant series and ingestion
limits (G5). On every scrape job, `sample_limit` and label limits sized per team, which make a bad deploy
fail that one target visibly (`up` 0 with "sample limit exceeded") instead of exhausting memory. Relabelling
rules that drop known high-churn labels (pod hash, container ID) at the edge. Cardinality reported per team
from the TSDB status API, with alerts on head-series growth and on series created per minute, because churn
costs as much as new series. Memory sized from measured bytes per head series plus query headroom. A review
step for new metrics in shared libraries. Pairs for availability, and graceful shutdown with memory
snapshots to keep restarts short.

**Follow-ups.** *How do teams get exceptions?* A higher limit, requested and recorded. *What about
high-cardinality debugging data?* Traces and logs (G7, G8), not metrics.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Series | metric name + exact label set; histogram with 4 buckets = 7 series per label combination |
| Memory (measured) | heap about 1,205 bytes per head series with a few samples; resident about twice the heap |
| Churn (measured) | 20,000 live series, four label changes: about 308,746 head series until compaction |
| Staleness (measured) | missing series gone within a scrape; explicit timestamps linger 5 min (lookback) |
| Pushgateway (measured) | pushed value stays, `up` 1, until deleted |
| `sample_limit` (measured) | whole scrape rejected, `up` 0, "sample limit exceeded" |
| Restart (measured) | WAL replay 0.5 s at about 330,000 series; nothing lost but missed scrapes, even with SIGKILL |
| Disk layout | `wal/` (128 MB segments), `chunks_head/`, blocks (`chunks/`, `index`, `meta.json`, `tombstones`) |
| Blocks | 2 h head blocks, merged up to 10% of retention or 31 d; retention 15 d default |
| Tools | `/api/v1/status/tsdb`, `promtool tsdb analyze`, `prometheus_tsdb_head_series`, `..._created_total` |

## Self-check

<details markdown="1"><summary>1. Why did head series grow while the live series count stayed at 20,000?</summary>

Each change of label values created 20,000 new series; the old ones were marked stale but stayed in the head
until compaction and truncation, so memory follows series seen in the last two to three hours.

</details>

<details markdown="1"><summary>2. Why did the SIGKILL restart lose no stored data?</summary>

Every sample is written to the WAL before it counts as appended, and full chunks are memory-mapped to disk;
start-up replays them. Only the scrapes that did not happen while the server was down are missing.

</details>

<details markdown="1"><summary>3. Why did demo_ts_gauge stay visible after it vanished, when demo_flag did not?</summary>

`demo_flag` got a staleness marker at the first scrape without it. `demo_ts_gauge` carried an explicit
timestamp, which by default disables staleness markers, so it was returned until the 5-minute lookback
expired.

</details>

<details markdown="1"><summary>4. With sample_limit 1000 and 20,000 series exposed, how many series did Prometheus store from that job?</summary>

None: the whole scrape was rejected, `up` was 0 and the target's error read "sample limit exceeded".

</details>

<details markdown="1"><summary>5. What made the head shrink in the compaction section?</summary>

The head was compacted into blocks on disk, then truncated: series with no samples in the remaining head
range (the churned ones) were removed from memory.

</details>

## Sources

- Prometheus documentation: storage (head, WAL, blocks, compaction, retention, sizing);
  querying basics (staleness, lookback delta); configuration (`sample_limit`, label limits,
  `track_timestamps_staleness`, `out_of_order_time_window`); feature flags (memory snapshot on shutdown);
  command-line flags (`--auto-gomemlimit`). <https://prometheus.io/docs/prometheus/latest/storage/>,
  <https://prometheus.io/docs/prometheus/latest/querying/basics/#staleness>,
  <https://prometheus.io/docs/prometheus/latest/configuration/configuration/>,
  <https://prometheus.io/docs/prometheus/latest/feature_flags/>
- Prometheus best practices: instrumentation (label cardinality), when to use the Pushgateway.
  <https://prometheus.io/docs/practices/instrumentation/>, <https://prometheus.io/docs/practices/pushing/>
- Prometheus TSDB format documentation. <https://github.com/prometheus/prometheus/tree/main/tsdb/docs/format>
- Pushgateway. <https://github.com/prometheus/pushgateway>
