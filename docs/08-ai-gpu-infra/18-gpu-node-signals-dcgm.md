# H18 GPU and node signals: DCGM

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H1](01-gpu-fundamentals.md) (SMs, memory bandwidth), [H10](10-gpu-failures-remediation.md)
(Xids, throttling), [H17](17-llm-inference-telemetry.md) (LLM SLIs).

**Progress**

- [ ] I can say what "GPU utilisation" measures, and why 100% does not mean the GPU is doing useful work
- [ ] I can read DCGM's utilisation, memory, power, clock, temperature, throttle and health signals
- [ ] I can say which signals need DCGM's profiling fields, and which GPUs provide them
- [ ] I can diagnose "100% utilisation but poor throughput" from signals rather than guesses

## Why this exists

GPU utilisation is the first number anyone looks at and the one most often misread. Interviewers ask: "GPU
utilisation is 100% but throughput is poor: why?" Answering needs a clear picture of what the metric counts, what the
other signals add, and which signals a given GPU can expose at all.

This chapter answers from a measured setup: NVIDIA's DCGM Exporter on the authoring machine's laptop GPU, collecting
every second, while six workloads ran. Lab: `labs/18-llm-telemetry/run-h18.sh`, runs 1 and 2 on 2026-12-05, 11/11
checks each.

## Mental model

```text
 "GPU utilisation"  = share of time at least one kernel was running        (nvidia-smi, DCGM_FI_DEV_GPU_UTIL_RATIO)
                      says nothing about how many SMs, warps or tensor cores that kernel used

 device signals (any NVIDIA GPU):   utilisation, memory-controller utilisation, framebuffer used, power and limit,
                                    SM and memory clocks, temperature, clock events (why clocks are low), energy,
                                    Xids, row remapping, PCIe replays, health
 profiling signals (data-centre GPUs only): SM active, SM occupancy, tensor-pipe active, DRAM active,
                                    FP16/FP32/FP64 pipes, PCIe and NVLink bytes
 job signals (your code):           samples/s, tokens/s, step time, achieved TFLOPS = the truth
```

## How it actually works

### DCGM and the exporter (documentation, measured)

DCGM (Data Center GPU Manager) is NVIDIA's monitoring, health and diagnostics service. DCGM Exporter reads DCGM fields
and serves them to Prometheus on port 9400. Which fields it collects comes from a three-column CSV (field, Prometheus
type, help). In Kubernetes the GPU Operator runs it as a DaemonSet and adds pod, namespace and container labels.

Two details matter in practice:

- **The default collection interval is 30 seconds** (`-c`, documentation). A 30-second gauge cannot show a
  10-second stall. The lab used `-c 1000`.
- **Metric names changed.** Exporter 4.10.0's default CSV uses DCGM's canonical names, such as
  `DCGM_FI_DEV_GPU_UTIL_RATIO` (0 to 1), `DCGM_FI_DEV_BOARD_POWER_WATTS` and `DCGM_FI_DEV_SM_CLOCK_HERTZ` (measured on
  `/metrics`). The documentation lists the older names they map from, such as `DCGM_FI_DEV_GPU_UTIL` (percent),
  `DCGM_FI_DEV_POWER_USAGE` and `DCGM_FI_PROF_SM_ACTIVE`. Dashboards and alerts written for the old names show nothing
  after an upgrade unless someone maps them.

On this GPU (GeForce RTX 4070 Laptop, driver 621.47, under WSL 2) the exporter served 26 metric families. It refused
every profiling field with "Profiling is not supported for this group of GPUs or GPU" (measured): SM active, SM
occupancy, tensor active, DRAM active and the PCIe byte rates. The Xid gauge, memory temperature and NVLink rows of
the default CSV were not emitted either; the exporter's own Xid counter was (0 throughout).

### Measured: six workloads, one metric

Each workload ran for 20 seconds in the PyTorch image; medians over the window (runs 1 and 2 of the final script):

