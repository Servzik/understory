# Lab: Graceful shutdown and the kubelet

**Status: tested.** Part C8 (`run-c8.sh`, 9 checks) ran end to end on 2026-11-18 with every check passing
on its second run, and again on a fourth run after review fixes that added controls and removed two
checks that could fail on correct behaviour (a two-node kind cluster with `kindest/node:v1.37.0` on Docker Desktop 29.9.3;
`busybox:1.37` and `registry.k8s.io/pause:3.10` pulled by the node). The first run failed one check on a
Windows path for the configuration dump, since fixed. Part C10 (`run-c10.sh`, 7 checks) is described
below; its results are recorded there.
**Time:** about 7 (C8) and 15 (C10) minutes to run, 45 minutes each to read and try the break-it
exercises.
**Teaches:** C8, C10.

## Prerequisites

Docker, `kind` and `kubectl`; Python 3 for one step (the handbook's `.venv` is used when present). The
C8 script creates the kind cluster `c8` (one control plane, one worker), the C10 script `c10` (one control
plane, two workers, using kind's `local-path` storage); both delete it at the end; set `KEEP_CLUSTER=1`
to keep it.

## Part C8: the kubelet

```bash
bash labs/09-graceful-shutdown/run-c8.sh
```

`c8-kind.yaml` creates the cluster. Every test pod runs on the worker. Containers log events with the
node's `/proc/uptime` (busybox `date` has no sub-second format) into the hostPath `/tmp/c8`, so the
timeline survives the pod; the script reads it with `docker exec`. The node's kubelet is stopped with
`systemctl stop kubelet` inside the node container, and static pods are written to
`/etc/kubernetes/manifests` there. Results (two runs):

| Section | Measured |
|---|---|
| 1. Delete | `deletionTimestamp` = request + 10 s; endpoint `{"ready":false,"serving":true,"terminating":true}` during preStop; preStop +0.2 s, SIGTERM +3.3 s (after the 3 s hook), SIGKILL within 1 s of `deletionTimestamp` (exit 137; both whole seconds), object gone +10.6 s |
| 2. preStop overrun | grace 5 s, hook 15 s: SIGTERM +5.2 to 5.4 s while the hook ran, then `FailedPreStopHook`, no hook end; gone +7.7 to 8.3 s (including API latency) |
| 3. PID 1 | `sh -c 'sleep 3600; :'` and bare `sleep 3600`: full 6 s grace, exit 137; shell with `trap "exit 0" TERM`: 0.7 s, exit 0; control, the same `sleep` with `shareProcessNamespace` (pause is PID 1): 0.7 s, exit 143 |
| 4. Probes (60 s) | 2 s exec liveness with 1 s timeout: 4 restarts of a healthy container; 20 s starter with liveness only: 4 restarts; with a startup probe: 0; readiness failure: endpoint not ready, 0 restarts |
| 5. Sidecars | init, sidecar start, app start 3.5 s later (after the sidecar's startup probe); on delete the sidecar's preStop at once, app SIGTERM, app exit (3 s), then sidecar SIGTERM; a Job with a sidecar Succeeded, sidecar exit 0 |
| 6. Static pods | mirror pod after 0.4 s, owner Node, `config.source: file`; deleting the mirror: new uid, same container; file removed: pod gone in 0.5 to 2 s |
| 7. Kubelet | `/configz`: static pod path, lease 40 s, `evictionHard` disk signals at `0%` (kind), `shutdownGracePeriod: 0s`; Lease renewed 10.2 to 10.3 s apart (between two observed renewals); feature gates from `kubernetes_feature_enabled`: `ContainerStopSignals`, `EventedPLEG`, `ReduceDefaultCrashLoopBackOffDecay` alpha and off, `KubeletCrashLoopBackOffMax` and `GracefulNodeShutdown` beta and on; PLEG relist every 1.00 s, 1.5 to 1.6 ms each |
| 8. Kubelet stopped | `Ready=Unknown` after 46.5 to 52.5 s, `unreachable` NoSchedule and NoExecute taints; pod Running, Ready False, container still running; after restart Ready in 0.5 s, taints gone in 1.1 to 5.8 s, no restart |
| 9. Eviction | 40 MiB into an `emptyDir` with a 20 MiB limit: both pods evicted; killed pod `Failed/Evicted` (137); pod that exited 0 on SIGTERM `Succeeded` with no reason; `kubelet_evictions{eviction_signal="ephemeralpodfs.limit"} 2`; neither pod got a `DisruptionTarget` condition |

First-run lessons kept in the script: Windows Python cannot open Git Bash `/tmp` paths, so the
configuration file is passed through `cygpath -w`; the NotReady window is 40 to 62 s because the last
Lease renewal can be up to 10 s before the kubelet stops. Review lessons: `finishedAt` and
`deletionTimestamp` are whole seconds, so the check allows 1 s; a fixed 12 s sleep between two Lease reads
could include two renewals, so the script now waits for two observed changes; every wait has a timeout.

Break it further: the built-in `sleep` preStop action; a probe-level `terminationGracePeriodSeconds`; two
sidecars, one slow to start; the kubelet stopped for six minutes.

## Part C10: workloads and rollouts

```bash
bash labs/09-graceful-shutdown/run-c10.sh
```

Files: `c10-kind.yaml` (the cluster); `c10-web.yaml` (a busybox web server that starts listening 4 s
after its container starts and exits at once on SIGTERM, four replicas on the workers, a Service, and a
load-generator pod); `c10-db.yaml` (a three-replica StatefulSet with a headless Service and one volume
each; `MODE=crash` breaks it). The script creates the Jobs, DaemonSet and PDB itself. Results:

| Section | Measured |
|---|---|
| 1. Deploy under load | 45 s of requests, one new connection each, during `rollout restart`: no readiness probe 43 to 47 failed (38 in a probe run); readiness probe 4 to 5 (3 in probes); readiness + `preStop` sleep 3 s: 0 in three of four lab runs, 1 in one (0 in two probe runs), so the check allows 1 |
| 2. Strategy | 4 replicas, sampled until `rollout status` returned (50 to 200 samples): most non-terminating pods / fewest ready: 1/0 → 5/4; 0/1 → 4/3; 25%/25% → 5/3; 2/2 → 6/2; including terminating pods 6, 6, 7, 9 |
| 3. Stuck rollout | bad image: one pod `ImagePullBackOff`, `ProgressDeadlineExceeded` after 21 s with `progressDeadlineSeconds: 20`, 0 failed requests meanwhile, `rollout undo` restored it |
| 4. StatefulSet | pods created 6 s apart, each when the previous was Ready; Parallel: same second; `db-1` deleted: same name, same volume content, DNS = pod IP; crash update stopped at `db-2`; 60 s after the revert `db-2` still on the bad revision; fixed by deleting it |
| 5. Jobs | indexed: indexes 0 to 2, hostnames `indexed-0` to `indexed-2`, deleted 30 s after completion by its TTL; `backoffLimit: 2`: 3 pods at +0, +10, +30 s, `BackoffLimitExceeded`; `FailJob` on exit 42: one pod, reason `PodFailurePolicy` |
| 6. DaemonSet | 2 pods (workers only); tolerations for not-ready and unreachable (`NoExecute`, `tolerationSeconds` printed empty), pressure and unschedulable; `matchFields` affinity per node |
| 7. PDB and drain | `minAvailable: 4` of 4: drain refused 8 times (4 per pod) until its 20 s timeout, eviction API 429; `maxUnavailable: 1`: drain finished in 9 to 11 s; the StatefulSet (no PDB) at 1 of 3 ready right after, one pod Pending on its `local-path` volume's node affinity, one not recreated (OrderedReady), until uncordon |

Lessons kept in the script: a `grep` for one configuration's line also matched another's; an indexed
Job's pod hostname is exactly `NAME-INDEX`; a StatefulSet revision hash contains a hyphen; the load pod
is pinned to the worker that is not drained, because `kubectl drain` refuses pods with no controller (a
run failed when it landed on the drained node); the rollout sampler runs until `rollout status` returns
and also counts terminating pods; the Deployment's ready count is awaited with `kubectl wait`. The C10
part passed 7/7 on its fourth run, after the review fixes.

Break it further: `START_DELAY` 20 with the probe; `minReadySeconds: 10`; a StatefulSet `partition`; a
`podFailurePolicy` `Ignore` rule on `DisruptionTarget` during a drain.

## Teardown

Nothing to do: the script deletes the kind cluster (unless `KEEP_CLUSTER=1`; then
`kind delete cluster --name c8` or `c10`).

## What you should now be able to explain

- The termination timeline, and why the grace period includes the preStop hook.
- Why PID 1 ignores SIGTERM unless it handles it.
- Which probe restarts, which removes traffic, and how liveness causes outages.
- The start and stop order of native sidecars.
- How the node Lease and the node lifecycle controller decide NotReady, and why pods keep running.
- Why an evicted pod may not say "Evicted".
- What each piece of a zero-error rollout fixes, and why a StatefulSet does not repair itself after a revert.
- What a PodDisruptionBudget limits, and how it blocks or paces a drain.
