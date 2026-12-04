# G9 eBPF-based observability

**Reading time:** 20 minutes · **Priority:** P1 · **Last verified:** 2026-12-05
**Prerequisites:** [F10](../06-devsecops-supply-chain/10-runtime-security.md) (eBPF basics, probes, Tetragon, measured),
[G7](07-opentelemetry-tracing.md) (OpenTelemetry), [G3](03-prometheus-internals.md) (cardinality),
[C16](../03-kubernetes/16-service-mesh.md) (sidecars and their cost).

**Progress**

- [ ] I can explain how eBPF auto-instrumentation produces RED metrics and traces without code changes
- [ ] I can say what it sees (including TLS traffic) and what it cannot (business context, request bodies by default)
- [ ] I can judge its accuracy and overhead, with numbers
- [ ] I can say where it replaces sidecars or SDKs, and where it does not

## Why this exists

eBPF lets a privileged agent attach small programs to kernel and user-space functions and observe every process on
a node, so it promises telemetry with no code and no sidecars. Interviews ask: *what can eBPF not see? what does it
cost? where does it replace sidecars?* This chapter measures OpenTelemetry eBPF Instrumentation (OBI) v1.0.0, the
OpenTelemetry project's zero-code eBPF agent, against a small Python server that contains no telemetry code.
Lab: `labs/14-slo-burn-rate/run-g9.sh`, 2026-12-05, runs 4 and 5 (runs 1 to 3 exposed lab bugs: a zombie process in
the OBI container blocked its removal until `--init` was added, a shell loop in an image without a shell, and an
empty `grep` under `pipefail`).

## Mental model

```text
 kernel probes (kprobes, tracepoints)   sockets, TCP, scheduling: who talks to whom, bytes, latency
 user-space probes (uprobes)            library functions: HTTP parsers, Go runtime, OpenSSL/BoringSSL read/write
                                        -> see plaintext before encryption and after decryption, no keys needed
 the agent                              privileged, host PID namespace: sees every process on the node
 output                                 OpenTelemetry metrics and traces (RED per service, route, status), network flows
 blind spots                            meaning: user, tenant, feature flag, business outcome; payloads not parsed;
                                        protocols or runtimes it has no probe for; routes it has to guess
```

## How it actually works

### What it attached to (measured)

OBI ran as a container with `--privileged --pid=host`, told to look at ports 8080 and 8443. It instrumented the lab's
Python process, and also every other process on the Docker VM listening on those ports: the CoreDNS pods of a kind
cluster that happened to be running (health endpoint on 8080) and, in two runs, Crossplane and its provider from
another lab. The OBI security documentation lists the capabilities it needs (for example `CAP_BPF`,
`CAP_DAC_READ_SEARCH`, `CAP_CHECKPOINT_RESTORE`). An eBPF agent is node-wide by construction: scope it with discovery
rules, and treat it as a component with access to every workload's traffic on the node, which it is.

### Accuracy (measured, runs 4 and 5)

Fortio sent requests with one connection; it also sends one warm-up request per connection, which the server sees:

| Traffic | Fortio | OBI's `http_server_request_duration_seconds_count` |
|---|---|---|
| HTTP `GET /ok` (200) at 50 per second for 10 s | 500 + 1 warm-up | **501** |
| HTTP `GET /fail` (500) at 20 per second | 200 + 1 warm-up | **201**, labelled `http_response_status_code="500"`, `error_type="500"` |
| **HTTPS** `GET /ok`, TLS terminated by Python's `ssl` module | 200 + 1 warm-up | **201**, `url_scheme="https"` |

Exact counts, including the encrypted requests, without giving OBI any keys: its documentation lists visibility into
TLS/SSL traffic "without decryption", which it gets by probing the TLS library's read and write functions in the
process, where the data is plaintext. Each series carried method, status code, route, scheme, port and a service
name OBI derived from the executable (`python3.14`).

### Routes and cardinality (measured)

