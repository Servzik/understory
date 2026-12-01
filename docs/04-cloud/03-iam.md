# D3 IAM: policy evaluation, roles, STS, federation

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-12-01
**Prerequisites:** [D1](01-vpc-design.md) and [D2](02-connectivity.md) (how this Part's labs work without an account);
[A13](../01-foundations/13-tls-pki.md) (signatures and certificates). Kubernetes workload identity is
[C19](../03-kubernetes/19-rbac-identity.md); secrets and OIDC in CI are [E6](../05-iac-cicd-gitops/06-cicd-architecture.md);
multi-account structure is D4.

**Progress**

- [ ] I can walk a request through AWS's evaluation: explicit deny, SCPs and RCPs, resource policies, identity
      policies, permissions boundaries, session policies
- [ ] I can explain explicit against implicit deny, and why an administrator can still get AccessDenied
- [ ] I can explain cross-account access as two evaluations, and AssumeRole with a trust policy
- [ ] I can explain the confused-deputy problem and the external ID
- [ ] I can set up a CI job's AWS access through OIDC with no stored secret, and write a trust condition that is
      not too broad
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Most AWS security incidents and most "AccessDenied, but I'm an admin" tickets come down to how policies combine
(practice). Interviewers ask "explicit deny or implicit deny?", "how does cross-account access work?", "what is the
confused-deputy problem?" and "how does a CI job get AWS credentials without a secret?". The lab has no AWS account
(`DECISIONS.md` D-016), so it does what is honest without one: it plans IAM roles, a permissions boundary, a
third-party trust policy, a GitHub OIDC trust policy and an SCP with the real AWS provider (the policy JSON is
rendered offline); it runs a small model of AWS's documented evaluation logic against the outcomes AWS's documentation
states; and it signs and verifies GitHub-style OIDC tokens locally to show what a trust condition accepts. The model
is not AWS's code, and the chapter says which statements come from AWS's documentation.

## Mental model

```text
 request = principal + action + resource + context (keys such as aws:PrincipalOrgID, sts:ExternalId, token claims)

 1. any explicit Deny in any policy that applies (SCP, RCP, resource, identity, boundary, session)  -> DENY
 2. SCPs: an Allow needed at every level root -> OU -> account (they never grant)                  -> else DENY
    RCPs: only their Denies matter (RCPFullAWSAccess is always attached)
 3. same account: a resource-based policy naming the user or the session                        -> ALLOW
 4. identity-based policy allows (or a same-account resource policy naming the role)             -> else DENY
 5. permissions boundary allows (it caps, never grants)                                           -> else DENY
 6. session policy (if one was passed) allows                                                     -> else DENY
                                                                                                  -> ALLOW
 cross-account: the principal's account AND the resource's account must each say Allow
 roles: trust policy (who may assume) + permissions policy (what the session may do); STS returns
        temporary credentials: AssumeRole, AssumeRoleWithWebIdentity (OIDC), AssumeRoleWithSAML
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d3.sh` in `labs/20-cloud`) plans `tf/iam` with Terraform 1.17.1 and
the AWS provider 6.74.0 and reads the policies from the plan JSON with `d3.py`, which also holds the evaluation model
and the OIDC analogue (Python standard library only; the RSA signatures are checked again with OpenSSL 3.0.8 in the
`nicolaka/netshoot` image). Figures are from runs 5 and 6 (6 checks, all passed in each); the lab page lists what the
earlier runs taught.

### How AWS evaluates a request (documentation, computed)

AWS's documentation describes the order its enforcement code follows:

- **Default deny.** Every request is implicitly denied unless something allows it (the account's root user
  excepted).
- **Explicit deny first.** The code looks for a `Deny` that applies in every policy type: SCPs and RCPs, resource-based
  policies, identity-based policies, permissions boundaries and session policies. One is enough to end in Deny.
- **RCPs and SCPs.** Without an applicable `Allow` in the SCPs, the request is denied; for SCPs an Allow must exist at
  every level from the organization root through each OU to the account (which is why AWS attaches `FullAWSAccess`
  by default), and a Deny at any level denies. RCPs work the same way, but `RCPFullAWSAccess` is always attached and
  cannot be detached, so in practice RCPs restrict through Deny statements.
