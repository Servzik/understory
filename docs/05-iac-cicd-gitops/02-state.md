# E2 State: backends, locking, drift, import, refactoring

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-21
**Prerequisites:** [E1](01-terraform-core.md) (plan, refresh, addresses in state). Drift, the refresh and
`-refresh-only` were measured in [E1](01-terraform-core.md#what-plan-compares-measured); this chapter is
about the state itself.

**Progress**

- [ ] I can say what the state file holds, and what serial and lineage protect
- [ ] I can explain what happens with two concurrent applies, and with an apply that is killed
- [ ] I can rename, re-key, adopt and release resources without destroying them (`moved`, `import`, `removed`)
- [ ] I can recover from lost or corrupted state, and I know which secrets end up in state
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

State is Terraform's memory: the map from each address in the configuration to a real object's ID and its
last known attributes. Most serious Terraform incidents are state incidents: two applies at once, a
pipeline killed halfway, a refactor that renamed a resource and so destroyed it, a state file lost or
overwritten, a database password found in a state bucket. Interviewers ask "what happens with two
concurrent applies?", "how do you recover a lost state?", "how do you rename a resource without
destroying it?" and "what secrets end up in state?" because the answers separate people who have operated
Terraform from people who have only written it.

## Mental model

```text
 state = { version, terraform_version, serial (grows with each write), lineage (fixed at creation),
           resources: [ { address, provider, instances: [ { attributes (everything the provider
           returned, secrets included), status (e.g. tainted), schema_version, dependencies } ] } ] }

 where it lives    local file (terraform.tfstate + .backup) | a backend: S3, GCS, azurerm, pg, ...
                   (HCP Terraform is configured with a cloud block instead of a backend)
 who may write     one operation at a time: the backend's lock (file lock, S3 lock file, pg advisory lock)
 what it maps      address  ──────▶  real object ID
                    change the address without telling Terraform  =  destroy + create
                    tell it:  moved { from, to }      (same object, new address)
                              import { to, id }       (adopt an object Terraform never created)
                              removed { from }        (forget it, optionally without destroying it)
 protections       serial and lineage checks on push, the lock, the backup, backend versioning
```

## How it actually works

### The lab

The lab script ([lab page](../labs/terraform.md), `run-e2.sh`) uses the E1 setup: Terraform 1.17.1 in
the `hashicorp/terraform` image, the Docker socket mounted, and Docker containers (`busybox`) as the real
objects. A PostgreSQL 17.12 container serves as a remote backend through Terraform's `pg` backend, so
locking, workspaces and a killed apply can be seen against remote state without a cloud account. The
`pg` backend here is configured partially: the configuration says only `backend "pg" {}` and the
connection string comes from `PG_CONN_STR`, which is how backend credentials are kept out of code.
Figures are from runs 7 and 8 of the published script, which passed 12 of 12 checks each; earlier runs
are named where they are cited.

### The state file (measured)

After one apply of one container, `terraform.tfstate` was JSON with `version 4`, `terraform_version
1.17.1`, `serial 1` and a `lineage` UUID. The container's entry held 80 attributes (its ID, image, every
setting the provider returned) and a `schema_version` of 2 (the provider's schema version for that
resource type, used to upgrade old state). After a second apply that added a container, the serial was
3, not 2, so that apply wrote the state more than once (when exactly was not measured); the lineage was
unchanged, and `terraform.tfstate.backup` held the previous state (serial 1, one resource). The serial
orders versions of one state; the lineage says which state it is. Both matter when state is pushed or
restored (below).

### Concurrent applies and locking (measured)

**Local backend.** While one apply ran (a 15 s provisioner), a second apply, started from another
container on the same folder, failed:

```text
Error: Error acquiring the state lock
Error message: resource temporarily unavailable
Lock Info:
  ID:        LOCK_ID
  Path:      terraform.tfstate
  Operation: OperationTypeApply
  Who:       root@CONTAINER
  Version:   1.17.1
```

(`ID` and `Who` vary per run.) The local backend takes an operating-system file lock on the state file
and writes the holder's details to `.terraform.tfstate.lock.info` beside it. When an apply was killed with
`docker kill`, the `.lock.info` file stayed behind, but the next plan ran: the file lock had died with the
process, and the leftover file is only information.

