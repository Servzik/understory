# K1 Design: a multi-tenant Kubernetes platform

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [C4](../03-kubernetes/04-api-server.md) (API server,
API Priority and Fairness); [C9](../03-kubernetes/09-resources.md) (requests, limits, throttling);
[C19](../03-kubernetes/19-rbac-identity.md) (RBAC); [C20](../03-kubernetes/20-pod-security-secrets.md) (Pod
Security); [C23](../03-kubernetes/23-cluster-operations.md) (upgrades).

**Progress**

- [ ] I can run prompt SD-01 ("an internal Kubernetes platform for 200 teams") in 45 minutes with K0's structure
- [ ] I can choose between namespaces, virtual control planes and clusters per tenant, and say what flips the choice
- [ ] I can list the onboarding bundle and say which parts a tenant with the `admin` role can still remove
- [ ] I can size the clusters and say what, other than size, decides how many there are
- [ ] I ran the lab and can explain every PASS line

## Why this exists

"Design a Kubernetes platform for many teams" is one of the most common infrastructure design prompts (practice).
It tests most of Part C at once: the API server as a shared resource, scheduling and resource limits, RBAC, admission,
networking and upgrades. Kubernetes has no first-class notion of a tenant. What it offers is a set of
namespace-scoped controls that a platform team combines into a bundle, and the design question is how strong that
bundle is. The Kubernetes documentation calls the namespace model well supported and cheap. AWS's EKS guidance adds
that the cluster is the only strong security boundary. This chapter works prompt SD-01 of the
[design bank](../interview-bank/system-design.md) through K0's structure. The lab applies a tenant bundle to two
tenants on kind and tests it from the tenants' side.

## Mental model

```text
 tenant               a team (multi-team) or a customer (multi-customer); Kubernetes has no such object
 isolation spectrum   namespace per tenant -> + dedicated nodes -> + sandboxed runtimes -> virtual control
                      plane per tenant -> cluster per tenant (cost and operating load rise left to right)
 control plane        RBAC (who may change what), ResourceQuota (how much), API Priority and Fairness
 data plane           LimitRange defaults, Pod Security levels, NetworkPolicy (default deny + DNS),
                      node pools and taints, sandboxing
 the bundle           namespace + labels, RoleBinding, quota, LimitRange, network policies, created by the
                      platform from a template, and guarded so tenants cannot remove it
 shared regardless    API server, etcd, CoreDNS (names visible across namespaces), cluster-scoped objects
                      (CRDs, StorageClasses, webhooks), the kubelet on shared nodes
```

## How it actually works

### The lab

`labs/21-system-design/run-k1.sh` creates a two-node kind cluster (Kubernetes 1.37.0, kindnet, which enforces
NetworkPolicy as [C11](../03-kubernetes/11-cluster-networking.md) measured). It applies the same bundle
(`k1/tenant.yaml`) to two namespaces, `team-a` and `team-b`. The script then acts as `alice` in group `team-a` and
`bob` in group `team-b`, through impersonation, and tests what the bundle stops and what it does not. It adds a
ValidatingAdmissionPolicy (`k1/guard.yaml`) for the part RBAC alone left open, and computes the sizing for SD-01.
Figures are from runs 4 and 5 on fresh clusters (6 checks, all passed in each); run 3, the first full pass, gave the
same results.

### Clarify (minutes 0-5)

Questions that change the design:

- **Who are the tenants?** Teams in one company (semi-trusted) or external customers (untrusted)? Kubernetes'
  multi-tenancy page separates the two: teams usually get direct API access, while customers never see the cluster.
- **What do they run?** Stateless services, batch, stateful systems, GPUs? Each adds a dimension to quotas and nodes.
- **Who changes what?** Self-service through Git, direct `kubectl`, or tickets?
- **Isolation requirements**: compliance boundaries, data classes, separate cost reporting.
- **Footprint**: clouds, Regions, environments.

Restate the agreed scope. For example: 200 internal teams, mostly stateless HTTP services and some batch, self-service
through Git, one cloud, two Regions, production and non-production. Non-goals: external customers and running
untrusted code.

