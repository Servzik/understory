# Part E cheat sheet: IaC, CI/CD, GitOps, release engineering

Sections are added as each Part E chapter is written. Written so far: E1 to E11 (Part E complete).

## E1 Terraform core

**The 60-second version.** Plan refreshes state from the real objects, then diffs configuration against
it; values decided at create time are unknown and spread through references. Apply walks the graph,
10 at a time; replacement destroys first unless `create_before_destroy`. `count` addresses by index,
`for_each` by key. Providers are plugin processes over gRPC, pinned by the lock file's hashes.

| | |
|---|---|
| Drift (measured) | container deleted by hand: `-refresh=false` no changes; plan `has been deleted`; `-refresh-only` reports drift alone (and a spurious provider change); detect with `plan -refresh-only -detailed-exitcode` |
| Unknown (measured) | 41 `(known after apply)` lines: create-time values, unset computed attributes, and what is computed from them |
| Graph (measured) | 6 references, 4 drawn edges; 10 independent 2 s jobs 2.7 to 2.8 s, 20 jobs 4.8 s, `-parallelism=1` or chained 20.8 to 21.0 s; a reverse-written chain ran in order |
| count vs for_each (measured) | remove the middle item: count replaces the next index and destroys the last; for_each destroys one |
| Replacement (measured) | `-/+` destroy first; `+/-` create first, old one deposed, its destroy provisioner skipped |
| Saved plan (measured) | fresh: applied; after another apply: `Saved plan is stale`; not refreshed again; contains secrets |
| Lock file (measured) | 1 `h1:` + 12 to 13 `zh:` per provider; `providers lock -platform=...` adds `h1:` per platform; a wrong hash fails init |
| Plugins (measured) | 3 processes per provider per plan, Unix socket and mTLS, 9 to 36 ms each; protocol 6 (docker) and 5 (local, random) |

```text
terraform plan -detailed-exitcode   plan -refresh-only   plan -out=p && show -json p (after_unknown)   graph   state list
terraform providers lock -platform=linux_amd64 -platform=darwin_arm64 -platform=windows_amd64   TF_LOG=DEBUG terraform plan
```
## E2 State

**The 60-second version.** State maps addresses to objects and stores every attribute, secrets included.
Lock it (a remote backend), version it, encrypt it, restrict it. A killed apply leaves orphans; an
interrupted one records what it made. Refactor with `moved`, release with `removed`, adopt with `import`,
and read every plan for `must be replaced`. Serial and lineage stop bad restores.

| | |
|---|---|
| State (measured) | serial 1, then 3; lineage fixed; `.backup` = previous; 80 attributes for one container |
| Locks (measured) | local: `Error acquiring the state lock`, `.lock.info` left after a kill but harmless; pg: a row per workspace, one advisory lock during an apply, a `-lock-timeout=60s` plan queued behind it (16 s against 0.7 s unlocked) |
| Killed apply (measured) | pg, SIGKILL at 3 s and 25 s: orphan container, next apply `Conflict`; local: a finished destroy was saved; SIGINT: graceful, recorded, tainted; `errored.tfstate` if the save fails |
| Secrets (measured) | sensitive output masked in apply, plain text in state, `state pull`, `show -json`, `output NAME`, saved plans; ephemeral value absent from both |
| Refactor (measured) | rename: `1 to add, 1 to destroy` without `moved`, 0 changes with; count to for_each: one `moved` per instance |
| Release, adopt (measured) | `removed` + `destroy = false`: still running; generated import config would have replaced the container (`env`) |
| Recovery (measured) | lost: `2 to add`; truncated: not parsed as JSON; `state push` refused older serial, foreign lineage; `-force` of an older state orphaned a container |

```text
terraform init (backend "pg" {}, PG_CONN_STR)   plan -lock-timeout=60s   force-unlock LOCK_ID   workspace new N   init -migrate-state
moved { from = a  to = b }   removed { from = x  lifecycle { destroy = false } }   import { to = x  id = "..." }
terraform plan -generate-config-out=generated.tf   state list | rm | mv | pull | push   import ADDR ID
```
## E3 Modules, environments and blast radius

**The 60-second version.** Modules are pinned code; promote by moving the pin one environment at a time
and reading each environment's plan. Environments are directories with their own state and credentials;
workspaces share code and backend. Size states by blast radius and ownership; plan time grows faster than
resource count. Wire states with data sources or published values, not `terraform_remote_state`.

