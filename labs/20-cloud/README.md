# Lab 20: cloud (AWS) without an account

Part D's labs. The handbook has no AWS account in its labs (`DECISIONS.md` D-015), so each lab does what is honest
without one: Terraform with the real AWS provider for plans (never applied), computations from AWS's published
limits, and Linux analogues for the network behaviour behind AWS features. Anything specific to AWS is from AWS's
documentation and labelled as such in the chapters.

## Prerequisites

- Docker (Docker Desktop with WSL 2 was used), bash (Git Bash on Windows) and Python 3 on the host (standard library).
- Images: `hashicorp/terraform:1.17.1`, `nicolaka/netshoot:v0.9`. The first run downloads the AWS provider
  (6.74.0) into the Docker volume `d1-tfcache`, which is kept between runs (`docker volume rm d1-tfcache` to remove it);
  Terraform only uses that cache because `tf/vpc/.terraform.lock.hcl` and `tf/conn/.terraform.lock.hcl` are committed;
  `run-d2.sh` shares the volume.
- The netshoot image uses `iptables-legacy`; a host kernel without the legacy iptables modules may not run D1's
  sections 4 and 5 or D2's section 6.

## Part D1: VPC design (`run-d1.sh`, runs 4 and 5)

**Status: tested.** `run-d1.sh` (7 checks) passed 7/7 on runs 4 and 5 on 2026-11-30 (Terraform 1.17.1, AWS provider
6.74.0, Docker Desktop 29.9.3 with WSL 2). **Time:** about 3 minutes.

```bash
bash labs/20-cloud/run-d1.sh
```

Terraform runs in the container `d1-tf` on copies of `tf/cidr` (outputs only, no provider) and `tf/vpc` (a three-AZ
VPC with the AWS provider and dummy credentials) in the work folder `labs/20-cloud/out/d1-DATE-TIME/`, which keeps the
plans, their JSON and `d1.py`'s checks. Sections 4 and 5 run `net/d1-net.sh` in a privileged `nicolaka/netshoot`
container, `d1-net`, in network namespaces only (nothing changes on the host). Lock file `out/d1.lock`. No host ports.

| Section | What it does | Measured or computed (runs 4 and 5) |
|---|---|---|
| 1. CIDR plan | nine subnets from a /16 with `cidrsubnets()` in two orders, IPv6 /64s from a /56; checked with `ipaddress` | small first skipped 7424 addresses for alignment, largest first none; /24 251 usable, /19 8187 |
| 2. VPC plan | three AZs, three tiers, NAT per AZ or shared, a broken design, a malformed CIDR | 32 against 26 resources (NAT 3/1, EIP 3/1, route tables 5/3); overlapping, out-of-range and /29 subnets planned with exit code 2; malformed CIDR rejected, exit 1 |
| 3. EKS addressing | max-pods formula against published values; nodes per /19; fragmentation simulated (uniform scatter) | formula matched every type checked; prefix mode at most 72 nodes of 110 pods; 25% of a /19 in use: 6141 addresses free, 3 whole /28s (expected 5.1), 0 nodes by prefix |
| 4. Filtering | stateless boundary rules against stateful instance rules (iptables) | reply dropped without the ephemeral range (32768-60999); stateful allowed it with no rule |
| 5. Source NAT | 100 NAT source ports, 130 connections to one destination, then another | 100 succeeded, 30 timed out; 100 more to a second destination |

### Break it

