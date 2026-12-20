# E4 Testing, policy and the OpenTofu split

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-22
**Prerequisites:** [E1](01-terraform-core.md) (plan, unknown values, exit codes), [E2](02-state.md)
(state, encryption mentioned), [E3](03-modules-environments.md) (modules and their contracts).

**Progress**

- [ ] I can say what each layer tests (fmt, validate, conditions, mocked tests, real tests, policy) and what it cannot see
- [ ] I can write a `terraform test` file with plan and apply runs, `expect_failures` and a mock provider
- [ ] I can put policy on the plan, and say why a static scan, a careless rule and a missing plugin each let things through
- [ ] I can explain the licence change, what OpenTofu is, and what actually differs on the same code
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Infrastructure code fails in production in ways that unit tests of ordinary code do not prepare you for:
the bug is often a value that is only known after apply, a resource that gets replaced instead of updated,
or a change that is legal but forbidden by the organisation. So "how do you test Terraform?" is really
three questions: what can be checked without touching anything, what needs real infrastructure, and where
the organisation's rules are enforced. Interviewers also ask "Terraform or OpenTofu?" because in 2023 the
licence changed and the tool forked; a good answer is about what differs on your code, not about loyalty.
This chapter measures each layer on one small configuration, with both tools.

## Mental model

```text
 cheapest, sees least                                              dearest, sees most
 fmt -check ── validate ── conditions in plan ── terraform test ── terraform test ── policy on ── apply
 (layout)      (syntax,     (validation,        (mock provider:    (real provider:  the plan       (reality)
               types, no     preconditions;      fast, no API,      real IDs, real   JSON (what
               provider,     check blocks are    invented values)   failures, real   will change,
               no values)    only warnings)                         cleanup to fail) unknowns blank)

 policy  = rules about a plan, owned by someone other than the author: conftest/OPA, Checkov,
           Sentinel or Terraform Policy in HCP Terraform; a static scan of .tf files sees defaults,
           not the values CI passes
 OpenTofu = the MPL-licensed fork of Terraform's 1.5 line (2023), now a CNCF project; same language and
           providers, its own registry, extra features (state encryption, -exclude, .tofu files),
           and a test framework that is similar but not identical
```

## How it actually works

### The lab

The lab script ([lab page](../labs/terraform.md), `run-e4.sh`) uses the E1 setup: Terraform 1.17.1 in the
`hashicorp/terraform` image with the Docker socket mounted, a `docker_volume` and a `docker_container` as
real objects. It adds OpenTofu 1.13.9 (`ghcr.io/opentofu/opentofu`), conftest 0.71.1 (OPA 1.21.1) and
Checkov 3.4.5. One configuration has a validated `name`, an `env` (dev or prod), a `privileged` flag, a
precondition (no privileged containers in prod), a postcondition (the container is on the bridge network)
and a `check` block that reads a network. Figures are from runs 7 and 8 of the published script, which
passed 12 of 12 checks each (runs 1 to 6 were of earlier versions; a review after run 5 added controls; the
lab page lists what each taught). Every result is for these versions and the Docker provider on a local
daemon; cloud providers and APIs behave differently where noted.

### Without a provider or state: fmt and validate (measured)

| Command | Result |
|---|---|
| `fmt -check -diff` on a badly indented file | exit 3 (the documentation promises only non-zero), the diff printed; exit 0 on the lab configuration |
| `validate`, no value for the required `name` | exit 0, `Success! The configuration is valid.` |
| `validate -var name=web-1` (breaks the validation rule) | exit 0: the flag was accepted, the rule not evaluated |
| `validate` with the provider pointed at a socket that does not exist | exit 0 |
| `plan` with that socket | exit 0, `Plan: 2 to add`, one warning from the check block's data source |
| `apply` with that socket | exit 1, `Error: failed to create Docker client` |
| `validate` with `privilegd = ...` | exit 1, `Unsupported argument` |

`validate` checks the configuration against the provider schemas: syntax, references, types, argument
names. Its help in 1.17.1 says it does this without remote state or provider APIs and regardless of any
provided variables; it accepts `-var` and `-var-file` (and validates test files unless `-no-tests`), but in
the lab a value that broke a validation rule still passed. That is why it needs no credentials and runs
anywhere, and why it caught the misspelt argument and nothing about values. The plan with an unreachable
Docker daemon is a detail of this provider: it did not contact the daemon to plan new resources, so only
the check block's read complained, as a warning. With existing state the refresh would presumably have
failed (not run), and many cloud providers check credentials when they are configured, so do not
generalise either way: "plan passed" is not proof that credentials work.

### terraform test with a mocked provider (measured)

`terraform test` (Terraform 1.6 and later) runs `*.tftest.hcl` files. Each file has `run` blocks, executed
in order by default; `command = plan` or `apply` (the default is apply); `assert` blocks with a
`condition` and `error_message`; `variables`; and `expect_failures`, which passes the run when the listed
checkable objects (variables, resources, outputs, check blocks) fail their custom conditions. Runs against
the main configuration share one state per file; a run with a `module` block (for example
`source = "./examples/basic"`) gets its own state unless `state_key` makes runs share one. `parallel = true`
(on the `test` block or a run) lets independent runs with separate states run at once; the `-parallelism`
flag limits operations inside a run, not runs.
`mock_provider` (1.7 and later) replaces a provider with one that returns the schema and invents values for
computed attributes; `mock_data`, `mock_resource` and `override_resource`/`override_data`/`override_module`
pin values. At the end of each file, Terraform destroys what that file created, in reverse run order.

