"""The G15 and G16 labs' client (psycopg 3). HOST is a host name or a libpq connection string (contains "=").

  dr.py write HOST SECONDS RATE START OUTFILE TAG
      insert rows into t (id, tag, payload) at RATE a second against fixed deadlines for SECONDS, ids from START,
      each in its own transaction; after each commit append "id ack_unix_ms commit_ms" to OUTFILE (an acknowledged
      write: the server said it was committed). On an error, count it, wait 50 ms and reconnect. At the end write
      OUTFILE.summary (JSON): attempts, acked, errors, commit latency percentiles, the longest gap between acks.
  dr.py check HOST ACKFILE [BEFORE_MS]
      which acknowledged ids (acked before BEFORE_MS, if given) are present in t on HOST: counts, missing id ranges,
      and the ack times of the first and last missing ids (Unix ms)
  dr.py lag PRIMARY SECONDS
      once a second, read pg_stat_replication on the primary: per standby, bytes between the primary's current WAL
      position and the standby's replayed position, and replay_lag; prints the median and the maximum
  dr.py sql HOST SQL
      run one statement and print the first column of each row
  dr.py hold HOST N SECONDS [DBNAME]
      open N connections, run SELECT 1 on each, and keep them open and idle for SECONDS
  dr.py roles HOST,HOST,... SECONDS OUTFILE
      every 0.1 s, ask each host whether it accepts writes (not in recovery, not read-only by default); append
      "unix_ms host primary|replica|down" to OUTFILE: two "primary" hosts at once is a split brain
"""
import json, statistics, sys, time
import psycopg


def conn(host, dbname="postgres", timeout=3):
    # HOST is a host name, or a full libpq connection string (it contains "="), for example
    # "host=a,b,c target_session_attrs=read-write" to follow whichever server accepts writes
    if "=" in host:
        return psycopg.connect(host + " user=postgres dbname=%s connect_timeout=%d" % (dbname, timeout), autocommit=True)
    return psycopg.connect(host=host, user="postgres", dbname=dbname, connect_timeout=timeout, autocommit=True)


def pct(v, q):
    v = sorted(v)
    return v[min(len(v) - 1, int(q * len(v)))] if v else float("nan")


def write(host, seconds, rate, start, out, tag):
    seconds, rate, start = float(seconds), float(rate), int(start)
    end = time.time() + seconds
    t = time.time(); i = start; acked = errors = 0; lat = []; acks = []
    c = None
    with open(out, "w") as f:
        while time.time() < end:
            try:
                if c is None:
                    c = conn(host)
                t0 = time.time()
                c.execute("INSERT INTO t (id, tag, payload) VALUES (%s, %s, repeat('x', 100))", (i, tag))
                t1 = time.time()
                f.write("%d %d %.3f\n" % (i, int(t1 * 1000), (t1 - t0) * 1000)); f.flush()
                acked += 1; lat.append((t1 - t0) * 1000); acks.append(t1)
            except Exception:
                errors += 1
                try:
                    c and c.close()
                except Exception:
                    pass
                c = None
                time.sleep(0.05)
            i += 1
            t += 1.0 / rate
            time.sleep(max(0.0, t - time.time()))
    gaps = [b - a for a, b in zip(acks, acks[1:])]
    json.dump({"attempts": i - start, "acked": acked, "errors": errors, "p50_ms": pct(lat, .5), "p99_ms": pct(lat, .99),
               "max_ms": max(lat) if lat else None, "max_gap_s": max(gaps) if gaps else None},
              open(out + ".summary", "w"))


def check(host, ackfile, before=None):
    rows = [l.split() for l in open(ackfile) if l.strip()]
    acked = {int(r[0]): int(r[1]) for r in rows if before is None or int(r[1]) < int(before)}
    c = conn(host)
    present = {r[0] for r in c.execute("SELECT id FROM t WHERE id = ANY(%s)", (list(acked),)).fetchall()}
    missing = sorted(set(acked) - present)
    ranges, s = [], None
    for k, m in enumerate(missing):
        if s is None:
            s = m
        if k == len(missing) - 1 or missing[k + 1] != m + 1:
            ranges.append("%d-%d" % (s, m) if s != m else str(s)); s = None
    print(json.dumps({"acked": len(acked), "present": len(present), "missing": len(missing),
                      "ranges": ranges[:5], "nranges": len(ranges),
                      "first_missing_ack_ms": acked[missing[0]] if missing else None,
                      "last_missing_ack_ms": acked[missing[-1]] if missing else None,
                      "last_ack_ms": max(acked.values()) if acked else None}))


def lag(primary, seconds):
    c = conn(primary); b, l = [], []
    for _ in range(int(seconds)):
        for name, by, rl in c.execute(
                "SELECT application_name, pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn), "
                "extract(epoch FROM replay_lag) * 1000 FROM pg_stat_replication").fetchall():
            if by is not None:
                b.append(float(by))
            if rl is not None:   # NULL once a standby has nothing to report: skip it, do not count it as 0
                l.append(float(rl))
        time.sleep(1)
    print(json.dumps({"samples": len(b), "bytes_median": statistics.median(b) if b else None, "bytes_max": max(b) if b else None,
                      "replay_lag_ms_median": statistics.median(l) if l else None, "replay_lag_ms_max": max(l) if l else None}))


def hold(host, n, seconds, dbname="postgres"):
    """open N connections, run SELECT 1 on each, keep them idle for SECONDS"""
    cs = []
    for _ in range(int(n)):
        c = conn(host, dbname); c.execute("SELECT 1"); cs.append(c)
    print("holding %d" % len(cs), flush=True)
    time.sleep(float(seconds))


def roles(hosts, seconds, out):
    """every 0.1 s, ask each host whether it accepts writes; append "unix_ms host primary|replica|down" to OUT.
    One thread per host, so a host that is down (a failed name lookup can take seconds) does not delay the others."""
    import threading
    hosts = hosts.split(","); end = time.time() + float(seconds); lock = threading.Lock(); f = open(out, "w")

    def poll(h):
        c = None
        while time.time() < end:
            try:
                if c is None:
                    c = conn(h, timeout=1)
                r = c.execute("SELECT pg_is_in_recovery() OR current_setting('default_transaction_read_only') = 'on'").fetchone()[0]
                st = "replica" if r else "primary"
            except Exception:
                st = "down"
                try:
                    c and c.close()
                except Exception:
                    pass
                c = None
            with lock:
                f.write("%d %s %s\n" % (int(time.time() * 1000), h, st)); f.flush()
            time.sleep(0.1)

    ts = [threading.Thread(target=poll, args=(h,)) for h in hosts]
    for t in ts:
        t.start()
    for t in ts:
        t.join()
    f.close()


def sql(host, q):
    c = conn(host)
    cur = c.execute(q)
    if cur.description:
        for r in cur.fetchall():
            print(r[0])


if __name__ == "__main__":
    cmd, a = sys.argv[1], sys.argv[2:]
    {"write": write, "check": check, "lag": lag, "sql": sql, "hold": hold, "roles": roles}[cmd](*a)
