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

### CA-07 VPC A is peered with B and with C. Can B reach C? Can B use A's NAT gateway?

`SRE, Platform, Cloud · fundamental · VPC peering`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Non-transitive peering and edge-to-edge routing.

**Strong spoken answer.** No to both. A peering is a one-to-one link: AWS documents that B cannot route to C through A,
and that B cannot use A's internet gateway, NAT device, VPN, Direct Connect connection or S3 gateway endpoint. In
routing terms B's route for C can only name the B-A peering, and A's VPC router delivers to A and forwards nothing on.
In a Linux analogue with three namespaces in a line, A reached B and B reached C, but A never reached C through B, even
with a route; only a forwarder in the middle plus a route back from C made it work, which is what a transit gateway
is. So B and C get their own peering, or everyone attaches to a transit gateway.

**Follow-up chain.**

1. *What if the VPCs overlap?* Peering is refused for any overlapping block, even one you do not intend to use.
2. *What else does peering not do?* Query the peer's Amazon DNS server; more than one peering per pair.

**Weak answer and red flags.** "Peer everything to a hub VPC." "Add a route through A."

**Chapter:** [D2](../04-cloud/02-connectivity.md#peering-is-one-to-one-and-not-transitive-documentation-measured-analogue).

</details>

### CA-08 We have 40 VPCs today and expect 200. How do we connect them?

`SRE, Platform, Cloud · senior · Transit Gateway`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Mesh arithmetic against quotas, hub design and cost.

**Strong spoken answer.** A full mesh needs n(n-1)/2 peerings and n-1 per VPC: 40 VPCs is 780 peerings at 39 per VPC,
within the default 50, but 200 is 19,900 at 199 per VPC, over the maximum of 125; the largest possible mesh is 126
VPCs (computed from AWS's quotas). So a transit gateway per Region, shared from a network account: one attachment per
VPC (5,000 allowed), one summary route in each VPC route table, a subnet per AZ for each attachment. A lab plan for 10
VPCs showed the difference: 45 peerings and 90 routes (145 resources) against 10 attachments, 2 route tables, 10
associations, 11 propagations and 10 routes (74 resources). It costs per attachment-hour and per GB: AWS's Ohio
example uses $0.05 and $0.02. Very heavy pairs can keep a direct peering, for which AWS's whitepaper lists only data
transfer charges.

**Follow-up chain.**

1. *How do you keep development away from production?* Route tables per segment, default association and propagation
   off.
2. *Several Regions?* One transit gateway per Region, peered, with static routes.

**Weak answer and red flags.** "Peering scales fine." "One flat route table for everything."

**Chapter:** [D2](../04-cloud/02-connectivity.md#mesh-or-hub-how-many-vpcs-computed-planned).

</details>

### CA-09 Through our transit gateway, a new VPC's requests reach the shared VPC but the replies never come back. Why?

`SRE, Cloud · senior · Transit Gateway troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Association against propagation; which table the reply uses.

**Strong spoken answer.** Each attachment is associated with one transit gateway route table, where its packets are
looked up, and propagates its CIDRs into one or more tables. The request from the new VPC is looked up in the new VPC's
table, which has the shared VPC's route; the reply is looked up in the shared VPC's table, which probably lacks the
new VPC's CIDR because the new attachment was not propagated there. I check both attachments' associations and
propagations, then each VPC's subnet route tables, then that the attachment has a subnet in the client's AZ, then
security groups and NACLs. In a Linux analogue with policy routing as association, propagating one side only let
requests in, and the hub counted the replies as having no route; propagating both sides fixed it.

**Follow-up chain.**

1. *And a stateful firewall in the path dropping half the flows?* Appliance mode on its attachment, so both directions
   use the same AZ.
2. *Static or propagated?* For the same prefix, the static route wins.

**Weak answer and red flags.** "The transit gateway routes everything by default" (only with the default table).

**Chapter:** [D2](../04-cloud/02-connectivity.md#transit-gateway-route-tables-association-and-propagation-documentation-planned-measured-analogue).

</details>

### CA-10 An acquired company's VPC uses 10.0.0.0/16, like ours. Their billing API must call our ledger service. Options?

`SRE, Platform, Cloud · senior · PrivateLink`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Why overlap blocks routing and how PrivateLink and private NAT avoid it.

**Strong spoken answer.** Routing is out: peering refuses overlapping blocks, and on either side 10.0.x.x already means
something local. PrivateLink fits: we put the ledger service behind a Network Load Balancer and an endpoint service,
allow their account, and they create an interface endpoint, whose network interfaces take addresses from their own
subnets. It is one-way, which suits a service, and the service sees the load balancer's addresses unless we enable
proxy protocol v2. A Linux analogue with both sides on 10.0.1.0/24 showed it: asking for our address answered from
their own host, the endpoint reached ours, and our server logged the load balancer as the client. If many services
must talk both ways, private NAT gateways with an extra routable CIDR per VPC and a transit gateway; long term,
renumber.

**Follow-up chain.**

1. *How do they find the service?* A DNS name for the endpoint, private in their VPC.
2. *Can we reach their systems back?* Not through that endpoint; they would expose their own service.

**Weak answer and red flags.** "NAT it somehow" without a design. "Peer and fix routes later."

**Chapter:** [D2](../04-cloud/02-connectivity.md#overlapping-cidrs-privatelink-and-private-nat-documentation-planned-measured-analogue).

</details>

### CA-11 Private EKS nodes pull from ECR and S3 and call STS through the NAT gateway. How do you change that?

`SRE, Platform, Cloud · senior · VPC endpoints`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Gateway against interface endpoints, DNS and cost.

**Strong spoken answer.** For S3, a gateway endpoint on the private route tables: a prefix-list route that wins over
the default route by longest prefix match, at no charge (ECR stores image layers in S3, practice). For ECR's API and
registry, STS and other APIs, interface endpoints with private DNS: the service's usual name resolves to network
interfaces in our subnets, so SDKs need no change; that needs DNS hostnames and DNS resolution on the VPC. Each
interface endpoint is billed per AZ-hour plus per GB, so I count them: in a lab plan, 5 interface endpoints over 2
subnets were 10 network interfaces, while the gateway endpoint had none. Security groups on the endpoints allow 443
from the VPC.

**Follow-up chain.**

1. *On-premises needs S3 privately?* Gateway endpoints do not work from there; an interface endpoint for S3 does,
   with Route 53 Resolver endpoints for DNS.
2. *Limit what goes through?* Endpoint policies.

**Weak answer and red flags.** "Endpoints are free." "Gateway endpoints work from anywhere."

**Chapter:** [D2](../04-cloud/02-connectivity.md#endpoints-gateway-and-interface-documentation-planned).

</details>

### CA-12 PrivateLink or a transit gateway to share a service with other teams?

`Platform, Cloud · senior · Connectivity choice`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Service-level against network-level connectivity.

**Strong spoken answer.** It depends on what is shared. A transit gateway or peering joins networks at layer 3: every
address can reach every other the route tables and security groups allow, both ways, and CIDRs must not overlap.
PrivateLink exposes one service behind a load balancer: consumers can only start connections to it, nothing else in
our VPC is reachable, overlap does not matter, and we approve each consumer. AWS's multi-VPC whitepaper draws the same
line: PrivateLink for client-server access to a specific service, peering and transit gateways for IP connectivity.
For a platform API used by many teams or customers I would use PrivateLink; for teams that need broad access to each
other, the transit gateway.

**Follow-up chain.**

1. *Cost?* PrivateLink is per endpoint AZ-hour and per GB; a transit gateway per attachment-hour and per GB.
2. *Client addresses?* PrivateLink hides them behind the load balancer; proxy protocol v2 recovers them.

**Weak answer and red flags.** "They are interchangeable."

**Chapter:** [D2](../04-cloud/02-connectivity.md#overlapping-cidrs-privatelink-and-private-nat-documentation-planned-measured-analogue).

</details>

### CA-13 How do you connect a data centre to AWS, and how do you make it resilient?

`SRE, Cloud, Network · senior · Hybrid connectivity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** VPN against Direct Connect, and where they attach.

**Strong spoken answer.** Site-to-Site VPN is quick: each connection has two IPsec tunnels in different AZs, up to
1.25 Gbps each by default (5 Gbps with large bandwidth tunnels on a transit gateway), over the internet; configure both
tunnels. Direct Connect is a dedicated port at a Direct Connect location, 1, 10, 100 or 400 Gbps, or a hosted
connection through a partner, billed per port-hour and data out; private virtual interfaces reach a VPC or many through
a Direct Connect gateway, transit virtual interfaces reach transit gateways. For resilience: Direct Connect with a
second connection or a VPN as backup, both into the transit gateway, so on-premises reaches every VPC in one place;
with peering only, every VPC would need its own connection.

**Follow-up chain.**

1. *What makes up the Direct Connect bill?* Port-hours, set by capacity and connection type, plus data transfer out.
2. *Can a peered VPC use our VPN?* No, no edge-to-edge routing over peering.

**Weak answer and red flags.** "One VPN tunnel is enough." "Direct Connect is quick to set up."

**Chapter:** [D2](../04-cloud/02-connectivity.md#hybrid-site-to-site-vpn-and-direct-connect-documentation).

</details>

### CA-14 Walk me through how AWS decides whether a request is allowed.

`SRE, Platform, Cloud, Security · senior · IAM evaluation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The documented evaluation order and the difference between grants and limits.

**Strong spoken answer.** Everything starts implicitly denied. AWS first looks for an explicit Deny in every policy that
applies: SCPs and RCPs, resource-based policies, identity-based policies, permissions boundaries and session
policies; one ends it. SCPs then need an Allow at every level from the root to the account; they never grant, and
RCPs act through their Denies because a full-access RCP is always attached. In the same account, a resource policy
naming my user or my role session allows directly; otherwise my identity policies must allow (a resource policy naming
the role ARN stands in for them), and then the boundary and any session policy must allow too. Cross-account, AWS does
this in both accounts and needs Allow from both. I checked a small model of that order against 27 outcomes AWS's
documentation states, and seven wrong variants each failed at least one, which is a good way to learn where intuition
goes wrong.

**Follow-up chain.**

1. *Where does an "administrator" get denied?* SCP, boundary, session policy, or a Deny anywhere.
2. *What is special about trust policies and KMS key policies?* They must allow the principal explicitly, even in the
   same account.

**Weak answer and red flags.** "Allow wins if any policy allows." "SCPs give accounts permissions."

**Chapter:** [D3](../04-cloud/03-iam.md#how-aws-evaluates-a-request-documentation-computed).

</details>

### CA-15 A developer with AdministratorAccess gets AccessDenied creating a resource. Where do you look?

`SRE, Cloud · senior · IAM troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Debugging in evaluation order rather than adding permissions.

**Strong spoken answer.** `AdministratorAccess` is only an identity-based Allow, so I look at what can still deny, in
order. CloudTrail for the exact call, the principal (usually a role session ARN) and the error. Then: an explicit Deny
in any SCP on the path, an RCP on the resource's account, the resource policy, a permissions boundary on the role, or
a session policy passed when the session was created; then an SCP level with no Allow for that action, since SCPs need
an Allow at every level; then conditions, such as a Region restriction or a missing tag the policy requires. If the
resource is encrypted, the KMS key policy too. The fix goes where the denial is, not into a broader identity policy.

**Follow-up chain.**

1. *A negated condition denies console users but not CLI users?* Probably a missing key: negated operators with a
   missing key are true.
2. *Sessions expire after an hour despite a 12-hour maximum?* Role chaining caps sessions at one hour.

**Weak answer and red flags.** "Give them more permissions." "Admins cannot be denied."

**Chapter:** [D3](../04-cloud/03-iam.md#explicit-and-implicit-deny-and-conditions-documentation-computed).

</details>

### CA-16 How do you let teams create their own IAM roles without letting them escalate privileges?

`Platform, Security · senior · Permissions boundaries`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Boundaries as caps and the delegation pattern.

**Strong spoken answer.** Permissions boundaries. A boundary is a managed policy set on a role or user that caps what
its identity policies can grant and grants nothing itself: AWS's example caps a user to S3, CloudWatch and EC2, so a
policy allowing `iam:CreateUser` does not work. For delegation, the team's own role may call `iam:CreateRole` and
attach policies only with a condition that `iam:PermissionsBoundary` equals our boundary, and may not modify or delete
that boundary policy or remove it from roles. Any role they create is then capped, so nobody can build a role more
powerful than the boundary. SCPs add organization-wide limits on top.

**Follow-up chain.**

1. *Does a resource policy get around the boundary?* Naming the role ARN does not; naming a role session ARN or an IAM
   user ARN in the same account does (documented).
2. *`iam:PassRole`?* Restrict which roles can be passed to services, or the boundary can be sidestepped through a
   service (practice).

**Weak answer and red flags.** "Review every role by hand." "Boundaries grant the permissions."

**Chapter:** [D3](../04-cloud/03-iam.md#roles-trust-policies-and-sts-documentation).

</details>

### CA-17 What do SCPs not do?

`Platform, Cloud, Security · senior · AWS Organizations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The limits of SCPs, which candidates often overstate.

**Strong spoken answer.** They never grant: users still need identity policies, and with no IAM policy a user has no
access even if the SCPs allow everything. They need an Allow at every level from the root to the account, which is
why `FullAWSAccess` is attached by default; remove it at one OU and that OU's accounts can do nothing. They do not
apply to the management account, to service-linked roles, or to principals from outside the organization reaching
resources through resource policies; resource control policies cover the resource side. They do apply to member
accounts' root users.

**Follow-up chain.**

1. *How do you stop data leaving to outside accounts?* Resource-side controls: RCPs and conditions on
   `aws:PrincipalOrgID`.
2. *Where should workloads not run?* Not in the management account, since SCPs do not limit it (practice).

**Weak answer and red flags.** "An SCP Allow at the root is enough." "SCPs protect the management account."

**Chapter:** [D3](../04-cloud/03-iam.md#roles-trust-policies-and-sts-documentation).

</details>

### CA-18 A startup runs everything in one AWS account. When and why would you split it?

`SRE, Platform, Cloud · fundamental · Multi-account`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The account as a boundary, and pragmatism about when to split.

**Strong spoken answer.** As soon as there is production with real customers or data, I would split at least
production from everything else, because the account is AWS's boundary for blast radius, access, quotas and cost.
AWS's multi-account whitepaper lists the reasons: separate controls per environment, sensitive data in dedicated
accounts, sandboxes for experiments, a contained scope for incidents, cost by account, and service quotas and API rate
limits that apply per account. The minimum I would build: a management account with nothing in it, a log archive and
a security account, then production and non-production workload accounts, all created through code so the next one is
cheap.

**Follow-up chain.**

1. *What breaks first in one account?* Usually access: everyone who can touch development can touch production
   (practice).
2. *Cost of splitting?* Baselines, access and networking per account; automate them.

**Weak answer and red flags.** "IAM is enough." "We'll split when we're bigger."

**Chapter:** [D4](../04-cloud/04-multi-account.md#why-many-accounts-documentation).

</details>

### CA-19 A new SCP took down deployments in every account. How should guardrails be rolled out?

`SRE, Platform, Security · senior · SCPs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Safe change management for organization-wide policies.

**Strong spoken answer.** SCPs apply to every principal below where they are attached, so a mistake is
organization-wide. I would roll back first (detach or revert the policy), then change the process: every SCP or RCP
change goes to a Policy Staging OU with representative accounts, then to one OU, then wider; attach at the narrowest
OU that needs it; follow AWS's examples' deny-list style with `FullAWSAccess` left in place; exempt global services in
Region rules and a break-glass role; and check CloudTrail for new AccessDenied errors after each step. In a lab that
evaluated planned SCPs along each OU path, a Region rule on the Workloads OU denied us-east-1 only there, while IAM,
a global service exempted by `NotAction`, kept working.

**Follow-up chain.**

1. *How do you know what services an OU uses?* Service last accessed data, as AWS's examples page suggests.
2. *Testing without risk?* A model like the lab's, then Policy Staging; never production first.

**Weak answer and red flags.** "Attach at the root and see." "SCPs only affect new resources."

**Chapter:** [D4](../04-cloud/04-multi-account.md#scps-rcps-and-iam-policies-what-goes-where-documentation-computed).

</details>

### CA-20 How do you stop S3 data from being shared with accounts outside the organization?

`Security, Cloud · senior · Data perimeter`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing SCPs do not cover outsiders and RCPs do.

**Strong spoken answer.** SCPs only limit our own principals, so they cannot stop an outside account that a bucket
policy allows. Resource control policies limit what anyone may do to our resources: a Deny on S3 unless
`aws:PrincipalOrgID` is ours or the caller is an AWS service, which is the pattern of AWS's identity-perimeter
example. In a lab model, an outside account allowed by a bucket policy was denied by that RCP, and allowed when the
RCP was detached; a role in another account of the organization and CloudTrail's service principal were allowed.
Before attaching it I would list intended external access (IAM Access Analyzer findings), add exceptions for known
partners, and stage it.

**Follow-up chain.**

1. *What about AWS services acting for us?* Exempt `aws:PrincipalIsAWSService` and use confused-deputy conditions
   such as `aws:SourceOrgID`.
2. *Network perimeter?* Conditions on VPC endpoints or source VPCs, also in AWS's examples.

**Weak answer and red flags.** Only an SCP on `s3:PutBucketPolicy`; "Block Public Access is enough" (it is about
public access, not sharing with a named account; practice).

**Chapter:** [D4](../04-cloud/04-multi-account.md#scps-rcps-and-iam-policies-what-goes-where-documentation-computed).

</details>

### CA-21 Design an account vending process.

`Platform, Cloud · senior · Account vending`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Ordering, baseline and the failure modes of account creation.

**Strong spoken answer.** A request (owner, workload, environment, cost centre) goes through review into code. The
pipeline creates the account with a unique email address directly in its OU, so its guardrails apply immediately;
applies a baseline: organization trail coverage, security services through their delegated administrator, budgets
and alerts, the network attachment, encryption defaults; assigns Identity Center groups to permission sets; and
records the account in the inventory. Control Tower's Account Factory or AFT provide this; plain Terraform works too.
In a plan of such a setup each team added the same six resources, and plan accepted a duplicate email that AWS would
reject, so the pipeline validates the plan JSON before apply.

**Follow-up chain.**

1. *How long until an account is usable?* Creation plus the baseline; measure it in your pipeline rather than guess.
2. *Offboarding?* Move to a Suspended OU that denies everything, then close; closed accounts are not reusable at once.

**Weak answer and red flags.** "Someone creates it in the console." Creating at the root and moving later.

**Chapter:** [D4](../04-cloud/04-multi-account.md#vending-accounts-safely-documentation-planned).

</details>

### CA-22 What is the management account for, and what must never run there?

`Platform, Security · fundamental · AWS Organizations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The management account's special status.

**Strong spoken answer.** It owns the organization: it creates and removes accounts, manages policies and holds
consolidated billing. AWS recommends using it only for tasks that must be done there and keeping resources in member
accounts, because SCPs do not restrict its users and roles; it can also reach every member account through the
`OrganizationAccountAccessRole` created with each account. So no workloads, few people, strong root user protection,
and services such as GuardDuty or Security Hub administered from a delegated administrator member account. In a lab
evaluating the planned guardrails, every request denied in member accounts was allowed in the management account.

**Follow-up chain.**

1. *Can you move existing workloads out?* Yes: build them in new member accounts and migrate; nothing protects them
   where they are.
2. *Who should have access?* A very small group, through Identity Center, with alarms on use (practice).

**Weak answer and red flags.** "It's the admin account, so put shared tools there."

**Chapter:** [D4](../04-cloud/04-multi-account.md#the-organization-ous-the-management-account-and-core-accounts-documentation-planned).

</details>

### CA-23 EKS pods are pending with "failed to assign an IP address", but the subnet still shows free addresses in the console an hour later. What is going on?

`SRE, Platform · senior · EKS networking`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The warm pool, per-node holdings and how exhaustion looks.

**Strong spoken answer.** The VPC CNI takes addresses for pods ahead of time: by default each node keeps a whole spare
ENI's worth (`WARM_ENI_TARGET=1`), so nodes hold addresses no pod uses, and when a scale-up hits the subnet's limit,
new nodes or new ENIs cannot get any. Later, as pods and nodes go away, ipamd releases addresses and the console shows
free space again. In a model checked against the CNI's own example tables, an m5.large held 30 addresses at 10 pods
and a /20 fitted 136 nodes, against 292 with `WARM_IP_TARGET=2` and `MINIMUM_IP_TARGET` just above the pods per node.
So: check free addresses per subnet at the time of the failure and ipamd logs; then add subnets (enhanced subnet
discovery), move pods to secondary CIDRs (custom networking), tune the warm pool, or go IPv6.

**Follow-up chain.**

1. *Risk of tuning the warm pool?* More EC2 API calls; throttling hits the whole cluster (CNI documentation).
2. *Prefix delegation?* More pods per node, but whole /28s; fewer nodes fit a small subnet (computed).

**Weak answer and red flags.** "The subnet isn't full, so it's a CNI bug." "Just restart aws-node."

**Chapter:** [D5](../04-cloud/05-eks.md#why-pods-run-out-of-ip-addresses-documentation-computed).

</details>

### CA-24 Managed node groups, Karpenter or EKS Auto Mode for a new platform?

`Platform, SRE · senior · EKS compute`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Node lifecycle ownership and operational trade-offs.

**Strong spoken answer.** Managed node groups are Auto Scaling groups that EKS drains and replaces, with fixed limits
(15 minutes for new nodes to join, 15 minutes for a drain); simple, but one instance shape per group. Karpenter
launches instances that fit pending pods from flexible NodePools, consolidates empty or underused nodes, replaces
drifted nodes and handles Spot interruptions, rate-limited by disruption budgets (10% of nodes by default). Auto Mode
has AWS run that and more: Karpenter, the VPC CNI, storage and load balancer drivers, immutable patched AMIs, for a
per-instance fee. For a new platform team without deep node expertise I would start with Auto Mode; for a team
optimising cost across many workload shapes, Karpenter; managed node groups for small, steady clusters.

**Follow-up chain.**

1. *What do you lose with Auto Mode?* Control over the AMI and node software; DaemonSets are the extension point.
2. *Upgrades?* Node groups need rollouts; Karpenter replaces drifted nodes; Auto Mode upgrades nodes itself while
   respecting PDBs.

**Weak answer and red flags.** "Cluster Autoscaler with one node group per instance type" without trade-offs.

**Chapter:** [D5](../04-cloud/05-eks.md#nodes-managed-node-groups-karpenter-auto-mode-documentation).

</details>

### CA-25 IRSA or EKS Pod Identity?

`Platform, Security · senior · EKS workload identity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Both mechanisms and their operational differences.

**Strong spoken answer.** Both give a Kubernetes service account an IAM role with temporary credentials. IRSA uses an
OIDC provider per cluster and a trust policy per cluster conditioned on the service account, with each SDK calling
`AssumeRoleWithWebIdentity` (D3). Pod Identity needs no OIDC provider: the role trusts `pods.eks.amazonaws.com`, an
association in the EKS API maps namespace and service account to the role, the EKS Auth service assumes it, and an
agent on each node hands out credentials. AWS lists its advantages: separation of duties (no OIDC provider for the
IAM team to create), one reusable trust principal across clusters, and less STS load. I default to Pod Identity; IRSA
where it is not available, such as outside EKS.

**Follow-up chain.**

1. *Pitfalls of Pod Identity?* The agent must run; associations are eventually consistent; proxies must exempt
   169.254.170.23; the role must be in the cluster's account.
2. *Why not the node role?* Every pod on the node would share it.

**Weak answer and red flags.** Node instance roles for application access. Long-lived keys in Secrets.

**Chapter:** [D5](../04-cloud/05-eks.md#people-and-workloads-access-entries-and-pod-identity-documentation-planned).

</details>

### CA-26 Someone edited the aws-auth ConfigMap and now nobody can reach the cluster. How do you recover, and prevent it?

`SRE, Platform · senior · EKS access`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Access entries and recovery paths outside Kubernetes.

**Strong spoken answer.** With access entries, cluster access lives in the EKS API, not in a ConfigMap: I would add an
access entry for an administrator role with the cluster admin access policy through the EKS API or CLI, which needs no
working Kubernetes access, then fix the ConfigMap or migrate away from it. EKS's documentation lists exactly this as a
benefit: restoring access through the EKS API without reaching the Kubernetes API, with changes audited in CloudTrail.
Prevention: authentication mode `API` (access entries only), entries managed in code and reviewed, a break-glass role
with an entry that is monitored.

**Follow-up chain.**

1. *Access policies or Kubernetes groups?* Access policies for standard roles; groups bound by your own RBAC for
   finer control.
2. *Scope?* Access policies can be scoped to the cluster or to namespaces.

**Weak answer and red flags.** "Open a support case and wait." "Give everyone system:masters."

**Chapter:** [D5](../04-cloud/05-eks.md#people-and-workloads-access-entries-and-pod-identity-documentation-planned).

</details>

### CA-27 Users see occasional 502s from an ALB under steady traffic, with no deployments. What do you suspect?

`SRE, Platform · senior · Load balancing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Keep-alive and idle timeouts between a proxy and its targets.

**Strong spoken answer.** The ALB keeps connections to targets open and reuses them. If the target's keep-alive
timeout is shorter than the ALB's idle timeout (60 seconds by default), the target sometimes closes a connection just
as the ALB sends a request on it, and the ALB answers 502; AWS's troubleshooting page lists exactly this, a TCP RST or
FIN from the target while a request was outstanding. Evidence: 502s from the load balancer with no target status code
in access logs, spread evenly in time (practice). Fix: the target's keep-alive longer than the idle timeout. Other 502
causes to rule out: malformed responses, headers over 32 K, TLS errors to the target.

**Follow-up chain.**

1. *Why not a 504?* A 504 is a timeout (no connection in 10 s, or no response within the idle timeout); a closed
   connection is a 502.
2. *Would retries hide it?* For idempotent requests a client retry would, which is why it can go unnoticed.

**Weak answer and red flags.** "The backend is overloaded." "Increase the instance size."

**Chapter:** [D6](../04-cloud/06-load-balancers.md#502-503-and-504-documentation-measured-analogue).

</details>

### CA-28 Every target in a target group is failing health checks, yet traffic still reaches them. Is that a bug?

`SRE, Platform · senior · Health checks`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Fail-open behaviour and health-check design.

**Strong spoken answer.** No: AWS documents that when all targets fail health checks at the same time, ALBs and NLBs
fail open and route to all of them, and NLBs also fail open with an empty target group; an ALB returns 503 only when
there are no registered targets. The design avoids a self-inflicted total outage when the health check itself, or a
shared dependency, is what is broken. The lesson is in the health check: test that the target can serve, cheaply, and
not dependencies that fail for every target at once. A HAProxy analogue in the lab answered 503 in the same situation,
which is a reminder that load balancers differ here.

**Follow-up chain.**

1. *What does an NLB do when one target turns unhealthy?* Sends TCP resets on client connections to it, unless
   failing open (documentation).
2. *How do you alarm?* On healthy host count per target group and AZ, not only on 5xx.

**Weak answer and red flags.** "Health checks must be broken in AWS." "Make the health check call the database."

**Chapter:** [D6](../04-cloud/06-load-balancers.md#502-503-and-504-documentation-measured-analogue).

</details>

### CA-29 Instance targets or IP targets for an EKS service behind a load balancer?

`Platform, SRE · senior · EKS load balancing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Target types, hops, client IP and draining with pods.

**Strong spoken answer.** IP targets register pod addresses directly, which the VPC CNI makes possible (D5): no extra
hop through a node port, load balancer health checks per pod, and draining per pod during rollouts. Instance targets
register nodes and reach pods through node ports, an extra hop and possibly another AZ (practice). For NLBs the
default client IP preservation differs: on for instance targets, off for IP targets with TCP or TLS, where PROXY
protocol v2 or the preservation attribute is needed. I would use IP targets and make pod termination graceful, with
the deregistration delay longer than the longest request.

**Follow-up chain.**

1. *What breaks with pod churn?* Registration lag: the load balancer may send to a pod that is shutting down unless
   readiness and termination are coordinated (practice).
2. *Fargate?* Only IP targets reach Fargate pods (practice).

**Weak answer and red flags.** "They're the same." "Instance targets are always faster."

**Chapter:** [D6](../04-cloud/06-load-balancers.md#choosing-a-load-balancer-and-a-target-type-documentation-planned).

</details>

### CA-30 One target in a small Availability Zone is overloaded while others are idle. Why?

`SRE, Cloud · senior · Cross-zone load balancing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cross-zone load balancing and AZ balance.

**Strong spoken answer.** Clients reach load balancer nodes per AZ through DNS, roughly evenly. With cross-zone load
balancing off, each node spreads its share only over targets in its own AZ, so an AZ with fewer targets gives each of
them more. AWS's example: 2 targets in one AZ and 8 in another get 25% and 6.25% each with cross-zone off, 10% each
with it on; the lab's rule reproduced it and, with 1 and 3 targets, gave the lone target three times the load of each
other one. NLBs and GWLBs have cross-zone off by default; ALBs have it on at the load balancer and can turn it off per
target group. Fix: balance targets across AZs, or turn cross-zone on and accept cross-AZ traffic.

**Follow-up chain.**

1. *Why leave it off?* AZ isolation and no cross-AZ data charges.
2. *Autoscaling?* Make the group balance capacity across AZs (practice).

**Weak answer and red flags.** "The load balancer is broken." "Round robin is always even."

**Chapter:** [D6](../04-cloud/06-load-balancers.md#cross-zone-load-balancing-documentation-computed).

</details>

### CA-31 We failed over a Region with Route 53 and some users kept hitting the dead one for minutes. Why?

`SRE, Cloud · senior · DNS failover`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Decomposing DNS failover into detection and caching.

**Strong spoken answer.** Failover has stages. Health checkers check every 30 seconds (or 10 with fast checks), the
endpoint becomes unhealthy after the failure threshold (default 3) when 18% or fewer checkers see it healthy, and only
then does Route 53 answer with the secondary. Resolvers that cached the old answer keep it until its TTL runs out, and
some clients and runtimes cache longer. With defaults and a 60-second TTL that is roughly one to two and a half minutes
(computed from the documented settings), more with a longer TTL. In a lab analogue with a 2-second probe, threshold 3
and TTL 10, the record switched after 5 seconds and the client after 8. Fixes: short TTLs on failover records (lowered
ahead of planned changes), fast checks, and failover below DNS where seconds matter.

**Follow-up chain.**

1. *Can you shorten an alias record's TTL?* No, alias records use the target's TTL.
2. *Why not threshold 1?* Faster, but a single failed check flips traffic (practice).

**Weak answer and red flags.** "DNS failover is instant." "Route 53 was slow."

**Chapter:** [D7](../04-cloud/07-dns-edge.md#how-fast-dns-failover-really-is-documentation-measured-analogue-computed).

</details>

### CA-32 Our CloudFront hit ratio is 15% for pages that are the same for everyone. What do you look at?

`SRE, Platform · senior · CDN caching`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cache key design.

**Strong spoken answer.** The cache key: every query string, header and cookie the cache policy includes splits the
cache into separate copies. Tracking parameters, `Accept-Language`, session cookies or `User-Agent` in the key turn one
page into hundreds of objects. AWS's guidance is to include only values that change the response. In a lab with an
nginx cache, the same 400 requests to 10 pages caused 10 origin requests with a path-only key, 200 with the query string
(tracking values) and 347 with a language header added. Then TTLs: the origin's `Cache-Control` and the policy's
minimum, default and maximum. Then whether the origin really varies by those values.

**Follow-up chain.**

1. *Pages that do vary by language?* Put the language in the path, or include exactly that header.
2. *Origin load?* Origin Shield or a regional cache layer (practice).

**Weak answer and red flags.** "Increase the TTL" without looking at the key.

**Chapter:** [D7](../04-cloud/07-dns-edge.md#cloudfront-cache-keys-ttls-invalidation-documentation-measured-analogue-computed).

</details>

### CA-33 How do you invalidate CloudFront safely after a deployment?

`DevOps, Platform · senior · CDN deployments`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Versioning against invalidation, and cost.

**Strong spoken answer.** Mostly by not needing to: assets get content-hashed names and long TTLs, so a deployment
publishes new URLs and only the HTML that references them needs a short TTL or an invalidation. AWS recommends
versioned names for files that change often. Invalidation is per path; the first 1,000 paths a month per account are
free and a `*` wildcard counts as one path. Invalidating 200 changed files in each of 20 monthly deployments is 4,000
paths, against 20 wildcards or none with versioning (computed). Watch query-string versioning: in a lab it failed where
the cache key ignored query strings.

**Follow-up chain.**

1. *Why not `/*` every time?* It empties the cache everywhere, and origin load spikes (practice).
2. *Rollback?* Old versioned files still exist, so the previous HTML works at once.

**Weak answer and red flags.** "Invalidate everything on every deploy." "Set TTL 0."

**Chapter:** [D7](../04-cloud/07-dns-edge.md#cloudfront-cache-keys-ttls-invalidation-documentation-measured-analogue-computed).

</details>

### CA-34 How do you stop clients from bypassing CloudFront to reach the origin?

`Security, Platform · senior · Origin protection`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Origin access control and load balancer restrictions.

**Strong spoken answer.** For S3, origin access control: the bucket policy allows only signed requests from that
distribution, and AWS recommends it over the older origin access identity (all Regions, SSE-KMS, dynamic requests).
For an internet-facing Application Load Balancer, AWS documents a secret custom header that CloudFront adds and the
load balancer requires, optionally its security group limited to CloudFront's managed prefix list; an internal load
balancer can sit behind CloudFront VPC origins instead. WAF on the distribution then sees all traffic, with managed rule
groups and rate-based rules (lowest limit 10 per evaluation window). Shield Standard is automatic.

**Follow-up chain.**

1. *What if the header leaks?* Anyone can bypass; rotate it, keep it out of logs (practice).
2. *WAF on the ALB too?* A second layer for the header check and direct attacks.

**Weak answer and red flags.** "Obscurity: nobody knows the ALB's name." "WAF on CloudFront is enough."

**Chapter:** [D7](../04-cloud/07-dns-edge.md#origin-protection-waf-and-shield-documentation-planned).

</details>

### CA-35 Someone says "S3 has eleven nines, so we don't need backups." What do you answer?

`SRE, Cloud · fundamental · S3 durability`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Durability against data protection.

**Strong spoken answer.** Eleven nines is S3's designed annual durability against storage faults: at that rate ten
million objects lose one every ten thousand years on average (arithmetic). It does nothing about a delete, an
overwrite, a bug writing bad data, a compromised account or losing access to a Region, which is where data is really
lost (practice). AWS's own data protection page pairs it with versioning, Object Lock and replication. So: versioning
with lifecycle rules for old versions, Object Lock where deletion must be impossible, replication to another Region
and account, and restore drills.

**Follow-up chain.**

1. *What about availability?* 99.99% a year: up to about 53 minutes of failed requests, without loss.
2. *One Zone-IA?* Stored in one AZ, so an AZ loss can lose it.

**Weak answer and red flags.** "Agreed, S3 never loses data."

**Chapter:** [D8](../04-cloud/08-storage.md#what-eleven-nines-mean-documentation-arithmetic).

</details>

### CA-36 Why is my EBS volume slow?

`SRE, Platform · senior · EBS performance`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Stacked limits: volume, burst, instance, initialization.

**Strong spoken answer.** The lowest of several limits wins. The volume: gp2 bursts to 3,000 IOPS on credits and falls
to 3 IOPS per GiB when they run out (a 100 GiB volume: 2,000 seconds of burst, then 300 IOPS, from AWS's formula,
which reproduced AWS's table in a lab); gp3 sustains what is provisioned, 3,000 IOPS included. The instance: every type
has EBS limits, and smaller ones burst only 30 minutes a day; an m5.large sustains 3,600 IOPS whatever the volume
offers. Initialization: a volume created from a snapshot loads blocks from S3 on first read. And for st1 and sc1, a
snapshot in progress can drop them to baseline. I check `BurstBalance`, queue length and the instance's documented
limits before buying more IOPS.

**Follow-up chain.**

1. *Fix for gp2?* Move to gp3 and provision IOPS and throughput explicitly.
2. *Fix for initialization?* Fast snapshot restore or a provisioned initialization rate.

**Weak answer and red flags.** "Provision more IOPS" without checking the instance.

**Chapter:** [D8](../04-cloud/08-storage.md#why-an-ebs-volume-is-slow-documentation-computed).

</details>

### CA-37 Two services update the same S3 object. Is that safe?

`Platform, SRE · senior · S3 concurrency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** S3's consistency model and conditional writes.

**Strong spoken answer.** Reads after writes are strongly consistent and one key's update is atomic, but concurrent
PUTs are last writer wins and there are no multi-key transactions. A read-modify-write cycle therefore loses updates:
in a lab against LocalStack's S3 API, two writers each incrementing one object 20 times ended at 20 instead of 40.
Conditional writes make single-object updates safe: `If-Match` with the ETag read, retry on 412; that reached 40 after
a few dozen retries. `If-None-Match: *` prevents two creators. For multi-object invariants, use a database.

**Follow-up chain.**

1. *Does versioning help?* It keeps every write but does not prevent the lost update.
2. *Cost?* Conditional requests have no extra charge; failed ones are billed as requests.

**Weak answer and red flags.** "S3 is strongly consistent, so it's safe."

**Chapter:** [D8](../04-cloud/08-storage.md#consistency-versions-and-conditional-writes-documentation-measured-analogue).

</details>

### CA-38 How do you protect S3 data from deletion, by mistake or on purpose?

`Security, SRE · senior · S3 data protection`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Versioning, Object Lock and their limits.

**Strong spoken answer.** Versioning first: a delete adds a delete marker and earlier versions remain, so removing the
marker restores the object (as an S3-API analogue showed); lifecycle rules expire old versions so cost stays bounded.
Against deliberate deletion, Object Lock: in compliance mode nobody, the root user included, can delete or overwrite a
version before its retention date; in governance mode users with special permissions can. Then replication into a
separate account (D4) and CloudTrail data events to see who deleted what.

**Follow-up chain.**

1. *Can versioning be turned off?* It can be suspended, never removed.
2. *Risk of compliance mode?* You cannot delete either until the date, short of closing the account.

**Weak answer and red flags.** "Bucket policies are enough." "Use MFA delete" with no versioning.

**Chapter:** [D8](../04-cloud/08-storage.md#consistency-versions-and-conditional-writes-documentation-measured-analogue).

</details>

### CA-39 Choose between a Multi-AZ instance, a Multi-AZ DB cluster and Aurora for a new PostgreSQL service.

`SRE, Platform, Cloud · senior · RDS and Aurora`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Failover time, durability and reads across the options.

**Strong spoken answer.** All three keep committed data through a single failure. A Multi-AZ instance has a
synchronous standby that serves no reads and fails over in typically 60 to 120 seconds. A Multi-AZ DB cluster has a
writer and two readable standbys, commits need one reader's acknowledgement, and failover is typically under 35
seconds. Aurora writes the data to six storage nodes across AZs, supports up to 15 replicas on the same volume, and
fails over usually in under 60 seconds, often 30. I would pick on failover time, read scaling and cost: the instance
for simple, small services; the cluster or Aurora when reads and faster failover matter.

**Follow-up chain.**

1. *What do clients need either way?* Reconnect logic and short DNS TTLs, or RDS Proxy.
2. *Read replicas?* Asynchronous; for reads and cross-Region copies, not zero-loss failover.

**Weak answer and red flags.** "Multi-AZ standbys serve reads." "Aurora has no failover time."

**Chapter:** [D9](../04-cloud/09-rds-aurora.md#failover-multi-az-instances-multi-az-clusters-aurora-documentation).

</details>

### CA-40 Our service took ten minutes to recover after an RDS failover that finished in under two. Why?

`SRE · senior · RDS failover`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The client side of DNS-based failover.

**Strong spoken answer.** RDS fails over by promoting the standby and changing the endpoint's DNS record. Clients that
cache DNS keep connecting to the old address: AWS warns that some JVM configurations never refresh DNS until restarted
and recommends a TTL of 60 seconds or less. Connection pools may also hold dead connections without validating them,
and every client reconnecting at once can overload the new primary. Fixes: DNS TTL, connection validation and
retries with jitter, RDS Proxy or drivers that follow the topology, and a failover drill to measure what clients see.

**Follow-up chain.**

1. *How long should RDS take?* Typically 60-120 seconds for a Multi-AZ instance.
2. *Why a drill?* The client side is where recovery time usually hides (practice).

**Weak answer and red flags.** "RDS was slow." "Restart the application after failovers."

**Chapter:** [D9](../04-cloud/09-rds-aurora.md#failover-multi-az-instances-multi-az-clusters-aurora-documentation).

</details>

### CA-41 What does point-in-time recovery give you, and what does it not?

`SRE, Platform · senior · Backups`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Restore semantics and RPO.

**Strong spoken answer.** Automated backups (retention up to 35 days) plus transaction logs, uploaded to S3 every five
minutes, let RDS restore to a point in time within the retention period, up to the latest restorable time a few
minutes behind now. The restore creates a new DB instance; it does not roll back the existing one, so endpoints change
and the restore takes as long as your data needs. It is the tool for "someone deleted data 20 minutes ago": restore
beside production and copy the data back. It is not a failover mechanism.

**Follow-up chain.**

1. *Read replicas as backup?* No: a bad delete replicates.
2. *How long is a restore?* Measure it with drills; it depends on size (G15).

**Weak answer and red flags.** "PITR rewinds the database in place."

**Chapter:** [D9](../04-cloud/09-rds-aurora.md#backups-and-point-in-time-recovery-documentation).

</details>

### CA-42 A service runs in three AZs and one fails. What happens, and how do you size for it?

`SRE, Platform · senior · Resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Static stability as arithmetic, and the zonal resources people forget.

**Strong spoken answer.** Everything zonal in that AZ is gone: instances, EBS volumes, subnets, a zonal NAT gateway
(and the egress of other AZs routed through it), Single-AZ databases, the load balancer's node. The remaining two AZs
must carry the whole load. If they cannot, users see queueing and errors until capacity is added, and adding it needs
the EC2 control plane and free capacity at the worst moment. AWS's answer is static stability: pre-provision so that
N-1 AZs carry the load, which means L x N/(N-1) in total and at most (N-1)/N utilisation, 67% for three AZs. In a lab
analogue of three backends, losing one at 50% load changed nothing. At 67% latency rose. At 80% about a tenth of
requests were shed. Requests in flight on the lost one failed every time, so clients still need retries.

**Follow-up chain.**

1. *Why not just scale out on failure?* It depends on the control plane and on capacity everyone wants at once.
2. *Sick but not dead AZ?* ARC zonal shift, after prescaling; one minute to three days.
3. *Four AZs?* Less margin per AZ (at most 75% utilisation), if the load divides well.

**Weak answer and red flags.** "We are multi-AZ, so we're fine." "Auto Scaling replaces the instances."

**Chapter:** [D10](../04-cloud/10-resilience.md#what-fails-when-an-az-fails-documentation-measured-analogue).

</details>

### CA-43 Why should recovery rely on the data plane rather than the control plane? Give examples.

`SRE, Platform · senior · Resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Control plane and data plane, and what that means for runbooks.

**Strong spoken answer.** Control planes are the administrative APIs: create, describe, update, delete, list. Data
planes carry the traffic. Control planes do more work per call, and an event that triggers recovery can impair them
too, so a recovery that needs them can fail when it is needed. Examples from AWS's guidance: Route 53's record
management runs on a control plane in us-east-1, while answering queries and evaluating health checks is data plane.
So pre-create failover records with health checks, or use ARC routing controls, instead of editing records during the
incident. Pre-scale EC2 rather than ask Auto Scaling for instances during the event. In Kubernetes, adding pods is
fine but adding nodes is control plane, so keep spare nodes. Creating load balancers, tables or functions happens
before the event.

**Follow-up chain.**

1. *What is static stability?* Keep working on the last known state, with recovery pre-configured.
2. *How do you find control-plane steps?* Read every runbook step and ask which API it calls.

**Weak answer and red flags.** "Our failover script creates the new environment." "We change the DNS record."

**Chapter:** [D10](../04-cloud/10-resilience.md#static-stability-control-plane-and-data-plane-documentation).

</details>

### CA-44 Warm standby or active/active across Regions?

`SRE, Cloud · staff · Resilience`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Matching RPO and RTO to cost, and knowing that data is the hard part.

**Strong spoken answer.** I start from the business's RPO and RTO. AWS's figures: backup and restore gives hours and up
to a day; pilot light, minutes and tens of minutes; warm standby, seconds and minutes; active/active, near zero, as
the most operationally complex choice. A warm standby is a scaled-down working copy that takes traffic at once and
then scales, so its quotas and scale-up must be tested. Active/active means evacuating a Region instead of starting
one, but every Region must accept writes. Asynchronous replication, such as DynamoDB's default MREC, resolves
conflicts by last writer wins and can lose unreplicated writes. Synchronous MRSC needs exactly three Regions and adds
cross-Region latency to writes. I choose active/active only when the RTO or user latency requires it.

**Follow-up chain.**

1. *Automatic failover?* AWS advises caution: false alarms cost availability and data; manual start, automated steps.
2. *How do you know it works?* Fail over regularly, with full scale-up (REL13-BP03).
3. *Corruption?* Replication copies it; keep point-in-time recovery.

**Weak answer and red flags.** "Active/active is always better." "The standby is identical, so it will just work."

**Chapter:** [D10](../04-cloud/10-resilience.md#multi-region-from-backup-to-activeactive-documentation).

</details>

### CA-45 During a Region failover the standby could not scale up. Why, and how do you prevent it?

`Platform, SRE · senior · Quotas`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Quotas as a failover dependency.

**Strong spoken answer.** Quotas are per account and per Region, and many grow with usage in that Region. EC2's
On-Demand quotas count vCPUs, and AWS raises them automatically based on usage. A standby running three 2-vCPU
instances has a quota fitted to about 6 vCPUs. Taking the whole load needs 12 or more, at the moment many other
customers of the failed Region may also be scaling. Increase requests take time, and Support can deny or partly
approve them. Prevention: inventory every quota on the failover path (vCPUs, load balancers, IPs, API rates) in the
standby Region, raise them ahead, set CloudWatch alarms on quota usage, consider capacity reservations, and scale the
standby to full size in regular drills.

**Follow-up chain.**

1. *Where do you see quotas?* Service Quotas, with the Adjustable column and usage where published.
2. *Cells and quotas?* Smaller cells stay further below account and Region quotas.

**Weak answer and red flags.** "Quotas increase automatically when we need them." "Both Regions have the same quotas."

**Chapter:** [D10](../04-cloud/10-resilience.md#quotas-documentation-computed).

</details>

### CA-46 Design a three-region network in GCP. What is different from AWS?

`Platform, Network · senior · GCP networking`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The global VPC.

**Strong spoken answer.** Google's docs say a VPC network, with its routes and firewall rules, is global and subnets
are regional, so one network with a subnet per region connects all three regions without peering or a transit hub.
For many teams I would use Shared VPC: a host project owns the network and service projects use its subnets. The
trade-off is blast radius: a bad firewall rule or route is global, so I would use hierarchical firewall policies,
restrict network admin roles, and stage changes. In AWS the same estate is three regional VPCs joined by peering or
Transit Gateway, with regional isolation by default.

**Follow-up chain.**

1. *Is VPC Network Peering transitive?* No, as in AWS and Azure; Network Connectivity Center is the hub option.

**Weak answer and red flags.** Drawing one VPC per region with peering out of AWS habit, or not mentioning blast radius.

**Chapter:** [D12](../04-cloud/12-gcp-azure-equivalents.md).

</details>

### CA-47 How is Azure's identity and access model different from AWS IAM?

`Security, Platform · senior · Azure identity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Directory versus resource authorisation.

**Strong spoken answer.** Identities (users, groups, service principals, managed identities) live in Microsoft
Entra ID, a directory separate from the resources. Access to Azure resources is Azure RBAC: role assignments at one
of four scopes (management group, subscription, resource group, resource) that children inherit. Management groups
nest up to six levels and each subscription has one parent. So the questions are which directory, which scope, and
what is inherited, rather than AWS's per-account IAM policies plus SCPs. Machine identity is a managed identity;
for AKS pods it is Microsoft Entra Workload ID with a federated identity credential.

**Follow-up chain.**

1. *What is the equivalent of an SCP?* Azure Policy assignments on management groups, as guardrails rather than permissions.

**Weak answer and red flags.** "Azure has IAM users like AWS."

**Chapter:** [D12](../04-cloud/12-gcp-azure-equivalents.md), [D3](../04-cloud/03-iam.md).

</details>

### CA-48 Compare pod networking on EKS, GKE and AKS.

`Platform · senior · managed Kubernetes`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** IP planning and modes.

**Strong spoken answer.** EKS's VPC CNI gives pods VPC IPs, so VPC address space is the constraint (prefix
delegation helps). GKE VPC-native clusters use alias IP ranges from subnet secondary ranges, so pods are routable in
the VPC. AKS offers Azure CNI Overlay, where pods get IPs from a separate CIDR and traffic leaving the cluster is
SNAT'd to the node, saving VNet space but making pods unaddressable from other VNets; flat modes give VNet IPs;
kubenet retires on 31 March 2028. All three offer an eBPF data plane (Cilium-based on GKE Dataplane V2 and Azure
CNI Powered by Cilium).

**Follow-up chain.**

1. *What changes on GKE Autopilot?* Google manages nodes and bills general-purpose pods by their requests.

**Weak answer and red flags.** Assuming pods always get VPC IPs.

**Chapter:** [D12](../04-cloud/12-gcp-azure-equivalents.md), [D5](../04-cloud/05-eks.md), [C11](../03-kubernetes/11-cluster-networking.md).

</details>
