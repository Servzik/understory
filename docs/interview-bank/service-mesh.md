# Interview bank: Service mesh

Entries for chapter C16. Answer aloud before opening each block. Tags use the format `track · level · topic`.
Entries are added with each chapter; questions worked inside a chapter's interview section are not
repeated here. Numbers quoted come from the handbook's lab on one kind node (Istio 1.32.0, Fortio 1.69.5),
so use them as orderings, not as benchmarks.

---

### MESH-01 Do we need a service mesh?

`Platform, SRE · senior · adoption`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Starting from the problem rather than the product.

**Strong spoken answer.** I ask which of three problems we actually have: encryption and workload identity between
services (mTLS, often a compliance requirement), consistent L7 traffic control (retries, timeouts, canary splits
across languages), or uniform telemetry for service-to-service calls. If it is only encryption and L4
authorisation, ambient mode's ztunnel or a CNI with transparent encryption may be enough. If it is L7 control for
a handful of services, libraries or a gateway may be cheaper. A mesh pays off when many teams in many languages
need the same controls and a platform team can own its upgrades. I would also price the cost: in a lab the
sidecar path multiplied the median latency of a trivial echo service by 2.7 to 4.5 across runs, and every pod
carried about 30 MiB more memory.

**Follow-up chain.**

1. *Who owns it?* A platform team with on-call, an upgrade calendar and a rollback plan; the mesh is now in every request path.
2. *What would make you say no?* A small number of services in one language and no compliance driver.

**Weak answer and red flags.** "Everyone uses Istio." No mention of operating cost or of what problem it solves.

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>

### MESH-02 How does traffic get into the sidecar without changing the application?

`Platform, SRE · fundamental · traffic capture`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing it is iptables in the pod's network namespace, not magic.

**Strong spoken answer.** Injection adds an init step (an init container, or the istio-cni node agent) that writes
NAT rules inside the pod's network namespace: inbound TCP is redirected to Envoy's port 15006, outbound TCP to
15001. Envoy runs as UID 1337, and the rules exempt that UID so the proxy's own outbound connections are not
captured again. I saw exactly these rules with `iptables-save` from the node inside a meshed pod's namespace, and
none in an unmeshed pod.

**Follow-up chain.**

1. *Why does that matter for debugging?* Traffic from UID 1337 or to excluded ports skips the proxy; an app running as 1337 would bypass the mesh.
2. *Why istio-cni?* So application pods do not need `NET_ADMIN` for an init container.

**Weak answer and red flags.** "The proxy is a DNS trick" or "Kubernetes routes it to the sidecar".

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>

### MESH-03 What does ambient mode remove, and what does it keep?

`Platform · senior · ambient`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The split between L4 and L7.

**Strong spoken answer.** It removes the per-pod Envoy. A per-node ztunnel (Rust, L4 only) gives mTLS, workload
identity, L4 authorisation and L4 telemetry; it does not parse HTTP. L7 features (HTTP routing, retries, L7
authorisation) need a waypoint, which is Envoy again, deployed per namespace or per service. So ambient keeps the
security baseline cheaply and makes you pay for L7 only where you use it. In the lab, ztunnel alone added
0.6 to 0.9 ms at the median, the sidecar path 1.0 to 2.2 ms, and the path through a waypoint was the slowest of all.

**Follow-up chain.**

1. *Is traffic still captured with iptables?* Yes, istio-cni writes redirect rules in the pod's namespace, and ztunnel listens inside that namespace (seen with `ss`).

**Weak answer and red flags.** "Ambient has no proxy" or "ambient gives the same features for free".

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>

### MESH-04 p99 doubled after enabling the mesh. Where do you look?

`SRE · senior · latency`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Separating proxy cost from proxy configuration problems.