Three hundred requests to distinct paths `/items/100001` to `/items/100300` produced **one** route, `/items/*`; the
app's other paths were reported as `/*` and `/fail`. Collapsing unknown path segments keeps cardinality bounded (G3),
but the route names are heuristics, not the application's own route table: `/ok` and `/` both became `/*`. Where route
names matter (SLOs per endpoint), configure route patterns or use framework instrumentation.

### Overhead (measured)

Fortio at 200 requests a second for 20 s, alternating OBI running and removed:

| Run | OBI on (p50 / p99 ms) | OBI off | OBI on | OBI off |
|---|---|---|---|---|
| 4 | 1.40 / 2.94 | 1.24 / 2.68 | 1.33 / 2.92 | 1.38 / 2.91 |
| 5 | 1.49 / 2.95 | 1.45 / 2.94 | 1.12 / 2.84 | 1.48 / 2.94 |

The difference was within the run-to-run noise at this load. The agent itself used about 370 to 410 MiB of memory
and a few per cent of one CPU after 10 s at 200 requests a second. Compare C16, where a sidecar proxy added more than
a millisecond at the median and about 30 MiB per pod: eBPF's cost is per node, not per pod, and it is not in the
request path.

### What it cannot see (documentation and practice)

- **Meaning.** Which user, tenant, feature flag or order the request was about, and whether the business outcome
  succeeded behind a 200. That context lives in the application; manual spans and attributes (G7) or logs add it.
- **Inside the process.** Function-level timing, database queries the agent has no probe for, in-process queues; and
  for traces across services it has to propagate context itself, which OBI's context-propagation documentation covers
  with its own requirements.
- **Everything, always.** Coverage depends on supported runtimes, libraries and kernels; statically linked or
  unusual TLS libraries, new protocols or very old kernels may not be covered.

### Where it replaces sidecars and SDKs (practice)

| Need | eBPF agent | SDK / framework instrumentation | Mesh sidecar |
|---|---|---|---|
| Baseline RED metrics for every service, no code | **Yes** | Per service, per language | Yes, at L7 |
| Business attributes, custom spans | No | **Yes** | No |
| mTLS, retries, traffic policy | No | No | **Yes** (C16) |
| Network flows, dependency map | **Yes** | Partly | Yes |
| Cost | Per node | In-process | Per pod, in the request path |

A common pattern: an eBPF agent for day-one coverage of everything, SDK instrumentation for the services that matter
most, and a mesh only where its traffic features are needed.

## Hands-on

```bash
bash labs/14-slo-burn-rate/run-g9.sh   # about 6 minutes; Docker; KEEP=1 keeps the containers
```

Exercises:

1. Add `OTEL_EBPF_TRACE_PRINTER=text` and read one request's spans. What is missing compared with an SDK trace?
2. Point OBI at a Go binary serving TLS with the standard library. Does it still see the requests?
3. Raise the load to 2,000 requests a second and repeat the overhead comparison.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Metrics from services you did not mean to watch | Node-wide discovery | Discovery rules by namespace, port or executable |
| One route for many endpoints | Heuristic route collapsing | Configure route patterns; SDK for endpoint SLOs |
| No telemetry for a service | Unsupported runtime, library or kernel; missing capabilities | Check OBI's supported list and its capability warnings |
| Agent container will not stop | Zombie process in a privileged, host-PID container (lab) | Run it with `--init` |
| "Our 200s are failing" with no sign in RED metrics | Business errors behind successful HTTP | Application attributes, logs, synthetic checks |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| eBPF agent (OBI, Beyla, Pixie, Odigos) | No code, every process, per-node cost | Privileged agent; heuristic routes; no business context |
| OpenTelemetry SDKs / auto-instrumentation agents | Rich context, exact routes | Per language, per service, deployment changes |
| Service mesh telemetry | Uniform L7 metrics plus traffic control | Sidecar or ztunnel costs (C16) |
| Network-only eBPF (Hubble, Retina) | Flows, policy verdicts, DNS | No HTTP semantics without L7 proxies |

