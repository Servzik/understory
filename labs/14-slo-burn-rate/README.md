# Lab: SLOs, error budgets and burn-rate alerts

**Status: tested.** `run-g1.sh` (5 checks) passed 5/5 on its seventh and eighth runs on 2026-11-24
(`prom/prometheus:v3.16.0`), with identical figures. Runs 1 to 6 were of earlier versions; see below.
**Time:** about 2 minutes to run, 45 minutes to read the output and try the break-it exercises.
**Teaches:** G1 and G2.

## Prerequisites

Docker and Python 3 (the handbook's `.venv` is used when present). No cluster: the lab generates seven days
of synthetic request counters at one sample a minute, each sample holding the requests of the minute
before it, for eight scenarios and three random seeds (fixed, so every run produces the same data and the
generator's values are the ground truth). It backfills them into a Prometheus TSDB with `promtool tsdb
create-blocks-from openmetrics`, starts Prometheus on that TSDB, and evaluates expressions with range
queries through its HTTP API (Python's urllib). That replays days of alert behaviour in seconds; the
timestamps end at the current hour so the data falls inside Prometheus's default 15-day retention.

A range query gives each expression's value at each minute, as an instant query would; section 4 checks
that against promtool's rule engine. Alert state beyond `for:`, evaluation intervals offset from scrapes,
and Alertmanager's grouping and notification are not exercised.

## Run it

```bash
bash labs/14-slo-burn-rate/run-g1.sh
KEEP=1 bash labs/14-slo-burn-rate/run-g1.sh   # keep Prometheus (container g1-prom) on http://localhost:9093
```

Each run works in `labs/14-slo-burn-rate/out/g1-DATE-TIME/` (ignored by Git), which keeps the generated
`data.om`, the TSDB, `truth.txt` (what was generated), the rules, and the promtool tests (`t-*.yml` for
section 5, `x-*.yml` for section 4).

| Section | What it does | Measured (runs 7 and 8; ranges across the three seeds) |
|---|---|---|
| 0. Setup | eight scenarios at 10 requests a second with 0.05% background errors: `baseline`, `outage` (100% for 10 min), `fast` (2% for 2 h), `medium` (0.7% for 12 h), `slow` (0.2% for 2 days), `blip` (100% for 1 min), `gap` (no samples for 30 min), `lowtraffic` (about 10 requests an hour, one failure); incidents start at day 4 | 483,660 samples, 85 blocks |
| 1. Budget arithmetic (computed) | budgets per 30 and 7 days for 99% to 99.999%, and the highest possible burn | 99.9%: 43.2 min, 25,920 failed requests at 10 rps; 99.999%: 26 s; 14.4x reachable only above 93.06% |
| 2. SLI shapes | a 10-minute outage against a request-based and a time-based budget (computed); a latency SLI at 300 ms with buckets at 0.25 and 0.5 s (measured, against the generator's truth) | 6.9% or 69.4% versus 23.1%; true share under 300 ms 0.805, `le="0.25"` 0.754, `le="0.5"` 1.000, `histogram_fraction` 0.803; p99 0.490 s against a true 0.442 s |
| 3. Burn-rate expressions | range queries at one-minute steps for six rules (naive 5 m and 1 h thresholds, a single 1 h window, two windows, the page set, the ticket set) over every scenario and seed: first true minute, budget spent by then, firing episodes, last true minute after the incident ends; then the blip, gap and low-traffic edges, with and without a minimum-count guard | naive 5 m: 388 to 422 episodes on noise in six days, the others 0; page set: outage 1 min, 20x 40 to 43 min (1.93 to 2.02% spent), 7x 294 to 321 min (4.89 to 4.95%, 4 to 13 episodes), 2x never; ticket set: 2x after 1,443 to 1,446 min; after the outage, 1 h alone true for 59 min more, with 5 m 4 min; blip pages; gap empties the ratios, `absent_over_time` fires; low traffic 123x, guard 0 min, unmatched guard no series |
| 4. Cross-check | the two-window expression on 101 minutes of the outage scenario's samples, through promtool's rule engine | fired 1 to 13 min after onset, the same minutes as the range queries |
| 5. promtool | first firing minute of a fast-burn alert with and without `for: 2m`, by testing each minute | minute 61 and 63; a test expecting minute 62 failed |

What the earlier runs taught:

- **Run 1** failed two checks on script bugs (a spacing mismatch in the budget-table check, a parser that
  missed the "two windows" block) and reported 0% budget spent at detection, because a one-minute
  `increase()` over one-minute samples holds a single sample; budget spent is now computed from the raw
  counter values.
- **Runs 2 and 3** passed 4 of 4, but an independent review found the lab too thin: one seed, no blip or
  gap scenarios, a latency generator with no requests between 200 and 300 ms (so the 250 ms bucket happened
  to give the right answer), samples stamped so that detection read "0 minutes", and no check that range
  queries match the rule engine. The lab was rebuilt with three seeds, eight scenarios, a guard test,
  episode counts and the cross-check.
- **Run 4** passed 5 of 5 but measured "still firing after the incident" at the end of the first firing
  episode, which gave negative values when an alert flapped; it now reports the last true minute within
  12 hours after the incident ends, plus the number of episodes.
- **Runs 5 and 6** passed with identical figures; one unlabelled number in section 4's output was then
  labelled, so runs 7 and 8 are the final runs.

## Break it

See the break-it exercises in G1 and G2: a bucket at 300 ms, 4xx as errors, more background noise,
`keep_firing_for`, a minimum error count for the low-traffic service, traffic at 1,000 requests a second.

## What you should now be able to explain

- 99.9% as minutes and as requests, and why the same outage costs different amounts of each.
- Why a latency SLI needs a bucket at its threshold, and what `histogram_fraction` assumes.
- Where 14.4x, 6x, 3x and 1x come from, how long detection takes, and what each window in a burn-rate
  alert does.
- What burn-rate alerting misses (low traffic, missing data, slow burns), and how to test alert rules.
