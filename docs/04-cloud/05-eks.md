# D5 EKS specifics

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-12-01
**Prerequisites:** [D1](01-vpc-design.md) (subnets, the max-pods formula, prefixes), [D3](03-iam.md) (roles, trust
policies, OIDC); [C23](../03-kubernetes/23-cluster-operations.md) (upgrades and version skew, measured on kind);
[C19](../03-kubernetes/19-rbac-identity.md) (RBAC and workload identity).

**Progress**

- [ ] I can say what EKS runs for me (the control plane) and what stays mine (nodes, add-ons, upgrades), and how Auto
      Mode moves that line
- [ ] I can explain why pods run out of IP addresses, with the VPC CNI's warm pool settings and prefix delegation
- [ ] I can compare managed node groups, Karpenter and Auto Mode
- [ ] I can grant people access with access entries and workloads AWS access with Pod Identity (or IRSA)
- [ ] I can plan an EKS upgrade, including what EKS's own documentation says about node versions
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

EKS is where Part C's Kubernetes meets Part D's AWS, and most EKS incidents happen at that seam: pods stuck because
the subnet is out of addresses, a node group upgrade stuck on a PodDisruptionBudget, a team locked out after the
`aws-auth` ConfigMap was edited, a version that fell out of standard support and started costing six times as much
(practice). Interviewers ask "why do pods run out of IPs?", "how is max-pods computed?", "managed node groups,
Karpenter or Auto Mode?" and "how do you upgrade EKS?". The lab has no AWS account (`DECISIONS.md` D-016): it plans an
EKS cluster both ways with the real AWS provider, checks a model of the VPC CNI's warm pool against the example tables
in the CNI's own documentation, uses that model to see how fast subnets run out, and works out upgrade paths from the
documented rules. Everything AWS-specific is from AWS's documentation.

## Mental model

```text
 control plane     AWS's: at least two API server instances and three etcd instances across three AZs; it
                   reaches your VPC through ENIs in your subnets; $0.10 per cluster-hour in standard support
 data plane        managed node groups (EC2 Auto Scaling groups EKS drains and replaces), Karpenter (provisions
                   nodes for pending pods), Fargate, or Auto Mode (AWS runs nodes, autoscaling, CNI, storage and
                   load-balancer drivers, with Karpenter underneath)
 pod networking    VPC CNI: every pod gets a VPC address from the node's subnet, through ENIs and either secondary
                   IPs or /28 prefixes; ipamd keeps a warm pool (WARM_ENI_TARGET=1 by default)
 max pods          ENIs x (IPs per ENI - 1) + 2 (m5.large: 29); with prefixes, capped (110 under 30 vCPUs)
 people            access entries + access policies (or Kubernetes groups); the aws-auth ConfigMap is legacy
 workloads -> AWS  EKS Pod Identity (an agent on each node, trust principal pods.eks.amazonaws.com) or IRSA (an
                   OIDC provider per cluster, AssumeRoleWithWebIdentity, D3)
 versions          14 months standard support, 12 more extended ($0.60 per cluster-hour, on by default), then
                   auto-upgraded; the control plane moves one minor at a time
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d5.sh` in `labs/20-cloud`) plans `tf/eks` with Terraform 1.17.1 and
the AWS provider 6.74.0 and does its arithmetic in `d5.py`. Figures are from runs 3 and 4 (5 checks, all passed in each);
the lab page lists what the earlier runs taught.

### What EKS runs, and what you run (documentation, planned)

AWS runs the control plane: at least two API server instances and three etcd instances across three Availability
Zones, replaced automatically when one fails. It reaches the nodes through network interfaces it places in your
subnets, and an upgrade needs up to five free addresses there for new ones. You run the data plane and the add-ons,
unless you choose **Auto Mode**, where AWS manages the nodes' lifecycle (immutable AMIs with SELinux enforcing and a
read-only root file system, patching, upgrades that respect PodDisruptionBudgets), autoscaling with Karpenter, pod
networking, block storage and load balancer integration; it is billed per instance on top of EC2.

