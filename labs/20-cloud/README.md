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

## Part D3: IAM (`run-d3.sh`, runs 5 and 6)

**Status: tested.** `run-d3.sh` (6 checks) passed 6/6 on runs 5 and 6 on 2026-12-01 (Terraform 1.17.1, AWS provider
6.74.0, OpenSSL 3.0.8 in netshoot v0.9, Docker Desktop 29.9.3 with WSL 2). **Time:** about 2 minutes.

```bash
bash labs/20-cloud/run-d3.sh
```

Terraform runs in the container `d3-tf` on a copy of `tf/iam` (an OIDC provider, a CI role with a boundary and a
permissions policy, a third-party role, an SCP; `aws_iam_policy_document` renders every policy offline) in the work
folder `labs/20-cloud/out/d3-DATE-TIME/`, five times with different GitHub subject conditions. `d3.py` holds a model of
AWS's documented evaluation logic, its documented cases, and the OIDC analogue (standard library only); OpenSSL in the
container `d3-ssl` checks the signatures again. Lock file `out/d3.lock`. No host ports, no network namespaces.

| Section | What it does | Measured or computed (runs 5 and 6) |
|---|---|---|
| 1. IAM plans | six resources, five policy documents in the plan JSON; five GitHub subject conditions | exit code 2 for all five, including `*` and no subject, which IAM refuses at creation; flagged only by `d3.py` |
| 2. Evaluation model | 27 cases with outcomes stated in AWS's documentation; 7 deliberately wrong variants | 27/27 matched; every wrong variant failed at least one case |
| 3. Confused deputy | the planned third-party trust policy (`sts:ExternalId` 12345) | vendor with 12345 allowed; 67890, none, or another account denied |
| 4. OIDC | 2048-bit RSA key and JWKS made here; GitHub-style RS256 tokens verified like `AssumeRoleWithWebIdentity` | edited subject, wrong audience, expired: rejected; openssl agreed; branch, environment, organization and no-subject conditions admitted 1, 1, 4 and 5 of 5 tokens |

### Break it

1. Plan with `gh_sub=repo:octo-org/octo-repo:*` and read which tokens get credentials.
2. Remove the Deny on `*log*` buckets from the case `single-explicit-deny` in `d3.py`. What decides it now?
3. Make the mutant `boundary-ignored` the default. Which documented cases fail?
4. Send the vendor's request with `sts:ExternalId` 12345 from another account. Why is it still denied?

### What you should now be able to explain

- The order AWS evaluates policies in, and where an administrator still gets AccessDenied.
- Cross-account access as two evaluations; resource policies by principal type.
- The confused deputy and the external ID.
- OIDC federation for CI, and what each GitHub subject condition admits.

### What the earlier runs taught (D3)

- **Run 1** passed 5 of 6: the openssl check of the edited token verified, because the test fed it the genuine
  main-branch token's signature over byte-identical claims; it now checks the pull-request signature the forged token
  actually carries. **Run 2** repeated run 1 unchanged (the fix had not been applied). **Run 3** passed 5 of 6:
  openssl's error details on stderr were read as its verdict; only its verdict lines are kept now.
- **Review.** A sceptical re-read against the saved AWS and GitHub pages (by the author, not an independent
  reviewer) corrected the chapter's account of token validation: AWS documents the signature check against the
  JWKS, the audience match and the trust conditions, while the issuer and expiry checks in the analogue are standard
  ID-token validation, now labelled as such; and added the wrong-variant test, so that agreeing with the documented
  cases means something. Runs 5 and 6 are of this version, with identical output.

## Part D4: multi-account strategy (`run-d4.sh`, runs 3 and 4)

**Status: tested.** `run-d4.sh` (4 checks) passed 4/4 on runs 3 and 4 on 2026-12-01 (Terraform 1.17.1, AWS provider
6.74.0, Docker Desktop 29.9.3 with WSL 2). **Time:** about 2 minutes.

