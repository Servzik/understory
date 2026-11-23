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
resyncs each Application every 120 seconds plus up to 60 seconds of jitter (the FAQ), runs a full
comparison when the last one is older than the 2-minute expiry, and asks the repo server for the
manifests at the target revision; the repo server resolves the branch to a commit (through a 3-minute
revision cache for periodic comparisons), clones, renders Kustomize or Helm and caches the result. The
controller diffs the rendered manifests against the live objects; if they differ the app is OutOfSync,
and with automated sync it applies them, in phases and waves, then tracks health. In a lab a push with no
webhook took about 190 seconds in the final runs and up to 426 in earlier ones, where the first comparison
after the push still saw the old commit. With a Gitea webhook to `/api/webhook`, the next push synced in 0.8 to 1.1 seconds. So
production setups use webhooks and keep polling as the fallback.

**Follow-up chain.**

1. *Does the webhook sync?* No, it requests a refresh, which also forces a fresh branch resolution;
   automated sync policy decides whether to apply.
2. *The webhook is configured but nothing happens?* Check the Git server's delivery log: Gitea refused to
   call the cluster's private address until it was allowed explicitly.
3. *Why not set the interval to 10 seconds?* Every application polls Git, so load and rate limits grow
   with the fleet, and the revision cache still applies.
4. *What is a hard refresh?* It also discards the cached manifests and re-renders.

**Weak answer and red flags.** "Argo CD watches Git." "It deploys instantly on merge."

**Chapter:** [E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md#reconciliation-how-fast-a-push-arrives-measured-argo-cd).

</details>

### GO-02 A resource was deleted from Git but is still running, and another hand edit keeps coming back. Explain both.

`DevOps, SRE · senior · drift, prune`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** selfHeal, prune and what counts as drift.

**Strong spoken answer.** Two separate switches. Prune is off by default: automated sync never deletes
resources unless `prune: true`. In a lab a ConfigMap removed from Git stayed, marked requiring pruning,
and the controller logged that it was skipping auto-sync because only pruning was left. Enabling prune takes
effect at the next comparison, not at once: nothing happened for 30 seconds, and after a refresh automated
sync deleted it. The edit that keeps coming back is selfHeal: with it on, Argo CD re-syncs, the first time
immediately and then with a 2, 6, 18 second backoff (the lab reverted manual scales in 0.1 to 0.2 and 1.2 to 1.6
seconds), so the fix must go into Git. And only fields Git sets are compared: a hand-added annotation,
label and env var all stayed, with selfHeal on and the app Synced. If a controller legitimately owns a field Git also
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
caveats. The automated operation then retried: in v3.6.2 the controller gives automated syncs a default
retry limit of 5 when none is configured, so it sat in Running for about six minutes, ended Failed, and
auto-sync then refused to retry that commit. I add a `SyncFail` hook or notification to alert, and
configure `retry` explicitly. And a hook cannot undo a half-applied migration, so the migration must be
backward compatible with the running version (expand and contract, E11) and safe to rerun. With Flux, the
equivalent is a Kustomization for the migration Job that the application's Kustomization `dependsOn`,
with health checks; because a Job's pod template is immutable, it needs `force: true` or a new Job name
per release.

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
2. *Preview environments per pull request?* The Pull Request generator; the Application goes away when the
   pull request closes or stops matching.
3. *How do you see what will change before merging?* Render in CI and post the diff (or the source
   hydrator's rendered manifests) to the pull request.

**Weak answer and red flags.** "One Argo CD with cluster-admin everywhere." "Developers edit the prod
Application in the UI."

**Chapter:** [E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md#applicationset-and-promotion-by-commit-measured-argo-cd).

</details>
