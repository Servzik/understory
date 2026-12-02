# Part D cheat sheet: cloud (AWS)

Sections are added as each Part D chapter is written. Written so far: D1 to D12 (Part D complete).

## D1 VPC design

**The 60-second version.** Route tables make subnets public (route to an internet gateway), private (none; egress via NAT,
egress-only gateway for IPv6) or isolated (local route only). Allocate CIDRs largest first; AWS keeps 5 addresses per subnet;
size EKS subnets for pods. Security groups are stateful, NACLs stateless (open ephemeral ports inbound). Zonal NAT
gateways (one per AZ) charge per hour and per GB and run out per destination. Plan checks CIDR syntax, not design.

| | |
|---|---|
| Sizes | IPv4 /16 to /28; 5 reserved: /24 251, /19 8187 usable; IPv6 VPC /44 to /60, subnets to /64 |
| Order (computed) | small first skipped 7424 addresses; largest first none |
| Plan (measured) | malformed CIDR rejected; overlapping, out-of-range and /29 subnets planned (exit 2) |
| NAT | zonal (or regional); 55,000 per destination per address; 5 to 100 Gbps; analogue: 100 of 130 with 100 ports |
| NACL | stateless; inbound 1024-65535 for replies (this kernel: 32768-60999) |
| EKS | max pods = ENIs x (IPs per ENI - 1) + 2; prefix mode needs whole /28s |

## D2 Connectivity

**The 60-second version.** Peering is one-to-one, not transitive, no edge-to-edge, no overlap; a full mesh tops out at
126 VPCs. A transit gateway is the hub: associate each attachment with one route table, propagate into others, and
remember replies use the other side's table. PrivateLink exposes one service one way across overlapping CIDRs; the
service sees the load balancer. Gateway endpoints (S3, DynamoDB) are free routes; interface endpoints cost per AZ-hour.

| | |
|---|---|
| Peering | 50 per VPC (up to 125); same-AZ data free; MTU 9001 in Region, 8500 across |
| Mesh (computed) | n(n-1)/2; 200 VPCs: 19,900 peerings, 199 per VPC |
| Plans (measured) | mesh of 10: 145 resources, 90 routes; hub: 74 resources, 1 route per VPC; overlap planned with exit 2 |
| TGW | 5,000 attachments, 20 tables, 10,000 routes; subnet per AZ; appliance mode; example $0.05/h, $0.02/GB |
| PrivateLink | NLB + endpoint service; consumer-side addresses; proxy protocol v2 for client IP |
| Endpoints | gateway: route, free, this VPC; interface: ENI per AZ, private DNS, 50 per VPC |
| Hybrid | VPN 2 tunnels x 1.25 Gbps (5 large); Direct Connect 1/10/100/400 Gbps; private, public, transit VIFs |

## D3 IAM

**The 60-second version.** Default deny; an explicit Deny anywhere wins. SCPs need an Allow at every level and never
grant; boundaries and session policies cap; identity or (same account) resource policies grant; cross-account needs
both accounts. Roles: trust plus permissions, temporary credentials from STS. External IDs stop confused deputies.
CI uses OIDC with an exact subject condition.

| | |
|---|---|
| Order | Deny anywhere; SCP Allow every level; resource policy (user/session); identity; boundary; session |
| Cross-account | caller's identity side AND resource policy |
| Conditions | AND across operators and keys, OR across values; missing key false, negated true |
| STS | 1 h default, up to 12 h; chaining 1 h; GetSessionToken up to 36 h |
| Third parties | vendor-issued `sts:ExternalId`; services: `aws:SourceArn` / `aws:SourceAccount` |
| GitHub OIDC | aud `sts.amazonaws.com`; exact `sub`; environment jobs change the subject |
| Lab | 27/27 documented cases, 7/7 wrong variants caught; plan accepted `*` and missing subjects |

## D4 Multi-account strategy

**The 60-second version.** Accounts are the boundary for blast radius, access, quotas and cost: use many. Keep the
management account empty (SCPs do not restrict it). OUs: Security, Infrastructure, Workloads (Prod, NonProd),
Sandbox, Suspended, Policy Staging. SCPs cap our principals, RCPs cap what is done to our resources, IAM grants.
Vend accounts through a pipeline, into their OU, with a baseline.

