# Lab: GitOps with Argo CD and Flux

**Status: tested.** `run-e8.sh` (6 checks) passed 6/6 on its third run on 2026-11-23 (kind v0.33.0 with
`kindest/node:v1.37.0`, Argo CD v3.6.2, Flux v2.10.1, Gitea 28.4.0, Docker Desktop 29.9.3). Run 1 stopped
while Gitea was starting and run 2 failed two checks; what they taught is listed below.
**Time:** about 15 minutes to run (six of them waiting for Argo CD's polling), 45 minutes to read the
output and try the break-it exercises. **Teaches:** E8.

## Prerequisites

Docker, kind, kubectl, Git, curl and Python 3 (the handbook's `.venv` is used when present), and network
access to github.com, raw.githubusercontent.com, ghcr.io, quay.io, public.ecr.aws and Docker Hub for the
release manifests and images. No account is needed: Gitea runs locally with a throwaway user.

## Run it

```bash
bash labs/13-gitops-argocd/run-e8.sh
KEEP=1 bash labs/13-gitops-argocd/run-e8.sh   # keep the kind cluster e8 and Gitea on localhost:3301
```

The script creates a kind cluster `e8` and a Gitea container `e8-git` on kind's Docker network (pods reach
it as `http://e8-git:3000`), creates a user and a public repository `platform`, and installs Argo CD and
Flux from their release manifests (downloaded into the work folder `out/e8-DATE-TIME/` with their SHA-256
printed). It refuses to start if the cluster or the container exist, and removes both at the end. Timers
poll every 0.5 s.

| Section | What it does |
|---|---|
| 1. Reconciliation | An Application with automated sync for `apps/web`; a push with nothing else (polling); a push followed by the `argocd.argoproj.io/refresh` annotation a webhook would set |
| 2. Drift | A manual scale without and with `selfHeal`; an annotation Git does not declare |
| 3. Pruning | A ConfigMap removed from Git with prune off (and the controller's log for that minute), then prune on, then an explicit sync with prune |
| 4. Waves and hooks | A PreSync Job, waves -1, 0 and 1, a PostSync Job; then a commit whose PreSync Job fails |
| 5. ApplicationSet | A list generator for `dev` and `prod` (Kustomize overlays setting an image digest); a dev commit, a promotion commit, a hand edit to a generated Application |
| 6. Flux | A GitRepository and a Kustomization (interval 1m, `prune: true`); a push, a push with a reconcile request, a manual scale, a removed ConfigMap |

## Results (run 3)

| Section | Measured |
|---|---|
| 0. Setup | kind 15.6 to 17.5 s; Argo CD controllers ready 59.4 to 60.1 s after apply; Flux source and kustomize controllers 66.0 to 67.0 s; controller log `appResyncPeriod=2m0s, appHardResyncPeriod=0s, appResyncJitter=1m0s`; repo server `--revision-cache-expiration` default `3m0s`; self-heal backoff 2 s, factor 3, cap 300 s (runs 2 and 3) |
| 1. Reconciliation | first sync 14.0 to 14.2 s; a push with nothing else 385.1 s (404.3 s in run 2, 224 s in a probe); a push and a refresh 0.1 to 0.2 s, replicas ready 0.8 to 0.9 s later |
| 2. Drift | OutOfSync 0.1 s after a manual scale; still 6 replicas 20 s later without `selfHeal`; reverted 0.1 s after `selfHeal` was enabled and 1.5 to 1.6 s after a second scale; a hand-added annotation still there after 15 s, app Synced |
| 3. Pruning | 60 s after the ConfigMap left Git: still present, app OutOfSync, `ConfigMap/web-settings=OutOfSynctrue`; no automated sync attempts, one `Skipping auto-sync: need to prune extra resources only but automated prune is disabled`; with `prune: true` added, not deleted within 30 s; an explicit sync with prune deleted it in 0.1 s |
| 4. Waves and hooks | results in order `Namespace/ordered`, `Job/migrate` PreSync Succeeded, `ConfigMap/config`, `Deployment/api`, `Service/api`, `Job/smoke` PostSync Succeeded; created at :56, :07, :09, :11, :13; with the failing hook: `Job/migrate PreSync Failed`, image and ConfigMap unchanged, the operation `Running` with `retryCount 3` a minute later (stored `syncPolicy` without `retry`) |
| 5. ApplicationSet | `shop-dev` and `shop-prod` owned by `ApplicationSet/shop`; dev commit changed only dev (`73aaf090f3d8` to `a7dbc319b143`); promotion `envs/prod/kustomization.yaml | 2 +-`, prod synced 0.1 to 0.3 s after a refresh; a hand edit of `shop-prod`'s path reverted in 0.1 to 0.3 s |
| 6. Flux | applied 0.9 to 1.6 s after creation; a push with nothing else 56.5 to 62.5 s; with a reconcile request 0.1 to 0.2 s; a manual scale to 8 still there 3 s later, reverted 0.1 s after a reconcile request; a removed ConfigMap deleted 0.1 to 0.2 s after a request; inventory `fweb_web_apps_Deployment` |

What the earlier runs taught:

- **Run 1:** `curl --retry-connrefused` does not retry the HTTP errors Gitea returns while it starts; the
  script now uses `--retry-all-errors`.
- **Run 2:** two assumptions were wrong. Enabling `prune` on the automated policy was assumed to delete
  the orphaned ConfigMap; it did not within 120 s, so the script now records the controller's log for that
  minute and runs an explicit sync with prune. A failing PreSync hook was assumed to end the operation in
  `Failed`; it stayed `Running` and retried, so the script now waits for the failed hook, watches a minute,
  and records `retryCount` and the stored `syncPolicy`. The polling measurement (404 s) also came close to
  the 420 s timeout, now 600 s, and the script prints the repo server's revision-cache default to explain it.

## Break it

See the chapter's break-it exercises (E8 Hands-on): a shorter `timeout.reconciliation`, an HPA fighting
`selfHeal`, `Prune=false`, the Pull Request generator, and a plain `Secret` in Git history.

## What you should now be able to explain

- Why a push took minutes to arrive, and what a webhook changes.
- Which manual changes Argo CD reverts, which it reports, and which it never sees.
- Why an orphaned resource survives, and how pruning removes it.
- How waves and hooks order a sync, and what a failing PreSync hook protects.
- How an ApplicationSet and per-environment folders turn promotion into a commit.
- How Flux's controllers do the same jobs on an interval.
