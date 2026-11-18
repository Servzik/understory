# C8 Kubelet, pod lifecycle, probes, graceful shutdown

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [C2](02-runtimes.md) (CRI, the shim, the pause sandbox), [C7](07-controllers.md)
(the kubelet is a controller for one node), [B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race)
(the endpoint-removal race).

**Progress**

- [ ] I can describe the kubelet's sync loop, PLEG and the sources it takes pods from
- [ ] I can say exactly what happens, with timings, between `kubectl delete pod` and SIGKILL
- [ ] I can choose between startup, liveness and readiness probes and explain how liveness causes outages
- [ ] I can explain native sidecar ordering, static pods, node heartbeats and eviction
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

The kubelet is where Kubernetes meets the machine. Every restart loop, every pod stuck in `Terminating`,
every "it worked until we added a liveness probe", every 30-second shutdown and every node that goes
`NotReady` is kubelet behaviour. Its rules are precise and mostly undocumented in one place: when the
grace period starts, what PID 1 does with SIGTERM, which probe restarts and which only removes traffic,
in which order sidecars stop, how long a node can be silent. Interviewers ask about them because getting
them wrong causes outages that look random.

## Mental model

The kubelet is a controller whose desired state is "the pods bound to this node" and whose actual state
is "the containers the runtime reports":

```text
 sources: API server (pods with spec.nodeName = this node), static pod files, (an HTTP URL)
     │ config updates
     ▼
 syncLoop ◀── PLEG: relist the runtime every second, turn container changes into pod events
     │    ◀── probe results (startup, liveness, readiness workers per container)
     │    ◀── periodic sync and housekeeping ticks
     ▼
 one pod worker per pod: SyncPod (sandbox, volumes, init containers, sidecars, containers)
                         or SyncTerminatingPod (preStop, stop containers within the grace period)
     ▼
 CRI (containerd) ─▶ shim ─▶ runc            status ─▶ API server (pod status, node status, node Lease)
```

Three consequences follow. The kubelet acts on its own view: if the API server is unreachable, running
pods keep running. Container changes are noticed by polling (PLEG, the pod lifecycle event generator,
relists about once a second), so reactions to a crashed container take up to a second plus the time to
act. And everything about a pod's end is decided on the node: the API server only records that the pod
should go and by when.

## How it actually works

### A pod's life: phases and conditions

`status.phase` is a summary: `Pending` (accepted, not all containers started), `Running` (bound, at
least one container running or restarting), `Succeeded` or `Failed` (all containers terminated, for
good) and `Unknown` (the pod's state could not be obtained; rarely seen, since an unreachable node's pods
keep their last phase and only their `Ready` condition turns False, as the lab measured). The detail is in **conditions**:
`PodScheduled`, `PodReadyToStartContainers` (the sandbox and network exist), `Initialized` (init
containers done), `ContainersReady` and `Ready` (what Services use, which readiness gates can extend).

Start-up order in one pod: sandbox (pause container, network), then **init containers** one at a time,
each to completion, then the app containers. **Native sidecars** are init containers with
`restartPolicy: Always`: the kubelet starts them in init order, waits for each to start (or pass its
startup probe), and then moves on without waiting for them to exit. In the lab the init container ran (163.50 s of node
uptime), the sidecar started (164.91), and the app started only at 168.46, after the sidecar's startup
probe passed (the sidecar creates its marker file 3 s after starting); the pod's status showed the
sidecar `started=true ready=true` and running. (An earlier run without the startup probe started the
app 60 ms after the sidecar, which by itself proves no waiting.)

### What `kubectl delete pod` does

1. The API server sets `metadata.deletionTimestamp` and `deletionGracePeriodSeconds`. The timestamp is
   the API server's estimate of the **deadline** (request time plus grace), not the time of the
   request: with a 10 s grace period the lab's pod got `deletionTimestamp 13:34:05Z`, and its
   container's `finishedAt` fell within a second of it (both are whole seconds). The kubelet does not
   read the timestamp: it applies `deletionGracePeriodSeconds` from the moment it starts terminating
   (+0.2 s here), so the real kill comes slightly later.
2. Two chains start in parallel ([B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race)
   is the full story). The EndpointSlice controller marks the endpoint terminating: 1.5 s after the
   delete, the lab read `{"ready":false,"serving":true,"terminating":true}`. `serving` reports that
   readiness still passes (readiness probes keep running during termination; liveness and startup probes
   stop). kube-proxy sends new connections to serving-but-terminating endpoints only as a fallback when
   a Service has no ready endpoints at all; connections already established are not affected by
   endpoint state either way.
