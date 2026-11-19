# C26 Disaster recovery for clusters

**Reading time:** 25 minutes · **Priority:** P0 · **Last verified:** 2026-11-19
**Prerequisites:** [C5](05-etcd.md) (etcd snapshots and restore on a standalone cluster),
[C18](18-storage.md) (volumes and reclaim), [C19](19-rbac-identity.md) (tokens and signing keys),
[C20](20-pod-security-secrets.md) (encryption at rest), [C23](23-cluster-operations.md) (upgrades and rollback).

**Progress**

- [ ] I can take an etcd snapshot of a cluster and restore it onto the control plane
- [ ] I can say what a snapshot contains and what it does not
- [ ] I can choose between restoring and rebuilding, with RPO and RTO in mind
- [ ] I can describe how to test disaster recovery so that it works when needed
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

A Kubernetes cluster's state is split across places that are backed up very differently: the API
objects in etcd, the control plane's keys and certificates on disk, persistent volume data in storage
systems, images in registries, and the desired state in Git. "We have etcd backups" covers one of those.
Disasters are rarely the whole data centre; they are a deleted namespace, a bad upgrade, an etcd
corruption, an expired certificate or an account compromise, and each needs a different recovery.
Interviewers ask "what does an etcd snapshot not contain?", "restore or rebuild?" and "how do you test
DR?" because good answers show you have thought about where state lives.

## Mental model

```text
 where state lives                 how it comes back
 ───────────────────────────       ─────────────────────────────────────────────
 API objects (etcd)                etcd snapshot restore, or re-apply from Git (GitOps)
   incl. Secrets, RBAC, CRs        (Secrets only if they are in Git, sealed, or in an external store)
 control-plane PKI and keys        a copy of /etc/kubernetes/pki (CA, SA signing key, etcd CA) and the
   (and the encryption key)        encryption-at-rest key file, kept apart from the etcd snapshot
 PV data                           storage snapshots or backups (Velero, CSI snapshots, the storage system)
 images                            registries, replicated
 cloud resources (LBs, DNS, IAM)   infrastructure as code
 RPO = time since the last good copy;  RTO = time to serve again
```

## How it actually works

### The snapshot (measured)

The lab's kind cluster (Kubernetes v1.37.0, etcd 3.7.0, one control-plane node) had a namespace `app`
with two Deployments, a ConfigMap `settings` with `mode=v1`, a Secret `db` created by hand (not in the
manifests), and a local-path PVC holding a file written before the snapshot. One command in the etcd
container saved the whole cluster's API state:

```bash
etcdctl --endpoints=https://127.0.0.1:2379 --cacert=... --cert=... --key=... snapshot save /var/lib/etcd/c26-snapshot.db
```

It printed `Snapshot saved at /var/lib/etcd/c26-snapshot.db` after 337 to 404 ms (runs 4 to 7, wall time
including the `docker exec` and `crictl exec` around it); `etcdutl snapshot status` reported its hash,
revision (642 to 665), key count (423 to 432) and size, and the file was 1.40 to 1.54 MB. The snapshot and
the PKI copy stayed on the control-plane node itself for the lab; a real backup goes off the node, off the
account and encrypted, since the snapshot holds every Secret (in plain text unless encryption at rest is
on). From the etcd documentation: a snapshot taken with `etcdctl snapshot save` carries an integrity hash
that `snapshot restore` checks; a database file copied from a member's data directory has none (restore
needs `--skip-hash-check`) and can miss writes still in the WAL. Taking it from a follower is fine; it is
one member's committed state, and `etcdctl` needs a single endpoint for it. The control plane's
certificates and keys (`/etc/kubernetes/pki`, 22 files) are not in it and were copied separately.
Neither is any persistent volume's data, any image, or anything outside the cluster.

### The disaster (measured)

After the snapshot the lab changed things: scaled `web` to 4, set `mode` to `v2-after-snapshot`, created
a namespace `after-snapshot` and a Secret `anchor`, minted two tokens for ServiceAccount `tester` (which
existed before the snapshot), one of them bound to `anchor`, and wrote `v2-written-after-snapshot` into
the PVC. Then it deleted namespace `app`. It was gone in 13 s; with local-path's `Delete` reclaim policy the PV object went too, and so did its
directory on the worker. The unbound token was now rejected, since its ServiceAccount had gone with the
namespace.

### The restore (measured)