| | |
|---|---|
| Core accounts | log archive (org trail), security tooling (delegated admin), network, shared services |
| New account | unique email; `OrganizationAccountAccessRole`; place in OU first |
| Guardrails | deny leave, protect logging, Regions (exempt global services), no root user; RCP S3 perimeter |
| Vending (planned) | 6 resources per team; duplicate email planned without error |
| Guardrails (computed) | Workloads-only rules hit only prod; Suspended denies all; management unaffected |
| Control Tower | landing zone, controls, Account Factory (AFT for Terraform) |

## D5 EKS specifics

**The 60-second version.** AWS runs the control plane; you run nodes and add-ons unless Auto Mode. Every pod takes a VPC
address and ipamd keeps a whole spare ENI by default, so nodes hold far more addresses than pods. Prefixes raise pods
per node, not addresses per subnet. Access entries for people, Pod Identity for workloads. Upgrade one minor at a time;
14 months of standard support, then six times the price.

| | |
|---|---|
| Warm pool | WARM_ENI_TARGET=1 default; WARM_IP_TARGET + MINIMUM_IP_TARGET for small subnets; WARM_PREFIX_TARGET=1 |
| Model (computed) | m5.large holds 30 addresses from 10 pods; /20 at 10 pods/node: 136, 292 tuned, 123 prefixes |
| Nodes | MNG (15-minute join and drain), Karpenter (consolidation, drift, 10% budget), Auto Mode |
| Identity | access entries (`API` mode); Pod Identity (pods.eks.amazonaws.com) or IRSA |
| Versions | 14 + 12 months; $0.10 / $0.60 per cluster-hour; rollback within 7 days |
| Upgrades (computed) | 1.33 to 1.37: 4 control plane steps; nodes 2 or 4 rollouts (EKS says both) |

## D6 Load balancers

**The 60-second version.** ALB for HTTP routing (client in X-Forwarded-For), NLB for TCP/UDP and static IPs (client
IP preserved or in PROXY v2), GWLB for appliances. ALB 502: target closed or broke the connection or was deregistered
mid-request; 503: no registered targets (all unhealthy fails open); 504: timeouts. Chain timeouts, drain longer than
requests, balance AZs.

| | |
|---|---|
| 502 / 503 / 504 | closed, malformed, deregistered / no targets / 10 s connect, idle timeout |
| Timeouts | ALB idle 60 s; NLB TCP idle 350 s; target keep-alive above the idle timeout |
| Draining | dereg delay 300 s default (0-3600); slow start (ALB, not with LOR) |
| Client IP | ALB: XFF; NLB: preservation (off for ip + TCP/TLS) or PROXY v2 |
| Cross-zone | ALB on; NLB, GWLB off; uneven AZs overload the small AZ's targets |
| Lab | plan refused delay 4000 only; analogue 504 at the timeout, 502s, drain vs cut |

## D7 DNS and edge

**The 60-second version.** Aliases for AWS targets and the apex. DNS failover = detection (30 or 10 s x threshold 3) +
TTL + client caching: minutes, and the TTL often dominates. Cache keys hold only what changes the response; versioned
names instead of invalidation; 1,000 free paths a month, `*` counts once. Lock origins to CloudFront; WAF and Shield on
the edge.

| | |
|---|---|
| Alias / CNAME | apex, free, target TTL / not at apex, charged |
| Health checks | 30 s or 10 s; threshold 3; unhealthy at 18% or fewer healthy |
| Failover (computed) | defaults, TTL 60: 60-150 s; analogue TTL 20: client at 18-19 s |
| Cache key (analogue) | 10 / 200 / 347 origin requests for path / +query / +language |
| TTL and invalidation | 24 h default without policy; versioned names; `*` = 1 path |
| Origin | OAC for S3; secret header, prefix list or VPC origins for ALBs |
| WAF | us-east-1 for CloudFront; rate window 1-10 min, limit at least 10 |

## D8 Storage behaviour

**The 60-second version.** Eleven nines is about storage faults, not your deletes: versioning, Object Lock, replication.
S3 is strongly consistent, one key at a time, last writer wins unless conditional. EBS is as fast as the lowest of
volume, burst credits, instance limit and initialization. EFS is shared NFS across AZs.

