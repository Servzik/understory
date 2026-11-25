# Lab 15: load and chaos

Load models, queueing, Little's law, CPU limits and forecasting (G12), with chaos experiments and reliability
patterns to come (G13, G14). Everything runs in Docker: a Go service with known capacity and k6 as the load generator.

## Prerequisites

- Docker (Docker Desktop with WSL 2 was used), bash (Git Bash on Windows), Python 3 (standard library only).
- About 2 GB of free memory and a few free CPUs; the CPU experiment limits one container to 2 CPUs.
- Images: `grafana/k6:2.4.0`, `golang:1.27.4-alpine` (to build `g12-svc:lab` from `svc/`).

## Part G12: load testing and capacity (`run-g12.sh`, run 3)

**Status: tested.** `run-g12.sh` (4 checks) passed 4/4 on run 3 on 2026-11-25
(k6 2.4.0, Go 1.27.4, Docker Desktop with WSL 2, 32 CPUs). **Time:** about 6 minutes.

```bash
bash labs/15-load-and-chaos/run-g12.sh
KEEP=1 bash labs/15-load-and-chaos/run-g12.sh   # keep the network g12-net (the service containers are removed per section)
```

The service (`svc/main.go`) runs in containers `g12-co`, `g12-knee` and `g12-cpu` on `127.0.0.1:18201`, `18202` and
`18203` (one section at a time); k6 runs as `g12-k6` on the network `g12-net` and writes its summaries (and, for
section 1, raw samples) to the work folder `labs/15-load-and-chaos/out/g12-DATE-TIME/`. `analyze.py` computes
percentiles, the M/M/c model and the forecast. Lock file `out/g12.lock`.

| Section | What it does | Measured (run 3) |
|---|---|---|
| 1. Coordinated omission | a 5 ms service, a 2 s stall mid-run; closed (10 users, 95 ms think) and open (100 requests a second, 400 pre-allocated users) | closed: 10 requests during the stall, p99 7.3 ms; open: 200, p99 1703.8 ms |
| 2. The knee | a 4-worker pool, 10 ms mean (exponential), 120 to 420 requests a second, 30 s each, against M/M/4 | p99 within 35% of the model to 80%; 502.8 ms at 95%; past capacity a median of 1306.8 ms |
| 3. Little's law | the service's time-averaged in-flight count against achieved rate x mean latency | within 9% at every step below capacity |
| 4. A CPU limit | bursts of 30 CPU-bound requests at about 1 CPU on average, `--cpus=2`, default GOMAXPROCS (2) against 32 | throttled periods 16 against 229; p99 177.7 against 394.6 ms |
| 5. A forecast | a synthetic 26-week series fitted for growth, against the usable capacity from section 2 (computed) | crossing in about 20 weeks |

### Break it

1. Run the open-loop stall test with too few virtual users (`PREVUS=10 MAXVUS=20` in section 1). What does
   `dropped_iterations` say, and what happens to the p99?
2. Use `DIST=const` for the knee. Where does the p99 bend now?
3. Repeat the CPU test with `--cpus=4`. Do the throttled periods disappear for GOMAXPROCS=32?

### What you should now be able to explain

- Why a closed-loop test hides a stall, and how to tell whether an open-loop test stayed open.
- Why latency bends long before 100% utilisation, and what "usable capacity" means.
- How Little's law checks a test and sizes a pool.
- Why a CPU limit can throttle a service using half of it, and what GOMAXPROCS has to do with it.

### What the earlier runs taught

- **Run 1** passed 2 of 4. The open-loop test had 50 pre-allocated virtual users; during the stall all of them were
  waiting, k6 recorded 76 `dropped_iterations` and sent only 125 requests in the stall's 2 s instead of 200: an
  under-provisioned open-loop test turns partly closed. With 400 it drops none. The CPU test assumed 10 ms per request
  but measured 22 ms, so its 100 requests a second overloaded the 2-CPU limit in both runs. The kernel's
  `throttled_usec` (656 s in a 30 s run) is summed over each CPU's run queue.
- **Run 2** passed 3 of 4: with evenly spaced CPU-bound requests at half the limit, neither GOMAXPROCS setting was
  throttled at all; throttling needs bursts, so section 4 now sends 30 requests at once (with k6's `batchPerHost`,
  6 by default, raised to 50). **Run 3** passed 4 of 4.

