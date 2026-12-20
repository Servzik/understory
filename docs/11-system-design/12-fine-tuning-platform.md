# K12 Design: a fine-tuning API platform

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-20
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [K6](06-gpu-cloud.md) (sharing GPUs between teams);
[K9](09-rate-limiter-api-gateway.md) (gateway and limits); [H21](../08-ai-gpu-infra/21-training-slos-fine-tuning.md) (LoRA
and training SLOs); [K11](11-reliable-distributed-training.md) (recovery).

**Progress**

- [ ] I can run prompt SD-32 ("customers fine-tune models on our GPUs through an API") in 45 minutes
- [ ] I can explain why LoRA lets many customers share one set of GPUs
- [ ] I can design job submission so that a retry never starts a second job
- [ ] I can protect ordinary tenants from a greedy one, with numbers
- [ ] I can name what must never cross a tenant boundary, and where it could

## Why this exists

This is the multi-tenant platform question with expensive hardware behind it. It brings together an API, a queue, a
scheduler, long-running work, private data and a bill. One public example is Thinking Machines' Tinker, whose
documentation describes its interface and some of its internals; this chapter uses those published facts as a reference point,
marks them, and designs the rest itself. It works prompt SD-32 of the [design bank](../interview-bank/system-design.md).

## Mental model

```text
 control plane   accounts, jobs, quotas, billing, checkpoints' metadata       must be correct; small
 data plane      GPU pools that hold a base model and run steps               must be busy; expensive
 storage         datasets, adapters, checkpoints                              must be private; large

 two kinds of API:
   job API     "fine-tune this model on this file"          hours; we own the loop
   step API    "run forward and backward on this batch"     seconds; the customer owns the loop
```

## How it actually works

### The lab

`labs/21-system-design/run-k11.sh` also runs `k12sim.py`: tenants' training loops share a pool that works in cycles of
4 seconds with room for 100 units of work each. Each tenant submits a batch of 5 to 20 units, waits for the result, takes
about 3 seconds to prepare the next, and repeats. The sizes are assumptions; the comparisons are the result (simulated, two
identical runs on 2026-12-20).

### Clarify (minutes 0-5)

- **Who owns the training loop?** A job API is simpler for customers. A step API allows reinforcement learning and custom losses.
- **LoRA only, or full fine-tuning?** This decides whether customers can share GPUs.
- **Which base models, and how large?** One popular model or fifty rarely used ones?
- **Customers**: researchers with small experiments, or companies with strict data rules?
- **What do they get back?** Weights to download, an endpoint, or both?

Assume LoRA on a handful of large base models, 2,000 customers, both APIs, downloads allowed.

### Numbers (minutes 5-10)

```text
a tenant alone on a pool    4% busy in the lab: one small batch per cycle, then thinking time
adapters                    small: H21 measured a LoRA checkpoint 24 times smaller than the full one
what that means             the base model is loaded once; an adapter is a small thing to swap
checkpoint storage          2,000 customers x 50 checkpoints x 500 MB (assumed) = 50 TB: cheap next to GPUs,
                            but only if checkpoints expire
```

The important number is the first. Dedicated GPUs per customer would mean paying for 25 times the capacity in use.

### Interface (minutes 10-15)

```text
POST /v1/jobs              Idempotency-Key: 5f1c...   {model, dataset, method: lora, rank, epochs, limits}
  202 {id, status: queued}                            the same key again returns the same job
GET  /v1/jobs/{id}         queued | running | recovering | succeeded | failed {cause, message} | cancelled
POST /v1/jobs/{id}/cancel
GET  /v1/jobs/{id}/events  loss, step, checkpoints, restarts

POST /v1/sessions          a live adapter on a base model
POST /v1/sessions/{id}/steps   {seq: 41, batch, loss} -> 202 {future}      run in order; a repeated seq is not run twice
POST /v1/sessions/{id}/checkpoints {ttl}
```

`failed` carries a **cause** that says whose problem it is: invalid input, the customer's code, or ours. H21 shows why this field decides
whether your SLO means anything. Steps are asynchronous because a customer who waits for each answer wastes cycles, as the lab shows.

