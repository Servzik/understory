# Kubernetes security

Questions on authentication, RBAC, ServiceAccounts and tokens, workload identity, pod security and
secrets. Each entry has a spoken answer, a follow-up chain and the weak answer to avoid. Entries are
added with each chapter.

---

### KSEC-01 An audit finds that a CI ServiceAccount has `create` on pods in the namespace where your ingress controller runs. Why is that a finding?

`Security, Platform · senior · RBAC escalation`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Seeing permissions as reachable identities, not as verbs.

**Strong spoken answer.** A pod chooses its `serviceAccountName`, so whoever can create pods in a
namespace can run code as any ServiceAccount there, including the ingress controller's, which usually
can read Secrets cluster-wide (TLS certificates). Reading that token needs only some way out: logs, exec,
or a network call from the pod. In a lab, a ServiceAccount with `create pods` started a pod as a stronger
ServiceAccount; once it also had `get pods/log` it read that token from the logs and used it to read a
Secret. By the same reasoning (not tested in the lab), the same goes for Deployments, Jobs and CronJobs. Fixes: keep powerful ServiceAccounts in
namespaces where nobody else can create workloads, give CI only the namespaces it deploys to, and enforce
with admission policy which ServiceAccounts a workload may use.

**Follow-up chain.**

1. *Which other permissions are equivalent?* `create serviceaccounts/token`, `impersonate`, Secrets
   `get`/`list`, `escalate` and `bind`, `nodes/proxy`, CSR approval, wildcards.
2. *Does `automountServiceAccountToken: false` on the ServiceAccount help?* No: the pod spec can mount the
   token again; it is a default, not a control.

**Weak answer and red flags.** "Creating pods is harmless; it cannot read Secrets."

