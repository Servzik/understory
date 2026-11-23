# E8 GitOps with Argo CD and Flux

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-11-23
**Prerequisites:** [C6 and C7](../03-kubernetes/index.md) (controllers, reconciliation), [E6](06-cicd-architecture.md)
(build once, promote by digest), [E7](07-runners-caching-artefacts.md) (registries). Progressive delivery
with Argo Rollouts is E9.

**Progress**

- [ ] I can explain pull-based reconciliation and what makes a push to Git reach the cluster, and how fast
- [ ] I can explain drift, self-heal and pruning, and what Argo CD does and does not treat as drift
- [ ] I can order a sync with waves and hooks, and say what a failing hook does
- [ ] I can generate per-environment applications and promote an artefact by commit
- [ ] I can compare Argo CD and Flux, and choose a secrets approach for GitOps
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

In E6 the pipeline pushed: a CI job held cluster credentials and ran `kubectl apply` or `helm upgrade`.
GitOps turns that around. A controller inside the cluster pulls the desired state from Git and keeps
applying it, so the cluster needs no inbound credentials from CI, every change is a commit with an
author and a review, and a rollback is a revert. The OpenGitOps project states it as four principles:
declarative, versioned and immutable, pulled automatically, continuously reconciled. The interview
questions are about the mechanics and the edges: "push or pull deploys?", "how do you promote between
environments?", "how do you handle secrets?", "Argo CD or Flux?". The edges are where teams get
surprised: a push that takes minutes to arrive, a manual hotfix that silently disappears or silently
stays, a deleted manifest whose resource lives on, a migration hook that blocks a release. The lab
measures each on a kind cluster.

## Mental model

```text
 CI (E6):  build once -> image@sha256:D -> commit "set digest D" to the config repository (or a PR)
 Git:      desired state, per environment (folders or branches), reviewed and versioned
 cluster:  controller loop, forever:
             fetch Git (poll every N, or now on a webhook / reconcile request)
             render (plain YAML, Kustomize, Helm)
             diff rendered vs live  -> Synced / OutOfSync (+ health)
             apply when allowed (automated sync), revert hand edits (selfHeal), delete what Git dropped (prune)
 Argo CD:  Application = repo + path + revision -> destination; ApplicationSet generates Applications;
           repo-server renders, application-controller diffs and syncs, UI/API/RBAC on top
 Flux:     GitRepository (source-controller fetches an artefact) -> Kustomization / HelmRelease
           (kustomize-controller, helm-controller apply it); no UI of its own; plain Kubernetes RBAC
```

## How it actually works

### The lab

The lab script ([lab page](../labs/gitops.md), `run-e8.sh` in `labs/13-gitops-argocd`) creates a one-node
kind cluster (Kubernetes 1.37) and runs a Gitea server as a container on kind's Docker network, so pods
reach it by name. It installs Argo CD v3.6.2 and Flux v2.10.1 from their release manifests, pushes
manifests to a repository on Gitea, and measures each behaviour with timers that poll every 0.5 s.
Figures are from run 3 of the script, which passed 6 of 6 checks (run 1 stopped while Gitea was still
starting; run 2 failed two checks on behaviour the script had assumed, which taught the prune and retry
results below); the lab page lists them.

| Setup (runs 2 and 3) | |
|---|---|
| kind cluster | 15.6 to 17.5 s |
| Argo CD v3.6.2 controllers ready after `kubectl apply --server-side` | 59.4 to 60.1 s |
| Flux v2.10.1 source and kustomize controllers ready | 66.0 to 67.0 s |
| Argo CD application controller, from its log | `appResyncPeriod=2m0s, appHardResyncPeriod=0s, appResyncJitter=1m0s` |
| Repo server, from `argocd-repo-server --help` | `--revision-cache-expiration` default `3m0s` |
| Application controller, from `--help` | self-heal backoff: start 2 s, factor 3, cap 300 s |

### Reconciliation: how fast a push arrives (measured, Argo CD)

