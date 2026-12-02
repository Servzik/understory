# Kubernetes operations

Questions on upgrades, version skew, node lifecycle, drains, backups and day-two operations. Each entry
has a spoken answer, a follow-up chain and the weak answer to avoid. Entries are added with each chapter.

---

### KOPS-01 A node drain has been "evicting" for an hour. Walk through it.

`SRE · fundamental · drain, PDB`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Reading drain output and knowing what a PodDisruptionBudget does.

**Strong spoken answer.** Drain cordons the node and evicts pods through the Eviction API, retrying
evictions that a PodDisruptionBudget refuses; with no `--timeout` it retries forever. In a lab, with a
PDB allowing no disruption (`minAvailable` equal to the replica count), drain logged "Cannot evict pod
as it would violate the pod's disruption budget" every 5 s per pod until `global timeout reached`, and
left the node cordoned. So: find the pod it is stuck on, `kubectl get pdb` for that workload
(ALLOWED DISRUPTIONS 0), and ask why: replicas equal to `minAvailable`, pods not Ready so the budget is
already used up, or a single-replica Deployment with `minAvailable: 1`. Fix by scaling up, fixing the
unhealthy pods, or with the owner's agreement relaxing the PDB. Other causes: pods with a long
termination grace period, volumes slow to detach, finalizers.

**Follow-up chain.**

1. *Why not `--disable-eviction`?* It deletes pods without consulting PDBs: an outage by choice.
2. *How do you prevent it?* PDBs with `maxUnavailable: 1`, and alerting on PDBs at zero allowed
   disruptions.

**Weak answer and red flags.** "Add --force."

