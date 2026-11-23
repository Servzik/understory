# E7 Runners, caching and artefacts

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-11-23
**Prerequisites:** [E6](06-cicd-architecture.md) (pipelines, build once and promote by digest, act),
[A4](../01-foundations/04-cgroups-namespaces.md) (namespaces, `/proc`), [F8](../06-devsecops-supply-chain/08-signed-image-admission.md)
(digests and signatures). GitOps deploys are in E8.

**Progress**

- [ ] I can explain what a reused runner leaks between jobs, and what ephemeral and just-in-time runners change
- [ ] I can describe how autoscaled runners work on Kubernetes (Actions Runner Controller)
- [ ] I can design a cache key that is correct, and say why a cache can make a build wrong or unsafe
- [ ] I can explain BuildKit's cache keys, registry caches and `mode=min` versus `mode=max`
- [ ] I can set artefact retention and run registry garbage collection safely
- [ ] I can triage a 40-minute build
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

E6 was about what a pipeline is allowed to do. This chapter is about where it runs and what it keeps:
the runner a job lands on, the caches that make it fast, and the artefacts and images it leaves behind.
All three carry state from one run to the next, which is where both speed and trouble come from. A
runner reused across jobs is fast and is also a place an earlier job can leave a trap. A cache saves
minutes and serves an old dependency for weeks if its key misses an input. A registry grows until someone
deletes images, and a delete does not free a byte until garbage collection runs. The interview questions
follow: "self-hosted or hosted runners, and what is the security trade-off?", "why is my cache making
builds wrong?", "how do you cut a 40-minute build?". The lab measures each mechanism on one machine.

## Mental model

```text
 runner      = the machine a job runs on.  hosted: a new VM per job (GitHub's docs; single-CPU runners
               are containers)
               self-hosted persistent: the same machine for job after job, state accumulates
               self-hosted ephemeral (--ephemeral, just-in-time): one job, then destroyed
 cache       = key -> saved files. A hit skips work. Correct only if the key covers every input
               that changes the result (lock file, toolchain, OS, architecture); an entry is never updated.
               Shared by every workflow that can write it: a trust boundary as well as an optimisation
 layer cache = BuildKit: a step's key = its parent + the instruction (RUN: the command text and the build
               arguments in scope; COPY: file checksums). A changed key invalidates that step and every later one
 artefact    = a run's output kept for later jobs or people (test reports, binaries); expires by retention
 registry    = blobs (layers, configs) referenced by manifests, manifests referenced by tags or indexes.
               delete removes references; garbage collection removes unreferenced blobs
```

## How it actually works

### The lab

The lab script ([lab page](../labs/supply-chain.md), `run-e7.sh` in `labs/06-supply-chain`) uses plain
containers as runners (a persistent runner is one long-lived container that runs every job; an ephemeral
runner is a new container per job), runs `actions/cache` v6.1.0 under **act** 0.2.97 (whose cache server
imitates GitHub's, so cache results are labelled as act's), and runs BuildKit v0.35.1 in a dedicated
`docker-container` builder with a local `registry:3`. Figures are from runs 5 and 6 of the published
script, which passed 5 of 5 checks each. Runs 2 and 3 of an earlier version passed too; a review then
added the controls described below (a nonce, a `mode=min` control, a wiped workspace, separate users,
build arguments, secrets, cache mounts, a multi-platform image, a registry with deletes disabled), and
run 4 failed on two problems of its own; the lab page lists what each run taught.

### Persistent versus ephemeral runners (measured, containers)

Job A ran a short script, as a malicious dependency or a compromised pull request could: it wrote a file,
put a `node` wrapper earlier on `PATH` that logged its arguments, and started a background loop that read
every process's environment and command line, looking for `DEPLOY_TOKEN`. Job B, an ordinary deploy, then
set `DEPLOY_TOKEN` and ran `node` with the token as an argument. The "runner" here runs every job as root
and never cleans up processes; that is the model being tested, not GitHub's runner (see below).

| Job B saw | Persistent, same user | Same, workspace deleted before job C | Persistent, job A uid 1000, job B uid 1001 | Ephemeral (a new container per job) |
|---|---|---|---|---|
| Job A's file | yes | no | yes (in `/tmp`) | no |
| `command -v node` | job A's wrapper `/usr/local/sbin/node` | job A's wrapper | `/usr/local/bin/node` (job A could not write `/usr/local/sbin`) | `/usr/local/bin/node` |
| Job A's background loop | running | running | running | none |
| The token from the environment (`/proc/PID/environ`) | taken | taken | not readable | no |
| The token from the command line (`/proc/PID/cmdline`) | taken, and logged by the wrapper | taken | **taken** | no |

| Also measured | Runs 5 and 6 |
|---|---|
| Container overhead on Docker Desktop (median of 5): `docker run --rm IMAGE true` | 526 to 564 ms |
| The same command by `docker exec` into the running container | 281 to 352 ms |
| A job container given `/var/run/docker.sock` | read another container's `DEPLOY_TOKEN` with `docker inspect`, and listed the host's 6 running containers |

Nothing here needed a kernel exploit: the same filesystem and process namespace were enough, and deleting
the workspace between jobs did not help, because the trap was a process and a file outside it. Separate
users stopped the environment read and the `PATH` plant but not the command-line read, which is why
GitHub's hardening guide warns that secrets passed as command-line arguments can be seen by other jobs
(it gives `ps x -w`). The overhead row is only the container's own create, start and remove: real
ephemeral runners also pay for a VM or pod, image pulls, registration and cold caches, none of which this
measured.

