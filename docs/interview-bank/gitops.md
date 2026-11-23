# GitOps

Questions on pull-based delivery with Argo CD and Flux: reconciliation, drift, pruning, ordering,
promotion between environments, multi-cluster structure and secrets. Each entry has a spoken answer, a
follow-up chain and the weak answer to avoid. Entries are added with chapter E8.

---

### GO-01 Walk me through what happens between merging a change and it running in the cluster under Argo CD.

`DevOps, Platform · senior · reconciliation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Whether you know the moving parts and where the delay comes from.

**Strong spoken answer.** The merge lands in the config repository. Argo CD's application controller
reconciles each Application on a resync period (the FAQ gives 120 seconds plus up to 60 seconds of
jitter) and asks the repo server for the manifests at the target revision; the repo server resolves the
branch to a commit, clones, renders Kustomize or Helm and caches the result. The controller diffs the
rendered manifests against the live objects; if they differ the app is OutOfSync, and with automated sync
it applies them, in phases and waves, then tracks health. In a lab a push with nothing else took 385 to
404 seconds, because the repo server also caches the branch-to-commit resolution for 3 minutes; with the
refresh a Git webhook triggers, the same push synced in 0.1 to 0.2 seconds. So production setups use
webhooks to `/api/webhook` and keep polling as the fallback.

**Follow-up chain.**

1. *Does the webhook sync?* No, it triggers a refresh; automated sync policy decides whether to apply.
2. *Why not set the interval to 10 seconds?* Every application polls Git, so load and rate limits grow
   with the fleet, and the revision cache still applies.
3. *What is a hard refresh?* It also discards the cached manifests and re-renders.

**Weak answer and red flags.** "Argo CD watches Git." "It deploys instantly on merge."

**Chapter:** [E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md#reconciliation-how-fast-a-push-arrives-measured-argo-cd).

</details>

### GO-02 A resource was deleted from Git but is still running, and another hand edit keeps coming back. Explain both.

`DevOps, SRE · senior · drift, prune`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** selfHeal, prune and what counts as drift.

**Strong spoken answer.** Two separate switches. Prune is off by default: automated sync never deletes
resources unless `prune: true`. In a lab a ConfigMap removed from Git stayed, marked requiring pruning,
and the controller logged that it was skipping auto-sync because only pruning was left; enabling prune
did not clean it up within 30 seconds, and an explicit sync with prune deleted it. The edit that keeps
coming back is selfHeal: with it on, Argo CD re-syncs after a short backoff (the lab reverted a manual
scale in 0.1 to 1.6 seconds), so the fix must go into Git. And only fields Git declares are compared: a
hand-added annotation stayed and the app said Synced. If a controller legitimately owns a field Git also
sets, such as an HPA's replicas, use `ignoreDifferences` with `RespectIgnoreDifferences=true`, or stop
setting it in Git.

**Follow-up chain.**

1. *How do you protect a PersistentVolumeClaim from pruning?* `Prune=false` sync option on it.
2. *How does Flux handle the same cases?* `prune: true` on the Kustomization uses its inventory; drift is
   corrected by server-side apply at each reconcile (interval or request).

**Weak answer and red flags.** "Argo CD always keeps the cluster equal to Git." "Prune is dangerous, so
we leave it off" (without a plan for orphans).

**Chapter:** [E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md#pruning-a-resource-removed-from-git-measured-argo-cd).

</details>

### GO-03 How do you run a database migration before a new version rolls out under GitOps?

`DevOps, Platform · senior · waves, hooks`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Sync ordering and its limits.

**Strong spoken answer.** In Argo CD, a `PreSync` hook (a Job) runs the migration before anything else is
applied, and sync waves order the rest (lower waves first, 2 seconds apart by default; then kind and
name). In a lab the PreSync Job ran first, then waves -1, 0 and 1 two seconds apart, then a PostSync smoke
test. When the migration exited 1, nothing else was applied: the new image and ConfigMap stayed out. Two
caveats. The operation then sat in Running and retried, so I add a `SyncFail` hook or notification to
alert, and decide whether retries are wanted. And a hook cannot undo a half-applied migration, so the
migration must be backward compatible with the running version (expand and contract, E11) and safe to
rerun. With Flux, the equivalent is a Kustomization for the migration Job that the application's
Kustomization `dependsOn`, with health checks.

**Follow-up chain.**

1. *Where else can migrations run?* As an init container (runs per pod, races), in the application at
   start-up (lock), or in CI before the deploy commit; each has trade-offs.
2. *What deletes old hook Jobs?* The hook deletion policy; `BeforeHookCreation` is the default.

**Weak answer and red flags.** "Put the migration in the Deployment's command." "If the migration fails,
Argo CD rolls back the database."

**Chapter:** [E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md#sync-waves-and-hooks-measured-argo-cd).

</details>

### GO-04 Design the GitOps repository layout and tooling for many teams and 40 clusters.

`Platform · staff · architecture`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Structure, blast radius, promotion and tool choice.

**Strong spoken answer.** A config repository (or several, by domain) separate from application code,
with a folder per environment and Kustomize overlays or Helm values per cluster, one branch. ApplicationSets
generate Applications from that structure (Git or Cluster generators), so adding a cluster is adding a
folder or a label. CI builds once and commits digests to dev; promotion is a reviewed one-line commit
into the next folder (in a lab, a one-file diff promoted prod; hand edits to generated Applications were
reverted). Argo CD projects fence each team's repositories, namespaces and kinds; I shard Argo CD by
tier or region rather than one hub holding credentials to all 40 clusters, or run Flux per cluster for
platform add-ons. Webhooks, not short polling; selfHeal and prune on with exceptions for stateful
resources; External Secrets; notifications on OutOfSync, Degraded and stuck syncs; and Argo CD and Flux
upgraded through GitOps at pinned versions.

**Follow-up chain.**

1. *Branch per environment?* No: promotion becomes merging, and drift between branches hides in history.
2. *Preview environments per pull request?* The Pull Request generator, with a TTL.
3. *How do you see what will change before merging?* Render in CI and post the diff (or the source
   hydrator's rendered manifests) to the pull request.

**Weak answer and red flags.** "One Argo CD with cluster-admin everywhere." "Developers edit the prod
Application in the UI."

**Chapter:** [E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md#applicationset-and-promotion-by-commit-measured-argo-cd).

</details>
