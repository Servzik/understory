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
