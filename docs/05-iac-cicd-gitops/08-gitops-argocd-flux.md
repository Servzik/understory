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
reach it by name and Gitea can deliver webhooks to the cluster. It installs Argo CD v3.6.2 and Flux v2.10.1
from their release manifests, pushes manifests to a repository on Gitea, and measures each behaviour with
timers that poll every 0.5 s, so 0.1 to 0.2 s means "seen at the first check", a floor rather than a
latency. Figures are ranges over runs 9 and 10 of the published script, which passed 6 of 6 checks each.
Runs 1 to 8 were of earlier versions: run 1 stopped while Gitea started, runs 2 and 3 found that two
assumptions about prune and hook failure were wrong; after a review, run 4 found that Gitea refused to
deliver webhooks to a private address, and runs 6 and 8 lost the webhook to a race with the NodePort (runs
5 and 7 passed); the lab page lists what each taught. Where the explanation comes from Argo CD's source
code rather than a measurement, the text says so.

| Setup (runs 9 and 10) | |
|---|---|
| kind cluster | 16.8 to 17.4 s |
| Argo CD v3.6.2 controllers ready after `kubectl apply --server-side` | 67.2 to 80.5 s |
| Flux v2.10.1 source and kustomize controllers ready | 59.1 to 60.1 s |
| Argo CD application controller, from its log | `appResyncPeriod=2m0s, appHardResyncPeriod=0s, appResyncJitter=1m0s` |
| Repo server, from `argocd-repo-server --help` | `--revision-cache-expiration` default `3m0s` |
| Application controller, from `--help` | self-heal backoff: `--self-heal-backoff-timeout-seconds=2`, factor 3, cap 300 s |

### Reconciliation: how fast a push arrives (measured, Argo CD)

| Event | Time to the new revision being synced |
|---|---|
| Application created (automated sync) | 11.6 to 12.6 s to Synced and Healthy |
| A push, no webhook | **189.3 to 189.7 s** (167 to 426 s over runs 4 to 10) |
| A push with a Gitea webhook (Gogs payload) to `/api/webhook` | 0.8 to 1.1 s, with no other action; replicas ready 0.1 to 0.2 s later |

The lab recorded every change of the Application's `status.reconciledAt` (a full comparison) while it
waited for the first push. In both final runs the timeline was +0.2 to +0.3 s (old commit), then +189.1 to
+189.4 s (new commit): the first comparison after the push found it. The same measurement in five earlier
runs of the script (runs 4 to 8, with the same section 1 code) gave 167 to 426 s, and in three of them a
comparison at +135 to +160 s still resolved `main` to the old commit, so the push waited for one more
cycle. That spread, about three to seven minutes, is the real answer to "how long does polling take".

Argo CD's FAQ describes the polling default as 120 seconds plus up to 60 seconds of jitter, and the
controller logged exactly that, so why so long? Reading the v3.6.2 controller source explains the
shape (this part is from the code, not measured): the informer resyncs every application every 2 minutes
plus a random delay of up to 60 seconds, but a resync only runs a full comparison if the last one is older
than the 2-minute expiry, so a tick can be skipped; and a periodic comparison resolves the branch through
the repo server's revision cache, which keeps a branch's commit for 3 minutes (`--revision-cache-expiration`).
Only a refresh request or a change to the Application's source forces a fresh resolution. Comparisons
therefore land minutes apart, and the first one after a push can still read a stale commit, which is what
the earlier runs' timelines show. The fix is not a shorter interval (Git traffic grows with every application) but a
webhook: Argo CD accepts push events from GitHub, GitLab, Bitbucket, Bitbucket Server, Azure DevOps and
Gogs (Gitea speaks the Gogs format) at `/api/webhook`, and the handler only requests a refresh; automated
sync still decides whether to apply. With the webhook configured, the second push synced in 0.8 to 1.1 s.