### Numbers (minutes 5-10, computed)

The numbers that decide the design are pods, CPU requested, nodes, and how close they come to Kubernetes' documented
limits. Assumptions for the interview: 15 services per team, 3 replicas each, 0.25 CPU requested per pod, 16-CPU
nodes packed to 80% of requests, three zones.

```text
pods                       200 x 15 x 3 = 9,000
CPU requested              9,000 x 0.25 = 2,250 cores
nodes at 80% packing       176
nodes to lose one zone     264 (88 per zone), so about 34 pods per node
documented limits (1.37)   110 pods per node, 5,000 nodes, 150,000 pods, 300,000 containers
(computed, run-k1.sh section 6 with estimate.py)
```

One production cluster per Region fits the limits with a wide margin: 9,000 pods is 6% of the documented 150,000. So
size does not force a split. Isolation, blast radius and upgrade risk decide how many clusters there are. Say that
aloud; it is the decision the numbers were for. Also estimate API load if teams run controllers or heavy CI against
the API server ([C4](../03-kubernetes/04-api-server.md)), and the rate of change: deploys a day and namespace
creations a week.

### Interface (minutes 10-15)

The platform's interface is not the Kubernetes API alone. It has four parts:

- **A tenant request** in Git: team name, owners' group, environments, quota tier, cost centre.
- **The bundle** the platform creates from it: namespaces, RoleBindings to the team's identity-provider group,
  quotas, LimitRanges, network policies, Pod Security labels, and observability and cost labels.
- **The paved road**: deployment templates, CI pipelines and GitOps reconciliation
  ([E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md)).
- **The platform's SLOs** to its tenants: API availability, time to schedule a pod, time to onboard a team, and
  upgrade notice periods.

### High-level design (minutes 15-27)

```text
 Git (tenant requests, templates) --> GitOps controller --> per-Region clusters: prod, non-prod
                                                            |  namespace per team per environment
 identity provider groups -------> RBAC (RoleBinding)       |  bundle: quota, LimitRange, NetworkPolicy,
                                                            |          Pod Security, labels
 admission: Pod Security + ValidatingAdmissionPolicy        |  shared node pools; dedicated pools by taint
 observability and cost per namespace label                 |  for heavy or special tenants (GPU, batch)
```

The Kubernetes documentation describes three ways to share, from cheapest to strongest:

1. **Namespace per tenant.** Well supported, negligible resource cost, and easy service-to-service traffic. It is hard
   to configure correctly, and it does not cover cluster-scoped resources: CRDs, StorageClasses, webhooks. The
   documentation also suggests a namespace per workload and fleet-wide unique names, so tenants can move between
   clusters later.
2. **Virtual control plane per tenant.** Each tenant gets its own API server and controllers on shared nodes. That
   isolates cluster-scoped resources, costs more, and makes sharing between tenants harder.
3. **Cluster per tenant.** The strongest boundary. AWS's EKS guidance states that the cluster is the only construct
   that is a strong security boundary, because someone who reaches a node can read every Secret and volume mounted
   there and act as its kubelet. It costs the most to run.

For SD-01 (semi-trusted internal teams), the defensible default is namespaces in shared clusters per Region and
environment. Dedicated node pools go to tenants with special hardware or noisy workloads, and dedicated clusters only
where compliance or risk requires them.

### Deep dive 1: what the bundle stops, and what a tenant can still undo (measured)

The bundle was applied identically to both tenants. Tested from `alice`'s side:

```text
RBAC (built-in admin role bound to team-a in team-a)
  create deployments in team-a: yes        in team-b: no        read secrets in team-b: no
  update own ResourceQuota: no             delete own LimitRange: no     patch own namespace (labels): no
  delete own NetworkPolicies: YES          create RoleBindings in team-a: yes    list namespaces: no
quota and LimitRange
  Deployment of 8 replicas, no resources   accepted; 5 of 8 pods ran; ReplicaSet event:
                                           "exceeded quota: compute, requested: pods=1, used: pods=5, limited: pods=5"
  a pod's resources                        requests cpu 100m / memory 64Mi, limits 200m / 128Mi (LimitRange defaults)
  a container with a 2-CPU limit           Forbidden: maximum cpu usage per Container is 1, but limit is 2
  a LoadBalancer Service                   Forbidden: exceeded quota ... services.loadbalancers
Pod Security (restricted)
  a privileged pod                         Forbidden: violates PodSecurity "restricted:latest"
  relabel own namespace to privileged      Forbidden: cannot patch resource "namespaces"
network (default deny, same namespace and DNS allowed)
  team-a -> team-a service                 answered
  team-a -> team-b, team-b -> team-a       timed out
  team-a resolves web.team-b.svc...        resolved to the Service's ClusterIP
(measured, runs 4 and 5)
```

Three of these surprise people (practice):

- **Quota refusals reach the ReplicaSet, not the tenant.** `kubectl apply` of the Deployment succeeded. Only the
  ReplicaSet's events and the ready count (5 of 8) showed the refusal. Tenants need the quota in their dashboards and
  an alert on `FailedCreate`, or they see a rollout that never finishes.
- **The built-in `admin` role can delete the namespace's NetworkPolicies.** The RBAC documentation says `admin`
  cannot write the ResourceQuota or the namespace itself. NetworkPolicies are ordinary namespace objects to it. In the
  lab, once `alice` deleted her policies, a pod in a namespace without the bundle reached her pods. `team-b`'s pod still
  could not, because team-b's own egress policy held. Defaults that live inside the tenant's namespace are only as
  strong as the tenant's permissions over them.
- **DNS is not isolated.** A tenant can resolve every other tenant's Service names even when the traffic is blocked.
  The Kubernetes and EKS pages both note this, and point to CoreDNS policy plugins if names must be hidden.

The fix tested in the lab is a **ValidatingAdmissionPolicy** that refuses UPDATE and DELETE of NetworkPolicies,
LimitRanges, ResourceQuotas and RoleBindings labelled `platform.example.com/managed` when the user belongs to a
`team-*` group. With it, `alice`'s delete of `default-deny` and of her team's RoleBinding were refused with the
policy's message. The cluster admin could still update the same NetworkPolicy, and the un-onboarded pod was blocked
again. The ResourceQuota documentation recommends the same kind of guard for quotas. An alternative is a custom Role
that omits NetworkPolicy write, at the cost of teams needing a ticket for their own allow rules (practice).

### Deep dive 2: noisy neighbours (documentation, earlier measurements)

Quotas cap how much a tenant can **reserve**, not what it does on a shared node:

- **CPU**: requests set shares, limits set CFS quota. [C9](../03-kubernetes/09-resources.md) measured throttling at
  low average use when a limit is used up within each 100 ms period. Choose limits deliberately.
- **Memory**: limits are hard. Overcommit through limits above requests leads to OOM kills or eviction under node
  pressure ([A3](../01-foundations/03-memory.md)).
- **The API server**: API Priority and Fairness queues and sheds requests by flow, so one tenant's controller cannot
  starve others ([C4](../03-kubernetes/04-api-server.md) measured it). Quotas on object counts (`count/configmaps`,
  `pods`) keep etcd from filling with one tenant's objects.
- **Network and disk I/O** are not covered by quotas. The Kubernetes documentation suggests node isolation for those.
- **Scheduling**: priority classes and preemption protect critical workloads
  ([C6](../03-kubernetes/06-scheduler.md)). Dedicated node pools with taints and tolerations suit heavy tenants.

### Deep dive 3: upgrading the platform under 200 teams (practice)

The riskiest change on a shared platform is the platform's own: Kubernetes versions, CNI, admission policies, the
bundle template. A change applied everywhere at once has the whole fleet as its blast radius. The design answer
(practice; [C23](../03-kubernetes/23-cluster-operations.md) covers the mechanics):

- **Waves**: non-production clusters, then a canary production cluster, then the rest, with automated checks between
  waves.
