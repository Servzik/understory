# C15 NetworkPolicy

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C11](11-cluster-networking.md) (CNIs, kindnet, Cilium on kind);
[K1](../11-system-design/01-multi-tenant-kubernetes.md) (tenant bundle with default deny, measured).

**Progress**

- [ ] I can write default-deny for both directions and the allows a namespace needs, including DNS
- [ ] I can find why a policy "does nothing"
- [ ] I can say what happens to established connections when policy changes, and why it varies
- [ ] I can say what the NetworkPolicy API cannot express, and what Cilium and AdminNetworkPolicy add
- [ ] I can roll out default deny without an outage

## Why this exists

NetworkPolicy is the firewall of a Kubernetes namespace, and interviews test both the YAML and its sharp edges:
*why does my policy do nothing? how do you allow DNS? is policy enforced on new connections or every packet?* This
chapter measures them on kindnet (kind's default CNI, which enforces NetworkPolicy, as C11 found) and on Cilium
1.20.4, and tries the things the standard API cannot do. Lab: `labs/06-kubernetes-networking/run-c15.sh`,
2026-12-02, runs 5 and 6 (earlier runs exposed test races, now handled: a Service answering before its
endpoints were programmed, and a stream that never started).

## Mental model

```text
 selection   a pod is isolated for a direction once ANY policy selecting it lists that direction
 allows      policies are additive allow-lists; there is no deny in the standard API
 policyTypes omitted -> [Ingress], plus Egress only if the policy has egress rules
 peers       podSelector (same namespace) · namespaceSelector (labels on Namespace objects) · ipBlock
 DNS         default-deny egress blocks DNS too: allow UDP and TCP 53 to kube-dns
 enforcement by the CNI; what happens to existing connections is implementation-defined
```

## How it actually works

### Default deny, then the allows (measured, kindnet)

Namespace `c15` had a `web` pod (HTTP on 8080, a line server on 9000) and a `client`; namespace `other` had a
second client.

| Policies in `c15` | c15 client → web | c15 client → internet | other client → web |
|---|---|---|---|
| None | 200 | 200 | 200 |
| `default-deny` (podSelector `{}`, Ingress and Egress) | timeout, by Service name **and** by pod IP | | |
| + allow DNS to kube-dns (UDP and TCP 53) + client → web + web from own namespace | 200 | timeout | timeout |

With only the deny, even the request by name timed out: the DNS lookup is egress too. Allowing DNS means allowing
egress to the kube-dns pods in `kube-system` on both UDP and TCP 53 (large responses fall back to TCP).

### Two policies that do nothing useful (measured)

| Policy | What the author meant | What happened |
|---|---|---|
| Allow ingress from `namespaceSelector: {matchLabels: {name: other}}` | Let namespace `other` in | Still blocked: the namespace's only label was the automatic `kubernetes.io/metadata.name: other` |
| A "lockdown" for the `other` client with `ingress: []` and no `policyTypes` | Block everything | Stored as `policyTypes: ["Ingress"]`; the client still reached the internet (200) |

Both are common causes of "my policy does nothing". The documentation says that when `policyTypes` is omitted,
Ingress is always set and Egress only if the policy has egress rules. Select namespaces by
`kubernetes.io/metadata.name`, which every namespace has, or by labels you manage.

### Established connections: implementation-defined (measured and documentation)

A client streamed one line per second to `web:9000`; then port 9000 was removed from the allow:

| CNI | Lines before | 15 s after the change | New connection |
|---|---|---|---|
| kindnet | 7 | **22 to 23** (still flowing) | refused |
| Cilium 1.20.4 | 7 | **7** (stopped) | refused |

The Kubernetes documentation says that when the policies applying to an existing connection change, it is
implementation-defined whether the change affects that connection, and recommends not changing policies in ways
that affect existing connections. Here the two CNIs did opposite things. So "policy is applied to new connections"
is true for one implementation, and "it is applied to packets" for another: know your CNI, and when you need old
connections cut (an incident), restart the pods rather than trusting the policy change.

### What the API cannot express, and what Cilium adds (documentation and measured)

The documentation lists what NetworkPolicy cannot do, among them: anything TLS-related, node-specific policies,
targeting Services by name, default policies applied to all namespaces, logging of blocked or accepted
connections, explicit deny, and blocking traffic from the pod's own node. Cilium's own policies cover several:

| Need | CiliumNetworkPolicy (measured on Cilium 1.20.4) |
|---|---|
| L7: allow `GET /hostname`, nothing else | `GET /hostname` 200; `GET /echo` **403** from Envoy (Cilium's docs: L7 violations get a protocol-level denial, not a drop) |
| Egress by DNS name: `example.com` only | `example.com` 200; `example.org` timed out. Needs a DNS rule so Cilium's DNS proxy sees the lookups (its docs) |
| Explicit deny that beats an allow | With an allow including namespace `other`: 200; adding `ingressDeny` for `other`: blocked, while `c15` still got 200 |

Cilium's docs say deny policies take precedence over allow policies, including Kubernetes NetworkPolicies, and
that deny rules support neither L7 nor `toFQDNs`.

The Kubernetes Network Policy API project (SIG Network) works on cluster-scoped policies for administrators: its
AdminNetworkPolicy and BaselineAdminNetworkPolicy, which the project is combining into ClusterNetworkPolicy
(NPEP-285), add priorities, explicit deny and cluster-wide defaults (documentation; not measured here).

### Rolling out default deny without an outage (practice, from the measurements)

1. Inventory flows first (CNI flow logs, such as Cilium's Hubble, or connection tracking) per namespace.
2. Write the allows, **including DNS**, and apply them *before* the deny; allows on their own change nothing.
3. Apply `default-deny` to one namespace, watch errors and drops, then the next.
4. Remember existing connections may survive the change (kindnet) or be cut (Cilium): test on your CNI, and
   expect some failures to appear only when pods restart.
5. Make the bundle (deny plus DNS plus team allows) part of namespace onboarding (K1) and protect it from tenant
   edits (K1's guard policy).

## Hands-on

```bash
bash labs/06-kubernetes-networking/run-c15.sh   # about 12 minutes; Docker, kind, kubectl, helm; KEEP=1 keeps both clusters
```

Exercises:

1. Remove the TCP 53 port from the DNS allow and look up a name with a large response. What happens?
2. Change the lockdown to `policyTypes: [Ingress, Egress]` and repeat the internet test.
3. Add an `ipBlock` allow for the API server and test `kubectl` from inside a pod.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Everything times out after default deny, even by name | DNS egress blocked | Allow UDP and TCP 53 to kube-dns |
| Allow from a namespace does nothing | Namespace label does not exist | `kubernetes.io/metadata.name`, or labels you manage |
| "Lockdown" leaves egress open | `policyTypes` defaulted to Ingress | Set `policyTypes` explicitly |
| Old connections still work after a deny | Implementation-defined; kindnet kept them | Restart pods to cut them |
| A teammate's policy "opened" traffic | Policies are additive allows | Cluster-level deny (Cilium deny, ANP) where needed |
| Need per-URL or per-domain rules | Not in the API | Cilium (or a mesh) for L7 and FQDN |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Standard NetworkPolicy | Portable across CNIs | L3/L4 only, allow-only, namespace scope |
| Cilium policies | L7, FQDN, deny, cluster-wide | CNI lock-in, Envoy for L7 |
| AdminNetworkPolicy / ClusterNetworkPolicy | Admin-level priorities and deny, standard API | Implementation support still varies |
| Service mesh authorisation | mTLS identity, L7 | Sidecars or ambient proxies (C16) |

## Production and senior notes

- **Default deny in both directions, with DNS allowed,** as part of every namespace's bundle.
- **Test policies like code**: connectivity checks in CI (a matrix of who may reach whom), as this lab does.
- **Use flow logs** to write and debug policies; guessing selectors is how policies end up doing nothing.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "An empty ingress list locks the pod down." | Only for ingress; egress stayed open (measured). |
| "A deny policy cuts existing connections." | On kindnet the stream continued; on Cilium it stopped (measured); the spec leaves it open. |
| "NetworkPolicy can deny." | Only allows; explicit deny needs Cilium or AdminNetworkPolicy. |

## Interview section

### Say it out loud (about 60 seconds)

> A pod becomes isolated for a direction when any policy selects it with that direction, and then only allows
> apply. I start with default deny for ingress and egress, then allow DNS on UDP and TCP 53 to kube-dns, because in
> a lab even requests by name timed out without it. Policies "do nothing" usually because of a namespace label that
> does not exist, or because policyTypes defaulted to Ingress: a lockdown with only ingress rules left egress open.
> Existing connections are implementation-defined: kindnet kept a stream flowing after the allow was removed,
> Cilium cut it. For L7, domains or explicit deny I use Cilium: a GET to a disallowed path got a 403.

### Fundamental

**Q1. How do you allow DNS under default-deny egress?** Egress to the kube-dns pods in `kube-system` on UDP and TCP 53.

### Senior

**Q2. Why does my NetworkPolicy do nothing?** Selector mismatch (often namespace labels), wrong `policyTypes`,
another policy allowing the traffic (allows are additive), or a CNI that does not enforce policies.

**Q3. Is policy enforced on new connections or packets?** Implementation-defined; measured both ways (kindnet kept
an established connection, Cilium cut it).

### Staff

**Q4. Roll out default deny across 200 namespaces.** Flow inventory, allows plus DNS first, namespace by namespace with
monitoring, connectivity tests in CI, the bundle in onboarding, a guard against tenant edits, and cluster-level
deny or ANP for organisation-wide rules.

## One-screen cheat sheet

| | |
|---|---|
| Default deny | `podSelector: {}`, `policyTypes: [Ingress, Egress]` |
| DNS allow | to `kube-system` pods `k8s-app: kube-dns`, UDP and TCP 53 |
| policyTypes omitted | Ingress, plus Egress only with egress rules |
| Namespace peer | `kubernetes.io/metadata.name: <ns>` |
| Existing connections | implementation-defined: kindnet kept, Cilium cut |
| Beyond the API | Cilium L7 (403), toFQDNs (+DNS rule), ingressDeny (beats allows) |

## Self-check

1. A default-deny namespace can reach nothing, even with allows by Service name. What is missing?
2. Why did the allow for namespace `other` fail?

<details markdown="1"><summary>Answers</summary>

1. DNS egress to kube-dns on UDP and TCP 53.
2. It selected the label `name: other`, which the namespace did not have; use `kubernetes.io/metadata.name`.

</details>

## Sources

- Kubernetes docs: Network Policies (isolation, `policyTypes` defaults, what you cannot do, impact on existing
  connections). <https://kubernetes.io/docs/concepts/services-networking/network-policies/>
- Cilium docs (v1.20): Deny policies <https://docs.cilium.io/en/stable/security/policy/deny/>; Layer 3 (DNS-based,
  `toFQDNs`) <https://docs.cilium.io/en/stable/security/policy/layer3/>; Layer 7 (HTTP, 403 on violations, DNS proxy)
  <https://docs.cilium.io/en/stable/security/policy/layer7/>
- Kubernetes Network Policy API project (AdminNetworkPolicy, ClusterNetworkPolicy). <https://network-policy-api.sigs.k8s.io/>
- Handbook lab: `labs/06-kubernetes-networking/run-c15.sh` (kindnet, Cilium 1.20.4, kind with Kubernetes 1.37.0, agnhost 2.61;
  2026-12-02).