| | |
|---|---|
| Modules (measured) | `init` clones `git::...?ref=` into `.terraform/modules`, `modules.json`; resources at `module.NAME.*`; validation fails at plan |
| Promotion (measured) | new ref: `Module source has changed` until `init`; one added label replaced dev's container; pinned prod `No changes` |
| Workspaces (measured) | `terraform.tfstate.d/NAME`; `.terraform/environment`; `TF_WORKSPACE` overrides |
| State size (measured) | 1,000 `terraform_data` about 1.0 s, 5,000 about 6.2 s to plan (one `count` block); 2.58 MB state |
| Remote state (measured) | consumer read a sensitive token; after a failed producer apply the plan-time output named a missing network; a successful rename was followed |
| Data source (measured) | saw the real network after the failure; broke on a rename (`network e3-shared not found`) |
| Pinning | the lock file records providers only: pin modules exactly in environment roots |

```text
module "x" { source = "git::https://...?ref=<tag|sha>" }   module "y" { source = "org/name/provider"  version = "~> 1.2" }
terraform init [-upgrade]   terraform workspace new|select|show   data "terraform_remote_state" "n" { backend = "..." config = {...} }
```

## E4 Testing, policy and the OpenTofu split

**The 60-second version.** Test in layers by cost: fmt and validate (no values, no provider), conditions in
plan, mocked `terraform test` for logic, real-provider tests before release (they can leak). Put policy on
`show -json` of the real plan, test rules on replace and delete plans, decide what unknown means, and fail
on engine errors. OpenTofu is the MPL fork: same language and providers, different registry, lock entries,
test details and state encryption. One tool per state.

| | |
|---|---|
| validate (measured) | exit 0 with no values, a rule-breaking value, a dead provider socket; caught a misspelt argument |
| terraform test (measured) | default `command = apply`; 4 mocked runs 0.07 s by JUnit (1.8 s with the container start), a real container's 2 runs 1.46 s; failed assertion: next run runs; error: rest skipped |
| Mocks (measured) | random 8-character strings, empty lists; pin with `mock_data`, `override_resource` |
| Leaks (measured) | teardown failure: exit 1, `2 passed, 0 failed`, state in `.terraform/test/*.tfstate` |
| Conditions (measured) | precondition: error; `check`: warning; a check's data source makes `-detailed-exitcode` 2 with no changes |
| Policy (measured) | static scan missed a TF_VAR value (it read defaults and `--var-file`); a skip-deletes rule missed a replacement; unknowns absent from `after` (a "present and bad" rule silent, a "missing" rule fired); `-policies` without plugin: exit 0 |
| Licence (documentation) | BSL 1.1 announced August 2023 (MPL at v1.5.7, BSL at v1.6.0); Linux Foundation OpenTofu 20 September 2023; 1.6.0 January 2024, CNCF Sandbox April 2025 |
| OpenTofu (measured) | `registry.opentofu.org`; state read with no changes, addresses rewritten; lock file flips; `x.tofu` replaces `x.tf` of the same name; `-exclude`; encryption unreadable to Terraform; `required_version` not enforced by tofu |

```text
terraform fmt -check -diff   terraform validate   terraform test [-filter=F] [-junit-xml=F] [-verbose]
run "x" { command = plan  variables {...}  assert { condition = ...  error_message = "..." }  expect_failures = [var.v] }
mock_provider "p" { mock_data "t" { defaults = {...} } }   override_resource { target = r.x  values = {...} }
terraform plan -out=p && terraform show -json p > plan.json   conftest test -p policy plan.json
checkov -f plan.json --framework terraform_plan   tofu plan -exclude=ADDR   terraform { encryption { ... } }  (OpenTofu)
```

## E6 CI/CD architecture and engines

**The 60-second version.** Build once per commit, sign the digest, promote that digest; rebuilds and some
copies change it. Jobs share nothing but declared outputs and artefacts. Event fields are attacker input:
never `${{ }}` them into scripts. Masking is exact-string replacement. Tags move; pin SHAs or use a
lockfile. OIDC replaces stored keys, and the trust policy is the boundary. Tekton: a pod per task, a
container per step.

