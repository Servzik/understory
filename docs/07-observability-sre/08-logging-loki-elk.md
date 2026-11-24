# G8 Logging: Loki and ELK

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G7](07-opentelemetry-tracing.md) (the Collector pipeline); [G3](03-prometheus-internals.md)
for why labels cost memory. Dashboards over logs are [G6](06-grafana-dashboards.md).

**Progress**

- [ ] I can explain index-labels (Loki) versus index-everything (Elasticsearch), and what each costs
- [ ] I can predict which queries are cheap in each, and why
- [ ] I can say what high cardinality does to each, and what their limits do
- [ ] I can design a log pipeline that does not lose logs when a node or the backend dies
- [ ] I can argue for structured logs, and say what belongs in labels and what in the line
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Logs are usually the largest and most expensive telemetry a company keeps, and the two dominant designs make
opposite bets. Elasticsearch (the "E" of ELK: Elasticsearch, Logstash, Kibana) builds an inverted index of
every field so any search is fast; Loki indexes only a few labels and stores the lines compressed, so storage
is cheap and searches read data. Interviewers ask "Loki or Elasticsearch, and why?", "how do you avoid losing
logs when a node dies?" and "what does structured logging have to do with cardinality?". The lab sends the
same 200,000 JSON log lines to both, asks both the same questions, pushes both past their cardinality limits,
and takes a log pipeline through a backend outage and a crash.

## Mental model

```text
 Loki            stream = unique label set (service="checkout", level="error"); index: labels -> chunks
                 chunk = compressed lines of one stream over a time range; queries pick streams by label,
                 then decompress and scan (filters, | json parsing) at query time
 Elasticsearch   document = one log line as JSON; every field mapped and indexed (inverted index, doc values);
                 queries look terms up in the index; storage and indexing cost more
 cardinality     Loki: each label value combination is a stream -> memory, small chunks; per-tenant stream limit
                 Elasticsearch: each field name is a mapping entry -> cluster state; 1,000-field limit per index
 pipeline        app -> stdout/file -> agent (Collector, Fluent Bit, Alloy) -> buffer -> backend
                 durability = file offsets that survive restarts + a queue on disk + retries + backpressure
```

## How it actually works

### The lab

The lab script ([lab page](../labs/telemetry-stack.md), `run-g8.sh` in `labs/18-llm-telemetry`) runs Loki
3.7.10 (single binary, filesystem storage, TSDB index, schema v13, ingestion rate limit raised so the bulk load
is not throttled; `loki/loki.yaml`) and Elasticsearch 9.5.7 (single node, security off for the local lab,
1 GB heap) on a Docker network, and generates 200,000 JSON log lines with a fixed seed (five services, four
levels, HTTP fields, a user ID from 10,000, a unique order ID, a trace ID). The helper `logq.py` pushes them to
Loki's push API with only `service` and `level` as labels, bulk-indexes them into Elasticsearch with dynamic
mapping, and runs the queries. The last section uses OpenTelemetry Collector Contrib 0.165.0. Figures are from
runs 3 and 4 (4 of 4 checks passed in each); runs 1 to 2 were of earlier versions (the lab page lists what they taught).

### What each stores (measured)

