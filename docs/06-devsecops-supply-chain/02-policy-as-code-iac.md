# F2 Policy as code on IaC: Checkov and alternatives

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [F8](08-signed-image-admission.md) section 1 (what Checkov is, skips, baselines, custom
checks); [E4](../05-iac-cicd-gitops/04-testing-policy-opentofu.md) (policy on the plan with conftest).

**Progress**

- [ ] I can say what a static scan of Terraform source can and cannot resolve, with examples
- [ ] I can choose between a source scan and a plan scan, and say what each costs
- [ ] I can gate a pipeline on a curated set of checks without the gate silently doing nothing
- [ ] I can manage suppressions so that each one is a reviewable decision
- [ ] I can compare Checkov, Trivy config, Conftest/OPA and HCP Terraform policies

## Why this exists

F8 used Checkov as one link in the chain and found the honest summary: useful, noisy and incomplete.
This chapter asks the questions interviews ask next. *What can a static scan not know?* *How do you
keep false positives from training people to ignore the tool?* *Do you scan the code or the plan?*
The lab answers the first with eleven ways to write the same mistake, SSH open to the world, and
checks which of them each tool notices.

## Mental model

```text
 source scan (HCL)   fast, no credentials, runs on every push
                     sees: literals, defaults, terraform.tfvars, locals, local modules
                     misses: values supplied at plan time, and whatever the scanner cannot evaluate
 plan scan (JSON)    slower, needs init and a plan (providers, modules, maybe credentials)
                     sees: what Terraform will actually do, after every input is resolved
                     cost: the plan JSON holds secrets in plain text; skip comments need extra flags
 neither sees        changes made outside code, runtime behaviour, the effective result of IAM + SCPs
 the gate            exit code = the policy; a gate that cannot fail is not a gate
```

## How it actually works

### What the scanner resolves (measured)

A source scan never runs Terraform. Checkov parses HCL, evaluates variables and locals it can work
out statically, loads local modules, and builds a graph of resources (F8, section 1). Trivy's
Terraform scanner does the same job with its own evaluator. What each can resolve is a property of
the tool's evaluator, not of Terraform, so the lab measured it.

