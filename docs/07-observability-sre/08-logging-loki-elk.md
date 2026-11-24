# G8 Logging: Loki and ELK

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G7](07-opentelemetry-tracing.md) (the Collector pipeline); [G3](03-prometheus-internals.md)
for why labels cost memory. Dashboards over logs are [G6](06-grafana-dashboards.md).

**Progress**

- [ ] I can explain index-labels (Loki) versus index-fields (Elasticsearch), and what each costs
- [ ] I can predict which queries are cheap in each, and why
- [ ] I can say what high cardinality does to each, and what their limits and defaults do
- [ ] I can design a log pipeline that does not lose logs when a node or the backend dies, and say what still can
- [ ] I can argue for structured logs, and say what belongs in labels and what in the line
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Logs are usually the largest and most expensive telemetry a company keeps, and the two dominant designs make
opposite bets. Elasticsearch (the "E" of ELK: Elasticsearch, Logstash, Kibana) builds an inverted index of fields
so any search is a lookup; Loki indexes only a few labels and stores the lines compressed, so storage is cheap
and searches read data. Interviewers ask "Loki or Elasticsearch, and why?", "how do you avoid losing logs when a
node dies?" and "what does structured logging have to do with cardinality?". The lab sends the same 200,000
JSON log lines to Loki, to a plain Elasticsearch index and to an Elasticsearch logs data stream, asks the same
questions, pushes each past its cardinality limit, and takes a log pipeline through a backend outage and a
crash, checking every line by sequence number.

## Mental model

```text
 Loki            stream = unique label set (service="checkout", level="error"); index: labels -> chunks
                 chunk = compressed lines of one stream over a time range; queries pick streams by label,
                 then decompress and scan (line filters, | json) at query time, split by time and sharded
 Elasticsearch   document = one log line as JSON; fields mapped and indexed (inverted index; doc values for
                 keyword, numeric and date fields); queries look terms up; indexing costs CPU, heap and disk
                 9.x logs data streams: logsdb mode, best_compression, ILM, dynamic fields beyond the limit ignored
 cardinality     Loki: each label value combination is a stream -> memory, small chunks; a stream limit per tenant
                 Elasticsearch: each field name is a mapping entry; 1,000-field limit (refuse, or ignore beyond it)
 pipeline        app -> stdout/file -> agent (Collector, Fluent Bit, Alloy) -> queue -> backend
                 durability = saved file offsets + a queue on disk + bounded retries; at-least-once at best
```

## How it actually works

### The lab

The lab script ([lab page](../labs/telemetry-stack.md), `run-g8.sh` in `labs/18-llm-telemetry`) runs Loki
3.7.10 (single binary, filesystem storage, TSDB index, schema v13, ingestion rate limit raised so the bulk load
is not throttled; `loki/loki.yaml`) and Elasticsearch 9.5.7 (single node, security off for the local lab, 1 GB
heap) on a Docker network, and generates 200,000 JSON log lines with a fixed seed (five services, four levels,
HTTP fields, a user ID from 10,000, a unique order ID, a trace ID). The helper `logq.py` pushes them to Loki with
only `service` and `level` as labels, bulk-loads them into a plain index `logs` (dynamic mapping, default
settings: the worst case for size) and into the data stream `logs-g8-default` (which picks up Elasticsearch's
built-in `logs` template), and runs the queries. The last section uses OpenTelemetry Collector Contrib 0.165.0
and a second Loki. Figures are from runs 7 and 8 (4 of 4 checks passed in each); runs 1 to 6 were of earlier versions, with a review after run 4 (the lab page lists what they taught). Load times come
from one single-threaded client with one-second resolution: indications, not benchmarks.

### What each stores (measured)

| Store | 200,000 lines, 53.1 to 53.3 MiB of raw JSON | Load time |
|---|---|---|
| Loki | 30 streams; **10.1 to 10.2 MiB of compressed chunks** in 36 to 40 files after a flush; the label index (4,366 to 4,566 bytes of TSDB head) not yet written as a block | about 4 s |
| Elasticsearch, plain index | **47.4 MiB** in one segment after a force-merge; 19 mapped fields and sub-fields | about 8 to 9 s |
| Elasticsearch, `logs-*` data stream | **28.4 MiB** in one segment; backing index with codec `best_compression`, index mode `logsdb`, lifecycle `logs` | about 7 to 9 s |

