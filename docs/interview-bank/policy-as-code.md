# Interview bank: Policy as code

Entries for chapters F2 to F4. Eleven entries here plus four worked in
[F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md#interview-section) and five in
[F3](../06-devsecops-supply-chain/03-kyverno-admission.md#interview-section). Answer aloud before opening
each block. Tags use the format `track · level · topic`.

---

### PAC-01 Your Checkov job has been green for a year. Does that mean the Terraform is safe?

`Security, Platform · senior · static analysis limits`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you know what a static scan resolves.

**Strong spoken answer.** It means no rule fired on what Checkov could evaluate. A source scan never
runs Terraform, so it only sees literals, defaults, tfvars it loads and what its evaluator resolves. In
a handbook lab it missed SSH open to the world when the value came from an unnamed var file, an
environment variable, a `dynamic` block or a public module; a plan scan caught all four. I would check
that the job passes the same var files as the plan, check it scans a non-zero number of resources
(a failed module download only logged a warning), and add a plan-JSON scan in the apply job.

**Follow-up chain.**

1. *How would you prove coverage?* A test directory with a failing example per blocking rule.
2. *What else would you check?* Whether the gate can fail at all (severity flags, soft-fail).

**Weak answer and red flags.** "Green means compliant." Not knowing the difference between a source
and a plan scan.

**Chapter:** [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md).

</details>

### PAC-02 CI runs `checkov --hard-fail-on HIGH`. It has never failed. Why might that be?

`Security, DevOps · senior · gates`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Debugging a gate rather than trusting it.

**Strong spoken answer.** Either nothing is wrong, or the gate cannot fire. Checkov's docs say that
with only `--hard-fail-on`, failures that match nothing in it become soft fails. In the handbook lab,
without a platform API key, every built-in failure had severity `None`, so "HIGH" matched nothing and
13 failures, including SSH from anywhere, exited 0. I would look at the JSON output for the severity
field, then switch the gate to an explicit list of check IDs the team agreed are blocking, and add a
known-bad fixture that the gate must fail on.

**Follow-up chain.**

1. *Where do severities come from?* The vendor platform for built-in checks; custom checks can declare one.
2. *How do you stop this regressing?* A CI test that the gate fails on a bad fixture.

**Weak answer and red flags.** Assuming every finding has a severity.

**Chapter:** [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md).

</details>

### PAC-03 How do you handle false positives from an IaC scanner without people learning to ignore it?

`Security, Platform · senior · operations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Running a policy programme, not just a tool.

**Strong spoken answer.** Separate blocking from advisory: a small set of check IDs that are always
wrong blocks, the rest annotate the pull request. Suppressions are inline, next to the resource, with a
reason and an owner; the reason is optional in Checkov, so CI lints for it. A baseline lets an old
codebase adopt the tool, with a burn-down owner so it does not become a permanent skip list. I measure
findings, skips and overrides per rule each month: a rule with a high skip rate is wrong or badly
explained, and I fix the rule rather than the teams.

**Follow-up chain.**

1. *Who owns the blocking set?* Security and platform together, reviewed on data.
2. *What about a second scanner?* Its suppression syntax is separate; govern both or pick one per layer.

**Weak answer and red flags.** "We turn off noisy rules." Global skips without reasons.

**Chapter:** [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md), [F8](../06-devsecops-supply-chain/08-signed-image-admission.md).

</details>

### PAC-04 Scan the Terraform source or the plan?

`DevOps, Platform · senior · plan scanning`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the costs of each, not just "the plan is better".

**Strong spoken answer.** Both, for different jobs. The source scan is fast, needs no credentials and
points at a file and line, so it belongs in the pull request. The plan scan sees resolved values, var
files, environment, `dynamic` blocks and modules, so it is the gate in the protected apply job. The
plan costs an init, providers, modules and sometimes credentials, and the plan JSON holds sensitive
values in plain text, so it is handled as a secret. Skip comments live in the source; Checkov needs
plan enrichment to honour them.

**Follow-up chain.**

1. *What does the plan still not show?* Values known only after apply, console changes, runtime.
2. *Where would Sentinel or OPA in HCP Terraform fit?* Same position, enforced by the platform.

**Weak answer and red flags.** Posting the plan JSON as a PR comment.

**Chapter:** [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md), [E4](../05-iac-cicd-gitops/04-testing-policy-opentofu.md).

</details>

### PAC-05 Checkov, Trivy, Conftest or Sentinel: which would you choose?

`Security, Platform · senior · tooling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Choosing by constraints and evidence.

**Strong spoken answer.** By what I need. Checkov has the largest ready-made library and baselines.
Trivy config gives one tool for images and IaC and, in a lab, resolved cases Checkov missed (a
`dynamic` block, a public module) while missing one Checkov handled (`terraform.tfvars`). Conftest is
for our own rules in Rego, unit-tested with `conftest verify`, and shares a language with Gatekeeper.
Sentinel, OPA or Terraform policy in HCP Terraform only apply if runs happen there, but they cannot be
skipped by the repository. Often: one ready-made scanner advisory in the PR, our blocking rules in
Rego on the plan.

**Follow-up chain.**

1. *What did the lab show about running two scanners?* Different blind spots, double suppression work.
2. *Risk of the scanner itself?* Pin by digest; Trivy's own 2026 release compromise.

**Weak answer and red flags.** A favourite tool with no criteria.

**Chapter:** [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md).

</details>

### PAC-06 You wrote a custom policy and the scan passes. How do you know the policy works?

`Security, Platform · fundamental · policy testing`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Testing policies like code.

**Strong spoken answer.** A policy that never fires looks exactly like a clean codebase, so I first
make it fail on a known-bad example. In F8, a Checkov rule written against `Deployment` matched nothing
because Checkov evaluates pod templates as a synthetic `Pod`; only a failing fixture exposed that. For
Rego I keep unit tests next to the rule (`conftest verify`), including a test that documents a known
gap, such as a kind the rule does not cover. Fixtures run in CI with the rule.

**Follow-up chain.**

1. *What goes in the test set?* Bad, good and edge cases, one per way the mistake can be written.

**Weak answer and red flags.** "It passed, so the code is compliant."

**Chapter:** [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md), [F8](../06-devsecops-supply-chain/08-signed-image-admission.md).

</details>

### PAC-07 We switched a Kyverno policy from Audit to Deny last week. Today an old service went down during node maintenance. Connect the two.

`Platform, SRE · senior · rollout`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing what Deny does to objects that already exist.

**Strong spoken answer.** Background scans never delete or block existing objects, so the service kept
running after the switch. But every new pod goes through admission, including the replacement pods
the ReplicaSet creates. When the drain evicted the old pod, its replacement violated the policy and
was denied, so the service went to zero. A handbook lab reproduced it: the pod was not replaced, with
`FailedCreate` events naming the policy. Short term, an exception with an expiry or a fix to the
workload; long term, Deny only after the reports show zero failures or every failure has an exception.

**Follow-up chain.**

1. *What else was already broken?* Deploys to that service (template updates were denied) and scale-ups.
2. *How would you have caught it?* PolicyReport fail counts as a metric, gating the switch.

**Weak answer and red flags.** "Kyverno doesn't touch running pods, so it can't be Kyverno."

**Chapter:** [F3](../06-devsecops-supply-chain/03-kyverno-admission.md).

</details>

### PAC-08 How would you design PolicyExceptions so they don't become a bypass?

`Security, Platform · senior · exceptions`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Treating exceptions as a security boundary.

**Strong spoken answer.** Exceptions are off by default in Kyverno; I enable them in one namespace,
writable only by the policy owners, so whoever can create one cannot switch policies off for
themselves. Each names the policy, matches narrowly with CEL on namespace and name, carries an owner
and a ticket, and sets `expiresAt`, which in a lab really stopped the exception applying once it
passed. I alert on exceptions created anywhere else: one created in a team namespace was stored with
only a warning and silently ignored, which confuses teams and hides attempts.

**Follow-up chain.**

1. *How do you review them?* Reports show `skip` results naming the exception; count them per policy.

**Weak answer and red flags.** Exceptions in every namespace; no expiry.

**Chapter:** [F3](../06-devsecops-supply-chain/03-kyverno-admission.md).

</details>

### PAC-09 We run Kyverno 1.18 with forty ClusterPolicies. What do you need to know before going to 1.20?

`Platform · senior · migration`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the 2026 policy-type change and its failure mode.

**Strong spoken answer.** Kyverno 1.19 deprecated `ClusterPolicy`, `Policy`, `CleanupPolicy` and the
old `PolicyException`; 1.20 does not execute them. Its upgrade notes say the APIs stay readable and the
Helm chart blocks the upgrade if such objects exist. In a lab, 1.20 refused to create a ClusterPolicy,
and one that already existed reported `policy is not enforced` while a violating pod was admitted. So
the migration comes first: rewrite each rule as a ValidatingPolicy, MutatingPolicy, GeneratingPolicy,
ImageValidatingPolicy or DeletingPolicy in CEL, move exceptions to `policies.kyverno.io/v1`, test with
`kyverno test`, run in Audit next to the old policy, then delete the old objects and upgrade.

**Follow-up chain.**

1. *What breaks in CI?* The 1.20 CLI rejects legacy manifests (F8).
2. *Any logic trap?* A legacy deny condition inverts into a CEL expression that must be true.

**Weak answer and red flags.** "Bump the chart; deprecations are warnings."

**Chapter:** [F3](../06-devsecops-supply-chain/03-kyverno-admission.md), [F8](../06-devsecops-supply-chain/08-signed-image-admission.md).

</details>

### PAC-10 Our Kyverno DeletingPolicy is Ready but nothing gets cleaned up. Debug it.

`Platform, SRE · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing which controller does what, and its permissions.

**Strong spoken answer.** Deletion runs in the cleanup controller on the policy's cron schedule, as that
controller's service account. I check the schedule and the CEL conditions against a real object, then
the controller's log. In a lab the policy looked healthy, empty status message and a fresh
`lastExecutionTime`, but the log said `pods is forbidden`. The fix was a ClusterRole for list and
delete on pods with the label `rbac.kyverno.io/aggregate-to-cleanup-controller: "true"`, which the
controller's role aggregates; the next run deleted the pod. Generation has the same trap: the
background controller could not create Secrets by default.

**Follow-up chain.**

1. *How do you stop this recurring?* Alert on controller errors; test that the policy deletes something.

**Weak answer and red flags.** Rewriting the policy without reading the controller logs.

**Chapter:** [F3](../06-devsecops-supply-chain/03-kyverno-admission.md).

</details>

### PAC-11 What still enforces policy if every Kyverno admission pod is gone?

`Security, Platform · staff · failure modes`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Designing for the policy engine's own failure.

**Strong spoken answer.** Webhook policies need Kyverno. If it crashes with `failurePolicy: Fail`,
matched requests are rejected; if it is scaled down gracefully, it removes its webhooks and requests
are admitted unchecked, as labs in this handbook measured. What keeps working is anything the API
server evaluates itself: ValidatingAdmissionPolicies, including ones Kyverno generates from a
ValidatingPolicy. In the lab such a generated policy kept denying `:latest` with Kyverno at zero
replicas, while a webhook-only policy admitted a pod without the required requests. So rules that must
never fail open go into VAP-compatible policies; mutation, generation and image verification stay on
the webhook, with three replicas, a PDB and alerts on webhook configuration changes.

**Follow-up chain.**

1. *What do you give up with VAP?* Kyverno's pod-controller autogen, mutation, external data.
2. *How do you find what was admitted in the gap?* Background scans and PolicyReports afterwards.

**Weak answer and red flags.** "Kyverno is HA, so it can't be down."

**Chapter:** [F3](../06-devsecops-supply-chain/03-kyverno-admission.md), [F4](../06-devsecops-supply-chain/index.md).

</details>