The lab planned the same cluster both ways with dummy credentials. Managed mode: the cluster (authentication mode
`API`, so access entries only), a managed node group of m5.large, the four core add-ons (VPC CNI with
`ENABLE_PREFIX_DELEGATION` and `WARM_PREFIX_TARGET` passed as its configuration, CoreDNS, kube-proxy, the Pod Identity
agent), an access entry with the cluster admin access policy, and a Pod Identity association: 16 resources. Auto
Mode: compute, block storage and load balancing switched on, no node group and no add-ons to install: 14. Plan caught
one mistake and not another:

```text
Auto Mode with block storage off: exit code 1: compute_config.enabled, kubernetes_network_config.elastic_load_balancing
  .enabled, and storage_config.block_storage.enabled must all be set to either true or false
Kubernetes version 1.99: exit code 2, Plan: 16 to add
```

The provider enforces its own consistency rules; it does not know which Kubernetes versions EKS offers.

### Why pods run out of IP addresses (documentation, computed)

With the VPC CNI every pod takes an address from its node's subnet. `ipamd`, the CNI's daemon on each node, keeps a
**warm pool** so new pods start without waiting for EC2: by default `WARM_ENI_TARGET=1` keeps one whole spare ENI's
worth of addresses attached. That is why a node uses far more addresses than it has pods. For small subnets the CNI's
documentation suggests `WARM_IP_TARGET` with `MINIMUM_IP_TARGET` (slightly above the pods you expect), warning that
it multiplies EC2 API calls, which can be throttled for the whole cluster, and that attaching an ENI can take up to 10
seconds. With **prefix delegation**, ENI slots hold /28 prefixes (16 addresses) instead of single addresses, which
raises max pods per node but allocates whole prefixes: `WARM_PREFIX_TARGET=1` keeps one spare /28.

The lab wrote those rules as a model and checked it against the example tables in the CNI's documentation:

```text
secondary-IP mode   16 of 16 rows reproduced (ENIs, secondary IPs, unused IPs)
prefix mode         19 of 20 rows reproduced (attached prefixes, unused IPs); the other row contradicts itself:
                    t3.small, WARM_IP_TARGET=7, MINIMUM_IP_TARGET=20, 0 pods lists 1 attached prefix but 2 in its
                    Prefixes-per-ENI column, and the document's rule that a minimum of 20 behaves like 32 gives 2
```

Then the model asked how many m5.large nodes fit in a subnet before addresses run out (AWS's five reserved addresses
excluded; prefixes need whole aligned /28 blocks):

```text
addresses one node holds        10 pods   20 pods   29 pods
default (WARM_ENI_TARGET=1)        30        30        30
WARM_IP_TARGET=2, minimum pods+2   14        25        30
prefixes, WARM_PREFIX_TARGET=1     33        49        49

nodes (pods) in a /20           10 pods/node   20 pods/node   29 pods/node   110 pods/node
default                          136 (1360)     136 (2720)     136 (3944)          -
WARM_IP_TARGET                   292 (2920)     163 (3260)     136 (3944)          -
prefixes                         123 (1230)      83 (1660)      83 (2407)       31 (3410)
```

Three lessons, all from the model: the default held all 30 of a node's addresses from 10 pods up; tuning the warm
pool more than doubled the nodes a subnet could hold at low density; and prefix mode is about density per node, not
address economy: at 110 pods per node it fitted 3,410 pods on 31 nodes, where secondary-IP mode needs 136 nodes for
3,944. EKS's best practices list the remedies for exhaustion: IPv6 first; size VPCs and subnets for growth (eksctl
creates /19s); custom networking with pods in secondary CIDRs such as 100.64.0.0/10; more subnets through enhanced
subnet discovery; and the warm pool settings above.

### Nodes: managed node groups, Karpenter, Auto Mode (documentation)