**Strong spoken answer.** First, how many proxy hops: sidecar mode adds two Envoys per call (client and server), and
a waypoint adds one more; for a fast service the fixed cost per hop is a large fraction of the request. Then the
proxy's resources: CPU limits on the sidecar cause throttling, and Istio's own docs say telemetry filters have a
moderate impact on latency. Then behaviour that changed with the mesh: retries and timeouts that the mesh now adds,
connection pooling, and mTLS handshakes on new connections. I compare per-hop latency from proxy metrics with the
application's own timing to see whether the time is in the proxy or upstream.

**Follow-up chain.**

1. *Cheapest mitigation?* Remove the proxy from paths that do not need L7: ambient ztunnel for L4, waypoint only where needed.
2. *Is throttling visible?* Container CPU throttling metrics (`container_cpu_cfs_throttled_periods_total`) on `istio-proxy`.

**Weak answer and red flags.** Blaming the network without measuring per hop.

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md), [G12](../07-observability-sre/12-capacity-load-testing.md).

</details>

### MESH-05 We set STRICT mTLS. What breaks, and how do you roll it out?

`Security, Platform · senior · mTLS`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** PERMISSIVE as a migration mode.

**Strong spoken answer.** STRICT rejects plaintext, so every client outside the mesh breaks: in the lab a client in an
unmeshed namespace got a connection reset from both a sidecar and an ambient server, while meshed clients got 200.
Typical casualties are jobs in unmeshed namespaces, node-level health checks, and things that call pod IPs from
outside. I start in PERMISSIVE (the default when nothing is set), use telemetry to find plaintext callers, mesh or
exempt them, then switch namespaces to STRICT one at a time.

**Follow-up chain.**

1. *Can ambient use DISABLE?* No; Istio's reference says DISABLE is not supported in ambient mode.

**Weak answer and red flags.** Turning on STRICT mesh-wide on day one.

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>

### MESH-06 An L7 DENY policy in ambient mode blocks nothing. Why?

`Security · staff · ambient authorisation`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing where each rule is enforced.

**Strong spoken answer.** Bound with a workload selector, the policy is enforced by the receiving ztunnel, which cannot
read HTTP. Istio's docs say ztunnel skips rules with L7 attributes: an ALLOW with only L7 rules then denies
everything, and a DENY with only L7 rules allows everything. I measured both: `ALLOW methods: [GET]` reset even
GET, and `DENY paths: [/echo]` let `/echo` through with 200. The policy status said so, while the kubectl warning
printed on apply claimed the opposite for the DENY. The fix is a waypoint and a policy attached with `targetRefs`.

**Follow-up chain.**

1. *How do you catch this in CI?* Read the policy's status conditions after apply, and test the denied request, not only the allowed one.

**Weak answer and red flags.** Assuming the same AuthorizationPolicy behaves identically in sidecar and ambient modes.

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>

### MESH-07 Your waypoint enforces an L7 policy. Can a client get around it?

`Security · staff · waypoint bypass`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The waypoint is an intent, not a guarantee.

**Strong spoken answer.** Yes. A waypoint handles service traffic by default, so a request to the pod IP goes from
ztunnel to the pod directly. In the lab `/debug` got 403 through the Service and 200 by pod IP. Istio's docs list
this and a missing waypoint as cases where ztunnel routes around it rather than failing. The fix is an L4
policy on the workload that allows only the waypoint's identity; after it, the request by pod IP was reset and
the Service path still worked.

**Follow-up chain.**

1. *Why does that policy work without a waypoint?* It is L4 (a principal), so ztunnel enforces it.

**Weak answer and red flags.** "Traffic always goes through the waypoint once the label is set."

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>

### MESH-08 What is workload identity in a mesh?

`Security · fundamental · identity`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** SPIFFE identities from service accounts.

**Strong spoken answer.** istiod acts as a certificate authority and issues each workload a short-lived X.509
certificate whose SPIFFE ID is derived from its namespace and service account, such as
`spiffe://cluster.local/ns/ambient/sa/waypoint`. mTLS authenticates both sides with these certificates, so
authorisation can name a principal instead of an IP address. In sidecar mode Envoy holds the certificate; in
ambient mode ztunnel holds certificates for the pods on its node.

**Follow-up chain.**

