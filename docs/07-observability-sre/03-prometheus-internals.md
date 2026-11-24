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
series count and labels can be changed on demand, and measures memory per series, churn, staleness, limits,
restarts and compaction.

## Mental model

```text
 target /metrics --scrape every N s--> parse --> metric relabelling --> limits --> append to the HEAD (memory)
                                                                  |          one series per unique (metric name + label set)
                                                                  |          open chunk per series, full chunks mmapped (chunks_head/)
                                                                  +--> WAL (wal/, 128 MB segments): replayed on restart
 every 2 h of data: head --compact--> immutable BLOCK (index + chunks + meta.json + tombstones), head truncated
 blocks --compact--> larger blocks (up to 10% of retention or 31 d) --> deleted by retention (15 d default)
 staleness: a series missing from a scrape (or a failed scrape) gets a marker; queries stop returning it at once
 memory  ~ series in the head (all seen in the last ~2-3 h, live or not) x bytes per series, plus queries
```

## How it actually works

### The lab

The lab script ([lab page](../labs/slo-burn-rate.md), `run-g3.sh` in `labs/14-slo-burn-rate`) builds a small
Go exporter (`exporter/main.go`, client_golang v1.25.0 pinned in `go.mod` and `go.sum`) that exposes as many
`demo_series{id="..."}` gauges as it is told to, starts it with a Pushgateway v1.11.4 and Prometheus v3.16.0
(scrape interval 5 s) on a Docker network, and drives them through the HTTP API. Figures are from runs 7 and 8,
which passed 9 of 9 checks each; runs 1 to 6 were of earlier versions or failed (the lab page lists what they taught). Memory figures are read from Prometheus's own
`go_memstats_heap_inuse_bytes` and `process_resident_memory_bytes` after two forced garbage collections
(`/debug/pprof/heap?gc=1`).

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
| 0 | 1,852 | 25 MiB | 92 to 99 MiB | 0.00 s |
| 25,000 | 25,875 | 50 MiB | 119 to 146 MiB | 0.04 s |
| 50,000 | 50,875 | 73 MiB | 146 MiB | 0.05 s |
| 100,000 | 100,875 | 118 MiB | 199 to 236 MiB | 0.12 to 0.14 s |
| 200,000 | 200,875 | 218 MiB | 373 to 493 MiB | 0.24 to 0.26 s |

Heap grew linearly with head series, about **1,009 to 1,011 bytes per series** (least-squares fit, R²
0.999), and resident memory, which is what a container limit sees, about **1,476 to 2,068 bytes per series**;
200,000 series cost about 192 to 193 MiB of heap. Read the figure for what it is: one target whose series each
hold a few samples of a value that never changes, in one open chunk, so the chunks are about as small as they
can be. The heap figure covers the head (labels, index, chunk) and the per-target scrape cache, which also
keeps one entry per series; resident memory is larger mainly because the Go garbage collector lets the heap
grow before collecting (by default, to about twice the live heap). Real series accumulate samples (about 1 to
2 bytes each once compressed, by the storage documentation) in chunks of up to 120 samples, and queries
allocate on top. The order of magnitude to remember: **about a kilobyte of heap and one and a half to two of resident
memory per series**, so a million series is several gigabytes before queries.

### Churn: why memory grows when the live series count does not (measured)

After the memory test the exporter kept 20,000 live series but changed one label's values every few scrapes
(as a new `pod` label does on every rollout, or a request ID would on every request). The head already held
the 200,000 series of the memory test:

| Label values | Live series (`count(demo_series)`) | Head series | Heap |
|---|---|---|---|
| first set | 20,000 | 220,875 | 225 to 226 MiB |
| second | 20,000 | 240,875 | 248 to 251 MiB |
| third | 20,000 | 260,875 | 263 to 266 MiB |
| fourth | 20,000 | 280,875 | 286 to 288 MiB |
| fifth | 20,000 | 300,875 | 297 to 299 MiB |

