# E11 Database migrations in pipelines

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-24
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
             for it, later queries queue behind the waiter. Guard with lock_timeout and retry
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
18.7 in Docker with an `orders` table of 2,000,000 rows (about 142 MB), and drives it with `psql`
sessions: a long transaction, a migration, and "application" sessions issuing timed queries in parallel.
Figures are from runs 2 and 3 of the script, which passed 5 of 5 checks each (run 1 passed with a single
reading session; the script then gained three parallel readers to show the queue; the lab page lists the
runs).

### Lock queueing: the migration that stalls everything (measured)

Session A opened a transaction, read one row and stayed open for 12 s (a report, a forgotten `BEGIN`, a
slow batch job). One second later the migration ran `ALTER TABLE orders ADD COLUMN note text`, a change
that is instant once it has its lock. A second later three application sessions started reading single
rows by primary key.

| Case | Result (runs 2 and 3) |
|---|---|
| No guard | the `ALTER` waited 10,912 to 10,928 ms for A to finish; 0.6 s after the reads began, `pg_stat_activity` showed the `ALTER` and **all three reads** waiting on `Lock/relation`; the slowest read took 9,708 to 9,727 ms |
| `SET lock_timeout = '2s'` before the `ALTER` | the `ALTER` failed after about 2 s with `ERROR: canceling statement due to lock timeout`; the slowest read took 883 to 937 ms, and the rest ran normally |

This is the most common way a "fast" migration causes an outage. `ADD COLUMN` needs an ACCESS EXCLUSIVE
lock, which conflicts with everything, including the ACCESS SHARE lock of a plain `SELECT`. It cannot get
it while A's transaction holds ACCESS SHARE, so it waits, and the reads that arrive after it wait behind
it, even though they do not conflict with A at all: the lab saw primary-key lookups wait for seconds
behind a change that would itself have taken milliseconds. (The PostgreSQL docs state the conflict rules;
the queueing behaviour is what the lab measured.) The fix is a guard and a retry: set `lock_timeout` for
the migration session, so it gives up quickly and the application recovers, then retry with backoff; and
keep long transactions out of production (`idle_in_transaction_session_timeout` ends sessions that sit
idle inside a transaction; `statement_timeout` caps runaway queries). Migration linters and tools exist
largely to enforce this.

### Which changes rewrite the table (measured)

Each statement ran on the 2,000,000-row table; "rewritten" means the table's file node changed
(`pg_relation_filenode`), i.e. PostgreSQL copied every row.

| Statement | Time (runs 2 and 3) | Table |
|---|---|---|
| `ADD COLUMN flag int DEFAULT 0` (constant default) | 1.2 to 1.5 ms | same file |
| `ADD COLUMN created timestamptz DEFAULT clock_timestamp()` (volatile default) | 999 to 1,008 ms | **rewritten** |
| `ALTER COLUMN amount TYPE bigint` | 1,189 to 1,205 ms | **rewritten** |
| `ADD CONSTRAINT amount_pos CHECK (amount >= 0)` | 117 to 119 ms | same file (scans all rows) |
| `ADD CONSTRAINT ... CHECK (amount < 10000) NOT VALID` | 1.8 to 1.9 ms | same file |
| `VALIDATE CONSTRAINT` | 63 to 64 ms | same file |
| `ALTER COLUMN customer SET NOT NULL` (no proof) | 53 to 58 ms | same file (scans all rows) |
| `SET NOT NULL` after a validated `CHECK (customer IS NOT NULL)` | 2.1 to 2.2 ms | same file (no scan) |

| Lock each statement asked for (read from `pg_locks` while it queued) | |
|---|---|
| `ADD COLUMN` | `AccessExclusiveLock` |
| `ADD CONSTRAINT ... NOT VALID` | `AccessExclusiveLock` (held only for an instant) |
| `VALIDATE CONSTRAINT` | `ShareUpdateExclusiveLock` (reads and writes continue) |

