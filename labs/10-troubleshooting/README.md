# Lab: Troubleshooting a broken cluster

**Status: tested.** `run-c27.sh` (16 checks) passed 16/16 on its eleventh and twelfth runs on
2026-11-20 (a two-node kind cluster with `kindest/node:v1.37.0` on Docker Desktop 29.9.3; `busybox:1.37`,
`curlimages/curl:8.17.0` and the Gateway API `echo-basic:v0.1.0` image pulled by the nodes). Runs 1 to 10
were of earlier versions; what they taught is listed below.
**Time:** about 12 minutes to run, an hour to read the output and try the break-it exercises.
**Teaches:** C27.

## Prerequisites

Docker, `kind` and `kubectl`. The script creates the kind cluster `c27` (one control plane, one worker,
from `c27-kind.yaml`), works in namespace `ts`, and deletes the cluster at the end; set `KEEP_CLUSTER=1`
to keep it. It stops and starts the worker's kubelet with `systemctl` inside the node container, and it
creates a `ValidatingWebhookConfiguration` and an `APIService` that point at Services that do not exist,
both removed before it ends.

## Run it

```bash
bash labs/10-troubleshooting/run-c27.sh
```

Each section breaks one thing, prints what the first commands show, checks the signature, applies the
fix and checks it. Test pods use a 1 s grace period so deletions are quick; section 11 also uses the
default 30 s.

## Results (runs 11 and 12)

| Section | Measured |
|---|---|
| 1. Pending, CPU | 64-CPU request on 32-CPU nodes: `Unschedulable: 0/2 nodes are available: 1 Insufficient cpu, 1 node(s) had untolerated taint(s). preemption: ... Preemption is not helpful`; a 100m request ran |
| 2. Pending, PVC | class `fast-ssd` missing: PVC `Pending`, event `ProvisioningFailed storageclass.storage.k8s.io "fast-ssd" not found`; pod `unbound immediate PersistentVolumeClaims`; PVC and pod recreated with `standard`: Bound, Running |
| 3. ImagePullBackOff | `ErrImagePull` then `ImagePullBackOff`; the first `Failed` event: `rpc error: code = NotFound ... docker.io/library/busybox:1.37-doesnotexist: not found` |
| 4. Crash loop | exit 3; 4 restarts after 93 to 94 s, 5 after 181 to 182 s; 60 samples over 88 s: state `terminated:Error`, STATUS `Error`, `logs --previous` failing and plain `logs` working, in all 60 of both runs |
| 4b. Missing binary | `RunContainerError`; lastState `StartError`, exit 128, message `exec: "/bin/does-not-exist": stat /bin/does-not-exist: no such file or directory`; logs empty |
| 4c. Init container | `0/1 Init:Error`; app container `waiting:PodInitializing`; the message only in `logs -c wait-db` |
| 5. OOMKilled | 32Mi limit: lastState `OOMKilled`, exit 137; 20 STATUS samples: `OOMKilled` x19, `Running` x1 |
| 6. Config error | `CreateContainerConfigError`, event `Error: configmap "app-config" not found`; creating it started the same pod (same UID) |
| 7. No endpoints | selector `app: wbe`: one EndpointSlice, no endpoints; curl exit 7 in 0.65 to 0.66 ms; fixed selector: 200 |
| 8. Readiness | probe on port 3999: new pod `0/1 Running`, `Readiness probe failed: ... connect: connection refused`; old pods answered 30 of 30 requests; `ProgressDeadlineExceeded` (deadline 30 s); `rollout undo` fixed it |
| 9. DNS down | CoreDNS at 0: busybox `nslookup`: `write to '10.96.0.10': Connection refused`; curl (Alpine 3.22) by name: exit 6 after 4.77 s with `-m 60`, exit 28 at 5.0 s with `-m 5`; by ClusterIP: 200 |
| 10. NotReady | kubelet stopped: `NotReady` after 44 to 53 s, `NodeStatusUnknown: Kubelet stopped posting node status.`, `unreachable` `NoSchedule` and `NoExecute` taints; pods `1/1 Running`, both `echo` containers still running, pods' Ready `False`, endpoints not ready, Service refused (exit 7) from the control-plane node; kubelet started: Ready, untainted, 200 |
| 11. Finalizer | grace 1 s: STATUS `Error`, phase `Failed`, `deletionTimestamp` and finalizer set; grace 30 s: `Terminating`, phase `Running` at 8 s, `Error`, exit 137 at 31 s; finalizers removed: both gone |
| 12. Webhook | `failurePolicy: Fail`, Service missing: `failed calling webhook "policy.example.com": ... service "policy" not found` in 111 to 112 ms; `default` namespace unaffected; `Ignore` let writes through |
| 13. Namespace | an unavailable `APIService` (`ServiceNotFound`): namespace `Terminating`, `NamespaceDeletionDiscoveryFailure` naming `c27.example.com/v1beta1`; APIService deleted: namespace gone 10 to 11 s later |

