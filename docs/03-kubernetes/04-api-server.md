# C4 API server: request path, admission, watch

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A13](../01-foundations/13-tls-pki.md) (TLS and client certificates),
[C2](02-runtimes.md) (what the kubelet does with a pod once the API server has stored it).

**Progress**

- [ ] I can follow a request through authentication, flow control, authorisation, admission and storage
- [ ] I can explain resourceVersion, watches, the watch cache and what a 410 means for a client
- [ ] I can explain API Priority and Fairness, a 429, and server-side apply ownership
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Everything in Kubernetes is a client of the API server: kubectl, every controller, the scheduler, each
kubelet. When it is slow or refuses requests, the whole cluster degrades, and many incidents are API
server incidents in disguise: a webhook timing out every deployment, a controller in a relist loop, a
noisy tenant starving the scheduler, an operator fighting kubectl over a field. Interviewers use the
request path to test whether you can reason about the control plane as a system rather than as YAML.

## Mental model

The API server is a REST front end to etcd (behind an aggregation layer that can also proxy to other
API servers) with a pipeline in front of every write:

```text
TLS ─▶ authentication ─▶ (audit, impersonation) ─▶ flow control (APF) ─▶ authorisation
    ─▶ mutating admission ─▶ schema validation ─▶ validating admission ─▶ etcd ─▶ response
                                                                           │
                         watch cache ◀── one watch per resource type ──────┘
                            └─▶ every client watch, served from memory
```

Who are you (401 if no authenticator accepts the credentials), may this request run now (429 if your
priority level is full), may you do this (403), what should the object look like (mutation), is it
valid for its type (422), is it allowed by policy (rejected by a validating step), then storage with a
new **resourceVersion**. A body that cannot even be decoded (a wrong field type, or an unknown field
under `fieldValidation=Strict`) fails earlier, with 400. Reads and watches skip admission and are mostly served from the API server's
in-memory **watch cache**, which is fed by its own watches on etcd.

The lab runs every step on a one-node kind cluster (Kubernetes 1.37.0) with an audit log enabled,
using curl with ServiceAccount tokens and kubectl. All outputs are from the tested run.

## How it actually works

### Authentication and authorisation

Authentication turns a request into a user name and groups. The API server tries each configured
authenticator (client certificates, bearer tokens such as ServiceAccount tokens and OIDC tokens, an
authenticating webhook); if credentials are present but none accepts them, the answer is **401**. A
request with no credentials at all becomes `system:anonymous` when anonymous access is enabled, which
it is by default. Authorisation then asks each configured authoriser (kubeadm clusters use `Node` and
`RBAC`) whether that user may do that verb on that resource; if none allows it, the answer is **403**.

```text
no credentials:        403  configmaps is forbidden: User "system:anonymous" cannot list resource
invalid bearer token:  401
ServiceAccount token:  403  configmaps is forbidden: User "system:serviceaccount:c4:reader" cannot list resource
after a RoleBinding:   200
```

401 means "I don't know who you are"; 403 means "I know, and the answer is no". RBAC has only allow
rules, so a 403 is fixed by a Role or ClusterRole and a binding, never by removing a deny.
`kubectl auth can-i ... --as` asks the same question without making the request.

### Admission: mutate, validate the schema, validate with policy

Only requests that create, update, delete or connect to objects go through admission. It runs in a
fixed order:

1. **Mutating admission**: built-in plugins (for example the ones that set default service accounts
   or tolerations), then mutating admission policies (CEL), then mutating webhooks, called one after
   another. They may change the object; with `reinvocationPolicy: IfNeeded` a webhook runs again if a
   later one changed it.
2. **Object validation** of the result: the type's own rules (names, required fields, allowed values;
   for CRDs the OpenAPI schema and `x-kubernetes-validations`), 422 Invalid.
3. **Validating admission**: built-in plugins, validating admission policies (CEL), then validating
   webhooks, which are called in parallel. They can only accept or reject, and they see the final
   object. ResourceQuota is among the last, so quota is only charged for requests everything else
   accepted.