- **Policy changes** start in audit or warn mode. Pod Security has `warn` and `audit` modes for this, measured in
  [C20](../03-kubernetes/20-pod-security-secrets.md).
- **Deprecated APIs** found before the upgrade, from audit data and manifests.
- **Notice and SLOs**: tenants know when, and the platform measures whether an upgrade hurt them.

### Failure analysis (minutes 37-42)

```text
 node            pods rescheduled; PodDisruptionBudgets and spread constraints keep services up
 zone            a third of nodes gone: size at N/(N-1) (264 nodes, not 176), zonal storage stays put (D10, D8)
 control plane   running pods keep running; deploys, scaling and onboarding stop; etcd backups (C5, C26)
 noisy tenant    quota, LimitRange, APF, dedicated pools; alert before others feel it
 bad tenant      Pod Security restricted, admission policies, RBAC to its namespace only, guarded bundle
 bad platform    staged waves, canary cluster, audit mode first
 compromised     node-level escape reaches every pod on that node: dedicated nodes or clusters for sensitive
 workload        tenants, sandboxed runtimes for untrusted code (Kubernetes multi-tenancy page)
 GitOps down     no new onboarding or changes; running workloads unaffected
```

### Operations (minutes 42-45)

Platform SLOs measured from tenants' side: API availability and latency, pod scheduling time, onboarding time.
Per-namespace cost reports from requests. Quota usage dashboards per team. An on-call rotation for the platform with
runbooks for the failure table above. A paved road that makes the bundle the default, and a process for exceptions.

## Hands-on

```bash
bash labs/21-system-design/run-k1.sh               # about 3 minutes; Docker, kind, kubectl, Python 3
KEEP_CLUSTER=1 bash labs/21-system-design/run-k1.sh  # keep the cluster to explore
kubectl --context kind-k1 --as alice --as-group team-a auth can-i --list -n team-a
```

What the lab used:

```text
kubernetes  1.37.0 on kind v0.33.0 (kindnet); busybox 1.37
objects     Namespace (pod-security.kubernetes.io/enforce, warn), RoleBinding to ClusterRole admin for a Group,
            ResourceQuota (pods, requests/limits cpu and memory, services.loadbalancers), LimitRange (defaultRequest,
            default, max), NetworkPolicy (default deny both ways, same namespace, DNS to kube-dns),
            ValidatingAdmissionPolicy and Binding (CEL on oldObject labels and request.userInfo.groups)
kubectl     --as/--as-group impersonation, auth can-i, events with reason FailedCreate
```

Break-it exercises (predict first):

1. Remove the LimitRange and apply the same Deployment. What does the quota do with pods that set no requests?
2. Bind `edit` instead of `admin`. Which of section 1's answers change?
3. Remove the `allow-dns` policy. What fails first in the client pod, and how does it fail?
4. Change the guard to `validationActions: [Warn]`. What does `alice` see when she deletes `default-deny`?
5. Size SD-01 for 2,000 teams. Which documented limit binds first?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Rollout never completes, no error at apply | Quota refused pods at the ReplicaSet | `FailedCreate` "exceeded quota" events; quota `used` | Quota dashboards and alerts per team; right-size quota |
| Pods rejected "must specify requests" | Quota on CPU or memory with no LimitRange defaults | Admission error | LimitRange `defaultRequest` in the bundle |
| A tenant reached another's pods | Tenant deleted its own NetworkPolicies (admin role) | Missing policies; audit log | Guard platform objects with admission policy, or a narrower Role |
| Tenant sees other teams' service names | Cluster DNS answers across namespaces | `nslookup` from a tenant pod | CoreDNS policy plugins if names are sensitive |
| One team's controller slows the API for all | API load from one flow | APF metrics, audit by user | APF flow schemas, client rate limits (C4) |
| Latency spikes at low CPU | CFS throttling under limits | `nr_throttled` (C9) | Raise or remove CPU limits for latency-sensitive pods |
| Platform upgrade breaks many teams | Change rolled to all clusters at once | Timeline | Waves, canary cluster, audit mode |
| Noisy neighbour on disk or network | Not covered by quotas | Node metrics | Dedicated node pools, I/O limits where supported |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Namespace per tenant, shared clusters | Cheapest, simple sharing, good utilisation | Soft isolation; cluster-scoped objects shared; one upgrade hits all |
| + dedicated node pools | Noisy-neighbour and escape blast radius reduced | Lower utilisation, more pools to run |
| + sandboxed runtimes | Stronger isolation for untrusted code | Compatibility and performance costs (practice) |
| Virtual control plane per tenant | Tenants own CRDs and cluster-scoped objects | More components; harder sharing |
| Cluster per tenant | Strongest boundary; independent upgrades | Cost and operating load per cluster; fleet tooling needed |
| Built-in `admin` role for tenants | Self-service, familiar | Can delete in-namespace guardrails unless guarded |
| Custom narrow Role | Guardrails safe by RBAC alone | Tickets for routine changes |