3. The kubelet sees the pod's deletion and runs the **preStop** hook (+0.19 s in the lab).
4. When the hook returns, the kubelet sends **SIGTERM** to PID 1 of each container (+3.35 s, after a
   3 s hook).
5. At the deadline, any container still running gets **SIGKILL** (exit code 137 = 128 + 9). The lab's
   container trapped SIGTERM without exiting and was killed at about +10 s; the event said only
   "Stopping container main". The stop signal is the image's `STOPSIGNAL` if it sets one; SIGTERM is the
   fallback. A per-container `lifecycle.stopSignal` field exists behind the `ContainerStopSignals` feature
   gate, which the lab's 1.37 kubelet reported as alpha and off.
6. When every container is gone, the kubelet tells the API server, which removes the object (+10.6 s).

**The grace period covers the hook.** The kubelet subtracts the hook's run time (in whole seconds) from
the grace period and gives the container the rest between the stop signal and SIGKILL, but **never less
than 2 s**, per container. With a 5 s grace period and a preStop hook that sleeps 15 s, SIGTERM arrived at
+5.2 s while the hook was still running, the hook then failed (no `preStop-end` line; a
`FailedPreStopHook` event), and the pod was gone from the API at +7.7 s (+8.3 s in a second run, both
including API latency), consistent with that 2 s minimum. The same minimum applies to a hook that ends
with less than 2 s left and to pods with a 1 s grace period. Size `terminationGracePeriodSeconds` as
preStop wait plus the longest request you want to finish, plus margin. The preStop hook also runs when
the kubelet restarts a container after a failed liveness or startup probe, not only on deletion.

`kubectl delete --grace-period=0 --force` removes the API object at once without waiting for the
kubelet. It does not make the node kill faster: when the kubelet notices, it terminates the pod with the
pod's own grace period (a zero grace from the API is treated as unset), preStop included. While a node
is partitioned nothing stops the containers at all; the kubelet's housekeeping kills the orphaned pod
when it reconnects. For a StatefulSet pod that means a replacement with the same identity can start
while the old one still runs.

### PID 1 and signals

The runtime signals PID 1 of the container, and Linux treats a PID namespace's init specially: a
signal sent from the same or an ancestor namespace is delivered only if init has installed a handler for
it, with two exceptions, SIGKILL and SIGSTOP sent from an ancestor namespace (that is why the runtime's
SIGKILL from the host always works). Faults such as SIGSEGV still kill it. So a process that relies on
the default action of SIGTERM does not die as PID 1. Measured, with a 6 s grace period:

| PID 1 | SIGTERM handling | Delete took | Exit code |
|---|---|---|---|
| `sh -c 'sleep 3600; :'` | shell is PID 1 with no handler, so SIGTERM is dropped (and a shell would not forward it to the child anyway) | 6.3 to 6.6 s | 137 |
| `sleep 3600` (no shell) | no handler; default action not applied to PID 1 | 6.4 to 6.7 s | 137 |
| `sh -c 'trap "exit 0" TERM; ...'` | handler exits | 0.7 s | 0 |
| `sleep 3600` with `shareProcessNamespace: true` (control) | `pause` is PID 1, so `sleep` is an ordinary process and the default action kills it | 0.7 s | 143 |

The control row rules out "busybox `sleep` ignores SIGTERM": the same binary died at once when it was
not PID 1. The fixes: handle SIGTERM in the application, and drain before exiting (the JVM runs shutdown
hooks on SIGTERM; a Go program exits with status 2 without draining unless it uses `signal.Notify`; Node
as PID 1 does not exit at all unless the code registers `process.on('SIGTERM')`); `exec` the application
from entrypoint scripts so it is PID 1; or run a small init (`tini`, `dumb-init`) as PID 1 that forwards
signals and reaps zombies. "Every pod takes exactly the
grace period to stop" is the signature of ignored SIGTERM.

### Probes

| Probe | On failure | Use it for |
|---|---|---|
| **startup** | after `failureThreshold × periodSeconds`, restart the container; liveness and readiness wait until it succeeds | slow or variable start-up |
| **liveness** | restart the container (kill with its grace period, then start again, with back-off) | a process that is stuck and cannot recover by itself |
| **readiness** | remove the pod from Service endpoints; no restart | temporary inability to serve (warming up, overloaded, dependency down) |