Four changes added 80,000 head series, 20,000 per change, while the live count stayed at
20,000. A series that stops receiving samples is marked stale (it disappears from queries) but stays in the
head, with its labels in the index and its chunk in memory, until the head is compacted and truncated (about
every two hours with default settings), so memory tracks *series seen in the last two to three hours*, not
series alive now. Prometheus 3.16 also has an experimental `stale_series_compaction_threshold` in the `tsdb`
configuration that compacts stale series out of memory early once they exceed a share of the head
(documentation; not tested here).

This is the usual answer to "Prometheus ran out of memory after a deploy": not more traffic, but a
high-churn label (pod names, container IDs, user or request IDs, unbounded paths) or a new target with many
series. Find it with the TSDB status page (`/api/v1/status/tsdb`, which in the lab named `id` as the label with
the most values) or `promtool tsdb analyze`, then drop or rewrite the label with `metric_relabel_configs`,
aggregate with recording rules, or cap targets with `sample_limit`. (`relabel_configs` act on targets before
the scrape, choosing what to scrape and setting target labels; `metric_relabel_configs` act on every scraped
sample before it is stored.)

### Staleness, explicit timestamps and targets that disappear (measured)

| Event (scrape interval 5 s) | What queries saw |
|---|---|
| `demo_flag` stopped being exposed | gone from instant queries after 4.1 to 4.2 s (the next scrape wrote a staleness marker) |
| `demo_ts_gauge` (exposed with an explicit timestamp) stopped | still returned; at its timestamp + 299 s still 1, at + 301 s empty: it lived for the 5-minute lookback delta |
| The exporter container stopped | `up` became 0 after 7.2 to 7.3 s, and at that moment the target's series were already gone (a failed scrape marks all of them stale) |

The second row was measured by evaluating instant queries at future times over the stored data, which shows
how long the last sample stays visible, not what later scrapes would add. Without staleness markers
(Prometheus 1.x) every vanished series lingered for the 5-minute lookback, which made `count()` and `sum()`
wrong for minutes after every rollout. Samples with explicit timestamps (some exporters, federation) do not
get markers by default, so they still linger; the `track_timestamps_staleness` scrape option changes that.

### Pull versus push, and the Pushgateway (measured)

| Step | Result |
|---|---|
| A batch job pushed `batch_last_success_timestamp_seconds` to the Pushgateway and exited | value visible after one scrape, with the pushed `job="nightly"` label (`honor_labels: true`) |
| 30 s later | unchanged, `up{job="pushgateway"}` = 1, age by query (`time() - ...`) 42 s |
| `DELETE` of the job's group on the Pushgateway | gone from queries after 0.0 to 2.6 s |

The pushed value never went stale on its own because the gateway kept exposing it on every scrape; once the
group was deleted, the next scrape no longer had it and the ordinary staleness marker removed it. Without
`honor_labels: true` the pushed `job` label would clash with the scrape job's and be renamed `exported_job`.
Pull gives Prometheus control of the rate, a free health signal (`up`, which is the scrape itself), and
staleness when a target goes away; it needs service discovery and network reachability to every target.
Push suits short-lived jobs and targets behind NAT, but through the Pushgateway the pushed value is cached
until deleted, `up` describes the Pushgateway rather than the job, and the gateway is a single point of
failure. The Prometheus documentation recommends it essentially only for service-level batch jobs, whose
result should be a "last success" timestamp alerted on by age (`time() - push_time_seconds` works too). For
fleets that cannot be scraped, the alternatives are remote write from an agent (Prometheus in agent mode,
the OpenTelemetry Collector) or OTLP ingestion (G5, G7).

### Limits: a whole scrape fails, and relabelling comes first (measured)

The lab added two jobs on the same exporter, both with `sample_limit: 1000`, while it exposed 20,000 series:

| Job | Result |
|---|---|
| `demo_limited` | `up` 0, no `demo_series` queryable from it (not the first 1,000), last error `sample limit exceeded`; `prometheus_target_scrapes_exceeded_sample_limit_total` rose during the test |
| `demo_relabeled` (drops `demo_series` in `metric_relabel_configs`) | `up` 1: 20,007 samples scraped, 7 after relabelling; the limit applies after metric relabelling |
| `demo_limited` after the exporter dropped to 500 series | `up` 1, 500 series stored |

A rejected scrape is not free, though. When 20,000 new label values appeared, head series grew by
20,993: 20,000 for the unlimited job plus 993 that the rejected attempts of the limited job
created before reaching the limit (1,000 minus the seven histogram samples the exporter lists first). So a
limit bounds the damage per scrape rather than preventing it. That all-or-nothing rejection is the point: a
limit protects the server from one bad deploy, and `up == 0` with that error is the alert. `label_limit`,
`label_name_length_limit` and `label_value_length_limit` work the same way, and `body_size_limit` caps the
response size (documentation).

### On disk, and what happens on restart (measured)

With 100,000 live series (and about 325,000 in the head after the churn and the limit test), the data
directory held `wal/` (22.7 to 22.9 MB in 1 segment), `chunks_head/` and a lock file; no blocks yet, because
nothing was two hours old. The lab restarted Prometheus three ways, each time counting the samples of one
series up to the moment just before the stop, before and after the restart:

| Restart | `docker stop` or `kill` took | WAL replay (from the log) | Ready after `docker start` returned | Samples up to the stop: before / after | Largest gap in `up` |
|---|---|---|---|---|---|
| Graceful stop (SIGTERM) | 0.5 to 0.6 s | 0.45 to 0.47 s | 0.3 to 0.5 s | 28 / 28; 28 / 28 | 10 s |
| SIGKILL | 0.6 to 0.7 s | 0.47 s | 0.5 s | 30 / 30; 29 / 29 | 10 s |
| Graceful, with memory-snapshot-on-shutdown | 0.7 s | 0.49 s | 0.4 to 0.5 s | 33 / 33; 32 / 32 | 10 to 12 s |

All three kept every sample written before the stop: the WAL holds each appended sample, so even SIGKILL lost
only the scrapes that did not happen while the server was down. That shows the process is crash-safe; a host
or power failure is a different test, since writes not yet flushed to disk by the operating system can be
lost (not tested). Replay time grows with the series and samples in the head; at this scale it was
0.5 s. During replay nothing is scraped and no rules are evaluated, so on large servers start-up is a
gap in data and in alerting (illustrative: the lab did not measure a large head). The
`memory-snapshot-on-shutdown` feature writes the in-memory chunks on a clean shutdown (the
`chunk_snapshot.*` directory appeared, and the log reported "Chunk snapshot loading time"); the feature
documentation says the next start then replays only the part of the WAL after the snapshot. At the lab's
scale the replay times did not differ measurably, and it helps only after a graceful stop.

For disk planning, the storage documentation says the size-based retention counts the WAL and head chunks
but deletes only blocks to stay under the limit, so the disk needs the peak of `wal/` plus `chunks_head/`
(which peaks every two hours) plus room for compaction, during which source and new blocks exist together;
it recommends setting the retention size to at most 80 to 85% of the disk.

### Compaction, blocks and head truncation (measured, with shortened block ranges)

Waiting two hours for the first block is impractical in a lab, so the lab restarted Prometheus with
`--storage.tsdb.min-block-duration=2m --storage.tsdb.max-block-duration=2m`. These are hidden test flags (they
do not appear in `--help-long`), and with min equal to max no larger blocks are made, so only the first level
of compaction ran. Because the head already spanned more than one and a half block ranges, the first
compaction ran 7.3 s after start. Prometheus wrote 3 blocks, each a directory with
`chunks/`, `index`, `meta.json` and `tombstones`, and truncated the head from 323,520 to 324,513 to 124,508 to 144,508 series:
series with no samples left in the head range were gone from memory, while about 23,000 to 43,000 series that were no
longer live but still had samples in the remaining head range stayed. `promtool tsdb analyze` on the newest
block listed `id` as the highest-cardinality label (40,000 to 60,000 values; the count depends on which label
generations fall into that block) and `demo_series` as the largest metric. In production the same thing
happens every two hours, blocks are later merged into larger ones (up to 10% of the retention time or 31
days), deletes through the admin API are tombstones until compaction, and retention removes whole blocks.

