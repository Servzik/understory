# Lab 26: distributed systems

Three questions every distributed system has to answer, for chapter A19.

**Status: tested.** 9/9 checks on runs 1 and 2 on 2026-12-20.

```bash
bash labs/26-distributed-systems/run-a19.sh   # Docker; about 30 seconds
```

What it does:

1. **A lock whose holder freezes** (measured). One etcd v3.7.4 in a container. `a19_worker.py` A takes a lock with a
   3-second lease and is frozen with SIGSTOP for 8 seconds. B gets the lock when the lease runs out, and writes. A wakes
   up and writes too. One store takes every write; the other checks a fencing token.
2. **Slow or dead** (simulated, seeded). 200 healthy workers with occasional pauses: false alarms an hour for six timeouts.
3. **Backpressure**. How much TCP accepts on loopback when nobody reads (measured), and three queue limits at 1.5 times
   overload (simulated).

Break it:

1. Set `FREEZE` to 2 seconds in `a19_lab.py`. Does B ever get the lock before A writes?
2. Change the fenced store to compare with `>` instead of `>=`. What happens to a holder that writes twice?
3. Give the clients 5 seconds of patience. Which queue limit is best now?

The container and network `a19-etcd` and `a19` are removed at the end.
