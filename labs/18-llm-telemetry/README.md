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

## Part G8: logs in Loki and Elasticsearch, and a durable pipeline (`run-g8.sh`, runs 7 and 8)

**Status: tested.** `run-g8.sh` (4 checks) passed 4/4 on its seventh and eighth runs on 2026-11-24 (Loki 3.7.10,
Elasticsearch 9.5.7, OpenTelemetry Collector Contrib 0.165.0). **Time:** about 5 minutes. Loki for the bulk load on
`127.0.0.1:13100` (configuration in `loki/loki.yaml`: filesystem storage, TSDB index, ingestion rate raised for the
bulk load), a second Loki for the pipeline on `127.0.0.1:13101`, Elasticsearch on `127.0.0.1:19200` (single node,
security off for this local lab, 1 GB heap; the container needs about 1.5 GB). Volumes `g8-logs`, `g8-colstate`,
`g8-lokidata`; network `g8-net`; all removed at the end (`KEEP=1` keeps them). `logq.py` generates the logs (fixed
seed), loads them, runs the queries and reads the pipeline's lines back by sequence number.

| Section | What it does | Measured (runs 7 and 8) |
|---|---|---|
| 1. Storage | 200,000 JSON lines (53.2 MiB) to Loki (labels service, level), a plain Elasticsearch index (dynamic mapping) and a `logs-*` data stream (built-in template) | Loki 30 streams (10 sharded by the bulk load), 10.1 to 10.2 MiB of chunks; plain index 47.4 MiB; data stream 28.4 MiB (logsdb, best_compression) |
| 2. Queries | checkout count, a needle order ID, a structured filter, a phrase; Loki metric queries, Elasticsearch with the request cache off | all exact; Loki read 39,899 lines for one service and all 200,000 for the needle and the phrase; Elasticsearch milliseconds |
| 3. Cardinality | 20,000 lines with `user_id` as a Loki label; a new stream from another team; a 1,200-field document to both Elasticsearch targets | Loki at 5,000 streams, 429; 6,355 lines stored, 13,645 discarded (`stream_limit`); the other team's new stream refused for the same reason; plain index refused the document, data stream accepted it and ignored 217 fields |
| 4. Pipeline | Collector `file_log` -> `otlp_http` -> Loki, Loki down about 38 s, 600 numbered lines read back | in-memory queue: 600; plus a SIGKILL: 356 to 357 (one gap, seq 104 to 347); file_storage: 600 and 597 (seq 288 to 290 lost in one run); plus `stanza.synchronousLogEmitter`: 600 in both |

What the earlier runs taught:

- **Run 1** passed 2 of 4: the Loki image has no shell, so the disk size could not be measured inside it (a helper
  container now reads Loki's volume); the stream metric carries a label, so an exact name match read 0; and the
  pipeline received nothing, because section 3 had used up the tenant's 5,000-stream limit and the writer's new
  stream was refused, a finding the lab now measures on purpose, with a separate Loki for the pipeline.
- **Runs 2 to 4** passed 4 of 4; a label listing explained the 30 streams and the receiver moved to `file_log`.
  **Run 5** (with an earlier, stricter check) got 596 of 600 in the file_storage scenario.
- An independent review followed. It found that the Elasticsearch claims held only for a plain index (Elasticsearch
  9 applies logsdb, `best_compression` and an ignore-beyond-limit field policy to `logs-*` data streams); that
  the needle query took a different path from the others and Elasticsearch's timings were cache hits; and that
  scenario C was not checked for duplicates and its loss was explainable from the Collector's source. The lab now
  loads a data stream too, runs metric queries only with Loki's statistics, turns the request cache off, reads
  every pipeline line back by sequence number, adds scenario D with the synchronous emitter, and uses a separate
  Loki for the pipeline. **Run 6** passed with those changes; runs 7 and 8 are the final runs.

## Part H16: cold start and scaling signals for an LLM server (`run-h16.sh`)

**Status: tested.** 9/9 checks on runs 1 and 2 of the final script on 2026-12-05 (and on one earlier run of the same
script). A first attempt failed before measuring anything: the path to `h15_bench.py` was given as an absolute Git
Bash path, which the script's `MSYS_NO_PATHCONV=1` left unconverted; it is now relative.

```bash
bash labs/24-gpu/run-h14.sh                 # once: the vLLM image (~10 GB) and the model weights
bash labs/18-llm-telemetry/run-h16.sh       # NVIDIA GPU with 8 GB, Docker; about 10 minutes
```

Uses the H14 image, model and weight cache, and `labs/24-gpu/h15_bench.py` as the load generator. What it does:

1. Starts vLLM five ways and measures time to ready and the phases from vLLM's own timestamped log: default; with an
   empty compile-cache volume (`h16-vllm-cache`, which it fills); with that cache reused; reused plus the
   `--kv-cache-memory` value vLLM printed; and `--enforce-eager`. After each start it streams one 128-token request
   to read the time per output token.
2. Sends 1,175-token prompts at 8, 64, 128 and 256 requests per second for 15 seconds each, sampling GPU utilisation
   (`nvidia-smi`) and vLLM's running, waiting and KV-cache gauges every second.

## Part H17: an LLM server's SLIs from its own histograms (`run-h17.sh`)

**Status: tested.** 9/9 checks on runs 1 and 2 of the final script on 2026-12-05. Two earlier attempts: the first
stopped before measuring because Docker Desktop was not running; the second passed 7 of 8 with an earlier check that
expected the queue-time p95 at normal load to be under 0.1 s. It read 285 ms although no request had queued: the
smallest queue-time bucket is 0.3 s and `histogram_quantile` interpolates inside it. The script now also reads the
mean queue time (sum ÷ count) and the share queued within 0.3 s, and checks the interpolation artefact on purpose.

```bash
bash labs/24-gpu/run-h14.sh                 # once: the vLLM image (~10 GB) and the model weights
bash labs/18-llm-telemetry/run-h17.sh       # NVIDIA GPU with 8 GB, Docker; about 5 minutes
```

vLLM v0.34.0 (H14's image, model and weight cache) on `127.0.0.1:18000` and Prometheus v3.16.0 on
`127.0.0.1:19090`, on the Docker network `h17-net`, scraping vLLM every 2 seconds; all removed at the end. What it
does:

1. Prints the bucket bounds of vLLM's TTFT and inter-token-latency histograms.
2. Sends 1,175-token prompts with 64 output tokens at 32 requests per second for 60 s (normal load) and at 128 for
   40 s (overload), with `labs/24-gpu/h15_bench.py`. After each window, `h17_promq.py` runs PromQL instant queries:
   percentiles of TTFT, inter-token, queue and end-to-end latency; token rates; average running and maximum waiting
   requests; maximum KV-cache use; preemptions; mean queue time; and the share of requests meeting "TTFT ≤ 0.5 s"
   and of token gaps meeting "≤ 0.05 s", from the buckets at those bounds.
3. Compares the server's TTFT with the client's for the same requests.

| | Normal, 32 req/s (runs 1 and 2) | Overload, 128 req/s (runs 1 and 2) |
|---|---|---|
| Requests (Prometheus / client) | 1,916 and 1,922 / 1,872 | 5,232 and 5,238 / 5,111 |
| Server TTFT p50 / p95 / p99 | 27.3 to 27.6 / 39 / 60 to 169 ms | 16.0 to 19.4 / 37.5 to 37.9 / 39.5 to 39.6 s |
| Client TTFT p50 / p95 / p99 | 32 to 34 / 53 to 54 / 63 to 64 ms | 16.6 to 18.5 / 32.7 to 37.1 / 34.4 to 39.1 s |
| Inter-token p50 / p95 | 5.1 to 5.2 / 9.7 to 9.8 ms | 74.7 to 78.2 / 97.5 to 97.8 ms |
| Queue time: interpolated p50 / mean / share ≤ 0.3 s | 150 ms / 0.0 ms / 100% | 16.2 to 18.8 s / 15.9 to 18.3 s / 5.0% |
| Running (average) / waiting (maximum) / KV (maximum) | 11.3 to 12.3 / 0 / 1.2 to 1.4% | 226.7 to 229.9 / 2,312 to 2,470 / 11.4 to 11.5% |
| Tokens per second, prompt / generated | 34,000 / 1,850 | 70,700 to 75,200 / 3,890 to 4,090 |
| Good ratio, TTFT ≤ 0.5 s / gaps ≤ 0.05 s | 1.0000 / 0.9999 to 1.0000 | 0.038 to 0.050 / 0.30 to 0.37 |
| Burn rate against 99% | 0 | 95 to 96 times / 63 to 70 times |

Preemptions were 0 in every window. Output in `out/h17-<timestamp>/`: `buckets.txt`, `prom-*.json`, `client-*.json`,
`summary.txt`, `checks.txt` and the generated `prometheus.yml`.

## Part H18: GPU signals from DCGM Exporter, and what "100% utilisation" hides (`run-h18.sh`)

**Status: tested.** 11/11 checks on runs 1 and 2 of the final script on 2026-12-05. Two earlier runs of earlier
versions: the first passed 6 of 9. The one-SM kernel read 0.79 utilisation because each 128 ms launch left a gap
under WSL's GPU scheduling (launches are now about 1.3 s), and the health check failed because DCGM's POWER watch
reported a WARN. The second run recorded the health labels: `DCGM_FR_CLOCK_THROTTLE_POWER`, severity MONITOR, during
power-capped work. The checks now assert exactly that and add two power-cap checks.

```bash
bash labs/18-llm-telemetry/run-h18.sh     # NVIDIA GPU, Docker; about 4 minutes
```

DCGM Exporter 4.10.0 (DCGM 4.8.0, `nvcr.io/nvidia/k8s/dcgm-exporter:4.8.0-4.10.0` by digest) on `127.0.0.1:19400`,
collecting every second, with `dcgm/h18-counters.csv`: the release's default rows plus throttle counters, clock events,
Xid counts, health and the SM profiling fields. Removed at the end. What it does:

1. Lists the fields served and those the exporter skipped (profiling is not supported on this GeForce GPU).
2. Samples idle for 10 s, then runs six 20-second workloads from `h18_load.py` in the pinned PyTorch image (Triton for
   the custom kernel), while `h18_sample.py` reads the exporter and `nvidia-smi` every second.
3. Compares utilisation, memory utilisation, power, SM clock, temperature, clock events, throttle time and health
   with the useful work each workload did.

| Workload (runs 1 and 2) | GPU util | Memory util | Power | SM clock | Useful work |
|---|---|---|---|---|---|
| idle | 0.00 | 0.00 | 17 W | 1,980 MHz | |
| matmul (fp16 8192²) | 1.00 | 0.28 to 0.29 | 97 to 102 W | 2,152 to 2,205 MHz | 38.9 to 39.5 TFLOPS |
| wide (FMA kernel, 1,152 programs) | 0.96 to 0.97 | 0.01 | 78 to 79 W | 2,550 MHz | 18.4 to 18.5 TFLOPS |
| narrow (same kernel, 1 program) | 0.95 to 0.96 | 0.00 | 29 W | 2,550 to 2,565 MHz | 0.39 to 0.40 TFLOPS |
| copy (1 GiB) | 0.99 | 1.00 | 57 W | 2,550 to 2,565 MHz | 227 GB/s |
| stall (0.1 s work, 0.1 s wait) | 0.50 to 0.51 (nvidia-smi 0.64 to 0.65) | 0.15 to 0.16 | 63 to 70 W | 2,055 to 2,145 MHz | 21.4 to 21.6 TFLOPS |
| launch (tiny kernels from Python) | 0.30 to 0.34 | 0.00 | 16 W | 1,245 MHz | 88,000 to 95,000 kernels/s |

The `power_cap` clock event was active in every matmul and stall sample, and in 44 to 56% of the wide samples; the
enforced power limit read 101 W in run 1 and 97 W in run 2. Health was PASS apart from the POWER watch's MONITOR
warning; no Xids. Output in `out/h18-<timestamp>/`: `served.txt`, `skipped.txt`, `samples-*.jsonl`, `load-*.json`,
`summary.txt`, `facts.json`, `checks.txt`.
