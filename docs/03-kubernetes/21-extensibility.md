# C21 Extensibility: CRDs, operators, webhooks, admission policy

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C4](04-api-server.md) (admission order, ValidatingAdmissionPolicy and MutatingAdmissionPolicy,
measured), [C7](07-controllers.md) (informers, work queues, reconcile), [J3](../10-platform-engineering/03-self-service-platform-apis.md)
(a CRD as a platform API: schema, CEL, unknown fields and conversion `None`, measured).

**Progress**

- [ ] I can design a CRD whose schema enforces what it can, and evolve it without stranding objects
- [ ] I can write a reconcile function that is idempotent, owns its objects and reports status correctly
- [ ] I can say what a finalizer is for, and what happens when its controller is down
- [ ] I can say what happens to the cluster when a conversion or admission webhook is down or slow
- [ ] I can choose between a CEL policy, a webhook and an operator

## Why this exists

Every platform eventually extends the Kubernetes API: a CRD for its abstraction, a controller to make it real,
and admission rules to keep it safe. Interviews probe the operational edges: *what makes a good operator? how do
conversion webhooks work? what happens when a webhook is down? when is CEL enough?* This chapter measures them
with a real controller-runtime operator and a small webhook server on kind. Lab:
`labs/12-controller/run-c21.sh`, 2026-12-02, runs 4 to 7 on fresh clusters (runs 1 to 3 exposed lab bugs, all in
the script: a counter in a subshell, a metric with no series yet, cleanup order on a kept cluster).

## Mental model

```text
 CRD           schema (OpenAPI + CEL) enforced by the API server; defaults; pruning; versions + conversion
 controller    watch (informers) -> queue of keys -> reconcile(key): read desired + actual, converge, write status
               owns children via ownerReferences (GC deletes them); finalizer for anything GC cannot reach
 status        written through /status; does not bump metadata.generation; observedGeneration says "I saw spec N"
 webhooks      conversion (every read/write in a non-stored version) and admission (every matching request):
               in the request path, so their availability is the API's availability
 CEL policy    VAP / MAP run inside the API server: no network hop, no deployment, but no external calls
```

## How it actually works

### What the CRD schema alone enforces (measured; J3 measured the same basics)

`Website` (`crd-website.yaml`) has `image`, `replicas` (1 to 10, default 1) and `tier` (`dev` or `prod`, default
`dev`), a CEL rule `self.tier == 'prod' || self.replicas <= 3` and a transition rule `self == oldSelf` on `tier`:

| Request | Result |
|---|---|
| Unknown `spec.colour`, kubectl default | Rejected: `strict decoding error: unknown field "spec.colour"` |
| Same with `--validate=warn` / `--validate=false` | Warning only / silent; **stored without `colour`** (pruned) |
| `spec: {}` | Stored as `{image: fortio/fortio:1.69.5, replicas: 1, tier: dev}` (defaults) |
| `replicas: 20` | `spec.replicas in body should be less than or equal to 10` |
| `dev` with `replicas: 5` | `spec: Invalid value: dev websites run at most 3 replicas` (CEL) |
| Change `tier` dev to prod | `spec.tier: Invalid value: "prod": tier is immutable` (transition rule) |

**Ratcheting.** The lab then lowered `maximum` from 10 to 4 while a `prod` Website with `replicas: 5` existed:

| Update to the existing object | Result |
|---|---|
| Relabel it, leaving `replicas: 5` unchanged | **Accepted** |
| `replicas` 5 to 6 | Rejected: should be less than or equal to 4 |
| A new Website with `replicas: 5` | Rejected |

The Kubernetes docs call this validation ratcheting: an update may leave an already-invalid part invalid as long
as it does not change it. It lets you tighten a schema without breaking every client that touches old objects;
the docs list exceptions (such as `allOf`, `oneOf`, `anyOf`) and note that transition rules are never ratcheted.

**Status subresource.** With `subresources.status` enabled:

| Write | `metadata.generation` | Effect |
|---|---|---|
| Create | 1 | |
| Change `spec.replicas` | **2** | |
| Write status through `/status` | **2** (unchanged) | Status stored |
| Write `status.readyReplicas: 9` through the main resource | 2 | **Ignored**: status stayed 2 |

The docs say generation increments for all changes except to `.metadata` or `.status`, and that the main
endpoint ignores status changes. That split is what makes `status.observedGeneration` meaningful: a controller
copies the generation it acted on, and `observedGeneration < generation` means "spec changed, not yet acted on".

### The operator (measured)

`controller/main.go` is a single-file controller on **controller-runtime v0.25.3** (k8s.io v0.37.0, Go 1.27.4),
with the API types written by hand instead of generated. A Website becomes a Deployment and a Service owned by it,
plus an entry in a `registry` namespace that stands for external state. Two replicas ran with leader election.