| | |
|---|---|
| Graph (measured, act) | matrix shards started within 0.02 s; 0.5 to 0.6 s per `needs` hop in act (a runner allocation on hosted CI); failed dependency skipped dependants; `if: always()` printed `failure`; act did not apply `fail-fast` |
| Injection (measured, act) | `${{ github.event.pull_request.title }}` in `run:` executed a command; via `env:` it stayed text |
| Masking (measured, act) | exact value `***`; base64, spaced, reversed, prefix in clear in act; GitHub's runner also masks base64 and some escapes (its source); `::add-mask::` for derived values |
| Tags and digests (measured) | a force-pushed tag served new code, a SHA pin did not; plain rebuilds differ; `SOURCE_DATE_EPOCH` + `rewrite-timestamp` + no provenance identical; a single manifest: `imagetools create` wrapped it in a new index, pull-tag-push kept it; an index: both kept it |
| Tekton (measured) | `/tekton/bin/entrypoint`: each step waits for the file the previous one posts (`/tekton/run/0/out`); results in termination messages (4 KB per container, docs); 4 to 7 s beyond the work per TaskRun on kind |
| GitHub (documentation) | SHA-pinning policy (Aug 2025); immutable releases (Oct 2025); `actions.lock` lockfiles (Oct 2026); `pull_request_target` blocked by default in public repos from 2 Dec 2026 |
| OIDC (documentation) | `permissions: id-token: write`; `sub` `repo:ORG/REPO:environment:NAME` (new repositories from 15 July 2026: `repo:OWNER@ID/REPO@ID:...`); check `aud`; condition on `sub`, `job_workflow_ref`, IDs |

```text
permissions: {}            jobs.X.permissions: { contents: read, id-token: write }
env: { TITLE: ${{ github.event.pull_request.title }} }  run: echo "$TITLE"      echo "::add-mask::$DERIVED"
uses: owner/action@<40-hex SHA>    gh actions-lock    docker buildx imagetools inspect IMG --format '{{.Manifest.Digest}}'
SOURCE_DATE_EPOCH=... docker buildx build --provenance=false --output type=image,name=R/x,push=true,rewrite-timestamp=true .
kubectl get taskruns    kubectl logs POD -c step-NAME    jobs.X.concurrency: { group: ..., cancel-in-progress: true }
```

## E7 Runners, caching and artefacts

**The 60-second version.** A runner, a cache and a registry all carry state between runs. Reused runners
let one job attack the next, even with a wiped workspace or separate users; use hosted or ephemeral (JIT,
ARC) runners, never self-hosted for public repositories, and no Docker socket in jobs. A cache is correct
only if its key covers every input, entries are immutable, and a cache is a trust boundary. BuildKit keys
`RUN` on its text and the build arguments in scope. Use `mode=max` registry caches for ephemeral builders;
cache mounts are not exported. Registry deletes remove references; garbage collection frees space,
read-only.

| | |
|---|---|
| Runners (measured) | reused runner: job A's file, planted `node`, and a process reading job B's token from `/proc`; a wiped workspace did not help; separate uids: the token still leaked through the command line; a new container per job: none; Docker socket: read another container's token |
| Runners (documentation, source) | hosted: a new VM per job; self-hosted almost never for public repositories; `--ephemeral`, JIT (`--jitconfig`); the runner kills leftovers by `RUNNER_TRACKING_ID`; ARC: listener, `EphemeralRunnerSet`, a pod per job, `minRunners`/`maxRunners`, `dind` or `kubernetes` mode |
| `actions/cache` (measured, act) | key on `package.json`: exact hit served `lib 1.0` after the lock moved to 2.0, never re-saved; key on the lock file + `restore-keys`: partial restore, install, new key |
| `actions/cache` (documentation) | exact then prefix, newest wins; immutable; own branch + default (+ PR base); 7 days unused; 10 GB default (more, paid, since Nov 2025); only trusted triggers write the default branch's cache today |
| BuildKit (measured) | `COPY .` first: 5.2 s rebuild, deps first: 1.0 to 1.1 s; cached `RUN wget` kept 1.0, `ADD URL` saw 1.1; `ARG` above a `RUN` reran it; a new secret value did not; after emptying the builder and changing the source `mode=max` 2.0 to 2.1 s, `mode=min` 7.7 to 7.8 s; cache mounts not exported |
| Artefacts (documentation) | GitHub 90 days default, 1 to 90 public, 1 to 400 private; v4+ immutable, unique names, `overwrite`; hidden files excluded by default |
| Registry (measured) | digest delete removed `v1` and `prod`, freed nothing; `garbage-collect` freed it; overwritten tag's manifest kept until `--delete-untagged`; index children kept; a tag `DELETE` removed only the tag; deletes disabled: 405 |