**Managed node groups** are Auto Scaling groups that EKS creates, drains and replaces. An update has four phases
(setup, scale up, upgrade, scale down); by default new nodes come up before old ones are drained, each new node must
join within 15 minutes, and a drain that does not finish in 15 minutes fails the update with `PodEvictionFailure`
unless forced. PodDisruptionBudgets are not respected when nodes go because of AZ rebalancing or a lower desired
count. **Karpenter** watches for unschedulable pods and launches instances that fit them, from flexible NodePools
rather than many node groups, and disrupts nodes by consolidation (empty or underused nodes, cheaper replacements),
drift and expiry, rate-limited by NodePool disruption budgets (by default `nodes: 10%`). **Auto Mode** runs Karpenter
for you along with the rest of the data plane. **Fargate** runs pods without instances for you to manage.

### People and workloads: access entries and Pod Identity (documentation, planned)

**Access entries** map an IAM principal to Kubernetes permissions through the EKS API, either with an AWS-managed
access policy (such as cluster admin) scoped to the cluster or namespaces, or with Kubernetes groups bound by your own
RBAC. They replace the `aws-auth` ConfigMap, whose mistakes could lock everyone out; access can be restored through the
EKS API without reaching Kubernetes, and changes are audited in CloudTrail. The lab's cluster uses authentication mode
`API`, access entries only.

**EKS Pod Identity** gives a service account an IAM role without an OIDC provider: the role trusts
`pods.eks.amazonaws.com`, an association names the namespace, service account and role, and the Pod Identity agent, a
DaemonSet on each node at 169.254.170.23, hands credentials only to pods on its node. AWS lists its advantages over
**IRSA** (an OIDC provider per cluster and `AssumeRoleWithWebIdentity`, D3): no OIDC provider to manage, one trust
principal reusable across clusters, and credentials assumed once by the EKS Auth service rather than by every SDK.
Associations are eventually consistent: create them before the pods that need them.

### Upgrades and versions (documentation, computed)

A Kubernetes minor version gets 14 months of standard support on EKS, then 12 months of extended support at $0.60
instead of $0.10 per cluster-hour (extended support is enabled by default); after 26 months the cluster is upgraded
automatically. The control plane moves one
minor version at a time, and can be rolled back to the previous minor within 7 days. Add-ons (VPC CNI, CoreDNS,
kube-proxy) and kubectl must follow; EKS's upgrade insights flag deprecated API usage.

EKS's own update page gives two rules for nodes. Its first step says managed and Fargate nodes **must** be on the
control plane's minor version before the control plane is updated; its detailed considerations say that with kubelets
on 1.25 or newer you can update the cluster up to three versions ahead without updating the kubelet (the Kubernetes
skew policy) and call matching versions a best practice. On 2026-12-01 EKS offered 1.34 to 1.37 in standard support
and 1.31 to 1.33 in extended support. The lab computed both readings for a cluster on 1.33 moving to 1.37:

```text
kubelets up to three minors behind:      control plane to 1.34, 1.35, 1.36; nodes to 1.36; control plane to 1.37;
                                         nodes to 1.37: 4 control plane upgrades, 2 node rollouts
nodes matched before each step (step 1): 4 control plane upgrades, 4 node rollouts
```

For managed node groups, follow the stricter reading unless you have checked how your EKS version behaves; skipping
node rollouts is the lever for self-managed or Karpenter nodes in long upgrades (inferred from the two statements).
C23 measured the skew rules themselves on kind.

## Hands-on

```bash
bash labs/20-cloud/run-d5.sh          # about 2 minutes; Docker, bash and Python 3; reuses the provider cache
docker volume rm d1-tfcache           # when Part D's labs are done
```

What the lab used:

```text
terraform   aws_eks_cluster (access_config API, compute_config, storage_config, kubernetes_network_config for Auto
            Mode), aws_eks_node_group, aws_eks_addon with configuration_values, aws_eks_access_entry and
            _access_policy_association, aws_eks_pod_identity_association; four plans (managed, Auto Mode, partial
            Auto Mode, version 1.99)
python      a model of the VPC CNI's warm pool against its documented tables; a subnet allocator with aligned /28s;
            upgrade paths under both readings (d5.py)
```

