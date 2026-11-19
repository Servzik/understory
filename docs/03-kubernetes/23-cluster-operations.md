# C23 Cluster operations: upgrades and node lifecycle

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-19
**Prerequisites:** [C5](05-etcd.md) (etcd, backups), [C8](08-kubelet.md) (kubelet, static pods),
[C10](10-workloads.md) (rollouts, PodDisruptionBudgets, drains).

**Progress**

- [ ] I can state the version skew rules and the order in which components are upgraded
- [ ] I can upgrade a kubeadm cluster by one minor version, node by node, and say what users notice
- [ ] I can explain what blocks a drain and how to unblock it safely
- [ ] I can find deprecated and removed APIs before an upgrade, and say how I would roll back
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Kubernetes ships about three minor releases a year (the release cycle), and the project maintains
the three most recent, each with about a year of patch releases (the release page), so every cluster is
on an upgrade treadmill. Upgrades are
where availability, API compatibility and node operations meet: a control plane briefly unavailable, a
drain stuck on a PodDisruptionBudget, a manifest that suddenly fails because an API version was
removed, kubelets left too far behind. Interviewers ask "in what order do you upgrade?", "what blocks a
drain?" and "how do you roll back?" because the honest answers are specific, and the last one is "you
mostly don't".

## Mental model

```text
 version skew (from the policy, measured where marked):
   kube-apiserver  N            (HA: all instances within one minor of each other)
   controller-manager, scheduler, cloud-controller-manager: N or N-1, never newer than the API server
   kubelet, kube-proxy: N down to N-3, never newer than the API server
   kubectl: N+1, N or N-1

 one minor at a time:  apiserver ─▶ controllers ─▶ (per node: drain ─▶ kubelet ─▶ uncordon)
 kubeadm:  control-plane node 1: kubeadm upgrade plan / apply   (etcd, static pods, configs; addons
           too when it is the only control-plane node, else after the last one)
           other control-plane nodes: kubeadm upgrade node (static pods, local etcd member)
           workers: kubeadm upgrade node (kubelet configuration), then the kubelet, one node at a time
 rollback: no supported downgrade; restore from the backups kubeadm keeps, or from an etcd snapshot
```

## How it actually works

### The skew policy and the order (from documentation)

The version skew policy, read in full: API servers in an HA cluster may differ by at most one minor;
kube-controller-manager, kube-scheduler and cloud-controller-manager must not be newer than the API
server they talk to and may be one minor older; the kubelet and kube-proxy must not be newer than the
API server and may be up to three minors older (two for versions before 1.25), and kube-proxy may be up
to three minors older or newer than the kubelet on the same node; kubectl may be one minor older or newer
than the API server. With API servers at mixed versions, all the other allowances narrow to the oldest
API server.

The supported order: upgrade the API server first (the API servers must not skip a minor version, even
in a single-instance cluster), then the controller manager, scheduler and cloud controller manager, then
optionally kubelets and kube-proxy, which may stay up to three minors behind. The policy says that
in-place minor kubelet upgrades are not supported: drain a node before upgrading its kubelet. And it
warns that kubelets three minors behind must be upgraded before the next control-plane upgrade, or they
fall out of the supported window. kubeadm adds its own rule: skipping minor versions is not supported.

### A kubeadm upgrade, v1.36.4 to v1.37.0 (measured)

kind cannot upgrade a cluster, so the lab created a three-node cluster from `kindest/node:v1.36.4` and
upgraded it the way a kubeadm cluster is upgraded, with the v1.37.0 `kubeadm` and `kubelet` binaries
copied from the `kindest/node:v1.37.0` image. A client outside the cluster (a container on kind's
Docker network) sent a request to a NodePort on the control-plane node every 0.2 s throughout, and a
loop on the host polled the API server's `/readyz` once a second.

**`kubeadm upgrade plan v1.37.0`** listed what would change:

| Component | Current | Target |
|---|---|---|
| kube-apiserver, kube-controller-manager, kube-scheduler | v1.36.4 | v1.37.0 |
| kube-proxy | 1.36.4 | v1.37.0 |
| CoreDNS | v1.14.2 | v1.14.6 |
| etcd | 3.6.8-0 | 3.7.0-0 |
| kubelet (each node, "must be upgraded manually") | v1.36.4 | v1.37.0 |