The restore on a kubeadm control plane, as the lab did it:

1. `etcdutl snapshot restore` into a new data directory, with the member's `--name`,
   `--initial-cluster` and `--initial-advertise-peer-urls` taken from the etcd manifest, and
   `--bump-revision 1000000000 --mark-compacted` (below).
2. Stop the static pods by moving `kube-apiserver`, `etcd`, `kube-controller-manager` and
   `kube-scheduler` manifests out of `/etc/kubernetes/manifests`; wait until no such container runs.
3. Swap the data directories (`member` to `member.before-restore`, the restored `member` into place),
   and move the manifests back.

A poller on the host checked `/readyz` once a second through the whole step: it failed from 1 to 2 s
after the start (the API server stopped as soon as its manifest moved) until 34 to 35 s; the last of the
four static pods' containers was gone after 31 s, and the API server answered again 34 to 36 s after the
start (runs 4 to 7). So about 33 s of API outage, most of it waiting for the kubelet to notice the
removed manifests and stop the containers (it rescans the static pod directory periodically, 20 s by
default per the kubelet documentation). What the cluster looked like then:

| | Result |
|---|---|
| Namespace `app` (deleted after the snapshot) | back, `Active` |
| Deployment `web` | 2 replicas, 2 ready: the scale-up to 4 was lost |
| ConfigMap `settings` | `mode=v1` |
| Secret `db` (never in any manifest) | back, with its value |
| Namespace `after-snapshot`, Secret `anchor` (created after the snapshot) | absent |
| PVC `data` | Bound to the same PV name, but **the file was gone**: the restored PV object pointed at a directory the deletion had removed |
| Pods | the restored pod objects, with UIDs identical to those before the snapshot (compared in full); each reported `restartCount` 1, while `crictl ps -a` on the worker showed only the one running container for the pod (why the count is 1 was not established) |
| The PV | `hostPath` of type `DirectoryOrCreate`: the directory existed again, empty (0 entries), so the kubelet most likely recreated it at mount |
| resourceVersion | the ConfigMap at 551 to 562 before the snapshot (snapshot revision 646 to 665), the last write before the restore at 819 to 846, the first write after it at 1,000,000,707 to 1,000,000,717: 10^9 plus the snapshot revision plus the writes made as the control plane restarted |
| Unbound token for `tester`, minted after the snapshot | **accepted** again: the ServiceAccount came back with the same UID (measured: identical before the snapshot and after the restore) |
| Token bound to Secret `anchor` | rejected: its bound object does not exist in the restored state |

Three lessons in that table. **A restore rewinds everything**: every change after the snapshot, good
or bad, is lost (the RPO is the snapshot interval). **It does not restore data**: the PVC came back bound,
to an empty volume; the data needed its own backup. And **it resurrects things**: a ServiceAccount
deleted after the snapshot came back with the same UID, so a token that had been dead was valid again.
After a security incident, a restore can undo the revocation; rotate credentials after restoring.

Why the token worked again: a ServiceAccount token is a signed JWT that is never stored in etcd, so a
restore cannot revoke it. The API server accepts it if the signature is valid and the ServiceAccount it
names exists with the UID it carries (and, for a bound token, the bound object exists). Deleting the
ServiceAccount had made it fail; restoring the ServiceAccount with the same UID made it pass. A
ServiceAccount created after the snapshot would have stayed gone, and so would its tokens.

**Why `--bump-revision`.** etcd's revision is the source of Kubernetes resourceVersions. A plain restore
would set it back to the snapshot's revision, and every client holding a newer resourceVersion (informer
caches in controllers, kubelets, operators) would see the world move backwards, which they are not
built for. The etcd recovery documentation recommends revision bumps for Kubernetes: `--bump-revision`
adds the given value (it uses 1,000,000,000 as its example) to the snapshot's revision, and
`--mark-compacted` marks every revision up to the bumped one as compacted, so watches opened at older
revisions end and clients relist. In the lab the first write after the restore got a resourceVersion of
about 10^9 plus the snapshot revision, far above the 819 to 846 seen before. (The Kubernetes etcd page
shows a plain restore without these flags.) The Kubernetes documentation also recommends restarting
the controller manager, scheduler and kubelets after a restore so they rebuild their caches; the lab
restarted the first two only because their manifests were moved, and did not restart kubelets.