Break-it exercises (predict first):

1. In `d5.py`, change the default `WARM_ENI_TARGET` to 0 for secondary-IP mode. Which documented rows break?
2. Rerun the subnet model with `MINIMUM_IP_TARGET` equal to the pods per node (no spare). What do you gain, and what
   does a burst of new pods cost?
3. Compute the upgrade path from 1.35 to 1.37. Does the skew reading save any rollout?
4. Plan `mode=managed` with `k8s_version=1.20`. Would EKS accept it? Would plan?
5. With 29 pods per node, why does prefix mode fit fewer nodes in the model than the default?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Pods stuck in ContainerCreating, "failed to assign an IP address" | Subnet out of addresses, or node at max pods | ipamd logs; subnet free addresses | Bigger or extra subnets (enhanced discovery), custom networking, warm pool tuning, prefixes, IPv6 |
| `InsufficientCidrBlocks` with prefixes | No whole aligned /28 left | ipamd logs | Fresh subnets or CIDR reservations (D1) |
| New pods slow to start during bursts | Warm pool too small, ENI attach takes up to 10 s | Pod events; ipamd | Raise `WARM_IP_TARGET` or `MINIMUM_IP_TARGET` |
| EC2 API throttling across the cluster | Aggressive `WARM_IP_TARGET` churn | CloudTrail, ipamd errors | Larger targets, or prefixes |
| Node group update fails with `PodEvictionFailure` | A drain did not finish in 15 minutes (PDB, finalizers) | Update errors; PDBs with 0 allowed disruptions | Fix the PDB or the workload; force only knowingly |
| Update fails with `NodeCreationFailure` | New nodes did not join within 15 minutes | Node group health issues | Subnet addresses, AMI, bootstrap, IAM |
| Everyone locked out after an access change | Edited `aws-auth`, or removed the creator's access | `kubectl` 401s | Access entries through the EKS API |
| Pods get no AWS credentials | Pod Identity agent missing, association not yet propagated, or proxy without `169.254.170.23` in `NO_PROXY` | SDK errors; agent DaemonSet | Install the agent; create associations early; fix `NO_PROXY` |
| Control plane upgrade cannot start | Fewer than five free addresses in the cluster subnets | Upgrade error | Free or add addresses |
| Bill jumped six times for a cluster | Version entered extended support | Cost by usage type | Upgrade, or disable extended support deliberately |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Managed node groups | Simple, EKS drains and replaces nodes | One instance shape per group; slower to react; 15-minute limits |
| Karpenter | Right-sized nodes per pending pod, consolidation, Spot handling | Another controller to run and tune; disruption to plan |
| Auto Mode | AWS runs nodes, autoscaling, CNI, storage, load balancers; patched immutable AMIs | Per-instance fee; less control over the node |
| Fargate | No instances to manage | No DaemonSets, slower start, pricing per pod (practice) |
| Default warm pool | Fast pod start, few EC2 calls | A whole spare ENI per node: 30 addresses per m5.large from 10 pods |
| `WARM_IP_TARGET` | Up to 2x more nodes per subnet in the model | EC2 API calls; slower bursts |
| Prefix delegation | Up to 110 pods per node; fewer EC2 calls | Whole /28s, alignment, spare prefixes |
| IPv6 | No address shortage | Dual-stack dependencies, tooling |
| Pod Identity | No OIDC provider; reusable trust | Agent on every node; same account roles only (documentation) |
| IRSA | Works anywhere with OIDC | OIDC provider per cluster; trust policy per cluster |

## Production concerns

- **Plan addresses for pods** (D1): /19-class subnets or secondary CIDRs; watch free addresses per subnet; leave five
  for control plane upgrades.
- **Choose the warm pool deliberately**: default for big subnets and churn; `WARM_IP_TARGET` plus
  `MINIMUM_IP_TARGET` for small subnets and steady pods; prefixes for density.
