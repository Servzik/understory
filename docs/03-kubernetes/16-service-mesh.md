# C16 Service mesh: Istio (sidecar and ambient), Linkerd

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C11](11-cluster-networking.md) (CNIs, pod network namespaces), [C12](12-services.md) (Services,
kube-proxy), [C15](15-networkpolicy.md) (L3/L4 policy and its limits).

**Progress**

- [ ] I can explain how traffic reaches the proxy in sidecar and in ambient mode, down to the iptables rules
- [ ] I can say what a mesh costs in latency and memory, with numbers I measured, and why
- [ ] I can roll out STRICT mTLS without breaking callers outside the mesh
- [ ] I can say where an AuthorizationPolicy is enforced in ambient mode, and the two ways it silently fails
- [ ] I can answer "do we need a mesh?" from the problem, not the product

## Why this exists

A service mesh puts a proxy in the path of every service-to-service call to add mTLS identity, L7 traffic control and
uniform telemetry without changing application code. Interviews test whether you know the price and the
mechanism: *how does traffic get into the proxy? why did p99 double? what does ambient remove?* This chapter
measures them on one kind node with Istio 1.32.0, which runs both data plane modes in one cluster: the same
Fortio server and client in a namespace without a mesh, one with sidecars and one in ambient mode. Lab:
`labs/06-kubernetes-networking/run-c16.sh`, 2026-12-02, runs 2 to 4: run 1 failed on the lab's own check, which
expected the proxy among the regular containers (it is a native sidecar, below); run 2 reused run 1's cluster, runs 3
and 4 started from none.

## Mental model

```text
 control plane  istiod: watches Kubernetes, pushes config to proxies (xDS), issues workload certificates (SPIFFE IDs)
 sidecar mode   app <-> Envoy in the same pod; iptables in the pod netns: inbound -> 15006, outbound -> 15001
                every call: client Envoy -> server Envoy (two proxies, L7 everywhere)
 ambient mode   ztunnel per node (Rust, L4 only: mTLS via HBONE, L4 authz, L4 telemetry), listening inside each pod netns
                waypoint (Envoy) per namespace or service, only where L7 is needed
 policy         PeerAuthentication = mTLS mode (PERMISSIVE default, STRICT); AuthorizationPolicy = who may call what
                in ambient: selector -> enforced by ztunnel (L4 only); targetRefs -> enforced by the waypoint (L7)
```

## How it actually works

### Two data planes, one cluster (measured)

Istio was installed with `istioctl install --set profile=ambient`, which ran istiod, the istio-cni node agent and
ztunnel. Namespace `sidecar` carried the label `istio-injection: enabled`, namespace `ambient` the label
`istio.io/dataplane-mode: ambient`. The server pod spec after admission:

| Namespace | Init containers | Containers |
|---|---|---|
| `plain` | none | `fortio` |
| `sidecar` | `istio-validation`, then **`istio-proxy` with `restartPolicy: Always`** | `fortio` |
| `ambient` | none | `fortio` (unchanged: no proxy in the pod) |

The proxy was injected as a Kubernetes **native sidecar**: an init container with `restartPolicy: Always`, which
starts before the application containers and keeps running beside them. The first version of the lab looked for
`istio-proxy` among the regular containers and failed for that reason. The Kubernetes docs (sidecar containers are
stable since v1.33) say a sidecar in a Job's pod does not prevent the Job from completing, and that sidecars shut
down after the main containers; they also start before them. That addresses the two classic sidecar problems: the
application calling out before its proxy is ready, and Jobs that never finish. With istio-cni, the redirect rules
are written by a privileged node agent instead of an `istio-init` container needing `NET_ADMIN` and `NET_RAW` in
every pod; `istio-validation`, per Istio's CNI docs, checks that redirection is in place and blocks the pod from
starting if it is not (a pod scheduled before the node agent is ready would otherwise bypass the proxy).

