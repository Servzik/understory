# H13 Training vs inference platform design

**Reading time:** 25 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H5](05-sharing-gpus.md) (sharing), [H8](08-cloud-gpu-infrastructure.md) (capacity and cost),
[H9](09-storage-networking-training.md) to [H11](11-kueue.md).

**Progress**

- [ ] I can contrast training and inference by workload shape, failure tolerance, scheduling and cost
- [ ] I can argue for separate pools, and say when co-location is safe
- [ ] I can define SLOs for a training platform and for an inference platform

## Why this exists

Training and inference both run on GPUs and both use PyTorch, so it is tempting to build one platform for both.
They differ in almost every operational property. Interviewers ask:

- Why separate pools?
- What is the SLO of a training platform?

This chapter is mostly design, built on the earlier chapters' measurements. It adds one measurement of its own on the
authoring machine's GPU: what a training job and an inference service do to each other when they share a GPU.
Lab: `labs/24-gpu/run-h13.sh`, runs 1 and 2 on 2026-12-05, 5/5 checks each.

## Mental model

```text
                      training                                   inference
 shape                one big job, hours to weeks, synchronous   many small requests, milliseconds, independent
 unit of success      steps per hour, time to a trained model    latency per request, availability
 failure              one GPU down → whole job stops, restart    one replica down → others take the traffic
                      from checkpoint (H9, H10)
 scheduling           queues, quotas, gangs, topology (H6, H11)  autoscaling, spreading, load balancing (H16)
 hardware             8-GPU nodes, NVLink, RDMA (H8, H9)          smallest GPU that fits model + KV cache (H15)
 cost                 reserved or committed blocks; spot if       per token; follow demand; scale to zero
                      checkpointed (H8)
 SLO                  goodput, queue wait, restart time           TTFT, time per token, availability, errors
```

## How it actually works

### Workload shape and failure tolerance

A training job is a gang (H6): its value appears only when all its GPUs work together for a long time, and a single
failure stops all of them (H10). So training platforms optimise for **goodput**, the useful share of allocated
GPU-time. They protect it with checkpoints (H9), drain contracts (H10) and placement in one topology domain (H6).

An inference service is a set of independent replicas behind a load balancer. One replica failing costs capacity, not
correctness. Requests can be retried, and capacity follows demand. So inference platforms optimise for **latency at a
target load** and for **cost per token** (H8, H15), and protect them with spreading across failure domains,
autoscaling (H16) and admission control.

### Measured: sharing one GPU

The lab ran a training-like loop (back-to-back FP16 8192×8192 matrix products) and an inference-like service (16
FP16 layers of 2048×2048 at a fixed 100 requests per second), alone and together on the same GPU. Runs 1 and 2:

| | Inference p50 / p99 alone | Inference p50 / p99 shared | Training throughput while shared |
|---|---|---|---|
| Light inference (batch 1) | 1.79 to 2.35 / 3.07 to 3.46 ms | 1.97 to 1.98 / 2.71 to 2.85 ms | 91 to 92% of alone |
| Heavy inference (batch 512) | 3.77 to 3.86 / 4.68 to 4.69 ms | 6.04 to 6.05 / 7.35 to 7.48 ms | 62 to 63% of alone |

Training alone ran at 11.9 to 12.0 steps per second (about 39.5 TFLOPS).

The result is more interesting than "never share". Light inference cost almost nothing: its tail latency was even a
little lower when shared. The likely reason is that the busy GPU stayed at load clocks instead of dropping between
small requests (inferred; H10 measured clock behaviour). Training lost about 8%. Heavy inference, which needs the
GPU for real, had its median latency raised 1.6 times, and training lost 37 to 38%. Interference grows with how much
of the GPU each side needs. This GPU time-slices under Windows' scheduler (H5), so the numbers are platform-specific;
the direction is the point.

### Why separate pools anyway

The measurement shows co-location can be cheap for light work. The reasons for separate pools are mostly elsewhere:

- **Different node shapes.** Training wants 8-GPU NVLink nodes with RDMA; inference wants the smallest GPU that fits.
  One pool is wrong for one of them (H8).
- **Different scaling.** Inference pools scale with traffic, minute to minute. Training pools are sized by reservation
  and fill from queues. One autoscaling policy cannot serve both.
- **Different disruption contracts.** Inference tolerates rolling drains; training needs checkpoint-coordinated drains
  (H10). Node upgrades and driver rollouts follow different schedules.
- **Blast radius and noisy neighbours.** Heavy inference and training slowed each other by a third or more
  (measured). A training job's memory use, or a bad driver on its pool, should not touch serving.
- **Different cost models.** Reserved blocks and spot for training; per-token accounting and scale-to-zero for
  inference.

Safe co-location, by design: give spare training capacity to **low-priority batch inference** (evaluations, offline
scoring), preemptible through Kueue (H11), on the same node shapes. Keep latency-SLO serving apart. Kueue's
documentation lists mixing training and inference (Deployments and StatefulSets as workloads) among its features.

### SLOs (handbook design guidance)

A **training platform's** users care about time to a trained model. Useful SLIs:

| SLI | Example objective |
|---|---|
| Goodput: productive GPU-hours ÷ allocated GPU-hours, per job class | ≥ 90% for production training |
| Queue wait for admission, by priority | p95 < 1 hour for production priority |
| Time to restart after a node failure (detect, reschedule, restore checkpoint) | p95 < 15 minutes |
| Work lost per failure (time since the last checkpoint) | ≤ checkpoint interval from Young's formula (H9) |
| Collective health: NCCL bus bandwidth versus baseline | ≥ 90% of the pool's baseline |

