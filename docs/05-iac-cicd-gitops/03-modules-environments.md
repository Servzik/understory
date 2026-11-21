# E3 Modules, environments and blast radius

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-21
**Prerequisites:** [E1](01-terraform-core.md) (graph, plan), [E2](02-state.md) (state, backends,
workspaces, `moved`).

**Progress**

- [ ] I can design a module's boundary, inputs and outputs, and version it
- [ ] I can promote a change through environments, and say why directories usually beat workspaces
- [ ] I can say how big a state should be, and what splitting costs
- [ ] I can wire states together, and know what `terraform_remote_state` exposes
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Terraform is easy at ten resources and hard at ten thousand. The difficulty is structure: which code is
shared as modules, how the same code reaches dev, staging and production at different versions, how much
infrastructure one state (and one plan, one lock, one mistake) covers, and how separate states depend on
each other. Interviewers ask "how big should a state be?", "workspaces or directories?", "how do you
promote a change?" and "how do you version modules?" because these are the decisions that decide the
blast radius of every later change. Most of this chapter is design; the parts that can be measured
cheaply were measured.

## Mental model

```text
 module   = a directory of .tf files with inputs (variables), outputs and resources; called by source,
            pinned by version (registry) or ref (Git); its resources live at module.NAME.TYPE.NAME
 root     = what you run plan in: one root module = one state = one lock = one blast radius
 environments
   directories:  envs/dev, envs/prod  -> separate roots, states, backends, credentials, module versions
   workspaces:   one root, several states (terraform.tfstate.d/NAME); same code, same backend
 promotion = the same module version moves dev -> staging -> prod, one reviewed change at a time
 wiring between states
   terraform_remote_state  (reads another state's outputs; needs read access to all of that state)
   data sources            (look the real object up by name or tag; no access to the other state)
   published values        (SSM, Consul, a config map; written by one, read by the other)
 state size: big = slow plans, lock contention, wide blast radius; small = more wiring, ordering problems
```

## How it actually works

### The lab

The lab script ([lab page](../labs/terraform.md), `run-e3.sh`) uses the E1 setup: Terraform 1.17.1 in the
`hashicorp/terraform` image, the Docker socket mounted, containers, volumes and networks as real
objects. A local Git repository in the work folder holds an `app` module with two tags, so sourcing,
pinning and promotion run offline. Figures are from runs 6 and 7 of the published script, which passed 7
of 7 checks each (runs 1 to 5 were of earlier versions; the lab page lists what changed).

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