| Event | Time to the new revision being synced |
|---|---|
| Application created (automated sync) | 14.0 to 14.2 s to Synced and Healthy |
| A push, nothing else | **385 to 404 s** (224 s in an earlier probe) |
| A push, then the `argocd.argoproj.io/refresh=normal` annotation (what a webhook triggers) | 0.1 to 0.2 s; replicas ready 0.8 to 0.9 s later |

Argo CD's FAQ describes the polling default as 120 seconds plus up to 60 seconds of jitter, and the
controller logged exactly that. Yet a push took over six minutes in two runs. The difference is a second
cache: the repo server caches what a branch name resolves to for 3 minutes (`--revision-cache-expiration`),
so a resync shortly after the cache was filled still sees the old commit. Worst case is roughly the
resync period plus jitter plus the cache lifetime; that is what the measurements sit in. The fix is not
a shorter interval (it multiplies Git traffic across every application) but a webhook: Argo CD accepts
push events from GitHub, GitLab, Bitbucket, Azure DevOps and Gogs at `/api/webhook`, and a webhook only
triggers a refresh, not a sync, so automated sync still decides. In the lab the refresh annotation made
the same push arrive in a fifth of a second.

### Drift and self-heal (measured, Argo CD)

| Action | Result |
|---|---|
| `kubectl scale --replicas=6` by hand, automated sync without `selfHeal` | OutOfSync after 0.1 s; still 6 replicas 20 s later |
| `selfHeal: true` added | back to the Git value (4) in 0.1 s |
| Scaled by hand again with `selfHeal` on | back to 4 in 1.5 to 1.6 s |
| An annotation Git does not set, added by hand | still there 15 s later, app **Synced** |

