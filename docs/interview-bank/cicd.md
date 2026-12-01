# CI/CD

Questions on pipeline design, CI engines, secrets and identity in CI, pipeline supply-chain security,
runners, caching and artefacts. Each entry has a spoken answer, a follow-up chain and the weak answer to
avoid. Entries are added with chapters E6 and E7.

---

### CI-01 What makes a CI/CD pipeline trustworthy?

`DevOps, Platform, Security · senior · pipeline design`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you think of CI as the most privileged system you run.

**Strong spoken answer.** Three things: the artefact, the inputs and the credentials. The artefact is
built once per commit, identified by digest, signed with provenance, and that same digest is promoted;
in a lab two builds of one Dockerfile gave different digests, so a rebuild per environment ships
something untested. The inputs are pinned: actions, images and plugins by full SHA or digest (or a
lockfile), because a tag is a movable pointer; in the lab a force-pushed tag changed what every `@v1`
consumer ran. Event data is treated as hostile: a PR title interpolated with `${{ }}` into a `run:` step
executed a command. Provenance is signed and bound to the digest (SLSA; for example
`actions/attest-build-provenance`, verified with `gh attestation verify` at deploy). Changes reach the
pipeline through rulesets: required checks, a merge queue, CODEOWNERS on `.github/workflows/`. The credentials are minimal and short-lived: `permissions: {}` by default,
OIDC roles with tight trust conditions instead of stored keys, secrets only in jobs that need them,
environments with reviewers in front of production.

**Follow-up chain.**

1. *Is masking enough?* No: it replaces known forms only. In act a base64 copy printed in clear; GitHub's
   runner also masks base64, but tj-actions encoded secrets twice to get past it.
2. *How do you know what ran?* Provenance attestations (SLSA), signed by the build system, verified at
   deploy (F8).

**Weak answer and red flags.** "We use a private repository." "Secrets are masked."

**Chapter:** [E6](../05-iac-cicd-gitops/06-cicd-architecture.md).

</details>

### CI-02 A third-party GitHub Action you use was compromised yesterday. What do you do now, and what do you change?

`Security, Platform · staff · incident, supply chain`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Incident response for CI and the controls that limit the blast radius.

**Strong spoken answer.** First, scope: find every workflow that referenced the action and every run in
the compromise window (for `tj-actions/changed-files` the advisory gives 14 to 15 March 2025; CISA asked
for an audit from 12 March 00:00 UTC). Assume every secret and token those jobs could read is exposed: the
payload printed secrets double-encoded into logs, past the masker. Rotate them, revoke cloud sessions, delete or
restrict the affected logs, and search the organisation audit log for pushes, releases or packages made
with the job tokens. Then
pin the action to a known-good full SHA or remove it. Changes: enforce SHA pinning (GitHub's policy since
August 2025) or adopt workflow lockfiles (GA October 2026), allow-list actions, update pins only through
reviewed Dependabot or Renovate PRs, default `permissions: {}`, OIDC instead of stored keys, ephemeral
runners, and egress monitoring or blocking on runners (the advisory credits StepSecurity's Harden-Runner
with the detection). Remember the transitive gap: a SHA pin on an action does not pin what a composite
action pulls by tag inside it; GitHub's lockfile records transitive dependencies.

**Follow-up chain.**

1. *Why did SHA pins protect people?* The attack moved tags; a SHA names content. In a lab a moved tag
   served new code while the SHA pin did not.
2. *Can a SHA be spoofed?* It must come from the action's own repository; GitHub's lockfile checks the
   owner and repository IDs.

**Weak answer and red flags.** "Update to the latest version." "Our secrets were masked."

**Chapter:** [E6](../05-iac-cicd-gitops/06-cicd-architecture.md#a-moved-tag-versus-a-sha-pin-measured-plain-git).

</details>

### CI-03 Walk me through how a GitHub Actions job gets AWS (or GCP) credentials without a stored key.

`DevOps, Platform · senior · OIDC`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** OIDC federation end to end, and where it is weak.

**Strong spoken answer.** The job has `permissions: id-token: write`. It asks the runner's token service for
an OIDC token with an audience; GitHub signs a short-lived JWT whose issuer is
`token.actions.githubusercontent.com` and whose claims describe the run: `aud`, `sub` such as
`repo:ORG/REPO:environment:prod` (for repositories created after 15 July 2026,
`repo:OWNER@OWNER-ID/REPO@REPO-ID:environment:prod`), `job_workflow_ref`, `repository_id`, `repository_owner_id`, `ref`,
`environment`. The job sends it to the cloud's STS (AWS `AssumeRoleWithWebIdentity`, GCP workload identity
federation), which verifies the signature against GitHub's published keys and checks the claims against
the role's trust policy, then returns credentials scoped to that role for a short time. The trust policy
is the security boundary: condition on `sub` (a protected environment or the main branch), the audience,
and IDs rather than names; never only on the organisation, or any repository there can deploy.

