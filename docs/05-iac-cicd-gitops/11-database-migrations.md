# E11 Database migrations in pipelines

**Reading time:** 45 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
**Prerequisites:** [E10](10-trunk-based-release-safety.md) (rollouts, rollback and roll-forward),
[E8](08-gitops-argocd-flux.md) (PreSync hooks), basic SQL. Database reliability as a whole (replication,
backups, failover) is in G and D.

**Progress**

- [ ] I can say which schema changes lock a table, for how long, and why a waiting migration can stall the whole application
- [ ] I can tell a metadata-only change from one that rewrites the table, and use NOT VALID, VALIDATE and CONCURRENTLY
- [ ] I can rename a column with zero downtime using expand and contract while two app versions run
- [ ] I can order migrations with deploys in a pipeline, and say what a rollback cannot undo
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Code rolls back in seconds; data does not. Every deploy that changes a schema runs, for a while, with old
and new application versions side by side, against one database that cannot be versioned like an image.
Schema changes are also where "it worked in staging" fails in production: a table with millions of rows,
a long-running report, and an `ALTER TABLE` that waits for a lock and, while it waits, blocks everyone
else. The interview questions are precise: "how do you rename a column with zero downtime?", "what makes
a migration lock a table?", "how do you roll back a migration?". The lab answers them on PostgreSQL with
two million rows.

## Mental model

```text
 lock        most ALTER TABLE forms need ACCESS EXCLUSIVE: no reads, no writes while held, and while WAITING
             for it, later queries on the table queue behind the waiter. Guard with lock_timeout and retry
 work        metadata-only (instant) | scan (validate, NOT NULL) | rewrite (new file: volatile default, type change)
             split: add NOT VALID (instant) then VALIDATE (weaker lock); CREATE INDEX CONCURRENTLY
 versions    deploy N+1 must run on schema N and N+1; schema N+1 must serve app N  (expand and contract)
 expand      add (new column, table, index), keep old working, sync (trigger or dual write), backfill in batches
 migrate     move reads, then writes, to the new shape; run both app versions
 contract    remove the old shape only when no running or rollback-able version needs it
 rollback    code: redeploy N; schema: only while still expanded; data written meanwhile stays
```

## How it actually works

### The lab

The lab script ([lab page](../labs/gitops.md), `run-e11.sh` in `labs/13-gitops-argocd`) runs PostgreSQL
18.7 in Docker with an `orders` table of 2,000,000 rows (about 142 MB with its primary-key index), and
drives it with `psql` sessions: a long transaction, a migration, and "application" sessions issuing timed
queries in parallel. Figures are from runs 5 and 6 of the script, which passed 5 of 5 checks each. Run 1
passed with a single reading session; runs 2 and 3 passed with three; a review then found that the sync
trigger handled only inserts and that the backfill loop ran a hidden full count per batch, and added
controls (who blocks whom, reads after the timeout, locks of foreign keys and `DROP COLUMN`, PostgreSQL
18's `NOT NULL ... NOT VALID`, WAL and dead tuples during the backfill, the app running during the expand
step); run 4 failed on a script bug; the lab page lists the runs.

### Lock queueing: the migration that stalls everything (measured)

Session A opened a transaction, read one row and stayed active for 12 s (a report, a slow batch job).
One second later the migration ran `ALTER TABLE orders ADD COLUMN note_plain text`, a change that is
instant once it has its lock. A second later three application sessions started reading single rows by
primary key. A snapshot 0.6 s later recorded each session's wait and, with `pg_blocking_pids()`, who it
was waiting for.

