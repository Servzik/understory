# C17 Multi-cluster networking

**Reading time:** 20 minutes · **Priority:** P2 · **Last verified:** 2026-12-02
**Prerequisites:** [C11](11-cluster-networking.md) (pod networking, CNIs), [C12](12-services.md) (Services,
EndpointSlices), [C13](13-dns.md) (cluster DNS), [C16](16-service-mesh.md) (mesh identity, gateways).

**Progress**

- [ ] I can name the four ways to connect clusters and what each requires of the network
- [ ] I can explain how a Service name resolves across clusters with the MCS API, and why it is opt-in
- [ ] I can say what happens to cross-cluster traffic when one cluster or its control plane goes down
- [ ] I can explain how workload identities are trusted across clusters and across meshes

## Why this exists

Teams run several clusters for fault isolation, scale, regions and organisational boundaries, and then need
services in one cluster to call services in another. Interviews probe the seams: *how does a name resolve across
clusters? what fails when one cluster is down? how do identities federate?* This is a P2 chapter with **no
lab**: everything below is from documentation (labelled) or is practice reasoning (labelled), and the
handbook did not connect two clusters. The single-cluster pieces it builds on were measured in C11 to C16.

## Mental model

```text
 1 connectivity  can pod A reach pod B?   flat routed network (unique pod CIDRs) · tunnels/VPN · gateways at the edge
 2 discovery     what is "svc-b"?         per-cluster Services · MCS API (ServiceExport/ServiceImport, clusterset.local)
                                          · CNI global services (Cilium) · mesh endpoint discovery (Istio remote secrets)
 3 identity      who is calling?          one trust domain (shared root CA) · federation (exchange trust bundles)
 4 policy        may it call?             policies are per cluster; the selector must be able to name remote peers
 failure         each layer has its own blast radius: data plane, control plane, shared trust
```

## How it actually works

### Four ways to connect clusters (documentation)

| Approach | Network requirement | Discovery | Identity | Example |
|---|---|---|---|---|
| Flat routed network | Pod CIDRs unique and routable between clusters (peering, VPN) | Something else (MCS, DNS, mesh) | Something else | Cloud VPC peering with VPC-native pods |
| CNI cluster mesh | Unique pod CIDRs, same datapath mode, node-to-node reachability | Global services or MCS | One trust domain | Cilium Cluster Mesh |
| Service mesh, single network | Workloads reach each other directly | Control planes read every cluster's API server | Shared root CA | Istio multi-primary |
| Service mesh, multi-network | Only gateways must be reachable; CIDRs may overlap | Partitioned per network | Shared root CA; mTLS through gateways | Istio with east-west gateways |
| Federation at the edge | Only ingress endpoints reachable | DNS or a global load balancer | Separate; per-request auth | Independent clusters behind GSLB |

### Discovery across clusters: the MCS API (documentation)

SIG Multicluster's Multi-Cluster Services API (KEP-1645, at stage **beta**; the `mcs-api` repository's CRDs are
in group `multicluster.x-k8s.io`, with `v1beta1` as the stored version and `v1alpha1` still served) extends
Services across a **clusterset**, a group of clusters that trust each other. It rests on **namespace sameness**:
a namespace with a given name means the same thing, with the same permissions, in every cluster that has it.

| Piece | What it does |
|---|---|
| `ServiceExport` | Created next to a Service (same name and namespace) to mark it for export |
| `ServiceImport` | Created by the MCS controller in every cluster of the clusterset; represents the aggregated service |
| EndpointSlices | Created in importing clusters for remote endpoints, labelled `multicluster.kubernetes.io/source-cluster` |
| DNS | `<svc>.<ns>.svc.clusterset.local` (optional but recommended in the KEP) |

Behaviour the KEP specifies:

- **Opt-in by name.** Consumers must use `*.svc.clusterset.local` to get clusterset routing, even when a local
  Service has the same name; `cluster.local` behaves exactly as before. So existing clients keep calling only
  their own cluster until someone changes the name they call.
- **ClusterSetIP services** resolve to a clusterset IP whose traffic is spread across exported endpoints in all
  clusters; **headless** services resolve to the ready pod IPs, and individual pods are addressable with a
  cluster ID in the name, so identical StatefulSets in two clusters do not collide.
