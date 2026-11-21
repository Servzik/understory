# E1 Terraform core: graph, plan, apply, providers

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-21
**Prerequisites:** none in this handbook; you should have written a few resources in HCL. Containers
([C1](../03-kubernetes/01-container-images.md)) help with the lab, which uses the Docker provider.

**Progress**

- [ ] I can say what `plan` compares, and what `-refresh=false` and `-refresh-only` change about it
- [ ] I can explain why values are "known after apply", and what that does to dependent resources
- [ ] I can explain the dependency graph, parallelism, and replacement order, including `create_before_destroy`
- [ ] I can explain `count` versus `for_each` in state, the dependency lock file, and provider plugins
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Terraform looks declarative and simple: write what you want, run `apply`. The incidents come from the
parts underneath: a plan that did not see a manual change, a list index that shifted and replaced
resources nobody meant to touch, a replacement that destroyed before it created, a provider binary that
differed between two machines, a saved plan applied after someone else's change. Interviewers ask "what
does `plan` actually compare?", "why is this known after apply?" and "count or for_each?" because the
answers show whether you have a model of state, the graph and providers, or only the syntax.

## Mental model

```text
 configuration (.tf)  ─┐
                       ├─▶ plan: refresh the prior state from the real objects (through the providers),
 state (tfstate)      ─┤         then diff the configuration against the refreshed state; the providers
                       │         plan each change; unknown values propagate as "(known after apply)"
 real infrastructure  ─┘
            │
            ▼
 dependency graph: a node per resource (expanded into instances during the walk), plus provider and
            │   output nodes; references and depends_on are edges; walked concurrently, 10 operations at
            │   a time by default; creates in dependency order, destroys in reverse; replacement =
            │   destroy then create, unless create_before_destroy
            ▼
 providers: separate plugin processes (one binary per provider, pinned by hashes in the lock file),
            spoken to over gRPC (plugin protocol 5 or 6): schema, validate, plan the change, apply it,
            read objects back
            │
            ▼
 new state: one object per resource instance, addressed as type.name[index] or type.name["key"]
```

## How it actually works

### The lab

The lab script ([lab page](../labs/terraform.md)) runs Terraform 1.17.1 from the official
`hashicorp/terraform` image (`linux_amd64` inside the container), with the Docker socket mounted, so the
`kreuzwerker/docker` provider creates real networks and containers on the machine. It also uses
`hashicorp/random` and `hashicorp/local`, and `terraform_data`, which is built into Terraform. The
original plan was AWS APIs emulated by LocalStack, but the current LocalStack image refused to start
without an account token, so the lab uses providers that need no cloud account; the mechanisms are the
same for every provider. Figures are from runs 8 and 9 of the published script, which passed 11 of 11
checks each.

The main configuration is a small stack: a `random_pet` name, a `docker_network` and a `docker_image`, a
`docker_container` on that network running that image (its name also uses the pet), and a `local_file`
whose content records the container's ID and the network's name.

### The dependency graph (measured)

The configuration has six references between resources, which the plan's debug log listed
(`ReferenceTransformer`):

```text
docker_container.web  -> docker_image.busybox, docker_network.net, random_pet.suffix
docker_network.net    -> random_pet.suffix
local_file.inventory  -> docker_container.web, docker_network.net
```

`terraform graph` drew four of them. By default it prints a simplified, resource-only graph (the `-type`
option draws the full `plan`, `plan-refresh-only`, `plan-destroy` or `apply` graph instead), and it left
out the two edges already implied through another path: the container reaches the pet through the
network, and the file reaches the network through the container.

```text
docker_container.web -> docker_image.busybox
docker_container.web -> docker_network.net
docker_network.net   -> random_pet.suffix
local_file.inventory -> docker_container.web
```

