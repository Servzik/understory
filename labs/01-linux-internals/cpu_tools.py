"""Helpers for the A2 CPU lab. Runs inside a container (see run-a2.sh).

  cpu_tools.py latency BURNERS SECONDS   5 ms CPU tasks every 50 ms while BURNERS processes spin;
                                         prints task latency p50/p99, cgroup throttling and CPU pressure
  cpu_tools.py burn SECONDS               spin one process for SECONDS, then print its CPU seconds
  cpu_tools.py nice SECONDS               two spinning processes on the same CPU, one at nice 10
  cpu_tools.py ctxsw SECONDS              voluntary vs involuntary context switches: a sleeper and a spinner
"""
import multiprocessing as mp
import os
import sys
import time


def spin(until):
    while time.time() < until:
        pass


def busy_ms(ms):
    end = time.perf_counter() + ms / 1000
    while time.perf_counter() < end:
        pass


def cgroup(name):
    try:
        with open(f"/sys/fs/cgroup/{name}") as f:
            return f.read()
    except OSError:
        return ""


def cpu_stat():
    return dict(line.split() for line in cgroup("cpu.stat").splitlines())


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(p * len(xs)))]


def latency(burners, seconds):
    end = time.time() + seconds
    ps = [mp.Process(target=spin, args=(end,)) for _ in range(burners)]
    for p in ps:
        p.start()
    s0 = cpu_stat()
    lat = []
    while time.time() < end - 0.2:
        t0 = time.perf_counter()
        # 5 ms of CPU work measured as process CPU time, so preemption and throttling show as latency
        c0 = time.process_time()
        while time.process_time() - c0 < 0.005:
            pass
        lat.append(time.perf_counter() - t0)
        time.sleep(0.05)
    s1 = cpu_stat()
    for p in ps:
        p.join()
    d = {k: int(s1.get(k, 0)) - int(s0.get(k, 0)) for k in ("nr_periods", "nr_throttled", "throttled_usec")}
    psi = cgroup("cpu.pressure").splitlines()
    print(f"    cpu.max {cgroup('cpu.max').strip()}  burners {burners}: 5 ms task p50 {pct(lat,0.5)*1000:6.1f} ms"
          f"  p99 {pct(lat,0.99)*1000:6.1f} ms  max {max(lat)*1000:6.1f} ms  ({len(lat)} tasks)")
    print(f"    cpu.stat: periods {d['nr_periods']}, throttled {d['nr_throttled']}, throttled time "
          f"{d['throttled_usec']/1e6:.2f} s;  cpu.pressure {psi[0] if psi else 'n/a'}")


def burn(seconds):
    t0 = time.process_time()
    spin(time.time() + seconds)
    print(f"{time.process_time() - t0:.2f}")


def nice_pair(seconds):
    def child(n, q):
        os.nice(n)
        t0 = time.process_time()
        spin(time.time() + seconds)
        q.put((n, time.process_time() - t0))
    q = mp.Queue()
    ps = [mp.Process(target=child, args=(n, q)) for n in (0, 10)]
    for p in ps:
        p.start()
    res = dict(q.get() for _ in ps)
    for p in ps:
        p.join()
    total = res[0] + res[10]
    print(f"    nice 0: {res[0]:.2f} CPU-s ({res[0]/total:.0%})   nice 10: {res[10]:.2f} CPU-s ({res[10]/total:.0%})")


def ctxsw(seconds):
    def sleeper(until):
        while time.time() < until:
            time.sleep(0.001)
    end = time.time() + seconds
    procs = {"sleeper": mp.Process(target=sleeper, args=(end,)),
             "spinner A": mp.Process(target=spin, args=(end,)),
             "spinner B": mp.Process(target=spin, args=(end,))}
    for p in procs.values():
        p.start()
    time.sleep(seconds - 0.3)
    for name, p in procs.items():
        with open(f"/proc/{p.pid}/status") as f:
            st = dict(l.split(":", 1) for l in f if "ctxt" in l)
        print(f"    {name:9s}: voluntary {st['voluntary_ctxt_switches'].strip():>6}   "
              f"involuntary {st['nonvoluntary_ctxt_switches'].strip():>6}")
    for p in procs.values():
        p.join()


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "latency":
        latency(int(sys.argv[2]), float(sys.argv[3]))
    elif mode == "burn":
        burn(float(sys.argv[2]))
    elif mode == "nice":
        nice_pair(float(sys.argv[2]))
    elif mode == "ctxsw":
        ctxsw(float(sys.argv[2]))
