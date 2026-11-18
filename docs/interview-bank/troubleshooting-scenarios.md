# Troubleshooting scenarios

Each scenario gives the report as an interviewer would say it, the reasoning path an expert follows,
the commands at each step and the usual root causes in order of likelihood. Practise by talking
through the reasoning aloud before opening the answer. Interviewers score the *order* of your
checks and whether each check would actually split the hypotheses.

Seven scenarios so far (six from the pilot). More are added with each part.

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
