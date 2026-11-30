# G16 Database reliability

**Reading time:** 55 minutes · **Priority:** P0 · **Last verified:** 2026-11-30
**Prerequisites:** [G15](15-disaster-recovery.md) (replication, RPO, fail-back, split brain without fencing);
[E11](../05-iac-cicd-gitops/11-database-migrations.md) (schema changes, locks, expand and contract);
[G12](12-capacity-load-testing.md) (queueing, utilisation and the knee).

**Progress**

- [ ] I can say what a database connection costs, and what happens at `max_connections`
- [ ] I can size a connection pool, and explain why a small pool usually beats a large one
- [ ] I can explain transaction pooling and what it breaks
- [ ] I can explain how Patroni prevents split brain, and what an isolated primary can still lose
- [ ] I can say what a failover's downtime is made of, and how clients find the new primary
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Most database outages that engineers cause are not lost disks: they are connection storms, pools sized by
guesswork, a failover that took longer than anyone expected, a split brain, or a migration that locked a table
(practice). Interviewers ask "how do you size a connection pool?", "what is split brain and how is it prevented?",
"sync or async replication?" and "what happens to writes during a failover?". G15 measured replication, backups and
an unfenced split brain; this chapter measures the other half on one machine with PostgreSQL 18.7: the cost of
connections, PgBouncer 1.26.1 in front of a database limited to 4 CPUs, and a three-node Patroni 4.1.5 cluster
with etcd 3.7.4, put through a switchover, three kinds of isolation and a crash. Schema changes are in E11 and
backups in G15; this chapter links to them rather than repeating them.

## Mental model

```text
 connection        a PostgreSQL backend process: milliseconds to open, about a MiB or more of private memory,
                   a slot in max_connections; under load, many active backends compete for CPU and locks
 pooler            many client connections share a few server connections; transaction pooling hands a server
                   connection to a client for one transaction, so session state (SET, LISTEN, advisory locks,
                   SQL PREPARE) does not survive between transactions
 pool size         enough active connections to keep the CPUs and disks busy, no more: past that, extra
                   connections add queueing inside the database instead of throughput
 failover manager  Patroni on each node; a leader lock with a lease (ttl) in a consensus store (etcd, Consul,
                   ZooKeeper, Kubernetes); only the lock holder runs as primary, and a primary that cannot renew
                   its lease demotes itself: that is the fencing
 failover time     lease expiry (crash) or the time to notice (isolation) + promotion + clients reconnecting
 data loss         asynchronous: what the old primary acknowledged and nobody received; synchronous_mode: none
                   in the tested cases, at the cost of writes stopping when the synchronous standby is gone
```

## How it actually works

### The lab

The lab script ([lab page](../labs/disaster-recovery.md), `run-g16.sh` in `labs/19-disaster-recovery`) builds one
image from `postgres:18.7` with PgBouncer 1.26.1 and Patroni 4.1.5 from the PostgreSQL project's Debian
repository (`ha/Dockerfile`), and reuses G15's client (`client/dr.py`, psycopg), which writes numbered rows and logs
every acknowledged commit; for this chapter it also accepts a libpq connection string with several hosts, holds idle
connections, and polls every node ten times a second for whether it accepts writes (a split-brain detector).
Sections 1 and 2 use one database container limited to 4 CPUs (`--cpus`), a role `app` that is not a
superuser, and a `pgbench` database at scale 20; `pgbench` runs in its own container, outside the CPU limit.
Section 3 runs three Patroni nodes and one etcd on three Docker networks: clients on one, replication and Patroni's
REST API on another, etcd on a third, so a node can be cut off from etcd, from its peers, or both, while clients can
still reach it. Figures are from runs 5 (7 checks, all passed in each); earlier runs are listed on the lab page.

### What a connection costs (measured)

