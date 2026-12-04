# Observability

Questions on dashboards, tracing, logging and kernel-level observability. Each entry has a spoken answer, a
follow-up chain and the weak answer to avoid. Entries are added with chapters G6 to G9.

---

### OBS-01 Walk me through the dashboard you would build first for a new service.

`SRE, DevOps · fundamental · dashboards`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Question-driven dashboards: RED, USE, golden signals.

**Strong spoken answer.** I start from the question "is it serving users well?". Top row: the SLO and the
error budget left. Then RED for the service as a whole: request rate, error ratio with 4xx and 5xx apart,
and latency percentiles for successful requests from a histogram, aggregated `by (le)` before the quantile,
or a heatmap of the buckets. Then the same split by endpoint and by downstream
dependency through variables, a saturation panel for whatever runs out first (connection pool, CPU throttling,
queue depth), deploy annotations, and links to logs, traces, the runbook and the dependencies' dashboards.
The audience is the on-call engineer first. USE panels, utilisation,
saturation and errors per resource, go one level down, because they explain causes once RED shows a symptom.
Every `rate()` uses `$__rate_interval`, every panel has a unit and a description, and the dashboard is
generated from a shared template so every service looks the same.

**Follow-up chain.**

1. *What do you leave off?* Raw CPU and memory graphs without a question, averages of latency, and anything
   no one would act on.
2. *Where do alerts point?* At this dashboard, with the time range and variables pre-set in the link.

**Weak answer and red flags.** "CPU, memory and disk." Dozens of panels with no ordering.