| Case | Result (runs 5 and 6) |
|---|---|
| No guard | the `ALTER` waited 10,907 to 10,979 ms for A; the snapshot showed the `ALTER` waiting on `Lock/relation` **blocked by A**, and all three reads waiting on `Lock/relation` **blocked by the `ALTER`**; each session's first read took up to 9,787 to 9,849 ms |
| `SET lock_timeout = '2s'` before the `ALTER` | the same queue formed; the `ALTER` failed after 2 s with `ERROR: canceling statement due to lock timeout`; the queued reads then completed (slowest 855 to 977 ms, the rest of the `ALTER`'s 2 s wait); later reads took at most 0.4 to 0.9 ms although A was still open |

This is the most common way a "fast" migration causes an outage. `ADD COLUMN` needs an ACCESS EXCLUSIVE
lock, which conflicts with every mode, including the ACCESS SHARE of a plain `SELECT`. It cannot get it
while A holds ACCESS SHARE, so it waits, and the reads that arrive after it wait behind it: the reads were
blocked by the `ALTER`, not by A, and once the `ALTER` was gone they ran in about a millisecond with A still
open. (The PostgreSQL docs give the conflict rules; the queueing is what the lab measured.)

What the guard does and does not do:

- `lock_timeout` caps the stall at about its own value; it does not remove it. Every retry stalls the
  table's traffic again for up to that long, so keep it short (a few seconds) and retry with backoff and
  jitter, ideally when long transactions are gone.
- It applies to each lock acquisition separately (client settings docs), so a statement that locks
  several relations (a foreign key, a partitioned table) can wait several times the limit.
- Inside a multi-statement migration transaction, locks already taken are held until commit: an
  `ADD COLUMN` followed by an `UPDATE` in the same transaction holds ACCESS EXCLUSIVE for the whole
  `UPDATE`. Keep DDL transactions short and separate from data changes.
- Remove the blockers too. A was *active*, so `statement_timeout` or `transaction_timeout` would have ended
  it; `idle_in_transaction_session_timeout` ends sessions that sit *idle* inside a transaction (a forgotten
  `BEGIN`). Monitor transaction age before migrating.

### Which changes rewrite the table (measured)

Each statement ran on the 2,000,000-row table. "Rewritten" means the table's file node changed
(`pg_relation_filenode`), i.e. PostgreSQL copied every row; the primary-key index's file node was checked
too. "Scans" is inferred from the time taken.

| Statement | Time (runs 5 and 6) | Table |
|---|---|---|
| `ADD COLUMN flag int DEFAULT 0` (constant default) | 1.9 ms | same file |
| `ADD COLUMN flag2 int NOT NULL DEFAULT 0` | 1.9 to 2.0 ms | same file |
| `ADD COLUMN seen timestamptz DEFAULT now()` (stable) | 1.8 to 2.0 ms | same file |
| `ADD COLUMN created timestamptz DEFAULT clock_timestamp()` (volatile) | 1,080 to 1,081 ms | **rewritten**, primary-key index rebuilt |
| `ALTER COLUMN amount TYPE bigint` | 1,288 to 1,322 ms | **rewritten**, primary-key index rebuilt |
| `ADD CONSTRAINT amount_pos CHECK (amount >= 0)` | 109 to 110 ms | same file (scans) |
| `ADD CONSTRAINT ... CHECK (amount < 10000) NOT VALID` | 0.9 to 1.9 ms | same file |
| `VALIDATE CONSTRAINT` | 65 to 66 ms | same file (scans) |
| `ALTER COLUMN customer SET NOT NULL` (no proof) | 70 to 72 ms | same file (scans) |
| PostgreSQL 18: `ADD CONSTRAINT ... NOT NULL customer NOT VALID`, then `VALIDATE` | 0.8 to 2.1 ms, then 72 to 74 ms; the column was then `NOT NULL` | same file |
| Before 18: `CHECK (customer IS NOT NULL) NOT VALID`, `VALIDATE`, then `SET NOT NULL` | `SET NOT NULL` 1.8 to 1.9 ms (no scan) | same file |

| Lock each statement asked for (read from `pg_locks` while it queued) | |
|---|---|
| `ADD COLUMN`, `ADD CONSTRAINT ... NOT VALID`, `DROP COLUMN` | `AccessExclusiveLock` |
| `VALIDATE CONSTRAINT` | `ShareUpdateExclusiveLock` |
| `ALTER TABLE refunds ADD CONSTRAINT ... FOREIGN KEY (order_id) REFERENCES orders (id) NOT VALID` | `ShareRowExclusiveLock` on **both** `refunds` (held) and `orders` (waiting) |

The ALTER TABLE reference for PostgreSQL 18 explains each row. A non-volatile default (a constant, or a
stable function like `now()`, evaluated once) is stored in the catalogue, so adding the column touches no
rows, `NOT NULL` included; a volatile default such as `clock_timestamp()` must be computed per row, so the
table and its indexes are rewritten under ACCESS EXCLUSIVE, here for about a second, on a large table for
minutes. A type change rewrites unless the old type is binary coercible to the new one (`int` to `bigint`
is not; `varchar(n)` to `text` is), and even then indexes may be rebuilt. Adding a constraint checks every
row while holding the lock; `NOT VALID` skips existing rows (new rows are still checked) and `VALIDATE
CONSTRAINT` checks them later under SHARE UPDATE EXCLUSIVE, which does not conflict with reads or writes
(per the lock conflict table; it does conflict with itself, `VACUUM` and other DDL). PostgreSQL 18 allows
`NOT VALID` for not-null constraints directly; before 18, a validated `CHECK (col IS NOT NULL)` lets
`SET NOT NULL` skip its scan. A foreign key locks both tables: writes to the referenced `orders` are
blocked while it is added, even with `NOT VALID`, so it needs `lock_timeout` like any DDL, and the
referencing column needs its own index. `DROP COLUMN` is metadata-only (2.1 to 2.2 ms in section 4) but
still takes ACCESS EXCLUSIVE, and the space is reclaimed only as rows are rewritten.

Other engines (documentation): MySQL 8.4 adds columns with `ALGORITHM=INSTANT` by default, but even an
instant change needs a brief exclusive metadata lock, so the same queueing behind a long transaction
applies there. Tools exist for what the engine cannot do online: gh-ost (MySQL; a ghost table fed from the
binary log, then a cut-over), pt-online-schema-change (MySQL, triggers), pg_repack and pg-osc
(PostgreSQL, shadow tables), and pgroll (PostgreSQL; expand and contract in place, with each app version
served its own schema through views).

### Indexes: CREATE INDEX versus CONCURRENTLY (measured)

A writer inserted a row every 0.1 s while each index was built on `customer`.

| Build | Result (runs 5 and 6) |
|---|---|
| `CREATE INDEX` | 1,075 to 1,089 ms; slowest concurrent insert **994 to 1,045 ms** (blocked for most of the build), median 1.5 to 1.6 ms |
| `CREATE INDEX CONCURRENTLY` | 1,297 to 1,394 ms; slowest concurrent insert 4 ms, median 1.5 to 2.0 ms |
| `CREATE INDEX CONCURRENTLY` inside `BEGIN` | `ERROR: CREATE INDEX CONCURRENTLY cannot run inside a transaction block` |
| `CREATE UNIQUE INDEX CONCURRENTLY` on duplicate values | `ERROR: could not create unique index "orders_customer_uq"`; the index was left behind with `indisvalid = false` and `indisready = false` |

A plain build takes a SHARE lock, which allows reads but blocks writes for the whole build. `CONCURRENTLY`
scans the table twice and waits for transactions that could use the index (the docs add: after the second
scan it waits for every transaction whose snapshot is older, on any table, so one long transaction
anywhere stalls it). It is slower, and it cannot run in a transaction block; most migration tools wrap
each migration in a transaction, so a concurrent build needs the tool's "no transaction" option. A failed
build leaves an invalid index behind. This one failed before it was ready (`indisready = false`), so it
was not even maintained; one that fails after becoming ready is ignored by queries but still updated on
every write (documentation). Drop it and build again, or `REINDEX INDEX CONCURRENTLY`; `CREATE INDEX
CONCURRENTLY IF NOT EXISTS` would just skip it. A `lock_timeout` or `statement_timeout` that cancels the
build leaves the same invalid index, so size timeouts for concurrent builds separately.

### Renaming a column with zero downtime: expand and contract (measured)

App v1 reads and writes `customer`; app v2 reads and writes `customer_name`. Each "app" was a session
doing, per request, an insert, an update of that row and a read; section 4 started from a clean table
(the columns, constraints and indexes from earlier sections dropped and the table rewritten) with an
index on `customer`.

| Step | Result (runs 5 and 6) |
|---|---|
| a) `RENAME COLUMN customer TO customer_name` while v1 runs | v1 failed 54 to 60 of its 120 statements: `ERROR: column "customer" of relation "orders" does not exist` |
| b) Expand, with v1 running throughout (150 requests): `ADD COLUMN customer_name`, a trigger that copies whichever column was inserted or changed, a backfill in 41 id ranges of 50,000, then an index `CONCURRENTLY`, all with `lock_timeout = '2s'` | 0 expand errors and **0 v1 errors** in 450 statements; backfill 27 to 28 s; WAL written 921 MB; dead tuples about 2.00 million; table 173 MB before, 404 MB after; no rows left empty |
| v1 and v2 running together on the expanded schema | **0 errors** each in 120 statements; 40 v2 updates visible in `customer`, 40 v1 updates visible in `customer_name`, 0 rows where the two differed |
| c) Contract: drop the trigger and `customer` (`DROP COLUMN` 2.1 to 2.2 ms); then v1 again, as a rollback would run it | all 120 statements failed |