PostgreSQL implements a "process per user" model: a supervisor process starts a new backend process for every
connection (the documentation's "How Connections Are Established"). With 8 clients running select-only `pgbench`
transactions:

- On persistent connections: 94489 transactions a second.
- With a new connection for every transaction (`pgbench -C`): 1503, with an average connection time of 2.6 ms.

The queries were the same; the difference is process start-up, authentication and the catalog reads of a new
session, which is why applications keep connections in a pool. Holding 40 idle connections raised the
container's anonymous memory by 1.21 MiB a connection (cgroup `memory.stat`, measured on an idle backend that had
run one query; backends that sort, hash or cache more catalog entries use more, so treat it as a floor).

### `max_connections` and a pooler in front (measured)

With `max_connections = 50`, `superuser_reserved_connections = 3` (its default) and 60 `pgbench` clients connecting
as the ordinary role `app`, the clients beyond the limit were refused with:

```text
FATAL:  remaining connection slots are reserved for roles with the SUPERUSER attribute
```

The documentation explains the wording: when only `superuser_reserved_connections` slots are left, only superusers
may connect, so ordinary roles are refused a little before the limit. Raising `max_connections` is the tempting
fix, but every slot costs memory and some shared structures are sized from it (documentation), and active
connections beyond the hardware's capacity make things slower, as the next section shows.

PgBouncer in transaction mode with 20 server connections (`default_pool_size = 20`, `max_client_conn = 2000`)
served 60 clients at 44432 transactions a second (latency 1.35 ms) and 400 clients at 43627 (9.17 ms), with
no failed transactions; mid-run, the database saw 20 connections from `app`. The extra clients wait inside
PgBouncer for a server connection instead of being refused by PostgreSQL: the queue moved to where it is cheap.

### Pool size against throughput (measured)

Two hundred `pgbench` clients ran for 15 s against PgBouncer pools of 4 to 128 server connections, and directly,
against the database limited to 4 CPUs. Two workloads: select-only (`-S`, one primary-key read per transaction)
and the default TPC-B-like script (five statements with updates; every transaction updates one of only 20
`pgbench_branches` rows, so row locks are hot).

| Server connections | Select-only, transactions a second | PgBouncer CPU % | TPC-B-like, transactions a second | TPC-B-like latency, ms |
|---|---|---|---|---|
| pool of 4 | 42560 | 100 | 3831 | 52.2 |
| pool of 8 | 43397 | 99 | 5773 | 34.6 |
| pool of 16 | 43746 | 100 | 6453 | 31.0 |
| pool of 32 | 43547 | 99 | 6379 | 31.4 |
| pool of 64 | 43862 | 99 | 6165 | 32.4 |
| pool of 128 | 56699 | 98 | 5764 | 34.7 |
| 200 direct | 41781 | - | 1844 | 108.4 |

The TPC-B-like script shows the shape the PostgreSQL wiki and HikariCP's "About Pool Sizing" describe: with 4
server connections the pool itself was the limit (3831 against 6453 at the best pool size, 16 server connections), throughput
peaked at a small pool, and more connections made it worse: 5764 at 128, and 1844 with 200 direct connections,
below even the pool of 4. Past the peak, extra connections only add backends that wait on the same row locks and
compete for the same 4 CPUs. Both sources give `(core_count * 2) + effective_spindle_count` as a starting point,
8 to 9 here (computed), and both say to test around it; the measured best was 16 server connections.

The select-only rows measured something else: PgBouncer. Its process used a full core (98 to 100% in `docker stats`)
at every pool size, and from 4 to 64 server connections throughput stayed near 42560 to 43862 a second whatever the pool;
200 direct connections managed 41781. (The pool of 128 came out higher in every run, 56699 a second; this lab does
not explain why.) The documentation says PgBouncer is single-threaded and uses one core per instance; several
instances can share a port with `so_reuseport`. For very cheap queries, a single pooler process can be the
bottleneck, and the pool size then hardly matters.

### Transaction pooling and what it breaks (documentation)

