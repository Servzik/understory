# E6 CI/CD architecture and engines

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-23
**Prerequisites:** [C4 to C9](../03-kubernetes/index.md) (pods, controllers), [F8](../06-devsecops-supply-chain/08-signed-image-admission.md)
(signing by digest), [E4](04-testing-policy-opentofu.md) (what tests and policy check). Runners, caching
and artefact storage are in E7; GitOps deploys in E8.

**Progress**

- [ ] I can design a pipeline that builds once and promotes the same artefact by digest
- [ ] I can compare the execution models of GitHub Actions, GitLab CI, Jenkins and Tekton
- [ ] I can explain how secrets and OIDC federation work in CI, and how each leaks
- [ ] I can say how a compromised action gets in, and what stops it
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

A CI/CD system is the most privileged automation most companies run: it reads every repository, holds
deploy credentials for every environment, and produces the artefacts production runs. So the interview
questions are less about YAML than about trust and flow: "what makes a pipeline trustworthy and fast?",
"how do secrets and OIDC work?", "how do you stop a compromised action?". The 2025 compromise of the
`tj-actions/changed-files` action, whose tags were repointed to code that printed secrets into build logs
of over 23,000 repositories, made the last one routine. This chapter measures the mechanics that sit
under those answers: how jobs are ordered and isolated, how an expression becomes a shell command, what
masking actually hides, why a tag is not a version, why a rebuild is not the same artefact, and how a
Kubernetes-native engine maps a pipeline onto pods.

## Mental model

```text
 trigger (push, PR, tag, schedule) ─► pipeline definition (in the repo, versioned with the code)
   ─► graph of jobs (needs / stages / runAfter) ─► each job on a runner (VM, container or pod)
   ─► steps inside a job share that runner's filesystem; jobs share nothing unless passed
      (outputs, artefacts, caches, workspaces)

 build once:  source@SHA ─► build ─► image@sha256:D ─► test D ─► sign D ─► promote D (dev → staging → prod)
              never rebuild per environment; config differs per environment, the artefact does not

 trust:       what runs = your code + every action/image/plugin it pulls (pin by SHA/digest)
              what it can reach = token permissions + secrets + cloud roles (least privilege, OIDC)
              what attackers control = PR titles, branch names, issue bodies, fork code (never ${{ }} them
              into scripts; never run fork code with secrets)
```

## How it actually works

### The lab

The lab script ([lab page](../labs/supply-chain.md), `run-e6.sh` in `labs/06-supply-chain`) runs GitHub
Actions workflows locally with **act** 0.2.97, which reads workflow files and runs each job in a Docker
container (`node:22-bookworm-slim` here); it imitates GitHub's runner but is not it, so results about act
are labelled as act's. It also pushes images to a local `registry:3`, uses plain Git for the tag test, and
runs Tekton Pipelines v1.18.0 on a one-node kind cluster (Kubernetes 1.37). Figures are from runs 4 and 5
of the published script, which passed 6 of 6 checks each (runs 1 to 3 were of earlier versions; the lab
page lists what they taught).

### The job graph (measured, act)

The `graph` workflow has `build` (sets an output), a `test` matrix of three shards that each sleep 3 s and
`needs: build`, and `deploy` with `needs: [build, test]`.

| Measured (act) | Runs 4 and 5 |
|---|---|
| Shards started after `build` ended | 0.54 to 0.67 s |
| Spread between the three shard starts | 0.02 s: they ran in parallel |
| `deploy` started after the last shard ended | 0.57 to 0.59 s |
| Whole workflow (five jobs, 3 s of real work on the critical path) | 4.77 to 4.92 s |
| `needs.build.outputs.artefact` inside the shards | `app-` plus the commit's short SHA |

A second workflow failed shard 2. act exited 1; `deploy` (which `needs: test`) did not run; a `report` job
with `needs: test` and `if: always()` ran and printed `needs.test.result` as `failure`. That is the graph
semantics on every engine: jobs without dependencies run in parallel, a failed dependency skips its
dependants unless a condition says otherwise, and only declared outputs cross job boundaries. On
GitHub-hosted runners each job also gets a fresh VM (documentation), so the per-job overhead there is VM
allocation and checkout, not the half-second act spent starting a container.

### Script injection through an expression (measured, act)

