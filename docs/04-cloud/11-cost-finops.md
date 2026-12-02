# D11 Cost optimisation and FinOps

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-03
**Prerequisites:** [D1](01-vpc-design.md) (NAT gateways, endpoints), [D5](05-eks.md) (node options),
[J7](../10-platform-engineering/07-cost-showback-chargeback.md) (allocation inside a cluster, measured inputs),
[C22](../03-kubernetes/22-autoscaling.md) (autoscalers), [C24](../03-kubernetes/24-multi-tenancy-cost.md).

**Progress**

- [ ] I can name the big lines of an EKS bill and what drives each
- [ ] I can compare Savings Plans, Reserved Instances and Spot, including when a commitment loses money
- [ ] I can cut data-transfer cost and say which transfers are billed and how
- [ ] I can order optimisations by value and risk, and express cost per unit of business
- [ ] I can describe how FinOps works as a practice, not a one-off clean-up

## Why this exists

"Where does the money go? Savings Plans or Spot? How do you cut data transfer?" are standard senior questions, and
the strong answers use real prices and an order of operations. There is no AWS account behind this handbook
(D-016), so this chapter computes instead of measuring: AWS's **published prices** for US East (Ohio), taken from
AWS's own price files on 2026-12-03 (publication dates from 2026-11-11 to 2026-12-01), applied to an **assumed**
reference platform. Lab: `labs/20-cloud/run-d11.sh`, runs 1 and 2 (run 2 downloaded the sources again and rebuilt
an identical snapshot). Prices change; the method is the point.

## Mental model

```text
 bill = sum over lines of (rate x usage)          optimise usage first, then the rate
 usage:  nodes (requests, bin-packing, idle), data paths (NAT, cross-AZ, egress), telemetry volume, storage
 rate:   commitments (Savings Plans, RIs), Spot, cheaper instance types (Graviton), tiered pricing
 risk:   commitments can lose money if usage falls; Spot can be interrupted (2-minute notice)
 FinOps: Inform (allocate, report, unit cost) -> Optimize (usage and rate) -> Operate (owners, budgets, decisions)
```

## How it actually works

### The reference bill (computed)

Assumptions (all in `labs/20-cloud/d11.py`, change them and rerun): one EKS cluster, 40 `m7i.xlarge` on-demand
nodes for pods requesting 96 vCPU (60% of allocatable), three NAT gateways processing 40 TB a month of which 30 TB
goes to S3, 60 TB a month between AZs, 20 TB to the internet, 8 TB of CloudWatch Logs a month kept 30 days, and
1.2 billion requests a month.