Mutation comes first so that validation checks what will actually be stored; otherwise a policy could
approve an object a later mutation changes. The lab uses a MutatingAdmissionPolicy that adds
`team=unassigned` when the label is missing, and a ValidatingAdmissionPolicy that requires a `team`
label and refuses a data key called `password` (both `admissionregistration.k8s.io/v1` in 1.37):

```text
dry-run=server, no label given:  labels {"team":"unassigned"}; then get: Error from server (NotFound): configmaps "plain" not found
real create, no label given:     labels {"team":"unassigned"}
create with team=payments:       labels {"team":"payments"}
data key password:               error: ... configmaps "bad" is forbidden: ValidatingAdmissionPolicy 'c4-configmap-rules' with binding 'c4-configmap-rules' denied request: no passwords in ConfigMaps; use a Secret
invalid name and password key:   error: ... ConfigMap "Bad_Name" is invalid: metadata.name: Invalid value: "Bad_Name": ...
```

The unlabelled ConfigMap passed the "needs a team label" rule only because mutation had already added
the label. `--dry-run=server` runs the whole pipeline, admission included, and stores nothing, which
makes it the way to test policies. Webhooks are called on dry runs too: the `v1` API only allows
`sideEffects: None` or `NoneOnDryRun`, a promise that the webhook does nothing outside the request
(or nothing when `dryRun` is set). The ConfigMap with both an invalid name and a `password` key got
the schema error, not the policy error: validation never reached the policy. The audit log shows the
policy's refusal as code 422 with reason `Invalid` (the default reason for a validating policy), even
though the message says "forbidden".

**Webhooks or CEL policies.** Webhooks run arbitrary code in a separate service, so they can call
other systems, but every matching request waits for an HTTP round trip, and a webhook with
`failurePolicy: Fail` that is down blocks those requests (with `Ignore` the policy is skipped,
leaving only a `failed-open` audit annotation as a trace).
CEL policies run inside the API server, with no network hop and no service to keep alive, but can
only express what CEL and the object (plus parameters) allow. Prefer CEL policies where they suffice;
for webhooks, scope `rules` and `namespaceSelector` tightly, set short `timeoutSeconds`, and exclude
`kube-system` so a broken webhook cannot block its own repair.

### resourceVersion, watches and the watch cache

Every stored change gets a new **resourceVersion**, taken from etcd's revision counter. It used to be
documented as opaque; since 1.35 (KEP-5504) the resourceVersions of the core API server's resources are
guaranteed to compare as increasing integers, so clients may order them. Extension API servers may
still use other formats. A **watch** asks for every change after a given
resourceVersion:

```text
list resourceVersion 553; watch from it:
  ADDED w1 resourceVersion 555
  MODIFIED w1 resourceVersion 556
  DELETED w1 resourceVersion 557
```

The API server does not open an etcd watch per client. It keeps one watch on etcd per resource type
and an in-memory **watch cache** of recent events and current objects, and serves all client watches,
and most lists, from it. A list with no resourceVersion asks for a consistent, current read, which
current versions also serve from the cache once it has caught up with etcd; `resourceVersion=0` accepts
any cached state, which can be older than what the client has already seen (worse with several API
servers); `resourceVersionMatch` (`NotOlderThan`, `Exact`) makes the choice explicit. This is what lets thousands of kubelets and controllers watch without
overloading etcd.

The cache only holds a window of history. A watch from a resourceVersion older than the window is
answered with an `ERROR` event carrying code 410 and reason `Expired` (inside an HTTP 200 stream); a
list with an expired `continue` token or an `Exact` version gets a real HTTP 410. The lab restarted the
API server, whose new cache started at the current revision:

```text
kube-apiserver container 0149a75b159ce -> 4cb10ab169008, ready again after about 2 s
watch from 553: {"type":"ERROR","object":{"kind":"Status",...,"message":"too old resource version: 553 (569)","reason":"Expired","code":410}}
```

