# Lab 19: disaster recovery

Disaster recovery measured on one machine with PostgreSQL (G15), with database reliability to come (G16). Everything
runs in Docker: PostgreSQL primaries, replicas and restores, and a Python client that records every write the
database acknowledged, so data loss is counted rather than inferred.

## Prerequisites

- Docker (Docker Desktop with WSL 2 was used), bash (Git Bash on Windows). Nothing else on the host: the client runs
  in a container. Python 3 on the host is used only to read JSON, if present (otherwise the repository's `.venv`).
- About 2 GB of free disk for the volumes, and a few free CPUs.
- Images: `postgres:18.7`, `python:3.14.10-slim` (to build `g15-client:lab` from `client/`, with psycopg 3.3.9).

## Part G15: RPO, RTO, failover and fail-back (`run-g15.sh`, runs 4 and 5)

**Status: tested.** `run-g15.sh` (6 checks) passed 6/6 on runs 4 and 5 on 2026-11-29 (PostgreSQL 18.7, psycopg
3.3.9, Docker Desktop 29.9.3 with WSL 2, kernel 6.18.58.1-microsoft-standard-WSL2, a hybrid CPU with 32 logical
CPUs). **Time:** about 4 to 5 minutes.

```bash
bash labs/19-disaster-recovery/run-g15.sh
KEEP=1 bash labs/19-disaster-recovery/run-g15.sh   # keep containers, volumes and the network to explore
```

Containers `g15-p` (primary), `g15-r1` (asynchronous replica), `g15-s` and `g15-s2` (a primary with a synchronous
standby), `g15-b` (a primary for backups), `g15-rst` and `g15-rst2` (restores) and the writers `g15-w1` to `g15-w3`
run on the network `g15-net`; nothing is published to the host. Each primary archives WAL to its own volume
(`g15-arch`, `g15-arch3`, `g15-arch2`), with `archive_timeout` 10 s. `pg/10-replication.sh` runs once on each new
primary: it allows replication connections (trust, lab only) and creates the table the client writes to.
`client/dr.py` writes numbered rows at a fixed rate and logs each acknowledged commit, checks which acknowledged rows
a server has, samples `pg_stat_replication`, and runs SQL. The work folder is
`labs/19-disaster-recovery/out/g15-DATE-TIME/` (acknowledgement logs, summaries, `pg_rewind` and backup logs). Lock
file `out/g15.lock`.

| Section | What it does | Measured (runs 4 and 5) |
|---|---|---|
| 0. Setup | a primary with archiving, `pgbench -s 20` (2,000,000 rows, 307 MB), an asynchronous replica through a slot | loaded in 1602 to 2263 ms; data checksums on |
| 1. Lag | 200 writes a second for 20 s; `replay_lag` sampled for 15 s | median 0.50 to 0.73 ms (max 0.73 to 1.84); commits p50 0.88 to 1.12, p99 2.31 to 2.62 ms |
| 2. Async RPO | the replica cut off for 10 s, the primary killed, the replica promoted | 2093 to 2130 acknowledged writes lost, one range over 10.5 to 10.6 s; promoted in 676 to 1392 ms; writes acknowledged after the kill under the old name: not recorded in run 4 and 0 in run 5 |
| 3. Split brain, fail-back | the old primary restarted unfenced; writers on both sides for 5 s; `pg_rewind -R`; the stale slot fixed; a re-clone timed | 250 and 250 acknowledged; rewind 773 to 1349 ms, re-clone 1230 to 1345 ms; the old primary's 250 writes discarded |
| 4. Synchronous | one synchronous standby: latency, a 5 s cut, a failover under load | p50 1.92 to 2.00, p99 2.91 to 3.87 ms; no commit for 6.7 to 6.8 s; 0 of 1628 to 1649 lost, promoted in 697 to 1368 ms |
| 5. PITR | base backup (945 to 1558 ms); `DROP TABLE` at a recorded time; restore to just before it; then the primary lost and a restore from the archive alone | copy 746 to 1194 + replay 660 to 1260 ms; 2,000,000 rows back, all 1516 to 1541 earlier writes present, none later; archive only: 242 to 910 lost from the last 2.4 to 9.1 s |

### Break it

1. Cut the replica off for 30 s in section 2 (`sleep 10` after the disconnect). How many writes are lost?
2. Delete the `sed` that rewrites `primary_slot_name` after `pg_rewind`. What does the old primary's log say?
3. Set `synchronous_standby_names` to `g15-s2` without the double quotes. What does `sync_state` show?
4. Start the backup primary with `archive_timeout=60`. What happens to the archive-only loss?
5. Restore with `recovery_target_inclusive = true`. Is the table there?

### What you should now be able to explain

- Why the RPO of asynchronous replication is the lag at the moment of failure, and how to monitor it.
- What synchronous replication costs in latency and availability, and what it guarantees.
- Why an old primary must be fenced, what `pg_rewind` does and what fail-back discards.
- How point-in-time recovery works and what bounds the RPO of a restore from backups.

### What the earlier runs taught

- **Run 1** passed 2 checks, failed 2 and stopped in section 4. The synchronous primary never became ready: with `synchronous_standby_names` set at
  start, the image's initialisation commits waited for a standby that did not exist yet; it is now set with
  `ALTER SYSTEM` once the standby streams. After `pg_rewind` the old primary never streamed: `pg_rewind` had copied
  the new primary's `postgresql.auto.conf`, including its own `primary_slot_name = 'r1'` from when it was a replica,
  a slot that does not exist on the new primary. The lab now creates a slot for it and rewrites the settings, and
  the check counts the stale line.
- **Run 2** passed 3 of 6. The synchronous standby stayed `async`: the name `g15-s2` in
  `synchronous_standby_names` matched only when double-quoted. Both restores failed: the synchronous primary and the
  backup primary archived into the same volume, and WAL files with the same names from two clusters mixed; each
  primary now has its own archive, and a restore that exits is reported at once.
- **Run 3** passed 5 of 6. The point-in-time check found 41 "missing" writes before the target: the target time and
  its Unix form came from two `docker exec` calls about 0.4 s apart; both now come from one statement.
- **Run 4** passed 6 of 6. The writer, still pointed at the dead primary's name, had its writes acknowledged by the
  promoted replica after the kill; the lab now prints the addresses and that count.
- **Run 5** passed 5 of 6. The fail-back check required `pg_rewind` to beat a re-clone; on 307 MB on one machine
  they tied (1349 and 1345 ms, both including a container start), so the comparison is no longer a check.
- **Review.** An independent review is pending.
