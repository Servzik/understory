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
