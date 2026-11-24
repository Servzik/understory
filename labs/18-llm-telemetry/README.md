# Lab: telemetry stack (OpenTelemetry, Collector, Jaeger)

**Status: tested.** `run-g7.sh` (5 checks) passed 5/5 on run 5 (draft) on 2026-11-24 (OpenTelemetry Collector
Contrib 0.165.0, Jaeger 2.23.0, OpenTelemetry Python SDK 1.45.2 on `python:3.14.10-slim`). Runs 1 to 4 were of
earlier versions; see below.
**Time:** about 3 to 4 minutes to run, 40 minutes to read the output and try the break-it exercises.
**Teaches:** G7. This folder is also the shared stack for the LLM telemetry chapters (H16 to H18), which will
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

| Section | What it does | Measured (run 5 (draft)) |
|---|---|---|
| 1. Propagation | one request; each hop reports the `traceparent` it received | one trace ID across three services, flags `03`; one trace of 6 spans in Jaeger |
| 2. Broken propagation | checkout stops injecting the header | one request became two traces |
| 3. Head sampling | `parentbased_traceidratio` 0.1 in every SDK; 1,000 requests | 94 traces kept, all complete; 2 of 20 error traces, 1 of 10 slow ones |
| 4. Tail sampling | one gateway Collector: errors, latency > 500 ms, 10% of the rest; `span_metrics` on an unsampled pipeline | 20 of 20 error traces and 10 of 10 slow, 139 traces in all; span metrics counted 20 failed card calls and every request |
| 5. Split gateways | frontend and checkout to gateway 1, payment to gateway 2; then an agent with `load_balancing` by trace ID | split: 2 of 20 error traces complete, 18 payment-only fragments; routed by trace ID: 20 of 20 complete |

What the earlier runs taught:

- **Run 1** failed every check. Python's `http.server` keeps header names as sent (`Traceparent`) and the
  propagator looked for `traceparent`, so every hop started a new trace; and Jaeger 2.23.0 no longer serves the
  old `/api/traces` endpoint, only `/api/v3`.
- **Run 2** fixed the header case; the v3 query asked for 20,000 traces, above Jaeger's limit of 10,000, and
  got HTTP 400; a send also hit a connection timeout after a container was recreated (sends now retry failed
  connections).
- **Run 3** passed 3 of 5. The split-gateway test did not split, because checkout's client span was also marked
  ERROR when payment answered 503, so both gateways saw an error; payment now retries its card call internally,
  so the error is in one span only. Span metrics were empty because the connector flushes every 60 s by default
  (now 5 s).
- **Run 4** passed 4 of 5; the span-metric error count still looked at payment's server span instead of the
  card call.

## Break it

See the break-it exercises in G7: a very short `decision_wait`, an ERROR on checkout's client span, a
non-parent-based sampler, a gateway added while traffic runs, `num_traces: 100` under load.

## What you should now be able to explain

- How `traceparent` carries a trace across services, and what one non-propagating hop does.
- What head sampling and tail sampling each keep and lose, with numbers.
- Why tail sampling needs all spans of a trace at one Collector, and how the load-balancing exporter achieves
  it.
- Why metrics are computed from spans before sampling.
