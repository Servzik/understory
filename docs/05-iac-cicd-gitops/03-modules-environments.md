# E3 Modules, environments and blast radius

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-21
**Prerequisites:** [E1](01-terraform-core.md) (graph, plan), [E2](02-state.md) (state, backends,
workspaces, `moved`). Testing modules is in E4.

**Progress**

- [ ] I can design a module's boundary, inputs and outputs, and version it
- [ ] I can promote a change through environments, and say why directories usually beat workspaces
- [ ] I can say how big a state should be, and what splitting costs
- [ ] I can wire states together, and know what `terraform_remote_state` exposes and couples
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Terraform is easy at ten resources and hard at ten thousand. The difficulty is structure: which code is
shared as modules, how the same code reaches dev, staging and production at different versions, how much
infrastructure one state (and one plan, one lock, one mistake) covers, and how separate states depend on
each other. Interviewers ask "how big should a state be?", "workspaces or directories?", "how do you
promote a change?" and "how do you version modules?" because these decisions set the blast radius of every
later change. Most of this chapter is design; the parts that could be measured cheaply were measured.

## Mental model

```text
 module   = a directory of .tf files with inputs (variables), outputs and resources; called by source,
            pinned by version (registry) or ref (Git); its resources live at module.NAME.TYPE.NAME
 root     = what you run plan in: one root module and workspace = one state = one lock = one blast radius
 environments
   directories:  envs/dev, envs/prod  -> separate roots, states, backends, credentials, module versions
   workspaces:   one root, several states (terraform.tfstate.d/NAME); same code, same backend
 promotion = the same module version moves dev -> staging -> prod, one reviewed change at a time
 wiring between states
   terraform_remote_state  (reads another state's outputs; needs read access to all of that state)
   data sources            (look the real object up by name or tag; a contract on that name)
   published values        (SSM, Consul, a config map, DNS; written by one, read by the other)
 state size: big = slow plans, lock contention, wide blast radius; small = more wiring, ordering problems
```

## How it actually works

### The lab

The lab script ([lab page](../labs/terraform.md), `run-e3.sh`) uses the E1 setup: Terraform 1.17.1 in the
`hashicorp/terraform` image, the Docker socket mounted, containers, volumes and networks as real
objects. A local Git repository in the work folder holds an `app` module with two tags, so sourcing,
pinning and promotion run offline. Figures are from runs 8 and 9 of the published script, which passed 8
of 8 checks each (runs 1 to 7 were of earlier versions; the lab page lists what changed).

### A module, from Git (measured)

The module had two inputs (`name`, with a validation rule, and `env`), a volume and a container that
mounted it, and one output. `envs/dev/main.tf` called it with `source =
"git::file:///work/modrepo?ref=v1.0.0"`. `terraform init` printed `Downloading
git::file:///work/modrepo?ref=v1.0.0 for app...`, cloned the repository (with its `.git` directory) into
`.terraform/modules/app`, and recorded it in `.terraform/modules/modules.json`: key `app`, the source with
its ref, and the directory. The apply created `module.app.docker_container.app` and
`module.app.docker_volume.data`: a module's resources live under its call's address, which is why moving
resources into or out of a module needs `moved` blocks (E2).

The validation rule ran at plan time: `name = "MyApp"` failed with `Error: Invalid value for variable` and
the module's own message, `The name must start with e3- and use lowercase letters, digits and dashes.`
Validation is the module's contract: it rejects bad input before anything is created, with a message the
caller understands.

