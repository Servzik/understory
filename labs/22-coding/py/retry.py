"""L8: retries with backoff and jitter, health checks with hysteresis, a small interval scheduler."""
import heapq
import random
import time


class Retryable(Exception):
    """Raise for failures worth retrying (timeouts, 503); anything else is not retried."""


def retry(fn, attempts=5, base=0.1, cap=5.0, sleep=time.sleep, rng=random.random):
    """P8-1 Call fn until it succeeds, up to attempts times, with exponential backoff and full jitter:
    sleep a random time in [0, min(cap, base * 2^n)). Jitter spreads clients so their retries do not arrive
    together. Only Retryable errors are retried."""
    for n in range(attempts):
        try:
            return fn()
        except Retryable:
            if n == attempts - 1:
                raise
            sleep(rng() * min(cap, base * (2 ** n)))


class HealthState:
    """P8-2 A target goes down after `fall` consecutive failures and up after `rise` consecutive successes,
    like HAProxy's fall/rise: one blip does not flap the state."""

    def __init__(self, rise=2, fall=3, up=True):
        self.rise, self.fall, self.up, self.streak = rise, fall, up, 0

    def observe(self, ok):
        if ok == self.up:
            self.streak = 0
            return self.up
        self.streak += 1
        if self.streak >= (self.rise if ok else self.fall):
            self.up, self.streak = ok, 0
        return self.up


def schedule(jobs, until):
    """P8-3 Jobs {name: (start, interval)}; return the (time, name) runs up to `until`, in order, using a heap of
    next-run times: O(r log j) for r runs of j jobs. Ties go to the alphabetically first name."""
    h = [(start, name, interval) for name, (start, interval) in jobs.items()]
    heapq.heapify(h)
    out = []
    while h and h[0][0] <= until:
        t, name, interval = heapq.heappop(h)
        out.append((t, name))
        heapq.heappush(h, (t + interval, name, interval))
    return out