**Chapter:** [G6](../07-observability-sre/06-grafana-dashboards.md#what-goes-on-a-services-first-dashboard-documentation-and-practice).

</details>

### OBS-02 How do you stop dashboard sprawl in a large organisation?

`SRE, Platform · senior · dashboards`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Ownership, as-code workflows and cleanup.

**Strong spoken answer.** Sprawl comes from copies and one-offs without owners. I make dashboards code: a
shared generator produces the standard dashboards per service, the JSON lives in Git, changes are reviewed,
a linter checks it in CI, and Grafana provisions them read-only into a folder per team with folder
permissions. In a lab, saving a provisioned dashboard was refused with HTTP 400 "Cannot save provisioned
dashboard", so production is not where people experiment; they get a sandbox, or Git Sync writes their UI
saves back to Git as pull requests. Variables replace per-environment copies, and links with URL parameters
replace "customised" copies; copies made by export or the API keep the original's tags and pollute tag
search. Then a regular review deletes dashboards nobody owns or opens, using the search API for the list,
since Grafana's dashboard count metric is recomputed only every 30 minutes by default.

**Follow-up chain.**

1. *How do teams contribute?* Pull requests to the dashboard repository, or an export-to-PR path from the
   sandbox.
2. *Tools?* grafonnet, grafanalib or Grafana's Foundation SDK; the Terraform provider or an operator to apply.

**Weak answer and red flags.** "We ask people to clean up." "Lock everyone out of Grafana."

**Chapter:** [G6](../07-observability-sre/06-grafana-dashboards.md#sprawl-what-it-looks-like-and-how-to-stop-it-measured-documentation-and-practice).

</details>

### OBS-03 A Grafana panel shows data with a 24-hour range but is empty when set to the last 5 minutes. Why?

`SRE, DevOps · senior · PromQL in Grafana`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Interval variables and rate ranges.

**Strong spoken answer.** Most likely the query uses `rate(x[$__interval])` or a fixed short range. On a short
time range the panel's step shrinks to the data source's scrape interval: in a lab with a 5 s scrape
interval, a five-minute panel resolved `$__interval` to `[5s]`, which holds one sample because ranges are
left-open, and `rate()` returned nothing. `$__rate_interval`, max(interval + scrape interval, 4 × scrape
interval), resolved to 20 s and returned data. So I check the query inspector for the resolved range, switch
to `$__rate_interval`, and make sure the data source's scrape interval matches reality: left at the 15 s
default while Prometheus scrapes every 60 s, even `$__rate_interval` is too short.

**Follow-up chain.**

1. *And the opposite, spiky or missing peaks at long ranges?* The step is larger than the spike; use
   `max_over_time` over a subquery (G4).
2. *Scripts calling the API?* Pass rounded intervals: an unrounded `intervalMs` produced `[1m31.4s]` (Go's
   duration format), which Prometheus rejected; a raw 300 ms gave `[200ms]`.

**Weak answer and red flags.** "Prometheus lost the data." "Increase the retention."

**Chapter:** [G6](../07-observability-sre/06-grafana-dashboards.md#why-rate-panels-go-blank-__interval-and-__rate_interval-measured).

</details>

### OBS-04 During every incident our Prometheus gets slow. How could dashboards cause that, and what do you change?

`SRE, Platform · senior · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Query load from humans.

**Strong spoken answer.** Each panel in view is one request per viewer per refresh and one Prometheus query
per target, plus label requests for variables. In a lab a five-panel RED dashboard sent seven range queries
per load and the same seven again on an identical reload: the open-source backend forwarded every request
(server-side caching is an Enterprise and Cloud feature). Ten viewers at a 30-second refresh is 8,400 queries
an hour from one dashboard; during an incident fifty people open it at a 5-second refresh. I would
confirm it in the Prometheus query log or the query-range request rate, then reduce it: recording rules
behind heavy panels, fewer and aggregated queries, a higher `min_refresh_interval`, Prometheus query limits
(`--query.max-concurrency`, `--query.max-samples`, `--query.timeout`), and at scale a caching query frontend
such as the one in Thanos or Mimir. `grafana_plugin_request_total` attributes the load to Grafana.

**Follow-up chain.**

1. *Which panels hurt most?* Unaggregated selectors on high-cardinality metrics and regexes over every value of
   a variable.
2. *Should alerting share that Prometheus?* Rules run in Prometheus anyway; protecting rule evaluation from
   dashboard load is a reason for query limits or a separate query path.

**Weak answer and red flags.** "Buy a bigger server." "Tell people not to open dashboards."

**Chapter:** [G6](../07-observability-sre/06-grafana-dashboards.md#what-one-dashboard-costs-prometheus-measured).

</details>

### OBS-05 A trace in Jaeger stops at the API gateway; the downstream services show up as separate traces. How do you find the cause?

`SRE, DevOps · senior · tracing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Context propagation in practice.

**Strong spoken answer.** A new trace starts wherever a service receives a request without usable context,
so I look at the hop where it breaks. I capture the request between the gateway and the first downstream
service and check for a `traceparent` header (or B3 headers if anything uses Zipkin propagation). If it is
missing, the gateway or its plugin does not propagate, or strips unknown headers; if it is present but
ignored, the downstream service uses different propagators or reads headers wrongly. In a lab, a service
copied the headers into a plain dictionary whose keys arrived capitalised (`Traceparent`), and the
case-sensitive lookup found nothing; HTTP header names are case-insensitive, so the carrier must be too. And
one service that did not inject the header turned one request into two traces. I would also
check queues and async hand-offs, which need context in message headers or passed in-process.

**Follow-up chain.**

1. *How do you prevent it?* The same propagators everywhere (`OTEL_PROPAGATORS`), instrumentation libraries, and
   an end-to-end trace test in CI.
2. *What if the gateway is a vendor product?* Configure it to pass W3C headers, or start the trace there.

**Weak answer and red flags.** "Jaeger is losing spans." "Increase the sampling rate."

**Chapter:** [G7](../07-observability-sre/07-opentelemetry-tracing.md#how-a-trace-crosses-services-measured).

</details>

### OBS-06 Your traces never contain the errors you need. What would you change?

`SRE, Platform · senior · sampling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Head versus tail sampling.

**Strong spoken answer.** If sampling is decided at the root (head sampling), every trace has the same chance,
so rare errors are kept at the same low rate: at 10%, two of twenty error traces on average, and often none.
I would move the decision to the Collector with tail sampling: keep every trace with an error status, every
trace over the latency objective, and a percentage of the rest. In a lab that kept all twenty errors and all
ten slow traces, on top of the 10% share. That needs the SDKs to send all spans, memory in the gateway for the
decision window, and every span of a trace at the same gateway, so a load-balancing tier routes by trace ID.
Metrics stay unsampled: span metrics counted every failed call exactly.

**Follow-up chain.**

1. *Cost?* Spans held for the decision window; `num_traces` caps the number of traces (not bytes), so add
   `memory_limiter` and, if needed, `maximum_trace_size_bytes`.
2. *Can head and tail combine?* A head rate to cap volume, tail policies to keep what matters; but errors in the
   share dropped at the head never reach the tail sampler.

**Weak answer and red flags.** "Sample 100% forever." "Errors are in the logs anyway."

**Chapter:** [G7](../07-observability-sre/07-opentelemetry-tracing.md#head-sampling-versus-tail-sampling-measured).

</details>

### OBS-07 You run tail sampling on three gateway Collectors behind a load balancer and see traces with missing root spans. Why?

`SRE, Platform · staff · Collector architecture`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Statefulness of tail sampling.

**Strong spoken answer.** Tail sampling decides per trace, so it needs every span of a trace at one Collector. A
plain load balancer spreads spans by connection or request, so each gateway sees part of each trace and
decides on its part: the gateway that sees the error keeps its spans, the others sample theirs at the base rate.
In a lab with two gateways and services pinned to different ones, only one or two of twenty error traces
arrived complete; most were downstream fragments without their callers. The 10% probabilistic share did not
split, because that policy hashes the trace ID and both gateways agreed. A second cause of missing roots is
late spans: once a trace's decision has left the buffer, its late spans get a decision of their own unless a
decision cache is configured. The fix is a first tier with the
`load_balancing` exporter and `routing_key: traceID`, resolving the gateways by DNS or the Kubernetes API, so
each trace goes to one gateway; in the lab all twenty error traces were then complete.

**Follow-up chain.**

1. *What happens when you scale the gateways?* The hash ring changes and traces in flight can split; scale
   gradually.
2. *Span metrics in the gateways?* With trace-ID routing every gateway sees every service, so add a
   per-Collector instance label or route the metrics pipeline by service.

**Weak answer and red flags.** "Jaeger dropped them." Raising `decision_wait` as the only fix for a gateway
pool without trace-ID routing (it helps only with late spans).

**Chapter:** [G7](../07-observability-sre/07-opentelemetry-tracing.md#agent-versus-gateway-and-why-tail-sampling-needs-trace-aware-routing-measured).

</details>

### OBS-08 We are choosing between Loki and Elasticsearch for logs. How do you decide?

`SRE, Platform · senior · logging`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Index-labels versus index-fields, with costs.

**Strong spoken answer.** It depends on how the logs are queried. Elasticsearch indexes fields, so arbitrary
searches and aggregations are fast, and the cost is paid at ingest in CPU, heap and disk, plus mapping
management. Loki indexes only label sets and stores compressed chunks, usually on object storage, so storage and
ingest are cheap and queries pay by scanning the selected streams. In a lab with the same 200,000 JSON lines,
Loki's chunks were about a fifth of the raw size, a plain Elasticsearch index with dynamic mapping about the raw
size, and Elasticsearch 9's default logs data stream, with logsdb and best_compression, about half; both
answered exactly, but Loki read every line to find one order ID where Elasticsearch looked it up in
milliseconds. Operational logs queried by service and time favour Loki; security analytics, audit search and
heavy ad-hoc aggregation favour Elasticsearch or OpenSearch. Many companies run both for different classes.

**Follow-up chain.**

1. *What makes Loki expensive?* Broad selectors with text filters over long ranges, and high-cardinality labels.
2. *What makes Elasticsearch expensive?* Plain indices with dynamic mapping, `text` plus `keyword` on every string,
   too many small shards; data streams with the logs template and explicit mappings help.

**Weak answer and red flags.** "Loki is always cheaper." "Elasticsearch does not scale."

**Chapter:** [G8](../07-observability-sre/08-logging-loki-elk.md#the-same-questions-to-loki-and-the-plain-index-measured).

</details>

### OBS-09 Logs went missing during last night's node failure. How do you make the pipeline lossless enough?

`SRE, Platform · senior · logging`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Durability of log shipping.

**Strong spoken answer.** I look at where logs are lost: not yet read from the file (or rotated away by the
kubelet before the agent read them), inside the agent between reading and queueing, buffered in the agent's queue,
and refused by the backend or dropped when retries give up. In a lab with an OpenTelemetry Collector, retries alone
carried an in-memory queue through a Loki outage of about 40 seconds; killing the Collector mid-outage lost one
large contiguous range of lines; with `file_storage` for the queue and the file offsets only a handful were lost,
the lines still in the receiver's in-memory batch; and with the alpha synchronous log emitter none. Retries give up
after `max_elapsed_time`, 300 seconds by default, persistent queue or not, so I set it for the outage I accept and
size the disk for it. If the node and its disk die, only a replicated buffer off the node (Kafka or a gateway tier)
covers the last seconds. Then I alert on the agent's dropped and refused counters.

**Follow-up chain.**

1. *At-least-once means duplicates?* Yes, after a restart a batch can be sent twice; lines re-read get new observed
   timestamps, so the backend will not drop them as duplicates.
2. *Backend returning 429?* Do not retry limit errors forever; fix the cause (labels, rate limits).

**Weak answer and red flags.** "Logs are best effort." "Turn on retries."

**Chapter:** [G8](../07-observability-sre/08-logging-loki-elk.md#a-pipeline-that-survives-an-outage-and-a-crash-measured).

</details>

### OBS-10 A team added `request_id` as a Loki label and now no new log streams are accepted. Explain and fix.

`SRE, Platform · staff · logging`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cardinality and blast radius in multi-team logging.

**Strong spoken answer.** Each distinct label set is a stream, so a request ID makes a stream per request. Loki
limits active streams per tenant (5,000 by default, enforced per ingester) and refuses new streams with HTTP 429
once it is reached; in a lab a `user_id` label hit that limit, and then a new stream from an unrelated team was
refused too, because they shared the tenant, while existing streams kept ingesting. Lines of rejected requests
that belonged to existing streams were still stored, so the damage is partial and confusing. The immediate fix is
to drop the label at the agent (move the value into the line or structured metadata); the extra streams leave
memory after the chunk idle period (30 minutes by default). The lasting fixes are a tenant per team or
environment with its own limits, a label allow-list enforced in the pipeline, and a review of label changes. The
Elasticsearch equivalent is a field explosion: a plain index refuses documents past 1,000 fields, a logs data
stream ignores the extra fields.

**Follow-up chain.**

1. *How do you see it?* `loki_ingester_memory_streams`, `loki_discarded_samples_total{reason="stream_limit"}`.
2. *Why not just raise the limit?* Streams cost ingester memory and create tiny chunks; the limit is protecting the
   cluster.

**Weak answer and red flags.** "Restart Loki." "Raise the limit to a million."

**Chapter:** [G8](../07-observability-sre/08-logging-loki-elk.md#cardinality-what-each-refuses-measured).

</details>

### OBS-11 An eBPF agent promises "observability without code". What do you check before rolling it out?

`Platform, Security · senior · eBPF observability`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Benefits and risks of node-wide instrumentation.

**Strong spoken answer.** Accuracy, coverage, cost and security. In a handbook lab, OpenTelemetry's eBPF agent counted
every request exactly, including HTTPS, because it probes the TLS library where the data is plaintext; its latency
overhead was within noise and it used about 400 MiB per node. But it runs privileged in the host PID namespace and
attached to every process on the node listening on the configured ports, other labs' included. So I check supported
runtimes and kernels, scope discovery, budget cardinality, and review it like a kernel module: it sees TLS plaintext
for every workload it probes.

**Follow-up chain.**

1. *What will it never give you?* Business context: user, tenant, outcome; that needs SDK attributes.

**Weak answer and red flags.** "It's read-only, so it's safe."

**Chapter:** [G9](../07-observability-sre/09-ebpf-observability.md), [F10](../06-devsecops-supply-chain/10-runtime-security.md).

</details>

### OBS-12 Your per-endpoint SLO dashboard built on eBPF metrics merges endpoints. Why?

`SRE · senior · route cardinality`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Route heuristics.

**Strong spoken answer.** The agent does not know the application's route table; it infers routes from paths and
collapses segments that look like IDs. In the lab, 300 `/items/<id>` paths became `/items/*`, which is good for
cardinality, but `/` and `/ok` both became `/*`. For endpoint SLOs I would configure route patterns in the agent or
use framework instrumentation that reports the declared route.

**Follow-up chain.**

1. *Why not keep the raw path?* Unbounded cardinality: every ID becomes a series (G3).

**Weak answer and red flags.** Blaming the dashboard.

**Chapter:** [G9](../07-observability-sre/09-ebpf-observability.md).

</details>