PgBouncer has three modes: session pooling (a server connection per client connection, released when the client
disconnects), transaction pooling (a server connection per transaction) and statement pooling (per statement, no
multi-statement transactions). Transaction pooling is what makes 400 clients fit in 20 connections, and it breaks
anything that relies on session state, because the next transaction may run on another server connection. The
documentation's feature table marks as never supported in transaction mode: `SET`/`RESET`, `LISTEN`, `WITH HOLD`
cursors, SQL-level `PREPARE`/`DEALLOCATE`, session-level advisory locks and temporary tables that outlive a
transaction, among others. Protocol-level prepared statements are supported once `max_prepared_statements` is set
above 0. The practical rules: set session parameters per transaction (`SET LOCAL`) or per role, use transaction-level
advisory locks, and give `LISTEN` consumers and migration tools a session-mode pool or a direct connection
(practice).

### Failover with Patroni: the leader lock as a fence (measured)

Patroni runs next to PostgreSQL on every node. The cluster's leader is whoever holds a key with a lease in the
consensus store; the leader renews it every `loop_wait` (10 s), the lease lasts `ttl` (30 s), and store operations
are retried for `retry_timeout` (10 s), with the rule `loop_wait + 2 * retry_timeout <= ttl` (Patroni's
documentation). A node runs PostgreSQL as primary only while it holds the lock; Patroni's FAQ says it may demote a
primary when the store is unreachable for longer than `retry_timeout`, and that a lease not renewed for `ttl`
expires and starts a leader race. The poller asked every node, every 0.1 s, whether it accepted writes; two at once
would be a split brain.

| Test | Old primary's last "accepts writes" | New primary's first | Time with no primary | Two at once | Acknowledged writes lost |
|---|---|---|---|---|---|
| Planned switchover (`patronictl switchover`) | | | 1434 ms | never | 0 |
| Primary cut off from etcd only | 23.4 s | 29.0 s | 5638 ms | never | 0 |
| Primary cut off from etcd and its replicas (asynchronous) | 17.7 s | 25.0 s | 7307 ms | never | 858 (pinned client) and 858 (multi-host client) |
| The same, with `synchronous_mode` | 23.8 s | 31.6 s | 7868 ms | never | 0 (its last acknowledged write 0.6 s after the cut) |
| Primary killed (`SIGKILL`) | (killed at 0) | 31.3 s | | never | 0 |

Times are from the moment of the cut or kill. What the rows show:

- **Fencing worked in every case.** The isolated primary always stopped accepting writes before another node
  started: no overlap in any run, against G15's unfenced old primary, which accepted writes alongside the new one.
  The price is a window with no primary at all, and a client that saw it: the multi-host client's longest wait was
  1.4 s in the switchover, 5.5 s, 7.3 s and 31.0 s in the three isolations, and 30.5 s after the crash.
- **Cut off from etcd only, nothing was lost.** The primary went on streaming to its replicas until it demoted
  itself, so the new primary had every write. (In run 1, the nodes reached each other by container names that resolved
  to addresses on the etcd network too, so this cut also stopped replication, which is what the missing writes showed;
  the cause is inferred from Docker's name resolution on containers that share two networks. The lab now uses
  network-scoped aliases.)
- **Cut off from everything but its clients, it lost writes.** For about 20 seconds the isolated primary still
  acknowledged writes from clients that could reach it, and none of them reached a replica: 858 acknowledged
  writes from one client were missing on the new primary. Fencing prevents two primaries; it does not make an
  isolated primary stop the moment it is isolated. With asynchronous replication, everything it acknowledges in that
  window is lost; Patroni's documentation says asynchronous mode may lose some committed transactions to stay available.
- **`synchronous_mode` closed that window.** Patroni then keeps one synchronous standby (`synchronous_standby_names`
  managed for you) and promotes only a node that has every acknowledged commit. Isolated, the primary's commits waited
  for the standby it could no longer reach, so it acknowledged nothing after the cut (its last write 0.6 s after
  it, in flight when the cut happened), and nothing was lost. Patroni's documentation adds two caveats: if no
  synchronous standby is available, the primary goes on accepting writes without that guarantee unless
  `synchronous_mode_strict` is set, and synchronous replication does not guarantee zero loss under all circumstances.
