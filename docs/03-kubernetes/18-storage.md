# C18 Storage: CSI, PV/PVC, topology, snapshots

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-19
**Prerequisites:** [A7](../01-foundations/07-filesystems-io.md) (filesystems, I/O and queue depth),
[C6](06-scheduler.md) (the scheduler's filters), [C10](10-workloads.md) (StatefulSets and drains).

**Progress**

- [ ] I can follow a volume from claim to mount: provision, attach, stage, publish
- [ ] I can explain binding modes, access modes, reclaim policies, expansion and snapshots
- [ ] I can debug a pod stuck Pending or ContainerCreating because of a volume
- [ ] I can say what happens to a StatefulSet's volumes when a node or zone fails
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Stateless pods move freely; pods with volumes do not. A volume ties a pod to a node or zone, adds two or
three asynchronous controllers between "pod created" and "container running", and turns node and zone
failures into scheduling problems. Most storage incidents in Kubernetes are not about disks at all:
they are a claim that never binds, a volume still attached to a dead node, a resize that "did nothing", a
driver that is not registered on a node, or a StatefulSet that cannot move. Interviewers ask "why is my pod
stuck in ContainerCreating with a volume?" and "what happens to a StatefulSet when a zone fails?" because
the answers require the whole pipeline, not a definition of PV and PVC.

## Mental model

```text
 PersistentVolumeClaim (namespace, app team)  ── storageClassName, accessModes, size, optional dataSource
        │ PV controller (kube-controller-manager) binds it to a PersistentVolume, or asks for one:
        ▼
 StorageClass ── provisioner, reclaimPolicy, volumeBindingMode, allowVolumeExpansion, parameters
        │ external-provisioner sidecar  → CSI CreateVolume (controller service)      → PV created, bound
        │   (Immediate: now; WaitForFirstConsumer: after the scheduler writes the annotation
        │    volume.kubernetes.io/selected-node on the claim, using that node's topology)
        ▼
 pod scheduled; the scheduler's volume filters check the PV's nodeAffinity, RWOP, attach limits
        │ attach/detach controller creates a VolumeAttachment → external-attacher → ControllerPublishVolume
        ▼
 kubelet on the node:  NodeStageVolume (format, mount once per node: the "global mount")
                       NodePublishVolume (bind-mount into /var/lib/kubelet/pods/<uid>/volumes/...)
        ▼
 container sees /data.  Expansion: external-resizer (ControllerExpandVolume) then kubelet (NodeExpandVolume).
 Snapshots: VolumeSnapshot → snapshot-controller → VolumeSnapshotContent → csi-snapshotter → CreateSnapshot.
```

The CSI specification defines three gRPC services, often served by one binary: **Identity**,
**Controller** (create, delete, attach, snapshot, expand; usually deployed as a Deployment with the
provisioner, attacher, resizer and snapshotter sidecars) and **Node** (stage, publish, expand on the
node; a DaemonSet with the node-driver-registrar sidecar, which registers the driver with the kubelet so
it appears in the node's CSINode object). The lab's test driver runs all of it in one pod. A driver whose
CSIDriver object says `attachRequired: false` skips the attach step, and no VolumeAttachment is created.
The in-tree **cloud** volume plugins were migrated: their API fields are translated to the matching CSI
driver, which must be installed. Some in-tree plugins remain in the kubelet (`hostPath`, `local`, NFS,
iSCSI, FC); the lab's local-path provisioner creates `hostPath` PVs, which the kubelet mounts itself.

## How it actually works

### The setup (measured)

The lab uses a three-node kind cluster (Kubernetes v1.37.0; workers labelled `zone-a` and `zone-b`) with
two provisioners:

| StorageClass | Provisioner | Reclaim | Binding | Expansion |
|---|---|---|---|---|
| `standard` (default) | `rancher.io/local-path` (kind's build `v20260820-69b56db7`) | Delete | WaitForFirstConsumer | not allowed |
| `csi-hostpath-sc` | `hostpath.csi.k8s.io` | Delete | Immediate | allowed |

The CSI hostpath driver is kubernetes-csi's test driver (release v1.19.0, plugin image `v1.18.0`), with
the sidecars csi-provisioner v6.4.0, csi-attacher v4.13.0, csi-resizer v2.3.0, csi-snapshotter v8.7.0,
node-driver-registrar v2.18.0 and livenessprobe v2.20.0, all in **one pod on one node**: it is a
single-node driver that keeps volumes in a directory on that node, so the lab pins it there. Its
CSIDriver object says `attachRequired: true`, `podInfoOnMount: true`, modes `Persistent` and
`Ephemeral`, `fsGroupPolicy: File`, and only that node's CSINode lists the driver, with the topology
key `topology.hostpath.csi/node`. The snapshot CRDs and controller come from external-snapshotter v8.7.0
(whose manifest at that tag deploys the controller image v8.6.0). The lab applies the driver's manifests
and the sidecars' RBAC files with `kubectl`; it does not run the project's deploy script.

### Binding: WaitForFirstConsumer and node affinity (measured)

A claim on `standard` stayed **Pending** with the event `WaitForFirstConsumer`: "waiting for first
consumer to be created before binding". Once pod `a1` (pinned to one worker) used it, the scheduler wrote
`volume.kubernetes.io/selected-node=<that worker>` on the claim, the events ran
`ExternalProvisioning`, `Provisioning`, `ProvisioningSucceeded` and the claim was Bound to a PV with
`nodeAffinity` `kubernetes.io/hostname=<that worker>` and a `hostPath` of
`/var/local-path-provisioner/pvc-<uid>_s_lp` (type `DirectoryOrCreate`); the file the pod wrote was in
that directory on the node. A second pod pinned to the other worker was **Pending**: "0/3 nodes are
available: 1 node(s) didn't match PersistentVolume's node affinity, ...". A third pod on the same node
as the first ran and shared the volume.

`WaitForFirstConsumer` exists for exactly this: a volume that can live in only one place (one node for
local storage, one zone for a cloud block disk) must be created where the pod will run. With
`Immediate` the volume is created first, wherever the driver chooses, and the pod must then follow it;
a pod whose other constraints (zone affinity, resources, taints) exclude that place can never run.
`allowedTopologies` on a StorageClass restricts where volumes may be created. A pod that sets
`spec.nodeName` directly bypasses the scheduler, so nobody writes `selected-node` and a
`WaitForFirstConsumer` claim it uses is never provisioned (from the documentation, not measured).

### Access modes, sizes and resizing (measured)

| What | Result |
|---|---|
| `ReadWriteMany` claim on local-path | Pending; `ProvisioningFailed`: "NodePath only supports ReadWriteOnce and ReadWriteOncePod (1.22+) access modes" |
| 50 MiB written into a **10Mi** local-path claim | succeeded (`52428800 bytes ... copied`); `du` 51 MiB |
| `ReadWriteOncePod` claim (CSI), second pod on the **same** node | Pending: "1 node(s) unavailable due to PersistentVolumeClaim with ReadWriteOncePod access mode already in-use by another pod" |
| `ReadWriteOnce` claim, second pod on the same node (section 1) | Running, sharing the volume |
| Resize of a claim whose class does not allow expansion | `Forbidden`: "only dynamically provisioned pvc can be resized and the storageclass that provisions the pvc must support resize" |

Access modes describe what a volume can do; Kubernetes uses them for matching and for a few specific
checks, and the documentation is explicit that they are not write protection once a volume is mounted.
`ReadWriteOnce` (RWO) means one **node**, not one pod, so pods on the same node share it (measured). That
"one node" is enforced only where something checks it: the attach/detach controller refuses to attach an
attachable RWO volume to a second node (a `Multi-Attach` error event), and a node-pinned PV cannot reach
another node anyway; for an NFS-style volume nothing stops several nodes. `ReadWriteOncePod` (RWOP)
means one pod, enforced by the scheduler (measured), and per the documentation only for CSI volumes.
`ReadOnlyMany` needs `readOnly: true` in the pod's volume to actually be read-only. `ReadWriteMany`
needs storage that supports it (NFS, CephFS, cloud file services), and the provisioner decides whether it
can satisfy a request. A claim's size is a request to the provisioner, and enforcement is up
to the storage: cloud block devices have the size they were created with, but directory-based
provisioners such as local-path (and the hostpath driver, whose `df` in a pod showed the node's whole
filesystem, 1006.9G) do not limit anything.

### The CSI path: provision, attach, mount, expand (measured)

A claim on `csi-hostpath-sc` (`Immediate`) was **Bound with no pod**; its PV named the driver, a
`volumeHandle` and `nodeAffinity` `topology.hostpath.csi/node=<driver node>`: CSI topology, the general
form of "this volume lives here". There was no VolumeAttachment yet. When pod `b1` started, a
**VolumeAttachment** appeared (attacher `hostpath.csi.k8s.io`, the node, `attached=true`), and the
volume was mounted in the pod at `/data` from
`/var/lib/kubelet/pods/<pod uid>/volumes/kubernetes.io~csi/<pv>/mount` on the node. The filesystem
type the pod saw (ext4) is the kind node's own: the hostpath driver's NodeStageVolume formats nothing (its
source only records state), and a real block driver would format and mount the device there. The kubelet
reported `kubelet_volume_stats_capacity_bytes` and `kubelet_volume_stats_used_bytes` for this CSI claim,
and **no** series for the local-path claim, whose PV is a `hostPath` (measured): the monitoring gap is
real for directory-based provisioners.

**Online expansion.** Patching the running pod's claim from 1Gi to 2Gi changed the PV to 2Gi within a
second (the controller half, `ControllerExpandVolume`), and the claim showed the condition
`FileSystemResizePending` ("Waiting for user to (re-)start a pod to finish file system resize of volume on
node."). The claim's own capacity reached 2Gi **62 to 75 s (three runs)** later, with the pod still running and no restart,
and the events included `ExternalExpanding`, `Resizing`, `FileSystemResizeRequired` and
`FileSystemResizeSuccessful`: the kubelet did the node half without a restart. Why it took about a
minute is inference (the kubelet's periodic volume reconciliation), not measured. So the message is
misleading for a driver that supports online expansion; a driver that supports only offline expansion
does need the pod restarted. The class must set `allowVolumeExpansion: true`. Claims grow; after a
failed expansion, newer Kubernetes versions allow lowering the request again, but not below the current
capacity (the RecoverVolumeExpansionFailure feature; check its stage for your version).

### Snapshots, restore and clone (measured)

A `VolumeSnapshot` of the claim (class `csi-hostpath-snapclass`, `deletionPolicy: Delete`) became
`readyToUse` within **1 s (two runs, 1 s polling)** of creation with `restoreSize` 2Gi and a bound `VolumeSnapshotContent` holding the
driver's `snapshotHandle`, the cluster-scoped object, like a PV for a PVC. The lab wrote a line before
and a line after the snapshot, then created two claims:

| New claim | `dataSource` | Contents |
|---|---|---|
| `restored` | the VolumeSnapshot | `hello-from-b1 before-snapshot`: the data as of the snapshot |
| `clone` | the live claim `c1` | also `after-snapshot`: a copy as of the clone |
| `toosmall` (1Gi) | the 2Gi snapshot | Pending; `ProvisioningFailed`: requested size is less than the snapshot's |

A snapshot is only as consistent as what was on disk: per its source, the hostpath driver archives
the directory; a cloud driver takes a block-level snapshot of whatever the filesystem had written
(crash-consistent). For databases, quiesce or use the database's own backup, and test restores.
Snapshots usually live in the same storage system, so they are not a backup against losing it; backup
tools such as Velero copy data elsewhere only with their data-mover or file-system backup features (plain
CSI snapshots stay where they are). With `deletionPolicy: Delete` on the snapshot class (as here),
deleting the VolumeSnapshot, or its namespace, deletes the snapshot in the storage system; use `Retain`
for snapshots that serve as backups.

### Reclaim policies (measured)

- **Delete** (local-path `standard`): deleting the claim removed the PV within **2 to 3 s** and the directory on
  the node.
- **Retain** (a copy of the class with `reclaimPolicy: Retain`): after the claim was deleted the PV was
  **Released**, still holding `claimRef` to the old claim, and the file was still on the node. A new
  claim naming the PV (`volumeName`) stayed Pending with `FailedBinding`: "volume ... already bound to a
  different claim." After an administrator removed the PV's `claimRef` it was free again (its phase right after the patch was Available),
  bound to the waiting claim, and a pod read the old file. Removing `claimRef` lets **any** matching claim
  take the volume; to hand it to one specific claim, set `claimRef` to that claim instead (pre-binding).

Retain is how you keep data through a mistaken `kubectl delete pvc`, at the cost of manual clean-up and
of PVs (and cloud disks) that accumulate if nobody looks. Changing a PV's own
`persistentVolumeReclaimPolicy` to `Retain` before risky operations is a common safety step.

### When the CSI driver is down (measured)

The lab scaled the hostpath plugin to zero. Because this test driver runs its controller and node
services in one pod, that stops both at once; in production they fail separately (below). The node's
CSINode listed no drivers.

| Operation | Result |
|---|---|
| New claim | Pending: `ExternalProvisioning` "Waiting for a volume to be created either by the external provisioner 'hostpath.csi.k8s.io' or manually by the system administrator..." |
| New pod on an existing claim | `ContainerCreating`; after **120 to 121 s** `FailedAttachVolume`: "AttachVolume.Attach failed ... timed out waiting for external-attacher of hostpath.csi.k8s.io CSI driver to attach volume" (the VolumeAttachment existed with `attached=false`) |
| Deleting a pod with a mounted volume | the pod stayed (phase Failed); the kubelet's `UnmountVolume.TearDown` failed: "driver name hostpath.csi.k8s.io not found in the list of registered CSI drivers" |
| Running pod `b1`, mounted before the outage | wrote and read its volume during the outage |
| Driver back on the same node | the claim bound, the pod ran and the deleted pod went, 9 to 17 s after the plugin was ready |

The running pod kept using its mounted volume; only changes stopped. That holds for drivers whose data
path is the kernel (block devices, bind mounts); for FUSE-based drivers the mount is served by a process
in the node plugin, and it can die with it. Separated as they occur in production:

- **Controller service down** (its Deployment, or its sidecars): provisioning, attach, detach, resize
  and snapshots stall; volumes already attached keep being mounted and used on their nodes.
- **Node plugin down on one node**: that node cannot stage, publish or unmount (`FailedMount`, pods stuck
  `Terminating`, the kubelet's "not found in the list of registered CSI drivers"); other nodes are fine.
  A failed DaemonSet rollout can spread this node by node.

Two notes on earlier runs, before the script reached its current form: in one, the script did not wait
for the previous pod's volume to detach, and the new pod got no `FailedAttachVolume` within 200 s (the
VolumeAttachment's state was not recorded); in another, the plugin was not yet pinned and probably
restarted on the other worker (that run did not print where): afterwards the new claim bound, but the
pod on the first node's volume stayed Pending and the deleted pod was still there after 300 s.

### A StatefulSet whose node goes away (measured)

A one-replica StatefulSet with a local-path `volumeClaimTemplate` ran `db-0` on one worker, its PV pinned
there. The lab stopped that node's container. The node became `Ready=Unknown` after **45 to 47 s in three runs**; `db-0` still showed Running (nothing deletes pods on an unreachable node until the
`unreachable` taint's 300 s toleration expires, and even then the pod object stays until the node
confirms or someone force-deletes it, as C10 measured). After a force delete, the new `db-0` was
**Pending**: "0/3 nodes are available: 1 node(s) didn't match PersistentVolume's node affinity, 2 node(s)
had untolerated taint(s)". When the node started again, `db-0` ran there within seconds with its data
(`started-on-db-0` twice).

Not measured here, by extension: cloud block volumes behave the same way at zone level. An EBS volume
or a zonal Persistent Disk lives in one zone, so a StatefulSet pod in a failed zone cannot be
rescheduled to another zone; its replacement is Pending on volume node affinity until the zone returns.
Surviving a zone loss needs replication above the volume (the database's own replicas in each zone, or a
regional or replicated storage system), not a reschedule.

Also not measured (the hostpath driver has one node): with attachable volumes, the VolumeAttachment to
the dead node blocks attaching an RWO volume elsewhere (a `Multi-Attach` error event). Force-deleting the
pod is not enough by itself: the attach/detach controller still waits up to its maximum unmount wait
(six minutes) for the node to report the volume unmounted, then force-detaches. The
`node.kubernetes.io/out-of-service` taint skips that wait; an operator applies it only after confirming
the node is really shut down (and NotReady), because detaching from a node that is still writing corrupts
data (Kubernetes documentation, non-graceful node shutdown; C10). Never delete VolumeAttachment objects
by hand to hurry this. A StatefulSet's `persistentVolumeClaimRetentionPolicy` (`whenDeleted`,
`whenScaled`: `Retain` or `Delete`) decides whether its claims survive deleting or scaling down the
StatefulSet.

### Performance and limits

Not measured in the lab (kind's volumes are directories on one disk), but asked about:

- **Cloud block volume limits**: IOPS and throughput are provisioned (gp3, io2, Premium SSD v2) or tied
  to size; some types burst on credits and then fall back (gp2, st1). An "unexplained" latency step after
  hours of load is often an exhausted burst bucket. Measure with `fio` against the real class (A7).
- **Per-node attach limits**: a node can attach only so many volumes (the CSINode
  `drivers[].allocatable.count` the driver reports); the scheduler counts them, and pods beyond the limit
  stay Pending.
- **`fsGroup` ownership changes**: with `fsGroup` set, the kubelet may change ownership of every file on
  mount; on large volumes this makes `ContainerCreating` take minutes. `fsGroupChangePolicy:
  OnRootMismatch` skips it when the top directory already matches, and drivers can declare
  `fsGroupPolicy` (`File`, as here; `None`; `ReadWriteOnceWithFSType`).
- **Network file systems** (NFS, EFS, Azure Files): RWX, but metadata-heavy workloads (many small files,
  `git`, package installs) are slow and latency adds per operation.
- **Local NVMe** (local PVs): fastest, but node-bound: the node failure above is the trade.
- **SELinux relabelling** on hosts with SELinux enforcing can also slow mounts of large volumes; drivers
  can take over group ownership themselves (`VOLUME_MOUNT_GROUP` node capability) instead of the
  kubelet's recursive change.

### Other volume features to know (not measured)

- **Generic ephemeral volumes**: a `volumeClaimTemplate` inside the pod spec; a claim is provisioned per
  pod and deleted with it, so per-pod scratch space can use any StorageClass.
- **CSI ephemeral (inline) volumes**: a driver-provided volume defined inline in the pod, for drivers that
  list `Ephemeral` in `volumeLifecycleModes` (the lab's driver does); used by secrets-store and
  certificate drivers.
- **`volumeMode: Block`**: the claim is a raw block device exposed with `volumeDevices` instead of a
  filesystem; for databases and storage engines that manage blocks themselves.
- **Storage capacity tracking**: drivers that set `storageCapacity: true` (the lab's driver: false)
  publish CSIStorageCapacity objects per topology segment, and the scheduler avoids nodes without enough
  space for a `WaitForFirstConsumer` claim.
- **VolumeAttributesClass**: changing mutable volume parameters such as IOPS or throughput on a bound
  claim, where the driver supports it.
- **Volume populators** (`dataSourceRef`): fill a new claim from a custom resource (a backup, an image)
  instead of only a snapshot or another claim.
- **Volume group snapshots**: one consistent snapshot of several claims (VolumeGroupSnapshot), for
  applications spread over multiple volumes.
- **Volume health**: the external-health-monitor sidecar reports abnormal volumes as events and the
  kubelet metric `kubelet_volume_stats_health_status_abnormal`.
- **Protection finalizers**: `kubernetes.io/pvc-protection` keeps a claim in `Terminating` while a pod uses
  it, and `kubernetes.io/pv-protection` keeps a bound PV; the external-provisioner can add its own
  finalizer so a PV's reclaim policy is honoured even if the PV is deleted before its claim.
- **local-path versus `local` PVs**: local-path makes `hostPath` PVs with node affinity from a directory;
  `local` PVs are pre-created for real disks or partitions (often by a static provisioner) and are a
  first-class volume type; both are node-bound.

Check each feature's stage for your Kubernetes version before relying on it.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c18.sh                  # about 8 minutes; one three-node kind cluster
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c18.sh   # keep cluster c18 to explore
```

Commands to know:

```bash
kubectl get sc; kubectl get pvc -A; kubectl get pv
kubectl describe pvc NAME                 # events: WaitForFirstConsumer, ExternalProvisioning, ProvisioningFailed
kubectl get pod NAME -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}'
kubectl get volumeattachment              # attacher, node, attached, attachError
kubectl get csidriver; kubectl get csinode NODE -o yaml   # registered drivers, topology keys, allocatable
kubectl get volumesnapshot,volumesnapshotcontent,volumesnapshotclass
kubectl patch pvc NAME -p '{"spec":{"resources":{"requests":{"storage":"2Gi"}}}}'
journalctl -u kubelet | grep -E 'MountVolume|UnmountVolume|AttachVolume'   # on the node
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Create a claim on `csi-hostpath-sc` and a pod pinned to a worker **without** the driver. What does the
   scheduler say, and would `WaitForFirstConsumer` have helped?
2. Delete a claim while a pod still uses it. What do `kubectl get pvc` and the claim's finalizers show,
   and when is it actually deleted?
3. Set `fsGroup: 2000` on a pod and write 10,000 files to its volume; restart the pod with and without
   `fsGroupChangePolicy: OnRootMismatch` and time `ContainerCreating`.
4. Delete the VolumeSnapshot while `restored` exists. What happens to the content and the restored claim?
5. Scale the StatefulSet to 2 with pod anti-affinity and stop one node again. Which replica survives,
   and which claim is Pending?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Claim Pending, no pod | `WaitForFirstConsumer` (normal) | Event `WaitForFirstConsumer` | Create the pod |
| Claim Pending with a pod | Provisioner not running, unknown class, unsupported access mode, cloud-side quota, no capacity | `ExternalProvisioning` waiting; `ProvisioningFailed` message | Fix the driver or the request (a Kubernetes ResourceQuota rejects the claim at creation instead) |
| Pod Pending "didn't match PersistentVolume's node affinity" | Volume lives on another node or zone | PV `nodeAffinity`; node or zone down | Wait for it, restore elsewhere, or replicate above the volume |
| Pod Pending, RWOP | Another pod holds the claim | Scheduler message | One pod per claim, by design |
| Pod `ContainerCreating`, `FailedAttachVolume` | Attacher down, cloud API error, attach limit, volume attached elsewhere (`Multi-Attach`: often a Deployment rolling update with an RWO claim, or a dead node) | VolumeAttachment `attached`/`attachError`; events | Fix the controller; `Recreate` strategy or a StatefulSet for RWO; dead node: wait for force-detach, or out-of-service taint once it is confirmed off |
| Pod `ContainerCreating`, `FailedMount` | Node plugin missing ("not found in the list of registered CSI drivers"), fsGroup chown, wrong fsType | kubelet journal; CSINode drivers | Fix the node plugin DaemonSet; `OnRootMismatch` |
| Pod stuck `Terminating` | Unmount failing on the node | kubelet `UnmountVolume.TearDown failed` | Restore the node plugin; force delete only when the node is gone |
| Resize "did nothing" | Node half pending or class not expandable | `FileSystemResizePending`; `Forbidden` | Wait for kubelet sync or restart the pod; enable expansion |
| Disk full despite a big claim | Size not enforced (directory provisioners) or filesystem not grown | `df` in the pod; no volume stats for `hostPath` PVs | Use enforcing storage; finish the resize |
| Data gone after `delete pvc` | Reclaim `Delete`; StatefulSet claim retention `Delete` | PV gone | Retain for valuable data; backups |

## Trade-offs and alternatives

| Option | Gains | Costs |
|---|---|---|
| Cloud block (EBS, PD, Azure Disk), RWO | Simple, snapshots, size and IOPS controls | Zonal, attach time on failover, one node at a time |
| Regional or replicated block (regional PD, Ceph RBD, Portworx, Longhorn) | Survives a zone or node | Cost, write latency, another system to run |
| Network file (EFS, Filestore, Azure Files, NFS, CephFS), RWX | Shared, any node or zone | Latency per operation, small-file performance |
| Local PV / local NVMe | Fastest, cheapest per IOPS | Bound to the node; data lost with it; the app must replicate |
| No volumes: database as a service, object storage | No storage operations in the cluster | Network dependency, cost, less control |

## Production concerns

- **Default StorageClass**: one, deliberately chosen; claims without a class get it. Use
  `WaitForFirstConsumer` for any zonal or local storage.
- **Zones**: spread StatefulSet replicas with topology spread constraints (C6), and size each zone to take
  over; volumes do not move between zones.
- **Backups and restores**: snapshots plus copies outside the storage system; scheduled restore tests,
  including restoring into a different cluster.
- **Reclaim policy for valuable data**: Retain, with a process to clean up Released volumes.
- **Monitoring**: kubelet volume stats (`kubelet_volume_stats_used_bytes` and
  `kubelet_volume_stats_capacity_bytes` were present for the CSI claim and absent for the `hostPath`
  one, measured; inode metrics as well), Pending claims, VolumeAttachments with errors, CSI sidecar and
  driver health; alert before volumes fill.
- **Driver lifecycle**: CSI node plugins are DaemonSets; a bad version stops mounts and unmounts on each
  node it reaches as the rollout proceeds. Upgrade them like critical infrastructure, with a canary.

## Common misconceptions

- **"ReadWriteOnce means one pod."** One node; two pods on one node shared it in the lab. RWOP is one pod.
- **"The claim's size limits usage."** Only if the storage enforces it; 50 MiB fitted in a 10Mi local-path
  claim.
- **"Deleting the pod deletes the data."** The claim and PV outlive the pod; reclaim policy decides when
  the claim goes.
- **"A StatefulSet reschedules to another zone when a zone fails."** Its pods are pinned by their volumes;
  with a node-local volume the replacement was Pending on volume node affinity (measured), and zonal
  disks pin to a zone the same way.
- **"A snapshot is a backup."** It is usually in the same storage system and only crash-consistent.
- **"FileSystemResizePending means restart the pod."** With online expansion the kubelet finished it in
  about a minute with the pod running.

## Interview section

### Say it out loud (about 60 seconds)

> A pod's claim names a StorageClass; with WaitForFirstConsumer the provisioner waits until the scheduler
> picks a node, then a CSI CreateVolume makes the volume where the pod will run and the PV gets node or
> zone affinity. When the pod starts, the attach/detach controller creates a VolumeAttachment for the
> external-attacher, and the kubelet stages and publishes the volume into the pod's directory through the
> node plugin. RWO means one node, RWOP one pod. In a lab, a pod on another node was Pending on the PV's
> node affinity; with the driver down, new claims waited for the provisioner, a new pod sat in
> ContainerCreating until the attach timed out after two minutes, and a deleted pod could not unmount. An
> online resize finished in about a minute without a restart, and a restore from a snapshot had the data
> as of the snapshot. When a node with a local volume died, its StatefulSet pod could not move: volumes pin
> pods, so zone resilience comes from replicas, not rescheduling.

### Fundamental

**Q1. Walk me through what happens between creating a pod with a PVC and the container seeing the volume.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the pipeline and which component does each step.

**Strong answer.** The claim names a StorageClass. With `Immediate` binding the external-provisioner
sidecar calls the driver's CreateVolume at once; with `WaitForFirstConsumer` it waits until the scheduler
has chosen a node and passes that node's topology. The PV is created with the driver, a volume handle and
node or zone affinity, and the PV controller binds it to the claim (with `WaitForFirstConsumer`, the
scheduler's choice travels as the `volume.kubernetes.io/selected-node` annotation). The scheduler's volume filters check
the PV's affinity, RWOP use and attach limits. After binding the pod to a node, the attach/detach
controller creates a VolumeAttachment; the external-attacher calls ControllerPublishVolume (for a cloud
disk: attach to the instance) and sets `attached: true`. The kubelet then calls NodeStageVolume (format
if needed, mount once per node) and NodePublishVolume (bind-mount into the pod's directory), and the
container starts. In a lab I saw the VolumeAttachment appear only when the pod started, and the mount at
`/var/lib/kubelet/pods/<uid>/volumes/kubernetes.io~csi/<pv>/mount`.

**Follow-ups.** *Which steps can fail without the pod being Pending?* Attach and mount: the pod is
scheduled and sits in ContainerCreating.

**Weak answer:** "Kubernetes mounts the disk into the container."

</details>

**Q2. RWO, RWOP, ROX, RWX: what do they mean and who enforces them?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the per-node versus per-pod distinction and provisioner support.

**Strong answer.** They describe how a volume may be mounted. ReadWriteOnce is one node read-write, so
several pods on the same node can share it (measured). ReadWriteOncePod is one pod, enforced by the
scheduler: a second pod stayed Pending with "PersistentVolumeClaim with ReadWriteOncePod access mode
already in-use". ReadOnlyMany and ReadWriteMany need storage that supports multiple nodes (file systems
such as NFS or CephFS, or block devices with special support); the provisioner rejects what it cannot do
(local-path: `ProvisioningFailed`, only RWO and RWOP). For attachable volumes, the attach/detach
controller refuses to attach an RWO volume to a second node (`Multi-Attach`). Access modes are not
write protection after mount, RWOP works only for CSI volumes, and ROX needs `readOnly: true` in the pod.

**Follow-ups.** *Why RWOP?* Single-writer guarantees for databases and leader-based apps without relying
on node placement.

**Weak answer:** "RWO means only one pod can use it."

</details>

### Senior

**Q3. A pod is stuck in ContainerCreating because of its volume. How do you debug it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** knowing which object holds the evidence at each stage.

**Strong answer.** Scheduling is done, so it is attach or mount. `kubectl describe pod` events first:
`FailedAttachVolume` points at the controller side: look at the VolumeAttachment (`attached`,
`attachError`), the external-attacher and the cloud API; a `Multi-Attach` error means an RWO volume is
still attached to another node: commonly a Deployment rolling update whose new pod lands on another node
(use `Recreate` or a StatefulSet), or a dead node, where the controller force-detaches after its maximum
unmount wait (six minutes) unless an operator applies the out-of-service taint after confirming the node
is off. `FailedMount` points at the node: the kubelet journal, the CSI node
plugin pod on that node, and `kubectl get csinode <node>` to see whether the driver is registered. In a
lab with the driver stopped, the new pod's attach timed out after about two minutes ("timed out waiting
for external-attacher"), and the kubelet logged "driver name ... not found in the list of registered CSI
drivers" when it tried to unmount another pod's volume. Other causes: a recursive `fsGroup` change on a
big volume (minutes; use `OnRootMismatch`), a wrong `fsType`, a Secret the driver needs.

**Follow-ups.** *And Pending instead?* Then it is binding or scheduling: claim events, PV node affinity,
RWOP, attach limits.

**Weak answer:** "Delete the pod and try again."

</details>

**Q4. What happens to a StatefulSet with zonal volumes when a zone fails, and how do you design for it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** that volumes pin pods, and where resilience must come from.

**Strong answer.** Each replica's claim is bound to a volume in one zone, and the PV's node affinity says
so. When the zone fails, its pods stay on the unreachable nodes until the taint timeout and then remain
until force-deleted (and a StatefulSet will not create a replacement while the old pod object exists); their replacements cannot schedule anywhere else because no other zone matches the
PV's affinity. In a lab with a node-local volume, the replacement was Pending with "didn't match
PersistentVolume's node affinity" and ran again, with its data, only when the node came back. So you
design for it above the volume: one replica per zone with topology spread, an application that
replicates (a database with replicas or a consensus group), quorum sizing so losing one zone keeps a
majority, and capacity in the remaining zones. Alternatively regional or replicated storage, at a cost in
latency and money. Restoring from a snapshot into another zone is the slow fallback.

**Follow-ups.** *What about the attach to the dead node?* The VolumeAttachment blocks RWO attach
elsewhere; after the pod is gone the controller still waits up to six minutes before force-detaching,
unless an operator confirms the node is off and applies the out-of-service taint.

**Weak answer:** "Kubernetes moves the pod and its disk to a healthy zone."

</details>

### Staff

**Q5. Design storage for a platform running 200 stateful services on two clouds.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** classes as a product, failure domains, data protection and operations.

**Strong answer.** Offer a small set of StorageClasses as a product: a default zonal block class with
`WaitForFirstConsumer` and expansion, a high-IOPS class, a shared file class for the few RWX needs, and a
local NVMe class for engines that replicate themselves; same names on both clouds, different drivers
and parameters underneath. Reclaim Retain for production data classes, with an owner for Released
volumes. Every stateful service declares its failure-domain story: replicas across zones and topology
spread, or an accepted RPO and RTO with restore from backup. Data protection: snapshot classes and
schedules, copies outside the storage system and the cloud account, and restore drills measured against
the RTO. Operations: volume usage and inode alerts, Pending-claim and attach-error alerts, attach limits
in node sizing, CSI driver upgrades treated as critical changes with canary nodes, and cost reporting
for unattached and Released volumes. Prefer managed databases where the team cannot own replication.

**Follow-ups.** *How do you move a service between clusters?* Backup and restore of claims (Velero or the
storage system's replication), plus the application's own migration path.

**Weak answer:** "Use the cloud's default storage class everywhere."

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Pipeline | PVC → (WFFC: after scheduling) CreateVolume → PV with affinity → bind → VolumeAttachment → ControllerPublish → NodeStage → NodePublish |
| Binding modes | Immediate (create now); WaitForFirstConsumer (create where the pod lands; use for zonal and local) |
| Access modes | RWO one node (two pods on a node shared it); RWOP one pod (scheduler); ROX, RWX need multi-node storage |
| Measured messages | `WaitForFirstConsumer`; "didn't match PersistentVolume's node affinity"; RWOP "already in-use"; local-path RWX `ProvisioningFailed`; resize `Forbidden` without `allowVolumeExpansion` |
| Expansion (measured) | PV 2Gi within a second; claim 2Gi after 62 to 75 s (three runs) online, no restart; `FileSystemResizePending` in between |
| Snapshots (measured) | ready within 1 s (two runs, 1 s polling); restore = data at snapshot; clone = data at clone time; restore smaller than snapshot fails |
| Driver down (measured) | provisioning waits; attach times out after about 2 min; unmount fails "not found in the list of registered CSI drivers"; running pod kept its volume; recovery 9 to 17 s after the driver returned |
| Node gone (measured) | local volume: replacement Pending on node affinity until the node returns |
| Reclaim (measured) | Delete: PV and data gone in 2 to 3 s; Retain: Released, data kept, rebinding needs the `claimRef` removed |

## Self-check

<details markdown="1"><summary>1. Why did the local-path claim stay Pending before any pod existed?</summary>

`WaitForFirstConsumer`: the provisioner waits for the scheduler's node choice so the volume is created
where the pod will run.

</details>

<details markdown="1"><summary>2. Two pods on the same node used one RWO claim. Why was that allowed?</summary>

ReadWriteOnce limits nodes, not pods. ReadWriteOncePod would have kept the second pod Pending.

</details>

<details markdown="1"><summary>3. What did the VolumeAttachment tell you, and when did it appear?</summary>

That the attacher had attached the volume to the node (`attached=true`); it appeared when a pod using the
claim was scheduled, not when the claim was bound.

</details>

<details markdown="1"><summary>4. With the CSI driver down, which operations failed and which kept working?</summary>

Provisioning, attaching, mounting and unmounting stopped; the running pod kept writing to its mounted
volume (measured; not true for FUSE-based drivers).

</details>

<details markdown="1"><summary>5. A restore from a snapshot lacks a line the clone has. Why?</summary>

The restore holds the data as of the snapshot; the clone copied the live claim later, after the extra
line was written.

</details>

## Sources

- Kubernetes documentation: persistent volumes (binding, access modes, reclaim, expansion), storage
  classes, volume snapshots, CSI volume cloning, storage capacity and limits.
  <https://kubernetes.io/docs/concepts/storage/persistent-volumes/>, <https://kubernetes.io/docs/concepts/storage/storage-classes/>,
  <https://kubernetes.io/docs/concepts/storage/volume-snapshots/>, <https://kubernetes.io/docs/concepts/storage/volume-pvc-datasource/>,
  <https://kubernetes.io/docs/concepts/storage/storage-limits/>
- Kubernetes documentation: configure a security context (`fsGroup`, `fsGroupChangePolicy`); non-graceful
  node shutdown (out-of-service taint). <https://kubernetes.io/docs/tasks/configure-pod-container/security-context/>,
  <https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/>
- Kubernetes CSI developer documentation (sidecars, CSIDriver, topology, snapshots). <https://kubernetes-csi.github.io/docs/>
- Container Storage Interface specification (CreateVolume, ControllerPublishVolume, NodeStageVolume,
  NodePublishVolume, expansion). <https://github.com/container-storage-interface/spec/blob/master/spec.md>
- kubernetes-csi/csi-driver-host-path v1.19.0 and kubernetes-csi/external-snapshotter v8.7.0 (manifests used by the lab).
  <https://github.com/kubernetes-csi/csi-driver-host-path>, <https://github.com/kubernetes-csi/external-snapshotter>
- Rancher local-path provisioner. <https://github.com/rancher/local-path-provisioner>
- Kubernetes documentation: CSI migration; ephemeral volumes; volume health monitoring; kubelet metrics
  reference. <https://kubernetes.io/docs/concepts/storage/volumes/#csi-migration>, <https://kubernetes.io/docs/concepts/storage/ephemeral-volumes/>,
  <https://kubernetes.io/docs/concepts/storage/volume-health-monitoring/>, <https://kubernetes.io/docs/reference/instrumentation/metrics/>
- Velero documentation (CSI snapshots and the data mover). <https://velero.io/docs/>
