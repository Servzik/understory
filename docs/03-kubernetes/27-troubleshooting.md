# C27 Troubleshooting playbook

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-11-20
**Prerequisites:** [C6](06-scheduler.md) (scheduling), [C8](08-kubelet.md) (the kubelet, probes,
NotReady), [C9](09-resources.md) (limits and OOM), [C12](12-services.md) (Services), [C13](13-dns.md)
(DNS), [C18](18-storage.md) (storage), [C4](04-api-server.md) (admission and APF).

**Progress**

- [ ] For each common symptom I can say the first three commands and what each one rules out
- [ ] I can list the usual causes of each symptom, most likely first, and the fix
- [ ] I know where kubectl's STATUS column misleads, and which field to read instead
- [ ] I can tell an application failure from a Service, DNS, node or control-plane failure in a few commands
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Most Kubernetes incidents start with a short report: "the pod is Pending", "it keeps restarting", "we get
503s", "nothing can resolve names", "the node is NotReady", "kubectl apply fails". Each symptom has a
small set of usual causes, and two or three commands usually separate them. Interviews test exactly this:
whether your first check actually splits the hypotheses, and whether you know what the output looks
like. This chapter is a playbook. Fifteen faults were injected on purpose into a real cluster, and the
output shown is what the commands printed; the mechanisms behind most of them were measured in earlier
chapters, which are linked rather than repeated.

## Mental model

A pod's life is a pipeline, and every symptom names the stage where it stopped:

```text
 kubectl apply ─▶ admission ─▶ etcd ─▶ scheduler ─▶ kubelet ─▶ image pull ─▶ init containers ─▶ app runs
   (webhooks, quota,        (Pending:      (Container-    (ErrImagePull,   (Init:Error,      (CrashLoopBackOff,
    APF 429)                 requests,      CreateConfig-  ImagePullBackOff) Init:CrashLoop-   OOMKilled,
                             PVCs, taints)  Error)                           BackOff)          StartError)
                                                           ─▶ readiness ─▶ EndpointSlice ─▶ Service/DNS ─▶ client
                                                              (0/1 Ready)  (no endpoints:   (CoreDNS, ndots,
                                                                            refused, 503)    timeouts)
 node side: kubelet heartbeat ─▶ NotReady after the grace period ─▶ taints, pods not ready ─▶ evictions after 300 s

 first three commands, almost always:
   kubectl get pod -o wide            which stage (STATUS, READY, RESTARTS, NODE)
   kubectl describe pod               why (conditions, State and Last State, events)
   kubectl logs [--previous]          what the application said before it died
   (for traffic: kubectl get endpointslices -l kubernetes.io/service-name=SVC)
```

Work from the outside in: confirm the symptom, find the stage, then read the one field that gives the
reason. Change one thing at a time, and check the fix the same way you found the fault.

## How it actually works

### The lab

The lab script ([lab page](../labs/troubleshooting.md)) creates a two-node kind cluster (Kubernetes
v1.37.0, a control-plane node and one worker, 32 CPUs allocatable each) and breaks fifteen things in a
namespace `ts`, one at a time. For each it prints what the first commands showed, checks the signature,
applies the fix and checks that too. The test pods use a 1 s termination grace period so that deletions
are quick, except where section 11 compares it with the default 30 s. Figures below are from runs 11 and
12 of the published script (16 of 16 checks passed in each); earlier runs were of versions whose checks
were wrong or too loose (the lab page lists what changed), and are cited only where named. The `events` lines are `kubectl get events` for the object, oldest first, which
is the same list `kubectl describe` ends with.

### Pending

**First commands:** `kubectl get pod` (STATUS `Pending`, no NODE), `kubectl describe pod` (the
`PodScheduled` condition and the `FailedScheduling` event), then whatever that message names: the
nodes' allocatable and requests, the PVC, the taints.

**Insufficient resources (measured).** A pod requesting 64 CPUs on nodes with 32 each stayed Pending with
this condition:

```text
Unschedulable: 0/2 nodes are available: 1 Insufficient cpu, 1 node(s) had untolerated taint(s).
preemption: 0/2 nodes are available: 2 Preemption is not helpful for scheduling.
```