- **Conflicts**: properties that must agree (port definitions, headlessness, session affinity) are resolved by
  the oldest `ServiceExport` winning, with a `Conflict` condition on all exports; mismatched ports produce the
  union of ports and a `PortConflict` condition.
- **Stale endpoints**: the KEP recommends leases per source cluster, so that when a cluster becomes unreachable
  and its lease expires, its EndpointSlices are removed by their `source-cluster` label.
- The KEP notes that NetworkPolicy cannot currently describe a selector-based policy for a multi-cluster service.

SIG Multicluster's concept page says there is no reference implementation, although the `mcs-api` repository ships
a demo controller for a pair of kind clusters; Istio's docs refer to cloud vendors' MCS controllers, and CNIs
implement it too. Cilium supports MCS-API and its own **global services** (a Service with the same name and
namespace in each cluster plus the annotation `service.cilium.io/global: "true"`), with
`service.cilium.io/shared: "false"` to consume remote backends without sharing local ones, and
`service.cilium.io/affinity: local | remote | none` to prefer one side.

### Cilium Cluster Mesh (documentation)

Each cluster runs a `clustermesh-apiserver` (an embedded etcd, a component that syncs local state into it, and
`kvstoremesh` that syncs remote clusters' state in), exposed to the other clusters over mTLS. Cilium agents
program the datapath from local and remote state, and pod-to-pod traffic goes directly between nodes, without a
proxy or gateway. Requirements from its setup guide: the same datapath mode everywhere, non-overlapping pod CIDRs,
reachability between nodes, a unique cluster name and numeric ID (1 to 255) per cluster, set at installation
because changing them later means restarting all workloads; 255 connected clusters by default, 511 with
`maxConnectedClusters`, at the cost of fewer cluster-local identities (65535 against 32767).

Two points interviews like:

- **Policy is per cluster.** Cilium's docs say policies are not distributed across clusters; you apply them in
  each. Since Cilium 1.19, a policy selects endpoints in the local cluster only unless it names other clusters
  (the label `io.cilium.k8s.policy.cluster`); in 1.18 and earlier, selectors matched all clusters, so upgrading
  can silently narrow cross-cluster allows.
- **One trust domain.** The docs warn that all clusters in a Cluster Mesh form a single trust domain, and that a
  compromised cluster's Cilium control plane can propagate malicious information to the others: connect only
  clusters with equivalent security posture.

### Istio multicluster (documentation)

| Choice | Options | Consequence (Istio docs) |
|---|---|---|
| Network | Single network; multiple networks | Single: endpoints must not overlap. Multi: only through Istio gateways, and cross-network calls only to workloads with an Istio proxy |
| Control plane | Primary (own istiod), remote (uses a primary's), external | Each primary reads configuration from its own API server, so configuration must be rolled out to every primary |
| Endpoint discovery | Remote secrets | A remote secret holds credentials for another cluster's API server, so each control plane can watch every cluster's endpoints |
| Trust | Common root CA; or separate meshes | Between meshes with different CAs you exchange trust bundles yourself (Istio provides no tooling; SPIFFE federation is one protocol) |

Details worth knowing: by default all services are shared across the mesh by namespace sameness, and load is
spread evenly across clusters; locality load balancing prefers the caller's zone or region, and locality
**failover requires outlier detection** in a DestinationRule, so the proxies learn which endpoints are unhealthy.
Kubernetes DNS still has to resolve the name: the docs say each consuming cluster needs a Service of that name
(even with no local pods) or DNS proxying with address auto-allocation. Ambient multicluster is **beta**
(multi-network, multi-primary only; single-network and primary-remote are listed as unsupported or untested;
waypoints must exist with identical names in every cluster).

### What fails when a cluster is down (inferred from the documented designs; not tested here)

| What fails | Flat + MCS | Cilium Cluster Mesh | Istio multi-primary | Edge federation |
|---|---|---|---|---|
| A whole cluster | Its endpoints must leave every importer: lease expiry (if implemented) or stale endpoints until then | Remote endpoints withdrawn when its state goes; traffic to it fails until then | Outlier detection ejects its endpoints; locality failover moves traffic | Global LB health checks move traffic |
| Its control plane only | Exports stop updating; data plane keeps working on last state | Its `clustermesh-apiserver` down: others stop receiving updates; existing traffic continues on last state | Its istiod down: its proxies keep the last configuration; new pods and certificates stall | Nothing outside the cluster |
| Network between clusters | Calls to remote endpoints time out unless they are removed | Same | Same, unless gateways route around | Only the edge path matters |
| A compromised cluster | Can export bogus endpoints into the clusterset | Can propagate bad state across the single trust domain (Cilium's warning) | Holds a root-signed identity; can call anything policy allows | Contained |

The pattern: **the data plane keeps working on the last known state, and the danger is stale endpoints**. Design
for it: health-check-driven ejection (outlier detection), endpoint TTLs, locality preference so that most
traffic never crosses clusters, and timeouts short enough that a dead remote endpoint costs one retry, not a
user-visible outage. Also count the dependencies you added: each cluster's discovery now depends on the other
clusters' API servers or mesh control planes being reachable and trusted.

### Identity across clusters (documentation and practice)

Inside one mesh or Cluster Mesh, identities come from one root of trust, so a service account name means the same
thing everywhere, which is exactly namespace sameness for identity. Federation keeps separate roots and imports
the other side's trust bundle, then writes policies that name the foreign identities (SPIFFE IDs include the trust
domain, such as `spiffe://prod-eu.example/ns/pay/sa/api`). Practice: give each mesh a distinct trust domain from
the start, because renaming a trust domain later is a migration of every policy that names a principal.

## Hands-on

No lab for this P2 chapter. Exercises on paper, or with two kind clusters if you want to build one:

1. Plan pod, service and node CIDRs for three clusters in two regions so that a flat network or Cluster Mesh is
   possible later. Which ranges must be unique?
2. A team exports `pay/api` from two clusters with different port names. What does a consumer see under the MCS
   API, and which cluster's definition wins?
3. Write the DestinationRule that makes Istio fail over from `eu-west` to `eu-central` only when local endpoints
   are unhealthy. What happens without `outlierDetection`?

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Remote calls fail after joining clusters | Overlapping pod CIDRs | Plan unique CIDRs up front, or use a multi-network design with gateways |
| `svc.clusterset.local` resolves but some calls time out | Stale endpoints from an unreachable cluster | Endpoint TTLs, outlier detection, short timeouts |
| A client still only reaches its own cluster | It calls `cluster.local` | Use `clusterset.local` (MCS is opt-in by name) |
| Cross-cluster allow stopped working after a Cilium upgrade | 1.19 made policies select the local cluster only | Name the remote cluster in the selector |
| Locality failover never happens | No outlier detection | Add `outlierDetection` to the DestinationRule |
| One compromised cluster affects others | Single trust domain | Connect only clusters with equal posture; separate meshes where needed |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Independent clusters, edge federation | Smallest blast radius, simple | No east-west discovery or identity; latency through the edge |
| MCS API | Standard API, opt-in names | Implementation-specific behaviour; NetworkPolicy gap |
| Cilium Cluster Mesh | Direct pod-to-pod, cluster-aware policy | Flat addressing, one trust domain, CNI lock-in |
| Istio multicluster | Identity, L7 failover, multi-network | Operating several control planes, remote secrets, config rollout to every primary |

## Production and senior notes

- **Address plan first**: unique pod and service CIDRs per cluster cost nothing early and are expensive later.
- **Most traffic should stay local**: cross-cluster calls are for failover and shared services, not the hot path.
- **Treat a clusterset as one security boundary**: whatever one member can publish, every member trusts.
- **Test failure**: block the inter-cluster network or stop one control plane in a game day and measure.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Exporting a Service makes existing clients multi-cluster." | Only callers of `clusterset.local` are (KEP). |
| "If a cluster dies its endpoints disappear everywhere at once." | Removal depends on leases, health checks or outlier detection; stale endpoints are the common failure. |
| "Cluster Mesh isolates clusters." | The docs call it a single trust domain. |
| "Policies follow services across clusters." | Policies are applied per cluster; selectors must name remote peers. |

## Interview section

### Say it out loud (about 60 seconds)

> I split multi-cluster networking into connectivity, discovery, identity and policy. Connectivity is either a
> flat network with unique pod CIDRs, or gateways when ranges overlap. For discovery the standard is the MCS API:
> ServiceExport in the source cluster, ServiceImport and EndpointSlices in the others, and a clusterset.local name
> that clients opt into. Cilium Cluster Mesh and Istio multicluster each add their own discovery and identity:
> Cilium directly pod to pod in one trust domain, Istio with remote secrets and a shared root CA, or federation by
> exchanging trust bundles. When a cluster dies the data plane runs on last-known state, so the risk is stale
> endpoints; I rely on outlier detection, endpoint TTLs and locality preference so most traffic never crosses.

### Fundamental

**Q1. What is namespace sameness?** A namespace name means the same thing, with the same owners and permissions,
in every cluster where it exists; MCS and Istio multicluster both rely on it.

### Senior

**Q2. How does `pay/api` in cluster B resolve from cluster A with MCS?** B exports it; the controller creates a
ServiceImport and EndpointSlices in A; clients in A call `api.pay.svc.clusterset.local`, which resolves to a
clusterset IP (or pod IPs if headless).

**Q3. Why did Istio locality failover not happen?** It needs outlier detection to mark endpoints unhealthy.

### Staff

**Q4. Design east-west connectivity for 12 clusters across 3 regions.** Address plan with unique CIDRs; most
traffic local; MCS or the mesh for the few shared services; separate trust domains per environment and
federation only where needed; per-cluster policy as code applied everywhere; failure drills for a lost region
and a lost control plane.

## One-screen cheat sheet

| | |
|---|---|
| Layers | connectivity · discovery · identity · policy |
| MCS API | `ServiceExport` → `ServiceImport` + EndpointSlices (`source-cluster` label); `*.svc.clusterset.local`, opt-in |
| MCS conflicts | oldest export wins; `Conflict` / `PortConflict` conditions |
| Cilium Cluster Mesh | clustermesh-apiserver; unique CIDRs and cluster IDs (1 to 255); 255 or 511 clusters; one trust domain |
| Cilium services | `service.cilium.io/global`, `shared`, `affinity: local/remote` |
| Istio | single or multi-network; primary, remote, external control plane; remote secrets; shared root CA |
| Failover | locality LB + outlier detection; stale endpoints are the usual failure |

## Self-check

1. Why might a client keep calling only its own cluster after a Service was exported?
2. What does Cilium's documentation say about trust between Cluster Mesh members?
3. What happens to cross-cluster calls when one cluster's control plane, but not its nodes, goes down?

<details markdown="1"><summary>Answers</summary>

1. It uses `cluster.local`; MCS routing applies only to `clusterset.local` names.
2. All connected clusters form a single trust domain; a compromised member can propagate malicious state.
3. Data planes keep the last known state, so traffic continues, but updates (new pods, removed endpoints) stop
   flowing from that cluster.

</details>

## Sources

- KEP-1645 Multi-Cluster Services API (ServiceExport, ServiceImport, DNS, conflict resolution, endpoint TTL; stage
  beta in `kep.yaml`). <https://github.com/kubernetes/enhancements/tree/master/keps/sig-multicluster/1645-multi-cluster-services-api>
- SIG Multicluster: Multicluster Services API and Namespace sameness.
  <https://multicluster.sigs.k8s.io/concepts/multicluster-services-api/>; mcs-api CRDs.
  <https://github.com/kubernetes-sigs/mcs-api>
- Cilium docs: Cluster Mesh introduction (architecture, security) <https://docs.cilium.io/en/stable/network/clustermesh/intro/>;
  Setting up Cluster Mesh (requirements, limits) <https://docs.cilium.io/en/stable/network/clustermesh/setup/>;
  Load-balancing and service discovery, Global Services, Service Affinity, Network Policy
  <https://docs.cilium.io/en/stable/network/clustermesh/>
- Istio docs: Deployment models (networks, control planes, endpoint discovery, trust, meshes).
  <https://istio.io/latest/docs/ops/deployment/deployment-models/>; Locality failover.
  <https://istio.io/latest/docs/tasks/traffic-management/locality-load-balancing/failover/>; Ambient multicluster
  (status and limitations). <https://istio.io/latest/docs/ambient/install/multicluster/>