**Chapter:** [C19](../03-kubernetes/19-rbac-identity.md#escalation-what-each-permission-really-grants-measured).

</details>

### KSEC-02 A ServiceAccount token was pasted into a public ticket. What is the impact, and how do you revoke it?

`SRE, Security · senior · tokens`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing what kind of token it is, how long it lives, and what
invalidates it.

**Strong spoken answer.** First decode it (the payload is base64url JSON): issuer, audience, `sub`, `exp`
and whether it is bound. A projected pod token is bound to its pod: deleting the pod invalidates it (in
a lab the API server rejected it with "has been invalidated" 6 to 7 s after the pod object was gone;
recently used tokens are remembered for a few seconds), even though on current versions its `exp` can be
a year away. A TokenRequest token bound to a Secret (`--bound-object-kind Secret`) dies when that Secret
is deleted (11 s in the lab). An unbound TokenRequest token lives until its `exp`; it cannot be revoked
individually, short of deleting the ServiceAccount (tokens name its UID; rejected 10 to 11 s after the
delete in the lab) or rotating the signing key, which invalidates every token. A legacy token from a
`service-account-token` Secret has no expiry and dies when the Secret is deleted (8 to 10 s later if it
had just been used, at once if idle). Then look at what it could do (`can-i --list` for that ServiceAccount, and any cloud role trusting
it) and at audit logs for its `credential-id` (`JTI=...`) to see if it was used.

**Follow-up chain.**

1. *Why does an audience matter?* A token for `sts.amazonaws.com` is rejected by the API server, but it
   is exactly what the cloud accepts: check trust policies too.
2. *How do you shorten exposure next time?* Bound tokens with short durations for external consumers
   (bound to a Secret you can delete), no legacy Secrets, and no tokens in logs.

**Weak answer and red flags.** "Tokens expire after an hour, so do nothing."

**Chapter:** [C19](../03-kubernetes/19-rbac-identity.md#projected-serviceaccount-tokens-measured).

</details>

### KSEC-03 After enabling Pod Security `enforce=restricted` on a namespace, a release "succeeded" but the new version never ran. Explain.

`SRE, Platform · senior · Pod Security Admission`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing that Pod Security checks pods, not workload objects, and what
that does to rollouts.

**Strong spoken answer.** Pod Security Admission evaluates Pods. A Deployment whose template violates the
level is admitted with a warning; its new ReplicaSet then fails every pod creation. In a lab, a plain
busybox Deployment in a restricted namespace was created, had 0 pods, `ReplicaFailure=True/FailedCreate`
and `Available=False`, and the ReplicaSet's event said `violates PodSecurity "restricted:latest":` with the
missing settings (allowPrivilegeEscalation, capabilities, runAsNonRoot, seccompProfile). In a rolling
update of an existing Deployment, the old ReplicaSet's pods would keep serving (reasoning, not tested),
so nothing looks broken until someone checks the rollout; `kubectl rollout status` fails once
`progressDeadlineSeconds` passes. Labelling the namespace did not affect running pods either (it only warned).
Fix the template (`allowPrivilegeEscalation: false`, drop `ALL`, `runAsNonRoot`, seccomp
`RuntimeDefault`), and make pipelines wait for `kubectl rollout status` instead of trusting `apply`.

**Follow-up chain.**

1. *How do you find violators before enforcing?* `kubectl label --overwrite --dry-run=server` (measured:
   it listed the running violators and left the label unchanged), and `warn`/`audit` at restricted for a
   release cycle.
2. *Why pin `enforce-version`?* So that a cluster upgrade with stricter rules does not start rejecting
   pods.

**Weak answer and red flags.** "Pod Security rejected the Deployment."

**Chapter:** [C20](../03-kubernetes/20-pod-security-secrets.md#pod-security-admission-measured).

</details>

### KSEC-04 Teams get the built-in `admin` role in their namespaces, and the platform puts default-deny NetworkPolicies there. Is the isolation safe?

`Security, Platform · senior · multi-tenancy`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you know what `admin` can change inside its own namespace.

**Strong spoken answer.** Not by RBAC alone. The documentation says `admin` cannot write the ResourceQuota or the
namespace itself. In a lab it also could not delete the LimitRange or relabel the namespace's Pod Security level. It
could delete the namespace's NetworkPolicies, and create or delete RoleBindings there. After a tenant deleted its
default-deny policy, a pod in a namespace without policies reached the tenant's pods. Another tenant could not,
because its own egress policy still applied. The fix is to guard platform-owned objects: a ValidatingAdmissionPolicy
refusing UPDATE and DELETE of objects labelled as platform-managed when the user is in a tenant group. In the lab it
refused the tenant and let the platform admin through. A narrower custom Role works too, at the cost of tickets.

**Follow-up chain.**

1. *Why deny egress as well as ingress?* Defence in depth: one tenant removing its rules is not enough to reach
   tenants with egress policies.
2. *Audit?* API audit logs on deletes of platform-labelled objects.
3. *`edit` instead?* No RoleBindings, but it can read Secrets and run pods as any ServiceAccount in the namespace.

**Weak answer and red flags.** "Namespaces isolate tenants." "admin is scoped to the namespace, so it's safe."

**Chapter:** [K1](../11-system-design/01-multi-tenant-kubernetes.md#deep-dive-1-what-the-bundle-stops-and-what-a-tenant-can-still-undo-measured).

</details>

### KSEC-05 Tenants' traffic is isolated by NetworkPolicy. Can one tenant discover another's services?

`Security, Platform · fundamental · multi-tenancy`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** What NetworkPolicy does not cover.

**Strong spoken answer.** Yes, by DNS. Cluster DNS answers for every namespace by default. In a lab, a tenant pod
resolved another tenant's Service to its ClusterIP while connections to it timed out. NetworkPolicy filters
connections, not name lookups. The Kubernetes and EKS multi-tenancy pages point to CoreDNS policy plugins if names
must be hidden. Most internal platforms accept the visibility, but should know it exists.

**Follow-up chain.**

1. *Can tenants list namespaces?* Not with a namespace-scoped role; namespaces are cluster-scoped objects.
2. *What else is shared?* The API server, etcd, cluster-scoped objects, nodes and kubelets.

**Weak answer and red flags.** "Default deny hides everything."

**Chapter:** [K1](../11-system-design/01-multi-tenant-kubernetes.md#deep-dive-1-what-the-bundle-stops-and-what-a-tenant-can-still-undo-measured).

</details>
