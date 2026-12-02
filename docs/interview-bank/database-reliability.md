# Database reliability

Questions on schema changes and locks, replication, backups and recovery, and running databases on and off
Kubernetes. Each entry has a spoken answer, a follow-up chain and the weak answer to avoid. Entries are
added with chapters E11, G16 and D9.

---

### DB-01 A migration that "only adds a column" took the site down. How?

`SRE, Backend, Platform · senior · locks`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Lock levels and lock queueing in PostgreSQL.

**Strong spoken answer.** `ALTER TABLE ... ADD COLUMN` needs an ACCESS EXCLUSIVE lock, which conflicts
with every other lock, including a plain `SELECT`'s ACCESS SHARE. If any transaction is holding the table
(a long report, a session idle in a transaction), the `ALTER` waits, and queries that arrive after it
queue behind it even though they do not conflict with the original transaction. In a lab, an `ALTER` that
is instant once it has its lock waited about 11 seconds behind a 12-second transaction, and three
sessions doing primary-key reads all queued on `Lock/relation`; `pg_blocking_pids` showed them blocked by
the `ALTER`, not by the transaction. With `lock_timeout = '2s'` the reads still queued, but only until the
`ALTER` gave up after two seconds; later reads were fast although the transaction was still open. So:
`lock_timeout` plus retry on every migration (each retry stalls traffic for up to the timeout), end long
transactions (`statement_timeout` or `transaction_timeout` for active ones,
`idle_in_transaction_session_timeout` for idle ones), and watch `pg_stat_activity` during migrations.

**Follow-up chain.**

1. *Which changes take weaker locks?* `VALIDATE CONSTRAINT` (SHARE UPDATE EXCLUSIVE, measured),
   `CREATE INDEX CONCURRENTLY`, and `ADD FOREIGN KEY` (SHARE ROW EXCLUSIVE, measured on both tables, so
   writes to the referenced table wait too).
2. *And which rewrite the table?* A volatile default or a non-binary-coercible type change did in the
   lab; a constant default did not.

**Weak answer and red flags.** "Adding a nullable column is always safe." "Reads never block on DDL."