An **inference platform's** users care about each request: time to first token (TTFT), time per output token, error
rate and availability per model endpoint at a stated load, plus cost per million tokens as an efficiency target
(H15, H17).

Both need error budgets (G1, G2). A training platform's budget is spent by failures, preemptions and queueing, not by
HTTP errors.

## Hands-on

```bash
bash labs/24-gpu/run-h13.sh   # NVIDIA GPU, Docker, the PyTorch image; about 3 minutes
```

Exercises:

1. Raise the inference arrival rate to 500 requests per second at batch 1. When does sharing start to hurt?
2. Run the training loop with a smaller matrix (2048) and heavy inference. Which side loses more now?
3. Write the SLO document for a 500-GPU training cluster: SLIs, objectives, error budget policy.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Serving latency jumps during business hours | Training or batch inference on the same GPUs | Separate pools; low priority for batch |
| Training slows when inference traffic peaks | Shared GPUs or nodes | Same; schedule batch inference off-peak |
| Autoscaler fights the training queue | One pool, two scaling policies | Separate node pools with their own autoscaling |
| Driver upgrade breaks serving | Upgraded together with training nodes | Separate rollout waves per pool |
| Training "available" but jobs lose days | No goodput or restart SLO | Measure goodput and restart time |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Separate pools | Isolation, right node shapes, independent scaling | Idle capacity in each pool |
| Shared pool with priorities | Higher utilisation | Interference for heavy work; complex policies |
| Batch inference on spare training capacity | Uses idle GPUs | Preemption; needs Kueue-style priorities |
| One platform team, two products | Shared tooling, clear SLOs | Two sets of runbooks |

## Production and senior notes

- **Name the unit of success.** Training: GPU-hours to a model (goodput). Inference: requests within latency at cost.
  Dashboards follow from that.
- **Share tooling, not pools.** The same Kubernetes, observability and Kueue can serve both; the node pools and
  policies differ.
- **Fill training troughs with preemptible batch inference.** It turns idle reserved GPUs into evaluations.
- **Report goodput.** A training platform that is "up" but loses a day per failure is not meeting its users' needs.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Training and inference must never share a GPU." | Light inference shared almost for free (measured); heavy did not. |
| "A training platform's SLO is uptime." | Users need goodput, queue time and restart time. |
| "Inference needs the biggest GPUs." | It needs the smallest GPU that fits model and KV cache at the target batch. |

## Interview section

### Say it out loud (about 60 seconds)

> Training is one synchronous job that runs for days, where any failure stops everything. So the platform optimises
> goodput, with checkpoints, gang scheduling, topology and drain contracts on 8-GPU NVLink nodes. Inference is many
> independent requests with latency SLOs, so it optimises latency and cost per token with autoscaling and spreading,
> on the smallest GPU that fits. I measured sharing one GPU. A light inference service barely noticed a training job
> and cost it about 8%. A heavy one saw its median latency rise 1.6 times and cost training over a third. So I
> separate pools for node shapes, scaling, disruption contracts and blast radius. I put only preemptible batch
> inference on spare training capacity. A training platform's SLO is goodput, queue wait and time to restart, not
> uptime.

### Fundamental

**Q1. Name three operational differences between training and inference.** Failure tolerance (one failure stops
training; replicas absorb it for inference); scaling (fixed reserved pools against demand-following autoscaling);
hardware (8-GPU interconnected nodes against the smallest GPU that fits).

### Senior

**Q2. Why separate training and inference pools if co-location is sometimes cheap?** Node shapes, autoscaling
policies, disruption and upgrade contracts, and blast radius differ. Heavy inference and training slowed each other
by a third or more in the lab. Co-locate only preemptible batch inference.

### Staff

**Q3. Define the SLOs of a company's training platform.** Goodput per job class, admission wait by priority, restart
time after failure, work lost per failure, and collective bandwidth against baseline. Each has an objective and an
error budget, and dashboards report them per team.

## One-screen cheat sheet

| | |
|---|---|
| Training | gang, days, one failure stops all; goodput; checkpoints, queues, topology; 8-GPU NVLink nodes; reserved/spot |
| Inference | independent requests; latency at load; replicas, autoscaling; smallest GPU that fits; per-token cost |
| Measured sharing | light inference: p99 unchanged, training −8%; heavy: p50 ×1.6, training −37% |
| Separate pools | node shapes, scaling, disruption contracts, blast radius, cost models |
| Co-locate | preemptible batch inference on spare training capacity |
| Training SLIs | goodput, queue wait, restart time, work lost per failure, NCCL bandwidth |
| Inference SLIs | TTFT, time per token, errors, availability, $ per million tokens |

## Self-check

1. Why did light inference's latency barely change when sharing?
2. What would you put on a training platform's front dashboard?

<details markdown="1"><summary>Answers</summary>

1. Its small kernels interleaved between the training kernels, and the busy GPU stayed at load clocks (inferred).
   It needed little of the GPU, so contention was small.
2. Goodput by job class, queue wait by priority, restart time after failures, and recent preemptions and failures by
   reason.

</details>

## Sources

- Kueue documentation: Overview (mixing training and inference). <https://kueue.sigs.k8s.io/docs/overview/>
- Handbook chapters H5, H6, H8 to H11 (measurements referenced above).
- Handbook lab: `labs/24-gpu/run-h13.sh` and `h13_mix.py`, runs 1 and 2 on 2026-12-05 (RTX 4070 Laptop GPU, PyTorch
  2.15 image).
