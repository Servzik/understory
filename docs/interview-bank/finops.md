# Interview bank: FinOps and cloud cost

Entries for chapter D11. Answer aloud before opening each block. Tags use the format `track · level · topic`.
Entries are added with each chapter; questions worked inside a chapter's interview section are not repeated here.
Prices quoted are AWS's published rates for US East (Ohio) as of 2026-12-01 (see D11); usage figures come from
D11's assumed reference platform, so the numbers are computed, not measured.

---

### FIN-01 Where does the money go in a typical EKS bill?

`Platform, SRE · fundamental · cost drivers`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the bill is more than nodes.

**Strong spoken answer.** Nodes are usually the largest single line, but rarely the whole story: NAT gateway
processing, traffic between AZs (billed in each direction), internet egress, load balancers, storage and telemetry
(log ingestion especially) add up. In D11's computed model, nodes were 39% of the bill and logs plus data paths
together cost more than nodes. The EKS control plane itself is $0.10 an hour, a rounding error. I would open
Cost Explorer or the CUR grouped by service and usage type before assuming.

**Follow-up chain.**

1. *Which line surprises teams most?* Usually NAT processing or log ingestion.

**Weak answer and red flags.** "It's all EC2."

**Chapter:** [D11](../04-cloud/11-cost-finops.md).

</details>

### FIN-02 A team wants to buy a 3-year Savings Plan today to save money. Your advice?

`Platform, FinOps · senior · commitments`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Usage before rate, and the downside of commitments.

**Strong spoken answer.** Not yet. First rightsize and remove waste, because a commitment locks in today's usage:
in D11's model rightsizing alone removed 10 of 40 nodes. Then measure the stable floor over weeks, cover most of
it, and buy in tranches. A Savings Plan is a commitment to spend per hour at the discounted rate, so it loses money
when covered usage drops below plan rate divided by on-demand rate: for m7i.xlarge in Ohio that is 73.5% for a
1-year no-upfront Compute plan and 39.5% for a 3-year all-upfront EC2 Instance plan. Three years is fine for a
floor you are confident in; the flexibility of a Compute plan is often worth its smaller discount.

**Follow-up chain.**

1. *What do you monitor afterwards?* Savings Plan utilisation and coverage, monthly.

**Weak answer and red flags.** "Always take the biggest discount."

**Chapter:** [D11](../04-cloud/11-cost-finops.md).

</details>

### FIN-03 Compute Savings Plan or EC2 Instance Savings Plan?

`Platform · senior · commitments`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Flexibility against discount.

**Strong spoken answer.** AWS's docs say Compute Savings Plans apply across instance families, sizes, OS, tenancy
and Regions, and to Fargate and Lambda; EC2 Instance Savings Plans are tied to one family in one Region for a
bigger discount. For m7i.xlarge in Ohio the 1-year no-upfront rates were 26.5% and 33.8% off. If we are migrating
families (Graviton, new generations) or Regions, or moving to Fargate, the Compute plan keeps the discount; for a
stable fleet that will not change family, the Instance plan saves more.

**Follow-up chain.**

1. *Can you mix them?* Yes: an Instance plan for the certain floor, a Compute plan above it.

**Weak answer and red flags.** Not knowing the two types differ.

**Chapter:** [D11](../04-cloud/11-cost-finops.md).

</details>

### FIN-04 How do you use Spot safely on Kubernetes?

`Platform, SRE · senior · Spot`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Interruption risk and diversification.

