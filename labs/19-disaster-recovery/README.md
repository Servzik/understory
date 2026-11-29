# Lab 19: disaster recovery

Disaster recovery measured on one machine with PostgreSQL (G15), with database reliability to come (G16). Everything
runs in Docker: PostgreSQL primaries, replicas and restores, and a Python client that records every write the
database acknowledged, so data loss is counted rather than inferred.

## Prerequisites

- Docker (Docker Desktop with WSL 2 was used), bash (Git Bash on Windows) and Python 3 on the host, only to read the
  client's JSON (`python3`, `python` or the repository's `.venv`). The client itself runs in a container.
- About 2 GB of free disk for the volumes, and a few free CPUs.
- Images: `postgres:18.7`, `python:3.14.10-slim` (to build `g15-client:lab` from `client/`, with psycopg 3.3.9).

## Part G15: RPO, RTO, failover and fail-back (`run-g15.sh`, runs 11 and 12)

**Status: tested.** `run-g15.sh` (6 checks) passed 6/6 on runs 11 and 12 on 2026-11-29 (PostgreSQL 18.7, psycopg
3.3.9, Docker Desktop 29.9.3 with WSL 2, kernel 6.18.58.1-microsoft-standard-WSL2, a hybrid CPU with 32 logical
CPUs). **Time:** about 4 to 5 minutes.

```bash
bash labs/19-disaster-recovery/run-g15.sh
KEEP=1 bash labs/19-disaster-recovery/run-g15.sh   # keep containers, volumes and the network to explore
```

