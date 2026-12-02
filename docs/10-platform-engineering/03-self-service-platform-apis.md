# J3 Self-service infrastructure and platform APIs

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [J1](01-platform-as-a-product.md), [J2](02-idp-backstage-golden-paths.md);
[C4](../03-kubernetes/04-api-server.md) (the API server's request path); [E3](../05-iac-cicd-gitops/03-modules-environments.md) (Terraform modules).

**Progress**

- [ ] I can compare platform API styles: tickets, Terraform modules, Kubernetes CRDs, portal forms
- [ ] I can design an abstraction at the right level of leakiness
- [ ] I can make the API server validate a platform API: schema, defaults, CEL rules, field validation
- [ ] I can version a platform API without losing data, and say what conversion strategy `None` does
- [ ] I can grant developers the abstraction without granting what it creates

## Why this exists

Self-service means a developer gets a database, a queue or an environment by declaring what they need,
not by filing a ticket. The interface through which they declare it is the platform's API, and it has the
same problems as any public API: what to expose, how to validate it, how to change it without breaking
users. Interviews ask *how much Kubernetes should a developer see?* and *how do you version a platform
API?* This chapter measures one answer, a `Database` CustomResourceDefinition enforced by the Kubernetes
API server alone, on kind (Kubernetes 1.37.0). Lab: `labs/23-platform/run-j3.sh`, 2026-12-02, three runs
(runs 2 and 3 identical; run 1 failed only in teardown, now retried).

## Mental model

```text
 interface styles   ticket (human API) · Terraform module (plan-time API) · CRD (cluster API) · portal form
 good abstraction   intent in (engine, size, storage) · platform decides how (StatefulSet, backups, alerts)
                    escape hatches documented · status out (ready, endpoint, conditions)
 API server gives   schema (types, enums, ranges, required) · defaults · CEL rules (cross-field, transitions)
                    pruning of unknown fields · versions, deprecation warnings · RBAC per resource
 controller gives   the actual work (not in this lab; see L9)
```

## How it actually works

### Choosing the interface (practice)

| Style | Good for | Watch out for |
|---|---|---|
| Ticket | Rare, judgement-heavy requests | Latency, no history as code; it is a human API |
| Terraform module | Cloud resources, plan reviewed before apply (E3) | Version pinning across many callers; state ownership |
| Kubernetes CRD + controller | Things that live with workloads; continuous reconciliation | Controller to build and run (L9); RBAC design |
| Portal form or template | Discovery, one-off creation (J2) | Often generates one of the above; avoid a second source of truth |

The level of leakiness is the core design choice. Expose **intent and the knobs teams legitimately
need** (engine, size class, storage, backup retention); hide **mechanism** (StatefulSet, storage class,
replication); offer **documented escape hatches** for the few teams who must go below the abstraction, and
make them own what they take.

### The API server validates the abstraction (measured)

The lab's `Database` CRD (`platform.example.com/v1`) declares `engine` (enum `postgres`, `mysql`), `size`
(enum `small`, `medium`, `large`), `storageGB` (10 to 1000, default 20) and `backup` (defaults `enabled:
true`, `retentionDays: 7`), plus CEL rules. With no controller running, the API server alone did this:

| Request | Result |
|---|---|
| `{engine: postgres, size: small}` | Created; stored with every default filled in |
| `engine: mongodb` | Rejected: `Unsupported value ... supported values: "postgres", "mysql"` |
| No `size` | Rejected: `spec.size: Required value` |
| `storageGB: 5` | Rejected: must be at least 10 |
| `size: large` with the default 20 GB | Rejected by a cross-field CEL rule: `size large needs storageGB of at least 100` |
| Change `engine` on an existing Database | Rejected by a transition rule (`self == oldSelf`): `engine is immutable` |
| Shrink storage 20 to 15 | Rejected (`self >= oldSelf`): `storageGB can only grow` |
| Grow storage 20 to 50 | Accepted |

`kubectl explain database.spec` printed the descriptions written in the schema: the API documents itself
in the place developers already look. Transition rules (`oldSelf`) are what make "immutable" and "can only
grow" enforceable without a webhook.

### Unknown fields (measured and documentation)

The Kubernetes docs say unknown fields in a structural CRD are pruned before being stored, and that
kubectl also checks for them. Both happened:

| Request with `spec.replicas: 3` (not in the schema) | Result |
|---|---|
| `kubectl apply` (default validation) | Rejected: `strict decoding error: unknown field "spec.replicas"` |
| `kubectl apply --validate=ignore` | **Accepted, and `replicas` silently dropped** |

A developer who thinks they asked for three replicas, through a client that does not validate strictly,
gets an object without them and no error. Strict validation in every client (CI, GitOps tools) matters.

### Versioning without losing data (measured and documentation)

The CRD also serves a deprecated `v1alpha1` in which storage was called `sizeGB` and `size` did not exist,
with conversion strategy `None`. The docs say `None` assumes the same schema for all versions and only
changes `apiVersion`. Creating `{engine: postgres, sizeGB: 200}` through `v1alpha1`:

| Step | Result |
|---|---|
| Create through `v1alpha1` | Accepted, with `Warning: platform.example.com/v1alpha1 Database is deprecated; use v1 (sizeGB is now storageGB)` |
| Read as `v1` | `{engine: postgres, storageGB: 20, backup: {...}}`: **the 200 GB request became the 20 GB default** |
| Read as `v1alpha1` | `{engine: postgres}`: `sizeGB` was pruned when stored as `v1` |
| Add a label through `v1` | **Rejected**: the stored object lacks `size`, and the CEL rule failed with `no such key: size` |

Two lessons. Renaming or restructuring fields needs a **conversion webhook** (or a migration that rewrites
objects), because `None` silently dropped the renamed field. Adding a **required** field in a new version
strands every existing object: it could not even be relabelled until someone fixed its spec. Safer
patterns: add optional fields with defaults, keep old fields until all objects and clients have moved,
watch `status.storedVersions` (here `["v1"]`), and remove a version only after migrating stored objects.

### Granting the abstraction, not the mechanism (measured)

A Role allowing `create` on `databases.platform.example.com` was bound to `dev@example.com`:

| `kubectl auth can-i create ... --as=dev@example.com` | Answer |
|---|---|
| `databases.platform.example.com` | yes |
| `statefulsets.apps` | no |
| `secrets` | no |

The developer can ask for a database but cannot create or change the StatefulSet or read the Secrets the
controller would create. That is the security half of an abstraction: the platform's controller holds the
broader permissions, and the API is the only door.

## Hands-on

```bash
bash labs/23-platform/run-j3.sh          # about 2 minutes; Docker, kind, kubectl; KEEP=1 keeps j3
```

Exercises:

1. Add `status` with a `Ready` condition and a subresource, and write the printer column for it.
2. Add an optional `highAvailability: boolean` field with a default; confirm old objects still update.
3. Write the conversion you would need for `sizeGB` to `storageGB` (a webhook or a one-off migration).

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| A requested setting "did nothing" | Unknown field pruned (client without strict validation) | Strict field validation everywhere; schema review |
| Values changed after a version upgrade | Renamed field with conversion `None` | Conversion webhook or migration; keep old fields |
| Old objects cannot be updated | New required field | Add fields as optional with defaults |
| Developers bypass the abstraction | RBAC on underlying resources | Grant only the platform API; the controller holds the rest |
| Everyone files exceptions | Abstraction too tight | Add the knob, or a documented escape hatch |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| CRD + controller | Continuous reconciliation, Kubernetes RBAC, GitOps-friendly | Controller to build and operate |
| Crossplane-style compositions | Compose cloud resources behind CRDs without writing a controller | Another control plane; debugging through layers |
| Terraform modules | Familiar, planned changes | Not continuously reconciled; versioning across callers |
| Validation in CRD schema and CEL | No webhook to run; enforced by the API server | Limited to the object itself; no external lookups |

## Production and senior notes

- **Design the API from user journeys** (J1): what a team asks for in their words, not your mechanism.
- **Version like a public API**: additive changes only, deprecation warnings, published timelines,
  conversion before removal.
- **Status is part of the API**: conditions, endpoints and errors where developers can see them.
- **Test the API**: admission tests with good and bad objects, like the lab, run in CI on every schema change.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Validation needs a webhook." | Schema and CEL rules, including transition rules, ran in the API server alone (measured). |
| "Serving two versions keeps old clients safe." | With conversion `None` a renamed field was silently dropped (measured). |
| "Unknown fields are rejected." | Only by clients that validate strictly; the server pruned them (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> A platform API takes intent, such as engine, size and storage, and hides mechanism. With a CRD, the API
> server enforced it with no controller: enums, required fields and ranges, defaults, a cross-field CEL rule,
> and transition rules making engine immutable and storage only growable. Unknown fields were rejected by
> kubectl but silently pruned with validation off. Versioning is where it bites: through a deprecated version
> with a renamed field and conversion None, a 200 GB request became the 20 GB default, and a new required
> field stranded old objects. So I make only additive changes, convert before removing versions, and grant
> developers the API, not the StatefulSets behind it.

### Fundamental

**Q1. What can a CRD validate without a webhook?** Types, enums, ranges, patterns, required fields,
defaults, and CEL rules, including cross-field and transition rules using `oldSelf`.

### Senior

**Q2. How much Kubernetes should a developer see?** Intent and the knobs they legitimately need; mechanism
hidden; documented escape hatches with ownership; RBAC on the abstraction only.

**Q3. How do you version a platform API?** Additive changes with defaults; deprecation warnings and dates;
a conversion webhook or migration for renames; remove a version only after `storedVersions` no longer lists it.

### Staff

**Q4. Platform API: CRDs, Terraform modules or tickets?** By the resource's lifecycle and users: CRDs for
things that live with workloads and need reconciliation, Terraform modules for cloud foundations reviewed at
plan time, tickets only for rare judgement calls; one source of truth per resource.

## One-screen cheat sheet

| | |
|---|---|
| Schema | `enum`, `minimum`/`maximum`, `required`, `default`, `description` (shows in `kubectl explain`) |
| CEL | `x-kubernetes-validations: [{rule, message}]`; `oldSelf` for immutability and growth-only |
| Unknown fields | pruned by the server; kubectl rejects unless `--validate=ignore` |
| Versions | `served`, `storage`, `deprecated`, `deprecationWarning`; `None` conversion only sets apiVersion |
| Safe change | additive, optional with default; migrate, then drop from `storedVersions` |
| RBAC | grant the platform resource, not the StatefulSets and Secrets behind it |

## Self-check

1. Why did the `v1alpha1` request for 200 GB end up with 20 GB?
2. What made the old object impossible to relabel?

<details markdown="1"><summary>Answers</summary>

1. Conversion `None` only changes `apiVersion`; `sizeGB` is not in the `v1` storage schema, so it was pruned,
   and `storageGB` took its default of 20.
2. `v1` requires `size`, which the old object lacked; validation of any update failed, and the CEL rule
   referencing `size` errored.

</details>

## Sources

- Kubernetes docs: Extend the Kubernetes API with CustomResourceDefinitions (validation, defaulting, field
  pruning, CEL validation rules). <https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definitions/>;
  Versions in CustomResourceDefinitions (conversion `None`, deprecation, `storedVersions`).
  <https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/>
- Handbook lab: `labs/23-platform/run-j3.sh` (kind with Kubernetes 1.37.0; 2026-12-02).
