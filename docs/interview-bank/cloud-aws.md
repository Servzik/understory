# Cloud: AWS

Questions on AWS networking, identity, accounts, EKS, load balancing, DNS, storage, databases and resilience. Each
entry has a spoken answer, a follow-up chain and the weak answer to avoid. AWS behaviour comes from AWS's documentation
(the handbook's labs have no AWS account, `DECISIONS.md` D-015); lab figures are from offline plans, computations from
published limits, or Linux analogues, and say so. Entries are added with chapters D1 to D10.

---

### CA-01 Lay out a VPC for a three-AZ production service. What goes where, and why?

`SRE, Platform, Cloud · senior · VPC`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Tiers defined by route tables, address planning, and zonal egress.

**Strong spoken answer.** A /16 from the organisation's address registry, so it overlaps nothing we route to. Per AZ
three subnets: public (a route to the internet gateway) for load balancers and NAT gateways; private (no route to
the internet gateway; 0.0.0.0/0 to that AZ's NAT gateway, ::/0 to an egress-only internet gateway) for compute, sized
large if EKS runs there because pods take VPC addresses; and isolated data subnets with only the local route. I allocate the largest
blocks first: in a lab, asking Terraform's `cidrsubnets` for /24s before /19s skipped 7424 addresses for alignment,
largest first skipped none. AWS keeps five addresses per subnet. One zonal NAT gateway per AZ, because AWS's
documentation says an AZ failure takes out egress for every AZ sharing its gateway (AWS also offers a regional mode,
billed per AZ): in a plan of that design it meant three NAT
gateways, three Elastic IPs and five route tables against one, one and three. Security groups by role, flow logs on.

**Follow-up chain.**

1. *What is a public subnet, exactly?* One whose route table points at an internet gateway; instances also need a
   public IPv4 or IPv6 address.
2. *Why isolate data subnets?* With only the local route, resources reach nothing outside the VPC: a compromised
   database cannot reach the internet directly.

**Weak answer and red flags.** "Public subnets have public IP ranges." "One NAT gateway is enough."

**Chapter:** [D1](../04-cloud/01-vpc-design.md#what-makes-a-subnet-public-documentation-planned-in-the-lab).

</details>

### CA-02 EKS pods are stuck in ContainerCreating with "failed to assign an IP address". What is going on?

`SRE, Platform · senior · EKS networking`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** VPC CNI addressing, subnet exhaustion and prefix fragmentation.

**Strong spoken answer.** With the VPC CNI every pod takes an address from the node's subnet, so the subnet or the
node has run out. Per node, the default max pods is `ENIs x (IPs per ENI - 1) + 2` from the EKS documentation (29 on an
m5.large; the lab checked the formula against the published `eni-max-pods.txt`), and a node can hold up to ENIs x IPs per ENI addresses
including the warm pool of spares the CNI keeps. Subnet-wide, a /19 has 8187 usable addresses. In prefix mode each allocation is a whole aligned
/28, and AWS documents `InsufficientCidrBlocks` when a subnet is fragmented even with free addresses: in a simulation of
a /19 with a quarter of its addresses scattered uniformly in use, almost no /28 was left whole. I'd check the CNI logs and the
subnet's free addresses, then add capacity: a secondary CIDR block with new subnets for pods, prefix mode on fresh
subnets or with CIDR reservations, or IPv6.

**Follow-up chain.**

1. *Quick relief?* A smaller warm pool (the CNI's environment variables control it, documentation), and nodes spread
   over more subnets.
2. *Prevention?* Size node subnets for pods, not nodes.

**Weak answer and red flags.** "Restart the CNI." "Use bigger instances" (more addresses per node, same subnet).

**Chapter:** [D1](../04-cloud/01-vpc-design.md#sizing-subnets-for-eks-pods-computed-from-documentation).

</details>

### CA-03 After we added a network ACL, instances could still be reached, but their outbound calls time out. Why?

`SRE, Cloud, Network · senior · NACL`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Stateless filtering and ephemeral ports.

**Strong spoken answer.** Network ACLs are stateless: the reply to an outbound request is new inbound traffic as far as
the ACL is concerned, arriving on the client's ephemeral port. If inbound only allows, say, 443 and 22, requests leave
and replies are dropped. AWS's documentation lists the ranges: many Linux kernels 32768-61000, Windows Server 2008 and
later 49152-65535, NAT gateways, load balancers and Lambda 1024-65535, and suggests allowing 1024-65535. In a Linux
analogue, a stateless boundary allowing only port 22 inbound dropped the reply; allowing the kernel's measured range
(32768-60999) fixed it until the client switched to 1024-1100; 1024-65535 covered both. Security groups never have this
problem because they are stateful. I'd confirm with VPC Flow Logs showing REJECTs on high ports (practice).

**Follow-up chain.**

1. *Why use NACLs at all?* Subnet-wide denies, a second layer; keep them coarse.
2. *Outbound too?* Yes: a NACL's outbound rules must allow replies to clients that connect in.

**Weak answer and red flags.** "Open the security group."

**Chapter:** [D1](../04-cloud/01-vpc-design.md#security-groups-against-network-acls-documentation-measured-analogue).

</details>

### CA-04 Our NAT gateway bill is a large share of the AWS bill. How do you bring it down?

`Cloud, FinOps, Platform · senior · NAT`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** NAT pricing and the traffic that does not need NAT.

**Strong spoken answer.** NAT gateways charge per hour and per GB processed, by region (AWS's Ohio example is $0.045
for each, about $33 a month per gateway before data, computed), and cross-AZ data transfer applies when an AZ uses
another AZ's gateway. So I find what flows through them: often S3, ECR image pulls, CloudWatch and other AWS APIs, or
updates. Gateway endpoints for S3 and DynamoDB take that traffic off the NAT gateway, interface endpoints do the same
for other AWS services (practice here; D2 covers endpoints from AWS's documentation), image caches cut repeated pulls, and same-AZ routing removes cross-AZ charges. I would not
remove the per-AZ zonal gateways to save the hourly cost without accepting that an AZ failure then cuts egress for the
others.

**Follow-up chain.**

1. *How do you see what flows through it?* Flow logs with destination addresses, matched to AWS's published ranges.
2. *IPv6?* Egress through an egress-only internet gateway needs no NAT.

**Weak answer and red flags.** "Use one NAT gateway instead of three."

**Chapter:** [D1](../04-cloud/01-vpc-design.md#nat-gateways-per-az-per-destination-per-hour-documentation-measured-analogue).

</details>

### CA-05 At peak, new connections to a partner's API through our NAT gateway start failing. Other traffic is fine. What is happening?

`SRE, Network · senior · NAT`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Source NAT port exhaustion per destination.

**Strong spoken answer.** Source NAT needs a free source port for each connection to a given destination, so the limit
is per destination: AWS documents 55,000 simultaneous connections per unique destination (IP address, port and protocol) per
NAT gateway address, and the `ErrorPortAllocation` metric counts failures to allocate a source port. Other destinations are unaffected because the same ports can be
reused for them. In a Linux analogue with 100 NAT source ports, exactly 100 connections to one server port succeeded
and the rest timed out, while another 100 to a second port succeeded. Fixes AWS's troubleshooting page lists: more
addresses on the NAT gateway, more NAT gateways with clients split across subnets, closing idle connections; and,
from practice, connection reuse to the partner or a direct path (PrivateLink, D2).

**Follow-up chain.**

1. *How would you confirm?* `ErrorPortAllocation` and `ActiveConnectionCount` on the gateway (CloudWatch).
2. *Why only at peak?* More simultaneous connections to that one destination; connections opened and closed quickly
   instead of reused add to it (practice).

**Weak answer and red flags.** "The partner is rate limiting us" (without checking the NAT).

**Chapter:** [D1](../04-cloud/01-vpc-design.md#nat-gateways-per-az-per-destination-per-hour-documentation-measured-analogue).

</details>

### CA-06 How do you validate a network change in Terraform before it reaches production?

`Platform, Cloud, DevOps · senior · IaC`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing what `plan` checks and what it does not.

**Strong spoken answer.** `plan` checks syntax, types and the provider's schema, including CIDR syntax; it does not
check that subnets fit the VPC, have an allowed size or do not overlap, which only the EC2 API does at apply time. In a lab I planned a VPC with the real AWS provider and
dummy credentials, added a subnet overlapping another, one outside the VPC and a /29, and plan exited with code 2, changes
planned, no error, while a malformed CIDR failed at once; a few lines of Python over `terraform show -json` found all
three problems. So in CI: `fmt`,
`validate`, plan with the JSON output checked by policy (OPA, Sentinel, or tests) for overlaps, ranges, required tags
and forbidden changes such as replacing a VPC; then a non-production apply, which does reach the API.

**Follow-up chain.**

1. *What about the AWS provider without credentials?* With `skip_credentials_validation` and related settings, plan
   ran with no account in the lab; data sources that read AWS would still need one (inferred: they call the API).
2. *Which changes deserve a human review regardless?* Anything that replaces a VPC, subnet or route table.

**Weak answer and red flags.** "Plan passed, so it is safe."

**Chapter:** [D1](../04-cloud/01-vpc-design.md#what-makes-a-subnet-public-documentation-planned-in-the-lab).

</details>