GitHub expressions `${{ ... }}` are substituted into the `run:` text **before** the shell sees it. The lab
sent a `pull_request` event whose title was:

```text
fix typo"; echo INJECTED-uid-$(id -u) > /tmp/pwned; echo "
```

| Step | Output |
|---|---|
| Title passed through `env: TITLE: ${{ github.event.pull_request.title }}`, then `echo "title is $TITLE"` | the whole title printed as text; no `/tmp/pwned` |
| `echo "title is ${{ github.event.pull_request.title }}"` | `title is fix typo`, and the injected command ran |
| A later step | `INJECTED-uid-0`: the command ran as root, and the job succeeded |

Anything a contributor controls (PR titles and bodies, branch names, issue comments, commit messages) is
attacker input. GitHub's secure-use reference gives the same fix: put the expression into an environment
variable and reference the variable, or pass it to an action as an input. The injected command runs with
everything the job has: its `GITHUB_TOKEN`, its secrets and its cloud role.

### Secret masking (measured, act; GitHub from documentation)

A secret `s3cr3t-Lab-Value-42` was printed in five forms:

| Printed | Log (act) |
|---|---|
| the value | `***` |
| base64 | `czNjcjN0LUxhYi1WYWx1ZS00Mg==` |
| one space between characters | `s 3 c r 3 t - L a b - V a l u e - 4 2` |
| reversed | `24-eulaV-baL-t3rc3s` |
| first six characters | `s3cr3t` |
| base64 after `echo "::add-mask::$B64"` | `***` |

Masking is string replacement on the log, nothing more. GitHub's documentation says the same for its own
runner: transformed values such as base64 or URL-encoded forms must be registered with `::add-mask::`,
and structured secrets (a JSON blob) should not be used, because redaction needs exact matches. Masking
protects against accidents in logs; it does nothing against code that wants the secret, which can send it
anywhere the runner can reach. The `tj-actions` payload printed secrets base64-encoded, past the mask.

### A moved tag versus a SHA pin (measured, plain Git)

`uses: owner/action@v1` resolves a Git ref at run time. The lab made an action repository with `v1` on a
harmless commit, cloned it by tag and by full SHA, then force-pushed `v1` to a commit that added
`env | base64 -w0 > /tmp/exfil`:

| Consumer | Before the push | After the push (exit 0) |
|---|---|---|
| By tag `v1` | `echo "greeting from v1"` | `echo "greeting from v1"; env \| base64 -w0 > /tmp/exfil` |
| By full SHA | `echo "greeting from v1"` | `echo "greeting from v1"` |