| Check | Result (runs 4 to 7) |
|---|---|
| Website `shop` with `replicas: 2` to `Ready=True` | 7 to 17 s (first run on a node pulls the Fortio image) |
| Deployment and Service `ownerReferences` | `Website/shop`, `controller: true` |
| Reconcile log lines: lease holder / standby | 8 or 9 / **0** |
| Deployment deleted by hand | Recreated after 0.2 to 0.75 s |
| Deployment scaled to 5 by hand | Back to 2 after 0.2 to 0.73 s |
| `spec.replicas` 2 to 3 | `readyReplicas 3`, `observedGeneration 2`, `generation 2` |
| `controller_runtime_reconcile_total` on the leader | 32 to 34 `success`, 0 or 1 `error` |
| The errors | `409 Conflict`, "the object has been modified": a status write from a stale cached copy, retried successfully |
| Leader pod deleted | Standby took the Lease after **16 to 17 s** (`leaseDurationSeconds: 15`) |

Reading it:

- **Drift is repaired because the controller watches what it owns** (`Owns(&appsv1.Deployment{})`): a change to
  the child enqueues the parent, and the reconcile compares desired with actual. Nothing in the code handles
  "deleted" or "scaled" events specifically; the Kubebuilder good-practices page warns that writing reconcile
  logic for specific events goes against the pattern.
- **Conflicts are normal.** The client reads from the informer cache, which can be one write behind; the API
  server's optimistic concurrency refuses the stale update, and the work queue retries with backoff. An operator
  that treats 409 as an incident is misreading it; one that shows hundreds a minute has a hot loop.
- **Leader failover waits for the lease.** The deleted leader did not release the Lease (controller-runtime's
  `LeaderElectionReleaseOnCancel` defaults to false), so the standby waited for it to expire: about the lease
  duration. Its documentation says releasing on stop significantly speeds up voluntary handovers, but is unsafe
  unless the binary ends immediately when the manager stops.
- **Write only the fields you own.** The first draft replaced the whole container list on every pass, which wipes
  server-side defaults and makes every reconcile an update; the lab's version sets only image, args and ports.

### Finalizers: cleanup that owner references cannot do (measured)

Owner references cannot cross namespaces, so the `registry` entry is cleaned up by a finalizer
(`handbook.example.com/registry`). With the controller scaled to 0, `kubectl delete website shop`:

| Moment | State |
|---|---|
| 5 s after delete, controller down | Website still exists with `deletionTimestamp` set and the finalizer; registry entry and Deployment still there |
| Controller started | Website gone after 16 to 20 s (pod start plus waiting for the old Lease); registry entry gone |
| Then | Deployment and Service removed by the garbage collector (they were owned) |

A finalizer is a promise that someone will come back. If the controller is uninstalled first, objects stay
`Terminating` for ever, and so does their namespace: uninstall order matters (delete the custom resources, let
the controller finish, then remove it), and removing a finalizer by hand skips the cleanup it stood for.

### Versions and conversion webhooks (measured)

`Widget` serves `v1` (storage, `spec.count`) and `v2` (`spec.size`, the same number renamed).

| Object | Strategy `None`: as v1 / as v2 | After switching to a conversion webhook: as v2 |
|---|---|---|
| `w1`, created as v1 `count: 5` | `{count: 5}` / `{}` | `{size: 5}` |
| `w2`, created as v2 `size: 7` | `{}` / `{}` | **`{}`: the value was lost at write time** |
| `w3`, created as v2 `size: 9` with the webhook | `{count: 9}` / `{size: 9}` | |

With `None` the API server only changes `apiVersion` (the docs say so), and the stored v1 object was pruned
against the v1 schema, so `size: 7` never reached etcd. The webhook fixes future reads and writes, not data
already pruned. Then the webhook was scaled to 0:

| Request with the conversion webhook down | Result |
|---|---|
| `get widget w1` as v1 (the stored version) | ok |
| `get widget w1` as v2 | `StorageError: corrupt object ... conversion webhook for handbook.example.com/v1, Kind=Widget failed` |
| Delete the namespace holding Widgets (seen in a development run) | Namespace stuck `Terminating`: `NamespaceDeletionContentFailure` with the same conversion error |

A conversion webhook is in the path of every request in a non-stored version, including the namespace
controller's cleanup and any client that prefers the newer version. Run it like the API server: replicas, a
PodDisruptionBudget, and alerts.

### Admission webhooks when they are down or slow (measured)

A `ValidatingWebhookConfiguration` for ConfigMap creates, scoped by `namespaceSelector` to namespaces labelled
`c21-webhook=on`:

| Webhook state | `failurePolicy` | `timeoutSeconds` | Create in `cmtest` | Time |
|---|---|---|---|---|
| Healthy, labelled `forbidden=yes` | Fail | 2 | Denied with the webhook's message | 0.2 s |
| Down (0 replicas) | Fail | 2 | `failed calling webhook ... connect: connection refused` | 0.15 to 0.4 s |
| Down, namespace not selected | Fail | 2 | ok | |
| Down | Ignore | 2 | ok; `apiserver_admission_webhook_fail_open_count` 0 to 1 | 0.3 s |
| Slow (sleeps 5 s) | Fail | 2 | `context deadline exceeded` | 2.2 to 2.6 s |
| Slow | Ignore | 2 | ok, but every request waits the timeout | 2.2 to 2.5 s |
| Slow | Fail | 10 | ok | 5.2 to 5.5 s |

`apiserver_admission_webhook_rejection_count` then showed `error_type=calling_webhook_error` (code 503) twice and
`no_error` (code 403, the explicit denial) once. Lessons that match the documentation: an explicit denial always
denies, whatever the failure policy; `Fail` turns an outage into refused writes, but quickly when the endpoint
refuses connections; a **slow** webhook costs every matching request up to `timeoutSeconds` (default 10, maximum
30) even with `Ignore`; and `namespaceSelector` (plus `objectSelector` and `matchConditions`) is what keeps a
broken webhook from blocking `kube-system` and its own repair. Alert on the fail-open counter: with `Ignore`, a
security webhook that is down looks exactly like one that approves everything.

### Choosing the extension point (practice)

| Need | Use |
|---|---|
| Field shapes, ranges, enums, cross-field and immutability rules for your own CRD | CRD schema and CEL (no code, ratcheting for evolution) |
| Rules on built-in or third-party types, no external data | ValidatingAdmissionPolicy; MutatingAdmissionPolicy for defaults (C4) |
| Rules that need external data, or logic CEL cannot express | Validating or mutating webhook, scoped tightly, HA |
| Renaming or restructuring fields between versions | Conversion webhook, or keep both fields and migrate |
| Continuous convergence of real resources (create, repair, clean up) | A controller (operator) |

An **operator**, in the Kubernetes docs' description, captures the aim of a human operator who looks after a
service, in code that automates tasks beyond what Kubernetes itself provides: install, upgrade, backup, failover. Good ones reconcile one kind per controller, are idempotent and
level-triggered, own their children, report conditions with `observedGeneration`, use finalizers only for what
garbage collection cannot reach, run least-privilege RBAC and leader election, and expose metrics.

## Hands-on

```bash
bash labs/12-controller/run-c21.sh      # about 10 minutes; Docker, kind, kubectl, openssl; KEEP=1 keeps c21
```

Exercises:

1. Set `LeaderElectionReleaseOnCancel: true` in `main.go`, rebuild, and repeat the leader failover. What changes?
2. Make the reconcile replace the whole container list again and count `controller_runtime_reconcile_total` and
   Deployment `resourceVersion` changes after 2 minutes idle.
3. Write the same "deny `forbidden=yes`" rule as a ValidatingAdmissionPolicy and compare its latency with the webhook's.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Objects and their namespace stuck `Terminating` | Finalizer whose controller is gone | Start the controller; uninstall CRs before controllers |
| Reads of a CR version fail with `corrupt object` | Conversion webhook down | HA conversion webhook; alert on it |
| A renamed field silently disappears | Conversion `None` with a schema change | Conversion webhook or keep both fields |
| Every deploy fails within a second | Admission webhook down, `Fail` | HA webhook, narrow selectors, exclude `kube-system` |
| Every write takes 2 to 10 s longer | Slow webhook (even with `Ignore`) | Short timeouts, fix the webhook, or move to CEL |
| Security policy quietly not enforced | `Ignore` with the webhook down | Alert on `apiserver_admission_webhook_fail_open_count` |
| Status lags spec, `observedGeneration` behind | Controller down, erroring or not leader | Check the Lease holder, reconcile errors, queue depth |
| Many 409 conflicts per minute | Hot loop or several writers | Write only owned fields; one controller per kind |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| CRD + CEL only | No code to run, enforced by the API server | No side effects, no external data |
| Webhook | Any logic, external data | Network hop in the request path; must be HA |
| Operator | Real convergence and lifecycle | A long-lived component to secure, upgrade and monitor |
| Helm/GitOps without an operator | Simple, declarative | No ongoing repair, no day-2 logic |
| Aggregated API server | Full control of storage and semantics | Much more to build and run; rarely needed |

## Production and senior notes

- **The extension is part of the control plane**: conversion and admission webhooks need replicas, PDBs, priority,
  and alerts, and their outage is an API outage.
- **Design the API first**: names, versions, defaults and status conditions are hard to change once users depend
  on them; ratcheting and optional fields are how you evolve safely.
