--8<-- "labs/14-slo-burn-rate/README.md"

---

Source files: `labs/14-slo-burn-rate/run-g1.sh`, which writes the synthetic data, rules and promtool tests
into its work folder; `run-g3.sh` with the exporter in `exporter/` (Go) and the query helper `promq.py`;
`run-g4.sh`; `run-g6.sh` with the dashboard generator `grafana/gen_dash.py` and the Grafana helper
`grafq.py`; `run-g10.sh` with the webhook receiver `alerting/hook.py`; `run-g11.sh` with the drill in `incident/`. Chapters: [G1: SLIs, SLOs, SLAs and error budgets](../07-observability-sre/01-slis-slos-error-budgets.md),
[G2: Burn-rate alerting](../07-observability-sre/02-burn-rate-alerting.md),
[G3: Prometheus internals](../07-observability-sre/03-prometheus-internals.md),
[G4: PromQL mastery](../07-observability-sre/04-promql.md),
[G6: Grafana and dashboard design](../07-observability-sre/06-grafana-dashboards.md),
[G10: Alert design and on-call health](../07-observability-sre/10-alert-design-on-call.md),
[G11: Incident command and postmortems](../07-observability-sre/11-incident-command-postmortems.md).
