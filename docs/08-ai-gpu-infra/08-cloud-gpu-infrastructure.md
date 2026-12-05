# H8 Cloud GPU infrastructure: instances, capacity, cost

**Reading time:** 25 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H1](01-gpu-fundamentals.md) (the bandwidth roofline), [K6](../11-system-design/06-gpu-cloud.md)
(designing a GPU cloud; quotas and preemption in GPU-hours).

**Progress**

- [ ] I can choose an instance family for training and for inference, and say why
- [ ] I can list the ways to get GPU capacity and what each guarantees
- [ ] I can decide when spot is viable, with numbers
- [ ] I can compute the cost of a million tokens on a given GPU, and say why the result is a bound

## Why this exists

On a laptop the GPU is just there. In the cloud, the first problem is getting one: GPU capacity is the scarcest
resource most platform teams buy, quotas start low, and on-demand requests for 8-GPU machines can simply fail. The
second problem is that a GPU-hour costs more than a small team's monthly cloud bill for everything else, so the
pricing model matters as much as the architecture. Interviewers ask:

- How do you get capacity at all?
- When is spot viable?
- What does a million tokens cost on a given GPU?

This chapter answers with prices fetched from three public sources on 2026-12-05 and with arithmetic that is
labelled as such. Lab: `labs/24-gpu/run-h8.sh` (no GPU or cloud account needed), runs 1 and 2 on 2026-12-05. Prices
change; the method is the point.

## Mental model

```text
 capacity  ──►  on-demand (if quota and stock)   reservation (paid whether used or not)   time-boxed block   spot (cheap, revocable)
 price     ──►  $ per GPU-hour  ×  hours held (not hours used)
 output    ──►  tokens per second per GPU  ← bounded by memory bandwidth / bytes per token × batch (H1)
 unit cost ──►  $ per million tokens = $ per GPU-hour ÷ (tokens/s × 3,600) × 10^6
```

Three things move the unit cost: the price model, the hardware's bound, and how close the serving stack gets to it.
The cheapest GPU-hour is wasted if the GPU idles, and the most efficient stack is wasted on an on-demand price.

## How it actually works

### Instance families (documentation)

| Need | AWS example | GPU | Notes from the provider's page |
|---|---|---|---|
| Large-scale training, large-model inference | `p5.48xlarge` | 8 × H100, 640 GB HBM3 | 192 vCPUs, 2 TiB memory, 3,200 Gbps EFA with GPUDirect RDMA, 900 GB/s NVSwitch |
| The same with more memory | `p5e.48xlarge`, `p5en.48xlarge` | 8 × H200, 1,128 GB HBM3e | Same network and NVSwitch |
| A single H100 | `p5.4xlarge` | 1 × H100, 80 GB | 100 Gbps EFA, no GPUDirect RDMA |
| Cost-efficient inference, fine-tuning | `g6e` | up to 8 × L40S, 48 GB each | 400 Gbps networking |
| Small-model inference, graphics | `g6` | up to 8 × L4, 24 GB each | Fractional sizes down to 1/8 of an L4 (3 GB) |

Azure's equivalent of `p5.48xlarge` is `Standard_ND96isr_H100_v5` (8 × H100). The rule of thumb behind the table:
training needs many GPUs with fast links between them (NVSwitch inside the node, RDMA between nodes, H9), so it
lives on the largest instances. Inference needs enough memory for the model and its KV cache (H15) and is priced per
token, so it lives on the smallest GPU that fits. Fractional and single-GPU sizes exist for exactly that.

### Getting capacity (documentation)

| Way | What you get | Catch |
|---|---|---|
| On-demand | A GPU now, if the region has stock and your quota allows | AWS counts On-Demand quotas in vCPUs per region; a `p5.48xlarge` is 192 vCPUs. Request increases in advance; stock is not guaranteed |
| Reservation / commitment | Capacity or a discount for 1 to 3 years (Azure: 1-, 3- and 5-year terms listed) | Paid whether used or not |
| Time-boxed blocks (AWS Capacity Blocks for ML) | A reserved block of instances for days or weeks, booked up to 8 weeks ahead; up to 64 instances per block, 256 across blocks | Price set by supply and demand, paid up front |
| Spot | Unused capacity at a discount | Revocable: AWS gives a 2-minute notice (EventBridge and instance metadata, best effort, check every 5 s); Azure up to 30 seconds through Scheduled Events, best effort, no SLA; Google Cloud can preempt at any time |

