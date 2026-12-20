# Lab: Terraform core, state and modules

**Status: tested.** `run-e1.sh` (11 checks) passed 11/11 on its eighth and ninth runs on 2026-11-21
(Terraform 1.17.1 from the `hashicorp/terraform:1.17.1` image, `linux_amd64`; providers
`hashicorp/random` 3.9.1, `hashicorp/local` 2.9.1, `kreuzwerker/docker` 4.7.0; Docker Desktop 29.9.3).
Runs 1 to 7 were of earlier versions; what they taught is listed below.
**Time:** about 3 minutes to run, 45 minutes to read the output and try the break-it exercises.
**Teaches:** E1 (`run-e1.sh`), E2 (`run-e2.sh`, 12 checks, 12/12 on its seventh and eighth runs on
2026-11-21, with PostgreSQL 17.12 as a `pg` backend; about 3.5 minutes).
E3 (`run-e3.sh`, 8 checks, 8/8 on its eighth and ninth runs; about 6 minutes).
E4 (`run-e4.sh`, 12 checks, 12/12 on its seventh and eighth runs on 2026-11-22, with OpenTofu 1.13.9,
conftest 0.71.1 and Checkov 3.4.5; about 5 minutes).

## Prerequisites

Docker, and Python 3 for reading plan JSON (the handbook's `.venv` is used when present). Nothing else:
Terraform runs from the official image, with the Docker socket mounted so the Docker provider can create
a network and a container on this machine. No cloud account is needed (`DECISIONS.md` D-015 says why
this lab does not use LocalStack). Providers are cached in a Docker volume, `e1-plugin-cache`.

## Run it

```bash
bash labs/11-terraform/run-e1.sh
KEEP=1 bash labs/11-terraform/run-e1.sh   # keep state, the container and the network
```

Each run works in a new folder, `labs/11-terraform/out/e1-DATE-TIME/` (ignored by Git), with copies of
the three configurations:

- `e1-stack/main.tf`: a `random_pet`, a `docker_network`, a `docker_image`, a `docker_container` and a
  `local_file` with the container's ID;
- `e1-keys/main.tf`: three files by `count` and by `for_each`;
- `e1-replace/main.tf`: two `terraform_data` resources replaced through `triggers_replace`, one with
  `create_before_destroy`, logging their creates and destroys.

The script also generates two parallelism configurations (ten independent jobs, ten chained jobs).

## Results (runs 8 and 9)

| Section | Measured |
|---|---|
| 1. Lock file | per provider 1 `h1:` and 12 to 13 `zh:` hashes; `providers lock` for 3 platforms: 3 `h1:`, `zh:` unchanged; a wrong recorded hash for `random`: init exit 1, the package "doesn't match any of the checksums previously recorded"; restored: init exit 0 |
| 2. Plugins | one `plan` with `TF_LOG=DEBUG`: each provider started 3 times (before validation, validation, plan walk), over a Unix socket with automatic mTLS; docker protocol 6, local and random 5; a "produced an invalid plan ... tolerating it" warning for the Docker provider (legacy SDK) |
| 3. Graph | 6 references in the debug log, 4 edges drawn by `terraform graph` (the two implied through another path are omitted) |
| 4. Unknowns | 41 `(known after apply)` lines; top-level `after_unknown`: container 20, network 7, image 3, file 8 (its content), pet 1 (`id`); 8 provider log lines "marking computed attribute that is null in the config as unknown" |
| 5. Apply | 5 resources, each completing after its dependencies, in 3.43 to 3.53 s wall time; the next plan: exit 0, `No changes`, in 3.28 to 3.82 s |
| 6. Drift | container removed with `docker rm` (checked gone): `plan -refresh=false` exit 0; `plan` exit 2, `has been deleted`, `2 to add, 0 to change, 1 to destroy`; `-refresh-only` exit 2, also `docker_network.net has changed` (a spurious `ipam_options = {}`); repair `2 added, 0 changed, 1 destroyed`; file edited by hand: exit 2, `will be created` |
| 7. Parallelism | empty apply 0.74 to 0.75 s; 10 independent 2 s jobs 2.74 to 2.80 s; 20 jobs 4.77 to 4.84 s; `-parallelism=1` 20.79 to 20.92 s; a chain written in reverse 20.93 to 20.98 s, run in dependency order |
| 8. count, for_each | removing `bravo`: `by_count[1] must be replaced` (`# forces replacement` on `content`), `by_count[2] will be destroyed`, `by_key["bravo"] will be destroyed`; `1 to add, 0 to change, 3 to destroy` |
| 9. Replacement | `input`-only change: in-place; `-/+` destroyed then created; `+/-` (`create_before_destroy`) created, then destroyed the deposed object; its destroy-time provisioner did not run |
| 10. Saved plan | control: a fresh saved plan applied, exit 0; one saved before another apply: exit 1, `Saved plan is stale` |

## What the earlier runs taught

- **Run 1:** the debug log says `provider: starting plugin`, not `plugin: starting plugin`. A change to
  `terraform_data`'s `input` alone is an in-place update; replacement needs `triggers_replace`.
- **Run 2:** two provisioners appending to one log at the same moment, through the Windows bind mount,
  lost lines; each resource now has its own log.
- **Runs 3 and 4:** the `create_before_destroy` resource's destroy-time provisioner never ran, which is
  documented behaviour. The check now reads the order from the apply output.
- **Run 7 (after a review):** the review found claims the checks did not cover. The script now:
  disables Terraform's version check (`CHECKPOINT_DISABLE=1`, which had inflated the old baseline);
  times an empty apply; adds a 20-job run and a reverse-written chain; compares the 4 drawn edges with
  the 6 references in the debug log; asserts creation order, every exit code and both drift messages;
  checks the protocol version per provider; and adds controls (the container really gone, a fresh plan
  applying, the restored lock file working, an `input`-only in-place update). Run 7 failed two of the
  new checks on its own parsing: a wrapped error message, and reference lines repeated for each graph
  Terraform builds.
- **Setup:** LocalStack's image needs an account token now. The Windows Terraform binary's registry
  downloads kept being reset over IPv6 while `curl` worked, so Terraform runs in a container.

## Part E2: state (runs 7 and 8)

```bash
bash labs/11-terraform/run-e2.sh
```

The script starts a PostgreSQL container (`e2-pg`) on a Docker network `e2-net`, runs every Terraform
container on that network with `PG_CONN_STR` set (a partial backend configuration: `backend "pg" {}`),
and writes its configurations into the work folder `out/e2-DATE-TIME/`. Containers it creates are named
`e2-*`; it refuses to start if any exist, and removes them at the end.

| Section | Measured |
|---|---|
| 1. State file | `version 4`, serial 1, then 3 after an apply that added a container; lineage unchanged; `.backup` at serial 1; 80 attributes for one container, `schema_version` 2 |
| 2. Local lock | a second apply from another container: exit 1, `Error acquiring the state lock`, `resource temporarily unavailable`, lock info (ID, Path, Operation, Who, Version); `.terraform.tfstate.lock.info` present; after `docker kill` during a 15 s replacement the file stayed, the next plan ran, and state had gone from serial 1 with one instance to serial 2 with none (the destroy was saved) |
| 3. pg backend | state in `terraform_remote_state.states`, row `default` (784 bytes); 1 advisory lock during an apply, 0 after; second apply: `Workspace is already locked: default`; a plan with `-lock-timeout=60s` started 7.1 to 7.2 s into a 20 s apply: `Acquiring state lock`, 15.8 to 16.0 s in total (unlocked plan 0.67 to 0.71 s), ended about 2.5 s after the apply, `No changes` |
| 4. Killed apply | pg backend, SIGKILL 3 s and 25 s into a 60 s step: container running, state empty, next plan `2 to add`, apply `Conflict ... already in use`; SIGINT 3 s in: `Interrupt received.`, `Please wait for Terraform to exit or data loss may occur.`, `Gracefully shutting down...`, `Stopping operation...`, both resources in state, one `tainted`, next plan `1 to add, 1 to destroy` |
| 5. Secrets | `apply`: `(sensitive value)`; `output db_password`: the password; plain text in `terraform.tfstate`, `state pull`, `show -json` and a saved plan (8 times); `show` masked; an ephemeral password used by a provisioner, in neither state nor plan |
| 6. moved | rename without `moved`: `1 to add, 0 to change, 1 to destroy`; with it: `has moved to`, 0 changes, ID unchanged |
| 7. count to for_each | without `moved`: `2 to add, 0 to change, 2 to destroy`; with one block per instance: 0 changes, IDs unchanged |
| 8. removed | `destroy = false`: `will no longer be managed by Terraform, but will not be destroyed`, 0 changes; still running |
| 9. import | `-generate-config-out`: `Config generation is experimental`, `1 to import, 1 to add, 1 to destroy`, `env` forces replacement (62 lines); imported state `env` null, `labels` empty; a hand-written block ignoring both: `1 to import, 0 to add, 1 to change, 0 to destroy` (provider settings in place); ID unchanged |
| 10. state rm | container still running; next plan `1 to add`; apply `Conflict. The container name "/e2-app" is already in use`; `terraform import` adopted it; the next plan replaced it (`env`, `labels`) |
| 11. Lost, corrupt, restored | state gone: `2 to add`; truncated: `could not be parsed as JSON: syntax error at byte offset 26`; `state push` refused serial 1 over 3 and a foreign lineage; `push -force` of the backup: serial 4, plan `docker_container.b will be created`, apply `Conflict` on `e2-local-b`; the good copy pushed back: no changes |

What the earlier runs taught:

- **Run 1** found the serial going from 1 to 3, the generated import configuration replacing the
  container, and the lock error wrapping a corrupted state. Several of its checks were wrong:
  - a `terraform_data` with `input` only is updated in place, so its provisioner did not run and nothing
    was concurrent;
  - the removed-block lines start with one space;
  - the apply output says `(sensitive value)`.
- **Run 2:** run 1's import had replaced a container with one that had no lab label, so it survived
  cleanup and broke run 2. The script now cleans up, and refuses to start, by container name as well.
- **Runs 3 and 4 passed, then a review:** what a kill loses depends on timing and backend (the local state
  had saved a destroy), so the script now:
  - adds a SIGKILL 25 s in, a running check, the interrupt's messages and the tainted mark;
  - tests the lock wait against an unlocked baseline, with a positive lock control and the order of
    events;
  - checks the saved plan for secrets, and does a real restore of an older state;
  - asserts everything it prints.
- **Runs 5 and 6:** run 6 failed one check because a resource entry with no instances counts as a
  resource; the helper now counts instances.

## Part E3: modules, environments and state size (runs 8 and 9)

```bash
bash labs/11-terraform/run-e3.sh
```

The script builds a Git repository in the work folder (`modrepo`) holding an `app` module (a volume and a
container, with a validated `name` input), tags it `v1.0.0`, adds a label and tags `v1.1.0`. Containers,
volumes and networks it creates are named `e3-*` and labelled `e3=lab`; it refuses to start if any exist,
and removes them at the end. The work folder, with its states (one of which holds a generated token), is
kept in `out/`, which Git ignores.

| Section | Measured |
|---|---|
| 1. Module from Git | `Downloading git::file:///work/modrepo?ref=v1.0.0 for app...`; `modules.json`: `app`, the source with its ref, `.terraform/modules/app` (a clone with `.git`); resources `module.app.docker_container.app`, `module.app.docker_volume.data`; dev and prod with separate states |
| 2. Validation | `name = "MyApp"`: exit 1, `Invalid value for variable`, the module's message |
| 3. Promotion | dev on `?ref=v1.1.0`: `Module source has changed` until `init`; then `1 to add, 0 to change, 1 to destroy`, `+ labels { # forces replacement`; prod on v1.0.0: `No changes`; dev's container replaced, prod's untouched |
| 4. Workspaces | `default`, `prod`, `staging`; `.terraform/environment` = `prod`; states `terraform.tfstate` and `terraform.tfstate.d/NAME/terraform.tfstate`; `TF_WORKSPACE` overrides the selection |
| 5. State size | median of 5 plans, each a new container: empty 0.62 to 0.90 s; 10 / 1,000 / 2,500 / 5,000 `terraform_data` (one `count` block) 0.65 to 0.74 / 1.02 to 1.04 / 2.18 to 2.33 / 6.18 to 6.24 s (states 5.4 KB / 513 KB / 1.29 MB / 2.58 MB); above the 10-resource plan, 15.1 and 18.5 times the time for 5 times the resources; 500 Docker volumes 1.55 to 1.56 s, `-refresh=false` 1.29 to 1.36 s, `-parallelism=50` no measurable effect |
| 6. Wiring | the `terraform_remote_state` consumer read the producer's sensitive token; with both consumers' containers attached, the producer's rename failed after 30 s (`timeout while waiting for state to become 'removed'`); its state kept the network `e3-shared` and the old `network_id` output, but `network_name` already said `e3-shared-v2`, which did not exist; the remote-state consumer planned a replacement onto it, the data-source consumer `No changes` |
| 7. Rename control | consumers detached first: the rename succeeded; the remote-state consumer followed it to `e3-shared-v2`; the data-source consumer, which names `e3-shared`, failed: `Could not find docker network ... network e3-shared not found` |

What the earlier runs taught:

- **Run 1:** the producer's rename could not finish while consumers used the network, and its output went
  stale. The checks were rewritten around that.
- **Runs 2 to 5:** single plan timings were too noisy for the volume refresh (a few milliseconds per volume
  against hundreds of milliseconds of container start-up jitter; run 3 came out negative). The script now
  takes the median of five plans at larger sizes.
- **Runs 6 and 7 passed; then a review.** Its findings:
  - the "faster than in proportion" check would also have passed on linear growth (now 6 times for 5 times
    the resources, plus a 2,500 point);
  - the data-source comparison was biased, because that consumer hard-codes the name (now a successful
    rename is a control);
  - the stale-output explanation was untested (now an ID output, known only at apply, is checked
    unchanged);
  - the cause of the failed rename was inferred (now the attached containers are recorded).

## Part E4: testing, policy and OpenTofu (runs 7 and 8)

```bash
bash labs/11-terraform/run-e4.sh
```

The script writes one configuration (a volume and a container with a validated name, a precondition, a
postcondition and a `check` block), four test files, a Rego policy, a naive Rego policy, a Checkov YAML
check and a Terraform Policy file into the work folder. Containers and volumes are named `e4-*` and
labelled `e4=lab`; it refuses to start if any exist and removes them at the end. OpenTofu's providers are
cached in the `opentofu-plugin-cache` volume. Checkov runs from the handbook's `.venv`.

| Section | Measured |
|---|---|
| 1. fmt, validate | `fmt -check` exit 3 on a bad file, 0 on the lab's; `validate` exit 0 with no values, with `-var name=web-1` (accepted; breaks the rule) and with the provider on a socket that does not exist; plan with that socket exit 0 (`Plan: 2 to add`, a warning from the check's data source), apply exit 1; `privilegd` caught: `Unsupported argument` |
| 2. Mocked tests | 4 runs passed, 1.78 and 1.79 s wall clock (with the container start), JUnit 0.010 to 0.029 s per run, 0.07 s in total; a failed assertion, then the next run passed; `Unknown condition value` on an ID in a plan run, then `skip`; without `mock_data` the check failed on a random `driver` (`t1mkar5h`, `ewv7tjfb`) |
| 3. Real tests | 2 runs passed, 5.7 and 7.0 s wall clock, JUnit 0.29 to 1.18 s per run, 1.46 s in total; `e4-int` seen during the run, nothing after; with the volume held: exit 1, `Failure! 2 passed, 0 failed.`, `timeout while waiting for state to become 'removed'`, `docker_volume.data` to clean up manually, a state with 1 resource in `.terraform/test/`, destroyed with `destroy -state=` (`1 destroyed`) |
| 4. Conditions | prod and privileged: exit 1, `Resource precondition failed`; check on `host`: exit 2, `Warning: Check block assertion failed`; missing network: a warning; after apply with nothing changed: `-detailed-exitcode` 2 (`0 to add, 0 to change, 0 to destroy`, the check's data source read during apply); without the check block: exit 0 |
| 5. Policy | conftest: ordinary plan 0, privileged 1, prod destroy 1 (both resources), replacement `['delete', 'create']` 1; a rule skipping deletes: 1 on the new root, 0 on the replacement; Checkov custom check: static scan passed when it was not given the value, and on Windows also with `TF_VAR_privileged` in its environment (Linux: failed, as it should); with `--var-file` or a `true` default failed, plan scan failed; built-in checks `passed 0 failed 0 resource_count 0`; `plan -policies` without the plugin: `Failed to connect to policy engine`, `Plan: 2 to add`, exit 0; a missing path exit 1; 18 attributes in `after_unknown`, `id` absent from `after`; on the unknown `hostname` a "present and bad" rule was silent, a "missing" rule fired |
| 6. OpenTofu | `registry.opentofu.org/kreuzwerker/docker` 4.7.0 signed; lock file 12 `h1:` and 12 `zh:` (Terraform 1 and 12); Terraform's tests under tofu `1 passed, 4 failed, 6 skipped` (`self.network_data is empty list of object`, `There is no variable named "run".`); OpenTofu's mock string `fT4rd6Tri` in every run; a file-level override setting only `network_name`: tofu `Invalid mock/override field` (other attributes `are required`), Terraform passed; `required_version = ">= 1.17.0"`: tofu `init` exit 0; a portable file passed in both; shared state: tofu planned no change on Terraform's state (`-detailed-exitcode` 2, the check block), rewrote `terraform_version` 1.13.9 and the provider address; Terraform then `Inconsistent dependency lock file` until `init` (lock entry back to `registry.terraform.io`), planned `0 to add, 0 to change, 0 to destroy` and rewrote them back |
| 7. Encryption and more | top-level keys exactly `encrypted_data`, `encryption_version`, `lineage`, `meta`, `serial`; the name 0 times; PBKDF2 600,000 iterations, SHA-512; wrong passphrase `message authentication failed`; Terraform `init` and `plan` failed (`does not have a "version" attribute`); migration without fallback `encountered unencrypted payload`, with an `unencrypted` fallback state and backup encrypted; `x.tf` / `x.tofu`: Terraform `x.tf`, tofu `x.tofu`; `-exclude` planned only the volume in tofu, `flag provided but not defined` in Terraform |

What the earlier runs taught:

- **Run 1 (6 of 11):** a plan with the Docker provider pointed at a dead socket exited 0 (the provider
  needed no API to plan new resources), so the check now also applies; plan JSON came from a root that
  had state, so the privileged change was a replacement, and the first policy, which skipped deletes, passed
  it (now a measured finding with its own naive policy); Checkov's path was a POSIX path given to a
  Windows Python; OpenTofu `init` was run after adding encryption, so its plugins were missing.
- **Run 2 (9 of 12):** wrapped and truncated error lines broke three checks (the plugin name, the
  passphrase error, the `-exclude` message).
- **Run 3 (11 of 12):** one more truncated line.
- **Runs 4 and 5 passed; then a review.** Its findings, now in the script: the mocked and real timings
  were mostly container start-up (JUnit times added); the Checkov result could have come from an
  unresolved variable (controls with `--var-file` and a `true` default added); the unknown-value lesson
  was untested (two rule shapes added); the OpenTofu override claim was never reached (a separate file
  added); Terraform's no-change plan and lock rewrite after the switch back, the leftover state's resource
  count and the encrypted file's keys were not actually checked; OpenTofu's `-detailed-exitcode` and
  `required_version` added. Run 6 passed with these.

## Break it further

1. `count` from an unknown value (`length(random_pet.suffix.id) > 0 ? 1 : 0`): what does plan say?
2. `create_before_destroy` on the container, whose name must be unique: what happens on replacement?
3. `apply -refresh=false` after deleting the container by hand, then a normal plan.
4. A version constraint of `~> 4.0` for the Docker provider and `init -upgrade`: what changes in the lock file?
5. A destroy-time provisioner that fails: what does `terraform destroy` do?

## Teardown

Nothing to do: `run-e1.sh` destroys everything it applied and removes containers and networks labelled
`e1=lab`; `run-e2.sh` removes the PostgreSQL container, the `e2-net` network and every `e2-*` container; `run-e3.sh`
removes its `e3-*` containers, volumes and network; `run-e4.sh` removes its `e4-*` containers and volumes. The work folders under `out/` and the `e1-plugin-cache` and `opentofu-plugin-cache` volumes stay
(`docker volume rm e1-plugin-cache opentofu-plugin-cache` removes the caches).

## What you should now be able to explain

- What `plan` compares, and what `-refresh=false` and `-refresh-only` change.
- Why a value is known only after apply, and how that spreads to dependent resources.
- How the graph orders and parallelises work, and why block order does not matter.
- The difference between `count` and `for_each` in state, and what removing an item does.
- How replacement is ordered, and what `create_before_destroy` changes.
- What the lock file records, and what a provider plugin is.
- What state holds, what serial and lineage protect, and where secrets end up.
- What two concurrent applies do, and what a killed or interrupted apply leaves behind.
- How to rename, re-key, adopt and release resources without destroying them.
- How to recover from lost or corrupted state.
- How modules are sourced, pinned and promoted, and why directories usually beat workspaces.
- How plan time grows with state size, and what terraform_remote_state exposes and couples.

## Part E5: drift under Terraform, Ansible, Pulumi and Crossplane (`run-e5.sh`)

**Status: tested.** Runs 11 and 12 passed on fresh clusters on 2026-12-05 (Docker Desktop 29.10.1); earlier runs exposed lab bugs, a timing confound in the Crossplane measurement (fixed by letting the Objects settle) and two Docker Desktop restarts.

```bash
bash labs/11-terraform/run-e5.sh   # about 20 minutes; KEEP=1 keeps cluster e5
```

One ConfigMap per tool in namespace `drift` on kind cluster `e5`: Terraform 1.17.1 with `hashicorp/kubernetes`
(`e5/tf`), Ansible with `kubernetes.core` (`e5/ansible`), Pulumi in Python with a local file backend (`e5/pulumi`),
and three Crossplane 2.5.0 `Object`s from provider-kubernetes v1.4.1 (`e5/crossplane*.yaml`: default poll, a 30 s
poll annotation, and watch mode, enabled with `--enable-watches`). Terraform, Ansible and Pulumi run in containers on
kind's Docker network (`e5/tools.Dockerfile`). The script sets `colour: red` on all six, records each tool's report
and which ones revert on their own over 13 minutes, then runs the three non-reconciling tools to repair theirs.
