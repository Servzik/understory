# G15 Disaster recovery: RPO, RTO, multi-region

**Reading time:** 55 minutes · **Priority:** P0 · **Last verified:** 2026-11-29
**Prerequisites:** [G14](14-reliability-patterns.md) (what failures do to the rest of a system); [G11](11-incident-command-postmortems.md)
(running the incident in which you invoke DR); [C26](../03-kubernetes/26-disaster-recovery.md) for clusters (etcd
snapshots, rebuild or restore). Database operations in depth (pooling, schema change, failover managers) are in G16.

**Progress**

- [ ] I can define RPO and RTO and pick backup and restore, pilot light, warm standby or active/active from them
- [ ] I can say what the RPO of asynchronous replication really is, and what synchronous replication costs
- [ ] I can explain split brain, fencing and fail-back with pg_rewind, and what fail-back throws away
- [ ] I can run a point-in-time recovery, and say what bounds the RPO of a restore from backups
- [ ] I can describe how to prove that a DR plan works, with drills that measure RPO and RTO
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

A DR plan is a promise about two numbers: how much data you may lose (RPO) and how long you may be down (RTO).
Most plans state them and few measure them. Replication lag, an unfenced old primary, a backup nobody restored and
a WAL archive that trails by minutes each break the promise quietly, and you find out during the disaster
(practice). Interviewers ask "what is your RPO really?", "how do you fail back?", "sync or async across regions?" and
"how do you prove DR works?". The lab measures those answers on one machine with PostgreSQL 18.7:
an asynchronous replica cut off before its primary dies, a split brain and a fail-back with pg_rewind, synchronous
replication's latency and stall, and point-in-time recovery from a base backup and a WAL archive. It counts data
loss against the writes the database acknowledged. Multi-region designs, provider services and costs are described
from documentation and labelled as such; one machine cannot measure a region.

## Mental model

```text
 RPO             the most data you may lose, as time before the failure; set by how far behind the copy you
                 recover from is at that moment (replication lag, the last archived WAL, the last backup)
 RTO             the longest you may be down: detect + decide + recover (promote, or provision and restore)
                 + redirect clients + verify
 replication     async: the primary acknowledges before the standby has the change (RPO = lag at failure);
                 sync: the commit waits for the standby (RPO 0 for that standby, at a latency and availability cost)
 backups         the only defence against bad writes that replication copies faithfully (a DROP, a bug,
                 ransomware); base backup + WAL archive = point-in-time recovery
 failover        promote a standby; fence the old primary first, or both accept writes (split brain)
 fail-back       make the old primary a replica of the new one (pg_rewind or a re-clone); its divergent writes
                 are discarded
 strategies      backup and restore -> pilot light -> warm standby -> active/active: lower RPO and RTO, higher
                 cost and complexity (documentation)
 proof           only a drill measures RPO and RTO; a plan that was never exercised is a hypothesis
```

## How it actually works

### The lab

The lab script ([lab page](../labs/disaster-recovery.md), `run-g15.sh` in `labs/19-disaster-recovery`) runs
PostgreSQL 18.7 containers on a Docker network. Data checksums are on, as `initdb` now enables them by default
(PostgreSQL 18 release notes), and `pg_rewind` needs either them or `wal_log_hints`. A primary archives WAL to a
volume (`archive_command` copying each completed segment, `archive_timeout` 10 s) and holds a `pgbench` database of
2,000,000 accounts (307 MB, loaded in 3169 to 3188 ms). Replicas are cloned with `pg_basebackup -R -X stream` and stream
through physical replication slots. A Python client (`client/dr.py`, psycopg 3.3.9) inserts numbered rows at a fixed
rate, each in its own transaction, and logs every acknowledged commit with its time; after a failure it counts which
acknowledged rows the surviving copy has. Data loss is therefore measured against what the database said it had
committed, not inferred from settings. Figures are from runs 11 and 12 (6 checks, all passed in each); runs 1 to 10 were of earlier
versions, with an independent review after run 5 (the lab page lists what they taught).

### Replication lag, and the RPO it really gives (measured)

Under 200 writes a second, the asynchronous replica's `replay_lag` in `pg_stat_replication` had a median of 0.27 to 2.08
ms (at most 3.00 to 3.15 ms), and the primary's commits took 2.57 to 2.61 ms at the median and 5.85 to 7.45 ms at p99. On one machine
there is no network distance, so this is a floor, not a forecast.