The ALTER TABLE reference explains each row. A non-volatile default is stored in the catalogue, so adding
the column touches no rows; a volatile default such as `clock_timestamp()` must be computed per row, so
the table and its indexes are rewritten under ACCESS EXCLUSIVE, here for about a second, on a large table
for minutes. A type change rewrites unless the old type is binary coercible to the new one (`int` to
`bigint` is not). Adding a constraint checks every row while holding the lock; `NOT VALID` skips the check
for existing rows (new rows are still checked) and `VALIDATE CONSTRAINT` checks them later under SHARE
UPDATE EXCLUSIVE, which does not block reads or writes. `SET NOT NULL` normally scans, but skips the scan
when a valid `CHECK (col IS NOT NULL)` already proves it. On a 2 M row table the differences are a second;
on a 500 M row table they are the difference between a deploy and an incident. Other engines differ:
MySQL 8.4 adds columns with `ALGORITHM=INSTANT` by default, and tools such as gh-ost (MySQL, a ghost table
fed from the binary log, then a cut-over) or pgroll (PostgreSQL, expand and contract with versioned views)
exist for changes the engine cannot do online.

### Indexes: CREATE INDEX versus CONCURRENTLY (measured)

A writer inserted a row every 0.1 s while each index was built on `customer`.

| Build | Result (runs 2 and 3) |
|---|---|
| `CREATE INDEX` | 1,074 to 1,075 ms; slowest concurrent insert **1,004 to 1,007 ms** (blocked for most of the build) |
| `CREATE INDEX CONCURRENTLY` | 1,350 to 1,367 ms; slowest concurrent insert 3 to 5 ms |
| `CREATE INDEX CONCURRENTLY` inside `BEGIN` | `ERROR: CREATE INDEX CONCURRENTLY cannot run inside a transaction block` |
| `CREATE UNIQUE INDEX CONCURRENTLY` on duplicate values | `ERROR: could not create unique index "orders_customer_uq"`, and the index was left behind with `indisvalid = false` |

A plain build takes a SHARE lock, which allows reads but blocks writes for the whole build. `CONCURRENTLY`
scans the table twice and waits for transactions that could use the index, so it is slower and must not
run in a transaction block; that matters because most migration tools wrap each migration in a
transaction, so concurrent index builds need the tool's "no transaction" option. A failed concurrent build
leaves an invalid index that is ignored by queries but still updated on every write: drop it and build
again, or `REINDEX INDEX CONCURRENTLY`.

### Renaming a column with zero downtime: expand and contract (measured)

App v1 reads and writes `customer`; app v2 reads and writes `customer_name`. Each "app" was a session
doing 40 inserts and 40 reads.

| Step | Result (runs 2 and 3) |
|---|---|
| a) `RENAME COLUMN customer TO customer_name` while v1 runs | v1 failed 36 to 40 of its 80 statements: `ERROR: column "customer" of relation "orders" does not exist` |
| b) Expand: add `customer_name`, a trigger that copies whichever column is missing, backfill in batches of 50,000 | 41 batches, 60 s for 2 M rows, no rows left empty |
| v1 and v2 running together on the expanded schema | **0 errors** for each; 40 rows written by v2 readable through `customer`, 40 written by v1 readable through `customer_name` |
| c) Contract: drop the trigger and `customer`; then v1 again, as a rollback would run it | all 80 statements failed |

A rename is a single, instant statement, and that is the problem: every running instance of the old code
breaks at once, and during a rolling deploy old instances are always running. Expand and contract
(Danilo Sato's "parallel change" on martinfowler.com: expand, migrate, contract) makes each step
compatible with both versions:

1. **Expand** (migration, before the deploy): add the new column; keep both in step (a trigger, as in the
   lab, or the application writing both); backfill existing rows in small batches, each its own
   transaction, so no long lock or giant transaction builds up.
2. **Migrate** (deploys): ship code that reads the new column and writes both; then code that only uses
   the new column. Both app versions work at every point, so the rollout and its rollback are safe.
3. **Contract** (migration, after no running or rollback-able version needs the old column): drop the
   trigger and the old column, typically a release or more later.

Step c) is the rollback limit made concrete: after contract, the old code cannot run, so "roll back the
deploy" is no longer possible without first re-expanding the schema, and the data written meanwhile was
never in the old column. This is also why each phase is a separate deploy, and why "down migrations" in a
tool are rarely used in production: a down migration that drops a new column deletes data written since,
and one that restores a dropped column cannot restore its contents. Roll forward with a new migration
instead.

