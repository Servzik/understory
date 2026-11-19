# C19 RBAC, ServiceAccounts and workload identity

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-19
**Prerequisites:** [C4](04-api-server.md) (authentication, authorization and admission on the request
path), [A13](../01-foundations/13-tls-pki.md) (certificates and signatures).

**Progress**

- [ ] I can evaluate an RBAC question by hand and confirm it with `kubectl auth can-i` and a real request
- [ ] I can name the RBAC permissions that amount to privilege escalation, and why
- [ ] I can say what is in a projected ServiceAccount token, how long it lives and when it stops working
- [ ] I can explain how a pod gets cloud credentials without a stored secret (IRSA, EKS Pod Identity,
      GKE Workload Identity)
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Every request to the API server carries an identity, and every pod has one: its ServiceAccount. RBAC
decides what that identity may do. Most Kubernetes privilege-escalation findings in audits are not
exploits but RBAC: a role that can create pods, read Secrets, mint tokens or bind roles is, in effect,
the role of whoever it can become. And since cloud credentials moved from long-lived keys in Secrets to
short-lived tokens exchanged with the cloud's identity service, the ServiceAccount token is also the
root of a pod's cloud access. Interviewers ask "how does a pod get AWS credentials without a secret?" and
"what in RBAC lets someone escalate?" because the answers show whether you know what a token is and what
a permission really grants.

## Mental model

```text
 request ──▶ authentication: who? (client certificate, bearer token: ServiceAccount JWT, OIDC, webhook)
              user name, groups, extra (for a pod token: pod-name, pod-uid, node-name, node-uid, credential-id)
          ──▶ authorization: may this user do VERB on RESOURCE (group, subresource, name) in NAMESPACE?
              Node authorizer (kubelets), then RBAC: union of all rules from bindings that match the user
              or one of its groups; there are no deny rules; nothing matches → 403
          ──▶ admission ──▶ storage

 RBAC objects:  Role (namespaced rules)        ClusterRole (cluster-wide rules, or a reusable template)
                RoleBinding (grants a Role or ClusterRole within one namespace)
                ClusterRoleBinding (grants a ClusterRole everywhere)

 ServiceAccount token (projected, bound): a JWT signed by the API server's service-account key,
   aud = API server (or a requested audience), sub = system:serviceaccount:NS:NAME,
   bound to a pod and node; valid while the pod exists and until exp.
 Workload identity: an external system (AWS STS, GCP STS, Entra ID) trusts the cluster's issuer,
   verifies the JWT with the public keys at the issuer's JWKS URL, and returns cloud credentials.
```

## How it actually works

### The setup and a new ServiceAccount's permissions (measured)