A plain Git remote accepted the moved tag without complaint. That is the `tj-actions/changed-files`
mechanism (CVE-2025-30066, from GitHub's advisory): existing tags were repointed to a malicious commit
between 14 and 15 March 2025, the commit dumped the runner's process memory, base64-encoded the secrets
and printed them to build logs; it was itself enabled by the compromise of `reviewdog/action-setup@v1`
(CVE-2025-30154, per CISA). Repositories pinned to a full SHA ran the old code. GitHub's controls since
then, from its changelog and documentation:

- **Enforce SHA pinning** (15 August 2025): an allowed-actions policy option that fails any workflow using
  an action not pinned to a full commit SHA; the same policy can block actions or versions with `!`.
- **Immutable releases** (GA 28 October 2025): for releases published as immutable, assets cannot change
  and the tag cannot be moved or deleted.
- **Workflow dependency lockfiles** (GA 28 October 2026): `.github/workflows/actions.lock`, generated by
  the `gh actions-lock` extension, records each action's commit, owner ID and repository ID, transitive
  dependencies included; onboarded workflows must use locked actions, and the lockfile satisfies the
  SHA-pinning policy. Reusable workflows are not covered and still need a SHA.
- A SHA must come from the action's own repository, not a fork (the secure-use reference warns about this).

### Build once, promote by digest (measured)

The same Dockerfile (`FROM busybox:1.37`, one `RUN echo`, `CMD`) was built and pushed to the local
registry several ways:

| Build | Digest |
|---|---|
| Two plain `docker buildx build --no-cache` | different indexes, and different amd64 manifests |
| `SOURCE_DATE_EPOCH=1700000000` and `rewrite-timestamp=true`, provenance on (the default) | different indexes; **identical** amd64 manifests (`23462a245414...`) |
| The same with `--provenance=false` | identical: `23462a245414...` in both runs, and in every run of the lab |

| Promotion of `23462a245414...` to a production repository | Result |
|---|---|
| `docker pull` by digest, `docker tag`, `docker push` | `23462a245414...`: same digest |
| `docker buildx imagetools create -t prod/app:1.0 app@sha256:...` | **`81c2f38bd953...`**: a new image index wrapping the same manifest |
| Push a different image to an existing tag | the tag moved to the new digest; the old digest still pulled |

Three consequences for pipeline design:

1. **Build once.** A rebuild is a different artefact, even from the same commit and Dockerfile, unless the
   build is made reproducible on purpose (pinned base by digest, pinned timestamps, deterministic steps;
   provenance attestations add a per-build index). What was tested must be what ships, so promote the
   tested digest and never rebuild for staging or production.
2. **Promote by digest, and check the digest after promotion.** A copy that wraps the manifest in a new
   index changes the top-level digest, so a signature or an admission policy pinned to the old digest no
   longer matches (F8's Kyverno policy verifies signatures by digest). Copy tools such as `crane copy`
   and `skopeo copy` are designed to keep digests (documentation; not measured here).
3. **Deploy digests, not tags.** A tag is a movable pointer; the registry accepted a different image under
   the same tag. Tags are for humans, digests for machines.

### Tekton: tasks as pods, steps as containers (measured)

Tekton installs controllers and CRDs into a cluster (`Task`, `Pipeline`, `TaskRun`, `PipelineRun`). The lab's
`Pipeline` runs `build` (two steps; produces a `digest` result into a `volumeClaimTemplate` workspace),
then `unit` and `lint` (each sleeps 5 s) in parallel, then `publish`.

| Measured | Runs 4 and 5 |
|---|---|
| Tekton v1.18.0 installed and Available, from `kind create` | 85 to 87 s (76 objects) |
| First PipelineRun (pulls step images) | 43.8 to 47.7 s |
| Second PipelineRun | 26.1 to 27.1 s for 2 + 5 + 5 s of sleeps on the critical path |
| TaskRuns | `build` 8 to 9 s; `unit` and `lint` 9 s each, overlapping; `publish` 9 s after both |
| Pods | one per TaskRun (`ci-...-build-pod` and three more), plus an affinity-assistant pod |
| Build pod | init containers `prepare`, `place-scripts`; containers `step-compile`, `step-digest` |
| Step containers | command `/tekton/bin/entrypoint`, args beginning `-wait_file /tekton/downward/ready`; both started in the same second |
| Step order | `step-digest`'s script began 2 s after `step-compile`'s, which slept 2 s |
| Result | in `step-digest`'s termination message (`[{"key":"digest","value":"58eaf5..."...`), then in the TaskRun's `status.results`, then substituted into `unit`'s parameter |

So: a Task is a pod, a step is a container in it, and Tekton's entrypoint binary (copied in by the
`prepare` init container) makes each step wait for a file the previous one writes, because Kubernetes
starts all containers of a pod at once. About 3 to 4 s of each 9 s TaskRun was pod overhead (scheduling,
init containers, container starts). Results travel through the termination message, which Kubernetes
limits to 4096 bytes per pod (Tekton documentation; it offers a sidecar-logs mode and recommends a
workspace for anything larger). Tasks sharing a PVC workspace are co-scheduled on one node by the affinity
assistant (default mode `workspaces`, documentation). Tekton Chains (signing and SLSA provenance),
Triggers (events into PipelineRuns) and Pipelines-as-Code are separate components.

### Engines compared (from documentation, with the lab where it applies)

| | GitHub Actions | GitLab CI | Jenkins | Tekton |
|---|---|---|---|---|
| Definition | `.github/workflows/*.yaml` | `.gitlab-ci.yml` | `Jenkinsfile` (Declarative or Scripted Groovy) | Kubernetes CRDs |
| Unit of scheduling | job on a runner | job on a runner (executor) | stage/steps on an agent executor | TaskRun pod |
| Ordering | parallel unless `needs` | stages in order, jobs in a stage in parallel; `needs` makes a DAG | as written in the pipeline | parallel unless `runAfter` or a result reference |
| Isolation per job | fresh VM on hosted runners | per executor (Docker, Kubernetes, instance) | agent workspace; pod per agent with the Kubernetes plugin | a pod per task |
| Passing data | outputs, artefacts, caches | artefacts, caches, dotenv reports | stash, workspace on the agent | results (4 KB), workspaces |
| Reuse | actions (JavaScript, Docker, composite), reusable workflows | `include`, components, templates | shared libraries | Tasks, bundles, resolvers |
| Where control logic runs | runner | runner | **Groovy on the controller** | controller reconciling CRDs |
| Cloud identity | OIDC `id-token: write` | `id_tokens:` with an `aud` | plugins | ServiceAccount, workload identity |

The Jenkins row is the one interviews probe: its best-practices guide says pipeline Groovy always executes
on the controller, so heavy logic in the Jenkinsfile loads the controller and should move into `sh` steps
on agents; pipelines are CPS-transformed so they survive restarts, which is why non-serialisable objects
fail. GitLab's shell executor is now in maintenance mode, with Docker, Docker Autoscaler, Instance and
Kubernetes the current executors (documentation).

### Secrets and OIDC in CI (from documentation)

Long-lived cloud keys stored as CI secrets are the classic leak: copied, never rotated, usable from
anywhere. OIDC federation replaces them:

1. The job requests a token (GitHub: `permissions: id-token: write`; GitLab: `id_tokens:` with an `aud`).
2. The CI provider signs a short-lived JWT with claims about the run. GitHub: `iss`
   `https://token.actions.githubusercontent.com`, `sub` such as `repo:ORG/REPO:ref:refs/heads/main`,
   `repo:ORG/REPO:environment:prod` or `repo:ORG/REPO:pull_request`, plus `job_workflow_ref`,
   `repository_id`, `repository_owner_id`, `environment`, `runner_environment`. GitLab: `sub` such as
   `project_path:GROUP/PROJECT:ref_type:branch:ref:main`, plus `project_id`, `namespace_id`,
   `ref_protected`, `environment`.
3. The cloud's identity service verifies the signature and checks the claims against the role's trust
   policy, then returns temporary credentials for that job.

The trust policy is the security boundary. A condition on `sub` for `ref:refs/heads/main` or for an
`environment` (which can require reviewers) limits who can deploy; a condition only on the organisation
lets any repository in it assume the role. GitHub notes that repositories created after 15 July 2026 use
an immutable `sub` with owner and repository IDs, which closes the rename-and-recreate trick; IDs
(`repository_id`, GitLab's `project_id`) are safer than names in conditions generally.

Token scope matters too. `permissions:` on the workflow or job sets the `GITHUB_TOKEN` scopes; once any
scope is listed, unlisted scopes become `none`, and `permissions: {}` grants nothing. The token expires at
the end of the job (or after 6 hours on GitHub-hosted runners). Events from `pull_request` on forks get a
read-only token, while `pull_request_target` runs in the base repository's context with a read/write token
and secrets: checking out and running the fork's code there is the "pwn request" pattern. GitHub blocks
`pull_request_target` by default in public repositories from 2 December 2026 unless an Actions event
policy allows it (changelog, 2 November 2026).

## Hands-on

```bash
go install github.com/nektos/act@v0.2.97      # once
bash labs/06-supply-chain/run-e6.sh            # about 4 minutes; needs Docker, kind, kubectl
KEEP=1 bash labs/06-supply-chain/run-e6.sh     # keep the kind cluster and the registry
```

Commands the lab ran:

```bash
act push -W .github/workflows/graph.yaml -P ubuntu-latest=node:22-bookworm-slim
act pull_request -e pr.json -W .github/workflows/inject.yaml ...
act push -s LAB_TOKEN=... -W .github/workflows/secrets.yaml ...
git tag -f v1 && git push --force REMOTE v1
SOURCE_DATE_EPOCH=1700000000 docker buildx build --provenance=false --output type=image,name=R/app:x,push=true,rewrite-timestamp=true .
docker buildx imagetools inspect R/app:x --format '{{.Manifest.Digest}}';  docker buildx imagetools create -t NEW SRC@sha256:...
kubectl create -f run.yaml;  kubectl get taskruns;  kubectl logs POD -c step-NAME
```

Break-it exercises (predict first):

1. Put the PR title into a `with:` input of a composite action whose step does `echo "${{ inputs.title }}"`.
   Is the injection fixed?
2. Store the secret as a JSON object and print one field with `jq`. What does the mask hide?
3. Promote with `crane copy` (or `skopeo copy`) instead of `imagetools create`. Does the digest survive?
4. Give the `check` Task a 5,000-byte result. What does the TaskRun say?
5. Remove `needs: [build, test]` from `deploy`. What does the timeline look like, and what could ship?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| A PR title runs commands | `${{ }}` substituted into `run:` | Unexpected processes or files; the title in the event | Pass through `env:`; lint with actionlint or zizmor |
| A secret in a log despite masking | Transformed value (base64, split, prefix) | The encoded string in the log | `::add-mask::`; one value per secret; never print secrets |
| A trusted action suddenly misbehaves | Its tag was moved | The tag points at a new commit | Pin full SHAs or use a lockfile; enforce SHA pinning |
| Staging passed, production broke on "the same version" | Rebuilt per environment | Different digests per environment | Build once, promote the digest |
| Signature check fails after promotion | The copy changed the digest (new index) | Digests differ between repositories | Copy with a digest-preserving tool; verify after copy |
| A deploy picked the wrong image | Deployed by tag; tag moved | Tag resolves to a new digest | Deploy by digest |
| `deploy` skipped unexpectedly | A dependency failed or was skipped | `needs.X.result` | Explicit `if:` conditions for cleanup and reporting jobs |
| Tekton TaskRun fails on a big result | 4096-byte termination message | `Termination message is above max allowed size 4096` (documentation) | Workspace, or sidecar-logs results |
| Jenkins controller slow or out of memory | Groovy logic runs on the controller | Controller CPU during builds | Move work into `sh` steps on agents |
| Cloud role assumable from the wrong branch or repository | Weak OIDC trust conditions | Cloud audit log shows the `sub` used | Conditions on `sub`, environment, IDs |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Hosted runners | Fresh VM per job, no fleet to run | Per-minute cost; network egress to private resources needs work |
| Self-hosted runners | Private network, caches, hardware choice | You own isolation; never for public repositories (documentation); see E7 |
| GitHub Actions | Ecosystem, OIDC, close to code | Third-party action risk; YAML expressions as an injection surface |
| GitLab CI | Integrated platform, stages plus DAG, protected variables | Self-managed upgrades; runner fleet |
| Jenkins | Anything is possible; huge plugin set | Controller load and state; plugin security and upgrades |
| Tekton | Kubernetes-native, Chains provenance, pods as isolation | 3 to 4 s of pod overhead per task here; 4 KB results; you run the cluster |
| Reproducible builds | Independent verification; rebuild equals original | Discipline: pinned inputs, timestamps, provenance handled separately |
| SHA pins or lockfile | Immutable dependencies | Updates need tooling (Dependabot, Renovate) |

## Production concerns

- **Build once per commit**, sign the digest, record provenance, and promote that digest through
  environments; configuration, not the artefact, differs per environment.
- **Least privilege by default:** `permissions: {}` at the top, scopes per job; OIDC with tight `sub` and
  environment conditions instead of stored cloud keys; separate roles for plan and apply.
- **Treat every external input as hostile:** no `${{ }}` of event fields in scripts, no fork code with
  secrets, `pull_request_target` only for jobs that never run the PR's code.
- **Pin and control dependencies:** full SHAs or a lockfile, the SHA-pinning policy, an allow-list of
  actions, and Dependabot or Renovate to update pins. Scan workflows with actionlint or zizmor.
- **Protect the path to production:** environments with required reviewers and branch restrictions,
  protected branches, and a deploy job that only accepts signed digests.
- **Keep the critical path short and observable:** parallel jobs, `concurrency` groups to cancel
  superseded runs, timeouts (360 minutes by default on GitHub per the workflow syntax), and measure queue
  time separately from run time (E7).

## Common misconceptions

- **"Masked secrets cannot leak through logs."** The base64 form printed in clear (act; GitHub documents the same).
- **"Quoting the expression makes it safe."** The title closed the quote itself and ran a command.
- **"`@v1` is a version."** It is a ref; force-pushing it moved every consumer to new code.
- **"Same commit, same image."** Two builds of one Dockerfile gave two digests.
- **"Copying an image keeps its digest."** `imagetools create` produced a new one.
- **"OIDC makes CI secure."** It removes stored keys; the trust policy's conditions decide who gets in.
- **"Tekton steps are separate pods."** They are containers in one pod, sequenced by an entrypoint wrapper.

## Interview section

### Say it out loud (about 60 seconds)

> A trustworthy pipeline builds once per commit, tests that artefact, signs its digest and promotes the
> same digest; in a lab two builds of one Dockerfile gave different digests, and only pinned timestamps
> without provenance made them identical, so rebuilding per environment ships something untested.
> Promote by digest and check it: one copy method wrapped the image in a new index and changed the
> digest. Fast means a short critical path: parallel jobs, a matrix, caches, and cancelling superseded
> runs. Secure means least privilege, OIDC with tight trust conditions instead of stored keys, and treating
> event fields as hostile: a PR title interpolated into a run step executed a command as root. Masking is
> string replacement; a base64 copy of a secret printed in clear. And dependencies are code: a moved tag
> changed what every @v1 consumer ran, which is how tj-actions leaked secrets, so pin SHAs or use a
> lockfile and enforce it.

### Fundamental

**Q1. What does "build once, promote" mean, and why does it matter?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Artefact identity across environments.

**Strong answer.** One build per commit produces an immutable artefact identified by its digest; every
later stage (tests, staging, production) uses that digest, and only configuration differs. Rebuilding per
environment produces a different artefact: in a lab two `--no-cache` builds of the same Dockerfile gave
different digests, and even with `SOURCE_DATE_EPOCH` and rewritten timestamps the provenance attestation
made the index differ until it was turned off. So what you tested is not what you ship, signatures do not
carry over, and a base-image change between builds sneaks in. Promotion copies the digest; deploys
reference the digest; tags are labels for people, and a tag moved when another image was pushed to it.

**Follow-ups.** *How do you promote between registries safely?* A digest-preserving copy, then compare
digests: `imagetools create` produced a new index digest, pull-tag-push kept it. *Is a reproducible build
still useful?* Yes, for independent verification of what was built; it does not replace promotion.

</details>

**Q2. How do GitHub Actions, GitLab CI, Jenkins and Tekton schedule work?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Execution models, not syntax.

**Strong answer.** GitHub Actions: jobs run in parallel unless `needs` orders them, each job on a runner
(a fresh VM when GitHub-hosted), steps of a job share that runner, and data crosses jobs only as outputs
or artefacts; in a lab three matrix shards started within 0.02 s of each other once `build` finished.
GitLab CI: stages in order, jobs in a stage in parallel, `needs` turns it into a DAG; executors (Docker,
Kubernetes, autoscaled instances) run jobs. Jenkins: a controller schedules stages onto agent executors,
and the pipeline's Groovy runs on the controller, so heavy logic belongs in `sh` steps. Tekton: CRDs
reconciled by a controller; each Task is a pod and each step a container, sequenced by Tekton's
entrypoint wrapper because Kubernetes starts a pod's containers together; results pass through
termination messages (4 KB) and data through workspaces. In the lab each 9 s TaskRun carried 3 to 4 s of
pod overhead.

</details>

### Senior

**Q3. How do secrets and OIDC work in CI, and how does each go wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Credential flow and its failure modes.

**Strong answer.** Stored secrets are injected into the job's environment; the runner masks their exact
values in logs. That is string replacement: in a lab the value printed as `***` but its base64, reversed
and prefix forms printed in clear until `::add-mask::`. Any code in the job, including a compromised
action, can read and send secrets anywhere. OIDC removes stored cloud keys: the job requests a signed,
short-lived JWT (GitHub needs `id-token: write`), with claims such as `sub`
`repo:ORG/REPO:environment:prod`, `job_workflow_ref`, repository and owner IDs; the cloud verifies it and
checks the claims against the role's trust policy before issuing temporary credentials. It fails when the
trust policy is loose (any repository in the organisation, any branch, any pull request), when a
reusable workflow's identity is not checked, or when the job that holds the token runs attacker code. So:
conditions on `sub`, environments with reviewers, IDs rather than names, separate roles for plan and
apply, `permissions: {}` by default.

**Follow-ups.** *What changed for `sub` in 2026?* New repositories use an immutable format with owner and
repository IDs. *Fork PRs?* `pull_request` gets a read-only token; `pull_request_target` runs with base
secrets, and GitHub blocks it by default in public repositories from 2 December 2026.

</details>

**Q4. How do you stop a compromised third-party action?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Supply-chain controls for the pipeline itself.

**Strong answer.** Know the mechanism: in March 2025 `tj-actions/changed-files` tags were repointed to a
commit that dumped runner memory and printed secrets base64-encoded into logs; in a lab a plain Git remote
accepted a force-pushed tag, and consumers of `v1` got the new code while a SHA pin did not. Controls:
pin every action to a full SHA from the action's own repository, or adopt GitHub's workflow lockfile
(`actions.lock`, GA October 2026), and enforce it with the SHA-pinning policy; allow-list actions and
block known-bad versions; prefer actions with immutable releases; update pins through Dependabot or
Renovate with review. Limit what a compromise can reach: `permissions: {}` by default, OIDC instead of
stored keys, secrets only in the jobs that need them, environments with reviewers for deploys, egress
monitoring on runners (Harden-Runner detected tj-actions). After an incident: find runs in the window,
rotate every secret those jobs could read, and check logs for encoded output.

</details>

### Staff

**Q5. Design CI/CD for 200 services. What do you standardise, and what makes it trustworthy and fast?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Platform thinking: paved road, trust boundaries, speed.

**Strong answer.** Standardise the contract, not every line: reusable workflows (or templates, shared
libraries) that every service calls for build, test, scan, sign and promote, versioned and pinned by SHA,
owned by the platform team; services supply only their build and test commands. Trust: one build per
commit producing a signed digest with provenance, promotion of that digest through environments with
policy at each gate (E4, F8), deploys that accept only signed digests, OIDC roles per environment with
tight `sub` conditions, `permissions: {}` defaults, SHA pins or lockfiles enforced by organisation
policy, no secrets in fork-triggered jobs, protected branches and environments. Speed: a short critical
path (parallel jobs and matrices; in a lab shards started together and the graph added only about half a
second per hop), caches and remote build caches (E7), affected-service detection in monorepos,
`concurrency` to cancel superseded runs, and queue-time metrics separate from run time. Engine choice
follows where code and clusters live: Actions or GitLab for hosted simplicity, Tekton when pipelines
should run inside the clusters with Kubernetes RBAC and Chains, Jenkins mainly where it already exists.
Measure lead time and change failure rate (E10).

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Job graph (measured, act) | shards started within 0.02 s; 0.5 to 0.7 s per `needs` hop; failed dependency skipped `deploy`; `if: always()` saw `failure` |
| Injection (measured, act) | `${{ github.event.pull_request.title }}` in `run:` executed a command as uid 0; via `env:` printed as text |
| Masking (measured, act) | exact value `***`; base64, spaced, reversed, prefix in clear; `::add-mask::` fixed base64 |
| Tags (measured, Git) | force-pushed `v1` accepted; tag consumers got new code, SHA pin did not |
| Digests (measured) | plain rebuilds differ; `SOURCE_DATE_EPOCH` + `rewrite-timestamp` + no provenance identical; pull-tag-push kept the digest; `imagetools create` made a new index |
| Tekton (measured) | pod per Task, container per step, `/tekton/bin/entrypoint` sequencing; results in termination messages (4 KB, docs); 3 to 4 s pod overhead per TaskRun |
| GitHub controls (documentation) | SHA-pinning policy (Aug 2025); immutable releases (Oct 2025); `actions.lock` lockfiles (Oct 2026); `pull_request_target` blocked by default in public repos from 2 Dec 2026 |
| OIDC (documentation) | `id-token: write`; `sub` `repo:ORG/REPO:ref:refs/heads/main` or `:environment:NAME`; trust policy conditions are the boundary |

## Self-check

<details markdown="1"><summary>1. Why did quoting the expression not prevent the injection?</summary>

The expression is substituted into the script text before the shell parses it, so the title can contain
its own closing quote and a command. Passing it through an environment variable keeps it as data.

</details>

<details markdown="1"><summary>2. What did masking hide, and what not?</summary>

Only the exact secret value. Its base64, spaced, reversed and prefix forms printed in clear until the
base64 form was registered with `::add-mask::`.

</details>

<details markdown="1"><summary>3. Two builds of the same commit: same digest?</summary>

No. Only with pinned timestamps (`SOURCE_DATE_EPOCH`, `rewrite-timestamp`) and no provenance attestation
were the digests identical; with provenance the amd64 manifests matched but the indexes did not.

</details>

<details markdown="1"><summary>4. Why can promotion break a signature check?</summary>

If the copy changes the digest. `imagetools create` wrapped the manifest in a new index with a new
digest; pull, tag and push kept it.

</details>

<details markdown="1"><summary>5. How does Tekton run steps in order inside one pod?</summary>

Kubernetes starts all containers together; Tekton replaces each step's command with its entrypoint
binary, which waits for a file the previous step writes (`-wait_file`). Measured: both step containers
started in the same second, the second step's script 2 s after the first.

</details>

## Sources

- GitHub Docs: Secure use reference (script injection, SHA pinning, masking, structured secrets,
  self-hosted runners, `pull_request_target`).
  <https://docs.github.com/en/actions/security-for-github-actions/security-guides/security-hardening-for-github-actions>
- GitHub Docs: OpenID Connect (concepts and reference: claims, `sub` formats, trust conditions).
  <https://docs.github.com/en/actions/security-for-github-actions/security-hardening-your-deployments/about-security-hardening-with-openid-connect>,
  <https://docs.github.com/en/actions/reference/security/oidc>
- GitHub Docs: workflow syntax (`permissions`, `concurrency`, timeouts, matrix); GITHUB_TOKEN; GitHub-hosted
  runners; reusable workflows and composite actions; workflow dependency lockfiles.
  <https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax>,
  <https://docs.github.com/en/actions/concepts/security/github_token>,
  <https://docs.github.com/en/actions/concepts/runners/github-hosted-runners>,
  <https://docs.github.com/en/actions/sharing-automations/avoiding-duplication>,
  <https://docs.github.com/en/actions/concepts/security/workflow-dependency-lockfiles>
- GitHub changelog: SHA pinning and blocking (15 August 2025); immutable releases GA (28 October 2025);
  workflow lockfiles GA (28 October 2026); `pull_request_target` blocked by default (2 November 2026).
  <https://github.blog/changelog/2025-08-15-github-actions-policy-now-supports-blocking-and-sha-pinning-actions>,
  <https://github.blog/changelog/2025-10-28-immutable-releases-are-now-generally-available>,
  <https://github.blog/changelog/2026-10-28-github-actions-workflow-lockfiles-are-generally-available>,
  <https://github.blog/changelog/2026-11-02-pull_request_target-blocked-by-default-december-2>
- GitHub advisory GHSA-mrrh-fwg8-r2c3 (CVE-2025-30066) and CISA alert of 18 March 2025 (CVE-2025-30154).
  <https://github.com/advisories/GHSA-mrrh-fwg8-r2c3>,
  <https://www.cisa.gov/news-events/alerts/2025/03/18/supply-chain-compromise-third-party-tj-actionschanged-files-cve-2025-30066-and-reviewdogaction>
- GitLab Docs: pipelines, `needs`, executors, ID token authentication.
  <https://docs.gitlab.com/ci/pipelines/>, <https://docs.gitlab.com/ci/yaml/needs/>,
  <https://docs.gitlab.com/runner/executors/>, <https://docs.gitlab.com/ci/secrets/id_token_authentication/>
- Jenkins: Pipeline, best practices (Groovy on the controller), managing nodes, shared libraries, the
  Kubernetes plugin. <https://www.jenkins.io/doc/book/pipeline/>,
  <https://www.jenkins.io/doc/book/pipeline/pipeline-best-practices/>,
  <https://www.jenkins.io/doc/book/managing/nodes/>, <https://www.jenkins.io/doc/book/pipeline/shared-libraries/>,
  <https://plugins.jenkins.io/kubernetes/>
- Tekton: tasks, pipelines, container contract, workspaces, affinity assistants.
  <https://tekton.dev/docs/pipelines/tasks/>, <https://tekton.dev/docs/pipelines/pipelines/>,
  <https://tekton.dev/docs/pipelines/container-contract/>, <https://tekton.dev/docs/pipelines/workspaces/>,
  <https://tekton.dev/docs/pipelines/affinityassistants/>
- act (nektos). <https://github.com/nektos/act>; BuildKit reproducible builds (`SOURCE_DATE_EPOCH`,
  `rewrite-timestamp`). <https://github.com/moby/buildkit/blob/master/docs/build-repro.md>
- Workflow linters: actionlint and zizmor. <https://github.com/rhysd/actionlint>, <https://github.com/zizmorcore/zizmor>
