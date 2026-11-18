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
