# Observability

Questions on dashboards, tracing, logging and kernel-level observability. Each entry has a spoken answer, a
follow-up chain and the weak answer to avoid. Entries are added with chapters G6 to G9.

---

### OBS-01 Walk me through the dashboard you would build first for a new service.

`SRE, DevOps · fundamental · dashboards`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Question-driven dashboards: RED, USE, golden signals.

**Strong spoken answer.** I start from the question "is it serving users well?". Top row: the SLO and the
error budget left. Then RED for the service as a whole: request rate, error ratio, and latency percentiles
from a histogram, aggregated `by (le)` before the quantile. Then the same split by endpoint and by downstream
dependency through variables, a saturation panel for whatever runs out first (connection pool, CPU throttling,
queue depth), and links to logs, traces, the runbook and the dependencies' dashboards. USE panels, utilisation,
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
and Grafana provisions them read-only into a folder per team. In a lab, saving a provisioned dashboard was
refused with HTTP 400 "Cannot save provisioned dashboard", so production is not where people experiment;
they get a sandbox. Variables replace per-environment copies, and links with URL parameters replace
"customised" copies, which in the lab kept the original's tags and polluted tag search. Then a regular review
deletes dashboards nobody owns or opens, using the search API for the list, since Grafana's built-in dashboard
count metric only refreshes on its own schedule.

**Follow-up chain.**

1. *How do teams contribute?* Pull requests to the dashboard repository, or an export-to-PR path from the
   sandbox.
2. *Tools?* grafonnet, grafanalib or Grafana's Foundation SDK; the Terraform provider or an operator to apply.

**Weak answer and red flags.** "We ask people to clean up." "Lock everyone out of Grafana."

**Chapter:** [G6](../07-observability-sre/06-grafana-dashboards.md#sprawl-what-it-looks-like-and-how-to-stop-it-measured-and-documentation).

</details>

### OBS-03 A Grafana panel shows data for 24 hours but is empty for the last 5 minutes. Why?

`SRE, DevOps · senior · PromQL in Grafana`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Interval variables and rate ranges.

**Strong spoken answer.** Most likely the query uses `rate(x[$__interval])` or a fixed short range. On a short
time range the panel's step shrinks below the scrape interval: in a lab with a 5 s scrape interval,
`$__interval` resolved to 200 ms on a five-minute panel, the window held at most one sample, and `rate()`
returned nothing; even a 5 s minimum interval gave a `[5s]` window with one sample, because ranges are
left-open. `$__rate_interval`, max(`$__interval` + scrape interval, 4 × scrape interval), resolved to 20 s
and returned data. So I check the query inspector for the resolved range, switch to `$__rate_interval`, and
make sure the data source's scrape interval matches reality.

**Follow-up chain.**

1. *And the opposite, spiky or missing peaks at long ranges?* The step is larger than the spike; use
   `max_over_time` over a subquery (G4).
2. *Scripts calling the API?* Pass rounded intervals: an unrounded `intervalMs` produced `[1m31.4s]`, which
   Prometheus rejected.

**Weak answer and red flags.** "Prometheus lost the data." "Increase the retention."

**Chapter:** [G6](../07-observability-sre/06-grafana-dashboards.md#why-rate-panels-go-blank-__interval-and-__rate_interval-measured).

</details>

### OBS-04 During every incident our Prometheus gets slow. How could dashboards cause that, and what do you change?

`SRE, Platform · senior · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Query load from humans.

**Strong spoken answer.** Each panel query is one Prometheus query per viewer per refresh. In a lab a
five-panel RED dashboard sent eight range queries per load and the same eight again on a reload: Grafana OSS
did not cache them (caching is an Enterprise and Cloud feature). Ten viewers at a 30-second refresh is 9,600
queries an hour from one dashboard; during an incident fifty people open it at a 5-second refresh. I would
confirm it in the Prometheus query log or the query-range request rate, then reduce it: recording rules
behind heavy panels, fewer and aggregated queries, a higher `min_refresh_interval`, query limits, and at scale
a caching query frontend such as the one in Thanos or Mimir.

**Follow-up chain.**

1. *Which panels hurt most?* Unaggregated selectors on high-cardinality metrics and regexes over every value of
   a variable.
2. *Should alerting share that Prometheus?* Rules run in Prometheus anyway; protecting rule evaluation from
   dashboard load is a reason for query limits or a separate query path.

**Weak answer and red flags.** "Buy a bigger server." "Tell people not to open dashboards."

**Chapter:** [G6](../07-observability-sre/06-grafana-dashboards.md#what-one-dashboard-costs-prometheus-measured).

</details>
