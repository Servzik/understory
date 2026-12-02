# Lab: GitOps with Argo CD and Flux

**Status: tested.** `run-e8.sh` (6 checks) passed 6/6 on its ninth and tenth runs on 2026-11-23 (kind
v0.33.0 with `kindest/node:v1.37.0`, Argo CD v3.6.2, Flux v2.10.1, Gitea 28.4.0, Docker Desktop 29.9.3).
Runs 1 to 8 were of earlier versions; what they taught is listed below.
**Also:** E10 (`run-e10.sh`, 4 checks, 4/4 on its eighth and ninth runs on 2026-11-24; plain Git and a kind
cluster; about 8 minutes). See the E10 part below.
**Also:** E11 (`run-e11.sh`, 5 checks, 5/5 on its fifth and sixth runs on 2026-11-24; PostgreSQL 18.7 in Docker; about
4 minutes). See the E11 part below.
**Time:** about 20 minutes to run (most of it waiting for Argo CD's polling and for a failing sync's
retries), 45 minutes to read the output and try the break-it exercises. **Teaches:** E8, E10 and E11.

## Prerequisites

Docker, kind, kubectl, Git, curl and Python 3 (the handbook's `.venv` is used when present), and network
access to github.com, raw.githubusercontent.com, ghcr.io, quay.io, public.ecr.aws and Docker Hub for the
release manifests and images. No account is needed: Gitea runs locally with a throwaway user whose
password is random per run.

## Run it

```bash
bash labs/13-gitops-argocd/run-e8.sh
KEEP=1 bash labs/13-gitops-argocd/run-e8.sh   # keep the kind cluster e8 and Gitea on localhost:3301
```

The script creates a kind cluster `e8` and a Gitea container `e8-git` on kind's Docker network (pods reach
it as `http://e8-git:3000`; Gitea is allowed to send webhooks to the kind network's subnet), creates a user
and a public repository `platform`, and installs Argo CD and Flux from their release manifests
(downloaded into the work folder `out/e8-DATE-TIME/` with their SHA-256 printed). It refuses to start if
the cluster or the container exist, and removes both at the end. Timers poll every 0.5 s, so "0.1 s" means
seen at the first check.

| Section | What it does |
|---|---|
| 1. Reconciliation | An Application with automated sync for `apps/web`; a push with no webhook, recording every change of `status.reconciledAt`; then a Gitea webhook (Gogs format) to Argo CD's `/api/webhook` through a NodePort, and a second push |
| 2. Drift | A manual scale without and with `selfHeal`; an annotation, a label and an env var that Git does not set, added by hand with `selfHeal` on |
| 3. Pruning | A ConfigMap removed from Git with prune off (and the controller's log for that minute), then `prune: true`, 30 s of waiting, then a refresh |
| 4. Waves and hooks | A PreSync Job, waves -1, 0 and 1, a PostSync Job; then a commit whose PreSync Job fails, watched to the end of its retries, then a refresh |
| 5. ApplicationSet | A list generator for `dev` and `prod` (Kustomize overlays setting an image digest); a dev commit with both apps refreshed, a promotion commit, a checked hand patch to a generated Application |
| 6. Flux | A GitRepository and a Kustomization (interval 1m, `prune: true`); a push, a push with a reconcile request, a manual scale left to the interval, another with a request, a removed ConfigMap |

## Results (runs 9 and 10)

| Section | Measured |
|---|---|
| 0. Setup | kind 16.8 to 17.4 s; Argo CD controllers ready 67.2 to 80.5 s after apply; Flux source and kustomize controllers 59.1 to 60.1 s; controller log `appResyncPeriod=2m0s, appHardResyncPeriod=0s, appResyncJitter=1m0s`; repo server `--revision-cache-expiration` default `3m0s`; self-heal backoff 2 s, factor 3, cap 300 s |
| 1. Reconciliation | first sync 11.6 to 12.6 s; a push with no webhook 189.3 to 189.7 s, with comparisons (reconciledAt changes) at run 9: +0.2 s (old commit), +189.1 s (new commit); run 10: +0.3 s (old commit), +189.4 s (new commit); with the webhook, a push synced in 0.8 to 1.1 s (argocd-server: `Received push event repo: http://e8-git:3000/lab/platform, revision: main, touchedHead: true`) |
| 2. Drift | OutOfSync at the first check after a manual scale; still 6 replicas 20 s later without `selfHeal`; reverted 0.1 to 0.2 s after `selfHeal` was enabled and 1.2 to 1.6 s after a second scale; a hand-added annotation, label and env var all still there 15 s later, app Synced |
| 3. Pruning | 60 s after the ConfigMap left Git: still present, app OutOfSync, `ConfigMap/web-settings=OutOfSynctrue`; no automated sync attempts, `Skipping auto-sync: need to prune extra resources only but automated prune is disabled`; with `prune: true` added, not deleted within 30 s and `reconciledAt` unchanged; after a refresh, deleted in 0.2 s by an automated sync |
| 4. Waves and hooks | results in order `Namespace/ordered`, `Job/migrate` PreSync Succeeded, `ConfigMap/config`, `Deployment/api`, `Service/api`, `Job/smoke` PostSync Succeeded; created at :28 (migrate), then :39, :42, :44, :46 in run 9 (ConfigMap to Deployment to Service to PostSync Job 2 to 3 s apart); with the failing hook: `Job/migrate PreSync Failed`, image and ConfigMap unchanged; a minute later `Running`, `retryCount 3`, `operation.retry: {"limit": 5}` with no `retry` in `spec.syncPolicy`; then `Failed`, `retried 5 times`, a `SyncError` condition, about 6 minutes after it started; after a refresh `Skipping auto-sync: failed previous sync attempt to [<sha>] and will not retry for [<sha>]` |
| 5. ApplicationSet | `shop-dev` and `shop-prod` owned by `ApplicationSet/shop`; after the dev commit both refreshed, `shop-prod` synced that commit and kept `73aaf090f3d8` while dev moved to `a7dbc319b143`; promotion `envs/prod/kustomization.yaml | 2 +-`; a hand patch of `shop-prod`'s path (exit 0, returned `envs/dev`) put back at the first check, generation 17 to 20 and 18 to 22 |
| 6. Flux | applied 1.1 to 1.6 s after creation; a push with nothing else 61.3 to 61.4 s; with a reconcile request at the first check; a manual scale to 8 still there 3 s later, reverted after 58.0 to 58.5 s with no request, and a scale to 9 reverted at the first check after a request; a removed ConfigMap deleted at the first check after a request; inventory `fweb_web_apps_Deployment` |

What the earlier runs taught:

- **Run 1:** `curl --retry-connrefused` does not retry the HTTP errors Gitea returns while it starts; the
  script now uses `--retry-all-errors`.
- **Run 2:** two assumptions were wrong. Enabling `prune` on the automated policy was assumed to delete
  the orphaned ConfigMap at once, and a failing PreSync hook was assumed to end the operation in `Failed`;
  it stayed `Running` and retried. The polling measurement also came close to its timeout (now 600 s).
- **Run 3 passed (6/6) with an explicit sync for the prune step; then a review.** Its findings, now in the
  script or the chapter: the polling explanation was inferred, so the script records every comparison;
  the "webhook" was only the refresh annotation, so the script now configures a real Gitea webhook;
  enabling prune does not trigger a comparison (from the controller source), so the script waits 30 s and
  then refreshes instead of syncing; the retries come from a default `retry.limit: 5` the controller adds to
  automated operations, so the script watches to the final `Failed` and checks that the commit is not
  retried; the drift probe now adds a label and an env var too; the ApplicationSet revert checks that the
  patch applied (generation) and refreshes `shop-prod` after the dev commit; the Flux drift test waits for
  the interval; the PASS thresholds for polling (over 100 s) and Flux (over 30 s) were tightened.
- **Run 4:** Gitea 28 refused the webhook (`denied by egress policy: e8-control-plane(172.18.0.2) needs an
  explicit IP allow entry (non-public address)`) although `ALLOWED_HOST_LIST` was `*`, so the push was never
  delivered and the drift check that followed failed; the script now allows the kind network's IPv4 subnet.
- **Runs 5 to 8:** runs 5 and 7 passed 6/6; runs 6 and 8 failed the webhook step (and so the drift step
  after it). Run 6 left no Gitea log; run 8's showed `dial tcp 172.18.0.2:30443: connect: connection
  refused`: the push came about two seconds after the NodePort Service was created, before kube-proxy had
  opened the port, and the delivery was not retried within the 60 s the script waited. Run 6 was probably the
  same. The script now
  waits for `argocd-server` to be ready and for the NodePort to answer from the Gitea container before it
  creates the webhook, and records Gitea's webhook log. A webhook that fails once is simply lost, which is
  why polling stays on as the fallback.

## Break it

See the chapter's break-it exercises (E8 Hands-on): a shorter `timeout.reconciliation`, an HPA fighting
`selfHeal`, `Prune=false`, the Pull Request generator, and a plain `Secret` in Git history.

## What you should now be able to explain

- Why a push took minutes to arrive without a webhook, and what the webhook changes.
- Which manual changes Argo CD reverts, which it reports, and which it never sees.
- Why an orphaned resource survives, and when pruning removes it.
- How waves and hooks order a sync, what a failing PreSync hook protects, and how the retries end.
- How an ApplicationSet and per-environment folders turn promotion into a commit.
- How Flux's controllers do the same jobs on an interval.

## Part E10: merge skew, feature flags, rollouts and DORA metrics (`run-e10.sh`, runs 8 and 9)

```bash
bash labs/13-gitops-argocd/run-e10.sh       # about 8 minutes; KEEP=1 keeps the kind cluster e10
```

Plain Git and Python for sections 1 and 4; a kind cluster `e10` for sections 2 and 3, where the app is a
busybox `httpd` with a CGI script from a ConfigMap (`MODE=ok`, `fail` for HTTP 500, `unready` for a
missing `/ready.html`, which the readiness probe checks unless the script points it elsewhere) and a
`client` pod calls it about five times a second, logging the time to the second from its own clock. Any
answer that is not a normal reply counts as an error.

| Section | Measured (runs 8 and 9) |
|---|---|
| 1. Merge skew | branch A (rename `price` to `gross_price`) and branch B (new caller of `price`) both CI exit 0; merged A then B, `git merge` exit 0 and 0 with no conflicts; main CI exit 1 `AttributeError: module 'pricing' has no attribute 'price'`; simulated queue (one temporary branch of main-with-A plus B): exit 1, B rejected |
| 2. Feature flags | the three pods read `on` from the mounted file at +1.4 s, +60.3 s, +73.1 s in run 8; +0.7 s, +76.2 s, +82.2 s in run 9; the last `off` answer through the Service at +72 to +82 s; six answers `file-flag=on env-flag=off`, still `env-flag=off` 30 s later; after `kubectl rollout restart` (1.6 to 1.8 s) `env-flag=on` |
| 3. Rollouts | defaults 600 / 10 / 25%/25% (`progressDeadlineSeconds`, `revisionHistoryLimit`, `maxSurge`/`maxUnavailable`); a) v2 never ready with `maxUnavailable: 0`: `ProgressDeadlineExceeded` after 29.4 to 31.3 s, `kubectl rollout status` exit 1, spec still v2, 204 to 214 requests and 0 errors, undo 0.2 s; a2) `maxUnavailable: 1`: three `0/1` and three `1/1` pods, 2 ready replicas, 155 to 156 requests and 0 errors; b) v3 ready (static probe) but failing: complete 1.7 to 1.8 s, undo after a fixed 5 s in 1.8 s, 63 to 64 requests and 34 to 37 errors from +1 s to +8 to +9 s; b2) the same v3 with the probe on `/cgi-bin/app`: stalled, 156 to 161 requests and 0 errors; c) v3 then v4 over it: v4 1.7 to 1.8 s, 63 requests and 33 to 34 errors; revisions `1 5 9 10 11 12`, ReplicaSets `1=v1 5=v2 9=v3 10=v1 11=v3 12=v4`; d) `revisionHistoryLimit: 0`: one ReplicaSet, `error: no rollout history found for deployment "nohist"` |
| 4. DORA (synthetic history) | 12 planned and 2 unplanned deploys over 5.6 days, failures 4 and 9: honest 2.5 deploys/day, lead time 4.0 h, change fail 14%, rework 14%, recovery 2.0 h (mean of two, from the fix tags); deploys counted three times 6.8/day, 5%, 5%; lead time from merge 1.0 h; failure 4 relabelled 7% fail, rework still 14%, recovery 1.0 h |

What the earlier runs taught:

- **Run 1:** `python -I` (isolated mode) leaves the script's own folder off the import path, so the tests
  could not import the module; busybox `date` has no `%N`, so the client's timestamps were unparseable;
  Python on Windows wrote the history plan with CRLF, so every deploy looked failed.
- **Run 2:** the CR fix itself was mangled into an empty `tr -d ''` (fixed with the octal `'\015'`); the
  traffic windows now use the client pod's own clock.
- **Run 3:** "six answers in a row said on" passed while one pod still served the old flag, because answers
  through the Service can all come from updated pods; the script now reads the file in each pod.
- **Runs 4 and 5 passed; then a review.** Its findings, now in the script: the "default" 600 s deadline
  was the script's own value (the defaults now come from a Deployment that sets none of the fields); the
  zero errors in the stalled rollout were credited to `maxUnavailable: 0` without varying it (a
  `maxUnavailable: 1` case added); the ready-but-failing version passed because the probe checked a static
  file (a case with the probe on the app endpoint added); the "roll forward" started from a good state (now
  v4 is applied over the broken v3); errors were counted only by the text "500" or "error" (now anything
  that is not a normal reply); DORA recovery was an input written into the tags (now computed from
  unplanned fix-deploy tags, which also gives rework rate). Runs 6 and 7 passed with these.
- **Run 7, then a fix:** the defaults Deployment still carried the script's `strategy` line, so its
  `maxSurge`/`maxUnavailable` were not defaults; the line is now removed for that Deployment.

## Part E11: schema migrations on PostgreSQL (`run-e11.sh`, runs 5 and 6)

```bash
bash labs/13-gitops-argocd/run-e11.sh       # about 4 minutes; KEEP=1 keeps the e11-pg container
```

One `postgres:18.7` container `e11-pg` (database and user `lab`) with an `orders` table of 2,000,000 rows.
Concurrent sessions are separate `psql` processes; timings are psql's `\timing`. Section 4 starts from a
clean table (earlier columns, constraints and indexes dropped, `VACUUM FULL`).

| Section | Measured (runs 5 and 6) |
|---|---|
| 1. Lock queueing | a 12 s transaction, then `ALTER TABLE ... ADD COLUMN`, then three readers: without a guard the `ALTER` waited 10,907 to 10,979 ms; the snapshot showed the `ALTER` blocked by the transaction and all three reads blocked by the `ALTER` (`pg_blocking_pids`); slowest read 9,787 to 9,849 ms. With `lock_timeout = '2s'`: the same queue, then `ERROR: canceling statement due to lock timeout`; slowest read 855 to 977 ms; later reads at most 0.4 to 0.9 ms with the transaction still open |
| 2. ALTER forms | constant default 1.9 ms, `NOT NULL DEFAULT 0` 1.9 to 2.0 ms, `DEFAULT now()` 1.8 to 2.0 ms, all same file; `clock_timestamp()` default 1,080 to 1,081 ms and `TYPE bigint` 1,288 to 1,322 ms, table and primary-key index rewritten; `CHECK` 109 to 110 ms; `NOT VALID` 0.9 to 1.9 ms; `VALIDATE` 65 to 66 ms; `SET NOT NULL` 70 to 72 ms without and 1.8 to 1.9 ms with a validated CHECK; PostgreSQL 18 `NOT NULL ... NOT VALID` 0.8 to 2.1 ms then `VALIDATE` 72 to 74 ms, column then `NOT NULL`; locks: `ADD COLUMN`, `NOT VALID` and `DROP COLUMN` `AccessExclusiveLock`, `VALIDATE` `ShareUpdateExclusiveLock`, a foreign key `ShareRowExclusiveLock` on both tables |
| 3. Indexes | plain 1,075 to 1,089 ms, inserts slowest 994 to 1,045 ms (median 1.5 to 1.6); concurrent 1,297 to 1,394 ms, inserts slowest 4 ms (median 1.5 to 2.0); `cannot run inside a transaction block`; failed unique build left `valid=false ready=false` |
| 4. Rename | direct rename: v1 54 to 60 errors of 120; expand with v1 running (450 statements, 0 errors): column, insert-and-update trigger, 41 id-range batches in 27 to 28 s, 921 MB of WAL, dead tuples about 2.00 million, table 173 MB to 404 MB; v1 and v2 together 0 errors each, 40 updates visible each way, 0 rows differing; contract `DROP COLUMN` 2.1 to 2.2 ms, then v1 120 errors of 120 |
| 5. Transactional DDL | `ERROR: division by zero`; no table and no column left |

What the earlier runs taught:

- **Run 1** passed (5/5) with a single reading session, which showed one queued read; the script then ran
  three readers and took the snapshot 0.6 s after they started. **Runs 2 and 3** passed with that.
- **Then a review.** Its findings, now in the script: the sync trigger copied only on INSERT (an UPDATE
  through one column left the other stale), so it now copies whichever column changed and the apps also
  update; the backfill loop parsed a command tag that `psql -q` suppresses, so it ran a full `count(*)`
  after every batch (now id-range batches, about half the time); section 4 inherited indexes and columns
  from earlier sections (now dropped first); the guarded case's reads still queued (now shown, with
  `pg_blocking_pids` and a check that later reads were fast with the transaction open); "an invalid index
  is still maintained" was documentation (now `indisready` is read: false here). Added: PostgreSQL 18
  `NOT NULL ... NOT VALID`, `NOT NULL` and `now()` defaults, foreign-key and `DROP COLUMN` locks, WAL and
  dead tuples of the backfill, the app running during the expand step.
- **Run 4:** a value set inside a `{ } | tee` block was lost in the subshell; it now goes through a file.

## Part E9: canary and blue/green with Argo Rollouts (`run-e9.sh`)

**Status: tested.** Runs 2 and 3 passed on 2026-12-03 (run 1 had the same rollout results but read the users'
figures before the load finished; fixed).

```bash
bash labs/13-gitops-argocd/run-e9.sh   # about 6 minutes; KEEP=1 keeps cluster e9
```

Argo Rollouts v1.10.2 (release manifest applied server-side: its CRDs are too large for client-side apply) on kind
cluster `e9`. `e9/flaky.py` serves a version and an error rate from the environment; `e9/check.py` is the analysis
Job (200 requests, fail above 2%); `e9/rollouts.yaml` holds the AnalysisTemplate, a canary Rollout `web` (5 replicas;
20%, analysis, 60%, 10 s pause) and a blue/green Rollout `bg` (3 replicas, pre-promotion analysis), and a Fortio pod
that plays the users. The script sends a good and a bad version through each strategy and reports the decision,
its time and the users' errors.