**A remote backend: PostgreSQL.** The state was a row in the table `terraform_remote_state.states`, named
after the workspace (`default`, 784 bytes). While an apply ran, `pg_locks` showed one advisory lock; with
no Terraform running, none. A second apply failed with `Error acquiring the state lock`, `Workspace is
already locked: default`. A plan with `-lock-timeout=60s`, started about 7 s into a 20 s apply, printed
`Acquiring state lock` and waited: it took 15.8 to 16.0 s in total against 0.67 to 0.71 s for a plan with
no lock held, finished about 2.5 s after the apply did, and planned `No changes.` for the new value, so it had
read the state the apply wrote. The `pg` backend locks with PostgreSQL advisory locks, which belong to the
database session; the documentation says they are released when the session ends and that
`force-unlock` is not supported for it. In the lab, a plan straight after a killed apply ran without any
lock error.

What two concurrent applies do, then: with a locking backend, the second one fails (or waits, with
`-lock-timeout`) and nothing is corrupted. Without locking (`-lock=false`, or a backend without it) both
would read the same state and change real objects, and the last state write would win, losing the first
apply's objects from state while they exist (orphans); that case was not run. Locks cover one operation
each; they are not held from a reviewed plan to its apply, which is why stale saved plans are refused (E1).

**S3 and the others (from documentation, not measured).** The S3 backend locks with a lock file next to
the state object (`use_lockfile = true`, off by default; the lock is `<key>.tflock`); DynamoDB-based
locking (`dynamodb_table`) is marked deprecated and will be removed in a future minor version. GCS and
azurerm lock natively. A lock that outlives its process (a lock file or object left by a crashed run)
needs `terraform force-unlock LOCK_ID`; the state locking documentation says to use it only for your own
lock when automatic unlocking has failed, because unlocking someone else's gives two writers.

### A killed or interrupted apply (measured)

The configuration created a container, then a `terraform_data` resource that depended on it and slept for
60 s. Each test ran in its own workspace (each a row in the `pg` table: `default`, `int`, `k25`, `k9`). The
Terraform container was sent a signal partway through the sleep:

| Signal, time into the 60 s step | The container | In state | Next plan |
|---|---|---|---|
| `SIGKILL`, 3 s | running | nothing | `Plan: 2 to add`; the apply failed: `Conflict. The container name "/e2-early-k9" is already in use` |
| `SIGKILL`, 25 s | running | nothing | `Plan: 2 to add` |
| `SIGINT`, 3 s | running | `docker_container.early`, `terraform_data.slow` (marked tainted) | `Plan: 1 to add, 0 to change, 1 to destroy` |

Killed, this pg-backed apply had saved nothing, even 25 s into the step, so a running container existed
that no state knew about: an **orphan**. The next apply tried to create it again and collided with its
name; with a resource whose name is generated, nothing would stop a second copy (not tested). The local
backend behaved differently: an apply killed during a 15 s replacement had already saved the destroy half
(serial 1 with one instance before, serial 2 with no instances after). Terraform saves state snapshots
during an apply (its 1.5 release notes say periodically), so what a kill loses depends on the backend and
on when the kill lands; plan for the worst case.

Interrupted, Terraform printed, in order, `Interrupt received.`, `Please wait for Terraform to exit or data
loss may occur.`, `Gracefully shutting down...`, `Stopping operation...`, then `Error: execution halted`
and the provisioner's error. It stopped the provisioner, recorded both resources, and marked the
interrupted one `tainted` in state, so the next plan replaced it (consistent with the documented rule that
a failed creation-time provisioner taints its resource). So in CI: send SIGINT, give Terraform time to
finish (cancel jobs gracefully, not with a hard kill), and after any hard kill, look for orphans and
`import` them. Terraform does not roll back a partly completed apply. When it cannot save the state to the
backend at all, it writes `errored.tfstate` in the working directory; `terraform state push
errored.tfstate` is the documented way back (not measured here).

### Secrets in state (measured)

A `random_password` with a `sensitive = true` output:

| Where | What it showed |
|---|---|
| `apply` output | `+ db_password = (sensitive value)` |
| `terraform output db_password` (asked for by name) | the password itself |
| `terraform.tfstate`, and `terraform state pull` | the password in plain text (2 lines each) |
| `terraform show` | `(sensitive value)` three times, the password nowhere |
| `terraform show -json`, and a saved plan (`plan -out`, then `show -json`) | the password (8 times in the plan) |
| an `ephemeral "random_password"`, passed to a provisioner through an environment variable | used (24 characters written by the provisioner, to a file in the lab's work folder), absent from state and from the saved plan |

`sensitive` only hides values in normal CLI output; every value a provider returns is stored in state,
and the documentation says values marked sensitive are stored in state and plan files. So anyone who can
read the state, or a saved plan, can read the database password, the private key, the token. Treat state
as a secret: a remote backend encrypted at rest, narrow read access, audit logs, versioning. Ephemeral
resources, variables and outputs (Terraform 1.10) produce values that are never written to state or plan
files; write-only arguments (`*_wo`, Terraform 1.11) let a resource receive such a value, where the
provider supports it, usually with a `*_wo_version` argument to trigger updates. OpenTofu adds
client-side encryption of state and plan files (from 1.7); Terraform relies on the backend's encryption.
Better still, keep secrets in a secret manager and pass references, and rotate anything that has ever been
in state.

### Renaming without destroying: `moved` (measured)

A container resource renamed from `web` to `frontend` in the configuration:

```text
no moved block:   # docker_container.frontend will be created
                  # docker_container.web will be destroyed (because docker_container.web is not in configuration)
                  Plan: 1 to add, 0 to change, 1 to destroy.
with a moved block (from = docker_container.web, to = docker_container.frontend):
                  # docker_container.web has moved to docker_container.frontend
                  Plan: 0 to add, 0 to change, 0 to destroy.
```

After the apply, state listed `docker_container.frontend` and the container's ID was unchanged. Terraform
knows objects only by address; a renamed address is, as far as it can tell, one object removed and another
added. The same happened when two containers made with `count` were switched to `for_each`: without
`moved` blocks the plan was `2 to add, 0 to change, 2 to destroy`; with one `moved` block per instance
(`from = docker_container.svc[0]`, `to = docker_container.svc["a"]`) it was `0 to add, 0 to change, 0 to
destroy` and both IDs stayed the same. Keep `moved` blocks in the code: the documentation calls removing
one a breaking change, because any state that has not yet applied it would plan a destroy and a create.
`terraform state mv` does the same move imperatively, outside review; prefer the block.

### Letting go without destroying: `removed` (measured)

Deleting a resource block makes Terraform destroy the object. A `removed` block with `lifecycle { destroy
= false }` instead:

```text
# docker_container.extra will no longer be managed by Terraform, but will not be destroyed
# (destroy = false is set in the configuration)
Plan: 0 to add, 0 to change, 0 to destroy.
```

After the apply, state no longer listed it and the container was still running. This is how a resource is
handed to another configuration or team, or a large state is split: `removed` here, `import` there.
`terraform state rm` does the same imperatively.

### Adopting existing objects: `import` (measured)

The released container was adopted by another configuration with an `import` block (`to =
docker_container.extra`, `id` = the container's ID) and `terraform plan -generate-config-out=generated.tf`.
Excerpts from the plan, in their order:

```text
# docker_container.extra must be replaced
# Warning: this will destroy the imported resource
+ env = (known after apply) # forces replacement
Plan: 1 to import, 1 to add, 0 to change, 1 to destroy.
Warning: Config generation is experimental
```

The generated file had 62 lines, and applying it would have destroyed and recreated the very container
being imported. The imported state had `env` null and `labels` empty, where a container Terraform had
created had `env` `[]` and its label: the provider did not read those two back on import, so the generated
configuration differed in `env`, which forces replacement. The documentation calls generated
configuration a best guess to review and edit, and the feature is experimental. A hand-written block with
`lifecycle { ignore_changes = [env, labels] }` instead planned `1 to import, 0 to add, 1 to change, 0 to
destroy`; the one change was in place, filling provider-side settings that Docker does not store
(`attach`, `must_run`, `wait` and others). The apply imported it and the container's ID was unchanged.
Import is exact about the object and approximate about the configuration: always read the plan after an
import for `must be replaced`.

### `state rm`, lost state and corrupted state (measured)

**`terraform state rm`** forgot a container (`Removed docker_container.frontend`) and left it running. The
next plan wanted to create it (`Plan: 1 to add`), and the apply failed: `Conflict. The container name
"/e2-app" is already in use`. `terraform import` (the CLI form) adopted it again (`Import successful!`),
and the following plan again wanted to replace it, forced by `env` and `labels`, the same import quirk.

**Lost state.** With the state file moved away, the plan was `Plan: 2 to add, 0 to change, 0 to destroy`:
Terraform believed nothing existed. Applying it was not tried; for these containers it would have failed on
the names, for resources with generated names it would have made copies.

**Corrupted state.** A truncated `terraform.tfstate` stopped the plan before anything else: `Error
acquiring the state lock`, with `Unsupported state file format: The state file could not be parsed as
JSON: syntax error at byte offset 26.` Copying a good file back gave `No changes.`

**`terraform state push`** refused two dangerous restores:

```text
the .backup file (serial 1) over state with serial 3:
  Failed to write state: cannot import state with serial 1 over newer state with serial 3
another configuration's state:
  Failed to write state: cannot import state with lineage "..." over unrelated state with lineage "..."
```

**Restoring an older state on purpose.** `state push -force` of the `.backup` (one container) succeeded,
and the state became serial 4 with one instance. The next plan was `1 to add`, `docker_container.b will be
created`: the container created after that backup still ran, but state no longer knew it. The apply
failed with `Conflict. The container name "/e2-local-b" is already in use`. Pushing the good copy back
gave `No changes.` again. So an older restore turns everything created since into orphans (import them)
and everything deleted since into ghosts that the next plan will try to refresh or recreate; read the plan
before applying anything.

## Hands-on

```bash
bash labs/11-terraform/run-e2.sh        # about 3.5 minutes; needs Docker; starts PostgreSQL
KEEP=1 bash labs/11-terraform/run-e2.sh # keep PostgreSQL, the containers and the state
```

Commands the lab ran:

```bash
terraform init   # with backend "pg" {} and PG_CONN_STR set (a partial backend configuration)
terraform plan -lock-timeout=60s;  terraform workspace new NAME
terraform output NAME;  terraform state pull;  terraform show -json;  terraform plan -out=FILE
terraform plan -generate-config-out=generated.tf   # with an import block
terraform state list;  terraform state rm ADDR;  terraform import ADDR ID;  terraform state push [-force] FILE
docker kill [-s INT] CONTAINER                     # kill or interrupt a running apply
```

Also useful (from the documentation, not run in the lab): `terraform init -migrate-state` (copy state to a
new backend) versus `-reconfigure` (start with the new backend's state), `-backend-config=...` for the
rest of a partial configuration, `terraform apply -refresh-only` (accept drift into state; it replaces the
deprecated `terraform refresh`), `terraform state replace-provider` (after a provider moves namespace),
`terraform force-unlock LOCK_ID`, and `-target=ADDR` for emergencies only.

Break-it exercises (predict first):

1. Run two applies at once with `-lock=false`, each changing a different resource. What does state hold
   afterwards?
2. Remove a `moved` block after applying it, in a copy of the state that never saw the move. What does
   the plan do?
3. Kill an apply that is creating several independent containers. Which ones are in state?
4. Change the backend to local with `init -migrate-state`. Where is the state now, and what is in `pg`?
5. Use `terraform state mv` to move a resource into a second state file. What do both plans show?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `Error acquiring the state lock` | Another operation holds it, or a crashed one left it | Lock info: who, when, operation | Wait (`-lock-timeout`); `force-unlock` only your own dead lock |
| Apply fails: object already exists | Orphan: created, never recorded (killed apply, lost or older state, `state rm`) | `Conflict ... already in use`, `AlreadyExists` | `import` it |
| Plan wants to destroy and recreate after a refactor | Address changed | `will be destroyed` + `will be created` for the same object | `moved` blocks |
| Plan wants to create everything | State lost, or wrong backend or workspace | `N to add` for existing objects | Restore state (versioning, backup), or import |
| Plan fails to read state | Corrupted file | `Unsupported state file format` | Restore a copy; never hand-edit |
| A resource is replaced after an interrupted run | Marked tainted | `"status": "tainted"` in `state pull` | Let it be replaced, or `terraform untaint` if it is known good |
| Import plans a replacement | Configuration differs in a forcing attribute the provider did not read back | `# forces replacement` after import | Fix the configuration; `ignore_changes` for attributes the provider cannot read |
| Secret found in a bucket or a CI artefact | State and plan files store every attribute | Plain text in `state pull`, `show -json` of the plan | Encrypt, restrict, rotate; ephemeral values, secret managers |
| `state push` refused | Older serial or other lineage | The error names both | Check you have the right file; `-force` only knowingly |
| Apply could not save state | Backend unreachable at the end | `errored.tfstate` in the working directory | `terraform state push errored.tfstate` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Local state | Simple | No sharing, no team locking, easy to lose |
| Remote backend with locking | Shared, locked, versioned (if the store is) | Access control and encryption are yours |
| HCP Terraform / Terraform Enterprise | Runs queued per workspace, state versions, policy | Cost, another platform |
| `moved`/`import`/`removed` blocks | Reviewed in pull requests, repeatable | Blocks to keep and clean up |
| `state mv`/`import`/`rm` commands | Quick | Unreviewed, easy to get wrong |
| One big state | One plan sees everything | Slow plans, wide blast radius, lock contention (E3) |
| Many small states | Fast, contained | Wiring between them (`terraform_remote_state`, data sources) |

## Production concerns

- **Remote state with locking**, versioning, encryption at rest and narrow access; state and saved plans
  are secrets.
- **Never kill an apply hard**: cancel CI jobs with SIGINT and a grace period; after a crash, check for
  orphans and `errored.tfstate` before the next apply.
- **Refactor with blocks**: `moved`, `import`, `removed` in pull requests, with plans reviewed for `must be
  replaced` and `will be destroyed`; split large states with `removed` plus `import`.
- **Back up and test restores**: object versioning on the state bucket, and a drill restoring an older
  version and reconciling with imports.
- **Migrate backends deliberately**: `init -migrate-state`, with pipelines frozen during the move.
- **Keep secrets out of state** where possible: ephemeral resources and write-only arguments, or a secret
  manager, and rotate anything that has been in state.

## Common misconceptions

- **"`sensitive` keeps secrets out of state."** The password was in plain text in the state and in a saved plan; only the ephemeral one was absent.
- **"Renaming a resource is harmless."** Without `moved` it planned destroy and create.
- **"A killed apply rolls back."** It left a running container that state did not know.
- **"Generated import configuration is ready to apply."** It would have replaced the imported container.
- **"A leftover lock file means a stuck lock."** The local `.lock.info` stayed after a kill and did not block the next plan.
- **"You can always push an older state back."** Terraform refused an older serial and a foreign lineage; forcing it orphaned a container.

## Interview section

### Say it out loud (about 60 seconds)

> State maps each address in the code to a real object and every attribute the provider returned, secrets
> included: in a lab a password marked sensitive was masked in the output but plain text in the state and
> in a saved plan. A backend stores it and locks it: a second apply failed on the lock, and a plan with a
> lock timeout waited its turn. A killed apply is the real danger: SIGKILL left a running container that
> state did not know, and the next apply collided with it; SIGINT shut down gracefully, recorded it and
> tainted the interrupted resource. Refactors go through blocks: a rename without `moved` planned destroy
> and create, with it nothing; `removed` with destroy false let go without deleting; `import` adopts
> objects, but the generated config would have replaced what it imported. And serial and lineage stop you
> pushing an older or foreign state; forcing an older one orphaned a container.

### Fundamental

**Q1. What happens if two people run `terraform apply` at the same time?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** locking, and what happens without it.

**Strong answer.** With a backend that locks, the second fails with "Error acquiring the state lock" and
the holder's details, or waits with `-lock-timeout`; in a lab the local backend refused a second apply
from another container, and with PostgreSQL a plan with a 60 s timeout queued behind a running apply and
then saw its result. Without locking both would read the same state and change real objects, and the last
state write would win, so the first apply's objects would exist but be missing from state. So: remote
state with locking, and one pipeline run per state at a time.

**Follow-ups.** *When is `force-unlock` right?* Only for your own lock left by a dead process; some
backends' locks clear themselves (PostgreSQL's session locks; in the lab a plan ran straight after a
killed apply), others leave a lock file or object behind.

</details>

**Q2. How do you rename a resource without destroying it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** addresses in state, `moved`.

**Strong answer.** Add a `moved` block from the old address to the new one. Terraform maps objects by
address, so a rename alone planned "1 to add, 1 to destroy" in a lab; with `moved` it planned only "has
moved to" and the container kept its ID. The same for `count` to `for_each`, one block per instance (`x[0]`
to `x["a"]`), and for moving into modules. Keep the blocks: removing one breaks any state that has not
applied it yet. `terraform state mv` does it imperatively, without review. Between two states there is no
move: `removed` with `destroy = false` in one, `import` in the other.

</details>

### Senior

**Q3. A pipeline was killed halfway through an apply. What do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** partial applies, orphans, recovery.

**Strong answer.** First, how was it stopped. In a lab, SIGKILL during an apply against a PostgreSQL
backend left a running container that state did not know, even 25 s into the step, and the next apply
failed on a name conflict; with a generated name it could have created a duplicate. A local-backend apply
killed mid-replacement had already saved its destroy, so what is lost depends on the backend and timing.
SIGINT let Terraform shut down gracefully, record what it had made and mark the interrupted resource
tainted. So: look for `errored.tfstate` (Terraform writes it when it cannot save to the backend; push it
back), check the lock, compare real objects with `terraform state list` and the plan's "to add" list,
import orphans, then plan again and read it. Terraform does not roll back. Prevent it: CI cancels with
SIGINT and a grace period, timeouts longer than applies, one run per state.

</details>

**Q4. What secrets end up in state, and what do you do about it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the sensitive flag versus storage.

**Strong answer.** Every attribute a provider returns, including generated passwords, private keys and
tokens; `sensitive` only hides values in CLI output. In a lab, a sensitive output showed as "(sensitive
value)" in apply, but the password was plain text in `terraform.tfstate`, `state pull`, `show -json`,
`terraform output` by name and a saved plan. So state and plan files are secrets: remote, encrypted at
rest, narrow read access, audit logs, plan artefacts treated the same (OpenTofu can encrypt both
client-side). Reduce what is in them: ephemeral values (Terraform 1.10) and write-only arguments (1.11,
where the provider supports them) stay out, as the lab's ephemeral password did; or reference a secret
manager. Rotate anything that was ever in state.

