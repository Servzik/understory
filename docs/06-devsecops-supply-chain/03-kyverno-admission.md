# F3 Admission control with Kyverno

**Reading time:** 35 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C20](../03-kubernetes/20-pod-security-secrets.md) (admission in the request path);
[F8](08-signed-image-admission.md) section 2 (Kyverno's controllers, the 1.20 policy types, `kyverno test`,
failure policy, and what happened when the admission controller was unreachable or scaled to zero).

**Progress**

- [ ] I can draw Kyverno's controllers and say which one does admission, background scans, generation and deletion
- [ ] I can roll a policy out from Audit to Deny and say what Deny does to workloads that already violate it
- [ ] I can write and scope a `PolicyException`, and say who should be allowed to create one
- [ ] I can say what happens to `ClusterPolicy` objects on Kyverno 1.20
- [ ] I can explain mutation, generation and deletion policies and the RBAC each controller needs
- [ ] I can say what still enforces when Kyverno is down, and how to recover a locked cluster

## Why this exists

F8 used one Kyverno policy type to admit only signed images, and measured how Kyverno fails. This
chapter covers the rest of the job interviews ask about: rolling a policy out without breaking
anyone, exceptions, the other policy types, the 2026 migration away from `ClusterPolicy`, and what
keeps enforcing when Kyverno itself is down. Every claim marked *measured* comes from
`labs/06-supply-chain/run-f3.sh` on Kyverno 1.20.0 (chart 3.10.0), kind with Kubernetes 1.37.0.

## Mental model

```text
 API server --(mutating webhooks)--> Kyverno admission controller: MutatingPolicy, image verification
            --(schema, then validating webhooks)--> admission controller: ValidatingPolicy, image checks
            --(in-process, no webhook)--> ValidatingAdmissionPolicy (Kyverno can generate these)
 reports controller     background scans of existing objects -> PolicyReports (never blocks or deletes)
 background controller  GeneratingPolicy (and mutate-existing): needs RBAC for what it creates
 cleanup controller     DeletingPolicy on a cron schedule: needs RBAC to list and delete
 rollout                Audit -> Warn -> Deny; Deny also blocks the controllers that replace pods
```

## How it actually works

### The controllers (documentation and measured)

Kyverno's documentation describes the admission controller as the webhook server, with a webhook
controller that rewrites the webhook configurations to request only the resources that installed
policies match. The other three controllers were listed in F8. Two facts the lab made concrete:

- Webhook configurations exist before any policy (the lab listed seven validating and three mutating
  ones on a fresh install), and Kyverno recreates them if they are deleted: both resource webhooks
  came back within a second of deletion (measured).
- Background scans are done by the **reports controller**, not the background controller; the chart
  ran it with `--backgroundScanInterval=1h`, and a new policy was scanned against existing objects
  within seconds of creation (measured).

### Rolling out: Audit, Warn, Deny (measured)

The lab's policy requires CPU and memory requests on every container in `team-a`. A Deployment
`old-web` without requests existed before the policy.

| Step | Result |
|---|---|
| Policy created with `validationActions: [Audit]` | About 11 seconds later the background scan reported `old-web` as `fail`: in one run only the pod at first, in the other the pod, its ReplicaSet and its Deployment together |
| New violating Deployment, Audit | Admitted |
| Same, `[Warn]` | Admitted; `kubectl` printed `Warning: Policy require-requests failed: ...` |
| Same, `[Deny]` | Rejected by webhook `vpol.validate.kyverno.svc-fail` with the policy's message |

The policy matched **pods**, yet Deployments were checked: Kyverno's autogen wrote equivalent rules
for DaemonSets, Deployments, ReplicaSets, StatefulSets, Jobs and CronJobs, visible in the policy's
`status.autogen`.

### What Deny does to workloads that already violate it (measured)

Kyverno's report documentation says background scans do not block or delete existing resources,
even under Deny. That is true, and it is not the whole story:

| Action on `old-web` after the switch to Deny | Result |
|---|---|
| Change its pod template (a deploy, a config change, a restart) | **Denied** |
| `kubectl scale --replicas=2` | Accepted (the `deployments/scale` subresource is not matched), but the second pod was never created: the ReplicaSet controller's pod creation was denied, `FailedCreate` events |
| Delete its only pod (what a node drain or eviction does) | **The pod was not replaced; 0 pods 20 seconds later** |

So switching to Deny turns every existing violator into a workload that cannot be deployed, cannot
scale, and does not come back after the next node drain. The audit phase is not optional: read the
reports, fix or except every violator, and only then deny. The same applies to a Helm upgrade of
Kyverno that changes policy behaviour.

### Exceptions (measured and documentation)

