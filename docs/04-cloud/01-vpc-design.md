# D1 VPC design: subnets, routing, NAT, IPv6

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-11-30
**Prerequisites:** [A10](../01-foundations/10-ip-routing-nat.md) (IP, CIDR, routing and NAT on Linux) and
[A16](../01-foundations/16-vpn-firewalls.md) (firewalls, connection tracking); [E1](../05-iac-cicd-gitops/01-terraform-core.md)
(Terraform plan). Connectivity between VPCs is D2; EKS networking in depth is D5.

**Progress**

- [ ] I can plan a VPC's CIDR blocks for three AZs and three tiers without overlaps or wasted space
- [ ] I can say what makes a subnet public, private or isolated, in terms of route tables
- [ ] I can explain security groups against network ACLs, and why NACLs need ephemeral port rules
- [ ] I can say what a NAT gateway costs and where it runs out (ports per destination, AZ failure)
- [ ] I can size subnets for EKS pods, with secondary IPs and with prefixes
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

A VPC is designed once and lived with for years: a CIDR block too small for EKS pods, subnets that overlap a
network you later peer with, a single NAT gateway that takes three AZs down with it, or a network ACL that silently
drops return traffic, are expensive to fix after the fact (practice). Interviewers ask "what makes a subnet public?",
"how would you size CIDRs for EKS?", "security group or NACL?" and "what does a NAT gateway cost and limit?". This
book has no AWS account in its labs (`DECISIONS.md` D-015), so the lab does what is honest without one: it computes a
CIDR plan with Terraform's own functions and checks it, plans a three-AZ VPC with the real AWS provider and dummy
credentials (nothing is created), computes EKS addressing from AWS's published limits, and measures, on Linux, analogous
behaviours to those AWS documents for security groups, network ACLs and NAT gateways (AWS's implementation is not
documented). Everything specific to AWS is from AWS's
documentation and labelled as such.

## Mental model

```text
 VPC             one or more IPv4 CIDR blocks (/16 to /28) and up to five IPv6 blocks (/44 to /60), in one region
 subnet          a slice of the VPC in one AZ; AWS keeps 5 addresses of every subnet (4 at the start, 1 at the end)
 route table     decides what a subnet is:
                   public    0.0.0.0/0 -> internet gateway (and instances need a public IPv4 or IPv6 address)
                   private   no route to an internet gateway; egress through a NAT gateway (IPv4) or an
                             egress-only internet gateway (IPv6)
                   isolated  only the local route: reaches nothing outside the VPC
 security group  stateful, on the network interface: allow rules only; replies to allowed traffic come back
 network ACL     stateless, on the subnet: numbered allow and deny rules, both directions, replies included
 NAT gateway     zonal (or regional, billed per AZ); source NAT with a port per connection per destination;
                 hourly and per-GB charges
 EKS (VPC CNI)   every pod gets a VPC address: subnets for nodes must hold the pods too
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d1.sh` in `labs/20-cloud`) runs Terraform 1.17.1 in the
`hashicorp/terraform` image and the AWS provider 6.74.0, and uses Python's `ipaddress` module to check what Terraform
produced (`d1.py`). Sections 4 and 5 run in network namespaces inside one privileged `nicolaka/netshoot` container
(`net/d1-net.sh`), as A10 did. Figures are from runs 4 and 5 (7 checks, all passed in each); runs 1 to 3 were of earlier
versions, with an independent review after run 2 (the lab page lists what they taught).

### A CIDR plan, computed and checked (computed)

The plan: a /16 VPC, three AZs, and per AZ a /19 private subnet (room for EKS pods, below), a /24 public subnet and a
/24 data subnet. Terraform's `cidrsubnets()` computes consecutive ranges in argument order (the documentation's
description), each aligned to its own size. The lab asked for the same nine subnets in two orders:

```text
small first: 10.20.0.0/24, 10.20.1.0/24, 10.20.2.0/24, 10.20.32.0/19, 10.20.64.0/19, 10.20.96.0/19, 10.20.128.0/24, 10.20.129.0/24, 10.20.130.0/24
large first: 10.20.0.0/19, 10.20.32.0/19, 10.20.64.0/19, 10.20.96.0/24, 10.20.97.0/24, 10.20.98.0/24, 10.20.99.0/24, 10.20.100.0/24, 10.20.101.0/24
```

Both are valid: no overlaps, everything inside the VPC. But with the small subnets first, the first /19 could not
start until the next /19 boundary, so 7424 addresses (10.20.3.0-10.20.31.255) were skipped, a gap still usable for small subnets
but not for another /19; largest first
skipped none and left 39424 contiguous addresses at the end for later tiers. Plan the largest blocks first, and keep
the leftover space contiguous.

Usable addresses are fewer than the block size: AWS keeps the first four and the last address of every subnet (the
network address, the VPC router, the DNS server, one for future use, and the last, since there is no broadcast), so a
/24 gives 251 and a /19 8187 (computed from the documented rule). Subnets can be /28 to /16. IPv6 is simpler: a VPC
can have up to five IPv6 blocks of /44 to /60 (AWS's Amazon-provided example is a /56, `2001:db8:1234:1a00::/56`);
subnets are /64 in the lab (AWS allows /44 to /64 in steps of /4 for a subnet's IPv6 block), and a /56 holds 256 /64s, so IPv6 subnets are never the constraint (the lab computed nine with
`cidrsubnet(ipv6, 8, i)`).

What a plan must also respect (practice): no overlap with on-premises ranges, other VPCs you may peer with (D2) or the
Kubernetes service and pod ranges you choose; RFC 1918 ranges, as AWS recommends; room to grow, since secondary CIDR
blocks can be added later but subnets cannot be resized.

### What makes a subnet public (documentation, planned in the lab)

A subnet is public when its route table has a direct route to an internet gateway, and private when it does not;
resources in a private subnet need a NAT device to reach the internet; resources in an isolated subnet can reach only
other resources in the same VPC; AWS also names VPN-only subnets, routed to a Site-to-Site VPN (AWS's definitions). The internet gateway itself is free,
but an instance only reaches the internet through it with a public IPv4 or an IPv6 address. The lab planned this with
the AWS provider and no AWS account (dummy credentials and the provider's `skip_credentials_validation`,
`skip_requesting_account_id` and `skip_metadata_api_check`; nothing was applied):

| | One NAT gateway per AZ | One shared NAT gateway |
|---|---|---|
| Resources planned | 32 | 26 |
| NAT gateways / Elastic IPs | 3 / 3 | 1 / 1 |
| Route tables (public 1, private per NAT, data 1) | 5 | 3 |

The public route table has `0.0.0.0/0` and `::/0` to the internet gateway; each private one has `0.0.0.0/0` to a NAT
gateway and `::/0` to an egress-only internet gateway, which, per AWS, is for IPv6 only and lets instances start
connections out but not be reached from outside; the data route table has only the VPC's own local route, which makes those subnets
isolated.

**Plan checks syntax, not design.** Given a malformed block (`10.20.40.5/24`, host bits set), `plan` failed with exit
code 1 and `"10.20.40.5/24" is not a valid IPv4 CIDR block; did you mean "10.20.40.0/24"?`; so the provider validates CIDR syntax. (A literal malformed CIDR failed every plan even in a
resource with `count = 0`, so the lab passes it as a variable.) But with three more subnets, one overlapping a private
/19, one outside the VPC's CIDR and one /29, below AWS's /28 minimum, `terraform plan -detailed-exitcode` exited
2 (changes planned, no error). The EC2 API checks these at apply time: its documented error codes include
`InvalidSubnet.Conflict` for a block that conflicts with another subnet and `InvalidSubnet.Range` for an invalid
block, with the /16 to /28 size rule (documentation; which code a block outside the VPC gets is not stated there).
The lab's own check found 1 overlap, 1 subnet outside the VPC and 1 of the wrong size from the plan's
JSON in milliseconds. Check CIDR plans in CI
(a policy, a test, or a script like `d1.py`), not at apply time in production.

### NAT gateways: per AZ, per destination, per hour (documentation, measured analogue)

From AWS's documentation: a zonal NAT gateway lives in one AZ; if several AZs share one and its AZ fails, the others
lose internet access, so AWS recommends one per AZ with each AZ routing to its own. The pricing page also describes a
NAT gateway with regional availability, billed for each AZ it runs in; the lab planned zonal gateways. It supports 5 Gbps and scales to 100
Gbps. Each of its IPv4 addresses supports up to 55,000 simultaneous connections to each unique destination, a destination
being a combination of IP address, port and protocol; the `ErrorPortAllocation` metric counts the times it could not
allocate a source port, and `ActiveConnectionCount` the concurrent TCP connections (CloudWatch metrics page). Prices vary by region; AWS's own example (US East, Ohio) charges
$0.045 an hour and $0.045 per GB processed, so per AZ that is about $32.85 a month before data (computed: 0.045 x 730
hours), three per-AZ gateways about $98.55, and every 1,024 GB through them about $46 more (computed); traffic crossing
AZs to a shared gateway adds data transfer charges as well (documentation, amount not quoted here).

The limit per destination is a property of source NAT itself, and the lab measured it on Linux: a router with
`MASQUERADE --to-ports 20000-20099` (100 source ports) in front of an instance that opened 130 simultaneous TCP
connections to one server port. 100 succeeded and 30 timed out; then 100 more succeeded to a second port of
the same server. Each NAT mapping must be unique for its destination (address, port, protocol), so the same 100 source
ports serve every other destination again. The second port counts as another destination for AWS too, by its
definition above. A NAT gateway's 55,000 per destination per address is the same mechanism at a larger scale
(inferred); the fixes AWS's troubleshooting page lists are more IPv4 addresses on the gateway, more NAT gateways with
clients split across private subnets, and closing idle connections. Services that hold many connections to one
endpoint (an external API, a single database address) are the ones that hit it (practice); VPC endpoints (D2) take
traffic to AWS services off the NAT gateway entirely.

### Security groups against network ACLs (documentation, measured analogue)

AWS: security groups are stateful (a response to allowed traffic is allowed back, whatever the rules); network ACLs
are stateless (nothing about earlier traffic is kept), are evaluated in rule-number order from the lowest, and apply at
the subnet boundary. Stateless rules must therefore allow replies explicitly, on the ephemeral ports the client chose.
AWS's documentation lists the ranges: many Linux kernels 32768-61000 (the lab's kernel reported 32768-60999), Windows
Server 2008 and later 49152-65535, Elastic Load Balancing, NAT gateways and Lambda 1024-65535, and suggests opening
1024-65535 to cover them.

The lab reproduced both with iptables, in namespaces (an analogue: AWS does not use iptables):

| Filter | Rules | Result |
|---|---|---|
| None | | HTTP 200 |
| Stateless at the subnet boundary | outbound to port 8080; inbound to port 22 only | the request left, the reply was dropped: timeout |
| | + inbound to 32768-60999 (the client's range) | HTTP 200 |
| | the client switched to ports 1024-1100 | timeout again |
| | + inbound to 1024-65535 | HTTP 200 |
| Stateful on the instance | inbound: established and related, and port 22 | outbound HTTP 200 with no rule for the reply; a new inbound connection to port 9090: dropped (timeout) |

So: security groups for almost everything (a rule can name another security group as its source, and then applies to
every instance in that group, per AWS's documentation, which keeps rules tied to roles rather than addresses); network ACLs for coarse subnet-wide denies, with return traffic in mind; and a NACL
that "breaks the internet" for a subnet is usually missing its inbound ephemeral range.

### Sizing subnets for EKS pods (computed from documentation)

With the Amazon VPC CNI, every pod gets an address from the subnet. The EKS documentation gives the default max pods per
node as `ENIs x (IPs per ENI - 1) + 2`; with the ENI limits from EC2's instance type tables, the lab reproduced the
published values: t3.medium 3 x (6 - 1) + 2 = 17, published 17; m5.large 3 x (10 - 1) + 2 = 29, published 29; m5.xlarge 4 x (15 - 1) + 2 = 58, published 58; m7i.large 3 x (10 - 1) + 2 = 29, published 29; m7i.4xlarge 8 x (30 - 1) + 2 = 234, published 234. (Managed node groups without a custom AMI cap max pods at 110 below 30 vCPUs, 250
above, in either addressing mode, so an m7i.4xlarge there gets 110, documentation.) In secondary-IP mode a node can
take up to ENIs x IPs per ENI addresses, so a /19 (8187 usable) holds at least about 272 m5.large nodes even
if every node fills every slot (computed, a lower bound).

Prefix mode assigns /28 prefixes (16 addresses) instead of single addresses, which raises the pod density on small
instances; the documented caps are 110 pods below 30 vCPUs and 250 otherwise. 110 pods need 7 prefixes; the /19
has 510 whole /28 blocks (the first and last contain reserved addresses), so at most 72 such nodes (computed,
an upper bound: it ignores the nodes' own primary addresses and the warm pool of spare prefixes the CNI keeps). The catch is contiguity: a prefix needs a free, aligned /28,
and AWS warns of `InsufficientCidrBlocks` errors in fragmented subnets even when addresses are free. The lab simulated
it with single addresses scattered uniformly at random (seeded; EC2's real allocation order is not documented, so this
is a worst case): 10% used: 7369 addresses free, 111 whole /28s (expected 94.5), 15 nodes by prefix; 25% used: 6141 addresses free, 3 whole /28s (expected 5.1), 0 nodes by prefix; 50% used: 4094 addresses free, 0 whole /28s (expected 0.0), 0 nodes by prefix. With a quarter of the addresses in use, almost no /28 was left whole, the failure mode AWS
describes. Give prefix mode its own subnets, or reserve space for prefixes (AWS documents subnet CIDR reservations
for this), and size node subnets for pods, not for nodes: hence /19s in a /16.

## Hands-on

```bash
bash labs/20-cloud/run-d1.sh          # about 3 minutes; Docker, bash and Python 3; downloads the AWS provider once
                                      # (cached through tf/vpc/.terraform.lock.hcl)
docker volume rm d1-tfcache           # the provider cache is kept between runs; remove it when done
```

What the lab used:

```text
terraform   cidrsubnets(), cidrsubnet() in an outputs-only configuration (tf/cidr); a VPC with hashicorp/aws 6.74.0 and
            dummy credentials, planned four ways (tf/vpc: nat_per_az, bad, malformed); plan -detailed-exitcode;
            show -json; a committed lock file so TF_PLUGIN_CACHE_DIR is used
python      ipaddress: overlaps, containment, sizes, alignment gaps; the max-pods formula; /28 fragmentation (d1.py)
linux       network namespaces; iptables FORWARD (stateless) and INPUT with conntrack (stateful);
            MASQUERADE --to-ports 20000-20099; ip_local_port_range (net/d1-net.sh; netshoot uses iptables-legacy)
```

Break-it exercises (predict first):

1. In `tf/cidr`, put a /24 between the second and third /19 in `large_first`. How many addresses are skipped now?
2. Plan with `-var nat_per_az=false` and read which private route table each private subnet uses. What happens to
   AZ b and c if AZ a fails?
3. In `net/d1-net.sh`, change the NAT range to 20000-20009 and open 30 connections. Then add a second destination
   address on the internet side. Which helps: more ports, or more destinations?
4. Replace the stateless boundary's inbound ephemeral rule with a rule for 32768-61000 (AWS's figure for Linux). Does
   it still work with this kernel's range?
5. Compute how many m5.large nodes fit in a /22 in secondary-IP mode, and in prefix mode with 110 pods.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Instances in a "public" subnet cannot reach the internet | No public IPv4 address, or the route table lacks the internet gateway | Instance has only a private address; route table | Public IP or Elastic IP, or a NAT gateway; check the subnet's associated route table |
| Private instances lose internet when one AZ fails | All AZs share one NAT gateway in the failed AZ | Private route tables point at one NAT | One NAT gateway per AZ, each AZ routing to its own |
| Outbound calls time out after adding a NACL | Stateless: return traffic to ephemeral ports not allowed inbound | VPC Flow Logs show REJECT on high ports (practice) | Inbound 1024-65535 (or the clients' range) |
| New connections to one endpoint fail at high volume | NAT source ports exhausted per destination | `ErrorPortAllocation` on the NAT gateway | More addresses on the NAT gateway, more gateways with split subnets, close idle connections, VPC endpoints |
| Pods stuck in ContainerCreating, "failed to assign an IP address" | Subnet out of addresses, or no whole /28 in prefix mode | VPC CNI logs: `InsufficientCidrBlocks` | Larger or extra subnets (secondary CIDR), CIDR reservations, fewer warm addresses |
| Peering or VPN cannot be set up | Overlapping CIDR blocks | Route conflicts, API errors | Plan non-overlapping ranges up front; NAT or PrivateLink between overlapping networks (D2) |
| `terraform apply` fails on a subnet that planned fine | Overlap, size or range only checked by the API | `InvalidSubnet.Conflict`, `InvalidSubnet.Range` | Validate CIDR plans before apply |
| NAT bill larger than expected | Per-GB processing on traffic that could avoid NAT (S3, ECR, cross-AZ) | Cost explorer by usage type | Gateway endpoints for S3 (and DynamoDB, D2), interface endpoints (D2), same-AZ routing |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| One NAT gateway per AZ | AZ independence, no cross-AZ traffic to the NAT | About three times the hourly charge |
| One shared NAT gateway | Cheaper | One AZ's failure cuts the others' internet; cross-AZ charges |
| Large /16 with /19 private subnets | Room for pods and growth | Uses address space other networks might need |
| Small subnets | Conserve addresses | EKS exhaustion, painful resizing |
| Prefix mode for EKS | More pods per small node, fewer EC2 API calls | Needs contiguous /28s; fragmentation |
| Network ACLs | Subnet-wide denies, a second layer | Stateless rules, ephemeral ports, easy to break |
| IPv6 (dual stack or IPv6-only pods) | No address shortage; no NAT needed for egress | Tooling and dependency support; security model changes |

## Production concerns

- **Write the address plan down, organisation-wide.** One registry (an IPAM, a spreadsheet, a repository) for VPCs,
  on-premises and partner ranges; overlaps found late block peering and Transit Gateway (D2).
- **Check plans in CI.** Plan catches CIDR syntax but not overlaps, sizes or containment; a policy or a test over
  `terraform show -json` does.
- **One NAT gateway per AZ in production**, and watch `ErrorPortAllocation`, bytes processed and cost.
- **Keep AWS traffic off the NAT.** Gateway endpoints for S3 and DynamoDB; interface endpoints for ECR, STS and others
  that private workloads call a lot (practice; D2 covers endpoints from AWS's documentation).
- **Security groups by role.** Reference security groups rather than CIDR ranges between tiers; keep NACLs coarse.
- **Size for pods.** For EKS, plan subnets from pods per node x nodes, plus headroom; consider prefix mode and
  secondary CIDR blocks for pods before the primary block runs out.
- **Flow logs.** Enable VPC Flow Logs to debug REJECTs and unexpected paths.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A public subnet is one with a public IP range." | It is one whose route table points at an internet gateway; instances still need a public IPv4 or IPv6 address. |
| "`terraform plan` would catch overlapping subnets." | It caught a malformed CIDR, but planned an overlapping, an out-of-range and a /29 subnet with exit code 2; the EC2 API rejects them at apply. |
| "A /24 has 256 usable addresses." | AWS keeps 5: 251 usable. |
| "Order of subnets doesn't matter." | Small first left an 7424-address gap for alignment in the lab (usable only for small subnets); largest first left none. |
| "NACLs work like security groups." | They are stateless: replies need their own inbound rule on the ephemeral ports, and the range depends on the client. |
| "A NAT gateway's connection limit is about total connections." | It is per destination per address: in the lab's analogue the same 100 ports served a second destination again. |

## Interview section

### Say it out loud (about 60 seconds)

> A subnet is public because its route table sends 0.0.0.0/0 to an internet gateway; private subnets go out through a
> NAT gateway, and isolated ones have no default route. I'd plan the VPC from the largest blocks down, so alignment
> doesn't waste space: in a lab, putting /24s before /19s skipped over seven thousand addresses. Subnets for EKS are
> sized for pods, since every pod takes a VPC address, so /19s per AZ, or prefix mode with contiguous /28s. AWS keeps
> five addresses per subnet. Security groups are stateful; network ACLs are stateless, so they need inbound rules for
> the ephemeral ports replies come back on, and the range depends on the client. NAT gateways cost per hour and per GB,
> are zonal, so one per AZ, and run out of ports per destination, 55,000 per address. And plan checks CIDR syntax but
> not overlaps or sizes: I check those in CI.

### Fundamental

**Q1. What makes a subnet public?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Route tables as the definition, not the address range.

**Strong answer.** Its route table: a public subnet has a route for 0.0.0.0/0 (and ::/0 for IPv6) to an internet
gateway; a private subnet does not, and reaches the internet through a NAT gateway for IPv4 or an egress-only internet
gateway for IPv6; an isolated subnet has no default route. Instances in a public subnet also need a public IPv4 address
or an IPv6 address to use the internet gateway. Nothing about the CIDR block makes a subnet public: even a VPC with a
publicly routable CIDR block has no internet access without a route to an internet gateway (documentation).

**Follow-ups.** *Where does the NAT gateway live?* In a public subnet, since it needs the internet gateway (practice).
*Where do internet-facing load balancers go?* Public subnets (D6).

</details>

**Q2. Security groups or network ACLs?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Stateful against stateless filtering and where each applies.

**Strong answer.** Security groups are stateful and attached to network interfaces: allow rules only, and replies to
allowed traffic return automatically; a rule can name another security group as its source, so rules follow roles. Network ACLs
are stateless and attached to subnets: numbered allow and deny rules in both directions, and replies need their own
rules on the client's ephemeral ports. In a lab with Linux rules as an analogue, a stateless boundary that allowed the
request but only port 22 inbound dropped the reply; allowing the client's range fixed it until the client used
another range; 1024-65535, which AWS suggests, covered both. I use security groups for most control and NACLs for
coarse subnet-wide denies.

**Follow-ups.** *Which is evaluated first?* Both apply; traffic must pass the NACL at the subnet boundary and the
security group at the interface. *Why deny rules in NACLs?* To block a range quickly for a whole subnet.

</details>

### Senior

**Q3. How do you size CIDR blocks for an EKS cluster?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Pods consume VPC addresses; prefixes and fragmentation.

**Strong answer.** With the VPC CNI every pod gets a subnet address, so I size node subnets for pods: nodes x
addresses per node, plus headroom for scaling and rollouts. In secondary-IP mode a node can hold up to ENIs x IPs per
ENI addresses (30 on an m5.large, whose default max pods is 29 from the documented formula); a /19 holds at least about
270 such nodes. Prefix mode assigns /28s, more pods per small node, but each prefix needs a whole aligned /28: in a
simulated /19 with a quarter of its addresses scattered uniformly in use, almost no /28 was left, the failure mode
AWS describes with `InsufficientCidrBlocks`. So: /19-class private subnets per AZ, prefix mode on fresh subnets
or with CIDR reservations, secondary CIDR blocks for pods if space is short, and IPv6 if possible.

**Follow-ups.** *Why does a node use more addresses than pods?* The CNI keeps a warm pool of spare addresses or prefixes
for faster pod start-up (documentation). *What about
the service CIDR?* It is virtual, but must not overlap the VPC or networks you route to.

</details>

**Q4. What does a NAT gateway cost and limit?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Pricing model, zonal design and port exhaustion.

**Strong answer.** It is billed per hour and per GB processed, both by region (AWS's Ohio example: $0.045 each, so
about $33 a month per gateway before data, computed), plus data transfer where traffic crosses AZs. A zonal gateway lives in one AZ: AWS
recommends one per AZ so that losing an AZ does not take others' egress with it (a regional mode also exists, billed
per AZ). It handles 5 Gbps, scaling to 100.
And each address supports 55,000 simultaneous connections to each unique destination; beyond that, new connections
fail and `ErrorPortAllocation` rises. In a Linux analogue with 100 source ports, exactly 100 connections to one
destination succeeded and the rest timed out, while the same ports served a second destination again. Fixes from AWS's
troubleshooting page: more addresses on the gateway, more gateways with clients split across subnets, closing idle
connections; and VPC endpoints for AWS services.

**Follow-ups.** *How do you cut NAT cost?* Gateway endpoints for S3 and DynamoDB, interface endpoints for chatty AWS
APIs, same-AZ routing (practice; D2). *IPv6?* The egress-only internet gateway has no NAT.

</details>

### Staff

**Q5. Design the network for a new production account: three AZs, EKS, databases, internet-facing services.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Putting addressing, tiers, egress, security and operations together.

**Strong answer.** Take a /16 from the organisation's registry so it overlaps nothing we may route to. Per AZ: a
/19 private subnet for nodes and pods, a small public subnet for load balancers and NAT gateways, and an isolated
data subnet with no default route; allocate largest first and keep the rest contiguous for later tiers or secondary
ranges; dual stack with a /56 so IPv6 egress needs no NAT. One NAT gateway per AZ, gateway endpoints for S3 and
DynamoDB and interface endpoints for ECR and STS to keep traffic off it (practice; D2). Security groups by role, with NACLs only for
coarse denies and the ephemeral range open inbound. Everything in Terraform, with a CI check over the plan for
overlaps, sizes and ranges, since plan itself only checks syntax. Flow logs on, `ErrorPortAllocation` and NAT bytes
watched, and the address plan documented for D2's connectivity.

**Follow-ups.** *Why not one big flat subnet per AZ?* Route tables are per subnet: tiers need different routes.
*Multi-account?* Shared VPCs or Transit Gateway (D2, D4).

</details>

## One-screen cheat sheet

| | |
|---|---|
| Subnet types | public: route to an internet gateway; private: none, egress via NAT (IPv6: egress-only IGW); isolated: local route only |
| Sizes | IPv4 /16 to /28; 5 reserved per subnet (/24: 251 usable, /19: 8187); IPv6: VPC /44 to /60, subnets /44 to /64 |
| CIDR order (computed) | small first skipped 7424 addresses for alignment; largest first none |
| Plan (measured) | rejected a malformed CIDR; planned overlapping, out-of-range and /29 subnets (exit code 2) |
| NAT per AZ (measured plan) | 3 NAT gateways, 3 EIPs, 5 route tables, against 1, 1, 3 shared |
| NAT limits | 55,000 connections per destination (IP, port, protocol) per address; 5 to 100 Gbps; hourly + per GB; `ErrorPortAllocation` |
| SG / NACL | stateful on the interface / stateless on the subnet; NACL inbound 1024-65535 for replies |
| EKS | max pods = ENIs x (IPs per ENI - 1) + 2; prefix mode needs contiguous /28s |

## Self-check

1. A /16 VPC: you need three /20s and three /26s. In which order do you allocate them, and why?
2. A subnet's route table has `0.0.0.0/0 -> nat-...`. Is it public? Can an instance there accept inbound connections
   from the internet?
3. A NACL allows inbound 443 and all outbound traffic. Web clients can reach the web server; the server's calls to an
   external API time out. Why?
4. 3,000 workload pods on m5.large nodes in secondary-IP mode (max pods 29, of which 2 are aws-node and kube-proxy,
   which use no pod address): how many nodes, and how many addresses at most?
5. Your service opens 60,000 simultaneous connections to one external API address through one NAT gateway with one
   address. What happens, and what do you change?

<details markdown="1"><summary>Answers</summary>

1. The /20s first, then the /26s: each block is aligned to its size, so small blocks first leave gaps before the next
   large boundary; largest first leaves none.
2. Private. Not through the NAT gateway: it only translates connections that start inside.
3. The API's replies come back to the server's ephemeral ports, inbound, and the NACL allows only 443 inbound. Add
   inbound 1024-65535 (or the server's range).
4. 27 workload pods per node, so 112 nodes (3,000 / 27, rounded up, computed); up to 112 x 30 = 3,360 addresses with
   every slot filled, plus headroom.
5. Above about 55,000 to that destination, new connections fail (`ErrorPortAllocation`). Add addresses to the NAT
   gateway, split clients over more gateways, reuse and close connections, or reach the service another way.

</details>

## Sources

- Amazon VPC User Guide: "VPC CIDR blocks" (sizes, RFC 1918, secondary blocks), "Subnet CIDR blocks" (sizes, the five
  reserved addresses, IPv6 sizes), "IP addressing" (IPv6 /56 example), subnet types (public, private), route tables,
  internet gateways, egress-only internet gateways, NAT gateway basics (zonal design, bandwidth, 55,000 connections per
  unique destination and its definition), troubleshooting (fixes) and CloudWatch metrics (`ErrorPortAllocation`,
  `ActiveConnectionCount`), security groups (stateful) and their rules (security group referencing), network ACLs (stateless, rule
  order) and the custom network ACL example (ephemeral ports by client). <https://docs.aws.amazon.com/vpc/latest/userguide/subnet-sizing.html>,
  <https://docs.aws.amazon.com/vpc/latest/userguide/vpc-cidr-blocks.html>, <https://docs.aws.amazon.com/vpc/latest/userguide/configure-subnets.html>,
  <https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateway-basics.html>, <https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateway-troubleshooting.html>,
  <https://docs.aws.amazon.com/vpc/latest/userguide/metrics-dimensions-nat-gateway.html>,
  <https://docs.aws.amazon.com/vpc/latest/userguide/security-group-rules.html>,
  <https://docs.aws.amazon.com/vpc/latest/userguide/vpc-network-acls.html>, <https://docs.aws.amazon.com/vpc/latest/userguide/custom-network-acl.html>,
  <https://docs.aws.amazon.com/vpc/latest/userguide/egress-only-internet-gateway.html>
- Amazon VPC pricing (NAT gateway pricing example, US East Ohio; regional NAT gateway billing). <https://aws.amazon.com/vpc/pricing/>
- Amazon EC2 API Reference, error codes (`InvalidSubnet.Conflict`, `InvalidSubnet.Range`).
  <https://docs.aws.amazon.com/AWSEC2/latest/APIReference/errors-overview.html>
- Amazon EC2 instance types, general purpose network specifications (network interfaces, IP addresses per interface).
  <https://docs.aws.amazon.com/ec2/latest/instancetypes/gp.html>
- Amazon EKS User Guide: choosing an instance type (max pods formula and caps), prefixes (contiguous /28s,
  `InsufficientCidrBlocks`); EKS Best Practices, prefix mode for Linux (fragmentation, CIDR reservations); the VPC CNI's
  `misc/eni-max-pods.txt`. <https://docs.aws.amazon.com/eks/latest/userguide/choosing-instance-type.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/cni-increase-ip-addresses-procedure.html>,
  <https://docs.aws.amazon.com/eks/latest/best-practices/prefix-mode-linux.html>,
  <https://github.com/aws/amazon-vpc-cni-k8s/blob/master/misc/eni-max-pods.txt>
- Terraform documentation, `cidrsubnets` function. <https://developer.hashicorp.com/terraform/language/functions/cidrsubnets>
- Lab: `labs/20-cloud/run-d1.sh`, `d1.py`, `tf/cidr`, `tf/vpc`, `net/d1-net.sh`, runs 4 and 5.
