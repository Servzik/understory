# G7 OpenTelemetry and tracing

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [G6](06-grafana-dashboards.md) for where traces are looked at; HTTP basics. Logs are G8;
LLM-specific telemetry, which builds on the same stack, is H16 to H18.

**Progress**

- [ ] I can explain how a trace crosses services: spans, context, the `traceparent` header
- [ ] I can describe the Collector pipeline (receivers, processors, exporters, connectors)
- [ ] I can compare head and tail sampling, and say what each loses
- [ ] I can explain agent versus gateway Collectors, and why tail sampling needs trace-aware routing
- [ ] I can name the semantic conventions and why they matter
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Metrics say that checkout is slow; a trace says which of its twenty downstream calls made it slow, for that
request. Interviewers ask "how does a trace cross services?", "where do you sample, and what do you lose?" and
"agent or gateway Collector?", and the honest answers depend on mechanics that are easy to get wrong: one
service that forgets to forward a header splits every trace, a 10% sample keeps 10% of the rare errors too,
and tail sampling silently produces broken traces when spans of one trace reach different Collectors. The
lab builds three traced services, an OpenTelemetry Collector pipeline and Jaeger, and measures each of those.

## Mental model

```text
 span       one operation: name, start, end, attributes, status, parent span ID;
            kind SERVER / CLIENT / INTERNAL, and PRODUCER / CONSUMER for messaging
 trace      all spans sharing one 16-byte trace ID, linked by parent span IDs
 context    trace ID + current span ID + flags, carried in-process and across the wire:
            traceparent: 00-<32 hex trace id>-<16 hex parent span id>-<flags: 01 sampled, 02 random trace id>
 SDK        creates spans, applies the head sampler, batches and exports over OTLP (gRPC 4317, HTTP 4318)
 Collector  receivers -> processors (memory_limiter, batch, tail_sampling, ...) -> exporters
            connectors join pipelines (span_metrics: traces in, metrics out)
 agent      a Collector next to the workload (sidecar or per node): enrich, batch, route
 gateway    a central Collector pool: tail sampling, central policy, export to backends
 sampling   head: decided at the root, before anything is known; cheap, consistent, blind to outcomes
            tail: decided after the trace is complete; sees errors and latency; needs all spans in one place
```

## How it actually works

### The lab

The lab script ([lab page](../labs/telemetry-stack.md), `run-g7.sh` in `labs/18-llm-telemetry`, the stack
that H16 to H18 reuse) builds one small Python service (`svc/svc.py`) instrumented by hand with the
OpenTelemetry SDK 1.45.2, so every step is visible, and runs three copies: frontend → checkout → payment.
Payment makes a simulated card-provider call as an internal span; for every 50th request that call fails once (span status
ERROR, exception recorded) and is retried inside payment, so the request succeeds and **only that one span
carries the error**; every 100th request + 7 is slow (600 ms). Spans go over OTLP/HTTP to OpenTelemetry
Collector Contrib 0.165.0 and on to Jaeger 2.23.0 (in-memory storage). Each scenario sends 1,000 requests,
tags every span with the scenario name, and counts what reached Jaeger through its v3 query API. Figures are
from runs 7 and 8 (5 of 5 checks passed in each); runs 1 to 6 were of earlier versions (the lab page lists what they taught).

### How a trace crosses services (measured)

| Hop | Header it received | Trace ID of its span |
|---|---|---|
| frontend | none (it starts the trace) | the new trace ID |
| checkout | `traceparent: 00-<that trace ID>-<frontend's client span ID>-03` | the same |
| payment | `traceparent: 00-<that trace ID>-<checkout's client span ID>-03` | the same |

The SDK on the caller's side injects the current context into the outgoing request's headers
(`propagate.inject`); the callee extracts it (`propagate.extract`) and starts its server span as a child of
the caller's client span. Jaeger assembled one trace of six spans (a server span per service, a client span
per outgoing call, and payment's internal span). The `traceparent` fields, from the W3C Trace Context
specification: version `00`, the 16-byte trace ID, the 8-byte ID of the parent span, and the flags. The SDK
sent `03`: sampled (`01`) plus the *random trace ID* flag (`02`) from Trace Context Level 2 (a W3C Candidate
Recommendation Draft, March 2024), which the Python SDK sets when its ID generator produces random IDs and
which tells downstream samplers the trace ID is random enough to sample on. A component that implements only
Level 1 must zero bits it does not know, so the flag can drop back to `01` behind older proxies or SDKs.
`tracestate` carries vendor data in the same propagator; `baggage` (application key-value pairs, its own W3C
specification) has its own propagator, and the default set is `tracecontext,baggage`. Baggage is not copied
onto spans automatically, and it travels to every downstream service, so never put secrets or personal data
in it.