- **Access entries only** (`API` mode), managed in code; break-glass access through the EKS API.
- **Pod Identity for workload access**, one role per service account, least privilege; IRSA where Pod Identity does
  not reach.
- **Upgrade at least yearly**: a minor version leaves standard support after 14 months; extended support costs
  $0.50 more per cluster-hour; insights before each step; add-ons with each step.
- **PDBs that allow progress**, or node upgrades fail after 15 minutes.
- **Karpenter or Auto Mode** for varied workloads; disruption budgets and consolidation tuned per NodePool.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A node uses one address per pod." | By default it holds a spare ENI's worth: an m5.large held 30 addresses at 10 pods in the model. |
| "Prefix delegation saves addresses." | It raises pods per node; in small subnets it fitted fewer nodes in the model (whole /28s plus a spare). |
| "`terraform plan` would catch an unsupported EKS version." | It planned Kubernetes 1.99 with exit code 2. |
| "EKS upgrades nodes with the control plane." | You upgrade the data plane (unless Auto Mode); managed node groups drain within 15-minute limits. |
| "Nodes can always trail by three versions on EKS." | EKS's update page also says managed nodes must match before each control plane update. |
| "IRSA is the only way to give pods AWS access." | EKS Pod Identity does it without an OIDC provider. |
| "Old versions keep working at the same price." | Extended support costs six times as much, and after 26 months the cluster is auto-upgraded. |

## Interview section

### Say it out loud (about 60 seconds)

> AWS runs the control plane across three AZs; we run nodes and add-ons, unless we use Auto Mode. Every pod takes a VPC
> address, and ipamd keeps a warm pool, by default a whole spare ENI, so an m5.large already holds all 30 of its
> addresses at 10 pods: that is why subnets run out. Max pods is ENIs times IPs per ENI minus one, plus two: 29 on an
> m5.large. Prefix delegation raises density, up to 110, but allocates whole /28s. Fixes: IPv6, bigger or extra
> subnets, custom networking, warm-pool tuning. For nodes, managed node groups are simple, Karpenter right-sizes and
> consolidates, Auto Mode hands it all to AWS. People get in through access entries, workloads through Pod Identity.
> Upgrades go one minor at a time with add-ons and nodes following; versions get 14 months of standard support, then
> cost six times as much.

### Fundamental

**Q1. Why do EKS pods run out of IP addresses?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The VPC CNI's addressing and warm pool.

**Strong answer.** The VPC CNI gives every pod a real VPC address from its node's subnet, and ipamd pre-attaches
addresses so pods start fast: by default `WARM_ENI_TARGET=1`, a whole spare ENI. So a node holds more than it uses:
in a model checked against the CNI's own example tables, an m5.large held 30 addresses at 10 pods, and a /20 fitted
136 such nodes. Add nodes, load balancers and the control plane's interfaces, and a small subnet runs out. Remedies
from AWS's best practices: IPv6, subnets sized for pods, custom networking with secondary CIDRs, more subnets, and
warm-pool tuning (`WARM_IP_TARGET` with `MINIMUM_IP_TARGET`), which more than doubled the nodes per /20 at 10 pods
each in the model, at the cost of more EC2 API calls.

**Follow-ups.** *How is max pods computed?* ENIs x (IPs per ENI - 1) + 2 (D1). *Does prefix delegation fix it?* It
raises density per node; it allocates whole /28s.

</details>

**Q2. How do you give a pod access to an S3 bucket on EKS?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Workload identity without node credentials.

**Strong answer.** Not through the node role, which every pod on the node would share. With EKS Pod Identity: an IAM
role whose trust policy allows `pods.eks.amazonaws.com`, a permissions policy for that bucket only, and a Pod Identity
association for the namespace and service account; the agent on each node gives the pod temporary credentials. Or
with IRSA: an OIDC provider for the cluster and a trust policy conditioned on the service account's subject. AWS
prefers Pod Identity for not needing an OIDC provider per cluster and for reusing one trust principal.

