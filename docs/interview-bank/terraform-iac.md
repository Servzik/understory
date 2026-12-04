# Terraform and infrastructure as code

Questions on Terraform's model (graph, plan, state, providers), state operations, modules and
environments, testing and policy, and the alternatives. Each entry has a spoken answer, a follow-up chain
and the weak answer to avoid. Entries are added with each chapter of Part E.

---

### TF-01 Someone changed a resource in the console. What does the next `terraform plan` show, and what should you do?

`DevOps, Platform · fundamental · plan, drift`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** That plan refreshes state from the real world before diffing, and how
to handle drift deliberately.

**Strong spoken answer.** A normal plan first refreshes: each provider reads the objects in state, so the
plan reports what changed outside Terraform and then plans to bring reality back to the configuration.
In a lab, with a container deleted by hand, the plan said "has been deleted" and planned to recreate it
(and to replace a file built from the container's ID); `plan -refresh=false` said no changes, because
configuration and state still agreed. So first decide whether the manual change was an emergency fix
that should be kept. If so, put it in the configuration, or accept it with `plan -refresh-only` and
`apply -refresh-only`, which update only the state. If not, apply, and Terraform reverts it. Then find
out why someone needed the console.

**Follow-up chain.**

1. *Will every manual change show up?* Only attributes the provider reads back; some are write-only or
   ignored (`ignore_changes`), and drift there is invisible.
2. *How do you catch drift without a person running plan?* A scheduled `plan -detailed-exitcode` in CI;
   exit code 2 means changes.
3. *Why not always use `-refresh=false` to make plans faster?* Plans are then made against what the state
   remembers, and can be wrong for the real world.

**Weak answer and red flags.** "Plan compares the code with the cloud." "Just run apply."

**Chapter:** [E1](../05-iac-cicd-gitops/01-terraform-core.md#what-plan-compares-measured).

</details>

### TF-02 You have `count = length(var.subnets)`. A colleague removes the second subnet from the list. What happens?

`DevOps, Platform · senior · count, for_each, state`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Resource addresses in state, and why `for_each` exists.

**Strong spoken answer.** With `count` the instances are addressed by index. Removing the second item
shifts every later item down one index, so Terraform plans to change or replace index 1 to look like the
old index 2, and so on, and to destroy the last index. In a lab with three files, removing the middle one
planned `by_count[1] must be replaced` and `by_count[2] will be destroyed`; the same list with `for_each`
planned only `by_key["bravo"] will be destroyed`. For subnets that means replacing (or updating, where the shifted
attributes allow it) subnets that did not change, and possibly what is in them. Use `for_each` over a map or set with stable keys for collections; keep
`count` for zero-or-one. To migrate existing `count` resources, add `moved` blocks from each index to its
key so nothing is destroyed.

**Follow-up chain.**

1. *Can the `for_each` keys come from a resource's ID?* No: keys must be known at plan time, and IDs are
   known only after apply.
2. *How would you catch this in review?* `must be replaced` or `will be destroyed` on resources the change
   did not mean to touch; a policy check on the plan JSON can block unexpected deletes.

**Weak answer and red flags.** "Terraform deletes the second subnet." No mention of indexes or state.

**Chapter:** [E1](../05-iac-cicd-gitops/01-terraform-core.md#count-versus-for_each-in-state-measured).

</details>

### TF-03 Why does the plan say "(known after apply)" for half the attributes, and is that a problem?

`DevOps, Platform · senior · plan, unknown values`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Where unknown values come from, and what they do to the rest of the plan.

**Strong spoken answer.** Three sources: values the provider learns only by creating the object (IDs,
generated names, addresses), optional computed attributes left unset in the configuration, which the
provider fills in, and anything computed from either. In a lab the first plan had 41 such lines; a file
whose content included a container's ID was unknown only for that reason, and the HashiCorp providers
logged "marking computed attribute that is null in the config as unknown" eight times. It is a problem
when it hides what will happen: a replacement upstream makes downstream references unknown and can turn
their updates into replacements; `count` and `for_each` keys cannot be unknown; data sources with unknown
arguments are read only during apply. In review, look at what depends on the unknowns.

**Follow-up chain.**

1. *How do you list them exactly?* `terraform show -json` of a saved plan; `after_unknown` per change.
2. *What if the provider returns something different at apply?* Terraform reports an inconsistent result;
   older-SDK providers are tolerated with a warning (the lab logged one for the Docker provider).

**Weak answer and red flags.** "Terraform does not know yet." No mention of propagation.

**Chapter:** [E1](../05-iac-cicd-gitops/01-terraform-core.md#known-after-apply-measured).

</details>

### TF-04 What is a Terraform provider, technically, and how do you keep providers safe and reproducible?

`Platform, Security · staff · providers, supply chain`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The plugin model and the lock file as a supply-chain control.

**Strong spoken answer.** A separate binary, installed by `init` from a registry or mirror. Terraform
starts it; the plugin offers a local socket, the two set up mutual TLS, agree plugin protocol 5 or 6 and
talk gRPC: schema, validate, configure, plan each change, apply it, read objects back. In a lab, one plan
started each provider three times, the Docker provider on protocol 6 and HashiCorp's `local` and `random`
on 5. Safety: version constraints, the committed `.terraform.lock.hcl` with `zh:` hashes of the release
zips and `h1:` hashes of the installed packages for every platform in use (`terraform providers lock
-platform=...`); a lock entry that did not match the package made `init` fail. Upgrades go through
`init -upgrade` in their own change; mirrors give availability; CI runs the same Terraform and provider
versions everyone else does.

**Follow-up chain.**

1. *Why does provider version matter as much as Terraform's?* The provider decides plans, unknowns,
   replacements and how drift is read; a spurious drift report in the lab came from the provider.
2. *What does the signature check add to the hashes?* The registry's signed checksum list ties the `zh:`
   hashes to the publisher's key (`signed by HashiCorp`, or a partner or community key, as `init` printed).

**Weak answer and red flags.** "A library." "We pin Terraform, so we are fine."

**Chapter:** [E1](../05-iac-cicd-gitops/01-terraform-core.md#providers-are-plugins-measured-and-from-the-protocol).

</details>
### TF-05 Two engineers ran `terraform apply` on the same stack at the same moment. What happened, and what should have happened?

`DevOps, Platform · fundamental · state, locking`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Locking, and the failure mode without it.

**Strong spoken answer.** With a locking backend, the second run failed with "Error acquiring the
state lock" and the first run's lock info (ID, operation, who, version); in a lab that happened with the
local backend across two containers and with a PostgreSQL backend ("Workspace is already locked"). With
`-lock-timeout` it waits: a plan queued behind a running apply and ran when it finished. Without locking
(not run in the lab), both would read the same state and change real objects, and the last write would win,
so objects from the first run would exist but be missing from state: orphans that make the next apply fail
or duplicate. What should happen:
remote state with locking, one pipeline run per state at a time, and humans not applying locally against
shared state.

**Follow-up chain.**

1. *The lock is stuck. Now what?* Read the lock info; if its process is dead, `force-unlock` with the ID.
   Some backends release automatically (PostgreSQL's session locks; the local file lock dies with the
   process, though its info file stays); lock files and objects do not.
2. *Is the lock held between plan and apply?* No, per operation; the saved plan's stale check covers that.

**Weak answer and red flags.** "Terraform merges them." "Use -lock=false to get unstuck."

**Chapter:** [E2](../05-iac-cicd-gitops/02-state.md#concurrent-applies-and-locking-measured).

</details>

### TF-06 How do you move existing resources between states, or into a module, without downtime?

`Platform · senior · refactoring`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** `moved`, `removed`, `import`, and reviewing the plans.

**Strong spoken answer.** Inside one state, `moved` blocks change the address only: in a lab a renamed
resource planned "1 to add, 1 to destroy" without one and "has moved to", zero changes, with it; the same
for `count` to `for_each` with one block per instance, and for moving into a module. Between states, there
is no single move: release with a `removed` block and `destroy = false` in the old configuration (it planned
"will no longer be managed by Terraform, but will not be destroyed"), then adopt with an `import` block in
the new one, and apply both in that order. Read the import plan for `must be replaced`: in the lab the
generated configuration would have replaced the imported container because the provider did not read back
two attributes. `state mv`, `state rm` and CLI `import` do the same imperatively, outside review.

**Follow-up chain.**

1. *When can a `moved` block be deleted?* When every state that might still have the old address has
   applied it; deleting it early is a breaking change.

**Weak answer and red flags.** "Edit the state file." "Just rename it, Terraform figures it out."

**Chapter:** [E2](../05-iac-cicd-gitops/02-state.md#renaming-without-destroying-moved-measured).

</details>

### TF-07 The state file was lost (or overwritten with an older copy). How do you recover?

`SRE, Platform · senior · state recovery`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Not applying against bad state, serial and lineage, imports.

**Strong spoken answer.** First, do not apply: with the state gone, a lab plan wanted to create every
object again, which collides with or duplicates what exists. Restore the latest good version: the
backend's object versioning, the local `.backup`, a pipeline artefact. `terraform state push` checks serial
and lineage: in the lab it refused an older serial over a newer one and another configuration's state;
`-force` overrides that, so be sure of the file. After restoring an older version, objects created since
are orphans: in the lab, forcing an older state in made the next apply collide with a container created
after it. Plan, find what it wants to add that already exists, and import those; look for
`errored.tfstate` if an apply could not save its state. If there is no copy,
import everything, in batches, reading each plan. Then fix the cause: versioning, access control, and no
manual state edits.

**Follow-up chain.**

1. *The state file is corrupted, not lost?* Terraform refused to read it ("could not be parsed as JSON");
   restore a copy rather than hand-editing.

**Weak answer and red flags.** "Run apply and let it recreate things." "Edit the JSON."

**Chapter:** [E2](../05-iac-cicd-gitops/02-state.md#state-rm-lost-state-and-corrupted-state-measured).

</details>
### TF-08 Workspaces or separate directories for environments?

`DevOps, Platform · fundamental · environments`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** What workspaces share.

**Strong spoken answer.** Separate directories (root configurations) that call the same pinned modules.
Workspaces give each workspace its own state but share the code, the backend and its credentials, and the
current selection lives in `.terraform/environment`, where no reviewer sees it; in a lab, three workspaces
kept their states under `terraform.tfstate.d/NAME` and `TF_WORKSPACE` silently overrode the selection. The
documentation says workspaces do not suit deployments that need separate credentials and access controls.
Directories give each environment its own backend, credentials and module versions, and make every change a
visible diff. Workspaces are good for identical copies under the same access, such as preview environments.

**Follow-up chain.**

1. *How do you stop someone applying to the wrong workspace?* Better not to need to: pipelines per
   environment with their own credentials; at least, print the workspace and refuse mismatches in CI.

**Weak answer and red flags.** "Workspaces are Terraform's environments feature."

**Chapter:** [E3](../05-iac-cicd-gitops/03-modules-environments.md#workspaces-versus-directories-measured).

</details>

### TF-09 A module upgrade was "only a minor version". Why did it replace production resources, and how do you prevent that?

`Platform · senior · modules, promotion`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** That module versions are code, and per-environment plans.

**Strong spoken answer.** Semantic versions describe intent, not what the provider will do. In a lab, a
module release that only added a container label planned "must be replaced" in dev, because labels force
replacement in that provider. Prevent it with exact pins per environment (a registry `version = "1.2.3"` or a
Git `?ref=` to a tag or commit SHA: the lock file records providers only, so a module range in a root can
move on any `init`), promotion one environment at a time with that environment's saved plan in the pull
request, and module authors shipping `moved` blocks for refactors and calling out forcing changes. Prod, still pinned,
planned nothing until its own change; that is the point of pinning.

**Follow-up chain.**

1. *Why might `?ref=v1.0.0` not be a pin?* Tags can be moved; a commit SHA cannot.
2. *What does changing the ref need?* `terraform init`: plan failed with "Module source has changed" before it.

**Weak answer and red flags.** "Minor versions are backwards compatible, so it was safe."

**Chapter:** [E3](../05-iac-cicd-gitops/03-modules-environments.md#versioning-and-promotion-measured).

</details>

### TF-10 Our Terraform plan takes 20 minutes and people queue for the lock. What do you do?

`SRE, Platform · staff · state size`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Where plan time goes, and splitting states safely.

**Strong spoken answer.** Measure first: run with `TF_LOG` timestamps to see refresh time per provider and
core time. Core cost alone grows faster than resource count: in a lab 1,000 resources with no API calls (one
`count` block) planned in about 1.0 s and 5,000 in about 6.2 s, 15 to 19 times the time above a
10-resource plan for 5 times the resources; cloud APIs then add latency and rate limits per refreshed
resource. Short term: `-refresh=false` for speculative plans only, higher `-parallelism` if the provider's
limits allow. The fix is structure: split the state by blast radius, ownership and lifecycle (network and
data apart from services), move resources with `removed` and `import` (or `moved` within a state), and wire
the new states with published values or data sources rather than `terraform_remote_state`. Then queueing
disappears because teams no longer share one lock.

**Follow-up chain.**

1. *What breaks when you split?* Ordering across states and coupling: in the lab a producer could not
   replace a network another state still used.

**Weak answer and red flags.** "Use -target." "Buy faster CI runners."

**Chapter:** [E3](../05-iac-cicd-gitops/03-modules-environments.md#how-big-should-a-state-be-measured-partly).

</details>

### TF-11 How do you test a Terraform module, and what does each kind of test miss?

`DevOps, Platform · senior · testing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you know what each layer sees, and the cost of real tests.

**Strong spoken answer.** In layers by cost. `fmt -check` and `validate` on every commit: no credentials,
but validate checks syntax, references, types and argument names only; in a lab it passed a value that
broke a validation rule and a provider pointed at a dead socket. Then `terraform test`: mocked runs
(`mock_provider`, `command = plan`) for logic, with `expect_failures` on validation rules and
preconditions; four such runs took 0.07 s in total by the JUnit report (1.8 s with the Terraform
container's start). Mocks invent values (a random 8-character string for a
data source's `driver`, empty lists), so pin what conditions read with `mock_data` or overrides, and
remember they know nothing about the API. Before a release, real-provider runs (1.46 s for one container's
two runs on local Docker, minutes in a cloud) in a sandbox account. Those can leak: when teardown failed the
command exited 1 with `2 passed, 0 failed` and saved the leftover state in `.terraform/test/`, so names
carry the run ID, everything is tagged, and a sweeper cleans up.

**Follow-up chain.**

1. *Why did a plan-run assertion on an ID fail?* `Unknown condition value`: known after apply; and errors
   skip the file's remaining runs, while failed assertions do not.
2. *Terratest?* When you must probe the result (HTTP, SSH, SDK calls) after apply.

**Weak answer and red flags.** "We run plan in CI, that is our test." "Mocks prove it works."

**Chapter:** [E4](../05-iac-cicd-gitops/04-testing-policy-opentofu.md#terraform-test-with-a-mocked-provider-measured).

</details>

### TF-12 Our policy check passed a change it should have blocked. How could that happen?

`Platform, Security · senior · policy as code`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** The failure modes of plan-time policy.

**Strong spoken answer.** Four ways, each seen in a lab. A static scan of the `.tf` files read the
default and `--var-file` values, while CI passed the real value in the environment: Checkov passed the
directory and failed the plan JSON. A Rego rule that skipped resources being deleted also skipped a replacement, whose
actions are `["delete","create"]`, so a privileged container got through. Unknown values are absent from
`change.after` (18 attributes of one container were unknown): a "present and bad" rule on an unknown
value stayed silent, while a "missing" rule denied every new container.
And the engine may not have run: `terraform plan -policies` without the `tfpolicy` plugin printed `Failed
to connect to policy engine`, planned anyway and exited 0. Fixes: evaluate `show -json` of the real plan;
test every rule on create, update, replace and delete plans; decide what unknown means per rule; fail the
job on engine errors; run enforcement in the platform (Sentinel, OPA or Terraform Policy in HCP Terraform)
so authors cannot skip it.

**Follow-up chain.**

1. *Where does policy sit relative to tests?* Tests check the author's intent; policy checks what the
   organisation allows, on every plan, owned by another team.

**Weak answer and red flags.** "The tool must have a bug." "We scan the repository with Checkov."

**Chapter:** [E4](../05-iac-cicd-gitops/04-testing-policy-opentofu.md#policy-on-the-plan-conftest-checkov-and-terraform-policy-measured).

</details>

### TF-13 Terraform or OpenTofu? What actually differs, and how would you switch?

`Platform, Staff · staff · OpenTofu`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Judgement, the history, and migration mechanics.

**Strong spoken answer.** HashiCorp announced in August 2023 that future releases move to the BSL 1.1 (the repository's
licence is MPL at v1.5.7 and BSL at v1.6.0); OpenTofu forked the MPL code (the Linux Foundation announced it on 20 September 2023), went GA with 1.6.0 in January
2024 and joined the CNCF Sandbox in April 2025; IBM completed its HashiCorp purchase in February 2025. For
internal use the licence rarely decides; features and governance do. On the same code in a lab: the same
provider installed from `registry.opentofu.org`; each tool read the other's state and planned no change,
rewriting provider addresses and `terraform_version`; the lock file flipped and broke the other's plan
(`Inconsistent dependency lock file`) until `init`; both Terraform test files that passed under
Terraform failed under OpenTofu 1.13.9 (mock values at plan time, run outputs in assertions, stricter
overrides), and OpenTofu ignored a Terraform `required_version`. OpenTofu adds client-side state
encryption, `-exclude`, `.tofu` files and provider `for_each`; Terraform has HCP Terraform, Stacks,
Terraform Policy, `query` and actions. To switch: back up, one root at a time, `tofu init`, require a
no-change plan, apply, pin the binary and commit the lock file; rollback is restoring backups until
encryption is on, after which Terraform cannot read the state.

**Follow-up chain.**

1. *Can both share modules?* The common language, yes; tool-only features go in `.tofu` files, which
   Terraform ignores.

**Weak answer and red flags.** "OpenTofu is illegal to use commercially" or "Terraform is illegal now."
"It is a drop-in, nothing changes."

**Chapter:** [E4](../05-iac-cicd-gitops/04-testing-policy-opentofu.md#opentofu-on-the-same-configuration-tests-and-state-measured).

</details>

### TF-14 Someone fixed a resource by hand in the console. What happens next under Terraform, Pulumi, Ansible and Crossplane?

`Platform · senior · drift`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Behaviour between runs.

**Strong spoken answer.** Under Terraform, Pulumi and Ansible nothing happens until someone runs them; in a handbook
lab a hand edit stayed for 13 minutes under all three. Terraform's next plan shows it (plan refreshes implicitly) and
apply reverts it. Ansible's `--check --diff` shows it and the next run reverts it. Pulumi only sees it with a refresh:
`pulumi up` without `--refresh` reported "unchanged" and left the edit. Crossplane's controller reverted it on its
own: in 2 seconds with watches, within about 30 with a 30-second poll annotation, under ten minutes on the provider's default
poll. So if the hand fix was an emergency change, it must go into the desired state quickly, especially under a
reconciler.

**Follow-up chain.**

1. *How do you detect drift without auto-repair?* Scheduled refresh-only plans or check-mode runs that alert.

**Weak answer and red flags.** "Terraform automatically fixes drift."

**Chapter:** [E5](../05-iac-cicd-gitops/05-iac-alternatives.md).

</details>

### TF-15 Terraform or Crossplane as the default? When does it flip?

`Platform · senior · tool choice`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Matching the model to the need.

**Strong spoken answer.** Terraform (or OpenTofu) stays the default for foundations: reviewed plans, a predictable
change window and the biggest provider ecosystem. It flips to Crossplane when the platform offers resources as
Kubernetes APIs to many teams (claims backed by compositions), when continuous enforcement is a requirement, or when
everything else is GitOps already. The costs: running and securing a control plane whose providers hold powerful
cloud credentials, provider maturity that varies, and debugging through CRD status. Many platforms use both, with a
clear owner per resource.

**Follow-up chain.**

1. *Can both manage the same resource?* They should not; they would undo each other.

**Weak answer and red flags.** Picking by popularity.

**Chapter:** [E5](../05-iac-cicd-gitops/05-iac-alternatives.md), [J3](../10-platform-engineering/03-self-service-platform-apis.md).

</details>

### TF-16 Where does Ansible still fit next to Terraform and Kubernetes?

`Platform, SRE · fundamental · Ansible`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Procedural configuration versus lifecycle management.

**Strong spoken answer.** Ansible is procedural with idempotent modules and no state file: good for configuring hosts
and network devices (packages, files, services), for ordered operational procedures such as rolling restarts or
certificate rotation across a fleet, and where no API-driven provider exists. It is not a lifecycle tool for cloud
resources: it does not track what it created, and it converges only when it runs. Check mode with diff is a cheap
drift report; in the lab it showed `changed=1` and the exact field.

**Follow-up chain.**

1. *Ansible against Kubernetes?* Possible with `kubernetes.core`, but GitOps or Helm usually own cluster objects.

**Weak answer and red flags.** "Ansible is obsolete" or "Ansible replaces Terraform".

**Chapter:** [E5](../05-iac-cicd-gitops/05-iac-alternatives.md).

</details>
