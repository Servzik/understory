# Interview bank: Policy as code

Entries for chapters F2 to F4. Six entries here plus four worked in
[F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md#interview-section). Answer aloud before opening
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