```bash
bash labs/20-cloud/run-d4.sh
```

Terraform runs in the container `d4-tf` on a copy of `tf/org` (an organization in the layout of AWS's multi-account
whitepaper, with SCPs, an RCP, delegated administrators, an organization trail and Identity Center access) in the work
folder `labs/20-cloud/out/d4-DATE-TIME/`, planned three times: two teams, five teams, and two teams with a duplicate
account email. `d4.py` reads the plans and evaluates the planned guardrails with `d3.py`'s model. Lock file
`out/d4.lock`. No host ports, no network namespaces.

| Section | What it does | Measured or computed (runs 3 and 4) |
|---|---|---|
| 1. Organization plan | OUs, accounts, SCPs and an RCP, attachments, delegated administrators, trail, permission sets, assignments | 50 resources: 8 OUs, 10 accounts, 7 policies, 7 attachments, 2 delegated administrators, 2 permission sets, 10 assignments |
| 2. Vending | two against five teams; a duplicate email | 6 resources per team (3 accounts, 3 assignments); the duplicate planned with exit code 2, found only in the plan JSON |
| 3. Guardrails | planned SCPs along each OU path, the RCP on S3; sizes and attachments against quotas | the matrix in the chapter; the RCP denied an outside account its bucket policy allowed; largest policy at 7.1% of its type's size quota; at most 3 of 10 SCPs and 2 of 5 RCPs per target |

### Break it

1. Attach the region SCP to the root and rerun the matrix. Which accounts change?
2. Drop `FullAWSAccess` from one level in `d4.py`'s paths. What happens below it?
3. Remove the `BoolIfExists` condition from the RCP. What happens to CloudTrail's writes?
4. Plan with ten teams and count resources.

### What you should now be able to explain

- Why many accounts, which OUs, and why the management account stays empty.
- What goes in an SCP, an RCP and an IAM policy, and how a guardrail's effect follows the OU path.
- How accounts are vended, and what plan does not check.

### What the earlier runs taught (D4)

- **Run 1** passed 4 of 4, but with two quotas taken from memory: 5 SCPs per target and 5,120 characters for every
  policy. The saved quota page says SCPs allow 10 per target and 10,240 characters, RCPs 5 (`RCPFullAWSAccess`
  included) and 5,120; `d4.py` now holds both, per type. Before run 1, the guardrail matrix also denied the
  break-glass role in production: the test requests had no `aws:RequestedRegion`, and the region SCP's negated
  condition is true when the key is missing; every request now carries a Region, as real ones do.
- **Review.** A re-read against the saved pages (by the author, not an independent reviewer) corrected the quotas
  above, replaced a statement about `close_on_deletion` with the provider's own documentation (deleting the resource
  only removes the account from the organization unless the flag is set), added the closure quota and 90-day window,
  and removed an unsourced account-creation time. Runs 3 and 4 are of this version, with identical output.

## Part D5: EKS specifics (`run-d5.sh`, runs 3 and 4)

**Status: tested.** `run-d5.sh` (5 checks) passed 5/5 on runs 3 and 4 on 2026-12-01 (Terraform 1.17.1, AWS provider
6.74.0, Docker Desktop 29.9.3 with WSL 2). **Time:** about 2 minutes.

```bash
bash labs/20-cloud/run-d5.sh
```

Terraform runs in the container `d5-tf` on a copy of `tf/eks` (a cluster with a managed node group, core add-ons, an
access entry and a Pod Identity association; or the same in Auto Mode) in the work folder `labs/20-cloud/out/d5-DATE-TIME/`,
planned four times. `d5.py` holds the VPC CNI model, the subnet allocator and the upgrade arithmetic. Lock file
`out/d5.lock`. No host ports, no network namespaces.