**Designing modules (from experience and documentation, not measured).** A good module matches a unit that
changes and is owned together (a service's database, a network, a cluster), hides its internals behind a
few meaningful inputs, and outputs what callers need. Thin wrappers around a single resource add a layer
without adding a decision. Compose modules by passing IDs in (the network ID, the key ARN) rather than
having one module create what another owns.

Providers are configured by the caller:
- a shared module must not contain `provider` blocks, per the documentation;
- a module that has its own provider blocks cannot be used with `count`, `for_each` or `depends_on`, and
  removing its call removes the provider its resources need;
- a module that works across regions or accounts declares `configuration_aliases` in its
  `required_providers`, and the caller passes them with a `providers = { aws.dst = aws.west }` map.

Module calls take `count` and `for_each` like resources, which is how one module is stamped out per
region or tenant. A `depends_on` on a module call makes everything in it wait for the dependency. That
includes its data sources, which then read during apply instead of plan, producing `(known after apply)`
churn (E1). So prefer passing values in to `depends_on`.

On versions:
- **Reusable modules** should constrain only minimum Terraform and provider versions, per the
  version-constraint documentation.
- **Root modules** constrain providers with `~>`, and the committed `.terraform.lock.hcl` pins the exact
  provider builds (E1).

### Versioning and promotion (measured)

`envs/dev` and `envs/prod` were separate directories, each calling the module at `?ref=v1.0.0`, each with
its own state (`envs/dev/terraform.tfstate`, `envs/prod/terraform.tfstate`). Version v1.1.0 of the module
added one label to the container. Promoting it:

| Step | Result |
|---|---|
| dev changed to `?ref=v1.1.0`, plan without `init` | exit 1, `Error: Module source has changed` |
| `terraform init`, then plan in dev | `Plan: 1 to add, 0 to change, 1 to destroy.`, `module.app.docker_container.app must be replaced`, `+ labels { # forces replacement` |
| plan in prod, still on v1.0.0 | exit 0, `No changes.` |
| apply in dev | dev's container replaced; prod's untouched |

Two lessons. A module version is code: a "small" change (one label) replaced a container, so a module
upgrade is reviewed by its plan in each environment, not by its changelog. And pinning per environment is
what makes promotion possible: dev took the new version while prod, pinned to the old one, did not move.
The next step for prod is the same one-line change, reviewed with prod's own plan.

**How to version (from documentation).** Registry modules use semantic-version tags (`v1.0.4`) and are
called with a `version` argument, which works only for registry sources. A private registry (HCP Terraform,
Terraform Enterprise) gives internal modules the same. Git sources pin with `?ref=`, which accepts anything
`git checkout` does; a tag can be moved, so pin a commit SHA where that matters. A module in a subdirectory
of a repository is `git::https://...//modules/app?ref=...`, and a monorepo can tag modules separately
(`app/v1.2.0`).

Changing a source or version needs `terraform init`. That was measured for a Git ref; for registry versions
it is documented, as is `init -upgrade` for taking the newest version a constraint allows.

The dependency lock file records providers only. For modules, Terraform selects the newest version that
meets the constraint, so `version = "~> 1.0"` in an environment root lets a fresh `init` in CI pick up a new
module release that nobody reviewed for that environment. Pin modules exactly in environment roots
(`version = "1.2.3"`, or a commit SHA), and keep ranges for module-to-module constraints.

### Workspaces versus directories (measured)

One configuration whose volume name used `terraform.workspace`, applied in three workspaces:

```text
terraform workspace list      default, prod, staging   (current: prod)
.terraform/environment        prod
state files                   terraform.tfstate (default)
                              terraform.tfstate.d/prod/terraform.tfstate
                              terraform.tfstate.d/staging/terraform.tfstate
volumes                       e3-ws-default  e3-ws-prod  e3-ws-staging
TF_WORKSPACE=staging          overrides the selection
```

Workspaces give one state per workspace for the same code. That is also their limit:
- they share the same code, backend, credentials and module versions;
- the current workspace is a file in `.terraform` that nobody sees in a pull request;
- applying to the wrong one is one forgotten `workspace select` away.

The documentation says CLI workspaces are not suitable for system decomposition, nor as isolation for
deployments with separate credentials and access controls. So for environments, prefer directories (or
separate root configurations) that call the same modules. Each environment then gets its own backend and
credentials, its own module versions, and a diff in review. Their cost is repeated root code; keep each
environment root thin (a module call, a backend block completed with `-backend-config`, a `.tfvars` file),
or let a tool generate them.

CLI workspaces suit many identical copies under the same access. The documentation's example is copies
for testing a change; per-tenant stacks are the same idea, though that use is not from the documentation.
HCP Terraform's workspaces are a different thing: each has its own configuration, variables, state and
permissions, closer to a directory than to a CLI workspace. Mixing the two up is a common interview slip.

**Tools on top (from documentation, not measured).**
- **Terragrunt** is an open-source orchestrator for Terraform and OpenTofu. It runs many small root units,
  each with its own state, keeps their backend and input configuration DRY, and orders them by dependency.
- **HCP Terraform Stacks** replace the single root module with components (`*.tfcomponent.hcl`, built from
  modules) and deployments (`*.tfdeploy.hcl`, one per environment or region, each with its own state), run
  by HCP Terraform. The documentation lists limits of 20 deployments, 100 components and 10,000 resources
  per stack.

Both exist to manage many states without copying configuration.

### How big should a state be? (measured, partly)

Plan time for one state: the median of five plans, each in a new Terraform container, with the range of
the five in brackets elsewhere in the run output. All the `terraform_data` resources came from a single
`count` block; many separate blocks or modules were not measured. Runs 8 and 9:

| State | Plan (median of 5) | State file |
|---|---|---|
| empty configuration (container start and Terraform's fixed cost) | 0.62 to 0.90 s | |
| 10 `terraform_data` | 0.65 to 0.74 s | 5.4 KB |
| 1,000 `terraform_data` | 1.02 to 1.04 s | 513 KB |
| 2,500 `terraform_data` | 2.18 to 2.33 s | 1.29 MB |
| 5,000 `terraform_data` | 6.18 to 6.24 s | 2.58 MB |
| 500 Docker volumes | 1.55 to 1.56 s; with `-refresh=false` 1.29 to 1.36 s | 310 KB |

Terraform's own cost grew faster than the number of resources. Above the 10-resource plan, 1,000 resources
added 0.30 to 0.37 s and 5,000 added 5.50 to 5.53 s: 15 to 19 times as much for 5 times the resources
(15.1 in run 8, 18.5 in run 9). The ratio is rough, because the smaller figure is close to the container's
start-up jitter, but the 2,500 point (about 1.5 s above) shows the curve bending. These resources need no
API calls at all.

The refresh of 500 local Docker volumes added 0.2 to 0.3 s, and `-parallelism=50` made no measurable
difference. Both are too close to the noise for the lab to say more; presumably the local Docker API is
simply fast (not measured). A cloud provider's API adds network latency and rate limits to every refreshed
resource, which is why large cloud states take minutes to plan (not measured here).

State size also grows three other costs:
- **the lock:** one plan at a time for everything in it;
- **the blast radius:** one bad apply can touch all of it;
- **the review problem:** a plan nobody can read.

So split states along the lines that matter (from experience, not measured):
- by **blast radius**: the network and the database apart from the services that change daily;
- by **ownership**: one team, one state, one set of credentials;
- by **change frequency** and **lifecycle**: long-lived foundations apart from short-lived stacks;
- by **environment** and region.

Too many states cost wiring, ordering and repeated configuration. A common rule of thumb is a state that
plans in a minute or two and that one team owns. When plans get slow or people queue for the lock, it is
time to split, with `removed` and `import`, or `moved` within one state (E2).

### Wiring states together (measured)

A producer state created a network `e3-shared` and output its name, its ID and an `admin_token` (a
generated password, `sensitive = true`). Two consumers attached a container to the network:
- one read the name with `data "terraform_remote_state"` (backend `local`, the producer's state file);
- the other looked the network up with the Docker provider's `data "docker_network"`, by the fixed name
  `e3-shared`.

Both applied, and the remote-state consumer could read the token itself through its own output.

**A rename while the consumers were attached.** The producer renamed its network, which is a replacement.
Its apply failed after 30 s: `timeout while waiting for state to become 'removed'`. Both consumers'
containers were still attached to the network at that point, and Docker would not delete it. Afterwards:

| | Measured |
|---|---|
| the producer's state | network still `e3-shared`; output `network_name` already `e3-shared-v2`; output `network_id` unchanged |
| networks that existed | only `e3-shared` |
| remote-state consumer's next plan | `Plan: 1 to add, 0 to change, 1 to destroy`: move the container onto `e3-shared-v2`, which did not exist |
| data-source consumer's next plan | `No changes.` |

The output known at plan time (the new name, written straight from the configuration) had been saved
despite the failure. The output known only at apply time (the ID) had kept its old value. A likely
explanation, consistent with this but not from documentation, is that the planned values of outputs that
were already known are written into the state the apply starts from, and the failed apply then saved that
state. So after a failed apply, outputs computed from configuration may describe objects that do not
exist.

**A rename with the consumers detached (the control).** Both consumers were destroyed first, then the
producer renamed its network: `Apply complete! Resources: 1 added, 0 changed, 1 destroyed.`, leaving only
`e3-shared-v2`. Re-applied:
- the remote-state consumer followed it and put its container on `e3-shared-v2`;
- the data-source consumer, which names `e3-shared`, failed: `Could not find docker network: Error
  response from daemon: network e3-shared not found`.

Each coupling has its own failure:
- **`terraform_remote_state`** couples the consumer to the producer's state. It follows renames, but also
  stale values after a failed apply. The documentation adds that it needs read access to the entire state
  snapshot, secrets included; the token here proves it.
- **A data source** couples the consumer to the name or tag it looks up, which then has to be treated as a
  versioned interface. It saw the real network throughout, but broke when the name changed.

The documentation recommends publishing data for external consumption to a separate location wherever
possible:
- an SSM parameter, a Consul key, a Kubernetes config map, or DNS;
- in HCP Terraform and Terraform Enterprise, the `tfe_outputs` data source, which does not need full
  access to the other workspace's state.

The rename also showed the ordering problem across states. Here Docker refused to delete a network that
was in use. Other APIs may delete happily and leave consumers broken silently (a renamed DNS name or role).
So the producer adds the new object first, consumers move, and the producer removes the old one.

## Hands-on

```bash
bash labs/11-terraform/run-e3.sh        # about 6 minutes; needs Docker
KEEP=1 bash labs/11-terraform/run-e3.sh # keep the containers, volumes and network (the states are always kept in out/)
```

Commands the lab ran:

```bash
terraform init                                   # downloads git::...?ref= modules into .terraform/modules
terraform workspace new|list|show;  TF_WORKSPACE=NAME terraform ...
terraform plan -refresh=false
terraform output -raw NAME                       # on a consumer reading terraform_remote_state
docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' NETWORK
```

Break-it exercises (predict first):

1. Move the `v1.0.0` tag to the v1.1.0 commit in the module repository and run `init` in prod. What does
   prod plan, and what does that say about pinning by tag?
2. Add a provider block inside the module, then add `count = 2` to the module call. What does Terraform say?
3. Run `apply` in the wrong workspace on purpose. What in the output would have warned you?
4. Give the producer's network `create_before_destroy`. Does the rename then succeed with the consumers
   attached, and what do they plan?
5. Split the 5,000 `terraform_data` into five states of 1,000. How does the total plan time compare?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `Module source has changed` | Source or ref edited, not reinstalled | The error on plan | `terraform init` (`-upgrade` for registry ranges) |
| A module upgrade replaces resources | The new version changes a forcing attribute | `must be replaced` in each environment's plan | Review per environment; `moved` blocks inside the module for refactors |
| A module changed in CI that nobody upgraded | A version range in a root; modules are not in the lock file | `init` output shows a newer version | Pin modules exactly in environment roots |
| Prod changed when only dev was meant to | Shared workspace code, the wrong workspace, or an unpinned module | `workspace show`; the source line | Directories per environment; exact pins |
| Plans take minutes; people wait for the lock | State too big; slow provider APIs | Plan timings; lock waits | Split by blast radius and ownership |
| A consumer plans changes nobody made | It reads another state's outputs, which changed or went stale after a failed apply | `terraform_remote_state` in the diff | Data sources or published values; order changes across states |
| A consumer cannot find a dependency | The name or tag it looks up changed | `Could not find ...` | Treat names and tags as a versioned interface |
| A producer cannot replace a shared object | Other states' resources still use it | A timeout, or a provider-specific error (only the timeout was measured) | Create the new one first, migrate consumers, then remove |
| Secrets readable by every consumer | `terraform_remote_state` needs the whole state | Sensitive outputs readable downstream | Publish only what is needed elsewhere |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Directories per environment | Separate state, credentials, versions; visible in review | Some repeated root code (keep roots thin) |
| CLI workspaces | One configuration, quick copies | Same backend and credentials; invisible selection |
| Terragrunt | Many small states, DRY configuration, dependency order | Another tool and its conventions |
| HCP Terraform Stacks | Components and deployments managed together | HCP Terraform only; stack limits |
| Monorepo (modules and environments together) | Atomic changes across modules, one search, per-module tags possible | Access control by CODEOWNERS, CI that runs only for changed modules |
| Polyrepo (modules in their own repositories) | Independent owners and release cadence | Version drift, cross-repository changes |
| `terraform_remote_state` | Built in, follows the producer | Full state access; follows stale values too |
| Data sources | No access to the other state; reads the real object | A name or tag contract that can break |
| Published values (SSM, Consul, DNS, `tfe_outputs`) | Least privilege, explicit interface | Another store to run |

## Production concerns

- **Pin modules exactly in environment roots** (a registry version or a Git commit SHA): modules are not in
  the lock file. Promote by changing the pin one environment at a time, each with its own reviewed plan.
- **One root per environment** (and per region where it matters), each with its own backend and
  credentials; CLI workspaces only for identical copies under the same access.
- **Size states by blast radius and ownership**, watch plan time and lock waits, and split before they hurt.
- **Wire states through published values or data sources**, treat the names as an interface, and order
  changes across states explicitly.
- **Give modules contracts**: validation on inputs, few outputs, providers configured by the caller, and
  tests before release (E4).

## Common misconceptions

- **"A minor module version is safe."** One added label replaced a container.
- **"Changing the ref is enough."** Plan failed with `Module source has changed` until `init`.
- **"The lock file pins my modules."** It records providers only; a module range can move on any `init`.
- **"Workspaces are environments."** They shared the code and backend; only the state file differed.
- **"Plan time is about API calls."** 5,000 resources with no API at all took about 6 s to plan.
- **"Outputs describe what exists."** After a failed apply, an output known at plan time named a network that did not exist.

## Interview section

### Say it out loud (about 60 seconds)

> I size states by blast radius and ownership: one team, one lifecycle, a plan that finishes in a minute or
> two. In a lab, plan time for resources that need no API calls went from about a second at a thousand to
> about six at five thousand, and cloud APIs add their latency on top. Environments are separate
> directories calling the same modules, pinned exactly, because modules are not in the lock file; each has
> its own state and credentials. Promotion is changing the pin one environment at a time: in the lab a
> release that only added a label replaced dev's container while pinned prod planned nothing. Between
> states, terraform_remote_state needs the whole state (the consumer read a sensitive token) and follows
> stale outputs after a failed apply; a data source sees the real object but breaks on a rename; publishing
> values is the cleanest interface.

### Fundamental

**Q1. Workspaces or directories for dev, staging and production?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** what CLI workspaces actually share.

**Strong answer.** Directories, meaning separate root configurations that call the same modules.

What workspaces share, measured in a lab:
- three workspaces kept their states under `terraform.tfstate.d/NAME`;
- they used the same code and backend;
- the current workspace was a file in `.terraform`, and `TF_WORKSPACE` overrode it.

That means the same credentials and module versions for every environment, and a selection nobody sees in
review. The documentation says CLI workspaces are not isolation for deployments with separate credentials
and access controls. Directories give each environment its own backend, credentials, pins and a visible
diff. Their cost is repeated root code, which thin roots (a module call, `-backend-config`, a `.tfvars`
file) or a tool such as Terragrunt keep small.

Workspaces fit identical copies under the same access. HCP Terraform workspaces are different: each has its
own configuration, variables and permissions, closer to a directory.

</details>

**Q2. How do you version and release Terraform modules?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** pinning, the lock file's scope, and upgrade review.

**Strong answer.** Use semantic-version tags:
- registry modules (public, or a private registry in HCP Terraform or Terraform Enterprise) with `version`;
- Git modules with `?ref=` to a tag or, where tags could move, a commit SHA;
- per-module tags (`app/v1.2.0`) and `//subdir` sources for a monorepo.

Environment roots pin exactly, because the lock file records only providers, so a range lets any `init`
take a new module version. Changing the pin needs `init`: in a lab, plan failed with "Module source has
changed" until it ran. Then read each environment's plan, because module changes are code changes: a
version that only added a label forced a container replacement. So test modules before release (E4), call
out forcing changes in the changelog (or bump the major version), and ship `moved` blocks with refactors.
Tools such as Renovate can open the pin bumps as pull requests (not measured).

</details>

### Senior

**Q3. How big should a Terraform state be?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the costs on both sides of splitting.

**Strong answer.** Small enough that a plan is fast and readable and one team owns it; large enough that
things which change together are applied together.

Big states cost:
- plan time: in a lab, 5,000 resources in one `count` block, with no API calls, took about 6 s to plan,
  against about 1 s for 1,000, and cloud APIs add latency and rate limits per refreshed resource;
- lock contention;
- blast radius.

Small states cost wiring, ordering and repeated configuration. So split by blast radius (network and data
apart from daily-changing services), ownership, lifecycle, environment and region, along an interface you
can version. Split when plans get slow or people queue for the lock. Move resources with `removed` and
`import`, not `-target` habits.

</details>

**Q4. How do you promote an infrastructure change from dev to production?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** pinned modules, per-environment review, and what promotion cannot undo.

**Strong answer.**
1. Make the change in a versioned module, release a version, and move the exact pin one environment at a
   time. Each move is its own pull request, with that environment's saved plan (`plan -out`), and the
   apply applies that plan. In a lab, dev moved to v1.1.0 and planned a replacement, while prod, still on
   v1.0.0, planned nothing.
2. Promote provider upgrades and the lock file the same way.
3. Apply from CI with per-environment credentials, and wait for dev and staging to be healthy before prod.
4. Keep environments from drifting apart: thin environment roots instead of copied ones, short gaps
   between pins, and scheduled drift-detection plans.

Rollback means reverting the pin, which does not undo a replacement or lost data, so forcing changes need
their own plan of action.

</details>

### Staff

**Q5. Two teams' Terraform states depend on each other. How do you design the boundary?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** coupling, least privilege, and change ordering across states.

**Strong answer.** Make the dependency an explicit, versioned interface. What the lab showed about each
option:

- **`terraform_remote_state`** couples the consumer to the producer's whole state.
  - It needs read access to all of it; the consumer read a sensitive token.
  - It follows stale values: after a failed producer apply, an output known at plan time named a network
    that did not exist, and the consumer planned to join it.
  - It does follow a successful rename automatically.
- **A data source** couples the consumer to a name or tag. It saw the real network through the failure,
  but failed with "network e3-shared not found" after a successful rename.
- **Published values**, the documentation's recommendation: the producer writes them deliberately (SSM,
  Consul, a config map, DNS; `tfe_outputs` in HCP Terraform and Terraform Enterprise). The consumer reads
  only those.

Then agree change ordering. In the lab, the producer could not replace a network the consumers used, and
its apply timed out; other APIs would have deleted it and broken them silently. Producers add the new
thing first, consumers move, producers remove the old one.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Modules (measured) | `init` cloned `git::...?ref=v1.0.0` into `.terraform/modules/app`, recorded in `modules.json`; resources at `module.app.*`; validation rejected bad input at plan |
| Promotion (measured) | ref changed: `Module source has changed` until `init`; v1.1.0 (one label) replaced dev's container; prod on v1.0.0 `No changes` |
| Pinning (documentation) | lock file = providers only; pin modules exactly in environment roots (version or SHA) |
| Workspaces (measured) | states in `terraform.tfstate.d/NAME`; current in `.terraform/environment`; `TF_WORKSPACE` overrides; same code and backend |
| State size (measured) | median plan about 0.7 s (10), 1.0 s (1,000), 2.2 to 2.3 s (2,500), 6.2 s (5,000 `terraform_data`); 15 to 19 times the time above a 10-resource plan for 5 times the resources |
| Remote state (measured) | the consumer read a sensitive token; after a failed producer apply the plan-time output named a missing network (the ID output kept its old value); a successful rename was followed |
| Data source (measured) | saw the real network through the failure; failed with `network e3-shared not found` after a successful rename |

## Self-check

<details markdown="1"><summary>1. What did terraform init record for a Git module?</summary>

`.terraform/modules/modules.json`: the key `app`, the source with its `?ref=`, and the directory
`.terraform/modules/app` holding the clone.

</details>

<details markdown="1"><summary>2. Why did a module version that only added a label replace a container?</summary>

Container labels force replacement in the Docker provider; module changes act through the resources they
change, so each environment's plan must be read.

</details>

<details markdown="1"><summary>3. Why pin modules exactly in an environment root when providers can use ~>?</summary>

The lock file pins provider builds, not modules; with a module range, any `init` can take a newer module
version.

</details>

<details markdown="1"><summary>4. What went wrong for each consumer, and when?</summary>

The remote-state consumer followed a stale plan-time output after the producer's failed apply (and
followed the successful rename correctly). The data-source consumer was fine after the failure but broke
when the name it looked up changed.

</details>

<details markdown="1"><summary>5. Five times as many resources took how much longer to plan?</summary>

15 to 19 times as long above a 10-resource plan (1,000 to 5,000 `terraform_data` in one `count` block), with
no API calls; large states get slow even before provider latency.

</details>

## Sources

- Terraform documentation: module sources (Git `ref`, subdirectories, registry `version`, `init` after a
  source change). <https://developer.hashicorp.com/terraform/language/modules/sources>
- Terraform documentation: providers within modules (no provider blocks in shared modules;
  `configuration_aliases`). <https://developer.hashicorp.com/terraform/language/modules/develop/providers>
- Terraform documentation: version constraints (advice for reusable and root modules), the dependency lock
  file (providers only), publishing modules (semantic-version tags).
  <https://developer.hashicorp.com/terraform/language/expressions/version-constraints>,
  <https://developer.hashicorp.com/terraform/language/files/dependency-lock>,
  <https://developer.hashicorp.com/terraform/registry/modules/publish>
- Terraform documentation: workspaces (when not to use them; `terraform.tfstate.d`; HCP Terraform
  workspaces). <https://developer.hashicorp.com/terraform/language/state/workspaces>,
  <https://developer.hashicorp.com/terraform/cli/workspaces>
- Terraform documentation: the `terraform_remote_state` data source (full state access, publishing values,
  `tfe_outputs`). <https://developer.hashicorp.com/terraform/language/state/remote-state-data>
- Terraform documentation: Stacks. <https://developer.hashicorp.com/terraform/language/stacks>
- Terragrunt. <https://terragrunt.com/>