The message counts nodes per reason: here the worker lacked CPU and the control-plane node had its
`NoSchedule` taint. `kubectl describe node` showed the worker's requests (`cpu 100m (0%)`), so the
pod's request itself was the problem; with a 100m request the pod ran at once. C6 explains the message
and the filter and score phases ([requests and "Insufficient cpu"](06-scheduler.md#requests-allocatable-and-insufficient-cpu)).

**A PVC that does not bind (measured).** A pod using a PVC that names a StorageClass `fast-ssd` that does
not exist stayed Pending; its condition read `0/2 nodes are available: pod has unbound immediate
PersistentVolumeClaims. not found` (exactly as printed), the PVC was `Pending`, and the PVC's event said
why:

```text
ProvisioningFailed   storageclass.storage.k8s.io "fast-ssd" not found
```

`kubectl get storageclass` listed only `standard`. `storageClassName` cannot be changed on an existing
PVC, so the fix was to recreate the PVC with `storageClassName: standard`, and the pod with it; then the
PVC bound and the pod ran. With a `WaitForFirstConsumer` class (kind's `standard`) a PVC is Pending until
a pod uses it, which is normal; the pod's events and the PVC's events tell the two apart
([C18](18-storage.md)).

**Causes, most likely first:** requests larger than any node's free allocatable (often a unit typo such
as `cpu: 64` for `64m`, or a node pool that shrank); a PVC that cannot bind (missing class, a zone that
cannot reach the volume, a provisioner that is down); taints without tolerations; node selectors or
affinity that match nothing; topology spread with too few zones. Quota is not Pending: the pod is never
created, and the only trace is a `FailedCreate` event on the ReplicaSet (or Job, StatefulSet). **Fix:**
what the message names; an autoscaler adds a node only if a new node would fit the pod.

### ImagePullBackOff

**First commands:** `kubectl get pod`, `kubectl describe pod` (the first `Failed` event carries the
runtime's error), then check the image reference and the pull credentials.

**Measured:** a pod with the tag `busybox:1.37-doesnotexist` showed `ErrImagePull`, then
`ImagePullBackOff`. Its events, in order:

```text
Pulling   Pulling image "busybox:1.37-doesnotexist"
Failed    Failed to pull image "busybox:1.37-doesnotexist": rpc error: code = NotFound desc = failed to pull
          and unpack image "docker.io/library/busybox:1.37-doesnotexist": failed to resolve reference
          "docker.io/library/busybox:1.37-doesnotexist": docker.io/library/busybox:1.37-doesnotexist: not found
Failed    Error: ErrImagePull
BackOff   Back-off pulling image "busybox:1.37-doesnotexist"
Failed    Error: ImagePullBackOff
```

The first `Failed` event has everything: the fully qualified reference the runtime tried (the short name
became `docker.io/library/...`) and the registry's answer. Other answers to expect (not measured here;
the wording varies by runtime and registry): `401 Unauthorized` or `403 Forbidden` (missing or wrong
`imagePullSecrets`, an expired cloud registry token), `429 Too Many Requests` (registry rate limits),
`i/o timeout` or `no such host` (the node cannot reach the registry: egress, proxy, the node's DNS), and a
manifest with no match for the node's platform (an image without the node's architecture,
[C1](01-container-images.md)). **Fix:** correct the reference (pin by digest), add or fix the pull
secret, mirror the image.

### CrashLoopBackOff

**First commands:** `kubectl get pod` (RESTARTS), `kubectl describe pod` (`State`, `Last State`, the
reason and exit code, the `BackOff` event "Back-off restarting failed container"), `kubectl logs`.

**Measured:** a container that printed `config file /etc/app.conf missing` and exited 3 had 4 restarts
93 to 94 s after it was created and 5 after 181 to 182 s (the back-off doubles from 10 s, per the
Kubernetes documentation, so restarts slow down quickly). `lastState.terminated` said `Error`, exit 3,
and the logs had the line.

**What STATUS showed (measured).** Mostly not `CrashLoopBackOff`. Sampled 60 times over 88 s (once a
second plus the time the calls took) after the fourth restart, the container's state was `terminated`
with reason `Error`, and STATUS read `Error`, in all 60 samples of both runs. Three earlier runs with the
same sampling loop (runs 6, 8 and 9) caught the state `waiting` with reason `CrashLoopBackOff` in 16 to
18 of 60 samples, and STATUS read `CrashLoopBackOff` then. kubectl prints a waiting container's reason or a terminated container's reason,
whichever state the kubelet reports
([printer source](https://github.com/kubernetes/kubernetes/blob/release-1.37/pkg/printers/internalversion/printers.go));
why the 1.37 kubelet kept reporting the dead container as `terminated` for most of each back-off was not
established. So a pod that shows `Error` with a rising RESTARTS count is crash-looping; do not wait for
the word.

**Which logs command works (measured).** The state decided it, in every sample: while the container was
shown `terminated`, plain `kubectl logs` returned the crash message and `kubectl logs --previous` failed
("unable to retrieve container logs"), in all 120 samples of runs 11 and 12; in the `waiting` samples of
the earlier runs, both worked. In the terminated phase the
"current" container *is* the one that just died, and the one before it had already been removed. So run
plain `logs` first, and `--previous` if that is empty or shows a fresh start.

**A missing binary is not a crash (measured).** A container whose command was `/bin/does-not-exist` never
ran: STATUS `RunContainerError`, `lastState` reason `StartError` with exit code **128**, and the runtime's
message in `lastState.message`:

```text
failed to create containerd task: failed to create shim task: OCI runtime create failed: runc create failed:
unable to start container process: error during container init: exec: "/bin/does-not-exist": stat
/bin/does-not-exist: no such file or directory
```

`kubectl logs` was empty, as there was no process to write anything. Exit codes are the first split:
128 with `StartError` means the runtime could not start the process (a wrong `command`, a missing
binary, a bad working directory); 1 to 125 is the application's own exit (read its logs); 126 and 127
come from a shell inside the container that could not run or find a command; above 128 is death by
signal 128 + N (137 = SIGKILL: an OOM kill, or a kill after the grace period; 143 = SIGTERM, typically a
liveness or delete stop that the application handled).

**Init containers (measured).** An init container that printed `cannot reach db:5432` and exited 1 made
the pod `0/1 Init:Error` (it alternates with `Init:CrashLoopBackOff`), the app container waited in
`PodInitializing`, and `kubectl logs POD` said only `container "c" in pod "initfail" is waiting to start:
PodInitializing`. The reason was in `kubectl logs POD -c wait-db`. Name the init container.

**Causes, most likely first:** configuration (a missing file, variable or Secret value, a wrong
argument); a dependency it cannot reach at start-up and exits on; a liveness probe killing a healthy but
slow container (C8: `Liveness probe failed` events; a startup probe is the fix); OOM (next section); a
wrong command (`StartError`). **Fix:** what the logs say; for start-up dependencies, retry inside the
application rather than relying on restarts. C8 has the restart and probe mechanics and the related
kubelet feature gates ([probes](08-kubelet.md#probes)).

### OOMKilled

**First commands:** `kubectl get pod`, `kubectl describe pod` (`Last State: Terminated, Reason:
OOMKilled, Exit Code: 137`), the container's memory limit; then the usage history (metrics) to see
whether the limit is too low or the process leaks.

**Measured:** a container that read 100 MB into memory under a 32Mi limit was killed with `OOMKilled`,
exit 137, recorded in `lastState`. It was killed again on every restart, so STATUS cycled: in 20 samples
a second apart right after the first kill it read `OOMKilled` 19 times and `Running` once in each run, and a
restarted container shows `Running` or `CrashLoopBackOff` until it dies again. `lastState` is where the
reason stays, so read it whenever RESTARTS is above zero. C9 measured the mechanism (the cgroup's
`memory.max`, the group kill, `memory.events`) ([OOM inside the limit](09-resources.md#memory-oom-inside-the-limit)).

**Causes, most likely first:** a limit below the real peak (start-up, caches, traffic spikes); a runtime
heap not told about the limit (JVM, Node.js, Go's `GOMEMLIMIT`); a leak; tmpfs `emptyDir` with
`medium: Memory` counted in the limit. A pod **evicted** by the kubelet for node pressure is a different
event: the pod's `status.reason` is `Evicted` with a message naming the resource, and the node had a
`MemoryPressure` or `DiskPressure` condition (C8 covers eviction). **Fix:** a limit at measured peak
plus margin, runtime limits below it, a fix for the leak.

### CreateContainerConfigError

**Measured:** a container with an environment variable from `configMapKeyRef` to a ConfigMap that did not
exist showed `CreateContainerConfigError`, and the event was `Error: configmap "app-config" not found`.
Creating the ConfigMap was enough: the kubelet retried and started the container in the **same pod**
(the UID before and after was the same). The same status covers a missing Secret or key, and a
`runAsNonRoot` container whose image runs as root ([C20](20-pod-security-secrets.md)). **Fix:** create the
object or fix the reference; mark references `optional: true` if the application can run without them.

### Running, but not Ready

**First commands:** `kubectl get pods` (READY `0/1`), the pod's events (`Unhealthy`, the probe's error),
`kubectl rollout status` and the Deployment's `Progressing` condition.

**Measured:** changing the Deployment's readiness probe to port 3999, where nothing listens (with
`progressDeadlineSeconds: 30`), gave a new pod `0/1 Running` with the event

```text
Unhealthy   Readiness probe failed: Get "http://10.244.1.14:3999/": dial tcp 10.244.1.14:3999: connect: connection refused
```

The two old pods stayed: with 2 replicas the default `maxUnavailable` of 25% rounds down to 0 (and
`maxSurge` rounds up to 1), so the rollout could not remove an old pod until the new one was ready
([C10](10-workloads.md)). The EndpointSlice had ready conditions `true true false`, and all 30 requests
sent through the Service were answered by the two old pods, none by the new one. After 30 s the
Deployment's `Progressing` condition became `ProgressDeadlineExceeded: ReplicaSet "web-..." has timed out
progressing.` Nothing rolls back by itself: the condition only reports the stall. `kubectl rollout undo`
fixed it (and warned that the `last-applied-configuration` annotation was now out of date). A readiness
failure never restarts the container; only liveness and startup probes do (C8).

**Causes, most likely first:** a probe pointing at the wrong port or path; a dependency check inside the
readiness endpoint (one database outage makes every pod unready, a cascading outage); a timeout shorter
than the endpoint's latency under load. **Fix:** the probe, or the application's readiness endpoint;
alert on `ProgressDeadlineExceeded`.

### A Service that refuses connections: no endpoints

**First commands:** the request from a pod (`curl -v`), `kubectl get endpointslices -l
kubernetes.io/service-name=SVC`, then the Service's selector against the pods' labels.

**Measured:** a Service with the selector `app: wbe` (a typo for `app: web`) had one EndpointSlice with no
endpoints, and curl from a pod failed in 0.65 to 0.66 ms with exit code 7 (could not connect): kube-proxy
installs a REJECT rule for a Service with no endpoints, so the client gets "connection refused" at once
([C12](12-services.md#internaltrafficpolicy-affinity-empty-services-measured)). The selector
`{"app":"wbe"}` against the pods' labels `{"app":"web","pod-template-hash":...}` showed the cause;
patching the selector gave 200.

| What the client sees | Most likely | Where measured |
|---|---|---|
| Connection refused at once to a ClusterIP | No ready endpoints (selector, labels, readiness, scaled to 0, the pods' node NotReady) | this lab; C12 |
| Refused or reset for a moment during a deploy | Terminating pods still in the endpoints (no preStop delay) | [B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race) |
| 503 from a Gateway or ingress | The backend Service has no ready endpoints | [C14](14-ingress-gateway.md#backends-in-other-namespaces-and-broken-backends-measured) |
| 500 from a Gateway route | Backend reference invalid or not permitted | C14 |
| 502 at deploys or in quiet hours | Shutdown race; keep-alive and idle-timeout mismatch | [B6](../02-life-of-a-request/06-failures-and-timing.md#from-symptom-to-suspect) |
| 504 at a round number of seconds | A proxy's timeout shorter than the request | B6 |
| Timeout to one pod IP, others fine | That pod or its node; NetworkPolicy | C11, C12 |

For the 5xx rows the first commands are different: the proxy's own access log (which upstream, how long,
how many bytes came back), the gateway or ingress controller's logs and the route's status conditions,
then the backend Service's endpoints. The code tells you who gave up: the proxy answered 502 when the
upstream connection failed or closed early, 503 when it had no upstream, 504 when its timer fired.

**Causes, most likely first:** selector and labels do not match (a label renamed in the new pod
template but not in the Service); pods not ready; `targetPort` not the port the container listens on, or
a named `targetPort` that no container port has (endpoints exist, connections fail at the pod); a
NetworkPolicy; kube-proxy or the CNI broken on one node. The Kubernetes "Debug Services" task walks the
same order: does the Service exist, does it work by DNS name, by IP, is it defined correctly, does it
have EndpointSlices, are the pods working, is kube-proxy working.

### DNS down

**First commands:** the request by name and by ClusterIP from the same pod, a lookup (`nslookup` or
`dig`) from a pod, then `kubectl -n kube-system get pods -l k8s-app=kube-dns` and the `kube-dns`
EndpointSlice; then the pod's `/etc/resolv.conf` (its `dnsPolicy`, `ndots`, the nameserver,
[C13](13-dns.md#what-each-dnspolicy-writes-measured)).

**Measured:** with CoreDNS scaled to zero, the same pod's `curl http://CLUSTER-IP/` got 200 while
`curl http://web/` failed: with `-m 60` it gave exit 6 (could not resolve host) after 4.77 s, and with
`-m 5` the 5 s timer fired first (exit 28). There were no CoreDNS pods, and the `kube-dns` EndpointSlice
had no endpoints. Scaling CoreDNS back fixed it. The by-name versus by-IP pair is the split that matters:
it separates DNS from the application in one step.

The same outage looks different depending on the client. In C13 a glibc client failed in 0 to 1 ms,
because kube-proxy's REJECT rule answered every DNS packet with ICMP port unreachable and glibc gave up at
once ([CoreDNS with no pods](13-dns.md#coredns-with-no-pods-measured)). Here, busybox's `nslookup` usually
reported `write to '10.96.0.10': Connection refused` (in one earlier run it printed `connection timed
out; no servers could be reached` instead; the cause was not established, and ICMP rate limiting in the
kernel is only a hypothesis), and the curl image, which is Alpine 3.22 (musl libc), waited about 4.8 s
before reporting failure, so its resolver did not treat the ICMP error as final. A CoreDNS that exists
but does not answer gives timeouts for every client.

**Causes, most likely first:** CoreDNS overloaded, throttled or crash-looping (its logs, `forward`
upstream errors; a crash loop with a `plugin/loop` "Loop ... detected" message means its upstream points
back at itself, typically a node `resolv.conf` naming a local stub resolver such as `127.0.0.53`, per the
CoreDNS `loop` plugin documentation); `ndots:5` multiplying queries for external names (C13); the
conntrack race giving 5 s delays (B6); a NetworkPolicy blocking port 53 to `kube-system`; the upstream
resolver down. **Fix:** CoreDNS capacity and replicas spread across nodes, NodeLocal DNSCache, FQDNs with
a trailing dot or lower `ndots`, a policy that allows DNS, the kubelet's `resolvConf` pointing at the
real upstream file.

### A NotReady node

**First commands:** `kubectl get nodes`, `kubectl describe node` (the conditions and taints), then on
the node: `systemctl status kubelet`, `journalctl -u kubelet`, the runtime (`crictl ps`), disk and
memory.

**Measured:** after `systemctl stop kubelet` on the worker, the node went `NotReady` after 44 to 53 s with the
condition `NodeStatusUnknown: Kubelet stopped posting node status.` and two taints,
`node.kubernetes.io/unreachable:NoSchedule` and `:NoExecute`. Every pod on it still showed `1/1 Running`,
the last status the kubelet posted, and both `echo` containers were still running on the node
(`crictl ps`). But the node lifecycle controller had set the pods' `Ready` condition to `False`, so the
EndpointSlice marked both `web` endpoints not ready at the same moment, and the Service, whose pods were
all on that node, refused connections (curl exit 7) from a client on the control-plane node, already on
the first try after the slice changed. (In run 8, an earlier version, one curl at that moment still got
200: the client node's kube-proxy had not yet synced its rules.) On the node, `systemctl is-active kubelet` said `inactive` and the
journal had a `Stopped kubelet.service` line. Starting the kubelet made the node Ready within about a
second, removed the taints and put the endpoints back. C8 measured the heartbeat timing and the eviction
after the 300 s toleration ([node heartbeats and NotReady](08-kubelet.md#node-heartbeats-and-notready)).
The controller manager's `--node-monitor-grace-period` defaults to 50 s; with status updates every 10 s
that matches the 44 to 53 s measured across C8 and this lab.

**Causes, most likely first:** the kubelet stopped or crash-looping (certificate expiry, a bad
configuration after an upgrade, C23); the runtime hung (`PLEG is not healthy` in the kubelet log); disk
or memory pressure starving the node; the node unreachable (network partition, a stopped VM). A
`NotReady` reason other than `NodeStatusUnknown` (for example a `KubeletNotReady` message about the
container runtime or the CNI) means the kubelet is alive and telling you what is wrong. After a node
dies, a StatefulSet's replacement pod can sit in `ContainerCreating` with a `FailedAttachVolume`
"Multi-Attach error" event, because the volume is still attached to the dead node; the documented
remedy, once the node is confirmed off, is the `node.kubernetes.io/out-of-service` taint (not measured
here; [C18](18-storage.md) has the attach model).

### Pods held by a finalizer: stuck in Terminating, or not

**First commands:** `kubectl get pod -o yaml` (the `deletionTimestamp` and `finalizers`), `kubectl get
node` (is its node alive?), then the kubelet's log on that node.

**Measured:** two running pods were given a finalizer `example.com/cleanup` and deleted.

| Pod | 8 s after the delete | Later |
|---|---|---|
| grace period 1 s (the lab's default) | STATUS `Error`, phase `Failed`, container terminated | the same, until the finalizer went |
| grace period 30 s (the Kubernetes default) | STATUS `Terminating`, phase `Running`, container running | after 31 s: `Error`, phase `Failed`, exit 137 |

Both kept a `deletionTimestamp` and stayed in the API until the finalizer was removed with a JSON patch;
then they went at once. The 30 s pod showed `Terminating` while its container ran out the grace period
(busybox `sleep` as PID 1 ignores SIGTERM, so it was killed at 30 s, exit 137), and then `Error`: kubectl
prints `Terminating` only when the deletion timestamp is set and the phase is not terminal (`Failed` or
`Succeeded`), per the printer's source. So a pod that shows `Error` or `Completed` but will not go away
is stuck the same way; read `deletionTimestamp`. C7 covers finalizers ([finalizers](07-controllers.md#finalizers));
TS-07 in the [bank](../interview-bank/troubleshooting-scenarios.md) has the full reasoning path.

**Causes, most likely first:** the node is down (the kubelet cannot confirm the stop); a finalizer whose
controller is gone; a volume that will not unmount; a hung runtime. **Fix:** recover the node or its
controller; remove a finalizer only when you know what it was protecting; force deletion only with the
risks understood (for a StatefulSet, two pods with one identity).

### A namespace stuck in Terminating

**First commands:** `kubectl get ns NS -o yaml` (the `status.conditions`), `kubectl get apiservice`
(any `Available False`), then what is left in the namespace.

**Measured:** with an `APIService` for `c27.example.com/v1beta1` pointing at a Service that did not
exist (`Available=False`, reason `ServiceNotFound`), a deleted namespace stayed `Terminating`, with the
condition

```text
NamespaceDeletionDiscoveryFailure   DiscoveryFailed: Discovery failed for some groups, 1 failing: unable to
retrieve the complete list of server APIs: c27.example.com/v1beta1: stale GroupVersion discovery: c27.example.com/v1beta1
```

The namespace controller deletes everything in a namespace by asking discovery for every resource type,
and it will not finish while one API group cannot be listed. Its ConfigMap was already gone. Deleting
the broken APIService let the namespace finish 10 to 11 s later. The real-world version is an
aggregated API whose pods are down, metrics-server being the usual one. The other conditions to know
(from the Kubernetes API, not measured here) are `NamespaceDeletionContentFailure` and
`NamespaceContentRemaining` / `NamespaceFinalizersRemaining`, which point at objects whose own
finalizers are not being removed. **Fix:** repair or remove the broken APIService; find the objects
still holding finalizers. Removing the namespace's own `kubernetes` finalizer through the `finalize`
subresource leaves those objects behind in etcd, so it is a last resort.

### A webhook outage

**First commands:** the failing request's error, `kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations`,
then the webhook's Service, endpoints and pods.

**Measured:** a `ValidatingWebhookConfiguration` for ConfigMaps in namespace `ts`, pointing at a Service
`policy` that did not exist, with `failurePolicy: Fail` and `timeoutSeconds: 5`, made every ConfigMap
create there fail in 111 to 112 ms (kubectl's wall time, including its start-up):

```text
error: failed to create configmap: Internal error occurred: failed calling webhook "policy.example.com":
failed to call webhook: Post "https://policy.ts.svc:443/validate?timeout=5s": service "policy" not found
```

The same create in `default`, outside the webhook's `namespaceSelector`, succeeded. Switching to
`failurePolicy: Ignore` let writes through. The error is fast here because the Service is missing; a
webhook whose pods exist but hang makes every matching request wait the full timeout (10 s by default)
before failing, which looks like a slow API server. A webhook that matches pods, or every resource, in
every namespace can block a whole cluster, including the webhook's own pods being recreated.
**Fix:** restore the webhook's pods; exclude `kube-system` and the webhook's own namespace with a
`namespaceSelector`; short timeouts; `Fail` only for policies that must hold. The API server's
`apiserver_admission_webhook_rejection_count` and `apiserver_admission_webhook_admission_duration_seconds`
show which webhook is failing or slow. C4 covers admission
([admission](04-api-server.md#admission-mutate-validate-the-schema-validate-with-policy)), F8 a real
signed-image webhook.

### A slow or unreachable API server, and etcd (from documentation and earlier chapters, not measured here)

**First commands:** `kubectl get --raw '/readyz?verbose'` (which checks fail, including `etcd`), the API
server's metrics for latency and rejections, and etcd's disk and leader metrics. If the API server does
not answer at all, go to a control-plane node.

- **429s:** API Priority and Fairness rejects requests when a priority level is full. The response carries
  `X-Kubernetes-PF-PriorityLevel-UID` and `X-Kubernetes-PF-FlowSchema-UID` headers (UIDs, not names;
  match them against `kubectl get prioritylevelconfigurations,flowschemas -o wide`), and
  `apiserver_flowcontrol_rejected_requests_total` counts rejections by flow schema and level. C4 measured
  292 of 300 parallel lists rejected at a tiny level ([APF](04-api-server.md#api-priority-and-fairness)).
  The usual cause is one client: a controller listing everything in a loop, or a script without a watch.
- **Slow requests:** `apiserver_request_duration_seconds` by verb and resource. Large LISTs are
  expensive even though, since `ConsistentListFromCache` became stable in 1.34, consistent lists are
  served from the watch cache rather than etcd: they still cost API server CPU, memory and APF seats. A
  slow webhook adds its latency to every matching write (above).
- **etcd:** `etcd_disk_wal_fsync_duration_seconds` and `etcd_disk_backend_commit_duration_seconds`
  (slow disks), `etcd_server_has_leader` and leader changes (elections), and the database size against
  the space quota: when it is exceeded etcd raises a `NOSPACE` alarm and accepts only reads and deletes
  (`mvcc: database space exceeded` on writes); recovery is compaction, defragmentation and `etcdctl alarm
  disarm` (C5 measured the quota, [space quota](05-etcd.md#the-space-quota)). `etcdctl endpoint health`
  and `endpoint status` show each member's health, leader and size.
- **Unreachable:** on a control-plane node, `crictl ps -a` for the static pods (`kube-apiserver`,
  `etcd`) and `crictl logs` for why one exits; `kubeadm certs check-expiration` for expired certificates
  (a common cause after a year without upgrades, C23); the manifests in `/etc/kubernetes/manifests` for a
  bad edit. C26 covers restoring etcd from a snapshot.

## Hands-on

```bash
bash labs/10-troubleshooting/run-c27.sh                  # about 12 minutes; a two-node kind cluster
KEEP_CLUSTER=1 bash labs/10-troubleshooting/run-c27.sh   # keep cluster c27 (kind delete cluster --name c27)
```

What the script ran, in effect:

```bash
kubectl get pod POD                                       # STATUS, READY, RESTARTS
kubectl get pod POD -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}'
kubectl get pod POD -o jsonpath='{.status.containerStatuses[0].lastState}'
kubectl get events --field-selector involvedObject.name=POD --sort-by=.metadata.creationTimestamp
kubectl logs POD;  kubectl logs POD --previous;  kubectl logs POD -c INIT_CONTAINER
kubectl get endpointslices -l kubernetes.io/service-name=SVC
kubectl get pod POD -o jsonpath='{.metadata.deletionTimestamp} {.metadata.finalizers}'
kubectl get ns NS -o jsonpath='{.status.conditions}';  kubectl get apiservice
docker exec NODE systemctl is-active kubelet;  docker exec NODE crictl ps     # the kind node's shell
```

Also useful (from the kubectl documentation, not run in the lab):

```bash
kubectl describe pod POD                                  # all of the above in one view
kubectl events --for pod/POD                              # the events, sorted properly
kubectl get --raw '/readyz?verbose'
kubectl debug -it POD --image=busybox:1.37 --target=CONTAINER   # an ephemeral container in the pod
kubectl debug POD -it --copy-to=POD-debug --container=CONTAINER -- sh   # a copy with a shell
kubectl debug node/NODE -it --image=busybox:1.37                # a pod on the node, host filesystem at /host
```

Break-it exercises (predict first):

1. Give the crashing pod `spec.restartPolicy: Never`. What do STATUS, `logs` and `logs --previous` show?
2. Make the readiness probe fail on every pod of the Deployment, not just the new one. What does the
   client get, and how fast?
3. Point the webhook at a Service whose pod sleeps longer than `timeoutSeconds`. How long does `kubectl
   create configmap` take, with `Fail` and with `Ignore`?
4. Taint the worker `NoExecute` without a toleration. What happens to the pods, and how is it different
   from the NotReady case?
5. Set a 10 Mi memory limit on CoreDNS. What do clients see first?

## How it breaks and how to debug it

The master table, one row per symptom:

| Symptom | First three commands | Causes, most likely first | Fix |
|---|---|---|---|
| `Pending` | get pod, describe (PodScheduled), describe node / get pvc | requests, unbound PVC, taints, affinity, spread | right-size, fix the class or zone, tolerate, add nodes |
| No pod at all | get rs/job events (`FailedCreate`) | quota, admission policy, webhook | raise quota, fix the spec or policy |
| `ErrImagePull`, `ImagePullBackOff` | get pod, describe (first `Failed` event), check the reference | wrong tag, auth, rate limit, egress, platform | fix the reference, pull secret, mirror |
| `CrashLoopBackOff`, or `Error` with rising restarts | get pod, describe (lastState exit code), logs then logs --previous | config, start-up dependency, liveness, OOM | what the logs say |
| `RunContainerError`, `StartError` exit 128 | describe (lastState message) | wrong command or binary, working directory | fix the command or image |
| `Init:Error`, `Init:CrashLoopBackOff` | get pod, logs -c INIT | dependency the init container waits for, config | fix it; time-box init containers |
| `OOMKilled`, exit 137 | describe (lastState), the limit, memory metrics | limit below peak, runtime heap, leak | limit at peak plus margin, runtime limits |
| `CreateContainerConfigError` | get pod, describe (the event), get the named object | missing ConfigMap, Secret or key; non-root conflict | create or fix it; `optional` |
| `0/1 Running` | get pods, events (`Unhealthy`), rollout status / Progressing | probe port or path, dependency in readiness, timeouts | fix the probe; alert on the deadline |
| Connection refused to a Service | curl from a pod, get endpointslices, selector vs labels | selector, readiness, targetPort, node NotReady, policy | fix the selector, the pods, the node |
| 502, 503, 504 at the edge | proxy access log, controller logs and route status, backend endpoints | shutdown race, timeouts, no endpoints | preStop and grace, timeouts aligned, endpoints |
| Names do not resolve | by name and by IP, nslookup, CoreDNS pods and endpoints | CoreDNS down or overloaded, loop, policy, upstream | CoreDNS capacity, NodeLocal DNSCache |
| Node `NotReady` | get nodes, describe node, on the node: kubelet status and journal | kubelet stopped, runtime hung, pressure, network | restart and fix the kubelet; drain or replace |
| Pod will not delete (`Terminating` or `Error`) | get -o yaml (deletionTimestamp, finalizers), the node, the kubelet log | node down, orphaned finalizer, volume, runtime | recover; remove the finalizer knowingly |
| Namespace stuck `Terminating` | get ns -o yaml (conditions), get apiservice | aggregated API down, objects with finalizers | fix or remove the APIService; their controllers |
| Writes fail: "failed calling webhook" | the error, get webhook configurations, the webhook's endpoints | webhook pods down, certificate, timeout | restore, scope with selectors, `Ignore` where safe |
| 429s, slow kubectl | `/readyz?verbose`, APF and latency metrics, etcd metrics | a noisy client, slow webhook, slow etcd disk, etcd quota | fix the client, FlowSchema, disks, compact and defrag |
| A drain that never finishes | the drain's output, `kubectl get pdb` | a PodDisruptionBudget with no allowed disruptions | scale up or fix the budget ([C23](23-cluster-operations.md)) |

## Trade-offs and alternatives

| Approach | Gains | Costs |
|---|---|---|
| `kubectl describe` and events | Fast, no access to nodes | Events expire (one hour by default); only recent ones |
| Logs and metrics in a central system | History, across restarts and deleted pods | Must be set up before the incident |
| `kubectl debug` (ephemeral containers) | Tools inside a distroless pod's namespaces | Needs RBAC for `pods/ephemeralcontainers`; Pod Security may forbid privileged debug |
| `kubectl debug node/...` or SSH | The kubelet's journal, the runtime, the kernel log | Node access is privileged; managed node pools may not allow it |
| Force deletion, removing finalizers | Unblocks at once | Can leave processes running, volumes attached, objects orphaned, or two pods with one identity |

## Production concerns

- **Keep events and logs longer than the cluster does:** ship events and container logs to a central
  store, so `--previous` and the one-hour event window are not your only evidence.
- **Alert on the symptoms of this chapter:** pods restarting, pods not ready, deployments past their
  progress deadline, nodes not ready, Services without ready endpoints, unavailable APIServices, webhook
  rejections and latency, APF rejections, DNS error rates.
- **Write runbooks per symptom** with the first three commands and the decision they make, and practise
  them in a scratch cluster like this lab.
- **Scope webhooks** away from `kube-system` and their own namespace, run them with replicas and a
  PodDisruptionBudget, and keep a break-glass procedure for deleting a webhook configuration.
- **Change one thing at a time** during an incident, and write down what you changed.

## Common misconceptions

- **"A crash-looping pod shows CrashLoopBackOff."** Measured: `Error` in all 120 samples of the final runs.
- **"`logs --previous` is how you get the crash."** It failed whenever the dead container was still the current one; plain `logs` worked then.
- **"A missing binary is a crash."** It was `StartError`, exit 128, with the runtime's message and no logs.
- **"STATUS keeps showing OOMKilled."** It cycled with the restarts; the reason stays in `lastState`.
- **"A pod stuck by a finalizer shows Terminating."** Only while its container runs; then `Error`, phase `Failed`.
- **"NotReady means the containers stopped."** They ran on, shown `1/1 Running`, but left the Service's endpoints.
- **"A missing webhook only breaks its own feature."** Every matching write in its scope failed.

## Interview section

### Say it out loud (about 60 seconds)

> I find the stage where the pod stopped, then read the one field that says why. Pending means the
> scheduler: the PodScheduled condition counts nodes per reason, like "Insufficient cpu" or an unbound
> PVC whose class does not exist. ImagePullBackOff: the first Failed event has the runtime's exact error.
> Restarts: the last state's reason and exit code, then the logs; in my lab STATUS read Error more often
> than CrashLoopBackOff, plain logs worked when --previous did not, a missing binary was StartError exit
> 128 with no logs, and OOM is exit 137 in lastState. For traffic, curl by name and by IP from a pod
> splits DNS from the app, and an empty EndpointSlice explains an instant connection refused. A NotReady
> node's pods kept running but left the endpoints, so the Service refused. A pod or namespace that will
> not go away has a finalizer or an unavailable APIService, and "failed calling webhook" is a webhook with
> failurePolicy Fail whose backend is gone.

### Fundamental

**Q1. A pod is Pending. What do you check?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** reading the scheduler's message instead of guessing.

**Strong answer.** `kubectl describe pod`: the `PodScheduled` condition and `FailedScheduling` event
count the nodes rejected per reason. In a lab, a 64-CPU request on 32-CPU nodes gave "0/2 nodes are
available: 1 Insufficient cpu, 1 node(s) had untolerated taint(s)", the second being the control plane's
taint. Then check what it names: node allocatable and requests, the PVC and its events (a missing
StorageClass gave `storageclass.storage.k8s.io "fast-ssd" not found`), taints and tolerations, affinity.
If there is no pod at all, it is not scheduling: quota or admission rejected it, and the ReplicaSet's
`FailedCreate` event says so.

**Follow-ups.** *Why does "Preemption is not helpful" appear?* Evicting lower-priority pods would not make
the pod fit (nothing could free 64 CPUs on a 32-CPU node).

</details>

**Q2. A pod keeps restarting. Walk me through it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** exit codes, logs and the back-off.

**Strong answer.** RESTARTS in `kubectl get pod`, then `Last State` in `describe`: reason and exit code,
plus the `Back-off restarting failed container` event. `OOMKilled` 137 is memory; 137 or 143 with
`Liveness probe failed` events is a liveness kill (143 if the application exits on SIGTERM, 137 if it
had to be killed after the grace period); `StartError` 128 means the process never started (in a lab, a
missing binary, with the runtime's message in `lastState` and no logs); 1 to 125 is the application.
Then the logs: plain `kubectl logs` first, because while the dead container is shown terminated it *is*
the current one (in a lab `--previous` failed then and worked only while the pod was waiting in
back-off); STATUS read `Error` in every sample over 88 s, so a rising restart count is the signal. The back-off
doubles from 10 s to a 300 s cap and resets after 10 minutes of running.

**Follow-ups.** *How do you debug a distroless container that crashes at once?* Its exit code and logs;
`kubectl debug --copy-to` with a shell as the command, or an ephemeral container if it stays up long
enough.

</details>

### Senior

**Q3. Users get "connection refused" from a Service right after a deploy. How do you find out why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the Service path, and splitting it.

**Strong answer.** First, is it brief and during the rollout, or continuous? Brief errors during a
rollout are usually the shutdown race: terminating pods still in some proxies' endpoints, fixed by a
preStop delay and graceful SIGTERM handling (B6 measured it). Continuous: from a pod, curl the Service
by name and by ClusterIP, and a pod IP directly. An instant refusal from the ClusterIP means no ready
endpoints, because kube-proxy's REJECT rule answers at once. `kubectl get endpointslices -l
kubernetes.io/service-name=...`: empty means the selector matches nothing (a label changed in the new
template) or no pod is ready. In a lab a selector typo (`wbe`) left the slice empty and curl failed in
under a millisecond with exit 7; fixing the selector gave 200. Endpoints ready but the pod refuses: a
wrong or named `targetPort`.

**Follow-ups.** *A deploy changed only the readiness probe, and it was wrong. Did users notice?* Not in
the lab: with 2 replicas `maxUnavailable` rounds to 0, so the old pods stayed and served all 30 test
requests while the Deployment hit `ProgressDeadlineExceeded`.

</details>

**Q4. "Nothing in the cluster can resolve names." What do you do in the first two minutes?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** isolating DNS, and knowing the outage's shapes.

**Strong answer.** From one pod: the request by name and by ClusterIP. If the IP works, it is DNS. Then
CoreDNS pods and the `kube-dns` EndpointSlice, CoreDNS logs (a `loop` plugin crash, upstream errors) and
resources, the pod's `resolv.conf`, and policies on port 53. In a lab with CoreDNS scaled to zero the
by-name curl failed (exit 6) and the by-IP curl got 200. How fast it fails depends on the client: glibc
failed in a millisecond on the REJECT's ICMP error, the Alpine-based curl image took about 4.8 s, and a
CoreDNS that is up but not answering gives timeouts everywhere. Restore CoreDNS first (scale, revert its
configuration, raise its limits), then look at why: load from `ndots`, an upstream, a policy change.

</details>

### Staff

**Q5. Every `kubectl apply` in the cluster is failing or very slow. How do you approach it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the control plane's failure modes and safe recovery.

**Strong answer.** Read the error first. "failed calling webhook" is admission: list the webhook
configurations, find the one whose backend is down, and restore it or, as a break-glass step, set it to
`Ignore` or delete it. In a lab a webhook pointing at a missing Service failed every matching write in
about 0.1 s, only within its `namespaceSelector`; a hanging webhook would cost its full timeout per
request, and `apiserver_admission_webhook_admission_duration_seconds` shows which. A 429 is APF: the
response headers give the priority level's and flow schema's UIDs; find the noisy client. Plain
slowness: `/readyz?verbose`, request latency by verb and resource, etcd's fsync and commit latency and
leader changes. Writes failing with `database space exceeded`: etcd's `NOSPACE` alarm; compact, defrag,
`etcdctl alarm disarm`. No answer at all: on a control-plane node, `crictl ps -a` for the API server and
etcd, their logs, expired certificates. Afterwards, prevent it: webhooks scoped away from `kube-system`
and their own namespace, short timeouts, `Fail` only where the policy must hold, alerts on webhook and
APF rejections, etcd on fast disks with regular defragmentation.

**Follow-ups.** *Why exclude the webhook's own namespace?* If its pods die and their recreation needs the
webhook, nothing can recreate them.

</details>

## One-screen cheat sheet

| Symptom | Read this | Lab signature (measured) |
|---|---|---|
| Pending | PodScheduled condition | `0/2 nodes are available: 1 Insufficient cpu, ...`; PVC: `storageclass ... "fast-ssd" not found` |
| ImagePullBackOff | the first `Failed` event | `... docker.io/library/busybox:1.37-doesnotexist: not found` |
| Crash loop | lastState, then logs | STATUS `Error` in 120 of 120 samples; exit 3; plain `logs` when terminated, `--previous` when waiting |
| Missing binary | lastState message | `StartError` exit 128, `RunContainerError`, no logs |
| Init container | `logs -c INIT` | `0/1 Init:Error`; app container `PodInitializing` |
| OOM | lastState | `OOMKilled exit 137`; STATUS cycles with the restarts |
| Config error | the event | `configmap "app-config" not found`; same pod (UID) started once it existed |
| Not Ready | `Unhealthy` event | rollout stalled, `ProgressDeadlineExceeded`; old pods served 30 of 30 |
| No endpoints | EndpointSlice | empty; curl exit 7 in under 1 ms |
| DNS | by name vs by IP | name: exit 6 after 4.77 s (Alpine curl); IP: 200 |
| NotReady | Ready condition, taints | `NodeStatusUnknown` after 44 to 53 s; pods `1/1 Running` but out of the endpoints; Service refused |
| Will not delete | deletionTimestamp, finalizers | `Terminating` during the grace period, then `Error`, phase `Failed` |
| Namespace stuck | its conditions | `NamespaceDeletionDiscoveryFailure` naming `c27.example.com/v1beta1` |
| Webhook | the error | `failed calling webhook ... service "policy" not found` in 111 to 112 ms |

## Self-check

<details markdown="1"><summary>1. A pod shows STATUS Error and RESTARTS 5. Is it crash-looping, and how do you get its last message?</summary>

Yes: a rising restart count is the crash loop, whatever the column says (measured: `Error` in every
sample of the final runs). While the container is shown terminated, plain `kubectl logs` returns the dead
container's output; `--previous` failed then, and worked only while the pod was waiting in back-off.

</details>

<details markdown="1"><summary>2. Exit code 128 with reason StartError, and empty logs. What happened?</summary>

The runtime could not start the process: in the lab, a command that did not exist; the reason is in
`lastState.message`.

</details>

<details markdown="1"><summary>3. Which one pair of requests separates a DNS failure from an application failure?</summary>

The same request from the same pod by Service name and by ClusterIP: by name failed, by IP got 200.

</details>

<details markdown="1"><summary>4. A node is NotReady and its pods still show 1/1 Running. Is the Service still serving them?</summary>

No: the node lifecycle controller set their Ready condition to False, the EndpointSlice marked them not
ready, and the Service refused connections, although the containers were still running.

</details>

<details markdown="1"><summary>5. A deleted namespace has been Terminating for an hour. What do you look at?</summary>

Its `status.conditions`: a discovery failure names the API group that cannot be listed (in the lab an
unavailable APIService); content or finalizer conditions name objects still holding finalizers. Fix the
APIService or those objects' controllers.

</details>

## Sources

- Kubernetes documentation: debug pods, debug Services, debug running pods (`kubectl debug`).
  <https://kubernetes.io/docs/tasks/debug/debug-application/>
- Kubernetes documentation: pod lifecycle (container states, restart back-off).
  <https://kubernetes.io/docs/concepts/workloads/pods/pod-lifecycle/>
- kubectl's pod printer (how STATUS is computed), `pkg/printers/internalversion/printers.go` at
  release-1.37. <https://github.com/kubernetes/kubernetes/blob/release-1.37/pkg/printers/internalversion/printers.go>
- Kubernetes documentation: dynamic admission control (`failurePolicy`, timeouts).
  <https://kubernetes.io/docs/reference/access-authn-authz/extensible-admission-controllers/>
- Kubernetes documentation: API Priority and Fairness (headers, metrics).
  <https://kubernetes.io/docs/concepts/cluster-administration/flow-control/>
- Kubernetes documentation: taints and tolerations (the 300 s default tolerations), kube-controller-manager
  (`--node-monitor-grace-period`), non-graceful node shutdown (the out-of-service taint).
  <https://kubernetes.io/docs/concepts/scheduling-eviction/taint-and-toleration/>,
  <https://kubernetes.io/docs/reference/command-line-tools-reference/kube-controller-manager/>,
  <https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/>
- Kubernetes documentation: feature gates (`ConsistentListFromCache`).
  <https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/>
- etcd documentation: maintenance (space quota, alarms, defragmentation). <https://etcd.io/docs/v3.6/op-guide/maintenance/>
- CoreDNS documentation: the `loop` plugin. <https://coredns.io/plugins/loop/>
- Earlier chapters' measurements: C4, C5, C6, C7, C8, C9, C12, C13, C14, C18, C20, C23, and B6.