From the etcd and Kubernetes documentation, not measured (the lab has one etcd member): with several
etcd members, restore **all** of them from the same snapshot, each with its own name and peer URL, a
common new `--initial-cluster` and a new `--initial-cluster-token` (the restore creates new member and
cluster IDs, and the token keeps restored members from joining old ones), and start them together;
never restore one member into a running cluster. Stop every API server first. If control-plane IPs
changed, the etcd peer and server certificates need new SANs and the API servers new `--etcd-servers`.
Restore with the target version's `etcdutl`; etcd does not support restoring into an older version.

Other side effects of a rewound state (from documentation and reasoning, not measured): Node and
leader-election Leases come back stale until renewed, and with an old snapshot the node lifecycle
controller may briefly mark nodes NotReady; Node objects for machines that no longer exist need cleaning
up; Jobs and CronJobs may run again; operators may recreate external resources from rewound custom
resources; and a GitOps controller re-applies Git's current state, and with pruning can delete objects
that exist only in the restored state. Pause reconciliation, restore, then resume deliberately. Check
the restored PKI's expiry (`kubeadm certs check-expiration`): drills often find expired certificates.

### Rebuild instead of restore (measured)

The other way back is to build a new cluster and re-apply the desired state from Git. The lab created a
second kind cluster and applied the same manifest file (everything except the hand-made Secret):

| | Result |
|---|---|
| Time from `kind create cluster` to applied manifests and a ready writer pod | 41 to 43 s (runs 4 to 7, image pulls included) |
| The PVC | a new, empty volume: the file was not there |
| `web` pods, which need Secret `db` | `CreateContainerConfigError`: the Secret was never in Git |
| The old cluster's ServiceAccount token | rejected: the new cluster has new signing keys |
| The old cluster's admin client certificate | `Unauthorized`: a different CA (the lab skipped server verification; a real kubeconfig fails earlier, on the new server's certificate) |
| CA certificates of the two clusters | different (kind always creates a new CA; a rebuild that carries the old PKI over keeps the identity) |

A rebuild avoids all the restore's surprises (no resurrected objects, no revision games, a clean
control plane), and it is the only option when etcd backups are missing, old or untrustworthy (an
account compromise). It loses everything not in Git: Secrets created by hand, objects generated by
controllers that carry state (certificates issued by cert-manager, operator-managed resources), and
anything changed with `kubectl edit`. It also changes the cluster's identity: every token, kubeconfig
and workload-identity trust (C19) tied to the old issuer and keys must be re-established, unless the
old PKI is carried over to the new control plane.

### Persistent data, and Velero (from documentation, not measured)

Volume data needs its own copies: storage-system snapshots and replication, CSI VolumeSnapshots (C18)
copied out of the storage system, or a backup tool. Velero backs up API objects (selected by namespace
or label, through the API rather than etcd) together with volume snapshots or file-system copies of
volume data to object storage, and restores them into the same or another cluster; it is a common way
to move workloads between clusters and to restore one namespace without rewinding the whole cluster.
Its limits (from its documentation): no point-in-time consistency across namespaces, file-system
backups need hooks for application consistency, restored objects get new UIDs, existing objects are not
overwritten by default, and it does not back up the control plane's PKI.
Application-level backups (database dumps, replication to another region) remain the most reliable
for databases, because they are consistent.

### Choosing a strategy

| Failure | Better path |
|---|---|
| One namespace or a few objects deleted or broken | Re-apply from Git; Velero restore of that namespace; restore the snapshot into a throwaway etcd and API server (with the same encryption configuration), `kubectl get -o yaml`, strip `uid`, `resourceVersion` and `ownerReferences`, and re-apply (re-created ServiceAccounts get new UIDs) |
| Bad upgrade or bad mass change | Fix forward; restore the pre-change snapshot if the damage is in the API state |
| etcd data lost or corrupt, nodes fine | Restore the latest snapshot, then reconcile from Git |
| Control plane lost (with the PKI) | Restore etcd and the PKI onto new control-plane nodes, or rebuild |
| Account or cluster compromised | Rebuild from Git with new credentials; restore data from backups made before the compromise |
| Region lost | A standby cluster elsewhere (GitOps-synced), data replicated by the applications or storage |

Encryption at rest complicates restores: the resources listed in an `EncryptionConfiguration` (C20),
usually Secrets, are unreadable in a snapshot without the same configuration, including any older keys
still needed for objects written before a rotation (often removed after rotating), or without access to
the KMS. So the configuration, keys or KMS access belong in the DR plan, and a KMS outage is itself a
disaster scenario.