No `depends_on` was needed: a reference is a dependency. `depends_on` is for dependencies Terraform cannot
see, such as a role that must exist before a process inside a VM calls an API. In the apply, each resource
completed after the ones it depends on (the pet and the image first, then the network, the container, the
file).

**Parallelism (measured).** Terraform walks the graph concurrently, up to `-parallelism` operations at
once (10 by default, per the documentation). With `terraform_data` resources whose provisioner slept 2 s:

| Run | Wall time |
|---|---|
| apply of an empty configuration (container start and Terraform's fixed cost) | 0.74 to 0.75 s |
| 10 independent jobs, default parallelism | 2.74 to 2.80 s |
| 20 independent jobs, default parallelism | 4.77 to 4.84 s |
| 10 independent jobs with `-parallelism=1` | 20.79 to 20.92 s |
| 10 jobs chained by `depends_on`, blocks written in reverse order | 20.93 to 20.98 s |

Ten independent jobs took one 2 s wave and twenty took two, which is the default of 10 at work; a chain
took ten waves whatever the parallelism. The chain's blocks were written last job first, and the jobs
still ran first job first (their logged start times): the order of blocks in the files does not matter,
the graph does. That is why a long apply is usually a long chain (a database, then what waits for it),
and why raising `-parallelism` helps only wide graphs, at the risk of provider API rate limits.

### What `plan` compares (measured)

A plan has three inputs: the configuration, the prior state, and the real objects, which the providers
read during the refresh. The plan JSON keeps them apart: `prior_state`, `resource_drift` (what the
refresh found) and `resource_changes` (what apply would do). The lab applied the stack, removed the
container with `docker rm -f` behind Terraform's back (checking that it was gone), and planned three ways:

| Command | Exit code (`-detailed-exitcode`) | What it said |
|---|---|---|
| `plan -refresh=false` | 0 | `No changes.` Configuration and state agreed, and the real world was not consulted |
| `plan` | 2 | `# docker_container.web has been deleted`, then `Plan: 2 to add, 0 to change, 1 to destroy.` |
| `plan -refresh-only` | 2 | `Note: Objects have changed outside of Terraform`: the container deleted, and `# docker_network.net has changed` |

The normal plan refreshed first, saw that the container was gone, and planned to create it again; the
file was to be replaced too, because its content contains the container's ID, which would be new. An
`apply` repaired it (`2 added, 0 changed, 1 destroyed`). The `-refresh-only` plan also reported the
network as changed (an `ipam_options = {}` that appeared on read, with nothing changed by hand): the
provider's read returned a slightly different shape from what it had stored. The normal plan did not
show that, because it reports only outside changes that may have affected the plan. `plan` does not
save the refreshed state; `apply -refresh-only` does (it replaced the deprecated `terraform refresh`).

Then the lab overwrote `inventory.txt` by hand: the plan said `# local_file.inventory will be created`.
The drift showed up as a create, not as an update, so the `local` provider evidently treats a file whose
content no longer matches as gone (an inference: the plan showed a create and no update). How a
provider reports drift is the provider's choice; attributes it does not read back, and attributes
covered by `ignore_changes`, never show drift at all.

`plan -detailed-exitcode` exits 2 whenever there are changes, including configuration changes nobody has
applied yet; for drift alone, scheduled jobs use `plan -refresh-only -detailed-exitcode` (exit 2 above).
`-refresh=false` is faster on big states, but it plans against what the state remembers, so it can plan
a change that is wrong for the real world.

### Known after apply (measured)

The first plan had 41 lines reading `(known after apply)`. From `terraform show -json` of the saved plan,
the `after_unknown` field listed, per resource, the top-level attributes that were wholly unknown:

| Resource | Unknown at plan time |
|---|---|
| `random_pet.suffix` | `id` (the name itself is chosen when it is created) |
| `docker_network.net` | 7, including `id` and `name` (the name uses the pet's id) |
| `docker_image.busybox` | `id`, `image_id`, `repo_digest` |
| `docker_container.web` | 20, including `id`, `hostname`, `env`, `entrypoint`, `exit_code` |
| `local_file.inventory` | `content` and its seven hashes and `id` |

There were three causes. Some values exist only once the provider creates the object (an ID, a
generated name). Some are optional attributes the configuration left unset, which the provider computes
itself: the container's `env` and `entrypoint`, for example, and the HashiCorp providers logged
`marking computed attribute that is null in the config as unknown` 8 times in that plan. And **unknown is
contagious**: the network's name and the file's content were unknown only because they were computed from
the pet's id and the container's id.

The consequences: `count` and `for_each` cannot depend on unknown values (Terraform cannot know how many
instances to plan; `for_each` map *keys* must be known, values may be unknown); data sources whose
arguments are unknown are read during apply instead of plan; a `-/+` replacement upstream makes the
dependents' references unknown, which can turn their updates into replacements; at apply time the
provider must return values consistent with what it planned; and a plan full of `(known after apply)` is
a plan you cannot fully review.

### Replacement order (measured)

Some changes cannot be made in place, and the provider says so in its plan. In the `count` example below
the plan marked the line `~ content = "bravo" -> "charlie" # forces replacement`. In the replacement
configuration, two `terraform_data` resources were replaced when a variable changed (through
`triggers_replace`), and a third, with the variable only in `input`, was planned `will be updated
in-place`. The replaced two logged their creates and destroys:

| Resource | Plan symbol | Order (from the apply output and the resource's own log) |
|---|---|---|
| default | `-/+` (destroy, then create) | `Destroying...`, `Destruction complete`, `Creating...`, `Creation complete` |
| `lifecycle { create_before_destroy = true }` | `+/-` (create, then destroy) | `Creating...`, `Creation complete`, then `(deposed object ...): Destroying...` |

With `create_before_destroy` the old object becomes **deposed**, kept in state until the new one exists,
then destroyed. Its destroy-time provisioner did not run: its log had the create and no destroy, and the
documentation says `create_before_destroy` prevents destroy-time provisioners from running. The default
order means an outage for anything that cannot have two copies at once; create-before-destroy needs names
that can coexist (a generated suffix, `name_prefix`), and Terraform applies it to the replaced resource's
dependencies too.

### `count` versus `for_each` in state (measured)

Three files from the list `["alpha", "bravo", "charlie"]`, once with `count` and once with `for_each`.
`terraform state list` printed the two addressing schemes (one address per line in the output):

```text
local_file.by_count[0]  local_file.by_count[1]  local_file.by_count[2]
local_file.by_key["alpha"]  local_file.by_key["bravo"]  local_file.by_key["charlie"]
```

Removing `bravo` from the list, the plan (condensed; the reasons are separate `#` lines in the output):

```text
# local_file.by_count[1] must be replaced
# local_file.by_count[2] will be destroyed      (because index [2] is out of range for count)
# local_file.by_key["bravo"] will be destroyed  (because key ["bravo"] is not in for_each map)
Plan: 1 to add, 0 to change, 3 to destroy.
```

With `count`, `charlie` moved from index 2 to index 1, so index 1 was replaced to hold `charlie` and
index 2 was destroyed: removing one item touched the item after it. With `for_each` only `bravo` was
destroyed. For real resources: with `for_each`, one deletion; with `count`, the same deletion plus a
replacement (or an update, if the shifted attributes can be changed in place) of every later item that did
not change. The documentation's rule: `count` for nearly identical instances, `for_each` when instances
differ in ways an index cannot express. In practice, `for_each` over a map or a set of strings whenever
items can be added or removed, and `count` for "zero or one" switches. Converting existing resources from
`count` to `for_each` needs a `moved` block per instance (`from = x[0]`, `to = x["a"]`) so that nothing is
destroyed (E2).

### Saved plans (measured)

`terraform plan -out=FILE` saves the exact changes; `terraform apply FILE` applies them without asking. In
the lab a fresh saved plan applied (exit 0); then a plan was saved, a different change was applied, and
the saved plan was applied: exit 1, `Error: Saved plan is stale`, because the state had changed since the
plan was made. That check is what makes "plan in one pipeline step, review, apply the saved plan in the
next" safe against another apply in between; a state lock (E2) only stops two operations from writing at
the same moment, it is not held from plan to apply. Two more things to know: applying a saved plan does
not refresh again, so a change to the real objects between plan and apply is not noticed; and plan files
contain variable values and other sensitive data in plain text, so store them like secrets.

### The lock file and provider installation (measured)

`terraform init` chose provider versions within the constraints (here exact versions), downloaded them,
checked their signatures (`signed by HashiCorp` for `random` and `local`, `self-signed, key ID ...` for
the community Docker provider), and wrote `.terraform.lock.hcl`. Each provider's entry had:

| Provider | `h1:` hashes | `zh:` hashes |
|---|---|---|
| `hashicorp/local 2.9.1` | 1 | 13 |
| `hashicorp/random 3.9.1` | 1 | 13 |
| `kreuzwerker/docker 4.7.0` | 1 | 12 |

Per the documentation, the `zh:` hashes are SHA-256 of each platform's official release zip, taken from
the provider's signed checksum list, and an `h1:` hash is Terraform's own hash of a package's contents,
which here was recorded only for the package actually installed (`linux_amd64`). `terraform providers lock
-platform=linux_amd64 -platform=windows_amd64 -platform=darwin_arm64` downloaded the other platforms and
raised `h1:` to 3 for each provider, with the `zh:` hashes unchanged. Commit the lock file, and run
`providers lock` for every platform your team and CI use; otherwise `init` on another platform adds
hashes and the file churns.

Then the lab replaced the `random` entry's recorded hashes with a wrong one and ran `init` again without
the plugin cache: exit 1, `the current package for registry.terraform.io/hashicorp/random 3.9.1 doesn't
match any of the checksums previously recorded in the dependency lock file`. With the original file
restored, `init` succeeded. That is the point of the file: a package that differs from the one recorded,
whether from a compromised mirror or a re-published version, is not installed. Upgrading is explicit:
`terraform init -upgrade`, within the version constraints. For availability and air-gapped CI,
`terraform providers mirror` and network mirrors serve the same packages.

### Providers are plugins (measured, and from the protocol)

With `TF_LOG=DEBUG`, one `terraform plan` of the stack logged each provider binary being started and
stopped three times: once before the validate graph was built, once during validation, and once during
the plan walk.

```text
[DEBUG] provider: starting plugin: path=.terraform/providers/registry.terraform.io/hashicorp/local/2.9.1/linux_amd64/terraform-provider-local_v2.9.1_x5 ...
[DEBUG] provider.terraform-provider-local_v2.9.1_x5: plugin address: address=/tmp/plugin2270339257 network=unix
[INFO]  provider: configuring client automatic mTLS
[DEBUG] provider: using plugin: version=5
```

| Provider | Processes started during one plan | Protocol version |
|---|---|---|
| `terraform-provider-docker` 4.7.0 | 3 | 6 |
| `terraform-provider-local` 2.9.1 | 3 | 5 |
| `terraform-provider-random` 3.9.1 | 3 | 5 |

A provider is a separate program. Terraform starts it, the plugin tells Terraform a Unix socket address
to connect to, the connection uses automatic mutual TLS, the two agree a protocol version, and they talk
gRPC (the `_x5` at the end of the two HashiCorp binaries' names went with their protocol 5; the Docker
binary had no suffix). Protocol 5 works with Terraform 0.12 and later, protocol 6, which added nested
attributes, with 1.0 and later (per the protocol documentation). The core never calls an API itself: it
asks the provider for its schema, to validate configuration, to configure itself, to plan each change
(the log tagged those calls `tf_rpc=PlanResourceChange`; the provider says what it would do, which
attributes will be unknown and what forces replacement), to apply it, to read objects back during
refresh, and to upgrade or import stored state. The protocol's RPCs carry those names, for example
`GetProviderSchema`, `ValidateResourceConfig`, `ConfigureProvider`, `ReadResource`,
`PlanResourceChange`, `ApplyResourceChange`, `UpgradeResourceState` and `ImportResourceState` (protocol
6 naming; from the protocol definition, not measured).

The plan log also had `Provider "registry.terraform.io/kreuzwerker/docker" produced an invalid plan for
docker_network.net, but we are tolerating it because it is using the legacy plugin SDK`. Core checks
what providers plan and return, and tolerates some inconsistencies from providers built on the older
SDK. That split is why one Terraform core works with thousands of providers, why bugs in planning or drift
handling are often provider bugs (the spurious `ipam_options` change above is one), and why provider
versions are pinned separately from Terraform's.

Starting the binaries is cheap. In the debug logs of the two runs (computed afterwards, not one of the
checks), each start up to the agreed protocol version took 9 to 36 ms, and the whole logged plan, with
no state yet, 0.64 to 0.69 s. The wall times of the plans and applies here (a plan with nothing to change
took 3.28 to 3.82 s, the first apply of the five resources 3.43 to 3.53 s) were mostly the container and
the Docker API, not Terraform's core.

## Hands-on

```bash
bash labs/11-terraform/run-e1.sh        # about 3 minutes; needs Docker
KEEP=1 bash labs/11-terraform/run-e1.sh # keep the work folder's state and the container and network
```

Commands the lab ran:

```bash
terraform init;  terraform providers lock -platform=linux_amd64 -platform=windows_amd64 -platform=darwin_arm64
terraform graph
terraform plan -out=tfplan;  terraform show -json tfplan       # after_unknown lists the unknown values
terraform plan -refresh=false;  terraform plan -refresh-only;  terraform plan -detailed-exitcode   # 0 none, 1 error, 2 changes
terraform apply -parallelism=1;  terraform apply tfplan
terraform state list
TF_LOG=DEBUG terraform plan                                     # the plugin processes, references, RPCs
```

Break-it exercises (predict first):

1. Make `count` depend on `random_pet.suffix.id` (for example `count = length(random_pet.suffix.id) > 0 ? 1 : 0`).
   What does `plan` say, and why?
2. Add `create_before_destroy` to the container. What happens on replacement, given that container
   names must be unique?
3. Run `apply -refresh=false` after deleting the container by hand. What does Terraform do, and what
   does the next normal plan show?
4. Change the Docker provider's version constraint to `~> 4.0` and run `init -upgrade`. What changes in
   the lock file?
5. Add a destroy-time provisioner that fails. What does `terraform destroy` do?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Plan shows nothing, but the real world differs | `-refresh=false`, `ignore_changes`, or the provider does not read that attribute | `plan -refresh-only`; the provider's documentation | Refresh; scheduled `plan -refresh-only -detailed-exitcode` |
| A drift report nobody caused | Provider normalises a value differently on read | `-refresh-only` shows `has changed` with empty or default values | Usually harmless; upgrade or report the provider |
| Removing one list item replaces others | `count` addresses shift | `must be replaced` on later indexes | `for_each` with stable keys; `moved` blocks to migrate |
| Outage during a replacement | Destroy then create | `-/+` in the plan, `# forces replacement` | `create_before_destroy` with coexisting names; avoid forcing changes |
| `count`/`for_each` "cannot be determined until apply" | Depends on an unknown value | The error names the expression | Use known inputs; apply the dependency first (`-target`, sparingly) |
| `init` fails with a checksum mismatch | Package differs from the lock file | The error names the provider | Find out why; `init -upgrade` only if intended |
| Lock file changes on every machine | Hashes for one platform only | New `h1:` lines in diffs | `providers lock` for all platforms, commit |
| Saved plan will not apply | State changed since the plan | `Saved plan is stale` | Plan again; serialise runs per state |
| Slow plans on big states | Every resource refreshed, many API calls | `TF_LOG` timestamps | Split state (E3); `-refresh=false` only knowingly |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Refresh on every plan (default) | Plans see drift | Time and API calls proportional to state size |
| `-refresh=false` | Speed | Plans against stale state |
| `count` | Simple, good for 0 or 1 | Index shifts on removal |
| `for_each` | Stable addresses | Keys must be known at plan time |
| `create_before_destroy` | No gap during replacement | Names must coexist; no destroy-time provisioners; applies to dependencies too |
| Higher `-parallelism` | Faster wide graphs | Provider rate limits, harder-to-read logs |

## Production concerns

- **Plan in CI, apply the saved plan** after review, one run per state at a time; Terraform refuses a
  stale plan, and the state lock (E2) protects each operation's writes.
- **Run drift detection** on a schedule with `plan -refresh-only -detailed-exitcode`, alerting on exit 2.
- **Commit `.terraform.lock.hcl`**, generated for every platform in use; upgrade providers deliberately,
  in their own change; mirror providers for availability.
- **Prefer `for_each` with stable keys** for collections; review plans for `must be replaced` and `-/+`
  before approving.
- **Treat plan files as secrets**, and watch for `(known after apply)` in reviews: it hides what will
  really happen to dependents.

## Common misconceptions

- **"`plan` compares the configuration with the cloud."** It compares configuration with state, after refreshing state from the real objects; with `-refresh=false` it did not notice a deleted container.
- **"The order of blocks matters."** A chain written in reverse still ran in dependency order; ten independent jobs ran at once.
- **"Removing an item from a list removes only that item."** With `count` it also replaced the next one.
- **"`create_before_destroy` just changes the order."** It also kept the destroy-time provisioner from running.
- **"A provider is a library inside Terraform."** Each was a separate process, started three times in one plan, over a Unix socket with mTLS.
- **"A saved plan can be applied any time."** After another apply it was refused as stale.

## Interview section

### Say it out loud (about 60 seconds)

> Terraform builds a graph from the configuration, where every reference is a dependency, and plans by
> refreshing the state from the real objects through the providers and diffing the configuration against
> it. In a lab I deleted a container by hand: with refresh off the plan saw no change; with refresh it
> said the container had been deleted and planned to recreate it. Values a provider learns only at create
> time, like IDs, and computed attributes I left unset, are known after apply, and anything computed from
> them is unknown too. Apply walks the graph, ten operations at a time by default: ten independent
> two-second jobs took under three seconds, twenty took two waves, ten chained ones twenty-one seconds.
> Replacement destroys first unless create_before_destroy. count addresses by index, so removing a middle
> item replaced the next one; for_each by key removed only that item. Providers are separate plugin
> binaries speaking gRPC, pinned by hashes in the lock file, and init refused a package that did not match
> the recorded hash.

### Fundamental

**Q1. What exactly does `terraform plan` compare?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the three inputs, and refresh.

**Strong answer.** The configuration (desired), the prior state (what Terraform last recorded) and the
real objects. By default plan first refreshes: each provider reads every object in state, and Terraform
diffs the configuration against the refreshed state; the plan JSON shows `prior_state`, `resource_drift`
and `resource_changes` separately. In a lab, with a container deleted by hand, `plan -refresh=false` said
no changes, the normal plan reported "has been deleted" and planned to create it, and `plan
-refresh-only` reported the drift alone. Plan does not save the refreshed state; `apply -refresh-only`
does. Drift is only as visible as the provider's read and `ignore_changes` allow, and the normal plan
reports only drift that affects the plan (a spurious provider change appeared only in `-refresh-only`).

**Follow-ups.** *What does exit code 2 of `-detailed-exitcode` mean?* Changes are present (0 none, 1
error); with `-refresh-only` it means drift, which is what scheduled drift checks alert on.

</details>

**Q2. `count` or `for_each`?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** addresses in state.

**Strong answer.** `count` addresses instances by an integer index, `for_each` by a string key, and the
address is how state maps to configuration. Removing the middle of three items with `count` replaced index
1 and destroyed index 2 in a lab, because the last item shifted down; with `for_each` only the removed key
was destroyed. So `for_each` over a map or a set of strings for collections that change, `count` for
"zero or one". Keys must be known at plan time (values may be unknown) and cannot be sensitive. Moving
between them needs a `moved` block per instance, from `x[0]` to `x["a"]`; adding `count` to a resource
that had none moves it to `[0]` implicitly.

</details>

### Senior

**Q3. Why does a plan say "(known after apply)", and why does it matter?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** unknown values and how they propagate.

**Strong answer.** Three causes: values that exist only once the provider creates the object (IDs,
generated names), optional computed attributes the configuration left unset, which the provider fills
in, and anything computed from either. In a lab the first plan had 41 such lines: 20 of the container's
top-level attributes, many of them unset optional ones, and a file whose content was unknown only because
it included the container's ID. It matters because `count` and `for_each` keys cannot use unknowns, data
sources with unknown arguments are deferred to apply, a replacement upstream makes downstream references
unknown and can turn updates into replacements, and reviewers cannot see what will happen. At apply time
the provider must return values consistent with its plan, or Terraform reports an inconsistent result
(older-SDK providers are tolerated with a warning, which the lab logged).

**Follow-ups.** *How do you see them precisely?* `terraform show -json` of a saved plan: each change has
`after_unknown`.

</details>

**Q4. A change replaced a resource and caused an outage. How do you prevent it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** replacement mechanics.

**Strong answer.** The plan showed `-/+` and `# forces replacement`: by default Terraform destroys and then
creates. `lifecycle { create_before_destroy = true }` reverses it (`+/-`): in a lab the new object was
created, the old one kept as deposed, then destroyed, and its destroy-time provisioner did not run, as the
documentation says. It needs names that can coexist, and Terraform applies it to the resource's
dependencies too. Better still, avoid forcing changes: changing an object's own name attribute still
forces replacement, while `moved` blocks change only Terraform's address for it. `prevent_destroy` turns
a planned destroy or replacement into a plan error, but it does not protect a resource whose block is
removed from the configuration. And read plans for `must be replaced` before approving.

</details>

### Staff

**Q5. How do providers work, and what does that mean for running Terraform safely across a team?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the plugin model, supply chain and reproducibility.

**Strong answer.** A provider is a separate binary that Terraform starts; the plugin gives Terraform a
local socket, they set up mutual TLS, agree a protocol version (5 or 6) and talk gRPC. In a lab one plan
started each provider three times (before validation, for validation, for the plan walk), Docker on
protocol 6 and the HashiCorp `local` and `random` on 5, each start taking tens of milliseconds. Core
builds the graph and state; the provider supplies the schema, validates, plans each change
(`PlanResourceChange`: what is unknown, what forces replacement), applies it and reads objects back. So
provider versions change behaviour as much as code does. Pin them: narrow constraints, the lock file
committed with hashes for every platform (`terraform providers lock`), upgrades in their own reviewed
change, a provider mirror for availability. The lock file is a supply-chain control: a package that
did not match the recorded hash failed `init` in the lab. Run plan and apply in CI with the same
Terraform and provider versions, serialise runs per state, and apply only reviewed saved plans (a stale
one was refused).

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Plan inputs | configuration, prior state, real objects (refresh); `-refresh=false` skips the last, `-refresh-only` reports and records drift only |
| Drift (measured) | container deleted by hand: `-refresh=false` no changes; plan `has been deleted`, `2 to add, 1 to destroy`; `-refresh-only` also showed a spurious provider change |
| Unknown (measured) | 41 `(known after apply)` lines: create-time values, unset computed attributes, and what depends on them |
| Graph (measured) | 6 references, 4 drawn edges (implied ones omitted); 10 parallel 2 s jobs 2.7 to 2.8 s, 20 jobs 4.8 s, `-parallelism=1` or chained 20.8 to 21.0 s |
| Replacement (measured) | `-/+` destroy first; `+/-` with `create_before_destroy`, old object deposed, its destroy provisioner skipped; `input`-only change: in-place |
| count vs for_each (measured) | removing the middle item: count replaced 1 and destroyed 1; for_each destroyed 1 |
| Saved plan (measured) | fresh: applied; after another apply: `Saved plan is stale` |
| Lock file (measured) | 1 `h1:` (installed package) + 12 to 13 `zh:` (release zips); `providers lock` adds `h1:` per platform; a wrong hash fails init |
| Providers (measured) | separate processes, 3 starts per plan, Unix socket and mTLS; docker protocol 6, local and random 5 |

## Self-check

<details markdown="1"><summary>1. You deleted a resource by hand. Which plan shows it, and which does not?</summary>

The normal plan (it refreshes) and `plan -refresh-only`; `plan -refresh=false` showed no changes.

</details>

<details markdown="1"><summary>2. Why was the file's content unknown in the first plan?</summary>

It was computed from the container's ID, which the provider learns only by creating the container.

</details>

<details markdown="1"><summary>3. Ten resources, each taking 2 s: when does apply take 2 s, and when 20 s?</summary>

About 2 s (plus fixed costs) when they are independent and parallelism is at least 10; about 20 s when
they are chained by dependencies or with `-parallelism=1`. Twenty independent ones took two 2 s waves.

</details>

<details markdown="1"><summary>4. Why did terraform graph draw 4 edges for 6 references?</summary>

Its default graph is simplified: it omits edges already implied through another path (container to pet
through the network, file to network through the container).

</details>

<details markdown="1"><summary>5. What does create_before_destroy change besides the order?</summary>

The old object is deposed until the new one exists, names must coexist, it applies to dependencies too,
and destroy-time provisioners do not run.

</details>

## Sources

- Terraform documentation: `plan` (refresh modes, `-detailed-exitcode`) and `apply` (`-parallelism`,
  saved plans). <https://developer.hashicorp.com/terraform/cli/commands/plan>,
  <https://developer.hashicorp.com/terraform/cli/commands/apply>
- Terraform documentation: `terraform graph` (the simplified default graph, `-type`).
  <https://developer.hashicorp.com/terraform/cli/commands/graph>
- Terraform documentation: the dependency lock file (`h1:` and `zh:` hashes, `providers lock`).
  <https://developer.hashicorp.com/terraform/language/files/dependency-lock>
- Terraform documentation: the `lifecycle` meta-argument (`create_before_destroy` and destroy-time
  provisioners, propagation, `prevent_destroy`), and provisioners.
  <https://developer.hashicorp.com/terraform/language/meta-arguments/lifecycle>,
  <https://developer.hashicorp.com/terraform/language/resources/provisioners/syntax>
- Terraform documentation: `count`, `for_each`, `terraform_data`.
  <https://developer.hashicorp.com/terraform/language/meta-arguments/count>,
  <https://developer.hashicorp.com/terraform/language/meta-arguments/for_each>,
  <https://developer.hashicorp.com/terraform/language/resources/terraform-data>
- Terraform plugin documentation: the plugin protocol (versions 5 and 6), how Terraform works with plugins.
  <https://developer.hashicorp.com/terraform/plugin/terraform-plugin-protocol>,
  <https://developer.hashicorp.com/terraform/plugin/how-terraform-works>