Google Cloud's equivalents are reservations, committed use discounts and Spot VMs (discounts of up to 91% on many
machine types and GPUs, per its pricing page). The practical answer to "how do you get capacity at all": reserve the
baseline you will use (commitments or blocks), burst on on-demand where stock exists, and run fault-tolerant work on
spot, with quota requests filed long before the launch date.

### Measured: what a GPU-hour costs (fetched 2026-12-05)

Fetched by the lab from the Azure Retail Prices API, the AWS Capacity Blocks pricing page and the AWS Spot Instance
Advisor data (identical in runs 1 and 2):

| Offer | Per 8-GPU VM per hour | Per H100 GPU-hour |
|---|---|---|
| Azure ND H100 v5, East US, pay as you go | $98.32 | $12.29 |
| Azure, 1-year reservation ($551,221 per year) | $62.92 (computed) | $7.87 |
| Azure, 3-year reservation ($1,134,310 per 3 years) | $43.16 (computed) | $5.40 |
| Azure, spot | $18.17 | $2.27 |
| AWS `p5.48xlarge` Capacity Block, US East (N. Virginia) | $47.757 | $5.97 |

Against Azure's pay-as-you-go price, the 1-year reservation is 36% off, 3 years 56% off, spot 82% off. AWS Capacity
Blocks for `p6-b200.48xlarge` (8 × B200) cost $14.21 per GPU-hour. The AWS Spot Instance Advisor (us-east-1, Linux)
listed savings against on-demand and an interruption frequency band:

| Instance | Savings | Interruption frequency |
|---|---|---|
| `p5.48xlarge` | 57% | <5% |
| `p5en.48xlarge` | 67% | <5% |
| `p6-b200.48xlarge` | 79% | 10-15% |
| `p4d.24xlarge` | 56% | 15-20% |
| `g6e.xlarge`, `g6.xlarge` | 50%, 49% | >20% |

AWS on-demand prices are published as very large bulk files; the lab does not fetch them, so the Advisor's savings
are shown as published. Note that a price is not a promise of stock: none of these numbers says an 8-GPU spot VM is
available when you ask.

### Computed: what a million tokens costs

Generating one token at batch 1 reads every weight once (H1), so tokens per second ≤ memory bandwidth ÷ model bytes.
A batch of B sequences shares that read, so the bound grows B times until compute becomes the limit (2 FLOPs per
parameter per token). Measured in H1, a decode simulation on the lab GPU reached 97% of this bound. Real serving gets
less: it also reads the KV cache, runs attention and schedules requests (H15).

With an H100 SXM (3.35 TB/s, about 989 dense FP16 TFLOPS, NVIDIA datasheet) and the AWS Capacity Block price of
$5.97 per GPU-hour, computed by `h8_cost.py`:

| Model | Batch | Upper bound, tokens/s | $ per million tokens | at Azure spot ($2.27) |
|---|---|---|---|---|
| 8B, FP16, 1 GPU | 1 | 209 | 7.92 | 3.01 |
| 8B, FP16, 1 GPU | 64 | 13,400 | 0.124 | 0.047 |
| 8B, FP16, 1 GPU | 256 | 53,600 | 0.031 | 0.012 |
| 8B, FP8, 1 GPU | 1 | 419 | 3.96 | 1.51 |
| 70B, FP16, 8 GPUs | 1 | 191 | 69.30 | 26.37 |
| 70B, FP16, 8 GPUs | 64 | 12,251 | 1.08 | 0.41 |

Three lessons, all from arithmetic. **Batching dominates**: batch 64 is 64 times cheaper per token than batch 1 on
the same GPU-hour. **Bytes per parameter matter**: FP8 halves the bytes read and the cost. **Price model is the
smaller lever**: spot cuts the cost 2.6 times, batching 64 times. Treat every number here as a floor. The real cost
is this bound divided by the serving stack's efficiency, and by the fraction of the hour the GPU is busy.

### Computed: when spot is viable

If a job checkpoints every C hours and needs R hours to restart, each interruption loses about C/2 + R hours, so the
useful fraction of paid time is 1 − λ(C/2 + R) for λ interruptions per job-hour. Spot is cheaper while its price
divided by that fraction stays below the alternative. With Azure's spot at 18.5% of pay-as-you-go:

| Checkpoint every | Restart | Break-even interruptions per job-hour | per node-hour, 16-node job | per node-hour, 128-node job |
|---|---|---|---|---|
| 0.5 h | 0.25 h | 1.63 | 0.102 | 0.013 |
| 1 h | 0.25 h | 1.09 | 0.068 | 0.0085 |
| 4 h | 0.5 h | 0.33 | 0.020 | 0.0025 |

A single-node job with hourly checkpoints is still cheaper on spot even when interrupted about once an hour. A
synchronous 128-node job stops when any node is interrupted, so it tolerates only one interruption per node every
118 hours. Spot is viable for inference replicas, batch work, single-node fine-tuning and checkpointed jobs on few
nodes. It is a poor fit for large synchronous training, and for anything that cannot get 8-GPU spot capacity in the
first place.

## Hands-on

```bash
bash labs/24-gpu/run-h8.sh   # internet only; about 30 seconds
```

Exercises:

1. Change the Azure query in `run-h8.sh` to another region and compare spot discounts.
2. Add a 405B FP8 model on 8 GPUs to `h8_cost.py`. Does it fit in 640 GB with room for a KV cache?
3. Use H1's measured RTX 4070 bandwidth (245 GB/s) to compute the bound for a 1B FP16 model on that GPU. Then
   compare it with H15's measured throughput.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| `InsufficientInstanceCapacity` or a similar stock error | Region or zone out of that instance type | Other zones or regions, reservations, Capacity Blocks |
| Launch fails on a quota error | vCPU quota for the family too low | File increases weeks ahead; one `p5.48xlarge` is 192 vCPUs |
| GPU bill high, tokens low | Low batch or idle GPUs | Measure tokens per GPU-hour; batch (H15), scale to zero (H16) |
| Spot training never finishes | Interruptions above break-even for the job size | Fewer nodes, more frequent checkpoints, reserved capacity |
| Reservation unused | Commitment sized for a peak | Size reservations to the baseline; burst elsewhere |

## Trade-offs and alternatives

| Option | Gains | Costs |
|---|---|---|
| On-demand | Flexible | Highest price; stock not guaranteed |
| Long reservations | 36 to 56% off (Azure, fetched) | Paid when idle; locked to a generation |
| Capacity Blocks | Guaranteed block for days or weeks | Supply-and-demand pricing, upfront payment, booking ahead |
| Spot | 49 to 82% off (fetched) | Interruptions; scarce for large GPU types |
| Smaller GPUs for inference | Lower price per hour, fractional sizes | Memory limits model size and batch |

## Production and senior notes

- **Own a capacity plan, not just a budget.** Baseline on commitments, bursts on blocks or on-demand, tolerant work on
  spot, and quota requests filed with the plan.
- **Report cost per unit of output.** Dollars per million tokens or per training step. Dollars per hour hides batching
  and idle time.
- **Keep the GPU busy before you shop for discounts.** Batching moved the computed cost 64 times; spot moved it
  2.6 times.
- **Price checkpoints in.** Checkpoint frequency decides whether spot or preemptible capacity pays (here and in K6).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "On-demand means available." | It means billed by the hour if stock exists; quotas and stock both gate it. |
| "Spot is always worth it for GPUs." | A 128-node synchronous job breaks even at one interruption per node every ~118 hours (computed). |
| "Cost per token is a property of the GPU." | It depends on batch, precision and utilisation as much as on price. |
| "A reservation is a discount." | It is a commitment; the discount needs utilisation. |

## Interview section

### Say it out loud (about 60 seconds)

> GPU capacity comes four ways: on-demand if stock and quota allow, reservations and commitments, time-boxed blocks
> like AWS Capacity Blocks, and spot. On the day I checked, an Azure 8×H100 VM was $12.29 per GPU-hour pay-as-you-go,
> $5.40 on a 3-year reservation and $2.27 on spot; an AWS P5 Capacity Block was $5.97. Cost per million tokens is
> price per GPU-hour divided by tokens per hour. For decode, tokens per second are bounded by memory bandwidth over
> model bytes, times batch. An 8B FP16 model on an H100 tops out around 209 tokens/s at batch 1, which is $7.92 per
> million at $5.97 an hour, and about 12 cents at batch 64. So batching moves cost far more than discounts. Spot fits
> work that checkpoints and runs on few nodes. A 128-node synchronous job breaks even at one interruption per node
> every hundred-odd hours.

### Fundamental