A `PolicyException` (`policies.kyverno.io/v1`) names the policies it applies to and selects
resources with CEL `matchConditions`. Exceptions are off by default; the lab enabled them only in
the `kyverno` namespace (`features.policyExceptions.enabled=true`,
`features.policyExceptions.namespace=kyverno`).

```yaml
--8<-- "labs/06-supply-chain/f3/manifests/exception-kyverno-ns.yaml"
```

| Exception | Result |
|---|---|
| Created in `team-a`, a namespace not allowed | **Stored**, with only `Warning: PolicyException resource namespace must match the defined namespace`; ignored: the update was still denied |
| Created in `kyverno` | Update admitted; `old-web` got its pod back; reports show `skip` with the exception's name |
| `spec.expiresAt` set in the past | Ignored again: update denied |
| `expiresAt` in the future | Admitted |

Two operational points follow. A team can apply an exception into its own namespace, see it accepted,
and not notice that it does nothing. And `expiresAt` makes "exceptions expire" enforceable rather than
a review-meeting promise. Whoever can write to the exception namespace can switch any policy off for
anything, so that namespace's RBAC is part of the policy's security.

### Kyverno 1.20 and `ClusterPolicy` (measured and documentation)

Kyverno's upgrade notes say 1.20 no longer executes `ClusterPolicy`, `Policy`, `CleanupPolicy`,
`ClusterCleanupPolicy` or the old `kyverno.io` `PolicyException`; the APIs remain for reading and
deleting, and the Helm chart blocks the upgrade if such objects exist. The lab saw both halves:

- Creating a `kyverno.io/v1` `ClusterPolicy` was **refused** by Kyverno's own webhook: 1.20 "no
  longer accepts create or update requests for them".
- A `ClusterPolicy` created while the admission controller was scaled to zero (standing in for one
  that existed before an upgrade) was stored, its status said `policy is not enforced`, and a pod that
  violated it was admitted.

Migration means rewriting each rule as a CEL policy of the matching type (validate to
`ValidatingPolicy`, mutate to `MutatingPolicy`, generate to `GeneratingPolicy`, verifyImages to
`ImageValidatingPolicy`, cleanup to `DeletingPolicy`, exceptions to the new `PolicyException`), testing
each with `kyverno test` (F8) and running it in Audit before deleting the old object. The migration
guide notes the logic inversion: a legacy `deny` condition becomes a CEL expression that must be true.

### Mutation (measured)

```yaml
--8<-- "labs/06-supply-chain/f3/manifests/default-requests.yaml"
```

The policy targets pods, and Kyverno autogenerated it for the same pod controllers as validation. With
the Deny policy above still on, a Deployment without requests was **admitted**, and its stored
template had `requests: {cpu: 50m, memory: 64Mi}`: mutating admission runs before validating
admission, so a default can make an object compliant before it is checked. Mutation is applied on
`CREATE` here; existing objects are not changed (`mutateExisting` is off by default), and background
scans report them as `fail` with "mutation is not applied", which is noise to expect in reports.

### Generation and deletion (measured)

A `GeneratingPolicy` created a default-deny `NetworkPolicy` in every namespace labelled `tenant=true`:

| Situation | Result |
|---|---|
| New namespace `tenant-1` | NetworkPolicy present within a second |
| `synchronize` on, NetworkPolicy deleted | Recreated within a second (new UID) |
| `synchronize` on, NetworkPolicy edited to Ingress only | Reverted within a second |
| `synchronize` off, NetworkPolicy deleted | Not recreated (waited 45 to 60 seconds) |
| `synchronize` off, new namespace `tenant-2` | Still generated |

Generation runs as the background controller's service account. In this install it could create
NetworkPolicies, ConfigMaps and ResourceQuotas but **not Secrets**, so the documentation's
clone-a-registry-secret example needs extra RBAC first.

