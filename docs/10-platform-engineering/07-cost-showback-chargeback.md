# J7 Cost showback and chargeback

**Reading time:** 20 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [J4](04-multi-tenant-cluster-design.md) (requests, limits, QoS);
[C9](../03-kubernetes/09-resources.md).

**Progress**

- [ ] I can allocate a shared cluster's cost to teams, and say what each allocation model rewards
- [ ] I can say how to handle idle capacity and platform overhead
- [ ] I can build a unit-cost view (cost per request, per customer, per deploy)
- [ ] I can choose between showback and chargeback

## Why this exists

A shared cluster has one bill and many teams. Without allocation, nobody owns the cost; with the wrong
allocation, teams are rewarded for the wrong behaviour. Interviews ask *how do you allocate idle capacity?*
and *showback or chargeback?* This chapter measures three tenants' requests and usage on a shared node and
allocates an **assumed** node price several ways. Lab: `labs/23-platform/run-j7.sh` (inputs measured, costs
computed), 2026-12-02, two runs within a cent of each other.

## Mental model

```text
 asset cost      what the node costs, whether used or not (OpenCost: workload costs + idle costs = asset costs)
 allocation      by requests (what you reserved) · by usage (what you used) · by max(request, usage)
 idle            capacity nobody reserved or used: spread, charge to the platform, or show separately
 overhead        system pods, control plane, monitoring: platform cost, shown as its own line
 showback        show each team its cost; chargeback = bill it to their budget
 unit cost       cost / business unit (request, order, customer): the number that drives decisions
```

## How it actually works

### Allocation models (documentation)

The OpenCost specification distinguishes resource allocation costs (paid for provisioned capacity whether used
or not) from usage costs, says workload costs should be understood as `max(request, usage)` for resources such
as CPU and memory, and defines asset costs as workload costs plus idle costs.

### Three tenants, one node (measured inputs, computed costs)

The kind node was pinned to 4 cores; metrics-server sampled usage six times over a minute. Prices are
assumptions for the arithmetic only: $0.030 per vCPU-hour and $0.004 per GiB-hour, 730 hours a month, which
prices the node (4 vCPU, 15.5 GiB allocatable) at $132.77 a month.

| Team | Habit | CPU requested | CPU used | By requests | By usage | By max(request, usage) |
|---|---|---|---|---|---|---|
| burst | BestEffort, no requests, two busy pods | 0.00 | 2.00 | **$0.00** | $43.76 | $43.76 |
| reserve | asks for 2 CPUs, idles | 2.00 | 0.00 | $49.64 | **$0.00** | $49.64 |
| tight | asks for what it uses | 0.40 | 0.40 | $9.12 | $8.76 | $9.12 |
| platform (kube-system) | control plane, metrics-server | 1.05 | 0.06 | $24.39 | $2.68 | $24.39 |
| **Idle** (node cost minus allocated) | | | | $49.61 (37%) | $77.57 (58%) | **$5.85 (4%)** |

What each model rewards:

- **By requests**, `burst` used half the node and paid nothing. Teams learn to drop requests, which is also the
  QoS class J4 showed hurting its neighbours.
- **By usage**, `reserve` paid nothing for two cores no one else could be scheduled into. Teams learn to
  over-request "just in case".
- **By max(request, usage)** both pay for what they took from the node, the idle remainder shrank to 4%, and
  `tight` paid least per useful CPU. This is the OpenCost rule, and it rewards right-sizing.

Spreading the remaining idle in proportion to each team's allocation gave `burst` $45.78, `reserve` $51.93,
`tight` $9.55 and the platform $25.52.

### A lab finding: capacity has to be real

The node reported `allocatable cpu: 32`, the host's cores, although it was pinned to 4. A tool that priced the
node from the reported allocatable CPU would have priced it at $745.97 instead of $132.77 a month, and shown
most of it as idle. Allocation is only as good as its inputs: node prices from the bill, capacity as the
workloads actually see it.

### Idle and overhead (practice)

| Approach | Effect |
|---|---|
| Spread idle in proportion to each team's allocation | Everyone pays the full bill; no one sees idle as a lever |
| Charge idle to the platform team | The platform owns utilisation (bin-packing, autoscaling, node sizes) |
| Show idle as its own line | Visible, owned by the platform, not billed to teams |

