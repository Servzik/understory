# Lab 15: load and chaos

Load models, queueing, Little's law, CPU limits and forecasting (G12), with chaos experiments and reliability
patterns to come (G13, G14). Everything runs in Docker: a Go service whose capacity can be measured, and k6 as the
load generator.

## Prerequisites

- Docker (Docker Desktop with WSL 2 was used), bash (Git Bash on Windows), Python 3 (standard library only).
- About 2 GB of free memory and a few free CPUs; the CPU experiment limits one container to 2 CPUs.
- Images: `grafana/k6:2.4.0`, `golang:1.27.4-alpine` (to build `g12-svc:lab` from `svc/`).

## Part G12: load testing and capacity (`run-g12.sh`, runs 6 and 7)

**Status: tested.** `run-g12.sh` (4 checks) passed 4/4 on runs 6 and 7 on 2026-11-25
(k6 2.4.0, Go 1.27.4, Docker Desktop with WSL 2, kernel 6.18.58.1-microsoft-standard-WSL2, a hybrid CPU with 32 logical CPUs). **Time:**
about 7 minutes.

```bash
bash labs/15-load-and-chaos/run-g12.sh
CO_PREVUS=10 POOL=8 DIST=const CPUS=4 SLO_MS=100 INSTANCES=3 SPARE=1 bash labs/15-load-and-chaos/run-g12.sh   # parameters
KEEP=1 bash labs/15-load-and-chaos/run-g12.sh   # keep the network g12-net to start g12-svc:lab on it yourself
```

The service (`svc/main.go`) runs in containers `g12-co`, `g12-knee` and `g12-cpu` on `127.0.0.1:18201`, `18202` and
`18203` (one section at a time); k6 runs as `g12-k6` on the network `g12-net` and writes its summaries (and, for
section 1, raw samples) to the work folder `labs/15-load-and-chaos/out/g12-DATE-TIME/`. `analyze.py` computes
percentiles, the D/M/c simulation, the M/M/c formula and the forecast. Lock file `out/g12.lock`. Every check also
requires that no request failed.

| Section | What it does | Measured (runs 6 and 7) |
|---|---|---|
| 1. Coordinated omission | a 5 ms service, a 2 s stall mid-run; closed (10 users, 95 ms think) and open (100 requests a second, `CO_PREVUS` pre-allocated users) | closed: 10 requests during the stall, p99 7.5 to 7.7 ms; open: 199 to 200, none dropped, p99 1699.7 to 1703.0 ms |
| 2. The knee | the pool's mean hold time measured at 25% load, then 30% to 105% of the capacity it implies, 30 s each, against a D/M/4 simulation and M/M/4 | hold 10.34 to 10.63 ms, capacity 376 to 387 a second; p99 within 35% of the simulation to 90%; 62.5 to 71.0 ms at 90%; 378.3 to 378.8 a second completed past capacity |
| 3. Little's law | the service's in-flight average, scaled to the k6 test's duration, against achieved rate x mean latency | within 4.8 to 5.6% at every step below capacity |
| 4. A CPU limit | bursts of 30 CPU-bound requests at about 1 CPU on average under `--cpus=2`, with GOMAXPROCS default (2) and 32, and 32 without a limit | throttled periods 15 to 19 against 343 to 354; CPU per request 10.9 to 11.0, 24.5 to 25.8 and 17.2 to 17.5 ms |
| 5. A forecast | a synthetic fleet series fitted for growth, against 2 x the usable capacity from section 2 (3 instances, N+1; computed) | crossing in about 11 to 12 weeks, the upper bound in about 9 to 10 |

### Break it

1. Run with `CO_PREVUS=10`. What does `dropped_iterations` say, and what happens to the p99?
2. Run with `DIST=const`. With evenly spaced arrivals and constant service times, when does anyone wait?
3. Run with `CPUS=4`. Do the throttled periods disappear for GOMAXPROCS=32, and does the CPU per request change?

### What you should now be able to explain

- Why a closed-loop test hides a stall, and how to tell whether an open-loop test stayed open.
- Why capacity must be measured, why latency bends long before 100% utilisation, and what "usable capacity" means.
- How Little's law checks a test and sizes a pool.
- Why a CPU limit can throttle a service using half of it, and what GOMAXPROCS has to do with it.

### What the earlier runs taught

- **Run 1** passed 2 of 4. The open-loop test had 50 pre-allocated virtual users; during the stall all of them were
  waiting, k6 added more too slowly (126 of 1,000 allowed), recorded 76 `dropped_iterations` and sent only 125
  requests in the stall's 2 s instead of 200: an under-provisioned open-loop test turns partly closed. With 400 it
  drops none. The CPU test's calibration measured 22 ms per request (later runs about 10 ms; on this hybrid CPU a
  single thread can land on an efficiency core), so its 100 requests a second overloaded the 2-CPU limit.
- **Run 2** passed 3 of 4: with evenly spaced CPU-bound requests at half the limit, neither GOMAXPROCS setting was
  throttled at all; throttling needs bursts, so section 4 sends 30 requests at once (with k6's `batchPerHost`, 6 by
  default, raised to 50). **Run 3** passed 4 of 4.