**Q1. How do you compute cost per million tokens?** Dollars per GPU-hour times GPUs, divided by tokens per second
times 3,600, times a million. Get tokens per second from measurement, bounded above by bandwidth ÷ bytes per token ×
batch.

### Senior

**Q2. When is spot viable for training?** When the expected lost work, interruptions × (half the checkpoint interval
plus restart time), leaves spot cheaper than the alternative. Interruptions multiply with node count for synchronous
jobs, so spot suits small or elastic jobs and frequent checkpoints.

**Q3. How do you get 64 H100s for a two-week run starting next month?** Book a time-boxed block (AWS Capacity Blocks
take up to 8 weeks' notice) or use reserved capacity. Raise quotas now, and plan a fallback in another region.

### Staff

**Q4. Design the GPU purchasing strategy for a company spending most of its cloud budget on inference.** Measure
tokens per GPU-hour per model and the utilisation curve. Commit to the 24-hour baseline, serve peaks on on-demand or
blocks, and put batch inference and evaluations on spot. Choose the smallest GPU that fits each model with a
reasonable batch, and quantise where quality allows. Report dollars per million tokens per service, and review
commitments against measured utilisation each quarter.

## One-screen cheat sheet

| | |
|---|---|
| Families | training: 8-GPU with NVSwitch + RDMA (P5/H100, P5e/P5en/H200); inference: smallest GPU that fits (G6e/L40S, G6/L4) |
| Capacity | on-demand (quota in vCPUs, stock) · reservations · Capacity Blocks (≤ 8 weeks ahead) · spot (AWS 2 min, Azure ≤ 30 s notice) |
| Fetched 2026-12-05 | Azure 8×H100: $12.29 / $7.87 (1y) / $5.40 (3y) / $2.27 (spot) per GPU-h; AWS P5 block $5.97 |
| $/M tokens | $/GPU-h × GPUs ÷ (tok/s × 3,600) × 10^6 |
| Bound | tok/s ≤ batch × bandwidth ÷ model bytes (until compute-bound) |
| Example | 8B FP16 on H100: 209 tok/s → $7.92/M at batch 1; $0.12/M at batch 64 (computed) |
| Spot break-even | λ = (1 − spot/on-demand) ÷ (C/2 + R), divided by node count for synchronous jobs |

## Self-check

1. Why does batching change cost per token so much more than spot does?
2. A team wants spot for a 64-node training run with 4-hour checkpoints. What do you tell them?

<details markdown="1"><summary>Answers</summary>

1. In the memory-bound regime a batch shares one read of the weights, so tokens per GPU-hour grow almost linearly
   with batch (64 times at batch 64), while spot changes only the price (2.6 times here).
2. With 4-hour checkpoints and half an hour to restart, break-even is about 0.33 interruptions per job-hour, or one
   per node every ~190 hours at 64 nodes. Checkpoint more often, shrink the job, or use reserved capacity.

</details>

## Sources

- AWS: Amazon EC2 P5 instances (P5, P5e, P5en specifications). <https://aws.amazon.com/ec2/instance-types/p5/>
- AWS: Amazon EC2 G6 and G6e instances. <https://aws.amazon.com/ec2/instance-types/g6/>,
  <https://aws.amazon.com/ec2/instance-types/g6e/>
- AWS: EC2 Capacity Blocks for ML (user guide) and pricing.
  <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-capacity-blocks.html>,
  <https://aws.amazon.com/ec2/capacityblocks/pricing/>
- AWS: Spot Instance interruption notices. <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html>
- AWS: Amazon EC2 service quotas. <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-resource-limits.html>
- AWS: Spot Instance Advisor data. <https://spot-bid-advisor.s3.amazonaws.com/spot-advisor-data.json>
- Microsoft: Azure Retail Prices API (`Standard_ND96isr_H100_v5`, eastus).
  <https://learn.microsoft.com/en-us/rest/api/cost-management/retail-prices/azure-retail-prices>
- Microsoft: Use Azure Spot Virtual Machines. <https://learn.microsoft.com/en-us/azure/virtual-machines/spot-vms>
- Google Cloud: Spot VMs; GPU pricing. <https://cloud.google.com/compute/docs/instances/spot>,
  <https://cloud.google.com/compute/gpus-pricing>
- NVIDIA H100 datasheet figures as used in H1 (3.35 TB/s; 1,979 TFLOPS FP16 with sparsity).
- Handbook lab: `labs/24-gpu/run-h8.sh` and `h8_cost.py`, runs 1 and 2 on 2026-12-05.