- **Resource-based policies.** In the same account, an Allow in either the identity-based policy or the resource-based
  policy is enough, except for role trust policies and KMS key policies, which must allow the principal explicitly.
  Who the resource policy names matters: naming the IAM user or the role *session* grants directly, past implicit
  denies in identity policies, boundaries and session policies; naming the *role* ARN is still limited by the
  boundary and any session policy.
- **Identity-based policies, then boundaries, then session policies**, each of which must allow, or the request is
  implicitly denied.

Cross-account requests are evaluated twice: in the principal's (trusted) account, where its identity policy and
anything limiting it must allow, and in the resource's (trusting) account, where the resource-based policy must allow
that principal. Both must say Allow.

The lab encodes that order in `d3.py` and runs it on 27 cases whose outcomes AWS's documentation states or directly
implies, with the lab's own names on the shapes of AWS's examples. All 27 matched, including:

```text
cross-delete         expected Deny  got Deny  (principal's account: allowed; resource's account: resource policy
                                               does not allow (implicit))
scp-missing-at-ou    expected Deny  got Deny  (no SCP allow at level 1)
boundary-caps        expected Deny  got Deny  (boundary does not allow (implicit))
rbp-role-arn         expected Deny  got Deny  (boundary does not allow (implicit))
rbp-session-arn      expected Allow got Allow (resource policy grants the session directly)
negated-missing-key  expected Deny  got Deny  (explicit deny)
```

Agreement only shows the model is faithful on those cases, so the lab also runs seven deliberately wrong variants of
it (an allow that overrides a deny, an SCP Allow at any level instead of every level, SCPs that grant, a boundary
ignored, a session policy ignored, a negated condition false when its key is missing, a cross-account check of one
side only); each disagreed with at least one documented outcome, so the cases can tell those mistakes apart. The model
leaves out `NotPrincipal`, policy variables, set operators, numeric, date and IP operators, and service-specific
rules: it is a study aid, not a replacement for the IAM policy simulator or IAM Access Analyzer.

### Explicit and implicit deny, and conditions (documentation, computed)

An **implicit deny** is the absence of an Allow: nothing granted it, or a boundary, SCP or session policy left it
out. An **explicit deny** is a `Deny` statement that matches, and nothing overrides it. This is why "I'm an
administrator" proves nothing: `AdministratorAccess` is an identity-based Allow, and an SCP without that action, a
boundary, a session policy or a Deny anywhere still ends in AccessDenied.

Conditions follow documented rules that are easy to get backwards:

- Several operators in a condition, and several keys under one operator, are ANDed; several values for one key are
  ORed (and NORed for a negated operator).
- If the key is **missing** from the request, the condition is false, except for negated operators such as
  `StringNotEquals` or `StringNotLike`, where it is **true**, and for `...IfExists` and `Null`.

The second rule is the one that bites: a `Deny` with `StringNotEquals aws:PrincipalOrgID` denied a request that had no
such key at all (case `negated-missing-key`), which is what a data perimeter wants and what a careless allow-list does
not expect.

### Roles, trust policies and STS (documentation)

A role has two policies: its **trust policy**, a resource-based policy saying who may assume it, and its
**permissions** policies, saying what a session may do. Assuming it through STS returns temporary credentials (an
access key ID, a secret access key and a session token). The calls: `AssumeRole` (an AWS principal, often
cross-account), `AssumeRoleWithWebIdentity` (an OIDC token, unsigned request, no AWS credentials needed),
`AssumeRoleWithSAML`, plus `GetFederationToken` and `GetSessionToken` for IAM users. Durations from AWS's
documentation: a role session lasts one hour by default, from 15 minutes up to the role's maximum session duration
(1 to 12 hours); **role chaining** (a role assuming another) caps the session at one hour; `GetFederationToken` and
`GetSessionToken` default to 12 hours and range from 15 minutes to 36 hours. A **session policy** passed to the
assume call (one inline document, up to 10 managed policy ARNs) narrows the session to the intersection.