</details>

### Staff

**Q5. The state for 300 resources was lost, or a corrupted copy was pushed over it. How do you recover safely?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** recovery discipline, serial and lineage, import at scale.

**Strong answer.** Freeze every pipeline and do not apply: in a lab, a plan without state wanted to create
everything again. Take a copy of whatever exists now (`state pull`). Restore the latest good version from
the backend's object versioning; `state push` checks serial and lineage (it refused an older serial and a
foreign lineage in the lab), so an older version needs `-force`, and then everything created since is an
orphan: in the lab, forcing an older state made the next apply collide with a container that state no
longer knew. Plan, read it, import the orphans, and use `removed` or `state rm` for ghosts that no longer
exist. With no copy at all, rebuild by importing in batches, reading every plan for `must be replaced`
(generated configuration would have replaced the container it imported). Never hand-edit state. Then
prevent it: versioning, restricted write access, and restore drills.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| State (measured) | JSON: `version 4`, serial (1, then 3 after the next apply), lineage (unchanged), 80 attributes for one container; `.backup` = previous |
| Local lock (measured) | second apply: `Error acquiring the state lock` with ID, Path, Operation, Who; after a kill `.lock.info` stays but does not block |
| pg backend (measured) | a row per workspace in `terraform_remote_state.states`; one advisory lock during an apply; `Workspace is already locked`; a `-lock-timeout=60s` plan waited for the apply (15.8 to 16.0 s against 0.67 to 0.71 s unlocked) |
| Killed apply (measured) | pg, SIGKILL at 3 s and 25 s: container running, not in state; local: the finished destroy was saved; SIGINT: graceful, recorded, tainted |
| Secrets (measured) | sensitive output masked in apply, plain text in state, `state pull`, `show -json`, `output NAME`, saved plans; ephemeral value in neither |
| moved (measured) | rename: `1 to add, 1 to destroy` without, `has moved to` and 0 changes with; count to for_each: one block per instance |
| removed (measured) | `destroy = false`: no longer managed, still running |
| import (measured) | generated config: `1 to import, 1 to add, 1 to destroy` (env forces replacement); a reviewed block: no replacement |
| Recovery (measured) | lost: `2 to add`; truncated: not parsed as JSON; push refused older serial and foreign lineage; `-force` of an older state orphaned a container |