| Section | What it does | Measured or computed (runs 3 and 4) |
|---|---|---|
| 1. EKS plans | managed mode, Auto Mode, Auto Mode with block storage off, version 1.99 | 16 and 14 resources; partial Auto Mode refused at plan (exit 1, the provider's rule); version 1.99 planned (exit 2) |
| 2. CNI model | warm-pool rules against the CNI documentation's example tables | 16/16 secondary-IP rows, 19/20 prefix rows; the other row contradicts itself |
| 3. Subnets | m5.large nodes that fit in a /24 and a /20 at 10, 20, 29 and 110 pods per node | /20 at 10 pods: 136 default, 292 with `WARM_IP_TARGET`, 123 with prefixes; 110 pods per node: 31 nodes, 3410 pods |
| 4. Upgrades | 1.33 to 1.37 under EKS's two statements on node versions | 4 control plane steps; 2 node rollouts if kubelets may trail by three, 4 if they must match |

### Break it

1. Set `WARM_ENI_TARGET` to 2 in the subnet model. How many nodes fit in a /20 now?
2. Plan Auto Mode with load balancing off as well as block storage. Does plan accept it?
3. Change the prefix table row the model disagrees with to 2 prefixes and 32 unused. Is the document then consistent?
4. Compute the upgrade from 1.31 to 1.37. How many node rollouts under each reading?

### What you should now be able to explain

- Why nodes hold more addresses than pods, and what each warm-pool setting trades.
- What plan checks for EKS and what it does not.
- Managed node groups, Karpenter and Auto Mode; access entries and Pod Identity.
- An EKS upgrade, and the two things EKS's documentation says about node versions.

### What the earlier runs taught (D5)

- **Runs 1 and 2** passed 5 of 5; between them the upgrade section changed after EKS's update page turned out to
  give two rules for node versions (nodes must match the control plane before each update, and elsewhere kubelets
  1.25+ may trail by three minors): the lab now computes both instead of only the skew policy's.
- **Review.** A re-read against the saved pages (by the author, not an independent reviewer) found that EKS no longer
  offers 1.29 or 1.30 (on 2026-12-01: 1.34 to 1.37 in standard support, 1.31 to 1.33 in extended support), so the
  upgrade example moved to 1.33 to 1.37 and the planned cluster to 1.37; corrected a self-check answer that
  contradicted itself (8 pods hold 20 addresses by default, 30 from 10 pods), and an overstatement that a node holds
  30 addresses whatever it runs; and labelled unsourced Fargate claims as practice. Runs 3 and 4 are of this version,
  with identical output.

## Part D6: load balancers (`run-d6.sh`, runs 4 and 5)

**Status: tested.** `run-d6.sh` (6 checks) passed 6/6 on runs 4 and 5 on 2026-12-01 (Terraform 1.17.1, AWS provider
6.74.0, HAProxy 3.2.9, netshoot v0.9, Docker Desktop 29.9.3 with WSL 2). **Time:** about 2 minutes.

```bash
bash labs/20-cloud/run-d6.sh
```

Terraform runs in the container `d6-tf` on a copy of `tf/lb` (an ALB, an NLB and a GWLB with target groups and
listeners), planned five times, in the work folder `labs/20-cloud/out/d6-DATE-TIME/`. The analogue runs on an internal
Docker network `d6-net` (no outside access, no host ports): HAProxy in `d6-lb` with `net/d6-haproxy.cfg` (its runtime
API on port 9999 of that network only), three backends `d6-b1` to `d6-b3` running `net/d6-backend.py`, and a client
`d6-client`. Lock file `out/d6.lock`.

| Section | What it does | Measured or computed (runs 4 and 5) |
|---|---|---|
| 1. Plans | three load balancer types; four documented constraints | 9 resources; deregistration delay 4000 refused (exit 1); one-subnet ALB, least outstanding requests with slow start, NLB slow start planned (exit 2) |
| 2. Status codes | slow, resetting, malformed, unhealthy and absent targets | 504 after the 3 s server timeout, 502 for reset and malformed responses, 503 for all unhealthy and none in service (an ALB fails open for the first) |
| 3. Client address | HTTP, TCP, TCP with PROXY protocol v2 | the HTTP target saw the client in X-Forwarded-For; TCP only the proxy until PROXY v2 carried the client |
| 4. Draining | a 6 s request on a draining target; the drain period ending first | 200 from the draining target, new requests elsewhere; cut at 3.5-3.6 s (curl exit 52) |
| 5. Cross-zone | the documented rule against AWS's example; other layouts | example reproduced; [1, 3] targets per AZ: the lone target 3x the others with cross-zone off |

### Break it

1. Raise `timeout server` above 5 s and request `/slow?s=5`.
2. Send the PROXY-protocol frontend to the plain TCP port.
3. Plan the NLB's IP target group without `preserve_client_ip` and read the planned value.
4. Compute cross-zone shares for [2, 2, 6] targets per AZ.

### What you should now be able to explain

- ALB, NLB and GWLB, and their target types.
- The causes of an ALB's 502, 503 and 504, and failing open.
- Client addresses through X-Forwarded-For, client IP preservation and PROXY protocol v2.
- Draining, the deregistration delay, and cross-zone load balancing.

### What the earlier runs taught (D6)

- **Run 1** passed 5 of 6: the request meant to be in flight while its target drained was started as a background
  job inside the client container's shell and was not in flight when expected, so the cut never happened (and the
  first draining result could not be trusted either). Both requests now start from the host as background `docker
  exec` calls, and the script confirms the session is on the backend (`show sess`) before draining. **Run 2** behaved
  correctly but failed its check on a newline in the response; **run 3** passed 6 of 6 before a last tidy-up.
