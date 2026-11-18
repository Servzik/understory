# C7 Controllers and the reconcile loop

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [C4](04-api-server.md) (list, watch, resourceVersion, 409 conflicts),
[C6](06-scheduler.md) (the scheduler is one controller among many).

**Progress**

- [ ] I can explain level-triggered reconciliation and why a missed event does no lasting harm
- [ ] I can trace a Deployment to running pods, naming each controller and what it writes
- [ ] I can explain owner references, the three deletion propagation policies, adoption and finalizers
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Almost everything Kubernetes does after it stores your object is done by controllers: loops that
compare what you asked for with what exists and make one step towards it. Deployments, ReplicaSets, Jobs,
node health, garbage collection, namespace deletion, and every operator you install work this way.
Knowing the pattern explains behaviour that otherwise looks random: why a cluster survives a controller
outage, why deleting something "hangs", why a namespace is stuck in `Terminating` for days, why two
copies of an operator fight, and why a controller that writes on every event melts the API server.

## Mental model

A controller owns one kind of object and runs one function, **reconcile**, for one object at a time:

```text
             API server (stored desired state: spec; reported state: status)
               │ list once, then watch from that resourceVersion
               ▼
  informer: reflector ─▶ local cache (indexer) ─▶ event handlers ─▶ work queue of keys (namespace/name)
                                                                   │  a key already queued is not added again
                                                                   ▼
  worker:  key ─▶ read the CURRENT object (and what it owns) ─▶ compare ─▶ create/update/delete ─▶ done
             error? requeue with backoff         nothing to do? done (no write)
```

The important word is **current**. The event only says *which* object to look at; the reconcile reads
the whole state and makes it right. That is **level-triggered** behaviour: the controller reacts to the
level (the state now), not the edge (the change). An edge-triggered design that applies each delta in
turn breaks the moment one delta is lost; a level-triggered one recovers on the next look, whether that
look comes from another event, a relist after a 410, a periodic resync or a restart. The cost is
that reconcile must be **idempotent** (running it twice changes nothing the second time) and should write
only when something differs.

## How it actually works

### Informers, caches and work queues

