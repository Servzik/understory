# D2 Connectivity: peering, Transit Gateway, PrivateLink, endpoints

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-12-01
**Prerequisites:** [D1](01-vpc-design.md) (VPCs, route tables, NAT gateways); [A10](../01-foundations/10-ip-routing-nat.md)
(routing, policy routing and NAT on Linux). Multi-account structure is D4; load balancers are D6; DNS is D7.

**Progress**

- [ ] I can explain why VPC peering is not transitive, and what that means for edge services (NAT, VPN, endpoints)
- [ ] I can compare a peering mesh with a transit gateway for N VPCs: connections, routes, quotas and cost
- [ ] I can design transit gateway route tables with associations and propagations, and debug a one-way failure
- [ ] I can connect networks with overlapping CIDRs (PrivateLink, private NAT) and say what each side sees
- [ ] I can choose between gateway and interface endpoints, and between Site-to-Site VPN and Direct Connect
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Every organisation past a handful of VPCs has to decide how they talk to each other, to on-premises networks and to
AWS services without going through the internet. The wrong choice shows up late: a peering mesh that hits its quota,
two acquired companies on the same 10.0.0.0/16, a NAT bill made of S3 traffic, or a transit gateway route table that
lets every development VPC reach production (practice). Interviewers ask "why is peering not transitive?", "when
PrivateLink instead of peering?", "how do you connect 200 VPCs?" and "what do you do about overlapping CIDRs?". The lab
has no AWS account (`DECISIONS.md` D-016): it computes mesh and hub sizes from AWS's quotas, plans peering, a transit
gateway and PrivateLink with the real AWS provider and dummy credentials (nothing is created), and measures the routing
behaviour behind them on Linux, as labelled analogues. Everything specific to AWS is from AWS's documentation.

## Mental model

```text
 VPC peering        one-to-one link between two VPCs (any account, any Region); each side adds routes to the
                    other's CIDR; NOT transitive, no edge-to-edge (a peer's IGW, NAT, VPN, Direct Connect or gateway
                    endpoint is not yours); CIDRs must not overlap; AWS's whitepaper lists only data transfer charges
 Transit Gateway    a regional router you attach VPCs, VPNs, Direct Connect gateways and other transit gateways to;
                    per-attachment route tables: an attachment is ASSOCIATED with one table (where its packets are
                    looked up) and PROPAGATES its CIDRs into one or more tables; hourly per attachment + per GB
 PrivateLink        a provider puts a service behind a Network Load Balancer (an endpoint service); a consumer creates
                    an interface endpoint: network interfaces with addresses from the CONSUMER's subnets; one
                    direction only, overlapping CIDRs fine, the service sees the load balancer's addresses
 Gateway endpoint   S3 and DynamoDB only; a prefix-list route in the route tables you choose; no charge; this VPC and
                    Region only: not from peered VPCs, on-premises or through a transit gateway
 Interface endpoint PrivateLink to an AWS service; network interfaces per AZ; private DNS makes the public service
                    name resolve to them; hourly per AZ + per GB
 Hybrid             Site-to-Site VPN (two IPsec tunnels, 1.25 Gbps each by default) or Direct Connect (dedicated
                    1/10/100/400 Gbps ports; private, public and transit virtual interfaces)
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d2.sh` in `labs/20-cloud`) runs Terraform 1.17.1 with the AWS
provider 6.74.0 on one configuration, `tf/conn`, in three modes (a peering mesh, a transit gateway hub, PrivateLink),
and reads the plans with `d2.py`, which also does the quota arithmetic. Sections 4 to 6 run in network namespaces
inside one privileged `nicolaka/netshoot` container (`net/d2-net.sh`): each "VPC" is a namespace whose routing table
plays the VPC route table. Figures are from runs 3 and 4 (8 checks, all passed in each); the lab page lists what the
earlier runs taught.

### Peering is one-to-one and not transitive (documentation, measured analogue)

A peering connection links exactly two VPCs, in the same or different accounts and Regions. The requester asks, the
accepter accepts, and then each owner adds routes in its own route tables to the other VPC's CIDR; security groups can
reference the peer's groups if both VPCs are in the same Region. AWS's documentation states the limits:

- **Not transitive.** With A peered to B and A peered to C, B cannot reach C through A; B and C need their own
  peering.
- **No edge-to-edge routing.** B cannot use A's internet gateway, NAT device, VPN connection, Direct Connect
  connection or gateway endpoint to S3.
