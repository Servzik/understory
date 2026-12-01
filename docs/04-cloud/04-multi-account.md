# D4 Multi-account strategy

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-12-01
**Prerequisites:** [D3](03-iam.md) (policy evaluation, SCPs, roles, federation); [D2](02-connectivity.md) (a
transit gateway shared across accounts). Infrastructure as code for many accounts is
[E3](../05-iac-cicd-gitops/03-modules-environments.md).

**Progress**

- [ ] I can explain why an organization uses many AWS accounts, with AWS's own reasons
- [ ] I can sketch an OU structure (Security, Infrastructure, Workloads, Sandbox, Suspended, Policy Staging) and say
      what goes where, and why the management account stays nearly empty
- [ ] I can say what belongs in an SCP, an RCP and an IAM policy, and predict a guardrail's effect along an OU path
- [ ] I can describe safe account vending: what a new account gets, and what can go wrong
- [ ] I can place logging, security tooling, networking and identity in the organization
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

An AWS account is the strongest boundary AWS offers: for security, for quotas, for cost and for blast radius
(AWS's whitepaper). Most organizations end up with dozens or hundreds of accounts, and the questions are how to
structure them, how to put guardrails on all of them at once, and how to create new ones safely (practice).
Interviewers ask "why many accounts?", "what goes in an SCP and what in an IAM policy?" and "how do you vend accounts
safely?". The lab has no AWS account (`DECISIONS.md` D-016): it plans a whole organization with the real AWS provider
and dummy credentials, counts what each new team adds, and evaluates the planned guardrails along each account's OU
path with the model of AWS's documented evaluation logic from D3. Everything AWS-specific is from AWS's documentation
and its published policy examples.

## Mental model

```text
 management account   creates accounts, owns the organization and billing; SCPs do NOT restrict it: keep it empty
 root
 |-- Security         log archive (organization trail, config history), security tooling (delegated administrator
 |                    for GuardDuty, Security Hub, ...): few people, strict
 |-- Infrastructure   network (transit gateway, D2), shared services (CI, DNS, directories)
 |-- Workloads
 |   |-- Prod         one account per workload (or team) and environment
 |   `-- NonProd
 |-- Sandbox          experiments, loose rules, budgets, no production data
 |-- Suspended        deny everything; accounts waiting to be closed
 `-- Policy Staging   test new SCPs and RCPs before the real OUs
 guardrails           SCPs (what principals in an account may do at most), RCPs (what may happen to its resources
                      at most); IAM policies grant inside the account
 people               IAM Identity Center: permission sets assigned to groups per account; no IAM users
 vending              a pipeline creates the account, places it in its OU, applies the baseline and access
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d4.sh` in `labs/20-cloud`) plans `tf/org` with Terraform 1.17.1 and
the AWS provider 6.74.0 and reads the plans with `d4.py`, which imports D3's evaluation model (`d3.py`) for the
guardrails. Figures are from runs 3 and 4 (4 checks, all passed in each); the lab page lists what the earlier runs
taught.

### Why many accounts (documentation)

AWS's whitepaper "Organizing Your AWS Environment Using Multiple Accounts" lists the benefits:

- **Group workloads by business purpose and ownership**, so each owner decides for its own accounts, and a business
  unit can later be moved or divested.
- **Distinct security controls by environment**: production and non-production in separate accounts are separated
  by default.
- **Constrain access to sensitive data**: data perimeters around dedicated accounts, and policies elsewhere that
  forbid, for example, public S3 buckets outside the accounts meant to hold them.
- **Promote innovation**: sandbox accounts with more freedom and less risk.
- **Limit the scope of impact** of a mistake or a compromise to one account's security, access and billing boundary.
- **Manage costs**: the account is the default unit of cost allocation, consolidated across the organization.
- **Distribute service quotas and API rate limits**, which apply per account.

Accounts are cheap to create and hard to merge, so the usual advice is to err towards more (practice). The cost is
operational: every account needs a baseline, access, logging and network attachment, which is why vending must be
automated.

### The organization: OUs, the management account and core accounts (documentation, planned)

The whitepaper's recommended OUs are grouped as *foundational* (Security, Infrastructure), *application*
(Workloads, with production and non-production), *experimental* (Sandbox), *procedural* (Exceptions, Transitional,
Suspended, Policy Staging) and *advanced* ones; it says not every organization needs all of them. OUs exist to apply
policies and automation to groups of accounts, so they follow how accounts are governed, not the org chart
(practice).

