# Kubernetes workloads

Questions on Deployments, StatefulSets, DaemonSets, Jobs, rollouts and disruption budgets. Each entry has
a spoken answer, a follow-up chain and the weak answer to avoid. Entries are added with each chapter.

---

### KW-01 A PodDisruptionBudget is blocking a node upgrade. Explain what it does and how to fix it.

`Platform · senior · PDB, drains`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** What PDBs act on, and budgets that allow progress.

**Strong spoken answer.** A PDB limits voluntary evictions made through the eviction API: `kubectl
drain`, cluster autoscaler scale-down, managed node upgrades, the descheduler. The API server refuses an
eviction with 429 when it would take the selected pods below `minAvailable` or above `maxUnavailable`.
A budget of `minAvailable` equal to the replica count, or `maxUnavailable: 0`, allows zero disruptions,
so a drain cordons the node and then retries every 5 s until its timeout (forever by default): in a lab, `minAvailable: 4` of 4 made the drain
refuse every eviction until its 20 s timeout, and the eviction API answered 429; switching to
`maxUnavailable: 1` let the same drain evict one pod at a time and finish in seconds. Unhealthy pods are
another cause: by default (`unhealthyPodEvictionPolicy: IfHealthyBudget`) running-but-unready pods can be
evicted only while the budget is met, so a crash-looping app with too few healthy replicas blocks drains
unless the policy is `AlwaysAllow`. Fix the budget (or add replicas), not the drain.

**Follow-up chain.**

1. *Does a PDB protect against node failure or rollouts?* No: those do not use the eviction API.
2. *Is it safe to `--disable-eviction`?* It deletes pods directly and bypasses every budget; only in an
   emergency.
3. *What about single-replica services?* A PDB cannot make them highly available; it only decides
   whether maintenance can take them down.

**Weak answer and red flags.** "PDBs guarantee the pods are never down."

**Chapter:** [C10](../03-kubernetes/10-workloads.md#poddisruptionbudgets).

</details>

### KW-02 What does a StatefulSet guarantee, and what does it not?

`SRE · senior · StatefulSet`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Precise guarantees, and the dangerous gaps.

**Strong spoken answer.** It guarantees a stable identity per ordinal: the pod name, a DNS record through
the headless Service (`name-N.service.namespace.svc`), and a PVC from the volume claim template that
follows the pod when it is rescheduled; ordered creation and deletion by default (each pod waits for the
previous one to be Running and Ready); and rolling updates in reverse ordinal order (each predecessor must be Running and available). In a lab the pods
started one after another, a deleted pod came back with the same name and its file still on its volume,
and the DNS name resolved to the pod's IP. It does not guarantee that only one pod per identity runs
during a partition (force-deleting a pod on an unreachable node can create a second copy), it does not
replicate data or fail over (the application or an operator does), it keeps PVCs after scale-down unless
the retention policy says otherwise, and, with `OrderedReady`, it does not recover a pod that
never became Ready on a bad revision after a revert: in the lab that pod had to be deleted by hand.

**Follow-up chain.**

1. *How do you canary a StatefulSet update?* `rollingUpdate.partition`: only ordinals at or above it
   update.
2. *Why did a pod stay Pending after a drain?* Its node-local volume pins it to that node.
3. *When Parallel?* When members can start in any order; the update loop then does not wait on a stuck
   pod either.

**Weak answer and red flags.** "StatefulSets make databases highly available."

**Chapter:** [C10](../03-kubernetes/10-workloads.md#statefulsets).

</details>

### KW-03 How do Jobs retry, and how do you stop a Job wasting time on a bug?

`SRE, Data platform · senior · Jobs`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Job failure handling beyond `backoffLimit`.

**Strong spoken answer.** A failed pod is replaced after an exponential back-off (10 s, then 20 s, and so
on, capped at six minutes) until `backoffLimit` failures, 6 by default, and the Job fails with
`BackoffLimitExceeded`. In a lab, `backoffLimit: 2` produced three pods, started 10 s and 30 s after the
first. Retrying a deterministic bug is waste, so `podFailurePolicy` classifies failures: `FailJob` on an
exit code that means "will never work" ended a Job after one pod with reason `PodFailurePolicy`;
`Ignore` on the `DisruptionTarget` condition stops preemption and drains from consuming the budget;
`Count` counts as usual and unmatched failures are counted; the policy needs `restartPolicy: Never`, and
`FailIndex` fails a single index with `backoffLimitPerIndex`. Add `activeDeadlineSeconds` as a hard stop, `backoffLimitPerIndex` for indexed
Jobs so one bad shard does not fail the rest, and `ttlSecondsAfterFinished` to clean up. Work must be
idempotent, because a pod can run twice.

**Follow-up chain.**

1. *What is an indexed Job for?* Static partitioning: each pod gets `JOB_COMPLETION_INDEX` (0 to
   completions − 1) and a stable hostname.
2. *`restartPolicy: OnFailure` or `Never`?* OnFailure restarts the container in the same pod (failures
   still count); Never creates new pods, which keeps logs of each attempt.

**Weak answer and red flags.** "Set backoffLimit to 100 so it eventually works."

**Chapter:** [C10](../03-kubernetes/10-workloads.md#jobs).

</details>

### KW-04 A rollout has been "in progress" for an hour. What is happening and what do you do?

`SRE · fundamental · Deployments`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** How rollouts stop, and how to read their status.

**Strong spoken answer.** The new ReplicaSet's pods never become available, so the controller will not
remove more old pods than `maxUnavailable` allows and the rollout waits forever. `kubectl rollout status`
and the Deployment's `Progressing` condition tell you: after `progressDeadlineSeconds` (600 s by default)
without progress, counted from the last progress, it becomes `False` with reason
`ProgressDeadlineExceeded` (not while paused). Then look at the new pods: `ImagePullBackOff`
(bad image or registry credentials), readiness never passing, `CrashLoopBackOff`, or Pending for capacity
or quota for the surge pod. In a lab, a bad image tag left one new pod in `ImagePullBackOff` and four old
pods serving with no errors; the deadline fired after 20 s; `kubectl rollout undo` restored the previous
template. Nothing rolls back by itself, so CD must watch the condition.

**Follow-up chain.**

1. *Why were there no errors?* `maxUnavailable: 0` kept full capacity on the old ReplicaSet.
2. *Does a PDB slow rollouts?* No; rollouts delete pods directly.

**Weak answer and red flags.** "Delete the Deployment and apply it again."

**Chapter:** [C10](../03-kubernetes/10-workloads.md#how-rollouts-get-stuck).

</details>