### High-level design (minutes 15-27)

```text
 customer SDK
     |
 API gateway        authentication, per-tenant rate limits, request size limits (K9)
     |
 control plane      validate (model, rank, dataset format, quota) BEFORE queueing
     |              job store: one row per job, state machine, idempotency key unique per tenant
     |              outbox -> events
     v
 scheduler          quota and fair share per tenant; places sessions on pools by base model
     |
     v
 GPU pools          one per base model: frozen weights loaded once, many adapters in memory
     |              each cycle: take batches fairly from waiting tenants, forward and backward, optimiser step
     |              workers: a gang; a failure restarts the pool (K11)
     v
 storage            datasets | adapters + optimiser state | audit log         encrypted, one prefix and key per tenant
     |
 serving            adapters loaded next to the base model (H14, H15)

 alongside: metering (units of work per tenant), telemetry, status page
```

Tinker's documentation describes the same shape for its step API. A training client is assigned to a *worker pool*; the pool works in
lock-step *clock cycles*; each cycle can contain work for several LoRA models, often from different users; and LoRA,
not full fine-tuning, is what it offers (documentation, read 2026-12-20). The rest of the diagram is this chapter's design, not a claim about
any company's system.

### Deep dive 1: sharing a pool (simulated)

| Pool used by | Busy | Steps per tenant and hour | Wait for a step, p50 / p95 |
|---|---|---|---|
| 1 tenant | 4% | 382 | 6.6 / 7.9 s |
| 8 tenants | 48% | 381 | 6.6 / 7.9 s |
| 8 tenants, next batch sent early | 90% | 720 | 8.0 / 12.0 s |
| 16 tenants | 87% | 363 | 7.0 / 9.2 s |
| 32 tenants | 93% | 212 | 14.3 / 16.0 s |

- **Eight tenants were as fast as one, on the same GPUs.** The pool's free room was the resource.
- **A tenant that waits for each answer misses cycles.** Sending the next batch before the last one returns almost doubled
  the steps. Build this into the SDK instead of explaining it in a document. Tinker's documentation gives its users the same advice.
- **At 32 the pool is full** and everyone slows down together. Use the waiting time as the signal to add a pool; being busy is
  the goal, not a problem.

### Deep dive 2: the greedy tenant (simulated)

One customer keeps 2,000 units queued, next to eight ordinary ones:

| Order of service | Ordinary tenants' p95 wait | Steps per hour | Greedy tenant's share |
|---|---|---|---|
| No greedy tenant | 7.9 s | 381 | 0 |
| First come, first served | 87.9 s | 40 | 95% |
| One batch per tenant in turn | 7.9 s | 379 | 48% |

Taking turns gave the ordinary tenants their normal service back. The greedy one still got all the room they left, and the pool stayed 92% busy. So
fairness here cost nothing. Add a limit on queued work per tenant, so that the queue itself stays small, and answer 429 beyond it.
Rate limits at the gateway do not solve this: they count requests, not GPU time.

### Deep dive 3: submission and recovery

**Submitting.** The customer's connection drops after we accept the job. Their SDK retries. Without protection they get, and
pay for, two jobs. The idempotency key is stored in the same transaction as the job row, unique per tenant, so a
repeat returns the first job (K2 measured the pattern). An outbox row in that transaction tells the scheduler, so a job
cannot exist without being scheduled (A19).

**State.** The job row is the truth and changes only along allowed paths. A controller compares it with what runs and repairs
the difference, like any Kubernetes controller. If the controller dies, running work continues.

**Recovery.** A pool failure now hits every tenant on it. So save adapter and optimiser state for all sessions often; they are small. After
a restart, restore the adapters and replay the steps since the last save. Steps have sequence numbers, so a step is never applied twice.
Customers see a slow step and `recovering`, not an error. Tinker's documentation makes a similar promise, that hardware failures are handled
transparently, and advises customers against adding their own timeouts and retries on top: they add load when the system is
slowest.

### Deep dive 4: isolation