That is how watches survive disconnects. A client (client-go's **informer**, under every controller)
lists, remembers the list's resourceVersion, watches from it, and on a dropped connection watches again
from the last resourceVersion it saw. Only when that is too old (410) does it list again, which is
expensive for large collections. **Bookmarks** (`allowWatchBookmarks=true`) are events that carry
nothing but a newer resourceVersion, so a quiet watcher can resume from a recent point instead of
falling out of the window; the server sends them when it chooses, and clients must not rely on any
interval. The **streaming list** (`sendInitialEvents=true`, which requires
`resourceVersionMatch=NotOlderThan`) replaces the initial list with watch events and marks the end with
a bookmark, which avoids building a huge list response in memory (beta and on by default):

```text
streaming list (sendInitialEvents=true): 3 ADDED, then: {"type":"BOOKMARK",...,"metadata":{"resourceVersion":"565","annotations":{"k8s.io/initial-events-end":"true"...
```

Other API servers in an HA control plane have their own caches, so a client that moves to another
server mid-watch depends on that server's window too, and etcd compaction (every five minutes by
default, set by the API server's `--etcd-compaction-interval`) bounds what can be read from etcd
itself.

### Optimistic concurrency

Updates carry the resourceVersion the client read. If the object changed since, the write fails with
**409 Conflict** rather than overwriting someone else's change:

```text
created at 577, changed by someone else to 578, then replace with 577: Error from server (Conflict): ... Operation cannot be fulfilled on configmaps "occ": the object has been modified; please apply your changes to the latest version and try again
```

There are no locks: controllers read, modify and write, and on a conflict read again and retry
(client-go's `retry.RetryOnConflict`). A patch that does not include a resourceVersion has no such
precondition and applies to whatever is current.

### Server-side apply: who owns which field

With **server-side apply**, a client sends the fields it wants to manage under a **field manager**
name, and the API server records ownership per field in `metadata.managedFields`. Another manager
setting the same field to a different value is a conflict:

```text
second manager: error: Apply failed with 1 conflict: conflict with "team-a": .data.replicas
with --force-conflicts: configmap/ssa serverside-applied; data.replicas=5
managedFields: autoscaler Apply {"f:data":{"f:replicas":{}}}
managedFields: team-a Apply {"f:metadata":{"f:labels":{"f:team":{}}}}
```

Forcing moved `.data.replicas` to the `autoscaler` manager while `team-a` kept the label. This is the
mechanism behind "GitOps tool and HPA fight over `replicas`": two writers of one field (the HPA writes
through the `scale` subresource, recorded in `managedFields` with `subresource: scale`). The fix is to
leave `replicas` out of the manifest, but carefully: if the manifest is the field's only owner, simply
deleting it from the manifest also deletes it from the object, and the Deployment drops to the default
of 1 replica. Hand the field over first (with client-side apply, `kubectl apply edit-last-applied`; with
server-side apply, have the new owner apply the field before the old one drops it), as the HPA
documentation describes. Client-side `kubectl apply` diffs against the `last-applied-configuration`
annotation, which knows nothing of other writers. Changes made by admission (mutating policies and
webhooks) are not attributed to any manager.

### API Priority and Fairness

The API server has a fixed concurrency budget (by default `--max-requests-inflight` 400 plus
`--max-mutating-requests-inflight` 200). **API Priority and Fairness** (APF) divides it into **priority
levels**, each with a share of seats, and assigns each request to one through the first matching
**FlowSchema** (lowest `matchingPrecedence`). Within a level, requests are split into **flows** (by
user or by namespace) and fairly queued, so one noisy client cannot take a level's seats from the others
in it. When a level's seats and queues are full, requests are rejected with **429** and `Retry-After`.

The lab added a priority level with one nominal share, no borrowing and `Reject` instead of queues,
and a FlowSchema sending everything from one ServiceAccount to it:

```text
apiserver_flowcontrol_nominal_limit_seats{priority_level="c4-tiny"} 3
apiserver_flowcontrol_nominal_limit_seats{priority_level="workload-low"} 244
300 parallel lists as c4:reader (FlowSchema c4-reader -> c4-tiny):  8 200; 292 429;
a 429 response: HTTP/2 429 ;retry-after: 1;x-kubernetes-pf-prioritylevel-uid: f2e9722a-...
300 parallel lists as c4:other (default FlowSchema service-accounts -> workload-low):  300 200;
apiserver_flowcontrol_rejected_requests_total{flow_schema="c4-reader",priority_level="c4-tiny",reason="concurrency-limit"} 292
```

The seats follow from the shares: the levels' shares summed to 246, so 600 × 1 / 246 rounds up to 3
seats and 600 × 100 / 246 to 244. The same burst from another ServiceAccount, landing on the default
`workload-low` level, was not limited at all. The response headers name the FlowSchema and priority
level by UID, which is the first thing to check when a client reports 429s. Lists are charged more
seats than gets, estimated from how many objects they may return (up to a cap); with about 200
ConfigMaps in the namespace each list probably cost all three seats of `c4-tiny`, which is why so few
got through. Writes are charged extra for the watch notifications they cause, and watches count only
while they start. With queues, a request that waits too long is rejected with reason `time-out`. The
limits apply per API server, not per cluster, and because APF runs before authorisation, even requests
that will get 403 use seats. client-go honours `Retry-After` and retries.

### The audit log

The audit policy decides, per request, the level (`None`, `Metadata`, `Request`, `RequestResponse`)
by the first matching rule; events are written at stages `RequestReceived`, `ResponseStarted` (only for
long-running requests such as watches), `ResponseComplete` and `Panic`. The lab logged everything in
namespace `c4` at `RequestResponse` and omitted `RequestReceived`:

```text
events in the audit log (namespace c4 only): 1248
forbidden: {"stage":"ResponseComplete","verb":"list","user":"system:serviceaccount:c4:reader","code":403,"decision":"forbid"}
create plain: {"dryRun":true,"code":201,"sent":null,"stored":{"team":"unassigned"}}
create plain: {"dryRun":false,"code":201,"sent":null,"stored":{"team":"unassigned"}}
create bad: {"code":422,"reason":"Invalid","message":"configmaps \"bad\" is forbidden: ValidatingAdmissionPolicy 'c4"}
stages: 1244 ResponseComplete
stages: 4 ResponseStarted
```

The request body had no labels and the stored object had the mutated one, which is how you prove what
a mutating policy or webhook did (mutating webhooks also leave their patches in audit annotations at
`Request` level and above). The `ResponseStarted` events are long-running requests: the lab's watches,
plus, presumably, the watch `kubectl delete` opens while it waits for the deletion. 1,248 events
for one namespace in a few minutes is why production policies log most things at `Metadata` and
skip noisy read-only traffic, and why the log goes to a file with rotation or to a webhook backend.

### Beyond the core path

- **Aggregation**: the kube-aggregator in front routes each API group either to the built-in server, to
  the CRD server (apiextensions), or to an extension API server registered by an APIService (the
  metrics API is the usual example), which then has its own availability.
- **Timeouts**: ordinary requests time out after `--request-timeout` (1 minute by default); watches
  are long-running and get a randomised timeout above `--min-request-timeout` (1,800 s by default),
  after which clients simply rewatch.
- **Special identities**: the `system:masters` group is allowed before any authoriser is asked, so
  certificates in it cannot be limited by RBAC; kubelets are authorised by the `Node` authoriser and
  restricted by the `NodeRestriction` admission plugin to their own node and its pods; impersonation
  (`--as`) is itself an authorised verb.
- **Slowness from below**: every write and every consistent read depends on etcd, so slow etcd disks or
  a large database show up as API server latency (C5).

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c4.sh                  # about 3 minutes; creates kind cluster c4
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c4.sh   # keep the cluster to explore
```

Commands to know:

```bash
kubectl get pods -v=6                                     # each HTTP request, status and milliseconds
kubectl get --raw '/api/v1/namespaces/NS/configmaps?watch=1&resourceVersion=RV'
kubectl auth can-i VERB RESOURCE --as USER -n NS; kubectl auth whoami
kubectl create ... --dry-run=server -o yaml               # run admission, store nothing
kubectl apply --server-side --field-manager=NAME [--force-conflicts]
kubectl get flowschemas,prioritylevelconfigurations
kubectl get --raw /metrics | grep -E 'apiserver_flowcontrol_(rejected_requests_total|current_inqueue_requests)'
kubectl get --raw '/readyz?verbose'
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Change the `c4-tiny` level to `limitResponse: Queue` with a few queues. Do the 429s disappear, and
   what happens to latency?
2. Swap the order: make the validating policy reject unlabelled ConfigMaps before any mutation could
   run. Can you, and why not?
3. Watch with `allowWatchBookmarks=true` for two minutes on a quiet namespace. What arrives, and why
   must a client not depend on it?
4. Apply the same `replicas` value from a second field manager. Is it a conflict? Who owns the field?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Every deploy fails or hangs for 10 to 30 s | Mutating or validating webhook down or slow, `failurePolicy: Fail` | Error names the webhook; `apiserver_admission_webhook_admission_duration_seconds` | Fix or scale the webhook; narrow its rules; short timeout; exclude `kube-system` |
| Controllers or users get 429 | Their priority level is full | `X-Kubernetes-PF-*` headers; `apiserver_flowcontrol_rejected_requests_total` | Find the noisy flow; give the client its own FlowSchema; fix its request pattern |
| API server memory and CPU spikes after a restart or upgrade | Every informer relisting at once (410s, cold caches) | Many large LIST requests in metrics and audit log | Pagination, streaming lists, staggered rollouts, fewer full relists |
| A field keeps flipping back | Two writers of one field (GitOps vs HPA, operator vs kubectl) | `managedFields`; audit log of the writes | Remove the field from one manifest; one owner |
| `the object has been modified` | Optimistic concurrency conflict | 409 | Retry on conflict; patch instead of replace |
| Webhook outage hidden by `failurePolicy: Ignore` | Policy skipped | `failed-open` audit annotations | Alert on them; Fail for security policy |
| 401 for a ServiceAccount token | Expired or audience-mismatched bound token, deleted ServiceAccount | Audit log; token expiry | Use projected tokens that refresh; check the audience |
| 403 | RBAC lacks a rule | `kubectl auth can-i --as`; audit `authorization.k8s.io/reason` | Add a Role and binding for exactly that verb and resource |
| Slow LISTs, etcd load high | Unpaginated lists of large collections, or lists forcing reads from etcd | `apiserver_request_duration_seconds` by verb and resource; etcd request metrics | Informers instead of polling; `limit` and `continue`; field and label selectors |

## Trade-offs and alternatives

- **Webhook or CEL admission policy.** Webhooks: any logic, external calls, but a network hop and an
  availability dependency. CEL policies: in-process and fast, limited to expressions. Default: CEL
  where it can express the rule, Kyverno or Gatekeeper (webhooks) for richer policy, with tight scopes.
- **`failurePolicy: Fail` or `Ignore`.** Fail is safe for security policy but turns a webhook outage
  into a cluster outage; Ignore keeps the cluster working and skips policy. Default: Fail for security
  controls with an HA webhook and a narrow scope; Ignore for conveniences.
- **Client-side or server-side apply.** Server-side tracks ownership across writers and reports
  conflicts; client-side apply is simpler and still common in old tooling. Default: server-side for
  controllers and GitOps tools.
- **Queue or reject in APF.** Queuing smooths bursts at the cost of latency; rejecting fails fast.
  Default: the built-in configuration, with custom FlowSchemas only for known noisy clients.

## Production concerns

- **HA control plane**: several API servers behind a load balancer, each with its own watch cache;
  `/readyz` for the load balancer, not `/livez`.
- **Webhooks are part of the control plane's availability**: replicas, PodDisruptionBudgets, no
  dependency on the cluster they guard, alerts on admission latency.
- **Client behaviour matters more than server size**: informers instead of polling, pagination,
  exponential backoff; one badly written controller can dominate a cluster's API traffic.
- **APF tuning**: watch `apiserver_flowcontrol_current_inqueue_requests` and rejections by priority
  level; protect the scheduler, controllers and nodes, which the default FlowSchemas already place in
  higher levels.
- **Audit**: a policy that records writes and access to Secrets at the right level, shipped off the
  node; it is the evidence trail for incidents and compliance.

## Common misconceptions

- **"401 and 403 are the same."** 401 is a failed authentication, 403 a refused authorisation.
- **"Validating admission sees what the user sent."** It sees the object after all mutation.
- **"Each watch is an etcd watch."** Client watches are served from the API server's watch cache.
- **"A 410 means data loss."** It means "relist": the client's resourceVersion is older than what the
  server can replay.
- **"429 means the API server is overloaded."** It means one priority level is full; others may be idle.
- **"`kubectl apply` knows about other writers."** Only server-side apply tracks field ownership.

## Interview section

### Say it out loud (about 60 seconds)

> A request is authenticated first, by certificate or token, and a failure there is a 401; no
> credentials at all make you system:anonymous. API Priority and Fairness then puts it in a priority
> level by FlowSchema, and a full level answers 429 with Retry-After. Authorisation, usually RBAC,
> gives the 403. Writes then go through mutating admission, schema validation and validating
> admission, in that order, so policies validate what will really be stored, then to etcd with a new
> resourceVersion. Reads and watches are served from the watch cache. Clients list, then watch from the
> list's resourceVersion and resume from the last one they saw; if it is too old they get 410 and
> relist. Writes use optimistic concurrency, so stale updates get 409, and server-side apply records
> which manager owns each field. In a lab, a mutating policy's label let an object pass a validating
> policy, and a burst from one ServiceAccount got 292 of 300 requests rejected while another identity
> got none.

### Fundamental

**Q1. What is the difference between a 401 and a 403 from the API server?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** authentication versus authorisation.

**Strong answer.** 401 Unauthorized means authentication failed: credentials were presented and no
authenticator accepted them, such as an expired token or a certificate from an unknown CA. 403 Forbidden
means the server knows who you are and the authoriser, usually RBAC, did not allow that verb on that
resource. With no credentials at all, anonymous access (on by default) makes you `system:anonymous`, so
you get a 403, not a 401. In a lab: no token 403 as `system:anonymous`, a garbage token 401, a valid
ServiceAccount token 403 until a RoleBinding was added, then 200. For a 403 I'd use
`kubectl auth can-i --as` and the audit log's authorisation annotations; for a 401 I'd check token
expiry, audience and the issuer.

**Follow-ups.** *Can RBAC deny?* No, it only allows; the result is a deny when nothing allows it.
*Should anonymous access be on?* Structured authentication configuration can restrict it to health
endpoints such as `/livez` and `/readyz`. *Who bypasses RBAC?* The `system:masters` group.

**Weak answer:** "They both mean no permission."

</details>

**Q2. In what order does admission run, and why that order?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the write path.

**Strong answer.** After authentication and authorisation: mutating admission (built-in plugins, then
mutating policies, then mutating webhooks one at a time), then validation of the object for its type,
then validating admission (built-in plugins, validating policies, then validating webhooks in
parallel, with quota last), then storage. Validation must see the final
object, otherwise something approved could be changed afterwards. In a lab, a mutating policy added
`team=unassigned` and a validating policy required a team label: the unlabelled ConfigMap was accepted
only because mutation ran first. An object with an invalid name never reached the validating policy:
schema validation failed it first. `--dry-run=server` runs all of this without storing, which is how
to test policies.

**Follow-ups.** *Can mutating webhooks see each other's changes?* They run in sequence, and with
`reinvocationPolicy: IfNeeded` a webhook is called again if a later one changed the object.
*What does the audit log show?* The request body and the stored object, so you can see the mutation.

**Weak answer:** "Validation then mutation", or "every webhook runs in parallel" (only validating
webhooks do)."

</details>

### Senior

**Q3. How does a controller's watch survive a disconnect, and what does a 410 mean?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** list-watch, resourceVersion and the watch cache.

**Strong answer.** An informer lists the collection, keeps the list's resourceVersion and watches
from it; each event carries a newer resourceVersion, which it records. When the connection drops, it
watches again from the last one. The API server serves watches from its watch cache, which holds a
window of recent history; if the requested resourceVersion is older than the window, it answers 410
Expired and the informer must list again. In a lab, after restarting the API server, a watch from an
earlier resourceVersion got "too old resource version: 553 (569)" because the new cache started at
569. Bookmarks keep a quiet watcher's resourceVersion current so it can resume, and streaming lists
make the relist itself cheaper. Many simultaneous relists after a restart are a classic API server
load spike.

**Follow-ups.** *Why not watch etcd directly?* Thousands of clients would overload etcd; the cache
multiplexes one etcd watch per resource. *What does `resourceVersion=0` on a list mean?* Any cached
version is acceptable, possibly older than what the client has seen; an unset resourceVersion asks for
a consistent read, which current versions also serve from the cache.

**Weak answer:** "The watch reconnects and gets everything again."

</details>

**Q4. An HPA and Argo CD keep changing a Deployment's replicas back and forth. Explain and fix.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** field ownership and server-side apply.

**Strong answer.** Two writers own the same field: the HPA sets `spec.replicas` through the scale
subresource, and the GitOps tool applies a manifest that also sets it, so each sync resets it and the
HPA corrects it again. Server-side apply makes this visible: `managedFields` lists which manager owns
which field, and applying a different value for a field another manager owns is a conflict unless
forced. In a lab, a second manager setting `.data.replicas` got "conflict with team-a", and
`--force-conflicts` moved ownership. The fix is to make the HPA the only owner: stop the tool managing
`replicas` (remove it from the manifest, or configure the tool to ignore the field), handing the field
over first, because a sole owner that drops a field deletes it and the Deployment falls to 1 replica.

**Follow-ups.** *What does `kubectl apply` without `--server-side` do?* It diffs against the
last-applied annotation and silently overwrites. *How should a controller write?* Server-side apply
with its own field manager, owning only the fields it manages.

**Weak answer:** "Turn off auto-sync."

</details>

### Staff

**Q5. The API server is slow and some clients get 429s. How do you investigate and protect the cluster?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** reasoning about the control plane under load.

**Strong answer.** First find where time goes: `apiserver_request_duration_seconds` by verb and
resource, admission webhook latency, etcd request latency, and APF wait times and rejections by priority
level and FlowSchema. A 429 names a full priority level, not an overloaded server; the response headers
say which FlowSchema and level. Common causes: one client listing large collections without pagination
or polling instead of watching, a relist storm after a restart, a slow webhook in every write, or slow
etcd disks. Use the audit log to find the user agent and identity. Mitigate with a dedicated FlowSchema
and small priority level for the noisy client (in a lab, one ServiceAccount got 292 of 300 requests
rejected while another was untouched), fix the client to use informers, pagination and backoff, scope
or remove slow webhooks, and scale API servers or etcd only after that. Make sure the scheduler,
controllers and kubelets stay in protected levels so the cluster keeps converging.

**Follow-ups.** *Why not just raise `--max-requests-inflight`?* More concurrency moves the bottleneck
to etcd or memory. *Which requests are exempt?* By default the `system:masters` group and health
probes.

**Weak answer:** "Add more API server replicas."

</details>

More entries: [interview bank, Kubernetes internals](../interview-bank/kubernetes-internals.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Path | decode (400) → authn (401) → audit, impersonation → APF (429) → authz (403) → mutating → object validation (422) → validating → etcd |
| Measured authn/authz | no token 403 `system:anonymous`; bad token 401; SA 403 until a RoleBinding, then 200 |
| Measured admission | mutation added `team=unassigned` before validation required it; bad name failed schema first; policy refusal 422 Invalid |
| Dry run | `--dry-run=server` runs admission, stores nothing |
| Watch (measured) | ADDED 555, MODIFIED 556, DELETED 557 after list RV 553 |
| 410 (measured) | after an API server restart: watch ERROR event, code 410, reason Expired, `too old resource version: 553 (569)` → relist |
| Streaming list | `sendInitialEvents=true` + `resourceVersionMatch=NotOlderThan`; ends with BOOKMARK `k8s.io/initial-events-end` |
| 409 | stale resourceVersion: "the object has been modified" |
| SSA (measured) | conflict with "team-a": .data.replicas; `--force-conflicts` moves ownership |
| APF (measured) | 600 seats × share / 246 shares: 3 and 244; 292 of 300 rejected, other identity 0; `retry-after: 1` |
| Audit | levels None, Metadata, Request, RequestResponse; stages RequestReceived, ResponseStarted, ResponseComplete, Panic |

## Self-check

<details markdown="1"><summary>1. Why did a request with no token get 403, not 401?</summary>

Anonymous access is on, so it was authenticated as `system:anonymous` and then refused by RBAC.

</details>

<details markdown="1"><summary>2. Why did the unlabelled ConfigMap pass a policy requiring a team label?</summary>

Mutating admission added the label before validating admission ran.

</details>

<details markdown="1"><summary>3. Why did the ConfigMap with a bad name and a password key get the name error?</summary>

Object validation runs before validating admission, so the request failed before the policy saw it.

</details>

<details markdown="1"><summary>4. Why did a watch from resourceVersion 553 fail after the restart?</summary>

The new watch cache only held history from 569; 553 was older than its window, so the server answered
410 and the client must list again.

</details>

<details markdown="1"><summary>5. Why did c4:other get no 429s with the same burst?</summary>

Its requests matched another FlowSchema and priority level (`workload-low`, 244 seats); APF limits per
priority level, not globally.

</details>

<details markdown="1"><summary>6. How did the audit log prove what the mutating policy did?</summary>

At `RequestResponse` level it recorded the request body (no labels) and the stored object (with
`team=unassigned`).

</details>

## Sources

- Kubernetes documentation: controlling access to the API (authentication, authorisation, admission). <https://kubernetes.io/docs/concepts/security/controlling-access/>
- Kubernetes documentation: admission controllers; dynamic admission control; ValidatingAdmissionPolicy; MutatingAdmissionPolicy. <https://kubernetes.io/docs/reference/access-authn-authz/admission-controllers/>, <https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/>, <https://kubernetes.io/docs/reference/access-authn-authz/mutating-admission-policy/>
- Kubernetes API concepts: resourceVersion, watches, bookmarks, streaming lists, 410 Gone. <https://kubernetes.io/docs/reference/using-api/api-concepts/>
- Kubernetes documentation: server-side apply. <https://kubernetes.io/docs/reference/using-api/server-side-apply/>
- Kubernetes documentation: API Priority and Fairness. <https://kubernetes.io/docs/concepts/cluster-administration/flow-control/>
- Kubernetes documentation: auditing. <https://kubernetes.io/docs/tasks/debug/debug-cluster/audit/>
- kube-apiserver command-line reference (`--max-requests-inflight`, `--etcd-compaction-interval`). <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-apiserver/>
