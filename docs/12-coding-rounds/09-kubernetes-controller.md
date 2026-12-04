# L9 A small Kubernetes controller with controller-runtime

**Reading time:** 25 minutes · **Priority:** P0 · **Last verified:** 2026-12-05
**Prerequisites:** [C7](../03-kubernetes/07-controllers.md) (informers, work queues, a Python controller, measured),
[C21](../03-kubernetes/21-extensibility.md) (this controller running on kind: drift repair, leader election,
finalizers, measured).

**Progress**

- [ ] I can write a reconcile function that is idempotent, owns its children and reports status
- [ ] I can explain each controller-runtime piece I use (manager, builder, client, `CreateOrUpdate`, finalizers)
- [ ] I can test a reconciler without a cluster
- [ ] I can answer the follow-ups: conflicts, requeues, deletion, scale

## Why this exists

Platform and SRE coding rounds increasingly ask for "a small operator": given a custom resource, make the cluster
match it. The interviewer is looking for the controller pattern (level-triggered, idempotent reconcile), not for
memorised APIs. This chapter gives the problem, a Python version of the logic as pure functions (what to write on a
whiteboard), and the Go version with controller-runtime that C21 ran on a real cluster, with unit tests on
controller-runtime's fake client. Tests: `labs/22-coding/run-l.sh` (Python and the Go controller tests), runs 1 and
2 on 2026-12-05.

## The problem

> A `Website` resource has `image`, `replicas` and `tier`. For each Website, run a Deployment and a Service in its
> namespace, register its URL in a `registry` namespace, and report readiness in status. Deleting the Website must
> remove everything. Hand edits to the Deployment must be undone.

Clarifying questions worth asking: Who else writes these objects (field ownership)? What must happen to the registry
entry when the controller is down during a delete (finalizer)? Is the Website namespaced? What does "ready" mean (all
replicas ready for the current spec)? How many Websites (one controller per kind, informer cache sizing)?

## How it actually works

### Python: the logic as pure functions

```python
--8<-- "labs/22-coding/py/reconcile.py"
```

### Go: the controller (controller-runtime v0.25.3)

```go
--8<-- "labs/12-controller/controller/main.go"
```

### Tests (Go, fake client)

```go
--8<-- "labs/12-controller/controller/main_test.go"
```

### Notes

- **Level-triggered**: the reconcile reads the current Website and current children and converges; it never asks
  "what event happened". The same function handles create, update, drift and deletion. Kubebuilder's good-practices
  page says writing logic for specific events goes against the pattern (C21).
- **Idempotent**: `TestIdempotent` checks that a second pass does not rewrite the Deployment (same
  `resourceVersion`); the Python test checks that the plan becomes empty. The trick is to set **only the fields you
  own** inside `CreateOrUpdate`, so server-side defaults do not look like differences (the Python
  `test_server_defaults_do_not_cause_updates`).
- **Ownership**: `SetControllerReference` makes the Deployment and Service children of the Website: the garbage
  collector deletes them with it, and `Owns(...)` in the builder turns a change to a child into a reconcile of its
  parent, which is how drift is repaired (`TestDriftIsRepaired`; 0.2 to 0.75 s on kind in C21).
- **Finalizer only for what owner references cannot reach**: the registry entry is in another namespace. The
  finalizer is added before creating it and removed after deleting it (`TestDeletionRunsFinalizer`); C21 measured the
  Website staying Terminating while the controller was down.
- **Status through the subresource**, with `observedGeneration` and a `Ready` condition; Ready only when the
  Deployment has caught up with its own spec (`TestStatusFollowsDeployment`).
- **Errors are retried**: returning an error requeues with backoff; a `409 Conflict` from a stale cache is normal
  (C21 saw 0 or 1 per run).
- **Complexity**: one reconcile does a constant number of cache reads and at most a few API writes; cost scales with
  the number of Websites and their churn, bounded by the work queue's concurrency and the client's QPS (C25).

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Every reconcile updates the Deployment | Replacing whole structs, wiping server defaults | Set only owned fields |
| Children left behind after delete | No owner reference | `SetControllerReference` |
| Website stuck Terminating | Finalizer never removed (controller down or erroring) | Remove after cleanup; alert on stuck finalizers |
| Drift not repaired | Not watching children | `Owns(&appsv1.Deployment{})` |
| Status "Ready" for an old spec | No `observedGeneration` check | Compare generations |
| Hot loop of reconciles | Writing status that changes every pass (timestamps) | Only update when values change |

## Interview section

**Q. Write a controller that keeps a Deployment for each custom resource.** Clarify ownership and deletion, then write
reconcile: get the resource (not found: return), handle deletion with a finalizer if anything external exists,
create-or-update children setting only owned fields with an owner reference, then write status with
observedGeneration. Watch the resource and its children. Test with a fake client: creation, idempotency, drift,
status, deletion.

**Follow-ups.** *Why not react to events?* Events can be missed or coalesced; reading current state makes the
reconcile correct whatever happened. *What about two replicas of the controller?* Leader election (C21 measured a
16 to 17 s takeover). *Conflicts?* Return the error and let the queue retry, or use server-side apply.

## Self-check

1. Why does the Go test compare `resourceVersion` before and after a second reconcile?
2. Why does the registry entry need a finalizer but the Deployment does not?

<details markdown="1"><summary>Answers</summary>

1. An unchanged `resourceVersion` proves the second pass wrote nothing: the reconcile is idempotent.
2. The Deployment has an owner reference, so garbage collection deletes it; owner references cannot cross
   namespaces, so the registry entry needs explicit cleanup before the Website disappears.

</details>

## Sources

- controller-runtime (v0.25.3): README and packages `controllerutil`, `client/fake`.
  <https://github.com/kubernetes-sigs/controller-runtime>
- Kubebuilder book: Good practices. <https://book.kubebuilder.io/reference/good-practices.html>
- Kubernetes docs: Operator pattern. <https://kubernetes.io/docs/concepts/extend-kubernetes/operator/>
- Handbook labs: `labs/22-coding/py/reconcile.py`, `labs/12-controller/controller/main.go` and `main_test.go`,
  run by `labs/22-coding/run-l.sh` (2026-12-05); on a cluster, `labs/12-controller/run-c21.sh` (C21).