- **Review.** A re-read against the saved AWS pages (by the author, not an independent reviewer) changed the design
  and the text: the first configuration combined least outstanding requests with slow start, which AWS documents
  cannot be combined (now a plan variant that plan accepts); ALBs and NLBs fail open when all targets are unhealthy,
  so HAProxy's 503 in that case is labelled as a difference, and a test with no targets in service was added for
  the ALB's real 503; AWS documents a 502 when the deregistration delay ends mid-request, where HAProxy closed the
  connection. Runs 4 and 5 are of this version.

## Part D7: DNS and edge (`run-d7.sh`, runs 2 and 3)

**Status: tested.** `run-d7.sh` (5 checks) passed 5/5 on runs 2 and 3 on 2026-12-01 (Terraform 1.17.1, AWS provider
6.74.0, BIND 9.20.30, Unbound 1.26.2 and nginx 1.26.3 from Debian trixie, Docker Desktop 29.9.3 with WSL 2).
**Time:** about 3 minutes, plus a one-time image build.

```bash
bash labs/20-cloud/run-d7.sh
```

Terraform runs in the container `d7-tf` on a copy of `tf/edge` (Route 53, CloudFront, WAF), planned five times, in the
work folder `labs/20-cloud/out/d7-DATE-TIME/`. The analogues run in `d7-dns` (with `NET_ADMIN` for extra loopback
addresses) and `d7-cache`, from the image `handbook-edge-lab:1` built from `edge.Dockerfile`. Lock file `out/d7.lock`.
No host ports.

| Section | What it does | Measured or computed (runs 2 and 3) |
|---|---|---|
| 1. Plans | hosted zone, alias, failover with a health check, weighted, latency; CloudFront; WAF | 14 resources; CNAME at the apex planned (exit 2); alias TTL, 20 s interval, rate limit 5 refused (exit 1) |
| 2. Failover | BIND plus a health checker plus Unbound; the primary stopped | switch 2.1-2.2, 2.1-2.2 and 5.1 s after the failure; clients at 3.4, 18.2-19.0 and 8.2 s for TTLs 5, 20 and 10 |
| 3. Route 53 | the same model with Route 53's settings | defaults with TTL 60: clients 60-150 s after the failure |
| 4. Cache keys | nginx with three keys, 400 requests | 10, 200 and 347 origin requests |
| 5. Staleness | 5 s TTL; versioned names; invalidation paths | old copy for 5.2-6.0 s; new name fresh; `?v=2` stale with a path-only key; 4,000 / 20 / 0 paths |