- An independent review followed. It found that the pool's real capacity was about 375 requests a second, not the
  nominal 400 (its workers were held longer than configured), so the "95%" step was past capacity; that k6's evenly
  spaced arrivals make the M/M/4 formula the wrong model, and the 35% check could not tell queueing from none; that
  the CPU result mixed throttling with a higher CPU cost per request; that several checks could pass vacuously; and
  that the forecast mixed one instance with the fleet. The lab now measures the hold time and sets the steps from
  it, simulates the D/M/4 queue, checks at 90%, scales the in-flight average to the test's duration, asserts
  `http_req_failed` and `dropped_iterations`, reports CPU per request with a third run without a limit, frames the
  forecast for a fleet with an upper bound, and exposes the parameters. **Run 4** used the old script by mistake;
  in it, GOMAXPROCS=32 cost so much CPU per request that the service overloaded (p99 15.5 s). **Run 5** passed 3 of 4
  (a check compared failure rates as strings).
- A first attempt at **run 6** set the pool's capacity from the hold time measured at 25% load (10.96 ms, 365 requests a
  second) and failed: the pool then completed 376 a second, so the steps were below their labels. Capacity is now
  measured at saturation (130% of nominal offered for 15 s). **Runs 6 and 7** are the final runs.

## Part G14: reliability patterns (`run-g14.sh`, runs 4 and 5)

**Status: tested.** `run-g14.sh` (5 checks) passed 5/5 on runs 4 and 5 on 2026-11-25
(k6 2.4.0, Go 1.27.4). **Time:** about 10 minutes.

```bash
bash labs/15-load-and-chaos/run-g14.sh
LOADF=0.6 STALL_MS=5000 MAXQ=4 bash labs/15-load-and-chaos/run-g14.sh   # other load, trigger and queue limit
```

The gateway `gw/main.go` (image `g14-gw:lab`, container `g14-gw` on `127.0.0.1:18302`) turns each user request (1 s
deadline) into attempts against the G12 service (`g14-svc` on `127.0.0.1:18301`, 4 workers, 10 ms mean) under a
policy set by environment variables: `TIMEOUT_MS`, `RETRIES`, `BACKOFF=exp` with `JITTER=full`, `BUDGET`, `BREAKER=on`.
The service can shed load (`MAXQ`) and honour cancellation (`HONOR_CANCEL=1`), and counts wasted work. k6 runs as
`g14-k6` on the network `g14-net`. Both containers are recreated for every scenario. Lock file `out/g14.lock`.

| Section | What it does | Measured (runs 4 and 5) |
|---|---|---|
| 0. Capacity | 130% of nominal offered to the service for 15 s; mean worker hold time | capacity 381 to 390 requests a second |
| 1. Timeouts | half of capacity, one retry, attempt timeouts 200, 50 and 15 ms | 200 ms: 1.00 attempts per request, all succeeded; 15 ms: 1.99 attempts, 1% succeeded |
| 2. Metastable failure | 70% of capacity for 60 s, a 3 s stall at 15 s, six policies | no retries, budget, breaker and shedding recovered; immediate retries and backoff with jitter stayed at goodput 0 with 4 attempts per request |
| 3. Overload | 150% of capacity for 30 s, no retries, unbounded queue against `MAXQ` with cancellation | goodput 0.0 against 376.3 to 379.6 requests a second |

### What the earlier runs taught

- **Runs 1 and 2** passed 5 of 5 on the first version. In both, one retry with a 15 ms timeout at half load gave very
  different results (20% and 66% succeeded): run 1 collapsed within seconds and stayed collapsed, run 2 flipped in
  and out. With one retry, half load is exactly the hidden capacity (2 x 50% = 100%), an edge the lab keeps on purpose.
- An independent review followed. It found that the "before the stall" window was computed in whole seconds and
  sometimes included the stall's first second; that the latency columns mixed in failed requests; that the shedding
  scenario combined a bounded queue with cancellation, so neither could be credited; that a failed stall request would
  have let some checks pass; that retries rejected by the breaker were still counted as retries; and that the text
  overstated the budget's recovery and the breaker's wasted work. The gateway now returns its reset time and the
  service its stall start in milliseconds, the windows use them, every scenario must show the stall's dip, recovery is
  measured as the seconds until goodput is back, successful requests' latency is reported separately, the bounded queue
  runs with and without cancellation, the service's counters are read at the end of the load, and the breaker counts
  are fixed. **Run 3** passed 5 of 5 with those changes.
- **Runs 4 and 5** are the final runs.

## Part G13: hypothesis-driven chaos with Chaos Mesh (`run-g13.sh`)

**Status: tested.** Runs 1 to 3 passed on 2026-12-05 (runs 2 and 3 on fresh clusters).

```bash
bash labs/15-load-and-chaos/run-g13.sh   # about 10 minutes; Docker, kind, kubectl, helm; KEEP=1 keeps cluster g13
```

Chaos Mesh 2.8.8 (chart downloaded to `out/`, containerd socket settings for kind) on cluster `g13`. `g13/app.yaml`:
a Python frontend (`g13/frontend.py`, 500 ms timeout) and a Fortio backend, 3 replicas each, a PodDisruptionBudget and
a Fortio load pod. `g13/chaos.yaml`: pod-kill of one backend pod, 100 ms and 600 ms network delay on the backend. The
script measures 5 s windows of load before and during each fault, and for the 600 ms experiment deletes the fault as
soon as a window exceeds 5% errors.