**`kubeadm upgrade apply v1.37.0`** finished with "SUCCESS! A control plane node of your cluster was
upgraded to "v1.37.0"." after 171 to 195 s (seven runs; the time includes pulling the v1.37.0 images over
the network). Its own log, in order (measured in the last two runs): pulled the images; renewed the
etcd-server, etcd-peer and etcd-healthcheck-client certificates; upgraded etcd; renewed the API server's
certificates (apiserver, apiserver-kubelet-client, front-proxy-client, apiserver-etcd-client); upgraded
kube-apiserver, kube-controller-manager and kube-scheduler; upgraded the kubelet configuration; applied
the CoreDNS and kube-proxy add-ons. It left backups in `/etc/kubernetes/tmp` (`kubeadm-backup-etcd-...`,
the local etcd member's data directory, and `kubeadm-backup-manifests-...`).

With a **single** control-plane node, the API server's `/readyz` failed for most of the step: from 23 to
27 s after `kubeadm upgrade apply` started until 129 to 143 s after it started, 105 to 119 s from the first
failure to the last (runs 3 to 8). In the last three runs that stretch was two windows with a recovery of
6 to 11 s between them; failures less than 4 s apart count as one window, since a failed poll can take
3 s. A failing `/readyz` is not every request failing, but for practical purposes the API was down for
about two minutes. With an HA control plane, kubeadm upgrades one node at a time (`upgrade apply` on the
first, `upgrade node` on the others), so an API server stays up if the load balancer in front of them
health-checks them; with stacked etcd, each member restart uses up the cluster's spare failure
tolerance while it lasts (not measured here: the lab has one control-plane node). Per the kubeadm
documentation, in an HA cluster the CoreDNS and kube-proxy add-ons are upgraded only once the last
control-plane node has been upgraded.

What did not change: every **kubelet** still reported v1.36.4 (`kubectl get nodes`), while all three
kube-proxy pods were v1.37.0 after the DaemonSet's rollout; both are within the skew policy. The kubelets
are upgraded node by node, each node drained first. The control-plane node's drain evicted the local-path
provisioner (and CoreDNS when a CoreDNS pod was on it, in five of seven runs); its kubelet was replaced and
the node uncordoned in 23 to 29 s.

**The clients never noticed.** A client sending a request every 0.2 s to the control-plane node's NodePort
got 1,528 to 1,804 answers per run over the whole upgrade, 1,004 to 1,105 of them during the control-plane
step, and every one was 200 (seven runs; asserted from run 7). A second client aimed at a worker's NodePort,
at a node that was drained and had its kubelet replaced, also got only 200s (runs 7 and 8): a drained
node's kube-proxy keeps running, and with `externalTrafficPolicy: Cluster` it forwards to pods elsewhere.
Serving traffic did not need the API server here: kube-proxy's rules, the routes and the running
containers kept working while the control plane restarted. The limits of this test: each request was a
new connection (no long-lived connections), no backend pod failed during the API outage (so stale
endpoints were not exercised), and `Local` traffic policy, a real load balancer's health checks and
deregistration, and anything that needs the API at runtime (a restarted CoreDNS pod, token refreshes,
admission webhooks, operators) were not part of it. What stops during the window is change: no
scheduling, no scaling, no endpoint updates, no `kubectl`.

**What the lab did not upgrade**: only the kubelet binary was swapped. containerd, the CNI plugin
(kindnet), the kubelet's systemd unit and packages, and `kubectl` on the nodes stayed as they were, so
runtime and CNI compatibility were not exercised. A real upgrade also covers the CNI, CSI drivers and
their sidecars, ingress or gateway controllers, metrics-server, admission webhooks and any operator
that depends on API versions.

### What blocks a drain (measured)

`kubectl drain` cordons the node, then evicts its pods through the Eviction API, so it respects
PodDisruptionBudgets. On a worker holding an unmanaged pod, a pod with an `emptyDir` volume and the
usual DaemonSet pods:

| Command | Result |
|---|---|
| `kubectl drain c23-worker` | refused: `cannot delete DaemonSet-managed Pods (use --ignore-daemonsets to ignore)`, `cannot delete Pods that declare no controller (use --force to override)`, `cannot delete Pods with local storage (use --delete-emptydir-data to override)` |
| `... --ignore-daemonsets --delete-emptydir-data` | still refused for the unmanaged pod |
| `... --force` as well, with the PDB raised to `minAvailable: 4` of 4 (and its status showing 0 allowed) | exit 1 after 25 to 26 s: 10 refused evictions, "Cannot evict pod as it would violate the pod's disruption budget" (two web pods, retried every 5 s), then `global timeout reached: 25s`; no web pod was evicted (runs 7 and 8); the unmanaged pod was deleted (`deleting Pods that declare no controller: default/bare`) |
| the node afterwards | still cordoned (`unschedulable=true`, taint `node.kubernetes.io/unschedulable`) |

Each flag is a decision: `--ignore-daemonsets` is almost always right (the DaemonSet would recreate its
pod on the node anyway); `--delete-emptydir-data` loses that scratch data; `--force` deletes pods that
nothing will recreate. A PDB that allows zero disruptions blocks drains forever (no `--timeout` means
waiting indefinitely); a PDB with `minAvailable` equal to the replica count, or a single-replica
Deployment with `minAvailable: 1`, is the classic cause. `--disable-eviction` deletes pods directly and
bypasses PDBs (from the kubectl documentation; not measured, and rarely the right answer).

### Draining and upgrading the workers (measured)

With the PDB back at `minAvailable: 3` and its status showing one disruption allowed before each drain,
each worker was drained, upgraded with `kubeadm upgrade node` and a new kubelet, and uncordoned. A loop
sampled the Deployment's available replicas every 0.5 s during each drain (runs 7 and 8):

| Node | Drain | Refused evictions | Evicted | Web available, minimum | Drain to uncordoned |
|---|---|---|---|---|---|
| `c23-worker` | 4 to 15 s | 0 to 2 | 2 web pods | 3 | 10 to 20 s |
| `c23-worker2` | 15 to 21 s | 5 to 6 | 4 web pods, 6 pods in all | 3 | 21 to 26 s |

(Drain times and refusals over seven runs; the availability samples from runs 7 and 8.) The budget held:
the web Deployment never had fewer than three available replicas. On `c23-worker2`, which held all four
web pods by then, the refusals show evictions waiting for replacements elsewhere. On `c23-worker`, two
web pods were evicted with no refusal in most runs, and availability still stayed at three or more; the
lab did not establish why the second eviction was not refused (sampling every 0.5 s can miss a short
dip, and replacement pods may have been ready in time). `kubeadm upgrade node` on a worker ended with
"Skipping the addon/kube-proxy phase. Not a control plane node.": on workers it rewrites the kubelet's
configuration (per the kubeadm documentation; on other control-plane nodes it also upgrades their static
pods and local etcd member); the kubelet binary is replaced separately.

After the second worker the cluster ran v1.37.0 everywhere, but **all four web pods sat on the first
worker**: nothing moves pods back after an uncordon. Rebalancing needs a rollout restart or a descheduler.

### Rollback (measured, and from documentation)

Both downgrade attempts were run with `--dry-run`. kubeadm v1.37.0 asked to "upgrade" to v1.36.4 refused
in preflight: "Kubeadm version v1.37.0 can only be used to upgrade to Kubernetes version 1.37" (it adds
that this "can be bypassed if you pass the --force flag"; the lab did not). The node's original v1.36.4
kubeadm, asked to apply v1.36.4 to the now v1.37.0 cluster, failed different preflight checks:
`[ERROR CoreDNSUnsupportedPlugins]` and `[ERROR CoreDNSMigration]: CoreDNS will not be upgraded: start
version '1.14.6' not supported`, which `--ignore-preflight-errors` could skip. Neither is a supported
rollback: Kubernetes does not support downgrading a cluster, because newer components may have written
objects with new fields, new API versions or new storage formats that the old ones do not understand.
(etcd itself documents a procedure for going back one minor; that does not make a Kubernetes downgrade
supported.) The documented recovery paths for a failed kubeadm upgrade: kubeadm rolls a static pod back
itself if the new one does not come up; `kubeadm upgrade apply` can be re-run (it is idempotent, and
`--force` re-applies the same version); and the manifests and local etcd data kubeadm backed up in
`/etc/kubernetes/tmp` can be restored by hand. For a cluster that "works but is wrong" after an upgrade,
the realistic options are to fix forward (most problems are API removals, admission webhooks or add-ons),
or to build a new cluster at the old version and move workloads (blue-green clusters). An etcd snapshot
taken before the upgrade (C5) is the last resort, and restoring it rewinds every change made since.

### Deprecated and removed APIs (measured)

On v1.36.4:

- `kubectl get endpoints` printed `Warning: v1 Endpoints is deprecated in v1.33+; use discovery.k8s.io/v1
  EndpointSlice`: the API server sends deprecation warnings as a `Warning` response header, which kubectl
  prints.
- The metric `apiserver_requested_deprecated_apis` had a series for `resource="endpoints", version="v1"`
  with an empty `removed_release`: deprecated, with no removal planned yet.
- A manifest with `policy/v1beta1` `PodDisruptionBudget` (removed in 1.25) failed with `no matches for
  kind "PodDisruptionBudget" in version "policy/v1beta1"`.
- No alpha or beta API versions were served at all.

From the deprecation policy: a beta API version must still be served for at least 9 months or 3 releases
after its deprecation, whichever is longer; GA versions are never removed within a major version. Before
an upgrade, look for deprecated APIs in use (the metric above, audit events annotated
`k8s.io/deprecated`, or scanners such as Pluto or kube-no-trouble), and in manifests and Helm releases
stored in the cluster, which keep the API version they were applied with.

### Node lifecycle (from documentation, not measured beyond the drain)

Upgrading kubelets in place is one way; replacing nodes is the other, and on cloud and managed
Kubernetes it is the normal one: create new nodes at the new version (a new node group, a new machine
image, or a Karpenter/Cluster API rollout), cordon and drain the old ones, delete them. It avoids
configuration drift, tests the node image, and gives a natural rollback (keep the old group until the
new one is proven). Surge settings (how many extra nodes) and drain timeouts decide how long it takes;
PDBs decide whether it can finish. Managed control planes (EKS, GKE, AKS) are upgraded by the provider,
one minor at a time; whether the API stays available depends on the offering (a single-replica control
plane, such as a zonal GKE cluster, is unavailable during its upgrade, per the provider's documentation);
the node groups are then the operator's job. Autoscalers respect PDBs when they remove nodes (Cluster
Autoscaler) or have their own disruption budgets (Karpenter); managed node groups have surge settings;
blue-green node pools keep the old pool until the new one is proven.

### Other things an upgrade touches (from documentation, not measured)

- **Certificates**: `kubeadm upgrade apply` renews the control plane's certificates by default (seen in
  its log above); a kubeadm cluster not upgraded for a year reaches certificate expiry, so check with
  `kubeadm certs check-expiration`.
