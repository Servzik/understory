--8<-- "labs/18-llm-telemetry/README.md"

---

Source files: `labs/18-llm-telemetry/run-g7.sh`, the traced service in `svc/` (`svc.py`, `Dockerfile`) and the
helper `traceq.py`; `run-g8.sh` with `logq.py` and `loki/loki.yaml`; the scripts write their Collector
configurations into their work folders. Chapters:
[G7: OpenTelemetry and tracing](../07-observability-sre/07-opentelemetry-tracing.md),
[G8: Logging, Loki and ELK](../07-observability-sre/08-logging-loki-elk.md),
[H16: Inference autoscaling and cold start](../08-ai-gpu-infra/16-inference-autoscaling.md),
[H17: LLM inference telemetry](../08-ai-gpu-infra/17-llm-inference-telemetry.md),
[H18: GPU and node signals, DCGM](../08-ai-gpu-infra/18-gpu-node-signals-dcgm.md). H16: `run-h16.sh`; H17: `run-h17.sh`
with `h17_promq.py` (both use `labs/24-gpu/h15_bench.py`); H18: `run-h18.sh` with `h18_load.py`, `h18_sample.py` and
`dcgm/h18-counters.csv`.