**Follow-ups.** *Cross-account?* The role must be in the cluster's account; it can then assume a role elsewhere
(D3). *Why are credentials missing at start?* Associations are eventually consistent.

</details>

### Senior

**Q3. Managed node groups, Karpenter or Auto Mode?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Operational trade-offs of node management.

**Strong answer.** Managed node groups: EKS manages the Auto Scaling group, drains and replaces nodes with known
limits (15 minutes to join, 15 minutes to drain); one shape per group, so varied workloads mean many groups.
Karpenter: launches instances that fit pending pods from flexible NodePools, consolidates empty or underused nodes,
replaces drifted ones, handles Spot interruptions, with disruption budgets (10% of nodes by default); more to tune.
Auto Mode: AWS runs Karpenter, the CNI, storage and load balancer drivers and patched immutable AMIs, for a
per-instance fee. I would choose Auto Mode for teams that want EKS without node operations, Karpenter for cost and
variety with in-house expertise, managed node groups for simple steady workloads.

**Follow-ups.** *Can you mix?* Yes; Auto Mode clusters can also have node groups, then the core add-ons stay
necessary. *Spot?* Karpenter with interruption handling, or capacity rebalancing in node groups.

</details>

**Q4. How do you upgrade an EKS cluster?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Sequence, constraints and EKS's own fine print.

**Strong answer.** One minor version at a time. Before: upgrade insights and the deprecated API guide, five free
addresses in the cluster subnets, PDBs that allow progress. Then the control plane (rollback to the previous minor is
possible for 7 days), then add-ons (VPC CNI, CoreDNS, kube-proxy), then nodes: managed node groups surge new nodes and
drain old ones within 15-minute limits, Karpenter replaces drifted nodes, Auto Mode does it itself. EKS's update page
says nodes must match the control plane before each step, and also that kubelets may trail by three minors; from 1.33
to 1.37 that is 4 node rollouts against 2 (computed), so I follow the stricter reading for managed node groups. And I
upgrade before the 14 months of standard support end.

**Follow-ups.** *Blue/green clusters?* For big jumps or risky changes, at the cost of migrating workloads (AWS best
practices). *What breaks most?* Removed APIs and PDBs that block drains.

</details>

### Staff

**Q5. Your company runs 40 EKS clusters, several on versions near the end of standard support, in subnets running out
of addresses. Plan the next year.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Fleet-level planning across versions, networking and node management.

**Strong answer.** Inventory first: versions and support dates (extended support is $0.60 against $0.10 per
cluster-hour, and auto-upgrade after 26 months), add-on versions, deprecated APIs, free addresses per subnet, node
management per cluster. Upgrades as a programme: an order by risk, one minor per step, a runbook, PDB fixes before
each wave, possibly blue/green for clusters several versions behind. Addresses: add subnets with enhanced discovery
now, move pods to secondary CIDRs (100.64.0.0/10) with custom networking where routable space is short, tune warm
pools per cluster profile, and design new clusters dual-stack or IPv6. Standardise node management on Karpenter or
Auto Mode to reduce per-cluster node groups, access entries everywhere, Pod Identity for workloads.

**Follow-ups.** *Fewer clusters?* Consolidate where tenancy allows; fewer upgrades to run. *How to measure?* Version
lag, free addresses, failed node updates, extended-support cost.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Control plane | AWS: 2+ API servers, 3 etcd, 3 AZs; ENIs in your subnets; $0.10/h standard, $0.60/h extended |
| Max pods | ENIs x (IPs per ENI - 1) + 2; prefixes up to 110 (under 30 vCPUs) |
| Warm pool | default WARM_ENI_TARGET=1 (m5.large holds 30); WARM_IP_TARGET + MINIMUM_IP_TARGET for small subnets; WARM_PREFIX_TARGET=1 |
| Model (computed) | 16/16 and 19/20 documented rows; /20 at 10 pods/node: 136 default, 292 tuned, 123 prefix nodes |
| IP exhaustion fixes | IPv6, bigger subnets, custom networking (100.64.0.0/10), enhanced subnet discovery, warm pool, prefixes |
| Nodes | MNG (15-min join and drain limits), Karpenter (consolidation, drift, 10% budget), Auto Mode, Fargate |
| Access | access entries (+ access policies or groups), `API` mode; Pod Identity (pods.eks.amazonaws.com) or IRSA |
| Upgrades | one minor at a time; rollback 7 days; add-ons follow; nodes: EKS says "must match" and "may trail 3" |
| Plan (measured) | caught partial Auto Mode (exit 1); planned version 1.99 (exit 2) |