**Chapter:** [C23](../03-kubernetes/23-cluster-operations.md#what-blocks-a-drain-measured).

</details>

### KOPS-02 During a control-plane upgrade the API server is down. What still works and what does not?

`Platform, SRE · senior · upgrades`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Separating control plane from data plane.

**Strong spoken answer.** Serving traffic keeps working: kube-proxy's rules, CNI routes and running
containers do not need the API server. In a lab, a single-control-plane kubeadm upgrade from 1.36.4 to
1.37.0 made `/readyz` fail for about two minutes, while a client outside the cluster sending a request
every 200 ms to the control-plane node's NodePort got only 200s (1,528 to 1,804 requests per run), and so
did a second client aimed at a worker being drained. What stops is change: no scheduling, no
scaling or rollouts, no endpoint updates (so a pod that dies is not removed from Services until the API
is back), no `kubectl`, and controllers and operators that depend on watches stall and then relist. With
three control-plane nodes upgraded one at a time the API stays available; that is the reason to run HA.

**Follow-up chain.**

1. *What about workloads that talk to the API?* Operators, leader election and anything reading
   ConfigMaps or Secrets at runtime fail or stall; leader-elected controllers may lose their lease.
2. *And the kubelets?* They keep running pods and retry their status updates.

**Weak answer and red flags.** "Everything is down until the upgrade finishes."

**Chapter:** [C23](../03-kubernetes/23-cluster-operations.md#a-kubeadm-upgrade-v1364-to-v1370-measured).

</details>

### KOPS-03 Someone deleted a production namespace an hour ago. You have last night's etcd snapshot. What do you do?

`SRE · senior · disaster recovery`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Not reaching for a full restore by reflex.

**Strong spoken answer.** Data first: if the namespace's volumes had a `Delete` reclaim policy, their
data is gone and only volume or application backups bring it back, so that is the critical path. For
the objects, a full etcd restore would bring the namespace back, but it rewinds the whole cluster to last
night: every other team's changes since then are lost, ServiceAccounts and Secrets
deleted since come back (in a lab, a token rejected after its ServiceAccount was deleted worked again
after a restore), and it means API downtime (about 33 s in the lab's single-member restore). And it does not
bring back volume data: the restored PVC was bound to an empty volume. So first try narrower paths:
re-apply the namespace from Git; restore just that namespace with Velero if it is in use; or restore the
snapshot into a throwaway etcd and API server (with the same encryption configuration), then `kubectl get
-o yaml` the namespace's objects (especially Secrets not in Git), strip `uid`, `resourceVersion` and
`ownerReferences`, and re-apply them. Recover the data from volume or application backups. Then fix the cause: RBAC that let someone
delete a namespace, admission policy or deletion protection for critical namespaces.

**Follow-up chain.**

1. *When is a full restore right?* When etcd itself is lost or corrupt, or the damage is cluster-wide.
2. *What must you do after any restore?* Restart controllers and kubelets, reconcile from Git, rotate
   credentials revoked since the snapshot.

**Weak answer and red flags.** "Restore etcd from last night."

**Chapter:** [C26](../03-kubernetes/26-disaster-recovery.md#the-restore-measured).

</details>

### KOPS-04 Walk me through upgrading an EKS cluster from 1.34 to 1.37.

`SRE, Platform · senior · EKS upgrades`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Sequencing, EKS constraints, and reading the fine print.

**Strong spoken answer.** Three steps, because the control plane moves one minor version at a time. Before each:
upgrade insights and the deprecated API guide, at least five free addresses in the cluster subnets, PDBs that allow
evictions, add-on compatibility. For each step: the control plane (which can be rolled back to the previous minor
within 7 days), then the VPC CNI, CoreDNS and kube-proxy, then the nodes. EKS's update page says managed and Fargate
nodes must be on the control plane's version before the next control plane update, and in another section that
kubelets 1.25 or newer may trail by three minors; for managed node groups I follow the first, so three node rollouts.
Managed node groups surge new nodes and drain old ones, failing with `PodEvictionFailure` if a drain takes over 15
minutes; Karpenter replaces drifted nodes; Auto Mode upgrades its own nodes.

**Follow-up chain.**

1. *How long can you wait?* 14 months of standard support per version, then 12 months of extended support at $0.60
   instead of $0.10 per cluster-hour, then an automatic upgrade.
2. *When blue/green instead?* Large jumps or risky changes, at the cost of migrating workloads.

**Weak answer and red flags.** "Click upgrade to 1.37." Upgrading nodes before the control plane.

**Chapter:** [D5](../04-cloud/05-eks.md#upgrades-and-versions-documentation-computed).

</details>

### KOPS-05 A team's Deployment "hangs" at 5 of 8 replicas with no error from `kubectl apply`. What happened?

`Platform, SRE · senior · quotas`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Where admission refusals for controllers surface.

**Strong spoken answer.** The namespace has a ResourceQuota. The Deployment and its ReplicaSet were accepted, but the
ReplicaSet controller's pod creations were refused at admission. That shows as `FailedCreate` events on the
ReplicaSet, not as an error to the person who applied. In a lab with a pod quota of 5, `apply` succeeded, 5 of 8
pods ran, and the event read "exceeded quota: compute, requested: pods=1, used: pods=5, limited: pods=5". Check
`kubectl describe rs` or events, and `kubectl get resourcequota` for used against hard. Fix by right-sizing the
quota or the request. Prevent it with quota dashboards, an alert on those events, and CI rollout timeouts that print
events.

**Follow-up chain.**

1. *Terminating pods?* They still count against a pod quota until they are gone.
2. *Pods rejected for missing requests?* A CPU or memory quota without LimitRange defaults.

**Weak answer and red flags.** "The scheduler is slow." Looking only at pod events (there are no pods).

**Chapter:** [K1](../11-system-design/01-multi-tenant-kubernetes.md#deep-dive-1-what-the-bundle-stops-and-what-a-tenant-can-still-undo-measured).

</details>

### KOPS-06 Two distributed training jobs were submitted together and the GPU cluster is full, but nothing is training. What happened?

`Platform, AI-infra · senior · GPU scheduling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Gang scheduling.

**Strong spoken answer.** Each job's pods were placed one at a time, so each job got part of the nodes it needs and
waits for the rest, which the other job holds. For two 96-GPU jobs on 128 GPUs placed alternately, each gets 8 of its
12 pods and all 128 GPUs are held with no progress. The fix is all-or-nothing admission: a queueing layer such as Kueue
admits a workload only as a whole, and its `waitForPodsReady` setting evicts and requeues a workload whose pods are not
all ready within a timeout. Kueue's documentation describes exactly this deadlock for jobs that need all pods at once.

**Follow-up chain.**

1. *Immediate fix?* Delete or suspend one job so the other can complete.
2. *Timeout value?* From measured startup times (image pulls, data loading), so healthy jobs are not evicted.

**Weak answer and red flags.** "Add more GPUs." "The scheduler will sort it out."

**Chapter:** [K6](../11-system-design/06-gpu-cloud.md#deep-dive-1-gangs-and-deadlock-computed).

</details>

### KOPS-07 Teams own fixed GPU quotas, yet one team queues for hours while GPUs sit idle. What do you change?

`Platform, AI-infra · senior · quotas`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Borrowing, preemption and their cost.

**Strong spoken answer.** Put the teams' queues in one cohort so idle quota can be borrowed, and let owners reclaim it
by preempting jobs that run on borrowed quota. In a simulation of four bursty teams on 128 GPUs, checked against Erlang
C, strict quotas gave a p95 wait of about 11 hours. Borrowing cut it to half an hour, and preemption to about 11
minutes. Preemption lost 141 GPU-hours a week with 30-minute checkpoints and 355 without, so checkpointing must be a
requirement for borrowing.

**Follow-up chain.**

1. *Who gets preempted?* Only work on borrowed quota, newest first.
2. *Large jobs?* They can starve behind smaller ones; reserve or order them strictly.

**Weak answer and red flags.** "Raise every team's quota." "Preemption is free."

**Chapter:** [K6](../11-system-design/06-gpu-cloud.md#deep-dive-2-quotas-borrowing-and-preemption-simulated).

</details>

### KOPS-08 A team says its Deployment is "deployed" but only half the pods exist, with no errors. What happened?

`SRE, Platform · fundamental · quotas`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** How quota failures surface.

**Strong spoken answer.** A ResourceQuota stops pod creation, not the Deployment: the ReplicaSet keeps trying and
records `FailedCreate` events with `exceeded quota`. In a handbook lab an 8-replica Deployment at 200m in a namespace
with `requests.cpu: 1` (100m already used) ran 4 pods, and the only trace was that event. I would check
`kubectl describe rs` and `kubectl describe resourcequota`, then raise the quota or right-size requests, and add an
alert on quota usage near its limit so this is not discovered by users.

**Follow-up chain.**

1. *Why might pods without requests fail outright?* A CPU or memory quota makes requests mandatory unless a LimitRange injects defaults.

**Weak answer and red flags.** Looking only at the Deployment's status.

**Chapter:** [C24](../03-kubernetes/24-multi-tenancy-cost.md).

</details>

### KOPS-09 How do you stop tenants from using the platform's high PriorityClass?

`Platform, Security · senior · priority classes`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Cluster-scoped objects in a namespaced tenancy model.

**Strong spoken answer.** PriorityClasses are cluster-scoped, so RBAC on a namespace cannot restrict them; on a default
API server a tenant pod in the lab used `platform-critical`, `system-cluster-critical` and `system-node-critical`.
The documented fix is the ResourceQuota admission configuration: list the class under `limitedResources`, and pods
at that class are admitted only in namespaces with a quota scoped to it. In the lab a tenant pod was then refused
with `insufficient quota to match these scopes`, while the platform namespace still worked. An alternative is a
ValidatingAdmissionPolicy that allows classes per namespace label.

**Follow-up chain.**

1. *Why does it matter?* A higher priority preempts other tenants' pods, and PodDisruptionBudgets are only best effort for preemption.

**Weak answer and red flags.** "Only kube-system can use system classes."

**Chapter:** [C24](../03-kubernetes/24-multi-tenancy-cost.md), [C6](../03-kubernetes/06-scheduler.md).

</details>

### KOPS-10 What does a virtual cluster (vcluster) isolate, and what does it not?

`Platform, Security · senior · virtual clusters`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Control plane versus data plane tenancy.

**Strong spoken answer.** It gives each tenant its own API server: in the lab the tenant was `system:masters`,
created a CRD and namespaces that did not exist on the host, and ran Kubernetes v1.36.6 on a v1.37.0 host. Its pods,
though, are host pods in one host namespace with translated names, so data plane isolation is still the host's job:
a tenant pod reached a pod in another host namespace, and a privileged `hostPID` pod created inside ran on the
host node until the host namespace enforced Pod Security `baseline`, after which it stayed Pending with a sync
error. So I pair virtual clusters with Pod Security, NetworkPolicy and quotas on the host namespace, and dedicated
nodes or sandboxing for untrusted tenants.

**Follow-up chain.**

1. *What does it cost?* A control-plane pod per tenant: the syncer used about 340 MiB in the lab.

**Weak answer and red flags.** "Virtual clusters are as isolated as real clusters."

**Chapter:** [C24](../03-kubernetes/24-multi-tenancy-cost.md).

</details>

### KOPS-11 A 3,000-replica rollout takes minutes, but API server CPU and etcd latency look fine. Why?

`SRE, Platform · senior · client rate limits`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Client-side throttling in controllers.

**Strong spoken answer.** The ReplicaSet controller creates pods through the controller manager's client, which
client-go rate-limits with `--kube-api-qps` and `--kube-api-burst` (20 and 30 by default). In a KWOK lab 3,000 pods
took about 150 s, 20 a second, with the API server idle. Raising the limits to 200 and 400 created them in about 14 s,
and then the scheduler, at its default 50 QPS, became the limit: all Running after about 60 s. I would raise limits
step by step with API Priority and Fairness in place and watch API server and etcd latency, because the load moves
to them.

**Follow-up chain.**

1. *How do you see throttling?* Client-go logs "client-side throttling" waits; work queue depth and latency metrics grow; workload status lags.

**Weak answer and red flags.** Scaling the API servers first.

**Chapter:** [C25](../03-kubernetes/25-scale-limits.md), [C7](../03-kubernetes/07-controllers.md).

</details>

### KOPS-12 What grows with the number of nodes, even with no applications?

`Platform · senior · scale`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Per-node costs on the control plane.

**Strong spoken answer.** Heartbeats (each is a Lease update, plus node status), DaemonSet pods (one per node per
DaemonSet), watchers per node (kube-proxy, the CNI agent, node-level agents), and endpoint fan-out to those watchers.
In a lab 500 KWOK nodes raised idle etcd writes from under 100 to several thousand revisions a minute and brought
1,000 DaemonSet pods from just kube-proxy and the CNI. Bigger nodes, fewer DaemonSets and splitting clusters reduce it.

**Follow-up chain.**

1. *Why did DaemonSets land on fake nodes?* They tolerate every taint by design, like most node agents.

**Weak answer and red flags.** "Nodes are free until they run pods."

**Chapter:** [C25](../03-kubernetes/25-scale-limits.md).

</details>

### KOPS-13 Why is a Service with 3,000 pods a problem, and what does Kubernetes do about it?

`SRE · senior · EndpointSlices`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Endpoint fan-out.

**Strong spoken answer.** Every endpoint change must reach every kube-proxy (one per node) and other watchers. The
legacy Endpoints object held every address in one object, so each change resent all of them; in the lab it stopped
at 1,000 addresses with `endpoints.kubernetes.io/over-capacity: truncated`. EndpointSlices split the set (30 slices
of 100 for 3,000 pods), so a change rewrites and sends one slice. SIG Scalability's tested envelope still caps
endpoints per Service at 250, so I would also consider splitting the Service or topology-aware routing.

**Follow-up chain.**

1. *Who still reads Endpoints?* Old controllers and tools; they see only 1,000 addresses.

**Weak answer and red flags.** "Services have no size limit."

**Chapter:** [C25](../03-kubernetes/25-scale-limits.md), [C12](../03-kubernetes/12-services.md).

</details>
