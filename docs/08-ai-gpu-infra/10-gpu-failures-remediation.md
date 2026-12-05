# H10 GPU failures and node remediation

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H3](03-gpus-in-kubernetes.md) (device health), [H4](04-dynamic-resource-allocation.md) (device
taints), [H9](09-storage-networking-training.md) (checkpoints and all-reduce).

**Progress**

- [ ] I can read an Xid and say what to do about it, from NVIDIA's catalog
- [ ] I can recognise throttling, ECC and row-remapping signals and decide when a GPU is replaced
- [ ] I can find a straggler in a synchronous job
- [ ] I can drain a bad GPU node without killing a long job

## Why this exists

At fleet scale GPUs fail every day, and they fail in ways a CPU node does not: memory errors that need a GPU reset,
cards that drop off the PCIe bus, links that degrade, clocks that throttle under heat or power limits. A synchronous
training job turns any one of those into a cluster-wide slowdown or a restart. Interviewers ask:

- Which Xids mean replace the card?
- How do you find a straggler?
- How do you drain a bad GPU node without killing a week-long job?

This chapter answers the first from NVIDIA's Xid catalog and debug guidelines. It measures the rest: throttling on
the authoring machine's GPU, a straggler among eight processes, and a drain held back by a PodDisruptionBudget on a
kind cluster with KWOK GPU nodes. Lab: `labs/24-gpu/run-h10.sh`, runs 1 and 2 on 2026-12-05, 11/11 checks each. The
lab GPU is a GeForce card under WSL 2: it reports no ECC and writes no Linux kernel log, so Xids and ECC are
documentation here.

## Mental model

```text
 signal                         where you see it                       usual response
 Xid in the kernel log          "NVRM: Xid" (journal, syslog)          catalog action: restart app, reset GPU, drain + reset, RMA
 ECC, row remapping             nvidia-smi / NVML / DCGM               pending remap → reset at a convenient time; failure flag → RMA path
 throttling                     clocks_event_reasons                   power, cooling, or accept
 straggler                      per-rank step and compute time         remove or replace the slow rank's node
 diagnosis                      DCGM diag levels 1 to 4                readiness (1), epilogue (2), post-mortem (3, 4)

 remediation in Kubernetes:  detect → taint/cordon → let the job checkpoint → evict (PDB-guarded) → reset/repair → validate → uncordon
```

## How it actually works

### Xids (documentation)

An Xid is an error report from the NVIDIA driver, printed to the kernel log on Linux. You find them by searching for
`NVRM: Xid`, and the first one is preceded by the GPU's UUID and PCI address. Each Xid means the same thing across
driver versions. NVIDIA warns that one Xid value rarely identifies a root cause on its own; it is a debugging guide.
For Ampere and newer GPUs, NVIDIA publishes an **Xid catalog** with a recommended immediate action and an
investigatory action per code. Selected rows, as published on 2026-12-04:

| Xid | Mnemonic | Immediate action | What it means |
|---|---|---|---|
| 13 | Graphics engine exception | `RESTART_APP` | Usually an application fault, such as an out-of-bounds access |
| 31 | MMU fault | `RESTART_APP` | Illegal address access: usually an application bug, sometimes driver or hardware |
| 43 | Reset channel verification error | `IGNORE` | Application hit a fault and must terminate; GPU stays healthy |
| 45 | Preemptive removal | (workflow) | Application aborted (Ctrl-C, kill, GPU reset) and the driver tore it down |
| 48 | GPU ECC double-bit error | (workflow) | Uncorrectable memory error, also reported to the application; if it recurs, contact support |
| 63 | DRAM retirement / row remapping event | `RESET_GPU_DEFERRED` | ECC error handled by the row remapper; reset when convenient |
| 64 | DRAM retirement / remapping failure | `RESET_GPU`, then `CONTACT_SUPPORT` | Remapping failed |
| 74 | NVLink error | (NVLink workflow) | Problem on a link to another GPU or NVSwitch, at either end |
| 79 | GPU has fallen off the bus | `CONTACT_SUPPORT` | Driver cannot reach the GPU over PCIe: often PCIe link or hardware failure |
| 92 | Excessive single-bit ECC interrupts | `IGNORE`, then `CONTACT_SUPPORT` | High corrected-error rate |
| 94 | Contained ECC error | `RESTART_APP` | Uncorrectable error contained to one application; others continue |
| 95 | Uncontained ECC error | `RESET_GPU` | Affects multiple applications; GPU must be reset |
| 119, 120 | GSP RPC timeout, GSP error | `RESET_GPU` | Firmware on the GPU's GSP core failed; if it persists, contact support |
| 154 | GPU recovery action changed | (summary) | Logged with other Xids; states the recovery action the driver now requires |