Default for SD-01: shared clusters per Region and environment, namespace per team per environment, the guarded
bundle, dedicated pools for special workloads. It flips to cluster per tenant for untrusted tenants, hard compliance
boundaries, or tenants needing their own cluster-scoped extensions.

## Production concerns

- **Everything from Git**: tenant requests, templates, policies; drift reconciled.
- **Guard the bundle**: admission policies on platform-owned objects; audit logs on who changed what.
- **Quota as product**: tiers, dashboards, alerts on `FailedCreate`; review quota against use.
- **Fleet-wide unique namespace names**, so tenants can move between clusters (Kubernetes documentation).
- **Upgrades in waves** with a canary cluster; policy changes in warn and audit first.
- **Cost**: requests per namespace drive showback; idle requests are the main waste (practice).
- **Exceptions**: a documented, reviewed path, or teams build their own.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Namespaces isolate tenants." | They scope names and policies; the API server, DNS, nodes and cluster-scoped objects stay shared. |
| "A quota error tells the developer." | For Deployments the refusal is a ReplicaSet event; `apply` succeeded and 5 of 8 pods ran in the lab. |
| "Give teams `admin` in their namespace; guardrails are safe." | `admin` could delete the namespace's NetworkPolicies; quota, LimitRange and namespace labels were protected. |
| "NetworkPolicy hides other tenants." | Traffic was blocked but DNS still resolved the other tenant's Service. |
| "A big platform needs many clusters for scale." | 9,000 pods is 6% of the documented 150,000; isolation and blast radius decide the count. |
| "Dedicated nodes make tenancy hard." | The API server and kubelet permissions are still shared; only a cluster is a strong boundary. |

## Interview section

### Say it out loud (about 60 seconds)

> For 200 internal teams I would use namespaces in shared clusters per Region and environment, because they are cheap
> and the teams are semi-trusted. Each team gets a bundle from a Git template: RoleBindings to its identity group, a
> quota, LimitRange defaults, default-deny network policies with DNS allowed, and Pod Security restricted. In a lab,
> the built-in admin role could delete the namespace's own network policies, so I guard platform-owned objects with a
> ValidatingAdmissionPolicy. The numbers, 9,000 pods and about 260 nodes with zone headroom, sit far below
> Kubernetes' limits, so isolation and blast radius decide the cluster count, not scale. Noisy neighbours are handled by
> quotas, API Priority and Fairness and dedicated node pools. Platform upgrades go in waves with a canary cluster.
> Untrusted tenants get their own clusters.

### Fundamental

**Q1. What does a namespace isolate, and what does it not?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The limits of the namespace model.

**Strong answer.** A namespace scopes object names and the policies attached to it: RBAC Roles and RoleBindings,
quotas, LimitRanges, NetworkPolicies, Pod Security labels. It does not isolate the API server and etcd, which all
tenants share (hence API Priority and Fairness and object-count quotas). It does not isolate cluster DNS: in a lab, a
tenant resolved another tenant's Service while traffic was blocked. It does not cover cluster-scoped objects such as
CRDs, StorageClasses and webhooks, or the nodes and kubelets pods share. AWS's EKS guidance treats only the cluster as
a strong boundary.