Loki stored the lines compressed (gzip is the default chunk encoding in 3.7, from the configuration reference)
with an index of label values only. Five services and four levels make 20 label sets, yet Loki reported
30 streams, with label names `__stream_shard__`, `level`, `service`, `service_name`. Loki derived `service_name` from the `service` label (it
maps the first of a list of common labels to `service_name`), and its automatic stream sharding (`shard_streams`,
on by default) split the busiest streams with a `__stream_shard__` label (10 series carried it): the lab
pushed 50 minutes of logs in seconds, so the busiest streams exceeded the default desired rate of 1.5 MB/s per
stream. At the generator's real rate nothing would have been sharded (computed), so this is a bulk-load effect.

The plain index used dynamic mapping: each string became a `text` field for full-text search plus a `keyword`
sub-field for exact matches and aggregations, numbers became `long` and `float`, and `@timestamp` a `date`; the
inverted index covers all of them, and doc values (the column store for sorting and aggregations) exist for the
keyword, numeric and date fields. The data stream was much smaller because Elasticsearch 9's built-in `logs`
template applies `best_compression` and the `logsdb` index mode by default. So the honest summary is not "Loki
is five times smaller than Elasticsearch" but: on this one small, repetitive data set on one node, Loki's chunks
were about a fifth of the raw size, a plain index with dynamic mapping about the raw size, and the default logs
data stream about half. Explicit mappings (no `text` where only exact matches are needed, unindexed
fields nobody searches) shrink an index further.

### The same questions to Loki and the plain index (measured)

All four Loki queries were metric queries (`sum(count_over_time(...))`), so they took the same path; Elasticsearch
ran each with the request cache off, and the table shows its second run and, in brackets, its first.

| Question (truth from the generator) | Loki: result; bytes and lines processed; time | Elasticsearch: result; `took` |
|---|---|---|
| lines of service checkout (39899) | 39899; 13.2 MB, 39,899 lines; 0.04 s | 39899; 2 to 3 ms (24 to 25 ms) |
| the line with order ord-91900000 (1) | 1; 65.5 to 65.7 MB, 200,000 lines; 0.12 s | 1; 1 ms (1 ms) |
| checkout, status >= 500, > 100 ms (43) | 43; 13.2 MB, 39,899 lines; 0.05 s | 43; 3 ms (21 to 27 ms) |
| text "finished with 404" (31940) | 31940; 65.5 to 65.7 MB, 200,000 lines; 0.13 to 0.14 s | 31940; 4 ms (11 to 16 ms) |

