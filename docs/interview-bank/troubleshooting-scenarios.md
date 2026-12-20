# Troubleshooting scenarios

Each scenario gives the report as an interviewer would say it, the reasoning path an expert follows,
the commands at each step and the usual root causes in order of likelihood. Practise by talking
through the reasoning aloud before opening the answer. Interviewers score the *order* of your
checks and whether each check would actually split the hypotheses.

Thirteen scenarios so far (six from the pilot, six from C27). More are added with each part.

---

### TS-01 "We get 502s, but only during deploys."

`SRE, Platform · senior · request path`

<details markdown="1"><summary>Reasoning path</summary>

1. **Confirm the correlation.** Overlay deploy events (pod deletions) on the 502 rate. If the errors
   align with pod terminations, not creations, suspect the shutdown race; if with creations, suspect
   the start-up race.
2. **Find who generated the 502.** The outermost proxy's access log: upstream address and upstream
   time. A 502 with zero upstream bytes to the IP of a pod that was terminating is the signature.
3. **Check the pod spec.** Is there a `preStop` delay? Is `terminationGracePeriodSeconds` longer
   than it plus the longest request?
4. **Check the process.** Does the application receive `SIGTERM`? If termination always takes the
   full grace period, PID 1 is probably a shell that does not forward signals.
5. **Check the load balancer.** With IP targets: is the deregistration delay sane, and are readiness
   gates on so new pods are not counted as available before the balancer considers them healthy?

**Root causes, most likely first.** No `preStop` delay; app exits immediately on `SIGTERM`; signals
not reaching the app; no readiness gates on a cloud load balancer with IP targets; `maxUnavailable`
too high for the warm-up time.

**Fix.** `preStop` sleep, graceful `SIGTERM` handling, adequate grace period, readiness gates; then a
deploy-under-load test to prove it. Chapter [B6](../02-life-of-a-request/06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race).

</details>

---

### TS-02 "DNS takes five seconds, intermittently."

`SRE, Platform · senior · DNS`

<details markdown="1"><summary>Reasoning path</summary>

1. **Take the number seriously.** Exactly five seconds is the glibc resolver timeout. Something is
   being dropped and retried, not merely slow.
2. **Is a resolver dead?** Check each `nameserver` in the pod's `/etc/resolv.conf` and the CoreDNS
   pods' health. A dead first nameserver costs five seconds per lookup.
3. **Is it the conntrack race?** On the node: `conntrack -S`, watch `insert_failed`. Check the node
   kernel version. A latency histogram with a second mode at +5 s and rising `insert_failed`
   confirms it.
4. **Is it load?** CoreDNS CPU, throttling and the share of NXDOMAIN answers (`ndots` amplification).

**Root causes, most likely first.** The parallel A/AAAA conntrack race on older kernels; a dead or
overloaded upstream; CoreDNS CPU-throttled; packet loss on the path to CoreDNS.