### Transactional DDL and ordering migrations in a pipeline (measured, then documentation)

| Test | Result (runs 2 and 3) |
|---|---|
| One transaction: `CREATE TABLE audit_log`, `ALTER TABLE orders ADD COLUMN migrated`, then an error | `ERROR: division by zero`; afterwards no `audit_log` table and no `migrated` column |

PostgreSQL's DDL is transactional, so a migration that fails halfway leaves nothing behind; MySQL commits
most DDL implicitly, so a failed multi-statement migration can leave the schema half-changed and the
migration tool's history out of step with reality. Either way, migrations run as an explicit, ordered
step: tools such as Flyway, Liquibase or Atlas keep a schema history table, apply versioned scripts in
order, refuse to run out of order and record failures. Atlas also lints migrations for destructive changes
and table locks.

Where the step runs in a pipeline:

- **Before the rollout**, as its own job or a GitOps PreSync hook (E8): the expand migration must be
  compatible with the currently running version, because that version keeps serving while the new one
  rolls out (and after a rollback).
- **Never from every application replica at start-up:** many replicas racing to migrate, start-up
  blocked on a lock, and no clear owner when it fails.
- **Contract migrations later,** gated on "no version older than N is deployed or may be rolled back to".
- **Guards in every migration session:** `lock_timeout` (a few seconds), retries with backoff, a
  `statement_timeout`, batched backfills, and `CONCURRENTLY` for indexes.

## Hands-on

```bash
bash labs/13-gitops-argocd/run-e11.sh          # about 3 minutes, most of it the backfill; needs Docker
KEEP=1 bash labs/13-gitops-argocd/run-e11.sh   # keep the e11-pg container (psql -U lab -d lab)
```

Commands and SQL the lab ran:

```sql
BEGIN; SELECT amount FROM orders WHERE id = 1; SELECT pg_sleep(12); COMMIT;      -- session A
SET lock_timeout = '2s'; ALTER TABLE orders ADD COLUMN note text;                -- the migration
SELECT wait_event_type, wait_event, query FROM pg_stat_activity WHERE state = 'active';
SELECT l.mode FROM pg_locks l JOIN pg_stat_activity a USING (pid) WHERE NOT l.granted;
SELECT pg_relation_filenode('orders');                                           -- changes on a rewrite
ALTER TABLE orders ADD CONSTRAINT c CHECK (amount >= 0) NOT VALID; ALTER TABLE orders VALIDATE CONSTRAINT c;
CREATE INDEX CONCURRENTLY orders_customer ON orders (customer);
SELECT indexrelid::regclass, indisvalid FROM pg_index WHERE NOT indisvalid;
WITH b AS (SELECT id FROM orders WHERE customer_name IS NULL LIMIT 50000)
  UPDATE orders o SET customer_name = o.customer FROM b WHERE o.id = b.id;         -- one backfill batch
```

Break-it exercises (predict first):

1. Run the `ALTER` with `lock_timeout` but keep session A open for 60 s. Write the retry loop.
2. Backfill all 2 M rows in one `UPDATE` while v1 runs. What happens to table size, locks and replication
   lag?
3. Change `amount` from `int` to `numeric(12,2)`. Rewrite or not? How would you do it online?
4. Add a foreign key from a new table to `orders` with and without `NOT VALID`. Which locks are taken on
   which table?