```text
key: deps-${{ runner.os }}-${{ hashFiles('**/package-lock.json') }}   restore-keys: deps-${{ runner.os }}-
if: steps.c.outputs.cache-hit != 'true'      ./config.sh --url URL --token T --ephemeral
docker buildx build --cache-from type=registry,ref=R/cache:main --cache-to type=registry,ref=R/cache:BRANCH,mode=max .
docker buildx build --no-cache-filter STAGE .      COPY package.json package-lock.json ./ ; RUN npm ci ; COPY . .
curl -X DELETE https://R/v2/REPO/manifests/sha256:...   registry garbage-collect [--dry-run] [--delete-untagged] config.yml
```

## E8 GitOps with Argo CD and Flux

**The 60-second version.** A controller in the cluster pulls Git and reconciles forever: no cluster
credentials in CI, Git as the audit log, revert as rollback. Without a webhook a push takes minutes
(comparisons minutes apart, a 3 min revision cache); with one, seconds. Drift shows at once, but only
`selfHeal` reverts it, and only for fields Git sets. Prune is opt-in and acts at the next comparison.
Waves and hooks order a sync; automated syncs retry 5 times by default. Promote by committing a digest
into the next environment's folder. Secrets via External Secrets, SOPS or Sealed Secrets.

| | |
|---|---|
| Reconcile (measured, Argo CD) | first sync 11.6 to 12.6 s; push with no webhook about 190 s (167 to 426 s over seven runs); push with a Gitea webhook 0.8 to 1.1 s |
| Drift (measured) | OutOfSync at once; no `selfHeal`: stays; `selfHeal`: reverted (first immediately, then 2, 6, 18 s backoff); hand-added annotation, label, env var ignored |
| Prune (measured) | off: orphan kept, auto-sync skipped; turned on: at the next comparison (a refresh made it immediate) |
| Waves and hooks (measured) | PreSync, waves -1/0/1 two seconds apart, PostSync; failing PreSync blocked the rollout; default `retry.limit: 5`, then Failed and not retried for that commit |
| ApplicationSet (measured) | list generator per env; promotion = one-line digest commit; hand edits to generated apps reverted |
| Flux (measured) | interval 1m: push 61.3 to 61.4 s, drift reverted 58.0 to 58.5 s; reconcile request at once; `prune: true` by inventory |
| Docs | hooks PreSync, Sync, Skip, PostSync, SyncFail, PreDelete, PostDelete; Argo CD renders Helm with `helm template`; AppProjects, sync windows, resources finalizer; 3.0: annotation tracking, fine-grained RBAC |

```text
spec.syncPolicy: { automated: { prune: true, selfHeal: true }, retry: { limit: 3 }, syncOptions: [CreateNamespace=true] }
metadata.annotations: { argocd.argoproj.io/sync-wave: "-1" }   { argocd.argoproj.io/hook: PreSync }
kubectl -n argocd annotate application APP argocd.argoproj.io/refresh=normal --overwrite      # webhook: POST /api/webhook
kubectl -n flux-system annotate gitrepository SRC reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite
images: [{ name: app, digest: sha256:... }]      # kustomize overlay per environment; promote = copy the digest
```

## E10 Trunk-based development and release safety

**The 60-second version.** Small changes merged at least daily, tested as the merged result on the latest
main (merge queue). Deploy is not release: flags release, and a flag change must not need a deploy.
Readiness keeps versions that fail their probe out of traffic; it catches only what it probes.
Kubernetes reports a stalled rollout but never rolls back. Roll back when the old version is good and
compatible, roll forward otherwise. DORA: five metrics in two groups, per service, never targets.

| | |
|---|---|
| Merge skew (measured) | two green branches, clean merges, main red; the merged-result test rejected the second |
| Flags (measured) | mounted ConfigMap: pods updated at different times over more than a minute; env var: only after restart |
| Rollouts (measured) | never-ready: 0 errors with `maxUnavailable` 0 or 1 (readiness), `ProgressDeadlineExceeded`, `rollout status` exit 1, no auto-rollback; static-file probe: bad version completed, errors until undo; app-endpoint probe: stalled, 0 errors |
| Defaults (measured) | `progressDeadlineSeconds` 600, `revisionHistoryLimit` 10, `maxSurge`/`maxUnavailable` 25%/25% |
| DORA (documentation) | throughput: change lead time, deployment frequency, failed deployment recovery time; instability: change fail rate, deployment rework rate (2024) |
| Gaming (computed, synthetic) | deploys counted thrice 2.5 to 6.8/day, 14% to 5% fail; lead time from merge 4 h to 1 h; a relabelled failure halves recovery, rework rate still counts it |