- **A crash costs the lease.** After `SIGKILL` nobody released the lock, so the others waited for it to expire: the
  new primary appeared 31.3 s after the kill, close to `ttl`. A planned switchover hands the lock over and took
  1434 ms. In a crash with asynchronous replication, writes in flight can be lost; in these runs the replicas were
  current, and 0 acknowledged writes were missing.

The old primary came back as a replica every time, on the new timeline, without manual steps (`use_pg_rewind: true`
lets Patroni rewind it when needed), where G15 did fail-back by hand. One more lesson from the runs: in run 3 the
crash test failed because an earlier test had reconnected a node to the cluster network without its network alias,
so once that node became leader the others could not resolve it. Failover depends on names resolving, on every node,
after every change.

### How clients find the primary (measured and documentation)

The lab's clients used one libpq connection string listing all three nodes with `target_session_attrs=read-write`:
libpq tries the hosts in turn and keeps the first that accepts read-write transactions (documentation), so after a
failover a reconnecting client finds the new primary without any other component; the waits above are what it
saw. A client pinned to one node, by contrast, kept writing to the isolated primary until it demoted, and then
failed. Other ways to find the primary: a proxy that asks Patroni's REST API which node is the leader (`GET /primary`
returns 200 only on the primary holding the lock, per the documentation; HAProxy health checks against it are a
common pattern, practice), a DNS name or virtual IP the failover manager moves, or the
endpoint of a managed database (practice). Each adds its own detection delay; pools must also drop connections to a
node that has been demoted, or they keep sending writes to a read-only server.

### Synchronous replication, backups and schema changes (links)

G15 measured synchronous replication's latency and availability cost, point-in-time recovery, and fail-back with
`pg_rewind`; E11 measured lock queueing during `ALTER TABLE`, which tables a change rewrites, `CREATE INDEX
CONCURRENTLY`, and expand and contract. In a reliability interview they belong together: replication protects
against losing a node, backups against losing data, fencing against two primaries, pooling against connection
storms, and migration discipline against the most common self-inflicted outage.

## Hands-on

```bash
bash labs/19-disaster-recovery/run-g16.sh                  # about 15 to 17 minutes; needs Docker, bash, Python 3
ONLY=ha bash labs/19-disaster-recovery/run-g16.sh          # section 3 (Patroni) alone
KEEP=1 ONLY=ha bash labs/19-disaster-recovery/run-g16.sh   # keep the cluster to explore with patronictl
CPUS=8 SECS=20 bash labs/19-disaster-recovery/run-g16.sh   # another CPU limit, longer measurements
```

What the lab used:

```text
image     postgres:18.7 + pgbouncer 1.26.1 + patroni 4.1.5 + python3-etcd (ha/Dockerfile); etcd 3.7.4
pgbouncer pool_mode = transaction; default_pool_size = 4 to 128; max_client_conn = 2000; auth_type = trust (lab only)
patroni   ttl 30, loop_wait 10, retry_timeout 10, maximum_lag_on_failover 1 MiB, use_pg_rewind; etcd3 hosts;
          connect addresses pg-NAME (an alias that exists only on the cluster network)
clients   host=g16-n1,g16-n2,g16-n3 target_session_attrs=read-write; a poller asking each node
          pg_is_in_recovery() and default_transaction_read_only every 0.1 s
```

Break-it exercises (predict first):

1. Set `ttl: 60` (and keep `loop_wait + 2 * retry_timeout <= ttl`). What happens to the crash test's failover time,
   and to the isolation tests?
2. Run section 2 with `CPUS=8`. Where does the best pool size move for the TPC-B-like script?
3. Give PgBouncer `pool_mode = session` with 20 server connections and run 400 clients. What happens to the clients
   beyond 20?
4. With `KEEP=1`, run `SET statement_timeout = '1ms'` through PgBouncer in transaction mode, then a slow query in a
   new transaction. Did the setting apply?