- **Packages**: kubeadm, kubelet and kubectl come from a per-minor package repository; pin and hold them,
  and switch the repository for each minor. `kubeadm upgrade diff` and `--dry-run` show what an apply
  would change.
- **kubelet configuration**: `kubeadm upgrade node` rewrites `/var/lib/kubelet/config.yaml`; flags and
  feature gates removed in the new version stop a kubelet or API server from starting. Read the release
  notes' "Urgent Upgrade Notes".
- **External etcd** is not upgraded by kubeadm; upgrade it member by member, keeping quorum, within the
  versions the new Kubernetes supports.
- **DaemonSets** (kube-proxy, the CNI) roll out with their own `maxUnavailable`/`maxSurge`.
- **Admission webhooks** with `failurePolicy: Fail` whose pods run on the node being drained can block
  the very pods that would replace them.
- **When the API returns**, every controller relists; API Priority and Fairness keeps that from starving
  other clients.
- **Graceful node shutdown** and node-problem-detector matter for node replacement; load balancers need
  connection draining before a node leaves their pool.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c23.sh                  # about 7 minutes; a three-node kind cluster
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c23.sh   # keep cluster c23 (upgraded; delete it before re-running)
```

Commands to know:

```bash
kubeadm upgrade plan; kubeadm upgrade apply v1.X.Y; kubeadm upgrade node
kubectl drain NODE --ignore-daemonsets --delete-emptydir-data [--force] --timeout=10m
kubectl uncordon NODE
kubectl get nodes -o wide                                   # kubelet versions
kubectl get --raw /metrics | grep apiserver_requested_deprecated_apis
kubectl get pdb -A                                           # ALLOWED DISRUPTIONS 0 blocks drains
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Try `kubeadm upgrade apply` straight from v1.35 to v1.37 (a `kindest/node:v1.35.x` cluster). What does
   the preflight say?