Containers `g15-p` (primary), `g15-r1` (asynchronous replica), `g15-s` and `g15-s2` (a primary with a synchronous
standby), `g15-b` (a primary for backups), `g15-rst` and `g15-rst2` (restores), the writers `g15-w1` to `g15-w3` and
a name-resolution probe `g15-dns` run on the network `g15-net`; nothing is published to the host. Each primary archives WAL to its own volume
(`g15-arch`, `g15-arch3`, `g15-arch2`), with `archive_timeout` 10 s. `pg/10-replication.sh` runs once on each new
primary: it allows replication connections (trust, lab only) and creates the table the client writes to.
`client/dr.py` writes numbered rows at a fixed rate and logs each acknowledged commit, checks which acknowledged rows
a server has, samples `pg_stat_replication`, and runs SQL. The work folder is
`labs/19-disaster-recovery/out/g15-DATE-TIME/` (acknowledgement logs, summaries, `pg_rewind` and backup logs, the
probe's `dns.log`). Lock file `out/g15.lock`. Times compared with the client's acknowledgements are read from the
containers' clock. The image `g15-client:lab` is kept.

| Section | What it does | Measured (runs 11 and 12) |
|---|---|---|
| 0. Setup | a primary with archiving, `pgbench -s 20` (2,000,000 rows, 307 MB), an asynchronous replica through a slot | loaded in 3169 to 3188 ms; data checksums on |
| 1. Lag | 200 writes a second for 20 s; `replay_lag` sampled for 15 s | median 0.27 to 2.08 ms (max 3.00 to 3.15); commits p50 2.57 to 2.61, p99 5.85 to 7.45 ms |
| 2. Async RPO | the replica cut off, the primary killed after the script's 10 s wait, the replica promoted | 2252 to 2288 acknowledged writes lost, one range over 11.3 to 11.4 s (cut to kill 12.3 to 12.6 s); promoted in 1062 to 1293 ms; acknowledged after the kill under the old name: 0 in run 11 and 0 in run 12; the old name last resolved 611 ms before in run 11 and 643 ms before in run 12, relative to the kill returning |
| 3. Split brain, fail-back | the old primary restarted unfenced; writers on both sides for 5 s; `pg_rewind -R`; the stale slot fixed; a re-clone timed | 250 and 250 acknowledged; rewind 1523 to 1759 ms, re-clone 2069 to 2297 ms; the old primary's 250 writes discarded |
| 4. Synchronous | one synchronous standby: latency; a cut; the standby cut off, then the primary killed under load | p50 5.30 to 5.36, p99 8.47 to 9.39 ms; no commit for 6.2 to 6.8 s in a 6.4 to 6.6 s cut; 0 of 983 to 1081 acknowledged before the kill lost, killed 3.5 to 3.7 s into the second cut, promoted in 1129 to 1196 ms |
| 5. PITR | base backup (2298 to 2413 ms); `DROP TABLE` at a recorded time; restore to just before it; then the primary lost under load and a restore from the archive alone | copy 1587 to 1882 + replay 1242 to 2747 ms; 2,000,000 rows back, all 1531 to 1603 earlier writes present, none later; archive only: 83 to 833 lost from the last 1.5 to 9.0 s |

### Break it

1. Cut the replica off for 30 s in section 2 (`sleep 9.5` after the disconnect; raise the writer's 30 s to 45 s). How
   many writes are lost?
2. Delete the `sed` that rewrites `primary_slot_name` after `pg_rewind`. What does the old primary's log say?
3. With `KEEP=1`, set `synchronous_standby_names` to `g15-s2` without the double quotes in `psql`. What does
   `ALTER SYSTEM` say?
4. Start the backup primary with `archive_timeout=60`. What happens to the archive-only loss?
5. Restore with `recovery_target_inclusive = true`. Does anything change, and why?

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
- **Run 2** passed 3 of 6. The synchronous standby stayed `async`: unquoted, `g15-s2` is a
  syntax error in `synchronous_standby_names`, `ALTER SYSTEM` rejected it and the script discarded the error. The name
  is now double-quoted and the script stops if `ALTER SYSTEM` does not succeed. Both restores failed: the synchronous primary and the
  backup primary archived into the same volume, and WAL files with the same names from two clusters mixed; each
  primary now has its own archive, and a restore that exits is reported at once.
- **Run 3** passed 5 of 6. The point-in-time check found 41 "missing" writes before the target: the target time and
  its Unix form came from two `docker exec` calls about 0.4 s apart; both now come from one statement.
- **Run 4** passed 6 of 6. The writer, still pointed at the dead primary's name, had 2,861 writes acknowledged by the
  promoted replica after the kill; the lab now prints the addresses and that count.
- **Run 5** passed 5 of 6. The fail-back check required `pg_rewind` to beat a re-clone; on 307 MB on one machine
  they tied (1349 and 1345 ms, both including a container start), so the comparison is no longer a check.
- **Review.** An independent review after run 5 found that the synchronous failover had been tested with the
  standby connected, a different failure from section 2's (asynchronous with no cut would lose almost nothing too);
  section 4 now cuts the standby off before killing the primary. The archive-only kill came after the writer had
  finished (its 25 s equalled the `sleep 25`); it now comes 20 s in, and the loss window runs to the kill. Times are
  now compared in the containers' clock, the JSON helper strips carriage returns on every path and needs Python 3,
  `ALTER SYSTEM` is checked, the section 2 window check follows the measured cut, the stale-slot count is printed but
  no longer required, a probe logs how long the dead primary's name still resolves, and lag samples that are NULL are
  skipped rather than counted as 0. Run 6 passed 6 of 6, but its name probe ran a fixed 60 lookups, each slow once the name was gone, and held the run up for about 345 s; it is now bounded to 5 s. Run 7 passed 6 of 6; run 8 failed the synchronous check only on an
  arbitrary floor of 1,000 acknowledged writes (953 on a slower pass), and run 7 had counted writes made after the kill,
  which its client had sent to the promoted standby under the old name. The check now counts only writes acknowledged
  before the kill, needs at least 200, and reports the later ones. Run 9 passed 6 of 6; run 10 failed
  the asynchronous check only on a fixed floor of 1,600 lost writes (1,405 over 11.9 s on a slower pass, about 118
  writes a second); the floors now scale with the window (at least 100 writes a second over it). Runs 11 and 12 are of
  this version.