### How traffic reaches the proxy (measured)

From the node, the lab ran `iptables-save` and `ss -ltnp` inside each server pod's network namespace (`nsenter`
with the container's PID):

| Pod | NAT redirect rules | Listening on 150xx ports |
|---|---|---|
| `plain` | none | none |
| `sidecar` | inbound TCP to **15006**, outbound TCP to **15001**; traffic from UID/GID **1337** (Envoy itself) exempt | `envoy` (15000, 15001, 15006, 15008, 15021, 15090), `pilot-agent` (15020) |
| `ambient` | inbound to **15006**, outbound to **15001**, DNS to 15053; packets carrying ztunnel's mark exempt | `ztunnel` (15001, 15006, 15008, 15053) |

The sidecar's rules exempt the proxy's own UID so that Envoy's outbound connections are not captured again; an
application that happened to run as UID 1337 would bypass the mesh. In ambient mode the striking detail is the
last column: a process running in the **ztunnel pod on the node** holds listening sockets **inside the
application pod's network namespace**. Istio's architecture docs describe exactly this: the HBONE tunnel is
encrypted and decrypted in the pod's own network namespace, with ztunnel doing the work from there. HBONE is
Istio's HTTP CONNECT-based tunnel carried over mTLS on port 15008.

### What it costs: latency and memory (measured)

Fortio sent 500 requests per second over 8 connections for 20 s to `/echo` on the server in the same namespace
(all requests returned 200):

| Path | p50 | p90 | p99 |
|---|---|---|---|
| No mesh | 0.58 ms | 1.05 ms | 1.91 ms |
| Ambient, ztunnel only (L4) | 1.21 ms | 1.88 ms | 2.68 ms |
| Sidecar (client Envoy + server Envoy) | 1.57 ms | 2.36 ms | 3.69 ms |
| Ambient with a waypoint (ztunnel + Envoy + ztunnel) | 3.25 ms | 4.29 ms | 4.95 ms |

The tables show run 4. Run 2 gave p50 0.59 (no mesh), 1.46 (ambient), 2.49 (sidecar) and 3.12 ms (waypoint). Run 3
gave p50 0.62 (no mesh), 1.28 (ambient), 2.79 (sidecar) and 3.27 ms (waypoint). In every run the median ordered no
mesh < ambient (ztunnel) < sidecar, and the waypoint path was slower than ztunnel alone and than the sidecar path; the
script asserts that the sidecar is slower than no mesh and than ambient, and that the waypoint is slower than ztunnel
alone, not any value. The sidecar median moved most between runs (1.57 to 2.79 ms), a reminder that one laptop node is
not a benchmark.

Working-set memory read from the node with `crictl stats`, after the load:

| Component | Count | Each |
|---|---|---|
| Sidecar `istio-proxy` | one per pod (2 here) | 29.4 and 29.1 MiB |
| ztunnel | one per node | 7.6 MiB |
| Waypoint (Envoy) | one per namespace here | 27.9 MiB |
| istiod | one per cluster (more in production) | 46.8 MiB |

How to read it: the latencies are tiny absolute numbers on a laptop with a trivial handler, so the ratio
matters more than the values. A sidecar adds **two** Envoy hops per call, each parsing HTTP; ztunnel adds two
L4 hops; a waypoint adds an Envoy between them. For a 1 ms service that overhead can double or triple p99, which
is the usual "p99 went up after the mesh" story; for a 200 ms service it disappears into the noise. Memory
scales differently: sidecar memory multiplies by the number of pods, ztunnel by the number of nodes, waypoints by
the number of namespaces or services that need L7. Istio's own performance page (Istio 1.24, 1000 requests per
second with 1 KB payloads) reports about 0.20 vCPU and 60 MB for a sidecar, 0.25 vCPU and 60 MB for a waypoint and
0.06 vCPU and 12 MB for a ztunnel, and notes that proxy memory grows with the configuration it holds and that
telemetry filters have a moderate impact on latency.

