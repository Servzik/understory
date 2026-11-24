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
