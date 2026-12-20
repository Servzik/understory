"""L12: five reliability exercises. Standard library only. Clocks, readers and probes are injected, so tests are exact."""
import bisect
import collections
import concurrent.futures
import statistics

from retry import HealthState


class LatencyAnomaly:
    """P12-1 Flag unusual latency in a stream. The baseline is the median of the last `window` normal samples, and the
    spread is the median absolute deviation (MAD): unlike a mean and a standard deviation, neither moves much when a few
    samples are extreme. 1.4826 x MAD estimates one standard deviation for normally distributed data.

    An alert needs `need` unusual samples in a row. Unusual samples stay out of the baseline, or a long incident would
    teach the detector that slow is normal; after `relearn` of them in a row the new level is accepted.
    O(window) per sample: the sorted list is kept up to date rather than sorted again."""

    def __init__(self, window=60, k=5.0, need=3, min_samples=20, floor=1.0, relearn=300):
        self.window, self.k, self.need, self.min_samples = window, k, need, min_samples
        self.floor, self.relearn = floor, relearn      # floor: ignore differences smaller than this, in ms
        self.order, self.sorted, self.streak, self.recent = collections.deque(), [], 0, []

    def _learn(self, x):
        self.order.append(x)
        bisect.insort(self.sorted, x)
        if len(self.order) > self.window:
            del self.sorted[bisect.bisect_left(self.sorted, self.order.popleft())]

    def limit(self):
        mid = statistics.median(self.sorted)
        mad = statistics.median(abs(v - mid) for v in self.sorted)
        return mid + max(self.k * 1.4826 * mad, self.floor)

    def observe(self, x):
        """Add one sample; return True while latency is anomalous."""
        if len(self.order) < self.min_samples or x <= self.limit():
            self.streak, self.recent = 0, []
            self._learn(x)
            return False
        self.streak += 1
        self.recent.append(x)
        if self.streak >= self.relearn:
            self.order.clear()
            self.sorted.clear()
            for v in self.recent[-self.window:]:
                self._learn(v)
            self.streak, self.recent = 0, []
            return False
        return self.streak >= self.need


def cpu_times(stat_text):
    """P12-2a (busy, total) jiffies from /proc/stat. idle and iowait count as not busy; guest time is already inside
    user and nice, so only the first eight fields are summed."""
    fields = next(line for line in stat_text.splitlines() if line.startswith("cpu ")).split()[1:9]
    v = [int(x) for x in fields]
    idle = v[3] + (v[4] if len(v) > 4 else 0)
    return sum(v) - idle, sum(v)


def memory_used_percent(meminfo_text):
    """P12-2b Memory in use, from MemAvailable (the kernel's estimate of what programs can still get). MemFree alone
    would count the page cache as used."""
    kb = {line.split(":")[0]: int(line.split()[1]) for line in meminfo_text.splitlines() if ":" in line}
    return 100.0 * (kb["MemTotal"] - kb["MemAvailable"]) / kb["MemTotal"]


class HostMonitor:
    """P12-2c Read CPU and memory on each tick and report a threshold only after `sustain` ticks in a row above it.
    CPU use is a difference between two reads, so the first tick has no CPU figure."""

    def __init__(self, read, cpu_limit=90.0, mem_limit=90.0, sustain=3):
        self.read, self.sustain = read, sustain        # read(path) -> text
        self.limits = {"cpu": cpu_limit, "memory": mem_limit}
        self.prev, self.above = None, {"cpu": 0, "memory": 0}

    def tick(self):
        busy, total = cpu_times(self.read("/proc/stat"))
        values = {"memory": memory_used_percent(self.read("/proc/meminfo"))}
        if self.prev and total > self.prev[1]:
            values["cpu"] = 100.0 * (busy - self.prev[0]) / (total - self.prev[1])
        self.prev = (busy, total)
        alerts = []
        for name, v in values.items():
            self.above[name] = self.above[name] + 1 if v >= self.limits[name] else 0
            if self.above[name] >= self.sustain:
                alerts.append(name)
        return values, sorted(alerts)


