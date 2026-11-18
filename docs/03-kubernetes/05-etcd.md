# C5 etcd: Raft, MVCC, compaction, backup

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [C4](04-api-server.md) (resourceVersion, watches),
[A7](../01-foundations/07-filesystems-io.md) (fsync and disk latency).

**Progress**

- [ ] I can explain leader election, log replication and quorum, and what a cluster does without quorum
- [ ] I can explain revisions, compaction and defragmentation, and why the database stays large
- [ ] I can recover from a space-quota alarm and restore a cluster from a snapshot
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

etcd is the only stateful part of the Kubernetes control plane: every object, every resourceVersion
and every watch ultimately comes from it. When etcd loses quorum the cluster cannot change; when its
disk is slow every API call is slow; when it hits its space quota every write fails; when it is lost
without a backup the cluster is gone. These are among the highest-impact incidents a platform team
has, and interviewers test whether you know the mechanisms behind the runbook steps.

## Mental model

etcd is a small, strongly consistent key-value store replicated with **Raft**:

```text
client ──put──▶ leader ── append to its log; fsync its WAL and, in parallel, replicate to followers
                  │                                     each follower appends, fsyncs, acknowledges
                  └── committed once a majority, counting the leader, has persisted it ──▶ MVCC store ──▶ OK
```

One member is the **leader**; all writes go through it and are committed when a majority of members,
the leader included, has written them to disk. A cluster of N members needs ⌊N/2⌋ + 1 of them: 3 members survive 1 failure,
5 survive 2, and an even number adds nothing (4 still survives only 1). Applied writes go into an
**MVCC** store: each write transaction creates a new global **revision**, old revisions are kept until
**compaction** removes them, and the space they used is only returned to the file system by
**defragmentation**.

The lab runs a three-member etcd 3.6.16 cluster in containers on a private Docker network, a fourth
single-member etcd with a tiny quota, and a kind cluster (Kubernetes 1.37.0, which ships etcd 3.7.0) for
the Kubernetes keys. All outputs are from the tested run.

## How it actually works

### Raft: leader, terms and elections

Members are followers, candidates or the leader. The leader sends heartbeats (every 100 ms by default,
`--heartbeat-interval`); a follower that hears nothing for its election timeout (1,000 ms by default,
`--election-timeout`, randomised per election so members rarely collide) starts an election in a new
**term**. With **pre-vote** (on by default in current etcd), it first checks that it could win, so a
member that was merely cut off does not disrupt a healthy cluster with higher terms. Killing the leader:

```text
killed etcd1 at 2026-11-18T08:12:39.134607786Z; etcd3: became leader at term 3 at 2026-11-18T08:12:40.233159Z (1099 ms later)
08:12:40.228102 773797f41e8d62a6 became pre-candidate at term 2
08:12:40.229358 773797f41e8d62a6 became candidate at term 3
08:12:40.233159 773797f41e8d62a6 became leader at term 3
put with 2 of 3 members: OK
```

About one election timeout passed before etcd3 noticed, and then it won within 5 ms. (Other runs took
1,047 ms and 1,563 ms: the timeout is randomised.) For that second, writes had no leader; the API server retries,
so a single election is a blip in Kubernetes, but frequent elections, visible as
`etcd_server_leader_changes_seen_total`, point to slow disks, overloaded members or a flaky network.

### Quorum loss

With two of three members down, the survivor cannot commit anything:

```text
write:                    Error: context deadline exceeded (after 5364 ms)
linearizable read:        Error: context deadline exceeded
serializable read (local): v3
status of etcd3:             false etcdserver: no leader
after restarting etcd1 and etcd2: leader etcd2, /demo/k = v3
```

Writes time out, and so do **linearizable** reads (the default), because they must confirm with a
quorum that the answer is current. A **serializable** read (`--consistency=s`) is answered from the
member's own copy, which may be stale. etcd3 had been the leader, but etcd runs Raft with
**CheckQuorum**: a leader that does not hear from a quorum for an election timeout steps down, so the
survivor had no leader, and a proposal with no leader simply waits until the client's deadline. That
write never reached the log, so it could not appear later, and it did not. In general a timeout is
ambiguous, though: if the leader had appended the entry before the failure, the write may still be
committed, so clients must read back rather than assume either way. In Kubernetes, quorum loss means the API server
returns errors for writes and for consistent reads: nothing can be scheduled, scaled or repaired, and
the scheduler and controller manager, unable to renew their leader-election Leases, give up leadership
and restart; running pods continue.

