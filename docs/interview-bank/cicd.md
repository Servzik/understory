# CI/CD

Questions on pipeline design, CI engines, secrets and identity in CI, pipeline supply-chain security,
runners, caching and artefacts. Each entry has a spoken answer, a follow-up chain and the weak answer to
avoid. Entries are added with chapters E6 and E7.

---

### CI-01 What makes a CI/CD pipeline trustworthy?

`DevOps, Platform, Security · senior · pipeline design`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you think of CI as the most privileged system you run.

**Strong spoken answer.** Three things: the artefact, the inputs and the credentials. The artefact is
built once per commit, identified by digest, signed with provenance, and that same digest is promoted;
in a lab two builds of one Dockerfile gave different digests, so a rebuild per environment ships
something untested. The inputs are pinned: actions, images and plugins by full SHA or digest (or a
lockfile), because a tag is a movable pointer; in the lab a force-pushed tag changed what every `@v1`
consumer ran. Event data is treated as hostile: a PR title interpolated with `${{ }}` into a `run:` step
executed a command. Provenance is signed and bound to the digest (SLSA; for example
`actions/attest-build-provenance`, verified with `gh attestation verify` at deploy). Changes reach the
pipeline through rulesets: required checks, a merge queue, CODEOWNERS on `.github/workflows/`. The credentials are minimal and short-lived: `permissions: {}` by default,
OIDC roles with tight trust conditions instead of stored keys, secrets only in jobs that need them,
environments with reviewers in front of production.

**Follow-up chain.**

1. *Is masking enough?* No: it replaces known forms only. In act a base64 copy printed in clear; GitHub's
   runner also masks base64, but tj-actions encoded secrets twice to get past it.
2. *How do you know what ran?* Provenance attestations (SLSA), signed by the build system, verified at
   deploy (F8).

**Weak answer and red flags.** "We use a private repository." "Secrets are masked."

**Chapter:** [E6](../05-iac-cicd-gitops/06-cicd-architecture.md).

</details>

### CI-02 A third-party GitHub Action you use was compromised yesterday. What do you do now, and what do you change?

`Security, Platform · staff · incident, supply chain`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Incident response for CI and the controls that limit the blast radius.

**Strong spoken answer.** First, scope: find every workflow that referenced the action and every run in
the compromise window (for `tj-actions/changed-files` the advisory gives 14 to 15 March 2025; CISA asked
for an audit from 12 March 00:00 UTC). Assume every secret and token those jobs could read is exposed: the
payload printed secrets double-encoded into logs, past the masker. Rotate them, revoke cloud sessions, delete or
restrict the affected logs, and search the organisation audit log for pushes, releases or packages made
with the job tokens. Then
pin the action to a known-good full SHA or remove it. Changes: enforce SHA pinning (GitHub's policy since
August 2025) or adopt workflow lockfiles (GA October 2026), allow-list actions, update pins only through
reviewed Dependabot or Renovate PRs, default `permissions: {}`, OIDC instead of stored keys, ephemeral
runners, and egress monitoring or blocking on runners (the advisory credits StepSecurity's Harden-Runner
with the detection). Remember the transitive gap: a SHA pin on an action does not pin what a composite
action pulls by tag inside it; GitHub's lockfile records transitive dependencies.

**Follow-up chain.**

1. *Why did SHA pins protect people?* The attack moved tags; a SHA names content. In a lab a moved tag
   served new code while the SHA pin did not.
2. *Can a SHA be spoofed?* It must come from the action's own repository; GitHub's lockfile checks the
   owner and repository IDs.

**Weak answer and red flags.** "Update to the latest version." "Our secrets were masked."

**Chapter:** [E6](../05-iac-cicd-gitops/06-cicd-architecture.md#a-moved-tag-versus-a-sha-pin-measured-plain-git).

</details>

### CI-03 Walk me through how a GitHub Actions job gets AWS (or GCP) credentials without a stored key.

`DevOps, Platform · senior · OIDC`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** OIDC federation end to end, and where it is weak.

**Strong spoken answer.** The job has `permissions: id-token: write`. It asks the runner's token service for
an OIDC token with an audience; GitHub signs a short-lived JWT whose issuer is
`token.actions.githubusercontent.com` and whose claims describe the run: `aud`, `sub` such as
`repo:ORG/REPO:environment:prod` (for repositories created after 15 July 2026,
`repo:OWNER@OWNER-ID/REPO@REPO-ID:environment:prod`), `job_workflow_ref`, `repository_id`, `repository_owner_id`, `ref`,
`environment`. The job sends it to the cloud's STS (AWS `AssumeRoleWithWebIdentity`, GCP workload identity
federation), which verifies the signature against GitHub's published keys and checks the claims against
the role's trust policy, then returns credentials scoped to that role for a short time. The trust policy
is the security boundary: condition on `sub` (a protected environment or the main branch), the audience,
and IDs rather than names; never only on the organisation, or any repository there can deploy.

**Follow-up chain.**

1. *What about pull requests?* Their `sub` is `repo:ORG/REPO:pull_request` when no environment is used;
   do not grant deploy roles to it.
2. *Reusable workflows?* Check `job_workflow_ref` so only the platform's deploy workflow can assume the role.
3. *Rename attacks?* Repositories created after 15 July 2026, and renamed or transferred ones, use an
   immutable `sub` with IDs; the `sub` template can also be customised with `include_claim_keys`.
4. *Non-cloud targets?* The same JWT with Vault's JWT auth; GitHub App tokens instead of personal access
   tokens.

**Weak answer and red flags.** "We store the access key as a secret and rotate it yearly." "OIDC is secure, so any repo can use the role."

**Chapter:** [E6](../05-iac-cicd-gitops/06-cicd-architecture.md#secrets-and-oidc-in-ci-from-documentation).

</details>

### CI-04 Compare Jenkins and Tekton (or GitHub Actions) for a company moving to Kubernetes.

`Platform · senior · CI engines`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Execution models and their operational cost.

**Strong spoken answer.** Jenkins is a controller with agents: the pipeline's Groovy runs on the controller
(its best-practices guide says so), work runs in `sh` steps on agents, and with the Kubernetes plugin each
agent is a pod. It can do anything through plugins, at the cost of a stateful controller, plugin upgrades
and security exposure. Tekton is Kubernetes-native: CRDs reconciled by a controller, a pod per Task and a
container per step; in a lab each step container ran behind Tekton's entrypoint wrapper, which waits for
the file the previous step posts, and results passed through each step container's termination message
(4 KB per container, per the docs). Each TaskRun took 4 to 7 s beyond its work on a local kind cluster. It brings Kubernetes RBAC, isolation by pod and
Chains for provenance, but you run the cluster and build the UX (Triggers, Pipelines-as-Code). GitHub
Actions or GitLab CI suit teams that want hosted runners next to the code. I would keep Jenkins where it
works, start new pipelines on the hosted or Kubernetes-native engine, and standardise the pipeline
contract (build once, sign, promote by digest) rather than the engine.

**Weak answer and red flags.** "Tekton is just Jenkins on Kubernetes." "Jenkins is dead."

**Chapter:** [E6](../05-iac-cicd-gitops/06-cicd-architecture.md#engines-compared-from-documentation-with-the-lab-where-it-applies).

</details>