```text
on: [pull_request, merge_group]                  # required checks must also run for the merge queue
kubectl rollout status deploy/APP --timeout=10m || kubectl rollout undo deploy/APP   # exit 1 on ProgressDeadlineExceeded
kubectl get deploy APP -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}'
strategy: { rollingUpdate: { maxSurge: 1, maxUnavailable: 0 } }
progressDeadlineSeconds: 120
readinessProbe: { httpGet: { path: /serving-path-check, port: 8080 } }
```

## E11 Database migrations in pipelines

**The 60-second version.** Most `ALTER TABLE` forms need ACCESS EXCLUSIVE; while one waits, every later
query on the table queues, so set `lock_timeout` (it caps the stall) and retry. Know which changes rewrite
(volatile defaults, most type changes) and which are metadata only. Constraints `NOT VALID` then
`VALIDATE`; indexes `CONCURRENTLY`, outside a transaction. Renames and drops by expand and contract, with
sync for inserts and updates; contract a release later. Code rolls back; data does not.

| | |
|---|---|
| Lock queueing (measured) | instant `ADD COLUMN` waited about 11 s behind a 12 s transaction; three readers queued behind it; `lock_timeout = '2s'` capped the stall at about 2 s |
| Rewrites (measured, 2 M rows) | constant, `NOT NULL` and `now()` defaults: ms, no rewrite; `clock_timestamp()` default and `int` to `bigint`: about 1 s, table and index rewritten |
| Constraints and keys (measured) | `NOT VALID` instant; `VALIDATE` SHARE UPDATE EXCLUSIVE; PostgreSQL 18 `NOT NULL ... NOT VALID`; foreign key SHARE ROW EXCLUSIVE on both tables |
| Indexes (measured) | plain build blocked inserts for about 1 s; `CONCURRENTLY` did not; not in a transaction; failure leaves `indisvalid = false` |
| Rename (measured) | direct rename broke v1; expand with v1 running: 0 errors; v1 and v2 together: 0 errors; after contract v1 failed every statement |
| Backfill (measured) | 2 M rows in 41 batches: about 27 s, about 920 MB of WAL, about 2 M dead tuples, table 173 to 404 MB |

```sql
SET lock_timeout = '3s';                                          -- per lock attempt; retry with backoff
ALTER TABLE t ADD COLUMN c int;                                   -- nullable or non-volatile default: metadata only
ALTER TABLE t ADD CONSTRAINT k CHECK (c >= 0) NOT VALID;  ALTER TABLE t VALIDATE CONSTRAINT k;
CREATE INDEX CONCURRENTLY t_c ON t (c);    -- not inside BEGIN; no short statement_timeout; check pg_index.indisvalid
SELECT pid, pg_blocking_pids(pid), wait_event_type, now() - xact_start, query FROM pg_stat_activity ORDER BY xact_start;
```

## E9 Progressive delivery

| | |
|---|---|
| Canary | setWeight -> analysis -> ...; replica ratio without a traffic router |
| Blue/green | preview Service, pre-promotion analysis, switch active; old RS 30 s |
| Analysis | SLIs of the new version; Job metric exit 0 = pass; failureLimit; initialDelay |
| Lab | bad canary aborted in 20 s with 2.5 to 3.9% user errors; blue/green 0%; good canary 33 s |
| Exposure | weight x error rate x time |

## E5 Alternatives: Crossplane, Pulumi, Ansible

| | Finds drift | Repairs drift | Lab |
|---|---|---|---|
| Terraform | plan (implicit refresh) | apply | plan exit 2; red until apply |
| Pulumi | refresh, `up --refresh` | `up --refresh` | `up` without refresh: "unchanged", stayed red |
| Ansible | `--check --diff` | next run | changed=1 in check mode |
| Crossplane | poll (default 10 m +- 10%) or watch | the controller | watch ~2 s, 30 s poll ~30 s, default < 10 min |
