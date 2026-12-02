"""L7: rate limiters and an LRU cache. Clocks are injected so tests are deterministic."""
import time
from collections import OrderedDict, deque


class TokenBucket:
    """P7-1 rate tokens a second, up to burst; allow() spends one. O(1) per call."""

    def __init__(self, rate, burst, clock=time.monotonic):
        self.rate, self.burst, self.clock = rate, burst, clock
        self.tokens, self.last = float(burst), clock()

    def allow(self):
        now = self.clock()
        self.tokens = min(self.burst, self.tokens + (now - self.last) * self.rate)
        self.last = now
        if self.tokens >= 1:
            self.tokens -= 1
            return True
        return False


class SlidingWindowLog:
    """P7-2 At most limit requests in any window seconds: keep timestamps of admitted requests. Exact, O(limit)
    memory per key; amortised O(1) per call."""

    def __init__(self, limit, window, clock=time.monotonic):
        self.limit, self.window, self.clock, self.log = limit, window, clock, deque()

    def allow(self):
        now = self.clock()
        while self.log and self.log[0] <= now - self.window:
            self.log.popleft()
        if len(self.log) < self.limit:
            self.log.append(now)
            return True
        return False


class LRU:
    """P7-3 Least-recently-used cache with O(1) get and put (an ordered hash map)."""

    def __init__(self, capacity):
        if capacity <= 0:
            raise ValueError("capacity must be positive")
        self.cap, self.d = capacity, OrderedDict()

    def get(self, k, default=None):
        if k not in self.d:
            return default
        self.d.move_to_end(k)
        return self.d[k]

    def put(self, k, v):
        if k in self.d:
            self.d.move_to_end(k)
        self.d[k] = v
        if len(self.d) > self.cap:
            self.d.popitem(last=False)