client-go's informer does a **list** (which returns a resourceVersion) and then a **watch** from that
resourceVersion ([C4](04-api-server.md#resourceversion-watches-and-the-watch-cache)). Every event updates a local cache,
and handlers put the object's key on a **work queue**. When a watch ends or breaks, the reflector
watches again from the last resourceVersion it saw; only when that is too old (410 Gone) or the watch
cannot be re-established does it list again. Controllers read from the cache, not the API server, so a
thousand reconciles cost no API reads. One shared informer per resource type serves every controller in a
process (the controller manager runs one watch on pods for all its controllers).

Four details separate a correct controller from one that does damage. Workers must not start until the
informers report **synced** (`WaitForCacheSync` / `HasSynced`): reconciling against a half-filled cache
looks like "no pods exist" and over-creates, or like "nothing owns this" and deletes. A delete handler can
receive a **tombstone** (`cache.DeletedFinalStateUnknown`) instead of the object when the delete happened
while the watch was down and was only noticed at relist. Status goes through the **`/status`
subresource**, which has its own RBAC and does not change `metadata.generation`. And a cache-backed client
(controller-runtime's default) reads slightly **stale** data, so updates sometimes get 409 Conflict;
the normal answer is to requeue, not to bypass the cache.

The work queue gives three guarantees that controllers depend on:

- **De-duplication**: a key that is waiting is not added twice. Ten updates to one object while it waits
  become one reconcile.
- **One worker per key**: a key being processed is not handed to a second worker; if it is added again
  meanwhile, it is processed again afterwards.
- **Rate-limited retries**: a failed key is requeued with per-item exponential backoff (client-go's
  default controller limiter starts at 5 ms and caps at 1,000 s, combined with an overall 10 per second,
  burst 100 bucket). Success calls `Forget` and resets the backoff.

A **resync period** on an informer re-delivers every object *from the local cache* to the update handler
at that interval. It does not list from the API server again; it gives the controller a chance to
re-check things outside Kubernetes (or that it does not watch). Many built-in handlers ignore these
updates by comparing the old and new resourceVersion (the ReplicaSet controller does for pods), so the
extra work lands only in handlers that do not filter. The lab's tiny controller lists again on resync,
which is simpler to write but costs an API call each time.

### From a Deployment to running pods

1. `kubectl apply` sends the Deployment; the API server authenticates, admits and stores it
   (`metadata.generation: 1`).
2. The **deployment controller** sees it through its informer. It computes a hash of the pod template,
   finds no ReplicaSet for it, and creates `web-<hash>` with an owner reference to the Deployment and
   `replicas` set for the rollout. It writes a `ScalingReplicaSet` event.
3. The **ReplicaSet controller** sees a ReplicaSet wanting 3 pods and owning 0. It records an
   **expectation** of 3 creations (so it does not create more before its cache shows them), creates the
   pods in growing batches (1, 2, 4 ...) with an owner reference to the ReplicaSet, and writes
   `SuccessfulCreate` events.
4. The **scheduler** sees pods with no `nodeName` and binds each to a node ([C6](06-scheduler.md)).
5. The **kubelet** on that node sees a pod bound to it, starts it through the runtime
   ([C2](02-runtimes.md)) and writes the pod's status.
6. The ReplicaSet controller counts ready pods into the ReplicaSet's status; the deployment controller
   copies them into the Deployment's status and sets `status.observedGeneration` to the generation it
   acted on.

No component calls another. Each one watches the objects it cares about and writes others, which the
next one watches. In the lab, the events showed exactly this split (deployment controller: "Scaled up
replica set web-86d8686cfb from 0 to 3"; replicaset-controller: three "Created pod"; default-scheduler:
"Successfully assigned"), and the pod's `managedFields` listed two writers, `kube-controller-manager`
(created it) and `kubelet` (status). The scheduler set `spec.nodeName` through the `binding`
subresource, which left no managedFields entry.

`metadata.generation` goes up on every spec change (for Deployments, annotation changes bump it too,
because annotations can steer a rollout); `status.observedGeneration` says which generation
the controller has acted on. `generation > observedGeneration` means "the controller has not caught
up", which is how `kubectl rollout status` knows not to trust the rest of the status yet.

### What a stopped controller manager means

The lab moved the controller manager's static pod manifest away, so its process stopped. It then scaled
the Deployment from 3 to 6 and immediately to 2, and deleted one pod:

- Nothing reacted. The Deployment showed `generation=3 observedGeneration=1`, the ReplicaSet still
  wanted 3, and only 2 pods ran: the deleted pod was not replaced. The scheduler and kubelets kept
  working; existing pods were never at risk.
- When the manifest came back, the new process listed everything and reconciled from what it saw:
  "Scaled down replica set web-86d8686cfb from 3 to 2". The intermediate 6 never happened, because no
  controller ever saw it; nothing replayed the history.

That is the practical meaning of level-triggered: missing events cost latency, not correctness. The
same applies to a controller whose watch was broken, whose informer had to relist, or which crashed halfway
through a reconcile.

### Leader election

Controllers that must not run twice (two ReplicaSet controllers would both create pods) use a **Lease**
object (`coordination.k8s.io/v1`) as a lock. The leader renews `spec.renewTime` every few seconds;
others try to acquire it. The controller manager's defaults are a 15 s lease duration, a 10 s renew
deadline (a leader that cannot renew within it gives up and exits) and a 2 s retry period. The lab read
the lease `kube-system/kube-controller-manager`: holder `c7-control-plane_<uuid>`, duration 15 s.

After the stop, `renewTime` froze. The new process logged "Attempting to acquire leader lease" at
12:32:17 and "Successfully acquired lease" at 12:32:34: **16.9 s** later (15.5 to 16.0 s in three other runs),
although the old lease had not been renewed since 12:32:00. A candidate does not trust the timestamp written by another machine's
clock; it waits a full lease duration from the moment *it* first saw the current record unchanged. A
freshly started candidate, like this one, therefore waits about a lease duration plus up to one polling
interval after it starts, however long ago the old leader died. A standby that was already running has
been watching the record change with every renewal, so its failover is roughly a lease duration after
the leader's last renewal plus polling lag; the acquire loop retries every retry period with jitter
(factor 1.2), so polls land 2 to 4.4 s apart. The holder became a new identity and `leaseTransitions`
went from 0 to 1.

Leader election makes one copy active; it does not fence the old one. A leader that pauses for longer
than the lease (a long garbage-collection pause, a frozen VM) wakes up still running its controllers,
and keeps writing until its renew loop fails, which can take up to the renew deadline (10 s). A
resourceVersion conflict (409) stops only updates and patches that carry a stale resourceVersion;
creates (a pod with `generateName`), deletes and patches without a resourceVersion go through. A stale
ReplicaSet controller can therefore create extra pods, which the real leader then deletes. Reconciles
must tolerate a concurrent writer: conflicts catch stale updates, and level-triggered reconciling repairs
the rest.

### Owner references and garbage collection

An **owner reference** in a dependent's metadata names its owner by `apiVersion`, `kind`, `name` and
`uid`. At most one owner reference may have `controller: true` (the managing controller);
`blockOwnerDeletion: true` makes foreground deletion of the owner wait for this dependent. A namespaced
owner must be in the dependent's namespace (a cluster-scoped owner works for anything). The collector
looks the owner up in the dependent's own namespace, so an owner reference to another namespace is
treated as **absent and the dependent is deleted**, and it may report an `OwnerRefInvalidNamespace`
warning event. A cluster-scoped dependent that names a namespaced owner is never collected.

The **garbage collector** in the controller manager keeps a graph of owners and dependents from
informers on every resource type that supports list, watch and delete: it reuses the typed shared
informer where the controller manager has one (pods, ReplicaSets and so on) and uses metadata-only
informers for the rest, custom resources included. When an owner goes, it acts on the deletion's
**propagation policy**:

| Policy | What happens | Measured |
|---|---|---|
| `Background` (kubectl's default) | Owner deleted at once; the collector then deletes dependents | 2 s after `kubectl delete deploy slow`: Deployment NotFound, its 2 pods present with a `deletionTimestamp`; gone 9.1 s after the delete (8 s grace) |
| `Foreground` | Owner gets `deletionTimestamp` and the `foregroundDeletion` finalizer; dependents are deleted first; the owner goes last | Deployment visible with `["foregroundDeletion"]` while its 2 pods had a `deletionTimestamp`, gone after 10.5 to 11.2 s (8 s grace) |
| `Orphan` | `orphan` finalizer; the collector removes the owner references from dependents; then the owner goes | the ReplicaSet lost its owner reference; after it was orphaned too, the pods kept running with none |

kubectl always sends a policy (`--cascade`, default `background`). A client that sends none gets the
resource's own default: Background for `apps/v1` workloads, but **Orphan** for `batch/v1` Jobs and
core ReplicationControllers, for backward compatibility. Measured: a Job deleted through the raw API
(`kubectl delete --raw`, no body) was gone at once, its pod kept running with no owner reference, and the
API server returned a warning that "child pods are preserved by default when jobs are deleted".

A dependent whose owner `uid` does not exist is collected too: the lab's ConfigMap pointing at a
Deployment uid that never existed was deleted within seconds. That is why a hand-written owner reference
with a wrong uid makes objects vanish.

**Adoption** is the other direction. A ReplicaSet controller adopts pods that match its selector and have
no controller owner (it sets itself as controller owner), and releases pods that stop matching. In the
lab, after orphaning, creating the same Deployment again produced a ReplicaSet with the same template
hash; its selector (which includes `pod-template-hash`) matched the two orphaned pods, so it adopted them
instead of creating new ones. Adoption is by selector, so it only works when the new owner's selector,
and for a Deployment its template, matches; with a changed template the pods are rolled anyway. The
classic use is recreating a StatefulSet to change a field that cannot be updated (such as its
`volumeClaimTemplates`) without restarting its pods: delete it with `--cascade=orphan` and create the new
one with the same selector.

### Finalizers

A **finalizer** is a string in `metadata.finalizers`. While the list is not empty, a delete request only
sets `deletionTimestamp` (and `deletionGracePeriodSeconds`); the object stays readable and updatable,
and some controller is expected to do its cleanup and remove its finalizer. When the list is empty, the
API server removes the object. Measured:

- `kubectl delete cm held` printed `configmap "held" deleted`, but the object was still there with a
  `deletionTimestamp`: kubectl reports the accepted request, not the removal.
- An update while it was being deleted was allowed.
- Adding a second finalizer was refused: "no new finalizers can be added if the object is being
  deleted".
- Removing the finalizer removed the object at once.

Built-in examples: `kubernetes.io/pvc-protection` and `kubernetes.io/pv-protection` (a volume in use
cannot be deleted from under a pod), `foregroundDeletion` and `orphan` above,
`service.kubernetes.io/load-balancer-cleanup` (the cloud load balancer is removed first) and
`batch.kubernetes.io/job-tracking` on Job pods. Operators add their own to clean up things outside the
cluster.

**How they get stuck.** A finalizer is a promise that some controller will come. If the controller is
gone (uninstalled, crashing or without permissions), the object waits forever. Deleting the CRD does not
help: the CRD first deletes all its custom resources (its own finalizer,
`customresourcecleanup.apiextensions.k8s.io`), so it too hangs in `Terminating` behind them. A
namespace shows it best: the namespace controller deletes everything inside, but cannot finish while an
object with a finalizer remains. In the lab, 8 s after `kubectl delete ns c7-stuck` the namespace was
`Terminating` with the condition `NamespaceFinalizersRemaining: ... handbook.example/hold in 1 resource
instances`, and creating anything in it was forbidden ("unable to create new content in namespace
c7-stuck because it is being terminated"). Removing the finalizer let it finish in about 2 s. The other
common cause is an aggregated API (an APIService such as metrics-server) that is unavailable: the
namespace controller cannot list that API's resources, and the condition is
`NamespaceDeletionDiscoveryFailure`.

The right fix is to bring the controller back so it cleans up. Removing a finalizer by hand skips the
cleanup: a cloud load balancer, a DNS record or a bucket can leak, and a PVC can be deleted while still
used. Never "fix" a namespace by clearing `spec.finalizers` through the `/finalize` subresource without
first finding which objects remain and why.

### A controller of our own

The lab's `c7-mirror.py` (about 150 lines, standard library only) copies ConfigMaps labelled
`mirror=yes` from namespace `c7` to `c7-mirror`. It lists, watches from the list's resourceVersion,
puts names on a de-duplicating queue, and reconciles slowly on purpose (2 s per item). Because owner
references cannot cross namespaces, it puts its own finalizer, `handbook.example/mirror`, on each source
so it can delete the copy before the source goes.

What the lab measured:

- **Create.** Labelling `s1` produced the copy 2.7 to 2.8 s later (one 2 s reconcile included) and put
  `handbook.example/mirror` in the source's finalizers. The finalizer patch came back as a `MODIFIED`
  watch event and caused one more reconcile, which found everything "in sync" and wrote nothing: a
  controller sees its own writes, so it must not write when nothing differs.
- **Twenty updates in 1.6 to 1.7 s.** The watch delivered all 20 events; only 1 reconcile changed the copy
  (then one "in sync"), and the copy ended at the final value, 20. The worker took `s1` off the queue at
  the first event and read the object only after its 2 s delay, when all 20 updates had landed. Events
  arriving meanwhile put `s1` back on the queue once (a key being processed can be queued again), and
  the other 18 found it already waiting and were dropped. That second pass found the copy in sync.
- **Downtime.** With the controller scaled to 0, the lab created `s2`, changed `s1` and deleted `s3`.
  `s3` stayed with a `deletionTimestamp` and the controller's finalizer, its copy still present. On
  start, the controller listed 3 sources and reconciled them from what it saw (`s1` "updated copy",
  `s2` "created copy", `s3` "deleted copy", then the finalizer came off and `s3` disappeared), 7.0 to
  7.6 s after the scale-up including pod start. It received no event at all for the change to `s1`.
- **Drift.** The controller does not watch its copies, so an edit to a copy produces no event for it.
After the lab edited the copy of `s1` by hand, nothing happened until the next resync
  (every 15 s) listed the sources and re-queued `s1`; the reconcile put the data back 6.6 to 6.8 s after
  the edit. That is what a resync is for: state that changed without an event the controller watches.

One run showed a subtlety of work queues. The controller's start-up list put `s1` on the queue, the
worker took it at once, and the second half of the same list (the copies) added `s1` again, because a
key being worked on is no longer "waiting". `s1` was reconciled twice. client-go's queue behaves the
same way on purpose (a key added during processing runs again afterwards); it is harmless only because
reconcile is idempotent.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c7.sh                  # about 5 minutes; a one-node kind cluster
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c7.sh   # keep cluster c7 to explore
```

Commands to know:

```bash
kubectl get rs,pods -o custom-columns='NAME:.metadata.name,OWNER:.metadata.ownerReferences[0].name'
kubectl get deploy NAME -o jsonpath='{.metadata.generation} {.status.observedGeneration}'
kubectl delete deploy NAME --cascade=orphan        # or foreground; background is the default
kubectl get OBJ NAME -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}'
kubectl get ns NAME -o jsonpath='{range .status.conditions[*]}{.type}: {.message}{"\n"}{end}'
kubectl api-resources --verbs=list --namespaced -o name | xargs -n1 kubectl get -n NS --ignore-not-found --show-kind
kubectl -n kube-system get lease
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Run two replicas of the mirror controller (change the strategy to `RollingUpdate` and replicas to
   2). What goes wrong, and how often?
2. Set `WORK_DELAY` to 0. How many reconciles does the burst of 20 updates cause now?
3. Delete the mirror controller's Deployment, then delete a labelled source. What happens, and what are
   the two ways out?
4. Give a pod an owner reference to a ConfigMap with the right name but a made-up uid. Predict.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Object "deleted" but still there | A finalizer remains; delete only set `deletionTimestamp` | `metadata.deletionTimestamp`, `metadata.finalizers` | Find and fix the controller that owns the finalizer |
| Namespace stuck `Terminating` | Content with finalizers, or an unavailable aggregated API | Namespace conditions name the finalizer or the failing API | Restore the controller or APIService; remove finalizers only knowing what leaks |
| Changes ignored, `observedGeneration` behind | Controller down, not leader, crash-looping, or stuck on another key | `generation` vs `observedGeneration`; controller logs; work queue depth | Restore the controller; look for errors on one key blocking others |
| Objects vanish soon after creation | Owner reference to a uid that does not exist, or to an owner in another namespace | The dependent's `ownerReferences`; `OwnerRefInvalidNamespace` events | Use the owner's real uid (set by the API, not by hand); same-namespace or cluster-scoped owners only |
| Pods not deleted with their owner | Deleted with `--cascade=orphan`, or a Job deleted through the API without a policy (Orphan default) | Dependents with no owner reference; the API's warning | Delete them, or re-adopt with a matching owner; send `propagationPolicy: Background` |
| Two controllers fight (values flip) | Two active copies without leader election, or two controllers owning one field | Rapid alternating writes in audit logs, `managedFields` | Leader election; one owner per field (server-side apply) |
| API server load from one operator | Reconcile writes every time (status timestamps), causing events that cause reconciles | Writes per second by user agent in audit logs or `apiserver_request_total` | Write only on difference; compare before update |
| Long failover after a leader dies | Candidates wait a full lease duration after first seeing the record | Lease `renewTime`, "Attempting to acquire" logs | Expected (15.5 to 16.9 s measured); shorten lease only with care |

## Trade-offs and alternatives

- **Level-triggered or edge-triggered.** Level is robust to lost events and restarts, at the cost of
  idempotent reconciles and some wasted work; edge is cheaper per event and wrong after one loss.
  Kubernetes uses events only as hints of where to look.
- **Watch the owned objects or rely on resync.** Watching them (controller-runtime's `Owns()`) repairs
  drift within a second; resync only repairs it at the next interval and costs a full pass each time.
  Long resyncs (or none) are normal when every input is watched.
- **Finalizer or owner reference.** Owner references are free cleanup inside one namespace (or from a
  cluster-scoped owner); finalizers are needed for cleanup across namespaces or outside the cluster, and
  bring the stuck-deletion risk.
- **Framework.** controller-runtime (Kubebuilder, Operator SDK) gives informers, queues, leader
  election and metrics; a hand-written loop like the lab's is only for learning.

## Production concerns

- **Operators and their finalizers**: uninstall order matters. Delete the custom resources first, wait
  for the operator to clean up, then remove the operator and its CRDs. Removing the operator first
  leaves every resource and its namespace stuck.
- **Work queue metrics** (`workqueue_depth`, `workqueue_adds_total`, `workqueue_retries_total`,
  `workqueue_queue_duration_seconds`, `workqueue_work_duration_seconds`,
  `workqueue_unfinished_work_seconds`, `workqueue_longest_running_processor_seconds`, labelled by queue
  `name`) tell you whether a controller keeps up, and `leader_election_master_status` which replica is
  active. Operators built with controller-runtime expose the same names.
- **Hot loops**: a reconcile that updates status on every pass (a timestamp, a counter) triggers its own
  watch event and runs again. Compare before writing; the lab's controller saw its own finalizer patch
  as an event and its next reconcile did nothing.
- **Restart storms**: a controller restart relists everything and reconciles every object; on large
  clusters that is a burst of API load, which APF ([C4](04-api-server.md)) and client-side rate limits
  absorb.
- **Status conditions**: report progress and errors in `status.conditions` with `observedGeneration`, so
  humans and tools can tell "not done yet" from "failed".

## Common misconceptions

- **"Controllers react to events."** They react to state; an event only says where to look.
- **"If the controller manager is down, pods stop."** Running pods are untouched; only changes wait.
- **"`kubectl delete` printed deleted, so it is gone."** It may only have set `deletionTimestamp`.
- **"Removing the finalizer is the fix for a stuck namespace."** It skips the cleanup the finalizer was
  protecting.
- **"Resync re-reads from the API server."** An informer's resync replays its own cache.
- **"Deleting a Job deletes its pods."** Through kubectl, yes; through the API with no policy, they are orphaned.

## Interview section

### Say it out loud (about 60 seconds)

> A controller watches objects through an informer (list, then watch, into a local cache), puts keys on
> a de-duplicating work queue, and reconciles each key by reading the current state and moving it one
> step towards the spec. It is level-triggered: the event says where to look, the state says what to
> do, so a missed event costs time, not correctness. In a lab I stopped the controller manager, scaled a
> Deployment from 3 to 6 to 2 and deleted a pod: nothing happened until it came back, and then it went
> straight from 3 to 2. A Deployment becomes pods through two controllers: the deployment controller
> creates a ReplicaSet, the ReplicaSet controller creates pods, the scheduler binds, the kubelet runs.
> Owner references drive garbage collection; finalizers block deletion until a controller cleans up,
> which is why an uninstalled operator leaves namespaces stuck in Terminating.

### Fundamental

**Q1. Walk me through what happens between `kubectl apply` of a Deployment and running pods.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the controller chain, and that no component calls another.

**Strong answer.** The API server authenticates, admits and stores the Deployment. The deployment
controller, watching Deployments, hashes the pod template and creates a ReplicaSet named after the hash,
owned by the Deployment. The ReplicaSet controller sees a ReplicaSet wanting N pods with none, records
that it expects N creations, and creates pods owned by the ReplicaSet. The scheduler binds each
unassigned pod to a node; the kubelet on that node starts the containers and reports status; the
ReplicaSet and Deployment controllers roll the counts up into their status and the Deployment's
`observedGeneration` catches up with its `generation`. Every step is a watch on objects another
component wrote. In a lab the events showed exactly that: "Scaled up replica set ... from 0 to 3" from
the deployment controller, three "Created pod" from the ReplicaSet controller, "Successfully assigned"
from the scheduler.

**Follow-ups.** *What changes on an image update?* A new template hash, a new ReplicaSet, and the
deployment controller scales the new one up and the old one down within `maxSurge` and `maxUnavailable`
([C10](index.md)). *Why does the ReplicaSet controller need expectations?* Its cache lags its own
creates; without them it would create extra pods.

**Weak answer:** "The API server tells the kubelet to start the pods."

</details>

**Q2. What is a finalizer, and how does one get stuck?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** deletion semantics and a common production problem.

**Strong answer.** A finalizer is a key in `metadata.finalizers`. While any remain, a delete only sets
`deletionTimestamp`; the object stays until the controllers responsible remove their keys after cleaning
up, and no new finalizers can be added once deletion has started. It gets stuck when that controller
never comes: it was uninstalled, crash-loops, lacks permissions, or its API is gone. Namespaces show it:
the namespace stays `Terminating` with a `NamespaceFinalizersRemaining` condition naming the finalizer,
and new objects in it are refused. Fix the controller; remove a finalizer by hand only when you know what
cleanup you are skipping.

**Follow-ups.** *Examples?* PVC protection, foreground deletion, load balancer cleanup. *Why did
kubectl say "deleted"?* It reports the accepted request.

**Weak answer:** "Patch the finalizers to null; that always fixes it."

</details>

### Senior

**Q3. Why are Kubernetes controllers level-triggered? What happens if a controller misses an event?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the central design idea, with evidence.

**Strong answer.** Watches can break, controllers restart and leaders change; any design that depends
on seeing every change will drift. So controllers treat events as hints: the work queue holds keys, not
deltas, and the reconcile reads the current object and everything it owns and computes what to do from
that. A missed event therefore delays the fix until the next look at that object: another event, a
relist when a resumed watch gets 410 Gone, a resync, or a restart that lists everything. In a lab, with
the controller manager stopped, a Deployment scaled 3 → 6 → 2 and a deleted pod were all ignored; on
restart it went straight from 3 to 2, and the 6 never existed. The price is that reconcile must be
idempotent and must not write when nothing differs.

**Follow-ups.** *Is a resync a relist?* No: an informer's resync replays its cache. *Then how is
drift outside the watched objects caught?* Watch those objects too, or check external state on resync.

**Weak answer:** "Events are reliable because etcd stores them."

</details>

**Q4. A namespace has been `Terminating` for two days. How do you debug it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** methodical debugging of deletion, without leaking resources.

**Strong answer.** Read the namespace's `status.conditions`: they name the cause.
`NamespaceDeletionDiscoveryFailure` means an aggregated API is unavailable (check `kubectl get
apiservice` for `False`); fix or remove that APIService. `NamespaceFinalizersRemaining` and
`NamespaceContentRemaining` name the finalizers and resource types left; list them with `kubectl
api-resources --verbs=list --namespaced` and `kubectl get` each. Then find the controller for each
finalizer: usually an operator that was removed before its custom resources. Reinstall or scale it up so
it cleans up. Only if the external resource is known to be gone, remove that object's finalizer. Clearing
the namespace's own `spec.finalizers` through `/finalize` is the last resort and can leave orphaned data
in etcd.

**Follow-ups.** *How do you prevent it?* Delete custom resources before their operator; Helm hooks or
GitOps ordering for uninstalls.

**Weak answer:** "Edit the namespace JSON and remove `kubernetes` from finalizers."

</details>

### Staff

**Q5. You are reviewing a design for a new operator. What must it get right?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning controller mechanics into engineering standards.

**Strong answer.** Level-triggered reconcile from cached state, idempotent, writing only on difference,
returning errors for rate-limited retry rather than looping. Watch everything it owns (owner references
plus `Owns()`), with a resync as a backstop for state outside the cluster. Leader election for more than
one replica, and safety against a stale leader: conflicts catch stale updates, and creates and deletes
must be safe to repeat or undo, because leader election does not fence. Wait for informer sync before
starting workers. Finalizers only for
external cleanup, with a documented uninstall order and behaviour when the external system is down.
`status.conditions` and `observedGeneration` so users can see progress and errors. Bounded concurrency and
client-side rate limits, a sensible APF FlowSchema, and work queue metrics on a dashboard. CRD versioning
and conversion for upgrades. Tests that kill it mid-reconcile and restart it.

**Follow-ups.** *What does it do when the cloud API is down?* Requeue with backoff, report a condition,
do not remove finalizers. *How many replicas?* Two for fast failover, only one active.

**Weak answer:** "Use the operator SDK and it handles everything."

</details>

More entries: [interview bank, Kubernetes internals](../interview-bank/kubernetes-internals.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Loop | list + watch → cache → key on queue (de-duplicated) → reconcile from current state → write only on difference |
| Deployment to pods | deployment controller → ReplicaSet → ReplicaSet controller → pods → scheduler binds → kubelet runs |
| Controller down (measured) | 3 → 6 → 2 and a deleted pod: nothing until restart, then "from 3 to 2"; `generation 3, observedGeneration 1` meanwhile |
| Leader election (measured) | Lease 15 s; new process waited 15.5 to 16.9 s (four runs) from its first attempt; transitions 0 → 1 |
| Deletion policies (measured) | background: owner gone at once; foreground: owner waits with `foregroundDeletion` (10.5 to 11.2 s, 8 s grace; background: pods gone after 9.1 s); orphan: owner links removed |
| Adoption (measured) | re-created Deployment adopted the 2 orphaned pods |
| Work queue (measured) | 20 updates in 1.6 to 1.7 s: 20 events, 1 reconcile that changed the copy, then 1 "in sync" |
| Job default (measured) | deleted through the API with no policy: pod kept, warning "child pods are preserved by default" |
| Finalizer (measured) | delete sets `deletionTimestamp`; updates allowed; new finalizers refused; namespace `Terminating` with `NamespaceFinalizersRemaining` |
| Metrics | `workqueue_depth`, `workqueue_adds_total`, `workqueue_retries_total`, `workqueue_*_duration_seconds`, `leader_election_master_status` (by `name`) |

## Self-check

<details markdown="1"><summary>1. Why did the Deployment never reach 6 replicas, although you scaled it to 6?</summary>

The controller manager was stopped while it was 6, and when it restarted it read the current value, 2.
Nothing replays past states.

</details>

<details markdown="1"><summary>2. Why did the new controller manager wait 16.9 s for a lease last renewed 17 s before it started trying?</summary>

A candidate measures the lease duration from when it first observed the record, by its own clock, not
from the `renewTime` another node wrote.

</details>

<details markdown="1"><summary>3. Why were the orphaned pods not replaced when the Deployment was created again?</summary>

The new ReplicaSet had the same template hash and selector and adopted them.

</details>

<details markdown="1"><summary>4. Why could the lab not add a second finalizer to the ConfigMap?</summary>

Once `deletionTimestamp` is set, the API server only allows finalizers to be removed.

</details>

<details markdown="1"><summary>5. Why did 20 updates cause only one reconcile that changed the copy?</summary>

The worker took the key at the first event and read the object after its 2 s delay, when every update
had landed. Later events queued the key once more (one extra, "in sync" pass); the rest were duplicates.

</details>

<details markdown="1"><summary>6. While the mirror controller was stopped, why did deleting `s3` not delete it?</summary>

Its finalizer stayed until the controller came back, deleted the copy and removed the finalizer.

</details>

## Sources

- Kubernetes documentation: controllers. <https://kubernetes.io/docs/concepts/architecture/controller/>
- Kubernetes documentation: owners and dependents; garbage collection; cascading deletion. <https://kubernetes.io/docs/concepts/overview/working-with-objects/owners-dependents/>, <https://kubernetes.io/docs/concepts/architecture/garbage-collection/>, <https://kubernetes.io/docs/tasks/administer-cluster/use-cascading-deletion/>
- Kubernetes documentation: finalizers. <https://kubernetes.io/docs/concepts/overview/working-with-objects/finalizers/>
- Kubernetes documentation: leases. <https://kubernetes.io/docs/concepts/architecture/leases/>
- kube-controller-manager reference (leader election flags). <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/>
- client-go: informers, work queue and leader election packages; sample-controller and its client-go guide. <https://github.com/kubernetes/client-go>, <https://github.com/kubernetes/sample-controller/blob/master/docs/controller-client-go.md>
- Kubernetes API conventions (spec, status, observedGeneration, conditions). <https://github.com/kubernetes/community/blob/master/contributors/devel/sig-architecture/api-conventions.md>
- controller-runtime. <https://github.com/kubernetes-sigs/controller-runtime>
