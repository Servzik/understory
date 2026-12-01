# D9 Databases: RDS and Aurora reliability

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [G16](../07-observability-sre/16-database-reliability.md) (connection pooling, failover with
Patroni, synchronous against asynchronous replication, measured); [E11](../05-iac-cicd-gitops/11-database-migrations.md)
(schema migrations); [D7](07-dns-edge.md) (DNS caching).

**Progress**

- [ ] I can explain what happens during an RDS Multi-AZ failover, how long it takes and what clients see
- [ ] I can compare Multi-AZ instances, Multi-AZ DB clusters, read replicas and Aurora by RPO, RTO and reads
- [ ] I can explain backups and point-in-time recovery, and what they cannot restore quickly
- [ ] I can plan a major-version upgrade with minimal downtime, including the sequence trap
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Managed databases remove the work of running replicas and backups, not the need to understand them. The questions
that matter are what an application sees during a failover, how much data a replica can lose, how long a restore
takes, and how to move to a new major version without a long outage (practice). Interviewers ask "what happens during
an RDS failover and how long?", "Aurora or RDS replication?" and "how do you upgrade a major version with minimal
downtime?". The lab has no AWS account (`DECISIONS.md` D-016): it plans RDS, a Multi-AZ DB cluster and Aurora with the
real AWS provider and checks which documented rules plan enforces, and it performs the PostgreSQL logical-replication
upgrade that RDS Blue/Green Deployments document, by hand, measuring each step. Failover with synchronous and
asynchronous standbys was measured in G16 with Patroni and is not repeated here.

## Mental model

```text
 Multi-AZ instance   primary + synchronous standby in another AZ; the standby serves no reads; failover typically
                     60-120 s; the endpoint's DNS record moves to the new primary
 Multi-AZ cluster    writer + two readable standbys; semisynchronous (a commit needs one reader's acknowledgement);
                     failover typically under 35 s
 read replica        asynchronous copy (same or another Region); serves reads; can be promoted; loses what it lags
 Aurora              compute separate from a cluster volume written synchronously to six storage nodes across AZs;
                     up to 15 Aurora Replicas; failover usually under 60 s, often under 30 s; promotion tiers 0-15
 backups             automated backups 0-35 days, transaction logs to S3 every 5 minutes; point-in-time restore
                     creates a NEW instance
 upgrades            in place (downtime) or blue/green: a green copy kept in sync (logical replication for PostgreSQL
                     in some cases), switchover usually under a minute; DDL breaks it; sequences need setting
 RDS Proxy           pools and reuses connections, queues or sheds load, smooths failovers
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d9.sh` in `labs/20-cloud`) plans `tf/rds` with Terraform 1.17.1 and
the AWS provider 6.74.0 (`d9.py` reads the plans) and runs `net/d9-upgrade.sh` inside a PostgreSQL 18.7 container
replicating from a PostgreSQL 16.11 container on an internal Docker network. Figures are from runs 2 and 3 (4 checks,
all passed in each); the lab page lists what the earlier runs taught.

### Failover: Multi-AZ instances, Multi-AZ clusters, Aurora (documentation)

A **Multi-AZ DB instance** keeps a synchronous standby in another AZ; it is not a read replica and serves no traffic,
and commits can be slower than single-AZ because of the synchronous copy. When the primary fails, RDS promotes the
standby and changes the endpoint's DNS record; AWS gives typical failover times of 60 to 120 seconds, longer with
large transactions or long recovery. Clients reconnect to the same name, so their DNS caching matters: AWS recommends
a JVM DNS TTL of no more than 60 seconds, since some JVM configurations never refresh until restarted (D7's failover
arithmetic applies).

A **Multi-AZ DB cluster** has a writer and two readable standbys with semisynchronous replication: a commit needs an
acknowledgement from at least one reader, not that every reader has applied it. Failover typically takes under 35
seconds, and for PostgreSQL depends on the lowest replica lag of the two readers.

**Aurora** separates compute from storage: the cluster volume is written synchronously to six storage nodes across
Availability Zones, whatever the instances do. A cluster has one writer and up to 15 Aurora Replicas; on failure a
replica is promoted (in the order of its promotion tier, 0 to 15), and AWS says service is typically restored in less
than 60 seconds, often less than 30, recommending replicas in at least two other AZs.