NVIDIA's debug guidelines add the sequence for the memory cases. If Xid 48 is followed by 63 or 64, drain and cordon
the node, wait for work to finish, and reset the GPU. If 48 is not followed by 63 or 64, run field diagnostics. For
Xid 94, restart the affected application and reset the GPU at a convenient time.

### Memory errors and when to replace a GPU (documentation)

From Ampere on, **row remapping** replaces degraded DRAM rows with spare rows in hardware, up to 512 remappings, and
needs a GPU reset to take effect. It replaced page retirement, which allowed at most 64 retirements. **Error
containment** limits an uncorrectable error to the applications that hit it (Xid 94), so other workloads continue,
except in rare uncontained cases (Xid 95).

Whether a GPU is returned (RMA) is decided by NVIDIA's field diagnostic. For memory, the row-remapping failure flag
must be set and validated. The flag is set by, among other events, a remap for an uncorrectable error on a bank that
already has eight such rows remapped, or after 512 uncorrectable remappings in total. It is visible in-band through
NVML and `nvidia-smi` (`remapped_rows.failure`). So the short answer to "which Xids mean replace the card": Xid 79
and Xid 64 go to support, as does a persistent Xid 48 or 92. The actual replacement decision is the field
diagnostic's, based on the remapping and ECC thresholds.

On the lab's GeForce card, `ecc.mode.current` and `retired_pages.pending` read `[N/A]`, and `remapped_rows.pending`
and `remapped_rows.failure` read `No` (measured). Consumer cards do not expose ECC.

### Throttling (measured)

`nvidia-smi` reports why clocks are below maximum through `clocks_event_reasons.*`. These include `gpu_idle`,
`sw_power_cap`, `hw_slowdown`, `sw_thermal_slowdown`, `hw_thermal_slowdown` and `hw_power_brake_slowdown`, with
cumulative counters for some of them. The lab ran H5's full-GPU kernel for about 58 seconds and sampled every 500 ms:

| | Run 1 | Run 2 |
|---|---|---|
| Samples under load | 102 | 103 |
| SM clock under load, median (maximum 3,105 MHz) | 2,385 MHz | 2,370 MHz |
| Power draw under load, median | 101.9 W | 102.2 W |
| Highest temperature | 83.8 °C | 85.8 °C |
| `sw_power_cap` active, share of load samples | 100% | 100% |
| Thermal and hardware slowdown reasons active | 0% | 0% |
| Idle samples with `gpu_idle` active | 100% | 100% |

The laptop GPU ran at about three-quarters of its maximum clock for the whole load, limited by its power budget, not
by heat. A data-centre GPU at its power limit looks the same; a GPU whose `hw_thermal_slowdown` or
`hw_power_brake_slowdown` turns on is a cooling or power-delivery problem. In a synchronous job, one throttled GPU
behaves like the straggler below, so throttle reasons belong on every GPU dashboard (H18).

### Stragglers (measured)

In data-parallel training every rank waits for the slowest at every all-reduce (H9). The lab ran 8 processes
(gloo, CPU), each doing 40 ms of compute per step followed by an all-reduce, with rank 5 slowed to 80 ms
(identical in both runs):

| | Compute per step | Whole step | Waiting |
|---|---|---|---|
| No straggler, every rank | 40 ms | 45 ms | 5 ms |
| Rank 5 slowed | 80 ms on rank 5, 40 ms on the others | 85 ms on every rank | 45 ms on healthy ranks, 5 ms on rank 5 |

Every rank's step time rose to the straggler's, so step time cannot point at the culprit. Per-rank **compute** time
can: it named rank 5 at twice the median. So can its mirror image: the straggler is the rank that waits *least*.
Production versions log per-rank forward and backward time, NCCL timings and GPU clocks, and compare ranks every few
steps. A straggler's cause is then a throttled or degraded GPU, a slow NIC or link, a noisy neighbour on the host, or
data loading on that rank.

### Draining without killing the job (measured)

A GPU reporting Xid 48 followed by 63 needs a reset, but a week-long job runs on it. NVIDIA's guidance is to drain
and cordon the node, wait for work to complete, then reset. In Kubernetes, measured on a kind cluster with two KWOK
nodes of 8 GPUs and a 4-worker StatefulSet on `gpu-a`, protected by a PodDisruptionBudget with `maxUnavailable: 0`:

1. **Cordon** `gpu-a`: the node gained the `node.kubernetes.io/unschedulable` taint. The running workers continued, and
   a new GPU pod landed on `gpu-b`.
2. **Drain now** would kill the job. It was refused, `Cannot evict pod as it would violate the pod's disruption
   budget`, and `kubectl drain`, run with a 20-second timeout, exited with an error. All 4 workers were still
   running.