The head exists rather than writing blocks directly because a block's index is immutable and sorted over
all its series, which can only be built once the time range is complete, and because writing two hours at
once makes few large writes instead of many small ones; the WAL makes the in-memory part durable meanwhile.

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
  with `--no-auto-gomemlimit` it stayed at Go's default, effectively no limit. Per the Go garbage collector
  guide, a memory limit makes the collector run more often as the heap approaches it, rather than letting the
  heap double first; it does not make a server with too many series fit.
- **Exemplars** (trace IDs attached to samples, `--enable-feature=exemplar-storage`) link metrics to traces
  (G7).

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g3.sh          # about 7 to 8 minutes; needs Docker and Python
KEEP=1 bash labs/14-slo-burn-rate/run-g3.sh   # keep Prometheus on :9094, the exporter on :18081, the Pushgateway on :9095
```

What the lab used (all from the shell, through the HTTP API with Python's urllib, in `promq.py`):

```text
GET  /set?n=200000&gen=0                    (exporter: how many series, which label values)
GET  /api/v1/query?query=prometheus_tsdb_head_series&time=...
GET  /debug/pprof/heap?gc=1 (twice), then /metrics   (Prometheus: force GCs, read heap and resident memory)
GET  /api/v1/status/tsdb, /api/v1/targets, /api/v1/series?match[]=..., /api/v1/status/flags
POST /-/reload                              (Prometheus, with --web.enable-lifecycle: add the limited jobs)
PUT/DELETE /metrics/job/nightly             (Pushgateway)
promtool tsdb list /prometheus ; promtool tsdb analyze --limit=3 /prometheus
```

Break-it exercises (predict first):

1. Give the Prometheus container `--memory=300m` and step the exporter to 200,000 series. What fails first,
   and what does `GOMEMLIMIT` change?
2. Add `metric_relabel_configs` that drop the `id` label. What happens to the scrape, and why is that an
   error rather than a fix?
3. Set `stale_series_compaction_threshold: 0.5` in the `tsdb` section and repeat the churn. When do the stale
   series leave the head?
4. Set `track_timestamps_staleness: true` on the demo job. How long does `demo_ts_gauge` linger?
5. Kill Prometheus with SIGKILL in the middle of a compaction. What does the next start log?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| OOM-killed after a deploy | New high-cardinality or high-churn label | `prometheus_tsdb_head_series` jump; `/api/v1/status/tsdb` top labels | Drop or rewrite the label (`metric_relabel_configs`), `sample_limit`, fix the instrumentation |
| Memory climbs every rollout, live series flat | Churn: old series stay in the head until truncation | `prometheus_tsdb_head_series_created_total` rate | Remove pod-level labels where not needed; aggregate |
| Target `up == 0`, error "sample limit exceeded" | Scrape over `sample_limit` rejected entirely | `/api/v1/targets` last error | Drop what is not needed with `metric_relabel_configs`, or raise the limit deliberately |
| Slow start, gap in data and alerts after restart | WAL replay of a large head | "WAL replay completed" duration in the log | Fewer series; graceful stops with memory snapshot; HA pairs |
| Disk full although retention size is set | Retention deletes only blocks; WAL, head chunks and compaction need room on top | `du` of `wal/`, `chunks_head/` | Retention size at most 80 to 85% of the disk (documentation) |
| Values linger 5 minutes after a target disappears | Explicit timestamps, no staleness markers | Metric exposed with timestamps | `track_timestamps_staleness`, or do not expose timestamps |
| A batch job's metric looks healthy for days after it stopped running | Pushgateway keeps exposing the last push | `time() - push_time_seconds` | Alert on the age of a last-success timestamp |
| `exported_job` labels appear | Pushgateway scraped without `honor_labels: true` | Label set of pushed series | `honor_labels: true` on that job only |
| Queries time out or OOM | Query touches too many series or samples | Query log, `--query.max-samples` errors | Recording rules, narrower selectors |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Pull (scrape) | `up` for free, rate control, staleness | Needs discovery and reachability |
| Push through the Pushgateway | Works for batch jobs | Values kept until deleted, no per-job `up`, single point |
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
- **"Memory follows live series."** In the lab four label changes added about 80,000 head series while
  the live count stayed at 20,000.
- **"Prometheus loses data when the process is killed."** SIGKILL lost only the scrapes missed while it was
  down; the WAL had the rest. (A host or power failure was not tested.)
- **"`sample_limit` keeps the first N samples."** It rejected the whole scrape, though the attempt still
  created series in the head.
- **"Pushing to the Pushgateway is like scraping."** The pushed value stayed, with `up` = 1, after the job was
  gone.
- **"A vanished series lingers for five minutes."** Only without staleness markers, as with explicit
  timestamps; a normal series vanished within one scrape.

## Interview section

### Say it out loud (about 60 seconds)

> Prometheus scrapes each target, and every unique metric name plus label set becomes a series in the
> in-memory head, backed by a write-ahead log. Every two hours the head is compacted into an immutable block
> with an index and chunks, and the head is truncated; blocks are merged later and deleted by retention.
> Memory follows the series in the head, not traffic: in a lab, heap grew by about a kilobyte per series and
> resident memory by one and a half to two, and four changes of one label's values added about 80,000 series to the head
> while only 20,000 were live, until compaction. So when Prometheus runs out of memory I look for a new
> high-cardinality or high-churn label in the TSDB status page and fix it with metric relabelling, recording
> rules and sample limits; a scrape over its limit fails entirely, which shows up as `up` equal to 0. On
> restart it replays the WAL, so even a SIGKILL lost only the missed scrapes. Series that disappear get
> staleness markers and vanish at once, except explicitly timestamped ones. I prefer pull for services and
> keep the Pushgateway for batch jobs' last-success timestamps, because the gateway keeps exposing pushed
> values until they are deleted.

### Fundamental

**Q1. What is a time series in Prometheus, and what does one cost?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The data model and its cost.

**Strong answer.** A series is a metric name plus a unique set of label values, including the `job` and
`instance` labels Prometheus attaches at scrape time; it holds a stream of (timestamp, value) samples. Every
label multiplies: a histogram with four buckets is seven series per label combination. Each series in the
head costs memory for its labels, index entries, open chunk and scrape-cache entry; in a lab heap grew by
about 1,009 to 1,011 bytes and resident memory by about 1,476 to 2,068 bytes per series with only a few samples each,
and samples add about 1 to 2 bytes each compressed. So budgeting is in series: a million series is several
gigabytes of memory.

**Follow-ups.** *What is not a series?* A metric name on its own, or a label name; only concrete label values
create series. *How do you see the biggest offenders?* `/api/v1/status/tsdb` or `promtool tsdb analyze`.

</details>

**Q2. What happens when Prometheus restarts?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The WAL and head recovery.

**Strong answer.** The head is in memory, but every sample is also written to the WAL (128 MB segments,
with checkpoints) and full chunks are memory-mapped to `chunks_head/`. On start, Prometheus loads blocks,
replays the mmapped chunks and the WAL to rebuild the head, and only then becomes ready, scrapes and
evaluates rules. In a lab with about 325,000 head series, a graceful stop and a SIGKILL both replayed in
0.5 s and kept every sample up to the stop; the memory-snapshot-on-shutdown feature also loaded a chunk
snapshot, with no measurable gain at that scale. On big servers replay is a gap in data and alerting, so run
pairs.

**Follow-ups.** *Storage corrupted so it will not start?* The documented last resort is to remove the
corrupted block directories or WAL files, losing that time range; keep it off NFS. *Why a head at all, rather
than writing blocks directly?* A block's sorted, immutable index can only be built once its time range is
complete, and writing two hours at once means few large writes; the WAL covers the gap.

</details>

### Senior

**Q3. Prometheus is OOM-killed after a deploy. How do you find and fix the cause?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cardinality and churn diagnosis.

**Strong answer.** Memory follows head series, which include everything seen in the last two to three hours.
I check `prometheus_tsdb_head_series` and `rate(prometheus_tsdb_head_series_created_total[5m])` around the
deploy, then `/api/v1/status/tsdb` (or `promtool tsdb analyze`) for the label and metric with the most values;
in a lab it named the culprit label directly. Typical causes: a label with pod names, user IDs, request
IDs or raw URL paths, or a new target exposing many series. Churn counts too: a label whose values changed
every few scrapes kept 20,000 live series but added 20,000 head series per change. Fixes: drop or rewrite the
label with `metric_relabel_configs`, fix the instrumentation, aggregate with recording rules, and set
`sample_limit` per job so one target cannot do this again (a scrape over the limit fails entirely, `up` 0,
and the limit counts samples after metric relabelling). Restarting alone does not help: WAL replay rebuilds
the same head.

**Follow-ups.** *Raise the memory limit?* As a stopgap; `GOMEMLIMIT` follows it in 3.x. *How do you stop it
recurring?* Limits per job, review of new metrics, cardinality dashboards.

</details>

**Q4. Pull or push?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Trade-offs, not dogma.

**Strong answer.** Pull gives Prometheus control of the rate, a free health signal in `up`, and automatic
staleness: in a lab a stopped target's series vanished within a scrape. It needs discovery and network
reachability. Push suits short-lived batch jobs and targets that cannot be reached. Through the Pushgateway,
though, values are kept until deleted: a pushed value stayed with `up` = 1 long after the job ended, until the
group was deleted. So I use the Pushgateway only for service-level batch jobs, pushing a last-success
timestamp and alerting on its age, scrape it with `honor_labels: true`, and use remote write from agents or
OTLP for fleets that cannot be scraped.

**Follow-ups.** *Firewalls?* Agents pushing outward with remote write. *Per-instance pushes?* They accumulate
in the gateway until someone deletes them; avoid.

</details>

### Staff

**Q5. Design metrics collection for 200 clusters with very different teams. What do you put in place so that
one team cannot take down monitoring for everyone?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Isolation and guardrails at scale.

**Strong answer.** Collection close to the workloads: a Prometheus pair or agent per cluster, so a failure is
contained; remote write to a horizontally scalable, multi-tenant store with per-tenant series and ingestion
limits (G5). On every scrape job, `sample_limit` and label limits sized per team, which make a bad deploy
fail that one target visibly (`up` 0 with "sample limit exceeded") instead of exhausting memory; a rejected
scrape still creates up to the limit's worth of series, so the limits must be sized with that in mind.
Metric relabelling that drops known high-churn labels (pod hash, container ID) at the edge. Cardinality
reported per team from the TSDB status API, with alerts on head-series growth and on series created per
minute, because churn costs as much as new series. Memory sized from measured bytes per head series on real
data plus query headroom. A review step for new metrics in shared libraries. Pairs for availability, and
graceful shutdown with memory snapshots to keep restarts short.

**Follow-ups.** *How do teams get exceptions?* A higher limit, requested and recorded. *What about
high-cardinality debugging data?* Traces and logs (G7, G8), not metrics.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Series | metric name + exact label set; histogram with 4 buckets = 7 series per label combination |
| Memory (measured) | about 1,009 to 1,011 bytes of heap and 1,476 to 2,068 of resident memory per head series with a few samples |
| Churn (measured) | 20,000 live series, four label changes: about 80,000 more head series until compaction |
| Staleness (measured) | missing series gone within a scrape; explicit timestamps linger 5 min (lookback) |
| Pushgateway (measured) | pushed value stays, `up` 1, until deleted; scrape with `honor_labels: true` |
| `sample_limit` (measured) | whole scrape rejected, `up` 0, "sample limit exceeded"; counted after metric relabelling |
| Restart (measured) | WAL replay 0.5 s at about 325,000 series; every sample up to the stop kept, even with SIGKILL |
| Disk layout | `wal/` (128 MB segments), `chunks_head/`, blocks (`chunks/`, `index`, `meta.json`, `tombstones`) |
| Blocks | 2 h head blocks, merged up to 10% of retention or 31 d; retention 15 d default; size retention deletes only blocks |
| Tools | `/api/v1/status/tsdb`, `promtool tsdb analyze`, `prometheus_tsdb_head_series`, `..._created_total` |

## Self-check

<details markdown="1"><summary>1. Why did head series grow while the live series count stayed at 20,000?</summary>

Each change of label values created 20,000 new series; the old ones were marked stale but stayed in the head
until compaction and truncation, so memory follows series seen in the last two to three hours.

</details>

<details markdown="1"><summary>2. Why did the SIGKILL restart lose no stored data?</summary>

Every appended sample is also in the WAL, and full chunks are memory-mapped to disk; start-up replays them.
Only the scrapes that did not happen while the server was down are missing.

</details>

<details markdown="1"><summary>3. Why did demo_ts_gauge stay visible after it vanished, when demo_flag did not?</summary>

`demo_flag` got a staleness marker at the first scrape without it. `demo_ts_gauge` carried an explicit
timestamp, which by default disables staleness markers, so it was returned until the 5-minute lookback
expired.

</details>

<details markdown="1"><summary>4. With sample_limit 1000 and 20,000 series exposed, how many samples did Prometheus store from that job, and how did the relabelled job pass?</summary>

None were queryable: the whole scrape was rejected, `up` was 0 and the error read "sample limit exceeded"
(the attempt still created series in the head). The other job dropped `demo_series` in
`metric_relabel_configs`, and the limit counts samples after metric relabelling.

</details>

<details markdown="1"><summary>5. What made the head shrink in the compaction section?</summary>

The head was compacted into blocks on disk, then truncated: series with no samples left in the head range
were removed from memory; non-live series with samples still in that range stayed.

</details>

## Sources

- Prometheus documentation: storage (head, WAL, blocks, compaction, retention, sizing);
  querying basics (staleness, lookback delta); configuration (`sample_limit`, label limits,
  `metric_relabel_configs`, `honor_labels`, `track_timestamps_staleness`, `out_of_order_time_window`,
  `stale_series_compaction_threshold`); feature flags (memory snapshot on shutdown, exemplar storage);
  command-line flags (`--auto-gomemlimit`). <https://prometheus.io/docs/prometheus/latest/storage/>,
  <https://prometheus.io/docs/prometheus/latest/querying/basics/#staleness>,
  <https://prometheus.io/docs/prometheus/latest/configuration/configuration/>,
  <https://prometheus.io/docs/prometheus/latest/feature_flags/>
- Prometheus best practices: instrumentation (label cardinality), when to use the Pushgateway.
  <https://prometheus.io/docs/practices/instrumentation/>, <https://prometheus.io/docs/practices/pushing/>
- Prometheus TSDB format documentation. <https://github.com/prometheus/prometheus/tree/main/tsdb/docs/format>
- Pushgateway. <https://github.com/prometheus/pushgateway>
- Go, *A Guide to the Go Garbage Collector* (GOGC and the memory limit). <https://go.dev/doc/gc-guide>
