# Lab: Terraform core

**Status: tested.** `run-e1.sh` (11 checks) passed 11/11 on its eighth and ninth runs on 2026-11-21
(Terraform 1.17.1 from the `hashicorp/terraform:1.17.1` image, `linux_amd64`; providers
`hashicorp/random` 3.9.1, `hashicorp/local` 2.9.1, `kreuzwerker/docker` 4.7.0; Docker Desktop 29.9.3).
Runs 1 to 7 were of earlier versions; what they taught is listed below.
**Time:** about 3 minutes to run, 45 minutes to read the output and try the break-it exercises.
**Teaches:** E1 (E2 will add state, locking and refactoring here).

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

## Break it further

1. `count` from an unknown value (`length(random_pet.suffix.id) > 0 ? 1 : 0`): what does plan say?
2. `create_before_destroy` on the container, whose name must be unique: what happens on replacement?
3. `apply -refresh=false` after deleting the container by hand, then a normal plan.
4. A version constraint of `~> 4.0` for the Docker provider and `init -upgrade`: what changes in the lock file?
5. A destroy-time provisioner that fails: what does `terraform destroy` do?

## Teardown

Nothing to do: the script destroys everything it applied and removes containers and networks labelled
`e1=lab`. The work folders under `out/` and the `e1-plugin-cache` volume stay
(`docker volume rm e1-plugin-cache` removes the cache).

## What you should now be able to explain

- What `plan` compares, and what `-refresh=false` and `-refresh-only` change.
- Why a value is known only after apply, and how that spreads to dependent resources.
- How the graph orders and parallelises work, and why block order does not matter.
- The difference between `count` and `for_each` in state, and what removing an item does.
- How replacement is ordered, and what `create_before_destroy` changes.
- What the lock file records, and what a provider plugin is.