| Workload | GPU util | Memory util | Power | SM clock | Useful work |
|---|---|---|---|---|---|
| Idle | 0.00 | 0.00 | 17 W | 1,980 MHz | none |
| `matmul`: fp16 8192² matrix multiplies | 1.00 | 0.28 to 0.29 | 97 to 102 W (the limit) | 2,152 to 2,205 MHz | 38.9 to 39.5 TFLOPS |
| `wide`: FMA kernel, 1,152 programs on all 36 SMs | 0.96 to 0.97 | 0.01 | 78 to 79 W | 2,550 MHz | 18.4 to 18.5 TFLOPS |
| `narrow`: the same kernel, 1 program, one SM | 0.95 to 0.96 | 0.00 | 29 W | 2,550 to 2,565 MHz | 0.39 to 0.40 TFLOPS |
| `copy`: 1 GiB tensor copied back to back | 0.99 | 1.00 | 57 W | 2,550 to 2,565 MHz | 227 GB/s |
| `stall`: 0.1 s of matmuls, 0.1 s waiting | 0.50 to 0.51 | 0.15 to 0.16 | 63 to 70 W | 2,055 to 2,145 MHz | 21.4 to 21.6 TFLOPS |
| `launch`: tiny kernels from a Python loop | 0.30 to 0.34 | 0.00 | 16 W | 1,245 MHz | 88,000 to 95,000 kernels/s |

What the table shows:

- **`narrow` and `wide` read the same utilisation and differ 46 to 47 times in work.** One program kept one SM of 36 busy;
  the counter only asks whether any kernel is running. A profiling field would have shown it: SM active (the share of
  cycles an SM has a warp, averaged over SMs) would be about 1/36 ≈ 0.03 for `narrow` (computed, not measured here).
- **Power is the device signal that tells them apart:** 29 W against 79 W. Power tracks how much silicon is
  switching.
- **Memory utilisation separates memory-bound from compute-bound work:** 1.00 for `copy`, 0.29 for `matmul`, both at
  near-100% GPU utilisation.
- **Idle gaps do show:** a stalled input pipeline read 0.50 (DCGM) and 0.64 to 0.65 (nvidia-smi, which samples
  differently); Python launching tiny kernels one by one read 0.30 to 0.34 with clocks idling.
- **An earlier run** gave `narrow` 128 ms launches with a sync every four: utilisation read 0.79, from gaps between
  launches under WSL's GPU scheduling. With 1.3 s launches it read 0.95.

### Power capping (measured)

The matmul drew 97 to 102 W against an enforced limit of 97 to 101 W (the limit itself moved between runs, as laptop
power budgets do). The `power_cap` clock event was active in 100% of its samples, and the SM clock ran at 2,152 to
2,205 MHz while the lighter kernels ran at 2,550 MHz (maximum 3,105 MHz). DCGM's health watch reported the POWER
watch as WARN with `DCGM_FR_CLOCK_THROTTLE_POWER`, severity MONITOR, during the power-capped workloads (matmul, wide, stall), and it
was still set during the light workload that followed the stall. That is expected at a power limit and not a fault, but it shows why health alerts need severity and
category, not just "not PASS". The power-throttle counter moved by only 0 to 1.2 seconds per window, so the clock-event
signal was the reliable one here. H10 measured the same cap over a longer run; thermal and hardware slowdown never
appeared.

### So: 100% utilisation, poor throughput

Ranked by how often each explains it, with the signal that confirms each:

| Cause | Signal |
|---|---|
| Kernels use few SMs or warps (small batches, small matrices, sequential ops) | SM active and occupancy low (profiling); power well below the limit; job TFLOPS low |
| Memory-bound kernels (decode, elementwise, attention at small batch) | Memory utilisation or DRAM active high; tensor active low |
| No tensor cores (fp32 instead of bf16 or fp16, odd shapes) | Tensor active near 0 (profiling); TFLOPS far below the tensor peak |
| Power or thermal capping | `power_cap` or thermal clock events; SM clock below its usual value |
| Waiting on other GPUs (a straggler, slow all-reduce) | Kernels "run" while spinning on communication; NVLink and network counters; per-rank step time (H9, H10) |
| Data or host stalls | Utilisation drops below 100%; CPU and I/O metrics (this one shows) |
| Shared or sliced GPU | Several processes on one GPU; per-process accounting (H5) |