GitHub's runner does clean up some of this. At job end it kills processes that carry the job's
`RUNNER_TRACKING_ID` environment variable, unless `process.clean` is turned off (actions/runner
`JobExtension.cs`); a process started with a different or empty value is not matched, so a deliberate
attacker survives it. GitHub's hardening guide says self-hosted runners can be persistently compromised by
untrusted workflow code, that even automation which destroys the runner after each job cannot guarantee a
self-hosted runner only runs one job, and that self-hosted runners should almost never serve public
repositories, because anyone can open a pull request. Registering a runner with `./config.sh ...
--ephemeral` makes it take one job and de-register; a just-in-time runner is created through the REST API
with a one-time configuration (`./run.sh --jitconfig ...`) and is removed after at most one job. The guide
adds that reusing the underlying hardware for JIT runners can still expose data, so the automation must
give each one a clean machine. GitHub-hosted runners are a new VM per job, apart from single-CPU runners,
which are containers (standard Linux: 4 vCPU, 16 GB RAM in public repositories; 2 vCPU, 8 GB in private
ones, per the runner reference).

The Docker socket line matters on its own: a job that can talk to the host's Docker daemon controls the
host. It can read other containers' environments (measured), start a privileged container, or mount the
host's root. Building images in CI without handing jobs the socket is why rootless BuildKit, Kaniko-style
builders and remote builders exist.

### Autoscaled runners on Kubernetes: Actions Runner Controller (from documentation)

Actions Runner Controller (ARC) is GitHub's Kubernetes operator for self-hosted runners, installed from two
Helm charts (`gha-runner-scale-set-controller` and `gha-runner-scale-set`). A **runner scale set** is a group
of identical runners that GitHub assigns jobs to by label. The controller starts a **listener** pod per
scale set, which holds a long-poll HTTPS connection to the Actions service; when jobs are available, it
patches an `EphemeralRunnerSet` with the desired count, and the `EphemeralRunner` controller creates runner
pods, each with a just-in-time configuration, and deletes them when their job is done (ARC concepts page).
The deployment guide gives the sizing rule: the target is `minRunners` plus the assigned jobs, never above
`maxRunners`; with neither set it scales from zero to the number of jobs. Jobs that use containers or
services need a `containerMode`: `dind` (a privileged Docker-in-Docker container in each runner pod) or
`kubernetes` (runner container hooks create a separate pod for the job's container, which needs a
persistent volume; ARC's release notes add a `kubernetes-novolume` mode).

The trade-off: ephemeral pods start cold, so every job pays for image pulls, dependency downloads and
build caches unless they come from somewhere remote (a registry cache, a dependency proxy, a warm node
image). `minRunners` buys a warm pool at the cost of idle capacity. Runner pods share their node's kernel,
so a pool that runs untrusted code needs its own nodes, and a sandboxed runtime (gVisor or Kata
Containers) is the stronger option; `dind` puts a privileged container on those nodes. GitLab's equivalent
is the runner's executor choice (Docker, Kubernetes, autoscaled instances); its caches live where the
runner runs unless a distributed cache (S3-compatible storage) is configured.

### `actions/cache`: a key that omits an input (measured in act; rules from documentation)

One workflow cached a fake dependency directory two ways. **wrong** keyed it on `hashFiles('package.json')`
and skipped the install on a hit; **right** keyed it on `hashFiles('lock.txt')`, with `restore-keys: right-`,
and always ran the install unless the hit was exact. Run 1 installed `lib 1.0`; then only the lock file
changed to `lib 2.0`.

| Run | wrong (key on `package.json`) | right (key on the lock file, restore-keys) |
|---|---|---|
| 1, empty cache | miss, installed `lib 1.0`, saved | miss, installed `lib 1.0`, saved |
| 2, lock file now `lib 2.0` | exact hit, `cache-hit=true`, **used `lib 1.0`**; post step: hit on the primary key, not saving | restored the old entry through `restore-keys` (`cache-hit=false`), install ran over it, used `lib 2.0`, saved a new key |
| 3, no change | exact hit, still `lib 1.0` | exact hit on the new key, `lib 2.0` |

The wrong key will serve `lib 1.0` until someone edits `package.json`, because an exact hit is never saved
again and nothing else invalidates it. On a miss `cache-hit` was empty rather than `false`, as the
`actions/cache` README documents, so test `!= 'true'`, as the workflow did.

The rules, from GitHub's dependency caching reference:

- **Matching:** an exact match on `key` first, then each `restore-keys` entry in order as a prefix; with
  several prefix matches, the most recently created entry wins. `cache-hit` reports an exact match.
- **Immutability:** the contents of an existing cache cannot be changed; a new key makes a new entry.
- **Scope:** a run can restore caches from its own branch and the default branch (and the base branch for
  a pull request); not from sibling or child branches, or other tags. A pull request's caches are created
  for its merge ref and are only restored by re-runs of that pull request.
- **Who can write the default branch's cache (current documentation):** only `push`, `workflow_dispatch`,
  `repository_dispatch`, `delete`, `registry_package`, `page_build` and `schedule`; lower-trust triggers
  such as `pull_request_target`, `issue_comment` and `workflow_run` get read-only access to it.
- **Limits:** entries not accessed in 7 days are removed; 10 GB per repository by default, evicting the
  least recently used; since 20 November 2025 the limit can be raised in the Actions settings on paid
  plans, billed for the excess (GitHub changelog); about 200 uploads and 1,500 downloads per minute per
  repository.

**Cache poisoning.** A cache is shared by every workflow that can write it, so it is a trust boundary.
Adnan Khan's May 2024 research showed the attack: with code execution in a default-branch workflow, an
attacker could read the cache service URL and token from the runner's memory, fill the 10 GB to evict
entries ("cache blasting"), and plant poisoned ones under the keys a release workflow would restore; he
advises never running untrusted code in the default branch's context and not using caches in release
workflows. In December 2024 the Ultralytics project's PyPI releases 8.3.41 and 8.3.42 shipped a
cryptominer. The entry point was a `pull_request_target` workflow (`format.yml`) whose composite action
put the pull request's branch name, which held a shell payload, straight into a command. William
Woodruff's analysis concludes the payload very probably reached the release build through a poisoned pip
cache (an inference he backs with the poisoned entry Khan found); the fix removed caching from the
release path. Two more versions, 8.3.45 and 8.3.46, were then uploaded with a PyPI API token, which
removing the cache did not prevent: revoke long-lived publishing tokens and put Trusted Publishing behind
a protected deployment environment. Both attacks relied on a `pull_request_target` run being able to
write the default branch's cache; the current documentation makes such triggers read-only (I found no
date for that change), so check which triggers can write your caches rather than assume.