A `DeletingPolicy` on a one-minute schedule was meant to delete pods labelled `lab/expired=true` in
`team-b`. It **did nothing for over two minutes**. The policy's status showed an empty message and an
updated `lastExecutionTime`; only the cleanup controller's log said `pods is forbidden`. After adding a
ClusterRole labelled `rbac.kyverno.io/aggregate-to-cleanup-controller: "true"` (the label the
controller's role aggregates), the pod was deleted at the next run. Deletion and generation policies
need a check that they *did* something, not only that they are ready.

### When Kyverno is down: a native policy keeps enforcing (measured)

`ValidatingPolicy` can generate a Kubernetes `ValidatingAdmissionPolicy` (VAP), which the API server
evaluates itself, with no webhook. The docs say pod-controller autogen and VAP generation are
mutually exclusive, so the lab's policy sets `podControllers.controllers: []`:

```yaml
--8<-- "labs/06-supply-chain/f3/manifests/no-latest-vap.yaml"
```

| Admission controller | `:latest` pod in `team-c` (generated VAP) | Pod without requests in `team-a` (webhook policies) |
|---|---|---|
| Running | Denied by `ValidatingAdmissionPolicy 'vpol-no-latest'` | Mutated, then admitted |
| Scaled to zero | **Still denied** by the VAP | **Admitted, not mutated**: Kyverno removed its webhooks on shutdown (F8 measured the same) |

This is the strongest answer to "what happens when Kyverno is down": put the rules that must never
fail open into policies that compile to VAP, and keep webhook-only features (mutation, generation,
image verification, external data) for rules that can tolerate a gap. [F4](04-kyverno-gatekeeper-vap.md)
compares the engines.

### Lockout and recovery (measured and practice)

A lockout happens when admission blocks the pods that admission needs: a policy (or a broken
webhook with `failurePolicy: Fail`) matches Kyverno's own namespace or the system namespaces, and
Kyverno cannot restart. Kyverno's defaults exclude `kube-system` and `kyverno` through the webhooks'
`namespaceSelector` (F8). Recovery is to delete the webhook configurations so the API server stops
calling them. The lab measured the catch: while Kyverno is running, it recreates them within a
second, so deletion only helps when Kyverno cannot run, and otherwise you scale the admission
controller down first (which also removes its resource webhooks) and fix the cause.

## Hands-on

```bash
bash labs/06-supply-chain/run-f3.sh     # about 12 minutes; Docker, kind, kubectl, helm
KEEP=1 bash labs/06-supply-chain/run-f3.sh   # keep the cluster f3 to explore
```

The script creates the cluster, installs Kyverno with a private Helm repository config, and runs the
nine parts above, stopping on any result that differs. Manifests are in `f3/manifests/`.

Exercises:

1. Change `require-requests` to also match `UPDATE` on `deployments/scale` and repeat the scale test.
2. Write the exception with `reportResult: pass` and compare the PolicyReport.
3. Move `require-requests` to a generated VAP; what do you lose? (Hint: autogen for Deployments.)

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Existing app lost its pods after a node drain | Policy switched to Deny with violators still running | Audit first; fix or except every violator; then Deny |
| Exception "does not work" | Created in a namespace exceptions are not allowed in, or `expiresAt` passed | Create it in the configured namespace; check the warning on apply |
| Policies stopped enforcing after an upgrade to 1.20 | Legacy `ClusterPolicy` objects are not executed | Migrate to `policies.kyverno.io` types before upgrading |
| Cleanup policy ready, nothing deleted | Cleanup controller lacks RBAC; status looks healthy | Aggregated ClusterRole; alert on the controller's errors; check results |
| Generated Secret never appears | Background controller cannot create Secrets by default | Aggregated ClusterRole for the background controller |
| Pods admitted unchecked during an upgrade | Admission controller scaled down removes its webhooks | Several replicas and a PDB; critical rules as generated VAP |
| Deleting webhooks does not unlock the cluster | Kyverno is running and recreates them in a second | Scale Kyverno down, then fix |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Deny immediately | Quick protection | Existing violators frozen; outages on drain |
| Audit, then Warn, then Deny | No surprises | Slower; needs someone to read reports |
| Mutate defaults instead of denying | Fewer rejections | Hides intent; existing objects not fixed |
| Generated VAP | Enforced by the API server even when Kyverno is down | CEL only; no pod-controller autogen; no mutation or external data |
| `synchronize: true` on generated objects | Drift corrected in a second | Teams cannot change them locally |

## Production and senior notes

- **Exceptions are a security boundary.** Restrict the exception namespace's RBAC, require
  `expiresAt`, and alert on exceptions created anywhere else (they are stored and silently ignored).
- **Report-driven rollout.** Export PolicyReport counts as metrics per policy and namespace; switch to
  Deny when the fail count is zero or every remaining fail has an exception.
- **Check the controllers' RBAC for every generate and delete policy,** and alert on controller errors;
  a ready policy is not a working policy.
- **Plan the 1.20 migration** as its own project: inventory legacy objects (the chart lists them),
  rewrite, test with `kyverno test`, run in Audit, then remove the old objects and upgrade.
- **High availability:** three admission replicas, a PodDisruptionBudget and anti-affinity (F8); a
  graceful stop of every replica removes the webhooks.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Background scans under Deny only report; existing workloads are safe." | Scans only report, but admission then blocks their updates and their replacement pods (measured). |
| "An exception that applied without error is in effect." | One in the wrong namespace was stored and ignored (measured). |
| "Kyverno 1.20 still runs ClusterPolicy, just deprecated." | It refuses new ones and does not enforce existing ones (measured). |
| "When Kyverno is down, nothing enforces." | Policies generated as ValidatingAdmissionPolicy kept denying (measured). |
| "Deleting the webhooks fixes a stuck cluster." | Only if Kyverno is not running; otherwise they return within a second. |

## Interview section

### Say it out loud (about 60 seconds)

> Kyverno is an admission webhook plus controllers: the admission controller mutates and validates,
> the reports controller scans existing objects into PolicyReports, the background controller
> generates, the cleanup controller deletes. I roll policies out Audit, then Warn, then Deny, because
> in a lab, switching to Deny froze an existing non-compliant Deployment: no updates, no scale-up, and
> its pod was not replaced after deletion. Exceptions are PolicyExceptions in one locked-down
> namespace with an expiry; one created elsewhere was stored but ignored. On 1.20 the old ClusterPolicy
> type is refused and not enforced, so migration comes before the upgrade. For rules that must not fail
> open I generate native ValidatingAdmissionPolicies, which kept denying with Kyverno scaled to zero.

### Fundamental

**Q1. Audit, Warn and Deny: what does each do?** Audit admits and records a report result; Warn
admits and returns a warning to the client; Deny rejects the request. Background scans report on
existing objects in all modes and never delete them.

**Q2. What does autogen do?** It turns a policy written for pods into equivalent rules for the pod
controllers, so a bad Deployment is rejected when applied rather than failing to create pods later.

### Senior

**Q3. You switch a policy to Deny. What can break that was running fine?** Existing violators: their
updates are denied, scale-ups and replacement pods fail to be created, so the next node drain takes
them down. Read reports first and except or fix them.

**Q4. How do you design exceptions?** One namespace, write access limited to the policy owners,
narrow CEL match, an owner and ticket in annotations, `expiresAt`, and alerts on exceptions created
outside that namespace.

### Staff

**Q5. Kyverno must enforce security policy across 40 clusters with no fail-open window during
upgrades. Design it.** Critical rules as ValidatingPolicies that generate VAPs (enforced by the API
server); webhook-only rules for mutation and image verification with three replicas, a PDB and
`failurePolicy: Fail` scoped away from system namespaces; policies in Git, tested with `kyverno test`,
rolled out Audit to Deny with report metrics; exceptions in one namespace with expiry; alerts on
webhook configuration changes, controller errors and exception creation; migration off legacy types
before 1.20.

## One-screen cheat sheet

| | |
|---|---|
| Rollout | `validationActions: [Audit]` -> `[Warn]` -> `[Deny]`; reports: `kubectl get policyreports -A` |
| Deny and old objects | updates denied, replacement pods denied; scale subresource not matched |
| Exception | `policies.kyverno.io/v1 PolicyException`, `policyRefs`, CEL `matchConditions`, `expiresAt`; only in the configured namespace |
| 1.20 legacy | `ClusterPolicy` create refused; existing ones `not enforced` |
| Mutation | runs before validation; autogen for pod controllers; existing objects reported, not changed |
| Generate | background controller; `synchronize` reverts edits in about a second; Secrets need RBAC |
| Delete | cleanup controller; RBAC by label `rbac.kyverno.io/aggregate-to-cleanup-controller` |
| Kyverno down | generated VAP still enforces; webhook policies do not |

## Self-check

1. A team says their exception is not working, though `kubectl apply` succeeded. Two causes?
2. Why can a mutating policy make a Deny policy pass?
3. Your DeletingPolicy is ready and has a recent `lastExecutionTime`, but nothing is deleted. Where do
   you look?

<details markdown="1"><summary>Answers</summary>

1. It was created outside the allowed exception namespace (stored with a warning, ignored), or its
   `expiresAt` has passed.
2. Mutating admission runs before validating admission, so the defaults are in the object when it is
   validated.
3. The cleanup controller's log: in the lab it lacked RBAC to list pods (`pods is forbidden`). Add an
   aggregated ClusterRole.

</details>

## Sources

- Kyverno docs: How Kyverno works. <https://kyverno.io/docs/introduction/how-kyverno-works/>;
  ValidatingPolicy (autogen, VAP generation, webhook timeout). <https://kyverno.io/docs/policy-types/validating-policy/>;
  MutatingPolicy. <https://kyverno.io/docs/policy-types/mutating-policy/>;
  GeneratingPolicy. <https://kyverno.io/docs/policy-types/generating-policy/>;
  DeletingPolicy. <https://kyverno.io/docs/policy-types/deleting-policy/>;
  Policy exceptions. <https://kyverno.io/docs/exceptions/>;
  Policy reports. <https://kyverno.io/docs/policy-reports/>;
  Upgrading (1.20). <https://kyverno.io/docs/installation/upgrading/>;
  Migration to CEL policies. <https://kyverno.io/docs/guides/migration-to-cel/>
- Handbook lab: `labs/06-supply-chain/run-f3.sh` (Kyverno 1.20.0, chart 3.10.0, kind, Kubernetes 1.37.0;
  2026-12-02).