Two things the lab hit (the first found while debugging the first run): the services' first version copied
the incoming headers into a plain Python dictionary, whose keys arrived as `Traceparent` because Python's
`urllib` capitalises header names when sending, and the propagator's lookup of `traceparent` in that
dictionary is case-sensitive, so every hop started a new trace. HTTP header names are case-insensitive, so a
carrier must look them up that way (Python's own header object does); this is the kind of bug instrumentation
libraries exist to prevent. And when checkout stopped injecting the header, one request
became **two unconnected traces**: frontend and checkout in one, payment alone in another. Every hop must
propagate: proxies, queues (context in message headers), thread pools and async callbacks (context passed
explicitly in-process) are where traces usually break, and proxies or service meshes such as Envoy and Istio
still need the application to copy the incoming context onto its outgoing calls. Where one operation has several
causes (a batch consumer handling messages from many traces), span links connect it to each producer instead
of a single parent.

### The Collector pipeline (measured configuration, documentation)

A Collector configuration declares components and wires them into pipelines per signal:

```yaml
receivers:
  otlp: {protocols: {grpc: {endpoint: 0.0.0.0:4317}, http: {endpoint: 0.0.0.0:4318}}}
processors:
  batch: {timeout: 1s}
  tail_sampling:
    decision_wait: 5s
    policies:
      - {name: errors, type: status_code, status_code: {status_codes: [ERROR]}}
      - {name: slow, type: latency, latency: {threshold_ms: 500}}
      - {name: rest, type: probabilistic, probabilistic: {sampling_percentage: 10}}
connectors:
  span_metrics: {metrics_flush_interval: 5s}
exporters:
  otlp_grpc/jaeger: {endpoint: g7-jaeger:4317, tls: {insecure: true}}
  prometheus: {endpoint: 0.0.0.0:8889}
service:
  pipelines:
    traces/all: {receivers: [otlp], exporters: [span_metrics]}                                  # every span
    traces/out: {receivers: [otlp], processors: [tail_sampling, batch], exporters: [otlp_grpc/jaeger]}
    metrics:    {receivers: [span_metrics], exporters: [prometheus]}
```

By 0.165.0 the component names are snake_case: the OTLP exporters are `otlp_grpc` and `otlp_http`, the
connector `span_metrics`, the exporter `load_balancing` (from the binary's `components` list); the old names
(`otlp`, `otlphttp`, `spanmetrics`, `loadbalancing`) are deprecated aliases that still work, per the
components' READMEs, until they are removed. One receiver
can feed several pipelines, which is how the lab computed metrics from every span and sampled the copy sent
to Jaeger. The `span_metrics` connector's metrics flush every 60 s by default (its README), longer than the
lab waited at first; it now flushes every 5 s. The lab's gateways have no `memory_limiter`; in production it
goes first in every pipeline so the Collector refuses data before it runs out of memory, and the exporters'
sending queues and retries absorb backend outages (documentation). The Collector also reports on itself: the
lab exposed its internal telemetry on port 8888 (`service.telemetry.metrics.readers`) and read the tail sampler's
decisions per policy from it.

### Head sampling versus tail sampling (measured)

| 1,000 requests: 20 with a failed card call, 10 slow | Traces in Jaeger | Error traces kept | Slow traces kept | Complete traces |
|---|---|---|---|---|
| Head: `parentbased_traceidratio` 0.1 in every SDK | 97 | **1 to 5 of 20** (computed: 2 expected) | 0 to 2 of 10 (1 expected) | all |
| Tail: one gateway Collector, keep errors, slow (> 500 ms) and 10% of the rest | 121 to 129 | **20 of 20** | 10 of 10 | all |

Head sampling decided at the frontend, before anything had happened, and every downstream SDK followed the
parent's flag (`parentbased_...`), so the kept traces were complete and the decision cost nothing; but it
kept the rare interesting traces at the same 10% as everything else. With 20 error traces, the number kept is a
binomial draw (computed): 2 expected, and anything from 0 to 4 is ordinary variance, so a quiet day can keep
none at all. Tail sampling waited `decision_wait` (5 s here) for each trace's spans, then applied the policies
to the whole trace: every error trace and every slow trace was kept, plus 10% of the rest, so it stored more
traces than head sampling (about 127 expected, computed: 20 + 10 + 10% of 970); the Collector's own telemetry
showed the decisions per policy (errors kept 20, slow kept 10, the 10% share kept 96 to 102 of 1,001 traces evaluated). The price is state:

- the gateway holds every span of every trace in memory for the wait; `num_traces` (50,000 by default) caps the
  number of traces, not their size, and when the buffer is full the oldest trace is dropped before its decision
  (counted in `otelcol_processor_tail_sampling_sampling_trace_dropped_too_early`); `maximum_trace_size_bytes`
  caps a single trace;
- spans that arrive after the decision (the README's "late-arriving spans") inherit it while the trace is still
  in the buffer; after that, by default, they are treated as a new trace and get a decision of their own, which
  makes fragments; a `decision_cache` (off by default, size 0) remembers kept trace IDs to avoid that;
- the SDKs must send 100% of spans to the Collector.

Metrics should not be sampled. The `span_metrics` connector, on a pipeline that saw every span, counted
1,001 frontend server calls (the 1,000 requests plus the warm-up) and exactly 20 failed card calls, while
Jaeger held only 121 to 129 traces: request rates, error rates and latency histograms come from all traffic,
and sampled traces supply the examples.

### Agent versus gateway, and why tail sampling needs trace-aware routing (measured)

An **agent** Collector runs next to the workload (a sidecar or a DaemonSet per node): it receives from local
SDKs, adds resource attributes (Kubernetes metadata), batches and forwards. A **gateway** is a central pool of
Collectors behind a load balancer, where central policy runs: tail sampling, redaction, routing to backends.
The tail-sampling processor's README states the constraint plainly: all spans of a trace must reach the same
Collector instance. The lab broke that rule on purpose and then fixed it:

| Two gateway Collectors, each tail sampling | Error traces complete in Jaeger | Error traces with payment spans only | Slow traces complete |
|---|---|---|---|
| frontend and checkout send to gateway 1, payment to gateway 2 | **1 to 2 of 20** | 18 to 19 | 10 of 10 |
| every service sends to an agent with `load_balancing` (`routing_key: traceID`) to both gateways | **20 of 20** | 0 | 10 of 10 |

Split by service, gateway 1 saw a trace with no error and sampled its frontend and checkout spans at 10%;
gateway 2 saw the failed card call and kept payment's spans, so most error traces arrived as payment alone, a
fragment with no caller. Two things did not break, and both are worth saying in an interview. Slow traces
survived because the latency policy measures from the earliest start to the latest end of the spans a gateway
holds, and each half included the 600 ms. And the probabilistic 10% share stayed consistent: the policy hashes
the trace ID (FNV-1a with a salt, by its README), both gateways used the same default salt, so they made the
same keep-or-drop decision for each trace and no non-error trace was split (0 frontend-and-checkout
fragments). Random sampling keyed on the trace ID is consistent across Collectors; decisions based on outcomes
need all the spans in one place.

With the "agent" (here a single Collector with the `load_balancing` exporter; in production one per node or a
small first tier) hashing the trace ID to choose a gateway, every span of a trace met at one gateway and all 20
error traces were complete. That is the standard two-tier design for tail sampling: agents with the
`load_balancing` exporter, resolving the gateway pool by DNS or the Kubernetes API, in front of stateful
tail-sampling gateways. Pinning services to gateways, as the lab did, is the mildest way to split traces; a
plain load balancer that spreads per connection or per batch splits even one service's spans. Several
load-balancing instances agree only if they resolve the same gateway list; the exporter's README says that when
the list changes, about R/N of the routes move (R routes, N backends), so traces in flight during a scale event
can split, and suggests `groupbytrace` before the exporter when the list changes often. By default the exporter
does not re-route data to a healthy gateway when delivery fails; its own queue and retry are off until
configured.

### Semantic conventions (documentation)

Attribute names are standardised so that backends, dashboards and span metrics work across languages:
`service.name` (resource, required in practice), `http.request.method`, `http.response.status_code`,
`url.path`, `server.address`, `db.system.name`, `messaging.system`, and so on. The HTTP and database span
conventions are stable; messaging and several others are still in development. The lab set the HTTP ones by hand; instrumentation libraries set them for you, and
the semantic-conventions package pins the version. Following them is what makes a span-metrics dashboard or a
backend's service map work without per-team mapping.

## Hands-on

```bash
bash labs/18-llm-telemetry/run-g7.sh          # about 3 to 4 minutes; needs Docker and Python
KEEP=1 bash labs/18-llm-telemetry/run-g7.sh   # keep Jaeger's UI on http://127.0.0.1:16686
```

What the lab used:

```text
svc/svc.py: TracerProvider(resource=service.name), BatchSpanProcessor(OTLPSpanExporter()), propagate.inject / extract
OTEL_EXPORTER_OTLP_ENDPOINT, OTEL_TRACES_SAMPLER=always_on | parentbased_traceidratio, OTEL_TRACES_SAMPLER_ARG=0.1
Collector configs in the work folder's col/: gw-pass.yaml, gw-tail.yaml (with span_metrics), gw-tail-only.yaml, agent.yaml
Jaeger: GET /api/v3/traces?query.serviceName=...&query.attributes={"lab.run":"..."}&query.searchDepth=5000
       (2.23.0 still accepts the older snake_case names as deprecated aliases; the old /api/traces search is gone)
Collector self-telemetry: service.telemetry.metrics.readers -> prometheus on :8888
```

Break-it exercises (predict first):

1. Set `decision_wait` to 100ms. What happens to spans that arrive later? Read
   `otelcol_processor_tail_sampling_sampling_late_span_age` on port 8888.
2. Make payment fail the HTTP request instead of retrying internally, and mark checkout's client span ERROR on a
   5xx. Does the split-gateway test still lose error traces? Why?
3. Use `traceidratio` (not parent-based) at 10% in every service, then at 10% in frontend and 50% in payment.
   How many complete traces remain in each case? (Python's ratio sampler is deterministic on the trace ID.)
4. Add a third gateway to the agent's resolver while traffic runs. Which traces break, and how many?
5. Set `num_traces: 50` on the gateway and send traffic from five parallel senders. What do the
   `sampling_trace_dropped_too_early` counter and Jaeger show?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Traces end at one service; downstream appears as separate traces | A hop does not propagate (proxy, queue, thread pool, custom client) | `traceparent` missing on the downstream request | Instrumentation library or explicit inject/extract |
| Traces broken only in some languages | Mixed propagators (B3 versus W3C) | Header names on the wire | Configure the same propagators everywhere (`OTEL_PROPAGATORS`) |
| Error traces missing although errors happen | Head sampling at a low rate | Error rate in span metrics versus traces in the backend | Tail sampling for errors, or a higher head rate |
| Fragments: downstream spans without their callers | Tail sampling on a gateway pool without trace-aware routing | Root span missing in kept traces | `load_balancing` exporter with `routing_key: traceID` |
| Collector OOM-killed | Tail sampling state, no `memory_limiter`, too large `num_traces` | Collector memory, refused-span metrics | `memory_limiter`, sizing, more gateways |
| Span metrics missing or late | Connector flush interval (60 s default) or a pipeline that does not see all spans | `/metrics` of the Collector | Put the connector on an unsampled pipeline; set the flush interval |
| Deprecation warnings after an upgrade; config rejected later | Components renamed (by 0.165.0: `otlp_grpc`, `span_metrics`, `load_balancing`), old names kept as deprecated aliases until removed | Collector start-up log | Move to the new names; check `otelcol-contrib components` |
| Fragments although routing is by trace ID | Late spans after the decision left the buffer; traces longer than `decision_wait`; buffer eviction | `sampling_late_span_age`, `sampling_trace_dropped_too_early` | Longer `decision_wait`, larger `num_traces`, a `decision_cache` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Head sampling | Cheap, complete traces, no state | Blind to outcomes: rare errors kept at the same rate |
| Tail sampling | Keeps what matters (errors, slow, specific tenants) | Memory and a decision delay; 100% of spans must reach the Collector; needs trace-aware routing |
| Both (head at a high rate, tail at the gateway) | Bounded volume, interesting traces kept | Errors in the share dropped at the head never reach the tail sampler |
| Agent only | Simple, local enrichment | No cross-service decisions |
| Agent + gateway | Central policy, tail sampling, backend isolation | More moving parts, hash-ring care |
| Manual instrumentation | Full control, business spans | Effort; easy to miss propagation |
| Auto-instrumentation | Coverage and conventions for free | Less control; overhead |

## Production concerns

- **Propagate everywhere,** including through queues and async work; test it with a trace that crosses every
  hop.
- **Sample deliberately:** decide what must always be kept (errors, slow, key tenants), size tail-sampling
  memory, and never compute metrics from sampled traces.
- **Two tiers for tail sampling:** agents with trace-ID load balancing in front of gateways; plan for scale
  events.
- **Protect the Collector:** `memory_limiter` first, batching, sending queues (also on the `load_balancing`
  exporter, where they are off by default), and alerts on the Collector's own refused and dropped span counts.
- **Mind cost and privacy:** sending 100% of spans across zones or clusters to tail-sampling gateways costs
  egress; redact personal data in the Collector, and keep it out of baggage.
- **Follow semantic conventions** and pin their version, so dashboards and span metrics work across teams.

## Common misconceptions

- **"Tracing is automatic once the SDK is installed."** One service without propagation turned one request into
  two unconnected traces.
- **"A 10% sample keeps 10% of what matters."** On average it does, but that is two of twenty error traces, and
  zero is common; it kept 1 to 5 of 20 here, tail sampling kept 20.
- **"Tail sampling just works behind a load balancer."** Split across two gateways, only 1 to 2 of 20 error
  traces arrived complete.
- **"Traces can replace metrics."** The metrics came from every span; Jaeger had a sample.
- **"Sampled means the flag is 01."** The SDK sent `03`: sampled plus the random-trace-ID flag of Trace
  Context Level 2 (a Candidate Recommendation Draft).

## Interview section

### Say it out loud (about 60 seconds)

> A trace is the set of spans that share a trace ID; each service's SDK creates spans and, on every outgoing
> call, injects the context into a `traceparent` header, version, trace ID, parent span ID and flags, which
> the next service extracts to continue the trace. In a lab, one service that did not inject the header split
> every request into two traces. Spans go over OTLP to Collectors: receivers, processors such as memory limiter,
> batch and tail sampling, and exporters, with connectors like span metrics in between. Head sampling decides
> at the root and is cheap but blind: at 10% it keeps on average two of twenty error traces, and often none. Tail
> sampling in a gateway kept all twenty errors and all slow traces plus 10% of the rest, but it needs every span of a trace in
> one Collector: split across two gateways, most error traces arrived as fragments, and a load-balancing agent
> tier routing by trace ID fixed it. Metrics come from all spans before sampling, and semantic conventions keep
> attribute names consistent across teams.

### Fundamental

**Q1. How does a trace cross from one service to another?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Context propagation.

**Strong answer.** In the caller, the current span context (trace ID, span ID, flags) is injected into the
outgoing request by a propagator; with W3C Trace Context that is a `traceparent` header such as
`00-<32 hex trace id>-<16 hex span id>-03`, plus optional `tracestate` and `baggage`. The callee extracts it
and starts its server span with the caller's client span as parent, so both share the trace ID. In a lab with
three services all spans shared one trace ID and Jaeger assembled one trace; when one service stopped
injecting, the request became two traces. Propagation must also cross message queues (headers on the
message), thread pools and async callbacks, which is where it usually breaks; a service mesh does not do it for
you, because only the application knows which outgoing call belongs to which incoming request.

**Follow-ups.** *What does the 03 mean?* Sampled (01) plus the random-trace-ID flag (02) from Trace Context
Level 2. *B3?* Zipkin's older headers; mixing propagators breaks traces, so configure the same ones everywhere
(`OTEL_PROPAGATORS`). *Baggage?* Application key-value pairs propagated alongside, not added to spans
automatically, and visible to every downstream service.

</details>

**Q2. What is the OpenTelemetry Collector for, if SDKs can export directly?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Pipeline architecture.

**Strong answer.** It decouples applications from backends: SDKs send OTLP to a local endpoint and the
Collector receives, processes and exports. Processors batch, limit memory, add metadata (Kubernetes
attributes), redact, filter and sample; exporters retry and queue when a backend is down; connectors turn one
signal into another, such as span metrics. Changing a backend or a sampling policy becomes a Collector change,
not a redeploy of every service. In a lab one receiver fed two pipelines: one computed metrics from every
span, the other tail-sampled what went to Jaeger.

**Follow-ups.** *What goes first in a pipeline?* `memory_limiter`. *What changed in recent releases?*
Component names became snake_case (`otlp_grpc`, `span_metrics`, `load_balancing` by 0.165.0), with the old
names kept as deprecated aliases. *How do you watch the Collector?* Its own telemetry: accepted, refused and
exported spans, queue sizes, and the tail sampler's decisions.

</details>

### Senior

**Q3. Head or tail sampling? What does each lose?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Sampling trade-offs with numbers.

**Strong answer.** Head sampling decides at the root, before the outcome is known; with parent-based samplers
downstream services follow, so kept traces are complete and the cost is negligible. It loses the rare
interesting traces at the same rate as the boring ones: at 10%, two of twenty error traces on average and often
none; a lab kept 1 to 5. Tail sampling decides after the trace is complete, so policies can keep every error,
every slow trace and a percentage of the rest: the same lab kept all 20 error traces and all 10 slow ones, adding
them on top of the 10% share. It costs memory for the decision window, a delay before traces appear, 100% of spans
sent to the Collector, and it needs all spans of a trace at one Collector. Combining them is common (a head rate to
bound volume, tail policies to keep what matters), but errors in the share dropped at the head never reach the
tail sampler. Metrics come from all spans.

**Follow-ups.** *Late spans?* They inherit the decision while the trace is in the buffer; after that, by default,
they get a new decision of their own, which makes fragments, unless a decision cache is configured. *Adjusted
counts?* OpenTelemetry's probability sampling records the threshold in `tracestate` (`ot=th:...`) so backends can
estimate totals; in this stack the tail sampler handles it only behind an alpha feature gate, and the Python
SDK's ratio sampler does not write it, so check both ends before relying on it.

</details>

**Q4. Agent or gateway Collector?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Deployment patterns and the statefulness of tail sampling.

**Strong answer.** Both, for different jobs. Agents run next to workloads (sidecar or DaemonSet): local OTLP
endpoint, resource metadata, batching, and the first hop of routing. Gateways are a central pool for policy:
tail sampling, redaction, fan-out to backends, credentials. The catch is tail sampling: every span of a trace
must reach the same gateway. In a lab with two gateways, sending frontend and checkout to one and payment to
the other left only 1 to 2 of 20 error traces complete, the rest as payment fragments; putting an agent with
the `load_balancing` exporter in front, routing by trace ID, made all 20 complete. In Kubernetes the agent
resolves the gateway pool through a headless service or the Kubernetes API.

**Follow-ups.** *Scaling the gateway pool?* About R/N of the routes move when the list changes (README), so
traces in flight can split; scale gradually. *Span metrics behind a trace-ID load balancer?* Each gateway sees
every service, so the same series come from several Collectors; add a per-Collector instance label, or route
the metrics pipeline by service. *Why did the 10% share not split?* The probabilistic policy hashes the trace
ID, so Collectors with the same salt agree; outcome-based policies cannot.

</details>

### Staff

**Q5. Design tracing for 300 services across three clusters with a fixed budget for trace storage.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** End-to-end design: propagation, sampling, cost, governance.

**Strong answer.** Standard instrumentation first: OpenTelemetry SDKs or auto-instrumentation with W3C
propagation everywhere, semantic conventions pinned, `service.name` and deployment attributes mandatory, and a
propagation test through queues and async paths. Per cluster, agents (DaemonSet) add Kubernetes metadata and
route by trace ID to a gateway pool that tail samples: keep all errors, all traces over the latency SLO, all
traces for key tenants or new releases, and a probabilistic share of the rest sized to the storage budget;
memory limiter and queues on every Collector. Metrics, including span metrics, come from all spans before
sampling, so SLOs (G1) never depend on the sample. Cross-cluster traces need the same trace-ID routing at
whichever tier sees both halves, or a head decision for those paths. Watch the pipeline itself: refused,
dropped and exported spans per Collector. Review the budget monthly against what incidents needed.

Rate- or byte-limiting policies cap stored volume, and a drop policy removes health checks before anything
else. Exemplars on the SLO metrics link the worst requests to their traces, and span links connect asynchronous
work to its producers.

**Follow-ups.** *Which backend?* Jaeger or Tempo self-hosted, or a vendor; object storage keeps cost down.
*How do you prove sampling works?* Compare error counts in span metrics with error traces stored, and read the
tail sampler's decisions per policy from the Collector's telemetry. *Egress?* Sending every span across zones to
gateways costs money; keep the agent tier and gateways in the same zone or cluster.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| `traceparent` | `00-<32 hex trace id>-<16 hex parent span id>-<flags>`; flags 01 sampled, 02 random trace ID (measured: 03) |
| Broken propagation (measured) | one non-propagating hop: one request, two traces |
| Collector | receivers → processors (memory_limiter first, batch, tail_sampling) → exporters; connectors (span_metrics) |
| Head 10% (measured) | about 10% of traces, all complete; 1 to 5 of 20 error traces (2 expected, 0 to 4 normal) |
| Tail (measured) | 20 of 20 errors, 10 of 10 slow, about 10% of the rest |
| Split gateways (measured) | 1 to 2 of 20 error traces complete; with `load_balancing` by trace ID: 20 of 20 |
| Span metrics (measured) | counted every span before sampling: 20 failed card calls exactly |
| Names by 0.165.0 | `otlp_grpc`, `otlp_http`, `span_metrics`, `load_balancing`, `tail_sampling`; old names deprecated aliases |
| Defaults (documentation) | `decision_wait` 30 s, `num_traces` 50,000 (traces, not bytes), `decision_cache` off, span_metrics flush 60 s |

## Self-check

<details markdown="1"><summary>1. Why did one request become two traces when checkout stopped injecting the header?</summary>

Payment received no `traceparent`, so its SDK had no parent context and started a new trace with a new trace
ID; nothing linked it to the frontend and checkout spans.

</details>

<details markdown="1"><summary>2. Why were all head-sampled traces complete?</summary>

The frontend made the decision and set the sampled flag in `traceparent`; checkout and payment used a
parent-based sampler, which follows the parent's flag, so all spans of a kept trace were kept.

</details>

<details markdown="1"><summary>3. Why did tail sampling keep all 20 error traces when head sampling kept only a few?</summary>

Tail sampling saw each whole trace after it finished and its `status_code: ERROR` policy matched the failed
card call; head sampling chose before the call happened, at 10% for every trace.

</details>

<details markdown="1"><summary>4. Why did the split gateways produce payment-only fragments, and what fixed it?</summary>

Gateway 1 received frontend and checkout spans, saw no error and kept about 10% of them; gateway 2 received
payment's spans with the error and kept them. Routing every span by trace ID through a `load_balancing`
exporter sent each trace's spans to one gateway, which saw the error and kept the whole trace.

</details>

<details markdown="1"><summary>5. Why compute metrics from spans before sampling?</summary>

Because a sample cannot give exact rates: span metrics on the unsampled pipeline counted every request and
exactly 20 failed card calls, while Jaeger held only a sample of traces.

</details>

## Sources

- W3C Trace Context (Level 1 Recommendation; Level 2 Candidate Recommendation Draft of March 2024: the
  random-trace-id flag); W3C Baggage.
  <https://www.w3.org/TR/trace-context/>, <https://www.w3.org/TR/trace-context-2/>
- OpenTelemetry documentation: sampling concepts; Collector deployment (agent and gateway patterns, the
  load-balancing exporter); semantic conventions for HTTP spans; SDK environment variables.
  <https://opentelemetry.io/docs/concepts/sampling/>, <https://opentelemetry.io/docs/collector/deployment/agent/>,
  <https://opentelemetry.io/docs/collector/deployment/gateway/>,
  <https://opentelemetry.io/docs/specs/semconv/http/http-spans/>
- OpenTelemetry Collector Contrib v0.165.0 READMEs: tail sampling processor, load-balancing exporter, span
  metrics connector. <https://github.com/open-telemetry/opentelemetry-collector-contrib/tree/v0.165.0>
- Jaeger v2 documentation and source v2.23.0 (OTLP ingestion, API v3 query parameters).
  <https://www.jaegertracing.io/docs/>
- OpenTelemetry Python v1.45.2 (sampler and ID generator). <https://github.com/open-telemetry/opentelemetry-python/tree/v1.45.2>