Then the lab cut the replica off the network, killed the primary with `SIGKILL` 12.3 to 12.6 s later (in the containers'
clock; the script waits 10 s, the rest is the time Docker's commands take), reconnected the replica and promoted it (`pg_promote()`; it accepted writes 1062 to 1293 ms later,
including two `docker exec` round trips). The primary had acknowledged 2252 to 2288 writes that the promoted replica did
not have: one contiguous range, covering 11.3 to 11.4 s of acknowledgements, the time from the cut to the kill. Nothing in the primary's behaviour warned the client: an asynchronous primary
keeps committing whether or not a standby is connected.

So the RPO of asynchronous replication is the lag at the moment of failure, not the usual lag. The usual lag was
a few milliseconds at most (median 0.27 to 2.08 ms), and the loss was 11.3 to 11.4 s of writes. A standby that falls behind, during a network problem, a
burst of writes, a long replay conflict or a slow disk, can stay behind for as long as nobody notices. Alert on it:
on `replay_lag` and the byte distance from `pg_current_wal_lsn()`; on the age of `reply_time`, since the
documentation says the lag columns keep showing their last measurement for a while (so a standby cut off for a short
time can still look current, inferred); and on a standby missing from `pg_stat_replication` altogether, which a lag
graph does not show. If the RPO matters, decide in advance whether a
lagging standby should still be promoted, or whether you wait for the old primary's disk (practice).

