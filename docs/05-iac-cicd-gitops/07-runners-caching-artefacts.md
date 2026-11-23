# E7 Runners, caching and artefacts

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-23
**Prerequisites:** [E6](06-cicd-architecture.md) (pipelines, build once and promote by digest, act),
[A4](../01-foundations/04-cgroups-namespaces.md) (namespaces, `/proc`), [F8](../06-devsecops-supply-chain/08-signed-image-admission.md)
(digests and signatures). GitOps deploys are in E8.

**Progress**

- [ ] I can explain what a reused runner leaks between jobs, and what ephemeral and just-in-time runners change
- [ ] I can describe how autoscaled runners work on Kubernetes (Actions Runner Controller)
- [ ] I can design a cache key that is correct, and say why a cache can make a build wrong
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
 runner      = the machine a job runs on.  hosted: a new VM per job (GitHub's docs)
               self-hosted persistent: the same machine for job after job, state accumulates
               self-hosted ephemeral (--ephemeral, just-in-time): one job, then destroyed
 cache       = key -> saved files. A hit skips work. Correct only if the key covers every input
               that changes the result (lock file, toolchain, OS, architecture); an entry is never updated
 layer cache = BuildKit: a step's key = its parent + the instruction (RUN: the command text; COPY:
               file checksums). A changed key invalidates that step and every later one
 artefact    = a run's output kept for later jobs or people (test reports, binaries); expires by retention
 registry    = blobs (layers, configs) referenced by manifests, manifests referenced by tags.
               delete removes references; garbage collection removes unreferenced blobs
