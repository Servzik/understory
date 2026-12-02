# K7 Design: zero-downtime migration (database and platform)

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [E11](../05-iac-cicd-gitops/11-database-migrations.md)
(locks, rewrites, expand and contract, measured); [D9](../04-cloud/09-rds-aurora.md) (major upgrade by logical
replication, measured); [K2](02-multi-region-active-active.md) (logical replication conflicts);
[G15](../07-observability-sre/15-disaster-recovery.md) (replication lag).

**Progress**

- [ ] I can run prompt SD-19 ("move a 5 TB PostgreSQL database to a new major version with no downtime") in 45 minutes
- [ ] I can design every migration as small, reversible steps with a way back at each
- [ ] I can explain why a backfill is batched and throttled on replica lag, with numbers
- [ ] I can plan a platform migration (cluster to cluster) by moving traffic gradually
- [ ] I ran the lab and can explain every PASS line

## Why this exists

Migrations are where well-run systems have outages. Taking downtime is simple: stop, change, start. Doing it with no
downtime means the old and new forms of the system run side by side for a while. That means dual writes or
replication, backfills over live data, traffic moved in steps, and a way back at every step. The prompt comes in
several forms: a database major version, a schema change on a huge table, a new cluster or cloud. They share one
method. E11 measured locks and expand-and-contract; D9 measured a major upgrade by logical replication. This chapter
works prompt SD-19 of the [design bank](../interview-bank/system-design.md) through K0's structure, and measures the
step E11 left open: what a backfill does to live writers and to a replica.

## Mental model

```text
 the method        expand -> migrate -> contract: add the new form beside the old, keep both working,
                   move data and traffic in steps, remove the old form last
 each step         small, observable, reversible; a go/no-go check before the next
 data movement     replication (physical or logical), dual writes, or a backfill; each has a lag
 backfill          in batches, each its own transaction; throttled on replica lag; idempotent; restartable
 cutover           pause writes briefly, wait for catch-up, switch the endpoint, fix what replication skipped
                   (sequences, DDL); keep the old side for rollback
 platform moves    both platforms run; traffic shifted by weight, service by service, with exit criteria
```

## How it actually works

### The lab

`labs/21-system-design/run-k7.sh` starts a PostgreSQL 18.7 primary and a streaming replica limited to a fifth of a CPU.
The limit stands in for a replica that replays more slowly than the primary writes: an analogue, labelled as such.
The primary holds three identical 2-million-row tables. On each, the script backfills a new column three ways:

- **A**: one `UPDATE`.
- **B**: batches of 50,000 rows, each committed, in a PL/pgSQL procedure.
- **C**: the same batches, pausing while the replica is more than 4 MB behind (read from `pg_stat_replication`).

During each backfill, pgbench updates random rows of the same table at 50 transactions a second, and the replica's
lag is sampled every half second. Figures are from runs 2 and 3 (one check of five conditions, passed in each).

### Clarify (minutes 0-5)

- **What is moving**: engine version, schema, storage, region, provider, or the whole platform?
- **Size and write rate**: 5 TB at what writes a second? This sets copy time and catch-up time.
- **Acceptable pause**: none, a few seconds of read-only, or a few minutes?
- **Rollback**: must the old side stay current after cutover (reverse replication), or is a short window acceptable?
- **What else talks to it**: replicas, CDC consumers, analytics, backups, other services' direct connections.

### Numbers (minutes 5-10, measured and computed)

```text
2 M row backfill, one UPDATE      4.2-4.4 s; live updates of the same table waited up to 3.2-3.4 s
                                  replica 374-385 MB behind; 11.5-12.4 s to catch up
batches of 50,000, back to back   5.3-5.5 s; live updates p99 14-18 ms; replica still 371-379 MB behind
batches, pause above 4 MB lag     20.6-20.7 s with 143-145 pauses; replica at most 16.5-17.2 MB behind,
                                  caught up 0.6 s after the end; live updates p99 21-113 ms
(measured, runs 2 and 3, on one machine with a deliberately slow replica)
scale it                          a 5 TB table is about 2,500 times this one's data: hours of backfill, so
                                  plan in throughput per hour, not per run (computed, practice)
```

### Interface (minutes 10-15)

For the database: connection endpoints that can be switched without redeploying clients (DNS with short TTLs, a
pooler, a proxy), feature flags for dual-write and read switching, and a migration runbook with a go/no-go per step.
For the platform: weighted routing at the edge or gateway, per-service migration state, and dashboards comparing old
against new.

### High-level design for SD-19 (minutes 15-27)

