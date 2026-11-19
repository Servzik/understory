# Kubernetes storage

Questions on persistent volumes, StorageClasses, CSI drivers, topology, expansion, snapshots and
stateful workloads. Each entry has a spoken answer, a follow-up chain and the weak answer to avoid.
Entries are added with each chapter.

---

### KS-01 A claim has been Pending for ten minutes. Walk through the diagnosis.

`SRE, Platform · fundamental · PVC, StorageClass`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Reading the claim's events and knowing which component acts next.

**Strong spoken answer.** First, is anything waiting for it? With a `WaitForFirstConsumer` class a claim
stays Pending until a pod uses it; the event says "waiting for first consumer to be created before
binding", and that is normal. If a pod exists, read the claim's events: `ExternalProvisioning` with
"Waiting for a volume to be created either by the external provisioner ..." means the provisioner has not
acted, so check that the driver's controller pod and its provisioner sidecar are running (in a lab, with
the driver scaled to zero, that was exactly the event); `ProvisioningFailed` carries the driver's reason,
such as an access mode it cannot provide (local-path: "only supports ReadWriteOnce and ReadWriteOncePod")
or a restore smaller than its snapshot. Also check the class: a claim with no `storageClassName` gets
the default class only if one is marked default, `storageClassName: ""` asks for a pre-created PV with
no class, and an unknown class name leaves the claim unprovisioned (its events say so). With storage
capacity tracking, the scheduler can find no node with enough space; with `WaitForFirstConsumer`, a
`volume.kubernetes.io/selected-node` annotation pointing at a node that has gone can block
provisioning. For static PVs, check that size, access mode, class and `volumeName` match. A Kubernetes
ResourceQuota is not a cause: it rejects the claim at creation, so the claim never exists.

**Follow-up chain.**

1. *The claim is Bound but the pod is Pending?* Scheduling: the PV's node affinity, RWOP in use, attach
   limits; the pod's `PodScheduled` message names the filter.
2. *Why not use Immediate everywhere?* The volume would be created before the scheduler picks a node and
   could land in a zone where the pod cannot run.

**Weak answer and red flags.** "Delete and recreate the claim."

**Chapter:** [C18](../03-kubernetes/18-storage.md#binding-waitforfirstconsumer-and-node-affinity-measured).

</details>

### KS-02 After a node failure, a StatefulSet replica will not come back. What is going on, and what do you do?

`SRE · senior · StatefulSet, topology, VolumeAttachment`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** That volumes pin pods, the attach/detach mechanics on node loss, and
the safe recovery options.

**Strong spoken answer.** The replica's claim is bound to a volume that lives on that node (local
storage) or in that node's zone (cloud block), and the PV's node affinity says so. The old pod stays on
the unreachable node until someone deletes it; a StatefulSet will not create a replacement while it
exists, because two pods with one identity would be unsafe. Once it is force-deleted (or the node gets
the `out-of-service` taint), the replacement is Pending: in a lab with a node-local volume it said
"didn't match PersistentVolume's node affinity" until the node returned, and then it ran with its data.
For an attachable volume (a cloud disk in a healthy zone), the old VolumeAttachment still blocks attaching
it elsewhere (`Multi-Attach`): after the pod is gone, the attach/detach controller waits up to six
minutes for an unmount report and then force-detaches, or an operator who has confirmed the node is off
applies the `node.kubernetes.io/out-of-service` taint, which skips the wait. Do not delete
VolumeAttachment objects by hand. Options: bring the node or zone back; if the data is replicated
elsewhere (database replicas), delete the claim so a new volume is provisioned and let the application
resync; or restore the claim from a snapshot or backup. Force-delete only when you know the node is down,
or two writers may share the volume.

**Follow-up chain.**

1. *How do you avoid this?* Replicas across zones with topology spread, and replication in the
   application; size quorum so one zone can be lost.
2. *What is the out-of-service taint for?* An operator's statement that the node is really shut down
   (it must be NotReady), so its pods are deleted and volumes detached without waiting; applied to a
   running node it can let two writers share a volume.

**Weak answer and red flags.** "Wait, Kubernetes will reschedule it to another zone."

**Chapter:** [C18](../03-kubernetes/18-storage.md#a-statefulset-whose-node-goes-away-measured).

</details>