The job's own throughput (samples, tokens or TFLOPS per second) is the ground truth. GPU signals explain the gap.

### What to collect on every GPU node

- **Saturation and efficiency:** utilisation, memory utilisation, power against limit, SM clock, and on data-centre
  GPUs SM active, occupancy, tensor and DRAM active.
- **Health:** Xids (H10), row-remap counters and failure, PCIe replays, NVLink errors, health status, temperature
  against the slowdown temperature (97 °C on this GPU, measured).
- **Capacity:** framebuffer used and free (H5 sharing, H15 KV cache).
- **Labels:** node, GPU UUID, pod and namespace (the exporter's Kubernetes mapping), model or job.

## Hands-on

```bash
bash labs/18-llm-telemetry/run-h18.sh     # NVIDIA GPU, Docker; about 4 minutes
```

Exercises:

1. On a data-centre GPU, enable `DCGM_FI_PROF_SM_UTIL_RATIO` and `DCGM_FI_PROF_SM_OCCUPANCY_RATIO` in
   `dcgm/h18-counters.csv`. Predict both for `narrow` and `wide`, then run.
2. Run vLLM (H17) and DCGM together. Which GPU signal, if any, tracks the waiting-request queue?
3. Change `-c 1000` to the default 30 s and look at the `stall` workload. What does a dashboard show?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Dashboards blank after an exporter upgrade | Metric names changed (for example `DCGM_FI_DEV_GPU_UTIL` → `..._UTIL_RATIO`) | Map names in recording rules; read the release notes |
| Profiling panels empty | GPU does not support DCP profiling (measured on GeForce), or SYS_ADMIN missing | Data-centre GPU; `--cap-add SYS_ADMIN` |
| Short stalls invisible | 30 s default collection interval | Lower `-c` where it matters |
| Health alerts firing at every peak | Alerting on any non-PASS, including power-cap MONITOR warnings (measured) | Alert on severity and category |
| Per-pod metrics missing | Time-slicing or MPS share a GPU; exporter cannot attribute | Node-level metrics, or MIG (H5) |
| 100% util, low throughput | See the cause table | Job TFLOPS, power, profiling fields |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| DCGM Exporter | Standard, Kubernetes labels, health and profiling fields | Profiling needs data-centre GPUs; defaults coarse |
| nvidia-smi polling | Everywhere, no daemon | No Prometheus labels; slower; per-node scripting |
| Profiling fields at 1 s | Real efficiency signals | DCGM profiling has overhead and may conflict with Nsight; check per GPU |
| Framework metrics (step time, tokens/s) | Ground truth for useful work | Per framework; no hardware cause |
| Nsight Systems or Compute | Kernel-level root cause | Offline, heavy, one job at a time |

## Production and senior notes

- **Never alert on GPU utilisation alone.** Pair it with job throughput, power and, where available, SM active and
  tensor active.
- **Normalise to the job's own peak.** Report achieved TFLOPS or model FLOPs utilisation (MFU) for training and tokens
  per second per GPU for inference; GPU signals explain the gap.
- **Use power as the cheap efficiency proxy** on GPUs without profiling: 29 W against 79 W for identical utilisation
  (measured).
- **Treat health with severity.** A power-cap MONITOR warning (measured) is information; a row-remap failure or Xid 79
  is a drain (H10).
- **Pin and map metric names** across exporter upgrades.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "100% GPU utilisation means the GPU is fully used." | A one-SM kernel read 0.95 while doing 1/46 of the work (measured). |
| "nvidia-smi and DCGM utilisation are different metrics." | Same definition; they agreed within 15 points on every workload, differing in sampling (measured). |
| "Low memory utilisation means memory is free." | Memory utilisation is controller activity, not capacity; capacity is framebuffer used. |
| "Every NVIDIA GPU exposes SM occupancy." | Profiling fields were refused on this GeForce GPU (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> GPU utilisation is the share of time any kernel was running. It doesn't say how much of the GPU that kernel used. I
> measured it with DCGM Exporter: a kernel on one SM of 36 read 95% utilisation and did about 1/46 of the work of the same
> kernel spread across all SMs, which read 97%. Power told them apart, 29 against 79 watts, and on a data-centre GPU
> the SM-active and occupancy profiling fields would too. So when utilisation is 100% but throughput is poor, I look
> at the job's own throughput first, then SM active, occupancy and tensor-pipe activity for small or non-tensor-core
> kernels, memory activity for memory-bound kernels, clock events for power or thermal capping, and communication for
> stragglers. In the lab a matmul ran at the power cap all the time, with the clock about 15% below the lighter
> kernels.

### Fundamental

**Q1. What does `DCGM_FI_DEV_GPU_UTIL_RATIO` measure?** The share of the sample period in which at least one kernel was
executing: the same definition as nvidia-smi's `utilization.gpu`.

### Senior

**Q2. GPU utilisation is 100% but throughput is poor. Why?** Kernels that occupy few SMs or warps, memory-bound
kernels, fp32 instead of tensor cores, power or thermal capping, or waiting on other GPUs. Confirm with the job's
TFLOPS, SM active and occupancy, tensor and DRAM active, clock events and power.

**Q3. Your GPUs don't support profiling fields. How do you spot inefficiency?** Power against the limit, memory
utilisation, clocks and clock events, and the job's own throughput against a known benchmark.

### Staff

**Q4. Design GPU fleet observability.** DCGM Exporter on every node with pod labels, at 5 to 10 s for device fields and
profiling fields where supported; recording rules that map names across versions; per-job efficiency (MFU, tokens per
second per GPU) from frameworks; health alerts by severity; Xid and remap alerts feeding H10's remediation; utilisation,
power and allocation feeding H12's chargeback and idle-GPU reports.

## One-screen cheat sheet

| | |
|---|---|
| GPU util | share of time any kernel runs; not SMs, not warps |
| Measured | one-SM kernel 0.95 util, 1/46 of the work; 29 W vs 79 W |
| Tells them apart | SM active, occupancy, tensor active (profiling, data-centre GPUs); power; job TFLOPS |
| Memory util | controller activity: copy 1.00, matmul 0.29 |
| Capping | power_cap clock event 100% in matmul; SM 2,150 to 2,200 vs 2,550 MHz |
| Health | POWER WARN `DCGM_FR_CLOCK_THROTTLE_POWER` (MONITOR) at the cap: not a fault |
| Exporter | default 30 s interval; 4.10.0 names `..._RATIO`, `..._WATTS`, `..._HERTZ` |

## Self-check

1. Why did the one-SM kernel read 95% utilisation?
2. Which device signal separated it from the wide kernel on a GPU without profiling fields?
3. Why might a stall of 10 seconds not appear on a DCGM dashboard?

<details markdown="1"><summary>Answers</summary>

1. Utilisation counts time with any kernel running, and that kernel ran continuously, on one SM.
2. Power: 29 W against 79 W (measured).
3. The exporter collects every 30 seconds by default, and Prometheus scrapes on its own interval.

</details>

## Sources

- NVIDIA DCGM documentation: DCGM Exporter installation, command reference and metrics.
  <https://docs.nvidia.com/datacenter/dcgm/latest/installation/install-dcgm-exporter.html>,
  <https://docs.nvidia.com/datacenter/dcgm/latest/reference/command-line-reference/dcgm-exporter.html>,
  <https://docs.nvidia.com/datacenter/dcgm/latest/reference/dcgm-exporter-metrics.html>
- DCGM Exporter 4.10.0 release notes and `etc/default-counters.csv`. <https://github.com/NVIDIA/dcgm-exporter>
- `nvidia-smi --help-query-gpu` (driver 621.47): definitions of `utilization.gpu`, `utilization.memory` and clock
  event reasons.
- Handbook chapters H1, H5, H9, H10 and H12.
- Handbook lab: `labs/18-llm-telemetry/run-h18.sh` with `h18_load.py`, `h18_sample.py` and `dcgm/h18-counters.csv`,
  runs 1 and 2 on 2026-12-05 (DCGM Exporter 4.10.0 with DCGM 4.8.0, PyTorch 2.15.0 and Triton 3.9.0, by digest).