A rename is a single, instant statement, and that is the problem: every running instance of the old code
breaks at once, and during a rolling deploy old instances are always running. Expand and contract
(Danilo Sato's "parallel change" on martinfowler.com: expand, migrate, contract) makes each step
compatible with both versions:

1. **Expand** (migration, before the deploy): add the new column; keep both in step for inserts *and*
   updates (a trigger, as in the lab, or the application writing both); backfill existing rows in small
   batches by key range, each its own transaction. The expand DDL takes locks too (`ADD COLUMN` ACCESS
   EXCLUSIVE, `CREATE TRIGGER` SHARE ROW EXCLUSIVE per the docs), so it runs with `lock_timeout`; in the
   lab v1 kept running through it without an error.
2. **Migrate** (deploys): ship code that reads the new column and writes both; then code that only uses
   the new column. Both app versions work at every point, so the rollout and its rollback are safe.
3. **Contract** (migration, after no running or rollback-able version needs the old column): drop the
   trigger and the old column, typically a release or more later. First deploy code that no longer
   references the old column at all: ORMs that cache column lists (Rails' `ignored_columns` exists for
   this) and `SELECT *` with server-side prepared statements can fail after a drop.

The backfill numbers are the cost people forget: rewriting 2 M rows through the trigger produced 921 MB of
WAL and about two million dead tuples, and the table grew from 173 MB to 404 MB. On a real system that
WAL becomes replication lag on every standby, and the dead tuples are bloat until vacuum catches up, so
backfills are throttled by replica lag, idempotent, restartable, and followed by vacuum. Run them as data
jobs, separate from the versioned DDL migration.

Step c) is the rollback limit made concrete: after contract, the old code cannot run, so "roll back the
deploy" is no longer possible without first re-expanding the schema, and the data written meanwhile was
never in the old column. This is also why "down migrations" are rarely used in production: one that drops
a new column deletes data written since, and one that restores a dropped column cannot restore its
contents. Roll forward with a new migration instead. Blue/green deployments with a shared database do not
change any of this: both colours run against one schema, so the schema change is still expand and
contract.