**RDS Proxy** keeps a pool of database connections, queues or sheds application connections beyond its limits, and
helps during failovers; blue/green switchovers also benefit from it (documentation). G16 measured why a pooler matters:
a new connection per transaction cut PostgreSQL's throughput from about 95,000 to about 1,550 transactions a second.

| | RPO on failover | Typical failover | Reads from standby |
|---|---|---|---|
| Multi-AZ instance | none (synchronous) | 60-120 s | no |
| Multi-AZ DB cluster | none (semisynchronous to one reader) | under 35 s | yes |
| Aurora | none (shared synchronous storage) | under 60 s, often under 30 | yes |
| Read replica, promoted | what it lagged (asynchronous) | manual promotion | yes |

(RPO here is inferred from the replication mode each page documents; AWS's pages give the times.)

### Backups and point-in-time recovery (documentation)

Automated backups take daily storage snapshots in a backup window and keep transaction logs, for a retention period
of up to 35 days; RDS uploads transaction logs to S3 every five minutes, so the latest restorable time trails the
present by up to about five minutes. A point-in-time restore creates a **new** DB instance: endpoints change, and the
restore takes as long as it takes, so it is a recovery for mistakes and corruption, not for availability. Read replicas
need automated backups on their source.

The lab planned a Multi-AZ PostgreSQL 16.11 instance with blue/green updates enabled, a read replica, a Multi-AZ DB
cluster, Aurora PostgreSQL with two instances and RDS Proxy: 11 resources. Plan refused 40 days of backup retention
(0 to 35 allowed) but planned a read replica of a primary with automated backups off, which AWS requires for a
replica's source.

### Major-version upgrades: in place or blue/green (documentation, measured analogue)

An **in-place** major-version upgrade upgrades the instance itself and its read replicas with it (AWS's PostgreSQL
upgrade page); the database is unavailable while it runs (practice). **Blue/Green Deployments** create a green copy kept in sync with production (blue),
let you upgrade and test green, then **switch over**: RDS checks guardrails, stops new writes on both, drops
connections, waits for green to catch up, and renames the instances so the endpoints move; downtime is usually under
a minute. For PostgreSQL, under certain conditions green is kept in sync with **logical replication**, which brings
limits AWS documents: DDL (and DCL such as GRANT) is not replicated and puts the deployment into a degraded state that
blocks switchover; sequence values are not synchronized, and RDS increments green's sequences during switchover (very
large numbers of sequences can make it time out).

The lab did the same by hand: PostgreSQL 16.11 with `wal_level=logical`, 50,000 orders, a publication; PostgreSQL
18.7 with the same table created by hand (DDL is not replicated) and a subscription; a writer adding 50 orders a
second to 16 for 10 seconds; then a switchover:

```text
COPY rows=50000 seconds=0.30
LIVE slot_lag_bytes=3368 old_rows_so_far=50301
SWITCH old_rows=50501 caught_up_seconds=0.09 sequence_on_new=1 first_insert_without_setval=duplicate key value
  violates unique constraint "orders_pkey"
GAP write_gap_seconds=0.20
CHECK old_rows=50501 new_rows_up_to_cutover=50501 distinct_ids=t new_rows_after=247
```

(run 2; in runs 2 and 3 the slot was 1,728 to 3,368 bytes behind, catch-up took 0.09 to 0.10 s and the gap was
0.20 s) Every row reached 18, and writes resumed 0.20 seconds after the last write on 16:
the gap a script can achieve, not what RDS's switchover takes (usually under a minute). And the trap: the rows came
across, the sequence did not. The first insert on 18 took id 1, which already existed; after setting the sequence past
the highest id, inserts worked. That is exactly why RDS bumps sequences at switchover, and why a do-it-yourself upgrade
by logical replication needs a sequence step in its runbook.

## Hands-on

```bash
bash labs/20-cloud/run-d9.sh          # about 2 minutes; Docker, bash and Python 3; reuses the provider cache
docker volume rm d1-tfcache           # when Part D's labs are done
```

What the lab used:

```text
terraform   aws_db_instance (multi_az, blue_green_update, backup_retention_period, replicate_source_db),
            aws_rds_cluster (a Multi-AZ DB cluster; Aurora PostgreSQL), aws_rds_cluster_instance (promotion_tier),
            aws_db_proxy, _default_target_group, _target; three plans
postgres    16.11 (wal_level=logical) -> 18.7: CREATE PUBLICATION, CREATE SUBSCRIPTION, pg_replication_slots
            (confirmed_flush_lsn), ALTER SUBSCRIPTION DISABLE, setval; pgbench at 50 inserts a second
```

Break-it exercises (predict first):

1. Add a column to `orders` on 16 during replication. What happens to the subscription, and what does AWS say happens
   to a blue/green deployment?
2. Skip `ALTER SUBSCRIPTION ... DISABLE` before writing to 18. What can happen?
3. Raise the writer to 500 inserts a second. Does `caught_up_seconds` change?
4. Compute what a client with a JVM DNS cache of 300 seconds sees during a 90-second Multi-AZ failover.
5. Which deployment would you pick for a write-heavy service that needs read scaling and a failover under a minute?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| App down for minutes after a Multi-AZ failover that RDS finished quickly | Clients cache the old DNS answer or connections | Errors to the old address; JVM DNS settings | DNS TTL 60 s or less; reconnect on error; RDS Proxy |
| Failover slower than usual | Large transactions or long crash recovery | Events; transaction sizes | Smaller transactions; Multi-AZ cluster or Aurora |
| Data missing after promoting a read replica | Asynchronous lag at the time of failure | Replica lag metric | Multi-AZ (synchronous) for durability; replicas for reads |
| Cannot create a read replica | Source has automated backups off | API error | Enable backups (retention above 0) |
| Restore "lost" the endpoint | Point-in-time restore creates a new instance | New instance name | Repoint clients, or rename |
| Blue/green switchover blocked | DDL or DCL on blue during logical replication | Deployment state "Replication degraded" | Freeze schema changes; recreate the deployment |
| Duplicate key errors right after a logical-replication cutover | Sequences not replicated | First inserts fail | Advance sequences at switchover |
| Connection storms after failover | Every client reconnecting at once | Connection count spikes | RDS Proxy; jittered retries (G14) |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Multi-AZ instance | Synchronous standby, simple | Standby idle for reads; 60-120 s failover; commit latency |
| Multi-AZ DB cluster | Readable standbys, under 35 s failover | Three instances; engine and version support (practice) |
| Aurora | Shared six-way storage, fast failover, up to 15 replicas | Different engine internals and pricing model (practice) |
| Read replicas | Read scaling, cross-Region copies | Asynchronous: lag is loss on promotion |
| In-place major upgrade | Simple | Unavailable for the whole upgrade (practice) |
| Blue/green | Short switchover, test before switching, rollback by not switching | DDL freeze; sequence handling; extra cost while both run |
| RDS Proxy | Pooling, failover smoothing | Another component; some session features pin connections (practice) |

## Production concerns

- **Multi-AZ for every production database**, and clients that reconnect: short DNS TTLs, retries with backoff, a pool
  or RDS Proxy.
- **Backups retention and restore drills**: know the latest restorable time, and how long a restore of your size
  takes, measured, not guessed (G15).
- **Read replicas are not backups**: a bad delete replicates too.
- **Upgrades**: test on a green environment; freeze DDL during blue/green with logical replication; plan the sequence
  step; keep the blue environment until confident.
- **Connection limits**: size pools from the database's capacity (G16), not from the number of application instances.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The Multi-AZ standby can serve reads." | Not for a Multi-AZ instance; use a Multi-AZ DB cluster or read replicas. |
| "Failover is instant." | Typically 60-120 s for a Multi-AZ instance, under 35 s for a cluster, under 60 s for Aurora, plus client DNS caching. |
| "A read replica is a hot standby with no data loss." | It is asynchronous; promoting it loses what it lagged. |
| "Point-in-time restore rolls the database back." | It creates a new instance from the backups. |
| "Logical replication copies everything." | Not DDL and not sequences: in the lab, the first insert after cutover hit a duplicate key. |
| "`terraform plan` validates RDS settings." | It refused 40 days of retention but planned a replica of a source without backups. |

## Interview section

### Say it out loud (about 60 seconds)