1. *Why is per-node certificate holding a concern?* A compromised ztunnel can act for every pod on its node, a wider blast radius than one sidecar.

**Weak answer and red flags.** Identity by IP address or by pod name.

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md), [F9](../06-devsecops-supply-chain/09-secrets-vault-eso-sops.md).

</details>

### MESH-09 What is xDS?

`Platform · fundamental · control plane`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** How configuration reaches proxies.

**Strong spoken answer.** The family of discovery APIs Envoy uses to receive listeners, routes, clusters and endpoints
from a control plane over gRPC streams. istiod watches Kubernetes (Services, endpoints, Istio resources),
translates them and pushes them to every proxy. Istio's performance docs say istiod's CPU grows with the rate of
deployment and configuration changes and the number of connected proxies, and that proxy memory grows with the
configuration each proxy holds, which is why large meshes scope configuration (the Sidecar resource, or
`discoverySelectors`).

**Follow-up chain.**

1. *What happens if istiod is down?* Proxies keep their last configuration; new pods and changes stall, and certificates eventually expire.

**Weak answer and red flags.** "The proxies read the Kubernetes API directly."

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>

### MESH-10 Istio or Linkerd?

`Platform · senior · product choice`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Comparing on criteria, not loyalty.

**Strong spoken answer.** Linkerd uses its own small Rust proxies as sidecars and aims for simplicity with automatic
mTLS; Istio uses Envoy, has a wider feature set (rich traffic management, extensions, egress gateways,
multi-cluster) and offers ambient mode without sidecars. I would compare on our requirements (L4 only or L7,
multi-cluster, VM workloads), the team's capacity to operate it, upgrade experience, and licence and support terms
for the distribution we would run, and I would measure the overhead on our own services rather than trust
anyone's benchmark, including the vendors'.

**Follow-up chain.**

1. *What did you measure?* The handbook lab measured only Istio; a fair comparison runs both on the same nodes and load.

**Weak answer and red flags.** Quoting a vendor's benchmark as settled fact.

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>

### MESH-11 A pod's app starts before its sidecar is ready and its first calls fail. Fix?

`SRE · senior · startup ordering`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Sidecar lifecycle.

**Strong spoken answer.** With a classic sidecar, outbound traffic is already redirected to Envoy before Envoy has its
configuration, so early calls fail. Options: run the proxy as a Kubernetes native sidecar (an init container with
`restartPolicy: Always`, which starts before the app and stops after it), or Istio's option to hold the
application until the proxy is ready. Jobs have the mirror problem: the sidecar keeps the pod alive after the main
container exits, which native sidecars also fix (the Kubernetes docs say a sidecar does not prevent a Job from
completing). In the handbook lab, Istio 1.32 on Kubernetes 1.37 already injected `istio-proxy` as a native sidecar,
so first I would check the pod spec. Ambient mode avoids both problems because there is no per-pod proxy.

**Follow-up chain.**

1. *And at shutdown?* The proxy must outlive the app's draining; native sidecars stop after the main containers.

**Weak answer and red flags.** "Add a sleep to the entrypoint."

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md), [C10](../03-kubernetes/10-workloads.md).

</details>

### MESH-12 How do you upgrade a mesh without an outage?

`Platform · staff · upgrades`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Control plane and data plane are upgraded separately.

**Strong spoken answer.** Run the new control plane next to the old one (Istio revisions with revision tags), move
namespaces to it a few at a time, and restart workloads so their sidecars pick up the new proxy, watching error
rates per namespace; roll back by moving the tag. In ambient mode the data plane is per node, so a ztunnel upgrade
touches every pod on a node at once: drain the node first, or follow the project's documented ztunnel upgrade
procedure. Check the supported version skew between control and data plane before starting.

**Follow-up chain.**

1. *Why is sidecar upgrade slow?* Every pod has to restart to get the new proxy.

**Weak answer and red flags.** An in-place upgrade of the only control plane on a Friday.

**Chapter:** [C16](../03-kubernetes/16-service-mesh.md).

</details>