**Fix.** NodeLocal DNSCache (removes DNAT and conntrack from the path); `options single-request` for
glibc images (`single-request-reopen` only softens the race); reduce query volume with connection reuse and `ndots`; give CoreDNS enough replicas
and CPU. Chapter [B6](../02-life-of-a-request/06-failures-and-timing.md#10-the-five-second-dns-delay).

</details>

---

### TS-03 "Users see intermittent 502s from the ALB, mostly at night."

`SRE, DevOps · senior · AWS, load balancing`

<details markdown="1"><summary>Reasoning path</summary>

1. **The inverse relationship with traffic points at idle connections.**
2. **ALB access logs:** `elb_status_code` 502 with `target_status_code` `-` means the ALB generated
   it; a target processing time near zero means the target never handled a request.
3. **Compare timeouts.** ALB idle timeout (60 s default) against the target's keep-alive timeout.
4. **Prove it if needed.** Capture on a target: FIN from the app, then a request from the ALB on the
   same connection, then RST.

**Root cause.** Target keep-alive shorter than the ALB idle timeout.

**Fix.** Raise the application's keep-alive above 60 s (and any related headers timeout). Then audit
every sender-receiver pair along the path with the same rule.
Chapter [B7](../02-life-of-a-request/07-aws-variant.md#timeouts-to-line-up).

</details>

---

### TS-04 "Requests with small bodies work; large uploads hang forever."

`Network, Platform · senior · MTU`

<details markdown="1"><summary>Reasoning path</summary>

1. **Small works, large hangs, no error:** suspect an MTU black hole before anything in the
   application.
2. **Measure the path MTU.** `ping -M do -s 1472 <dest>` and smaller sizes; `tracepath`.
3. **Find the narrow link.** Overlay (VXLAN takes 50 bytes), VPN or tunnel; compare interface MTUs on
   pod, node and tunnel.
4. **Find who drops the ICMP.** Security groups, firewalls or NACLs blocking ICMP type 3 code 4.
5. **Confirm in a capture.** Full-size segments retransmitted repeatedly with no ACK.

**Fix.** Correct the pod MTU in the CNI configuration; allow ICMP "fragmentation needed"; or clamp
the MSS at the tunnel. Chapter [B6](../02-life-of-a-request/06-failures-and-timing.md#8-mtu-black-holes).

</details>

---

### TS-05 "Random connection timeouts, but only from pods on one node."

`SRE, Platform · senior · node networking`

<details markdown="1"><summary>Reasoning path</summary>

1. **Scope.** One node, all pods on it, all destinations: a node-level resource, not an application.
2. **conntrack.** `dmesg` for "nf_conntrack: table full"; `conntrack -C` against
   `nf_conntrack_max`.
3. **kube-proxy and CNI health on that node.** Are rules current? Is the CNI agent running?
4. **Ports.** If timeouts are to one destination only, check source-port exhaustion.
5. **Hardware and kernel.** Interface errors and drops (`ip -s link`), softirq saturation on one CPU.

**Root causes, most likely first.** conntrack table full from connection churn or DNS traffic; a
stuck kube-proxy or CNI agent; port exhaustion; NIC or kernel problems.

**Fix.** Raise the limit and alert on the ratio; reduce churn; NodeLocal DNSCache; restart or
replace the node if an agent is wedged. Chapter [B6](../02-life-of-a-request/06-failures-and-timing.md#6-conntrack-table-exhaustion).

</details>

---

### TS-06 "p99 latency doubled after we enabled the service mesh."

`SRE, Platform · staff · service mesh`

<details markdown="1"><summary>Reasoning path</summary>

1. **Separate added latency from changed behaviour.** Compare per-hop timings: application handler
   time against proxy-reported upstream and downstream time.
2. **Proxy CPU.** Sidecars with low CPU limits are throttled under load, and throttling shows up as
   tail latency. Check the container's CFS throttling metrics.
3. **Connection behaviour.** Did connection reuse change? Proxies with small pools or short idle
   timeouts create new mTLS connections, each costing a handshake.
4. **Retries and timeouts.** Default mesh retries can amplify slowness; check retry counts.
5. **Protocol detection.** A proxy that mis-detects a protocol may treat HTTP/2 as opaque TCP, losing
   per-request balancing.

**Root causes, most likely first.** Throttled sidecar CPU; loss of connection reuse; retries;
misconfigured protocol detection; the inherent two extra hops (a few milliseconds, rarely a doubling).

**Fix.** Right-size proxy resources, tune pools, review retry policy, name ports with their
protocol; consider ambient mode to remove the per-pod proxies. Chapter
[B5](../02-life-of-a-request/05-pod-network-and-container.md#service-mesh-on-the-path).

</details>

### TS-07 "Pods are stuck in Terminating."

`SRE, Platform · senior · kubelet, finalizers`

<details markdown="1"><summary>Reasoning path</summary>

1. **How long, and how many?** One pod for longer than its grace period, or every pod on one node?
   `kubectl get pod -o wide` gives the node; `deletionTimestamp` is the deadline, so a pod past it is
   genuinely stuck.
2. **Is the node alive?** `kubectl get node`: if it is `NotReady`/`Unknown`, the kubelet cannot finish
   the termination and the API object waits. Check the node Lease's `renewTime`.
3. **Finalizers?** `kubectl get pod -o jsonpath='{.metadata.finalizers}'`: a controller that owns one
   (job tracking, a storage or security operator) may be down.
4. **On the node.** Kubelet log for the pod (`journalctl -u kubelet | grep POD`), `crictl ps -a`: a
   container the runtime cannot stop (a process in uninterruptible I/O on a dead NFS or block device),
   a volume that will not unmount, a hung runtime (`PLEG is not healthy`).
5. **Only then force.** `kubectl delete --force --grace-period=0` removes the object but does not stop
   anything on an unreachable node; for StatefulSets confirm the node is down first, or use the
   `node.kubernetes.io/out-of-service` taint.

**Root causes, most likely first.** Node down or partitioned; a finalizer whose controller is gone;
volume unmount stuck on dead storage; a hung container runtime.

**Fix.** Recover or remove the node; restore the controller behind the finalizer; fix the storage; force
deletion only with the duplicate-identity risk understood. Chapters
[C8](../03-kubernetes/08-kubelet.md#what-kubectl-delete-pod-does),
[C7](../03-kubernetes/07-controllers.md#finalizers).

</details>

---

### TS-08 "The new pods are Pending and the deploy is stuck."

`SRE, Platform · fundamental · scheduling, storage`

<details markdown="1"><summary>Reasoning path</summary>

1. **Read the scheduler's verdict.** `kubectl describe pod`: the `PodScheduled` condition and the
   `FailedScheduling` event count nodes per reason. In the C27 lab a 64-CPU request on 32-CPU nodes gave
   "0/2 nodes are available: 1 Insufficient cpu, 1 node(s) had untolerated taint(s)".
2. **Follow what it names.** Insufficient CPU or memory: `kubectl describe node` (allocatable and the
   requests already placed), and the pod's requests for a typo (`64` instead of `64m`). Unbound PVC:
   `kubectl get pvc` and its events; in the lab a missing class gave `storageclass.storage.k8s.io
   "fast-ssd" not found`. Taints, affinity, topology spread: the node labels and taints.
3. **Is something supposed to add capacity?** If a cluster autoscaler or Karpenter runs, its events on
   the pod say whether a new node would fit and why not.
4. **Rule out admission.** Quota and policy failures never create the pod; they show on the ReplicaSet's
   events (`FailedCreate`), not as Pending.

**Root causes, most likely first.** Requests too large for any node's free allocatable; a PVC that cannot
bind (class, zone, provisioner); taints without tolerations; affinity or spread that cannot be met; the
autoscaler at its maximum or unable to provision the instance type.

**Fix.** What the message names. Chapters [C27](../03-kubernetes/27-troubleshooting.md#pending),
[C6](../03-kubernetes/06-scheduler.md), [C18](../03-kubernetes/18-storage.md).

</details>

---

### TS-09 "A pod keeps restarting, and the logs are empty."

`SRE, Platform, Backend · fundamental · kubelet, containers`

<details markdown="1"><summary>Reasoning path</summary>

1. **Exit code and reason first.** `kubectl describe pod`: `Last State: Terminated`, reason and exit
   code. 137 with `OOMKilled` is memory; 137 with `Liveness probe failed` events is a liveness kill;
   another code is the application's own exit.
2. **The right logs.** While the container is shown terminated (the STATUS column often reads `Error`
   rather than `CrashLoopBackOff`; measured in C27), plain `kubectl logs` returns the container that just
   died, and `--previous` can fail; once it is running again, `--previous` gives the dead one.
3. **Still nothing?** The process may die before logging: check the command and arguments, the image's
   entrypoint, file permissions, and missing configuration (`kubectl get pod -o yaml` for env and
   mounts). Run the image with a shell: `kubectl debug POD -it --copy-to=dbg --container=c -- sh`.
4. **Start-up dependencies.** An application that exits when its database is unreachable crash-loops
   for as long as the database is down; its last log line usually says so.

**Root causes, most likely first.** Configuration missing or wrong; a dependency unreachable at
start-up; a liveness probe that kills a slow starter (C8); OOM (C9); a wrong command.

**Fix.** What the exit code and logs say; a startup probe for slow starters; retries inside the
application. Chapters [C27](../03-kubernetes/27-troubleshooting.md#crashloopbackoff),
[C8](../03-kubernetes/08-kubelet.md#probes).

</details>

---

### TS-10 "The Service returns connection refused, but the pods are Running."

`SRE, Platform · senior · Services`

<details markdown="1"><summary>Reasoning path</summary>

1. **How fast does it fail?** An immediate refusal to a ClusterIP means no ready endpoints: kube-proxy's
   REJECT rule answered in under a millisecond in C12 and C27. A timeout points elsewhere (policy, a node,
   the CNI).
2. **The endpoints.** `kubectl get endpointslices -l kubernetes.io/service-name=SVC`: empty means the
   selector matches no pod, or none is ready. In the C27 lab the selector said `app: wbe`.
3. **Selector against labels.** `kubectl get svc SVC -o jsonpath='{.spec.selector}'` and `kubectl get
   pods --show-labels`.
4. **Ready?** `0/1` pods and `Unhealthy` events mean readiness; check the probe and what the readiness
   endpoint depends on.
5. **Endpoints exist and are ready?** Then the pod itself refuses: compare `targetPort` with the port
   the process listens on (`kubectl exec` and `ss -ltn`, or the image's documentation).

**Root causes, most likely first.** Selector and labels do not match (a rename in one place); pods not
ready; `targetPort` wrong; all pods on a node that went NotReady.

**Fix.** Fix the selector, labels, probe or port; alert on Services with no ready endpoints. Chapters
[C27](../03-kubernetes/27-troubleshooting.md#a-service-that-refuses-connections-no-endpoints),
[C12](../03-kubernetes/12-services.md).

</details>

---

### TS-11 "A node went NotReady."

`SRE, Platform · senior · kubelet, nodes`

<details markdown="1"><summary>Reasoning path</summary>

1. **What does the condition say?** `kubectl describe node`: `NodeStatusUnknown: Kubelet stopped
   posting node status.` (measured in C27 and C8) means the control plane hears nothing: the kubelet is
   down or the node is unreachable. A `KubeletNotReady` message means the kubelet is alive and names the
   problem (runtime, CNI, PLEG).
2. **On the node.** `systemctl status kubelet`, `journalctl -u kubelet` (certificate expiry, a bad
   configuration after an upgrade, the runtime socket), `crictl ps`, disk (`df`), memory, the kernel log.
   With no access: the cloud console's instance status and serial log.
3. **Impact.** The node is tainted `unreachable` at once; its pods stay `Running` in the API with their
   containers still running, are marked not ready (so they leave Services), and are evicted after their
   300 s toleration. Is anything single-replica or a StatefulSet on it?
4. **Many nodes at once?** A network partition or a control-plane problem, not the nodes; eviction
   slows or stops when a zone is mostly unhealthy.

**Root causes, most likely first.** The kubelet stopped or crash-looping (certificates, configuration,
upgrades); the runtime hung; disk or memory pressure; the node or its network gone.

**Fix.** Restart and repair the kubelet or runtime; replace the node (cordon, drain, delete) if it is
broken; for a StatefulSet on a dead node, the `node.kubernetes.io/out-of-service` taint once the node is
confirmed off. Chapters [C27](../03-kubernetes/27-troubleshooting.md#a-notready-node),
[C8](../03-kubernetes/08-kubelet.md#node-heartbeats-and-notready), [C23](../03-kubernetes/23-cluster-operations.md).

</details>

---

### TS-12 "Every `kubectl apply` in one namespace fails with an internal error."

`SRE, Platform · senior · admission`

<details markdown="1"><summary>Reasoning path</summary>

1. **Read the whole error.** "failed calling webhook NAME" is an admission webhook; the rest of the
   message says why (in the C27 lab: `service "policy" not found`; otherwise connection refused, a
   timeout, a certificate error).
2. **Find it.** `kubectl get validatingwebhookconfigurations,mutatingwebhookconfigurations`; match the
   webhook name; read its `rules`, `namespaceSelector`, `failurePolicy` and `timeoutSeconds`. Its scope
   explains why only some namespaces or resources fail (measured: writes outside its selector worked).
3. **Its backend.** The Service, EndpointSlice and pods behind `clientConfig`, and the `caBundle` against
   the serving certificate.
4. **Unblock.** Restore the backend. If that will take time and the policy is not critical, set
   `failurePolicy: Ignore` or delete the configuration (and recreate it after); write down that you did.

**Root causes, most likely first.** The webhook's pods down or not ready (often after a node drain or an
upgrade); an expired or rotated certificate not matching `caBundle`; a NetworkPolicy blocking the API
server; a webhook slower than its timeout.

**Fix.** Run webhooks with replicas and a PodDisruptionBudget; exclude `kube-system` and their own
namespace; short timeouts; alert on admission webhook rejections. Chapters
[C27](../03-kubernetes/27-troubleshooting.md#a-webhook-outage),
[C4](../03-kubernetes/04-api-server.md#admission-mutate-validate-the-schema-validate-with-policy).

</details>

---

### TS-13 "Nothing can resolve names, cluster-wide."

`SRE, Platform · senior · DNS`

<details markdown="1"><summary>Reasoning path</summary>

1. **By name and by IP from one pod.** If the ClusterIP answers and the name does not, it is DNS. In the
   C27 lab, with CoreDNS at zero, curl by name failed (exit 6) and by IP got 200.
2. **CoreDNS itself.** `kubectl -n kube-system get pods -l k8s-app=kube-dns`, the `kube-dns`
   EndpointSlice, CoreDNS logs (`forward` errors, `SERVFAIL`, plugin errors after a ConfigMap change),
   CPU throttling and OOM kills.
3. **The shape of the failure.** Instant failures for glibc clients mean no CoreDNS endpoints (REJECT;
   C13); timeouts mean CoreDNS exists but does not answer, or packets to it are dropped (policy, conntrack,
   the node). Client libraries differ: the lab's curl image waited about five seconds where glibc failed
   in a millisecond.
4. **Recent changes.** The CoreDNS ConfigMap, a NetworkPolicy on port 53, a node pool change that moved
   both CoreDNS pods, an upstream resolver.

**Root causes, most likely first.** CoreDNS overloaded or throttled (often `ndots:5` amplification); a
bad CoreDNS configuration; a policy blocking DNS; the upstream resolver down; all replicas on one failed
node.

**Fix.** Restore CoreDNS (scale, revert the configuration, raise limits); spread its replicas;
NodeLocal DNSCache; lower query volume. Chapters [C27](../03-kubernetes/27-troubleshooting.md#dns-down),
[C13](../03-kubernetes/13-dns.md).

</details>

---

### TS-14 "Training got 40% slower overnight, and nothing was deployed."

`SRE, ML platform · senior · GPU training`

<details markdown="1"><summary>Reasoning path</summary>

1. **Is it every rank or one?** Step time is the same on every rank in synchronous training, so compare per-rank
   compute (or wait) time. In the H10 lab, eight ranks all took 85 ms while one did 80 ms of compute and the rest 40.
2. **The suspect rank's GPU.** `nvidia-smi --query-gpu=clocks.sm,power.draw,temperature.gpu,clocks_event_reasons.active`
   and the individual reasons: power cap, thermal or hardware slowdown; then ECC and `remapped_rows`; then the kernel
   log for `NVRM: Xid`.
3. **The network.** NCCL bus bandwidth against the usual value, a degraded NVLink (Xid 74) or NIC, a congested switch
   port.
4. **The input.** That rank's data loading: GPU-only step time against the real one (H9).

**Root causes, most likely first.** One throttled or degraded GPU (cooling, power, a pending reset); a degraded link
or NIC; a slow input pipeline on one host; a noisy neighbour.

**Fix.** Cordon the node, let the job checkpoint under its PodDisruptionBudget, restart on healthy nodes, and reset
or repair the bad node with DCGM validation before it returns. Chapters
[H10](../08-ai-gpu-infra/10-gpu-failures-remediation.md), [H9](../08-ai-gpu-infra/09-storage-networking-training.md).

</details>

---

### TS-15 "Service A cannot reach service B."

`Network, SRE · senior · methodology`

<details markdown="1"><summary>Reasoning path</summary>

1. **Scope and change.** Who is affected, since when, what changed (deploys, DNS, routing, firewall, certificates).
2. **Name.** Does A resolve B to the right address? In the I11 lab a wrong `/etc/hosts` entry sent every later test
   to the wrong host.
3. **Route and reach.** `ip route get`, ping, traceroute: where does the path stop? Then ask that hop's routing table.
4. **Port.** Refused at once means B's host is reachable and nothing listens; a timeout with working ping means a
   filter.
5. **Size and application.** Large transfers (MTU), TLS, HTTP status and logs.

**Root causes, most likely first.** A recent change (security group, NetworkPolicy, DNS record), the service down or
listening on the wrong address, a filtered route, an MTU problem through an overlay or VPN.

**Fix.** Whatever the first failing layer shows; then add a synthetic probe so the next occurrence is caught by
monitoring. Chapter [I11](../09-network-engineering/11-network-troubleshooting.md).

</details>

---

### TS-16 "Small API calls work, but uploads and big responses hang."

`Network · senior · MTU`

<details markdown="1"><summary>Reasoning path</summary>

1. **Confirm the size dependence.** Request a small and a large object; in the I11 lab the 100 kB response returned
   its HTTP 200 header and then no body.
2. **Probe the path MTU.** DF probes of decreasing size from both ends (`ping -M do -s`, or `vx_mtu.py` from I4).
3. **Look for encapsulation.** VXLAN (50 bytes, I4), VPNs, GRE or IPsec on the path.
4. **Check ICMP.** Is "fragmentation needed" filtered anywhere, so senders never learn the smaller MTU?

**Root causes, most likely first.** An overlay or tunnel with an unadjusted MTU, ICMP blocked by a firewall, an
interface with a mismatched MTU.

**Fix.** Allow ICMP type 3 code 4, clamp TCP MSS on the tunnel, raise the underlay MTU or lower the tenant MTU.
Chapters [I4](../09-network-engineering/04-vxlan-evpn-sdn.md), [I11](../09-network-engineering/11-network-troubleshooting.md).

</details>

---

### TS-17 "About half the requests to our anycast service time out."

`Network · senior · anycast`

<details markdown="1"><summary>Reasoning path</summary>

1. **Which clients and which PoP?** Probes from several networks; responses carry a PoP identifier.
2. **Is a PoP announcing while unhealthy?** In the I7 lab a PoP whose service had died kept its route, and the flows
   routed there were lost until the route was withdrawn.
3. **Is it per flow?** If retries sometimes work, ECMP inside a provider may be splitting flows across PoPs.

**Root causes, most likely first.** A PoP announcing without a health check, a partial failure behind one PoP, a
route change moving long-lived connections.

**Fix.** Withdraw the bad PoP; tie announcements to health checks; drain in stages. Chapter
[I7](../09-network-engineering/07-cdn-anycast.md).

</details>

---

### TS-18 "Since the spine maintenance, traffic was lost for several seconds every time."

`Network · senior · operations`

<details markdown="1"><summary>Reasoning path</summary>

1. **How was the device taken out?** Shutting it or its sessions down is a failure: neighbours keep sending until
   detection (I1 and I2 labs: about 9 s with BGP's hold timer, about 1 s with BFD).
2. **Was it drained first?** Graceful shutdown or prepending moves traffic before the work (I2 lab: no probe lost).
3. **Detection settings.** BFD on every session? Link-down detection through intermediate devices?

**Root causes, most likely first.** No drain step in the runbook, BFD missing, hold timers at defaults.

**Fix.** Drain with the graceful-shutdown community or prepending, verify traffic has moved, then work; enable BFD.
Chapters [I1](../09-network-engineering/01-clos-leaf-spine.md), [I2](../09-network-engineering/02-bgp.md).

</details>

---

### TS-19 "One of our eight training workers stopped responding and the other seven are hanging."

`SRE, ML platform · senior · distributed training`

<details markdown="1"><summary>Reasoning path</summary>

1. **One job or many?** Many jobs on one rack stopping together points to the network or storage.
2. **Which rank is not in the collective?** Step and phase per rank, or stack dumps. The seven that log timeouts are waiting.
3. **What state is that process in?** Gone (exit code), stopped (`T`), waiting in the kernel (`D`), or running somewhere else in the code.
4. **Its node.** Xids in the kernel log, `nvidia-smi`, memory, disk.
5. **All eight in the collective?** Then links, NCCL and the fabric.
6. **The checkpoint.** Was a save in progress, and is the newest one valid?
7. **Save the evidence, then restart.** A restart destroys stacks and recorder buffers.

**Root causes, most likely first.** A GPU or node fault, the process killed for memory, a blocked data loader or storage, ranks that issue
different collectives, the network.

**Fix.** Cordon the node if it is at fault, restart all workers from the newest valid checkpoint, and stop if the same step fails again. Then
add a watchdog on step and phase: in the H20 lab it named the worker in about 5 seconds. Chapter
[H20](../08-ai-gpu-infra/20-worker-failure-recovery.md).

</details>

---

### TS-20 "Training job success fell from 97% to 88% this week."

`SRE, ML platform · senior · SLOs`

<details markdown="1"><summary>Reasoning path</summary>

1. **Split by cause**: invalid configuration, user code, cancelled, infrastructure, unknown.
2. **If invalid configurations rose**: what did we release? SDK, template, validation rule, documentation.
3. **If user code rose**: one team, one base image, one library version?
4. **If infrastructure rose**: split by node, rack, storage system and hour. Repeats on one node mean it returned to service too early.
5. **If cancellations rose**: look at queue time. People cancel jobs that do not start.

**Root causes, most likely first.** A change in who submits what, our own release, one bad node or storage system, a quota change.

**Fix.** Depends on the branch. In any case, report platform reliability separately from the plain success rate. Chapter
[H21](../08-ai-gpu-infra/21-training-slos-fine-tuning.md).

</details>