## What the earlier runs taught

- **Runs 1 to 4:** several checks assumed output that the cluster did not produce. The crash-looping
  pod's STATUS read `Error`, not `CrashLoopBackOff`. `--previous` failed. curl's resolver timed out
  where exit 6 was expected. A finalizer-held pod showed `Error`, not `Terminating`. kubectl's own
  "command terminated" text leaked into the curl output. A probe on port 3001 hit a port the echo
  server does listen on (HTTP 400), so it moved to 3999. These became measurements.
- **Runs 5 to 7 and the review:**
  - the one-second sampling showed STATUS and `--previous` follow the container state (runs 6, 8 and 9
    caught `waiting:CrashLoopBackOff` in 16 to 18 of 60 samples; `--previous` worked in exactly those);
  - busybox `nslookup` once timed out instead of reporting a refusal;
  - OOM STATUS depended on timing;
  - several checks could not fail.

  A review added the UID check, the 30-request readiness check with a progress deadline, the 30 s grace
  comparison, the missing-binary, init-container and namespace sections, and turned silent wait timeouts
  into failures.
- **Run 8:** right after the EndpointSlice marked the NotReady node's pods not ready, one curl still got
  200 (the client node's kube-proxy had not synced), so the check now waits for the refusal.
- **Run 9:** one-second polling never saw the brief `waiting:CrashLoopBackOff` state in 180 s, so the
  wait now counts restarts.
- Also: verify that each edit landed before starting a run, since a failed `sed` let one pair of runs
  start on the old script. And never edit a script while a background run of it is executing, because
  bash reads the file as it goes.

## Break it further

1. `spec.restartPolicy: Never` on the crashing pod: what do STATUS, `logs` and `logs --previous` show?
2. Fail readiness on every replica: what does the client get, and how fast?
3. A webhook whose pod sleeps past `timeoutSeconds`: how long does a write take with `Fail` and `Ignore`?
4. Taint the worker `NoExecute`: how is it different from the NotReady case?
5. A 10 Mi memory limit on CoreDNS: what do clients see first?

## Teardown

Nothing to do: the script deletes the cluster (unless `KEEP_CLUSTER=1`; then
`kind delete cluster --name c27`).

## What you should now be able to explain

- The first three commands for each symptom, and what each rules out.
- Why STATUS can read `Error` for a crash-looping pod and `Running` for an OOM-killed one, and which field to read instead.
- When `kubectl logs` and when `kubectl logs --previous` returns the crash.
- What exit codes 1, 128, 137 and 143 mean, and what `StartError` says.
- How a selector typo, a readiness failure and a NotReady node each empty a Service's endpoints.
- How to split DNS from the application with one pair of requests.
- Why a deleted pod or namespace stays, and what to check before removing a finalizer.
- How a webhook outage blocks writes, how far, and how to unblock it safely.