### Transactional DDL and ordering migrations in a pipeline (measured, then documentation)

| Test | Result (runs 5 and 6) |
|---|---|
| One transaction: `CREATE TABLE audit_log`, `ALTER TABLE orders ADD COLUMN migrated`, then an error | `ERROR: division by zero`; afterwards no `audit_log` table and no `migrated` column |

PostgreSQL's DDL is transactional, so a migration that fails halfway leaves nothing behind. MySQL commits
before executing most DDL (its implicit-commit page); since 8.0 a single DDL statement is atomic, but a
multi-statement migration that fails can leave the schema half-changed and the tool's history out of step.
Migration tools keep a schema history table and apply versioned scripts in order: Flyway by default
refuses to apply a migration older than the latest one applied; Liquibase tracks each changeset and runs
any that have not run yet, in changelog order; Atlas can lint migrations for destructive changes and
locks. The tools also lock their history table while migrating, which serialises concurrent runs.

Where the step runs in a pipeline:

- **Before the rollout**, as its own job or a GitOps PreSync hook (E8): the expand migration must be
  compatible with the currently running version, because that version keeps serving while the new one
  rolls out (and after a rollback).
- **Never from every application replica at start-up:** many replicas waiting on the tool's lock,
  start-up blocked on a table lock, and no clear owner when it fails.
- **Contract migrations later,** gated on "no version older than N is deployed or may be rolled back to".
- **Guards in every migration session:** `lock_timeout` (a few seconds) with retries, a `statement_timeout`
  sized per statement (not one that cancels a long concurrent build), short DDL transactions, batched
  backfills as separate jobs, and `CONCURRENTLY` for indexes.

Replication adds two constraints (documentation): an ACCESS EXCLUSIVE lock is replayed on physical
standbys, where it conflicts with queries running there; and logical replication does not replicate DDL,
so the subscriber's schema must be changed first (expand on the subscriber, then the publisher), which
also matters for change-data-capture pipelines. Enum types can gain values (`ALTER TYPE ... ADD VALUE`) but
not lose them, so removing an enum value is an expand-and-contract onto a new type or a lookup table.

## Hands-on

```bash
bash labs/13-gitops-argocd/run-e11.sh          # about 4 minutes; needs Docker
KEEP=1 bash labs/13-gitops-argocd/run-e11.sh   # keep the e11-pg container (psql -U lab -d lab)
```

SQL the lab ran (simplified):

