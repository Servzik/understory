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