3. After the job checkpoints, its owner (or a controller) lowers the budget. The drain then completed and `gpu-a`
   had no workers left. The StatefulSet's replacements stayed Pending because the node was cordoned, which is where
   a real system reschedules the job from its checkpoint onto healthy nodes.

The PDB turns "drain the node" into "drain the node when the job agrees". With DRA, a DeviceTaintRule does the same
per GPU rather than per node (H4): `NoSchedule` first, `NoExecute` after the checkpoint.

### Detection and automation (documentation)

- **DCGM** runs active health checks and diagnostics. Its levels are meant for different moments: level 1 (under
  2.5 seconds) as a readiness check, level 2 (under 10.5 minutes on 8-GPU Hopper systems) as an epilogue after a
  failure, and levels 3 and 4 (up to about 35 minutes and 2.25 hours on 8 GPUs) as post-mortems.
- **node-problem-detector** turns node problems into Kubernetes signals: permanent problems as NodeConditions,
  temporary ones as Events. A GPU problem daemon or log watcher (for `NVRM: Xid`) can feed it. A remediation
  controller then acts on the conditions.
- **Device health in Kubernetes:** a device plugin marks a GPU unhealthy so allocatable drops (H3). DRA devices can
  be tainted (H4).

An automated loop: detect (Xid, DCGM health, throttle and ECC counters, NPD conditions), then classify by the catalog
action. Next taint or cordon, let the job checkpoint and evict through the PDB, then reset or repair. Finally
validate with DCGM level 1 or 2 and a smoke test, and uncordon.

## Hands-on

```bash
bash labs/24-gpu/run-h10.sh   # NVIDIA GPU, Docker, kind; about 5 minutes
KEEP=1 bash labs/24-gpu/run-h10.sh
```

Exercises:

1. On a Linux GPU host, run `journalctl -k | grep "NVRM: Xid"` and classify what you find with the catalog.
2. Slow two ranks instead of one in `h10_straggler.py`. Does the per-rank compute rule still name both?
3. With `KEEP=1`, replace the PDB's `maxUnavailable: 0` with `minAvailable: 3` and drain. How many workers go?

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Job crashes, `CUDA_ERROR_ILLEGAL_ADDRESS`, Xid 31 | Application bug (usually) | Compute Sanitizer; restart app; hardware only if it follows the GPU |
| Job crashes, Xid 48 then 63 | Uncorrectable ECC, row remapped | Cordon, let work finish, reset the GPU |
| GPU missing, Xid 79 | Fell off the PCIe bus | Drain; contact support; check PCIe and power |
| Training slower on one node | Throttling, degraded link or straggler | Throttle reasons, per-rank compute, NCCL bus bandwidth |
| `remapped_rows.failure` = Yes | Remapping exhausted | Field diagnostic; RMA path |
| Drain hangs | PDB refuses evictions (by design) | Coordinate with the job; checkpoint, then relax the budget |
| Node keeps getting work after a fault | Not cordoned or tainted | Automate cordon or taints from the detector |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Reset GPU immediately | Fast recovery | Kills work on it |
| Deferred reset (Xid 63) | Jobs finish | Running with a pending remap |
| PDB with zero disruptions on training | No accidental kills | Drains need coordination |
| Per-GPU taints (DRA) | Keep healthy GPUs on the node in use | DRA driver needed |
| Auto-remediation | Fast, consistent | Risk of mass cordons from a bad detector: add rate limits |

## Production and senior notes

- **Encode the catalog, don't memorise it.** Map Xid codes to actions in the remediation controller, and update it
  with NVIDIA's catalog.
- **Rate-limit automation.** Cap how many nodes a controller may cordon per hour; a bad rule should not empty a
  cluster.
- **Validate before returning a node.** DCGM level 1 or 2 plus a CUDA smoke test.
- **Watch per-rank metrics.** Compute time, clocks and throttle reasons per rank catch stragglers that step-time
  dashboards hide.
- **Make jobs drain-friendly.** Checkpoint on a signal, run under a PDB, and have the scheduler reschedule from the
  last checkpoint.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Every Xid means bad hardware." | Xid 13, 31, 43 and 45 are usually the application. |