```sql
BEGIN; SELECT amount FROM orders WHERE id = 1; SELECT pg_sleep(12); COMMIT;      -- session A
SET lock_timeout = '2s'; ALTER TABLE orders ADD COLUMN note_guarded text;        -- the migration
SELECT wait_event_type, wait_event, pg_blocking_pids(pid), query FROM pg_stat_activity WHERE state = 'active';
SELECT l.relation::regclass, l.mode, l.granted FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE a.query LIKE 'ALTER%';
SELECT pg_relation_filenode('orders'), pg_relation_filenode('orders_pkey');      -- change on a rewrite
ALTER TABLE orders ADD CONSTRAINT c CHECK (amount >= 0) NOT VALID; ALTER TABLE orders VALIDATE CONSTRAINT c;
ALTER TABLE orders ADD CONSTRAINT nn NOT NULL customer NOT VALID;                -- PostgreSQL 18
CREATE INDEX CONCURRENTLY orders_customer_b ON orders (customer);
SELECT indexrelid::regclass, indisvalid, indisready FROM pg_index WHERE NOT indisvalid;
UPDATE orders SET customer_name = customer WHERE id BETWEEN 1 AND 50000 AND customer_name IS NULL;  -- one batch
SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), :start), n_dead_tup FROM pg_stat_user_tables WHERE relname = 'orders';
```

Break-it exercises (predict first):

1. Run the `ALTER` with `lock_timeout` but keep session A open for 60 s. Write the retry loop, and work out
   how much stall each attempt causes.
2. Backfill all 2 M rows in one `UPDATE` while v1 runs. Compare WAL, dead tuples and the longest v1 wait
   with the batched run.
3. Change `amount` from `int` to `numeric(12,2)`. Rewrite or not? How would you do it online?
4. Add the foreign key from `refunds` with `NOT VALID` while a writer inserts into `orders`. How long are
   the inserts blocked, and what does `VALIDATE` lock?
5. Drop `customer` before v2 has rolled out everywhere. Which requests fail?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| A "trivial" migration took the site down | ALTER waited for ACCESS EXCLUSIVE behind a long transaction; queries on the table queued behind it | `pg_stat_activity`: many `Lock/relation` waits; `pg_blocking_pids` points at the ALTER, which points at an old transaction | `lock_timeout` and retry; end long transactions (`statement_timeout`, `transaction_timeout`, `idle_in_transaction_session_timeout`) |
| Every migration retry causes a blip | Each attempt queues traffic for up to `lock_timeout` | Latency spikes at each retry | Shorter timeout, backoff with jitter, wait for the blocker to finish |
| A migration ran for minutes under a full lock | Rewrite: volatile default, type change; or a full-table constraint check | `pg_relation_filenode` changes; long ACCESS EXCLUSIVE | Constant default then backfill; NOT VALID then VALIDATE; new column plus expand and contract |
| Writes to a parent table blocked while adding a child's foreign key | ADD FOREIGN KEY takes SHARE ROW EXCLUSIVE on both tables | Waiting locks on the referenced table | `NOT VALID` with `lock_timeout`, then `VALIDATE`; index the referencing column |
| Writes blocked during an index build | Plain `CREATE INDEX` takes SHARE | Inserts waiting on `Lock/relation` | `CREATE INDEX CONCURRENTLY` with the tool's no-transaction mode |
| A concurrent index build never finishes | It waits for every older transaction, on any table | The build in `pg_stat_activity`, waiting on a virtual transaction | End the long transaction |
| Queries slow, an unused index exists | A failed concurrent build left an INVALID index | `pg_index.indisvalid = false` | Drop and rebuild, or `REINDEX INDEX CONCURRENTLY` |
| Errors right after a rename or drop | Old code still running (rolling deploy, rollback), or cached column lists | `column ... does not exist`; `cached plan must not change result type` | Expand and contract; stop referencing the column before dropping it |
| Rollback failed after a migration | The contract step already removed what the old code needs | Old version errors on the schema | Re-expand or roll forward; never contract in the same release |
| Replication lag and table bloat during a backfill | Every updated row writes WAL and leaves a dead tuple | Lag metrics; `n_dead_tup`; table size | Small key-range batches throttled on lag; vacuum after |
| Half-applied schema after a failed migration (MySQL) | DDL commits implicitly | Tool history and real schema disagree | Small single-statement migrations; repair the history explicitly |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Expand and contract | Zero downtime; safe rollback during the expanded phase | Several deploys per change; temporary sync code or triggers |
| Trigger sync | Old code needs no change | Write overhead; hidden logic in the database; must cover updates |
| Application dual writes | Explicit, testable | Both versions must handle it; consistency edge cases |
| Migrations as a pipeline step before rollout | One owner, ordered, visible | Pipeline needs database access |
| Migrations at app start-up | Simple | Replicas serialised on the tool's lock; start-up blocked by table locks |
| Online schema tools (gh-ost, pg-osc, pgroll) | Big changes without long locks | Operational complexity; cut-over, trigger or replication caveats |
| Down migrations | Feel like a safety net | Lose data written since; rarely safe in production |

## Production concerns

- **Every migration session** sets `lock_timeout` (seconds) and a suitable `statement_timeout`, retries
  with backoff, keeps DDL transactions short, and is reviewed for its lock level and whether it rewrites;
  lint migrations in CI (Atlas, Squawk and similar linters flag dangerous operations).