class WorkerMonitor:
    """P12-3 Probe many workers at the same time and report only changes of state. A probe that raises or overruns
    `timeout` counts as a failure; HealthState (L8) needs `fall` failures or `rise` successes in a row to change."""

    def __init__(self, workers, probe, timeout=1.0, rise=2, fall=3, parallel=32):
        self.probe, self.timeout = probe, timeout      # probe(worker, timeout) -> bool; must honour its timeout
        self.state = {w: HealthState(rise=rise, fall=fall) for w in workers}
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=min(parallel, max(1, len(workers))))

    def _check(self, worker):
        try:
            return bool(self.probe(worker, self.timeout))
        except Exception:
            return False

    def round(self):
        """Probe everybody once; return [(worker, "down" | "up")] for the workers that changed."""
        workers = list(self.state)
        changed = []
        for w, ok in zip(workers, self.pool.map(self._check, workers)):
            before = self.state[w].up
            if self.state[w].observe(ok) != before:
                changed.append((w, "up" if self.state[w].up else "down"))
        return changed


def find_failed_workers(beats, world, now, stale=10.0, stall=30.0):
    """P12-4 Who is holding up a synchronous job? beats maps rank -> {"beat", "since", "step", "waiting"}: the time of
    the last heartbeat, the time the worker entered its current phase, its step, and whether it is inside a collective.
    Returns (verdict, ranks).

    Order matters. Missing and silent workers come first. If heartbeats are fresh but nothing has moved for `stall`
    seconds, the suspects are the ranks that have not reached the collective where the others wait: the waiting
    ranks are victims, however loudly they complain. If every rank is inside the same collective, no worker is at
    fault: suspect the network or the communication library."""
    missing = sorted(set(range(world)) - set(beats))
    if missing:
        return "never reported", missing
    silent = sorted(r for r, b in beats.items() if now - b["beat"] > stale)
    if silent:
        return "silent", silent
    if now - max(b["since"] for b in beats.values()) < stall:
        return "progressing", []
    place = {r: (b["step"], b["waiting"]) for r, b in beats.items()}
    front = max(place.values())
    behind = sorted(r for r, p in place.items() if p < front)
    return ("not in the collective", behind) if behind else ("all waiting", [])


class RecoveryController:
    """P12-5 Decide what to do when a training job stops. Pure logic: the caller does the restarting.

    - Restart from the newest checkpoint that passes its check, never simply the newest.
    - Progress decides whether restarts are working: a restart that got past the previous failure resets the count.
    - `same_step` failures in a row at one step with the same application error is a bug: stop and tell the owner.
    - Infrastructure failures exclude the node and do not use up the owner's budget, but have their own cap.
    - Back off exponentially between restarts."""

    def __init__(self, valid, max_restarts=3, same_step=2, max_infra=20, base=10, cap=600):
        self.valid = valid                             # valid(checkpoint) -> bool
        self.max_restarts, self.same_step, self.max_infra = max_restarts, same_step, max_infra
        self.base, self.cap = base, cap
        self.app, self.infra, self.delay_n, self.best, self.last = 0, 0, 0, -1, None
        self.repeats, self.excluded = 0, set()

    def on_exit(self, kind, step, checkpoints, reason="", node=None):
        """kind: "done" | "cancelled" | "app" | "infra"; checkpoints: [(step, name)]. Returns a dict with "action"."""
        if kind in ("done", "cancelled"):
            return {"action": "stop", "why": kind}
        if step > self.best:                           # the job got further than ever before
            self.best, self.app, self.delay_n = step, 0, 0
        if kind == "infra":
            self.infra += 1
            if node:
                self.excluded.add(node)
            if self.infra > self.max_infra:
                return {"action": "stop", "why": "too many infrastructure failures"}
        else:
            self.repeats = self.repeats + 1 if self.last == (step, reason) else 1
            self.last = (step, reason)
            if self.repeats >= self.same_step:
                return {"action": "stop", "why": f"same error at step {step}, {self.repeats} times: {reason}"}
            self.app += 1
            if self.app > self.max_restarts:
                return {"action": "stop", "why": "no progress after %d restarts" % self.max_restarts}
        start, rejected = None, []
        for s, name in sorted(checkpoints, reverse=True):
            if self.valid(name):
                start = (s, name)
                break
            rejected.append(name)
        delay = min(self.cap, self.base * 2 ** self.delay_n)
        self.delay_n += 1
        return {"action": "restart", "from_step": start[0] if start else 0, "checkpoint": start and start[1],
                "rejected": rejected, "lost_steps": step - (start[0] if start else 0), "delay": delay,
                "exclude": sorted(self.excluded)}