Both gave exact answers. The difference is how. Loki chose streams by label from its small index, then
decompressed and scanned their chunks: counting checkout lines read only the checkout streams (about
13 MB, 39,899 lines), but the needle and the phrase could be anywhere, so it read every line
(200,000 lines, about 66 MB). Its "bytes processed" is the raw line size plus a fixed allowance per line
for the timestamp, the length and structured metadata (here 50 bytes a line more than the raw file, which
matches the source code's accounting), not a measure of disk reads. The structured filter parsed every checkout
line at query time with `| json`. Elasticsearch answered from its index in milliseconds on one warm node.

The needle questions were not identical: Elasticsearch looked up an exact value in a known field
(`order_id.keyword`), while Loki searched for a substring anywhere in the line, which an index of whole terms
cannot do without wildcard queries or n-grams. Scaling differs too (documentation and arithmetic): Loki's cost
grows with the bytes in the selected streams and is spread across queriers by splitting the time range and
sharding the query, so narrow labels and short ranges keep it cheap; Elasticsearch's cost was paid at ingest, in
CPU, memory and disk, and stays low at query time.

### Cardinality: what each refuses (measured)

| Test | Result |
|---|---|
| 20,000 lines to Loki with `user_id` as an extra label (17,250 distinct label sets) | streams in memory rose to **5,000**, the default `max_global_streams_per_user`; requests then got HTTP 429 "maximum active stream limit exceeded" |
| What was stored | 6,355 lines with a `user_id` label (4,000 in requests answered 204, but Loki also kept the existing streams' lines of rejected requests); `loki_discarded_samples_total{reason="stream_limit"}` rose by 13,645 |
| Then one line for a new stream of another team | HTTP 429, for the same reason: new streams are refused for everyone in the tenant, while existing streams keep ingesting |
| One document with 1,200 distinct field names, plain index | refused: "Limit of total fields [1000] has been exceeded" (`index.mapping.total_fields.limit`) |
| The same document, `logs-*` data stream | **accepted**, with 217 fields listed in `_ignored` (`ignore_dynamic_beyond_limit` is on in the logs template) |

In Loki every distinct label set is a stream with its own chunks in ingester memory and its own index entries; a
label like `user_id`, `request_id` or `trace_id` turns lines into tiny streams, which the Loki documentation's
label best practices warn against: labels are for low-cardinality dimensions you select by (service,
environment, cluster, level), and high-cardinality values belong in the line, where `|=` or `| json` find them,
or in structured metadata, stored with each line without creating streams. The global limit is enforced as a
per-ingester local limit based on the replication factor and the number of healthy ingesters; idle streams
leave memory after the chunk idle period (30 minutes by default), so the damage lasts. In Elasticsearch the
equivalent mistake is the field explosion: JSON whose keys are data (a map of user IDs, headers as keys) grows
the mapping, which every node keeps in its cluster state. A plain index refuses the document at 1,000 fields;
the logs data stream keeps the document and silently stops indexing new fields, which protects the cluster but
leaves those fields unsearchable. Either way the pipeline must handle refusals rather than retry them forever.

### A pipeline that survives an outage and a crash (measured)

An OpenTelemetry Collector tailed a log file (the `file_log` receiver, formerly `filelog`) and sent it to a
second, fresh Loki over OTLP (`otlp_http` to Loki's `/otlp` endpoint), with retries (1 s to 5 s, up to 300 s) and
a sending queue. A writer appended 600 numbered lines at 20 a second; Loki was stopped about 5 seconds in and
was ready again about 38 to 39 seconds later (the stop plus Loki's start-up). Every line was read back and
checked by sequence number:

| Scenario | Distinct lines in Loki (of 600) | Missing | Duplicates |
|---|---|---|---|
| A. In-memory queue, Collector keeps running | **600** | none | 0 |
| B. In-memory queue, Collector killed (SIGKILL) at about 15 s and started again | **356 to 357** | seq 104-346; seq 104-347 | 0 |
| C. `file_storage` for the sending queue and the file offsets, same kill | **597 to 600** | none; seq 288-290 | 0 |
| D. As C, plus the alpha feature gate `stanza.synchronousLogEmitter` | **600** | none | 0 |

The in-memory queue plus retries rode out the outage. Killing the Collector in scenario B lost one contiguous
range: the lines read since Loki went down, which sat in the in-memory queue, and the lines written while the
Collector restarted, because without saved offsets the new receiver starts at the end of the file (`start_at:
end` is the default). With `file_storage` both the queue and the offsets survived the restart, but in one of the
two runs a handful of lines read just before the kill were still lost (as in an earlier run). The Collector's
source explains why: the receiver batches lines
in memory (up to 100 lines or 100 ms) before handing them on, and the offsets it saves can already include
lines still in that batch; the alpha gate `stanza.synchronousLogEmitter` (it "prevents possible data loss", in
the Collector's own description) hands lines on synchronously, and with it no line was lost. The exporter-helper
README covers the queue side: items in a persistent queue are picked up again after a restart.

What the lab did not test, from the same documentation and practice: retries stop after `max_elapsed_time` (300
seconds by default) and the batch is then dropped, persistent queue or not, so a longer outage loses data unless
it is raised (0 means retry until the queue fills); a full queue drops data (`queue_size` defaults to 1,000
requests); a node that dies with its disk is covered only if logs also exist elsewhere; the node's own log files
are rotated by the kubelet (`containerLogMaxSize`, `containerLogMaxFiles`), so an agent that lags long enough
loses rotated files; and a backend that refuses data (429 for limits, 400 for bad timestamps) must not be retried
forever, so watch the Collector's failed-send and dropped counters.

### Structured logs (practice)

Write logs as JSON (or logfmt) with consistent field names, ideally aligned with OpenTelemetry's semantic
conventions, and include the trace ID so a log line links to its trace (G7). Structured logs make Loki's `| json`
filters and Elasticsearch's field queries exact, and they make the cardinality decision explicit: a few fields
become labels (Loki) or indexed keyword fields (Elasticsearch), and everything else stays in the line, in
structured metadata or in unindexed fields. In Loki, a line filter before the parser (`|= "error" | json`) lets
the query skip most lines before parsing them. Debug logging left on in production is a common cause of a jump
in log volume.

## Hands-on

```bash
bash labs/18-llm-telemetry/run-g8.sh          # about 5 minutes; needs Docker and Python; Elasticsearch uses about 1.5 GB
KEEP=1 bash labs/18-llm-telemetry/run-g8.sh   # keep the bulk-loaded Loki on 127.0.0.1:13100, the pipeline Loki on :13101, Elasticsearch on :19200
```

What the lab used:

```text
POST /loki/api/v1/push                       (labels service, level; JSON lines)        POST /flush (Loki)
GET  /loki/api/v1/query                      (metric queries; data.stats.summary: bytes and lines processed, splits, shards)
POST /logs/_bulk (index), /logs-g8-default/_bulk (create), /logs/_search?request_cache=false, /_forcemerge, /_stats/store
Collector: file_log receiver (storage: file_storage), otlp_http exporter -> http://loki:3100/otlp,
           sending_queue (storage: file_storage), retry_on_failure, --feature-gates=stanza.synchronousLogEmitter
```

```logql
sum(count_over_time({service="checkout"}[2h]))
sum(count_over_time({service=~".+"} |= "ord-91900000" [2h]))
sum(count_over_time({service="checkout"} | json | status >= 500 and duration_ms > 100 [2h]))
```

Break-it exercises (predict first):

1. Push the 200,000 lines with `path` as an extra Loki label. How many streams, and what happens to chunk sizes?
2. Send `user_id` as structured metadata (the third element of each value in the push API) instead of a label. Do
   the streams stay at 30? Can you still filter by it?
3. Create the plain index with an explicit mapping (keywords only, `msg` as `text`). How much smaller is it?
4. Run scenario B with offset storage but an in-memory queue, and then with a disk queue but no offset storage.
   Which part of the loss does each remove?
5. Stop Loki for six minutes in scenario C. What happens when `max_elapsed_time` runs out?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Pushes to Loki fail with 429 "maximum active stream limit exceeded" | A high-cardinality label | `loki_ingester_memory_streams`, the label in the error | Move the value into the line or structured metadata; raise the limit per tenant only deliberately |
| Every team's new streams refused at once | Stream limit is per tenant; one team exhausted it | 429 for unrelated new streams; existing streams still flow | Separate tenants, per-tenant limits, label review in CI |
| Elasticsearch refuses documents: "Limit of total fields" | Field explosion (data used as keys) in a plain index | Mapping size | Fix the log schema; `flattened` type; `dynamic: false` |
| Fields silently not searchable in a logs data stream | Fields beyond the limit ignored | `_ignored` on the documents | Fix the schema; raise the limit deliberately |
| Loki queries slow and expensive | Selector too broad, long range, filters on unindexed text | Bytes and lines processed in the query statistics | Narrower labels, shorter ranges, line filter before parser, recording rules for metrics from logs |
| Elasticsearch disk and heap grow fast | Every field indexed, `text` plus `keyword` for strings, default codec | Index size per day, mapping | Data streams with the logs template, explicit mappings, ILM |
| Logs missing after an agent crash | In-memory queue; no saved offsets; the receiver's in-memory batch | Missing sequence ranges around the restart | Persistent queue and offsets; the synchronous emitter where loss matters |
| Logs missing after a long backend outage | Retries gave up after `max_elapsed_time` | Exporter failed-send counters | Raise `max_elapsed_time`, size the disk queue |
| Logs duplicated after a restart | Offsets not saved and `start_at: beginning` | Repeated lines with new observed timestamps | Offset storage |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Loki (index labels) | Cheap storage (object storage), cheap ingest | Queries scan data; label design matters; full-text search is brute force; microservices mode to operate at scale |
| Elasticsearch / OpenSearch (index fields) | Fast arbitrary search and aggregations | Ingest CPU, heap, disk; mapping management; cluster operations |
| Elasticsearch logs data streams (9.x defaults) | Smaller, lifecycle and field limits built in | Ignored fields can go unnoticed |
| ClickHouse-based stores | Columnar compression, SQL | Schema design; another system |
| Structured metadata (Loki) | High-cardinality fields without streams | Filter-only, not index-selected |
| In-memory pipeline queue | Simple, fast | Lost on crash |
| Persistent queue and offsets | Survive restarts | Disk to manage; a few lines can still be lost without the synchronous emitter; retries still give up |

## Production concerns

- **Label budget:** a short, reviewed list of Loki labels (service, namespace, cluster, level); everything else in
  the line or structured metadata; tenants per team or environment with their own limits.
- **Elasticsearch:** data streams with the logs template (or explicit templates), ILM for rollover and retention,
  shard sizes in the tens of GB.
- **Pipeline durability:** persistent queues and offset storage on agents, retries bounded by the outage you
  accept, alerts on dropped and refused records, disk sized for that outage, kubelet log rotation sized for agent
  lag.
- **Retention and cost:** retention per stream or index (Loki's compactor retention is off until enabled), debug
  logs off by default, sampling of noisy repetitive logs (with metrics for the counts).
- **Correlation:** trace IDs in every log line, links from traces to logs and back (G7).

## Common misconceptions

- **"Loki is just a cheaper Elasticsearch."** It answered a needle search by reading every line (about
  66 MB); Elasticsearch looked it up.
- **"Elasticsearch stores logs at the raw size or more."** A plain index with dynamic mapping did (47.4 MiB); the
  default logs data stream stored 28.4 MiB.
- **"Put the request ID in a label so it can be found."** Loki stopped at 5,000 streams and then refused
  another team's new streams too.
- **"A 429 means nothing was stored."** Loki kept the existing streams' lines of rejected requests.
- **"Retries make the pipeline reliable."** They covered the outage, but a crash lost 243 to 244 of 600 lines; with the
  queue and the offsets on disk 597 to 600 arrived, and only the synchronous emitter closed the last gap.

## Interview section

### Say it out loud (about 60 seconds)

> Elasticsearch indexes fields, so any search is an index lookup, and it pays at ingest in CPU, heap and disk;
> Loki indexes only a few labels, stores lines as compressed chunks, and pays at query time by scanning the
> selected streams. In a lab with the same 200,000 JSON lines, Loki's chunks were about a fifth of the raw size,
> a plain Elasticsearch index with dynamic mapping about the raw size, and Elasticsearch's default logs data
> stream about half; both answered every question exactly, Elasticsearch in milliseconds, Loki by
> reading every line for a needle search. Cardinality is the trap in both: a user ID as a Loki label ran into
> the 5,000-stream limit and then blocked other teams' new streams, and a plain index refused a document with
> 1,200 field names. So labels stay low-cardinality and IDs go in the line or structured metadata. For
> reliability, the agent needs saved file offsets and a persistent queue: retries alone survived a backend
> outage, a crash with an in-memory queue lost a large slice, the disk queue and offsets cut that to a handful
> of lines, and the synchronous emitter to none; and retries still give up after five minutes by default.

### Fundamental

**Q1. Loki or Elasticsearch: how do they differ, and when do you pick each?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The two indexing designs and their cost models.

**Strong answer.** Elasticsearch builds an inverted index of fields, with doc values for keyword, numeric and
date fields; queries of any kind are index lookups, and the cost is paid at ingest: CPU, heap, disk and mapping
management. Loki indexes only label sets (streams) and stores lines in compressed chunks, usually in object
storage; queries select streams by label and scan them, so cost is paid at query time and grows with the bytes
scanned. In a lab with the same 200,000 lines, Loki stored 10.1 to 10.2 MiB, a plain index 47.4 MiB and the default
logs data stream 28.4 MiB; both answered exactly, but Loki read every line to find one order ID while
Elasticsearch looked it up. I pick Loki for high-volume operational logs queried by service and time, next to
Grafana and Prometheus labels; Elasticsearch or OpenSearch where people search arbitrary fields, security
analytics, or heavy aggregations.

**Follow-ups.** *Can Loki search full text?* Yes, by scanning: substring filters that a term index cannot do
directly. *Can Elasticsearch be cheaper?* Logs data streams (logsdb, `best_compression`), explicit mappings, fewer
indexed fields, ILM and frozen tiers.

</details>

**Q2. What should be a Loki label?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cardinality discipline.

**Strong answer.** Low-cardinality dimensions you select by: service, namespace, cluster, environment, maybe
level. Each distinct label set is a stream with its own chunks and index entries; IDs, paths with parameters,
user names and trace IDs as labels create a stream per value. In a lab, `user_id` as a label hit the default
5,000-stream limit with HTTP 429, and then a new stream from another team was refused too, because the limit is
per tenant; existing streams kept ingesting. High-cardinality values go in the line (found with `|=` or `| json`)
or in structured metadata. Watch OTLP ingestion too: some resource attributes, such as the pod name, become
labels by default.

**Follow-ups.** *What did the lab see about 429s?* Loki still stored the existing streams' lines of rejected
requests, so a 429 is not all-or-nothing. *How do you enforce it?* Label allow-lists in the agent, per-tenant
limits, review.

</details>

### Senior

**Q3. How do you avoid losing logs when a node or the log backend dies?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Pipeline durability.

**Strong answer.** Losses happen in four places: logs not yet read from the file (and files rotated away before
the agent reads them), lines inside the agent between reading and queueing, batches buffered in the agent, and
batches the backend refuses or that run out of retries. So: logs written to files that outlive the process, with
kubelet rotation sized for agent lag; the agent saves its file offsets and keeps its send queue on disk
(`file_storage`), with retries bounded by the outage you accept (`max_elapsed_time` is 300 s by default, after which
the batch is dropped). In a lab, retries alone carried an in-memory queue through a Loki outage of about 38 to 39 s; a
SIGKILL mid-outage lost 243 to 244 of 600 lines; with offsets and the queue on disk 597 to 600 arrived; and with the
Collector's synchronous log emitter 600. Alert on dropped and refused records, and for a node that dies with its
disk, keep a replicated buffer (Kafka or a gateway tier) off the node.

**Follow-ups.** *Duplicates?* Possible after a restart if a batch was sent but not acknowledged; at-least-once is
the normal guarantee. *Backpressure?* When the queue is full, data is dropped or the receiver slows down; know
which.

</details>

**Q4. Our Loki bill and query latency are growing. What do you look at?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Operating Loki at scale.

**Strong answer.** Query side: bytes and lines processed per query (the statistics Loki returns), broad selectors
such as `{namespace=~".+"}` with text filters over long ranges, `| json` before a line filter, and dashboards that
run log queries on every refresh; turn frequent ones into metrics (recording rules) and narrow selectors. Ingest
side: streams per tenant and churn (a new label value per pod or request), chunk sizes (many tiny chunks mean
too many streams), debug logging left on, and duplicate pipelines. In a lab, counting one service's lines read
39,899 lines while a needle search across all streams read all 200,000: label selection is the lever.

**Follow-ups.** *Structured metadata?* For high-cardinality fields you filter on but never select by. *Bloom
filters?* Experimental in Loki, built from structured metadata (not from line filters) and aimed at very large
deployments, per its documentation; a substring search like the lab's would not use them.

</details>

### Staff

**Q5. Design logging for 500 services producing 20 TB a day.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cost, reliability and governance at scale.

**Strong answer.** 20 TB a day is about 230 MB/s on average (computed). Structured JSON logs with a shared schema
(service, environment, trace ID, level, message), emitted to stdout. Node agents (Collector, Alloy or Fluent
Bit) with offset storage and disk queues forward to a regional gateway tier that redacts, drops debug noise,
samples repetitive lines and routes. Storage tiers by need: Loki on object storage for the bulk of operational
logs, with a reviewed label set and per-tenant stream, ingestion and per-query limits so one team cannot block or
overload the rest; at the lab's ratio its chunks would be on the order of 4 TB a day before replication
(computed, and data-dependent). A search engine (Elasticsearch or OpenSearch, data streams with ILM) only for the
subset that needs full-text search and analytics, such as audit and security logs. Retention per class.
Metrics are derived from logs only where needed, SLOs come from metrics, and cost is reported per team from
bytes ingested and queried.

**Follow-ups.** *20 TB a day in Elasticsearch?* Possible, but a large cluster; hot-warm-frozen tiers. *Compliance?*
Immutable storage for audit logs, PII redaction at the gateway.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Storage (measured, 200,000 lines, 53.1 to 53.3 MiB raw) | Loki 10.1 to 10.2 MiB of chunks; plain index 47.4 MiB; logs data stream 28.4 MiB |
| Queries (measured) | Loki scans the selected streams (a needle: all 200,000 lines); Elasticsearch looks terms up in milliseconds |
| Loki cardinality (measured) | 5,000 streams per tenant (default); then new streams refused with 429 for everyone in the tenant; existing streams continue |
| Elasticsearch cardinality (measured) | plain index refuses beyond 1,000 fields; logs data stream accepts and ignores the extra fields |
| Pipeline (measured) | outage: 600 of 600; crash with in-memory queue: 356 to 357; disk queue and offsets: 597 to 600; plus synchronous emitter: 600 |
| Retries | `max_elapsed_time` 300 s by default, then the batch is dropped |
| Labels | service, namespace, cluster, level; IDs in the line or structured metadata |

## Self-check

<details markdown="1"><summary>1. Why did Loki read every line for the needle search but only the checkout lines for the count?</summary>

The count selected one service's streams by label and read only those; the needle could be in any stream, so Loki
decompressed and scanned all of them.

</details>

<details markdown="1"><summary>2. Why was a new stream from another team refused after the user_id push?</summary>

The stream limit is per tenant; the user_id streams had used all 5,000, so any new stream in that tenant was
refused with 429 until streams expire or the limit changes. Existing streams kept ingesting.

</details>

<details markdown="1"><summary>3. Why did the same 1,200-field document fail in one Elasticsearch target and succeed in the other?</summary>

The plain index uses the default mapping limit and refuses the document; the logs data stream's template sets
`ignore_dynamic_beyond_limit`, so it stored the document and listed the extra fields in `_ignored`.

</details>

<details markdown="1"><summary>4. What did each step from scenario B to scenario D fix?</summary>

B lost the in-memory queue and the lines written while the receiver restarted without offsets. C kept the queue
and the offsets on disk but lost the few lines in the receiver's in-memory batch at the moment of the kill. D
handed lines on synchronously, so none were in flight unsaved.

</details>

<details markdown="1"><summary>5. What belongs in a log line rather than in a label?</summary>

Anything with many values: user, order, request and trace IDs, paths with parameters, error messages; labels hold
the few dimensions you select streams by.

</details>

## Sources

- Grafana Loki documentation v3.7: architecture, labels and label best practices, structured metadata, LogQL
  (line filters, parsers, query statistics), configuration reference (`max_global_streams_per_user`,
  `chunk_encoding`, `shard_streams`, `ingestion_rate_mb`), OTLP ingestion, bloom filters, retention.
  <https://grafana.com/docs/loki/latest/>, <https://grafana.com/docs/loki/latest/get-started/labels/bp-labels/>,
  <https://grafana.com/docs/loki/latest/get-started/labels/structured-metadata/>
- Loki source v3.7.10: `pkg/chunkenc/memchunk.go` (bytes-processed accounting), `pkg/ingester/instance.go` (partial
  acceptance of a push). <https://github.com/grafana/loki/tree/v3.7.10>
- Elasticsearch documentation 9.x: mapping and dynamic mapping, mapping limit settings
  (`index.mapping.total_fields.limit`, `ignore_dynamic_beyond_limit`), logs data streams and logsdb, request cache,
  index lifecycle management. <https://www.elastic.co/docs/reference/elasticsearch/index-settings/mapping-limit>,
  <https://www.elastic.co/docs/manage-data/data-store/mapping>
- OpenTelemetry Collector v0.165.0: exporter helper (sending queue, persistent queue, retries,
  `max_elapsed_time`); file_log receiver (`start_at`, `storage`); the stanza log emitter and the
  `stanza.synchronousLogEmitter` gate; file_storage extension.
  <https://github.com/open-telemetry/opentelemetry-collector/tree/v0.165.0/exporter/exporterhelper>,
  <https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.165.0/receiver/filelogreceiver>
