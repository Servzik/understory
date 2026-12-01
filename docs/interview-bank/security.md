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