2. Join a worker built from an older `kindest/node` image (three minors back) to the upgraded cluster.
   Does it work? Four minors back? (kubeadm's own skew rules for joining decide this as much as the
   kubelet's.)
3. Drain a node running a single-replica Deployment with a PDB of `minAvailable: 1`. How do you get out?
4. Switch the Service to `externalTrafficPolicy: Local` and repeat the worker drain. What does the
   second client (aimed at the drained worker) see now?
5. Restore `/etc/kubernetes/tmp/kubeadm-backup-manifests-*` on the control plane after the upgrade. What
   happens with etcd 3.7 data under the old manifests?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Drain hangs forever | PDB allows 0 disruptions; no `--timeout` | "Cannot evict pod as it would violate the pod's disruption budget" retries; `kubectl get pdb` | Fix the PDB or scale up; never a PDB equal to replicas |
| Drain refuses to start | Unmanaged pods, emptyDir, DaemonSets | `cannot delete ...` messages | The matching flag, after deciding what is lost |
| API calls fail during upgrade | Single control-plane node restarting etcd and the API server | `/readyz` failures for minutes | HA control plane; schedule changes around it |
| Manifests fail after upgrade | Removed API version | `no matches for kind ... in version ...` | Migrate manifests (and stored Helm releases) before upgrading |
| Nodes NotReady after kubelet upgrade | Config or flags the new kubelet rejects; runtime incompatibility | `journalctl -u kubelet` | `kubeadm upgrade node` first; read release notes |
| Webhooks break the upgrade | Admission webhooks rejecting new object versions, or unavailable | API errors naming the webhook | Upgrade or exempt webhooks first; `failurePolicy` review |
| Workloads lopsided after upgrade | No rebalancing on uncordon | Pods per node | Rollout restart, descheduler, topology spread |

## Trade-offs and alternatives

| Option | Gains | Costs |
|---|---|---|
| In-place (kubeadm upgrade, kubelet per node) | No new machines, fast on small clusters | Drift, harder rollback, node config surprises |
| Node replacement (new node groups or images) | Clean nodes, tested images, keep old group for rollback | Capacity for surge, longer, depends on PDBs |
| Blue-green clusters | Full rollback, test everything first | Double cost, state and traffic migration |
| Managed control plane | Provider handles the control plane | Their schedule and versions; still your nodes and add-ons |

## Production concerns

- **Run an HA control plane** (three or five members for stacked etcd), so a control-plane upgrade costs
  no API availability.
- **Stay within one or two minors of the newest release**; the control plane cannot skip a minor (kubelets
  may jump several within the skew window), so falling behind
  means several upgrades in a row.
- **Pre-flight**: deprecated API usage (metric, scanners), release notes for removals and default
  changes, add-on compatibility (CNI, CSI, ingress, service mesh, admission webhooks), an etcd snapshot.
- **PDBs that allow at least one disruption** for every multi-replica workload, and none that block
  forever; drains with timeouts and alerting.
- **Upgrade a staging cluster first**, then production in waves; watch error rates, not only node
  status.
- **Rebalance after node work** and check capacity: drains move load onto fewer nodes.

## Common misconceptions

- **"The cluster is down while the control plane upgrades."** The API was unavailable for about two
  minutes; the two clients' requests to NodePorts all succeeded.
- **"`kubeadm upgrade apply` upgrades the cluster."** It upgraded the control plane and add-ons; every
  kubelet stayed at the old version until upgraded node by node.
- **"You can roll back an upgrade with kubeadm."** Both kubeadm versions refused (in dry runs), and
  Kubernetes does not support downgrades.
- **"A drain always finishes."** A PDB allowing no disruptions blocked it until the timeout.
- **"Uncordoning restores the old layout."** All four web pods ended up on one worker.

## Interview section

### Say it out loud (about 60 seconds)

> Upgrades go one minor at a time, API server first, then controller manager and scheduler, then kubelets
> node by node, which may lag up to three minors but never be newer. In a lab I upgraded a kubeadm
> cluster from 1.36.4 to 1.37.0: kubeadm upgrade plan listed etcd 3.6 to 3.7, the control plane, CoreDNS
> and kube-proxy; apply took about three minutes, and with a single control-plane node the API server
> was unavailable for about two of them, while a client sending a request every 200 ms to a
> NodePort got only 200s, because the data plane does not need the API server. Then each node: drain,
> kubeadm upgrade node, new kubelet, uncordon. A drain refused unmanaged, emptyDir and DaemonSet pods
> until told otherwise, and a PDB allowing no disruptions blocked it until the timeout. kubeadm refused
> to downgrade; rollback means backups, an etcd snapshot or a new cluster.

### Fundamental

**Q1. In what order do you upgrade Kubernetes components, and what skew is allowed?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the skew policy and the order.

**Strong answer.** One minor at a time; never skip. API servers first (in HA they may differ by one
minor during the upgrade), then controller manager, scheduler and cloud controller manager, which must
not be newer than the API server and may be one minor older; then kubelets and kube-proxy, node by node,
draining each node first, since in-place minor kubelet upgrades are not supported. Kubelets may be up to
three minors older than the API server but never newer, and kubectl one minor either way. In a lab after
`kubeadm upgrade apply`, the control plane and kube-proxy were 1.37.0 while all kubelets were still
1.36.4, a supported state. Also upgrade add-ons and check webhooks, which the skew policy does not cover.

**Follow-ups.** *Why API server first?* Everything else talks to it, and a newer client against an older
server may use APIs it does not have.

**Weak answer:** "Workers first, so the control plane is the last risk."

</details>

**Q2. What blocks a drain, and how do you unblock it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the drain mechanics and judgement about the flags.

**Strong answer.** Drain cordons and then evicts through the Eviction API. In a lab it refused to start
because of DaemonSet pods (`--ignore-daemonsets`), a pod with emptyDir (`--delete-emptydir-data`) and an
unmanaged pod (`--force`); each flag means accepting a loss: the emptyDir data, or a pod nothing
recreates. Then PodDisruptionBudgets: with a budget allowing no disruption, evictions were refused and
retried until `global timeout reached`, and the node stayed cordoned. The fix is the budget or the
replicas, not `--disable-eviction`: scale up so a disruption is allowed, or fix a PDB that equals the
replica count. Other blockers: pods that ignore SIGTERM and run out their grace period, volumes slow to
detach, finalizers.

**Follow-ups.** *What does a good PDB look like?* `maxUnavailable: 1` (or `minAvailable` below the
replica count), so drains can always make progress.

**Weak answer:** "Use --force and --disable-eviction."

</details>

### Senior

**Q3. How do you upgrade a cluster with zero downtime, and what did you measure about it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** separating control-plane and data-plane availability, and the node rollout.

**Strong answer.** Two different "downtimes". The control plane: with one control-plane node, a lab
upgrade left the API server unavailable for about two minutes while etcd and the API server were
replaced; with three, kubeadm upgrades one at a time and the API stays up. The data plane: during that
window a client hitting a NodePort every 200 ms saw only 200s, because kube-proxy rules and running pods
do not need the API server. Then nodes one at a time: drain with PDBs that allow one disruption,
readiness probes and a preStop wait so endpoints are removed before pods stop (C10), new kubelet,
uncordon, check, next. In the lab both worker drains finished in seconds with the web Deployment never
below its PDB's three available replicas,
and the client still saw no errors. Before all of it: deprecated APIs, add-on and webhook compatibility,
an etcd snapshot, staging first.

**Follow-ups.** *What breaks zero downtime?* Single-replica workloads, PDBs that block, apps without
graceful shutdown, and client traffic that depends on the API server (operators, controllers).

**Weak answer:** "Kubernetes does rolling upgrades automatically."

</details>

**Q4. An upgrade to the next minor went badly. How do you roll back?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** knowing that downgrade is unsupported, and the real options.

**Strong answer.** There is no supported downgrade: kubeadm refused to "upgrade" from 1.37.0 back to
1.36.4 in a lab (a dry run), and the old kubeadm failed CoreDNS preflight checks; new fields, API versions
and storage formats are the reason Kubernetes does not support it. So first decide whether to fix
forward: most failures are removed APIs, webhooks or add-ons, all fixable at the new version. If a kubeadm
upgrade failed midway, re-run `kubeadm upgrade apply` (idempotent), or restore the manifests and etcd
data kubeadm backed up in `/etc/kubernetes/tmp`. For a real rollback, restore the etcd snapshot taken
before the upgrade on control-plane nodes at the old version, accepting that every change since is lost,
or fail over to a cluster still on the old version (blue-green). Kubelets can stay at the old version
while the control plane is new, so node problems roll back by recreating nodes from the old image.

**Follow-ups.** *How do you make rollback cheap next time?* Blue-green clusters or node groups, and
staging that runs the same add-ons.

**Weak answer:** "kubeadm upgrade apply to the old version."

</details>

### Staff

**Q5. Design the upgrade process for 40 clusters across three environments.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** cadence, automation, safety gates and ownership.

**Strong answer.** A fixed cadence: every cluster within one minor of the provider's newest supported
version, upgraded once per release, so nobody falls three minors behind. Waves: a canary cluster in dev,
then dev, staging, and production in rings, each gated on SLO dashboards and on automated checks
(deprecated API usage from `apiserver_requested_deprecated_apis` and scanners, add-on versions,
webhook health, PDBs that would block). Control planes HA or managed; node groups replaced rather than
upgraded in place, with surge capacity and drain timeouts, and the old group kept until the new one is
proven. Every workload owner is responsible for multi-replica Deployments, PDBs allowing a disruption,
graceful shutdown and API versions; the platform publishes the deadlines and blocks clusters that fail
the checks. Etcd snapshots before each control-plane step; a documented fix-forward and fail-over plan
instead of a downgrade.

**Follow-ups.** *How do you handle a team whose PDB blocks every drain?* Alert, give them the deadline,
and if needed drain with a time limit and their agreement; the PDB is their contract, not a veto.

**Weak answer:** "Upgrade when something forces us to."

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Skew (policy) | API servers within 1 minor; controllers N or N-1; kubelet and kube-proxy N to N-3, never newer; kubectl ±1 |
| Order (policy) | API server, then controllers, then kubelets per node (drain first); one minor at a time |
| kubeadm (measured) | `upgrade plan`, `upgrade apply` (control plane, etcd 3.6 to 3.7, CoreDNS, kube-proxy; certificates renewed) in 171 to 195 s, `upgrade node` per node, kubelets by hand |
| Outage (measured) | single control-plane node: `/readyz` failing 105 to 119 s; two NodePort clients (control plane, drained worker) 0 errors |
| Drain blockers (measured) | DaemonSets, emptyDir, unmanaged pods (flags); PDB with 0 allowed: retries until `--timeout` |
| Rollback (measured) | both kubeadm versions refused (dry runs); backups in `/etc/kubernetes/tmp`; etcd snapshot; new cluster |
| Deprecations (measured) | `Warning:` header; `apiserver_requested_deprecated_apis`; removed version: `no matches for kind` |

## Self-check

<details markdown="1"><summary>1. After kubeadm upgrade apply, which components were on the new version and which were not?</summary>

The control plane, etcd, CoreDNS and kube-proxy were; every kubelet was still on v1.36.4.

</details>

<details markdown="1"><summary>2. Why did the external client see no errors while the API server was down?</summary>

Serving traffic does not need the API server: kube-proxy's rules and the running pods keep working; only
changes stop.

</details>

<details markdown="1"><summary>3. Name the three things that stopped a drain from starting, and their flags.</summary>

DaemonSet pods (`--ignore-daemonsets`), pods with emptyDir (`--delete-emptydir-data`), unmanaged pods
(`--force`).

</details>

<details markdown="1"><summary>4. Why did the drain with minAvailable 4 of 4 fail, and what state did it leave?</summary>

The PDB allowed no disruption, so every eviction was refused until the 25 s timeout; the node stayed
cordoned.

</details>

<details markdown="1"><summary>5. How do you roll back an upgrade?</summary>

You do not downgrade: fix forward, restore kubeadm's backups or an etcd snapshot onto old-version
control-plane nodes, or fail over to a cluster still on the old version.

</details>

## Sources

- Kubernetes version skew policy (skew limits and the supported component upgrade order).
  <https://kubernetes.io/releases/version-skew-policy/>
- Kubernetes release history and support periods. <https://kubernetes.io/releases/>
- Upgrading kubeadm clusters (no skipping minors, drain before kubelet, recovery, backups).
  <https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-upgrade/>
- Kubernetes deprecation policy and deprecated API migration guide. <https://kubernetes.io/docs/reference/using-api/deprecation-policy/>,
  <https://kubernetes.io/docs/reference/using-api/deprecation-guide/>
- Safely drain a node; specifying a disruption budget; API-initiated eviction. <https://kubernetes.io/docs/tasks/administer-cluster/safely-drain-node/>,
  <https://kubernetes.io/docs/tasks/run-application/configure-pdb/>, <https://kubernetes.io/docs/concepts/scheduling-eviction/api-eviction/>