### STRICT mTLS (measured and documentation)

A `PeerAuthentication` with `mtls.mode: STRICT` in the `sidecar` and `ambient` namespaces:

| Client | Into `sidecar` | Into `ambient` |
|---|---|---|
| From `plain` (no mesh, plaintext) | connection reset | connection reset (runs 2 and 4), EOF (run 3) |
| From the same mesh namespace | 200 | 200 |

Istio's reference says an unset mode inherits from the parent and is otherwise treated as PERMISSIVE (plaintext
or mTLS accepted), and that DISABLE is not supported in ambient mode because ztunnel enables security
transparently. PERMISSIVE is the migration mode: find plaintext callers with telemetry, mesh them, then switch
to STRICT namespace by namespace.

### Ambient authorisation: where a rule is enforced decides whether it works (measured)

ztunnel does not parse HTTP. An `AuthorizationPolicy` bound with a workload `selector` is enforced by the
receiving ztunnel; one attached with `targetRefs` to a Service is enforced by that Service's waypoint. Without a
waypoint:

| Policy (selector `app: server`) | Result for `GET /echo` | Policy status message (abridged) |
|---|---|---|
| `ALLOW` with `methods: [GET]` | connection reset: denied, even though it is a GET | rules matching HTTP attributes are omitted; more restrictive than requested |
| `DENY` with `paths: [/echo]` | **200**: allowed | no enforceable rules left at ztunnel; the policy has no effect |

The DENY case is the dangerous one: a policy that looks like it blocks a path blocks nothing. Worse, the warning
kubectl printed when it was applied said the opposite (that the policy would deny all traffic to TCP ports in its
scope); the policy's `status.conditions` were right. Istio's ambient L4 policy page documents both outcomes.

With a waypoint (`istioctl waypoint apply -n ambient --enroll-namespace`, after the Gateway API CRDs) and the
intent moved to the Service with `targetRefs` (allow `GET /echo` only):

| Request | Result |
|---|---|
| `GET /echo` through the Service | 200 |
| `GET /debug` through the Service | 403 (from the waypoint) |
| `GET /debug` **to the pod IP** | **200**: the waypoint was bypassed |
| Same, after an L4 policy allowing only the waypoint's identity | connection reset; the Service path still 200 |

A waypoint handles traffic addressed to a Service by default, so a call to the pod IP goes from ztunnel to the
pod directly. Istio's waypoint docs list this, and a waypoint that does not exist, as cases where ztunnel routes
around the waypoint rather than failing, and recommend the fix the lab applied: on the workload, an ALLOW policy
for the principal `cluster.local/ns/ambient/sa/waypoint`. That policy is L4, so ztunnel enforces it.

### Linkerd, and other designs (documentation)

Linkerd also has a control plane and a data plane of proxies injected next to each pod, but its proxies are its
own small Rust "micro-proxies" (linkerd2-proxy) rather than Envoy, and mTLS is automatic between meshed pods.
Cilium offers a sidecar-free mesh built on its CNI. The handbook did not measure either; compare them on your own
workloads, and treat every vendor's benchmark, Istio's included, as a claim about their setup.

## Hands-on

```bash
bash labs/06-kubernetes-networking/run-c16.sh   # about 8 minutes; Docker, kind, kubectl; KEEP=1 keeps cluster c16
```

Exercises:

1. Run the latency test at 50 requests per second and at 2000. Does the overhead stay a fixed number of milliseconds?
2. Give the sidecar a CPU limit of 100m (`sidecar.istio.io/proxyCPULimit`) and rerun the sidecar latency test.
3. Make the waypoint handle workload traffic too (`istioctl waypoint apply --for all`) and repeat the pod-IP request.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| p99 doubled after meshing a fast service | Two Envoy hops per call; CPU-limited sidecars; telemetry | Ambient L4 where L7 is not needed; size proxy CPU; trim telemetry |
| Callers from outside the mesh get connection resets | STRICT mTLS | PERMISSIVE first; mesh or exempt the callers |
| Ambient L7 DENY blocks nothing | Bound by selector, ztunnel skips HTTP rules | Waypoint and `targetRefs`; read the policy status |
| Ambient L7 ALLOW blocks everything | Same, the ALLOW rule is dropped | Same |
| L7 policy bypassed by pod IP | Waypoint handles Service traffic only | L4 policy allowing only the waypoint identity |
| App fails its first calls at startup | Traffic captured before the sidecar is ready | Native sidecars or hold the app until the proxy is ready |
| Job pod never completes | Sidecar keeps running after the main container exits | Native sidecars, or ambient mode |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| No mesh | Nothing in the path | mTLS, retries and telemetry per language, or not at all |
| Istio sidecar | Full L7 everywhere, mature | Two Envoys per call; memory per pod; restarts to upgrade |
| Istio ambient (ztunnel) | mTLS and L4 authz with no pod change; per-node cost | ztunnel holds every node-local identity; L7 needs waypoints |
| Ambient + waypoints | L7 only where needed | An extra hop; bypass by pod IP unless closed |
| Linkerd | Small Rust proxies, simple, automatic mTLS | Sidecars; narrower feature set than Istio |
| Cilium / CNI encryption | No proxy for L4 encryption | Tied to the CNI; L7 through Envoy anyway |

## Production and senior notes

- **Start from the problem**: identity and encryption (L4) is the common need; L7 traffic control is narrower.
- **Roll out in modes**: PERMISSIVE, telemetry to find plaintext callers, then STRICT per namespace.
- **Test the deny, not only the allow**: read AuthorizationPolicy status conditions in CI, and request the denied
  path; the lab's DENY with only HTTP rules looked fine and blocked nothing.
- **Upgrades are a platform project**: revisions and tags for istiod, workload restarts for sidecars, node drains
  for ztunnel.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Ambient mode has no proxy." | ztunnel per node, listening inside each pod's network namespace; Envoy waypoints for L7 (measured). |