| Store | 200,000 lines, 53.2 MiB of raw JSON | Load time |
|---|---|---|
| Loki | 30 streams; **10.1 to 10.2 MiB of compressed chunks** in 38 to 42 files after a flush; the label index was not yet on disk (still in the ingester's TSDB head) | 5 s |
| Elasticsearch | **51.6 to 51.7 MiB** after a force-merge to one segment; 19 mapped fields and sub-fields | 9 s |

Loki stored the lines compressed (gzip is the default chunk encoding in 3.7, from the configuration reference)
with an index of label values only. Five services and four levels make 20 label sets, yet Loki reported
30 streams: its label names were `__stream_shard__`, `level`, `service`, `service_name`. Loki 3 adds a `service_name` label on its own, and its
automatic stream sharding (`shard_streams`, on by default) split the busiest streams by adding a
`__stream_shard__` label, to keep each under the per-stream rate limit. Elasticsearch indexed every field: dynamic mapping turned each string into a `text`
field for full-text search plus a `keyword` sub-field for exact matches and aggregations, and numbers into
`long` and `float` fields, so it kept an inverted index and column-oriented doc values for all of them. The
ratio, not the absolute numbers, is the point: this is one small, repetitive data set on one node, and
Elasticsearch's size can be cut with explicit mappings (no `text` where only exact matches are needed),
`best_compression` and by not indexing fields nobody searches.

### The same questions to both (measured)

| Question (truth from the generator) | Loki: result, bytes processed, time | Elasticsearch: result, `took` |
|---|---|---|
| lines of service checkout (39899) | 39899; 13.2 MB; 0.04 s | 39899; 8 to 10 ms |
| the line with order ord-91900000 (1) | 1 lines; 72.1 to 72.3 MB; 0.09 to 0.10 s | 1; 2 ms |
| checkout, status >= 500, > 100 ms (43) | 43; 13.2 MB; 0.05 s | 43; 2 to 3 ms |
| text "finished with 404" (31940) | 31940; 65.6 MB; 0.13 s | 31940; 1 ms |

Both gave exact answers. The difference is how. Loki chose streams by label from its small index, then
decompressed and scanned their chunks: counting checkout lines read only the checkout streams (about
13 MB), but the needle search and the free-text phrase read every stream (about 72 MB,
more than the raw file because Loki counts the lines and their metadata uncompressed). The structured
filter parsed every checkout line at query time with `| json`. Elasticsearch answered each from its index in a
few milliseconds, whichever field was asked. On one node with 200,000 lines both are fast; the scaling
behaviour is what differs (documentation and arithmetic): Loki's cost grows with the bytes in the selected
streams and is spread across queriers by time and stream shards, so narrow labels and short time ranges keep
it cheap; Elasticsearch's cost was paid at ingest, in CPU, memory and disk for the index, and stays low at
query time.

### Cardinality: what each refuses (measured)

| Test | Result |
|---|---|
| 20,000 lines to Loki with `user_id` (8,639 distinct values) as an extra label | streams in memory rose to **5,000**, the default `max_global_streams_per_user`; pushes then got HTTP 429 "maximum active stream limit exceeded" |
| Lines stored with a `user_id` label | 6,355 (requests of 2,000 lines: 4,000 lines in accepted requests, but Loki also kept the valid streams of rejected requests); `loki_discarded_samples_total{reason="stream_limit"}` counted 13,646 refused lines |
| Then one line for a new stream of another team | **HTTP 429**: the limit is per tenant, so one team's label exhausted it for everyone |
| One Elasticsearch document with 1,200 distinct field names | refused: "Limit of total fields [1000] has been exceeded" (`index.mapping.total_fields.limit`) |

In Loki every distinct label set is a stream with its own chunks in ingester memory and its own index
entries; a label like `user_id`, `request_id` or `trace_id` turns each line into its own tiny stream, which the
Loki documentation's label best practices warn against: labels are for low-cardinality dimensions you select
by (service, environment, cluster, level), and high-cardinality values belong in the line, where `|=` or
`| json` find them, or in structured metadata, which is stored with each line without creating streams. In
Elasticsearch the equivalent mistake is the field explosion: JSON whose keys are data (a map of user IDs to
values, request headers as keys) grows the mapping, which every node keeps in its cluster state; the
1,000-field default limit stops it. Both limits protect the system and both fail loudly at the sender, which
is why the pipeline must handle refusals rather than retry them forever.

### A pipeline that survives an outage and a crash (measured)

An OpenTelemetry Collector tailed a log file (the `file_log` receiver, formerly `filelog`) and sent it to a
fresh Loki over OTLP (`otlp_http` to Loki's `/otlp` endpoint), with retries (1 s to 5 s, up to 300 s) and a
sending queue. A writer appended 600 lines at 20 a second; Loki was stopped from second 5 to second 25:

| Scenario | Lines in Loki (of 600) |
|---|---|
| A. In-memory queue, Collector keeps running | **600** |
| B. In-memory queue, Collector killed (SIGKILL) at second 15 and started again | **355 to 358** |
| C. `file_storage` extension for the sending queue and for the file offsets, same kill | **600** |

The in-memory queue plus retries rode out a 20-second outage, but the queue lived in the process: killing the
Collector mid-outage lost 242 to 245 lines, the batches that were waiting for Loki, and the restarted receiver,
having no saved offset, started at the end of the file (`start_at: end` is the default). With `file_storage`,
the queue was on disk and the receiver saved its offsets, so the restarted Collector picked up both: 600 of
600 lines arrived. Across the runs a few lines were still lost in one case (lab-page note), so a SIGKILL can still
cost the lines being handled at that instant; the lab did not isolate where (between the saved offset and the
queue, most likely). Persistence turns a large loss into a small one; it is at-least-once at best, not exactly
once. The exporter-helper README describes exactly this: items in a persistent queue are picked up
again after a restart. The same design applies to Fluent Bit (filesystem buffering) and Grafana Alloy.

What the lab did not test, from the same documentation and practice: a full disk or a queue at capacity drops
data (queue size defaults to 1,000 batches); a node that dies with its disk is only covered if logs also exist
elsewhere (the container runtime's files on the node, or a replicated buffer); and a backend that refuses data
(429 for limits, 400 for bad timestamps) must not be retried forever, so watch the Collector's failed-send and
dropped counters.

### Structured logs (practice)

Write logs as JSON (or logfmt) with consistent field names, ideally aligned with OpenTelemetry's semantic
conventions, and include the trace ID so a log line links to its trace (G7). Structured logs make Loki's
`| json` filters and Elasticsearch's field queries exact, and they make the cardinality decision explicit:
a few fields become labels (Loki) or indexed keyword fields (Elasticsearch), and everything else stays in
the line or as unindexed fields. Log levels matter for cost: debug logging switched on in production is the
most common cause of a log bill doubling.

## Hands-on

```bash
bash labs/18-llm-telemetry/run-g8.sh          # about 5 minutes; needs Docker and Python; Elasticsearch uses about 1.5 GB
KEEP=1 bash labs/18-llm-telemetry/run-g8.sh   # keep Loki on http://127.0.0.1:13100 and Elasticsearch on :19200
```

What the lab used:

```text
POST /loki/api/v1/push                       (labels service, level; JSON lines)        POST /flush (Loki)
GET  /loki/api/v1/query, /query_range        (LogQL; data.stats.summary.totalBytesProcessed, execTime)
POST /logs/_bulk, /logs/_search, /logs/_forcemerge, GET /_cat/indices (Elasticsearch)
Collector: file_log receiver (storage: file_storage), otlp_http exporter -> http://loki:3100/otlp,
           sending_queue (storage: file_storage), retry_on_failure
```

```logql
sum(count_over_time({service="checkout"}[2h]))
{service=~".+"} |= "ord-91900000"
sum(count_over_time({service="checkout"} | json | status >= 500 and duration_ms > 100 [2h]))
```

Break-it exercises (predict first):

1. Push the 200,000 lines with `path` as an extra Loki label. How many streams, and what happens to chunk sizes?
2. Store `user_id` as structured metadata instead of a label. Can you still filter by it, and what does it cost?
3. Index the logs into Elasticsearch with an explicit mapping (keywords only, `msg` as `text`, no `text` sub-fields
   elsewhere). How much smaller is the index?
4. Run scenario B with `start_at: beginning`. What changes in the count?
5. Fill the Collector's disk queue during a long outage (`queue_size: 5`). What is dropped, and where is it counted?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Pushes to Loki fail with 429 "maximum active stream limit exceeded" | A high-cardinality label | `loki_ingester_memory_streams`, the label in the error | Move the value into the line or structured metadata; raise the limit per tenant only deliberately |
| Every team's new logs refused at once | Stream limit is per tenant; one team exhausted it | 429 for unrelated streams | Separate tenants, per-tenant limits, label review in CI |
| Elasticsearch refuses documents: "Limit of total fields" | Field explosion (data used as keys) | Mapping size | Fix the log schema; `flattened` type; dynamic: false |
| Loki queries slow and expensive | Selector too broad, long range, filters on unindexed text | Bytes processed in the query statistics | Narrower labels, shorter ranges, recording rules for metrics from logs |
| Elasticsearch disk and heap grow fast | Every field indexed, `text` plus `keyword` for strings | Index size per day, mapping | Explicit mappings, ILM rollover and deletion, `best_compression` |
| Logs missing after a node or agent crash | In-memory buffers; no saved offsets | Gaps around the restart time | Persistent queue (`file_storage`), offset storage, node-local files kept until shipped |
| Logs duplicated after a restart | Offsets not saved and `start_at: beginning` | Repeated lines | Offset storage |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Loki (index labels) | Cheap storage (object storage), cheap ingest, simple to run | Queries scan data; label design matters; full-text search is brute force |
| Elasticsearch / OpenSearch (index everything) | Fast arbitrary search and aggregations | Ingest CPU, heap, disk; mapping management; cluster operations |
| ClickHouse-based stores | Columnar compression, SQL | Schema design; another system |
| Structured metadata (Loki) | High-cardinality fields without streams | Filter-only, not index-selected |
| In-memory pipeline queue | Simple, fast | Lost on crash |
| Persistent queue and offsets | Survives restarts | Disk to manage; a full disk still drops data |

## Production concerns

- **Label budget:** a short, reviewed list of Loki labels (service, namespace, cluster, level); everything else
  in the line or structured metadata; per-tenant stream limits so one team cannot block others.
- **Elasticsearch mappings:** explicit templates, ILM for rollover and retention, shard sizes in the tens of GB.
- **Pipeline durability:** persistent queues and offset storage on agents, retries with limits, alerts on
  dropped and refused records, and disk sized for the longest backend outage you accept.
- **Retention and cost:** retention per stream or index, debug logs off by default, sampling of noisy
  repetitive logs (with metrics for the counts).
- **Correlation:** trace IDs in every log line, links from traces to logs and back (G7).

## Common misconceptions

- **"Loki is just a cheaper Elasticsearch."** It answered a needle search by reading every stream (about
  72 MB); Elasticsearch looked it up.
- **"Elasticsearch is too big to consider."** On this data it used 51.6 to 51.7 MiB against Loki's 10.1 to 10.2 MiB, and
  answered every question in milliseconds; the cost is real but it buys arbitrary search.
- **"Put the request ID in a label so it can be found."** Loki stopped at 5,000 streams and then refused
  another team's logs too.
- **"A 429 means nothing was stored."** Loki kept the valid streams of rejected requests (6,355 lines).
- **"Retries make the pipeline reliable."** They covered the outage, but a crash lost 242 to 245 of 600 lines;
  with the queue and the offsets on disk, 600 arrived.

## Interview section

### Say it out loud (about 60 seconds)

> Elasticsearch indexes every field, so any search is a fast index lookup, and it pays at ingest in CPU, heap
> and disk; Loki indexes only a few labels, stores lines as compressed chunks, and pays at query time by
> scanning the selected streams. In a lab with the same 200,000 JSON lines, Loki kept about a fifth of the raw
> size and Elasticsearch about the raw size; both answered every question exactly, Elasticsearch in
> milliseconds, Loki by reading tens of megabytes for a needle search. Cardinality is the trap in both: a
> user ID as a Loki label ran into the 5,000-stream limit and then blocked another team's new streams, and a
> document with 1,200 field names hit Elasticsearch's 1,000-field limit. So labels stay low-cardinality and
> IDs go in the line or structured metadata. For reliability, the agent needs saved file offsets and a
> persistent queue: retries alone survived a backend outage, but killing the Collector mid-outage lost about
> 40% of the lines, and with both on disk it lost none or a handful.

### Fundamental

**Q1. Loki or Elasticsearch: how do they differ, and when do you pick each?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The two indexing designs and their cost models.

**Strong answer.** Elasticsearch builds an inverted index and doc values for every field; queries of any
kind are index lookups, and the cost is paid at ingest: CPU, heap, disk and mapping management. Loki indexes
only label sets (streams) and stores lines in compressed chunks, usually in object storage; queries select
streams by label and scan them, so cost is paid at query time and grows with the bytes scanned. In a lab with
the same 200,000 lines Loki stored 10.1 to 10.2 MiB and Elasticsearch 51.6 to 51.7 MiB; both answered exactly, but
Loki read about 72 MB to find one order ID while Elasticsearch took a few milliseconds. I pick Loki for
high-volume operational logs that are mostly queried by service and time, close to Grafana and Prometheus
labels; Elasticsearch or OpenSearch where people search arbitrary fields across everything, security
analytics, or need heavy aggregations.

**Follow-ups.** *Can Loki search full text?* Yes, by scanning; filters like `|=` and `| json` run at query
time. *Can Elasticsearch be cheaper?* Explicit mappings, fewer indexed fields, `best_compression`, ILM and
frozen tiers.

</details>

**Q2. What should be a Loki label?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cardinality discipline.

**Strong answer.** Low-cardinality dimensions you select by: service, namespace, cluster, environment, maybe
level. Each distinct label set is a stream with its own chunks and index entries; IDs, paths with parameters,
user names and trace IDs as labels create a stream per value. In a lab, `user_id` as a label hit the default
5,000-stream limit with HTTP 429, and then a new stream from another team was refused too, because the limit
is per tenant. High-cardinality values go in the line (found with `|=` or `| json`) or in structured metadata.

**Follow-ups.** *What did the lab see about 429s?* Loki still stored the valid streams of rejected requests,
so a 429 is not all-or-nothing. *How do you enforce it?* Label allow-lists in the agent, per-tenant limits,
review.

</details>

### Senior

**Q3. How do you avoid losing logs when a node or the log backend dies?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Pipeline durability.

**Strong answer.** Losses happen in three places: logs not yet read from the file, batches buffered in the
agent, and batches refused by the backend. So: write logs to files (or the container runtime's node files) that
outlive the process; the agent saves its file offsets (`storage` on the `file_log` receiver) and keeps its send
queue on disk (`file_storage` on the sending queue), with retries and a bound. In a lab, retries alone carried
an in-memory queue through a 20-second Loki outage, but killing the Collector mid-outage lost 242 to 245 of 600
lines; with offsets and the queue on disk 600 arrived. Size the disk for the longest outage you accept,
alert on dropped and refused records, and for a node that dies with its disk, keep a short replicated buffer
(Kafka or a gateway tier) between agents and the backend.

**Follow-ups.** *Duplicates?* Possible after a restart if a batch was sent but not acknowledged; at-least-once
is the normal guarantee. *Backpressure?* When the queue is full, data is dropped or the receiver slows down;
know which.

</details>

**Q4. Our Loki bill and query latency are growing. What do you look at?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Operating Loki at scale.

**Strong answer.** Query side: bytes processed per query (the statistics Loki returns), broad selectors such as
`{namespace=~".+"}` with text filters over long ranges, and dashboards that run log queries on every refresh;
turn frequent ones into metrics (recording rules) and narrow selectors. Ingest side: streams per tenant and
churn (a new label value per pod or request), chunk sizes (many tiny chunks mean too many streams), debug
logging left on, and duplicate pipelines. In a lab, counting one service's lines read about 13 MB while a needle
search across all streams read about 72 MB: label selection is the lever.

**Follow-ups.** *Structured metadata?* For high-cardinality fields you filter on but never select by. *Bloom
filters?* Loki has had experimental accelerations for needle searches; check the version's documentation.

</details>

### Staff

**Q5. Design logging for 500 services producing 20 TB a day.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cost, reliability and governance at scale.

**Strong answer.** Structured JSON logs with a shared schema (service, environment, trace ID, level, message),
emitted to stdout. Node agents (Collector, Alloy or Fluent Bit) with offset storage and disk queues forward to
a regional gateway tier that redacts, drops debug noise, samples repetitive lines and routes. Storage tiers by
need: Loki on object storage for the bulk of operational logs, with a reviewed label set and per-tenant
stream and ingestion limits so one team cannot block the rest; a search engine (Elasticsearch or OpenSearch)
only for the subset that needs full-text search and analytics, such as audit and security logs, with explicit
mappings and ILM. Retention per class (days for debug, months for audit). Metrics are derived from logs only
where needed, and SLOs come from metrics, not log queries. Cost is reported per team from bytes ingested and
queried.

**Follow-ups.** *20 TB a day in Elasticsearch?* Possible, but expect a large cluster; hot-warm-frozen tiers.
*Compliance?* Immutable storage for audit logs, PII redaction at the gateway.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Storage (measured, 200,000 lines, 53.2 MiB raw) | Loki 10.1 to 10.2 MiB of chunks; Elasticsearch 51.6 to 51.7 MiB |
| Queries (measured) | Loki scans selected streams (needle: about 72 MB read); Elasticsearch index lookups in milliseconds |
| Loki cardinality (measured) | 5,000 streams per tenant (default), then 429 for everyone in the tenant; 429 requests partly stored |
| Elasticsearch cardinality (measured) | 1,000 fields per index (default), then the document is refused |
| Pipeline (measured) | outage only: 600 of 600; crash with in-memory queue: 355 to 358 of 600; with file_storage queue and offsets: 600 |
| Labels | service, namespace, cluster, level; IDs in the line or structured metadata |

## Self-check

<details markdown="1"><summary>1. Why did Loki read far more bytes for the needle search than for counting checkout lines?</summary>

The checkout count selected one service's streams by label and read only those; the needle could be in any
stream, so Loki decompressed and scanned all of them.

</details>

<details markdown="1"><summary>2. Why was a new stream from another team refused after the user_id push?</summary>

The stream limit is per tenant; the user_id streams had used all 5,000, so any new stream in that tenant was
refused with 429 until streams expire or the limit changes.

</details>

<details markdown="1"><summary>3. What did the 1,200-field document show about Elasticsearch?</summary>

Every new field name grows the index mapping, which the cluster keeps in its state; the default limit of 1,000
total fields refused the document.

</details>

<details markdown="1"><summary>4. Why did scenario B lose lines, and what fixed it in scenario C?</summary>

The batches waiting for Loki were in the Collector's memory and died with it, and the restarted receiver had no
saved offset, so it started at the end of the file. With `file_storage`, both the queue and the offsets
survived the restart.

</details>

<details markdown="1"><summary>5. What belongs in a log line rather than in a label?</summary>

Anything with many values: user, order, request and trace IDs, paths with parameters, error messages; labels
hold the few dimensions you select streams by.

</details>

## Sources

- Grafana Loki documentation v3.7: architecture, labels and label best practices, structured metadata, LogQL
  (line filters, parsers, query statistics), configuration reference (`max_global_streams_per_user`,
  `chunk_encoding`, `ingestion_rate_mb`), OTLP ingestion. <https://grafana.com/docs/loki/latest/>,
  <https://grafana.com/docs/loki/latest/get-started/labels/bp-labels/>,
  <https://grafana.com/docs/loki/latest/get-started/labels/structured-metadata/>
- Elasticsearch documentation 9.x: mapping, dynamic mapping, mapping limit settings
  (`index.mapping.total_fields.limit`), force merge, index lifecycle management.
  <https://www.elastic.co/docs/reference/elasticsearch/index-settings/mapping-limit>,
  <https://www.elastic.co/docs/manage-data/data-store/mapping>
- OpenTelemetry Collector v0.165.0: exporter helper (sending queue, persistent queue, retries); file_log
  receiver (`start_at`, `storage`); file_storage extension.
  <https://github.com/open-telemetry/opentelemetry-collector/tree/v0.165.0/exporter/exporterhelper>,
  <https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.165.0/receiver/filelogreceiver>