> A Multi-AZ instance has a synchronous standby that serves no reads; on failure RDS promotes it and moves the DNS
> record, typically in one to two minutes, so clients need short DNS TTLs and retries. A Multi-AZ DB cluster has two
> readable standbys with semisynchronous commits and fails over in under 35 seconds; Aurora writes six copies across
> AZs at the storage layer and fails over in under a minute, often 30 seconds. Read replicas are asynchronous: good
> for reads, lossy as failover targets. Point-in-time restore gives a new instance, with logs every five minutes. For a
> major upgrade, blue/green keeps a green copy in sync, for PostgreSQL sometimes with logical replication, so freeze
> DDL and mind sequences: in a lab, the first insert after cutover collided until I advanced the sequence.

### Fundamental

**Q1. What happens during an RDS Multi-AZ failover, and how long does it take?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The mechanism and the client's side of it.

**Strong answer.** The standby has every committed transaction because replication is synchronous; RDS promotes it and
updates the endpoint's DNS record to point at it. AWS gives typical times of 60 to 120 seconds for a Multi-AZ
instance, more with large transactions or long recovery. Clients see failed connections and must reconnect to the same
name; if they cache DNS (some JVMs forever by default) they keep trying the old address, so AWS recommends a TTL of 60
seconds or less. A Multi-AZ DB cluster typically fails over in under 35 seconds, Aurora in under 60, often 30.

**Follow-ups.** *Data loss?* None for committed transactions with a synchronous standby. *Faster reconnects?* RDS
Proxy, or drivers that follow topology changes.

</details>

**Q2. Read replica or Multi-AZ?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Availability against read scaling.

**Strong answer.** They solve different problems. Multi-AZ is for availability and durability: a synchronous standby,
automatic failover, no reads (for the instance type). Read replicas are for read scaling and cross-Region copies:
asynchronous, so they lag, and promoting one loses what it had not received; promotion is a manual step. Production
usually has Multi-AZ, and replicas when reads need it. A Multi-AZ DB cluster or Aurora combine readable standbys with
automatic failover.

**Follow-ups.** *Can replicas be Multi-AZ?* Read replicas can themselves be configured with Multi-AZ (practice; check
the engine). *What do replicas need?* Automated backups on the source.

</details>

### Senior

**Q3. Aurora or RDS for PostgreSQL: how does replication differ?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Storage-level against engine-level replication.

**Strong answer.** RDS for PostgreSQL replicates at the engine level: a synchronous standby for a Multi-AZ instance,
semisynchronous readers for a Multi-AZ DB cluster, asynchronous streaming to read replicas. Aurora writes the data
synchronously to six storage nodes across AZs in its cluster volume, and its replicas read the same volume, so adding a
replica does not copy the data; up to 15 replicas, promotion tiers decide failover order, and failover is usually
under 60 seconds. The trade-off is a different engine underneath, different pricing and features (practice).

**Follow-ups.** *Cross-Region?* Read replicas for RDS, global databases for Aurora (practice). *Failover order?*
Promotion tier 0 first, then size.

</details>

**Q4. How do you upgrade a PostgreSQL major version with minimal downtime?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Blue/green mechanics and their traps.

**Strong answer.** In place, the database is unavailable for the whole upgrade (practice). Blue/green keeps a green copy in sync, upgraded and
tested before switchover; the switchover stops writes, waits for green to catch up and swaps endpoints, usually in
under a minute. For PostgreSQL that may use logical replication, so DDL and DCL must be frozen (they block the
switchover) and sequences are not synchronized, which RDS fixes by incrementing them in green. I did the same by hand
from 16 to 18: 50,000 rows copied, writes continuing, caught up in a fraction of a second after writes stopped, no rows
lost, and the first insert on 18 failed on a duplicate key until the sequence was advanced.

**Follow-ups.** *Rollback?* Don't switch, or switch back by the same method; blue is kept after switchover.
*Extensions?* Check compatibility of each extension with the target version.

</details>

### Staff

**Q5. Design the database layer for a payments service: no committed transaction may be lost, failover under a
minute, read-heavy reporting, yearly major upgrades.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Combining durability, availability, read scaling and change.