| Boundary | Risk | Control |
|---|---|---|
| Control plane | Guessing another tenant's job ID | Check ownership on every read, in one place; random IDs |
| Batch in a shared cycle | Mixing gradients or outputs between adapters | Tests that run two tenants together and compare bit for bit with each one alone |
| Custom code | The customer's loss function or data loader runs on our machines | Let it run on their side (step API), or in a sandbox without network and secrets |
| Checkpoints | One bucket, one wrong path | Prefix and key per tenant; credentials limited to the prefix; short-lived download links |
| Logs and traces | Training text in our logs | Log sizes and IDs, never content |
| GPU memory | Data left from an earlier job | Restart the process and clear memory between tenants that must not share |
| Timing | A tenant can notice load | Accept it for most; sell dedicated pools to customers who cannot |

Offer two tiers: shared pools, and dedicated ones that cost more. Some customers will need the second because of a contract, whatever
the technology can do.

### Failure analysis (minutes 37-42)

```text
 API down                   running jobs continue; submissions fail: SDK retries with the same key
 scheduler down             nothing new starts; queue latency burns the SLO, nothing is lost
 a worker dies              the pool restarts from saved adapters: every tenant on it waits minutes
 bad batch crashes a pool   one tenant hurts all: validate sizes first; after a second crash, quarantine that session
 checkpoint storage down    training continues to a limit, then pauses: do not run for hours without a saved state
 object store full          expiry not set: default lifetime on every checkpoint, warn before deleting
 billing pipeline late      bills are late, not wrong: meter from the durable log, idempotent by cycle ID
 one region down            checkpoints replicated for customers who pay for it; others wait. Say so in the contract
```

### Operations (minutes 42-45)

SLOs per customer journey: submission succeeds (99.9%), a valid job starts within its class's target, a valid job finishes
without a failure of ours, a step completes within a target (H21). Watch waiting time per tenant, pool use, adapters per pool, age of the last save, and
failures by cause. The status page lives outside the platform. Runbooks: quarantine a session, drain a pool, rotate a tenant's key, tell affected
customers. During an incident, "which tenants were on that pool?" must be one query.

## Hands-on

```bash
bash labs/21-system-design/run-k11.sh   # K11 and K12 simulations; a few seconds
```

Exercises:

1. Give one tenant a batch of 100 units. What happens to the others under each order of service?
2. Add a cap of 200 queued units per tenant to the first-come policy. Is it as good as taking turns?
3. Write the SQL for an idempotent `POST /v1/jobs`, including the case where the same key arrives with different content.

## How it breaks and how to debug it

| Symptom | Likely cause | First check |
|---|---|---|
| Everybody's steps are slow | Pool full, or one tenant ahead of all | Queued work per tenant |
| One customer is slow, the pool has room | Their loop waits for each answer | Gaps between their steps |
| Two jobs, one click | No idempotency key, or a new key per retry | SDK version; keys of the two requests |
| Jobs queued for hours with free GPUs | Wrong base model loaded; quota; fragmentation | Reason for not being admitted |
| Success rate falls after a release of the SDK | Invalid configurations counted as our failures | Failures by cause (H21) |
| Pool restarts again and again | One session's batch crashes it | The session present in every crash |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Shared pools with LoRA | Many times the use of each GPU | Shared failures, harder isolation |
| A pod and GPUs per job | Simple isolation; any method | Idle GPUs, cold starts, a minimum size per customer |
| Step API | Flexible; customer code stays with the customer | Network round trips; misses cycles if used naively |
| Job API | Easy to use and to batch | Only the loops we support |
| Fairness by turns | Small tenants protected | A large job is slower than it could be |
| Fairness by money spent | Matches incentives | Small customers may starve: keep a floor |

## Production concerns

