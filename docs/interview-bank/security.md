# Security

Questions on identity, credentials, federation and delegated trust across clouds, CI and platforms. Each entry has a
spoken answer, a follow-up chain and the weak answer to avoid. Cloud behaviour comes from the providers'
documentation; lab figures are from offline plans, models checked against documented outcomes, or local analogues,
and say so. Entries are added with the chapters that feed this bank (D3 first).

---

### SEC-01 How does a CI job get AWS credentials without a stored secret?

`DevOps, Platform, Security · senior · OIDC federation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Workload identity federation end to end, and the trust condition.

**Strong spoken answer.** The CI platform issues each job a signed OIDC ID token (GitHub Actions does when the job has
`id-token: write`). In AWS the issuer is registered as an IAM OIDC identity provider with the audience
`sts.amazonaws.com`, and a role's trust policy allows `sts:AssumeRoleWithWebIdentity` from that provider with
conditions on the token's audience and subject. The job sends the token to STS; STS verifies the signature with the
issuer's published keys and the trust conditions, then returns temporary credentials. No key is stored anywhere. In a
lab with tokens signed locally and checked the same way, an edited subject broke the signature, a wrong audience and
an expired token were refused before any policy ran.

**Follow-up chain.**

1. *What goes in the subject condition?* The exact repository and branch, or the environment the job uses.
2. *How long do the credentials last?* An hour by default, up to the role's maximum; keep it short.
3. *Inside Kubernetes?* Workload identity does the same for pods (C19).

**Weak answer and red flags.** "Store the access key as an encrypted secret." Trusting the audience alone.

**Chapter:** [D3](../04-cloud/03-iam.md#oidc-federation-ci-with-no-stored-secret-documentation-measured-analogue).

</details>

### SEC-02 Our GitHub deploy role trusts `repo:our-org/*`. What is wrong with that?

`DevOps, Security · senior · OIDC trust policies`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** What the subject claim encodes and how wildcards widen trust.

**Strong spoken answer.** The subject says where the job ran: `repo:ORG/REPO:ref:refs/heads/BRANCH`, `...:ref:refs/
tags/TAG`, `...:pull_request`, or `...:environment:NAME` when the job references an environment. `repo:our-org/*`
matches every repository in the organization and every branch, tag, pull request and environment, so anyone who can
push a workflow anywhere in the org can deploy. In a lab with locally signed tokens, that condition admitted a pull
request and another repository; a condition on `repo:org/app:ref:refs/heads/main` admitted only the push to main, and
even refused main's job once it used an environment, because the subject then names the environment. AWS warns that
without a subject condition other organizations' workflows can assume the role, and IAM refuses a missing or
wildcard-only subject at creation; Terraform's plan did not catch either, so I lint trust policies in CI.

**Follow-up chain.**

1. *What do you use instead?* One role per repository and environment, the environment with protection rules.
2. *Pull requests from forks?* Never a deploy role; their subject is `...:pull_request`.

**Weak answer and red flags.** "The audience check is enough." "Wildcards are fine inside our org."

**Chapter:** [D3](../04-cloud/03-iam.md#oidc-federation-ci-with-no-stored-secret-documentation-measured-analogue).

</details>

### SEC-03 What is the confused-deputy problem? Give a cloud example and the fix.

`Security, Cloud · senior · Delegated trust`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Delegated authority and how to bind it to the right party.

**Strong spoken answer.** A program with legitimate authority is tricked into using it for someone who should not have
it. AWS's example: a vendor assumes roles in many customers' accounts; a different customer gives the vendor my role's
ARN, which is not secret, and the vendor reaches my account on their behalf. The fix is an external ID that the vendor
issues uniquely per customer and always sends; my trust policy requires it with `sts:ExternalId`, so the vendor cannot
use my role while serving anyone else. A model of AWS's evaluation logic, run on that trust policy, let the vendor in
with my ID only. For AWS services acting on my resources, resource-policy conditions on `aws:SourceArn` or
`aws:SourceAccount` do the same.

**Follow-up chain.**

1. *Is the external ID a secret?* No, AWS does not treat it as one; it binds the call to one customer.
2. *Outside AWS?* Any service acting for many tenants needs the tenant bound to each request, not just a credential
   (practice).

**Weak answer and red flags.** "Use a strong password." "Keep the role ARN secret."

**Chapter:** [D3](../04-cloud/03-iam.md#the-confused-deputy-and-the-external-id-documentation-computed).

</details>

### SEC-04 How does a pod authenticate to Vault, and what stops another pod from using the same role?

`Security, Platform · senior · Vault auth`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The chain of checks, not "it uses a token".

**Strong spoken answer.** The pod sends a ServiceAccount token to Vault's Kubernetes auth method. Vault
asks the API server's TokenReview who it is, then the role decides: which ServiceAccount names and
namespaces may log in, which audience the token must have, which policies and TTL the Vault token gets.
In a handbook lab, the pod's default token failed on audience, a pod with another ServiceAccount failed
on the role, and the right pod still got permission denied outside its policy path. So: a projected
token for Vault's audience, one role per ServiceAccount, policies by path, short TTLs. Anyone who can
create pods with that ServiceAccount in that namespace can log in, which is why RBAC on pod creation and
ServiceAccount use matters.

**Follow-up chain.**

1. *Why the audience?* So a token issued for the API server or another service cannot be replayed to Vault.

**Weak answer and red flags.** "The pod has the Vault token in a Secret."

**Chapter:** [F9](../06-devsecops-supply-chain/09-secrets-vault-eso-sops.md).

</details>

### SEC-05 Explain dynamic secrets. Why are they better than a password in a Secret?

`Security, DBRE · senior · dynamic secrets`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Leases, revocation and root rotation.

**Strong spoken answer.** Vault holds a privileged database login and creates a separate database user
for each request, with a lease. In a lab with a 45-second lease, Vault dropped the user when the lease
ended, an immediately revoked credential stopped working, and `lease revoke -prefix` dropped every user
the role had issued: one command for incident response. After `rotate-root`, the original admin password
stopped working, so only Vault knows it. A leaked dynamic credential is useful for minutes and is
attributable to one lease; a static password in a Secret is shared, long-lived and copied everywhere.

**Follow-up chain.**

1. *Cost?* Vault is on the critical path for new connections; apps must handle renewal or reconnect.

**Weak answer and red flags.** "Dynamic means it rotates every day."

**Chapter:** [F9](../06-devsecops-supply-chain/09-secrets-vault-eso-sops.md).

</details>

### SEC-06 We rotated a password in Vault. Why is the app still using the old one?

`SRE, Platform · senior · rotation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** How each delivery path picks up a change.

**Strong spoken answer.** It depends on the path. With External Secrets Operator in a lab, the Kubernetes
Secret changed within the 10-second refresh interval, the mounted file in the running pod within about
a minute (kubelet sync), and the environment variable never, because env vars are fixed at container
start. If ESO lost access to Vault, it kept the old value and reported `SecretSyncedError`. So I check the
ExternalSecret status, how the app consumes the value, and either roll the pods (a checksum annotation or a
reloader) or make the app re-read the file, with an overlap window before revoking the old credential.

**Follow-up chain.**

1. *How do you rotate without downtime?* Two valid credentials overlap; move consumers; then revoke.

**Weak answer and red flags.** "Restart Vault."

**Chapter:** [F9](../06-devsecops-supply-chain/09-secrets-vault-eso-sops.md), [C20](../03-kubernetes/20-pod-security-secrets.md).

</details>

### SEC-07 We keep secrets in Git with SOPS. An engineer leaves. What do you do?

`Security, Platform · senior · SOPS`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that encryption in Git does not revoke history.

**Strong spoken answer.** Removing their recipient is not enough. In a lab, after `sops updatekeys`
removed a recipient, that key could no longer decrypt the new file but still decrypted the old version,
as anyone could from Git history, and the value ciphertext was unchanged because `updatekeys` re-wraps the
same data key. So: remove the recipient, `sops rotate` for a new data key, rotate every secret they could
read at its source, and prefer KMS recipients with IAM and audit logs over personal age keys, so access
can be removed centrally.

**Follow-up chain.**

1. *What does SOPS's MAC protect?* The whole file: changing even an unencrypted field failed with `MAC mismatch`.

**Weak answer and red flags.** "Remove their key from .sops.yaml and re-encrypt."

**Chapter:** [F9](../06-devsecops-supply-chain/09-secrets-vault-eso-sops.md).

</details>

### SEC-08 Vault, External Secrets or SOPS: which would you choose for a Kubernetes platform?

`Platform · staff · secrets architecture`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Trade-offs, blast radius and operations.

**Strong spoken answer.** They solve different parts. SOPS keeps secrets reviewable in Git for GitOps, but
a leaked recipient key exposes every historical version, and rotation is manual. ESO keeps apps unchanged
and supports many stores, but copies secrets into etcd and pods, and its identity can read everything it
syncs. Vault at runtime, with dynamic credentials, gives the smallest blast radius and real revocation, at
the cost of Vault being on the critical path. A common design: a secrets store of record (Vault or a cloud
secret manager), ESO scoped per namespace for most apps, dynamic credentials for databases, SOPS only for
bootstrap secrets, etcd encryption at rest everywhere, and alerts on sync errors.

**Follow-up chain.**

1. *What did ESO do when Vault refused it?* Kept the last value and reported an error; that needs monitoring.

**Weak answer and red flags.** One tool for everything with no blast-radius reasoning.

**Chapter:** [F9](../06-devsecops-supply-chain/09-secrets-vault-eso-sops.md).

</details>

### SEC-09 Falco alerted that a container read /etc/shadow. What happened, and what do you do?

`Security, SRE · senior · runtime detection`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that detection is not prevention, and how to respond.

**Strong spoken answer.** The read happened: Falco reports, it does not block. In a lab, every action its
default rules flagged (reading /etc/shadow, running a dropped binary, calling the API server from a pod, a
private-key search, netcat with -e) completed. So I treat it as a possible compromise: check the alert's
pod, image and process tree, correlate with the API server's audit log for exec sessions, then contain the
pod with a quarantine label and a deny-all NetworkPolicy rather than deleting it, preserve evidence,
rotate anything the pod could reach, and redeploy from a known-good image. Then ask why the read was
possible at all: root user, writable filesystem, exec rights.

**Follow-up chain.**

1. *Could it have been blocked?* With in-kernel enforcement such as Tetragon's Sigkill, or by a non-root user.

**Weak answer and red flags.** "Falco would have stopped it."

**Chapter:** [F10](../06-devsecops-supply-chain/10-runtime-security.md).

</details>

### SEC-10 What does runtime security see that admission control cannot?

`Security, Platform · senior · defence in depth`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Layering, with a concrete example.

**Strong spoken answer.** Admission judges the object at create or update: image, securityContext,
volumes. It never sees `kubectl exec`, an exploited process, a downloaded payload or a network
connection. In a lab, Pod Security "restricted" refused a privileged pod but admitted a compliant one
that then ran a binary copied into /tmp; Falco flagged it as executing a binary not part of the base
image. The same pod with `readOnlyRootFilesystem: true` could not even write the binary. So I use three
layers: admission for what may start, securityContext for what a container may do, runtime tools for what
it actually does, and RBAC on `pods/exec`.

**Follow-up chain.**

1. *Which layer is cheapest?* Hardened securityContext: it removes attack classes before anyone has to detect them.

**Weak answer and red flags.** "We have Pod Security, so we're covered."

**Chapter:** [F10](../06-devsecops-supply-chain/10-runtime-security.md), [C20](../03-kubernetes/20-pod-security-secrets.md).

</details>

### SEC-11 Detection or enforcement at runtime: Falco or Tetragon?

`Security, Platform · senior · runtime tools`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Trade-offs, not brand preference.

**Strong spoken answer.** Both use eBPF; the question is whether you can afford to stop things. Falco has a
broad default rule set and only alerts, which is safe to deploy everywhere. Tetragon can act in the kernel:
in a lab, a namespaced policy killed any read of /etc/shadow in one namespace (exit 137) while another
namespace and other files were unaffected, with no race between alert and response. A wrong enforcement
policy kills production, so I run detection broadly, write a few high-confidence enforcement policies,
observe them first with the same selectors, and enforce namespace by namespace.

**Follow-up chain.**

1. *What did Falco see when Tetragon killed the read?* The open, which happened before the read check.

**Weak answer and red flags.** Enforcing broad rules everywhere on day one.

**Chapter:** [F10](../06-devsecops-supply-chain/10-runtime-security.md).

</details>

### SEC-12 How do you respond to a compromised pod without destroying evidence?

`Security, SRE · senior · incident response`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Contain, preserve, investigate, recover, in that order.

**Strong spoken answer.** Contain first: label the pod so a deny-all NetworkPolicy selects it, and take it
out of its Service. In a lab that cut both its peer traffic and its API-server access to timeouts while the
pod kept running and `kubectl exec` still worked, because exec goes through the kubelet. Preserve: runtime
events, logs, the container's filesystem, memory if the runtime supports checkpoints, the API audit log.
Investigate: image, entry point, which credentials the ServiceAccount and mounted secrets exposed; rotate
them. Recover: redeploy from a known-good, verified image and fix the cause. Deleting the pod first destroys
the evidence and lets the controller start an identical replica.

**Follow-up chain.**

1. *What if the attacker had node access?* Then the node is in scope: cordon, drain the rest, and rebuild it.

**Weak answer and red flags.** "Delete the pod and move on."

**Chapter:** [F10](../06-devsecops-supply-chain/10-runtime-security.md), [G4](../07-observability-sre/index.md).

</details>