**The lab.** Eleven directories under `labs/06-supply-chain/f2/cases/` each open port 22 to
`0.0.0.0/0` in a different way. Each was scanned by Checkov 3.4.5 (rule `CKV_AWS_24`) and by Trivy
0.76.2 (rule `AWS-0107`) on the source, and the ones Checkov missed were then planned offline with
Terraform 1.17.1 and AWS provider 6.74.0 and scanned as plan JSON. Run on 2026-12-02: five runs, of
which runs 2 and 3 stopped on network resets (which raised the script's retry limits) and runs 1, 4
and 5 gave identical results.

| Case: how 0.0.0.0/0 reaches port 22 | Checkov, source | Trivy, source | Checkov, plan JSON |
|---|---|---|---|
| 01 Literal in the resource | caught | caught | |
| 02 Variable default | caught | caught | |
| 03 Variable set in `terraform.tfvars` | caught | **missed** | |
| 04 Variable set in `prod.tfvars`, no flag | missed | missed | |
| 04 ... with `--var-file` / `--tf-vars` | caught | caught | caught (`-var-file`) |
| 05 Only in `TF_VAR_ssh_cidr`, set in the scanner's environment | caught on Linux, **missed on Windows** | caught | caught |
| 06 Local module (`./sg`) with the CIDR as an input | caught | caught | |
| 07 Conditional local (`var.env == "prod" ? ... : "0.0.0.0/0"`, default `dev`) | caught | caught | |
| 08 `dynamic "ingress"` block over a list variable | **missed** | caught | caught |
| 09 Separate `aws_vpc_security_group_ingress_rule` resource | caught | caught | |
| 10 Public registry module, not downloaded | missed (0 resources) | caught (Trivy downloaded it) | |
| 10 ... with `--download-external-modules true` | **missed** (26 resources) | | caught |
| 11 `#checkov:skip=CKV_AWS_24` with no reason | skipped | caught (another tool's comment) | |

What the table teaches:

1. **Each tool has its own blind spots, and they differ.** Checkov missed the `dynamic` block and
   the registry module; Trivy missed `terraform.tfvars`, which Checkov loaded. Neither result is guessable from the documentation; you find it by testing your own
   patterns.
2. **Var files not named on the command line are invisible to both.** CI usually passes
   `-var-file=prod.tfvars` to `terraform plan`. The scanner needs the same flag, or it scans
   different inputs than the plan uses.
3. **Public modules defeat value tracking.** With the module downloaded, Checkov evaluated 26
   resources and still passed: the module builds its rules with `count` over a lookup in a map of
   named rules (`ssh-tcp`), which Checkov did not resolve. The plan scan flagged
   `module.ssh.module.sg.aws_security_group_rule.ingress_rules[0]`.
4. **A failed module download looks like a pass.** In the first full run, 7 of 8 Checkov download
   attempts returned 0 resources and so no finding; in the second, all 8 did. A debug-level run
   showed the cause, a connection reset logged at `WARNING`. Nothing in the normal output says
   "module not scanned". A gate must check that it scanned what it was meant to scan, for example
   that the resource count is not zero.
5. **The plan resolved every case the source scan missed.** That is the argument for plan scans,
   and E4 measured the same for a value that only the `terraform` command was given.
6. **The same scanner can answer differently on another system.** Checkov reads `TF_VAR_ssh_cidr` from its
   environment and looks up `ssh_cidr` by its exact name. Python on Windows upper-cases environment variable
   names, so Checkov looked for `SSH_CIDR` there and passed the open rule; on Ubuntu, the same version caught it
   (both measured, Checkov 3.4.5, 2026-12-20). An earlier version of this page, measured only on Windows, called
   this a blind spot of Checkov. Test a gate on the system where it will run.

### Source scan or plan scan (measured and documentation)

| | Source (HCL) scan | Plan JSON scan |
|---|---|---|
| Runs | on every push, in seconds, no credentials | after `init` and `plan`: providers, modules, and credentials for any data source |
| Sees | literals and whatever the evaluator resolves | the planned values, including var files, environment, `dynamic`, `count`, modules |
| Misses | the lab's cases 04, 05, 08, 10 for Checkov | values unknown until apply (IDs, ARNs); Trivy's docs say the plan omits some references made through `count` and `each` |
| Skip comments | read from the `.tf` files | not in the plan; Checkov's docs say `--repo-root-for-plan-enrichment` maps results back to the files and honours their skip comments |
| Risk | none beyond the repository | the plan JSON contains sensitive values in plain text (E2 measured a password); Checkov's docs advise scanning it only in a secured pipeline |
| Feedback | file and line | resource address; less useful in a code review without enrichment |

Practice: run both. The source scan gives fast, line-level feedback in the pull request; the plan
scan, in the same protected job that will apply, is the gate.

### Gates: exit codes and severities (measured)

Checkov exits 1 if any check fails and was not skipped. Its docs describe `--soft-fail-on` and
`--hard-fail-on` with check IDs or severities, and say that when only `--hard-fail-on` is given, any
failure that matches nothing in it becomes a soft fail. The lab found what that means without a
Prisma Cloud API key:

| Command (on F8's inputs) | Exit |
|---|---|
| `checkov -d iac/terraform` (13 failed checks) | 1 |
| ... `--hard-fail-on HIGH` | **0** |
| ... `--soft-fail-on LOW` | 1 |
| ... `--hard-fail-on HIGH,CKV_AWS_24` | 1 |
| `checkov -f deployment.yaml` built-in checks only, 20 failed, `--hard-fail-on HIGH` | **0** |
| ... plus the custom check `CKV2_SHOP_1`, which declares `severity: HIGH` | 1 |

All 13 Terraform failures, SSH open to the world among them, were reported with severity `None`.
A gate written as "fail on HIGH" therefore passed everything. The documentation says the platform
supplies enforcement rules with an API key; without one, only custom checks carried a severity in
this run. **Gate on an explicit list of check IDs** that the team has agreed are blocking, and keep
the rest advisory (SARIF annotations in the pull request).

### Suppressions that stay decisions (measured)

Checkov's docs call the suppression comment's reason optional. The lab confirmed it: case 11's
`#checkov:skip=CKV_AWS_24` with no reason produced a `SKIPPED` result with "No comment provided" and
no failure. If reasons matter, CI must demand them. The lab's lint does that with `grep`:

```bash
--8<-- "labs/06-supply-chain/f2/lint-skips.sh"
```

It failed on case 11 and passed on F8's justified skips in `iac/terraform-skip/`. Two more
measured details: Trivy does not read Checkov's comments (case 11 still failed in Trivy), so two
scanners mean two suppression syntaxes to govern; and a baseline (F8) accepts every existing finding
at once, which is right for adoption but must be burned down, or it becomes a permanent skip list.

### The same rule in Rego (measured)

Checkov's built-in rules missed F8's `hostPath: /` and `ARG API_TOKEN`; F8 closed both with custom
checks. Trivy 0.76.2's built-in rules reported both on the same files: `KSV-0023 hostPath volumes
mounted` and `DS-0031 Secrets passed via build-args or envs or copied secret files`. Conftest sees the
raw YAML, so the rule must find the pod spec itself, which also makes its gaps explicit:

```rego
--8<-- "labs/06-supply-chain/f2/rego/workloads.rego"
```

`conftest verify` ran five unit tests, all passing, and one of them pins down a gap on purpose: a
kind the rule does not know, such as an Argo `Rollout`, is allowed. `conftest test` then failed the
Deployment with `Deployment/cart mounts hostPath "/" (volume "host")`.

### The alternatives (documentation, plus the measurements above)

| Tool | Rules in | Input | Strength | Watch out for |
|---|---|---|---|---|
| Checkov | Python, YAML | HCL, plan JSON, Kubernetes, Helm, Dockerfiles, CI configs | Large library, graph checks, baselines | Measured blind spots (cases 04, 08, 10); no severities without the platform |
| Trivy `config` | Rego (built-in and custom) | HCL, plan, Kubernetes, Dockerfiles, Helm | Same tool as image scanning; downloaded the public module by default | Missed `terraform.tfvars` here; downloads a checks bundle from the internet; its own 2026 compromise (VERSIONS.md) |
| Conftest / OPA | Rego | Any structured file | Fully general, unit-testable (`conftest verify`), same language as Gatekeeper | You write and maintain every rule |
| HCP Terraform policies | Terraform policy, Sentinel or OPA | The real plan, inside HCP Terraform runs | Runs on every run in the platform; enforcement levels; overrides need permission | Tied to HCP Terraform |

HCP Terraform's documentation says a policy set uses one framework, can target workspaces or
Stacks (Sentinel and OPA only workspaces), and that, depending on the enforcement level, a failed
policy can stop the run, with an override for users who have the permission.

## Hands-on

```bash
bash labs/06-supply-chain/run-f2.sh     # about 5 minutes; Docker, terraform, the repo .venv
```

The script stops on the first result that differs from the table above. Parts: Checkov on the
source; Checkov on the plan (the AWS provider is fetched once over IPv4, checked against
`SHA256SUMS`, and served from a local mirror; fake credentials, plan only, never apply); severity
gates; suppressions; Trivy and Conftest, both pinned by digest. The module download is retried up to
25 times because the authoring machine's network resets connections; each silent failure is
printed.

Exercises:

1. Write a case your team actually uses (a `for_each` over a map, a `locals` merge, a wrapper
   module) and see which tool resolves it.
2. Change the gate to `--hard-fail-on` with three check IDs you would block on, and confirm it fails
   on case 01 and passes on case 11.
3. Add `--repo-root-for-plan-enrichment` to the plan scan of case 11 and check whether the skip
   comment is honoured (the docs say it is; the lab has not measured it).

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Scan is green, plan opens SSH to the world | Value from a var file, a variable the scan job does not have, or a `dynamic` block the source scan cannot resolve | Gate on the plan JSON with the same var files as `plan` |
| A module's resources never appear in the report | Module not downloaded, or download failed with only a warning | `--download-external-modules true`; fail the job if the resource count is zero or lower than expected |
| "Fail on HIGH" never fails | Built-in checks have no severity without the platform | `--hard-fail-on` with explicit check IDs |
| Skips pile up without explanations | Reason is optional | Lint for skips without reasons; owners and a review date in the reason |
| Tool upgrade turns CI red | New checks added | Pin the scanner version; upgrade in a pull request with a fresh baseline diff |
| Plan scan leaks a password into CI logs or artefacts | Plan JSON holds sensitive values | Protected job, short artefact retention, no plan in pull request comments |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Source scan only | Fast, no credentials, line-level feedback | Measured blind spots |
| Plan scan only | Real values | Slower, needs credentials, secret-bearing artefact, worse review feedback |
| Two scanners (Checkov + Trivy) | Their blind spots differed in the lab | Two rule sets, two suppression syntaxes, double noise |
| Conftest for org rules | Exactly your rules, unit-tested | Everything is yours to write |
| Platform policy (HCP Terraform) | Cannot be skipped by the repo | Vendor lock-in; only for runs in the platform |

## Production and senior notes

- **Curate the blocking set.** A dozen check IDs the organisation agrees are always wrong (public
  buckets, SSH or RDP from anywhere, unencrypted databases, wildcard IAM) block; everything else is
  advisory. Review the set quarterly with the false-positive data.
- **Measure noise.** Count findings, skips and overrides per repository per month. A rising skip rate
  means a rule is wrong or a team has given up; both need a conversation.
- **Test the rules, not only the code.** Each blocking rule gets a failing example in a test
  directory, as the lab's cases do; a rule that never fires looks exactly like a clean codebase
  (F8's synthetic-`Pod` finding).
- **Pin the scanner** by version and, for containers, by digest. A scanner runs with your source
  and sometimes your credentials.
- **Static scanning is one layer.** Admission (F3), account guardrails such as SCPs (practice), and
  drift detection catch what code review cannot.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The scanner evaluates Terraform like Terraform does." | Each has its own evaluator; the lab found four patterns Checkov did not resolve and one Trivy did not. |
| "`--hard-fail-on HIGH` blocks high-severity findings." | Without severities on the results it blocked nothing (measured). |
| "A green scan means the module is fine." | A failed module download only logged a warning; the module was not scanned. |
| "Scan the plan and you are done." | The plan has no runtime behaviour, no console changes, and it is a secret-bearing file. |

## Interview section

### Say it out loud (about 60 seconds)

> A static scan reads code without running Terraform, so it only knows what its own evaluator can
> resolve. In a lab with eleven ways to open SSH to the world, Checkov missed a dynamic block, an
> unnamed var file and a public module; Trivy missed terraform.tfvars; a
> plan scan caught everything the source scan missed. So I scan the source for fast feedback in the
> pull request and gate on the plan JSON in the protected apply job, with the same var files. I gate
> on a curated list of check IDs, because without the vendor platform the built-in checks had no
> severity and "fail on HIGH" passed everything. Suppressions need a reason, enforced by CI, and I
> track skip rates. Admission control and account guardrails still sit behind it.

### Fundamental

**Q1. What can a static IaC scan not know?** Values supplied at plan time (var files it was not
given, `-var` flags, variables set only in the job that runs Terraform), anything its evaluator cannot resolve (in the lab: `dynamic` blocks
and a public module's lookups for Checkov), values only known after apply, changes made outside
code, and runtime behaviour.

**Q2. How does an inline suppression work, and what is wrong with a bare one?** A comment in the
resource names the check and, optionally, a reason; the check is reported as skipped. A bare skip
records no decision; Checkov accepted one with "No comment provided". Require reasons in CI.

### Senior

**Q3. Plan scan or source scan?** Both: the source scan in the pull request for line-level feedback,
the plan scan in the apply job as the gate, because the plan resolves inputs the source scan cannot.
Handle the plan JSON as a secret, and enrich it with the source if you need skip comments.

### Staff

**Q4. Roll out IaC policy to 300 repositories without teaching people to ignore it.** Start
advisory with SARIF annotations; measure findings per rule; agree a small blocking set by ID with a
failing test per rule; baseline existing findings with a burn-down owner; require reasons on skips
and report skip rates; pin scanner versions and upgrade through a pull request; put the
non-negotiable rules where repositories cannot skip them (platform policy or the apply pipeline);
keep admission control and cloud guardrails behind it.

## One-screen cheat sheet

| | |
|---|---|
| Source scan | fast, no credentials; blind to unnamed var files, values only the Terraform job has, and what the evaluator cannot resolve |
| Plan scan | `terraform show -json plan > plan.json`; `checkov -f plan.json --framework terraform_plan`; secret-bearing |
| Var files | `checkov -d . --var-file prod.tfvars`; `trivy config --tf-vars prod.tfvars .` |
| Modules | `--download-external-modules true`; check the resource count, a failed download only warns |
| Gate | `--hard-fail-on CKV_AWS_24,...` (IDs); severities were `None` without the platform |
| Skips | `#checkov:skip=ID:reason`; reason optional, so lint for it |
| Rego | `conftest verify -p policy` for unit tests; `conftest test -p policy file.yaml` |

## Self-check

1. Checkov passes a directory that opens SSH through a `dynamic` block. What do you change?
2. Your CI runs `checkov --hard-fail-on HIGH` and has never failed. What do you suspect?
3. Why can a public-module scan be green even with `--download-external-modules true`?

<details markdown="1"><summary>Answers</summary>

1. Scan the plan JSON (it flagged the `dynamic` case), or add a second scanner that resolves it
   (Trivy did here), and add the case to the rule's tests.
2. The failed checks carry no severity (measured without an API key), so nothing matched HIGH. Gate
   on explicit check IDs.
3. The download can fail with only a log warning (0 resources), or the module's values can be beyond
   the evaluator (the lab's module built its rules from a lookup). Check the resource count and scan
   the plan.

</details>

## Sources

- Checkov docs: hard and soft fail. <https://www.checkov.io/2.Basics/Hard%20and%20soft%20fail.html>;
  suppressing and skipping. <https://www.checkov.io/2.Basics/Suppressing%20and%20Skipping%20Policies.html>;
  Terraform scanning (external modules). <https://www.checkov.io/7.Scan%20Examples/Terraform.html>;
  Terraform plan scanning (enrichment, deep analysis). <https://www.checkov.io/7.Scan%20Examples/Terraform%20Plan%20Scanning.html>;
  YAML and Python custom policies. <https://www.checkov.io/3.Custom%20Policies/YAML%20Custom%20Policies.html>
- Trivy docs: misconfiguration scanning. <https://trivy.dev/latest/docs/scanner/misconfiguration/>;
  Terraform coverage (tf-vars, downloaded modules, plan JSON limits). <https://trivy.dev/latest/docs/coverage/iac/terraform/>
- Conftest. <https://www.conftest.dev/>
- HCP Terraform: policy enforcement overview. <https://developer.hashicorp.com/terraform/cloud-docs/policy-enforcement>;
  Sentinel, policy as code. <https://developer.hashicorp.com/sentinel/docs/concepts/policy-as-code>
- Handbook lab: `labs/06-supply-chain/run-f2.sh` (Checkov 3.4.5, Trivy 0.76.2, Conftest 0.71.1,
  Terraform 1.17.1, AWS provider 6.74.0; 2026-12-02).