**Chapter:** [E11](../05-iac-cicd-gitops/11-database-migrations.md#lock-queueing-the-migration-that-stalls-everything-measured).

</details>

### DB-02 How do you roll back a database migration?

`SRE, Backend · senior · recovery`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** The difference between code and data rollback.

**Strong spoken answer.** You design so you rarely need to. With expand and contract the schema stays
compatible with the previous version during a release, so rolling back the code needs no schema change.
After contract, the old code cannot run (in a lab every statement of the old version failed once the old
column was dropped), and a down migration cannot bring back data written since or dropped. So: never
contract in the same release, roll forward with a new migration, keep migrations small, and treat backups
and point-in-time recovery as the real data rollback, with a tested restore time. PostgreSQL's
transactional DDL helps for failures during the migration: in the lab, a migration that failed halfway
left no table and no column behind; MySQL commits most DDL implicitly, so the same failure can leave a
half-applied schema.

**Follow-up chain.**

1. *Then why do tools have down migrations?* Development and the expand phase; dangerous after data moved.
2. *What about a bad backfill?* Make backfills idempotent and keep the old column until verified.

**Weak answer and red flags.** "Run the down migration." "Restore last night's backup" (without the data
loss and restore time).

**Chapter:** [E11](../05-iac-cicd-gitops/11-database-migrations.md#renaming-a-column-with-zero-downtime-expand-and-contract-measured).

</details>

### DB-03 After a deploy, the database started refusing connections and latency went through the roof. Walk me through it.

`SRE, Backend, Platform · senior · connections`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Connection storms, `max_connections` and where to queue.

**Strong spoken answer.** A deploy often runs old and new instances side by side, and every instance opens its own
pool, so connections can briefly double; new processes also connect all at once. PostgreSQL refuses connections past
`max_connections`, and ordinary roles a little earlier, because the last `superuser_reserved_connections` slots are
kept for superusers: in a lab, the first client beyond the limit got "remaining connection slots are reserved for roles with
the SUPERUSER attribute". Meanwhile the connections that did get in all compete for CPU and locks, so latency rises.
First I'd look at `pg_stat_activity` by application, user and state (`idle in transaction` included). The fixes:
cap per-instance pools so instances x pool size fits, stagger deploys, and put a pooler such as PgBouncer in
transaction mode between them, so extra clients wait in the pooler instead of being refused: in the lab it served 400
clients over 20 server connections with no failures. Raising `max_connections` is the last resort, since each
connection is a process with its own memory, about 1.20 to 1.21 MiB even idle in the lab.

**Follow-up chain.**

1. *Why do new connections hurt so much?* Each is a new process with authentication and catalog setup: a new
   connection per transaction cut throughput from 95078 to 96710 to 1541 to 1554 a second in the lab.
2. *What about connection leaks?* Idle connections from a leaking pool fill the slots; alert on idle counts.

**Weak answer and red flags.** "Set `max_connections` to 5000."

**Chapter:** [G16](../07-observability-sre/16-database-reliability.md#max_connections-and-a-pooler-in-front-measured).

</details>

### DB-04 Why would a smaller connection pool make the database faster?

`SRE, Backend · senior · connections`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Contention past the hardware's parallelism.

**Strong spoken answer.** A database can only do as much work at once as it has CPUs and disks to do it; beyond that,
more active connections add context switching, lock waits and cache pressure, not work. With a small pool, the extra
requests queue in the pool, outside the database, and the work inside runs efficiently. In a lab with 200 clients on a
4-CPU database running a script where every transaction updates one of 20 hot rows, the best pool (a pool of 16) gave
8698 to 8823 transactions a second, 128 connections 2972 to 2995 and 200 direct connections 1958 to 2225, with the CPUs saturated in
those last two. The PostgreSQL wiki and HikariCP both start from `(cores x 2) + effective spindles` and say to test
around it. Check the pooler too: in the same lab one PgBouncer process ran at a full core and flattened the curve,
so the pools ran on four processes.

**Follow-up chain.**

1. *Then why do people make pools large?* To avoid waiting in the pool, which looks like slowness in the app, while
   the real effect is a slower database.
2. *When does a larger pool help?* When connections wait on I/O or the network, not on CPU or locks.

**Weak answer and red flags.** "One connection per user request." "The more the better."

**Chapter:** [G16](../07-observability-sre/16-database-reliability.md#pool-size-against-throughput-measured).

</details>

### DB-05 Transaction pooling broke our application after we added PgBouncer. Why?

`Backend, SRE · senior · pooling`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Session state against transaction pooling.

**Strong spoken answer.** In transaction mode a client gets a server connection only for the length of a transaction,
and the next transaction may run on another one. Anything that relies on the session breaks: a `SET search_path` or
`SET statement_timeout` made once per connection applies to whichever server connection ran it, so it is lost for
this client and leaks to others; `LISTEN`, SQL `PREPARE`, session-level advisory locks, `WITH HOLD` cursors and
temporary tables that outlive a transaction are listed as never supported in transaction mode in PgBouncer's
documentation. Fixes: `SET LOCAL` inside transactions or settings on the role or database, transaction-level
advisory locks, protocol-level prepared statements (tracked by PgBouncer, `max_prepared_statements`, default 200), and a session-mode pool or
direct connection for the few clients that need sessions: listeners, migration tools, admin sessions.

**Follow-up chain.**

1. *How would you find it?* Errors such as a prepared statement that does not exist, settings that apply randomly, or
   advisory locks that do not exclude anything.
2. *Statement mode?* No multi-statement transactions at all; rarely what you want.

**Weak answer and red flags.** "PgBouncer is transparent to applications."

**Chapter:** [G16](../07-observability-sre/16-database-reliability.md#transaction-pooling-and-what-it-breaks-documentation).

</details>

### DB-06 How long does a PostgreSQL failover take, and what is it made of?

`SRE, DBA · senior · failover`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Decomposing failover time instead of quoting a number.

**Strong spoken answer.** Detection, decision, promotion and clients finding the new primary. With Patroni, a
planned switchover hands over the leader lock, and in a lab there were 1462 to 1475 ms with no primary. In an unplanned
failover nobody releases the lock, so the others wait for its lease to expire (`ttl`, 30 s by default): the new
primary appeared 25.3 to 29.3 s after a kill and 24.7 to 31.4 s after an isolation. What differs is the time with no
primary: about the whole wait after a crash (25162 to 29091 ms), but only 5384 to 5790 to 7326 to 7397 ms after an isolation, because the
isolated primary goes on serving until it demotes itself. On top come clients:
a multi-host connection string with `target_session_attrs=read-write` reconnected on its own, a proxy or DNS adds its
own delay, and pools holding connections to the old primary must drop them. Shorter `ttl` means faster failover and
more false failovers when the store or network hiccups.

**Follow-up chain.**

1. *Why not a 5-second ttl?* Patroni's rule `loop_wait + 2 x retry_timeout <= ttl` and store latency; a primary would
   demote on brief store trouble.
2. *What does the application see?* Errors or hung commits for the gap; idempotent retries with backoff (G14).

**Weak answer and red flags.** "Failover is automatic and instant."

**Chapter:** [G16](../07-observability-sre/16-database-reliability.md#failover-with-patroni-the-leader-lock-as-a-fence-measured).

</details>

### DB-07 Is it safe to run Patroni with asynchronous replication?

`SRE, DBA, Architect · staff · failover`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Separating split brain (prevented) from data loss (not prevented).

**Strong spoken answer.** Safe from split brain, not from losing acknowledged writes. Patroni's lease means two
primaries do not run at once: in a lab I isolated the primary in three ways and never saw two. But an isolated
primary acknowledges writes from clients that can still reach it until it demotes, 17.3 to 20.2 seconds in the lab, and
if it is cut off from its replicas none of those reach them: 839 to 981 acknowledged writes from each of two clients
were missing on the new primary. Patroni's documentation describes asynchronous mode as allowed to lose some committed
transactions to stay available. With `synchronous_mode`, the same partition lost nothing, because the isolated
primary's commits waited for its unreachable synchronous standby; the client's commit hung instead, so it needs a
timeout. So: async for data where a few seconds of loss is
acceptable, `synchronous_mode` (plus `synchronous_mode_strict` if writes must stop rather than go unreplicated) where
it is not, and idempotency keys either way.

**Follow-up chain.**

1. *What does `synchronous_mode` cost?* Commit latency (G15 measured it) and, with strict mode, write availability
   when no synchronous standby is up.
2. *Can a shorter `retry_timeout` fix it?* It narrows the window; it does not close it.

**Weak answer and red flags.** "Patroni prevents split brain, so no data can be lost."

**Chapter:** [G16](../07-observability-sre/16-database-reliability.md#failover-with-patroni-the-leader-lock-as-a-fence-measured).

</details>

### DB-08 Why does Patroni need etcd (or Consul, or ZooKeeper)? Couldn't the nodes just agree among themselves?

`SRE, DBA, Platform · staff · consensus`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Consensus, quorum and why fencing needs an outside referee.

**Strong spoken answer.** Two database nodes cannot tell "the other is down" from "I am cut off"; each would promote
itself and you get split brain. A consensus store with an odd number of members gives a single answer to "who holds
the leader lock": only a majority can grant or renew it, and the lock is a lease that expires. Patroni runs PostgreSQL
as primary only while its node holds that lock, and demotes it otherwise: in a lab, a primary cut off from etcd
stopped accepting writes before another node started. The cost: the store's availability is now the database's,
since a primary that loses the store demotes even if it is healthy, so the store needs three or five members near the
database nodes; Patroni's failsafe mode can keep a primary running through a store outage if it can reach every
other member. Alternatives include the Kubernetes API as the store, or a managed service doing the same internally.

**Follow-up chain.**

1. *Why an odd number of members?* A majority must survive a partition: 3 tolerate one failure, 5 tolerate two.
2. *What if Patroni itself hangs?* The watchdog resets the machine so PostgreSQL cannot outlive the lease.

**Weak answer and red flags.** "Two nodes with a heartbeat are enough."

**Chapter:** [G16](../07-observability-sre/16-database-reliability.md#failover-with-patroni-the-leader-lock-as-a-fence-measured).

</details>

### DB-09 Upgrade PostgreSQL across major versions with minimal downtime. Walk through it.

`SRE, Platform, Database · senior · Upgrades`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Logical replication upgrades and their traps.

**Strong spoken answer.** Build the new version beside the old: create the schema on the new side (logical
replication does not copy DDL), publish the tables on the old side (`wal_level=logical`), subscribe from the new one
and let it copy and stream changes while the application keeps writing. Test against it. At the switchover, stop
writes, wait until the subscriber has everything (compare LSNs or counts), disable the subscription, advance every
sequence past its highest value (sequences are not replicated), and move the application. In a lab from 16 to 18 with
50 writes a second, the new side caught up within a fraction of a second after writes stopped, no row was lost, and
the first insert failed on a duplicate key until the sequence was set. RDS Blue/Green Deployments automate this for
PostgreSQL in some cases, freeze DDL and DCL, and bump sequences during switchover.

**Follow-up chain.**

1. *What blocks it?* Schema changes during replication; tables without a replica identity for updates and deletes
   (practice; see the PostgreSQL restrictions).
2. *Rollback?* Keep the old side; reverse replication or switch back before new writes diverge.

**Weak answer and red flags.** "pg_dump and restore over the weekend" for a large busy database. Forgetting sequences.

**Chapter:** [D9](../04-cloud/09-rds-aurora.md#major-version-upgrades-in-place-or-bluegreen-documentation-measured-analogue).

</details>

### DB-10 Two Regions replicate to each other and both accept writes. What happens when both update the same row?

`SRE, DBRE · senior · multi-region`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Conflict resolution, and what each rule loses.

**Strong spoken answer.** Something is lost or the copies diverge, depending on the rule. In a lab with PostgreSQL 18
bidirectional logical replication (`origin = none`), each side applied the other's update over its own local
change. The values swapped and stayed different. PostgreSQL counted `update_origin_differs`, which needs
`track_commit_timestamp`, and its documentation says the remote update is always applied. Last writer wins, as in
DynamoDB's default global tables, converges but silently drops the earlier write. To avoid conflicts: give each key
one writer (a home Region), use commutative events rather than overwrites, or coordinate synchronously and pay a
cross-Region round trip per write.

**Follow-up chain.**

1. *How do you detect divergence?* Conflict counters, apply errors, and reconciliation jobs comparing Regions.
2. *Unique keys inserted in both?* `insert_exists` stops replication until resolved by hand.

**Weak answer and red flags.** "The database handles it." "Last writer wins is fine for balances."

**Chapter:** [K2](../11-system-design/02-multi-region-active-active.md#deep-dive-1-the-same-row-written-in-two-regions-measured).

</details>

### DB-11 You must fill a new column on a 2-billion-row table that takes live writes and has replicas. How?

`SRE, DBRE · senior · migrations`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Locks, WAL and replica lag during a backfill.

**Strong spoken answer.** In committed batches, throttled on replica lag, idempotent and restartable. A single UPDATE
holds a row lock on every row it touches until it commits: in a lab on 2 million rows, live updates of the same table
waited up to 3.4 seconds during a 4-second backfill, and a slow replica fell about 380 MB behind. Batches committed in a
procedure cut the writers' p99 to under 20 ms, but the replica still fell 371-379 MB behind, because batching does not
reduce WAL. Pausing while `pg_stat_replication` showed more than 4 MB of lag kept the replica within about 17 MB, at
four times the duration. At 2 billion rows that is hours, so plan throughput, alert on lag, and vacuum afterwards.

**Follow-up chain.**

1. *Why did lag exceed the 4 MB threshold?* The check runs after each batch, which writes several MB of WAL first.
2. *Restart safety?* Update only unfilled rows (`where b is null`), so a restart skips finished work.

**Weak answer and red flags.** "Run one UPDATE at night." "Batching solves replica lag."

**Chapter:** [K7](../11-system-design/07-zero-downtime-migration.md#deep-dive-1-backfilling-a-live-table-measured).

</details>
