"""L6: concurrency in Python: a bounded worker pool, fan-out/fan-in with a deadline, and a race made safe."""
import concurrent.futures
import threading
import time


def pool_map(fn, items, workers=4):
    """P6-1 Apply fn to items with at most `workers` running at once; results in input order; the first exception
    is raised after the pool shuts down."""
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
        return list(ex.map(fn, items))


def fan_out_first(fns, deadline):
    """P6-2 Run callables concurrently; return the first successful result, or raise TimeoutError if none
    succeeds within `deadline` seconds (hedged requests). Remaining work is abandoned (threads cannot be killed:
    the callables must honour their own timeouts)."""
    ex = concurrent.futures.ThreadPoolExecutor(max_workers=len(fns))
    futs = [ex.submit(f) for f in fns]
    try:
        for f in concurrent.futures.as_completed(futs, timeout=deadline):
            if f.exception() is None:
                return f.result()
        raise RuntimeError("all failed")
    except concurrent.futures.TimeoutError:
        raise TimeoutError("no result within %ss" % deadline)
    finally:
        ex.shutdown(wait=False, cancel_futures=True)


class Counter:
    """P6-3 A counter safe for many threads: += on a shared int is a read-modify-write and can lose updates
    without a lock."""

    def __init__(self):
        self.n, self.lock = 0, threading.Lock()

    def incr(self):
        with self.lock:
            self.n += 1


def stop_workers(n, stop_event, tick=0.01):
    """P6-4 Cancellation: n workers loop until stop_event is set; returns the threads so the caller can join them.
    Each checks the event between units of work, so it stops within one tick."""
    done = []

    def w(i):
        while not stop_event.is_set():
            time.sleep(tick)
        done.append(i)
    ts = [threading.Thread(target=w, args=(i,), daemon=True) for i in range(n)]
    for t in ts:
        t.start()
    return ts, done