The lab's `unit.tftest.hcl` mocks the Docker provider and passed 4 runs with no Docker calls: 1.78 to 1.79 s of wall clock, most of it starting the Terraform container and the provider; the
JUnit report timed the runs themselves at 0.010 to 0.029 s each, 0.07 s in total.
An excerpt (the file also sets `variables { name = "e4-unit" }` and has a plain plan run):

```hcl
mock_provider "docker" {
  mock_data "docker_network" {
    defaults = { driver = "bridge" }   # without this, the check block saw a random string
  }
}

run "bad_name_rejected" {
  command = plan
  variables { name = "web-1" }
  expect_failures = [var.name]         # the validation rule must fail
}

run "prod_privileged_rejected" {
  command = plan
  variables {
    env        = "prod"
    privileged = true
  }
  expect_failures = [docker_container.app]   # the precondition must fail
}

run "mock_apply" {
  command = apply
  override_resource {
    target = docker_container.app
    values = { network_data = [{ network_name = "bridge" }] }
  }
  assert {
    condition     = length(docker_container.app.id) == 8   # a mock ID, not a Docker ID
    error_message = "the mocked id is not 8 characters"
  }
}
```

What the other test files showed:

- **A failed assertion is not fatal; an error is.** In `failing.tftest.hcl` a wrong assertion failed its
  run (`Test assertion failed`, with an actual/expected diff) and the next run still ran and passed. An
  assertion on `docker_container.app.id` in a `plan` run failed with `Unknown condition value` (the ID is
  known after apply), and the run after it was `skip`ped.
- **Mocks invent values that real providers never return.** Without `mock_data`, the data source's
  `driver` was a random 8-character string, different in every run (`t1mkar5h`, `ewv7tjfb`), and the `check` block that is only a
  warning in plan made the test fail with `Check block assertion failed`. A mocked container's
  `network_data` was an empty list, so the postcondition `self.network_data[0]` raised `Invalid index`
  until an `override_resource` supplied it (documentation: unset computed strings get random values,
  collections are empty).
- `-junit-xml=unit.xml` wrote 4 `<testcase>` elements, one per run, with their times, for CI test reports.

Mocked tests prove your logic (names, conditionals, validation, preconditions, `for_each` shapes) quickly
and without credentials. They prove nothing about the provider or the API: a wrong attribute value that
the real API would reject passes happily.

### terraform test against real Docker, and a teardown that fails (measured)

`integration.tftest.hcl` has no mock: one `apply` run asserts a 64-character Docker ID and the bridge
network, and a `plan` run checks the same container is still there (`run.creates_real_container.container_id`).
It passed: 5.7 to 7.0 s of wall clock, and the JUnit report timed its two runs at 0.29 to 1.18 s each, 1.46 s in
total, against 0.07 s for the four mocked runs. A watcher saw `e4-int` during the run and nothing afterwards: the test created real
objects and destroyed them. Against a cloud API the same two runs would take minutes, and cost money.

Then the lab ran the same file while another container held the test's volume:

```text
tests/integration.tftest.hcl... tearing down
Terraform encountered an error destroying resources created while executing
tests/integration.tftest.hcl/creates_real_container.

Error: timeout while waiting for state to become 'removed' (last state: 'in_use', timeout: 30s)

Terraform left the following resources in state after executing
tests/integration.tftest.hcl/creates_real_container, and they need to be
cleaned up manually:
  - docker_volume.data
tests/integration.tftest.hcl... fail

Failure! 2 passed, 0 failed.
```

Every assertion passed and the command still exited 1, which is right: leaked infrastructure is a failure.
Terraform saved the leftover state as `.terraform/test/<random>.tfstate`; after the blocker was removed,
`terraform destroy -state=.terraform/test/<file>.tfstate` destroyed the volume (`Resources: 1 destroyed`).
In CI that file is on a runner that is about to be thrown away, so integration tests need their own
account or project, names that identify the run, and a sweeper that deletes by tag or label.
Terraform 1.17's changelog lists an experimental `terraform test cleanup` command (and `skip_cleanup`,
`backend` blocks in runs) available only in alpha builds; in 1.17.1, `terraform test cleanup` is not a
subcommand.

### Conditions and check blocks in a normal plan (measured)

| Plan | Exit (`-detailed-exitcode` where shown) | Output |
|---|---|---|
| `env=prod privileged=true` | 1 | `Error: Resource precondition failed: Privileged containers are not allowed in prod` |
| check against the `host` network | 2 | `Plan: 2 to add`; `Warning: Check block assertion failed`, `driver is "host"` |
| check against a network that does not exist | 2 | `Plan: 2 to add`; `Warning: Could not find docker network ...` |
| after an apply, nothing changed | **2** | `Plan: 0 to add, 0 to change, 0 to destroy.`; the check's data source `will be read during apply` |
| control: same configuration without the check block | 0 | `No changes.` |

Variable validation and preconditions stop the plan; postconditions stop dependent work after a resource is
planned or applied; `check` blocks (1.5 and later) only warn, and run last. That makes checks good for
"is the endpoint healthy?" assertions that should not block a change, and useless as a gate. The last two
rows are a trap for drift detection: in Terraform 1.17.1 a `check` with a nested data source made
`-detailed-exitcode` return 2 ("changes present") on every plan even when nothing would change, and
OpenTofu 1.13.9 did the same on the shared state below. A nightly drift job that alerts on exit 2 alerts
forever. Count resource changes in the plan JSON instead (or use `plan -refresh-only`, or HCP Terraform's
health assessments, which are built for drift), or keep such checks out of roots that drift jobs watch.