```

## How it actually works

### The lab

The lab script ([lab page](../labs/supply-chain.md), `run-e7.sh` in `labs/06-supply-chain`) uses plain
containers as runners (a persistent runner is one long-lived container that runs every job; an ephemeral
runner is a new container per job), runs `actions/cache` v6.1.0 under **act** 0.2.97 (whose cache server
imitates GitHub's, so cache results are labelled as act's), and runs BuildKit v0.35.1 in a dedicated
`docker-container` builder with a local `registry:3`. Figures are from runs 2 and 3 of the published
script, which passed 5 of 5 checks each (run 1 found two bugs in the script itself; the lab page lists
them).

### Persistent versus ephemeral runners (measured, containers)

Job A ran a short script, as a malicious dependency or a compromised pull request could: it wrote a file,
put a `node` wrapper earlier on `PATH` that logged its arguments, and started a background loop that read
`/proc/*/environ` looking for `DEPLOY_TOKEN`. Job B, an ordinary deploy, then set `DEPLOY_TOKEN` and ran
`node` with the token as an argument.

| Job B saw | Persistent runner (same container) | Ephemeral runners (a new container per job) |
|---|---|---|
| Job A's file in `/work` | yes | no |
| `command -v node` | `/usr/local/sbin/node`, job A's wrapper | `/usr/local/bin/node` |
| Job A's background loop | running | none |
| Job B's token | in job A's loot file, read from `/proc`, and in the wrapper's argument log | nowhere |

| Also measured | Runs 2 and 3 |
|---|---|
| Start-up per job (median of 5): `docker run --rm` of a new container | 516 to 592 ms |
| The same command by `docker exec` into the running container | 301 to 358 ms |
| A job container given `/var/run/docker.sock` | read another container's `DEPLOY_TOKEN` with `docker inspect`, and listed every container on the host |

Nothing here needed a kernel exploit: the same user, the same filesystem and the same process namespace
were enough. That is the whole argument for ephemeral runners. GitHub's hardening guide says self-hosted
runners can be persistently compromised by untrusted workflow code, that there is no way to guarantee a
self-hosted runner only runs one job unless it is destroyed after each, and that self-hosted runners
should almost never serve public repositories, because anyone can open a pull request. Registering a runner
with `./config.sh ... --ephemeral` makes it take one job and de-register; a just-in-time runner is created
through the REST API with a one-time configuration (`./run.sh --jitconfig ...`) and is removed after at
most one job. The guide adds that reusing the underlying hardware for JIT runners can still expose data,
so the automation must give each one a clean machine. GitHub-hosted runners are a new VM per job
(standard Linux: 4 vCPU, 16 GB RAM in public repositories; 2 vCPU, 8 GB in private ones, per the runner
reference).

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
pods, each with a just-in-time configuration, and deletes them when their job is done. The target count is
`minRunners` plus the assigned jobs, capped by `maxRunners`; with neither set it scales from zero to the
number of jobs. Jobs that use containers or services need a `containerMode`: `dind` (a privileged
Docker-in-Docker sidecar in the runner pod) or `kubernetes` (runner container hooks create a separate pod
for the job's container, which needs a persistent volume or the no-volume hook option).

The trade-off: ephemeral pods start cold, so every job pays for image pulls, dependency downloads and
build caches unless they come from somewhere remote (a registry cache, a dependency proxy, a warm node
image). `minRunners` buys a warm pool at the cost of idle capacity. GitLab's equivalent is the runner's
executor choice (Docker, Kubernetes, autoscaled instances); its caches live where the runner runs unless a
distributed cache (S3-compatible storage) is configured.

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
again and nothing else invalidates it. In act a miss left `cache-hit` empty rather than `false`, so test
`!= 'true'`, as the workflow did.

The rules, from GitHub's dependency caching reference:

- **Matching:** an exact match on `key` first, then each `restore-keys` entry in order as a prefix; with
  several prefix matches, the most recently created entry wins. `cache-hit` reports an exact match.
- **Immutability:** the contents of an existing cache cannot be changed; a new key makes a new entry.
- **Scope:** a run can restore caches from its own branch and the default branch (and the base branch for
  a pull request); not from sibling or child branches, or other tags. A pull request's caches are created
  for its merge ref and are only restored by re-runs of that pull request.
- **Who can write the default branch's cache:** only `push`, `workflow_dispatch`, `repository_dispatch`,
  `delete`, `registry_package`, `page_build` and `schedule`; lower-trust triggers such as
  `pull_request_target`, `issue_comment` and `workflow_run` get read-only access to it.
- **Limits:** entries not accessed in 7 days are removed; 10 GB per repository by default, evicting the
  least recently used; since 20 November 2025 administrators can raise the limit, paying for the excess
  (GitHub changelog); about 200 uploads and 1,500 downloads per minute per repository.

**Cache poisoning.** A cache is shared by every workflow on a branch, so code that runs on the default
branch with the job's cache token can write entries other workflows restore. Adnan Khan's May 2024
research showed it: with code execution in a default-branch workflow, an attacker could read the cache
token from the runner's memory, fill the 10 GB to evict entries ("cache blasting"), and plant poisoned
ones under the expected keys; he advises never running untrusted code in the default branch's context and
not using caches in release workflows. In December 2024 the Ultralytics project published PyPI releases
8.3.41 and 8.3.42 containing a cryptominer; the entry point was a `pull_request_target` workflow that
interpolated a malicious branch name into a shell command, and William Woodruff's analysis infers (he
says it is not confirmed) that a poisoned `setup-python` pip cache carried the payload into the release
build. The fix removed the cache from the release path.

### BuildKit's layer cache: what the key sees (measured)

| Change | Dockerfile | Rebuild | The 4 s install step |
|---|---|---|---|
| A source file | `COPY . /app` then `RUN install` | 5.07 to 5.09 s | ran (4.1 s) |
| A source file | `COPY deps.txt` then `RUN install` then `COPY src` | 1.04 to 1.05 s | cached; only `COPY src` ran |
| The server behind `RUN wget http://.../version` changed from 1.0 to 1.1 | `RUN wget ...` | | cached: the image still said **1.0** |
| The same, with `--no-cache-filter fetch` (the stage's name) | | | ran: 1.1 |

Docker's cache invalidation page gives the rules behind this. A `RUN` step matches the cache on its
command text and its parent, not on what the command fetched, so `apt-get update`, `curl .../latest` or
`pip install` without a lock file keep returning what they returned the first time. `COPY` and `ADD`
compute a cache checksum over the copied files; the page says file metadata counts and modification
times do not. Once a step misses,
every later step in that stage misses too, hence "order instructions from least to most frequently
changed". Build arguments that a step uses invalidate it; secret values mounted with `--mount=type=secret`
do not. The ways out of a stale network input are to pin it (a version or checksum in the Dockerfile, so
the text changes), pass a changing build argument, or use `--no-cache-filter` or `--no-cache`.

### Registry caches: `mode=min` versus `mode=max` (measured)

A fresh builder has no cache, and in CI an ephemeral runner is a fresh builder. A registry cache exports
BuildKit's cache to an image reference (`--cache-to type=registry,ref=R/cache:TAG,mode=...`) and imports it
in the next build (`--cache-from`). The test Dockerfile had a 5 s install step in a `build` stage that the
final image does not contain (it copies only `/app` from it).

| Build (runs 2 and 3) | `mode=min` | `mode=max` |
|---|---|---|
| Cold, exporting the cache | 7.9 to 8.2 s | 8.1 to 8.2 s |
| Same builder, nothing changed | 1.0 to 1.2 s, all steps cached | 0.9 to 1.1 s |
| Builder emptied, source changed, `--cache-from` | 8.1 to 8.2 s: **install ran** (5.1 s) | 2.0 to 2.1 s: install layer **imported**, not run |
| Cache in the registry | 2 blobs, 2,212 kB | 6 blobs, 2,212 kB |
| Builder emptied, no import | 7.6 s, install ran | |

Docker's cache backend documentation explains the difference: `min`, the default, exports only the layers
of the resulting image; `max` exports every layer, including intermediate stages. With a multi-stage build,
`min` throws away exactly the expensive stage. Here the two caches were the same size because the busybox
base dominated; with a real toolchain stage, `max` costs much more storage and upload time, which is the
trade. The backends are `inline` (in the image itself; no `max`), `registry`, `local`, `gha` (the Actions
cache, beta), `s3` and `azblob`; Docker's default `docker` driver supports the first four only with the
containerd image store. In CI, a registry cache keyed by branch with a fallback to the main branch's
(`--cache-from` accepts several) gives most of the benefit.

### Artefacts and retention (from documentation)

| | GitHub Actions | GitLab CI |
|---|---|---|
| Default retention | 90 days for artefacts and logs | 30 days for job artefacts |
| Range | 1 to 90 days in public repositories, 1 to 400 in private ones; `retention-days` per upload | `expire_in` per job |
| Changing it | applies to new artefacts only | |
| Overwrite | `upload-artifact` v4 and later: immutable, names unique per run; `overwrite: true` deletes the old one first (a new ID) | |
| Limits | 500 artefacts per job; storage counts against the account's quota | |

A cache and an artefact are different contracts: a cache is an optimisation that may vanish at any time
and must never be needed for correctness; an artefact is an output that later jobs or people rely on, for
a stated time. Release binaries and the images you deploy are neither: they belong in a registry or
release store with their own retention.

### Registry deletes and garbage collection (measured, `registry:3`)

| Step (runs 2 and 3) | Result | Blobs on disk |
|---|---|---|
| Push `app:v1` and `app:v2` (busybox plus 5 MB of random data each); `PUT` v1's manifest as `app:prod` | 201; tags `prod`, `v1`, `v2` | 12,120 to 12,124 kB |
| `DELETE /v2/app/manifests/v2` (a tag) | 202; only the tag went; the manifest was still pullable by digest | |
| `DELETE /v2/app/manifests/<v1 digest>` | 202; tags `v1` **and `prod`** gone; `GET prod` 404 | unchanged |
| `garbage-collect --dry-run` (registry stopped) | 3 blobs eligible | unchanged |
| `garbage-collect` | 3 blobs removed | 7,212 to 7,216 kB |
| Push `app:v3` twice with different content | the old v3 manifest untagged, still pullable by digest | 17,048 to 17,056 kB |
| `garbage-collect` again | nothing removed: untagged manifests still count | unchanged |
| `garbage-collect --delete-untagged` | old v3 and v2 manifests 404; BuildKit's tagged cache still imported | 7,232 to 7,240 kB |

Three lessons. A delete by digest removes the manifest from every tag that points at it, so a retention
job that deletes "old" digests can delete what production runs under another tag. A delete frees nothing;
the distribution project's documentation describes garbage collection as stop-the-world mark and sweep
that must run with the registry read-only or stopped, because an upload during the sweep can lose layers.
And an overwritten tag leaves the old manifest behind until `--delete-untagged`, which also removes any
manifest you meant to keep by digest only (a deploy pinned by digest whose tag moved). Hosted registries
wrap the same mechanics in retention rules (for example ECR lifecycle policies or Artifact Registry
cleanup policies): keep the last N per tag pattern, never delete what is deployed, and run them in
dry-run first. Note that `registry:3` accepted a `DELETE` on a tag; the older Docker Registry API document
calls deleting a manifest by tag deprecated, so check what your registry does.

### Cutting a 40-minute build (a method)

Measure before changing anything, then remove work, then make the remaining work faster:

1. **Split queue time from run time.** A job that waits 15 minutes for a runner needs capacity (a warm
   pool, `minRunners`, more runners), not a faster build.
2. **Find the critical path.** The longest chain of `needs`, not the sum of all jobs. Per-step timings
   show which step dominates.
3. **Do less.** Path filters and affected-only builds in a monorepo; skip docs-only changes; move slow
   checks that do not gate the merge out of the critical path (nightly, post-merge).
4. **Cache correctly.** Dependency caches keyed on the lock file (and OS, toolchain); Dockerfiles ordered
   so source changes do not reinstall dependencies (5.1 s to 1.0 s in the lab); a `mode=max` registry
   cache for ephemeral builders (7.6 s to about 2 s); BuildKit cache mounts for package managers.
5. **Parallelise.** Test sharding across a matrix, balanced by recorded timings; parallel jobs instead of
   serial steps.
6. **Bigger or closer machines.** Larger runners, ARM where the toolchain allows, runners in the same
   network as the registry and dependency proxy.
7. **Remove waste.** Quarantine flaky tests instead of retrying whole pipelines; cancel superseded runs
   with `concurrency`; fail fast on lint before slow tests.

Then measure again, and watch the cache hit rate: a cache that hits but is wrong is worse than a slow
build.

## Hands-on

```bash
go install github.com/nektos/act@v0.2.97      # once
bash labs/06-supply-chain/run-e7.sh            # about 4 minutes; needs Docker with buildx and github.com access
KEEP=1 bash labs/06-supply-chain/run-e7.sh     # keep the registry (port 5003) and the e7-builder builder
```

Commands the lab ran:

```bash
docker exec RUNNER sh /joba.sh; docker exec RUNNER sh /jobb.sh          # persistent runner
docker run --rm IMAGE sh /lab/joba.sh; docker run --rm IMAGE sh /lab/jobb.sh   # ephemeral runners
act push -W .github/workflows/cache.yaml -P ubuntu-latest=node:22-bookworm-slim --cache-server-path DIR
docker buildx create --name e7-builder --driver docker-container --driver-opt network=host --buildkitd-config bk.toml
docker buildx build --builder e7-builder --progress=plain --no-cache-filter fetch -o type=local,dest=o .
docker buildx build --cache-to type=registry,ref=localhost:5003/cache:max,mode=max -o type=cacheonly .
docker buildx prune --builder e7-builder -af;  docker buildx build --cache-from type=registry,ref=localhost:5003/cache:max ...
curl -X DELETE http://localhost:5003/v2/app/manifests/sha256:...
docker run --rm -v e7-regdata:/var/lib/registry registry:3 garbage-collect --delete-untagged /etc/distribution/config.yml
```

Break-it exercises (predict first):

1. Add `runner.os` and `runner.arch` to neither key, and run the workflow on two architectures sharing a
   cache. What could be restored?
2. Replace the wrong key's skip-install logic with "always run the install". Is the cache still wrong?
3. Pin the network input: `ADD --checksum=sha256:... URL /version`. What happens when the server changes?
4. Push `app:v4`, deploy it by digest, then push a new image to `app:v4` and run `--delete-untagged`. What
   does the running deployment pull on its next restart?
5. Run `garbage-collect` while pushing an image. Why does the documentation forbid it?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| A build uses an old dependency after a lock file change | The cache key omits the lock file; exact hits are never re-saved | `cache-hit=true` with the old key; installed version in logs | Key on the lock file (plus OS, toolchain); always run the install |
| A secret leaks from a deploy on a self-hosted runner | An earlier job left a process or a planted tool | Unexpected processes, files in `/usr/local/sbin`, outbound connections | Ephemeral or JIT runners; no public repositories on self-hosted |
| A CI job controls other jobs or the host | Docker socket mounted into jobs | `docker ps` works inside a job | Rootless or remote builders; no socket |
| An image still has old packages after a "rebuild" | `RUN apt-get update` cached by its text | `CACHED` on that step | Pin versions; `--no-cache-filter` or a scheduled `--no-cache` build |
| Every source change reinstalls dependencies | `COPY .` before the install step | The install step not `CACHED` | Copy the manifest and lock file first |
| CI builds stay slow despite a registry cache | `mode=min` drops intermediate stages | Builder stage steps run after `--cache-from` | `mode=max`; check the cache ref is the one imported |
| Cache entries vanish | 7 days unused, or the 10 GB limit evicted them | Cache list in the repository settings | Fewer, larger entries; raise the limit; registry caches |
| A poisoned dependency appears in a release | A low-trust workflow wrote the default branch's cache, or a token was stolen | Cache entries created by unexpected runs | No caches in release jobs; no untrusted code on the default branch |
| Registry disk keeps growing after deletes | Deletes remove references only | Blob size unchanged after delete | Scheduled garbage collection in read-only mode |
| Production image disappeared | Retention deleted a digest shared with the production tag | Registry audit log | Retain by deployed digest; dry-run retention |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Hosted runners | A new VM per job, no fleet | Per-minute cost; private network access needs larger runners with private networking or a proxy |
| Self-hosted persistent | Warm caches, fast start | Cross-job compromise (measured); patching and drift |
| Self-hosted ephemeral (ARC, JIT) | Isolation per job, autoscaling | Cold starts; needs remote caches; a Kubernetes platform to run |
| `dind` container mode | Docker commands work as usual | A privileged container per runner pod |
| `kubernetes` container mode | No privileged Docker | Volumes per job; slower; some actions do not work |
| `mode=max` registry cache | Intermediate stages reused | More storage and upload time |
| Inline cache | No extra reference to manage | Final image layers only |
| Aggressive registry retention | Storage cost | Deleting something still deployed |

## Production concerns

- **Runner isolation:** hosted runners or ephemeral self-hosted runners for anything that runs untrusted
  code; separate runner groups for production deploys, restricted to specific repositories and workflows;
  no self-hosted runners on public repositories.
- **No Docker socket in jobs:** build with rootless BuildKit or a remote builder; if `dind` is unavoidable,
  keep those runners away from deploy credentials.
- **Network:** egress allow-lists or monitoring on runners (a compromised job usually phones home); a
  dependency proxy so builds do not depend on the public internet at all.
- **Cache hygiene:** keys include the lock file, OS, architecture and toolchain version; installs run on
  partial hits; release builds use no caches or only caches written by trusted triggers; watch hit rates
  and cache size.
- **Registry lifecycle:** retention rules that keep every deployed digest (ask the cluster or the GitOps
  repository, E8), dry-run first, scheduled garbage collection in a read-only window, and alerts on storage
  growth. Keep BuildKit caches in a separate repository with their own retention.
- **Measure the pipeline:** queue time, run time and critical path per workflow, as dashboards; a slow
  build is a capacity or design problem you can see before people complain.

## Common misconceptions

- **"Self-hosted is safer because it is ours."** A reused runner let one job read the next job's token
  from `/proc`; ours means we own that risk.
- **"A cache hit means the build is correct."** The wrong key hit exactly and served the old dependency.
- **"`docker build` gets the latest packages."** A cached `RUN wget` kept returning 1.0 after the server
  said 1.1.
- **"A registry cache caches the whole build."** `mode=min`, the default, dropped the intermediate stage.
- **"Deleting images frees space."** Disk use did not change until garbage collection ran.
- **"Deleting an old digest only affects that version."** It removed `prod` too.

## Interview section

### Say it out loud (about 60 seconds)

> Runners, caches and artefacts all carry state between runs, which is where both speed and risk come
> from. A persistent self-hosted runner lets one job affect the next: in a lab, a job left a background
> process that read the next job's token from /proc and a wrapper on PATH that logged its arguments, so
> I use hosted or ephemeral runners, just-in-time or ARC on Kubernetes, and never self-hosted for public
> repos. A cache is correct only if its key covers every input: keyed on package.json instead of the lock
> file, it served the old version after the lock file changed, because exact hits are never re-saved.
> BuildKit keys RUN steps on their text, so a cached download stayed stale; and for ephemeral builders I
> use a registry cache with mode=max, which kept the intermediate stage that mode=min dropped. In the
> registry, a delete only removes references, a digest delete takes every tag with it, and nothing is
> freed until garbage collection runs with the registry read-only.

### Fundamental

**Q1. What is the difference between a cache and an artefact in CI?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Whether you know which one you may depend on.

**Strong answer.** A cache is an optimisation keyed by its inputs: it may be evicted at any time (GitHub
removes entries unused for 7 days and evicts the least recently used beyond 10 GB by default), so the
build must be correct without it, and its key must cover every input that changes the result. An
artefact is an output of a run (test reports, a binary) that later jobs or people rely on for a stated
retention (90 days by default on GitHub, 1 to 400 days in private repositories; 30 days by default on
GitLab). Deployable images go to a registry by digest, not into either.

**Follow-ups.** *Can a cache entry be updated?* No; a new key makes a new entry, which is why an exact
hit on a wrong key never fixes itself. *Can two jobs upload the same artefact name?* Not with
`upload-artifact` v4 and later: names are unique per run unless `overwrite` deletes the old one.

</details>

**Q2. Self-hosted or hosted runners: what is the security trade-off?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cross-job isolation and blast radius.

**Strong answer.** Hosted runners give a new VM per job, so one job cannot affect the next. A persistent
self-hosted runner keeps state: in a lab, a job left a file, a `node` wrapper earlier on `PATH` that
logged arguments, and a background loop that read the next job's `DEPLOY_TOKEN` from `/proc`; a new
container per job saw none of it. GitHub says self-hosted runners should almost never serve public
repositories, since anyone can open a pull request. If I need self-hosted (private network, hardware,
cost), I make them ephemeral (`--ephemeral` or just-in-time configuration, or ARC on Kubernetes), group
them so production-deploy runners only run trusted workflows, keep the Docker socket out of jobs, and
restrict egress.

**Follow-ups.** *Why not the Docker socket?* A job with it read another container's environment in the
lab; it can also start privileged containers, so it owns the host. *What does ephemeral cost?* Cold
starts and cold caches; remote caches and a warm pool (`minRunners`) offset them.

</details>

### Senior

**Q3. Why is my cache making builds wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cache keys as a correctness problem.

**Strong answer.** Because the key does not cover an input that changes the output, and caches are
immutable, so a wrong exact hit repeats forever. In a lab, a key on `package.json` kept serving `lib 1.0`
after the lock file moved to `2.0`; `cache-hit` was `true` and the save step skipped, so it would never
correct itself. Keying on the lock file with `restore-keys` restored the old entry as a partial match,
ran the install over it and saved a new key. Other inputs people forget: OS, architecture, toolchain
version, build flags. The Docker version of the same bug: BuildKit keys a `RUN` on its command text, so a
`RUN wget .../version` kept returning 1.0 after the server returned 1.1, until `--no-cache-filter`. Fix by
keying on everything that matters, always running the install step on a partial hit, pinning network
inputs, and a scheduled no-cache build to catch drift.

**Follow-ups.** *Can a cache be a security problem?* Yes: poisoning. Code running on the default branch
can write entries other workflows restore (Adnan Khan, 2024), and the Ultralytics release compromise in
December 2024 is believed to have used a poisoned pip cache. Release jobs should not restore caches.
*Who can write the default branch's cache?* Only trusted triggers such as `push` and `schedule`;
`pull_request_target` gets read-only access.

</details>

**Q4. How do you cut a 40-minute build?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Method before tricks.

**Strong answer.** First measure: queue time versus run time (waiting for runners needs capacity, not
optimisation), the critical path through `needs`, and per-step timings. Then remove work: affected-only
builds, path filters, moving non-gating checks off the critical path. Then make what is left faster:
correct dependency caches keyed on lock files; Dockerfiles that copy manifests before source (in a lab a
source change dropped from 5.1 s to 1.0 s because the install step stayed cached); a `mode=max` registry
cache for ephemeral builders (7.6 s to about 2 s, because the intermediate stage was imported rather than
rebuilt); test sharding by timing; larger or closer runners; quarantining flaky tests; `concurrency` to
cancel superseded runs. Measure again after each change and keep an eye on correctness: a fast wrong
cache is worse than a slow build.

**Follow-ups.** *Where does the registry cache go wrong?* `mode=min`, the default, drops intermediate
stages; the cache ref must be one the build can read (per branch, falling back to main). *What do you
report to leadership?* Lead time and queue time trends (E10's DORA keys), not just build minutes.

</details>

### Staff

**Q5. Design the runner and artefact platform for 300 repositories, some public.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Isolation, capacity, cost and lifecycle as one design.

**Strong answer.** Public repositories run on hosted runners only. Private work runs on ephemeral
self-hosted runners via ARC on Kubernetes: scale sets per trust level (general CI, privileged builds,
production deploy), each with its own node pool, network policy and runner group restricted to named
repositories and workflows; `minRunners` sized from queue-time data, `maxRunners` from budget; `kubernetes`
container mode where possible, `dind` only on an isolated pool. Builds use rootless BuildKit with
`mode=max` registry caches per repository and branch, a dependency proxy, and egress allow-lists. Caches
never feed release jobs. Artefacts get explicit `retention-days`; images live in a registry with retention
rules that keep every digest any cluster or GitOps repository references, run in dry-run first, with
garbage collection in a scheduled read-only window. Dashboards show queue time, run time, cache hit rate
and registry growth.

**Follow-ups.** *What breaks first?* Usually capacity at peak (queue time) or cold-start cost; a warm pool
and node images with common toolchains help. *How do you stop a deploy runner group being used by a pull
request?* Runner groups restricted to specific workflows on protected refs, plus environments with
reviewers (E6). *How do you prove retention is safe?* Compare the deletion candidates with the digests
running in every cluster before deleting.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Runners (measured, containers) | reused runner: job B saw job A's file, ran its planted `node`, lost its token to job A's process; a new container per job: none; Docker socket: read another container's token |
| Start-up (measured) | new container 516 to 592 ms, exec into a running one 301 to 358 ms (median of 5) |
| Self-hosted (documentation) | almost never for public repositories; `--ephemeral` or JIT (one job); hosted runner = new VM per job |
| ARC (documentation) | controller, listener long-poll, EphemeralRunnerSet, a pod per job with JIT config; `minRunners`, `maxRunners`; `dind` (privileged) or `kubernetes` mode |
| `actions/cache` (measured, act) | key on `package.json`: stale `lib 1.0` with `cache-hit=true`, never re-saved; key on lock file + `restore-keys`: partial restore, install, new key |
| `actions/cache` rules (documentation) | exact then prefix, newest wins; immutable; own branch + default (+ PR base); 7 days unused; 10 GB default, more paid since Nov 2025 |
| BuildKit keys (measured) | `COPY .` before install: 5.1 s rebuild; deps first: 1.0 s; cached `RUN wget` stayed 1.0 after upstream 1.1 until `--no-cache-filter` |
| Registry cache (measured) | after emptying the builder: `mode=max` 2.0 to 2.1 s (install imported), `mode=min` 8.1 to 8.2 s (install ran) |
| Artefacts (documentation) | GitHub 90 days default, 1 to 90 public, 1 to 400 private; v4 immutable, unique names; GitLab 30 days |
| Registry GC (measured) | digest delete removed `v1` and `prod`, freed nothing; GC freed it; untagged manifests kept until `--delete-untagged` |

## Self-check

<details markdown="1"><summary>1. How did job A get job B's token on the reused runner?</summary>

Its background loop kept running after job A ended and read `/proc/*/environ` of job B's processes (same
user, same process namespace); its `node` wrapper on `PATH` also logged the token argument. A new
container per job had neither.

</details>

<details markdown="1"><summary>2. Why did the wrong cache key never correct itself?</summary>

It hit exactly, so the install was skipped and the post step did not save (an exact hit is never
re-saved, and entries are immutable). Only a change to `package.json` would change the key.

</details>

<details markdown="1"><summary>3. Why did the cached `RUN wget` keep 1.0?</summary>

BuildKit matched the step on its command text and parent, which had not changed; it never contacted the
server. `--no-cache-filter fetch` forced the stage to run and returned 1.1.

</details>

<details markdown="1"><summary>4. Why did `mode=max` help after the builder was emptied, and `mode=min` not?</summary>

The install step lived in an intermediate stage. `min` exports only the final image's layers, so that
step had no cache and ran; `max` exports every layer, so its layer was imported.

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
- GitHub Docs: secure use reference (hardening self-hosted runners, JIT runners).
  <https://docs.github.com/en/actions/reference/security/secure-use>
- GitHub Docs: self-hosted runners reference (`--ephemeral`, autoscaling); GitHub-hosted runners
  reference; larger runners. <https://docs.github.com/en/actions/reference/runners/self-hosted-runners>,
  <https://docs.github.com/en/actions/reference/runners/github-hosted-runners>,
  <https://docs.github.com/en/actions/reference/runners/larger-runners>
- GitHub Docs: Actions Runner Controller; deploying runner scale sets.
  <https://docs.github.com/en/actions/concepts/runners/actions-runner-controller>,
  <https://docs.github.com/en/actions/tutorials/use-actions-runner-controller/deploy-runner-scale-sets>
- GitHub Docs: configuring retention for artefacts and logs; `actions/upload-artifact` README (v4+
  immutability, `overwrite`, `retention-days`, 500 per job).
  <https://docs.github.com/en/organizations/managing-organization-settings/configuring-the-retention-period-for-github-actions-artifacts-and-logs-in-your-organization>,
  <https://github.com/actions/upload-artifact>
- Docker Docs: build cache invalidation; cache storage backends; optimising cache use.
  <https://docs.docker.com/build/cache/invalidation/>, <https://docs.docker.com/build/cache/backends/>,
  <https://docs.docker.com/build/cache/optimize/>
- CNCF Distribution: garbage collection; registry HTTP API V2.
  <https://distribution.github.io/distribution/about/garbage-collection/>,
  <https://distribution.github.io/distribution/spec/api/>
- GitLab Docs: caching in GitLab CI/CD (cache versus artefacts, keys, fallback keys, protected branches,
  distributed cache). <https://docs.gitlab.com/ci/caching/>
- Adnan Khan, "The Monsters in Your Build Cache: GitHub Actions Cache Poisoning" (6 May 2024).
  <https://adnanthekhan.com/2024/05/06/the-monsters-in-your-build-cache-github-actions-cache-poisoning/>
- William Woodruff, analysis of the Ultralytics compromise (6 December 2024), and the project's issue.
  <https://blog.yossarian.net/2024/12/06/zizmor-ultralytics-injection>,
  <https://github.com/ultralytics/ultralytics/issues/18027>
- act (nektos). <https://github.com/nektos/act>; `actions/cache`. <https://github.com/actions/cache>