**Follow-up chain.**

1. *What about pull requests?* Their `sub` is `repo:ORG/REPO:pull_request` when no environment is used;
   do not grant deploy roles to it.
2. *Reusable workflows?* Check `job_workflow_ref` so only the platform's deploy workflow can assume the role.
3. *Rename attacks?* Repositories created after 15 July 2026, and renamed or transferred ones, use an
   immutable `sub` with IDs; the `sub` template can also be customised with `include_claim_keys`.
4. *Non-cloud targets?* The same JWT with Vault's JWT auth; GitHub App tokens instead of personal access
   tokens.

**Weak answer and red flags.** "We store the access key as a secret and rotate it yearly." "OIDC is secure, so any repo can use the role."

**Chapter:** [E6](../05-iac-cicd-gitops/06-cicd-architecture.md#secrets-and-oidc-in-ci-from-documentation).

</details>

### CI-04 Compare Jenkins and Tekton (or GitHub Actions) for a company moving to Kubernetes.

`Platform · senior · CI engines`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Execution models and their operational cost.

**Strong spoken answer.** Jenkins is a controller with agents: the pipeline's Groovy runs on the controller
(its best-practices guide says so), work runs in `sh` steps on agents, and with the Kubernetes plugin each
agent is a pod. It can do anything through plugins, at the cost of a stateful controller, plugin upgrades
and security exposure. Tekton is Kubernetes-native: CRDs reconciled by a controller, a pod per Task and a
container per step; in a lab each step container ran behind Tekton's entrypoint wrapper, which waits for
the file the previous step posts, and results passed through each step container's termination message
(4 KB per container, per the docs). Each TaskRun took 4 to 7 s beyond its work on a local kind cluster. It brings Kubernetes RBAC, isolation by pod and
Chains for provenance, but you run the cluster and build the UX (Triggers, Pipelines-as-Code). GitHub
Actions or GitLab CI suit teams that want hosted runners next to the code. I would keep Jenkins where it
works, start new pipelines on the hosted or Kubernetes-native engine, and standardise the pipeline
contract (build once, sign, promote by digest) rather than the engine.

**Weak answer and red flags.** "Tekton is just Jenkins on Kubernetes." "Jenkins is dead."

**Chapter:** [E6](../05-iac-cicd-gitops/06-cicd-architecture.md#engines-compared-from-documentation-with-the-lab-where-it-applies).

</details>

### CI-05 Self-hosted or GitHub-hosted runners? Walk me through the security trade-off.

`DevOps, Platform, Security · senior · runners`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you see a runner as shared state between jobs.

**Strong spoken answer.** Hosted runners are a new VM per job, so isolation between jobs is GitHub's
problem. A persistent self-hosted runner carries state from one job to the next: in a lab (containers as
runners, as root, no process cleanup), a job left a file, a `node` wrapper earlier on `PATH` that logged its
arguments, and a background process that read the next job's `DEPLOY_TOKEN` from `/proc`. Deleting the
workspace between jobs did not stop it taking the following job's token; running the jobs as different
users blocked the environment read and the `PATH` plant, but the token still leaked through the command
line. GitHub's runner kills leftover processes that carry the job's `RUNNER_TRACKING_ID`, but a process
started without it is not matched. GitHub's hardening guide says self-hosted runners should almost never
serve public repositories. When I need self-hosted (private network, special hardware, cost), I make them
ephemeral: `--ephemeral` or just-in-time configuration, usually through Actions Runner Controller on
Kubernetes, with runner groups so production-deploy runners only run named workflows from protected refs.
No Docker socket in jobs (a job with it read another container's environment), no instance metadata,
egress control, and a clean machine per job even when hardware is reused.

**Follow-up chain.**

1. *What does ephemeral cost?* Cold starts and cold caches; offset with registry caches, a dependency
   proxy and a warm pool (`minRunners`).
2. *How does ARC scale?* A listener pod long-polls GitHub for jobs, patches an `EphemeralRunnerSet`, and a
   controller creates one runner pod per job with a JIT configuration; the target is `minRunners` plus the
   jobs, capped by `maxRunners`.
3. *dind or kubernetes mode?* `dind` runs a privileged Docker daemon per runner pod; `kubernetes` mode starts
   job containers as separate pods through runner container hooks, with no privileged daemon. Either way the
   pods share the node's kernel, so untrusted pools get their own nodes or a sandboxed runtime.

**Weak answer and red flags.** "Self-hosted is safer because it is inside our network." "We clean the
workspace between jobs."

**Chapter:** [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md#persistent-versus-ephemeral-runners-measured-containers).

</details>

### CI-06 Our builds started using an old dependency, but nothing in the code changed. What is going on?

`DevOps, Platform · senior · caching`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cache correctness, and caches as a trust boundary.

**Strong spoken answer.** Most likely a cache whose key misses an input. A dependency cache keyed on the
manifest (`package.json`) instead of the lock file hits exactly after the lock file changes; in a lab it
kept serving `lib 1.0` after the lock moved to 2.0, `cache-hit` was `true`, and the save step skipped
because an exact hit is never re-saved and entries are immutable, so it never heals. The fix is a key on
the lock file plus OS, architecture and toolchain, `restore-keys` for partial restores, and an install step
that always runs on a partial hit. The Docker version: BuildKit matches a `RUN` on its command text, so a
cached `RUN wget .../version` kept 1.0 after the server returned 1.1, until `--no-cache-filter`; `ADD` of
the URL did see the change. Pin network inputs. If the dependency is malicious rather than old, think
poisoning: code that can write the default branch's cache can plant entries other workflows restore (Adnan
Khan's 2024 research), and in the Ultralytics compromise of December 2024 a poisoned pip cache very
probably carried a `pull_request_target` payload into the release build.

**Follow-up chain.**

1. *How do you prove it?* Compare the restored key and installed versions in the logs with the lock file;
   list cache entries and who created them.
2. *Who can write the default branch's cache on GitHub?* Per the current documentation, only trusted
   triggers such as `push`, `workflow_dispatch` and `schedule`; `pull_request_target`, `issue_comment` and
   `workflow_run` get read-only access. The 2024 attacks relied on `pull_request_target` being able to write.
3. *What about release builds?* No caches, or caches only from trusted writers; reproducible builds to
   cross-check; and short-lived publishing credentials (Ultralytics' later releases were pushed with a
   long-lived API token).

**Weak answer and red flags.** "Clear the cache and move on." "A cache hit means it is the right version."

**Chapter:** [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md#actionscache-a-key-that-omits-an-input-measured-in-act-rules-from-documentation).

</details>

### CI-07 A build takes 40 minutes. How do you cut it?

`DevOps, Platform · senior · pipeline performance`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Measurement before tricks, and knowing which tricks are safe.

**Strong spoken answer.** I measure first: queue time versus run time (a job waiting for a runner needs
capacity, not tuning), the critical path through `needs`, and per-step timings. Then I remove work:
affected-only builds and path filters in a monorepo, and moving non-gating checks off the critical path.
Then I speed up what remains: dependency caches keyed on lock files; Dockerfiles that copy the manifest
and lock file before the source (in a lab a source change went from 5.2 s to about 1 s because the install
step stayed cached) and keep per-build arguments below the expensive steps (an `ARG` above a step reran it
although it never used it); for ephemeral builders a registry cache with `mode=max` (an emptied builder
rebuilt in about 2 s instead of 7.7 s, because the intermediate stage's layer was imported; `mode=min`, the
default, dropped it); language-level remote caches; test sharding by recorded timings; larger runners close
to the registry; quarantining flaky tests; `concurrency` to cancel superseded runs. After each change I
measure again, including cache restore time, and check correctness, because a fast wrong cache is worse
than a slow build.

**Follow-up chain.**

1. *The cache hit rate is high but builds are still slow?* Check what is cached: often the final image
   layers only (`mode=min`), cache mounts that are never exported, or a key so specific it never matches
   across branches; fall back to the main branch's cache.
2. *How do you keep it fast?* Dashboards of queue time, critical path and hit rate per workflow, with
   budgets.

**Weak answer and red flags.** "Buy bigger runners." "Turn off the tests that are slow."

**Chapter:** [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md#cutting-a-40-minute-build-a-method).

</details>

### CI-08 Our registry costs keep growing. Design image retention.

`Platform, SRE · staff · registries`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Registry mechanics (references, digests, garbage collection) and safe deletion.

**Strong spoken answer.** First the mechanics: tags point at manifests, manifests reference blobs, and a
delete only removes references. In a lab with `registry:3`, deleting v1's digest removed both `v1` and
`prod` (the same manifest) and freed nothing; disk dropped only after `garbage-collect`, which the
distribution project says must run with the registry read-only or stopped. An overwritten tag left the old
manifest pullable by digest until `--delete-untagged`, which kept a tagged multi-platform index and its
children. So the policy: an inventory of every digest that is deployed or referenced (from the clusters
and the GitOps repositories), never delete those or their signatures and SBOMs; keep the last N per release
line and everything signed for a release; expire branch and PR images after days; keep build caches in
their own repository with their own retention; run retention in dry-run, then delete, then collect garbage
in a maintenance window, or use the hosted registry's lifecycle rules, which do the same.

**Follow-up chain.**

1. *Why not delete by tag?* In the lab `registry:3` removed just the tag, leaving the manifest; others may
   not support it at all, and with deletes disabled the registry answered 405. Deleting by digest removes
   every tag on it.
2. *What about artefacts in CI?* Set `retention-days` per upload (GitHub's default is 90 days; private
   repositories may allow up to 400).

**Weak answer and red flags.** "Delete anything older than 30 days." "Deleting images frees space
immediately."

**Chapter:** [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md#registry-deletes-and-garbage-collection-measured-registry3).

</details>

### CI-09 How many CI runners do 1,000 engineers need?

`DevOps, Platform · senior · capacity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Turning usage into offered load, and knowing why the average is the wrong size.

**Strong spoken answer.** Start from jobs a day, minutes per job and the working-day peak. With 12,000 jobs of 8
minutes and a peak of about 20 jobs a minute, about 160 runners are busy at once at peak against 67 on the daily
average; that number, arrival rate times job length, is the offered load in erlangs. In a simulation checked against
Erlang C, a pool sized for the average had a median wait of over four hours. The Erlang-sized pool of 175 met its
target on typical days but not on bad ones at 92% busy. About 190 never queued, but ran about 34% busy over the day.
Ephemeral autoscaled runners cost about half as much and turn the question into start time and warm pools.

**Follow-up chain.**

1. *Where do the inputs come from?* The CI system's history: jobs per hour and durations.
2. *Why leave margin above Erlang C?* Near full utilisation, an ordinary busier hour builds a backlog.
3. *One pool or several?* Larger pools queue less, but trust levels and machine sizes need separate pools.

**Weak answer and red flags.** "One runner per engineer." Sizing for the daily average.

**Chapter:** [K3](../11-system-design/03-cicd-platform.md#deep-dive-1-sizing-the-runner-fleet-simulated).

</details>

### CI-10 After moving to autoscaled ephemeral runners, every build is two minutes slower. What do you do?

`DevOps, Platform · senior · runners`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cold starts and warm pools.

**Strong spoken answer.** Scaling from zero means each job waits for a runner to start, plus cold caches. In a
simulation with a 2-minute start, every job waited exactly that. Actions Runner Controller's `minRunners` keeps idle
runners ready: its documented target is `minRunners` plus assigned jobs, capped by `maxRunners`. Size the warm pool
near arrival rate times start time (20 a minute x 2 minutes = 40, so 50) and schedule it for working hours. ARC has
no schedule, and its documentation suggests a cron job. In the simulation that started 93% of working-hour jobs at
once for 7% more runner-hours. Also shorten the start: smaller images, pre-pulled images, remote caches.

**Follow-up chain.**

1. *Why not keep a large static pool?* It pays for the night: about 34% busy in the simulation.
2. *Off-hours jobs?* They still pay the start; usually acceptable.

**Weak answer and red flags.** "Go back to persistent runners" (they leak between jobs, measured in E7).

**Chapter:** [K3](../11-system-design/03-cicd-platform.md#deep-dive-1-sizing-the-runner-fleet-simulated).

</details>