Recovering without the lost members is a disaster-recovery action: restore a snapshot into a new
cluster (below), or, if one member's data survives, start it with `--force-new-cluster`, which drops
the other members from its configuration. Both risk losing the most recent writes.

### MVCC: revisions and history

etcd never updates in place. Each write transaction (one or many keys) increments one cluster-wide
**revision**, and each key records the revision that created it, the one that last modified it, and how
many times it changed:

```text
/demo/k: create_revision 2, mod_revision 4, version 3; cluster revision 4
get --rev=2: v1
get --rev=3: v2
get --rev=4: v3
watch --rev=2 replayed 3 PUT events
```

Old revisions remain readable, and a watch can start from any revision still in history, which is
what the Kubernetes API server's watches rely on. The revision is where a Kubernetes `resourceVersion`
comes from (an object's is its key's `mod_revision`, a list's the store revision at the read) ([C4](04-api-server.md#resourceversion-watches-and-the-watch-cache)). The store underneath
is **bbolt**, a B+tree in a single memory-mapped file.

### Compaction and defragmentation

History costs space. Writing 500 values of 10 kB to one key, deleting it, compacting and
defragmenting:

```text
after 500 puts of 10 kB to one key (revision 505):
   http://etcd1:2379  db   5.3 MB  in use  5.1 MB
after deleting the key:
   http://etcd1:2379  db   5.4 MB  in use  5.2 MB
after compact 505: Error: etcdserver: mvcc: required revision has been compacted
   http://etcd1:2379  db   5.4 MB  in use  5.2 MB
after one more small write:
   http://etcd1:2379  db   5.4 MB  in use   53 kB
Finished defragmenting etcd member[http://etcd1:2379]. took 5.157762ms
after defragmenting etcd1 only:
   http://etcd1:2379  db    41 kB  in use   33 kB
   http://etcd2:2379  db   5.5 MB  in use   53 kB
   http://etcd3:2379  db   5.3 MB  in use   53 kB
```

Deleting the key only added a tombstone revision: the history stayed. **Compaction** discards all
revisions older than the given one (reading revision 105 afterwards failed with "required revision has
been compacted"), and bbolt keeps the freed pages inside the file for reuse, so the file stayed 5.4 MB.
The "in use" figure is only recalculated when the backend starts its next write transaction, which is
why it still said 5.2 MB right after compaction and dropped to 53 kB after one more small write: the
history really was gone. **Defragmentation** rewrites the file without the free pages: etcd1's file
went from 5.4 MB to 41 kB, while the other members' files were untouched, because defragmentation is
per member. The space quota counts the file, not the in-use part, so after compaction only a
defragmentation brings a member back under its quota. A member does not serve requests while it defragments (5 ms
here, minutes for a multi-gigabyte database), so defragment one member at a time; etcd 3.6's
`StopGRPCServiceOnDefrag` feature gate (alpha) makes the member stop serving entirely during a
defragmentation, so clients fail over instead of waiting.

Kubernetes compacts for you: the API server compacts etcd every five minutes by default
(`--etcd-compaction-interval`), which bounds the history watches can resume from. Defragmentation is
not automatic in kubeadm clusters; the Kubernetes documentation suggests the `etcd-defrag` tool, for
example as a CronJob, and managed services do it for you.

### The space quota

etcd refuses to grow past its **backend quota** (`--quota-backend-bytes`, 2 GiB by default; the status
table showed `QUOTA 2.1 GB`). When a member's database file reaches it, etcd raises a **NOSPACE** alarm on the
whole cluster and refuses everything that can grow the database (puts, transactions with puts, lease
grants); reads and deletes still work, because deleting is the way out. With an 8 MiB quota:

```text
puts accepted with an 8 MiB quota: 782, then: Error: etcdserver: mvcc: database space exceeded
alarm list: memberID:10276657743932975437 alarm:NOSPACE
a delete while alarmed: 1
a put after the delete: Error: etcdserver: mvcc: database space exceeded
after compact and defrag, alarm list: memberID:10276657743932975437 alarm:NOSPACE
put before disarm: Error: etcdserver: mvcc: database space exceeded
put after alarm disarm: OK
```

All 782 writes went to one key, so this was history, not live data. Deleting did not help, and even
after compaction and defragmentation the alarm stayed until it was disarmed. (The etcd documentation
warns that a write which returns NOSPACE may still have been applied, so the 783rd put may exist.) The recovery order is
therefore: find and remove what is growing (often Events, a controller writing in a loop, or huge
objects), **compact**, **defragment** every member, **`etcdctl alarm disarm`**. In Kubernetes the
symptom is every write failing with `etcdserver: mvcc: database space exceeded`. Raising the quota is
possible (the etcd documentation suggests 8 GiB as a practical maximum) but only buys time.

### Snapshots and restore

A snapshot is a consistent copy of one member's database, taken online:

```text
+----------+----------+------------+------------+---------+
|   HASH   | REVISION | TOTAL KEYS | TOTAL SIZE | VERSION |
+----------+----------+------------+------------+---------+
| 1c036594 |      507 |          3 |     5.5 MB |   3.6.0 |
+----------+----------+------------+------------+---------+
restored member: bb043f5aac945123, started, etcdr; keys under /demo: /demo/after-kill /demo/k /demo/tick
cluster id: original 18112303831838671273, restored 13908391586701485838; revision: original 508, restored 507
```

The snapshot was taken from etcd2, which had not been defragmented, so it carried the 5.5 MB file
with its free pages. `etcdutl snapshot restore` writes a new data directory with a **new cluster ID**
and new member IDs: a restore always creates a new cluster, and every member of it must be restored
from the same snapshot with the same new `--initial-cluster`. The data and the revision came back
as they were at snapshot time: a key written to the original cluster after the snapshot was missing,
and the restored revision (507) was behind the original's (508).

For Kubernetes that has a consequence: after a restore, the revision is older than resourceVersions
that clients and caches have already seen, so informers can miss or misorder changes. The usual
procedure is to stop all API servers, restore every etcd member, start etcd, then the API servers, and
restart controllers and kubelets so their caches relist; `etcdutl snapshot restore` also has
`--bump-revision` (move the revision forward by a given amount) together with `--mark-compacted`
(required with it), so the restored cluster's revisions are newer than anything clients saw and
their old watches fail with a compaction error, forcing a relist.
Snapshots contain every Secret, so they must be encrypted and access-controlled like the cluster's most
sensitive data.

### Disks: why etcd needs fast fsync

Every write waits for the leader's and a majority's WAL fsync, so disk write latency is directly in the
latency of every Kubernetes write:

```text
etcd_disk_wal_fsync_duration_seconds: 507 samples, mean 0.66 ms, 100.0% under 8 ms
etcd_disk_backend_commit_duration_seconds: 50 samples, mean 1.08 ms, 100.0% under 8 ms
etcd_server_has_leader 1
etcd_server_leader_changes_seen_total 1
etcd_server_proposals_failed_total 0
```

These numbers come from Docker Desktop's virtual disk with the host's cache, so they are optimistic.
The etcd documentation's guidance is a 99th percentile under 10 ms for WAL fsync and under 25 ms for
backend commit; above that, heartbeats and elections suffer. Use SSDs or provisioned-IOPS volumes,
keep etcd off disks shared with noisy workloads, and alert on these two histograms, on
`etcd_server_has_leader` and on leader changes. These counters are per process: this leader had been
restarted during the quorum test, so it had seen one leader change since. `etcdctl check perf` writes a
test load into the cluster, so run it before production traffic, not during.

### What Kubernetes keeps in etcd

```text
registry.k8s.io/etcd:3.7.0-0, "dbSize":1089536
360 keys; the most common resource types:
     77 clusterroles
     64 clusterrolebindings
     49 serviceaccounts
     45 events
     22 apiregistration.k8s.io
key of the Secret: /registry/secrets/default/db-pass
first bytes of the value:  k 8 s \0
the password in the raw value: correct-horse-battery
```

Namespaced built-in objects live under `/registry/<resource>/<namespace>/<name>`; cluster-scoped ones
have no namespace segment, and custom and aggregated resources add their API group
(`apiregistration.k8s.io` in the list is a group, holding APIService objects). Built-in types are
stored as protobuf behind a `k8s\0` prefix (custom resources as JSON). A Secret is only base64-encoded in the API; in etcd
its value is in plain text unless **encryption at rest** is configured (an `EncryptionConfiguration`
with a KMS v2 or local key provider), in which case the stored value starts with `k8s:enc:` instead.
Anyone with etcd access, an etcd snapshot or a disk image of a control-plane node has every Secret.
Busy clusters can move Events to a separate etcd (`--etcd-servers-overrides`) so their churn does not
affect everything else.

### Limits and versions worth knowing

- **Request size**: etcd refuses requests over `--max-request-bytes` (1.5 MiB by default), which in
  practice caps the size of a Kubernetes object.
- **Leases**: Events are written with an etcd lease so they expire (the API server's `--event-ttl`, one
  hour by default). Kubernetes `Lease` objects, used for leader election and node heartbeats, are
  ordinary API objects stored in etcd, not etcd leases.
- **Watch progress notifications** let etcd tell idle watchers its current revision; the API server
  uses them to keep its watch cache's notion of "current" fresh, which consistent reads from the cache
  depend on.
- **etcd 3.6** removed the old v2 store, added downgrade support (`etcdctl downgrade`), and moved
  `--experimental-*` flags to `--feature-gates`; 3.7 (which this kind release ships) no longer accepts
  the old flag names, which matters for upgrades of hand-written manifests.

## Hands-on

```bash
bash labs/05-kubernetes-internals/run-c5.sh                  # about 4 minutes; builds handbook-etcd-client:1
KEEP_CLUSTER=1 bash labs/05-kubernetes-internals/run-c5.sh   # keep the kind cluster c5
```

Commands to know:

```bash
etcdctl member list -w table; etcdctl endpoint status -w table --cluster; etcdctl endpoint health --cluster
etcdctl get KEY -w json; etcdctl get KEY --rev=N; etcdctl watch KEY --rev=N
etcdctl compact REV; etcdctl defrag --endpoints=ONE_MEMBER; etcdctl alarm list; etcdctl alarm disarm
etcdctl snapshot save FILE; etcdutl snapshot status FILE; etcdutl snapshot restore FILE --data-dir DIR ...
etcdctl check perf                                   # a short load test against the disk and network
```

On kubeadm nodes etcdctl needs `--cacert`, `--cert` and `--key` from `/etc/kubernetes/pki/etcd/`.

Break-it exercises (predict first; the [lab page](../labs/kubernetes-internals.md) lists the files):

1. Start a fourth member and stop two of the four. Does the cluster keep quorum?
2. Defragment the leader while a loop writes to the cluster. What do the writes see?
3. Take a snapshot after defragmenting. How big is it compared with the one in the lab?
4. Restore the snapshot into three new members and start them as one cluster.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Every write fails `database space exceeded` | NOSPACE alarm at the backend quota | `etcdctl alarm list`, `endpoint status` DB size | Remove the growth source, compact, defragment each member, disarm |
| API writes fail, `etcdserver: no leader` or timeouts | Quorum lost | `endpoint status` errors, `etcd_server_has_leader 0` | Bring members back; else restore or `--force-new-cluster` from the best member |
| Frequent leader elections, slow API | Slow WAL fsync, CPU starvation, network jitter | `etcd_disk_wal_fsync_duration_seconds` p99, leader changes | Faster disks, dedicated nodes, tune heartbeat and election timeout for high-latency links |
| Database large after deleting objects | History and free pages | DB size versus in use | Compaction (automatic in Kubernetes) and defragmentation |
| `required revision has been compacted` | Reading or watching an old revision | The error | Read current state; the API server's equivalent is 410 and a relist |
| Cluster acts strangely after a restore | Revision moved backwards, caches newer than storage | Controllers miss changes | Restart API servers and controllers; `--bump-revision`, `--mark-compacted` |
| Member cannot rejoin | Removed from the member list or data directory lost | Logs: member ID mismatch | `member remove`, wipe data, `member add` (as a learner first), start with `--initial-cluster-state existing` |

## Trade-offs and alternatives

- **3 or 5 members.** 3 survives one failure with the lowest write latency; 5 survives two (or one
  during a planned upgrade) at the cost of more replication traffic. The Kubernetes documentation
  recommends five for production; the etcd FAQ advises no more than seven. Default: 5 across three
  zones (2, 2, 1) for production control planes, 3 where losing a second member is acceptable.
- **Stacked or external etcd.** Stacked (on the control-plane nodes, kubeadm's default) is simpler;
  external etcd isolates disks and failure domains and can be scaled separately.
- **Serializable or linearizable reads.** Serializable is cheaper and survives quorum loss but may be
  stale; linearizable is current. Kubernetes uses linearizable reads (or the watch cache).
- **Managed control plane.** EKS, GKE and AKS run the control-plane store for you, including backups
  and maintenance; you lose direct access, which also means you cannot restore it yourself; GitOps and backups of
  your objects (Velero) become your recovery path.

## Production concerns

- **Backups**: scheduled snapshots from a healthy member, copied off the nodes, encrypted, and
  restore-tested regularly; a backup that was never restored is a hypothesis.
- **Disks and placement**: low-latency SSDs, members in separate failure domains with low round-trip
  times between them; tune `--heartbeat-interval` and `--election-timeout` only for unusually slow
  links.
- **Size**: watch DB size against the quota, find large or numerous objects (Events, huge ConfigMaps,
  CRDs written in a loop), and keep defragmentation as routine maintenance.
- **Membership changes**: one at a time; add new members as learners and promote them once caught up.
- **Encryption at rest** for Secrets, with the key outside etcd (KMS).

## Common misconceptions

- **"Four members are safer than three."** Both survive only one failure; four just needs more votes.
- **"Deleting objects shrinks etcd."** It adds tombstones; compaction frees history inside the file and
  only defragmentation shrinks it.
- **"A timed-out write failed."** It may have been committed; read back.
- **"Kubernetes Secrets are encrypted in etcd."** Only if encryption at rest is configured; otherwise
  they are stored in plain text.
- **"Restoring a snapshot restores the cluster as it was."** It creates a new etcd cluster at an older
  revision; Kubernetes components must be restarted to resync.

## Interview section

### Say it out loud (about 60 seconds)

> etcd replicates a log with Raft. One leader takes all writes, appends and fsyncs them, and commits once
> a majority has them, so three members survive one failure and five survive two; even numbers add
> nothing. If the leader dies, a follower times out after about a second and wins an election; in a lab
> that took about 1.1 seconds. Without a majority, writes and linearizable reads time out, which in Kubernetes
> freezes the control plane. Every write creates a new revision in an MVCC store; that revision is the
> resourceVersion. Compaction drops old revisions and defragmentation returns the space: in a lab, the
> file stayed 5.4 MB after a delete and a compaction and shrank only with a defrag. Hitting the 2 GiB quota
> raises a NOSPACE alarm; recovery is remove the growth, compact, defragment, disarm. Snapshots restore
> into a new cluster, and etcd needs WAL fsync well under 10 ms.

### Fundamental

**Q1. Why do etcd clusters have an odd number of members?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** quorum arithmetic.

**Strong answer.** A write commits when a majority has it, ⌊N/2⌋ + 1 members. Three members need two,
so one can fail; four need three, so still only one can fail, while there is one more machine that can
break and more replication per write. Five need three and survive two. So even sizes cost more without
adding fault tolerance, and they make a clean split into two equal halves possible, where neither side
has a majority. In a lab, with one of three members down, writes worked; with two down, writes and
linearizable reads timed out and the survivor reported "no leader".

**Follow-ups.** *Why not seven?* Every write waits for more acknowledgements; beyond five the latency
and traffic rarely pay off. *Where do you put five members?* Across three zones (2, 2, 1), so losing one
zone keeps a majority.

**Weak answer:** "For tie-breaking during votes."

</details>

**Q2. The etcd database is 1.8 GB although the cluster has few objects. Why, and what do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** MVCC, compaction and defragmentation.

**Strong answer.** etcd keeps every revision until compaction, and even after compaction the freed pages
stay inside the bbolt file for reuse; only defragmentation rewrites the file smaller. A large file with
few live objects means lots of history (a controller rewriting objects in a loop, Events) and free
pages. In a lab, 500 writes of 10 kB to one key made a 5.4 MB file that stayed that size after deleting
the key and after compacting (the history was gone, the pages were free inside the file), and went to
41 kB only when that member was defragmented; the other members stayed large until they were
defragmented too. The quota counts the file size, so defragmentation is what matters for it. Kubernetes compacts every five minutes, so the action is
to find the write source, then defragment members one at a time, watching that each comes back healthy.

**Follow-ups.** *Is defragmentation safe online?* The member pauses while it runs, so one member at a
time. *How do you see free space?* `endpoint status` shows DB size and in-use size.

**Weak answer:** "Delete old objects."

</details>

### Senior

**Q3. All writes to the cluster fail with `etcdserver: mvcc: database space exceeded`. Walk through
the recovery.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the NOSPACE alarm.

**Strong answer.** The database reached the backend quota (2 GiB by default), so etcd raised a cluster
wide NOSPACE alarm and accepts only reads and deletes. Confirm with `etcdctl alarm list` and `endpoint
status`. Find what grew, from key counts and sizes under `/registry` and the audit log, and stop it.
Then compact to the current revision, defragment every member one at a time, and only then `etcdctl
alarm disarm`; the alarm does not clear by itself. In a lab with an 8 MiB quota, a delete worked while
alarmed, but puts failed even after compaction and defragmentation until the alarm was disarmed. Raising
the quota is a stopgap, and the root cause is almost always a write pattern.

**Follow-ups.** *Why do deletes still work?* They are the way out: they add only a small tombstone and
let compaction free the old data. *Why is defragmentation needed?* The quota counts the file size,
which only defragmentation reduces. *What prevents a repeat?*
Alerts on DB size against the quota, limits on object size and count, and routine defragmentation.

**Weak answer:** "Restart etcd."

</details>

**Q4. How do you back up and restore etcd for a Kubernetes cluster, and what goes wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** disaster recovery mechanics.

**Strong answer.** Take snapshots with `etcdctl snapshot save` from a healthy member on a schedule, copy
them off the nodes, encrypt them (they hold every Secret), and test restores. To restore: stop the API
servers, restore the same snapshot into every member with `etcdutl snapshot restore` and a new initial
cluster, start etcd, then the API servers, then restart controllers and kubelets. The restore creates a
new cluster ID, and the revision goes back to snapshot time; in a lab the restored member had a new
cluster ID and revision 507 while the original had moved on to 508, and a key written after the snapshot
was missing. Anything written after the snapshot is lost, and clients
that have seen newer resourceVersions can misbehave, which is what `--bump-revision` and
`--mark-compacted` address.

**Follow-ups.** *And on a managed control plane?* You cannot restore etcd; back up objects (Velero,
GitOps) and persistent volumes. *What else must be backed up?* The cluster's PKI, without which the
restored cluster's components cannot authenticate, and the encryption-at-rest key, without which
encrypted Secrets in the restored etcd cannot be read.

**Weak answer:** "Copy the data directory."

</details>

### Staff

**Q5. Kubernetes API latency is high and etcd shows frequent leader changes. How do you approach it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** reasoning from symptoms to the storage layer.

**Strong answer.** Leader changes mean followers stop hearing heartbeats within the election timeout:
the leader's disk or CPU is too slow, or the network between members is unreliable. Check
`etcd_disk_wal_fsync_duration_seconds` and `etcd_disk_backend_commit_duration_seconds` (the guidance
is p99 under 10 ms and 25 ms), `etcd_server_leader_changes_seen_total`, peer round-trip times, CPU
throttling of the etcd process, and DB size, since large databases make defragmentation, snapshots and
compaction heavier. Common causes are shared or burst-credit disks, etcd co-located with noisy
workloads, and cross-region members. Fixes: dedicated low-latency disks, guaranteed CPU, members in
one region across zones, then reduce load from the API side (Events in a separate etcd, fewer
full relists, smaller objects). Only tune heartbeat and election timeouts for links with genuinely
higher latency; raising them hides problems and slows failover.

**Follow-ups.** *How fast is a normal failover?* About one election timeout; in lab runs 1,047, 1,099
and 1,563 ms. *Why does disk latency hit every write?* The leader and a majority must fsync the WAL before a
write commits.

**Weak answer:** "Add more etcd members."

</details>

More entries: [interview bank, Kubernetes internals](../interview-bank/kubernetes-internals.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Quorum | ⌊N/2⌋ + 1: 3 survive 1, 5 survive 2, even sizes add nothing |
| Timers | heartbeat 100 ms, election timeout 1,000 ms (randomised); pre-vote on |
| Leader kill (measured) | new leader after 1,099 ms (other runs 1,047 and 1,563 ms); writes OK with 2 of 3 |
| Quorum lost (measured) | leader steps down (CheckQuorum); writes and linearizable reads time out; serializable read stale value; "no leader" |
| MVCC | global revision per write transaction; per key create_revision, mod_revision, version; object resourceVersion = mod_revision |
| Space (measured) | 500 × 10 kB: file 5.4 MB after delete and compact (in use 53 kB after the next write); defrag 41 kB, per member |
| Quota | default 2 GiB of file size; NOSPACE alarm: no puts or lease grants; compact, defrag, disarm |
| Snapshot (measured) | restore = new cluster ID, snapshot's revision (507, original at 508) |
| Disk | WAL fsync p99 < 10 ms, backend commit p99 < 25 ms |
| Kubernetes keys | `/registry/<resource>/<ns>/<name>`, protobuf `k8s\0`; Secrets plain text without encryption at rest |
| Limits | `--max-request-bytes` 1.5 MiB; Events expire via an etcd lease (`--event-ttl` 1h) |

## Self-check

<details markdown="1"><summary>1. Why did a write with two of three members down time out instead of failing fast?</summary>

The leader stepped down when it lost contact with a quorum (CheckQuorum), and a proposal with no
leader waits until the client's deadline.

</details>

<details markdown="1"><summary>2. Why did the serializable read still answer?</summary>

It is served from the member's own data without confirming with a quorum, so it can be stale.

</details>

<details markdown="1"><summary>3. Why did deleting the 5 MB key not shrink the database?</summary>

The delete is a new revision (a tombstone); the old revisions stayed until compaction, and the freed
pages stayed in the file until defragmentation. "In use" only fell after the next write transaction.

</details>

<details markdown="1"><summary>4. Why did defragmenting etcd1 leave etcd2 and etcd3 at 5.3 to 5.5 MB?</summary>

Defragmentation rewrites one member's local file; each member must be defragmented.

</details>

<details markdown="1"><summary>5. Why did puts still fail after compaction and defragmentation in the quota test?</summary>

The NOSPACE alarm stays until `etcdctl alarm disarm`.

</details>

<details markdown="1"><summary>6. Why did the restored cluster have a new cluster ID?</summary>

`etcdutl snapshot restore` creates a new cluster from the data; it does not rejoin the old one.

</details>

## Sources

- etcd documentation: Raft and the etcd API guarantees; tuning (heartbeat and election timeout). <https://etcd.io/docs/v3.6/learning/api_guarantees/>, <https://etcd.io/docs/v3.6/tuning/>
- etcd documentation: maintenance (compaction, defragmentation, space quota, alarms). <https://etcd.io/docs/v3.6/op-guide/maintenance/>
- etcd documentation: disaster recovery (snapshot, restore). <https://etcd.io/docs/v3.6/op-guide/recovery/>
- etcd documentation: system limits (request size, database size). <https://etcd.io/docs/v3.6/dev-guide/limit/>
- etcd documentation: hardware recommendations and metrics. <https://etcd.io/docs/v3.6/op-guide/hardware/>, <https://etcd.io/docs/v3.6/metrics/>
- etcd FAQ (odd cluster sizes, fsync latency). <https://etcd.io/docs/v3.6/faq/>
- Kubernetes documentation: operating etcd clusters for Kubernetes; encrypting data at rest. <https://kubernetes.io/docs/tasks/administer-cluster/configure-upgrade-etcd/>, <https://kubernetes.io/docs/tasks/administer-cluster/encrypt-data/>
- Raft paper: Ongaro and Ousterhout, "In Search of an Understandable Consensus Algorithm". <https://raft.github.io/>