## Production and senior notes

- **Security review the agent like a kernel module**: privileged, sees plaintext of every TLS connection it probes.
- **Budget cardinality** from day one: routes, status codes and service names multiply across every service.
- **Use it to find, SDKs to explain**: eBPF tells you which service is slow; code instrumentation tells you why.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "eBPF cannot see HTTPS." | It counted every HTTPS request, by probing the TLS library, without keys (measured). |
| "Zero-code telemetry is free." | Latency overhead was in the noise, but the agent used ~400 MiB and sees every process (measured). |
| "It knows my routes." | 300 IDs became `/items/*`, and `/` and `/ok` both became `/*` (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> An eBPF agent attaches probes to kernel and library functions and produces RED metrics and traces with no code
> changes. In a lab, OpenTelemetry's eBPF instrumentation counted every request exactly, including HTTPS, because it
> probes the TLS library where the data is plaintext. It collapsed 300 IDs into one route, which bounds cardinality but
> guesses names, and its latency overhead was within noise at 200 requests a second, at about 400 MiB for the agent.
> What it cannot see is meaning: user, tenant, business outcome, function-level detail. It is privileged and
> node-wide: it also attached to other teams' processes on the same node. So I use it for baseline coverage and
> SDKs for the services that need context.

### Fundamental

**Q1. How does eBPF see HTTP without code changes?** Uprobes on library functions and kprobes on socket calls parse
requests in the kernel or at function boundaries; the agent turns them into metrics and spans.

### Senior

**Q2. What can it not see?** Business context, custom attributes, unsupported runtimes or libraries, and exact route
names without configuration.

**Q3. Where does it replace sidecars?** For telemetry, yes; for mTLS, retries and traffic policy, no.

### Staff

**Q4. Roll out eBPF observability across 2,000 nodes.** Security review, scoped discovery, cardinality budget, capacity
for the agent per node, SDKs for critical services, and a plan for kernels and runtimes it does not cover.

## One-screen cheat sheet

| | |
|---|---|
| How | uprobes (HTTP, TLS libraries, runtimes) + kprobes (sockets) -> OTel metrics, traces |
| Lab accuracy | 501, 201 (500s), 201 (HTTPS) = Fortio + warm-up, exact |
| Routes | `/items/<300 ids>` -> `/items/*`; heuristics |
| Overhead | p50/p99 within noise at 200 rps; agent ~370-410 MiB |
| Blind spots | business context, unsupported runtimes, function-level detail |
| Risk | privileged, host PID, sees every node process and TLS plaintext |

## Self-check

1. How did the agent count HTTPS requests without the server's private key?
2. Why might per-endpoint SLOs built on its metrics be wrong?

<details markdown="1"><summary>Answers</summary>

1. It probed the TLS library's read and write functions inside the process, where the data is plaintext.
2. Route names are inferred: distinct endpoints can share `/*`, and IDs are collapsed by heuristics.

</details>

## Sources

- OpenTelemetry docs: OBI overview (capabilities, TLS visibility, protocols) <https://opentelemetry.io/docs/zero-code/obi/>;
  Run OBI in Docker <https://opentelemetry.io/docs/zero-code/obi/setup/docker/>; Security (capabilities)
  <https://opentelemetry.io/docs/zero-code/obi/security/>; Metrics <https://opentelemetry.io/docs/zero-code/obi/metrics/>;
  Context propagation <https://opentelemetry.io/docs/zero-code/obi/context-propagation/>
- OBI v1.0.0 README (container images, privileges). <https://github.com/open-telemetry/opentelemetry-ebpf-instrumentation>
- Handbook lab: `labs/14-slo-burn-rate/run-g9.sh` (OBI v1.0.0, Fortio 1.69.5, Docker Desktop 29.10.1; 2026-12-05).