Managed control planes: you cannot run `etcdctl snapshot save` against EKS, GKE or AKS, nor take,
schedule or restore the provider's etcd backups yourself. There, API-level backups (Velero) plus GitOps
are the tools, and the provider's own recovery is outside your control.

### Testing DR

A backup that has not been restored is a hope. Regular restore drills into a scratch cluster (from the
real snapshot files and the real PKI copies), measuring the actual RTO and checking the data, are what
turns the strategy into a capability: this lab's numbers are the kind of evidence to collect. Game days
that delete a namespace in staging, or fail over to the standby cluster, test the people and runbooks
as well as the tools. Automate the chain (scheduled save, upload, verification by a periodic test
restore, alerts on age and size), keep backups outside the account and region they protect, watch
etcd's database size against its quota (C5), and put RPO and RTO in numbers: hourly snapshots mean up
to an hour of lost changes; the RTO is the restore plus caches rebuilding plus restoring volume data,
which is usually the longest part.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c26.sh                  # about 160 s; two kind clusters in turn
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c26.sh   # keep clusters c26 and c26b; delete both
                                                               # (kind delete cluster --name c26; --name c26b) before re-running
```

Commands to know:

```bash
etcdctl --endpoints=https://127.0.0.1:2379 --cacert=... --cert=... --key=... snapshot save FILE
etcdutl snapshot status FILE -w table
etcdutl snapshot restore FILE --data-dir DIR --name NAME --initial-cluster NAME=PEER \
  --initial-advertise-peer-urls PEER --bump-revision 1000000000 --mark-compacted
tar -czf pki-backup.tgz -C /etc/kubernetes pki
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Restore without `--bump-revision`. Watch `kubectl get pods -w` from before the restore. What does
   the watch do, and what resourceVersion do new writes get?
2. Restore the snapshot but not the PKI onto a fresh control plane. What fails first?
3. Enable encryption at rest (C20), take a snapshot, lose the key file, restore. What do reads return?
4. Delete a single Deployment after the snapshot and recover only it, without rewinding the cluster.
5. Time a snapshot of a cluster with 10,000 ConfigMaps. How does size and time grow?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Restore "worked" but recent changes are gone | Snapshot older than the changes | Objects at old values | Shorter snapshot interval; replay from Git |
| Controllers act strangely after a restore | resourceVersions went backwards, caches stale | Watches erroring, odd reconciles | `--bump-revision --mark-compacted`; restart controllers and kubelets |
| PVCs bound but empty | Data was never backed up with the snapshot | Empty volumes | Volume backups; restore data separately |
| Deleted credentials work again | Restore resurrected ServiceAccounts, Secrets or bindings | Tokens accepted | Rotate after restore; rebuild after a compromise |
| API server will not start on the restored data | Wrong member flags, encryption configuration or key missing, restore with an older etcd | etcd and API server logs | Match `--name`/peer URLs; restore the configuration and keys; use the target version's `etcdutl` |
| Rebuilt cluster rejects every client | New CA and signing keys | `x509` and `Unauthorized` errors | Restore the PKI, or reissue kubeconfigs and trusts |
| Rebuild leaves pods failing | Secrets or generated objects not in Git | `CreateContainerConfigError` | External secret store, sealed secrets, backups of generated state |

## Trade-offs and alternatives

| Option | Gains | Costs |
|---|---|---|
| etcd snapshots | Exact, complete API state; fast | Rewinds everything; same cluster identity required; no data |
| GitOps rebuild | Clean, reviewable, works anywhere | Misses non-Git state; new identity; slower |
| Velero (objects + volumes) | Per-namespace restores, migrations | Another system; consistency depends on the app |
| Standby cluster | Fast regional failover | Cost; data replication is the hard part |
| Managed control plane | Provider runs and backs up etcd | No etcd snapshots for you to take or restore; Velero, GitOps and data backups are yours |

## Production concerns

- **Back up etcd on a schedule** (minutes to an hour, by RPO), off the control-plane nodes and outside
  the account, encrypted; alert on age.
- **Back up the PKI and the encryption key** with the same care, separately from the snapshots.
- **Keep the desired state in Git**, including Secrets through an external store or sealed secrets, so a
  rebuild is possible.