Each probe can be `exec`, `httpGet`, `tcpSocket` or `grpc`, with `initialDelaySeconds`,
`periodSeconds`, `timeoutSeconds`, `successThreshold` and `failureThreshold`. Restarts back off
exponentially, by default from 10 s, doubling, capped at 5 minutes and reset after 10 minutes of running,
which shows as `CrashLoopBackOff`. The lab's 1.37 kubelet reported `ReduceDefaultCrashLoopBackOffDecay`
(a faster default) as alpha and off, and `KubeletCrashLoopBackOffMax` as beta and on, which lets a node's
kubelet configuration lower the 5-minute cap.

Measured over 60 s (identical counts in two runs):

- A liveness probe that takes 2 s with `timeoutSeconds: 1` failed every time ("command timed out:
  "sleep 2" timed out after 1s") and restarted a perfectly healthy container **4 times**. A slow
  dependency, a GC pause or CPU throttling ([C9](index.md)) does this to real services, and because
  every replica sees the same slowness, liveness restarts them all at once.
- A container that needs 20 s to start, with liveness alone (3 s period, 3 failures), was killed before
  it was ever up: **4 restarts**. The same container with a startup probe (allowing 60 s): **0**.
- A failing readiness probe set the pod `ready=false` and its endpoint
  `{"ready":false,"serving":false}`, with **0 restarts**.

Rules that follow: liveness should check only what a restart fixes (the process itself, not its
database), with generous timeouts and thresholds; readiness reflects ability to serve; startup covers
the slow start, so liveness can stay strict afterwards.

### Native sidecars on the way out

On deletion the kubelet stops regular containers first and sidecars after them (several sidecars stop
in reverse init order, per the documentation; the lab has one). Measured: delete at 901.41 s; the app
got SIGTERM at 901.71, took 3 s to exit (904.71); only then did the sidecar get SIGTERM (904.87), and it
exited 2 s later. That is what makes a proxy sidecar safe: it keeps serving the app's last requests.
Both share the pod's single grace period. One trap: a sidecar's **preStop hook runs at once**, in
parallel with the app's shutdown; only its stop signal waits. Measured in a third run, with a preStop on the sidecar: delete at 169.79 s,
sidecar preStop 170.03, app SIGTERM 170.07, app exit 173.08, sidecar SIGTERM 173.17. A proxy preStop
that sleeps or drains therefore does not run after the app. A Job whose pod has a
sidecar completes when its regular container finishes: the lab's Job reported 1 succeeded, the pod
`Succeeded`, the sidecar terminated with exit 0. Before native sidecars, a sidecar as a regular container
kept Jobs running forever.

### Static pods

The kubelet also reads pod manifests from `staticPodPath` (`/etc/kubernetes/manifests` here, where
kubeadm puts the control plane). For each, it runs the pod itself and creates a **mirror pod** in the API
so you can see it. In the lab the mirror pod `static-web-c8-worker` appeared 0.4 s after the file was
written (`fileCheckFrequency` is 20 s, but the file source also watches the directory), owned by the Node, annotated `kubernetes.io/config.source: file` and
`kubernetes.io/config.mirror`. `kubectl delete` on the mirror pod only replaced the API object (new
uid, same container ID); removing the file stopped the pod within 0.5 to 2 s. Static pods are not managed by any
controller, their spec cannot refer to other API objects (ServiceAccounts, ConfigMaps, Secrets and so
on), they cannot have ephemeral containers, and they are how a kubeadm control plane bootstraps
itself (C7's lab stopped the controller manager by moving its manifest).

### Node heartbeats and NotReady

The kubelet proves it is alive in two ways: it renews its **Lease** in `kube-node-lease`
(`leaseDurationSeconds: 40`, renewed every 10 s; measured 10.2 to 10.3 s apart), and it updates the Node's
status when something changes (`nodeStatusUpdateFrequency: 10s`) or at least every
`nodeStatusReportFrequency` (5 minutes). The node lifecycle controller in the controller manager marks a
node `Unknown` when neither has happened for the node monitor grace period (50 s), then taints it
`node.kubernetes.io/unreachable` with `NoSchedule` and `NoExecute`.

Measured, by stopping the worker's kubelet: `Ready=Unknown` with reason `NodeStatusUnknown` after
46.5 to 52.5 s in three runs (the last renewal can be up to 10 s before the stop), both taints added,
and the pod on it shown `Running` but `Ready False`, with its 300 s toleration for `unreachable`. Its
container **kept running** on the node: nothing stops containers when the control plane loses contact.
When the kubelet started again the node was `Ready` within 0.4 to 0.5 s and the taints were gone 1.1
to 5.8 s after the start; the pod had not restarted. Had it stayed down, the taint eviction would have
marked the pod for deletion after 300 s ([C6](06-scheduler.md#taints-and-tolerations)); with the kubelet
unreachable the pod would then sit in `Terminating`, a ReplicaSet would replace it, and a StatefulSet
would not until the object is really gone (the out-of-service taint or a force delete). When many nodes
fail at once the node lifecycle controller slows or stops these evictions: `--node-eviction-rate`,
`--secondary-node-eviction-rate` and `--unhealthy-zone-threshold` (0.55 by default) exist so a network
partition does not evict a whole zone.

### Eviction

The kubelet evicts pods to protect the node, in two ways:

- **Limit-based**: a pod exceeding its own `ephemeral-storage` limit (container writable layers, logs
  and `emptyDir`) is evicted. Measured: two pods writing 40 MiB into an `emptyDir` with a 20 MiB limit
  were evicted ("Pod ephemeral local storage usage exceeds the total limit of containers 20Mi"), and
  `kubelet_evictions{eviction_signal="ephemeralpodfs.limit"}` counted 2.
- **Node pressure**: when a signal crosses a threshold (`memory.available`, `nodefs.available`,
  `nodefs.inodesFree`, `imagefs.available`, `imagefs.inodesFree`, `pid.available`, and `containerfs.*`
  with a split image filesystem), the node gets a pressure condition and taint, and the kubelet ranks
  pods for eviction by, in order: whether their usage exceeds their requests, their priority, and then
  their usage relative to their requests ([C9](index.md) covers QoS). Such evictions add a
  `DisruptionTarget` condition with reason `TerminationByKubelet`. Upstream defaults on Linux are
  `memory.available<100Mi`, `nodefs.available<10%`, `nodefs.inodesFree<5%`, `imagefs.available<15%` and,
  in recent releases, `imagefs.inodesFree<5%`. Hard thresholds evict without waiting; soft thresholds
  wait for their own grace period and honour a maximum pod grace period. kind overrides these: its
  kubelet's `/configz` showed `evictionHard` with only the three disk signals, all at `0%`, and no
  `memory.available` key, so neither disk nor memory hard eviction is active, and image garbage
  collection is at 100%. Do not test pressure eviction on kind and expect production behaviour.

One surprise from the lab: the evicted pod whose container exited 0 on SIGTERM ended `phase=Succeeded`
with no `reason`, while the one that was killed ended `Failed` with reason `Evicted` (exit 137). The
eviction sets `Failed`/`Evicted`, but once the pod is terminal the kubelet recomputes the phase from the
containers' exit codes (all 0 gives `Succeeded`, even with `restartPolicy: Always`) and keeps the reason
only if the phase did not change. Neither pod had a `DisruptionTarget` condition: limit-based evictions
do not add one, only node-pressure evictions do. To count evictions use `kubelet_evictions` (it resets
when the kubelet restarts) or events (kept for about an hour), and `DisruptionTarget` for pressure
evictions; `reason=Evicted` alone undercounts. (Both lab pods had a 2 s grace period, so the run cannot
tell the 2 s minimum from the pod's own grace.)

**Graceful node shutdown** (`shutdownGracePeriod`, `shutdownGracePeriodCriticalPods`) lets the kubelet
delay a machine shutdown through systemd inhibitor locks and terminate pods first. It is off when the
period is 0, as in kind (`shutdownGracePeriod: 0s`); without it a node reboot kills pods without their
grace period.

### The kubelet's own configuration

`kubectl get --raw /api/v1/nodes/NODE/proxy/configz` returns the running configuration. On the lab's
worker: `staticPodPath /etc/kubernetes/manifests`, `fileCheckFrequency 20s`, `syncFrequency 1m0s`,
`nodeStatusUpdateFrequency 10s`, `nodeStatusReportFrequency 5m0s`, `nodeLeaseDurationSeconds 40`,
`maxPods 110`, `cgroupDriver systemd`. Its `/metrics` (same proxy path) showed a mean PLEG relist interval
of 1.00 s and a mean relist duration of 1.5 to 1.6 ms. When no relist has completed successfully for 3
minutes (slow, or failing calls to the runtime), the kubelet reports `PLEG is not healthy` and the node
`NotReady`, usually because the runtime is overloaded or hung. An evented PLEG, driven by CRI container
events with a 300 s fallback relist, exists behind the `EventedPLEG` feature gate, which the lab's 1.37 kubelet reported as alpha and off. The same
`kubernetes_feature_enabled` metric on `/metrics` is the quickest way to check any gate's stage on a
node; graduated gates such as `SidecarContainers` are no longer listed.

## Hands-on

```bash
bash labs/09-graceful-shutdown/run-c8.sh                  # about 7 minutes; a two-node kind cluster
KEEP_CLUSTER=1 bash labs/09-graceful-shutdown/run-c8.sh   # keep cluster c8 to explore
```

Commands to know:

```bash
kubectl get pod POD -o jsonpath='{.metadata.deletionTimestamp} {.metadata.deletionGracePeriodSeconds}'
kubectl get pod POD -o jsonpath='{.status.containerStatuses[*].lastState.terminated}'   # exit code, reason
kubectl describe pod POD | sed -n '/Events/,$p'          # Unhealthy, Killing, BackOff, FailedPreStopHook
kubectl get --raw /api/v1/nodes/NODE/proxy/configz      # the kubelet's running configuration
kubectl get --raw /api/v1/nodes/NODE/proxy/metrics | grep -E '^kubelet_(pleg|evictions|running)'
kubectl -n kube-node-lease get lease NODE -o jsonpath='{.spec.renewTime}'
journalctl -u kubelet -f                                  # on the node
```

Break-it exercises (predict first; the [lab page](../labs/graceful-shutdown.md) lists the files):

1. Give `term` a `preStop` of `sleep: {seconds: 3}` (the built-in sleep action) instead of the exec hook.
   Does anything change in the timeline?
2. Set `livenessProbe.terminationGracePeriodSeconds: 1` on a pod with a 30 s grace period and make
   liveness fail. How long does each restart take?
3. Put the sidecar after a second, slow-starting sidecar with a startup probe. When does the app start?
4. Stop the kubelet for 6 minutes. What happens to `victim`, and to its container on the node?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Every pod takes exactly the grace period to stop | PID 1 ignores SIGTERM (shell without `exec`, no handler) | Exit code 137 on every shutdown; `kubectl delete` takes the full period | Handle SIGTERM, `exec` the app, or use `tini` |
| 502s during deploys | Container exits before endpoints are removed everywhere | See B6 and TS-01 | preStop wait; drain on SIGTERM |
| All replicas restart together under load | Liveness probe times out when the service is slow | `Unhealthy ... timed out`, `Killing ... failed liveness probe` on all pods at once | Liveness checks the process only; longer timeouts; readiness for load |
| Slow starters in `CrashLoopBackOff` | Liveness fails before start-up completes | Restarts with exit 137 and no app error | Startup probe |
| `FailedPreStopHook`, abrupt kills | preStop longer than the grace period | Event; requests cut at the deadline | Raise `terminationGracePeriodSeconds` |
| Pod stuck `Terminating` | Node unreachable, kubelet down, or a finalizer ([C7](07-controllers.md#finalizers)) | Node condition; `metadata.finalizers` | Fix the node; force delete only when the node is known dead |
| Node `NotReady`, pods still running there | Kubelet stopped or cut off; PLEG unhealthy | Lease `renewTime` frozen; `PLEG is not healthy` in the kubelet log | Restart kubelet or runtime; check disk and runtime load |
| Pods `Evicted` | Ephemeral-storage limit, or node pressure | Event message names the signal; `kubelet_evictions` | Set requests and limits; log rotation; bigger disks |

## Trade-offs and alternatives

- **Liveness probe or none.** A liveness probe helps only for deadlocks the process cannot detect itself;
  for most stateless services a readiness probe plus crash-on-fatal-error is safer. Default: readiness
  always, startup for slow starts, liveness only with a specific failure in mind.
- **preStop sleep or application drain.** The sleep handles the endpoint race without code; a drain on
  SIGTERM handles in-flight requests. You need both for zero-error deploys.
- **Long grace periods.** Safer drains, slower rollouts and node drains. Default: preStop wait plus the
  p99.9 request time plus margin, not a round 300 s.
- **Native sidecars or regular containers.** Native sidecars give ordering and Job completion; use them
  for proxies and log shippers wherever the cluster supports them.

## Production concerns

- **Node drains** honour PodDisruptionBudgets and grace periods; a pod with a 1-hour grace period blocks
  a drain for an hour.
- **Graceful node shutdown** must be configured, or reboots and spot reclaims kill pods abruptly.
- **Disk**: container logs (`containerLogMaxSize`), `emptyDir` and image layers share node disk; set
  ephemeral-storage requests so the scheduler accounts for them.
- **Kubelet health**: alert on node Lease age, PLEG relist duration
  (`kubelet_pleg_relist_duration_seconds`), `kubelet_evictions`, and restarts per pod.
- **Probe load**: exec probes fork a process in the container on every period; on dense nodes thousands
  of them cost real CPU. HTTP or gRPC probes are cheaper.

## Common misconceptions

- **"`deletionTimestamp` is when the delete was requested."** It is the API server's estimate of the deadline.
- **"SIGTERM kills a process by default."** Not as PID 1 in a container without a handler.
- **"A force delete kills the pod faster."** It only removes the API object; the node uses the pod's grace period.
- **"A liveness probe makes the service more reliable."** It can restart every replica at once.
- **"A NotReady node's pods are dead."** Their containers usually keep running.
- **"Evicted pods always show reason Evicted."** Not if the container exited 0 (measured on 1.37.0).

## Interview section

### Say it out loud (about 60 seconds)

> The kubelet watches pods bound to its node and static manifests, and reconciles them through the
> container runtime; PLEG relists containers every second to notice changes. When a pod is deleted, the
> API server sets deletionTimestamp to now plus the grace period; the kubelet runs preStop, then sends
> SIGTERM to each PID 1, and SIGKILLs at the deadline, with a 2 s extension if preStop overran. In a lab,
> a shell or a plain sleep as PID 1 ignored SIGTERM and took the whole grace period. Startup probes cover
> slow starts, readiness removes traffic, liveness restarts: a liveness probe slower than its timeout
> restarted a healthy container four times in a minute. Sidecars start before and stop after the app.
> The node Lease is renewed every 10 s; after about 50 s of silence the node goes Unknown and gets
> NoExecute taints, while its containers keep running.

### Fundamental

**Q1. What exactly happens when you run `kubectl delete pod`?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the termination sequence, with the parallel chains.

**Strong answer.** The API server sets `deletionTimestamp` to now plus the grace period (30 s by default)
and returns. In parallel, the EndpointSlice controller marks the endpoint terminating (ready false) so
proxies and load balancers stop sending new traffic, and the kubelet starts terminating the pod: it runs
the preStop hook, then sends SIGTERM to PID 1 of every container, regular containers first and sidecars
after them, and at the deadline SIGKILLs whatever is left. When all
containers are gone the kubelet reports it and the API server deletes the object. Every container gets
at least 2 s between its stop signal and SIGKILL. In a lab, a 3 s
preStop ran 0.2 s after the delete, SIGTERM came at 3.35 s and the kill at the deadline, exit
137 within a second of the deadline. The two chains are not ordered, which is why a preStop wait is
needed.

**Follow-ups.** *What does `--force --grace-period=0` do?* Deletes the object without waiting for the
kubelet; dangerous for StatefulSets. *Why 137?* 128 plus signal 9.

**Weak answer:** "It sends SIGKILL to the container."

</details>

**Q2. Liveness, readiness and startup probes: what does each do on failure, and how do you choose?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** probe semantics, and knowing that liveness is dangerous.

**Strong answer.** Readiness failing removes the pod from Service endpoints and never restarts it; it is
for "cannot serve right now". Liveness failing restarts the container; it is for a stuck process that a
restart fixes. Startup holds off the other two until it succeeds, for slow starts. Choose readiness for
every serving pod, startup when start-up time varies, and liveness only for a failure mode you can name,
checking only the process itself, with timeouts well above normal latency. In a lab, a liveness probe
slower than its 1 s timeout restarted a healthy container four times in a minute, liveness alone killed
a 20 s starter four times while a startup probe let it start, and a failing readiness probe removed the
endpoint with no restart.

**Follow-ups.** *Should liveness check the database?* No: every replica would restart when the database
blips. *What is CrashLoopBackOff?* Restart back-off, from 10 s to 5 minutes.

**Weak answer:** "Liveness and readiness are the same, just use the same endpoint."

</details>

### Senior

**Q3. Every pod in a service takes exactly 30 seconds to terminate. Why, and what do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** PID 1 and signal handling.

**Strong answer.** The containers ignore SIGTERM and are SIGKILLed at the 30 s deadline; exit code 137 on
every shutdown confirms it. Usually PID 1 is a shell entrypoint that started the app as a child and does
not forward signals, or the app has no SIGTERM handler: as PID 1 in its namespace, a signal with no
handler is dropped (only SIGKILL and SIGSTOP from the host get through), so even a bare process does not
die. In a lab, `sh -c 'sleep 3600; :'` and a
plain `sleep 3600` as PID 1 both took the full 6 s grace period and exited 137, while a shell that
trapped TERM exited in 0.7 s with 0, and the same `sleep` with `pause` as PID 1 died at once (143). Fix: `exec` the app from the script, handle SIGTERM with a drain in
the app, or run `tini` as PID 1. Then check whether in-flight requests survive.

**Follow-ups.** *Why does it matter if they die anyway?* Requests in flight are cut at SIGKILL, rollouts
and drains are slow, and cleanup code never runs.

**Weak answer:** "Lower the grace period to 5 seconds."

</details>

**Q4. A node goes NotReady. Walk through what happens, and what happens to its pods.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** heartbeats, the node lifecycle controller, taints and the gap between control plane and node.

**Strong answer.** The kubelet renews its Lease every 10 s (40 s duration) and posts status. When the
node lifecycle controller sees neither for the grace period (50 s), it sets the Ready condition to
Unknown and adds `unreachable` taints with `NoSchedule` and `NoExecute`. Pods are marked not Ready, so
they leave endpoints, but their containers keep running on the node: the control plane cannot stop them.
After their toleration (300 s by default) the taint eviction marks them for deletion; they stay
`Terminating` while the kubelet is unreachable. ReplicaSets create replacements elsewhere; StatefulSets
wait until the old pod is really gone. The old containers may still be running if the node is
partitioned rather than dead, which matters for anything that must not run twice, and zone-wide
failures slow or stop evictions (`--unhealthy-zone-threshold`). In a lab, stopping the kubelet gave
Unknown after 46.5 s, both taints, the pod Running but not Ready, its container still running, and on
recovery the node Ready in half a second, taints gone within 6 s, no restart.

**Follow-ups.** *How do you stop a partitioned node from running duplicates?* Fencing at the
infrastructure level, or the out-of-service taint once you know it is down. *What is PLEG unhealthy?*
Relisting containers takes over 3 minutes; the kubelet reports NotReady itself.

**Weak answer:** "The pods are rescheduled immediately."

</details>

### Staff

**Q5. Design the shutdown and health-checking standards for every service on your platform.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning kubelet mechanics into defaults that prevent incidents.

**Strong answer.** Every serving container: a readiness probe on a cheap local endpoint; a startup probe
when start-up exceeds a few seconds; a liveness probe only by exception, never checking dependencies,
with a timeout several times p99 latency. Shutdown: a preStop wait (the built-in `sleep` action) long
enough for endpoint removal to propagate through kube-proxy, gateways and cloud load balancers; the app
stops accepting, drains in-flight requests and closes keep-alives on SIGTERM; PID 1 is the app or a
signal-forwarding init; `terminationGracePeriodSeconds` covers the wait plus the drain. Proxies and log
shippers as native sidecars so they outlive the app. Graceful node shutdown configured on every node
pool, PDBs on every replicated service, ephemeral-storage requests and limits. Enforce it with admission
policy (C4) and verify it with a deploy-under-load test in CI that counts errors during a rollout.

**Follow-ups.** *How do you prove it works?* Measure errors during a rolling restart and a node drain
under load. *What about long-lived connections?* Connection draining with `GOAWAY` or `Connection:
close`, and a grace period sized for them.

**Weak answer:** "Use the default probes from the Helm chart."

</details>

More entries: [interview bank, Kubernetes internals](../interview-bank/kubernetes-internals.md) and
[troubleshooting scenarios](../interview-bank/troubleshooting-scenarios.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Delete (measured) | `deletionTimestamp` = request + grace (the API's deadline estimate); preStop at +0.2 s; SIGTERM after preStop; SIGKILL within 1 s of it, exit 137 |
| preStop overrun (measured) | grace 5 s, hook 15 s: SIGTERM at 5.2 s, `FailedPreStopHook`, gone at 7.7 to 8.3 s (at least 2 s between stop signal and SIGKILL, per container) |
| PID 1 (measured) | shell without trap and bare `sleep`: full grace, 137; trap: 0.7 s, 0; `sleep` not PID 1 (control): 143 at once |
| Probes (measured) | slow liveness: 4 restarts in 60 s; liveness-only slow starter: 4; with startup probe: 0; readiness: endpoint not ready, 0 restarts |
| Sidecars (measured) | app starts after the sidecar's startup probe; sidecar preStop at once, its SIGTERM after the app exits; Job completes |
| Static pods (measured) | mirror pod in 0.4 s, owner Node; deleting the mirror keeps the container |
| Heartbeats (measured) | Lease 40 s renewed every 10 s; Unknown after 46.5 to 52.5 s; containers keep running; PLEG 1 s |
| Eviction (measured) | ephemeral-storage limit; exit 0 → `Succeeded` with no reason; killed → `Failed/Evicted`; no `DisruptionTarget` |
| Defaults | grace 30 s; back-off 10 s → 5 min; node grace 50 s; `unreachable` toleration 300 s |

## Self-check

<details markdown="1"><summary>1. Why did the container's finishedAt fall within a second of its pod's deletionTimestamp?</summary>

`deletionTimestamp` is the API server's deadline estimate (request time plus grace period), the
container ignored SIGTERM, and the kubelet killed it when its own grace period ran out, a fraction of a
second after it started terminating.

</details>

<details markdown="1"><summary>2. Why did a bare `sleep 3600` as PID 1 not die on SIGTERM?</summary>

Signals from the same or an ancestor namespace reach a namespace's init only if it has a handler
(SIGKILL and SIGSTOP from an ancestor are the exceptions). The control pod, where the same `sleep` was
not PID 1, died at once.

</details>

<details markdown="1"><summary>3. Why is a failing readiness probe safe and a failing liveness probe not?</summary>

Readiness only removes traffic; liveness restarts the container, and a shared cause (slowness) restarts
every replica together.

</details>

<details markdown="1"><summary>4. In what order did the app and its native sidecar receive SIGTERM?</summary>

The app first; the sidecar only after the app had exited.

</details>

<details markdown="1"><summary>5. When the kubelet was stopped, what kept the pod's container running?</summary>

The runtime and the shim on the node: nothing in the control plane can stop it, the API only marked the
pod not Ready.

</details>

## Sources

- Kubernetes documentation: pod lifecycle (phases, conditions, termination, probes). <https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/>
- Kubernetes documentation: container lifecycle hooks. <https://kubernetes.io/docs/concepts/containers/container-lifecycle-hooks/>
- Kubernetes documentation: configure liveness, readiness and startup probes. <https://kubernetes.io/docs/tasks/configure-pod-container/configure-liveness-readiness-startup-probes/>
- Kubernetes documentation: sidecar containers; init containers. <https://kubernetes.io/docs/concepts/workloads/pods/sidecar-containers/>, <https://kubernetes.io/docs/concepts/workloads/pods/init-containers/>
- Kubernetes documentation: static pods. <https://kubernetes.io/docs/tasks/configure-pod-container/static-pod/>
- Kubernetes documentation: node heartbeats and the node controller; leases. <https://kubernetes.io/docs/concepts/architecture/nodes/>, <https://kubernetes.io/docs/concepts/architecture/leases/>
- Kubernetes documentation: node-pressure eviction; local ephemeral storage. <https://kubernetes.io/docs/concepts/scheduling-eviction/node-pressure-eviction/>, <https://kubernetes.io/docs/concepts/configuration/manage-resources-containers/#local-ephemeral-storage>
- Kubernetes documentation: graceful node shutdown. <https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/>
- Kubelet configuration reference (v1beta1). <https://kubernetes.io/docs/reference/config-api/kubelet-config.v1beta1/>
- `kill(2)` and `pid_namespaces(7)` man pages (signals and the namespace init process). <https://man7.org/linux/man-pages/man7/pid_namespaces.7.html>