### Break it

1. Run the failover analogue with TTL 60 (`d7-failover.sh 1 3 60`).
2. Add `prefetch: yes` to Unbound's configuration.
3. Change the cache origin's `max-age` to 300.
4. Plan with `apex_cname=true` and read what the record would be.

### What you should now be able to explain

- Alias against CNAME; routing policies.
- What DNS failover time consists of, and which part dominates.
- Cache keys and hit ratios; TTLs, invalidation and versioned names.
- Origin protection, WAF and Shield.

### What the earlier runs taught (D7)

- **Before run 1** the failover analogue never switched: Unbound answers NXDOMAIN for the reserved `.test` domain
  unless told `local-zone: "test." nodefault`, and the readiness loop did not fail when the resolver did not
  answer; it now does. The cache analogue's readiness passed on nginx's 502 while the origin was still starting, so
  a version switch went nowhere; it now waits for the origin. **Run 1** passed 5 of 5.
- **Review.** A re-read against the saved pages (by the author, not an independent reviewer) replaced placeholders
  for origin protection and WAF rate limits with what AWS documents (secret header, managed prefix list, VPC origins;
  windows of 1 to 10 minutes and a lowest limit of 10), and removed routing policies the saved pages do not name.
  Runs 2 and 3 are of this version; failover and staleness timings differ by fractions of a second between runs.

## Part D8: storage behaviour (`run-d8.sh`, runs 3 and 4)

**Status: tested.** `run-d8.sh` (5 checks) passed 5/5 on runs 3 and 4 on 2026-12-02 (Terraform 1.17.1, AWS provider
6.74.0, LocalStack 4.4.0, AWS CLI 2.27.0, Docker Desktop 29.9.3 with WSL 2). **Time:** about 2 minutes.

```bash
bash labs/20-cloud/run-d8.sh
```

Terraform runs in the container `d8-tf` on a copy of `tf/storage` (S3 with versioning, Object Lock, lifecycle and
replication; three EBS volumes; EFS), planned six times, in the work folder `labs/20-cloud/out/d8-DATE-TIME/`.
LocalStack's S3 emulation runs in `d8-s3` on the internal network `d8-net`, and `net/d8-s3.sh` runs against it in
`d8-cli` (the AWS CLI image). `d8.py` does the arithmetic. Lock file `out/d8.lock`. No host ports.

| Section | What it does | Measured or computed (runs 3 and 4) |
|---|---|---|
| 1. Plans | S3, EBS, EFS; five documented limits | 13 resources; gp3 throughput 3000 refused (exit 1); IOPS ratio, 100,000 IOPS, 100 GiB st1 and AWS's refused lifecycle example planned (exit 2) |
| 2. S3 API | versions, delete markers, read-after-write, conditional writes, Object Lock | delete marker restored by removal; 412 on second create and stale ETag; locked version not deletable |
| 3. Race | two writers, 20 increments each | blind: 20 of 40; If-Match: 40 of 40 after 31-36 retries |
| 4. Durability | eleven nines as numbers | 10 M objects: one lost per 10,000 years (arithmetic, no check) |
| 5. EBS | gp2 formula against AWS's table; gp3 limits; m5.large limits | all 6 rows reproduced; a 16,000-IOPS volume held to 22% sustained on an m5.large |

### Break it

1. Run `net/d8-s3.sh 50` for more increments.
2. Put the object in governance mode and try to delete it.
3. Compute a 200 GiB gp2 volume's burst and refill times.
4. Plan `gp3_tput=2000` with `gp3_iops=3000`. Is that allowed by AWS's 0.25 MiB/s per IOPS rule?

### What you should now be able to explain

- What durability means and what it does not.
- S3's consistency, versions, conditional writes and Object Lock.
- Why an EBS volume is slow, and when EFS fits.