- **Back up volume data** by application needs, with application-consistent methods for databases.
- **Drill restores** regularly into a scratch cluster and record RTO; restore runbooks get stale.
- **After any restore**, restart controllers and kubelets (per the Kubernetes documentation), reconcile
  from Git deliberately (paused first), and rotate credentials that might have been revoked after the
  snapshot.

## Common misconceptions

- **"An etcd backup is a cluster backup."** It had no PV data, no PKI and nothing outside the cluster.
- **"A restore is surgical."** It rewound the scale-up, the ConfigMap and a whole namespace's absence.
- **"Restoring is safe after a breach."** It brought back a deleted ServiceAccount, and its token worked again.
- **"GitOps means nothing to back up."** The rebuild lacked the hand-made Secret and the volume data.
- **"A new cluster accepts the old credentials."** Different CA and signing keys: rejected.

## Interview section

### Say it out loud (about 60 seconds)

> Cluster state lives in etcd, in the control plane's PKI, in volumes, in registries and in Git, and each
> needs its own backup. In a lab, one etcdctl call saved the whole API state into a file of about a
> megabyte and a half; the PKI had to be copied separately. I deleted a namespace, then restored: stop
> the static pods, etcdutl restore with the member flags and a bumped revision, swap the data directory,
> start again; the API was down for about 33 s and the namespace returned, but so did every value at
> snapshot time, the PVC came back bound to an empty volume, and a token that had died with its
> ServiceAccount worked again, because the ServiceAccount came back with the same UID. A rebuild from Git on a new cluster was clean but lacked the Secret that was never in Git,
> had empty volumes, and rejected the old cluster's credentials. So: snapshots plus PKI copies plus volume
> backups plus Git, tested by restoring.

### Fundamental

**Q1. What does an etcd snapshot not contain?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** knowing where cluster state lives.

**Strong answer.** It contains the API objects, including Secrets, RBAC and custom resources, at one
revision. It does not contain the control plane's certificates and keys (`/etc/kubernetes/pki`: the CA,
the ServiceAccount signing key, the etcd CA), the encryption-at-rest key or KMS access, any persistent
volume data, images, node-local state, or anything outside the cluster (load balancers, DNS, IAM). In a
lab, a restore brought back a PVC bound to the same PV, but the data was gone, and the PKI had to be
saved separately. If encryption at rest is on, the snapshot is unreadable without the key.

**Follow-ups.** *And events?* They are in etcd too, but short-lived; nobody restores for them.

**Weak answer:** "Everything in the cluster."

</details>

**Q2. Restore or rebuild?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** trade-offs, with evidence.

**Strong answer.** Restore when etcd's data is lost or corrupt and the backups are trustworthy: it is
exact, including state not in Git, but it rewinds everything to the snapshot, needs the same PKI, and
resurrects objects deleted since (in a lab a deleted ServiceAccount came back and its token worked
again). Rebuild from Git when the control plane or account is compromised, when backups are missing or
suspect, or when moving: it is clean, but loses whatever is not in Git (the lab's hand-made Secret left
pods in `CreateContainerConfigError`), starts with empty volumes, and has a new identity (old tokens and
certificates rejected). Often both: restore etcd to get running, then reconcile from Git.

**Follow-ups.** *What makes rebuild viable?* Everything declarative, Secrets from an external store,
data replicated or backed up separately.

**Weak answer:** "Always restore etcd; it has everything."

</details>

### Senior

**Q3. Walk through restoring etcd on a kubeadm cluster. What goes wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the procedure and its pitfalls.

**Strong answer.** Stop all API servers (move the static pod manifests out), then on every etcd member
run `etcdutl snapshot restore` from the same snapshot with that member's name, peer URL and the new
`--initial-cluster`, plus `--bump-revision` with `--mark-compacted`; swap the data directories, start
etcd, then the API servers, then restart the controller manager, scheduler and kubelets (the documented
procedure). In a lab with one member the API was down for about 33 s. Pitfalls: restoring one member into a running cluster;
wrong member flags; forgetting the bump, so resourceVersions go backwards and controllers' caches are
wrong (in the lab, the first write after the bumped restore got a resourceVersion of about 10^9 plus
the snapshot revision, far past anything seen before); a missing encryption key; volumes that no longer match (the lab's PVC was
empty); and resurrected credentials to rotate.

**Follow-ups.** *Why restart the kubelets?* Their informers saw objects that no longer exist, or will see
ones that came back.

