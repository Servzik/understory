# Lab 17: Kueue

Part H's batch scheduling labs (H11, H12). Kueue v0.21.0 on a kind cluster whose GPUs are KWOK fake nodes, so the
queueing, admission and preemption decisions are real while nothing runs. No GPU is needed.

## Prerequisites

- Docker, kind v0.33.0 and kubectl; the node image `kindest/node:v1.37.0`.
- Internet access: the script downloads Kueue's release manifests (`v0.21.0`) and KWOK v0.8.0's manifests into
  `out/`, and the node pulls the Kueue image (`registry.k8s.io/kueue/kueue:v0.21.0`).
- bash and Python 3 on the host (standard library only).

## Part H11: Kueue in depth (`run-h11.sh`)

**Status: tested.** 12/12 checks on runs 1 and 2 of the final script on 2026-12-05, each on a fresh cluster. Earlier
runs found two races in the script, now fixed: Kueue admitted a Job in under a second, so reading `suspend` afterwards
missed the suspension (now read from a server-side dry run of the webhook), and a ClusterQueue's usage status lagged
the admission it reported (now waited for).

```bash
bash labs/17-kueue/run-h11.sh          # Docker, kind; about 6 minutes
KEEP=1 bash labs/17-kueue/run-h11.sh   # keep the kind cluster h11 afterwards
```

Setup: two KWOK nodes with 8 `nvidia.com/gpu` each, labelled `handbook.example/gpu-model: a100`; KWOK's
`pod-complete` stage is deleted so Job pods keep running; Kueue is installed from its release manifests with
`waitForPodsReady` enabled at a 40-second timeout. One ResourceFlavor `a100`; ClusterQueues `cq-a` and `cq-b` with 8
GPUs of nominal quota each in cohort `research`, `reclaimWithinCohort: Any`, `withinClusterQueue: LowerPriority`; a
LocalQueue `lq` in namespaces `team-a` and `team-b`; WorkloadPriorityClasses `low` (100) and `high` (1000).

What it does:

1. Submits a team-a Job of 4 pods × 2 GPUs; reads what Kueue's webhook does at creation, the admission, the pods' node
   selector and the queue's usage.
2. Submits a second team-a Job: borrowing from `cq-b`.
3. Submits a team-b Job: reclaim, with the Workload conditions of the preempted Job.
4. Deletes the team-b Job (re-admission), then submits a high-priority team-a Job: priority preemption.
5. Submits two Jobs of 8 pods × 2 GPUs, one per team, each needing all 16 GPUs.
6. Cordons one node (8 GPUs left, quota still 16) and submits one 16-GPU Job: admission, Pending pods, and eviction
   by `waitForPodsReady`.

Results go to `out/h11-<timestamp>/`. Cleanup: the script deletes the cluster unless `KEEP=1`; then
`kind delete cluster --name h11`.

## Part H12: Volcano, fair sharing and showback (`run-h12.sh`)

**Status: tested.** 8/8 checks on runs 1 and 2 of the final script on 2026-12-05, each on a fresh cluster (an earlier
run of the same script, with the cluster kept, also passed 8/8).

```bash
bash labs/17-kueue/run-h12.sh          # Docker, kind; about 7 minutes
KEEP=1 bash labs/17-kueue/run-h12.sh   # keep the kind cluster h12 afterwards
```

Setup: the same two KWOK nodes of 8 GPUs, with Volcano v1.16.1 (from its release-tagged installer YAML) and Kueue
v0.21.0 with fair sharing enabled in its configuration.

What it does:

1. Two VolcanoJobs of 8 tasks × 2 GPUs with `minAvailable: 8` in Volcano's default queue: which runs, and what the
   waiting one's PodGroup and pods look like.
2. A Kueue Cohort with a 16-GPU pool and ClusterQueues `cq-a`, `cq-b`, `cq-c` with no nominal GPU quota and
   fair-sharing weights 1, 1 and 2. Team a submits eight 2-GPU Jobs alone; then teams b and c submit eight each.
3. Samples each ClusterQueue's GPU usage every 5 seconds for about a minute (deleting four of team c's Jobs halfway)
   and integrates it into GPU-hours per team and idle, priced at H8's fetched $5.97 per GPU-hour.
