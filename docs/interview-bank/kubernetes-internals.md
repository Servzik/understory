# Kubernetes internals

Questions on the control plane: the API server's request path, admission, watches and informers, API
Priority and Fairness, etcd, the scheduler, controllers and the kubelet. Each entry has a spoken answer,
a follow-up chain and the weak answer to avoid. Entries are added with each chapter.

---

### KI-01 A deployment hangs for 30 seconds and then fails with a webhook error. What is happening and what do you do?

`SRE, Platform · senior · admission, webhooks`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Admission webhooks as a control-plane dependency.

**Strong spoken answer.** Every matching write waits for the webhook's HTTP response during admission.
If the webhook service is down or slow and its `failurePolicy` is `Fail`, the API server waits up to
`timeoutSeconds` (default 10 s, maximum 30 s) and then rejects the request, so every matching create or
update in the cluster fails. The error names the webhook. Immediately: check the webhook's pods and
endpoints, and if it cannot be fixed fast, narrow or delete the webhook configuration (the policy it
enforces is then off, which is a deliberate decision). Then fix the design: several replicas with a
PodDisruptionBudget, short timeouts, `rules` and `namespaceSelector` scoped to what needs the policy,
`kube-system` and the webhook's own namespace excluded so it cannot block its own recovery, and alerts on
`apiserver_admission_webhook_admission_duration_seconds` and rejection counts. Where a rule can be
written in CEL, a ValidatingAdmissionPolicy has no network hop at all.

**Follow-up chain.**

1. *What does `failurePolicy: Ignore` leave behind when the webhook is down?* A `failed-open` audit
   annotation on each request, which is worth alerting on.
2. *Why exclude the webhook's own namespace?* If its pods need recreating while it is down, their
   creation would also be blocked.
3. *When is `Ignore` right?* For conveniences where skipping the policy is acceptable; never for a
   security control.
4. *How do you test a policy safely?* `--dry-run=server` runs admission without storing.

**Weak answer and red flags.** "Restart the API server."