**An observation, not a check.** The client kept the old primary's name, `g15-p`, throughout. In run 4 it logged
one error after the kill and, after a 1.08 s gap between acknowledgements, its writes were acknowledged again: 2,861
of them, all present on the promoted replica (computed from the acknowledgement log). Docker gives the
replica, when it rejoins the network, the address the dead primary had used (the lab prints both addresses; reused
in runs 11 and 12), and a probe resolving the old name every 0.1 s found that it last resolved 611 ms before in run 11 and 643 ms before in run 12, relative to
`docker kill` returning. The likely sequence in run 4 (inferred): the client resolved the name just before it
disappeared, its connection attempt to the old address found nothing there, and the retry of that attempt about a
second later (Linux's initial retransmission timeout) reached the replica, which had taken the address meanwhile.
Writes acknowledged under the old name after the kill were 0 in run 11 and 0 in run 12; runs 1 to 3 and 5 to 10 had none. In section
4 the synchronous primary's client did reach the promoted standby under the old name in some runs and kept writing to
it: 0 in run 11 and 2199 in run 12 (the check there counts only writes acknowledged before the kill). When it happens, the client reaches the new primary by accident.
In production the same mechanics work the other way round: a client with a cached address, a long DNS TTL or a pooled connection keeps talking to whatever answers at
the old address, possibly an old primary that came back (practice; see the next section).

### Split brain, fencing and fail-back (measured)

Next the lab started the old primary again, as a restarted machine would come back, without telling it anything.
It came up as a primary on its old timeline (1), while the promoted replica was on timeline 2, and for 5 s a writer
on each side had all its writes acknowledged: 250 by the old primary and 250 by the new one. That is split brain:
two primaries, each with acknowledged writes the other does not have. PostgreSQL's documentation says that the old
primary must be told it is no longer the primary, and that PostgreSQL does not provide the software to detect the
failure and switch over; it names the usual mechanism, STONITH ("Shoot The Other Node In The Head"). Fencing means
making the old primary unable to accept writes before the new one does: power it off through a management interface,
cut its storage or network, or have it lose a lease held in a consensus store (as failover managers such as Patroni
do with etcd, Consul or ZooKeeper). Where the platform does the failover (a managed database), fencing is its job,
and the question is how it behaves during a partition (practice and documentation).

Fail-back, from that state, used `pg_rewind`: stop the old primary, rewind it against the new one, start it as a
replica. `pg_rewind` found where the timelines diverged, copied the blocks of existing relation files changed since
then and every other file whole (new relation files, WAL, configuration; the documentation), and wrote the
replication settings (`-R`). It took 1523 to 1759 ms; a full re-clone of the same database with `pg_basebackup` took 2069 to 2297
ms (both include starting a container). On 307 MB on one machine the two are close, and in run 5 they tied. The rewind's cost grows with what changed since
the divergence plus the files it copies whole, while a re-clone grows with the whole database: 2 TB over a 1 Gbit/s link is about 4.4 hours (computed, ignoring compression).

Two things the drill showed that a runbook might not:

- **The divergent writes were thrown away.** After the rewind the old primary had 0 of the 250 writes it had
  acknowledged during the split, and all 250 from the new primary. If they matter (orders, payments), extract them
  before rewinding, for example by starting the old primary in isolation and dumping rows written after the
  failover time, and reconcile them by hand (practice).
- **The configuration came from the new primary.** The documentation warns that `pg_rewind` copies configuration
  files whole from the source, so the recovery settings may need correcting. Here the new primary's
  `postgresql.auto.conf` still held its own `primary_slot_name = 'r1'` from when it was a replica, and the rewound
  old primary got it too. In run 1 the old primary then never streamed: it asked the new primary for a slot that
  existed only on the old one. The lab now prints that stale line's count (1 in each run), creates a slot for the old
  primary on the new one and rewrites `primary_conninfo` and `primary_slot_name`.

### Synchronous replication: the cost and the guarantee (measured)

A second primary, with `synchronous_standby_names` set to its one standby (written `'"g15-s2"'`: unquoted,
a hyphenated name is a syntax error and `ALTER SYSTEM` rejects it; in run 2 the script threw the error away and the
standby stayed asynchronous) and `synchronous_commit = on`, makes
every commit wait until the standby has flushed the commit record (the documentation's table of levels:
`remote_write` waits for the standby's write, `on` for its flush, `remote_apply` until the change is visible to
queries there).

| Measured | Asynchronous | Synchronous (one standby) |
|---|---|---|
| Commit latency, p50 / p99 | 2.57 to 2.61 / 5.85 to 7.45 ms | 5.30 to 5.36 / 8.47 to 9.39 ms |
| Standby cut off (6.4 to 6.6 s, from before the disconnect to after the reconnect) | commits continue (section 2) | no commit acknowledged for 6.2 to 6.8 s; the slowest took 6219 to 6790 ms |
| Standby cut off, then the primary killed under load and the standby promoted | 2252 to 2288 acknowledged writes lost (killed 12.3 to 12.6 s into the cut) | 0 of 983 to 1081 acknowledged before the kill lost (killed 3.5 to 3.7 s after the cut began; promoted in 1129 to 1196 ms) |

The guarantee held: every acknowledged write survived the failure that cost the asynchronous primary 11.3 to 11.4 s of
writes. (66 to 70 writes were acknowledged after the timestamp taken just before the disconnect; all of them were on
the standby, so the disconnect had not yet taken effect.) Both costs are real. Latency rose even with no
network between the containers, and across regions each commit waits for at least one round trip: about 70 ms if
the round trip between the regions is 70 ms, which caps a single session at about 14 commits a second (computed). And availability
fell: with one synchronous standby, losing that standby stops writes, as the cut shows (writes stopped for 6.2 to 6.8 s;
the cut, timed from before the disconnect command to after the reconnect, lasted 6.4 to 6.6 s). The usual answers are two or more candidates with `ANY 1 (a, b)` (a quorum) or
`FIRST 1 (a, b)` (priority), synchronous within a region and asynchronous to the other region, and per-transaction
`synchronous_commit` so only the writes that need it pay (documentation and practice).

One more subtlety from the documentation: if the primary restarts while commits are waiting for acknowledgement,
those transactions are marked committed when it recovers. A client that saw an error on commit does not know whether
the write happened; the answer is the same as for timeouts in G14, idempotency keys and a check before retrying.

### Point-in-time recovery, and the RPO of a restore (measured)

Replication copies mistakes as faithfully as good writes, so the lab dropped a table on purpose. A third primary
with its own WAL archive took a base backup (`pg_basebackup`, 2298 to 2413 ms) and received 100 writes a second. Fifteen
seconds later the lab read the server's clock and ran `DROP TABLE pgbench_accounts`. The restore copied the base
backup into a new volume, added `recovery.signal`, `restore_command` (copy from the archive),
`recovery_target_time` (the time read just before the drop), `recovery_target_inclusive = false` and
`recovery_target_action = 'promote'`, and started PostgreSQL. `recovery_target_inclusive` only decides whether a
transaction whose commit time equals the target exactly is replayed (the documentation); with a target read before
the drop, `true` would have given the same result.

- Copy 1587 to 1882 ms, replay to the target and promotion 1242 to 2747 ms: an RTO of 2829 to 4629 ms for 307 MB (measured: recovery
  only, on one machine, with a backup a few seconds old).
- `pgbench_accounts` was back with 2,000,000 rows; all 1531 to 1603 writes acknowledged before the target were present,
  and none written after it.

Two lessons hide in that success. First, the writes after the target are gone from the restored copy: a whole-cluster
PITR trades the dropped table for everything written since. For a single bad change the usual move is to restore to
a separate instance and copy back just what was lost (practice). Second, the realistic RTO is dominated by things the
lab did not have: detecting the problem, deciding to restore, provisioning a machine, copying the backup from object
storage (2 TB at 500 MB/s is about 67 minutes, computed), replaying all the WAL since the base backup (so take base
backups often enough to bound it), redirecting clients and checking the result.

Then the lab killed that primary under load (20 s into 100 writes a second) and treated its disk as lost, restoring
from the base backup and the archive alone. 83 to 833 acknowledged writes were missing: every write acknowledged in the
last 1.5 to 9.0 s before the kill. They were in a WAL segment that had not been completed and archived. The window depends
on where in the 10 s cycle the failure falls. `archive_command` only sees completed segments, and
`archive_timeout` (10 s here) forces a switch at least that often, so it bounds this RPO. The documentation calls
a very short value unwise, since a forced switch still writes a full-size segment, and suggests a minute or so is
usually reasonable. To go lower, stream WAL off the machine continuously (`pg_receivewal`, or a backup tool that
streams) or keep a replica (practice).

### Strategies and multi-region (documentation and practice)

The AWS whitepaper on disaster recovery groups strategies into four, from cheapest and simplest to most costly and
complex; Google Cloud's planning guide calls the same spectrum cold, warm and hot.

| Strategy | What runs in the recovery region | Recovery | Typical fit |
|---|---|---|---|
| Backup and restore | backups (and infrastructure as code to rebuild everything else) | provision, restore, redirect | data loss and corruption; a lost data centre for an otherwise highly available workload |
| Pilot light | databases and storage replicated and always on; application servers defined but switched off (AWS's best practice: not deployed until needed) | switch on, scale out, promote, redirect | lower RPO, recovery in tens of minutes or less (practice) |
| Warm standby | a scaled-down but fully working copy, taking no traffic | scale up, promote, redirect | lower RTO; easier to test continuously |
| Multi-site active/active, or hot standby (its active/passive form) | the full workload in each region; active/active serves traffic in all of them, hot standby in one only | route traffic away from the failed region | near-zero RTO; the most cost and complexity |

Points from those documents worth repeating in an interview:

- **Replication is not a backup.** Continuous replication may not protect against corruption or malicious deletion
  as well as point-in-time backups, so even active/active needs backups, and recovery from a data disaster has a
  recovery point before the problem was discovered (AWS).
- **Fail over with the data plane.** AWS advises using only data-plane operations during failover, since control
  planes typically have lower availability goals (for example, switch traffic with health-check-driven routing that
  already exists rather than by creating resources during the event).
- **Automatic failover with caution.** RTO and RPO are greater than zero, so a failover on a false alarm costs data
  and availability; manual initiation of fully automated steps is common (AWS).
- **Infrastructure as code.** Backup and restore only meets its RTO if the rest of the environment can be redeployed
  quickly and correctly (AWS; Part E).
- **Concrete runbooks, tested regularly.** Each step a specific command, not "run the restore script", and the plan
  tested regularly and adjusted (Google).

Multi-region writes are a separate design problem: write to one region and promote another on failure ("write
global" in AWS's terms), write to the nearest region with conflict resolution (DynamoDB global tables use last writer
wins), or partition writes by key so each item has a home region. Provider figures (replication "typically under a
second", promotion "in less than one minute" for Aurora global database) are the provider's claims, not measurements
here, and the RPO they imply is still the lag at the moment of failure (documentation).

### Proving DR works (practice)

- **Restore drills.** Restore from the real backups into a scratch environment on a schedule, and check the data
  (row counts, checksums, an application smoke test), not that the job ran. The PostgreSQL documentation tells you
  to test the archiving procedure before relying on it.
- **Failover drills.** Fail over for real, during working hours, with clients attached, and fail back. Measure the
  RTO from the first alert to verified service, and the RPO as missing acknowledged writes, like the lab's client.
- **Game days.** Include the people part: who decides to invoke DR, who has access in the recovery region, which
  credentials and DNS changes are needed, how customers are told (G11).
- **Watch the things that drift.** Replication lag and disconnected standbys, the age of the last archived WAL
  (`pg_stat_archiver`), the age of the last base backup, the time of the last successful restore drill, and capacity
  in the recovery region.
- **Write down the measured numbers.** The DR plan carries RPO and RTO from the last drill next to the targets.

## Hands-on

```bash
bash labs/19-disaster-recovery/run-g15.sh                # about 4 to 5 minutes; needs Docker, bash, Python 3
KEEP=1 bash labs/19-disaster-recovery/run-g15.sh         # keep the containers and volumes to explore
```

What the lab used:

```text
primary   postgres:18.7 with archive_mode=on, archive_command (copy to /archive), archive_timeout=10,
          cluster_name; pg_hba "host replication all all trust" (lab only; nothing is published to the host)
replica   pg_basebackup -R -X stream -C -S SLOT -c fast; promotion with SELECT pg_promote(true, 60)
sync      ALTER SYSTEM SET synchronous_standby_names = '"g15-s2"'; synchronous_commit on (the default)
rewind    pg_rewind --target-pgdata=... --source-server='host=g15-r1 ...' -R; then fix primary_slot_name
PITR      recovery.signal; restore_command = 'cp /archive/%f %p'; recovery_target_time;
          recovery_target_inclusive = false; recovery_target_action = 'promote'
client    dr.py write | check | lag | sql (psycopg 3.3.9): acknowledged writes logged and counted after each failure
```

Break-it exercises (predict first):

1. In section 2, cut the replica off for 30 s instead of 10 (and raise the writer's 30 s to 45 s, or it ends before
   the kill). Predict the number of lost writes, then measure it.
2. Fail back without fixing `primary_slot_name` (delete the `sed` line after `pg_rewind`). What does the old
   primary's log say, and what does `pg_stat_replication` on the new primary show?
3. With `KEEP=1`, run `ALTER SYSTEM SET synchronous_standby_names = 'g15-s2'` (no double quotes) in `psql` on `g15-s`.
   What does PostgreSQL say, and what would a script that discards errors leave behind?
4. Set `archive_timeout=60` and repeat the archive-only restore. What happens to the loss window?
5. Change the PITR target to `recovery_target_inclusive = true`. Does anything change? What does the setting decide for
   a time target?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Failover lost far more than "usual lag" | The standby was behind or disconnected at the moment of failure | Missing range of acknowledged writes; standby absent from `pg_stat_replication` before | Alert on lag and on missing standbys; synchronous replication for data that must not be lost |
| Two primaries after a failover | Old primary restarted without fencing | `pg_is_in_recovery()` false on both; different timelines | Fence before promoting (STONITH, leases); clients must follow the leader, not a fixed address |
| Rewound old primary never streams | `pg_rewind` copied the source's configuration (stale `primary_slot_name`, `primary_conninfo`) | Standby log; no row in `pg_stat_replication` | Rewrite the replication settings; create its slot on the new primary |
| `pg_rewind` refuses to run | Neither data checksums nor `wal_log_hints`; `full_page_writes` off; the target not shut down cleanly; or WAL since the divergence is gone | Its error message | Enable one of them in advance; re-clone instead |
| Writes stop when one standby fails | One synchronous standby and no alternative | Sessions waiting on `SyncRep` in `pg_stat_activity` | `ANY 1 (a, b)`; sync within a region; a runbook to relax it |
| Restore loses minutes of writes | Last WAL segment not archived; `archive_timeout` long or unset | `pg_stat_archiver.last_archived_time`; missing tail | Lower `archive_timeout` within reason; stream WAL off the host |
| Restore fails or replays the wrong history | Archive shared between clusters, gaps or wrong timeline | Recovery log; WAL file names | One archive per cluster; check continuity; test restores |
| Restore takes hours | Backup copy and WAL replay since an old base backup | Drill timings | More frequent base backups; snapshots; warm standby |
| Recovery region cannot take the load | Capacity, quotas or images missing there | Drill; quota pages | Reserve or test capacity; keep images and IaC current there |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Asynchronous replication | No commit latency; primary unaffected by standbys | RPO = lag at failure, unbounded if a standby falls behind |
| Synchronous, one standby | RPO 0 for that standby | Commit latency (round trip); writes stop if it fails |
| Synchronous quorum (`ANY 1`) | RPO 0 with tolerance of one standby | More standbys; latency of the fastest acknowledging one |
| Sync in-region, async cross-region | No loss for a server failure; low latency | Regional loss still loses the cross-region lag |
| Backups + WAL archive | Protects against bad writes; cheap | RTO of a restore; RPO bounded by archiving |
| Pilot light / warm standby | Lower RTO than restore | Running cost; drift unless tested |
| Active/active | Near-zero RTO | Conflict handling, cost, complexity; still needs backups |
| Automatic failover | Faster RTO | False failovers, split brain without fencing |
| `pg_rewind` for fail-back | Copies changed relation blocks, plus the other files whole | Discards divergent writes; needs checksums or `wal_log_hints`; config fix-up |

## Production concerns

- **Set RPO and RTO per data set.** Business impact first (Google's planning guide starts there): payments and user
  data may need RPO near zero; logs and analytics can take hours.
- **Count what you would lose.** Express RPO in transactions or money, not only seconds: 2252 to 2288 writes in about 10 s at up to 200
  a second in the lab.
- **Fencing is part of failover.** No promotion without a guarantee that the old primary cannot accept writes, and
  clients that find the primary through the failover manager or a service name it controls (G16).
- **Backups are only as good as the last restore.** Schedule restore drills and alert when one has not run.
- **Keep backups out of the blast radius.** Another region and another account, with deletion protection or object
  lock, so a compromised account or a bad script cannot delete both copies (AWS discusses cross-account backup for
  insider threats).
- **Watch WAL retention.** A slot for a standby that is gone keeps WAL forever (`max_slot_wal_keep_size` is
  unlimited by default) and can fill the primary's disk; drop slots that are no longer used.
- **Plan fail-back.** It is a second, planned failover, with its own data reconciliation.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Our replica lag is milliseconds, so our RPO is milliseconds." | The RPO is the lag at the moment of failure; in the lab a replica cut off for 10 s lost 2252 to 2288 acknowledged writes. |
| "Replication is our backup." | It replicates a `DROP TABLE` too; only point-in-time recovery brought the table back. |
| "Synchronous replication is free if the standby is close." | It added latency even on one machine, and a single synchronous standby stopped all writes for 6.2 to 6.8 s when cut off. |
| "After failover, the old primary will sort itself out." | Restarted unfenced, it accepted 250 writes on its own timeline; fail-back discarded them. |
| "pg_rewind makes the old primary a working standby." | It copies the source's configuration too; in the lab the stale slot name stopped it streaming. |
| "Backups ran every night, so we can restore." | Only a restore drill shows it; the archive-only restore still lost the last 1.5 to 9.0 s. |

## Interview section

### Say it out loud (about 60 seconds)

> RPO is how much data we can lose, RTO how long we can be down, and they should come from the business, per data
> set. Asynchronous replication gives an RPO equal to the lag at the moment of failure, not the usual lag: in a lab,
> a replica lagging by a millisecond or two was cut off for ten seconds before the primary died, and promoting it lost
> about ten seconds of acknowledged writes. Synchronous replication lost nothing in the same failover, but every
> commit waits for the standby, and with a single synchronous standby, losing it stops writes; so I'd use a quorum,
> sync within a region and async across. Failover needs fencing, or the old primary comes back and accepts writes:
> fail-back with pg_rewind then throws those writes away, and it copies the new primary's configuration, which needs
> fixing. Replication copies mistakes, so we also need base backups and a WAL archive for point-in-time recovery;
> the archive's RPO is bounded by archive_timeout. Strategy follows the numbers: backup and restore, pilot light,
> warm standby or active/active. And none of it counts until a drill has measured it.

### Fundamental

**Q1. What are RPO and RTO, and how do they drive the choice of a DR strategy?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Definitions, and the link from numbers to architecture and cost.

**Strong answer.** RPO is the maximum acceptable data loss, measured as time before the incident; RTO is the
maximum acceptable time to restore service. Both come from a business impact analysis, per system or data set, and
both should be treated as targets we measure. They pick the strategy: hours of RPO and RTO can be met by backup and
restore, with infrastructure as code to rebuild the rest; tens of minutes by a pilot light, where data replicates
live and the rest is provisioned but switched off; minutes by a warm standby, a scaled-down working copy; near zero
RTO by active/active. Each step costs more and is more complex. And RPO near zero needs synchronous replication
somewhere, which costs commit latency.

**Follow-ups.** *Which is harder to meet?* Usually RTO: it includes detection, decision and redirecting clients,
not just the restore. *Can RPO be zero with async replication?* No: in a lab, promotion after a cut of about 10 s lost
every write acknowledged during it.

</details>

**Q2. Why do we need backups if we have replicas in another region?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing which failures each mechanism covers.

**Strong answer.** Replicas protect against losing a machine, a zone or a region; they copy every write, including
bad ones: a dropped table, a buggy migration, an attacker's deletion, all in milliseconds. Only a backup taken
before the mistake helps then. For PostgreSQL that means base backups plus a continuous WAL archive, which gives
point-in-time recovery: in a lab I dropped a table and restored to just before the drop, getting back all 2,000,000
rows and every write acknowledged before it, and nothing after. Backups must live outside the blast radius, in
another account and region with deletion protection, and they count only once a restore drill has worked.

**Follow-ups.** *What does a whole-cluster PITR lose?* Every write after the target; for one bad change, restore to
a side instance and copy back what was lost. *How old can the last backup be?* Old enough that replaying WAL from it
fits the RTO.

</details>

### Senior

**Q3. What is your RPO really, given replication lag?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Whether the candidate thinks about the moment of failure, not the average.

**Strong answer.** With asynchronous replication, the RPO is whatever the lag is when the primary dies, and failures
are correlated with the conditions that make lag grow: network trouble, write bursts, a slow disk. In a lab the
usual lag was a millisecond or two; I cut the replica off for ten seconds, killed the primary, and the promoted
replica was missing one contiguous block of acknowledged writes covering the whole cut, 2252 to 2288 of them.
The primary gave no sign: it kept committing. So I monitor lag and, separately, alert when a standby disappears from
`pg_stat_replication`; I decide in advance whether to promote a lagging standby or wait for the old primary's disk;
and where the RPO must be zero I use synchronous replication, with a quorum so one standby cannot stop writes. For
restores from backup, the RPO is the last archived WAL: bounded by `archive_timeout`, or near zero with WAL
streamed off the host.

**Follow-ups.** *How do you express it to the business?* In transactions or money at peak rate. *What about
provider claims of "under a second"?* Typical lag, not the lag during the incident.

</details>

**Q4. The primary failed and you promoted a replica. How do you fail back?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Split brain, fencing and the mechanics of rejoining.

**Strong answer.** First make sure the old primary is fenced: if it restarts as a primary, both accept writes. In a
lab an unfenced old primary came back on its old timeline and acknowledged 250 writes while the new one took 250.
Then decide what to do with any writes the old primary has that the new one does not, from before the failover or
from a split: extract them for reconciliation, because rejoining discards them. Then rejoin it as a replica: with
`pg_rewind`, which copies the relation blocks changed since the divergence and the other files whole (it needs data
checksums or `wal_log_hints`), or by re-cloning, which costs a full copy. In the lab the rewind took 1523 to 1759 ms, about
the same as re-cloning 307 MB; it also copied the new
primary's configuration, including a stale `primary_slot_name`, so the replica did not stream until I fixed it and
created its slot. Once it is a healthy replica, a planned switchover moves the primary back, if that matters at
all.

**Follow-ups.** *Why not always re-clone?* Time and network: terabytes take hours. *How do you prevent the split?*
Fencing (STONITH, or a lease in a consensus store), and clients that follow the failover manager.

</details>

### Staff

**Q5. How do you prove a DR plan works?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Turning a plan into measured numbers, and the organisation around it.

**Strong answer.** By running it and measuring. Restore drills on a schedule, from the real backups into a scratch
environment, with data checks, and an alert when a drill has not run. Failover drills in working hours, with real
clients attached, including fail-back. For each, measure RPO as acknowledged writes that are missing, which needs a
client that logs what it was told was committed, and RTO from first alert to verified service. Game days add the
people: who decides, who has access and credentials in the recovery region, DNS and certificates, communication.
Between drills I watch the things that drift: lag and missing standbys, last archived WAL, last base backup,
capacity and quotas in the recovery region, infrastructure code for it. The DR document carries the last measured
numbers next to the targets. Building a lab drill turned up three faults that a written plan would not have shown: a stale slot
after `pg_rewind`, a synchronous standby setting whose error the script threw away, and two clusters writing into one WAL
archive.

**Follow-ups.** *How often?* Often enough that the system has not changed much since: per quarter at least for
the critical path, more if automated. *What if a drill causes an outage?* Then the plan was not working; better to
find out in a drill.

</details>

## One-screen cheat sheet

| | |
|---|---|
| RPO / RTO | data loss as time / time to restore service; per data set, from business impact |
| Async RPO (measured) | lag at failure: usual lag 0.27 to 2.08 ms, but a 10 s disconnect lost 2252 to 2288 writes in one range |
| Sync (measured) | p50 5.30 to 5.36 ms against 2.57 to 2.61 async; no loss on failover; one standby cut, writes stopped 6.2 to 6.8 s |
| Split brain (measured) | unfenced old primary took 250 writes; fail-back with pg_rewind discarded them |
| pg_rewind | needs checksums or `wal_log_hints`; copies the source's config: fix `primary_slot_name`, `primary_conninfo` |
| PITR (measured) | base backup + WAL archive; `recovery_target_time`, `_inclusive = false`, `_action = 'promote'` |
| Archive RPO (measured) | last unarchived WAL: 1.5 to 9.0 s lost with `archive_timeout` 10 s |
| Strategies | backup and restore, pilot light, warm standby, active/active (documentation) |
| Proof | drills that measure missing acknowledged writes and time to verified service |

## Self-check

1. A primary takes 500 writes a second and its async standby was disconnected for 3 minutes when the primary's
   disk died. What do you lose if you promote the standby, and what are the alternatives?
2. The round trip between your regions is 40 ms. What does synchronous replication across them do to a single session doing one
   commit per transaction?
3. Why did the old primary, after `pg_rewind`, not stream from the new primary until the lab changed its
   configuration?
4. Someone ran `DROP TABLE` at 10:42:17. Which settings restore the database to just before it, and what else is lost?
5. With `archive_timeout = 60` and no replica, what is the worst-case RPO of a restore from backups?

<details markdown="1"><summary>Answers</summary>

1. About 90,000 writes (500 x 180, computed): everything since the disconnect. Alternatives: recover the old
   primary's disk or WAL if possible; restore from backups and the archive (loss up to the last archived WAL);
   accept the loss knowingly. Synchronous replication would have stopped writes instead.
2. Each commit waits at least one 40 ms round trip, so at most about 25 commits a second per session (computed).
3. `pg_rewind` copied the new primary's configuration, including `primary_slot_name = 'r1'` from when it was a
   replica; that slot did not exist on the new primary.
4. `recovery_target_time = '10:42:17'` (with the date and time zone), `recovery_target_inclusive = false` and
   `recovery_target_action = 'promote'`, plus `recovery.signal` and a `restore_command`, on a copy of a base backup
   taken before then. Everything written after the target is lost from that copy; restore to a side instance and
   copy the table back to keep it.
5. Up to about 60 s of writes, plus whatever was in a segment the archiver had not finished copying (computed; the
   lab lost 1.5 to 9.0 s with 10 s).

</details>

## Sources

- PostgreSQL 18 documentation: "Log-Shipping Standby Servers" (streaming replication, synchronous replication, slots),
  "Failover" (STONITH; PostgreSQL does not detect failure itself), "Continuous Archiving and Point-in-Time Recovery"
  (`archive_timeout`, testing the archive), "Recovery Target" settings, `pg_rewind` (changed blocks, configuration
  files copied whole, `wal_log_hints` or checksums), `pg_basebackup`, "Replication" and "Write Ahead Log" settings
  (`synchronous_standby_names`, `synchronous_commit` levels, `max_slot_wal_keep_size`), system administration
  functions (`pg_promote`, `pg_switch_wal`), `pg_stat_replication` and `pg_stat_archiver`, and the PostgreSQL 18 release
  notes (checksums by default). <https://www.postgresql.org/docs/18/warm-standby.html>,
  <https://www.postgresql.org/docs/18/warm-standby-failover.html>, <https://www.postgresql.org/docs/18/continuous-archiving.html>,
  <https://www.postgresql.org/docs/18/app-pgrewind.html>, <https://www.postgresql.org/docs/18/runtime-config-replication.html>,
  <https://www.postgresql.org/docs/18/runtime-config-wal.html>, <https://www.postgresql.org/docs/18/release-18.html>
- AWS whitepaper "Disaster Recovery of Workloads on AWS: Recovery in the Cloud", section "Disaster recovery options
  in the cloud" (four strategies, data plane versus control plane, replication versus backups, write strategies).
  <https://docs.aws.amazon.com/whitepapers/latest/disaster-recovery-workloads-on-aws/disaster-recovery-options-in-the-cloud.html>
- Google Cloud Architecture Center, "Disaster recovery planning guide" (RTO and RPO definitions, cold, warm and hot
  patterns, concrete runbooks, regular testing). <https://cloud.google.com/architecture/dr-scenarios-planning-guide>
- Patroni documentation: "Watchdog support" (a primary runs only while it can update its leader lock in the
  configuration store, and PostgreSQL is stopped when the update fails; a watchdog as a further safeguard) and "DCS
  Failsafe Mode". <https://patroni.readthedocs.io/en/latest/watchdog.html>,
  <https://patroni.readthedocs.io/en/latest/dcs_failsafe_mode.html>
- Lab: `labs/19-disaster-recovery/run-g15.sh`, `client/dr.py`, `pg/10-replication.sh`, runs 11 and 12.