The lab's kind cluster runs Kubernetes v1.37.0 with `--authorization-mode=Node,RBAC` and
`--service-account-issuer=https://kubernetes.default.svc.cluster.local`. Five seconds after creating
eight ServiceAccounts there were **no token Secrets** (only the lab's own `db-password`) and no
ServiceAccount listed any: token Secrets stopped being created automatically in Kubernetes 1.24. A new
ServiceAccount could not list pods, get Secrets or list namespaces; its
`kubectl auth can-i --list` showed only `create` on `selfsubjectreviews`, `selfsubjectaccessreviews` and
`selfsubjectrulesreviews`, `get list watch` on `clustertrustbundles.certificates.k8s.io`, and `get` on
discovery and health URLs, including `/.well-known/openid-configuration` and `/openid/v1/jwks`. They
come from the default ClusterRoleBindings for broad groups, as the cluster listed them: `system:basic-user`
and `system:discovery` to `system:authenticated`; `system:public-info-viewer` to `system:authenticated`
and `system:unauthenticated`; `system:service-account-issuer-discovery` and
`system:cluster-trust-bundle-discovery` to `system:serviceaccounts`. So by default only ServiceAccounts
(and `system:masters`) can read the issuer discovery endpoints from the API server.

One trap the lab measured: `kubectl --token=...` with the admin kubeconfig, which also holds a client
certificate, authenticated as **`kubernetes-admin`** (the certificate wins). Requests "as" a ServiceAccount
in the lab use an empty kubeconfig, the server address and the token only (with
`--insecure-skip-tls-verify`, acceptable against a throwaway local cluster; pass the CA otherwise). Note
also that members of the group `system:masters` (kind's admin certificate is in `kubeadm:cluster-admins`
instead) bypass RBAC entirely, and a certificate cannot be revoked: never hand them out.

### Evaluating RBAC by hand (measured)

The question is always: does any binding that applies to this user (or one of its groups) reference a
role with a rule that matches this verb, API group, resource (and subresource), resource name and
namespace? RBAC only adds; there is no deny. For ServiceAccount `reader`, bound in `team-a` to a Role
with `get list watch` on `pods`:

| Question | By hand | `can-i` | Real request |
|---|---|---|---|
| list pods in `team-a` | binding in `team-a`, rule matches | yes | allowed |
| list pods in `default` | no binding there | no | (not tried) |
| get secrets in `team-a` | no rule for `secrets` | no | `Forbidden`: `User "system:serviceaccount:team-a:reader" cannot get resource "secrets" in API group "" in the namespace "team-a"` |
| delete pods | rule lacks the verb | no | (not tried) |

The admin's `kubectl auth can-i ... --as=system:serviceaccount:team-a:reader` gave the same answer as the
ServiceAccount's own token. The 403 message is the evaluation in one line: user, verb, resource, group,
namespace. Subresources are separate resources (`pods/log`, `pods/exec`, `pods/attach`,
`pods/portforward`, `serviceaccounts/token`, a CRD's `widgets/status`), and `resourceNames` restricts a
rule to named objects. Per the documentation it cannot restrict plain `create` or `deletecollection`,
because the name is not part of the request URL when it is authorized; `list` and `watch` can be
restricted if the client sends `fieldSelector=metadata.name=NAME`; a subresource of a named object, such
as `create` on `serviceaccounts/token` for `powerful`, can (the lab relies on it).

### Aggregated ClusterRoles (measured)

A ClusterRole with an `aggregationRule` gets its rules filled in by a controller from every ClusterRole
whose labels match the selector. The lab's `c19-agg` had no rules (`null`) until a ClusterRole labelled
`example.com/aggregate-to-c19-agg: "true"` appeared; then its rules were that role's `configmaps get list`.
The built-in `view`, `edit` and `admin` roles aggregate the same way
(`rbac.authorization.k8s.io/aggregate-to-view: "true"` and so on): a ClusterRole for a CRD
(`widgets.example.com`) with that label made `widgets` part of `view`, and a user bound to `view`
could list widgets but still not get Secrets. This is how operators extend the default roles for their
CRDs, and also how a careless label quietly widens every user's `view`.

### Escalation: what each permission really grants (measured)

RBAC itself prevents the obvious escalation. You may create or update a role only if you already hold
every permission in it (at the role's scope), or have the verb `escalate` on that kind of role; you may
create a binding only if you hold every permission of the role it references (at the binding's scope),
or have `bind` on that role. Six paths around that, each refused first and then allowed by one extra
rule:

| Path | Refused | Allowed after | Result |
|---|---|---|---|
| **escalate** | ServiceAccount with `create roles` creating a Role with `get secrets`: "is attempting to grant RBAC permissions not currently held" | verb `escalate` on `roles` | the Role was created |
| **bind** | with `create rolebindings`, binding ClusterRole `admin` to itself: same message | verb `bind` on `clusterroles`, `resourceNames: [admin]`, in a namespaced Role | bound in `team-a` (only RoleBindings there, not a ClusterRoleBinding); it could then get Secrets |
| **create pods** | with `create pods`: created a pod running as ServiceAccount `powerful`; reading its logs was forbidden | `get pods/log` | read `powerful`'s token from the logs and got Secret `db-password` with it |
| **serviceaccounts/token** | `create token powerful`: "cannot create resource "serviceaccounts/token"" | `create` on `serviceaccounts/token`, `resourceNames: [powerful]` | a token for `powerful`, which could get the Secret |
| **impersonate** | `--as=system:serviceaccount:team-a:powerful`: "cannot impersonate-on:serviceaccount:get resource "secrets"" | `impersonate` on `serviceaccounts`, `resourceNames: [powerful]` | got the Secret as `powerful` |
| **wildcard** | (none) | verbs `*` on `roles, rolebindings` | created a Role granting Secrets and bound it to itself (`*` includes `escalate` and `bind` on Roles); binding ClusterRole `admin` was **refused**, because `bind` is checked on the role being bound, and the rule did not cover `clusterroles` |

Measured: the API server had the feature gate `ConstrainedImpersonation` (beta, enabled), its refusal
named the check `impersonate-on:serviceaccount:get`, and the classic `impersonate` verb on
`serviceaccounts` satisfied it. My reading, from the feature's design (KEP-5284), not tested: it lets an
administrator grant impersonation only for particular actions. Classic impersonation (from the
documentation) sends `Impersonate-User`, `Impersonate-Group`, `Impersonate-Uid` and `Impersonate-Extra-*`
headers, each needing `impersonate` on `users`, `groups`, `serviceaccounts`, `uids` or `userextras/KEY`.

The general rule: **a permission to create a workload is a permission to run as any ServiceAccount in
that namespace**, because the pod chooses `serviceAccountName`; reading its token needs only some way out
(logs here; `pods/exec`, a network call). Measured for pods; by the same reasoning, not tested here,
Deployments, Jobs, CronJobs and DaemonSets. From the documentation, also not tested here: `get`, `list`
and `watch` on Secrets all return Secret contents (every legacy token Secret); approving
CertificateSigningRequests (`update` on `certificatesigningrequests/approval` and `approve` on the
signer) can mint client certificates; `get` on `nodes/proxy` reaches the kubelet API, including exec into
the node's pods; and a privileged pod on a node can read every token mounted on that node (the Node
authorizer and NodeRestriction admission limit what a kubelet's own credentials can do, not what a
privileged container can). The built-in **`edit`** role, as the cluster listed it, has
`get list watch` and `create delete deletecollection patch update` on `secrets` and `impersonate` on
`serviceaccounts`: giving a team `edit` gives it every ServiceAccount in the namespace. Audits look for
these verbs, wildcards, and bindings to broad groups.

### Projected ServiceAccount tokens (measured)

The ServiceAccount admission plugin adds a projected volume `kube-api-access-<random>` to every pod's
spec (unless `automountServiceAccountToken: false`), and the kubelet requests the token and writes the
files: a `serviceAccountToken` source with `expirationSeconds: 3607`,
the cluster CA from ConfigMap `kube-root-ca.crt`, and the namespace from the downward API. The token's
payload:

```json
{"aud":["https://kubernetes.default.svc.cluster.local"],"exp":...,"iat":...,
 "iss":"https://kubernetes.default.svc.cluster.local","jti":"...",
 "kubernetes.io":{"namespace":"team-a","node":{"name":"c19-worker","uid":"..."},
   "pod":{"name":"p1","uid":"..."},"serviceaccount":{"name":"app","uid":"..."},"warnafter":...},
 "nbf":...,"sub":"system:serviceaccount:team-a:app"}
```

(values trimmed; the structure is as measured). It is **bound** to the pod and node. Its lifetime was
`exp - iat` = **31,536,000 s (one year)** with `warnafter - iat` = **3,607 s** (measured). From the
documentation: the API server extends tokens requested for exactly 3,607 s to a year when
`--service-account-extend-token-expiration` is on (the default), so that clients that never re-read the
file keep working; using such a token after `warnafter` adds a stale-token audit annotation and metric;
`--service-account-max-token-expiration` caps durations; and the kubelet rewrites the file when the token
is older than 80% of its lifetime or 24 hours. `kubectl auth whoami` with the token showed the binding as
extra fields: `authentication.kubernetes.io/pod-name`, `pod-uid`, `node-name`, `node-uid` and
`credential-id` (`JTI=...`), which also appear in audit logs.

After the pod was deleted (grace period 1 s), its object was gone after 3 to 4 s, and the token was
**rejected** (`Unauthorized`) 6 to 7 s after that, with one new "service account token has been
invalidated" line in the API server log: a bound token dies with its pod, long before `exp`, after a
short delay explained below. Per the documentation, a node-bound token is likewise invalidated if its node
object is deleted. A pod with `automountServiceAccountToken: false` had no
`/var/run/secrets/kubernetes.io/serviceaccount` at all. That setting on a ServiceAccount is a default, not
a control: a pod spec can mount a token anyway.

### TokenRequest, audiences and legacy Secret tokens (measured)

- `kubectl create token app --duration 10m` (the TokenRequest API) returned a token with `exp - iat` =
  600 s, bound to no pod, valid for the ServiceAccount. `--duration 5m` was refused: "may not specify a
  duration less than 10 minutes".
- A token with `--audience sts.amazonaws.com` carried `aud: [sts.amazonaws.com]`, and the API server
  **rejected** it: a token for another audience cannot be replayed against the cluster.
- A Secret of type `kubernetes.io/service-account-token` created by hand, annotated with the
  ServiceAccount's name, was filled in by the token controller with a **legacy** token: issuer
  `kubernetes/serviceaccount`, claims naming the Secret, and **no `exp`**. After it was used, the Secret
  carried the label `kubernetes.io/legacy-token-last-used` with the date. It authenticated as the
  ServiceAccount until the Secret was deleted, and was rejected **8 s** after the delete (10 s in earlier
  runs) when it had been used just before; a second legacy token left **idle for 15 s** before its Secret
  was deleted was rejected **at once** (0 s). So the delay is not the lookup itself but the API server
  remembering recent successful authentications for a few seconds; it applies to every token type.
  From the documentation: the cleaner (LegacyServiceAccountTokenCleanUp) marks auto-generated legacy
  token Secrets unused for a year as invalid (label `kubernetes.io/legacy-token-invalid-since`) and later
  deletes them; it does not touch a Secret created by hand, as here.
- `kubectl create token app --bound-object-kind Secret --bound-object-name anchor` gave a token with a
  `"secret":{"name":"anchor"}` binding; deleting that Secret got it rejected 11 s later (it had been used
  just before): a revocable token for an external consumer.
- A token for ServiceAccount `doomed` was rejected 10 to 11 s after the ServiceAccount was deleted: every
  token names the ServiceAccount's UID.

### What a workload-identity webhook mounts (measured, the local half)

On EKS with IAM Roles for Service Accounts (IRSA), a mutating webhook adds to pods of an annotated
ServiceAccount a second projected token with audience `sts.amazonaws.com` and the environment variable
`AWS_WEB_IDENTITY_TOKEN_FILE` pointing at it. The lab mounted the same thing by hand: the token had
`aud [sts.amazonaws.com]`, the cluster's issuer, `sub system:serviceaccount:team-a:app`, and a lifetime of
86,400 s as requested; its header `kid` was one of the keys in the API server's JWKS, and the discovery
document at `/.well-known/openid-configuration` named the issuer and the `jwks_uri`. The API server itself
rejected the token (wrong audience). What is still missing on kind: a verifier fetches
`{iss}/.well-known/openid-configuration` from the internet, so the issuer must be a public HTTPS URL that
serves the discovery document and keys. Here the issuer is a cluster-internal name, the measured
`jwks_uri` was a private address (`https://172.18.0.x:6443/...`) behind the cluster CA, and only
ServiceAccounts may read those endpoints from the API server. Managed clusters publish them at a public
URL (EKS, GKE, AKS); self-managed clusters set the issuer and `--service-account-jwks-uri` to a public
location and copy the documents there.

### Cloud workload identity (from documentation, not measured)

| | AWS IRSA | EKS Pod Identity | GKE Workload Identity Federation | Azure Workload Identity |
|---|---|---|---|---|
| Trust set up | IAM OIDC identity provider for the cluster's issuer URL; role trust policy conditions `<provider>:sub` and `<provider>:aud`; ServiceAccount annotation `eks.amazonaws.com/role-arn` | an association (namespace + ServiceAccount → IAM role) in the EKS API; role trusts the service principal `pods.eks.amazonaws.com` for `sts:AssumeRole` and `sts:TagSession` | the project's workload identity pool `PROJECT_ID.svc.id.goog`; IAM bindings to `principal://iam.googleapis.com/projects/PROJECT_NUMBER/locations/global/workloadIdentityPools/PROJECT_ID.svc.id.goog/subject/ns/NAMESPACE/sa/KSA`, or to a Google service account the KSA may impersonate (`iam.gke.io/gcp-service-account` annotation) | federated identity credential on an Entra application or managed identity for the issuer and `sub`; `azure.workload.identity/client-id` annotation, `azure.workload.identity/use` pod label |
| What the pod gets | from the EKS pod identity webhook: a projected token (aud `sts.amazonaws.com`, 86,400 s by default) at `/var/run/secrets/eks.amazonaws.com/serviceaccount/token`, and `AWS_ROLE_ARN`, `AWS_WEB_IDENTITY_TOKEN_FILE` | projected token (aud `pods.eks.amazonaws.com`) and `AWS_CONTAINER_CREDENTIALS_FULL_URI`, `AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE`; the node agent serves credentials at `169.254.170.23` (IPv4) | no token file: the GKE metadata server on each node (node pools with the `GKE_METADATA` mode) answers the standard metadata endpoint | projected token (aud `api://AzureADTokenExchange`) and `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_FEDERATED_TOKEN_FILE`, `AZURE_AUTHORITY_HOST` |
| Exchange | SDK calls `sts:AssumeRoleWithWebIdentity` | node agent calls the EKS Auth API | metadata server exchanges the token with Google STS | SDK exchanges the token with Entra ID |
| Strengths and limits | works anywhere the issuer is public; per-cluster OIDC provider and trust policies per role | no OIDC provider per cluster, reusable roles, session tags; EKS only (check node types such as Fargate) | no keys at all; but every cluster in the project shares the pool, so `ns/sa` in any of them is the same principal | similar to IRSA |

The common design: the cluster signs a short-lived token that says which ServiceAccount (and pod) is
asking; the cloud trusts that issuer for specific subjects; nobody stores a cloud key in a Secret. The
residual risks are the same as in the escalation table: whoever can run pods as a ServiceAccount, or
mint its tokens, gets its cloud role too; and a trust policy that matches `sub` with a wildcard trusts
every ServiceAccount in the cluster.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c19.sh                  # about 2 minutes; one two-node kind cluster
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c19.sh   # keep cluster c19 to explore
```

Commands to know:

```bash
kubectl auth can-i VERB RESOURCE -n NS --as=system:serviceaccount:NS:NAME
kubectl auth can-i --list -n NS --as=...           # everything a subject may do in a namespace
kubectl auth whoami                                 # who the API server thinks you are (and extra fields)
kubectl create token SA -n NS --duration 1h --audience AUD
kubectl get rolebindings,clusterrolebindings -A -o wide | grep NAME
kubectl get --raw /.well-known/openid-configuration; kubectl get --raw /openid/v1/jwks
cut -d. -f2 <<<"$TOKEN" | tr '_-' '/+' | base64 -d   # decode a JWT payload (add = padding)
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Give `creator` `create deployments` instead of `create pods`. Can it still obtain `powerful`'s token?
2. Bind ClusterRole `edit` to a ServiceAccount. Can it read Secrets? Can it create a RoleBinding?
3. Create a RoleBinding to ClusterRole `admin` for group `system:serviceaccounts:team-a`. Who gained what?
   (Every ServiceAccount in `team-a`, including ones created later, is now admin of the namespace.)
4. Copy a pod's token to your laptop, wait for the pod to be rescheduled, and use the token again.
5. Label a ClusterRole that grants `get secrets` with `aggregate-to-view: "true"`. What can `view`
   users do now? (With `KEEP_CLUSTER=1` the lab's own `c19-widgets-view` stays aggregated into `view`.)

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| 403 for a workload | No rule for that verb, resource, group or namespace | The 403 message; `can-i --as` | Add the narrowest rule; check subresources (`pods/log`) and API groups |
| Works with `kubectl`, fails in the pod | Different identity: your admin certificate versus the ServiceAccount | `kubectl auth whoami` in each | Bind the ServiceAccount, not yourself |
| 401 with a token that "worked yesterday" | Bound token's pod deleted, token expired, wrong audience, legacy Secret deleted | API server log ("invalidated"), decoded `aud`, `exp` | Re-read the token file; request the right audience |
| Old client fails after about an hour | Token file not re-read, and the one-year extension is off (`--service-account-extend-token-expiration=false`) or the volume asks for a different `expirationSeconds` | Stale-token audit annotations; token `exp` | Upgrade the client library; with defaults you only get warnings |
| Cloud call fails `AccessDenied` / `InvalidIdentityToken` | Trust policy `sub`/`aud` mismatch, issuer not registered, clock skew | Decoded token versus trust policy | Fix the condition or the provider |
| Unexpected access to Secrets | Escalation path (pods, tokens, impersonation, aggregation, wildcard) | `can-i --list`; audit of bindings | Remove the path; split namespaces by trust |

## Trade-offs and alternatives

| Option | Gains | Costs |
|---|---|---|
| Namespaced Roles per team | Least privilege, small blast radius | Many objects; use templates or GitOps |
| ClusterRoles bound with RoleBindings | One definition reused per namespace | A change to the ClusterRole affects every binding |
| Built-in `view`/`edit`/`admin` | Maintained, aggregated for CRDs | Broad; `edit` reads and writes Secrets, impersonates ServiceAccounts and runs pods as any of them (measured rules) |
| Workload identity (IRSA, Pod Identity, GKE, Azure) | No stored cloud keys, short-lived, auditable | Setup per cloud; inherits Kubernetes RBAC weaknesses |
| Static cloud keys in Secrets | Works anywhere | Long-lived, copyable, rotation is manual; avoid |

## Production concerns

- **Least privilege by design**: one ServiceAccount per workload, `automountServiceAccountToken: false`
  where the API is not needed, no use of `default`.
- **Treat workload creation as a privilege** on par with the most powerful ServiceAccount in the
  namespace; keep powerful ServiceAccounts (controllers, CI deployers) in namespaces app teams cannot
  write to.
- **Audit RBAC regularly** for `escalate`, `bind`, `impersonate`, `serviceaccounts/token`, Secrets,
  `nodes/proxy`, CSR approval, wildcards and bindings to broad groups (`system:authenticated`).
- **Prefer bound, short-lived tokens**: no legacy token Secrets; external consumers get their own
  audience and duration through TokenRequest.
- **Workload identity trust policies** match exact `sub` values and `aud`; review them with the RBAC
  audit, because they extend a ServiceAccount's power into the cloud.
- **Audit logs** record user, groups and the pod-binding extra fields, and the authorizer's decision
  and reason as annotations (`authorization.k8s.io/decision`, `authorization.k8s.io/reason`); keep them.
- **Humans and CI** authenticate through an external OIDC provider the API server trusts (the structured
  authentication configuration, `--authentication-config`, can list several issuers); anonymous requests
  should reach only health and discovery endpoints.
- **Admission policy** (C21; ValidatingAdmissionPolicy or Kyverno) can restrict which
  `serviceAccountName` a namespace's workloads may use, which closes the create-pods path.
- **`kubectl auth reconcile`** applies RBAC manifests safely (it adds missing rules and subjects without
  dropping existing ones unless asked).

## Common misconceptions

- **"RBAC can deny."** It only allows; the absence of a rule is the denial.
- **"Only cluster-admin can read Secrets."** Anyone who can create pods as a ServiceAccount that can,
  or mint its tokens, or impersonate it, can too (measured).
- **"ServiceAccount tokens live in Secrets."** Not by default: none were created; pods get projected,
  bound tokens.
- **"The pod's token expires in an hour."** It was issued for a year with a warning at 3,607 s, and it
  was rejected seconds after its pod was deleted.
- **"A token for the cloud also works on the cluster."** The API server rejected the `sts.amazonaws.com`
  audience.
- **"`kubectl --token` tests that token."** Not if your kubeconfig also has a client certificate
  (measured: it authenticated as `kubernetes-admin`).
- **"A deleted token is dead at once."** Recently used tokens stayed valid for up to about 10 s after the
  object they depend on was deleted.

## Interview section

### Say it out loud (about 60 seconds)

> RBAC answers one question per request: does any binding for this user or its groups point to a rule
> matching the verb, group, resource, name and namespace; there is no deny. It blocks the obvious
> escalation, granting what you do not hold, unless you have escalate or bind, but anything that yields
> another identity is escalation: creating pods as a stronger ServiceAccount, minting its token,
> impersonating it, reading Secrets, or wildcards. In a lab, each of those turned a weak ServiceAccount
> into one that could read a Secret. Pods get a projected token bound to the pod and node, audience the API
> server; on 1.37 it was issued for a year with a warning after an hour, and it was rejected seconds after
> the pod was deleted; a token for another audience was rejected too. Workload identity uses the same
> mechanism: a token for the cloud's audience, which the cloud verifies through the cluster's OIDC
> discovery and keys and exchanges for short-lived credentials, so no cloud key sits in a Secret.

### Fundamental

**Q1. How do you find out whether a ServiceAccount can do something, and why it can?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** evaluation, tools and evidence.

**Strong answer.** Ask the API server: `kubectl auth can-i VERB RESOURCE -n NS
--as=system:serviceaccount:NS:NAME`, or `--list` for everything; that runs a SubjectAccessReview with
the real authorizers. To explain *why*, find the bindings whose subjects include the ServiceAccount or
its groups (`system:serviceaccounts`, `system:serviceaccounts:NS`, `system:authenticated`) and read the
roles' rules: verb, API group, resource and subresource, resource names, namespace. In a lab, the hand
evaluation, `can-i` and the real request agreed, and the 403 said exactly what was missing. Test with the
ServiceAccount's own token only: kubectl prefers a client certificate in your kubeconfig, which made a
`--token` test authenticate as admin.

**Follow-ups.** *Is there a deny rule?* No; RBAC is additive. *Other authorizers?* The Node authorizer for
kubelets, webhooks if configured.

**Weak answer:** "Look at the Role."

</details>

**Q2. What is in a pod's ServiceAccount token, and how long is it valid?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** bound tokens and their lifecycle.

**Strong answer.** A JWT signed by the API server: `iss` the cluster's issuer, `aud` the API server (or
the requested audience), `sub` `system:serviceaccount:NS:NAME`, `iat`, `nbf`, `exp`, a `jti`, and a
`kubernetes.io` claim naming the namespace, ServiceAccount, pod and node with their UIDs. The kubelet
requests it through TokenRequest for 3,607 s and refreshes the file; on 1.37 in a lab the API server
issued it for a year (`exp - iat` 31,536,000 s) with `warnafter` at 3,607 s, a compatibility measure for
clients that never re-read the file. It is bound: after the pod was deleted the token was rejected
within seconds ("has been invalidated"; 6 to 7 s after the pod object was gone, because recent successful
authentications are remembered briefly). `kubectl auth whoami` showed the pod and node as extra fields.
The ServiceAccount admission plugin adds the volume; the kubelet requests and refreshes the token.

**Follow-ups.** *And legacy tokens?* Secrets of type `service-account-token`, no expiry, valid until the
Secret is deleted (8 to 10 s after the delete in the lab when it had just been used, at once when idle).

**Weak answer:** "It's a static token in a Secret that never expires."

</details>

### Senior

**Q3. Which RBAC permissions amount to privilege escalation?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** thinking in identities, not verbs.

**Strong answer.** RBAC stops you from granting what you do not hold, so the dangerous permissions are
the exceptions and the ways to become someone else. `escalate` on roles and `bind` on roles let you grant
anything (measured: refused, then allowed by one rule). Creating any workload lets you run as any
ServiceAccount in the namespace and take its token (measured: a pod as `powerful` plus `get pods/log`
read its token, which could get Secrets). `create serviceaccounts/token` mints tokens directly;
`impersonate` acts as the target; `get`/`list` Secrets yields legacy tokens and other credentials;
`nodes/proxy` reaches the kubelet API; approving CSRs can mint client certificates; and wildcards include
all of these (`*` on roles and rolebindings let a ServiceAccount create a Role granting Secrets and bind
it, though not bind ClusterRole `admin`, since `bind` is checked on the role being bound). So: keep powerful
ServiceAccounts out of namespaces where others can create workloads, and audit for these verbs.

**Follow-ups.** *Is `edit` safe to give app teams?* It reads and writes Secrets, impersonates
ServiceAccounts and creates pods (measured in its rules), so it is as strong as any ServiceAccount in
that namespace; it cannot change RBAC.

**Weak answer:** "Only cluster-admin is dangerous."

</details>

**Q4. How does a pod get AWS credentials without a secret? Compare IRSA and EKS Pod Identity.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the token exchange end to end, and the trade-offs.

**Strong answer.** With IRSA, the cluster's ServiceAccount issuer is registered in IAM as an OIDC
identity provider, and an IAM role's trust policy allows `sts:AssumeRoleWithWebIdentity` for that
provider with conditions on `sub` (`system:serviceaccount:NS:NAME`) and `aud` (`sts.amazonaws.com`). A
webhook mounts a projected token with that audience and sets `AWS_ROLE_ARN` and
`AWS_WEB_IDENTITY_TOKEN_FILE`; the SDK sends the token to STS, which verifies it with the keys from the
issuer's JWKS and returns temporary credentials. In a lab I mounted such a token: the right audience,
the cluster issuer, a `kid` present in the API server's JWKS; the API server itself rejected it. EKS Pod
Identity replaces the per-cluster OIDC provider and trust-policy conditions with associations in the EKS
API and a node agent that exchanges the token; roles trust `pods.eks.amazonaws.com` and can be reused
across clusters, with session tags. Either way, whoever can run a pod as that ServiceAccount gets the
role.

**Follow-ups.** *GKE?* Workload Identity Federation: the metadata server on each node exchanges the token
for Google credentials for the principal of that namespace and ServiceAccount.

**Weak answer:** "Store the access key in a Kubernetes Secret, encrypted."

</details>

### Staff

**Q5. Design identity and access for a multi-tenant platform: humans, CI and workloads, on two clouds.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** a coherent model across Kubernetes RBAC and cloud IAM.

**Strong answer.** Humans authenticate through the company identity provider (OIDC or the cloud's
integration), never with shared certificates; groups map to a small set of ClusterRoles bound per
namespace, with break-glass cluster-admin audited and time-limited. CI deploys with its own
ServiceAccount per environment, holding only the verbs it needs in the namespaces it owns, and
authenticates with the CI system's own OIDC tokens (the API server configured to trust that issuer)
instead of stored kubeconfigs. Workloads get one ServiceAccount each,
no token automount unless needed, and cloud access through workload identity with exact `sub` and `aud`
conditions; no cloud keys in Secrets. Tenancy follows namespaces: tenants cannot create workloads where
platform ServiceAccounts live, and admission policy blocks `serviceAccountName` outside the tenant's own
accounts. Continuous checks: an RBAC audit for escalation verbs and wildcards, alerting on new
ClusterRoleBindings and on aggregation labels, and audit-log review using the pod-binding extra fields.
Both clouds follow the same pattern, so the design is portable even though the trust mechanisms differ.

**Follow-ups.** *How do you revoke a leaked pod token?* Delete the pod (bound tokens die with it); rotate
the signing key only for a wider compromise, since that invalidates every token.

**Weak answer:** "Give each team cluster-admin in its own cluster."

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| RBAC evaluation | union of rules from bindings matching user or groups; verb, group, resource/subresource, name, namespace; no deny |
| New ServiceAccount (measured) | no token Secret; only self-reviews, cluster trust bundles, discovery, health, OIDC discovery and JWKS (from bindings to `system:authenticated` and `system:serviceaccounts`) |
| 403 text (measured) | `User "system:serviceaccount:NS:NAME" cannot VERB resource "R" in API group "G" in the namespace "NS"` |
| Escalation (measured) | escalate, bind, create pods (+ a way to read the token), serviceaccounts/token, impersonate, `*` on roles (not bind on ClusterRoles it lacks); `edit` has Secrets and impersonate |
| Projected token (measured) | 3607 s requested; issued for a year, `warnafter` at 3607 s; bound to pod and node; rejected 6 to 7 s after the pod was gone |
| TokenRequest (measured) | minimum 10 minutes; other audience rejected by the API server |
| Legacy token (measured) | Secret type `service-account-token`; no `exp`; `legacy-token-last-used` label; rejected 8 to 10 s after the Secret was deleted if just used, at once if idle |
| Revocation (measured) | delete the pod, the bound Secret (`--bound-object-kind Secret`) or the ServiceAccount; rotate the signing key for everything |
| Workload identity | token with the cloud's audience; cloud verifies via issuer discovery and JWKS; exchanges for short-lived credentials |
| Commands | `auth can-i --as`, `auth can-i --list`, `auth whoami`, `create token --audience --duration` |

## Self-check

<details markdown="1"><summary>1. A ServiceAccount can create pods but not read Secrets. How could it read a Secret anyway?</summary>

Run a pod as a ServiceAccount that can read Secrets and get that pod's token out (logs, exec, network),
as the lab did with `powerful`.

</details>

<details markdown="1"><summary>2. Why was creating a Role with get secrets refused, and what made it succeed?</summary>

RBAC refuses granting permissions the creator does not hold; the verb `escalate` on roles lifts that.

</details>

<details markdown="1"><summary>3. What did deleting the pod do to its token?</summary>

The API server rejected it ("service account token has been invalidated") 6 to 7 s after the pod object
was gone: the token was bound to the pod, and recent authentications are remembered for a few seconds.

</details>

<details markdown="1"><summary>4. Why did a token with audience sts.amazonaws.com fail against the API server?</summary>

The API server accepts only tokens whose `aud` includes its own audience.

</details>

<details markdown="1"><summary>5. What does a cloud need from the cluster to trust its ServiceAccount tokens?</summary>

The issuer URL, its discovery document and JWKS (public keys), and a trust policy naming the allowed
`sub` and `aud`.

</details>

## Sources

- Kubernetes documentation: using RBAC authorization (aggregation, escalation prevention); RBAC good
  practices (privilege-escalation risks). <https://kubernetes.io/docs/reference/access-authn-authz/rbac/>,
  <https://kubernetes.io/docs/concepts/security/rbac-good-practices/>
- Kubernetes documentation: service accounts; managing service accounts (bound tokens, legacy tokens,
  issuer discovery); TokenRequest API; authentication (impersonation). <https://kubernetes.io/docs/concepts/security/service-accounts/>,
  <https://kubernetes.io/docs/reference/access-authn-authz/service-accounts-admin/>,
  <https://kubernetes.io/docs/reference/kubernetes-api/authentication-resources/token-request-v1/>,
  <https://kubernetes.io/docs/reference/access-authn-authz/authentication/>
- AWS documentation: IAM roles for service accounts; EKS Pod Identity. <https://docs.aws.amazon.com/eks/latest/userguide/iam-roles-for-service-accounts.html>,
  <https://docs.aws.amazon.com/eks/latest/userguide/pod-identities.html>
- Google Cloud documentation: Workload Identity Federation for GKE. <https://cloud.google.com/kubernetes-engine/docs/concepts/workload-identity>
- Azure Workload Identity documentation. <https://azure.github.io/azure-workload-identity/docs/>
- OpenID Connect Discovery 1.0; RFC 7519 (JWT). <https://openid.net/specs/openid-connect-discovery-1_0.html>, <https://www.rfc-editor.org/rfc/rfc7519>