| Line (monthly, USD) | Rate (published, Ohio) | Cost |
|---|---|---|
| EKS control plane | $0.10 per cluster-hour | 73 |
| EC2 nodes, on-demand | `m7i.xlarge` $0.2016/h x 40 | **5,887** |
| NAT gateway hours | $0.045/h x 3 (AWS's VPC pricing example, as in D1) | 99 |
| NAT data processing | $0.045/GB x 40 TB | 1,800 |
| Cross-AZ transfer | $0.01/GB, counted in each direction | 1,200 |
| Internet egress | $0.09/GB first 10 TB, $0.085 next 40 TB | 1,751 |
| CloudWatch Logs ingestion | $0.50/GB | **4,000** |
| CloudWatch Logs storage | $0.03/GB-month | 240 |
| **Total** | | **15,049** |

Two things a first look at a real bill usually shows, and this one does too: **compute is not the whole bill**
(here 39%), and **telemetry and data paths together exceed it**. The price list describes intra-region transfer
as "in/out/between EC2 AZs"; the model charges both sides, which is how AWS bills it and why chatty services
spread across zones are expensive.

### The optimisations, in order (computed)

Each step is applied on top of the previous one:

| Step | New total | Saved | Assumption or source |
|---|---|---|---|
| Rightsize: bin-pack to 80% of requests | 13,578 | 1,472 | 30 nodes instead of 40 |
| S3 through a gateway endpoint | 12,228 | 1,350 | 30 TB no longer processed by NAT (gateway endpoints for S3 are free, D2) |
| Topology-aware routing | 11,628 | 600 | **assumes** half of cross-AZ traffic stays in-zone |
| Logs: drop debug, sample | 9,508 | **2,120** | **assumes** 50% fewer bytes ingested |
| Spot for 30% of nodes | 8,766 | 742 | 9 nodes at 56% below on-demand (lowest average in a diversified pool) |
| Compute Savings Plan, 1 year, no upfront | **8,141** | 625 | 16 of the remaining 21 on-demand nodes covered |

From $15,049 to $8,141 a month (46% less), and from $12.54 to $6.78 per million requests. The order is the lesson:
**usage before rate**. A commitment bought first would have locked in 40 nodes that rightsizing showed were 30, and
the biggest single saving here was log volume, not compute. Under these assumptions the commitment was the
smallest step.

### Commitments: what they save and when they lose (computed from published rates)

For `m7i.xlarge` in Ohio (on-demand $0.2016 an hour), from the Savings Plans price file published 2026-12-01:

| Plan | 1 year, no upfront | 1 year, all upfront | 3 years, no upfront | 3 years, all upfront |
|---|---|---|---|---|
| Compute Savings Plan | $0.14811 (26.5% off) | $0.13824 (31.4%) | $0.10224 (49.3%) | $0.09277 (54.0%) |
| EC2 Instance Savings Plan (m7i in the Region) | $0.13336 (33.8%) | $0.12447 (38.3%) | $0.09145 (54.6%) | **$0.07959 (60.5%)** |

AWS's documentation describes the trade: Compute Savings Plans apply regardless of instance family, size, OS,
tenancy or Region, and also to Fargate and Lambda; EC2 Instance Savings Plans are tied to one family in one Region
for a bigger discount (up to 72% in AWS's headline figure, up to 66% for Compute). A Savings Plan is a commitment
to an amount per hour **at the discounted rate**, so it loses money when the usage it covers would have cost less
on demand than the commitment: below **73.5%** of the covered usage for the 1-year no-upfront Compute plan,
below **39.5%** for the 3-year all-upfront EC2 Instance plan (break-even = plan rate / on-demand rate). That is
why commitments cover a measured, stable floor (here 80% of the rightsized baseline), are bought in tranches, and
are reviewed against usage forecasts. Reserved Instances follow the same commitment logic.

### Spot: savings and interruption are separate numbers (published data)

AWS's Spot Instance Advisor data for us-east-2 (Linux), as downloaded:

| Instance type | Average savings over on-demand | Interruption frequency band |
|---|---|---|
| `m7i.large` | 70% | **>20%** |
| `m7i.xlarge` | 67% | 15-20% |
| `m7a.xlarge` | 66% | <5% |
| `m7i-flex.xlarge` | 56% | <5% |
| `c7i.xlarge` | 69% | >20% |
| `r7i.xlarge` | 74% | >20% |

The most obvious instance types were in the worst interruption band. AWS's Spot best practices recommend flexibility
across instance types and Availability Zones (each type in each AZ is a separate capacity pool) and the
price-capacity-optimized allocation strategy; EC2 gives a two-minute interruption notice through instance metadata
and EventBridge. In Kubernetes terms: Spot for stateless, replicated, quickly-starting pods with PodDisruptionBudgets
and graceful shutdown (C8, C10), a diversified pool in Karpenter or several node groups (C22), and on-demand for
anything stateful or slow to start.

### Data transfer: the quiet line (published rates)

| Path (from US East, Ohio) | Published rate |
|---|---|
| Between AZs in the Region | $0.01/GB in each direction |
| Through a NAT gateway | $0.045/GB processed (example rate), plus hourly |
| To S3 through a gateway endpoint | No endpoint charge (D2) |
| To US East (N. Virginia) | $0.01/GB |
| To US West (Oregon) or EU (Ireland) | $0.02/GB |
| To the internet | $0.09/GB first 10 TB a month, falling to $0.05 above 150 TB |

Levers, roughly in order of effort: gateway endpoints for S3 and DynamoDB; interface endpoints where NAT carries
lots of AWS-API traffic (they cost per hour and per GB too, so compute it); keeping chatty paths in-zone
(topology-aware routing, zone-aware load balancing, one NAT per AZ, D1); compression and caching at the edge
(CloudFront) for internet egress; and watching cross-Region replication.

### FinOps as a practice (documentation)

The FinOps Foundation defines FinOps as an operational framework and cultural practice that maximises the
business value of technology through timely, data-driven decisions and shared financial accountability. Its
principles include that teams collaborate, business value drives technology decisions, and FinOps data is
accessible, timely and accurate. Work cycles through three phases: **Inform** (data ingestion, allocation,
reporting, forecasting, unit economics), **Optimize** (usage and rate), and **Operate** (governance, policies,
roles). In practice for a platform team:

- **Inform**: cost and usage data (AWS Data Exports / CUR) joined with tags and Kubernetes labels; allocation by
  `max(request, usage)` with idle shown (J7); unit cost per request, tenant or feature.
- **Optimize**: the order above; usage first, then rates; every saving with an owner and a measured result.
- **Operate**: budgets and anomaly alerts per team, cost in design reviews, commitment reviews monthly,
  guardrails in the golden path (requests set, log levels, endpoints present).

## Hands-on

```bash
bash labs/20-cloud/run-d11.sh              # seconds, from the committed price snapshot
bash labs/20-cloud/run-d11.sh --refresh    # downloads AWS's price files again (about 400 MB) and rebuilds it
```

Exercises:

1. Change `NODE` to `m7g.xlarge` in `d11.py` (Graviton: 19.0% cheaper per instance on demand here). What else would you have to verify before claiming the saving?
2. Set `COMMIT_SHARE = 1.0` and then imagine traffic falls 30%. Compute the loss with the break-even rule.
3. Price interface endpoints for the 10 TB of NAT traffic that is not S3. When are they cheaper than NAT?

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Savings Plan utilisation below 100% | Committed above the stable floor; usage fell | Smaller tranches, forecast, cover the floor only |
| Bill rises after "moving to Spot" | Interruptions, on-demand fallback, cross-AZ rebalancing | Diversified pools, measure interruption cost |
| NAT is a top-five line | S3 or AWS-API traffic through NAT | Gateway and interface endpoints |
| Cross-AZ line grows with every new service | Chatty services spread across zones | Topology-aware routing, zone-local dependencies |
| Logs cost more than the nodes | Debug logs, verbose access logs, long retention | Log levels, sampling, tiered storage, retention policy |
| Nobody acts on the cost report | No owner, no unit metric | Allocation to teams, unit cost, budgets with alerts |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Compute Savings Plan | Flexible across families, Regions, Fargate, Lambda | Smaller discount than EC2 Instance plans |
| EC2 Instance Savings Plan or RI | Biggest discount | Locked to a family and Region |
| Spot | 56 to 74% off here | Interruptions; not for stateful or slow-starting work |
| Graviton | 19% cheaper per instance here | arm64 images, performance to verify |
| Cutting telemetry | Big, fast savings | Less data in incidents; decide what you need first |

## Production and senior notes

- **Usage before rate**; **measure before committing**; **commit in tranches**.
- **Unit economics turn cost into a product metric**: cost per request or per tenant, trended.
- **Engineers need to see cost where they decide**: in the developer portal, in pull requests (infracost-style
  estimates), in dashboards beside latency.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Buy Savings Plans first, it is free money." | Bought first, it locks in waste; here it was the last and smallest step (computed). |
| "Spot is 70% off." | The type with 70% average savings was in the >20% interruption band (published data). |
| "Data transfer inside a Region is free." | Between AZs it is billed in each direction (published rates). |
| "Compute is the bill." | Here logs and data paths together cost more than nodes (computed). |

## Interview section

### Say it out loud (about 60 seconds)

> I start with the bill's biggest lines and what drives them: nodes, NAT and cross-AZ transfer, internet egress,
> and telemetry. Then usage before rate: rightsize and bin-pack, S3 through a gateway endpoint, keep chatty traffic
> in-zone, cut log volume. Then rates: Spot for stateless pods with a diversified pool, because the cheapest types
> often have the worst interruption rates, and a Savings Plan covering the stable floor. A Compute Savings Plan at
> 1 year no upfront was 26.5% off for m7i.xlarge in Ohio and loses money below 73.5% of the covered usage. In a
> computed model those steps cut 46%, and the biggest was logs. Then FinOps: allocation, unit cost, owners.

### Fundamental

**Q1. Savings Plans vs Reserved Instances vs Spot?** Savings Plans and RIs trade commitment for discount (Compute
plans flexible, EC2 Instance plans and RIs bigger but locked); Spot trades interruption risk for discount.

### Senior

**Q2. How do you cut data-transfer cost?** Endpoints instead of NAT for AWS services, in-zone routing, one NAT
per AZ, CDN and compression for egress, review cross-Region replication.

**Q3. When does a Savings Plan lose money?** When usage it covers falls below plan rate / on-demand rate of the
commitment: 73.5% for a 1-year no-upfront Compute plan on m7i.xlarge here.

### Staff

**Q4. Leadership wants 30% off the cloud bill this quarter.** Inform first (allocation, top lines, unit cost),
quick usage wins (rightsizing, endpoints, telemetry), Spot where safe, commitments on the measured floor, and an
operating rhythm with owners so it does not drift back.

## One-screen cheat sheet

| | |
|---|---|
| Order | usage (rightsize, endpoints, in-zone, telemetry) -> rate (Spot, commitments, Graviton) |
| m7i.xlarge, Ohio | on-demand $0.2016/h; CSP 1y NU $0.14811 (26.5% off, break-even 73.5%); EC2 ISP 3y AU $0.07959 (60.5%) |
| Spot | savings and interruption differ; diversify; price-capacity-optimized; 2-minute notice |
| Transfer | cross-AZ $0.01/GB each way; NAT $0.045/GB; S3 gateway endpoint free; egress from $0.09/GB |
| Logs | $0.50/GB ingested in Ohio: often a top line |
| Model | $15,049 -> $8,141 a month (46%), biggest step logs (computed, assumed usage) |
| FinOps | Inform -> Optimize -> Operate; unit cost; owners |

## Self-check

1. Why buy commitments last?
2. A Spot pool saves 70% on average. What else do you need to know?

<details markdown="1"><summary>Answers</summary>

1. Usage optimisation changes what you need; committing first locks in today's waste, and a commitment loses money
   once covered usage falls below its break-even.
2. The interruption band per type and AZ, how many pools you can use, and whether the workload tolerates a
   two-minute notice.

</details>

## Sources

- AWS price files (US East, Ohio): EC2 on-demand price map (published 2026-12-01); AWSComputeSavingsPlan Price List
  file (2026-12-01); AWSDataTransfer (2026-11-19), AmazonEKS (2026-11-11), AmazonCloudWatch (2026-11-25) Price List
  files; Spot Instance Advisor data
  <https://aws.amazon.com/ec2/spot/instance-advisor/>. URLs of each file are in `labs/20-cloud/d11-prices.json`.
- Amazon VPC pricing (NAT gateway example rates). <https://aws.amazon.com/vpc/pricing/>
- AWS docs: What are Savings Plans; Savings Plans types. <https://docs.aws.amazon.com/savingsplans/latest/userguide/what-is-savings-plans.html>;
  Spot best practices <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-best-practices.html>; Spot
  interruption notices <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/spot-instance-termination-notices.html>;
  Data Exports <https://docs.aws.amazon.com/cur/latest/userguide/what-is-data-exports.html>
- FinOps Foundation: Framework, Principles, Phases. <https://www.finops.org/framework/>
- Handbook lab: `labs/20-cloud/run-d11.sh` and `d11.py` (computed; 2026-12-03).