### What the earlier runs taught (D8)

- **Run 1** passed 5 of 5 with a plan variant moving objects to Standard-IA after 10 days; the saved pages did not
  document a 30-day minimum for that transition, so the variant became AWS's own documented example (Glacier Instant
  Retrieval after 4 days, Deep Archive after 20). MinIO was the planned S3 analogue, but its images could not be
  pulled from Docker Hub or quay.io; LocalStack's S3 emulation replaced it.
- **Review.** A re-read against the saved pages (by the author, not an independent reviewer) updated S3's read rate
  to 11,000 a second per partitioned prefix and gp3's maximums to 80,000 IOPS and 2,000 MiB/s (both changed from older
  figures), corrected Object Lock's modes and a prerequisite link, and dropped an unsourced EFS billing remark. Runs 3
  and 4 are of the final version.

## Part D9: RDS and Aurora reliability (`run-d9.sh`, runs 2 and 3)

**Status: tested.** `run-d9.sh` (4 checks) passed 4/4 on runs 2 and 3 on 2026-12-02 (Terraform 1.17.1, AWS provider
6.74.0, PostgreSQL 16.11 and 18.7, Docker Desktop 29.9.3 with WSL 2). **Time:** about 2 minutes.

```bash
bash labs/20-cloud/run-d9.sh
```

Terraform runs in the container `d9-tf` on a copy of `tf/rds` (a Multi-AZ PostgreSQL instance with blue/green updates
and a read replica, a Multi-AZ DB cluster, Aurora with RDS Proxy), planned three times, in the work folder
`labs/20-cloud/out/d9-DATE-TIME/`. PostgreSQL 16.11 (`d9-old`, `wal_level=logical`) and 18.7 (`d9-new`) run on the
internal network `d9-net`; `net/d9-upgrade.sh` runs inside `d9-new`. Lock file `out/d9.lock`. No host ports. Failover
itself was measured in G16 (`labs/19-disaster-recovery`) and is not repeated.

| Section | What it does | Measured (runs 2 and 3) |
|---|---|---|
| 1. Plans | RDS, a Multi-AZ DB cluster, Aurora, RDS Proxy; two documented rules | 11 resources; 40-day retention refused (exit 1); replica of a source without backups planned (exit 2) |
| 2. Upgrade | logical replication 16 -> 18 with 50 writes a second, then a switchover | 50,000 rows copied in 0.30 s; slot 1,728-3,368 bytes behind; caught up 0.09-0.10 s after writes stopped; write gap 0.20 s; no rows lost |
| 3. Sequences | the first insert on 18 before and after setval | duplicate key on id 1, then inserts succeed |

### Break it

1. Add a column on 16 during replication and watch the subscription's worker log.
2. Write to 18 before disabling the subscription.
3. Raise the writer to 500 inserts a second.
4. Replace `setval` with nothing and run the writer on 18 for longer.

### What you should now be able to explain

- Multi-AZ instances, Multi-AZ DB clusters, read replicas and Aurora by failover time and data loss.
- Point-in-time recovery and what it creates.
- A major-version upgrade by logical replication and why sequences need a step.

### What the earlier runs taught (D9)

- **Before run 1** the upgrade script printed empty timings (the PostgreSQL image has no `bc`; `awk` now does the
  arithmetic) and `pgbench` ignored SIGINT and wrote for its whole 60 s, so the switchover was measured after the
  writer finished anyway; the writer now runs a fixed 10 s, and lag is read from the replication slot. **Run 1**
  passed 4 of 4.
