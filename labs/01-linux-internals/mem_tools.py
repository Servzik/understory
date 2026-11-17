"""Helpers for the A3 memory lab. Runs inside a container (see run-a3.sh).

  mem_tools.py overcommit        reserve 1 GiB, then touch it in steps; print VSZ, RSS and minor faults
  mem_tools.py faults FILE       evict FILE from the page cache, read it through mmap twice; print faults
  mem_tools.py pss FILE          two processes map the same file; print RSS and PSS of each
  mem_tools.py cache FILE        read FILE (bigger than the memory limit) and print cgroup memory figures
  mem_tools.py anon MB           allocate and touch MB of anonymous memory, printing progress
  mem_tools.py hold MB SECONDS   allocate MB, touch it, then sleep (used for OOM victim selection)
"""
import mmap
import os
import resource
import sys
import time

MB = 1024 * 1024


def cg(name):
    try:
        with open(f"/sys/fs/cgroup/{name}") as f:
            return f.read().strip()
    except OSError:
        return "n/a"


def memstat():
    d = {}
    for line in cg("memory.stat").splitlines():
        k, v = line.split()
        d[k] = int(v)
    return d


def status(pid="self"):
    with open(f"/proc/{pid}/status") as f:
        return {l.split(":")[0]: l.split(":", 1)[1].strip() for l in f}


def faults():
    r = resource.getrusage(resource.RUSAGE_SELF)
    return r.ru_minflt, r.ru_majflt


def overcommit():
    m = mmap.mmap(-1, 1024 * MB, flags=mmap.MAP_PRIVATE | mmap.MAP_ANONYMOUS)  # private anonymous: address space only
    st = status()
    f0 = faults()[0]
    thp = open("/sys/kernel/mm/transparent_hugepage/enabled").read().strip()
    print(f"    transparent huge pages: {thp}")
    print(f"    reserved 1024 MiB: VmSize {st['VmSize']:>12}  VmRSS {st['VmRSS']:>10}")
    for touched in (256, 512, 1024):
        for off in range(0, touched * MB, 4096):
            m[off] = 1                         # first write to each 4 KiB page allocates it
        st = status()
        print(f"    touched {touched:4d} MiB:  VmSize {st['VmSize']:>12}  VmRSS {st['VmRSS']:>10}  "
              f"minor faults so far {faults()[0] - f0}")


def page_faults(path):
    fd = os.open(path, os.O_RDONLY)
    size = os.fstat(fd).st_size
    os.fsync(fd)                                          # dirty pages cannot be dropped; write them first
    os.posix_fadvise(fd, 0, 0, os.POSIX_FADV_DONTNEED)   # drop this file's pages from the page cache
    for attempt in ("first read (after evict)", "second read"):
        m = mmap.mmap(fd, size, prot=mmap.PROT_READ)
        mn0, mj0 = faults()
        t0 = time.perf_counter()
        s = 0
        for off in range(0, size, 4096):
            s += m[off]
        dt = time.perf_counter() - t0
        mn1, mj1 = faults()
        print(f"    {attempt:22s}: major faults {mj1 - mj0:6d}  minor faults {mn1 - mn0:6d}  {dt*1000:7.1f} ms")
        m.close()
    os.close(fd)


def pss(path):
    fd = os.open(path, os.O_RDONLY)
    size = os.fstat(fd).st_size
    r, w = os.pipe()
    pid = os.fork()
    m = mmap.mmap(fd, size, prot=mmap.PROT_READ)
    for off in range(0, size, 4096):
        _ = m[off]
    if pid == 0:
        os.read(r, 1)
        os._exit(0)
    time.sleep(0.5)
    for who in (os.getpid(), pid):
        with open(f"/proc/{who}/smaps_rollup") as f:
            sm = {l.split(":")[0]: l.split(":")[1].strip() for l in f if ":" in l}
        print(f"    PID {who}: Rss {sm['Rss']:>10}   Pss {sm['Pss']:>10}   (file {size // MB} MiB mapped and read by both)")
    os.write(w, b"x")
    os.waitpid(pid, 0)


def cache(path):
    s0 = memstat()
    with open(path, "rb") as f:
        while f.read(8 * MB):
            pass
    s1 = memstat()
    print(f"    read {os.path.getsize(path) // MB} MiB with memory.max = {int(cg('memory.max')) // MB} MiB")
    print(f"    memory.current {int(cg('memory.current')) // MB} MiB; file (page cache) {s1['file'] // MB} MiB; "
          f"anon {s1['anon'] // MB} MiB")
    print(f"    pages scanned / reclaimed while reading (pgscan/pgsteal): {s1.get('pgscan', 0) - s0.get('pgscan', 0)} / "
          f"{s1.get('pgsteal', 0) - s0.get('pgsteal', 0)}")
    print(f"    memory.events: {cg('memory.events').replace(chr(10), ', ')}")


def anon(mb):
    chunks = []
    for i in range(mb // 16):
        b = bytearray(16 * MB)            # bytearray zero-fills, so every page is touched
        chunks.append(b)
        if (i + 1) % 8 == 0:
            print(f"    allocated {(i + 1) * 16} MiB", flush=True)


def hold(mb, seconds):
    b = bytearray(mb * MB)
    time.sleep(seconds)
    return b


if __name__ == "__main__":
    mode = sys.argv[1]
    if mode == "overcommit":
        overcommit()
    elif mode == "faults":
        page_faults(sys.argv[2])
    elif mode == "pss":
        pss(sys.argv[2])
    elif mode == "cache":
        cache(sys.argv[2])
    elif mode == "anon":
        anon(int(sys.argv[2]))
    elif mode == "hold":
        hold(int(sys.argv[2]), float(sys.argv[3]))