**Strong answer.** Synchronous or storage-level replication for writes: Aurora PostgreSQL (six-way storage, failover
usually under 60 s) or a Multi-AZ DB cluster (semisynchronous, under 35 s). Reporting on replicas or a separate copy,
so it cannot slow writes, accepting their lag. RDS Proxy in front for pooling and failover smoothing; clients with
short DNS TTLs and idempotent retries. Backups at 35 days, restore drills timed, cross-Region copies for Region loss.
Upgrades through blue/green, with a schema freeze window and a sequence check in the runbook. Alarms on replica lag,
connection counts and failover events.

**Follow-ups.** *Why not read replicas as the failover target?* Asynchronous: possible loss. *How do you prove the
RTO?* Failover drills (G15).

</details>

## One-screen cheat sheet

| | |
|---|---|
| Multi-AZ instance | synchronous standby, no reads, failover 60-120 s, DNS moves (JVM TTL 60 s or less) |
| Multi-AZ DB cluster | writer + 2 readable, semisynchronous (one ack), failover under 35 s |
| Aurora | six storage nodes across AZs, up to 15 replicas, failover under 60 s (often 30), tiers 0-15 |
| Read replicas | asynchronous, need source backups, promotion loses lag |
| Backups | 0-35 days; logs to S3 every 5 min; PITR = new instance |
| Blue/green | sync, test, switchover usually under a minute; PostgreSQL logical: no DDL/DCL, sequences bumped |
| Lab (analogue) | 16 -> 18 logical: no rows lost, 0.09-0.10 s catch-up, duplicate key until setval |
| Plan (measured) | refused 40-day retention; planned replica of a source without backups |

## Self-check

1. Your Java service takes ten minutes to recover after a Multi-AZ failover that RDS reports finished in 90 seconds.
   Why?
2. Why is a promoted read replica not a zero-RPO failover?
3. You need to restore a table deleted 20 minutes ago. What does point-in-time recovery give you, and what then?
4. During a blue/green deployment with logical replication, a developer runs `ALTER TABLE ... ADD COLUMN` on blue.
   What happens?
5. After a hand-made logical-replication upgrade, inserts fail with duplicate keys. What did the runbook miss?

<details markdown="1"><summary>Answers</summary>

1. It caches the old DNS answer (some JVMs never refresh), so it keeps connecting to the old address; set the DNS TTL
   to 60 seconds or less and reconnect on errors.
2. Replication to read replicas is asynchronous; whatever had not arrived is lost.
3. A new instance as of a time before the delete (logs up to about five minutes old); copy the table back from it into
   production, then delete the restored instance.
4. DDL is not replicated; RDS marks the deployment as replication degraded and blocks switchover; it must be recreated.
5. Advancing the sequences on the new primary past the highest ids, since logical replication does not copy them.

</details>

## Sources

- Amazon RDS User Guide: Multi-AZ DB instance deployments, failover (60-120 s, JVM DNS TTL), Multi-AZ DB cluster
  deployments (semisynchronous) and their failover (under 35 s), read replicas, automated backups, point-in-time
  recovery (logs every five minutes), Blue/Green Deployments (overview, switchover actions and timeout, considerations
  for PostgreSQL logical replication: DDL, DCL, sequences), PostgreSQL major version upgrades, RDS Proxy.
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZSingleStandby.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/Concepts.MultiAZ.Failover.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/multi-az-db-clusters-concepts.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/multi-az-db-clusters-concepts-failover.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_ReadRepl.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_WorkingWithAutomatedBackups.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_PIT.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/blue-green-deployments-overview.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/blue-green-deployments-switching.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/blue-green-deployments-considerations.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/USER_UpgradeDBInstance.PostgreSQL.MajorVersion.html>,
  <https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/rds-proxy.html>
- Amazon Aurora User Guide: high availability (six storage nodes, up to 15 replicas, failover times, promotion tiers).
  <https://docs.aws.amazon.com/AmazonRDS/latest/AuroraUserGuide/Concepts.AuroraHighAvailability.html>
- PostgreSQL 18 documentation: logical replication restrictions (schema and sequences not replicated).
  <https://www.postgresql.org/docs/18/logical-replication-restrictions.html>
- Lab: `labs/20-cloud/run-d9.sh`, `d9.py`, `tf/rds`, `net/d9-upgrade.sh`, runs 2 and 3; G16's measurements in
  `labs/19-disaster-recovery`.