1. Put a /24 between the second and third /19 in `tf/cidr`'s `large_first`. How many addresses are skipped?
2. Plan with `nat_per_az=false` and read which route table the private subnets in AZ b and c use.
3. Change the NAT range in `net/d1-net.sh` to 20000-20009. How many connections succeed per destination?
4. Use 32768-61000 (AWS's figure for Linux) as the stateless inbound range. Does it match this kernel's range?

### What you should now be able to explain

- What makes a subnet public, private or isolated, and how to allocate CIDR blocks without waste.
- Why `terraform plan` is not a validation of a network design.
- Why stateless rules need ephemeral port ranges, and why source NAT runs out per destination.
- How EKS pods consume subnet addresses, and why prefix mode needs contiguous space.

### What the earlier runs taught (D1)

- **Run 1** passed 6 of 7: the first four HTTP requests (about 12 s) ran before the test web server listened; the
  script now waits for each server to answer, and the checks require that it did.
- **Run 3** (after the review) passed 5 of 7: a literal malformed CIDR in a resource with `count = 0` failed
  validation for every plan; it is now passed as a variable only for the malformed plan.
- **Review.** An independent review after run 2 found that the provider cache was never used (Terraform
  skips the plugin cache without a lock file; `tf/vpc/.terraform.lock.hcl` is now committed and later runs log "from the
  shared cache directory"), that "plan does not validate CIDRs" overclaimed (the provider rejects malformed blocks, now
  a measured case, while overlap, size and containment still pass), that the broken design lacked the case AWS's
  `InvalidSubnet.Range` documents (a /29 is now added), that the fragmentation check could not fail (it now compares the
  simulation with its own expectation), and that the stateful test could pass if its server never started (every
  server's readiness is now required). Text corrections: route-table definitions of private and isolated subnets, IPv6
  VPC block sizes, regional NAT gateways, the NAT troubleshooting fixes and the CloudWatch metrics page, the managed
  node group cap in both addressing modes, and two self-check answers. Runs 4 and 5 are of this version.

## Part D2: connectivity (`run-d2.sh`, runs 3 and 4)

**Status: tested.** `run-d2.sh` (8 checks) passed 8/8 on runs 3 and 4 on 2026-12-01 (Terraform 1.17.1, AWS provider 6.74.0,
Docker Desktop 29.9.3 with WSL 2). **Time:** about 3 minutes.

```bash
bash labs/20-cloud/run-d2.sh
```

Terraform runs in the container `d2-tf` on a copy of `tf/conn` (one configuration, three modes: a peering mesh, a
transit gateway hub, PrivateLink; with its lock file, so the provider comes from the shared cache volume
`d1-tfcache`) in the work folder `labs/20-cloud/out/d2-DATE-TIME/`, which keeps the plans, their JSON and `d2.py`'s
summaries. Sections 4 to 6 run `net/d2-net.sh` in a privileged `nicolaka/netshoot` container, `d2-net`, in network
namespaces only. Lock file `out/d2.lock`. No host ports.

| Section | What it does | Measured or computed (runs 3 and 4) |
|---|---|---|
| 1. N VPCs | full mesh against one transit gateway, from AWS's quotas | largest mesh 51 VPCs at the default quota, 126 at the maximum; 200 VPCs: 19,900 peerings, 199 per VPC |
| 2. Peering plans | meshes of 4 and 10; a mesh of 4 with two VPCs on the same CIDR | 6 and 45 peerings, 12 and 90 routes (formula); the overlapping peering planned with exit code 2, found only in the plan JSON |
| 3. Hub and PrivateLink plans | transit gateway for 10 VPCs (isolated plus shared services); provider and consumer on the same CIDR with endpoints | 74 resources against the mesh's 145: 10 attachments, 2 route tables, 10 associations, 11 propagations, 1 route per VPC; 5 interface endpoints over 2 subnets = 10 network interfaces, the S3 gateway endpoint none |
| 4. Peering analogue | A, B, C in a line, routes on both sides of each link | A never reached C through B (IpInAddrErrors in B +3 in both runs); forwarding in B was not enough without a route back from C |
| 5. Transit gateway analogue | policy routing in a hub: `ip rule iif` as association, per-table routes as propagation | spokes reached shared services, not each other; one-sided propagation let requests in and dropped replies (IpExtInNoRoutes in the hub +4 in both runs) |
| 6. PrivateLink analogue | both VPCs on 10.0.1.0/24; endpoint 10.0.1.50 and load balancer 10.0.1.20 each rewriting the source | the provider's address answered locally in the consumer; the endpoint reached the provider, which logged 10.0.1.20 and could not connect back |

### Break it

1. Give C its route back to 10.1.0.0/16 in section 4 but leave B's forwarding off. Does A reach C?
2. Associate spoke-3 with the shared table in section 5. What can it reach?
3. Plan the mesh and the hub with `n=12` and compare routes and resources.
4. Remove the "load balancer's" SNAT in section 6. What does the provider see, and where do its replies go?

### What you should now be able to explain

- Why peering is not transitive, and what a hub has that a peering lacks.
- How many VPCs a mesh can hold, and what a transit gateway costs instead.
- Association against propagation, and why a one-sided propagation breaks replies.
- How PrivateLink connects overlapping networks, and what the provider sees.

### What the earlier runs taught (D2)

- **Run 1** passed 6 of 8, both failures in the harness: two checks were written as Python statements, which the
  script's `eval`-based JSON helper cannot run; they are now expressions. The measured values were already right.
- **Review.** A sceptical re-read of the lab and the text against the saved AWS pages after run 2 (by the author,
  not an independent reviewer this time) corrected: gateway endpoints cannot be used from any peered VPC (no
  edge-to-edge routing), not only from other Regions; "peering has no hourly charge" became what the whitepaper
  says (it lists data transfer only); the peering analogue now says that B's forwarding is switched off to model
  AWS's rule, with the counter showing where the packets stop; the plan counts are described as confirming the
  configuration's shape, not as findings about AWS; and endpoint acceptance is optional for the provider, not
  required. Runs 3 and 4 are of this version.