### Policy on the plan: conftest, Checkov and Terraform Policy (measured)

Policy as code answers a different question from tests: not "does this module do what its author meant?"
but "is this change allowed here?", written by a platform or security team and applied to every plan. The
input is `terraform show -json plan.tfplan`: `resource_changes[]` with `address`, `type`,
`change.actions` (`["create"]`, `["update"]`, `["delete"]`, `["no-op"]`, `["read"]` for data sources, and for
a replacement `["delete","create"]`, or `["create","delete"]` with `create_before_destroy`), `change.after`,
and `change.after_unknown` for values not known until apply. Sensitive values are in `before` and `after`
in plain text, masked only by `after_sensitive` (E2 measured a password there), so the plan JSON is a
secret artefact. The lab's conftest policy (Rego v1):

```rego
package main

import rego.v1

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "docker_container"
	rc.change.after.privileged == true
	msg := sprintf("%s: privileged containers are not allowed", [rc.address])
}

deny contains msg if {
	input.variables.env.value == "prod"
	some rc in input.resource_changes
	"delete" in rc.change.actions
	msg := sprintf("%s: the plan deletes a resource in prod", [rc.address])
}
```

| Input | Result |
|---|---|
| ordinary plan | conftest exit 0, `3 tests, 3 passed` |
| `TF_VAR_privileged=true`, new root | exit 1, `docker_container.app: privileged containers are not allowed` |
| destroy plan in prod | exit 1, both resources denied |
| the privileged change to an existing container, actions `['delete', 'create']` | exit 1 |
| the same replacement, with a rule that skips anything containing `delete` | **exit 0**, `1 test, 1 passed` |
| Checkov static scan of the directory, not given the value, custom check | **exit 0**, `Passed checks: 1, Failed checks: 0` |
| the same static scan with `TF_VAR_privileged=true` in its environment | Linux: exit 1; Windows: **exit 0** (see below) |
| the same static scan with `--var-file` (`privileged = true`) | exit 1, `Passed checks: 0, Failed checks: 1` |
| the same static scan of a copy whose default is `true` | exit 1, `Passed checks: 0, Failed checks: 1` |
| Checkov on the privileged plan JSON, same check | exit 1, `Passed checks: 0, Failed checks: 1` |
| Checkov built-in checks on the plan | `passed 0 failed 0 resource_count 0` |
| two Rego rules on `hostname`, unknown at plan: "present and equal to a bad value", "missing" | exit 1: only the "missing" rule fired |
| `terraform plan -policies=DIR`, privileged, no `tfpolicy` plugin installed | **exit 0**, `Error: Failed to connect to policy engine`, `Plan: 2 to add` |
| `terraform plan -policies=` a directory that does not exist | exit 1, `Error: Invalid policy path` |

Four lessons, each measured:

1. **Scan the plan, not only the files.** The static scan evaluated the default, a `--var-file` and, on
   Linux, `TF_VAR_privileged` in its own environment. A value given only to the `terraform` command, through
   `-var` or another job's environment, existed only in the plan. On Windows the scan also missed the variable in
   its own environment, because Python there upper-cases environment variable names and Checkov looks them up
   exactly ([F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md) has the details). Static scanning is still useful in the editor and for modules, before there is a plan.
2. **Replacements are deletes and creates.** A rule written to "ignore resources being deleted" also
   ignored a replacement and let a privileged container through. Test policies against create, update,
   replace (both orders) and delete plans; `conftest verify` runs unit tests for Rego policies.
3. **Unknown values are missing, and the rule's shape decides.** In the plan JSON the container had 18
   attributes in `after_unknown`; `id` was one of them and absent from `after`. Of two rules on the
   unknown `hostname`, "present and bad" stayed silent and "missing" fired. So a rule can silently pass,
   or deny every new resource; check `after_unknown` explicitly and decide per rule what unknown means.
4. **Know how your gate fails.** Terraform Policy became generally available in Terraform 1.17.0
   (`-policies` on `plan`, `apply` and `query`, per the changelog). Its documentation describes
   `.policy.hcl` files with `resource_policy` blocks and enforcement levels, a separate `tfpolicy` tool,
   and enforcement in HCP Terraform. Without the `tfpolicy-plugin` binary on `PATH`, Terraform 1.17.1
   printed an error, planned the privileged container anyway and exited 0: a CI gate that checks only the
   exit code would have passed. The lab did not install the plugin, so it did not measure an enforced
   Terraform Policy. In CI, fail the job on that error line or require a positive count of policy results
   (a suggestion, not tested). Its `resource_policy` runs for `create`, `update` and `no-op` by default
   (documentation); delete rules must set `operations = ["delete"]` and read `prior_attrs`.

Checkov's built-in checks target the major cloud providers and Kubernetes; on this plan they reported
`resource_count 0` (an inference: nothing it knows how to check), so for other providers you write custom
checks, as the lab did in YAML. tflint (provider-aware linting) and Trivy or KICS (static misconfiguration
scans) fill the same slot. Sentinel (HCP Terraform and Terraform Enterprise) and OPA in HCP Terraform run on
the plan in the platform, with advisory and mandatory enforcement levels, which also stops a developer from
skipping the CI step. Roll new rules out as advisory first, and keep a reviewed exception list.

### The licence change and the fork (from documentation)