Without `selfHeal`, automated sync only acts on new Git revisions: the docs say changes made to the live
cluster do not trigger it. With it, the controller syncs again after a backoff (2 s, then ×3 per attempt
up to 300 s, from the controller's flags). The annotation line is the subtle one: Argo CD diffs the
fields that Git declares, so a field Git never mentions is not drift and is not removed. That is why
`kubectl edit` can add a sidecar annotation, a label or an extra container argument that survives
forever, and why mutating webhooks and controllers that write fields Git does declare (an HPA changing
`replicas`) need `ignoreDifferences` rather than a fight.

### Pruning: a resource removed from Git (measured, Argo CD)

| Action | Result |
|---|---|
| A ConfigMap removed from Git, automated sync with `selfHeal`, without `prune` | still in the cluster 60 s later; app OutOfSync; the resource marked `requiresPruning` |
| The controller in that minute | no sync attempts; it logged `Skipping auto-sync: need to prune extra resources only but automated prune is disabled` |
| `prune: true` added to the automated policy | not deleted within 30 s |
| An explicit sync operation with `prune: true` (what `argocd app sync --prune` sends) | deleted in 0.1 s; app Synced |

The docs say automated sync never deletes resources unless `prune` is set. The lab adds the operational
detail: the controller knows the only work left is a deletion and skips the sync, and turning `prune` on
later did not clean up the leftover within half a minute; an explicit sync with prune did. Leftovers are
how a removed feature keeps running (a CronJob, an Ingress route) after its manifests are gone, so
prune is usually on for application namespaces, with `Prune=false` on individual resources that must
survive (a PersistentVolumeClaim). Flux's equivalent is `prune: true` on a Kustomization (measured below).

### Sync waves and hooks (measured, Argo CD)

The `ordered` application held a `PreSync` Job (`migrate`, 3 s), a ConfigMap in wave -1, a Deployment in
wave 0, a Service in wave 1 and a `PostSync` Job (`smoke`).

| Sync | Result |
|---|---|
| First (all good) | results in order: `Namespace/ordered` (from `CreateNamespace=true`), `Job/migrate` PreSync Succeeded, `ConfigMap/config`, `Deployment/api`, `Service/api`, `Job/smoke` PostSync Succeeded; created at :56 (migrate), :07, :09, :11, :13 |
| Second: `migrate` now exits 1; the commit also changes the ConfigMap and the image | `Job/migrate` PreSync Failed; nothing else applied (image and ConfigMap unchanged); the operation stayed **Running** with `Retrying attempt #3` and `retryCount 3` after a minute, although the stored `syncPolicy` had no `retry` block |

The creation times show the documented 2-second delay between waves (`ARGOCD_SYNC_WAVE_DELAY`), after a
PreSync phase that waited for the Job to complete. The ordering rule from the docs: phase (PreSync, Sync,
PostSync), then wave (default 0, negative allowed), then kind (namespaces first, and so on), then name;
pruning runs the waves in reverse. Hook types are PreSync, Sync, Skip, PostSync, SyncFail, PreDelete and
PostDelete; deletion policies are `HookSucceeded`, `HookFailed` and `BeforeHookCreation` (the default).

A failing PreSync hook is the safety net it is meant to be: the database migration failed, so the new
image never rolled out. Two cautions from the measurement. First, the hook is a Job with
`backoffLimit: 0`; a migration that fails halfway has still changed the database, so migrations must be
safe to rerun and compatible with the old code (E11). Second, Argo CD kept retrying the failed operation;
the auto-sync documentation describes retry with backoff as something you configure and says automated
sync does not reattempt a failed commit, so check how your version behaves before relying on either, and
add a `SyncFail` hook or a notification so a stuck release pages someone.

### ApplicationSet and promotion by commit (measured, Argo CD)

One ApplicationSet with a list generator (`dev`, `prod`) generated `shop-dev` and `shop-prod`, each
pointing at `envs/<env>`, a Kustomize overlay that sets the image by digest.

| Step | dev | prod |
|---|---|---|
| Start (both overlays at busybox 1.36's digest) | `73aaf090f3d8` | `73aaf090f3d8` |
| Commit changing `envs/dev/kustomization.yaml` to 1.37's digest | `a7dbc319b143` | `73aaf090f3d8` |
| Promotion commit (`envs/prod/kustomization.yaml | 2 +-`) | `a7dbc319b143` | `a7dbc319b143`, synced 0.1 to 0.3 s after a refresh |
| `shop-prod`'s path edited by hand to `envs/dev` | | put back to `envs/prod` in 0.1 to 0.3 s by the ApplicationSet controller |

Promotion is a reviewed one-line commit that moves a digest from one environment's folder to the next,
which is E6's "build once, promote by digest" expressed in Git: the same digest, never a rebuild, with
history and a revert. CI or an image-updater opens the dev commit; a person or a policy approves the
prod one. The last row matters operationally: Applications generated by an ApplicationSet belong to it,
so hand edits are reverted; change the generator or the template instead. Generators include List,
Cluster, Git (directories or files), Matrix, Merge, SCM Provider, Pull Request (preview environments),
Cluster Decision Resource and Plugin. The older app-of-apps pattern (an Application whose manifests are
Applications) still works for bootstrapping a cluster; ApplicationSets are the tool for "the same app,
many targets".

Folders per environment on one branch beat a branch per environment: a branch-per-environment repository
needs merges between long-lived branches to promote, and drift between them hides in merge history.

### Flux: the same jobs (measured)

A `GitRepository` (interval 1m) and a `Kustomization` (interval 1m, `prune: true`, `targetNamespace: fweb`)
pointed at the same Gitea repository.

| Event | Result (runs 2 and 3) |
|---|---|
| Objects created | applied in 0.9 to 1.6 s |
| A push, nothing else | applied after 56.5 to 62.5 s (the source's interval) |
| A push, then the `reconcile.fluxcd.io/requestedAt` annotation on the GitRepository | applied in 0.1 to 0.2 s |
| Scaled to 8 by hand | still 8 three seconds later; reverted to 4 in 0.1 s by a reconcile request on the Kustomization |
| A ConfigMap removed from Git, then a reconcile request | deleted in 0.1 to 0.2 s |
| Inventory in the Kustomization's status | `fweb_web_apps_Deployment` |

Flux is a set of controllers, one job each: source-controller fetches Git, OCI, Helm or bucket sources
into artefacts; kustomize-controller and helm-controller apply them; notification-controller sends alerts
and receives webhooks (`Receiver`); the image automation controllers can commit new image tags or
digests back to Git. Its docs describe each Kustomization reconcile as a server-side apply that detects
and corrects drift, which is what the scale test showed: drift waits for the next interval (or a request)
rather than being watched continuously, and `prune: true` garbage-collects using the inventory in the
Kustomization's status. The documented minimum interval is 60 seconds; a Receiver turns a Git push into
an immediate reconcile, as Argo CD's webhook does. helm-controller has its own drift detection for Helm
releases (`driftDetection.mode`: `enabled` corrects, `warn` only reports).

### Argo CD versus Flux (documentation, with the lab where it applies)

| | Argo CD | Flux |
|---|---|---|
| Model | Applications (and ApplicationSets) reconciled by a central controller; repo-server renders | Independent controllers per concern; Kustomization and HelmRelease objects |
| Change detection | Poll 120 s + up to 60 s jitter, plus a 3 min revision cache (lab: 224 to 404 s); webhooks | Per-object interval (lab: about 60 s); Receivers |
| Drift | Diffs Git-declared fields continuously (OutOfSync in 0.1 s); `selfHeal` reverts | Corrected at each reconcile by server-side apply |
| UI and access | Web UI, CLI, SSO, its own RBAC and projects | No UI of its own (third-party UIs exist); Kubernetes RBAC and namespaces |
| Multi-cluster | One Argo CD managing many clusters is common (hub), or one per cluster | Usually one Flux per cluster, bootstrapped from Git |
| Ordering | Waves and hooks | `dependsOn` between Kustomizations, health checks (`wait`) |
| Secrets | Prefers secrets created in the destination cluster; cautions against injecting at render time | SOPS decryption built into kustomize-controller |

Both are CNCF graduated projects. A rule of thumb that holds in interviews: Argo CD when many teams need
a shared UI, SSO and per-team projects; Flux when the platform team wants composable controllers, Git as
the only interface and per-cluster autonomy. Large organisations run both.

### Secrets in GitOps (from documentation)

Git must not hold plaintext secrets, and a base64 `Secret` manifest is plaintext. Three patterns:

- **Encrypted in Git, decrypted in the cluster.** SOPS (age, PGP or cloud KMS keys) encrypts values in the
  file; Flux's kustomize-controller decrypts right before applying, with keys from a Secret or a cloud
  identity. Sealed Secrets: `kubeseal` encrypts with the cluster controller's public key, and only that
  controller can decrypt; the default `strict` scope binds the result to one name and namespace.
- **A reference in Git, the value in a secret manager.** External Secrets Operator (or the Secrets Store
  CSI driver, or Vault's operator) reads from Vault, AWS Secrets Manager or similar and writes a
  Kubernetes Secret. Rotation happens in the manager, and Git holds only the reference.
- **Injected while rendering manifests** (for example argocd-vault-plugin). Argo CD's secret management
  page strongly cautions against it, because rendered manifests, secrets included, are cached in plain
  text in its Redis.

The usual answer is External Secrets Operator for anything that rotates or is shared with non-Kubernetes
systems, SOPS or Sealed Secrets for small static values, and nothing at render time.

### What changed recently (documentation)

- **Argo CD 3.0** (the last 2.x minor was 2.14): annotation-based resource tracking became the default
  instead of a label; fine-grained RBAC no longer lets `update` and `delete` apply to sub-resources by
  default; logs RBAC is enforced; default `resource.exclusions` (Endpoints, EndpointSlices, Leases and
  others) reduce watch load, and the lab's `argocd-cm` showed them.
- **Source hydrator** (beta since v3.5): Argo CD renders Helm or Kustomize sources and commits the plain
  manifests to a branch before syncing, so what is deployed is reviewable as plain YAML (the "rendered
  manifests" pattern).

## Hands-on

```bash
bash labs/13-gitops-argocd/run-e8.sh          # about 15 minutes, most of it the polling measurement
KEEP=1 bash labs/13-gitops-argocd/run-e8.sh   # keep the cluster (kind-e8) and Gitea (localhost:3301)
```

Commands the lab ran:

```bash
kubectl apply -n argocd --server-side -f argocd-install.yaml;  kubectl apply --server-side -f flux-install.yaml
kubectl -n argocd get application web -o jsonpath='{.status.sync.status}/{.status.health.status}/{.status.sync.revision}'
kubectl -n argocd annotate application web argocd.argoproj.io/refresh=normal --overwrite
kubectl -n argocd patch application web --type merge -p '{"spec":{"syncPolicy":{"automated":{"selfHeal":true}}}}'
kubectl -n argocd patch application web --type merge -p '{"operation":{"initiatedBy":{"username":"lab"},"sync":{"prune":true}}}'
kubectl -n flux-system annotate gitrepository platform reconcile.fluxcd.io/requestedAt="$(date +%s%N)" --overwrite
kubectl -n flux-system get kustomization fweb -o jsonpath='{.status.lastAppliedRevision}'
argocd-repo-server --help | grep revision-cache-expiration
```

Break-it exercises (predict first):

1. Set `timeout.reconciliation: 30s` in `argocd-cm` and repeat the polling measurement. Does it drop to
   30 s? What does the revision cache do?
2. Add an HPA that scales `web`, with `selfHeal` on. What happens to `replicas`, and how does
   `ignoreDifferences` with `RespectIgnoreDifferences=true` fix it?
3. Add `argocd.argoproj.io/sync-options: Prune=false` to the ConfigMap and remove it from Git with prune on.
4. Give `shop-prod` a PR-generated preview environment with the Pull Request generator. Who can create it?
5. Commit a plain `Secret` to the repository and run `git log -p`. What would rotating it require?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| A merged change takes minutes to deploy | Polling (120 s + jitter) plus the 3 min revision cache | Controller log `appResyncPeriod`; `reconciledAt` | Git webhook to `/api/webhook`; Flux Receiver |
| A hotfix applied with `kubectl` disappears | `selfHeal` reverted it | App events `OperationStarted`; history | Commit the fix to Git |
| A hotfix applied with `kubectl` stays forever | No `selfHeal`, or a field Git does not declare | App OutOfSync, or Synced with the extra field | Turn on `selfHeal`; declare the field |
| Endless sync loop (OutOfSync, sync, OutOfSync) | A controller or webhook owns a field Git also sets (HPA replicas, injected sidecars) | Diff shows the same field flipping | `ignoreDifferences`, `RespectIgnoreDifferences`, or stop setting it in Git |
| Deleted manifest, resource still running | Prune off | `requiresPruning`; `Skipping auto-sync ... automated prune is disabled` | `prune: true` and an explicit sync once |
| Release stuck "Running" | A PreSync hook fails and the operation retries | `operationState.message` "Retrying attempt #N"; hook Job logs | Fix the hook; terminate the operation; `SyncFail` hook to alert |
| Hand edit to a generated Application reverts | The ApplicationSet owns it | `ownerReferences` | Change the ApplicationSet |
| Flux change not applied | Source not Ready (auth, branch) or Kustomization failing | `Ready` conditions; `lastAppliedRevision` | `kubectl describe`; fix the source; reconcile request |
| Secret visible in Git history | Plain `Secret` committed | `git log -p` | Rotate it; SOPS, Sealed Secrets or External Secrets |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Pull (GitOps controller) | No cluster credentials in CI; continuous drift correction; audit in Git | Delay without webhooks; another control plane to run; debugging moves to controller status |
| Push (CI applies) | Simple, immediate, one tool | CI holds cluster-admin-like credentials; drift goes unnoticed |
| `selfHeal` on | The cluster matches Git | Emergency `kubectl` fixes are undone; break-glass needs a process |
| `prune` on | No orphans | A bad commit can delete resources; protect stateful ones with `Prune=false` |
| Folders per environment | Promotion is a reviewed diff; one branch | Overlays to maintain |
| Branch per environment | Familiar | Merge drift between branches; harder reviews |
| Hub Argo CD for many clusters | One UI and policy point | Blast radius and credentials for every cluster in one place |

## Production concerns

- **Webhooks, not short intervals:** configure Git webhooks (Argo CD) or Receivers (Flux) with a secret;
  keep polling as the fallback.
- **Separate the config repository** (or folders with CODEOWNERS) from application code, so CI commits
  digests through reviewed pull requests and humans approve production.
- **Least privilege:** Argo CD projects restrict source repositories, destination namespaces and allowed
  kinds per team; Flux can impersonate a service account per tenant. A GitOps controller with
  cluster-admin is a single point of compromise.
- **Break-glass:** decide in advance how an emergency change is made (disable auto-sync on one
  application, change, then commit) and audit it.
- **Notifications and health:** alert on OutOfSync for long, Degraded health, failed syncs and stuck
  operations; Argo CD notifications or Flux alerts.
- **Secrets** through External Secrets, SOPS or Sealed Secrets, never plaintext and never at render time.
- **Upgrades:** pin the Argo CD and Flux versions you install, read the upgrade notes (3.0 changed tracking
  and RBAC defaults), and manage the controllers themselves through GitOps.

## Common misconceptions

- **"GitOps deploys within seconds of a merge."** Polling alone took 385 to 404 s in the lab; a webhook
  or reconcile request made it a fraction of a second.
- **"Argo CD reverts any manual change."** Only with `selfHeal`, and only fields Git declares: a
  hand-added annotation stayed, Synced.
- **"Turning on prune cleans up."** The orphan stayed until a sync with prune ran.
- **"A failed hook fails the release."** It blocked the rollout, then the operation sat in Running,
  retrying.
- **"Promotion means rebuilding for prod."** It was a one-line commit moving a digest between folders.
- **"Encrypted at rest in etcd means fine in Git."** A `Secret` manifest in Git is base64, i.e. plaintext.

## Interview section

### Say it out loud (about 60 seconds)

> GitOps means a controller in the cluster pulls desired state from Git and keeps reconciling, so CI never
> holds cluster credentials, every change is a reviewed commit and rollback is a revert. In a lab, Argo CD
> picked up a push only after six minutes, because polling is two minutes plus jitter and the repo server
> caches the branch's commit for three more; with the refresh a webhook triggers, it took a fifth of a
> second. Drift shows as OutOfSync immediately, but only selfHeal reverts it, and only for fields Git
> declares: a hand-added annotation survived. Prune is opt-in: a deleted ConfigMap stayed until a sync
> with prune. Waves and hooks order a sync, and a failing PreSync migration blocked the new image. I
> promote by committing a digest into the next environment's folder, generated by an ApplicationSet.
> Flux does the same with separate controllers on an interval. Secrets go through External Secrets or
> SOPS, never plaintext in Git.

### Fundamental

**Q1. Push-based or pull-based deploys: what is the difference and why does it matter?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The security and operational model, not tool names.

**Strong answer.** In a push model the pipeline applies changes, so CI needs credentials that can change
the cluster, and nothing notices if someone changes the cluster afterwards. In a pull model a controller
in the cluster fetches desired state from Git and reconciles continuously, so credentials stay inside
the cluster, Git is the audit log, a revert is a rollback, and drift is detected: in a lab Argo CD marked
a hand-scaled Deployment OutOfSync within 0.1 s. The cost is latency and another control plane: polling
alone took six minutes in the lab until a webhook-style refresh made it immediate, and debugging moves
to controller status and events.

**Follow-ups.** *Does pull remove the need for CI?* No; CI still builds, tests, signs and commits the
digest (E6). *Is GitOps only for Kubernetes?* The principles are general; the tooling is mostly
Kubernetes controllers (Crossplane extends it to cloud resources, E5).

</details>

**Q2. Someone fixed production with `kubectl edit`. What happens next under Argo CD?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Drift, self-heal and their limits.

**Strong answer.** It depends on two things. With automated sync but no `selfHeal`, the application goes
OutOfSync and the change stays until the next Git change is synced; in the lab a manual scale to 6 was
still there after 20 s. With `selfHeal`, Argo CD reverts it after a short backoff: 0.1 s and 1.6 s in the
lab. And only fields Git declares count: a hand-added annotation was neither drift nor reverted. So the
fix must be committed to Git, and an emergency process should disable auto-sync for that one application,
apply the fix, commit it, then re-enable.

**Follow-ups.** *What about an HPA changing replicas?* Remove `replicas` from Git or ignore it with
`ignoreDifferences`; otherwise Argo CD and the HPA fight. *How does Flux differ?* It corrects drift at its
next reconcile (interval or request), by server-side apply.

</details>

### Senior

**Q3. How do you promote a release from staging to production with GitOps?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Build once, promote by digest, expressed in Git.

**Strong answer.** One config repository with a folder (Kustomize overlay or Helm values) per environment
on one branch, generated into Applications by an ApplicationSet. CI builds once, signs the digest and
opens a commit setting that digest in the dev overlay; promotion is a reviewed commit copying the same
digest into the next overlay. In a lab, the dev commit changed only dev, and the promotion was a one-line
diff in `envs/prod/kustomization.yaml`; prod synced within a fraction of a second of a refresh. Gates
live in the pull request (required checks, approvals, a soak time), and rollback is a revert. I avoid a
branch per environment, because promotion becomes a merge and environments drift.

**Follow-ups.** *Who writes the commit?* CI or an image updater for dev; a person or a policy-driven bot
for prod. *How do you stop a hand edit to the generated Application?* The ApplicationSet owns it; in the
lab it reverted a path change in 0.1 to 0.3 s. *Preview environments?* The Pull Request generator.

</details>

**Q4. How do you handle secrets in a GitOps setup?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Threat model and the three patterns.

**Strong answer.** Never plaintext in Git; a `Secret` manifest is only base64. Either encrypt in Git and
decrypt in the cluster (SOPS, which Flux's kustomize-controller decrypts at apply time; or Sealed Secrets,
whose controller alone holds the private key, with `strict` scope binding a secret to its name and
namespace), or keep only a reference in Git and let External Secrets Operator sync the value from Vault
or a cloud secret manager. Argo CD's docs strongly caution against injecting secrets while rendering
manifests, because rendered output is cached in plain text in its Redis. I prefer External Secrets for
anything that rotates, and SOPS for small static values.

**Follow-ups.** *Key management for SOPS?* A KMS key bound to the controller's cloud identity beats an age
key in a Secret. *Rotation?* In the manager with External Secrets; a re-encrypt and commit with SOPS.

</details>

### Staff

**Q5. Argo CD or Flux for a 40-cluster platform, and how would you structure it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Architecture trade-offs, blast radius and operations at scale.

**Strong answer.** Choose by who uses it. Argo CD gives application teams a UI, SSO and projects that
fence repositories, namespaces and kinds per team; one hub instance managing many clusters is convenient
but holds credentials for all of them and is a single blast radius, so I would shard it (per region or
environment tier) and keep production separate. Flux suits a platform team that wants Git as the only
interface: one set of controllers per cluster bootstrapped from Git, tenants isolated by namespace and
impersonated service accounts. Either way: a config repository with per-environment folders and
ApplicationSets or Kustomization trees, webhooks instead of short polling (the lab's push took six
minutes without one), `selfHeal` and `prune` on with `Prune=false` for stateful resources, waves and
hooks for ordering, External Secrets, notifications on OutOfSync and stuck operations, and the
controllers themselves upgraded through GitOps with pinned versions.

**Follow-ups.** *What fails at scale?* Repo-server rendering load and Git API rate limits (webhooks,
caching, sharding the application controller); ApplicationSet changes that regenerate hundreds of apps
at once (progressive syncs, review). *Can they coexist?* Yes; Flux for cluster add-ons, Argo CD for team
applications is a common split.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Argo CD polling (documentation, log) | 120 s + up to 60 s jitter (`appResyncPeriod=2m0s`, `appResyncJitter=1m0s`) |
| Repo-server revision cache (binary) | `--revision-cache-expiration` default 3 min |
| Push to sync (measured) | polling only 385 to 404 s (224 s in a probe); refresh annotation 0.1 to 0.2 s |
| Drift (measured) | OutOfSync in 0.1 s; without `selfHeal` it stays; with it reverted in 0.1 to 1.6 s; fields Git does not declare are ignored |
| Self-heal backoff (binary) | 2 s start, ×3, cap 300 s |
| Prune (measured) | off: orphan kept, `Skipping auto-sync ... automated prune is disabled`; turning prune on did not clean up within 30 s; explicit sync with prune did |
| Waves and hooks (measured) | PreSync hook, waves -1, 0, 1 two seconds apart, PostSync; failing PreSync blocked the rollout and the operation kept retrying |
| ApplicationSet (measured) | list generator per environment; promotion a one-line digest commit; hand edits to generated apps reverted |
| Flux (measured) | interval 1m: push applied in about 60 s; reconcile request 0.1 to 0.2 s; drift fixed at reconcile; `prune: true` uses the inventory |
| Secrets (documentation) | SOPS (Flux decrypts), Sealed Secrets, External Secrets; Argo CD cautions against render-time injection |

## Self-check

<details markdown="1"><summary>1. Why did a push take over six minutes when the polling interval is two minutes plus jitter?</summary>

The repo server caches what the branch resolves to for 3 minutes (`--revision-cache-expiration`), so a
resync soon after the cache was filled still saw the old commit; the next resync after expiry found the
new one. A refresh (webhook) made it immediate.

</details>

<details markdown="1"><summary>2. A hand-added annotation stayed and the app said Synced. Why?</summary>

Argo CD compares the fields the Git manifests declare. The annotation is not in Git, so there is no
difference to report or revert. A change to a declared field (replicas) was OutOfSync at once.

</details>

<details markdown="1"><summary>3. What happened to the ConfigMap removed from Git, and what removed it?</summary>

With prune off it stayed (OutOfSync, requires pruning); the controller skipped auto-sync because only a
deletion was left. Turning prune on did not remove it within 30 s; an explicit sync with prune did.

</details>

<details markdown="1"><summary>4. What did the failing PreSync hook protect, and what did it not?</summary>

It stopped the sync before wave -1, so the new ConfigMap and image were never applied. It does not undo
anything the migration did before failing, and the operation then kept retrying.

</details>

<details markdown="1"><summary>5. How did Flux pick up a push, correct a manual scale and prune?</summary>

source-controller fetched Git on its 1-minute interval (or at once on a reconcile request);
kustomize-controller applied the revision by server-side apply at each reconcile, which restored the
scaled replicas, and deleted objects that left the inventory because `prune: true`.

</details>

## Sources

- OpenGitOps principles. <https://opengitops.dev/>
- Argo CD docs: FAQ (reconciliation interval); high availability; Git webhooks; automated sync (selfHeal,
  prune, retry); sync waves and hooks; ApplicationSet generators; secret management; diffing; sync
  options; upgrading 2.14 to 3.0; source hydrator.
  <https://argo-cd.readthedocs.io/en/stable/faq/>,
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/high_availability/>,
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/webhook/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/auto_sync/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/sync-waves/>,
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/applicationset/Generators/>,
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/secret-management/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/diffing/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/sync-options/>,
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/upgrading/2.14-3.0/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/source-hydrator/>
- Argo CD v3.6.2 install manifest. <https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.2/manifests/install.yaml>
- Flux docs: components; Kustomization; GitRepository; Receivers; SOPS guide; HelmRelease drift detection.
  <https://fluxcd.io/flux/components/>, <https://fluxcd.io/flux/components/kustomize/kustomizations/>,
  <https://fluxcd.io/flux/components/source/gitrepositories/>,
  <https://fluxcd.io/flux/components/notification/receivers/>, <https://fluxcd.io/flux/guides/mozilla-sops/>,
  <https://fluxcd.io/flux/components/helm/helmreleases/>
- Flux v2.10.1 release. <https://github.com/fluxcd/flux2/releases/tag/v2.10.1>
- Sealed Secrets. <https://github.com/bitnami-labs/sealed-secrets>; External Secrets Operator.
  <https://external-secrets.io/latest/>