Platform overhead (control plane, logging, monitoring, the platform's own pods: $24.39 by max in the lab) is
usually shown as a platform line or spread by a published rule. The rule matters less than keeping it stable
and written down.

### Unit cost (practice)

Absolute cost grows with success, so it is a poor signal on its own. Divide by a business unit, such as cost
per 1,000 requests, per order, per active customer or per deploy, and track it per service. A falling unit cost
with rising total cost is good news; a rising unit cost is the conversation worth having.

### Showback or chargeback? (practice)

| | Showback | Chargeback |
|---|---|---|
| What happens | Teams see their cost | Cost moves to teams' budgets |
| When it fits | Early, while data and rules are new; cultures that respond to visibility | Mature allocation everyone trusts; business units with P&L |
| Risks | Ignored if nobody owns it | Disputes over rules; incentives to game them (requests or usage) |

Start with showback using `max(request, usage)`, show idle and overhead as platform lines, publish the rules,
and move to chargeback only when teams trust the numbers. The CNCF maturity model also mentions chargeback as a
way to reflect platforms' impact at higher investment maturity (J1).

## Hands-on

```bash
bash labs/23-platform/run-j7.sh        # about 4 minutes; Docker, kind, kubectl, helm; KEEP=1 keeps j7
```

Exercises:

1. Give `burst` requests of 1 CPU per pod and rerun. Who pays what under each model?
2. Change `j7/showback.py` to charge idle to the platform line. How do the team bills change?
3. Add memory-heavy pods and see how the CPU-to-memory price ratio shifts the allocation.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Heavy users pay nothing | Allocation by requests with BestEffort pods | `max(request, usage)`; default requests (LimitRange) |
| Teams over-request | Allocation by usage hides reserved idle | `max(request, usage)` |
| Idle looks huge | Capacity read from the wrong source (lab: 32 reported, 4 real) | Price from the bill and real capacity |
| Disputes every month | Rules unclear or changing | Published, stable rules; showback before chargeback |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| By requests | Simple; matches scheduling | Free riders without requests |
| By usage | "Pay for what you use" | Rewards over-requesting |
| max(request, usage) | Charges what each team took from the node | Slightly harder to explain |
| Node pools per team | Exact cost per team | Lower utilisation |

## Production and senior notes

- **Label everything with an owner** (namespace and pod labels), or allocation becomes guesswork.
- **Reconcile with the bill monthly**: allocated plus idle plus overhead must equal the invoice.
- **Pair cost with efficiency actions**: right-sizing recommendations, autoscaling, commitments.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Allocate by usage, it's fairest." | `reserve` paid nothing for two reserved cores (computed). |
| "Requests are what teams pay for." | `burst` used two cores and paid nothing (computed). |
| "Idle is waste to eliminate entirely." | Some headroom is deliberate; make it visible and owned. |

## Interview section

### Say it out loud (about 60 seconds)

> I allocate by max of request and usage, the OpenCost rule. In a lab with an assumed price, a BestEffort team
> using two cores paid nothing by requests, and a team reserving two idle cores paid nothing by usage; by max,
> both paid, and idle fell from 37 or 58 percent of the node to 4. Idle and platform overhead are platform lines,
> visible and owned, not hidden in team bills. I start with showback, published rules and unit costs per
> service, and move to chargeback when teams trust the numbers. And I check the inputs: the node reported 32 CPUs
> while it really had 4.

### Fundamental

**Q1. What is the difference between showback and chargeback?** Showback shows teams their cost;
chargeback moves it into their budgets.

### Senior

**Q2. How do you allocate idle capacity?** Show it as its own line owned by the platform (utilisation is the
platform's lever), or spread it by a published rule; never hide it.

### Staff

**Q3. Design cost allocation for a shared platform with 80 teams.** Owner labels everywhere, `max(request,
usage)` per team, idle and overhead as platform lines, unit costs per service, monthly reconciliation with the
bill, showback first, chargeback when trusted, and right-sizing recommendations alongside.

## One-screen cheat sheet

| | |
|---|---|
| OpenCost | workload = max(request, usage); asset = workload + idle |
| Lab (assumed prices) | by requests: burst $0; by usage: reserve $0; by max: both pay, idle 4% |
| Inputs | real capacity (reported 32 vs real 4 cores); prices from the bill |
| Idle/overhead | platform lines, visible, owned |
| Rollout | showback → trusted rules → chargeback; unit cost per service |

## Self-check

1. Which model let the BestEffort tenant pay nothing, and why?
2. What happened to idle cost under max(request, usage)?

<details markdown="1"><summary>Answers</summary>

1. Allocation by requests: it requested nothing.
2. It fell to 4% of the node, because both reserved and used capacity were allocated.

</details>

## Sources

- OpenCost specification (asset, workload and idle costs; max of request and usage).
  <https://opencost.io/docs/specification>
- CNCF Platform Engineering Maturity Model (chargeback at higher investment maturity).
  <https://tag-app-delivery.cncf.io/whitepapers/platform-eng-maturity-model/>
- Handbook lab: `labs/23-platform/run-j7.sh` (metrics-server 0.9.0 via chart 3.14.0, kind with Kubernetes
  1.37.0 pinned to 4 cores; prices assumed; 2026-12-02).