**Designing modules (from experience and documentation, not measured).** A good module matches a unit
that changes and is owned together (a service's database, a network, a cluster), hides its internals
behind a few meaningful inputs, and outputs what callers need. Thin wrappers around a single resource add
a layer without adding a decision. Configure providers in the root module, not in reusable modules
(modules receive providers from their caller). Reusable modules should constrain only minimum Terraform
and provider versions; root modules pin (the version-constraint documentation's advice).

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
upgrade is reviewed by its plan in each environment, not by its changelog. And pinning per environment
is what makes promotion possible: dev took the new version while prod, pinned to the old one, did not
move. The next step for prod is the same one-line change, reviewed with prod's own plan.

**How to version (from documentation).** Registry modules are versioned with semantic-version tags (`v1.0.4`)
and called with a `version` constraint (`~> 1.0`); the `version` argument works only for registry
sources. Git sources pin with `?ref=` (a tag, branch or commit); a tag can be moved, so pin a commit SHA
where that matters. Changing a source or version needs `terraform init` (or `init -upgrade` to take the
newest version a constraint allows), exactly as measured.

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

Workspaces give one state per workspace for the same code. That is also their limit: the same code, the
same backend, the same credentials, the same module versions, and the current workspace is a file in
`.terraform` that nobody sees in a pull request. Applying to the wrong one is one forgotten `workspace
select` away. The documentation says workspaces are not appropriate for system decomposition or for
deployments that need separate credentials and access controls. So for environments, prefer directories
(or separate root configurations) that call the same modules: each environment gets its own backend and
credentials, its own module versions, and a diff in review. Workspaces suit many identical copies of one
thing with the same access, such as short-lived test environments or per-tenant stacks.

**Tools on top (from documentation, not measured).** Terragrunt is an open-source orchestrator for
Terraform and OpenTofu that runs many small root units, each with its own state, keeps their backend and
input configuration DRY, and orders them by dependency. HCP Terraform's Stacks replace the single root
module with components (`*.tfcomponent.hcl`, built from modules) and deployments (`*.tfdeploy.hcl`, one per
environment or region, each with its own state), run by HCP Terraform; the documentation lists limits of 20
deployments, 100 components and 10,000 resources per stack. Both exist to manage many states without
copying configuration.

### How big should a state be? (measured, partly)

Plan time for one state, median of five plans each (wall time, including 0.65 to 0.72 s to start the
Terraform container), in runs 6 and 7:

| State | Plan | State file |
|---|---|---|
| empty | 0.65 to 0.72 s | |
| 10 `terraform_data` | 0.65 to 0.76 s | 5.4 KB |
| 1,000 `terraform_data` | 1.14 to 1.18 s | 513 KB |
| 5,000 `terraform_data` | 6.25 to 8.63 s | 2.58 MB |
| 10 Docker volumes | 1.12 to 1.21 s | 6.5 KB |
| 500 Docker volumes | 1.65 to 3.06 s; with `-refresh=false` 1.32 to 1.57 s | 310 KB |

Two things show. Terraform's own cost grew faster than the number of resources: five times as many
`terraform_data` resources took twelve to seventeen times as long to plan above the fixed cost (about
0.45 s at 1,000, 5.6 to 7.9 s at 5,000), for resources that need no API calls at all. And refresh cost
depends on the provider's API: refreshing 500 local Docker volumes added between 0.1 and 1.7 s in the two
runs, small and noisy, because the local Docker API answers in milliseconds (the lab's check asserts only
the `terraform_data` growth). A cloud provider's API adds network latency and rate limits to every refreshed resource,
which is why large cloud states take minutes to plan (not measured here). State size also grows the lock
(one plan at a time for everything in it), the blast radius (one bad apply can touch all of it), and the
review problem (a plan nobody can read).

So split states along the lines that matter (from experience, not measured): by **blast radius** (the
network and the database apart from the services that change daily), by **ownership** (one team, one
state, one set of credentials), by **change frequency** and **lifecycle** (long-lived foundations apart
from short-lived stacks), and by **environment** and region. Too many states cost wiring, ordering and
duplicated configuration. A common rule of thumb is a state that plans in a minute or two and that one
team owns; when plans get slow or people queue for the lock, it is time to split (with `removed` and
`import`, or `moved` within one state; E2).

### Wiring states together (measured)

A producer state created a network `e3-shared` and output its name and an `admin_token` (a generated
password, `sensitive = true`). Two consumers attached a container to that network: one read the name with
`data "terraform_remote_state"` (backend `local`, the producer's state file), the other looked the network
up with the Docker provider's `data "docker_network"` by name. Both applied.

| What was measured | `terraform_remote_state` consumer | data-source consumer |
|---|---|---|
| reading the producer's sensitive token through an output | yes, the token itself | not possible: it reads the network, not the state |
| the producer renames its network (a replacement) while both consumers' containers use it | one producer apply, which failed after 30 s: `timeout while waiting for state to become 'removed'` | (the same apply) |
| the producer's state afterwards | the network still `e3-shared`, but the output `network_name` already `e3-shared-v2`, a network that did not exist | |
| the consumers' next plan | `Plan: 1 to add, 0 to change, 1 to destroy`: replace the container onto `e3-shared-v2` | `No changes.` |

`terraform_remote_state` hands the consumer every root output of the other state, sensitive ones
included, and the documentation says it needs read access to the entire state snapshot, with its secrets,
and recommends against it where sensitive data is involved. It also couples the consumer to the
producer's *state*, not to the real object: after the failed apply the output advertised a network that
did not exist, and the consumer planned to replace its container onto it. The data source read the real
network, which still existed, and planned nothing. The failure itself shows the other side of coupling:
a producer cannot replace an object that other states' resources depend on; ordering across states is a
process problem (change consumers first, or create the new object before removing the old one).

The documentation's recommended pattern is to publish values for consumption in a separate place (an
SSM parameter, a Consul key, a Kubernetes config map, DNS), or in HCP Terraform the `tfe_outputs` data
source, which does not need access to the whole state; or, as here, look the object up by name or tag.

## Hands-on

```bash
bash labs/11-terraform/run-e3.sh        # about 5 minutes; needs Docker
KEEP=1 bash labs/11-terraform/run-e3.sh # keep the containers, volumes, network and states
```

Commands the lab ran:

```bash
terraform init                                   # downloads git::...?ref= modules into .terraform/modules
terraform workspace new|list|show;  TF_WORKSPACE=NAME terraform ...
terraform plan -refresh=false;  terraform plan -parallelism=50
terraform output -raw NAME                       # on a consumer reading terraform_remote_state
```

Break-it exercises (predict first):

1. Move the `v1.0.0` tag to the v1.1.0 commit in the module repository and run `init` in prod. What does
   prod plan, and what does that say about pinning by tag?
2. Add a provider block inside the module. What does Terraform say when you later remove the module call?
3. Run `apply` in the wrong workspace on purpose. What in the output would have warned you?
4. Make the producer create the new network before destroying the old one (`create_before_destroy`). Does
   the rename then succeed, and what do the consumers plan?
5. Split the 500 volumes into two states with `removed` and `import`. How do the two plan times compare?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `Module source has changed` | Source or ref edited, not reinstalled | The error on plan | `terraform init` (`-upgrade` for registry ranges) |
| A module upgrade replaces resources | The new version changes a forcing attribute | `must be replaced` in each environment's plan | Review per environment; `moved` blocks inside the module for refactors |
| Prod changed when only dev was meant to | Shared workspace code, wrong workspace, or an unpinned module | `workspace show`; the source line | Directories per environment; pin versions |
| Plans take minutes; people wait for the lock | State too big; slow provider APIs | Plan timings; lock waits | Split by blast radius and ownership |
| A consumer plans changes nobody made | It reads another state's outputs, which changed (or went stale after a failed apply) | `terraform_remote_state` in the diff | Data sources or published values; order changes across states |
| A producer cannot replace a shared object | Other states' resources still use it | Timeout or "in use" errors | Create before destroy, migrate consumers first |
| Secrets readable by every consumer | `terraform_remote_state` needs the whole state | Sensitive outputs readable downstream | Publish only what is needed elsewhere |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Directories per environment | Separate state, credentials, versions; visible in review | Some repeated root code |
| Workspaces | One configuration, quick copies | Same backend and credentials; invisible selection |
| Terragrunt | Many small states, DRY configuration, dependency order | Another tool and its conventions |
| HCP Terraform Stacks | Components and deployments managed together | HCP Terraform only; stack limits |
| Monorepo (modules and environments together) | Atomic changes, easy search | Release one module, release all; access control is coarse |
| Polyrepo (modules in their own repositories) | Independent versions and owners | Version drift, cross-repo changes |
| `terraform_remote_state` | Built in, simple | Full state access, coupling to the other state |
| Data sources or published values | Decoupled, least privilege | Lookups by name or tag; another store |

## Production concerns

- **Pin modules** (registry versions, or Git commit SHAs) per environment, and promote by changing the pin,
  one environment at a time, each with its own reviewed plan.
- **One root per environment** (and per region where it matters), each with its own backend and
  credentials; workspaces only for identical copies under the same access.
- **Size states by blast radius and ownership**, watch plan time and lock waits, and split before they
  hurt.
- **Wire states through data sources or published values**, not by reading whole states; order changes
  across states explicitly.
- **Give modules contracts**: validation on inputs, few outputs, providers configured by the caller.

## Common misconceptions

- **"A minor module version is safe."** One added label replaced a container.
- **"Changing the ref is enough."** Plan failed with `Module source has changed` until `init`.
- **"Workspaces are environments."** They shared the code and backend; only the state file differed.
- **"Plan time is about API calls."** 5,000 resources with no API at all took 6 to 9 s to plan.
- **"`terraform_remote_state` only exposes outputs I choose."** It needs the whole state, and the consumer read a sensitive token.
- **"Outputs describe what exists."** After a failed apply the output named a network that did not exist.

## Interview section

### Say it out loud (about 60 seconds)

> I size states by blast radius and ownership: one team, one lifecycle, a plan that finishes in a minute or
> two. In a lab, plan time for resources that need no API calls went from about a second at a thousand to
> six to nine seconds at five thousand, and cloud APIs add their latency on top. Environments are separate
> directories that call the same pinned modules, each with its own state and credentials; workspaces share
> code and backend, so I keep them for identical copies. Promotion is changing the module pin one
> environment at a time: in the lab, a new module version that only added a label replaced dev's container
> while prod, still pinned, planned nothing. Between states I avoid terraform_remote_state: it needed the
> whole state, the consumer could read a sensitive token, and after a failed apply it followed an output
> naming a network that did not exist, while a data-source lookup saw the real one.

### Fundamental

**Q1. Workspaces or directories for dev, staging and production?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** what workspaces actually share.

**Strong answer.** Directories (separate root configurations calling the same modules). Workspaces give
one state per workspace but share everything else: in a lab, three workspaces had states under
`terraform.tfstate.d/NAME`, the same code and backend, and the current workspace was just a file in
`.terraform` (and `TF_WORKSPACE` overrode it). That means the same credentials for every environment, the
same module versions, and a selection nobody sees in review. The documentation says workspaces do not fit
deployments that need separate credentials and access controls. Directories give each environment its own
backend, credentials, pins and a visible diff. Workspaces are fine for identical copies under the same
access: preview environments, per-tenant stacks.

</details>

**Q2. How do you version and release Terraform modules?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** pinning and upgrade review.

**Strong answer.** Semantic-version tags; registry modules with `version` constraints, Git modules with
`?ref=` to a tag or, where tags could move, a commit SHA. Callers pin, especially roots per environment.
Changing the pin needs `init`: in a lab plan failed with "Module source has changed" until it ran. Then
read each environment's plan, because module changes are code changes: a version that only added a label
forced a container replacement. A changelog says what changed; the plan says what it will do. Inside the
module, refactors ship with `moved` blocks so callers' resources are not destroyed.

</details>

### Senior

**Q3. How big should a Terraform state be?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the costs on both sides of splitting.

**Strong answer.** Small enough that a plan is fast and readable and one team owns it; large enough that
things which change together are applied together. Big states cost plan time (in a lab 5,000 resources
with no API calls took 6 to 9 s to plan, against about 1.2 s for 1,000, and cloud APIs add latency and rate
limits per refreshed resource), lock contention, and blast radius. Small states cost wiring, ordering and
repeated configuration. So split by blast radius (network and data apart from daily-changing services),
ownership, lifecycle, environment and region, and split when plans get slow or people queue for the lock.
Move resources between states with `removed` and `import`.

</details>

**Q4. How do you promote an infrastructure change from dev to production?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** pinned modules, per-environment review, and order.

**Strong answer.** Make the change in a versioned module, release a version, and move the pin one
environment at a time, each as its own pull request with that environment's plan attached. In a lab, dev
moved to v1.1.0 and planned a replacement, while prod, still pinned to v1.0.0, planned nothing; the prod
step is the same one-line change, reviewed against prod's own plan (prod may differ in data or scale).
Gate the apply on the plan, run applies from CI with per-environment credentials, and wait for dev and
staging to be healthy before prod. Hotfixes go the same way, faster, not around it.

</details>

### Staff

**Q5. Two teams' Terraform states depend on each other. How do you design the boundary?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** coupling, least privilege, and change ordering across states.

**Strong answer.** Make the dependency an interface, not shared state. `terraform_remote_state` needs read
access to the entire other state; in a lab the consumer could read the producer's sensitive token, and
after the producer's failed apply its output named a network that did not exist, which the consumer then
planned to join. Prefer a data source that finds the real object by name or tag (that consumer saw the real
network and planned nothing), or values the producer publishes deliberately (SSM, Consul, a config map, DNS;
`tfe_outputs` in HCP Terraform). Then agree change ordering: in the lab the producer could not replace a
network the consumer's container used, and its apply timed out. Producers add the new thing first,
consumers move, producers remove the old one; and the interface is versioned like an API.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Modules (measured) | `init` cloned `git::...?ref=v1.0.0` into `.terraform/modules/app`, recorded in `modules.json`; resources at `module.app.*`; validation rejected bad input at plan |
| Promotion (measured) | ref changed: `Module source has changed` until `init`; v1.1.0 (one label) replaced dev's container; prod on v1.0.0 `No changes` |
| Workspaces (measured) | states in `terraform.tfstate.d/NAME`; current in `.terraform/environment`; `TF_WORKSPACE` overrides; same code and backend |
| State size (measured) | plan 0.65 to 0.76 s (10), 1.14 to 1.18 s (1,000), 6.25 to 8.63 s (5,000 `terraform_data`); refreshing 500 local Docker volumes added 0.1 to 1.7 s |
| Remote state (measured) | the consumer read a sensitive token; after a failed producer apply, the output named a network that did not exist |
| Data source (measured) | looked the network up by name; no change when the producer's apply failed |
| Rules | directories per environment, pinned modules, states by blast radius and ownership, data sources over remote state |

## Self-check

<details markdown="1"><summary>1. What did terraform init record for a Git module?</summary>

`.terraform/modules/modules.json`: the key `app`, the source with its `?ref=`, and the directory
`.terraform/modules/app` holding the clone.

</details>

<details markdown="1"><summary>2. Why did a module version that only added a label replace a container?</summary>

Container labels force replacement in the Docker provider; module changes act through the resources they
change, so each environment's plan must be read.

</details>

<details markdown="1"><summary>3. What do workspaces share, and what do they not?</summary>

They share the code, backend and credentials; each has its own state (`terraform.tfstate.d/NAME` locally).
The current selection is a file in `.terraform`.

</details>

<details markdown="1"><summary>4. Why is terraform_remote_state a risky interface?</summary>

It needs read access to the whole state (the consumer read a sensitive token), and it follows the
producer's state, which after a failed apply named an object that did not exist.

</details>

<details markdown="1"><summary>5. Five times as many resources took how much longer to plan, and why does that matter?</summary>

Twelve to seventeen times as long above the fixed cost (1,000 to 5,000 `terraform_data`), with no API
calls; large states get slow even before provider latency.

</details>

## Sources

- Terraform documentation: module sources (Git `ref`, registry `version`, `init` after a source change).
  <https://developer.hashicorp.com/terraform/language/modules/sources>
- Terraform documentation: version constraints (advice for reusable and root modules); publishing modules
  (semantic-version tags). <https://developer.hashicorp.com/terraform/language/expressions/version-constraints>,
  <https://developer.hashicorp.com/terraform/registry/modules/publish>
- Terraform documentation: workspaces (when not to use them; `terraform.tfstate.d`).
  <https://developer.hashicorp.com/terraform/language/state/workspaces>,
  <https://developer.hashicorp.com/terraform/cli/workspaces>
- Terraform documentation: the `terraform_remote_state` data source (full state access, alternatives).
  <https://developer.hashicorp.com/terraform/language/state/remote-state-data>
- Terraform documentation: Stacks. <https://developer.hashicorp.com/terraform/language/stacks>
- Terragrunt. <https://terragrunt.com/>