**Follow-ups.** *What adds isolation without new clusters?* Dedicated node pools, sandboxed runtimes, a virtual
control plane. *Can tenants list namespaces?* Not with `admin` bound in their namespace; namespaces are cluster-scoped.

</details>

**Q2. What goes in a tenant onboarding bundle?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Concrete guardrails.

**Strong answer.** A namespace per team per environment, with labels for owner, cost centre and Pod Security level.
A RoleBinding from the team's identity-provider group to a namespace role. A ResourceQuota for compute, object counts
and things like LoadBalancer Services. A LimitRange with default requests and a maximum, so pods without requests
still pass quota. NetworkPolicies: default deny both ways, same-namespace traffic and DNS allowed, plus explicit allow
rules. All of it generated from Git and reconciled, and guarded so tenants cannot delete it.

**Follow-ups.** *Why the LimitRange?* With a CPU or memory quota, pods without requests can be rejected; defaults
avoid that. *Why deny egress too?* So a tenant that removes its own ingress rules is still not reachable from
tenants with egress policies, as the lab showed.

</details>

### Senior

**Q3. A team says their deployment "just hangs". The platform has quotas. What happened, and how do you prevent the
next one?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing where quota refusals surface.

**Strong answer.** The Deployment was accepted, but the ReplicaSet controller was refused pods at admission for
exceeding the quota. That shows only as `FailedCreate` events on the ReplicaSet and a ready count below desired. In
the lab, `apply` succeeded and 5 of 8 pods ran, with the event naming the quota and the limit. Prevention: quota
usage on each team's dashboard, an alert on `FailedCreate` with "exceeded quota", quota tiers with a quick way to
request more, and rollout timeouts in CI that print the events.

**Follow-ups.** *Terminating pods?* They still count against a pod quota until they are gone. The lab had to wait for
them before starting another pod.

</details>

**Q4. Should teams get the built-in `admin` role in their namespace?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** RBAC details and defence in depth.

**Strong answer.** It is convenient: teams manage their own Roles, Secrets and most objects. The documentation says it
cannot write the ResourceQuota or the namespace, and in the lab it also could not delete the LimitRange. It could
delete the namespace's NetworkPolicies and the platform's RoleBinding, and once the policies were gone, an
un-onboarded pod reached the tenant's pods. So either guard platform-owned objects with an admission policy (the lab's
ValidatingAdmissionPolicy refused those deletes for tenant groups and allowed the platform admin), or use a narrower
custom Role. I prefer the guard: teams keep self-service, and the platform's objects are protected by label.

**Follow-ups.** *Can admin escalate?* The RBAC documentation allows a role binding only if the user already holds all
the referenced role's permissions at that scope, or has the `bind` verb on it. *Edit instead?* No RoleBindings, but it can read Secrets and run as any ServiceAccount in the
namespace, per the documentation.

</details>

### Staff

**Q5. One shared cluster per Region, or a cluster per team?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Deciding with numbers and risk.

**Strong answer.** Size first: 200 teams at 45 pods each is 9,000 pods and about 260 nodes with zone headroom, well
within Kubernetes' documented 150,000 pods and 5,000 nodes. So scale does not force a split. Then the risks. A shared
cluster has one control plane, one upgrade and cluster-scoped objects for everyone, and only soft isolation. Clusters
per team give strong isolation and independent upgrades, but 200 control planes to run and poor bin-packing. My
answer: shared clusters per Region and environment for most teams, more than one production cluster per Region if the
blast radius of one upgrade is too large, and dedicated clusters for regulated or untrusted workloads. Unique namespace
names across the fleet keep moving a team cheap.

**Follow-ups.** *What would make you split earlier?* API load from controllers, CRD conflicts, compliance, or upgrade
cadence differences. *How many production clusters per Region?* Enough that one bad upgrade wave hits a fraction of
teams (practice).

</details>

## One-screen cheat sheet