5. Drop `customer` before v2 has rolled out everywhere. Which requests fail?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| A "trivial" migration took the site down | ALTER waited for ACCESS EXCLUSIVE behind a long transaction; everything queued behind it | `pg_stat_activity`: many `Lock/relation` waits, one old transaction | `lock_timeout` and retry; end long transactions; `idle_in_transaction_session_timeout` |
| A migration ran for minutes under a full lock | Rewrite: volatile default, type change, or full-table constraint check | `pg_relation_filenode` changes; long ACCESS EXCLUSIVE | Constant default then backfill; NOT VALID then VALIDATE; new column plus expand and contract |
| Writes blocked during an index build | Plain `CREATE INDEX` takes SHARE | Inserts waiting on `Lock/relation` | `CREATE INDEX CONCURRENTLY` with the tool's no-transaction mode |
| Migration tool fails on an index migration | `CONCURRENTLY` inside a transaction block | `cannot run inside a transaction block` | Mark that migration non-transactional |
| Queries slow, an unused index keeps growing | A failed concurrent build left an INVALID index | `pg_index.indisvalid = false` | Drop and rebuild, or `REINDEX INDEX CONCURRENTLY` |
| Errors right after a rename or drop | Old code still running (rolling deploy, rollback) | `column ... does not exist` from old pods | Expand and contract; contract only after all old versions are gone |
| Rollback failed after a migration | The contract step already removed what the old code needs | Old version errors on the schema | Re-expand or roll forward; never contract in the same release |
| Replication lag spikes during a backfill | One huge UPDATE generates a burst of WAL | Lag metrics; long-running transaction | Batches with pauses; throttle on lag |
| Half-applied schema after a failed migration (MySQL) | DDL commits implicitly | Tool history and real schema disagree | Small single-statement migrations; repair the history explicitly |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Expand and contract | Zero downtime; safe rollback during the expanded phase | Several deploys per change; temporary sync code or triggers |
| Trigger sync | Old code needs no change | Write overhead; hidden logic in the database |
| Application dual writes | Explicit, testable | Both versions must handle it; consistency edge cases |
| Migrations as a pipeline step before rollout | One owner, ordered, visible | Pipeline needs database access |
| Migrations at app start-up | Simple | Races between replicas; start-up blocked by locks |
| Online schema tools (gh-ost, pgroll) | Big changes without long locks | Operational complexity; cut-over and trigger or replication caveats |
| Down migrations | Feel like a safety net | Lose data written since; rarely safe in production |

## Production concerns

- **Every migration session** sets `lock_timeout` and `statement_timeout`, retries with backoff, and is
  reviewed for its lock level and whether it rewrites; lint migrations in CI (Atlas, Squawk and similar
  linters flag dangerous operations).
- **Long transactions** are found and ended before a migration (monitor transaction age; set
  `idle_in_transaction_session_timeout`).
- **Backfills** run in batches, throttled by replication lag and load, idempotent and restartable.
- **Ordering:** expand before deploy, contract a release or more after, each gated in the pipeline; GitOps
  PreSync hooks or a migration job, never every replica at start-up.
- **Test on production-sized data** (a restored snapshot) to see rewrites and durations before they
  happen live; record how long each migration took.
- **Backups and point-in-time recovery** are the real rollback for data (G, D); know the restore time.

## Common misconceptions

- **"Adding a column is instant, so it is safe."** It is instant once it has its lock; waiting for the
  lock blocked every later read for seconds.
- **"A plain SELECT never blocks on DDL."** It queued behind the waiting `ALTER`.
- **"Defaults are free."** A constant default was a metadata change; `clock_timestamp()` rewrote the
  table.
- **"Adding a constraint is quick."** Without `NOT VALID` it scans every row under the strongest lock.
- **"CREATE INDEX only blocks reads."** It blocked writes; reads continue.
- **"We can just roll back the migration."** After contract, the old code failed on every statement, and
  dropped data does not come back.

## Interview section

### Say it out loud (about 60 seconds)

> Schema changes are dangerous less because of the work they do than because of the locks they wait for.
> Most ALTER TABLE forms need an ACCESS EXCLUSIVE lock; in a lab, an instant ADD COLUMN waited behind a
> twelve-second transaction and every read that arrived after it queued too, so I always set lock_timeout
> on migrations and retry. Some changes rewrite the whole table: a volatile default or an int-to-bigint
> change did, a constant default did not. Constraints go in as NOT VALID and are validated later under a
> weaker lock, indexes are built CONCURRENTLY, outside a transaction. Renames and drops use expand and
> contract: add the new column, keep both in sync, backfill in batches, deploy code that uses the new one,
> and drop the old one only when no running or rollback-able version needs it; in the lab, old and new app
> versions ran together with zero errors, while a direct rename broke the old one instantly, and after the
> contract step the old version could not run at all. Rolling back code is easy; rolling back data is not.