The **management account** is special. AWS recommends using it only for tasks that must be done there and keeping
resources in member accounts, because SCPs do not restrict its users and roles; limiting and regularly reviewing who
holds its email, password, MFA and phone number; and preventing accidental account departures and closures with an
SCP. Services that support it can be
administered from a **delegated administrator** member account instead, such as a security tooling account for
GuardDuty and Security Hub. When Organizations creates an account, it creates `OrganizationAccountAccessRole` in it,
giving the management account full administrative control, and the account's email address becomes its root user's
name and cannot be used by another AWS account. An **organization trail** in CloudTrail logs the management account
and every member account to one bucket; member accounts can see it but cannot change or delete it.

The lab planned that layout: the organization with SCPs and RCPs enabled, 8 OUs (the six top-level ones plus Prod and
NonProd under Workloads), 10 accounts (log archive and security tooling in Security, network and shared services in
Infrastructure, a production, non-production and sandbox account for each of two teams), 6 SCPs and an RCP with 7
attachments, 2 delegated administrators (GuardDuty and Security Hub to the security tooling account), an organization
trail, 2 Identity Center permission sets and 10 group assignments: 50 resources, with no account.

### SCPs, RCPs and IAM policies: what goes where (documentation, computed)

D3 covered how they evaluate. The division of labour (AWS's documentation and examples):

| | Applies to | Purpose | Grants? |
|---|---|---|---|
| SCP | principals (users, roles, root user) of member accounts below where it is attached | the most any principal there may do: organization-wide guardrails | never |
| RCP | resources of member accounts below where it is attached, whoever calls | the most that may be done to those resources: data perimeters | never |
| IAM policy (identity or resource) | one principal or resource | what is actually allowed | yes |

So an SCP holds rules that must be true everywhere regardless of who administers an account: do not leave the
organization, do not stop the organization's logging, stay in approved Regions, no root user activity. An RCP holds
rules about who may reach the organization's data from outside. Everything that differs by team or workload belongs
in IAM policies. AWS's published examples use a deny-list strategy (Deny statements, with `FullAWSAccess` left
attached), and its region example exempts global services with `NotAction` and a privileged role with
`ArnNotLike aws:PrincipalARN`; the lab's versions are shortened.

The lab evaluated its planned guardrails along each account's path (root, OUs, account, with `FullAWSAccess` at every
level) using D3's model, for an administrator role in each account:

```text
request (an admin role unless stated)   payments-prod  payments-sandbox  log-archive  suspended  management
leave the organization                  Deny           Deny              Deny         Deny       Allow
stop the CloudTrail trail               Deny           Deny              Deny         Deny       Allow
stop the trail as break-glass           Allow          Allow             Allow        Deny       Allow
t3.micro in eu-west-1                   Allow          Allow             Allow        Deny       Allow
t3.micro in us-east-1                   Deny           Allow             Allow        Deny       Allow
m5.24xlarge in eu-west-1                Allow          Deny              Allow        Deny       Allow
create an IAM role (global, us-east-1)  Allow          Allow             Allow        Deny       Allow
list buckets as the root user           Deny           Allow             Allow        Deny       Allow
```