| | |
|---|---|
| Models | namespace per tenant · + node pools · + sandbox · virtual control plane · cluster per tenant |
| Bundle | namespace labels, RoleBinding (group), ResourceQuota, LimitRange, NetworkPolicy (deny + same ns + DNS), Pod Security |
| admin role (measured) | no: quota, LimitRange, namespace labels, other namespaces; yes: delete NetworkPolicies, create RoleBindings |
| Guard | ValidatingAdmissionPolicy on platform-labelled objects for tenant groups |
| Quota (measured) | Deployment accepted, 5 of 8 pods, `FailedCreate` "exceeded quota" on the ReplicaSet |
| Not isolated | API server, etcd, DNS names, cluster-scoped objects, kubelet and node |
| Limits (1.37) | 110 pods/node, 5,000 nodes, 150,000 pods, 300,000 containers |
| SD-01 sizing | 9,000 pods, 2,250 cores, 176 nodes, 264 with zone headroom |

## Self-check

1. A tenant's pods are reachable from a namespace that has no policies. Their own default-deny policy is missing. How
   could that happen with the built-in `admin` role, and how do you prevent it?
2. Why did a Deployment of 8 replicas run 5 pods without an error at `kubectl apply`?
3. Two tenants block each other's traffic. Can tenant A still learn tenant B's service names?
4. Which tenant needs a dedicated cluster rather than a namespace?
5. With quotas on CPU, why does the bundle need a LimitRange?

<details markdown="1"><summary>Answers</summary>

1. `admin` can delete NetworkPolicies in its namespace; the lab showed an un-onboarded pod reaching the tenant
   afterwards. Guard platform-owned objects with an admission policy, or bind a narrower role.
2. The pod quota was 5. The ReplicaSet's pod creations were refused at admission, which shows as `FailedCreate` events
   on the ReplicaSet, not as an error to the user who applied the Deployment.
3. Yes: cluster DNS answers across namespaces unless CoreDNS is configured with a policy plugin.
4. One that is untrusted (runs others' code), has hard compliance boundaries, or needs its own cluster-scoped objects
   or upgrade schedule.
5. Pods without requests may be rejected under a CPU or memory quota; the LimitRange gives them defaults (100m and
   64Mi in the lab).

</details>

## Sources

- Kubernetes documentation: Multi-tenancy (use cases, control-plane and data-plane isolation, DNS, implementations:
  namespace per tenant, virtual control plane); Resource quotas (403 on violation, requests required, guarding the
  quota, object counts); Limit ranges (defaults at admission, 403); Network policies (isolation, additive rules);
  Pod Security Admission (levels, modes, workload resources); RBAC (user-facing roles admin, edit, view);
  Considerations for large clusters (1.37 limits).
  <https://kubernetes.io/docs/concepts/security/multi-tenancy/>,
  <https://kubernetes.io/docs/concepts/policy/resource-quotas/>,
  <https://kubernetes.io/docs/concepts/policy/limit-range/>,
  <https://kubernetes.io/docs/concepts/services-networking/network-policies/>,
  <https://kubernetes.io/docs/concepts/security/pod-security-admission/>,
  <https://kubernetes.io/docs/reference/access-authn-authz/rbac/>,
  <https://kubernetes.io/docs/setup/best-practices/cluster-large/>
- Amazon EKS Best Practices Guide: tenant isolation (soft and hard multi-tenancy, the cluster as the strong boundary,
  DNS across namespaces). <https://docs.aws.amazon.com/eks/latest/best-practices/tenant-isolation.html>
- Handbook: [K0](00-method-and-rubric.md) (method), [C4](../03-kubernetes/04-api-server.md),
  [C9](../03-kubernetes/09-resources.md), [C11](../03-kubernetes/11-cluster-networking.md),
  [C20](../03-kubernetes/20-pod-security-secrets.md), [D10](../04-cloud/10-resilience.md).
- Lab: `labs/21-system-design/run-k1.sh`, `k1/kind.yaml`, `k1/tenant.yaml`, `k1/guard.yaml`, `estimate.py`; runs 4
  and 5.