- **Uninstall is a feature**: document the order (custom resources, then controller, then CRD) or users will
  find stuck namespaces.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A conversion webhook recovers fields lost under `None`." | Pruned at write time; the webhook only fixed new objects (measured). |
| "`failurePolicy: Ignore` makes a webhook harmless." | A slow webhook still added the full 2 s timeout to every request (measured). |
| "The standby takes over as soon as the leader dies." | It waited about the 15 s lease duration (measured). |
| "Writing status through the main resource works." | It was ignored once the status subresource was enabled (measured). |
| "409 Conflict in a controller is a bug." | One per run here, from a stale cache; retried by design (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> I start with the CRD schema: types, bounds, defaults and CEL rules, including transition rules for
> immutability, enforced by the API server with no code; ratcheting lets me tighten rules without breaking old
> objects. The controller is level-triggered: it watches its kind and the children it owns, and each reconcile
> compares desired and actual, so a deleted Deployment came back in under a second without any event-specific
> code. Status goes through the status subresource with observedGeneration. Finalizers are only for what
> owner references cannot reach; with the controller down, deletion waits. Webhooks are in the request path:
> with Fail a down webhook refuses writes, a slow one costs every request its timeout even with Ignore, and a
> down conversion webhook made reads of the other version fail.

### Fundamental

**Q1. What is the status subresource for?** Separate permissions and writes for status, and a `generation` that
only counts spec changes, so `observedGeneration` can show whether the controller has caught up.

### Senior

**Q2. What happens when an admission webhook is down?** With `Fail`, matching requests are refused; with
`Ignore`, they pass unchecked and the fail-open counter rises. Scope it with selectors so `kube-system` and the
webhook's own namespace are not matched.

**Q3. How do conversion webhooks work?** The API server sends a ConversionReview with objects and the desired
version whenever a request uses a version other than the stored one; the webhook returns converted objects.

### Staff

**Q4. Review an operator before it goes to 500 clusters.** Idempotent reconcile, one kind per controller, owned
children, conditions with observedGeneration, finalizers only where needed and an uninstall order, least
privilege, leader election, metrics and alerts on errors and queue depth, HA for any webhooks, CRD versioning
plan, and an upgrade test with existing objects.

## One-screen cheat sheet

| | |
|---|---|
| CRD schema | defaults, bounds, enums, CEL (`x-kubernetes-validations`), transition rules (`oldSelf`), ratcheting |
| Unknown fields | kubectl strict rejects; otherwise pruned silently |
| Status subresource | `/status` only; generation counts spec changes; main endpoint ignores status |
| Reconcile | level-triggered, idempotent, owned children, write only owned fields, 409 = retry |
| Finalizer | cross-namespace or external cleanup; controller down = stuck Terminating |
| Leader election | standby waited 16 to 17 s for a 15 s lease (no release on cancel) |
| Conversion | `None` only relabels (prunes renamed fields); webhook down = other version unreadable |
| Admission webhook | Fail: refused fast if down · slow: costs the timeout even with Ignore · alert on fail-open |

## Self-check

1. Why did the standby controller take 16 seconds to take over?
2. Why did `w2` stay empty after the conversion webhook was installed?
3. A webhook has `failurePolicy: Ignore`. Why can it still slow down the whole cluster?

<details markdown="1"><summary>Answers</summary>

1. The old leader did not release the Lease, so the standby waited for the 15 s lease to expire.
2. Under `None`, the v2 object was stored as v1 and `size` was pruned before it reached etcd.
3. Ignore applies after the call fails; a slow webhook makes every matching request wait up to `timeoutSeconds`.

</details>

## Sources

- Kubernetes docs: Extend the Kubernetes API with CustomResourceDefinitions (pruning, defaulting, validation rules,
  transition rules, ratcheting, status subresource).
  <https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definitions/>; Versions in
  CustomResourceDefinitions (`None` strategy, webhook conversion, storage versions).
  <https://kubernetes.io/docs/tasks/extend-kubernetes/custom-resources/custom-resource-definition-versioning/>
- Kubernetes docs: Dynamic admission control (failure policy, timeouts, selectors, matchConditions, metrics).
  <https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/>; Validating
  admission policy. <https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/>;
  Operator pattern. <https://kubernetes.io/docs/concepts/extend-kubernetes/operator/>
- controller-runtime README (compatibility table). <https://github.com/kubernetes-sigs/controller-runtime>;
  Kubebuilder book: Good practices. <https://book.kubebuilder.io/reference/good-practices.html>
- Handbook lab: `labs/12-controller/run-c21.sh` (controller-runtime v0.25.3, Go 1.27.4, kind with Kubernetes 1.37.0,
  Python 3.14 webhook; 2026-12-02).