| | |
|---|---|
| S3 | 11 nines, 99.99%; 3,500 writes / 11,000 reads per s per partitioned prefix |
| Concurrency (analogue) | blind 20 of 40; If-Match 40 of 40 with retries |
| Protection | versioning (markers), Object Lock compliance/governance, replication (RTC 99.9% in 15 min) |
| gp3 / gp2 | 3,000 IOPS included, up to 80,000 / 3 IOPS/GiB, burst on 5.4 M credits |
| Instance | m5.large EBS 3,600 sustained, 18,750 for 30 min a day |
| EFS | NFSv4, multi-AZ, ~1 ms read, ~2.7 ms write |

## D9 RDS and Aurora

**The 60-second version.** Multi-AZ instance: synchronous standby, no reads, 60-120 s failover via DNS. Multi-AZ
cluster: two readable standbys, semisynchronous, under 35 s. Aurora: six-way storage, up to 15 replicas, under 60 s.
Read replicas are asynchronous. PITR makes a new instance. Blue/green upgrades: freeze DDL, mind sequences.

| | |
|---|---|
| Failover | instance 60-120 s; cluster under 35 s; Aurora under 60 (often 30); clients: DNS TTL 60 s |
| Backups | 0-35 days; logs every 5 min; PITR = new instance |
| Blue/green | switchover usually under 1 min; PostgreSQL logical: no DDL/DCL, sequences bumped |
| Lab | 16 -> 18 logical: no loss; duplicate key until setval |

## D10 Resilience

**The 60-second version.** When an AZ fails, everything zonal in it goes; what decides the outcome is capacity left.
Static stability: provision load x N/(N-1), run at most (N-1)/N, nothing to launch. Recover on the data plane
(pre-created failover records, ARC), not the control plane (launches, DNS edits). Serial availabilities multiply;
redundant failures multiply. DR from backup/restore to active/active. Quotas are per Region: raise the standby's ahead.

| | |
|---|---|
| Static stability | 3 AZs: 1.5x load, at most 67%; 4 AZs: 1.33x, 75%; keep last known state |
| Control plane | launch, scale, edit records (Route 53's in us-east-1); data plane: traffic, DNS answers, health checks |
| ARC | routing controls (data plane); zonal shift 1 min-3 days, prescale first |
| Availability | 3 x 99.9% serial = 99.7%; 2 x 99% redundant = 99.99%; rough, assumes independence |
| DR | backup/restore h/24 h · pilot light min/tens of min · warm standby s/min · active/active ~0 |
| Global tables | MREC async, last writer wins · MRSC sync, exactly 3 Regions |
| Lab (analogue) | lose 1 of 3: 50% fine, 67% slower, 80% shed 10.4-10.6% |

## D11 Cost optimisation and FinOps

| | |
|---|---|
| Order | usage first (rightsize, endpoints, in-zone, telemetry), then rate (Spot, commitments, Graviton) |
| m7i.xlarge, Ohio | on-demand $0.2016/h; CSP 1y NU $0.14811 (26.5% off, break-even 73.5%); EC2 ISP 3y AU $0.07959 (60.5%) |
| Spot | savings and interruption are separate; diversify pools; price-capacity-optimized; 2-minute notice |
| Transfer | cross-AZ $0.01/GB each way; NAT $0.045/GB; S3 gateway endpoint free; egress from $0.09/GB |
| Telemetry | CloudWatch Logs $0.50/GB ingested |
| FinOps | Inform -> Optimize -> Operate; unit cost; owners and budgets |

## D12 GCP and Azure equivalents

| | AWS | GCP | Azure |
|---|---|---|---|
| Container | account | project | subscription |
| Network | regional VPC | global VPC, regional subnets | regional VNet, subnets span zones |
| Peering | non-transitive | non-transitive | nontransitive |
| Access | IAM + SCPs | IAM on org > folders > projects | Entra ID + RBAC at 4 scopes + Azure Policy |
| Pod identity | IRSA / Pod Identity | Workload Identity Federation | Entra Workload ID |
| Pod IPs | VPC CNI | VPC-native alias IPs | CNI Overlay (kubenet retires 2028-03-31) |