5. Turn on `synchronous_mode_strict`, stop both replicas, and try to write. What does the client see?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `remaining connection slots are reserved...` or `too many clients already` | More connections than `max_connections` (minus reserved slots) | `pg_stat_activity` count by application, user and state | A pooler; smaller application pools; fix leaks; not a higher `max_connections` first |
| Latency rises and throughput falls as connections grow | Too many active backends: CPU contention, lock waits | `pg_stat_activity` wait events (`Lock`, `LWLock`), CPU saturated | Smaller pool sized to the hardware; queue in the pooler |
| Throughput flat while the database is idle | The pooler is the bottleneck (PgBouncer is single-threaded) | PgBouncer at one full core; `SHOW POOLS` waiting clients | More PgBouncer processes (`so_reuseport`), or pool in the application |
| Application errors only through PgBouncer | Session state in transaction pooling (`SET`, `LISTEN`, SQL `PREPARE`, advisory locks) | Errors such as missing prepared statements; settings not applied | `SET LOCAL`, role settings, protocol-level prepared statements, session pool for those clients |
| Two primaries | No fencing, or fencing defeated (no lease, stale VIP, manual promotion) | Two nodes with `pg_is_in_recovery() = false` | A failover manager with a leader lease; never promote by hand around it |
| Writes acknowledged and later missing after a failover | Asynchronous replication; an isolated primary kept acknowledging until it demoted | Acknowledged ids missing on the new primary | `synchronous_mode` (and `_strict` if needed); idempotent retries |
| Failover takes 30 s or more | Lease expiry after a crash (`ttl`) plus client reconnection | Patroni logs: "promoted self to leader by acquiring session lock" | Lower `ttl` within the rule; fast client retry; accept it as the cost of safe fencing |
| A node never rejoins after failover | Cannot reach the new primary (name resolution, network), WAL gone, rewind impossible | Patroni and PostgreSQL logs on the node | Fix the address; `use_pg_rewind`; `patronictl reinit` |
| Primary demoted though it was healthy | Consensus store unreachable longer than `retry_timeout` | "demoting self because DCS is not accessible" | Highly available etcd (3 or 5 members) close to the nodes; Patroni's failsafe mode |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Application-side pools only | No extra hop | Connections multiply with instances; no global cap |
| PgBouncer, transaction mode | Many clients on few connections; queueing outside the database | Breaks session state; one core per process; another component to run |
| PgBouncer, session mode | Full compatibility | Few clients per server connection; little multiplexing |
| Small pool | Highest throughput under contention; bounded load | Clients wait in the pool when it is full |
| Large pool or direct | No waiting at the pool | Contention and memory; worse throughput past the peak |
| Patroni with etcd | Automatic failover with lease fencing | etcd to run and keep available; 30 s class failover after a crash |
| Manual failover | Simple, a human decides | Slow; split brain if the old primary is not fenced |
| Asynchronous replication | No commit latency; writes continue without replicas | Loses what an isolated or crashed primary acknowledged |
| `synchronous_mode` | No loss in these failures | Commit latency; writes stop without a synchronous standby if strict |
| Managed database | Failover, backups, patching done for you | Less control; the same physics: failover time, lost writes, connection limits |

## Production concerns

- **Count connections, not just queries.** Alert on connections per role and state, and on `idle in transaction`;
  cap application pools so that instances x pool size stays under the limit.
- **Size the pool by test.** Start near twice the cores, load test around it, and prefer a queue in the pool to a
  queue in the database.
- **Pooler capacity.** One PgBouncer process is one core; watch its CPU and waiting clients, and run several with
  `so_reuseport` or behind a load balancer when it saturates.