- **No overlap.** VPCs with matching or overlapping IPv4 or IPv6 CIDR blocks cannot be peered; with several CIDR
  blocks, any overlap blocks the peering, even if you only meant to use the others.
- **One peering per pair**, no querying the peer's Amazon DNS server, and an MTU of 9001 bytes within a Region and
  8500 between Regions.
- **Quotas:** 50 active peerings per VPC by default, adjustable up to 125.

Why non-transitive, in routing terms: a route in A for C's CIDR can only name pcx-ab as its target, and the far end
of pcx-ab is B's VPC router, which delivers to B and forwards to nothing else. The lab modelled that with three
namespaces in a line, A, B and C, a link per peering, routes on both sides of each, and forwarding off in B (the
model's stand-in for AWS's rule; the counter shows the packets did reach B and were dropped there):

```text
A to B: vpc-b; B to C: vpc-c; A to C with no route: failed
A routes 10.3.0.0/16 to pcx-ab: A to C failed; B does not forward between links (IpInAddrErrors in B +3)
if B forwarded (a router, not a peering): A to C failed; C has no route back to 10.1.0.0/16 (IpOutNoRoutes in C +3)
... and C routes 10.1.0.0/16 back through B: A to C vpc-c
```

The last two lines are the analogue going beyond peering on purpose: transit needs a forwarder in the middle **and**
routes back on the far side. AWS's peering never forwards, so no route table entry makes A reach C; the managed
forwarder with route tables for every attachment is the transit gateway.

### Mesh or hub: how many VPCs (computed, planned)

A full mesh of n VPCs needs n(n-1)/2 peerings and n-1 per VPC, each with a route per peer in every route table that
uses it. Against AWS's quotas (computed in section 1):

| VPCs | Peerings (mesh) | Per VPC | Within the default 50? | Within the maximum 125? | Transit gateway |
|---|---|---|---|---|---|
| 10 | 45 | 9 | yes | yes | 10 attachments, 1 route per VPC route table |
| 51 | 1275 | 50 | yes | yes | 51 attachments |
| 52 | 1326 | 51 | no | yes | 52 attachments |
| 100 | 4950 | 99 | no | yes | 100 attachments |
| 126 | 7875 | 125 | no | yes | 126 attachments |
| 127 | 8001 | 126 | no | no | 127 attachments |
| 200 | 19900 | 199 | no | no | 200 of 5,000 attachments |

So 126 is the largest full mesh even with the quota raised to its maximum, and 200 VPCs need a hub. AWS's
multi-VPC whitepaper gives the same 4,950 for 100 VPCs and suggests peering for fewer than about 10 VPCs, where it
also has the lowest cost and highest aggregate performance. Route tables are not the binding limit here: a VPC route
table holds 500 static routes by default, up to 1,000 (documentation).

The lab then planned both designs with the AWS provider and dummy credentials (`terraform plan`, nothing created).
A mesh of 4 planned 6 peerings and 12 routes, a mesh of 10 planned 45 and 90: n(n-1)/2 and n(n-1), as the formula
says (the configuration generates every pair; the plan confirms the counts and shows the resource shape). The hub for the same 10 VPCs planned 1 transit gateway, 10 attachments (each with a subnet in two AZs, 20
subnets), 2 transit gateway route tables, 10 associations, 11 propagations and **one** route per VPC (10.0.0.0/8 to
the transit gateway): 74 resources against the mesh's 145, and 10 VPC routes against 90.

The hub costs money the mesh does not. Transit Gateway is billed per attachment-hour and per GB sent into it; AWS's
pricing example (US East, Ohio) uses $0.05 per VPC attachment-hour and $0.02 per GB. At those example rates 10
attachments are about $365 a month and 10 TB of traffic through the hub about $205 (computed, 730 hours a month and
1,024 GB per TB as the page counts). For peering, AWS's whitepaper lists only data transfer: free within an AZ,
standard rates across AZs.

**And plan does not check overlap.** The lab planned a mesh of 4 where the last VPC reused the first one's
10.1.0.0/16: plan exited with code 2 (changes planned) and no error, and only `d2.py`, reading the plan JSON, found the
overlapping peered pair. AWS documents that the peering cannot be created; plan cannot know (D1 found the same for
overlapping subnets).

### Transit gateway route tables: association and propagation (documentation, planned, measured analogue)