### Fundamental

**Q1. How do you rename a column with zero downtime?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Expand and contract, and why a direct rename fails.

**Strong answer.** Not with `RENAME COLUMN` while old code runs: in a lab, the running v1 failed every
statement that touched the column the moment it was renamed. Instead, expand: add the new column, keep the
two in step (a trigger or dual writes), backfill in small batches. Deploy code that reads the new column
and writes both, then code that only uses the new one; both versions work throughout, so the rollout and
its rollback are safe (in the lab v1 and v2 ran together with zero errors and read each other's rows).
Contract later: drop the sync and the old column once no running or rollback-able version needs it.

**Follow-ups.** *Why batches?* One huge UPDATE is one long transaction: locks, bloat and replication lag.
*Why a release between expand and contract?* Rollback: after contract the old code cannot run (all 80
statements failed in the lab).

</details>

**Q2. What makes a migration lock a table?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Lock levels, rewrites and lock queueing.

**Strong answer.** Two things: the lock it needs and how long it holds it. Most `ALTER TABLE` forms need
ACCESS EXCLUSIVE, which conflicts even with plain reads; `VALIDATE CONSTRAINT` and `CREATE INDEX
CONCURRENTLY` use weaker locks; a plain `CREATE INDEX` takes SHARE and blocks writes. How long depends on
whether it rewrites or scans: in a lab on 2 M rows, a constant default took about 3 ms, a volatile
default and an int-to-bigint change rewrote the table in about a second, adding a CHECK scanned it. The
outage case is waiting: an `ALTER` queued behind a long transaction and made every later read wait too.
So: `lock_timeout` and retry, no long transactions, NOT VALID then VALIDATE, CONCURRENTLY for indexes.

**Follow-ups.** *How do you see it happening?* `pg_stat_activity` wait events (`Lock/relation`) and
`pg_locks` with `granted = false`. *MySQL?* Many changes are INSTANT or INPLACE in 8.x; gh-ost for the
rest.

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
rollout and after any rollback. Not from every replica at start-up (races, blocked start-ups, no owner).
Each migration session sets `lock_timeout` and `statement_timeout` and retries; index builds are
`CONCURRENTLY` in a non-transactional migration. Contract migrations are a later pipeline step, gated on
the oldest deployed or rollback-able version.

**Follow-ups.** *What if the PreSync migration fails?* The new version never rolls out; the migration must
be safe to rerun (E8 showed Argo CD retrying the hook). *How do you catch dangerous migrations?* Lint in CI
and test on production-sized data.

</details>

### Staff

**Q5. A team needs to change the type of a column on a 2-billion-row table that serves 20,000 requests a second. How do you plan it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Planning a large online change end to end.

**Strong answer.** A direct `ALTER COLUMN TYPE` rewrites the table under ACCESS EXCLUSIVE (in a lab even
2 M rows took about a second; 2 B rows would be hours of downtime), so it becomes expand and contract.
Add a new column of the new type (instant with no or a constant default), keep it in sync for new writes
(trigger or dual write), backfill in throttled batches watching replication lag and load, verify (counts,
checksums on samples), build any index `CONCURRENTLY`, move reads with a flag so it can be flipped back,
then writes, then contract after the old code is gone and a rollback window has passed. Every DDL step has
`lock_timeout` and retries and runs when long transactions are not present. Alternatives: an online schema
tool (pgroll or gh-ost style shadow tables), or logical replication into a new table and a cut-over. Plan
capacity (the table doubles for a while), rehearse on a restored copy, and define the rollback point for
each phase.

**Follow-ups.** *How long will the backfill take?* Measure a batch on a copy and multiply; throttle by lag.
*What about foreign keys pointing at it?* Add them `NOT VALID` and validate later.

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Lock queueing (measured) | an instant `ADD COLUMN` waited 10,912 to 10,928 ms behind a 12 s transaction; three readers queued behind it; with `lock_timeout = '2s'` the `ALTER` failed and reads recovered |
| Lock levels (documentation, measured) | most `ALTER TABLE`: ACCESS EXCLUSIVE; `VALIDATE CONSTRAINT`: SHARE UPDATE EXCLUSIVE; `CREATE INDEX`: SHARE (blocks writes); `CONCURRENTLY`: no write block |
| Rewrites (measured, 2 M rows) | constant default 1.2 to 1.5 ms, no rewrite; `clock_timestamp()` default and `int` to `bigint` rewrote (about 1 s) |
| Constraints (measured) | `NOT VALID` 1.8 to 1.9 ms, `VALIDATE` later; `SET NOT NULL` with a validated CHECK skipped its scan |
| Indexes (measured) | plain build blocked inserts up to 1,004 to 1,007 ms; concurrent 3 to 5 ms; not in a transaction; failure leaves `indisvalid = false` |
| Rename (measured) | direct rename broke v1 at once; expand (column, trigger, batched backfill) ran v1 and v2 with 0 errors; after contract v1 failed every statement |
| Transactional DDL (measured) | a failing migration in PostgreSQL left nothing behind; MySQL commits DDL implicitly (documentation) |
| Pipeline | expand before deploy (job or PreSync hook), contract a release later, `lock_timeout` + retry, batched backfills, lint in CI |

## Self-check

<details markdown="1"><summary>1. Why did primary-key reads wait for seconds when the migration only added a nullable column?</summary>

The `ALTER` needed ACCESS EXCLUSIVE and had to wait for the open transaction's ACCESS SHARE lock; the reads
that arrived after it queued behind the waiting `ALTER`. `lock_timeout` made the `ALTER` give up after 2 s,
releasing the queue.

</details>

<details markdown="1"><summary>2. Which of the lab's statements rewrote the table, and how could you tell?</summary>

The volatile default (`clock_timestamp()`) and the `int` to `bigint` type change: the table's file node
changed. The constant default, the constraints and `SET NOT NULL` kept the same file (the constraint and
the unproven `SET NOT NULL` scanned it).

</details>

<details markdown="1"><summary>3. Why NOT VALID followed by VALIDATE instead of one ADD CONSTRAINT?</summary>

`ADD CONSTRAINT` checks every row while holding ACCESS EXCLUSIVE. `NOT VALID` takes that lock only for an
instant (new rows are still checked), and `VALIDATE CONSTRAINT` checks existing rows under SHARE UPDATE
EXCLUSIVE, which lets reads and writes continue.

</details>

<details markdown="1"><summary>4. What did each step of expand and contract protect against in the lab?</summary>

Expand kept v1 working while v2 arrived (zero errors for both, and each saw the other's rows through its
own column); the batched backfill avoided one giant transaction; delaying contract kept rollback to v1
possible. After contract, v1 failed every statement.

</details>

<details markdown="1"><summary>5. Why must CREATE INDEX CONCURRENTLY be a separate, non-transactional migration?</summary>

PostgreSQL refuses to run it inside a transaction block, and migration tools usually wrap each migration
in one. If it fails it leaves an invalid index that must be dropped or rebuilt.

</details>

## Sources

- PostgreSQL documentation: ALTER TABLE (lock levels, defaults, rewrites, NOT VALID, VALIDATE, SET NOT
  NULL); CREATE INDEX (CONCURRENTLY, invalid indexes); explicit locking (conflict table); client
  connection defaults (`lock_timeout`, `statement_timeout`, `idle_in_transaction_session_timeout`).
  <https://www.postgresql.org/docs/current/sql-altertable.html>,
  <https://www.postgresql.org/docs/current/sql-createindex.html>,
  <https://www.postgresql.org/docs/current/explicit-locking.html>,
  <https://www.postgresql.org/docs/current/runtime-config-client.html>
- Danilo Sato, "ParallelChange", martinfowler.com (2014). <https://martinfowler.com/bliki/ParallelChange.html>
- MySQL 8.4 reference: InnoDB online DDL operations. <https://dev.mysql.com/doc/refman/8.4/en/innodb-online-ddl-operations.html>
- gh-ost. <https://github.com/github/gh-ost>; pgroll. <https://github.com/xataio/pgroll>
- Flyway (Redgate documentation). <https://documentation.red-gate.com/fd>; Atlas. <https://atlasgo.io/>