Read it column by column: the region SCP and the root-user SCP sit on Workloads, so only payments-prod feels them; the
instance-size rule sits on Sandbox; Suspended denies everything; IAM is global and exempt from the region rule; and
the management account, which SCPs do not restrict, can do everything. One detail cost a run: the region SCP's
negated condition denied a request that carried no `aws:RequestedRegion` key at all (D3's missing-key rule); real
requests carry it, so the scenarios now do.

The RCP, a Deny on S3 unless `aws:PrincipalOrgID` is the organization's or the caller is an AWS service (the pattern
of AWS's identity-perimeter example, reduced to S3):

```text
a role in another account of the organization                   Allow
an outside account the bucket policy allows                     Deny
the same outside account, RCP not attached                      Allow
CloudTrail's service principal (its side modelled as allowed)   Allow
```

A bucket policy that mistakenly allows an outside account is caught by the RCP; without it, the same request would
succeed. SCPs could not do this: they do not apply to principals from outside the organization.

**Quotas** (AWS Organizations documentation). An SCP may be up to 10,240 characters and an RCP up to 5,120; every
character counts, and while the console strips whitespace outside quotation marks, policies saved through the API or
the CLI, as Terraform does, are stored exactly as sent. Up to 10 SCPs can be attached directly to the root, an OU or
an account, and every entity must keep at least one; up to 5 RCPs, with `RCPFullAWSAccess` always attached and
counting towards them. Inherited policies do not count, and these limits are hard. OUs nest at most five levels deep
under the root, and a new organization's account quota starts at 10 (adjustable). The lab's largest policy, the RCP,
used 7.1% of its size quota (366 characters as planned, 235 minified), and the busiest targets had 3 of 10 SCPs and
2 of 5 RCPs attached, full-access policies included; AWS's published region example alone is 1,994 bytes as
formatted, so long exception lists are what fill the size quota. The first run of the lab used quotas from memory (5
SCPs and 5,120 characters for both types); the saved quota page corrected both.

### Vending accounts safely (documentation, planned)

Account vending is a pipeline, not a form: create the account with a unique email address, place it in its OU so its
guardrails apply from the first minute, apply a baseline (logging, security services, budgets, the network
attachment, default encryption, removal of default VPCs where wanted), and assign access through Identity Center
groups (practice). AWS Control Tower packages this: a *landing zone* with *controls* (preventive, detective and
proactive; mandatory, strongly recommended or elective) and an *Account Factory* that provisions accounts into OUs
with Control Tower's baseline; Account Factory for Terraform (AFT) drives it from Terraform (documentation).

In the lab, adding three teams to the plan added exactly 18 resources, 6 per team: three accounts and three
assignments. That is the unit a vending pipeline produces. And plan does not check what AWS will refuse: two accounts
with the same email address planned with exit code 2 and no error; only `d4.py`, reading the plan JSON, found the
duplicate, while AWS documents that an email address cannot belong to two accounts.

Accounts are also hard to delete. The lab sets `close_on_deletion` on its accounts, so a Terraform destroy would close
them rather than only remove them from the organization, which is the default (the provider's documentation for
6.74.0). Closing is slow and rationed: a closed member account
stays visible in the Organizations console for up to 90 days before it is closed permanently, and an organization may
close at most 20% of its member accounts or 250, whichever is higher (at most 1,000), in 30 days, a quota that cannot
be raised (documentation). A Suspended OU that denies everything is a safe place for accounts on their way out.

## Hands-on

```bash
bash labs/20-cloud/run-d4.sh          # about 2 minutes; Docker, bash and Python 3; reuses the provider cache
docker volume rm d1-tfcache           # when Part D's labs are done
```

What the lab used:

```text
terraform   aws_organizations_organization, _organizational_unit, _account (tags for the OU, close_on_deletion),
            _policy and _policy_attachment (SCPs and an RCP from aws_iam_policy_document), _delegated_administrator,
            aws_cloudtrail (organization trail), aws_ssoadmin_permission_set, _managed_policy_attachment,
            _account_assignment (uuidv5 for fictional group IDs); three plans (2 teams, 5 teams, a duplicate email)
python      plan JSON: resources, accounts by OU, duplicate emails, policy sizes, attachments per target; guardrails
            along OU paths with d3.py's evaluation model (d4.py)
```

Break-it exercises (predict first):

1. Attach the region SCP to the root instead of Workloads. Which cells of the matrix change, and why is that risky
   for the security tooling account?
2. Remove `FullAWSAccess` from the Sandbox level in `d4.py`. What can a sandbox account do now?
3. Add `kms:*` to the RCP's actions. Which AWS service behaviours might you break, and how would you find out first?
4. Plan with ten teams. How many resources, and how many assignments?
5. Move `payments-prod` to the Suspended OU in the plan. What does a team's on-call engineer see?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| A whole OU suddenly cannot do anything | `FullAWSAccess` detached (or an allow-list SCP missing a service) at some level | AccessDenied everywhere under one OU; SCPs on the path | Re-attach; test policies in Policy Staging first |
| A global service fails after a region SCP | Its actions are not exempt from the Region rule | AccessDenied on IAM, STS, Route 53 or CloudFront calls | Exempt global services, as AWS's example does |
| A guardrail has no effect in one account | It is the management account, or the SCP is attached elsewhere | Account ID; the OU path | Keep workloads out of the management account |
| Account creation fails | Email address already used by an AWS account | Organizations error | Unique, routable addresses (plus addressing, practice) |
| Data shared with an outside account | Bucket policy allows it; SCPs cannot stop outsiders | IAM Access Analyzer external access findings | RCP perimeter on `aws:PrincipalOrgID` |
| A service integration breaks after an RCP | A service principal acting for you is denied | CloudTrail errors from the service | Exempt `aws:PrincipalIsAWSService` and use confused-deputy conditions |
| Logs missing for an account | Trail not an organization trail, or the account not in the organization | Trail settings | Organization trail into the log archive account |
| A new account has open access or no logging for its first hours | Baseline applied after creation, or account created outside its OU | Config and CloudTrail history | Create directly into the OU; baseline in the vending pipeline |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Account per workload and environment | Strong isolation, clean cost, separate quotas | Many accounts to baseline, connect and give access to |
| Account per team | Fewer accounts; teams own them | Workloads share blast radius and quotas |
| Deep OU hierarchy | Fine-grained policy inheritance | Harder to reason about; depth quota |
| Deny-list SCPs with FullAWSAccess | Easy to add guardrails | Must exempt carefully (global services, break-glass) |
| Allow-list SCPs | Only approved services anywhere | Every new service needs an SCP change at every level |
| Control Tower | Ready landing zone, controls, Account Factory | Its own conventions and baseline; less freedom |
| Own pipeline (Terraform, AFT) | Full control, code review | You build and maintain the baseline |

## Production concerns

- **The management account stays empty**: billing, Organizations and little else; no workloads, few people,
  hardware MFA on the root user (practice).
- **Policy Staging first**: every SCP and RCP change goes to a test OU with representative accounts before production
  OUs (whitepaper's Policy Staging OU).
- **Break-glass**: a role exempt from the SCPs that block emergencies, alerting on every use (practice).
- **Logging is organization-wide**: an organization trail into a log archive account nobody administers day to day.
- **Security services from a delegated administrator** account, not the management account.
- **Identity**: Identity Center groups mapped to permission sets per account; no IAM users; short sessions for
  administrator permission sets (the lab's Admin set uses one hour, practice).
- **Vending as code**: one pipeline, reviewed, idempotent; the account lands in its OU with its baseline and access in
  one change; a plan check for duplicate emails and OU placement.
- **Closing accounts**: move to Suspended, then close; remember closed accounts are not instantly gone.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "One account with good IAM is enough." | The account is the boundary for blast radius, quotas and cost (whitepaper); IAM inside one account is finer but weaker. |
| "SCPs protect the management account too." | They do not apply to it; keep it empty. |
| "SCPs can stop outsiders reading our buckets." | SCPs only limit our own principals; RCPs limit what is done to our resources. |
| "OUs should mirror the org chart." | They group accounts by the policies and automation they need (practice). |
| "Plan will tell us if account creation will fail." | It planned two accounts with one email address without error. |
| "Attach the region SCP at the root and we're done." | Global services and some accounts need exemptions; scope it to the OUs that need it. |

## Interview section

### Say it out loud (about 60 seconds)

> An account is AWS's strongest boundary: blast radius, quotas, cost and access all stop there, so we use many: per
> workload and environment, plus core accounts. The management account only runs the organization, because SCPs do
> not restrict it. OUs follow governance: Security with log archive and security tooling, Infrastructure with network
> and shared services, Workloads split into prod and non-prod, Sandbox, Suspended and a Policy Staging OU to test
> guardrails. SCPs cap what our principals may do anywhere: no leaving the org, no disabling the org trail, approved
> Regions; RCPs cap what anyone may do to our resources, like an S3 perimeter on our organization ID; IAM policies
> grant. New accounts come from a pipeline that creates them into the right OU with a baseline and Identity Center
> access. In a plan of such an organization, each team added six resources, and plan happily accepted a duplicate
> account email that AWS would reject.

### Fundamental

**Q1. Why use many AWS accounts instead of one?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing the account as a boundary and AWS's reasons.

**Strong answer.** The account is the boundary AWS gives us for security, blast radius, quotas and cost. AWS's
whitepaper lists the reasons: group workloads by owner, separate controls for production and non-production, put
sensitive data in dedicated accounts behind data perimeters, give builders sandboxes, limit the scope of an incident,
allocate costs by account, and spread service quotas and API rate limits, which are per account. Inside one account,
IAM can separate things, but one mistake, one compromised administrator or one runaway workload affects everything
there.

**Follow-ups.** *Downside?* Every account needs a baseline, access and connectivity, so vending must be automated.
*How many?* Per workload and environment is common (practice).

</details>

**Q2. What belongs in an SCP, and what in an IAM policy?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Guardrails against grants.

**Strong answer.** SCPs never grant; they set the most any principal in the member accounts below them may do, so they
hold rules that must hold everywhere whoever administers the account: stay in the organization, keep the
organization's logging on, use approved Regions, no root user activity. IAM policies grant what a specific role or
resource needs. RCPs are the resource-side counterpart: the most anyone may do to our resources, for example an S3
perimeter on our organization ID. In a lab, the planned guardrails evaluated along each OU path denied leaving the
organization in every member account, denied us-east-1 only under Workloads, and changed nothing for the management
account, which SCPs do not restrict.

**Follow-ups.** *Allow-list or deny-list SCPs?* AWS's examples use deny lists with `FullAWSAccess` attached; allow
lists need an Allow at every level. *Exceptions?* A break-glass role via `ArnNotLike aws:PrincipalARN`.

</details>

### Senior

**Q3. How do you vend accounts safely?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Automation, ordering and failure modes.

**Strong answer.** Through one reviewed pipeline: request, create the account with a unique email directly into its
OU so SCPs apply from the start, apply the baseline (organization trail coverage, security services through their
delegated administrator, budgets, the network attachment, encryption defaults), assign Identity Center groups to
permission sets, and record it. Control Tower's Account Factory or AFT does this, or our own Terraform. In a plan of
such a setup each team added the same six resources, three accounts and three assignments; and plan accepted two
accounts with one email, which AWS refuses, so the pipeline checks the plan JSON. Closing goes through a Suspended OU
that denies everything.

**Follow-ups.** *Who can vend?* A small group, through the pipeline only. *Existing accounts?* Invite, move into the
right OU, enroll in the baseline.

</details>

**Q4. Where do logging, security tooling, networking and identity live in the organization?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The core accounts and why each is separate.

**Strong answer.** Logging: an organization trail writing to a log archive account in the Security OU; member
accounts can see the trail but not change it, and almost nobody administers the archive. Security tooling: a
separate account made delegated administrator for GuardDuty, Security Hub and similar, so security teams work there
and not in the management account. Networking: a network account in Infrastructure owning the transit gateway and
shared through RAM (D2). Identity: IAM Identity Center with permission sets assigned to groups per account, so people
have no IAM users. The management account holds the organization and billing only.

**Follow-ups.** *Why not the management account for security tooling?* SCPs do not restrict it and it controls
everything; keep its use minimal. *Break-glass?* Exempt from the SCPs that would block it, alarmed.

</details>

### Staff

**Q5. You inherit 60 accounts created ad hoc, some with production in the management account. Plan the move to a
proper multi-account structure.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Sequencing a risky migration with guardrails.

**Strong answer.** First visibility: an organization trail and a log archive account, delegated administrators for
security services, an inventory of accounts, owners and data. Then the structure: OUs per the whitepaper, Policy
Staging, Suspended. Move accounts into OUs with no SCPs beyond `FullAWSAccess`, then introduce guardrails one at a
time through Policy Staging, starting with low-risk ones (leave organization, logging protection) and watching
CloudTrail for denials. The management account's production workloads move out to new member accounts, because no
SCP will ever protect them there. Identity moves to Identity Center; IAM users are retired. Vending becomes a pipeline
so new accounts never repeat the old pattern.

**Follow-ups.** *How do you know an SCP is safe?* Policy Staging accounts, service last accessed data, CloudTrail
denials. *RCPs?* After the inventory shows which external sharing is intended.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Why accounts | ownership, environments, sensitive data, sandboxes, blast radius, cost, quotas per account |
| OUs (whitepaper) | Security, Infrastructure, Workloads (Prod, NonProd), Sandbox, Exceptions, Transitional, Suspended, Policy Staging |
| Management account | no workloads; SCPs do not restrict it; delegate administration |
| Quotas | SCP 10,240 chars, 10 per target; RCP 5,120 chars, 5 per target (RCPFullAWSAccess counts); OUs 5 deep; 10 accounts to start |
| New account | unique email (root user name); `OrganizationAccountAccessRole` created; place in OU first |
| SCP / RCP / IAM | our principals' maximum / our resources' maximum / the grants |
| Org trail | all accounts to one bucket; members cannot change it |
| Vending (planned) | 6 resources per team: 3 accounts, 3 assignments; duplicate email planned without error |
| Guardrails (computed) | region rule only under Workloads; Suspended denies all; management unaffected; RCP stopped an allowed outsider |

## Self-check

1. A new SCP denying `ec2:*` outside two Regions is attached at the root. What breaks first, and for whom?
2. A team asks for production in the management account "because it already has billing". What do you answer?
3. An S3 bucket policy in a member account grants read to a partner's account. Which policy type can stop it
   organization-wide, and which cannot?
4. Two teams each want one account for all their environments. What do you lose?
5. Why create an account directly into its OU rather than at the root and move it later?

<details markdown="1"><summary>Answers</summary>

1. Any principal calling EC2 in other Regions, in every member account, including the security tooling and network
   accounts; not the management account. Scope it to the OUs that need it and test in Policy Staging.
2. No: SCPs do not restrict the management account, so production there has no guardrails; it should hold only what
   must run there (AWS's recommendation).
3. An RCP can (it limits what anyone does to the organization's resources); SCPs cannot, since they only limit the
   organization's own principals.
4. Separate controls and blast radius between production and non-production, and per-environment cost and quotas.
5. So its OU's SCPs apply from the start; at the root it would only have the root's guardrails until moved (inferred
   from SCP inheritance).

</details>

## Sources

- AWS whitepaper "Organizing Your AWS Environment Using Multiple Accounts": introduction, benefits of using multiple
  accounts, recommended OUs and accounts. <https://docs.aws.amazon.com/whitepapers/latest/organizing-your-aws-environment/organizing-your-aws-environment.html>,
  <https://docs.aws.amazon.com/whitepapers/latest/organizing-your-aws-environment/benefits-of-using-multiple-aws-accounts.html>,
  <https://docs.aws.amazon.com/whitepapers/latest/organizing-your-aws-environment/recommended-ous-and-accounts.html>
- AWS Organizations User Guide: delegated administrator and the management account, services that work with
  Organizations, creating member accounts (email, `OrganizationAccountAccessRole`), SCP syntax (size counts every
  character), SCP and RCP examples (now in GitHub repositories); quotas (policy sizes and
  attachments, OU nesting, accounts, closures), closing accounts, best practices for the management account.
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_delegate_policies.html>,
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_reference_limits.html>,
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_accounts_close.html>,
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_best-practices_mgmt-acct.html>,
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_integrate_services_list.html>,
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_accounts_create.html>,
  <https://docs.aws.amazon.com/organizations/latest/userguide/orgs_manage_policies_scps_syntax.html>
- AWS samples on GitHub: service control policy examples (Region controls), data perimeter policy examples (identity
  perimeter RCP). <https://github.com/aws-samples/service-control-policy-examples>,
  <https://github.com/aws-samples/data-perimeter-policy-examples>
- AWS Control Tower User Guide: what it is (landing zone, controls, Account Factory), provisioning with Account
  Factory, Account Factory for Terraform overview. <https://docs.aws.amazon.com/controltower/latest/userguide/what-is-control-tower.html>,
  <https://docs.aws.amazon.com/controltower/latest/userguide/account-factory.html>,
  <https://docs.aws.amazon.com/controltower/latest/userguide/aft-overview.html>
- AWS IAM Identity Center: permission sets. <https://docs.aws.amazon.com/singlesignon/latest/userguide/permissionsetsconcept.html>
- Terraform AWS provider 6.74.0, `aws_organizations_account` (`close_on_deletion`).
  <https://github.com/hashicorp/terraform-provider-aws/blob/v6.74.0/website/docs/r/organizations_account.html.markdown>
- AWS CloudTrail: creating a trail for an organization. <https://docs.aws.amazon.com/awscloudtrail/latest/userguide/creating-trail-organization.html>
- Lab: `labs/20-cloud/run-d4.sh`, `d4.py`, `tf/org`, runs 3 and 4.