### BuildKit's layer cache: what the key sees (measured)

| Change | Dockerfile | Step affected | Result |
|---|---|---|---|
| A source file | `COPY . /app` then `RUN install` (4 s) | the install | ran again: rebuild 5.2 s |
| A source file | `COPY deps.txt`, `RUN install`, then `COPY src` | the install | cached; only `COPY src` ran: rebuild 1.0 to 1.1 s |
| The server behind a URL changed from 1.0 to 1.1 | `RUN wget -qO /version URL` | `RUN wget` | cached: the image still said **1.0** |
| The same | `ADD URL /version-add` | `ADD` | fetched again: 1.1 |
| The same, built with `--no-cache-filter fetch` (the stage's name) | `RUN wget` | `RUN wget` | ran: 1.1 |
| `--build-arg BUILD_ID` from 1 to 2 | `ARG BUILD_ID` before a `RUN` that never reads it | that `RUN` | ran again (2.1 s) |
| The same | `ARG BUILD_ID` after the `RUN` | that `RUN` | cached |
| The secret's value from 4 to 10 bytes | `RUN --mount=type=secret,id=tok ... wc -c` | that `RUN` | cached: the image still recorded 4 bytes |

Docker's cache invalidation page gives the rules behind this. A `RUN` step matches the cache on its
command text and its parent, not on what the command fetched, so `apt-get update`, `curl .../latest` or
`pip install` without a lock file keep returning what they returned the first time; `ADD` of a URL is
different, because BuildKit fetches the URL to compute the key. `COPY` and `ADD` compute a cache checksum
over the copied files; the page says file metadata counts and modification times do not. Once a step
misses, every later step in that stage misses too, hence the page's advice to order instructions "from
less frequently changed to more frequently changed". Build arguments invalidate the cache, and the lab
shows the sharp edge: an `ARG` is in scope for every later `RUN`, so changing it reran a step that never
used it (put per-build values such as commit SHAs or build numbers after the expensive steps). Secret
values are not part of the key, so a rotated secret does not rebuild anything. The ways out of a stale
network input are to pin it (a version or checksum in the Dockerfile, so the text changes), use `ADD`
with a checksum, pass a changing build argument, or use `--no-cache-filter` or `--no-cache`.

One run-to-run oddity worth knowing: in an earlier version of the lab, a third build of the `ADD` stage
against busybox's web server failed with `invalid not-modified ETag`, because the server answered
BuildKit's conditional request with 304 and no ETag. `ADD` of a URL depends on the server's caching
headers.

### Registry caches: `mode=min` versus `mode=max` (measured)

A fresh builder has no cache, and in CI an ephemeral runner is a fresh builder. A registry cache exports
BuildKit's cache to an image reference (`--cache-to type=registry,ref=R/cache:TAG,mode=...`) and imports it
in the next build (`--cache-from`). The test Dockerfile had a 5 s install step in a `build` stage that the
final image (`FROM scratch`, one copied file) does not contain; the install step writes a random nonce, so
the output shows whether that step ran or came from a cache.

| Build (runs 5 and 6) | `mode=min` | `mode=max` |
|---|---|---|
| Cold, exporting the cache | 8.1 to 8.6 s | 8.1 to 8.2 s |
| Same builder, nothing changed | 1.0 to 1.1 s, all steps cached | 1.0 s |
| Builder emptied, source unchanged, `--cache-from` (the control) | 2.2 to 2.4 s: the final layer imported, the cold build's nonce | 2.0 to 2.1 s, the cold build's nonce |
| Builder emptied, source changed, `--cache-from` | 7.7 to 7.8 s: **install ran** (5.1 s), a new nonce | 2.0 to 2.1 s: install layer **imported**, the cold build's nonce |
| Cache in the registry | 1 blob, 0.1 kB | 6 blobs, 2,212 kB |
| Builder emptied, no import | 7.6 to 7.7 s, install ran | |

The control shows both caches worked: with nothing changed, `min` satisfied the build from the final
layer alone, without running the build stage. The difference appears only when something upstream of the
final layer changes: `min`, the default, exports only the layers of the resulting image, so the
intermediate stage is gone; `max` exports every layer, including intermediate stages (Docker's cache
backend documentation). The price is size: here 6 blobs and 2.2 MB (the busybox base of the build
stage) against one tiny blob; with a real toolchain stage the gap is much larger. In the plain-text
progress output, a step satisfied from an imported cache shows `CACHED` when nothing after it needs its
files, and blob downloads, `extracting` and `DONE` when a later step must run on top of it; the nonce, not
the label, proves which happened.

**Cache mounts are not in the registry cache.** A step with `RUN --mount=type=cache,target=/c` saw an
empty `/c` on its first build and `run-1` on the second in the same builder; after the builder was
emptied and a `mode=max` cache imported, `/c` was empty again. Cache mounts (package-manager caches)
speed up a long-lived builder; on ephemeral builders they need their own persistence, or the dependencies
belong in a layer.

The backends are `inline` (in the image itself; no `mode`), `registry`, `local`, `gha` (the Actions cache,
beta, so it shares the 10 GB limit, the scope rules and the poisoning risk), `s3` and `azblob`
(experimental); Docker's default `docker` driver supports `inline`, `local`, `registry` and `gha` only with
the containerd image store. In CI, a registry cache per branch with a fallback to the main branch's
(`--cache-from` accepts several) gives most of the benefit.

### Artefacts and retention (from documentation)

| | GitHub Actions | GitLab CI |
|---|---|---|
| Default retention | 90 days for artefacts and logs | the instance's default expiry (30 days, per the caching page) |
| Range | 1 to 90 days in public repositories, 1 to 400 in private ones; `retention-days` per upload | `expire_in` per job |
| Changing it | applies to new artefacts only | |
| Kept regardless | | by default, the latest successful pipeline's artefacts on each ref |
| Overwrite | `upload-artifact` v4 and later: immutable, names unique per run; `overwrite: true` deletes the old one first (a new ID) | |
| Limits and defaults | 500 artefacts per job; storage counts against the account's quota; hidden files excluded unless `include-hidden-files: true` | |

A cache and an artefact are different contracts: a cache is an optimisation that may vanish at any time
and must never be needed for correctness; an artefact is an output that later jobs or people rely on, for
a stated time. Release binaries and the images you deploy are neither: they belong in a registry or
release store with their own retention. Artefacts are also a leak path: an uploaded workspace can carry
`.git/config` with a token or a `.env` file, which is why `upload-artifact` now skips hidden files by
default.

### Registry deletes and garbage collection (measured, `registry:3`)

| Step (runs 5 and 6) | Result | Blobs on disk |
|---|---|---|
| Push `app:v1` and `app:v2` (busybox plus 5 MB of random data each); `PUT` v1's manifest as `app:prod` | 201; tags `prod`, `v1`, `v2` | 12,172 kB |
| `DELETE /v2/app/manifests/v2` (a tag) | 202; only the tag went; the manifest was still pullable by digest | |
| `DELETE /v2/app/manifests/<v1 digest>` | 202; tags `v1` **and `prod`** gone; `GET prod` 404 | unchanged |
| `garbage-collect --dry-run` (registry stopped) | 3 blobs eligible | unchanged |
| `garbage-collect` | 3 blobs removed | 7,264 kB |
| Push `app:v3` twice with different content; push `app:multi` for two platforms (an index with 4 children: 2 platform manifests and, in a separate check with the same builder, 2 provenance attestation manifests) | the old v3 manifest untagged, still pullable by digest | 19,100 to 19,104 kB |
| `garbage-collect` again | nothing removed: untagged manifests still count | unchanged |
| `garbage-collect --delete-untagged` | old v3 and v2 manifests 404; `app:multi` and all 4 children 200; BuildKit's tagged cache still imported (same nonce) | 9,284 to 9,288 kB |
| `DELETE` on a second `registry:3` with `REGISTRY_STORAGE_DELETE_ENABLED=false` | 405, `UNSUPPORTED` | |

Three lessons. A delete by digest removes the manifest from every tag that points at it, so a retention
job that deletes "old" digests can delete what production runs under another tag. A delete frees nothing;
the distribution project's documentation describes garbage collection as stop-the-world mark and sweep
that must run with the registry read-only or stopped, because an upload during the sweep can lose layers.
And an overwritten tag leaves the old manifest behind until `--delete-untagged`, which also removes any
manifest you meant to keep by digest only (a deploy pinned by digest whose tag moved); children of a
tagged index survived it. Deletes were enabled here because the `registry:3` image's default
configuration turns them on; with them off the registry answered 405. `registry:3` also accepted a
`DELETE` on a tag and removed just the tag, while the older registry API document calls deleting a
manifest by tag deprecated, so check what your registry does. Hosted registries wrap the same mechanics
in retention rules (for example ECR lifecycle policies or Artifact Registry cleanup policies): keep the
last N per tag pattern, never delete what is deployed, and run them in dry-run first.

### Cutting a 40-minute build (a method)

Measure before changing anything, then remove work, then make the remaining work faster:

1. **Split queue time from run time.** A job that waits 15 minutes for a runner needs capacity (a warm
   pool, `minRunners`, more runners), not a faster build. The jobs API gives both (a job's creation and
   start times).
2. **Find the critical path.** The longest chain of `needs`, not the sum of all jobs. Per-step timings
   and BuildKit's build history show which step dominates.
3. **Do less.** Path filters and affected-only builds in a monorepo; skip docs-only changes; move slow
   checks that do not gate the merge out of the critical path (nightly, post-merge).
4. **Cache correctly.** Dependency caches keyed on the lock file (and OS, toolchain); Dockerfiles ordered
   so source changes do not reinstall dependencies (5.2 s to 1.0 s in the lab); per-build `ARG`s after the
   expensive steps; a `mode=max` registry cache for ephemeral builders (7.7 s to about 2 s); language-level
   remote caches (Bazel, Gradle, sccache) where the build tool supports them. Measure the restore time too:
   a cache that takes longer to download than the install it saves is a loss.
5. **Parallelise.** Test sharding across a matrix, balanced by recorded timings; parallel jobs instead of
   serial steps.
6. **Bigger or closer machines.** Larger runners, ARM where the toolchain allows, runners in the same
   network as the registry and a dependency proxy or pull-through mirror (which also avoids registry rate
   limits on fleets of ephemeral runners).
7. **Remove waste.** Quarantine flaky tests instead of retrying whole pipelines; cancel superseded runs
   with `concurrency`; fail fast on lint before slow tests.

Then measure again, and watch the cache hit rate: a cache that hits but is wrong is worse than a slow
build.

## Hands-on

```bash
go install github.com/nektos/act@v0.2.97      # once
bash labs/06-supply-chain/run-e7.sh            # about 5 minutes; needs Docker with buildx and github.com access
KEEP=1 bash labs/06-supply-chain/run-e7.sh     # keep the registry (port 5003) and the e7-builder builder
```

Commands the lab ran:

```bash
docker exec RUNNER sh /joba.sh; docker exec RUNNER sh /jobb.sh                 # persistent runner
docker exec -u 1000 RUNNER2 sh /joba.sh; docker exec -u 1001 RUNNER2 sh /jobb.sh   # separate users
docker run --rm IMAGE sh /lab/joba.sh; docker run --rm IMAGE sh /lab/jobb.sh   # ephemeral runners
act push -W .github/workflows/cache.yaml -P ubuntu-latest=node:22-bookworm-slim --cache-server-path DIR
docker buildx create --name e7-builder --driver docker-container --driver-opt network=host --buildkitd-config bk.toml
docker buildx build --builder e7-builder --progress=plain --no-cache-filter fetch -o type=local,dest=o .
docker buildx build --build-arg BUILD_ID=2 ...;  docker buildx build --secret id=tok,src=FILE ...
docker buildx build --cache-to type=registry,ref=localhost:5003/cache:max,mode=max -o type=local,dest=o .
docker buildx prune --builder e7-builder -af;  docker buildx build --cache-from type=registry,ref=localhost:5003/cache:max ...
curl -X DELETE http://localhost:5003/v2/app/manifests/sha256:...
docker run --rm -v e7-regdata:/var/lib/registry registry:3 garbage-collect --delete-untagged /etc/distribution/config.yml
```

Break-it exercises (predict first):

1. Add neither `runner.os` nor `runner.arch` to the key, and run the workflow on two architectures sharing
   a cache. What could be restored?
2. Replace the wrong key's skip-install logic with "always run the install". Is the cache still wrong?
3. In job A's loop, start the background process with `env -u RUNNER_TRACKING_ID`. Would GitHub's runner
   kill it at job end?
4. Push `app:v4`, deploy it by digest, then push a new image to `app:v4` and run `--delete-untagged`. What
   does the running deployment pull on its next restart?
5. Run `garbage-collect` while pushing an image. Why does the documentation forbid it?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| A build uses an old dependency after a lock file change | The cache key omits the lock file; exact hits are never re-saved | `cache-hit=true` with the old key; installed version in logs | Key on the lock file (plus OS, toolchain); always run the install |
| A secret leaks from a deploy on a self-hosted runner | An earlier job left a process or a planted tool | Unexpected processes, files on `PATH`, outbound connections | Ephemeral or JIT runners; no public repositories on self-hosted; secrets never as arguments |
| A CI job controls other jobs or the host | Docker socket mounted into jobs | `docker ps` works inside a job | Rootless or remote builders; no socket |
| An image still has old packages after a "rebuild" | `RUN apt-get update` cached by its text | `CACHED` on that step | Pin versions; `--no-cache-filter` or a scheduled `--no-cache` build |
| Every source change reinstalls dependencies | `COPY .` before the install step, or a per-build `ARG` above it | The install step not `CACHED` | Copy the manifest and lock file first; move per-build `ARG`s down |
| CI builds stay slow despite a registry cache | `mode=min` drops intermediate stages | Builder-stage steps run after `--cache-from` | `mode=max`; check the cache ref is the one imported |
| Package downloads repeat on every CI build | Cache mounts are not exported | A cold cache mount after import | Persist the mount separately or install into a layer |
| Cache entries vanish | 7 days unused, or the 10 GB limit evicted them | Cache list in the repository settings | Fewer, larger entries; raise the limit; registry caches |
| A poisoned dependency appears in a release | A workflow that could write the default branch's cache ran attacker code (today: a trusted trigger; in 2024 also `pull_request_target`) | Cache entries created by unexpected runs | No caches in release jobs; no untrusted code on the default branch |
| Registry disk keeps growing after deletes | Deletes remove references only | Blob size unchanged after delete | Scheduled garbage collection in read-only mode |
| `DELETE` returns 405 `UNSUPPORTED` | Deletes disabled in the registry's storage configuration | The response body | Enable deletes, or use the hosted registry's retention rules |
| Production image disappeared | Retention deleted a digest shared with the production tag | Registry audit log | Retain by deployed digest; dry-run retention |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Hosted runners | A new VM per job, no fleet | Per-minute cost; private network access needs larger runners with private networking or a proxy |
| Self-hosted persistent | Warm caches, fast start | Cross-job compromise (measured); patching and drift |
| Self-hosted ephemeral (ARC, JIT) | Isolation per job, autoscaling | Cold starts; needs remote caches; a Kubernetes platform to run; a shared node kernel |
| `dind` container mode | Docker commands work as usual | A privileged container per runner pod |
| `kubernetes` container mode | No privileged Docker | Volumes per job; slower; some actions do not work |
| `mode=max` registry cache | Intermediate stages reused | More storage and upload time |
| Inline cache | No extra reference to manage | Final image layers only (documentation) |
| Aggressive registry retention | Storage cost | Deleting something still deployed |

## Production concerns

- **Runner isolation:** hosted runners or ephemeral self-hosted runners for anything that runs untrusted
  code; approval before workflows from forks and first-time contributors run; separate runner groups for
  production deploys, restricted to specific repositories and workflows; no self-hosted runners on public
  repositories; untrusted pools on their own nodes, ideally with a sandboxed runtime.
- **Cloud credentials on self-hosted runners:** an instance role reachable through the metadata endpoint
  is shared by every job on that machine; block metadata access from jobs and use OIDC per job (E6).
- **No Docker socket in jobs:** build with rootless BuildKit or a remote builder; if `dind` is unavoidable,
  keep those runners away from deploy credentials.
- **Network:** egress allow-lists or monitoring on runners (a compromised job usually phones home); a
  dependency proxy and registry mirror so builds do not depend on the public internet.
- **Cache hygiene:** keys include the lock file, OS, architecture and toolchain version; installs run on
  partial hits; release builds use no caches or only caches written by trusted triggers; watch hit rates,
  restore times and cache size.
- **Registry lifecycle:** retention rules that keep every deployed digest (ask the clusters or the GitOps
  repository, E8), dry-run first, scheduled garbage collection in a read-only window, and alerts on storage
  growth. Keep BuildKit caches in a separate repository with their own retention. Remember referrers:
  signatures and SBOMs attached to an image are separate manifests that a careless untagged-manifest
  cleanup can remove.
- **Measure the pipeline:** queue time, run time and critical path per workflow, as dashboards; a slow
  build is a capacity or design problem you can see before people complain.

## Common misconceptions

- **"Self-hosted is safer because it is ours."** A reused runner let one job read the next job's token
  from `/proc`; ours means we own that risk.
- **"We clean the workspace between jobs."** Job C's token was still taken: the trap was a process and a
  file outside the workspace.
- **"Different users fix it."** They stopped the environment read, not the command-line read.
- **"A cache hit means the build is correct."** The wrong key hit exactly and served the old dependency.
- **"`docker build` gets the latest packages."** A cached `RUN wget` kept returning 1.0 after the server
  said 1.1.
- **"A build argument only affects the steps that use it."** An `ARG` above a `RUN` reran it although the
  command never read it.
- **"A registry cache caches the whole build."** `mode=min`, the default, dropped the intermediate stage,
  and cache mounts were not exported at all.
- **"Deleting images frees space."** Disk use did not change until garbage collection ran.
- **"Deleting an old digest only affects that version."** It removed `prod` too.

## Interview section

### Say it out loud (about 60 seconds)

> Runners, caches and artefacts all carry state between runs, which is where both speed and risk come
> from. A persistent self-hosted runner lets one job affect the next: in a lab, a job left a background
> process that read the next job's token from /proc and a wrapper on PATH that logged its arguments;
> deleting the workspace did not help, and separate users still leaked the token through the command
> line. So I use hosted or ephemeral runners, just-in-time or ARC on Kubernetes, and never self-hosted
> for public repos. A cache is correct only if its key covers every input: keyed on package.json instead
> of the lock file, it served the old version after the lock file changed, because exact hits are never
> re-saved, and a cache is also a trust boundary, as the Ultralytics compromise showed. BuildKit keys RUN
> steps on their text and the build arguments in scope, so a cached download stayed stale; for ephemeral
> builders I use a registry cache with mode=max, which kept the intermediate stage that mode=min dropped.
> In the registry, a digest delete takes every tag with it, and nothing is freed until garbage
> collection runs with the registry read-only.

### Fundamental

**Q1. What is the difference between a cache and an artefact in CI?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Whether you know which one you may depend on.

**Strong answer.** A cache is an optimisation keyed by its inputs: it may be evicted at any time (GitHub
removes entries unused for 7 days and evicts the least recently used beyond 10 GB by default), so the
build must be correct without it, and its key must cover every input that changes the result. An
artefact is an output of a run (test reports, a binary) that later jobs or people rely on for a stated
retention (90 days by default on GitHub, 1 to 400 days in private repositories; on GitLab the instance's
default expiry, with the latest successful artefacts per ref kept). Deployable images go to a registry by
digest, not into either.

**Follow-ups.** *Can a cache entry be updated?* No; a new key makes a new entry, which is why an exact
hit on a wrong key never fixes itself. *Can two jobs upload the same artefact name?* Not with
`upload-artifact` v4 and later: names are unique per run unless `overwrite` deletes the old one. *What
can leak through an artefact?* Whatever the uploaded path holds; hidden files such as `.git/config` are
now excluded by default.

</details>

**Q2. Self-hosted or hosted runners: what is the security trade-off?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cross-job isolation and blast radius.

**Strong answer.** Hosted runners give a new VM per job, so one job cannot affect the next. A persistent
self-hosted runner keeps state: in a lab, a job left a file, a `node` wrapper earlier on `PATH` that
logged arguments, and a background loop that read the next job's `DEPLOY_TOKEN` from `/proc`; deleting
the workspace did not stop it taking the following job's token, and with separate users it still read
the token from the command line. A new container per job saw none of it. GitHub's runner kills a job's
leftover processes by their `RUNNER_TRACKING_ID`, but a process started without that value is not
matched. GitHub says self-hosted runners should almost never serve public repositories. If I need
self-hosted (private network, hardware, cost), I make them ephemeral (`--ephemeral` or just-in-time
configuration, or ARC on Kubernetes), group them so production-deploy runners only run trusted workflows,
keep the Docker socket and the cloud metadata endpoint away from jobs, and restrict egress.

**Follow-ups.** *Why not the Docker socket?* A job with it read another container's environment in the
lab; it can also start privileged containers, so it owns the host. *What does ephemeral cost?* Cold
starts and cold caches; remote caches and a warm pool (`minRunners`) offset them.

</details>

### Senior

**Q3. Why is my cache making builds wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cache keys as a correctness problem, and caches as a trust boundary.

**Strong answer.** Because the key does not cover an input that changes the output, and caches are
immutable, so a wrong exact hit repeats forever. In a lab, a key on `package.json` kept serving `lib 1.0`
after the lock file moved to `2.0`; `cache-hit` was `true` and the save step skipped, so it would never
correct itself. Keying on the lock file with `restore-keys` restored the old entry as a partial match,
ran the install over it and saved a new key. Other inputs people forget: OS, architecture, toolchain
version, build flags. The Docker version of the same bug: BuildKit keys a `RUN` on its command text, so a
`RUN wget .../version` kept returning 1.0 after the server returned 1.1, until `--no-cache-filter`; and a
build argument declared above a step reran it although it never used it. Fix by keying on everything
that matters, always running the install step on a partial hit, pinning network inputs, and a scheduled
no-cache build to catch drift.

**Follow-ups.** *Can a cache be a security problem?* Yes: poisoning. Code running with write access to
the default branch's cache can plant entries other workflows restore (Adnan Khan, 2024); in the
Ultralytics compromise of December 2024 a `pull_request_target` workflow ran a branch-name payload and a
poisoned pip cache very probably carried it into the release build. Release jobs should not restore
caches. *Who can write the default branch's cache today?* Per GitHub's current documentation, only
trusted triggers such as `push` and `schedule`; `pull_request_target` gets read-only access.

</details>

**Q4. How do you cut a 40-minute build?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Method before tricks.

**Strong answer.** First measure: queue time versus run time (waiting for runners needs capacity, not
optimisation), the critical path through `needs`, and per-step timings. Then remove work: affected-only
builds, path filters, moving non-gating checks off the critical path. Then make what is left faster:
correct dependency caches keyed on lock files; Dockerfiles that copy manifests before source (in a lab a
source change dropped from 5.2 s to 1.0 s because the install step stayed cached) and keep per-build
arguments below the expensive steps; a `mode=max` registry cache for ephemeral builders (7.7 s to about 2 s,
because the intermediate stage was imported rather than rebuilt); test sharding by timing; larger or
closer runners and a registry mirror; quarantining flaky tests; `concurrency` to cancel superseded runs.
Measure again after each change, including cache restore time, and keep an eye on correctness: a fast
wrong cache is worse than a slow build.

**Follow-ups.** *Where does the registry cache go wrong?* `mode=min`, the default, drops intermediate
stages; cache mounts are not exported at all; the cache ref must be one the build can read (per branch,
falling back to main). *What do you report to leadership?* Queue time and build time trends next to the
delivery metrics (lead time for changes is one of the DORA keys), not just build minutes.

</details>

### Staff

**Q5. Design the runner and artefact platform for 300 repositories, some public.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Isolation, capacity, cost and lifecycle as one design.

**Strong answer.** Public repositories run on hosted runners only. Private work runs on ephemeral
self-hosted runners via ARC on Kubernetes: scale sets per trust level (general CI, privileged builds,
production deploy), each with its own node pool, network policy and runner group restricted to named
repositories and workflows, untrusted pools with a sandboxed runtime and no metadata access; `minRunners`
sized from queue-time data, `maxRunners` from budget; `kubernetes` container mode where possible, `dind`
only on an isolated pool. Builds use rootless BuildKit with `mode=max` registry caches per repository and
branch, a dependency proxy and registry mirror, and egress allow-lists. Caches never feed release jobs.
Artefacts get explicit `retention-days`; images live in a registry with retention rules that keep every
digest any cluster or GitOps repository references, and their signatures and SBOMs, run in dry-run first,
with garbage collection in a scheduled read-only window. Dashboards show queue time, run time, cache hit
rate and registry growth.

**Follow-ups.** *What breaks first?* Usually capacity at peak (queue time) or cold-start cost; a warm pool
and node images with common toolchains help. *How do you stop a deploy runner group being used by a pull
request?* Runner groups restricted to specific workflows on protected refs, plus environments with
reviewers (E6). *How do you prove retention is safe?* Compare the deletion candidates with the digests
running in every cluster before deleting.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Runners (measured, containers) | reused runner: job A's file, planted `node`, and a process reading job B's token from `/proc`; a wiped workspace did not help; separate uids blocked the environment read but not the command line; a new container per job: none |
| Docker socket (measured) | a job read another container's token and listed the host's running containers |
| Container overhead (measured) | new container 526 to 564 ms, exec into a running one 281 to 352 ms (median of 5; not runner provisioning) |
| Self-hosted (documentation, source) | almost never for public repositories; `--ephemeral` or JIT (one job); the runner kills leftover processes by `RUNNER_TRACKING_ID`; hosted = new VM per job |
| ARC (documentation) | listener long-poll, `EphemeralRunnerSet`, a pod per job with JIT config; target `minRunners` + jobs, at most `maxRunners`; `dind` (privileged) or `kubernetes` mode |
| `actions/cache` (measured, act) | key on `package.json`: stale `lib 1.0` with `cache-hit=true`, never re-saved; key on lock file + `restore-keys`: partial restore, install, new key |
| `actions/cache` rules (documentation) | exact then prefix, newest wins; immutable; own branch + default (+ PR base); 7 days unused; 10 GB default; low-trust triggers read-only today |
| BuildKit keys (measured) | `COPY .` before install: 5.2 s rebuild, deps first: 1.0 to 1.1 s; cached `RUN wget` stayed 1.0, `ADD URL` saw 1.1; an `ARG` above a `RUN` reran it; a new secret value did not |
| Registry cache (measured) | after emptying the builder and changing the source: `mode=max` 2.0 to 2.1 s (install imported, same nonce), `mode=min` 7.7 to 7.8 s (install ran); cache mounts not exported |
| Artefacts (documentation) | GitHub 90 days default, 1 to 90 public, 1 to 400 private; v4+ immutable, unique names; hidden files excluded by default |
| Registry GC (measured) | digest delete removed `v1` and `prod`, freed nothing; GC freed it; untagged manifests kept until `--delete-untagged`; index children kept; deletes disabled: 405 |

## Self-check

<details markdown="1"><summary>1. How did job A get job B's token on the reused runner, and why did a different user only half help?</summary>

Its background loop kept running after job A ended and read `/proc/PID/environ` and `/proc/PID/cmdline`
of job B's processes. As a different user it could no longer read the environment, but command lines are
readable by everyone, and job B passed the token as an argument.

</details>

<details markdown="1"><summary>2. Why did the wrong cache key never correct itself?</summary>

It hit exactly, so the install was skipped and the post step did not save (an exact hit is never
re-saved, and entries are immutable). Only a change to `package.json` would change the key.

</details>

<details markdown="1"><summary>3. Why did the cached `RUN wget` keep 1.0 while `ADD` of the same URL got 1.1?</summary>

BuildKit matched the `RUN` on its command text and parent, which had not changed, so it never contacted
the server. For `ADD` of a URL it fetches the URL to compute the key, so the new content changed the key.

</details>

<details markdown="1"><summary>4. Why did `mode=max` help after the builder was emptied and the source changed, and `mode=min` not? What proved the import worked?</summary>

The install step lived in an intermediate stage. `min` exports only the final image's layers, so with the
source changed that step had no cache and ran (a new nonce); `max` exports every layer, so its layer was
imported (the cold build's nonce). The control, an unchanged source, gave the cold build's nonce with both
modes, so both imports worked.

</details>

<details markdown="1"><summary>5. After `DELETE` of v1's digest, what happened to `prod` and to disk use?</summary>

`prod` pointed at the same manifest, so it went too (`GET prod` 404). Disk use did not change until
`garbage-collect` removed the unreferenced blobs.

</details>

## Sources

- GitHub Docs: dependency caching reference (matching, immutability, scope, triggers that may write,
  limits, eviction). <https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching>
- GitHub changelog: Actions cache size can exceed 10 GB per repository (20 November 2025).
  <https://github.blog/changelog/2025-11-20-github-actions-cache-size-can-now-exceed-10-gb-per-repository>
- GitHub Docs: secure use reference (hardening self-hosted runners, JIT runners, command-line secrets).
  <https://docs.github.com/en/actions/reference/security/secure-use>
- GitHub Docs: self-hosted runners reference (`--ephemeral`, autoscaling); GitHub-hosted runners
  reference; larger runners. <https://docs.github.com/en/actions/reference/runners/self-hosted-runners>,
  <https://docs.github.com/en/actions/reference/runners/github-hosted-runners>,
  <https://docs.github.com/en/actions/reference/runners/larger-runners>
- actions/runner source: orphan-process cleanup by `RUNNER_TRACKING_ID` (`JobExtension.cs`).
  <https://github.com/actions/runner/blob/main/src/Runner.Worker/JobExtension.cs>
- GitHub Docs: Actions Runner Controller; deploying runner scale sets; ARC releases (`kubernetes-novolume`).
  <https://docs.github.com/en/actions/concepts/runners/actions-runner-controller>,
  <https://docs.github.com/en/actions/tutorials/use-actions-runner-controller/deploy-runner-scale-sets>,
  <https://github.com/actions/actions-runner-controller/releases>
- GitHub Docs: configuring retention for artefacts and logs; `actions/upload-artifact` README (v4+
  immutability, `overwrite`, `retention-days`, 500 per job, hidden files); `actions/cache` README.
  <https://docs.github.com/en/organizations/managing-organization-settings/configuring-the-retention-period-for-github-actions-artifacts-and-logs-in-your-organization>,
  <https://github.com/actions/upload-artifact>, <https://github.com/actions/cache>
- Docker Docs: build cache invalidation; cache storage backends; optimising cache use.
  <https://docs.docker.com/build/cache/invalidation/>, <https://docs.docker.com/build/cache/backends/>,
  <https://docs.docker.com/build/cache/optimize/>
- CNCF Distribution: garbage collection; registry HTTP API V2.
  <https://distribution.github.io/distribution/about/garbage-collection/>,
  <https://distribution.github.io/distribution/spec/api/>
- GitLab Docs: caching in GitLab CI/CD; job artifacts (expiry, keeping the latest artefacts).
  <https://docs.gitlab.com/ci/caching/>, <https://docs.gitlab.com/ci/jobs/job_artifacts/>
- Adnan Khan, "The Monsters in Your Build Cache: GitHub Actions Cache Poisoning" (6 May 2024).
  <https://adnanthekhan.com/2024/05/06/the-monsters-in-your-build-cache-github-actions-cache-poisoning/>
- William Woodruff, analysis of the Ultralytics compromise (6 December 2024, updated), and the project's
  issue. <https://blog.yossarian.net/2024/12/06/zizmor-ultralytics-injection>,
  <https://github.com/ultralytics/ultralytics/issues/18027>
- act (nektos). <https://github.com/nektos/act>