- **Abuse**: free tiers with GPUs attract it. Require a verified payment method or a small limit.
- **Base model licences** and the customer's rights in the result belong in the API: refuse what is not allowed.
- **Deletion**: a customer who deletes data expects the checkpoints made from it to go too. Record where each came from.
- **Upgrades**: a new kernel or library can change results slightly. Pin the version per session and announce changes.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Every customer needs their own GPUs." | Alone, a tenant kept the pool 4% busy (simulated). |
| "Rate limiting gives fairness." | It counts requests. Order of service decides who gets the GPU. |
| "A queue at 90% use is a problem." | Here it is the aim; look at waiting time. |
| "Retries are the customer's business." | Without an idempotency key, your API turns them into double jobs. |

## Interview section

### Say it out loud (about 60 seconds)

> I'd split it into a small, correct control plane and a busy data plane. The choice that shapes everything is LoRA: the
> base model is frozen, so I load it once and many customers' small adapters train on the same GPUs. In my simulation one
> customer kept a pool 4% busy, and eight shared it with the same step time. The pool works in cycles and picks batches
> fairly, one per customer in turn, because with first come, first served a greedy one pushed everybody's wait from 8
> seconds to 88. Submission is idempotent, so a retry never starts a second job. Each failure has a cause: their input, their
> code, or us. If a worker dies, I restore all adapters from frequent small checkpoints and replay numbered steps.
> For isolation I keep customer code off our machines, use a prefix and key per tenant, and sell dedicated pools to those who need them.

### Fundamental

**Q1. Why does LoRA suit a multi-tenant service?** The large base weights do not change, so all tenants share one copy. Each
tenant's trainable part is small to hold, save and swap.

### Senior

**Q2. How do you make job submission safe to retry?** The client sends an idempotency key. The server stores it, unique per
tenant, in the same transaction as the job. A repeat returns the existing job. The same key with different content is an error.

**Q3. One customer submits 50,000 steps and others complain.** Check queued work per tenant, then change the order to one batch
per tenant in turn. Cap queued work per tenant and answer 429 beyond the cap. Offer the customer a dedicated pool.

### Staff

**Q4. Security asks for proof that tenants cannot affect each other on a shared pool. What do you offer?** Separate the claims. Data
in storage: per-tenant credentials and keys, with access logs. Computation: a test in every release that trains two tenants together
and compares the weights with each trained alone. Availability: they do share failures, and I would write that down. For customers who cannot
accept that, dedicated pools. I would not claim that timing reveals nothing.

## One-screen cheat sheet

| | |
|---|---|
| Split | control plane (correct) / GPU pools (busy) / storage (private) |
| Why sharing works | frozen base once, small adapters |
| Use | 1 tenant 4%, 8 tenants 48%, sending early 90% (simulated) |
| Fairness | by turns: p95 7.9 s; first come: 87.9 s |
| Submission | idempotency key in the job's transaction; outbox |
| Failure cause | invalid / customer / platform |
| Recovery | save adapters often; numbered steps; replay |
| Scale on | waiting time, not use |
| Isolation | customer code stays outside; prefix + key per tenant; joint-run test |

## Self-check

1. Why did eight tenants get the same step time as one?
2. Why is a gateway rate limit not enough against a greedy tenant?
3. What makes replaying steps after a failure safe?

<details markdown="1"><summary>Answers</summary>

1. The cycle takes the same time whether it is full or nearly empty. The others used room that was free.
2. A few large requests can hold the GPU for a long time. Fairness has to be decided where GPU time is given out.
3. Each step has a sequence number and the restored state knows the last one applied, so no step is applied twice.

</details>

## Sources

- Thinking Machines: Tinker documentation, read 2026-12-20: overview and division of responsibilities; clock cycles and
  pipelining; avoiding client-side timeouts and retries; checkpoints and expiry; data model and permissions.
  <https://tinker-docs.thinkingmachines.ai/tinker/>,
  <https://tinker-docs.thinkingmachines.ai/tinker/under-the-hood/>,
  <https://tinker-docs.thinkingmachines.ai/tinker/data-model/>
- E. Hu et al.: LoRA: Low-Rank Adaptation of Large Language Models. <https://arxiv.org/abs/2106.09685>
- Handbook lab: `labs/21-system-design/run-k11.sh` (`k12sim.py`), 2026-12-20.