- **Review.** A re-read against the saved AWS and PostgreSQL pages (by the author, not an independent reviewer)
  labelled in-place upgrade downtime as practice (AWS's upgrade page does not state it) and the RPO column as
  inferred from each replication mode. Runs 2 and 3 are of this version, with the same results.

## Part D10: Resilience, multi-AZ and multi-Region (`run-d10.sh`, runs 2 and 3)

**Status: tested.** `run-d10.sh` (4 checks) passed 4/4 on runs 1, 2 and 3 on 2026-12-02 (Terraform 1.17.1, AWS
provider 6.74.0, HAProxy 3.2.9, netshoot v0.9, Docker Desktop 29.9.3 with WSL 2). **Time:** about 2 minutes.

```bash
bash labs/20-cloud/run-d10.sh
```

Terraform runs in the container `d10-tf` on a copy of `tf/resilience` (two Regions through two provider blocks: an
Auto Scaling group across three AZs, an ALB and a target group in each; a DynamoDB global table; Route 53 failover
records with a health check), planned twice, in the work folder `labs/20-cloud/out/d10-DATE-TIME/`. The analogue runs
on the internal network `d10-net`: three backends `d10-a`, `d10-b`, `d10-c` (`net/d10-backend.py`, 0.1 s of work per
request), HAProxy `d10-lb` (`net/d10-haproxy.cfg`: `maxconn 10` per server, `timeout queue 1s`, a runtime API on
port 9999 inside the network) and a client `d10-client` running `net/d10-load.py`. Lock file `out/d10.lock`. No host
ports.

| Section | What it does | Measured (runs 2 and 3) |
|---|---|---|
| 1. Plans | a primary Region sized for static stability, a warm standby, a global table, failover records; desired above maximum | 13 resources (exit 2); desired 9 with maximum 6 planned (exit 2) |
| 2. Analogue | open-loop load at 150, 200 and 240 requests a second; one of three backends removed at 6 s | 6-8 requests in flight cut each time; after: 150 no change, 200 p99 0.198-0.225 s, 240 shed 10.4-10.6% with 503 and median 1.08-1.09 s |
| 3. Computed | sizing per number of AZs, serial and redundant availability, standby vCPUs | 8, 6, 8, 6 instances for 2, 3, 4, 6 AZs; standby 6 vCPUs, 12 needed after failover |

### Break it

1. Run the load generator at 290 requests a second.
2. Set `timeout queue 5s` and rerun at 240.
3. Remove `shutdown sessions` from `net/d10-load.py`.
4. Change the load in `d10.py compute` to 10 instances.

### What you should now be able to explain

- What fails with an AZ, and why the capacity left decides the outcome.
- Static stability, and the control plane against the data plane during recovery.
- Serial and redundant availability, DR strategies, cells, and quotas in the standby Region.

### What the earlier runs taught (D10)

- **Before run 1** a trial killed a backend container from the host. Host and client clocks differ, so requests cut
  by the kill landed in the "before" phase. The load generator now removes the backend itself through HAProxy's
  runtime API at an exact moment, so the phases are clean. **Runs 1 to 3** passed 4 of 4 with the same pattern.

## Part D11: cost model from AWS's published prices (`run-d11.sh`, runs 1 and 2)

**Status: tested.** `run-d11.sh` passed 9/9 (run 1, from the committed snapshot) and 10/10 (run 2, with `--refresh`,
which downloaded AWS's price files again and rebuilt a snapshot identical to the committed one) on 2026-12-03.

```bash
bash labs/20-cloud/run-d11.sh             # seconds
bash labs/20-cloud/run-d11.sh --refresh   # about 400 MB of downloads (the Savings Plans file is most of it)
```

`d11_prices.py` reads AWS's own price files for US East (Ohio): the EC2 on-demand price map behind the pricing
page, the Price List bulk files AWSComputeSavingsPlan, AWSDataTransfer, AmazonEKS and AmazonCloudWatch, and the Spot
Instance Advisor data, and writes `d11-prices.json` (9 KB, with each source's URL and publication date). NAT gateway
rates are AWS's VPC pricing example, as in D1. `d11.py` applies them to an **assumed** reference platform
(constants at the top) and prints the bill, each optimisation in order, every Savings Plan's discount and break-even
usage, the Spot Advisor bands, and unit cost. Everything is computed; nothing runs on AWS.
