# Lab 20: cloud (AWS) without an account

Part D's labs. The handbook has no AWS account in its labs (`DECISIONS.md` D-015), so each lab does what is honest
without one: Terraform with the real AWS provider for plans (never applied), computations from AWS's published
limits, and Linux analogues for the network behaviour behind AWS features. Anything specific to AWS is from AWS's
documentation and labelled as such in the chapters.

## Prerequisites

- Docker (Docker Desktop with WSL 2 was used), bash (Git Bash on Windows) and Python 3 on the host (standard library).
- Images: `hashicorp/terraform:1.17.1`, `nicolaka/netshoot:v0.9`. The first run downloads the AWS provider
  (6.74.0) into the Docker volume `d1-tfcache`, which is kept between runs (`docker volume rm d1-tfcache` to remove it);
  Terraform only uses that cache because `tf/vpc/.terraform.lock.hcl` is committed.
- The netshoot image uses `iptables-legacy`; a host kernel without the legacy iptables modules may not run sections 4
  and 5.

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