**Permissions boundaries** are managed policies set on a user or role that cap what its identity policies can grant
and never grant anything themselves. AWS's example: with a boundary allowing S3, CloudWatch and EC2 only, a user whose
policy allows `iam:CreateUser` still cannot create users. Their main use is delegation: let a team create roles only
if each carries a given boundary (a condition on `iam:PermissionsBoundary`), so nobody can create a role more powerful
than themselves. **SCPs** set the maximum for member accounts' users and roles, root user included; they do not affect
the management account, service-linked roles, or principals outside the organization reaching in through resource
policies, and they never grant.

The lab planned these with the AWS provider and dummy credentials: an OIDC provider for GitHub, the CI role (trust
policy, permissions policy, boundary), a third-party role and an SCP denying `iam:CreateAccessKey`, 6 resources, with
all 5 policy documents rendered offline by `aws_iam_policy_document` and present in the plan JSON. The CI role's
permissions ask for `iam:CreateUser`; its boundary (AWS's S3, CloudWatch and EC2 example) caps it away.

### The confused deputy and the external ID (documentation, computed)

AWS's scenario: you let a vendor, Example Corp, assume a role in your account; its trust policy names the vendor's
account. Another customer of the vendor gives the vendor *your* role's ARN (ARNs are not secrets) and asks it to work
on "its" account; the vendor, acting with its own legitimate trust, reaches your resources: it is a confused deputy.
The fix AWS documents is an **external ID**: the vendor issues a unique ID per customer (it controls the value, you do
not choose it), you require it with `sts:ExternalId` in the trust policy, and the vendor always sends the ID of the
customer it is acting for. AWS does not treat the external ID as a secret; its job is to tie each assumption to one
customer.

The lab evaluated the planned third-party trust policy, requiring `12345`, as cross-account requests:

```text
the vendor, with this customer's external ID 12345          Allow
the vendor, acting for another customer (external ID 67890) Deny
the vendor, no external ID                                  Deny
another account, with the right external ID                 Deny
```

For AWS services acting on your resources (cross-service confused deputy), AWS recommends `aws:SourceArn`,
`aws:SourceAccount`, `aws:SourceOrgID` or `aws:SourceOrgPaths` conditions in resource policies, so that, for example, a
bucket trusting CloudTrail's service principal only accepts CloudTrail acting for your trails.

### OIDC federation: CI with no stored secret (documentation, measured analogue)

A CI system that issues OIDC ID tokens (GitHub Actions does, with the `id-token: write` permission) can assume a role
with `AssumeRoleWithWebIdentity`. You register the issuer as an IAM OIDC identity provider with its audience; IAM
fetches the issuer's public keys from the `jwks_uri` in its discovery document. AWS documents that STS verifies the
token's signature with those keys and then requires the role's trust-policy conditions to hold before returning
temporary credentials. Nothing long-lived is stored in CI.

The trust policy is where it goes right or wrong. GitHub's subject claim (`sub`) encodes where the job ran: `repo:ORG/
REPO:ref:refs/heads/BRANCH`, `repo:ORG/REPO:ref:refs/tags/TAG`, `repo:ORG/REPO:pull_request` (only if the job uses no
environment), and `repo:ORG/REPO:environment:NAME` when the job references an environment. AWS's documentation warns
that without a `sub` condition limited to your organization or repository, workflows from organizations outside your
control can assume the role, and states that IAM checks, when the trust policy is created or updated, that the `sub`
condition key is present and not only wildcards.

The lab made a 2048-bit RSA key and a JWKS, minted GitHub-style tokens (RS256, issuer
`https://token.actions.githubusercontent.com`, audience `sts.amazonaws.com`) and checked each one: the signature
against the JWKS and the trust policy from each plan, as AWS documents, plus the issuer, the expiry and the audience
(standard ID-token checks; AWS requires the audience to match the provider's). OpenSSL verified the same
signatures independently.

```text
pull-request token with its subject edited to main   rejected    signature does not verify against the JWKS
audience https://github.com/octo-org                 rejected    audience not registered on the provider
expired 10 s ago                                     rejected    token expired

token                                     main      env       org       nosub
push to main                              yes       no        yes       yes
pull request                              no        no        yes       yes
main, job with environment production     no        yes       yes       yes
another repository in the organization    no        no        yes       yes
another organization                      no        no        no        yes
```

`main` is `repo:octo-org/octo-repo:ref:refs/heads/main`, `env` is `...:environment:production`, `org` is
`repo:octo-org/*`, `nosub` checks the audience only. Two lessons: a branch condition silently stops matching once the
job uses an environment, because the subject changes shape; and an organization wildcard admits every repository and
pull request in the organization. Plan accepted all five trust policies with exit code 2, including a subject of only
`*` and none at all, which IAM refuses at creation; only a check over the plan JSON flagged them.

## Hands-on

```bash
bash labs/20-cloud/run-d3.sh          # about 2 minutes; Docker, bash and Python 3; reuses the provider cache
docker volume rm d1-tfcache           # when Part D's labs are done
```

What the lab used:

```text
terraform   aws_iam_policy_document (renders JSON offline), aws_iam_role with a permissions boundary,
            aws_iam_role_policy, aws_iam_openid_connect_provider, aws_organizations_policy; five plans varying the
            GitHub subject condition; show -json; the provider lock file for the shared cache (tf/iam)
python      a model of the documented evaluation order, 27 documented cases and 7 wrong variants; RSA key
            generation, RS256 signing and verification, JWKS, DER public key (d3.py, standard library only)
openssl     dgst -sha256 -verify: an independent check of the signatures (nicolaka/netshoot)
```

Break-it exercises (predict first):

1. In `d3.py`, give the case `boundary-caps` a session policy allowing `iam:*`. Does Shirley create users now?
2. Change the third-party trust policy to `StringLike` with `*` for `sts:ExternalId`. Which callers get in?
3. Plan with `gh_sub=repo:octo-org/octo-repo:*`. Which of the five tokens get credentials?
4. Add a Deny with `StringNotEqualsIfExists` on `aws:PrincipalOrgID` and rerun `negated-missing-key`. What changes,
   and is it what a data perimeter wants?
5. Mint a token with `"aud": ["sts.amazonaws.com", "x"]` (a list). What should a verifier do with it?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| AccessDenied for an administrator | SCP without the action, a boundary, a session policy, or an explicit Deny anywhere | CloudTrail `errorCode`; the error message often names the policy type (practice) | Find the policy type; fix the SCP or boundary, not the identity policy |
| Cross-account read fails with both policies "looking right" | One of the two evaluations says no: identity in A, or resource policy in B (or the KMS key policy for encrypted data) | Test each side; KMS errors on decrypt | Allow on both sides; grant the key too |
| `AssumeRole` fails from a partner | Trust policy principal or condition (external ID, source) not met | CloudTrail in the role's account | Correct principal and `sts:ExternalId` |
| A role can create roles more powerful than itself | Delegation without a boundary condition | IAM policies allowing `iam:CreateRole` without `iam:PermissionsBoundary` | Require the boundary on created roles |
| CI `AssumeRoleWithWebIdentity` fails after adding an environment | The `sub` claim now names the environment, not the branch | Token's `sub`; trust condition | Condition on the environment subject (with protection rules) |
| A fork's or another repository's workflow got your role | `sub` condition too broad (`repo:org/*`) or absent | CloudTrail `AssumeRoleWithWebIdentity` with unexpected `sub` | Exact repository and branch or environment |
| A Deny with a negated condition blocks AWS services or anonymous calls | Missing key makes a negated operator true | The request has no such key | `...IfExists` or exempt service principals deliberately |
| Session ends after an hour despite a 12-hour maximum | Role chaining caps sessions at one hour | The session was created by a role | Assume directly, or refresh |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| IAM users with access keys | Simple | Long-lived secrets to leak and rotate; AWS steers away from them (practice) |
| Roles with STS (SSO, OIDC, instance profiles) | Short-lived credentials, central control | Trust policies to get right; session limits |
| SCPs | Organization-wide guardrails, even for administrators and root users of member accounts | Never grant; blast radius of a mistake is the whole OU; not the management account |
| Permissions boundaries | Safe delegation of role creation | Another policy layer to reason about |
| Resource-based policies | Cross-account access without assuming a role | Two evaluations; easy to forget the identity side |
| External ID | Stops confused-deputy use of a vendor | Only works if the vendor issues and sends it properly |
| OIDC from CI | No stored secret | Subject conditions must be exact; IdP availability |

## Production concerns

- **No long-lived keys.** People through IAM Identity Center or another IdP, workloads through roles (instance
  profiles, EKS workload identity, C19), CI through OIDC; an SCP that denies `iam:CreateAccessKey` keeps it that way
  (the lab's SCP; practice).
- **Guardrails as SCPs and RCPs**: deny leaving the organization, disabling logging, using unapproved Regions; data
  perimeters with `aws:PrincipalOrgID` and `aws:ResourceOrgID` style conditions (practice; D4).
- **Exact OIDC subjects**: one role per repository and environment, the environment protected; never only the
  audience.
- **Third parties**: an external ID per vendor relationship; least privilege; review with IAM Access Analyzer.
- **Check policies in CI.** Plan accepts trust policies IAM would refuse and broad ones it would accept; lint the plan
  JSON (subjects, wildcards, `iam:PassRole`, `*` actions) like any other code (E4).
- **Debug with CloudTrail**: the denied call, the principal (role session ARN), and the source; then the policy types
  in evaluation order.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "An Allow somewhere beats a Deny elsewhere." | An explicit deny in any applicable policy ends evaluation. |
| "SCPs grant permissions to accounts." | They only limit; users still need identity policies (case `scp-no-iam-policy`). |
| "An SCP Allow at the root is enough." | An Allow is needed at every level down to the account (case `scp-missing-at-ou`). |
| "A permissions boundary gives a role its permissions." | It caps them; alone it grants nothing. |
| "Cross-account access needs only the bucket policy." | The caller's own account must allow too (case `cross-no-identity`). |
| "The external ID is a secret." | AWS does not treat it as one; it binds the assumption to one customer. |
| "`StringNotEquals` with a missing key is false." | It is true for negated operators: the Deny applies. |
| "A branch condition covers every job on that branch." | Not if the job uses an environment: the subject changes. |

## Interview section

### Say it out loud (about 60 seconds)

> Everything starts implicitly denied. AWS looks for an explicit Deny in every policy that applies, SCPs, RCPs,
> resource and identity policies, boundaries and session policies, and one Deny ends it. Then SCPs must allow at
> every level of the organization, they never grant; a resource policy naming my user or session can allow directly;
> otherwise my identity policies must allow, and the boundary and any session policy must allow too. Cross-account,
> both accounts evaluate and both must say yes. Roles are trust policy plus permissions; STS gives short-lived
> credentials. For a vendor I require an external ID they issue, against the confused deputy. CI uses OIDC: the
> token's signature is checked against the provider's keys and the trust policy pins the subject to one repository
> and branch or environment; a wildcard there lets the whole organization, or anyone, in.

### Fundamental

**Q1. What is the difference between an explicit and an implicit deny?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The default-deny model and the precedence of Deny.

**Strong answer.** An implicit deny is the default: nothing allowed the request, or a limiting policy (SCP,
permissions boundary, session policy) left the action out. An explicit deny is a matching `Deny` statement in any
applicable policy, and AWS checks for those first: one ends evaluation, whatever allows exist. That is why an
administrator can be denied: `AdministratorAccess` is only an identity-based Allow. In a model of AWS's documented
logic, an identity Allow on a bucket lost to a Deny on `*log*` buckets, and an SCP Allow present at the root and the
account but missing at the OU still denied.

**Follow-ups.** *How do you find which?* CloudTrail's error and the policy types in evaluation order; the denial
message often names the policy type (practice). *Can a resource policy override an explicit deny?* No.

</details>

**Q2. How does a role in account A read an S3 bucket in account B?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cross-account access as two evaluations.

**Strong answer.** Two ways. Directly: B's bucket policy allows A's role (or its session) the actions, and the role's
identity policy in A allows them on B's bucket; AWS evaluates in both accounts and needs Allow from both. In AWS's
example the bucket policy allowed object reads and writes but not delete, so a delete was refused in B although A's
policy allowed `s3:*Object*`. Or through a role: B creates a role whose trust policy allows A's principal, A's
identity policy allows `sts:AssumeRole` on it, and the session then acts inside B with B's permissions. If the objects
are encrypted with a customer managed KMS key, the key policy must allow A as well (key policies must allow
explicitly, documentation).

**Follow-ups.** *SCPs?* A's SCPs limit A's principal; B's SCPs limit only B's own principals, while B's RCPs apply
to B's resources whoever calls.
*Which is better?* Resource policies for one resource, roles for broad access with B in control.

</details>

### Senior

**Q3. What is the confused-deputy problem, and how does AWS address it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Delegated trust, external IDs and source conditions.

**Strong answer.** A deputy with legitimate access is tricked into using it for someone who should not have it. AWS's
example: a vendor assumes roles in many customers' accounts; another customer hands the vendor my role ARN, which is
not secret, and the vendor reaches my account on their behalf. The fix: the vendor issues a unique external ID per
customer, I require it in my role's trust policy with `sts:ExternalId`, and the vendor always sends the ID of the
customer it is serving. Evaluating that trust policy in a lab model: the vendor got in with my ID, not with another
customer's, not without one, and no other account got in at all. For AWS services, `aws:SourceArn` or
`aws:SourceAccount` conditions in resource policies do the same job.

**Follow-ups.** *Who chooses the external ID?* The vendor, unique per customer; AWS does not treat it as a secret.
*Is it needed inside one company?* Rarely; for a party serving many customers, yes.

</details>

**Q4. How does a CI job get AWS credentials without a stored secret?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** OIDC federation and trust conditions.

**Strong answer.** The CI platform issues a signed OIDC token per job; AWS trusts the issuer as an IAM OIDC provider
with its audience, and the job calls `AssumeRoleWithWebIdentity`. STS checks the signature against the issuer's
published keys and the role's trust conditions, then returns credentials that expire, by default within an hour.
The trust policy must pin the audience and the subject: for GitHub `repo:org/repo:ref:refs/heads/main`, or an
environment subject with protection rules. In a lab with locally signed tokens, a branch condition refused the same
branch's job once it used an environment, an organization wildcard admitted every repository and pull request, and
no subject condition admitted another organization; IAM refuses that last one at creation, Terraform's plan did not.

**Follow-ups.** *Pull requests from forks?* Their subject is `...:pull_request`; never trust it for deploy roles.
*Session length?* Keep it short; role chaining caps at one hour anyway.

</details>

### Staff

**Q5. Design IAM for an organization with 100 accounts, many teams that create their own roles, CI in GitHub, and
two vendors with access.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Layered guardrails, delegation and federation at scale.

**Strong answer.** People through IAM Identity Center with permission sets, no IAM users; an SCP denying access-key
creation and leaving the organization, disabling CloudTrail, unapproved Regions (practice); RCPs and `aws:PrincipalOrgID`
conditions for a data perimeter on sensitive resources. Teams may create roles only with a mandatory permissions
boundary (a condition on `iam:PermissionsBoundary`) and never edit the boundary itself. CI: one OIDC role per
repository and environment, subjects exact, environments protected, trust policies linted in CI because plan accepts
what IAM refuses. Vendors: a role per vendor with their external ID, least privilege, reviewed with Access Analyzer.
Everything as code, CloudTrail centralised, and AccessDenied debugged in evaluation order.

**Follow-ups.** *Why not rely on SCPs alone?* They do not grant and miss the management account. *Break-glass?* A
monitored role outside the boundary, with alerts on use (practice).

</details>

## One-screen cheat sheet

| | |
|---|---|
| Order | explicit Deny anywhere; SCP Allow at every level (RCPs by Deny); resource policy naming user/session; identity; boundary; session policy |
| Same account | identity OR resource policy allows (trust and KMS key policies must allow explicitly) |
| Cross-account | both accounts must allow: caller's identity side and the resource policy |
| Resource policy names | user or session: direct; role ARN: still limited by boundary and session policy |
| SCPs | never grant; not the management account or service-linked roles; FullAWSAccess by default |
| Conditions | operators AND, keys AND, values OR; missing key false, but true for negated operators |
| STS | AssumeRole 1 h default, 15 min to 1-12 h; role chaining 1 h; GetSessionToken/GetFederationToken up to 36 h |
| Confused deputy | vendor-issued `sts:ExternalId`; `aws:SourceArn` / `aws:SourceAccount` for services |
| GitHub OIDC | aud `sts.amazonaws.com`; sub `repo:O/R:ref:refs/heads/B`, `...:environment:E`, `...:pull_request`; never wildcards alone |
| Lab (measured, computed) | 27/27 documented outcomes, 7/7 wrong variants caught; plan accepted `*` and missing subjects |

## Self-check

1. A user has `AdministratorAccess`. The account's SCPs are `FullAWSAccess` at the root and the account, and a custom
   SCP at the OU that allows only EC2. Can the user read from S3?
2. A bucket policy in the same account names role `app`'s ARN and allows `s3:GetObject`. Sessions of `app` have a
   boundary that allows only DynamoDB. Can they read the object? What if the policy named the session ARN?
3. Your trust policy for a vendor requires `sts:ExternalId` = `12345`. Who chose that value, and why must it be
   unique per customer?
4. GitHub workflow jobs on `main` deploy with environment `production`. The trust condition is
   `repo:org/app:ref:refs/heads/main`. Why do they fail, and what do you change?
5. A Deny statement uses `StringNotEquals` on `aws:SourceVpc`. Why does it deny console users?

<details markdown="1"><summary>Answers</summary>

1. No. The OU level has no Allow for S3, and an Allow is needed at every level (implicit deny from the SCPs).
2. No: a resource policy naming the role ARN is limited by the boundary. Naming the session ARN would grant directly,
   not limited by the boundary (documentation).
3. The vendor, unique per customer it serves, so that the vendor can never use one customer's ID while acting for
   another; it is not a secret.
4. Jobs with an environment get the subject `repo:org/app:environment:production`. Condition on that subject (and
   protect the environment).
5. Console requests do not come from a VPC endpoint, so the key is missing, and a negated operator with a missing key
   is true: the Deny applies. Use `...IfExists` or scope the statement (inferred from the condition rules).

</details>

## Sources

- AWS IAM User Guide: policy evaluation logic; how the enforcement code evaluates requests (deny evaluation, RCPs,
  SCPs, resource-based policies by principal type, identity policies, boundaries, session policies); single-account
  and cross-account evaluation with their examples; permissions boundaries (example, delegation, NotPrincipal
  warning); policies and permissions (session policies); condition operators (missing keys, negated operators,
  wildcards) and multiple keys or values; the confused deputy problem; external IDs for third parties; creating a role
  for OIDC federation (GitHub conditions and IAM's create-time check); creating an OIDC identity provider (discovery
  document, JWKS, audience); requesting temporary credentials (STS operations, durations); roles and role chaining;
  IAM quotas (session duration).
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic_policy-eval-denyallow.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic_policy-eval-basics.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_evaluation-logic-cross-account.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies_boundaries.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/access_policies.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_elements_condition_operators.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_condition-logic-multiple-context-keys-or-values.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/confused-deputy.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_common-scenarios_third-party.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_create_for-idp_oidc.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles_providers_create_oidc.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/id_credentials_temp_request.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/id_roles.html>,
  <https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_iam-quotas.html>
- AWS Organizations User Guide: service control policies (effects, exceptions), SCP evaluation, RCP evaluation.
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps.html>,
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps_evaluation.html>,
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_rcps_evaluation.html>
- GitHub Docs: OpenID Connect reference (subject claim formats, `id-token: write`) and configuring OIDC in AWS
  (audience). <https://docs.github.com/en/actions/reference/security/oidc>,
  <https://docs.github.com/en/actions/how-tos/secure-your-work/security-harden-deployments/oidc-in-aws>
- RFC 8017 (PKCS #1: RSASSA-PKCS1-v1_5, used by RS256) and RFC 7518 (JWA, RS256). <https://www.rfc-editor.org/rfc/rfc8017>,
  <https://www.rfc-editor.org/rfc/rfc7518>
- Lab: `labs/20-cloud/run-d3.sh`, `d3.py`, `tf/iam`, runs 5 and 6.