- **Long transactions** are found and ended before a migration (monitor transaction age; set
  `idle_in_transaction_session_timeout` and `transaction_timeout` for application roles).
- **Backfills** run as separate jobs in key-range batches, throttled by replication lag and load,
  idempotent and restartable, followed by vacuum.
- **Ordering:** expand before deploy, contract a release or more after, each gated in the pipeline; GitOps
  PreSync hooks or a migration job, never every replica at start-up.
- **Test on production-sized data** (a restored, anonymised snapshot): record each migration's duration
  and lock mode, and fail CI on migrations without timeouts.
- **Backups and point-in-time recovery** are the real rollback for data (G, D); know the restore time.

## Common misconceptions

- **"Adding a column is instant, so it is safe."** It is instant once it has its lock; waiting for the
  lock stalled every later query on the table for seconds.
- **"lock_timeout prevents the stall."** It caps it: queued reads still waited until the `ALTER` gave up.
- **"Defaults are free."** Constant and `NOT NULL` defaults were metadata changes; `clock_timestamp()`
  rewrote the table.
- **"Adding a constraint is quick."** Without `NOT VALID` it scans every row under the strongest lock.
- **"CREATE INDEX locks the whole table."** It blocked writes; reads continue. `CONCURRENTLY` blocked
  neither.
- **"A trigger keeps the columns in sync."** Only if it handles updates as well as inserts.
- **"We can just roll back the migration."** After contract, the old code failed on every statement, and
  dropped data does not come back.

## Interview section

### Say it out loud (about 60 seconds)

> Schema changes are dangerous less because of the work they do than because of the locks they wait for.
> In a lab, an instant ADD COLUMN waited behind a twelve-second transaction, and every read that arrived
> after it queued behind it; lock_timeout capped that at two seconds, so I always set it and retry. Some
> changes rewrite the table: a volatile default and an int-to-bigint change did, a constant default did
> not. Constraints go in NOT VALID and are validated later under a weaker lock, indexes are built
> CONCURRENTLY outside a transaction. Renames use expand and contract: add the new column, sync inserts
> and updates, backfill in batches, deploy code that uses it, and drop the old column only when no running
> or rollback-able version needs it. In the lab old and new app versions ran together with zero errors,
> while a direct rename broke the old one instantly. Code rolls back; data does not.

### Fundamental

**Q1. How do you rename a column with zero downtime?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Expand and contract, and why a direct rename fails.

