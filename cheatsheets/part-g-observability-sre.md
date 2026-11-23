# Part G cheat sheet: Observability and SRE

One screen per chapter, written with the chapters. Figures marked measured come from the labs.

## G1 SLIs, SLOs, SLAs and error budgets

**The 60-second version.** SLI = good events / valid events, measured where users feel it. SLO = target
over a rolling window (the workbook suggests four weeks). Budget = 1 - SLO: 99.9% is 43.2 minutes or 0.1% of
requests per 30 days. Request-based budgets follow user impact. Latency SLIs need a histogram bucket at the
threshold; queues need freshness SLIs. An error-budget policy decides what happens when the budget runs
out. Never 100%.

| | |
|---|---|
| Budgets, 30 days | 99% 432 min; 99.5% 216; 99.9% 43.2; 99.95% 21.6; 99.99% 4.32; 99.999% 26 s |
| Highest burn | 1/(1 - SLO); 14.4x reachable only above 93.06% |
| Request versus time (computed) | 10-minute outage: 6.9% (quiet) or 69.4% (peak) of a request budget; 23.1% of a time budget |
| Latency buckets (measured) | true share under 300 ms 0.805: `le="0.25"` 0.754, `le="0.5"` 1.000, `histogram_fraction` 0.803; p99 0.490 s against a true 0.442 s |
| Valid events | exclude verified client errors; your own 429s and auth failures count |
| Dependencies | five at 99.95% in series: at most about 99.75% |

```promql
sum(rate(http_requests_total{code!~"5.."}[30d])) / sum(rate(http_requests_total[30d]))     # availability SLI
sum(rate(req_seconds_bucket{le="0.3"}[30d])) / sum(rate(req_seconds_count[30d]))            # latency SLI at 300 ms
1 - (sum(increase(http_requests_total{code=~"5.."}[30d])) / sum(increase(http_requests_total[30d]))) / 0.001   # budget remaining
```

## G2 Burn-rate alerting

**The 60-second version.** Burn rate = error ratio / budget. Page when an hour spends 2% (14.4x) or six hours
5% (6x), each with a short window a twelfth as long; ticket for 10% in three days (1x), often also in a day
(3x). The long window gives evidence, the short one makes the alert stop, and can make it flap. Detection is
about window x (threshold - background) / (burn - background). Missing data makes every ratio empty: add
`absent_over_time`. Test rules with promtool.

| | |
|---|---|
| Noise (measured) | naive 5 m threshold: 388 to 422 episodes in six normal days at 10 rps; burn-rate expressions: 0 |
| Detection (measured) | 20x: 40 to 43 min, 1.93 to 2.02% spent; 7x: 294 to 321 min, 4.89 to 4.95%; 2x: ticket after about 1,445 min |
| Reset and flapping (measured) | after a 10-minute outage: 1 h alone 59 min, with 5 m 4 min; 6 h/30 m pair 4 to 13 episodes in a 7x incident |
| Edges (measured) | blip pages; gap empties ratios; one error in a quiet hour 123x; unmatched guard returns no series |
| promtool (measured) | fired at minute 61; with `for: 2m` at 63; agrees with range queries minute for minute |

```promql
( slo:error_ratio:rate1h > 14.4 * 0.001 and slo:error_ratio:rate5m > 14.4 * 0.001 )
or ( slo:error_ratio:rate6h > 6 * 0.001 and slo:error_ratio:rate30m > 6 * 0.001 )
absent_over_time(http_requests_total{job="api"}[5m])
```