**Strong spoken answer.** Spot for stateless, replicated, quick-starting pods; on-demand for stateful or slow
ones. Diversify across instance types and AZs, because each type in each AZ is a separate capacity pool, and use
price-capacity-optimized allocation (AWS's guidance). Handle the two-minute notice: node termination handling,
PodDisruptionBudgets, graceful shutdown. And check interruption data, not just savings: in the Spot Advisor data for
us-east-2, m7i.large averaged 70% savings but sat in the >20% interruption band, while m7a.xlarge and
m7i-flex.xlarge were under 5%.

**Follow-up chain.**

1. *How do you measure if it pays?* Interruptions per day, rescheduling cost, on-demand fallback hours, against the saving.

**Weak answer and red flags.** "Spot is 70% off, put everything on it."

**Chapter:** [D11](../04-cloud/11-cost-finops.md), [C22](../03-kubernetes/22-autoscaling.md).

</details>

### FIN-05 NAT gateway charges are a top-five line. What do you do?

`SRE, Platform · senior · data transfer`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing what flows through NAT.

**Strong spoken answer.** Find out which destinations: often S3, ECR or other AWS APIs. S3 and DynamoDB get gateway
endpoints, which have no endpoint charge (D2); other AWS services can use interface endpoints, which cost per AZ-hour
and per GB, so I compare against the $0.045/GB NAT processing rate. Keep one NAT per AZ so traffic does not cross
zones to reach it. In D11's model moving 30 TB of S3 traffic to a gateway endpoint saved $1,350 a month.

**Follow-up chain.**

1. *How do you find the destinations?* VPC Flow Logs aggregated by destination, or NAT gateway metrics.

**Weak answer and red flags.** "Remove the NAT gateway" without a plan for egress.

**Chapter:** [D11](../04-cloud/11-cost-finops.md), [D1](../04-cloud/01-vpc-design.md).

</details>

### FIN-06 What is unit economics, and why do engineers care?

`Platform · fundamental · unit cost`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Turning cost into a product metric.

**Strong spoken answer.** Cost divided by a business driver: per request, per active user, per tenant, per order.
It separates growth from waste: a bill that doubles with traffic at flat unit cost is healthy; a flat bill with
falling traffic is not. In D11's computed model the optimisations moved the platform from $12.54 to $6.78 per
million requests. Engineers care because it is the number that tells whether an architecture change helped, and it
belongs beside latency on the service dashboard.

**Follow-up chain.**

1. *What makes it hard?* Allocating shared costs (platform, idle, data transfer) to the unit; agree the rules once (J7).

**Weak answer and red flags.** Only total monthly cost.

**Chapter:** [D11](../04-cloud/11-cost-finops.md), [J7](../10-platform-engineering/07-cost-showback-chargeback.md).

</details>

### FIN-07 Your log bill exceeds your compute bill. How do you cut it without going blind?

`SRE · senior · telemetry cost`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Telemetry as a cost line with trade-offs.

**Strong spoken answer.** Measure volume by source first; a few services and log levels usually dominate. Then:
debug off in production by default with a way to raise it per service, sample high-volume success logs while
keeping all errors, move access logs to cheaper storage, shorten retention for what nobody queries, and use metrics
and traces for what logs are being used to count. At $0.50 per GB ingested in Ohio, 8 TB a month is $4,000; in
D11's model halving the volume was the biggest single saving.

**Follow-up chain.**

1. *How do you keep incidents debuggable?* Keep errors and a sample of everything, and practise with the reduced data.

**Weak answer and red flags.** "Turn logging off."

**Chapter:** [D11](../04-cloud/11-cost-finops.md), [G8](../07-observability-sre/08-logging-loki-elk.md).

</details>

### FIN-08 Leadership asks for 30% off the cloud bill in a quarter. Plan it.

`Staff · staff · FinOps programme`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Order of operations and sustainability.

**Strong spoken answer.** Week one, Inform: cost by team and service from the CUR with tags, the top ten lines,
and a unit metric. Weeks two to six, usage wins with owners: rightsizing and bin-packing, endpoints, in-zone
routing, telemetry volume, idle and forgotten resources. Then rates: Spot where safe, commitments on the measured
floor in tranches. Throughout, Operate: budgets and anomaly alerts per team, a monthly review, cost in the golden
path so it does not drift back. I would report savings as measured changes in the bill and unit cost, not as
estimates.

**Follow-up chain.**

1. *What do you not cut?* Redundancy that the SLOs depend on; cutting a second AZ is not a saving if it costs an outage.

**Weak answer and red flags.** "Buy a 3-year plan and we're done."

**Chapter:** [D11](../04-cloud/11-cost-finops.md).

</details>