```text
 1. build the new major version beside the old (D9's method): copy the schema, logical replication from old to new
 2. freeze DDL (logical replication does not carry it); monitor slot lag
 3. test against the new side: queries, extensions, plans, performance
 4. cutover window: pause writes (seconds), wait until lag is zero, advance sequences, switch the endpoint
 5. keep the old side; optionally replicate new -> old for a rollback window
 6. contract: retire the old side after the agreed window
```

D9 did this from 16 to 18 with 50 writes a second: no rows lost, caught up within a tenth of a second of writes
stopping, and the first insert on the new side failing on a duplicate key until the sequence was advanced
([D9](../04-cloud/09-rds-aurora.md#major-version-upgrades-in-place-or-bluegreen-documentation-measured-analogue)).
For a 5 TB database the initial copy dominates: it takes hours, the source keeps writing meanwhile, and the slot
retains WAL until the copy finishes. Size disk for that, and monitor it (practice).

### Deep dive 1: backfilling a live table (measured)

Schema changes that add data, such as a new column, an id type change or a denormalised field, need every existing
row rewritten. The lab compared the three ways (table above). What explains each result:

- **One UPDATE holds a row lock on every row it touches until the transaction ends.** The PostgreSQL documentation
  says locks are normally held until the end of the transaction. Live writers to those rows queue behind the whole
  backfill: median 1.1-1.2 s, worst 3.2-3.4 s, for a 4-second backfill. On a large table that is minutes. E11 measured
  the same queueing for DDL locks
  ([E11](../05-iac-cicd-gitops/11-database-migrations.md#lock-queueing-the-migration-that-stalls-everything-measured)).
- **Batches release locks after each commit.** A procedure invoked by `CALL` may commit inside its loop, which the
  PL/pgSQL documentation allows, so writers waited at most one batch: p99 14-18 ms.
- **Batches do not reduce the WAL.** At full speed they produced the same volume almost as fast: the slow replica fell
  371-379 MB behind, as with the single UPDATE. Anything reading from it, or failing over to it, saw data seconds
  old: 10 seconds to catch up.
- **Throttling on lag bounds it.** Checking `pg_stat_replication` after each batch and pausing above 4 MB kept the
  replica within 16.5-17.2 MB. That is above 4 MB because each batch adds several MB of WAL before the next check. It
  caught up 0.6 s after the end, and the backfill took about four times longer. That trade is usually right: backfills
  are not urgent, and replicas serve reads and are the failover target (G15).

The rules E11 listed follow: batch, commit each batch, throttle on replica lag, make it idempotent (`where b is null`
in the lab) so it can restart, and vacuum afterwards.

### Deep dive 2: the 2-billion-row primary key change (SD-21, method)

Changing a key type cannot be done in place without a long rewrite (E11 measured which changes rewrite). Expand and
contract:

1. Add the new column.
2. Write both on every insert or update, by trigger or application.
3. Backfill in throttled batches (deep dive 1).
4. Verify with counts and checksums by range.
5. Build the new unique index `CONCURRENTLY`.
6. Switch reads.
7. Swap constraints in a short transaction.
8. Stop writing the old column, then drop it.

Every step can be stopped, and before step 7, every step can be undone.

### Deep dive 3: moving 200 services to a new cluster (SD-20, method)

Both clusters run. Workloads are made cluster-agnostic first: GitOps definitions, no node names or local storage
assumptions ([E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md)). Stateless services move first, with traffic
shifted by weight at the edge or gateway (1%, 10%, 50%, 100%) and compared on SLIs. Stateful ones move with their data
plan. Waves have exit criteria and a rollback, which is shifting the weight back. K2's capacity rule applies during
the move: the receiving cluster must take a service's full load before its weight reaches 100%.

### Failure analysis (minutes 37-42)

```text
 backfill locks writers      one big transaction: batch and commit (measured: 3.4 s worst against 18 ms p99)
 replica far behind          stale reads, slow failover: throttle on lag (measured: 375 MB against 17 MB)
 replication slot retains    the copy or a stalled subscriber fills the disk: monitor slot lag, cap retention
 WAL
 DDL during logical          breaks replication (D9); freeze schema changes until cutover
 replication
 sequences not advanced      duplicate keys after cutover (measured in D9)
 cutover fails halfway       keep the old side writable-ready; scripted rollback; rehearsed
 clients cache the endpoint  long DNS TTLs, JVM caching (D9): short TTLs, a proxy or pooler
 data drift                  verify by counts and checksums per range before switching reads
```

### Operations (minutes 42-45)

A migration runbook with owners, go/no-go criteria per step, and a rehearsal on a copy. Dashboards for replication or
slot lag, error rates old against new, and backfill progress and rate. A communication plan for the cutover window.
Afterwards, contract: remove dual writes, triggers, the old column or side, and the flags.

## Hands-on

```bash
bash labs/21-system-design/run-k7.sh                      # about 2 minutes; Docker, Python 3; postgres:18.7
RCPUS=0.5 LAGMAX=16777216 bash labs/21-system-design/run-k7.sh   # a faster replica, a looser threshold
```

What the lab used:

```text
postgres   18.7 primary and streaming replica (pg_basebackup -R -C -S); docker --cpus for the replica;
           CREATE PROCEDURE with COMMIT in the loop, CALL; pg_stat_replication (replay_lsn,
           pg_wal_lsn_diff); pgbench -R 50 -l with a custom script; the per-transaction log
```

Break-it exercises (predict first):

1. Run with `RCPUS=0.5 LAGMAX=16777216`. Does the throttle ever pause? (The first version of this lab did not.)
2. Use batches of 500,000. What happens to live writers and to the replica's lag?
3. Remove `and b is null` from the procedure and kill it halfway. What does a restart do?
4. Make the probe read from the replica instead. What does it see during the unthrottled backfill?
5. Estimate a 5 TB backfill at the throttled rate here. How would you shorten it without hurting the replica?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Application writes stall during a "harmless" backfill | One transaction holds row locks until commit | `pg_locks` waits; lock waits in app latency | Batch and commit |
| Replica reads stale or failover lost seconds | Backfill WAL faster than replay | `pg_stat_replication` replay lag | Throttle on lag |
| Throttled backfill never pauses | Threshold above the lag reached, or the batch loop paced by its own overhead | Pause counter 0 | Measure lag first; set the threshold from the replica's real lag |
| Disk filling on the primary | Replication slot retaining WAL (stalled subscriber or copy) | Slot lag | Monitor, cap retention, fix the subscriber |
| Duplicate keys after cutover | Sequences not replicated | First inserts fail | Advance sequences at cutover (D9) |
| Restarted backfill rewrites everything | Not idempotent | Rows updated twice | Predicate on unfilled rows, or checkpoints |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Downtime window | Simple, short | Users affected; often not allowed |
| In-place upgrade | Simple | Unavailable for the duration (practice) |
| Logical replication to a new side | Seconds of pause; test before switching | DDL freeze, sequences, slot WAL, more to run |
| Expand and contract | Every step reversible | Long, more code (dual writes, flags) |
| Unthrottled batched backfill | Fast, writers unblocked | Replica lag (measured hundreds of MB) |
| Throttled backfill | Replica stays current | Takes longer (about 4x in the lab) |
| Big-bang platform cutover | One event | All risk at once; hard rollback |
| Weighted traffic shift | Gradual, comparable, reversible | Both platforms run and are paid for meanwhile |

## Production concerns

- **Rehearse on a copy** with production-like size; measure copy, backfill and catch-up times.
- **Throttle by the replica's lag**, not a fixed sleep, and alert if it stalls.
- **Keep the way back** until the agreed window has passed; then contract, or the migration never ends.
- **Communicate**: a migration is a change with users; announce windows and status.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "A backfill is just an UPDATE." | One UPDATE held row locks: live writers waited up to 3.4 s for a 4-second backfill. |
| "Batching fixes backfills." | It fixed locking, but the replica still fell 371-379 MB behind. |
| "Throttling makes it slow and pointless." | It held the replica within about 17 MB for four times the duration. |
| "Logical replication copies everything." | Not DDL and not sequences (D9). |
| "Rollback is restoring a backup." | Keep the old side and a reverse path; restores take hours. |

## Interview section

### Say it out loud (about 60 seconds)

> Every zero-downtime migration is expand, migrate, contract, in small reversible steps. For a PostgreSQL major
> upgrade I build the new version beside the old, replicate logically, freeze DDL, test, then cut over with a
> seconds-long write pause, advance sequences, switch the endpoint and keep the old side for rollback. In a lab that
> lost no rows. For schema changes on big tables, I backfill in committed batches throttled on replica lag. Measured on
> 2 million rows: one UPDATE made live writers wait up to 3.4 seconds and put the replica 380 MB behind; batches cut the
> writers' p99 to under 20 ms but the replica still fell 375 MB behind; throttling held it to 17 MB at four times the
> duration. Platform moves shift traffic by weight, service by service, with exit criteria.

### Fundamental

**Q1. How do you add a column and fill it on a large live table?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Locks and WAL.

**Strong answer.** Add the column without a rewrite: nullable, or with a constant default, which is instant (E11
measured 2 ms). Then backfill in batches, each in its own transaction, throttled on replica lag, idempotent so it can
restart. A single UPDATE holds row locks to the end: in a lab, live writers to the table waited up to 3.4 seconds
during a 4-second backfill. Batches cut that to milliseconds. Throttling kept the replica within 17 MB instead of 375.
Vacuum afterwards.

**Follow-ups.** *Why throttle on lag, not sleep?* Lag is what matters, and it depends on the replica's speed.

</details>

**Q2. What does expand and contract mean?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The method.

**Strong answer.** Add the new form beside the old (expand), keep both working while data and traffic move (dual
writes, replication, backfill, then switching reads), and remove the old form only when nothing uses it (contract).
Each step is deployable and reversible on its own; only the final contraction is not.

**Follow-ups.** *Where does it fail?* Teams never do the contract step; schedule it.

</details>

### Senior

**Q3. Upgrade a 5 TB PostgreSQL database to a new major version with no downtime.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Logical replication cutover and its traps.

**Strong answer.** Build the new version beside the old and copy the schema. Replicate logically: the initial copy
of 5 TB takes hours, and the slot retains WAL meanwhile, so watch disk. Freeze DDL, which is not replicated. Test
against the new side. Cut over: pause writes, wait for zero lag (D9 measured under a tenth of a second at 50 writes a
second), advance sequences (the first insert failed on a duplicate key until I did), switch the endpoint through a
proxy or short-TTL DNS, keep the old side with reverse replication for a rollback window.

**Follow-ups.** *Managed service?* RDS Blue/Green does the same with its own switchover (D9).

</details>

**Q4. A backfill made our read replicas stale. What happened, and how do you run it next time?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** WAL volume against replay speed.

**Strong answer.** The backfill wrote WAL faster than the replica could replay it, and batching does not change the
volume. In a lab with a slow replica, unthrottled batches put it 371-379 MB behind, as much as one big UPDATE. Next
time, check `pg_stat_replication` after each batch and pause while lag exceeds a threshold. That held it to about
17 MB, overshooting a 4 MB threshold by one batch's WAL, at four times the duration. Alert on lag during the job.

**Follow-ups.** *Smaller batches?* Smaller overshoot, more overhead.

</details>

### Staff

**Q5. Plan the move of 200 services from a self-managed cluster to a managed one.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Program-level migration design.

**Strong answer.** Make workloads portable first: GitOps definitions, no node or local-disk assumptions, dependencies
inventoried. Stand up the new cluster with the same platform add-ons and policies. Move in waves, low risk first,
stateless before stateful. Shift each service's traffic by weight while comparing SLIs, with automatic rollback
(weight back). Move stateful services with their data plan (replication and cutover as for databases). Each wave has
exit criteria. Track double-running cost, and set a date to decommission the old cluster.

**Follow-ups.** *Hidden dependencies?* Node IPs in allowlists, hard-coded DNS names, local volumes: find them with a
pilot wave.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Method | expand, migrate, contract; small reversible steps; go/no-go each |
| Backfill (measured, 2 M rows) | one UPDATE: writers wait up to 3.4 s, replica 375-385 MB behind · batches: p99 14-18 ms, still 371-379 MB · throttled 4 MB: 16.5-17.2 MB, 4x longer |
| Backfill rules | batch, commit each, throttle on replica lag, idempotent, restartable, vacuum after |
| Major upgrade | logical replication, DDL freeze, catch-up, sequences, endpoint switch, keep old side |
| Platform move | portable workloads, waves, weighted traffic, SLIs compared, rollback by weight |

## Self-check

1. Why did live updates wait seconds during the single-UPDATE backfill?
2. Batching fixed the waits. Why did the replica still fall hundreds of MB behind?
3. The throttle's threshold was 4 MB, but lag reached 17 MB. Why?
4. What two things does logical replication not carry?
5. What is the rollback for a platform migration step?

<details markdown="1"><summary>Answers</summary>

1. The UPDATE held row locks on every row it had touched until it committed.
2. Batches change lock duration, not WAL volume; the replica replays more slowly than the primary wrote.
3. The check runs after each batch commits, and a batch adds several MB of WAL first.
4. DDL (schema changes) and sequence values.
5. Shifting the traffic weight back to the old platform, which is still running.

</details>

## Sources

- PostgreSQL 18 documentation: explicit locking (locks held until the end of the transaction, row-level locks);
  PL/pgSQL transaction management (COMMIT in procedures invoked by CALL); the cumulative statistics system
  (`pg_stat_replication`: replay_lsn, replay_lag). <https://www.postgresql.org/docs/18/explicit-locking.html>,
  <https://www.postgresql.org/docs/18/plpgsql-transactions.html>, <https://www.postgresql.org/docs/18/monitoring-stats.html>
- Handbook: [E11](../05-iac-cicd-gitops/11-database-migrations.md), [D9](../04-cloud/09-rds-aurora.md),
  [K2](02-multi-region-active-active.md), [G15](../07-observability-sre/15-disaster-recovery.md),
  [E8](../05-iac-cicd-gitops/08-gitops-argocd-flux.md).
- Lab: `labs/21-system-design/run-k7.sh`; runs 2 and 3.