- **10 August 2023:** HashiCorp announced that future releases of its products would move from MPL 2.0 to
  the Business Source License 1.1. APIs, SDKs and most libraries stayed MPL. The BSL allows production use
  except offering the software, hosted or embedded, in a product that competes with HashiCorp's paid
  offerings; each version converts to MPL 2.0 four years after its release. In Terraform's repository the
  `LICENSE` file is MPL 2.0 at v1.5.7 and the BSL at v1.6.0.
- **August 2023:** the OpenTF manifesto asked HashiCorp to return to an open-source licence by 25 August;
  when it did not, the fork was created and published.
- **20 September 2023:** the Linux Foundation announced the project under the name **OpenTofu** (previously
  OpenTF).
- **10 January 2024:** OpenTofu 1.6.0, the first stable release, with a test framework and its own provider
  and module registry (`registry.opentofu.org`).
- **27 February 2025:** IBM completed its acquisition of HashiCorp.
- **23 April 2025:** OpenTofu was accepted into the CNCF at Sandbox level.

For an end user running Terraform on their own infrastructure, the BSL changed nothing in practice; it
matters to vendors building products on Terraform, and to organisations whose policy requires
OSI-approved licences. The interview answer is that the choice is about features, ecosystem and
governance, not legality, for most companies.

### OpenTofu on the same configuration, tests and state (measured)

| Step | Terraform 1.17.1 | OpenTofu 1.13.9 |
|---|---|---|
| `init` | `registry.terraform.io/kreuzwerker/docker` 4.7.0; lock file 1 `h1:` and 12 `zh:` hashes | same provider, `registry.opentofu.org/kreuzwerker/docker`, `signed, key ID 0DCE698927DAF8EC`; lock file 12 `h1:` and 12 `zh:` |
| the four Terraform test files (`unit` and `integration` pass under Terraform; `failing` and `nomockdata` are built to fail) | 2 files pass | `Failure! 1 passed, 4 failed, 6 skipped.` (runs): both files that pass under Terraform failed |
| a file-level `override_resource` setting only `network_name` | `Success! 1 passed` | `Invalid mock/override field`: the other attributes of the object `are required` |
| a mock string with no `mock_data` | random, 8 characters, different every run | `fT4rd6Tri` (9 characters) in every run |
| a portable test file | `Success! 2 passed` | `Success! 2 passed` |
| plan on the other tool's state (after `init`) | `Plan: 0 to add, 0 to change, 0 to destroy.` | the same, `-detailed-exitcode` 2 (the check block) |
| what apply wrote to the state | `terraform_version` `1.17.1`, provider `registry.terraform.io/...` | `terraform_version` `1.13.9`, provider `registry.opentofu.org/...` |
| `required_version = ">= 1.17.0"` | `init` exit 0 | `init` exit 0: not enforced against OpenTofu's 1.13.9 |

Why the test files failed under OpenTofu (each from its error output):

- **Mock values exist at plan time.** In `plan` runs OpenTofu evaluated the postcondition on the mocked
  container and failed with `self.network_data is empty list of object` (`Invalid index`), where Terraform
  treats mock values as known after apply by default (`override_during = apply`, documentation; Terraform
  1.11 added `override_during = plan`). A separate file showed the override that fixed it for Terraform
  rejected by OpenTofu, which required every attribute of the nested object.