| "An ECC error means replace the GPU." | Row remapping handles most; replacement follows the field diagnostic's thresholds. |
| "The slow node has the slowest step time." | All ranks had the same step time (measured); compute time found the slow one. |
| "kubectl drain is safe for training." | Without a PDB it kills the job; with one, it waits for the job (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> GPU failures show up as Xids in the kernel log, as ECC and row-remapping counters, as throttle reasons and as slow
> ranks. NVIDIA's Xid catalog gives an action per code. 13 and 31 are usually the application. 48 followed by 63
> means drain and reset when the work finishes. 79 means the GPU fell off the bus, and 64 a failed remap, both go
> to support. RMA itself is decided by the field diagnostic. On my laptop GPU under load, nvidia-smi showed the power
> cap throttling the clock to about 2.4 GHz of 3.1, every sample. For stragglers I compare per-rank compute time,
> because every rank's step time matches the slowest. I measured eight ranks all at 85 ms with one doing 80 ms of
> compute. To drain without killing a job, I cordon, keep a PodDisruptionBudget that refuses evictions, let the job
> checkpoint, then relax the budget and drain.

### Fundamental

**Q1. What is an Xid?** An error report from the NVIDIA driver in the kernel log (`NVRM: Xid`), with a code whose
meaning is stable across drivers and an action in NVIDIA's catalog.

### Senior

**Q2. A node logs Xid 48 then Xid 63 while a training job runs. What do you do?** Cordon it so nothing new lands. Let
the job reach a checkpoint, or finish, under its PDB. Then evict and reset the GPU so the remapping takes effect.
Validate with DCGM and a smoke test, and uncordon. Watch the remapping counters; if the failure flag sets, take the
RMA path.

**Q3. How do you find a straggler in a 512-GPU job?** Not by step time, which is the same everywhere. Log per-rank
compute time, GPU clocks and throttle reasons, and NCCL timings, then look for the outlier, which also waits least.
Then check its GPU, NIC and host.

### Staff

**Q4. Design GPU node auto-remediation for a 5,000-GPU fleet.** Detectors (Xid log watcher, DCGM health, ECC and
remap counters, throttle and per-rank metrics) feed node-problem-detector conditions. A controller maps conditions to
catalog actions, with rate limits and an override. It taints or cordons, coordinates with jobs through PDBs and
checkpoint signals, resets or reboots, runs DCGM diagnostics before uncordoning, and opens vendor tickets on repeat
offenders. Every action is audited, and fleet health is reported as GPUs out of service by reason.

## One-screen cheat sheet

| | |
|---|---|
| Find Xids | `journalctl -k` / syslog, grep `NVRM: Xid` |
| App-level | 13, 31 (RESTART_APP), 43 (ignore), 45 (aborted) |
| Memory | 48 DBE; 63 remap event (reset deferred); 64 remap failure (reset, support); 92 many SBEs; 94 contained (restart app); 95 uncontained (reset GPU) |
| Hardware | 79 off the bus (support); 74 NVLink; 119/120 GSP (reset) |
| RMA | field diagnostic; row-remapping failure flag (`remapped_rows.failure`); 512 remaps max |
| Throttle | `clocks_event_reasons.*`; lab: sw_power_cap 100% under load, ~2.4 of 3.1 GHz |
| Straggler | per-rank compute time; it waits least (lab: 80 vs 40 ms, all steps 85 ms) |
| Drain | cordon → PDB holds → checkpoint → relax PDB → drain → reset → DCGM → uncordon |
| DCGM diag | level 1 readiness (<2.5 s), 2 epilogue, 3/4 post-mortem |

## Self-check

1. Why can't step time identify a straggler?
2. Xid 94 on one GPU of a busy 8-GPU node: what happens to the other jobs?
3. Why did the second drain succeed?

<details markdown="1"><summary>Answers</summary>

1. Every rank waits for the slowest at each all-reduce, so all step times equal the straggler's (85 ms for all eight
   in the lab).
2. Error containment limits it to the application that hit it; others keep running. Restart that application and
   reset the GPU at a convenient time.
3. The PDB was relaxed after the (simulated) checkpoint, so evictions no longer violated it.

</details>

## Sources

- NVIDIA: Xid Errors (introduction, working with Xid errors, Xid catalog).
  <https://docs.nvidia.com/deploy/xid-errors/index.html>
- NVIDIA: GPU Debug Guidelines (node triage, common Xids and recommended steps, best practices).
  <https://docs.nvidia.com/deploy/gpu-debug-guidelines/index.html>
- NVIDIA: GPU Memory Error Management (row remapping, RMA policy, error containment).
  <https://docs.nvidia.com/deploy/a100-gpu-mem-error-mgmt/index.html>
- NVIDIA DCGM: Diagnostics; feature overview. <https://docs.nvidia.com/datacenter/dcgm/latest/user-guide/dcgm-diagnostics.html>
- kubernetes/node-problem-detector. <https://github.com/kubernetes/node-problem-detector>
- Kubernetes: Specifying a Disruption Budget for your Application; Safely Drain a Node.
  <https://kubernetes.io/docs/tasks/run-application/configure-pdb/>,
  <https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/>
- Handbook lab: `labs/24-gpu/run-h10.sh` and `h10_straggler.py`, runs 1 and 2 on 2026-12-05 (RTX 4070 Laptop GPU,
  driver 621.47; kind v0.33.0, `kindest/node:v1.37.0`, KWOK v0.8.0).
