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