A transit gateway routes between attachments with its own route tables (AWS's documentation):

- **Association.** Each attachment is associated with exactly one route table: packets *arriving from* that
  attachment are looked up there.
- **Propagation.** An attachment can propagate its routes (a VPC's CIDR blocks; a VPN's or Direct Connect gateway's
  BGP routes) into one or more route tables. Static routes can be added too; a static route beats a propagated one for
  the same prefix; peering attachments between transit gateways take static routes only; blackhole routes drop.
- **The VPC side.** Each VPC's subnet route tables need a route to the transit gateway, and the attachment needs a
  subnet in each AZ that should reach it (it places a network interface there); traffic from an AZ without one does
  not reach the transit gateway.
- **The default route table** is both the default association and the default propagation table, so by default every
  attachment reaches every other. Turning both defaults off is how segmentation starts.

AWS's "isolated VPCs with shared services" example uses two route tables: each isolated VPC is associated with the
isolated table and propagates into the shared table; the shared services VPC is associated with the shared table and
propagates into both. The lab planned that for 10 VPCs (above) and built it on Linux: a hub namespace forwarding, with
`ip rule iif ATTACHMENT lookup TABLE` as the association and routes installed per table as the propagation.

```text
spokes table (101): 10.10.0.0/16; shared table (102): 10.10.0.0/16,10.11.0.0/16,10.12.0.0/16,10.13.0.0/16
spoke-1 to shared: shared; shared to spoke-1: spoke-1; spoke-1 to spoke-2: failed; spoke-2 to spoke-3: failed
propagate spoke-2 into the spokes table only: spoke-1 to spoke-2 failed; packets reached spoke-2 (IpInReceives +3)
  but its replies, looked up in the spokes table, had no route to spoke-1 (IpExtInNoRoutes in the hub +4)
propagate spoke-1 too: spoke-1 to spoke-2 spoke-2; spoke-1 to spoke-3 (not propagated): failed
```

The middle line is the failure to remember: a route in one table made the request work and the reply fail, because
the reply is looked up in the table spoke-2 is associated with. For two attachments to talk, each must propagate into
the table the *other* is associated with (or have static routes there). Other things AWS documents for production:
**appliance mode** on the attachment of a VPC with a stateful appliance keeps both directions of a flow in the same
AZ; a VPC attachment carries up to 100 Gbps per AZ in each direction; the quotas are 5 transit gateways per account
per Region, 5,000 attachments and 20 route tables per transit gateway, and 10,000 routes across its route tables.

### Overlapping CIDRs: PrivateLink and private NAT (documentation, planned, measured analogue)

Routing cannot connect two networks that use the same addresses: the address already means something local. AWS
documents two ways around it.

**PrivateLink.** The provider puts the service behind a Network Load Balancer and creates an endpoint service; the
consumer creates an interface endpoint, which places a network interface, with an address from the consumer's own
subnet, in each subnet it lists. Only the consumer can start connections, the provider can require acceptance of each
endpoint, and because the consumer only ever talks to addresses in its own VPC, the two VPCs may overlap (AWS's
whitepaper). The service sees the load balancer's private addresses as the source, not the consumer's; proxy protocol
version 2 on the load balancer carries the consumer's address and the endpoint ID.

The lab planned a provider and a consumer VPC, both 10.0.0.0/16, with a load balancer, an endpoint service and an
interface endpoint to it (exit code 2, no error: nothing to route, so nothing to conflict). On Linux, with both
"VPCs" on 10.0.1.0/24 and both instances at 10.0.1.10, an endpoint namespace at 10.0.1.50 and a "load balancer" at
10.0.1.20 on the provider's side, each rewriting the source:

```text
the consumer asks for 10.0.1.10 (the provider's address): consumer answered, local 10.0.1.10 route
the consumer asks the endpoint 10.0.1.50: provider answered; the provider's server logged the client as 10.0.1.20
the provider asks 10.0.1.50 (the consumer's endpoint address): failed
```

**Private NAT gateway with a routable range.** AWS's NAT gateway scenarios describe giving each overlapping VPC a
second, non-overlapping ("routable") CIDR: VPC A puts a private NAT gateway in a subnet from its routable range, VPC B
an Application Load Balancer in its routable range, a transit gateway connects only the routable ranges (propagation
off), and B's load balancer sees the NAT gateway's address as the source; replies return to the NAT gateway, which
translates them back. It connects at layer 3 to whatever sits behind B's load balancer; PrivateLink exposes one service
to many consumers. Transit gateways also offer a paid 1:1 NAT
feature on attachments (documentation).

### Endpoints: gateway and interface (documentation, planned)

| | Gateway endpoint | Interface endpoint |
|---|---|---|
| Services | Amazon S3 and DynamoDB only | AWS services, and endpoint services from other accounts and partners |
| Mechanism | a route (destination: the service's AWS-managed prefix list) added to the route tables you choose | network interfaces in one subnet per AZ, with private addresses |
| DNS | public service names, routed by the prefix-list route | private DNS: a hidden private hosted zone resolves the service's default name to the interfaces (needs DNS hostnames and DNS resolution on the VPC) |
| Reach | that VPC, same Region only; not from peered VPCs (no edge-to-edge routing), on-premises or through a transit gateway | from peered VPCs, transit gateways, VPN and Direct Connect (with Route 53 Resolver endpoints for DNS) |
| Security | endpoint policy; security groups can reference the prefix list, NACLs cannot | endpoint policy; security group on the endpoint |
| Cost | no charge | per hour per AZ, plus $0.01 per GB for the first PB a month in a Region |
| Quota | 20 per Region by default (up to 255 per VPC) | 50 interface and Gateway Load Balancer endpoints per VPC |

The gateway endpoint's route follows longest prefix match: it wins over 0.0.0.0/0 to an internet gateway or NAT
gateway for that Region's S3 or DynamoDB, which is why it removes S3 traffic from NAT bills (D1). The lab's
PrivateLink plan also carried a gateway endpoint for S3 and interface endpoints for SSM, SSM messages, EC2 messages and
STS over two subnets: 5 interface endpoints became 10 endpoint network interfaces (counted from the plan JSON), each
billed per AZ-hour, while the gateway endpoint had none. Interface endpoints carry 10 Gbps per AZ, scaling to 100 Gbps.

### Hybrid: Site-to-Site VPN and Direct Connect (documentation)

A **Site-to-Site VPN** connection has two IPsec tunnels with their own public addresses in different AZs; configure
both: AWS fails traffic over between them, and maintenance takes one down. A standard tunnel carries up to 1.25 Gbps;
large bandwidth tunnels (on transit gateways or Cloud WAN) up to 5 Gbps. **Direct Connect** is a dedicated port at a
Direct Connect location (1, 10, 100 or 400 Gbps; hosted connections through partners otherwise), billed per port-hour
and data out. Its virtual interfaces: *private* (one VPC, or many through a Direct Connect gateway), *public* (AWS
public services) and *transit* (transit gateways through a Direct Connect gateway). A common pairing is Direct Connect
with a VPN as backup, both into the transit gateway, so on-premises reaches every VPC through one place (practice);
with peering only, each VPC would need its own (whitepaper).

### GCP and Azure (documentation)

| Need | AWS | GCP | Azure |
|---|---|---|---|
| Two networks, one to one | VPC peering, not transitive | VPC Network Peering, not transitive; subnet ranges cannot overlap | Virtual network peering; spokes reach each other through an appliance or gateway in a hub, with user-defined routes |
| Many networks | Transit Gateway | (D12) | Virtual Network Manager hub-and-spoke (up to 1,000 spokes); gateway transit for on-premises |
| One service, privately, across owners | PrivateLink | Private Service Connect | Private Link (private endpoints) |

## Hands-on

```bash
bash labs/20-cloud/run-d2.sh          # about 3 minutes; Docker, bash and Python 3; reuses D1's provider cache
docker volume rm d1-tfcache           # when Part D's labs are done
```

What the lab used:

```text
terraform   one configuration (tf/conn) with hashicorp/aws 6.74.0 and dummy credentials, planned five ways: mesh of 4,
            mesh of 10, mesh of 4 with an overlapping VPC, transit gateway hub of 10, PrivateLink with endpoints;
            plan -detailed-exitcode; show -json; a committed lock file so the shared plugin cache is used
python      quotas and formulas; plan JSON: resources by type, route targets, overlapping peered CIDRs, endpoint
            interfaces from the configuration's subnet references (d2.py)
linux       network namespaces and veth links; routes with src; ip_forward; ip rule iif ... lookup TABLE (policy
            routing as transit gateway association); iptables DNAT and SNAT (the endpoint and the load balancer);
            nstat counters (net/d2-net.sh)
```

Break-it exercises (predict first):

1. In section 4, give C its route back to 10.1.0.0/16 but leave B's forwarding off. Does A reach C?
2. In section 5, associate spoke-3 with the shared table instead of the spokes table. What can spoke-3 reach now,
   and why is that a security problem?
3. Plan a mesh of 12 and count routes. Then plan the hub with `n=12`: how many propagations?
4. In section 6, make the "load balancer" keep the source address (remove its SNAT). What does the provider see, and
   why does the reply no longer come back?
5. Compute the largest full mesh if a VPC has two CIDR blocks and every peer needs a route to each.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| B cannot reach C through A, both peered with A | Peering is not transitive | Route in B to C via pcx-ab has no effect | Peer B and C, or use a transit gateway |
| Peered VPC cannot use our NAT gateway, VPN or S3 gateway endpoint | No edge-to-edge routing over peering | Traffic leaves to the peering and is dropped | Its own NAT and endpoints, or a transit gateway with centralised egress (practice) |
| Peering request fails | Overlapping CIDR blocks, on any of the VPCs' blocks | Peering connection in `failed` (visible for 2 hours) | Non-overlapping ranges, or PrivateLink / private NAT |
| Through a transit gateway, requests arrive but replies do not | The reply's route table (the one the far attachment is associated with) lacks the route back | Flow logs: traffic in, nothing out (practice); the routes in both attachments' tables | Propagate (or add a static route) into both tables |
| A new VPC reaches everything, including production | Attachment associated with, or propagated into, the default route table | Associations and propagations of the attachment | Disable default association and propagation; explicit tables per segment |
| Instances in one AZ cannot reach the transit gateway | No attachment subnet in that AZ | Attachment's subnets | Add a subnet in every AZ to the attachment |
| Stateful firewall in a shared VPC drops half the flows | Two directions take different AZs | Firewall logs show asymmetric flows | Appliance mode on that attachment |
| Interface endpoint exists, but traffic still goes through NAT | Private DNS off, or the VPC lacks DNS hostnames or resolution | `dig` returns public addresses | Enable private DNS and both VPC DNS attributes |
| S3 from on-premises or another Region ignores the gateway endpoint | Gateway endpoints are route-based, same Region, this VPC only | Traffic leaves through NAT or the internet | Interface endpoint for S3 |
| The service behind PrivateLink logs every client as the same few addresses | It sees the load balancer's addresses | Access logs | Proxy protocol v2 for the client address and endpoint ID |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| VPC peering | Only data transfer charged, same-AZ free; lowest cost and highest aggregate performance (whitepaper); simple for a few VPCs | n(n-1)/2 connections; routes per VPC; no transit or edge services; no overlap |
| Transit Gateway | One attachment per VPC; route tables for segmentation; one place for VPN and Direct Connect | Hourly per attachment and per GB processed; route table design to get right |
| PrivateLink | Overlap-safe; one-way; per-service exposure across accounts | Per AZ-hour and per GB; NLB in front; TCP/UDP to one service, not networks |
| Private NAT with routable ranges | Overlapping networks talk at layer 3 for chosen services | Extra CIDRs, NAT and load balancers; one direction per NAT |
| Gateway endpoint | Free; keeps S3 and DynamoDB off NAT | Same VPC and Region only; route-based |
| Interface endpoints | Reachable from anywhere routed; private DNS | Hourly per AZ per endpoint adds up across services and VPCs |
| Site-to-Site VPN | Quick, encrypted, cheap | 1.25 Gbps per tunnel (5 with large tunnels); internet path |
| Direct Connect | Dedicated bandwidth, consistent latency | Lead time, port-hours, a location; plan redundancy (often a VPN backup) |

## Production concerns

- **Address plan first.** Non-overlapping ranges from one registry (IPAM) make peering and transit gateways possible
  and summary routes (one 10.0.0.0/8 entry per VPC route table) simple; overlap forces PrivateLink or NAT.
- **One transit gateway per Region, shared** from a network account with AWS RAM (whitepaper), segmented by route
  tables: production, non-production, shared services, on-premises; default association and propagation off.
- **Review route tables as code.** Associations and propagations decide who reaches whom; check them in CI over the
  plan JSON like any security rule.
- **Peering where it is cheaper.** Heavy traffic between two VPCs can skip the transit gateway's per-GB charge with a
  direct peering (whitepaper: lowest cost); longest prefix match lets the more specific peering route win (practice).
- **Endpoints deliberately.** Gateway endpoints for S3 and DynamoDB in every VPC (free); interface endpoints where
  private workloads call AWS APIs a lot; count them: each is billed per AZ-hour.
- **Hybrid redundancy.** Both VPN tunnels configured; Direct Connect with a second connection or VPN backup.
- **Know the quotas**: peerings per VPC (50, up to 125), interface endpoints per VPC (50), transit gateway route
  tables (20) and routes (10,000).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Peer everything to a central VPC and it routes between them." | Peering is not transitive: in the analogue, A never reached C through B, even with a route. |
| "A peered VPC can use our NAT gateway or VPN." | No edge-to-edge routing over peering (documentation). |
| "`terraform plan` would catch overlapping peered VPCs." | It planned the peering with exit code 2; only a check over the plan JSON found the overlap. |
| "Propagating a VPC into a route table lets it talk to the others in it." | Replies are looked up in the table the other side is associated with: in the analogue, a one-sided propagation let requests in and dropped replies. |
| "Overlapping CIDRs can never be connected." | PrivateLink (one service, one way) or private NAT with routable ranges. |
| "PrivateLink shows the real client IP." | The service sees the load balancer's addresses unless proxy protocol v2 is on. |
| "An S3 gateway endpoint works from on-premises." | Gateway endpoints are routes in this VPC only; on-premises needs an interface endpoint. |

## Interview section

### Say it out loud (about 60 seconds)

> Peering joins exactly two VPCs and is not transitive: A peered with B and C does not connect B and C, and B cannot
> use A's NAT, VPN or S3 endpoint. That is routing, not policy: the peer's router delivers and never forwards on. A
> full mesh needs n(n-1)/2 peerings; with at most 125 per VPC, 126 VPCs is the ceiling, so 200 VPCs go through a
> transit gateway: one attachment each, a summary route in each VPC, and route tables for segmentation, where an
> attachment is associated with one table and propagates into others. Replies follow the other side's table, so both
> sides must propagate. Overlapping CIDRs cannot be routed; PrivateLink puts an endpoint with a consumer address in
> the consumer's VPC, one way, and the service sees the load balancer's addresses. S3 and DynamoDB get free gateway
> endpoints; other AWS APIs interface endpoints, billed per AZ.

### Fundamental

**Q1. Why is VPC peering not transitive?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Peering as a routing construct, and its consequences.

**Strong answer.** A peering connection is a one-to-one link between two VPCs: a route in A for C's CIDR can only point
at pcx-ab, and the far end is B's VPC router, which delivers traffic for B and forwards nothing onward. AWS documents
it as no transitive peering and no edge-to-edge routing: B cannot reach C through A, and cannot use A's internet
gateway, NAT device, VPN, Direct Connect or S3 gateway endpoint. In a Linux analogue with three namespaces, A never
reached C through B even with a route; it took a forwarder in the middle and a route back from C, which is the job a
transit gateway does. So: peer every pair that must talk, or use a hub.

**Follow-ups.** *Can A route B's traffic on to C?* No: AWS documents that you cannot route traffic from B to C through
A; B and C need their own peering. *Overlap?* Peering refuses any overlapping CIDR blocks.

</details>

**Q2. Gateway endpoint or interface endpoint for S3?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Route-based against interface-based endpoints, cost and reach.

**Strong answer.** A gateway endpoint adds a route, destination the S3 prefix list, to the route tables I choose; it
costs nothing and takes S3 traffic in that Region off the NAT gateway by longest prefix match. It works only for that
VPC in that Region: not from on-premises, a peered VPC in another Region or through a transit gateway. For those an
interface endpoint puts network interfaces in my subnets, reachable over any routed path, billed per AZ-hour and per
GB. So gateway endpoints in every VPC, interface endpoints where something outside the VPC needs S3 privately.

**Follow-ups.** *Security groups?* They can reference the prefix list; NACLs cannot. *DynamoDB?* The same two options.

</details>

### Senior

**Q3. How do you connect 200 VPCs?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Quotas, routing at scale, segmentation and cost.

**Strong answer.** Not with peering: a full mesh of 200 is 19,900 peerings and 199 per VPC, over the maximum of 125
(the largest mesh possible is 126 VPCs, computed). A transit gateway per Region, shared from a network account with
RAM: 200 attachments of 5,000, one summary route per VPC route table, each attachment in a subnet per AZ. Route tables
for segments, defaults off: in a plan for 10 VPCs that was 2 tables, 10 associations and 11 propagations against a
mesh's 45 peerings and 90 routes. Cost at AWS's Ohio example rates: $0.05 per attachment-hour and $0.02 per GB
processed, so about $7,300 a month in attachments for 200 VPCs before data (computed); heavy pairs can add a direct
peering. Direct Connect and VPN attach to the same hub.

**Follow-ups.** *Several Regions?* A transit gateway per Region, peered (static routes only). *Route limits?* 10,000
routes across a transit gateway's route tables; summarise.

</details>

**Q4. Two teams' VPCs both use 10.0.0.0/16, and one must call a service in the other. Options?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Why overlap blocks routing, and the two documented ways around it.

**Strong answer.** Peering and transit gateway routing are out: AWS refuses peering on overlap, and the address means
something local anyway. PrivateLink: the provider puts the service behind an NLB and an endpoint service; the
consumer's interface endpoint gets addresses in its own subnets, so overlap does not matter. It is one-way, and the
service sees the load balancer's addresses; proxy protocol v2 gives the client's. In a Linux analogue with both sides
on 10.0.1.0/24, the consumer's request for the provider's address answered itself, the endpoint reached the provider,
which logged the load balancer as client and could not connect back. For many services, a private NAT gateway with an
extra routable CIDR per VPC and a transit gateway; long term, renumber.

**Follow-ups.** *Bidirectional?* Two endpoint services, or NAT both ways. *DNS?* A private name for the endpoint.

</details>

### Staff

**Q5. Design connectivity for an organisation with 150 VPCs in two Regions, on-premises data centres, and SaaS
partners.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Combining hubs, segmentation, hybrid, endpoints and overlap.

**Strong answer.** An IPAM with non-overlapping, summarisable ranges per Region and environment. A transit gateway per
Region in a network account, shared with RAM, peered across Regions with static routes. Route tables per segment:
production, non-production, shared services, inspection, on-premises; default association and propagation off;
production and non-production propagate only into shared services and on-premises tables. Direct Connect through a
Direct Connect gateway with transit virtual interfaces, VPN as backup. A shared inspection VPC with appliance mode if
east-west traffic must be inspected. Gateway endpoints for S3 and DynamoDB everywhere; interface endpoints where
needed. Partners and overlapping acquisitions through PrivateLink, never routing. Route tables and associations as
code, checked in CI, with flow logs and cost per attachment watched.

**Follow-ups.** *Blast radius?* Separate transit gateways per environment are a valid choice (whitepaper). *Why not
Cloud WAN?* A managed global option; out of scope here.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Peering | one-to-one; not transitive; no edge-to-edge; no overlap; 50 per VPC (up to 125); same-AZ data free |
| Mesh (computed) | n(n-1)/2 peerings, n-1 per VPC: 126 VPCs at most; 200 need 19,900 |
| Mesh vs hub (planned, 10 VPCs) | 45 peerings and 90 routes, 145 resources; hub 10 attachments, 1 route per VPC, 74 resources |
| TGW tables | associate: one table looks up an attachment's packets; propagate: into one or more; replies use the other side's table |
| TGW limits | 5,000 attachments, 20 route tables, 10,000 routes; 100 Gbps per VPC attachment per AZ; example $0.05/h, $0.02/GB |
| PrivateLink | NLB + endpoint service; interface endpoint in consumer subnets; one way; overlap fine; source = LB |
| Endpoints | gateway: S3, DynamoDB, route, free, this VPC only; interface: per AZ-hour + $0.01/GB, private DNS |
| Hybrid | VPN: 2 tunnels, 1.25 Gbps each (5 large); Direct Connect: 1/10/100/400 Gbps, private/public/transit VIFs |
| Plan (measured) | overlapping peered VPCs planned with exit code 2 |

## Self-check

1. VPC A is peered with B and with C, and A has a NAT gateway. Which of these work: B to A, B to C, B to the internet
   through A's NAT gateway?
2. Thirty VPCs need any-to-any connectivity. How many peerings is a full mesh, and does it fit the default quota?
3. A transit gateway has tables `prod` and `shared`. Prod VPCs are associated with `prod` and propagate into `shared`;
   the shared VPC is associated with `shared` and propagates into `shared` only. Can a prod VPC reach the shared VPC?
4. Your interface endpoint for STS exists in two AZs, but `dig sts.eu-west-1.amazonaws.com` from an instance returns
   public addresses. What do you check?
5. A provider exposes a service through PrivateLink. Why does its rate limiter treat all customers as a handful of
   clients, and what fixes it?

<details markdown="1"><summary>Answers</summary>

1. B to A works. B to C does not (not transitive). B to the internet through A's NAT gateway does not (no
   edge-to-edge routing).
2. 30 x 29 / 2 = 435 peerings, 29 per VPC: within the default 50 (computed). Manageable, but a hub is simpler to run.
3. No. Requests from prod are looked up in `prod`, which has no route to the shared VPC; the shared VPC must also
   propagate into `prod` (AWS's shared-services pattern propagates it into both).
4. Private DNS on the endpoint, and the VPC's DNS hostnames and DNS resolution attributes; and that the instance uses
   the VPC resolver.
5. It sees the load balancer's private addresses as the source. Enable proxy protocol v2 on the load balancer and read
   the client address (and endpoint ID) from the header.

</details>

## Sources

- Amazon VPC Peering Guide: how peering works (process, lifecycle, multiple peerings), limitations (overlap,
  transitive, edge to edge, MTU, DNS), quotas. <https://docs.aws.amazon.com/vpc/latest/peering/vpc-peering-basics.html>,
  <https://docs.aws.amazon.com/vpc/latest/peering/vpc-peering-connection-quotas.html>
- Amazon VPC quotas (route tables, routes per route table). <https://docs.aws.amazon.com/vpc/latest/userguide/amazon-vpc-limits.html>
- Amazon VPC Transit Gateways: how transit gateways work (attachments, Availability Zones, appliance mode, route
  tables, association, propagation, route types and order, isolated and shared-services examples), quotas.
  <https://docs.aws.amazon.com/vpc/latest/tgw/how-transit-gateways-work.html>,
  <https://docs.aws.amazon.com/vpc/latest/tgw/transit-gateway-quotas.html>
- AWS Transit Gateway pricing (billing model, US East (Ohio) example). <https://aws.amazon.com/transit-gateway/pricing/>
- AWS PrivateLink: concepts (endpoint services, endpoint types, endpoint network interfaces, policies, states),
  creating an endpoint service (source addresses, proxy protocol), gateway endpoints, gateway endpoints for S3, access
  through interface endpoints (private DNS, subnets per AZ), quotas (endpoints, bandwidth), pricing.
  <https://docs.aws.amazon.com/vpc/latest/privatelink/concepts.html>,
  <https://docs.aws.amazon.com/vpc/latest/privatelink/create-endpoint-service.html>,
  <https://docs.aws.amazon.com/vpc/latest/privatelink/gateway-endpoints.html>,
  <https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-endpoints-s3.html>,
  <https://docs.aws.amazon.com/vpc/latest/privatelink/privatelink-access-aws-services.html>,
  <https://docs.aws.amazon.com/vpc/latest/privatelink/vpc-limits-endpoints.html>, <https://aws.amazon.com/privatelink/pricing/>
- Amazon VPC User Guide, NAT gateway scenarios (communication between overlapping networks).
  <https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateway-scenarios.html>
- AWS whitepaper "Building a Scalable and Secure Multi-VPC AWS Network Infrastructure": VPC peering, AWS Transit
  Gateway, AWS PrivateLink. <https://docs.aws.amazon.com/whitepapers/latest/building-scalable-secure-multi-vpc-network-infrastructure/welcome.html>
- AWS Site-to-Site VPN: tunnels, quotas. <https://docs.aws.amazon.com/vpn/latest/s2svpn/VPNTunnels.html>,
  <https://docs.aws.amazon.com/vpn/latest/s2svpn/vpn-limits.html>
- AWS Direct Connect: overview (virtual interface types, pricing elements), dedicated connections (port speeds).
  <https://docs.aws.amazon.com/directconnect/latest/UserGuide/Welcome.html>,
  <https://docs.aws.amazon.com/directconnect/latest/UserGuide/dedicated_connection.html>
- Google Cloud VPC Network Peering and Private Service Connect. <https://cloud.google.com/vpc/docs/vpc-peering>,
  <https://cloud.google.com/vpc/docs/private-service-connect>
- Azure virtual network peering and Azure Private Link. <https://learn.microsoft.com/en-us/azure/virtual-network/virtual-network-peering-overview>,
  <https://learn.microsoft.com/en-us/azure/private-link/private-link-overview>
- Lab: `labs/20-cloud/run-d2.sh`, `d2.py`, `tf/conn`, `net/d2-net.sh`, runs 3 and 4.