- **Run outputs in assertions.** An `assert` comparing `docker_container.app.id` with
  `run.creates_real_container.container_id` failed to evaluate: `There is no variable named "run".`,
  `There is no variable named "docker_container".` and `There is no managed resource "run"
  "creates_real_container"`. Passing the earlier output through the run's `variables` block worked in both
  tools (OpenTofu's test documentation shows `run.` references in `variables`).
- **`required_version` is not an engine pin across tools.** OpenTofu 1.13.9 initialised a root that
  required Terraform `>= 1.17.0`. Its documentation describes older OpenTofu versions treating that setting
  as an OpenTofu constraint, and recommends a `versions.tofu` file (or, from 1.12, a `language` block) for
  OpenTofu's own constraint. Pin the binary by image tag in CI.

Sharing a state between the tools worked in the lab: each read the other's state and planned no change,
and each rewrote the provider addresses and `terraform_version` to its own. Two practical costs appeared.
The lock file flips: after `tofu init`, Terraform refused to plan (`Inconsistent dependency lock file`)
until `terraform init` rewrote it back. And a state's `terraform_version` stops telling you which binary
wrote it. OpenTofu's migration guide is backup, `tofu init`, a plan that shows no changes, then apply;
rolling back is restoring the backups and running `terraform init`. Use one tool per state, switch
deliberately, and pin which one CI uses.

### OpenTofu state encryption, .tofu files and -exclude (measured)

OpenTofu 1.7 added client-side state and plan encryption. The lab's configuration:

```hcl
terraform {
  encryption {
    key_provider "pbkdf2" "lab" {
      passphrase = var.passphrase          # early evaluation: a variable is allowed here
    }
    method "aes_gcm" "lab" {
      keys = key_provider.pbkdf2.lab
    }
    state {
      method   = method.aes_gcm.lab
      enforced = true
    }
    plan {
      method   = method.aes_gcm.lab
      enforced = true
    }
  }
}
```

- The encrypted state's top-level keys were `encrypted_data`, `encryption_version`, `lineage`, `meta`,
  `serial` (no `resources` or `outputs`); the container's name appeared 0 times. `meta` held the PBKDF2
  parameters in base64: `"iterations":600000,"hash_function":"sha512","key_length":32` and a salt. Serial
  and lineage stay in plain text, presumably so state version checks still work (an inference). In
  production use a KMS or OpenBao key provider rather than a passphrase, and rotate keys through `fallback`
  (documentation).
- A wrong passphrase failed with `cipher: message authentication failed`. Terraform could not even `init`:
  `The state file does not have a "version" attribute`. Encryption is therefore also a one-way door from
  Terraform unless you decrypt first.
- Adding encryption to an existing plaintext state failed (`encountered unencrypted payload without
  unencrypted method configured`) until the configuration had `method "unencrypted" "migrate" {}` as a
  `fallback`, which `init` warned about (`Unencrypted method configured`). The apply then rewrote the
  state and its local backup encrypted (0 occurrences of the name in either). A remote backend's version
  history keeps the old plaintext versions; delete them after migrating (from the encryption documentation's
  advice to back up and plan the migration, and an inference about versioned buckets).
- The `encryption` block lived in `encryption.tofu`. With `x.tf` and `x.tofu` side by side, Terraform's
  output was `who = "x.tf"` and OpenTofu's `who = "x.tofu"`: OpenTofu 1.8 and later read the `.tofu` file
  instead of the `.tf` of the same name, and Terraform ignores `.tofu`. That is how one repository can
  carry OpenTofu-only features without breaking Terraform.
- `tofu plan -exclude=docker_container.app` planned only the volume (`Plan: 1 to add`); Terraform's
  `plan` said `flag provided but not defined: -exclude`.

Features each side has that the other does not, from the release notes (versions where the feature first
appeared): OpenTofu has state and plan encryption (1.7), provider-defined functions and `removed` (1.7;
Terraform has both too), early evaluation of variables in backend and module source blocks and `.tofu`
files (1.8), `-exclude` and `for_each` on provider blocks (1.9), OCI registries for providers and modules
(1.10), and ephemeral resources, write-only attributes and a `lifecycle { enabled = ... }` meta-argument
(1.11). Terraform has ephemeral resources (1.10), write-only attributes (1.11), `terraform query` with list
resources and `action` blocks (1.14), variables in provider requirements and `-minimal-refresh` (1.17),
Terraform Policy, Stacks, and the HCP Terraform integration (`cloud` block, `-cloud-run` tests). Same-named
features can differ in detail, as the test framework did.

## Hands-on

```bash
bash labs/11-terraform/run-e4.sh        # about 5 minutes; needs Docker (and the .venv for Checkov)
KEEP=1 bash labs/11-terraform/run-e4.sh # keep the containers and volumes (the work folder is always kept)
```

Commands the lab ran:

```bash
terraform fmt -check -diff;  terraform validate
terraform test -filter=tests/unit.tftest.hcl -junit-xml=unit.xml
terraform destroy -state=.terraform/test/FILE.tfstate      # after a failed test teardown
terraform plan -detailed-exitcode
terraform plan -out=p.tfplan && terraform show -json p.tfplan > plan.json
conftest test -p policy/rego plan.json
checkov -f plan.json --framework terraform_plan --external-checks-dir policy/checkov -c CKV2_E4_1
terraform plan -policies=DIR
tofu init; tofu test; tofu plan -exclude=ADDRESS
```

Break-it exercises (predict first):

1. Put `assert { condition = docker_container.app.image == "busybox:1.37" }` in a `plan` run with the real
   provider. Does it pass? Now assert on `docker_container.app.ip_address`. What happens, and why?
2. Add `override_during = plan` to the `mock_provider` (Terraform 1.11 and later). Which of the OpenTofu
   differences go away under Terraform?
3. The lab's "missing" rule on `hostname` denied every new container. Rewrite it to deny only when
   `after_unknown.hostname` is false and the value is bad. What does it now say about unknown values?
4. Run `tofu init` in the E3 lab's prod root and commit the lock file. What does the next `terraform plan` in
   CI do?
5. Encrypt a state with OpenTofu, then try `tofu state pull` with the wrong passphrase and with
   `TF_ENCRYPTION` set. Where must the key live for CI to run?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `Unknown condition value` in a test | A `plan` run asserts a value known only after apply | The error names the run and says to use apply or an override | `command = apply`, or assert on inputs; `override_during = plan` with mocks |
| A mocked test fails on a random string | Mocks invent computed values | `driver is "t1mkar5h"` | `mock_data`/`mock_resource` defaults, overrides |
| Test passes, real apply fails | Mocks do not know the API's rules | It worked mocked, failed for real | A real-provider integration test before release |
| Test exits 1 with every run passed | Teardown failed; resources leaked | `need to be cleaned up manually`; `.terraform/test/*.tfstate` | `destroy -state=FILE`; per-run names; a sweeper by tag |
| Later runs `skip` | An error (not an assertion failure) in an earlier run | `skip` after an `Error:` | Fix the error; split independent runs into files |
| Drift job always reports changes | A `check` block's data source is read during apply | Exit 2 with `0 to add, 0 to change, 0 to destroy` | Count resource changes in the plan JSON; `plan -refresh-only`; keep such checks out of watched roots |
| Policy passes a forbidden change | A static scan without the run-time value; a rule skipping deletes; an unknown value | The change in the plan JSON | Scan the plan; test rules on replace and delete plans; decide unknown handling |
| Policy denies every new resource | A rule that treats a missing (unknown) value as bad | The rule fires on create plans only | Check `after_unknown` first |
| Policy gate passes everything | The policy engine did not run | `Failed to connect to policy engine` with exit 0 | Fail the job on that error; check results, not only exit codes |
| Terraform: `Inconsistent dependency lock file` | Someone ran `tofu init` (or the reverse) | Lock entries for `registry.opentofu.org` | One tool per root; pin it in CI |
| Terraform cannot read the state at all | OpenTofu encrypted it | `does not have a "version" attribute` | Use OpenTofu with the key, or decrypt with an `unencrypted` method |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| `validate` + `fmt` in pre-commit | Seconds, no credentials | Sees no values or providers |
| Mocked `terraform test` | Fast logic tests, no account | Invented values; nothing about the API |
| Real-provider `terraform test` | Real IDs, real failures, real cleanup | Minutes, money, leaks to sweep |
| Terratest (Go) | Arbitrary checks after apply (HTTP, SSH, SDK calls) | Go code to maintain; same cost as real tests |
| conftest/OPA on plan JSON | Any rule, any provider, runs in CI | Rego to learn; you own the rules and their gaps |
| Checkov, Trivy, KICS; tflint | Many ready-made cloud checks; provider-aware linting | Mostly cloud providers; static scans miss run-time values |
| Sentinel, OPA or Terraform Policy in HCP Terraform | Enforced by the platform, cannot be skipped in CI | HCP Terraform or Terraform Enterprise |
| Terraform | Vendor support, HCP Terraform, Stacks, Policy, newest provider features first | BSL licence; one vendor's roadmap |
| OpenTofu | MPL licence, CNCF governance, encryption, `-exclude`, `.tofu` | Test and feature details differ; a second registry; less vendor tooling |

## Production concerns

- **Layer the checks by cost.** `fmt`, `validate`, mocked tests and plan-time policy on every pull request;
  real-provider tests for modules before a release, in a dedicated account, with a sweeper.
- **Gate on the plan JSON**, with rules tested against create, update, replace and delete, and an explicit
  rule for unknown values. Make the gate fail on engine errors, not just on deny results.
- **Keep the exit-code contract simple.** `-detailed-exitcode` 2 means "the plan has actions", which
  includes data reads from `check` blocks; drift detection should count resource changes.
- **Pick one engine per root and pin it by image tag in CI.** `required_version` is not enough: OpenTofu
  1.13.9 ignored a Terraform `>= 1.17.0` constraint. Switching is a planned migration with backups and a
  no-change plan, in both directions.
- **Give CI least privilege.** Short-lived OIDC credentials; a read-only role for plan, tests with mocks and
  policy; write roles only for apply and the integration-test account. Treat the plan file and its JSON as
  secrets (sensitive values are in plain text).
- **Test against provider versions too.** A scheduled job that runs `init -upgrade` and the tests catches
  provider changes before a lock-file bump does; constrain `required_providers` and commit the lock file.
- **If you encrypt state, manage the key like the state.** Losing the key loses the state; documentation
  advises a key per state and backups of both.

## Common misconceptions

- **"validate checks my values."** It accepted `-var`, then passed a value that broke a validation rule, and an unreachable provider.
- **"A green test run means nothing leaked."** Exit 1 with `2 passed, 0 failed`: the volume was left behind.
- **"Check blocks are harmless."** One turned every drift plan into exit 2.
- **"Scanning the .tf files is enough."** The static scan passed because nobody gave it the value that `terraform` got; the plan scan caught it.
- **"Skipping deletes in a policy is safe."** A replacement is a delete plus a create; it got through.
- **"The policy gate ran."** Without its plugin, `-policies` printed an error and exited 0.
- **"OpenTofu is a drop-in, so tests port unchanged."** Both Terraform test files that passed under Terraform failed under OpenTofu 1.13.9.
- **"State is state."** Each tool rewrote the provider addresses; an encrypted state was unreadable to Terraform.
- **"required_version pins the tool."** OpenTofu 1.13.9 initialised a root that required Terraform 1.17.

## Interview section

### Say it out loud (about 60 seconds)

> I test infrastructure in layers by cost. fmt and validate on every commit: they need no credentials, but
> validate checks syntax and schemas only, not values. Then terraform test: mocked runs for logic, like
> validation rules and preconditions with expect_failures, which took hundredths of a second per run in a
> lab; and real-provider runs for modules before release, which are slower, cost money and can leak: a
> failed teardown exited 1 with every assertion passing and left a state file to clean up. Policy runs on
> the plan JSON, not only the files: a static scan missed a value that only the terraform command was given. Rules must
> handle replacements and unknown values, and the gate must fail when the engine fails. On OpenTofu: same
> language and providers, and it read Terraform's state with no changes; but tests, the lock file and the
> registry differ, and it adds state encryption. I would choose on features and governance, one tool per
> state.

### Fundamental

**Q1. What can you test in Terraform without applying anything?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Whether you know what each check sees.

**Strong answer.** `fmt -check` for layout; `validate` for syntax, references, types and argument names
against provider schemas, without credentials or state, and without evaluating validation rules (in a lab
it accepted `-var` yet passed a value that broke a rule, passed a provider pointed at a dead socket, and
caught `privilegd`). tflint adds provider-aware checks (invalid instance types and the like). Then `plan`
evaluates variable validation and preconditions with real values (a prod-privileged precondition stopped
the plan with exit 1). `terraform test` with `command = plan` and a mock provider tests logic with no API at
all, including expected failures. Policy on `show -json` checks what will change. What none of these see:
whether the API accepts the values, and anything only known after apply (an assertion on an ID in a plan run
was `Unknown condition value`).

**Follow-ups.** *What does a plan need that validate does not?* Values, state and, to refresh, provider
credentials. *Is a passing plan proof that credentials work?* Not in general: the Docker provider planned
new resources without reaching the daemon, while many cloud providers check credentials on configure.

</details>

**Q2. What do check blocks, preconditions and postconditions each do on failure?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Precision about conditions.

**Strong answer.** Variable validation and preconditions are errors that stop the plan; postconditions are
errors after a resource is planned or applied and stop what depends on it, without undoing it; `check`
blocks (1.5+) only warn and run last, so they suit health assertions that should not block a change. In
`terraform test` a failed check fails the run, and `expect_failures` can expect any of them. A measured
side effect: a check with a nested data source made `plan -detailed-exitcode` return 2 with nothing to
change, because the read is deferred to apply (Terraform 1.17.1; OpenTofu 1.13.9 the same).

</details>

### Senior

**Q3. Design the test strategy for a shared module used by forty teams.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cost, coverage and safety of real tests.

**Strong answer.** The module's contract is its inputs, outputs and conditions, so tests target those.
On every pull request: fmt, validate, a static scan, and mocked `terraform test` files for each input
combination that changes behaviour, validation rules and preconditions with `expect_failures`, and
`for_each` shapes; they run in seconds with no credentials. Before tagging a release: real-provider tests in
a dedicated sandbox account, applying the examples, asserting on real attributes, and plan runs that prove
an upgrade from the previous version plans no replacements (the E3 failure). Real tests leak: in a lab a
held volume made teardown fail, the command exited 1 with every assertion passed and left
`.terraform/test/*.tfstate`. So names include the run ID, everything is tagged, a scheduled sweeper deletes
by tag, and CI uploads the leftover state file as an artefact. Mocks need care: they invent values (a random
`driver`, empty lists), so pin what conditions read. Runs with separate states can use `parallel = true`;
CI gets short-lived OIDC credentials for the sandbox only.

**Follow-ups.** *Terratest or terraform test?* Terraform test for module contracts; Terratest when you
must probe the result (HTTP, SSH, SDK calls). *How do you test an upgrade?* A run whose `module` block
sources the previous release, then a run on the new code sharing its state through `state_key`, asserting
that IDs are unchanged; or check the upgrade plan's JSON for `delete` actions, since `assert` cannot see
planned actions.

</details>

**Q4. Where does policy as code fit in a Terraform pipeline, and how can it fail?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Policy on plans, and its failure modes.

**Strong answer.** After plan, before apply, on `terraform show -json`: authors cannot skip it if the
platform runs it (Sentinel, OPA or Terraform Policy in HCP Terraform), or CI enforces it with conftest or
Checkov and a protected apply. It checks organisational rules (no public buckets, no privileged containers,
no deletes in prod without approval), which tests do not. Measured failure modes: a static scan of the
files passed a privileged container set through the environment, which the plan scan caught; a rule that
skipped deleted resources also skipped a replacement (`["delete","create"]`); unknown values are absent
from `after`, so a "present and bad" rule stayed silent while a "missing" rule denied every new container;
and `terraform plan -policies` without its plugin printed an error and exited 0. So: scan the plan, unit
test the rules (`conftest verify`) on create, update, replace and delete plans, decide what unknown means,
fail the job when the engine errors, and roll out new rules as advisory with a reviewed exception list.

</details>

### Staff

**Q5. Terraform or OpenTofu for a new platform? And how would you migrate an existing estate?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Judgement without tribalism, and migration mechanics.

**Strong answer.** The licence (BSL 1.1 from Terraform v1.6, announced August 2023) matters to vendors and to organisations that
require OSI licences; for internal use it rarely decides. Decide on what you will use: HCP Terraform,
Stacks, Terraform Policy and vendor support point to Terraform; client-side state encryption, `-exclude`,
provider `for_each`, CNCF governance and the MPL point to OpenTofu. On the same code, in a lab, the language
and providers matched and each tool planned no change on the other's state, but both test files that
passed under Terraform failed under OpenTofu (mock values at plan time, run outputs in assertions, stricter
overrides), `required_version` did not stop OpenTofu, the lock file flipped between
registries and broke the other tool's plan until `init`, and an encrypted state was unreadable to
Terraform. Migration: freeze changes, back up states, switch one root at a time, `tofu init`, require a plan
with no changes, apply, then pin the binary in CI and commit the new lock file. First inventory
Terraform-only features (the `cloud` block becomes a backend; Stacks, `action` and `list` blocks have no
OpenTofu equivalent assumed here); keep rollback (restore
backups, `terraform init`) until encryption is turned on, which is the point of no easy return. Port tests
to the common subset first.

**Follow-ups.** *Can both tools share modules?* Yes for the common language; tool-specific features go in
`.tofu` files, which Terraform ignores. *What about `terraform_remote_state` across tools?* Not tested
here; once a producer's state is encrypted, Terraform consumers cannot read it, and OpenTofu consumers need
the key (its encryption block has a `remote_state_data_sources` section for that, from documentation).

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| fmt and validate (measured) | `fmt -check` exit 3 when changes needed (1.17.1); `validate` exit 0 with no values, with `-var` breaking a rule, and with a dead provider; caught a misspelt argument |
| terraform test (measured) | 4 mocked runs 0.07 s by JUnit (1.8 s with the container start); a real container's 2 runs 1.46 s (5.7 to 7.0 s wall clock); failed assertion: next run runs; error: rest skipped; `-junit-xml` one testcase per run |
| Mocks (measured) | Terraform: random 8-character strings, different every run, empty lists, 8-character IDs; OpenTofu: `fT4rd6Tri` every run, values at plan time |
| Teardown failure (measured) | exit 1 with `2 passed, 0 failed`; state left in `.terraform/test/*.tfstate`; `destroy -state=` it |
| Conditions (measured) | precondition: exit 1; check: warning; check with data source: `-detailed-exitcode` 2 with no changes |
| Policy (measured) | static scan missed a value only `terraform` was given (it saw defaults, `--var-file` and its own environment); a skip-deletes rule passed a replacement; 18 unknowns absent from `after`: "present and bad" silent, "missing" fired; `-policies` without plugin: error, exit 0 |
| Licence (documentation) | BSL 1.1 announced 10 August 2023 (BSL from v1.6.0); Linux Foundation announced OpenTofu 20 September 2023; 1.6.0 GA 10 January 2024; IBM bought HashiCorp February 2025; CNCF Sandbox April 2025 |
| OpenTofu (measured) | own registry, 12 h1 hashes; same state read with no changes, addresses and version rewritten; lock file flips; both passing Terraform test files failed; `required_version` not enforced |
| Encryption (measured) | `encrypted_data` + plaintext serial and lineage; PBKDF2 600,000 iterations SHA-512; migrate with an `unencrypted` fallback; Terraform cannot read it |

## Self-check

<details markdown="1"><summary>1. Why did validate pass a value that breaks a validation rule?</summary>

`validate` checks the configuration against schemas without state or provider configuration, and
regardless of variables: it accepted `-var` but did not evaluate the validation rule. Rules run in plan.

</details>

<details markdown="1"><summary>2. A test file reports "2 passed, 0 failed" and exits 1. What happened and what do you do?</summary>

Teardown failed and resources leaked. Read the `need to be cleaned up manually` list, fix the blocker, and
destroy from the state file saved in `.terraform/test/`; in CI, sweep by tag.

</details>

<details markdown="1"><summary>3. Why did a nightly drift job report changes every night with "0 to add, 0 to change, 0 to destroy"?</summary>

A `check` block with a nested data source is read during apply, so the plan has an action and
`-detailed-exitcode` returns 2.

</details>

<details markdown="1"><summary>4. Name three ways a plan-time policy let a forbidden change through in the lab.</summary>

A static scan of the files (only the `terraform` command was given the value); a rule that
skipped deletes (it skipped a replacement); `-policies` without its plugin (error, exit 0). A "present and
bad" rule on an unknown value is a fourth risk: it stayed silent.

</details>

<details markdown="1"><summary>5. What changes in a state file when OpenTofu applies a Terraform state, and why does it matter?</summary>

The provider addresses become `registry.opentofu.org/...` and `terraform_version` the OpenTofu version;
Terraform reads it and rewrites them back. The lock file flips too, so mixing tools breaks each other's
plans until `init`; with encryption, Terraform cannot read the state at all.

</details>

## Sources

- Terraform documentation: tests (run blocks, `expect_failures`, state per file, cleanup order, `parallel`).
  <https://developer.hashicorp.com/terraform/language/tests>
- Terraform documentation: test mocking (mock providers, generated values, `override_during`).
  <https://developer.hashicorp.com/terraform/language/tests/mocking>
- Terraform documentation: validate your configuration (validation, preconditions, postconditions, check
  blocks). <https://developer.hashicorp.com/terraform/language/validate>
- Terraform 1.17 changelog (Terraform Policy GA, `-minimal-refresh`, experimental `test cleanup`).
  <https://github.com/hashicorp/terraform/blob/v1.17/CHANGELOG.md>
- Terraform Policy documentation (`.policy.hcl`, `resource_policy`, enforcement levels, `tfpolicy`).
  <https://developer.hashicorp.com/terraform/policy>
- HashiCorp: "HashiCorp adopts Business Source License" (10 August 2023), and the BSL text.
  <https://www.hashicorp.com/en/blog/hashicorp-adopts-business-source-license>, <https://www.hashicorp.com/bsl>
- OpenTofu: manifesto; "OpenTofu is going GA" (10 January 2024); migration guide; state encryption;
  release posts for 1.7 to 1.11. <https://opentofu.org/manifesto/>,
  <https://opentofu.org/blog/opentofu-is-going-ga/>, <https://opentofu.org/docs/intro/migration/>,
  <https://opentofu.org/docs/language/state/encryption/>, <https://opentofu.org/blog/>
- CNCF: OpenTofu project page (Sandbox, 23 April 2025). <https://www.cncf.io/projects/opentofu/>
- IBM newsroom: IBM completes acquisition of HashiCorp (27 February 2025).
  <https://newsroom.ibm.com/2025-02-27-IBM-Completes-Acquisition-of-HashiCorp,-Creates-Comprehensive,-End-to-End-Hybrid-Cloud-Platform>
- Terraform's `LICENSE` at v1.5.7 (MPL 2.0) and v1.6.0 (BSL 1.1).
  <https://github.com/hashicorp/terraform/blob/v1.5.7/LICENSE>, <https://github.com/hashicorp/terraform/blob/v1.6.0/LICENSE>
- Conftest and OPA (Rego v1). <https://www.conftest.dev/>, <https://www.openpolicyagent.org/docs/policy-language>
- Checkov: Terraform plan scanning and custom YAML policies.
  <https://www.checkov.io/7.Scan%20Examples/Terraform%20Plan%20Scanning.html>,
  <https://www.checkov.io/3.Custom%20Policies/YAML%20Custom%20Policies.html>