- **A healthy consensus store.** Three or five etcd members, near the database nodes; losing quorum demotes the
  primary (Patroni's FAQ), so etcd's availability is the database's availability.
- **Failover drills.** Switchovers in working hours, isolation and crash tests in staging, with real clients: measure
  the time with no primary, the clients' waits and any lost acknowledged writes, as the lab does.
- **Decide on data loss explicitly.** Asynchronous replication loses what an isolated primary acknowledges before it
  demotes; if that is unacceptable, use `synchronous_mode` (and consider `synchronous_mode_strict`).
- **Clients that follow the leader.** Multi-host connection strings or a Patroni-aware proxy; short connect timeouts;
  retries with backoff and idempotency keys (G14).
- **Schema changes and backups.** `lock_timeout` on every migration (E11); restore drills (G15).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "More connections, more throughput." | Past a small number, less: in the lab 200 direct connections did worse than a pool of 4 on the TPC-B-like script. |
| "Raise `max_connections` when clients are refused." | It moves the failure into the database as contention and memory; a pooler queues instead. |
| "A pooler always helps." | For very cheap queries, the single PgBouncer process was the limit: a full core, and the same throughput from 4 to 64 server connections. |
| "Automatic failover means no split brain." | Only with fencing; Patroni's lease fencing held in every lab case, an unfenced restart in G15 did not. |
| "Fencing means no data loss." | An isolated primary acknowledged writes for about 20 s before demoting; with async replication they were lost. |
| "Failover is instant." | After a crash it waited for the 30 s lease; a planned switchover took about 1.5 s. |

## Interview section

### Say it out loud (about 60 seconds)

> Every PostgreSQL connection is a process: in a lab, opening a new connection per transaction cut throughput about
> sixty-fold, and each idle connection held over a megabyte. Past a small number of active connections throughput
> falls: with 200 clients on a 4-CPU database, a pool of about 16 beat both a pool of 4 and 200 direct connections, so
> I put a pooler like PgBouncer in front, in transaction mode, size the pool by test starting near twice the cores,
> and remember that transaction pooling breaks session state and that one PgBouncer is one core. For high
> availability I use Patroni with a consensus store: only the holder of a leased leader lock runs as primary, and a
> primary that can't renew it demotes itself. In a lab that prevented two primaries in every case, but a primary cut
> off from its replicas still acknowledged writes for about twenty seconds, which asynchronous replication then lost;
> `synchronous_mode` lost nothing. A switchover took about a second and a half, a crash about thirty seconds, the lease
> expiry. Clients follow the leader with a multi-host connection string or a Patroni-aware proxy.

### Fundamental

**Q1. How do you size a database connection pool?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing that more connections stop helping, and testing instead of guessing.

**Strong answer.** By the database's capacity, not the number of clients: enough active connections to keep CPUs and
disks busy, and the rest of the clients waiting in the pool. A starting point from the PostgreSQL wiki and HikariCP
is `(core_count * 2) + effective_spindle_count`; then load test around it. In a lab with 200 clients on a 4-CPU
database running a write-heavy script, a pool of 4 limited throughput, a pool of 16 was best, and 128 connections or
200 direct ones were worse, because extra backends only add CPU contention and lock waits. Across many application
instances, the sum of their pools must stay under `max_connections`, which is where a shared pooler such as
PgBouncer helps.

**Follow-ups.** *Why not just raise `max_connections`?* Each connection costs memory and contention; a pooler queues
more cheaply. *What changes with slow I/O?* More connections can help while some wait on disk (the spindle term).

</details>

**Q2. What does PgBouncer's transaction pooling give you, and what does it break?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Pooling modes and session state.

**Strong answer.** A server connection is assigned to a client only for a transaction, so many clients share few
connections: in a lab, 400 clients ran on 20 server connections with no failures, where 60 direct clients had
already been refused at `max_connections = 50`. It breaks whatever relies on the session: `SET` (use `SET LOCAL` or
role settings), `LISTEN`, SQL `PREPARE`, session advisory locks, `WITH HOLD` cursors and temporary tables that
outlive a transaction. Protocol-level prepared statements work once `max_prepared_statements` is set. And PgBouncer
is single-threaded: one process used a full core in the lab, so for very cheap queries it was the limit.

**Follow-ups.** *Session mode?* Compatible, but one server connection per connected client. *Where should migrations
run?* On a session connection or directly, since they use session settings such as `lock_timeout`.

</details>

### Senior

**Q3. What is split brain, and how does Patroni prevent it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Fencing by lease, and its limits.

**Strong answer.** Two nodes accepting writes as primary, each with acknowledged writes the other lacks. Patroni
prevents it with a leader lock in a consensus store: only the lock holder runs PostgreSQL as primary, the lease lasts
`ttl`, and a primary that cannot reach the store for `retry_timeout` demotes itself, before the lease expires and
another node may take it. In a lab I isolated the primary three ways and polled every node ten times a second: it
never had two primaries; the old one stopped accepting writes 20 to 25 seconds after the cut and the new one started
a few seconds later. Without fencing, in an earlier lab, an old primary restarted and accepted writes alongside the
new one. Limits: if Patroni itself hangs, PostgreSQL could go on as primary after the lease expired, which Patroni's
watchdog guards against by resetting the machine; and losing the store's quorum demotes the primary.

**Follow-ups.** *Why a separate store?* Majority decisions need an odd number of members that the database nodes
cannot fake. *What is failsafe mode?* Patroni keeps the primary running through a store outage if it can reach every
member.

</details>

**Q4. A network partition isolated the primary, but some application servers could still reach it. What happened
to their writes?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** The window between isolation and demotion, and synchronous replication.

**Strong answer.** Until it demotes itself, the isolated primary goes on acknowledging writes from the clients that
reach it, and with asynchronous replication none of them reach the replicas. When a replica is promoted, those writes
are not on it. In a lab the isolated primary acknowledged writes for about 20 seconds and over a thousand of them were
missing on the new primary, with no overlap between the two primaries. With Patroni's `synchronous_mode` the same
partition lost nothing: the isolated primary's commits waited for its unreachable synchronous standby, so it
acknowledged nothing after the cut. The trade-off is commit latency, and with `synchronous_mode_strict`, no writes
when no synchronous standby is available. Clients should use idempotency keys, since a commit that errored may have
been applied.

**Follow-ups.** *Can you recover the lost writes?* Only from the old primary's WAL, before it is rewound. *Shorter
`retry_timeout`?* Narrows the window, but false demotions on store hiccups increase.

</details>

### Staff

**Q5. Design a highly available PostgreSQL service for an application with a few hundred instances.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Putting pooling, failover, fencing, durability, backups and operations together.

**Strong answer.** Three database nodes in three zones under Patroni, with a three- or five-member etcd. Durability
by data: `synchronous_mode` for data that must not be lost, asynchronous for the rest, knowing what each loses in a
partition. PgBouncer in transaction mode, more than one process, in front, with a small server pool sized by load
test; application pools small, so instances x pool size stays under the pooler's client limit. Clients find the
leader through a Patroni-aware proxy or multi-host connection strings, with short timeouts, retries with backoff and
idempotency keys. Backups with a WAL archive and restore drills (G15); migrations with `lock_timeout` and expand and
contract (E11). Monitoring: connections by state, pool waits, replication lag, Patroni leader changes, etcd health.
And drills: switchovers in working hours, isolation and crash tests in staging, measuring the time without a primary
and lost writes. In a lab those were about 1.5 seconds for a switchover, about 30 for a crash, and zero lost writes
with `synchronous_mode`.

**Follow-ups.** *Managed instead?* The same questions apply: what does failover take, what can it lose, what does the
connection limit look like. *Kubernetes?* Operators such as Patroni-based ones work, with the store often being the
Kubernetes API.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Connection cost (measured) | new connection per transaction: 94489 -> 1503 a second; 2.6 ms to connect; 1.21 MiB idle |
| `max_connections` (measured) | ordinary roles refused when only reserved slots are left; PgBouncer queued 400 clients on 20 |
| Pool size (measured) | TPC-B-like, 4 CPUs, 200 clients: pool 4 3831, best 16 server connections 6453, 128 5764, direct 1844 |
| Starting point | `(core_count * 2) + effective_spindle_count`, then test (PostgreSQL wiki, HikariCP) |
| Transaction pooling | no `SET`, `LISTEN`, SQL `PREPARE`, session advisory locks across transactions; one core per PgBouncer |
| Patroni | leader lock with lease: `ttl` 30, `loop_wait` 10, `retry_timeout` 10; demotes without the store |
| Fencing (measured) | never two primaries; isolated primary demoted 23.4 to 17.7 s after the cut |
| Partition, async (measured) | 858 acknowledged writes lost; `synchronous_mode`: 0 |
| Failover time (measured) | switchover 1434 ms with no primary; crash 31.3 s (lease expiry) |
| Clients | `target_session_attrs=read-write` over all hosts, or a Patroni-aware proxy |

## Self-check

1. 40 application instances each keep a pool of 20 connections to a database with `max_connections = 500`. What
   happens during a deploy that briefly doubles the instances, and what would you change?
2. Why did 200 direct connections do worse than a pool of 4 on the TPC-B-like script?
3. An application sets `SET search_path = tenant_42` once per connection and runs through PgBouncer in transaction
   mode. What goes wrong?
4. With `ttl: 30`, `loop_wait: 10` and `retry_timeout: 10`, why does a crashed primary take longer to replace than an
   isolated one is to demote?
5. Your business cannot lose acknowledged orders. What do you change in the lab's Patroni configuration, and what do
   you give up?

<details markdown="1"><summary>Answers</summary>

1. 80 x 20 = 1,600 connections against 500 (computed): new instances are refused, or the database thrashes if the
   limit is raised. Use a pooler between them and the database, smaller per-instance pools, and stagger deploys.
2. Every transaction updates one of 20 branch rows, so 200 backends queue on the same row locks while competing for 4
   CPUs; the extra backends add waiting and context switching, not work.
3. The setting stays on the server connection it ran on; later transactions of that client may run on other server
   connections without it, and other clients may inherit it. Use `SET LOCAL` per transaction, a role or database
   setting, or schema-qualified names.
4. The isolated primary notices that it cannot renew its lease (after `retry_timeout` retries in its loop) and demotes
   itself; after a crash nobody releases the lock, so the others wait for the lease to expire (`ttl`).
5. `synchronous_mode: true` (and `synchronous_mode_strict: true` if writes must stop rather than go unreplicated).
   You give up commit latency and, with strict mode, write availability when no synchronous standby is available.

</details>

## Sources

- PostgreSQL 18 documentation: "How Connections Are Established" (process per user), "Connections and Authentication" (`max_connections`,
  `superuser_reserved_connections`, `reserved_connections`), "Connection Strings" and `target_session_attrs` in
  libpq. <https://www.postgresql.org/docs/18/connect-estab.html>, <https://www.postgresql.org/docs/18/runtime-config-connection.html>,
  <https://www.postgresql.org/docs/18/libpq-connect.html>
- PostgreSQL wiki, "Number Of Database Connections" (the knee, the starting formula, why there is no built-in pooler).
  <https://wiki.postgresql.org/wiki/Number_Of_Database_Connections>
- HikariCP wiki, "About Pool Sizing". <https://github.com/brettwooldridge/HikariCP/wiki/About-Pool-Sizing>
- PgBouncer documentation: configuration (`pool_mode`, `default_pool_size`, `max_client_conn`, `auth_type`,
  `so_reuseport`, `max_prepared_statements`) and features (pooling modes and the feature table).
  <https://www.pgbouncer.org/config.html>, <https://www.pgbouncer.org/features.html>
- Patroni documentation: dynamic configuration (`ttl`, `loop_wait`, `retry_timeout` and their rule), YAML
  configuration, replication modes (`synchronous_mode`, `synchronous_mode_strict`), FAQ (demotion when the store is
  unreachable, lease expiry), REST API (`/primary`), watchdog, DCS failsafe mode. <https://patroni.readthedocs.io/en/latest/dynamic_configuration.html>,
  <https://patroni.readthedocs.io/en/latest/replication_modes.html>, <https://patroni.readthedocs.io/en/latest/faq.html>,
  <https://patroni.readthedocs.io/en/latest/rest_api.html>, <https://patroni.readthedocs.io/en/latest/watchdog.html>
- Lab: `labs/19-disaster-recovery/run-g16.sh`, `ha/Dockerfile`, `ha/roles.py`, `client/dr.py`, runs 5.