## Self-check

1. An m5.large node runs 8 pods with default settings. How many subnet addresses does it hold, and why?
2. A team enabled prefix delegation to save addresses in a /24. What happens, according to the model?
3. Your node group update failed after 15 minutes with `PodEvictionFailure`. Where do you look?
4. A pod has no AWS credentials right after its Pod Identity association was created. Why might that be?
5. Your cluster is on 1.34 and must reach 1.37 within a quarter. Sketch the steps.

<details markdown="1"><summary>Answers</summary>

1. 20 (computed with the lab's model): the 8 pods fit on one ENI's 9 secondary addresses, and the default keeps a
   whole spare ENI, so 2 ENIs: 2 primary and 18 secondary addresses. At 10 pods a second ENI is in use, a third is
   attached as the spare, and the node holds all 30.
2. Each node holds whole /28s plus a spare prefix and alignment wastes blocks, so fewer nodes fit (4 instead of 8 at
   20 pods per node in a /24, computed); prefixes raise pods per node, not addresses per subnet.
3. PodDisruptionBudgets allowing no disruptions, pods that do not terminate, finalizers; fix them or force knowingly.
4. Associations are eventually consistent; also check the agent DaemonSet and `NO_PROXY` for 169.254.170.23.
5. Insights and deprecated APIs; free addresses; control plane to 1.35, add-ons, nodes (EKS's step 1), and the same
   for 1.36 and 1.37; PDBs checked before each node rollout.

</details>

## Sources

- Amazon EKS User Guide: architecture (control plane), managed node groups and node update phases, access entries,
  add-ons, EKS Pod Identity, Auto Mode, updating a cluster (one minor at a time, node versions, rollback, free
  addresses), Kubernetes versions (support windows, versions offered, rollback), IRSA, custom networking. <https://docs.aws.amazon.com/eks/latest/userguide/eks-architecture.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/managed-node-groups.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/managed-node-update-behavior.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/access-entries.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/eks-add-ons.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/automode.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/update-cluster.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/kubernetes-versions.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/cni-custom-network.html>
- Amazon EKS Best Practices: VPC CNI, IP address optimisation, Karpenter, cluster upgrades (version policy).
  <https://docs.aws.amazon.com/eks/latest/best-practices/vpc-cni.html>,
  <https://docs.aws.amazon.com/eks/latest/best-practices/ip-opt.html>,
  <https://docs.aws.amazon.com/eks/latest/best-practices/karpenter.html>,
  <https://docs.aws.amazon.com/eks/latest/best-practices/cluster-upgrades.html>
- Amazon EKS pricing (standard and extended support, Auto Mode). <https://aws.amazon.com/eks/pricing/>
- Amazon VPC CNI documentation on GitHub: `WARM_ENI_TARGET`, `WARM_IP_TARGET` and `MINIMUM_IP_TARGET`;
  `WARM_PREFIX_TARGET` (with their example tables). <https://github.com/aws/amazon-vpc-cni-k8s/blob/master/docs/eni-and-ip-target.md>,
  <https://github.com/aws/amazon-vpc-cni-k8s/blob/master/docs/prefix-and-ip-target.md>
- Karpenter documentation, disruption (consolidation, drift, budgets). <https://karpenter.sh/docs/concepts/disruption/>
- Kubernetes version skew policy. <https://kubernetes.io/releases/version-skew-policy/>
- Lab: `labs/20-cloud/run-d5.sh`, `d5.py`, `tf/eks`, runs 3 and 4.