**Weak answer:** "Copy the snapshot over /var/lib/etcd."

</details>

**Q4. How do you test disaster recovery?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning backups into a measured capability.

**Strong answer.** Restore regularly, not just back up: on a schedule, take the latest real snapshot and
PKI copy, restore them into a scratch cluster, check that workloads come up and data is intact, and record
the RTO; rebuild a cluster from Git in another region the same way. Run game days in staging: delete a
namespace, lose a control-plane node, fail over to the standby, with the on-call team using the runbook.
Monitor backup age and success, and keep backups outside the account and region. The lab is a small
version of a drill: it measured what came back, what did not, and how long it took.

**Follow-ups.** *What do drills usually find?* Missing PKI copies, expired credentials, Secrets not in Git,
runbooks that no longer match the tooling.

**Weak answer:** "We have daily backups, so we're fine."

</details>

### Staff

**Q5. Design DR for a platform with 30 clusters and stateful workloads.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** tiers, ownership and proof.

**Strong answer.** Classify by RPO and RTO. All clusters declarative from Git (cluster config, add-ons,
workloads), Secrets from an external store, so any cluster can be rebuilt. etcd snapshots (or the
managed provider's) every 15 to 60 minutes, encrypted, off-account, with the PKI and encryption keys
backed up separately and access to them controlled (on managed control
planes, Velero instead of etcd snapshots). Stateful workloads own their data protection:
replication across zones and regions for the critical tier, application-consistent backups for the rest,
Velero for namespace-level restores and migrations. A standby cluster per region for the top tier, kept
in sync by GitOps, with data replication and a rehearsed DNS or load-balancer failover. Quarterly restore
drills per tier with measured RTO and RPO, and a security-incident path that rebuilds instead of
restoring. Report backup freshness and drill results as SLOs.

**Follow-ups.** *Who owns what?* The platform owns cluster state and the rebuild path; teams own their
data and its restore tests.

**Weak answer:** "Velero everything nightly."

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Snapshot (measured) | `etcdctl snapshot save`: one file (about 1.5 MB) in under 0.4 s; not in it: PKI, PV data, images, external resources |
| Restore (measured) | stop static pods, `etcdutl snapshot restore` with member flags and `--bump-revision --mark-compacted`, swap data dir; API down about 33 s |
| After restore (measured) | everything at snapshot time; later objects gone; PVC bound, empty `DirectoryOrCreate` dir; pods with the same UIDs; deleted ServiceAccount back with its UID, its token valid again |
| Rebuild (measured) | 41 to 43 s; empty volumes; Secrets not in Git missing; old tokens and certificates rejected |
| Multi-member (docs) | restore every member from the same snapshot, API servers stopped |
| Remember | encryption key / KMS, PKI, volume backups, Git, drills |

## Self-check

<details markdown="1"><summary>1. Why was the PVC empty after the restore?</summary>

The snapshot holds the PV and PVC objects, not the data; the namespace deletion had removed the volume's
directory, and the restored `DirectoryOrCreate` hostPath PV came back as an empty directory.

</details>

<details markdown="1"><summary>2. Why did a token rejected before the restore work after it?</summary>

It was rejected because its ServiceAccount had been deleted; the restore brought the ServiceAccount back
with the same UID (measured), and the token, which is never stored in etcd, validated again.

</details>

<details markdown="1"><summary>3. What does --bump-revision protect against?</summary>

resourceVersions going backwards, which would confuse every client's cache; with it, new writes got
revisions far above any seen before.

</details>

<details markdown="1"><summary>4. Why did the rebuilt cluster reject the old token and certificate?</summary>

It had a new CA and new ServiceAccount signing keys (kind always generates new ones).

</details>

<details markdown="1"><summary>5. What else must be backed up besides etcd?</summary>

The PKI and encryption key, volume data, Git (desired state), images, and cloud resources (as code).

</details>

## Sources

- Kubernetes documentation: operating etcd clusters for Kubernetes (backing up and restoring, multiple
  members). <https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/>
- etcd documentation: disaster recovery (revision bumps for Kubernetes, multi-member restore);
  `etcdutl snapshot restore` flags. <https://etcd.io/docs/v3.6/op-guide/recovery/> (the lab ran etcd 3.7.0;
  check the page for your version)
- kubeadm: certificate management and the PKI layout. <https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/>
- Velero documentation. <https://velero.io/docs/>