**Strong answer.** Not with `RENAME COLUMN` while old code runs: in a lab, the running v1 failed every
statement that touched the column the moment it was renamed. Instead, expand: add the new column, keep the
two in step for inserts and updates (a trigger or dual writes), backfill in small key-range batches, all
with `lock_timeout` on the DDL. Deploy code that reads the new column and writes both, then code that only
uses the new one; both versions work throughout, so the rollout and its rollback are safe (in the lab v1
kept running through the expand step without an error, then v1 and v2 ran together with zero errors and
saw each other's inserts and updates). Contract later: drop the sync and the old column once no running or
rollback-able version needs it.

**Follow-ups.** *Why batches?* One huge UPDATE is one long transaction: locks, bloat and a burst of WAL;
even batched, the lab's 2 M-row backfill wrote 921 MB of WAL. *Why a release between expand and contract?*
Rollback: after contract the old code cannot run (all 120 statements failed in the lab).

</details>

**Q2. What makes a migration lock a table?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Lock levels, rewrites and lock queueing.

**Strong answer.** Two things: the lock it needs and how long it holds it. Most `ALTER TABLE` forms need
ACCESS EXCLUSIVE, which conflicts even with plain reads; `VALIDATE CONSTRAINT` and `CREATE INDEX
CONCURRENTLY` use weaker locks; a plain `CREATE INDEX` takes SHARE and blocks writes; a foreign key takes
SHARE ROW EXCLUSIVE on both tables. How long depends on whether it rewrites or scans: in a lab on 2 M rows,
a constant default took a couple of milliseconds, a volatile default and an int-to-bigint change rewrote
the table in about a second, adding a CHECK scanned it. The outage case is waiting: an `ALTER` queued
behind a long transaction made every later read on the table wait too. So: `lock_timeout` and retry, no
long transactions, NOT VALID then VALIDATE, CONCURRENTLY for indexes.

**Follow-ups.** *How do you see it happening?* `pg_stat_activity` wait events (`Lock/relation`),
`pg_blocking_pids()`, and `pg_locks` with `granted = false`. *MySQL?* Many changes are INSTANT or INPLACE
in 8.x, but they still need a metadata lock, so the same queueing applies; gh-ost for the rest.

</details>

### Senior

**Q3. How do you roll back a migration?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The difference between code and data rollback.

**Strong answer.** Mostly you do not; you design so you never need to. With expand and contract, the
schema stays compatible with the previous code version during the rollout, so rolling back the deploy is
safe without touching the schema. Once you contract, the old code cannot run (in a lab every statement of
the old version failed after the old column was dropped), and a "down migration" that re-adds the column
cannot restore the data written since. So: never contract in the same release, roll forward with a new
migration when something is wrong, keep migrations small, and treat backups and point-in-time recovery
as the data rollback, with a known restore time. PostgreSQL's transactional DDL at least means a migration
that fails halfway leaves nothing behind; in the lab a failing migration left no table and no column.

**Follow-ups.** *MySQL?* DDL commits implicitly, so a failed multi-step migration can be half-applied.
*Are down migrations useless?* Useful in development and for the expand phase; dangerous after data moved.

</details>

**Q4. Where should migrations run in a CI/CD pipeline?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Ordering, ownership and compatibility.

**Strong answer.** As a separate, ordered step before the rollout: a pipeline job or a GitOps PreSync hook
(E8), using a migration tool with a history table (Flyway, Liquibase, Atlas). The migration must be an
expand step compatible with the version currently running, because that version keeps serving during the
rollout and after any rollback. Not from every replica at start-up (replicas waiting on the tool's lock,
blocked start-ups, no owner). Each migration session sets `lock_timeout` and a suitable
`statement_timeout` and retries; index builds are `CONCURRENTLY` in a non-transactional migration;
backfills are separate, throttled jobs. Contract migrations are a later pipeline step, gated on the oldest
deployed or rollback-able version.

**Follow-ups.** *What if the PreSync migration fails?* The new version never rolls out; the migration must
be safe to rerun (E8 showed Argo CD retrying the hook). *How do you catch dangerous migrations?* Lint in CI
and test on production-sized data, recording each migration's duration and lock mode.

</details>

### Staff

**Q5. A team needs to change the type of a column on a 2-billion-row table that serves 20,000 requests a second. How do you plan it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Planning a large online change end to end.

**Strong answer.** A direct `ALTER COLUMN TYPE` rewrites the table and its indexes under ACCESS EXCLUSIVE.
In a lab, 2 M rows took about a second; scaled linearly, 2 B rows would be about twenty minutes of full
lock, far beyond any lock budget. So it becomes expand and contract. Add a new column of the new type
(instant with no or a constant default) and keep it in sync for inserts and updates. Backfill in
key-range batches throttled on replica lag and load; the lab's 2 M-row backfill alone wrote 921 MB of WAL.
Verify with counts and sample checksums, and build indexes `CONCURRENTLY`. Move reads behind a flag so
they can flip back, then move writes. Contract after the old code is gone and a rollback window has
passed. If the column is a primary key, every referencing foreign key and the sequence or identity change
too. Every DDL step has `lock_timeout` and retries. The alternatives are a shadow-table tool (pg-osc,
gh-ost on MySQL), pgroll's versioned schemas, or logical replication into a new table and a cut-over.
Plan for the disk the table needs to double, rehearse on a restored copy, and define the rollback point
for each phase.

**Follow-ups.** *How long will the backfill take?* Measure a batch on a production-sized copy and
multiply; throttle by lag. *What about foreign keys pointing at it?* Add the new ones `NOT VALID` with
`lock_timeout`, validate later.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Lock queueing (measured) | an instant `ADD COLUMN` waited 10,907 to 10,979 ms behind a 12 s transaction; three readers queued behind it (blocked by the ALTER); `lock_timeout = '2s'` capped the stall at about 2 s |
| `lock_timeout` (documentation) | per lock acquisition; locks taken earlier in the transaction stay held; active blockers need `statement_timeout` or `transaction_timeout`, idle ones `idle_in_transaction_session_timeout` |
| Lock levels (measured, documentation) | `ALTER TABLE` mostly ACCESS EXCLUSIVE (also `DROP COLUMN`); `VALIDATE` SHARE UPDATE EXCLUSIVE; foreign key SHARE ROW EXCLUSIVE on both tables; `CREATE INDEX` SHARE |
| Rewrites (measured, 2 M rows) | constant, `NOT NULL` and `now()` defaults: ms, no rewrite; `clock_timestamp()` default and `int` to `bigint`: about 1 s, table and index rewritten |
| Constraints (measured) | `NOT VALID` ms, `VALIDATE` later; PostgreSQL 18 `NOT NULL ... NOT VALID`; before 18, a validated CHECK lets `SET NOT NULL` skip its scan |
| Indexes (measured) | plain build blocked inserts up to 994 to 1,045 ms; concurrent 4 ms; not in a transaction; failure left `indisvalid = false` |
| Rename (measured) | direct rename broke v1; expand with v1 running: 0 errors; v1 and v2 together: 0 errors, inserts and updates synced; after contract v1 failed every statement |
| Backfill (measured) | 2 M rows in 41 batches: 27 to 28 s, 921 MB WAL, about 2 M dead tuples, table 173 MB to 404 MB |
| Pipeline | expand before deploy (job or PreSync hook), contract a release later, `lock_timeout` + retry, backfills as throttled jobs, lint in CI |

## Self-check

<details markdown="1"><summary>1. Why did primary-key reads wait for seconds when the migration only added a nullable column?</summary>

The `ALTER` needed ACCESS EXCLUSIVE and had to wait for the open transaction's ACCESS SHARE lock; the reads
that arrived after it queued behind the waiting `ALTER` (`pg_blocking_pids` named the `ALTER`). With
`lock_timeout` they still queued, but only until the `ALTER` gave up after 2 s; later reads were fast
although the transaction was still open.

</details>

<details markdown="1"><summary>2. Which of the lab's statements rewrote the table, and how could you tell?</summary>

The volatile default (`clock_timestamp()`) and the `int` to `bigint` type change: the table's and the
primary-key index's file nodes changed. The constant, `NOT NULL` and `now()` defaults, the constraints and
`SET NOT NULL` kept the same file (the constraint check and the unproven `SET NOT NULL` took tens of
milliseconds, consistent with a scan).

</details>

<details markdown="1"><summary>3. Why NOT VALID followed by VALIDATE instead of one ADD CONSTRAINT?</summary>

`ADD CONSTRAINT` checks every row while holding ACCESS EXCLUSIVE. `NOT VALID` takes that lock only for the
catalogue change (new rows are still checked), and `VALIDATE CONSTRAINT` checks existing rows under SHARE
UPDATE EXCLUSIVE, which does not conflict with reads or writes.

</details>

<details markdown="1"><summary>4. What did each step of expand and contract protect against in the lab?</summary>

Expand kept v1 working while the schema changed (zero errors during the expand step) and while v2 arrived
(zero errors for both, inserts and updates visible through both columns); the batched backfill avoided one
giant transaction, though it still wrote a lot of WAL and dead tuples; delaying contract kept rollback to
v1 possible. After contract, v1 failed every statement.

</details>

<details markdown="1"><summary>5. Why must CREATE INDEX CONCURRENTLY be a separate, non-transactional migration?</summary>

PostgreSQL refuses to run it inside a transaction block, and migration tools usually wrap each migration
in one. If it fails, or a timeout cancels it, it leaves an invalid index that must be dropped or rebuilt.

</details>

## Sources

- PostgreSQL 18 documentation: ALTER TABLE (lock levels, defaults, rewrites, NOT VALID, VALIDATE, SET NOT
  NULL, foreign keys); CREATE INDEX (CONCURRENTLY, invalid indexes); explicit locking (conflict table);
  client connection defaults (`lock_timeout`, `statement_timeout`, `transaction_timeout`,
  `idle_in_transaction_session_timeout`); logical replication restrictions (DDL not replicated); hot
  standby (query conflicts). <https://www.postgresql.org/docs/18/sql-altertable.html>,
  <https://www.postgresql.org/docs/18/sql-createindex.html>,
  <https://www.postgresql.org/docs/18/explicit-locking.html>,
  <https://www.postgresql.org/docs/18/runtime-config-client.html>,
  <https://www.postgresql.org/docs/18/logical-replication-restrictions.html>,
  <https://www.postgresql.org/docs/18/hot-standby.html>
- Danilo Sato, "ParallelChange", martinfowler.com (2014). <https://martinfowler.com/bliki/ParallelChange.html>
- MySQL 8.4 reference: InnoDB online DDL operations; statements that cause an implicit commit.
  <https://dev.mysql.com/doc/refman/8.4/en/innodb-online-ddl-operations.html>,
  <https://dev.mysql.com/doc/refman/8.4/en/implicit-commit.html>
- gh-ost. <https://github.com/github/gh-ost>; pgroll. <https://github.com/xataio/pgroll>;
  pg_repack. <https://github.com/reorg/pg_repack>
- Flyway (Redgate documentation). <https://documentation.red-gate.com/fd>; Liquibase.
  <https://docs.liquibase.com/>; Atlas. <https://atlasgo.io/>; Squawk. <https://squawkhq.com/>