| "An AuthorizationPolicy works the same in both modes." | In ambient, a selector-bound HTTP rule is skipped: ALLOW blocks all, DENY blocks nothing (measured). |
| "Once enrolled, all traffic goes through the waypoint." | A request to the pod IP bypassed it (measured). |
| "The mesh adds a fixed tiny latency." | Two Envoy hops per call in sidecar mode; large relative to a fast service (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> A mesh puts a proxy in every call path for mTLS identity, L7 control and telemetry. In sidecar mode, an init
> step writes iptables rules in the pod's namespace sending inbound traffic to Envoy on 15006 and outbound to
> 15001, with Envoy's UID 1337 exempt. In ambient mode a per-node ztunnel does L4 only, mTLS over HBONE, and I
> saw it listening inside the pod's own network namespace; L7 needs a waypoint. On one laptop node, the sidecar
> path was the slowest at the median and ztunnel alone was close to no mesh, while memory multiplies per pod
> for sidecars and per node for ztunnel. Two traps in ambient: an L7 DENY bound by selector blocks nothing, and a
> waypoint can be bypassed by pod IP unless the workload only accepts the waypoint's identity.

### Fundamental

**Q1. What does the control plane do?** istiod watches Kubernetes and Istio resources, pushes configuration to
proxies over xDS, and issues short-lived workload certificates with SPIFFE identities.

### Senior

**Q2. Why did p99 double after enabling the mesh?** Two Envoy hops per call in sidecar mode, proxy CPU limits,
telemetry filters, and retries or timeouts the mesh added; measure per hop.

**Q3. STRICT mTLS broke a batch job. Why?** The job's namespace is not in the mesh, so it sent plaintext, which
STRICT refuses (a connection reset in the lab).

**Q4. What does ambient remove and what does it keep?** It removes the per-pod Envoy; it keeps mTLS, identity,
L4 authorisation and telemetry in ztunnel, and L7 in optional waypoints.

### Staff

**Q5. Design the mesh rollout for 400 services.** Decide L4 versus L7 needs per domain, ambient for the baseline,
waypoints where L7 is required, PERMISSIVE then STRICT, policies tested in CI including denied requests and pod-IP
bypasses, revision-based upgrades, and an owning platform team with SLOs for the mesh itself.

**Q6. Security review of ambient.** ztunnel holds certificates for every pod on its node (wider blast radius than
one sidecar); waypoint bypass by pod IP; selector-bound L7 rules skipped; DISABLE unsupported; check node
isolation and who can schedule onto mesh nodes.

## One-screen cheat sheet

| | |
|---|---|
| Sidecar capture | iptables in pod netns: inbound → 15006, outbound → 15001, UID 1337 exempt |
| Ambient | ztunnel per node, L4, HBONE on 15008, sockets inside the pod netns; waypoint (Envoy) for L7 |
| Latency (lab, p50) | none 0.58 · ambient 1.21 · sidecar 1.57 · waypoint 3.25 ms |
| Memory (lab) | sidecar 29.4 and 29.1 MiB per pod · ztunnel 7.6 MiB per node · waypoint 27.9 MiB |
| mTLS | UNSET → PERMISSIVE; STRICT refuses plaintext; no DISABLE in ambient |
| Ambient authz | selector → ztunnel (L4; HTTP rules skipped); targetRefs → waypoint (L7) |
| Close bypass | L4 ALLOW only `cluster.local/ns/<ns>/sa/<waypoint>` on the workload |

## Self-check

1. Why does Envoy's own outbound traffic not loop back into Envoy?
2. An ambient DENY policy on `paths: [/admin]` has no effect. Why, and what fixes it?
3. Your waypoint returns 403 for `/debug`, yet a pod can still call `/debug`. How?

<details markdown="1"><summary>Answers</summary>

1. The NAT rules return early for traffic owned by UID or GID 1337, the proxy's user.
2. Bound with a selector, it is enforced by ztunnel, which skips HTTP attributes; use a waypoint and `targetRefs`.
3. It calls the pod IP, which the Service-scoped waypoint does not see; allow only the waypoint's identity at L4.

</details>

## Sources

- Istio docs: Ambient mode overview (ztunnel, waypoints, HBONE). <https://istio.io/latest/docs/ambient/overview/>;
  Ambient data plane architecture. <https://istio.io/latest/docs/ambient/architecture/data-plane/>
- Istio docs: Ambient L4 policy (enforcement points, policies with L7 conditions).
  <https://istio.io/latest/docs/ambient/usage/l4-policy/>; Waypoints (enrolment, bypass cases, require-waypoint).
  <https://istio.io/latest/docs/ambient/usage/waypoint/>
- Istio docs: Sidecar mode architecture. <https://istio.io/latest/docs/ops/deployment/architecture/>; Performance and
  scalability (Istio 1.24 figures). <https://istio.io/latest/docs/ops/deployment/performance-and-scalability/>;
  PeerAuthentication reference. <https://istio.io/latest/docs/reference/config/security/peer_authentication/>
- Istio docs: Install the Istio CNI node agent (privileged init containers replaced, `istio-validation` race
  mitigation). <https://istio.io/latest/docs/setup/additional-setup/cni/>
- Kubernetes docs: Sidecar containers (stable since v1.33, ordering, Jobs).
  <https://kubernetes.io/docs/concepts/workloads/pods/sidecar-containers/>
- Linkerd overview. <https://linkerd.io/2/overview/>
- Handbook lab: `labs/06-kubernetes-networking/run-c16.sh` (Istio 1.32.0, Fortio 1.69.5, Gateway API v1.6.1, kind with
  Kubernetes 1.37.0; 2026-12-02).