**Chapter:** [C4](../03-kubernetes/04-api-server.md#admission-mutate-validate-the-schema-validate-with-policy).

</details>

---

### KI-02 What is a resourceVersion, and what are its rules for clients?

`Platform · fundamental · API concepts, watch`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The API's concurrency and change-tracking model.

**Strong spoken answer.** Every object and every list carries a resourceVersion that changes on every
write; it comes from etcd's revision counter. It was long documented as opaque, compared only for
equality; since 1.35 the core API server's resourceVersions are guaranteed to compare as increasing
integers, so clients may order them (extension API servers may not). It does three jobs. On updates it is a precondition: a write carrying an
old resourceVersion fails with 409 Conflict, which is optimistic concurrency; in a lab a replace with a
stale version was refused and the newer value kept. On watches it is the starting point: a watch returns
every change after it; in a lab, list version 553 was followed by ADDED 555, MODIFIED 556 and DELETED 557.
On lists it chooses freshness: unset means a consistent, current read; `0` means any cached version is
fine, even one older than the client has seen; `resourceVersionMatch` makes it explicit. If a watch's
resourceVersion is older than the server can replay, the answer is an ERROR event with code 410 and the
client lists again.

**Follow-up chain.**

1. *Can clients compare resourceVersions numerically?* For built-in resources since 1.35, yes (KEP-5504,
   a conformance requirement); before that, and for extension API servers, only equality was promised.
2. *Does a patch need a resourceVersion?* No; without one it applies to the current object.

**Weak answer and red flags.** "It's the object's version number in the API, like v1."

**Chapter:** [C4](../03-kubernetes/04-api-server.md#resourceversion-watches-and-the-watch-cache).

</details>

---

### KI-03 One team's CI job makes the API server return 429s to that job. Explain what is happening.

`SRE, Platform · senior · API Priority and Fairness`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** How APF isolates clients.

**Strong spoken answer.** The API server's concurrency budget is split into priority levels by API
Priority and Fairness. Each request is classified by the first matching FlowSchema into a level, and
within the level into a flow by user or namespace, with fair queuing between flows. When the level's
seats and queues are full, the request is rejected with 429 and `Retry-After`. The response headers
`X-Kubernetes-PF-FlowSchema-UID` and `X-Kubernetes-PF-PriorityLevel-UID` say which one; the metric
`apiserver_flowcontrol_rejected_requests_total` counts rejections by FlowSchema and level. In a lab, a
level with 3 seats rejected 292 of 300 parallel lists from one ServiceAccount, while the same burst from
another ServiceAccount on the default `workload-low` level (244 seats) got none. So the job is saturating
its own level; the fix is in the job (informers or caching instead of tight loops of lists, pagination,
backoff), or a dedicated FlowSchema to keep it away from others.

**Follow-up chain.**

1. *Does client-go retry 429s?* Yes, honouring `Retry-After`.
2. *Why are lists more expensive than gets?* APF charges seats in proportion to how many objects a list
   may return.

**Weak answer and red flags.** "The API server is out of CPU; scale it."

**Chapter:** [C4](../03-kubernetes/04-api-server.md#api-priority-and-fairness).

</details>

---

### KI-04 How would you prove what a mutating webhook did to an object?

`Platform, Security · senior · admission, audit`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Using dry runs and the audit log as evidence.

**Strong spoken answer.** Two ways. Before the fact, `kubectl create` or `apply` with
`--dry-run=server -o yaml` runs the full admission chain and returns the object as it would be stored,
without storing it; comparing it with the input shows the mutation. After the fact, an audit policy at
`Request` or `RequestResponse` level for that resource records the request body and, at
`RequestResponse`, the response object; in a lab, the audit event for an unlabelled ConfigMap had no
labels in the request and `team=unassigned` in the stored object, for the dry run and for the real
create. Mutating webhooks also record their patches in audit annotations
(`patch.webhook.admission.k8s.io/round_N_index_M`) at `Request` level and above. `managedFields` does
not help here: changes made during admission are not attributed to any field manager.

**Follow-up chain.**

1. *Why not log everything at `RequestResponse`?* Volume: one namespace produced 1,248 events in a few
   minutes of lab traffic, and Secrets' contents would land in the log.
2. *Where should audit logs go?* Off the node, to a log pipeline or the webhook backend.

**Weak answer and red flags.** "Read the webhook's code."

**Chapter:** [C4](../03-kubernetes/04-api-server.md#the-audit-log).

</details>

---

### KI-05 What happens to a Kubernetes cluster when etcd loses quorum?

`SRE, Platform · fundamental · etcd, Raft`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Quorum, and what depends on it.

**Strong spoken answer.** etcd commits a write only when a majority of members has it, so with too
many members down there is no leader and nothing can be committed. Writes time out, and so do
linearizable reads, which the API server uses for consistent reads; in a lab, with two of three
members down, a put and a default read both failed with "context deadline exceeded" after the timeout,
the survivor reported "no leader", and only a serializable read, answered locally and possibly stale,
returned a value. For Kubernetes that means no creates, updates, scheduling or scaling; controllers
and the scheduler stall; running pods keep running because the kubelet and the data plane do not need
etcd to keep existing containers alive, but nothing that needs a write can heal, and the scheduler and
controller manager lose their leader-election Leases because they cannot renew them. Recovery is to bring
members back; if they are gone for good, restore from a snapshot or force a new cluster from the best
surviving member, accepting the loss of recent writes.

**Follow-up chain.**

1. *Can the API server still serve reads?* Only reads that accept cached data (`resourceVersion=0`
   style); consistent reads, even those served from the watch cache, need etcd to confirm its current
   revision through a quorum.
2. *How many members can a five-member cluster lose?* Two.
3. *What does `--force-new-cluster` do?* Starts a member with its data as a new one-member cluster,
   dropping the others from the membership.

**Weak answer and red flags.** "Everything stops, including running pods."

**Chapter:** [C5](../03-kubernetes/05-etcd.md#quorum-loss).

</details>

---

### KI-06 Why does etcd need fast disks, and how would you prove a disk is the problem?

`SRE · senior · etcd, storage, performance`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The write path through the WAL.

**Strong spoken answer.** A write is committed only after the leader and a majority have appended it
to their write-ahead logs and fsynced them, so fsync latency is added to every Kubernetes write, and a
leader whose disk stalls misses heartbeats and loses leadership. The metrics to look at are
`etcd_disk_wal_fsync_duration_seconds` and `etcd_disk_backend_commit_duration_seconds`, with the etcd
guidance of a 99th percentile under 10 ms and 25 ms, plus `etcd_server_leader_changes_seen_total`.
In a lab on a cached virtual disk the WAL fsync mean was 0.66 ms, an optimistic baseline. To prove a
disk problem, correlate fsync p99 with leader changes and API latency, and test the volume with a
fio fsync workload or `etcdctl check perf`. Shared disks, burst-credit cloud volumes and
co-located noisy workloads are the usual causes.

**Follow-up chain.**

1. *Would more members help?* No; more members means more fsyncs per write.
2. *What about raising the election timeout?* Only for slow networks; it hides disk problems and slows
   failover.

**Weak answer and red flags.** "etcd is in memory, disks don't matter."

**Chapter:** [C5](../03-kubernetes/05-etcd.md#disks-why-etcd-needs-fast-fsync).

</details>

---

### KI-07 Someone has read access to an etcd snapshot. What can they do?

`Security · senior · etcd, Secrets`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** That etcd is the cluster's crown jewels.

**Strong spoken answer.** Everything in the cluster's API state is in it: every object, including every
Secret, which Kubernetes only base64-encodes in the API. Without encryption at rest the values are in
plain text in etcd; in a lab, `etcdctl get /registry/secrets/default/db-pass` returned a protobuf value
starting `k8s\0` with the password readable in it. With a snapshot an attacker can restore their own
copy and read it at leisure: cloud credentials, database passwords and TLS keys stored as Secrets, and
also credentials for the cluster itself: long-lived ServiceAccount token Secrets, bootstrap tokens in
`kube-system` that let a machine join as a node, and kubeadm's uploaded control-plane certificates if
they have not expired. The ServiceAccount signing key itself is on the control-plane disks, not in etcd. Protect snapshots like the root of
trust: encrypt them, restrict and audit access, and configure encryption at rest with a KMS provider so
values in etcd and in snapshots are encrypted with a key held outside the cluster.

**Follow-up chain.**

1. *How do you tell whether encryption at rest is on?* Read a Secret's raw value in etcd: encrypted
   values start with `k8s:enc:`.
2. *Does encryption at rest protect against a cluster admin?* No; anyone who can read Secrets through
   the API still can.

**Weak answer and red flags.** "Secrets are encrypted, so nothing."

**Chapter:** [C5](../03-kubernetes/05-etcd.md#what-kubernetes-keeps-in-etcd).

</details>

---

### KI-08 Six replicas with a zone topology spread constraint: two run and four stay Pending, although every node has room. Why?

`Platform, SRE · senior · scheduler, topology spread`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** How skew is computed, and which nodes count.

**Strong spoken answer.** With `whenUnsatisfiable: DoNotSchedule`, a pod may only go where the skew
between the fullest and emptiest domain stays within `maxSkew`. The emptiest domain counts even if no pod
can be placed there: with the default `nodeTaintsPolicy: Ignore`, a zone whose only nodes are tainted is
still a domain with zero pods. So with `maxSkew: 1` and one zone unusable, each of the other zones can
take only one pod, and the rest are Pending with "didn't match pod topology spread constraints". In a
lab with zone-c tainted `NoSchedule`, a strict constraint ran 1/1/0 with four Pending; the same
constraint with `nodeTaintsPolicy: Honor` ran 3/3/0. The same happens with zones that have no capacity,
or with node affinity excluding a zone (`nodeAffinityPolicy` defaults to `Honor`, so that case is
already handled). Fixes: `nodeTaintsPolicy: Honor`, `ScheduleAnyway` where balance is a preference, or
capacity in every zone.

**Follow-up chain.**

1. *When the zone comes back, what happens?* The Pending pods schedule there; running pods do not move.
2. *What is `minDomains` for?* Requiring a minimum number of domains, so pods wait for new zones instead
   of piling into existing ones.

**Weak answer and red flags.** "The scheduler is broken; restart it."

**Chapter:** [C6](../03-kubernetes/06-scheduler.md#topology-spread-constraints).

</details>

---

### KI-09 A node dies. How long until its pods run elsewhere, and what decides that?

`SRE · senior · node lifecycle, taints`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The chain from heartbeat loss to rescheduling.

**Strong spoken answer.** The kubelet stops renewing its node Lease; after the node monitor grace period
(50 s by default) the node lifecycle controller marks the node unknown and adds the
`node.kubernetes.io/unreachable` taint with effect `NoExecute`. Pods are evicted by the taint eviction
controller when their toleration for that taint expires, and the `DefaultTolerationSeconds` admission
plugin gives pods that do not set one a 300-second toleration, so by default pods are deleted about six
minutes after the node stopped. If many nodes in a zone fail together, evictions are rate-limited or
stopped (`--unhealthy-zone-threshold`), so a partition does not empty a zone. Their controllers (Deployments, StatefulSets)
then create replacements, which the scheduler places on healthy nodes. In a lab, a `NoExecute` taint
evicted a pod without a toleration at once and a pod with `tolerationSeconds: 10` after 10 seconds.
StatefulSet pods are a special case: the evicted pod stays Terminating on the unreachable node, and its
replacement is not created until it is really gone, because two pods with the same identity must not
run at once. The ways out are the `node.kubernetes.io/out-of-service` taint (non-graceful node
shutdown), which makes the pods be force-deleted and their volumes detached; deleting the Node object;
or force-deleting the pod once the node is known to be down. ReadWriteOnce volumes can also hold up
replacements until they are detached.

**Follow-up chain.**

1. *How do you make stateless pods move faster?* Shorter `tolerationSeconds` for the unreachable and
   not-ready taints. *And DaemonSet pods?* They tolerate these taints forever.
2. *Why not evict immediately?* Short network blips would cause mass rescheduling.

**Weak answer and red flags.** "The scheduler moves the pods when the node dies."

**Chapter:** [C6](../03-kubernetes/06-scheduler.md#taints-and-tolerations).

</details>

### KI-10 The controller manager was down for ten minutes. What broke, and what happens when it comes back?

`SRE · senior · controllers, leader election`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** That you know what the controller manager does and does not do, and
what level-triggered reconciliation means in practice.

**Strong spoken answer.** Running workloads were unaffected: the kubelets keep pods running, the
scheduler keeps binding, Services keep their endpoints as they were. What stopped is every change
that needs a controller: deleted or failed pods were not replaced, scaling did nothing, rollouts did not
progress, Jobs did not start pods, endpoints were not updated for new or deleted pods, nodes that died
were not marked or evicted, and garbage collection and namespace deletion paused. You see it as
`metadata.generation` ahead of `status.observedGeneration`. When it comes back, the new process waits
for the leader Lease (up to a lease duration, 15 s by default, after it first reads the record), then
lists everything and reconciles from the current state. It does not replay history: in a lab, a
Deployment scaled 3 → 6 → 2 while it was stopped went straight from 3 to 2 on restart, and a pod deleted
meanwhile was simply counted as missing. Expect a burst of API traffic as every informer relists.

**Follow-up chain.**

1. *How would you notice?* `leader_election_master_status`, work queue depth and age, generation versus
   observedGeneration, and the Lease's `renewTime` not moving.
2. *Two control-plane nodes: why did it not fail over instantly?* The standby waits a full lease
   duration from when it first sees the record unchanged; the old leader's renewTime is not trusted
   across clocks.
3. *What if the old leader comes back after a pause?* It keeps running until its renew loop fails
   (up to the renew deadline) and then exits. Leader election does not fence it: resourceVersion
   conflicts stop only stale updates, so creates and deletes in that gap must be repaired by the real
   leader's reconcile.

**Weak answer and red flags.** "The pods all went down" or "it replays the events it missed".

**Chapter:** [C7](../03-kubernetes/07-controllers.md#what-a-stopped-controller-manager-means).

</details>

### KI-11 An operator was uninstalled last week. Now its custom resources and their namespaces will not delete. Explain and fix.

`Platform · senior · finalizers`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Finalizers, and fixing them without leaking what they protect.

**Strong spoken answer.** The operator put finalizers on its custom resources so it could clean up
external things (a database, a cloud load balancer, DNS) before they disappear. Deleting a resource
with a finalizer only sets `deletionTimestamp`; the object waits for the operator to remove its key,
and the operator is gone. The namespace controller deletes everything else in the namespace but cannot
finish, so the namespace sits in `Terminating` with a `NamespaceFinalizersRemaining` condition that
names the finalizer, and no new objects can be created in it. If the CRD was deleted too, it also hangs
in `Terminating`, because it first deletes its custom resources and they are waiting on their
finalizers. The fix in order of preference: reinstall the operator (same version) so it
does the cleanup, then uninstall in the right order; if it cannot run, clean up the external resources
by hand and then remove the finalizers from those objects; only then does the namespace finish. Do not
clear the namespace's own finalizer through `/finalize`, which leaves objects behind in etcd.

**Follow-up chain.**

1. *How do you prevent it?* Delete custom resources first and wait, then the operator, then CRDs; encode
   that order in Helm hooks or GitOps sync waves.
2. *Can you add a finalizer to stop someone deleting something?* Only before deletion starts; the API
   server refuses new finalizers on an object being deleted.
3. *Why does `kubectl delete` say "deleted"?* It reports the accepted request.

**Weak answer and red flags.** "Remove all finalizers with a script", without asking what they guard.

**Chapter:** [C7](../03-kubernetes/07-controllers.md#finalizers).

</details>

### KI-12 Why can adding a liveness probe cause an outage?

`SRE · senior · kubelet, probes`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing what liveness does on failure and how correlated failures
behave.

**Strong spoken answer.** A failing liveness probe restarts the container. The probe fails not only when
the process is stuck but whenever it is slow: a GC pause, CPU throttling, a slow dependency the health
endpoint calls, a burst of load. Those causes hit every replica at once, so liveness restarts all of
them together, the restarted pods lose their warm caches and connections, the remaining load lands on
fewer pods, which become slow and fail their probes too: a restart cascade, with back-off stretching the
outage. In a lab, a liveness probe that took 2 s against a 1 s timeout restarted a healthy container
four times in a minute, and liveness without a startup probe killed a 20 s starter before it ever came
up. Use readiness for "cannot serve right now"; use liveness only for a stuck state a restart fixes,
check only the process, and give it timeouts and thresholds far above normal latency, with a startup
probe for slow starts.

**Follow-up chain.**

1. *Should the health endpoint check the database?* Not for liveness; arguably not even for readiness,
   since every replica would leave the Service at once.
2. *How do you find this in an incident?* `Unhealthy` and `Killing ... failed liveness probe` events on
   many pods at once, restart counts rising together, and exit code 137 (or 143 or 0 when the app handles SIGTERM) with
   no application error before it.

**Weak answer and red flags.** "Liveness probes always improve availability."

**Chapter:** [C8](../03-kubernetes/08-kubelet.md#probes).

</details>

### KI-13 Should you set CPU limits? Argue it with the mechanism.

`SRE, Platform · senior · resources, CFS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you understand CFS bandwidth control well enough to hold a
position, rather than repeating a slogan either way.

**Strong spoken answer.** A CPU request becomes `cpu.weight`: under contention a container gets CPU in
proportion to its request, so its request is protected whether or not it has a limit. A CPU limit
becomes `cpu.max`, a quota per 100 ms period shared by all its threads; when the quota is used up, every
thread waits for the next period, even on an idle node. Bursty or multi-threaded services get throttled
at low averages: in a lab, four-thread bursts of 0.11 s took 0.5 s under a 1-CPU limit, with over a third
of periods throttled at 23% average use. So for latency-sensitive services I set accurate requests and
no CPU limit, or one well above the burst need, and watch the throttled-periods ratio. Limits make sense
for cost isolation in multi-tenant clusters, for batch work where latency does not matter, for
benchmarking, and set equal to requests where a workload needs Guaranteed QoS or exclusive CPUs with the
static CPU manager. Memory is different: always set memory limits, because the alternative is a node OOM
that kills a neighbour.

**Follow-up chain.**

1. *What happens to a pod without a CPU limit when the node is busy?* It gets its weight's share, at
   least its request, and can use idle CPU beyond it.
2. *How do you see throttling?* `nr_throttled` and `throttled_usec` in `cpu.stat`, cAdvisor's
   `container_cpu_cfs_throttled_periods_total`, PSI `cpu.pressure`.
3. *Does the runtime know about the limit?* Check: Go since 1.25 (when `go.mod` says 1.25 or later) sets
   GOMAXPROCS from `cpu.max`, container-aware JVMs size themselves from it; others see all the node's
   CPUs and oversubscribe their quota.

**Weak answer and red flags.** "Never set limits" or "always set limits equal to requests", with no
mechanism.

**Chapter:** [C9](../03-kubernetes/09-resources.md#cpu-throttling-at-a-low-average).

</details>

### KI-14 Our namespace has been Terminating for a day. What do you check?

`SRE, Platform · senior · finalizers`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Finalizers and the namespace controller's dependencies.

**Strong spoken answer.** `kubectl get ns <name> -o yaml` and read `status.conditions`: they name what is left
(`NamespaceContentRemaining`, `NamespaceFinalizersRemaining`) or what failed (`NamespaceDeletionContentFailure`). The
usual causes are custom resources with finalizers whose controller is gone or failing, an aggregated API that is
down so discovery fails, or a conversion webhook that is down so the namespace controller cannot read the objects:
in a handbook lab the condition carried the conversion webhook's connection error. The fix is to bring the
controller or webhook back so cleanup happens; removing finalizers by hand is the last resort, because it skips
whatever cleanup they stood for.

**Follow-up chain.**

1. *How do you prevent it?* Document uninstall order: custom resources first, then the controller, then the CRD.

**Weak answer and red flags.** Starting with "patch the finalizers to empty".

**Chapter:** [C21](../03-kubernetes/21-extensibility.md).

</details>

### KI-15 Why does a controller need observedGeneration?

`Platform · fundamental · status`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** generation versus status.

**Strong spoken answer.** With the status subresource, `metadata.generation` increases only when spec (or other
non-metadata, non-status content) changes; status writes do not touch it. The controller copies the generation it
acted on into `status.observedGeneration` (and into each condition). A reader then knows whether `Ready=True` refers
to the current spec: in the lab, after `replicas` went from 2 to 3, the Website showed generation 2,
observedGeneration 2 and readyReplicas 3 only once the controller had caught up.

**Follow-up chain.**

1. *What does observedGeneration < generation for a long time mean?* The controller is down, not leader, erroring or backlogged.

**Weak answer and red flags.** "Ready is enough."

**Chapter:** [C21](../03-kubernetes/21-extensibility.md).

</details>

### KI-16 A validating webhook is slow, but it is set to Ignore. Is that safe?

`SRE · senior · admission`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Failure policy versus latency.

**Strong spoken answer.** No. Ignore only decides what happens after the call fails; until then every matching
request waits up to `timeoutSeconds` (default 10, maximum 30). In the lab a webhook that slept 5 s with a 2 s
timeout added about 2.2 to 2.5 s to every ConfigMap create, with Ignore as with Fail. I would shorten the timeout,
narrow the scope with `namespaceSelector`, `objectSelector` and `matchConditions`, look at
`apiserver_admission_webhook_admission_duration_seconds`, and move the rule to a ValidatingAdmissionPolicy if CEL
can express it.

**Follow-up chain.**

1. *And if it is down rather than slow?* With Ignore requests pass unchecked; alert on `apiserver_admission_webhook_fail_open_count`.

**Weak answer and red flags.** "Ignore means it can never hurt."

**Chapter:** [C21](../03-kubernetes/21-extensibility.md), [C4](../03-kubernetes/04-api-server.md).

</details>

### KI-17 Leader election: the leader pod died. How long until work resumes, and can you shorten it?

`Platform, SRE · senior · controllers`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Leases and their timing.

**Strong spoken answer.** A standby takes over when the Lease has not been renewed for its duration. In the lab
the deleted leader did not release the Lease, so the standby took over after 16 to 17 s against a 15 s lease
duration. A planned shutdown can be faster with controller-runtime's `LeaderElectionReleaseOnCancel`, whose
documentation says it is only safe if the binary exits immediately when the manager stops. A crash still costs the
lease duration; shortening it trades faster failover for more API traffic and a higher risk of two leaders after a
pause, which is why reconciles must be idempotent anyway.

**Follow-up chain.**

1. *What does the standby do meanwhile?* It runs no reconciles until it wins the Lease: its log had zero in the lab.

**Weak answer and red flags.** "Kubernetes load-balances the controller across replicas."

**Chapter:** [C21](../03-kubernetes/21-extensibility.md), [C7](../03-kubernetes/07-controllers.md).

</details>