## Self-check

<details markdown="1"><summary>1. What do serial and lineage protect against?</summary>

Serial orders versions of one state (pushing serial 1 over serial 3 was refused); lineage identifies the
state (another configuration's state was refused).

</details>

<details markdown="1"><summary>2. Why did the killed apply leave an orphan, and the interrupted one not?</summary>

The SIGKILL stopped Terraform before it had saved the container to the pg state (with the local backend,
part of an apply had been saved before its kill); SIGINT let it stop gracefully and record what it had
created.

</details>

<details markdown="1"><summary>3. Where was the sensitive password visible, and where not?</summary>

Not in `apply` output or `terraform show`; in plain text in the state file, `state pull`, `show -json`, a
saved plan and `terraform output` by name.

</details>

<details markdown="1"><summary>4. Why would the generated import configuration have destroyed the container?</summary>

The imported state had `env` null (the provider did not read it back), so the configuration differed in
an attribute that forces replacement.

</details>

<details markdown="1"><summary>5. You restored an older state with push -force. What do you check before applying?</summary>

The plan: objects created since the backup appear as "will be created" (orphans: import them, or the apply
collides as in the lab), and objects deleted since must be removed from state.

</details>

## Sources

- Terraform documentation: state locking, `force-unlock`, `state push`.
  <https://developer.hashicorp.com/terraform/language/state/locking>,
  <https://developer.hashicorp.com/terraform/cli/commands/force-unlock>,
  <https://developer.hashicorp.com/terraform/cli/commands/state/push>
- Terraform documentation: the `pg` and `s3` backends (advisory locks and no `force-unlock`; `use_lockfile`;
  DynamoDB locking deprecated). <https://developer.hashicorp.com/terraform/language/backend/pg>,
  <https://developer.hashicorp.com/terraform/language/backend/s3>
- Terraform documentation: refactoring with `moved`, the `removed` block, import and generated configuration.
  <https://developer.hashicorp.com/terraform/language/modules/develop/refactoring>,
  <https://developer.hashicorp.com/terraform/language/block/removed>,
  <https://developer.hashicorp.com/terraform/language/import/generating-configuration>
- Terraform documentation: sensitive data, ephemeral resources, write-only arguments.
  <https://developer.hashicorp.com/terraform/language/manage-sensitive-data>,
  <https://developer.hashicorp.com/terraform/language/manage-sensitive-data/ephemeral>,
  <https://developer.hashicorp.com/terraform/language/manage-sensitive-data/write-only>
- Terraform documentation: `apply` (a partial apply is not rolled back); provisioners (a failed
  creation-time provisioner taints the resource). <https://developer.hashicorp.com/terraform/cli/commands/apply>,
  <https://developer.hashicorp.com/terraform/language/resources/provisioners/syntax>
- Terraform v1.5.0 release notes (state snapshots saved periodically during apply).
  <https://github.com/hashicorp/terraform/blob/v1.5/CHANGELOG.md>
- OpenTofu documentation: state and plan encryption. <https://opentofu.org/docs/language/state/encryption/>
