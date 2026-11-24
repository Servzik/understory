# Lab: telemetry stack (OpenTelemetry, Collector, Jaeger, Loki, Elasticsearch)

**Status: tested.** `run-g7.sh` (5 checks) passed 5/5 on its seventh and eighth runs on 2026-11-24
(OpenTelemetry Collector Contrib 0.165.0, Jaeger 2.23.0, OpenTelemetry Python SDK 1.45.2 on
`python:3.14.10-slim`). Runs 1 to 6 were of earlier versions; see below.
**Time:** about 3 to 4 minutes to run, 40 minutes to read the output and try the break-it exercises.
**Teaches:** G7; `run-g8.sh` (below) teaches G8. This folder is also the shared stack for the LLM telemetry chapters (H16 to H18), which will
add their own scripts here.

## Prerequisites

Docker and Python 3 (the handbook's `.venv` is used when present). Everything runs in containers on a Docker
network `g7-net`; only the frontend (`127.0.0.1:18100`) and Jaeger's UI and API (`127.0.0.1:16686`) are
published, on 127.0.0.1. A lock file (`out/g7.lock`) stops a second run, and only the run holding it cleans
up.

## Run it

```bash
bash labs/18-llm-telemetry/run-g7.sh
KEEP=1 bash labs/18-llm-telemetry/run-g7.sh   # keep everything; Jaeger UI on http://127.0.0.1:16686
```

`svc/svc.py` is one small Python service instrumented by hand with the OpenTelemetry SDK (no
auto-instrumentation, so every step is visible), run three times as frontend, checkout and payment. Payment
calls a card provider as an internal span: for every 50th request that call fails once (status ERROR, exception
recorded) and is retried inside payment, so the request succeeds and only that span carries the error; every
100th request + 7 is slow (600 ms). `traceq.py` sends traffic, reads Jaeger's v3 API and sums the
Collector's span metrics. Collector configurations are written to the work folder's `col/`.

| Section | What it does | Measured (runs 7 and 8) |
|---|---|---|
| 1. Propagation | one request; each hop reports the `traceparent` it received | one trace ID across three services, flags `03`; one trace of 6 spans with one root |
| 2. Broken propagation | checkout stops injecting the header | one request became two traces |
| 3. Head sampling | `parentbased_traceidratio` 0.1 in every SDK; 1,000 requests | 97 traces kept, all complete; 1 to 5 of 20 error traces and 0 to 2 of 10 slow ones (computed: 2 and 1 expected) |
| 4. Tail sampling | one gateway Collector: errors, latency > 500 ms, 10% of the rest; `span_metrics` on an unsampled pipeline; the Collector's own telemetry on :8888 | 20 of 20 error traces and 10 of 10 slow, 121 to 129 traces in all; policies: errors 20, slow 10, 10% share 96 to 102 of 1,001; 6,026 spans accepted; span metrics counted 20 failed card calls and every request |
| 5. Split gateways | frontend and checkout to gateway 1, payment to gateway 2; then a load-balancing Collector routing by trace ID | split: 1 to 2 of 20 error traces complete, 18 to 19 payment-only fragments, no other fragments (the hashed 10% share agreed); routed by trace ID: 20 of 20 complete |

Every section also checks that all 1,000 requests answered 200 without a connection retry.

What the earlier runs taught:

- **Run 1** failed every check. Diagnosed by hand afterwards (the run's output shows only the symptoms): the
  services copied incoming headers into a plain dictionary whose keys arrived capitalised (`Traceparent`), so
  the case-sensitive lookup found nothing and every hop started a new trace; and Jaeger 2.23.0 no longer serves
  the old search endpoint (`/api/traces?service=...`), only `/api/v3`.
- **Run 2** fixed the header lookup; the v3 query asked for 20,000 traces, above Jaeger's limit of 10,000, and
  got HTTP 400 (diagnosed by hand; the helper now reports failed queries); a send also hit a connection timeout
  after a container was recreated (sends retry failed connections, and a retry now fails the section).
- **Run 3** passed 3 of 5. The split-gateway test did not split, because checkout's client span was also marked
  ERROR when payment answered 503; payment now retries its card call internally, so the error is in one span
  only. Span metrics were empty because the connector flushes every 60 s by default (now 5 s).
- **Run 4** passed 4 of 5; the span-metric error count looked at payment's server span instead of the card call.
- **Run 5** passed 5 of 5, and an independent review followed. It led to: a stricter "complete trace" (one
  root span and every span present), fragment counts per kind, checks that every request succeeded, the
  Collector's own telemetry, current Jaeger query parameter names, a race-free lock, and cached images used
  when offline. **Run 6** passed with those changes but read one telemetry counter under a wrong name.

## Break it

See the break-it exercises in G7: a very short `decision_wait`, an HTTP error marked on checkout's client span,
non-parent-based samplers with equal and unequal ratios, a gateway added while traffic runs, a tiny `num_traces`.
After a `KEEP=1` run, remove the containers and network before the next run:
`docker rm -fv g7-frontend g7-checkout g7-payment g7-gw1 g7-gw2 g7-agent g7-jaeger` and `docker network rm g7-net`.

## What you should now be able to explain

- How `traceparent` carries a trace across services, and what one non-propagating hop does.
- What head sampling and tail sampling each keep and lose, with numbers.
- Why tail sampling needs all spans of a trace at one Collector, and how the load-balancing exporter achieves
  it.
- Why metrics are computed from spans before sampling.

## Part G8: logs in Loki and Elasticsearch, and a durable pipeline (`run-g8.sh`, runs 3 and 4 (draft))

**Status: tested.** `run-g8.sh` (4 checks) passed 4/4 on runs 3 and 4 (draft) on 2026-11-24 (Loki 3.7.10, Elasticsearch
9.5.7, OpenTelemetry Collector Contrib 0.165.0). **Time:** about 5 minutes. Loki on `127.0.0.1:13100`
(configuration in `loki/loki.yaml`: filesystem storage, TSDB index, ingestion rate raised for the bulk load),
Elasticsearch on `127.0.0.1:19200` (single node, security off for this local lab, 1 GB heap; the container
needs about 1.5 GB). Volumes `g8-logs`, `g8-colstate`, `g8-lokidata`; network `g8-net`; all removed at the end
(`KEEP=1` keeps them). `logq.py` generates the logs (fixed seed), pushes them and runs the queries.

| Section | What it does | Measured (runs 3 and 4 (draft)) |
|---|---|---|
| 1. Storage | 200,000 JSON lines (53.2 MiB) to Loki (labels service, level) and Elasticsearch (dynamic mapping); Loki flushed, Elasticsearch force-merged | Loki 30 streams (automatic stream sharding), 10.2 MiB of chunks; Elasticsearch 48 to 52 MiB, 19 fields and sub-fields |
| 2. Queries | checkout count, a needle order ID, a structured filter, a phrase; each twice | all exact in both; Loki read about 13 MB for one service and about 66 to 72 MB for searches across all streams; Elasticsearch 1 to 12 ms |
| 3. Cardinality | 20,000 lines with `user_id` as a Loki label; a new stream from another team; a 1,200-field Elasticsearch document | Loki at 5,000 streams, HTTP 429, 6,355 lines stored, 13,646 discarded (`stream_limit`), the other team refused too; Elasticsearch "Limit of total fields [1000] has been exceeded" |
| 4. Pipeline | Collector `file_log` -> `otlp_http` -> a fresh Loki; Loki down 20 s; in-memory queue, then a kill, then `file_storage` | 600 of 600; 354 to 358 of 600 after the kill; 596 to 600 of 600 with `file_storage` (a SIGKILL can still cost the last few lines) |

What the earlier runs taught: **run 1** passed 2 of 4: the Loki image has no shell, so the disk size could not be
measured inside it (now a helper container reads Loki's volume), the stream metric carries a label (so an exact
name match read 0), and the pipeline section received nothing, because section 3 had already used up the
tenant's 5,000-stream limit, so the writer's new stream was refused: a finding the lab now measures on purpose,
with a fresh Loki for section 4. **Runs 2 and 3** passed 4 of 4; the label listing explained the 30 streams, and
the receiver moved to its new name `file_log`.