One trap the lab hit: Gitea 28 refused to deliver the webhook to the cluster's private address, logging
`denied by egress policy ... needs an explicit IP allow entry (non-public address)`, even with
`ALLOWED_HOST_LIST='*'`. Git servers protect themselves against server-side request forgery, so a webhook
to an internal Argo CD needs an explicit allow entry (here the kind network's subnet). A second trap: in two
runs the push came about two seconds after the NodePort Service was created, Gitea got `connection
refused`, and that delivery was simply lost; the app then waited for polling. Webhooks are an
optimisation on top of polling, not a replacement for it, so keep polling on and alert on failed
deliveries.

### Drift and self-heal (measured, Argo CD)

| Action | Result |
|---|---|
| `kubectl scale --replicas=6` by hand, automated sync without `selfHeal` | OutOfSync at the first check; still 6 replicas 20 s later |
| `selfHeal: true` added | back to the Git value at 0.1 to 0.2 s |
| Scaled by hand again with `selfHeal` on | back at 1.2 to 1.6 s |
| With `selfHeal` on: an annotation, a label and an env var on the declared container, none of them in Git, added by hand | all three still there 15 s later, app **Synced** |

Without `selfHeal`, automated sync only acts on new Git revisions: the docs say changes made to the live
cluster do not trigger it. The timings follow the controller code (read, not measured): enabling `selfHeal`
triggers an immediate comparison, the first self-heal at a revision has no delay, and later ones wait 2 s,
then 6 s, 18 s and so on (factor 3, cap 300 s) counted from the end of the previous operation, which is why
the second revert took longer than the first. The last row is the subtle one. Argo CD's default diff
compares the live object with what the Git manifests set, so a field Git never mentions (here an
annotation, a label and an extra environment variable) is not drift, is not reported, and survives with
`selfHeal` on. A hand-made change that Git does not cover can therefore live for ever. Conversely, a
controller or webhook that writes a field Git does set (an HPA changing `replicas`) causes a sync fight
unless that field is in `ignoreDifferences` (with `RespectIgnoreDifferences=true` so syncs leave it alone).

### Pruning: a resource removed from Git (measured, Argo CD)

| Action | Result |
|---|---|
| A ConfigMap removed from Git, automated sync with `selfHeal`, without `prune` | still in the cluster 60 s later; app OutOfSync; the resource marked `requiresPruning` |
| The controller in that minute | no sync attempts; it logged `Skipping auto-sync: need to prune extra resources only but automated prune is disabled` |
| `prune: true` added to the automated policy | not deleted within 30 s, and no new comparison in that time (`reconciledAt` unchanged) |
| Then a refresh (no explicit sync) | deleted 0.2 s later by an automated sync; app Synced |

The docs say automated sync never deletes resources unless `prune` is set, and the controller knew the
only work left was a deletion. Turning `prune` on does take effect, but at the next comparison: in the
v3.6.2 code only enabling automated sync or `selfHeal` triggers an immediate comparison, so with comparisons
minutes apart nothing happened for 30 s, and the refresh made the next comparison happen at once, after
which automated sync pruned. Leftovers are how a removed feature keeps running (a CronJob, an Ingress
route) after its manifests are gone, so prune is usually on for application namespaces, with `Prune=false`
on individual resources that must survive (a PersistentVolumeClaim). Flux's equivalent is `prune: true`
on a Kustomization (measured below).

### Sync waves and hooks (measured, Argo CD)

The `ordered` application held a `PreSync` Job (`migrate`, 3 s), a ConfigMap in wave -1, a Deployment in
wave 0, a Service in wave 1 and a `PostSync` Job (`smoke`).

| Sync | Result |
|---|---|
| First (all good) | results in order: `Namespace/ordered` (from `CreateNamespace=true`), `Job/migrate` PreSync Succeeded, `ConfigMap/config`, `Deployment/api`, `Service/api`, `Job/smoke` PostSync Succeeded; created at :28 (migrate), then :39, :42, :44, :46 in run 9 (ConfigMap to Deployment to Service to PostSync Job 2 to 3 s apart) |
| Second: `migrate` now exits 1; the commit also changes the ConfigMap and the image | `Job/migrate` PreSync Failed; nothing else applied (image and ConfigMap unchanged) |
| The operation, a minute later | `Running`, `Retrying attempt #3`; the stored `spec.syncPolicy` had no `retry`, but the operation carried `retry: {"limit": 5}` |
| Its end | `Failed` after 5 retries (about 6 minutes after it started), with a `SyncError` condition |
| A refresh after that | no new operation; the controller logged `Skipping auto-sync: failed previous sync attempt to [<sha>] and will not retry for [<sha>]` |

The creation times show the documented 2-second delay between waves (`ARGOCD_SYNC_WAVE_DELAY`), after a
PreSync phase that waited for the Job to complete. The ordering rule from the docs: phase (PreSync, Sync,
PostSync), then wave (default 0, negative allowed), then kind (namespaces first, and so on), then name;
pruning runs the waves in reverse. Hook types are PreSync, Sync, Skip, PostSync, SyncFail, PreDelete and
PostDelete; deletion policies are `HookSucceeded`, `HookFailed` and `BeforeHookCreation` (the default).

The failing PreSync hook did its job: the migration failed, so the new image never rolled out. The retry
behaviour is worth knowing exactly. In v3.6.2 the controller gives every automated sync operation a retry
limit of 5 when the Application has no `syncPolicy.retry` of its own (seen in the operation; set in the
code), with a backoff that doubled from about 5 s; after the last retry the operation fails and automated
sync refuses that commit until a new one arrives (the log line above). The auto-sync page still describes
retry as something you configure, so read the operation, not the docs, when a release looks stuck. Two
cautions: a migration Job that fails halfway has still changed the database, so migrations must be safe to
rerun and compatible with the old code (E11); and a `SyncFail` hook or a notification should page someone,
because "Running" for six minutes looks like progress.

### ApplicationSet and promotion by commit (measured, Argo CD)

One ApplicationSet with a list generator (`dev`, `prod`) generated `shop-dev` and `shop-prod`, each
pointing at `envs/<env>`, a Kustomize overlay that sets the image by digest.

| Step | dev | prod |
|---|---|---|
| Start (both overlays at busybox 1.36's digest) | `73aaf090f3d8` | `73aaf090f3d8` |
| Commit changing `envs/dev/kustomization.yaml` to 1.37's digest; both apps refreshed | `a7dbc319b143` | `73aaf090f3d8`, although `shop-prod` had synced the new commit |
| Promotion commit (`envs/prod/kustomization.yaml | 2 +-`) | `a7dbc319b143` | `a7dbc319b143`, synced at the first check after a refresh |
| `shop-prod`'s path patched by hand to `envs/dev` (the patch returned `envs/dev`) | | back to `envs/prod` at the first check; `metadata.generation` up by 3 to 4 |

Promotion is a reviewed one-line commit that moves a digest from one environment's folder to the next,
which is E6's "build once, promote by digest" expressed in Git: the same digest, never a rebuild, with
history and a revert. CI or an image updater opens the dev commit; a person or a policy approves the
prod one. The last row matters operationally: Applications generated by an ApplicationSet belong to it,
so hand edits are reverted; change the generator or the template instead. Generators are List, Cluster,
Git (directories or files), Matrix, Merge, SCM Provider, Pull Request (preview environments that go away
when the pull request closes), Cluster Decision Resource and Plugin. The older app-of-apps pattern (an
Application whose manifests are Applications) is still the common way to bootstrap a cluster;
ApplicationSets are the tool for "the same app, many targets".

Folders per environment on one branch beat a branch per environment: a branch-per-environment repository
needs merges between long-lived branches to promote, and drift between them hides in merge history.
Production can also pin `targetRevision` to a tag or commit instead of tracking `main`, at the cost of a
second change per release. Tools built on top: Argo CD Image Updater writes new image versions back to
Git for Argo CD applications, Flux's image automation controllers do the same, and Kargo orchestrates
promotions across stages.

### Flux: the same jobs (measured)

A `GitRepository` (interval 1m) and a `Kustomization` (interval 1m, `prune: true`, `targetNamespace: fweb`)
pointed at the same Gitea repository.

| Event | Result (runs 9 and 10) |
|---|---|
| Objects created | applied in 1.1 to 1.6 s |
| A push, nothing else | applied after 61.3 to 61.4 s (the source's interval; the push came just after a fetch, so this is near the worst case) |
| A push, then the `reconcile.fluxcd.io/requestedAt` annotation on the GitRepository | applied at the first check |
| Scaled to 8 by hand, no request | still 8 three seconds later; back to 4 after 58.0 to 58.5 s, at the Kustomization's next reconcile |
| Scaled to 9, then a reconcile request on the Kustomization | back to 4 at the first check |
| A ConfigMap removed from Git, then a reconcile request | deleted at the first check |
| Inventory in the Kustomization's status | `fweb_web_apps_Deployment` |

Flux is a set of controllers, one job each: source-controller fetches Git, OCI, Helm or bucket sources
into artefacts; kustomize-controller and helm-controller apply them; notification-controller sends alerts
and receives webhooks (`Receiver`); the image automation controllers can commit new image tags or digests
back to Git (the install also ran a `source-watcher`). Its docs describe each Kustomization reconcile as
a server-side apply that detects and corrects drift, which is what the scale tests showed: drift is
corrected at the next reconcile, on the interval or at once on a request, not watched continuously.
`prune: true` garbage-collects using the inventory in the Kustomization's status. The documented minimum
interval is 60 seconds; a Receiver turns a Git push into an immediate reconcile, as Argo CD's webhook does.
Ordering uses `dependsOn` between Kustomizations and health checks (`wait`); a migration Job in a
Kustomization needs `force: true` or a new name per run, because a Job's pod template cannot be changed in
place.

### Helm under GitOps (documentation)

Argo CD does not run `helm install`: it renders charts with `helm template` and manages the result like
any other manifests, so there is no Helm release history and `helm rollback` does not apply. Helm hooks
are mapped to Argo CD hooks (pre-install and pre-upgrade to PreSync, post-install and post-upgrade to
PostSync, `hook-weight` to a sync wave; rollback and test hooks are not supported), and if a chart also
uses Argo CD hooks, its Helm hooks are ignored. Flux's helm-controller performs real Helm installs and
upgrades, keeps release history, can remediate a failed install or upgrade (retries, rollback or
uninstall) and has its own drift detection (`driftDetection.mode`: `enabled` corrects, `warn` only
reports). Which you want depends on whether teams expect Helm's release semantics.

### Argo CD versus Flux (documentation, with the lab where it applies)

| | Argo CD | Flux |
|---|---|---|
| Model | Applications (and ApplicationSets) reconciled by a central controller; repo-server renders | Independent controllers per concern; Kustomization and HelmRelease objects |
| Change detection | Resync 120 s + up to 60 s jitter, comparisons only after a 2 min expiry, 3 min revision cache (lab: 189 s in the final runs, 167 to 426 s over seven runs); webhooks (lab: 0.8 to 1.1 s) | Per-object interval (lab: 61.3 to 61.4 s); Receivers |
| Drift | Compares Git-declared fields continuously (OutOfSync at the first check); `selfHeal` reverts | Corrected at each reconcile by server-side apply (lab: 58.0 to 58.5 s on the interval) |
| Helm | `helm template`, no release | Real Helm releases with remediation |
| UI and access | Web UI, CLI, SSO, its own RBAC and projects | No UI of its own (third-party UIs exist); Kubernetes RBAC and namespaces |
| Multi-cluster | One Argo CD managing many clusters is common (hub), or one per cluster | Usually one Flux per cluster, bootstrapped from Git |
| Ordering | Waves and hooks | `dependsOn` between Kustomizations, health checks (`wait`) |
| Secrets | Prefers secrets created in the destination cluster; cautions against injecting at render time | SOPS decryption built into kustomize-controller |

Both are CNCF graduated projects (Flux in November 2022, Argo in December 2022). A rule of thumb that
holds in interviews: Argo CD when many teams need a shared UI, SSO and per-team projects; Flux when the
platform team wants composable controllers, Git as the only interface and per-cluster autonomy. Large
organisations run both, often Flux for cluster add-ons and Argo CD for team applications.

### Running Argo CD itself (documentation)

- **Components.** The API server (UI, CLI and webhook endpoint), the repo server (clones and renders),
  the application controller (a StatefulSet that compares, syncs and runs hooks), the ApplicationSet
  controller, the notifications controller, Redis (a disposable cache) and Dex for SSO; the source
  hydrator adds a commit server. The lab's install ran all of these but the commit server.
- **Scale and HA.** The HA manifests run several replicas with anti-affinity and need at least three
  nodes. The application controller is sharded by raising its replicas and `ARGOCD_CONTROLLE0.1 to 0.2ICAS`;
  clusters are assigned to shards by `--sharding-method` (`legacy`, and the experimental `round-robin` and
  `consistent-hashing`). The repo server's `--parallelismlimit` caps concurrent manifest generations.
- **Projects and RBAC.** An AppProject restricts source repositories, destination clusters and
  namespaces, and which kinds may be deployed (cluster-scoped kinds by allow list, namespaced ones by deny
  list), and defines project roles. The `default` project allows everything, so real tenants get their
  own projects. Sync windows (`allow` or `deny`, cron schedule and duration, optional manual override)
  implement change freezes.
- **Deleting an Application.** With the `resources-finalizer.argocd.argoproj.io` finalizer, deleting the
  Application deletes everything it manages (`argocd app delete` cascades by default); a non-cascading
  delete removes only the Application. Deleting the wrong Application with the finalizer deletes a
  service.
- **Disaster recovery and bootstrapping.** `argocd admin export` and `import` back up Applications,
  projects, settings and cluster credentials; everything else should already be in Git. A cluster is
  rebuilt by installing Argo CD and applying one root Application (app-of-apps) that manages the rest,
  Argo CD's own configuration included; Flux does the same with `flux bootstrap`, which commits its own
  manifests to the repository.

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
  default; logs RBAC is enforced; Dex users are matched on `federated_claims.user_id` instead of `sub`;
  status fields are ignored in diffs by default; repositories can no longer be configured in `argocd-cm`;
  and default `resource.exclusions` (Endpoints, EndpointSlices, Leases and others) reduce watch load (they
  are in the v3.6.2 install manifest the lab applied).
- **Source hydrator** (beta since v3.5): Argo CD renders Helm or Kustomize sources and commits the plain
  manifests to a branch before syncing, so what is deployed is reviewable as plain YAML (the "rendered
  manifests" pattern).

## Hands-on

```bash
bash labs/13-gitops-argocd/run-e8.sh          # about 20 minutes, most of it the polling and retry measurements
KEEP=1 bash labs/13-gitops-argocd/run-e8.sh   # keep the cluster (kind-e8) and Gitea (localhost:3301)
```

Commands the lab ran:

```bash
kubectl apply -n argocd --server-side -f argocd-install.yaml;  kubectl apply --server-side -f flux-install.yaml
kubectl -n argocd get application web -o jsonpath='{.status.sync.status}/{.status.health.status}/{.status.sync.revision}'
kubectl -n argocd annotate application web argocd.argoproj.io/refresh=normal --overwrite
kubectl -n argocd patch application web --type merge -p '{"spec":{"syncPolicy":{"automated":{"selfHeal":true}}}}'
kubectl -n argocd get application web -o jsonpath='{.status.reconciledAt}'       # one value per comparison
curl -u USER:PASS -d '{"type":"gogs","config":{"url":"https://NODE:30443/api/webhook","content_type":"json"},"events":["push"],"active":true}' \
  -H 'Content-Type: application/json' http://localhost:3301/api/v1/repos/USER/platform/hooks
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
| A merged change takes minutes to deploy | Comparisons every 2 to 3 min (or more), and periodic ones read a 3 min revision cache | `reconciledAt` timeline; controller log `appResyncPeriod` | Git webhook to `/api/webhook`; Flux Receiver |
| The webhook is configured but nothing happens | The Git server refuses to call a private address (Gitea: `denied by egress policy`), or TLS or a secret mismatch | Git server's webhook log; no `Webhook handler started` in argocd-server | Allow the address on the Git server; check the URL, certificate and secret |
| A hotfix applied with `kubectl` disappears | `selfHeal` reverted it | App events `OperationStarted`; history | Commit the fix to Git |
| A hotfix applied with `kubectl` stays forever | No `selfHeal`, or a field Git does not declare | App OutOfSync, or Synced with the extra field | Turn on `selfHeal`; declare the field |
| Endless sync loop (OutOfSync, sync, OutOfSync) | A controller or webhook owns a field Git also sets (HPA replicas, injected sidecars) | Diff shows the same field flipping | `ignoreDifferences`, `RespectIgnoreDifferences`, or stop setting it in Git |
| Deleted manifest, resource still running | Prune off, or just enabled and no comparison since | `requiresPruning`; `Skipping auto-sync ... automated prune is disabled` | `prune: true`, then a refresh or sync |
| Release stuck "Running", then Failed | A PreSync hook fails; automated operations retry 5 times by default, then the commit is not retried | `operationState.retryCount`, `operation.retry`; `SyncError` condition; hook Job logs | Fix the hook and push a new commit; `SyncFail` hook or notification to alert |
| A whole service disappeared | An Application with `resources-finalizer.argocd.argoproj.io` was deleted | Audit log; the Application gone | Non-cascading delete for moves; protect with RBAC and projects |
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

- **"GitOps deploys within seconds of a merge."** Without a webhook a push took about 190 s in the final runs
  and up to 426 s in earlier ones; with one, 0.8 to 1.1 s.
- **"Argo CD reverts any manual change."** Only with `selfHeal`, and only fields Git sets: a hand-added
  annotation, label and env var all stayed, with the app Synced.
- **"Turning on prune cleans up at once."** It acts at the next comparison; nothing happened for 30 s
  until a refresh.
- **"A failed hook fails the release at once."** It blocked the rollout, then the automated operation
  retried 5 times (by default, with no retry configured) before ending Failed.
- **"Promotion means rebuilding for prod."** It was a one-line commit moving a digest between folders.
- **"Encrypted at rest in etcd means fine in Git."** A `Secret` manifest in Git is base64, i.e. plaintext.

## Interview section

### Say it out loud (about 60 seconds)

> GitOps means a controller in the cluster pulls desired state from Git and keeps reconciling, so CI never
> holds cluster credentials, every change is a reviewed commit and rollback is a revert. In a lab, Argo CD
> picked up a push only after minutes: comparisons run minutes apart and periodic ones read a
> three-minute cache of the branch's commit. A Git webhook made it seconds. Drift shows as OutOfSync at
> once, but only selfHeal reverts it, and only for fields Git sets: a hand-added label and env var
> survived. Prune is opt-in and acts at the next comparison. Waves and hooks order a sync; a failing
> PreSync migration blocked the new image, and the automated operation retried five times by default
> before failing. I promote by committing a digest into the next environment's folder, generated by an
> ApplicationSet. Flux does the same with separate controllers on an interval. Secrets go through External
> Secrets or SOPS, never plaintext in Git.

### Fundamental

**Q1. Push-based or pull-based deploys: what is the difference and why does it matter?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The security and operational model, not tool names.

**Strong answer.** In a push model the pipeline applies changes, so CI needs credentials that can change
the cluster, and nothing notices if someone changes the cluster afterwards. In a pull model a controller
in the cluster fetches desired state from Git and reconciles continuously, so credentials stay inside
the cluster, Git is the audit log, a revert is a rollback, and drift is detected: in a lab Argo CD marked
a hand-scaled Deployment OutOfSync at its first check. The cost is latency and another control plane:
without a webhook a push took 167 to 426 s across the lab's runs, with one 0.8 to 1.1 s, and debugging moves to controller
status and events.

**Follow-ups.** *Does pull remove the need for CI?* No; CI still builds, tests, signs and commits the
digest (E6). *Is GitOps only for Kubernetes?* The principles are general; the tooling is mostly
Kubernetes controllers (Crossplane extends it to cloud resources, E5).

</details>

**Q2. Someone fixed production with `kubectl edit`. What happens next under Argo CD?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Drift, self-heal and their limits.

**Strong answer.** It depends on two things. With automated sync but no `selfHeal`, the application goes
OutOfSync and the change stays until the next Git change is synced; in the lab a manual scale to 6 was
still there after 20 s. With `selfHeal`, Argo CD reverts it: the first self-heal at a revision is
immediate, later ones back off 2 s, 6 s, 18 s (0.1 to 0.2 s and 1.2 to 1.6 s in the lab). And only fields Git
sets count: a hand-added annotation, label and env var were neither drift nor reverted. So the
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
digest into the next overlay. In a lab, the dev commit changed only dev (prod synced that commit and kept
its image), and the promotion was a one-line diff in `envs/prod/kustomization.yaml`; prod synced at the
first check after a refresh. Gates
live in the pull request (required checks, approvals, a soak time), and rollback is a revert. I avoid a
branch per environment, because promotion becomes a merge and environments drift.

**Follow-ups.** *Who writes the commit?* CI or an image updater for dev; a person or a policy-driven bot
for prod. *How do you stop a hand edit to the generated Application?* The ApplicationSet owns it; in the
lab it reverted a path change at the first check. *Preview environments?* The Pull Request generator.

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
ApplicationSets or Kustomization trees, webhooks instead of short polling (the lab's push took
up to 426 s without one), `selfHeal` and `prune` on with `Prune=false` for stateful resources, waves and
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
| Argo CD polling (documentation, log, source) | resync 120 s + up to 60 s jitter; a full comparison only after a 2 min expiry; periodic comparisons use the repo server's 3 min revision cache |
| Push to sync (measured) | no webhook 189.3 to 189.7 s in the final runs (167 to 426 s over seven runs); Gitea webhook 0.8 to 1.1 s; webhook only refreshes |
| Drift (measured) | OutOfSync at the first check; without `selfHeal` it stays; with it reverted (first immediately, then 2, 6, 18 s backoff); fields Git does not set (annotation, label, env var) are ignored |
| Prune (measured) | off: orphan kept, `Skipping auto-sync ... automated prune is disabled`; turned on: acts at the next comparison (a refresh made it immediate) |
| Waves and hooks (measured) | PreSync hook, waves -1, 0, 1 two seconds apart, PostSync; failing PreSync blocked the rollout |
| Retry (measured, source) | automated operations get `retry.limit: 5` by default; then Failed and `will not retry` that commit |
| ApplicationSet (measured) | list generator per environment; promotion a one-line digest commit; hand edits to generated apps reverted |
| Flux (measured) | interval 1m: push 61.3 to 61.4 s, drift reverted 58.0 to 58.5 s on the interval; reconcile requests at the first check; `prune: true` uses the inventory |
| Helm (documentation) | Argo CD: `helm template`, hooks mapped; Flux: real releases, remediation, drift detection |
| Secrets (documentation) | SOPS (Flux decrypts), Sealed Secrets, External Secrets; Argo CD cautions against render-time injection |

## Self-check

<details markdown="1"><summary>1. Why did a push take minutes when the polling interval is two minutes plus jitter?</summary>

Comparisons ran minutes apart (a resync only compares when the last comparison is older than 2 minutes),
and a periodic comparison resolves the branch through the repo server's 3-minute revision cache, so the
first comparison after a push can still see the old commit (it did in three earlier runs; in the final two
the first one after the push found it at about 189 s). A webhook requests a refresh, which forces a
fresh resolution: 0.8 to 1.1 s.

</details>

<details markdown="1"><summary>2. A hand-added annotation, label and env var stayed, with selfHeal on and the app Synced. Why?</summary>

Argo CD's default diff compares the live object with what the Git manifests set. None of the three is in
Git, so there is no difference to report or revert. A change to a field Git sets (replicas) was OutOfSync
at once.

</details>

<details markdown="1"><summary>3. What happened to the ConfigMap removed from Git, and what removed it?</summary>

With prune off it stayed (OutOfSync, requires pruning); the controller skipped auto-sync because only a
deletion was left. Turning prune on takes effect at the next comparison, so nothing happened for 30 s; a
refresh triggered the comparison and automated sync deleted it.

</details>

<details markdown="1"><summary>4. What did the failing PreSync hook protect, and what did it not?</summary>

It stopped the sync before wave -1, so the new ConfigMap and image were never applied. It does not undo
anything the migration did before failing. The automated operation then retried 5 times (a default limit
the controller adds), ended Failed, and auto-sync refused to retry that commit.

</details>

<details markdown="1"><summary>5. How did Flux pick up a push, correct a manual scale and prune?</summary>

source-controller fetched Git on its 1-minute interval (or at once on a reconcile request);
kustomize-controller applied the revision by server-side apply at each reconcile, which restored the
scaled replicas at its next interval (58.0 to 58.5 s) or at once on a request, and deleted objects that left the
inventory because `prune: true`.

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
- Argo CD docs: architecture; projects; sync windows; Helm; application deletion; disaster recovery.
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/architecture/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/projects/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/sync_windows/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/helm/>,
  <https://argo-cd.readthedocs.io/en/stable/user-guide/app_deletion/>,
  <https://argo-cd.readthedocs.io/en/stable/operator-manual/disaster_recovery/>
- Argo CD v3.6.2 source: `controller/appcontroller.go` (comparison expiry, revision resolution on refresh,
  self-heal backoff, default retry for automated operations, "will not retry"); `util/webhook/webhook.go`.
  <https://github.com/argoproj/argo-cd/tree/v3.6.2/controller>, <https://github.com/argoproj/argo-cd/tree/v3.6.2/util/webhook>
- Argo CD v3.6.2 install manifest. <https://raw.githubusercontent.com/argoproj/argo-cd/v3.6.2/manifests/install.yaml>
- Argo CD Image Updater. <https://argocd-image-updater.readthedocs.io/en/stable/>; Kargo. <https://docs.kargo.io/>
- Flux docs: components; Kustomization; GitRepository; Receivers; SOPS guide; HelmRelease drift detection.
  <https://fluxcd.io/flux/components/>, <https://fluxcd.io/flux/components/kustomize/kustomizations/>,
  <https://fluxcd.io/flux/components/source/gitrepositories/>,
  <https://fluxcd.io/flux/components/notification/receivers/>, <https://fluxcd.io/flux/guides/mozilla-sops/>,
  <https://fluxcd.io/flux/components/helm/helmreleases/>
- Flux v2.10.1 release. <https://github.com/fluxcd/flux2/releases/tag/v2.10.1>
- Sealed Secrets. <https://github.com/bitnami-labs/sealed-secrets>; External Secrets Operator.
  <https://external-secrets.io/latest/>
