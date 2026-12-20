"""Tests for every Python solution in Part L. Run: python -m unittest -v (from this folder)."""
import http.server
import json
import os
import sys
import tempfile
import threading
import time
import unittest
import urllib.error

import apiclient, conc, infra, limits, logs, patterns, reconcile, reliability, retry


class FakeClock:
    def __init__(self, t=0.0):
        self.t = t

    def __call__(self):
        return self.t


def serve(handler):
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, "http://127.0.0.1:%d" % srv.server_address[1]


class Quiet(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass


# ---------------- L3 ----------------
class TestInfra(unittest.TestCase):
    def test_run_ok_and_fail(self):
        rc, out, _ = infra.run([sys.executable, "-c", "print('hi')"], 5)
        self.assertEqual((rc, out.strip()), (0, "hi"))
        rc, _, _ = infra.run([sys.executable, "-c", "import sys; sys.exit(3)"], 5)
        self.assertEqual(rc, 3)

    def test_run_timeout(self):
        rc, _, err = infra.run([sys.executable, "-c", "import time; time.sleep(5)"], 0.5)
        self.assertIsNone(rc); self.assertIn("timeout", err)

    def test_run_no_shell_injection(self):
        rc, out, _ = infra.run([sys.executable, "-c", "import sys; print(sys.argv[1])", "a; echo pwned"], 5)
        self.assertEqual(out.strip(), "a; echo pwned")

    def test_atomic_write(self):
        d = tempfile.mkdtemp(); p = os.path.join(d, "cfg")
        infra.atomic_write(p, "v1"); infra.atomic_write(p, "v2")
        self.assertEqual(open(p).read(), "v2")
        self.assertEqual([f for f in os.listdir(d) if f.startswith(".tmp-")], [])

    def test_check_urls(self):
        class H(Quiet):
            def do_GET(self):
                if self.path == "/slow":
                    time.sleep(1.5)
                self.send_response(503 if self.path == "/bad" else 200); self.end_headers()
        srv, base = serve(H)
        try:
            r = infra.check_urls([base + "/ok", base + "/bad", base + "/slow", "http://127.0.0.1:1/x"], timeout=0.5)
        finally:
            srv.shutdown()
        self.assertEqual(r[base + "/ok"], 200); self.assertEqual(r[base + "/bad"], 503)
        self.assertTrue(str(r[base + "/slow"]).startswith("error")); self.assertTrue(str(r["http://127.0.0.1:1/x"]).startswith("error"))

    def test_follow(self):
        p = os.path.join(tempfile.mkdtemp(), "log")
        open(p, "w").write("old\n")
        got = []

        def reader():
            for ln in infra.follow(p, stop_after=1.5):
                got.append(ln)
        t = threading.Thread(target=reader); t.start(); time.sleep(0.3)
        with open(p, "a") as f:
            f.write("new1\nne"); f.flush(); time.sleep(0.2); f.write("w2\n")
        t.join()
        self.assertEqual(got, ["new1", "new2"])


# ---------------- L5 ----------------
LOG = [
    '10.0.0.1 - - [02/Dec/2026:10:00:01 +0000] "GET /a HTTP/1.1" 200 12 "-" "curl" 0.010',
    '10.0.0.2 - - [02/Dec/2026:10:00:30 +0000] "GET /b HTTP/1.1" 500 0 "-" "curl" 0.200',
    '10.0.0.1 - - [02/Dec/2026:10:01:05 +0000] "POST /a HTTP/1.1" 502 0 "-" "curl" 1.500',
    'garbage line',
    '10.0.0.3 - - [02/Dec/2026:10:01:59 +0000] "GET /a HTTP/1.1" 200 12 "-" "curl" 0.020',
]


class TestLogs(unittest.TestCase):
    def test_summary(self):
        s = logs.summary(LOG)
        self.assertEqual(s["status"], {200: 2, 500: 1, 502: 1}); self.assertEqual(s["top_paths"][0], ("/a", 3))
        self.assertEqual(s["malformed"], 1); self.assertEqual(s["p95"], 1.5)

    def test_errors_per_minute(self):
        self.assertEqual(logs.errors_per_minute(LOG), {"10:00": 1, "10:01": 1})

    def test_merge_sorted(self):
        a = [(1, "a1"), (4, "a4")]; b = [(2, "b2"), (3, "b3"), (9, "b9")]
        self.assertEqual([x[1] for x in logs.merge_sorted(a, b, key=lambda x: x[0])], ["a1", "b2", "b3", "a4", "b9"])

    def test_group_by_request(self):
        g = logs.group_by_request(["req=1 a", "req=2 b", "c", "req=1 d"])
        self.assertEqual(g["1"], ["req=1 a", "req=1 d"]); self.assertEqual(g[None], ["c"])

    def test_empty(self):
        self.assertEqual(logs.summary([])["p95"], None)


# ---------------- L6 ----------------
class TestConc(unittest.TestCase):
    def test_pool_map_bounded(self):
        live = {"now": 0, "max": 0}; lock = threading.Lock()

        def f(x):
            with lock:
                live["now"] += 1; live["max"] = max(live["max"], live["now"])
            time.sleep(0.05)
            with lock:
                live["now"] -= 1
            return x * x
        self.assertEqual(conc.pool_map(f, range(10), workers=3), [x * x for x in range(10)])
        self.assertLessEqual(live["max"], 3)

    def test_fan_out_first(self):
        self.assertEqual(conc.fan_out_first([lambda: (time.sleep(0.5), "slow")[1], lambda: "fast"], 1), "fast")
        with self.assertRaises(TimeoutError):
            conc.fan_out_first([lambda: time.sleep(1)], 0.2)

    def test_counter_with_lock(self):
        c = conc.Counter()
        ts = [threading.Thread(target=lambda: [c.incr() for _ in range(10000)]) for _ in range(8)]
        for t in ts:
            t.start()
        for t in ts:
            t.join()
        self.assertEqual(c.n, 80000)

    def test_stop_workers(self):
        ev = threading.Event(); ts, done = conc.stop_workers(4, ev)
        time.sleep(0.05); ev.set()
        for t in ts:
            t.join(1)
        self.assertEqual(sorted(done), [0, 1, 2, 3])


# ---------------- L7 ----------------
class TestLimits(unittest.TestCase):
    def test_token_bucket(self):
        c = FakeClock(); b = limits.TokenBucket(rate=2, burst=3, clock=c)
        self.assertEqual([b.allow() for _ in range(4)], [True, True, True, False])
        c.t = 0.5; self.assertTrue(b.allow()); self.assertFalse(b.allow())
        c.t = 100; self.assertEqual(sum(b.allow() for _ in range(10)), 3)   # capped at burst

    def test_sliding_window(self):
        c = FakeClock(); w = limits.SlidingWindowLog(limit=2, window=10, clock=c)
        self.assertEqual([w.allow(), w.allow(), w.allow()], [True, True, False])
        c.t = 9.9; self.assertFalse(w.allow()); c.t = 10.0; self.assertTrue(w.allow())

    def test_lru(self):
        l = limits.LRU(2); l.put("a", 1); l.put("b", 2); l.get("a"); l.put("c", 3)
        self.assertEqual((l.get("a"), l.get("b"), l.get("c")), (1, None, 3))
        with self.assertRaises(ValueError):
            limits.LRU(0)


# ---------------- L8 ----------------
class TestRetry(unittest.TestCase):
    def test_retry_until_success(self):
        calls, sleeps = [], []

        def f():
            calls.append(1)
            if len(calls) < 3:
                raise retry.Retryable()
            return "ok"
        self.assertEqual(retry.retry(f, sleep=sleeps.append, rng=lambda: 1.0), "ok")
        self.assertEqual(sleeps, [0.1, 0.2])

    def test_retry_gives_up_and_skips_non_retryable(self):
        with self.assertRaises(retry.Retryable):
            retry.retry(lambda: (_ for _ in ()).throw(retry.Retryable()), attempts=3, sleep=lambda s: None)
        n = []
        with self.assertRaises(KeyError):
            retry.retry(lambda: (n.append(1), {}["x"])[1], sleep=lambda s: None)
        self.assertEqual(len(n), 1)

    def test_backoff_capped(self):
        sleeps = []
        with self.assertRaises(retry.Retryable):
            retry.retry(lambda: (_ for _ in ()).throw(retry.Retryable()), attempts=8, base=1, cap=5, sleep=sleeps.append, rng=lambda: 1.0)
        self.assertEqual(max(sleeps), 5)

    def test_health_hysteresis(self):
        h = retry.HealthState(rise=2, fall=3)
        self.assertEqual([h.observe(x) for x in [False, False, True, False, False, False, True, True]],
                         [True, True, True, True, True, False, False, True])

    def test_schedule(self):
        self.assertEqual(retry.schedule({"b": (0, 5), "a": (0, 10)}, 10),
                         [(0, "a"), (0, "b"), (5, "b"), (10, "a"), (10, "b")])


# ---------------- L10 ----------------
class TestAPI(unittest.TestCase):
    def test_paginate(self):
        data = list(range(7))

        def fetch(url):
            q = dict(p.split("=") for p in url.split("?")[1].split("&"))
            start = int(q.get("cursor", 0)); n = int(q["limit"]); nxt = start + n
            return 200, {}, {"items": data[start:nxt], "next": str(nxt) if nxt < len(data) else None}
        self.assertEqual(list(apiclient.paginate("http://x/items", page_size=3, fetch=fetch)), data)

    def test_429_retry_after(self):
        calls, sleeps = [], []

        def fetch(url):
            calls.append(1)
            if len(calls) < 3:
                raise urllib.error.HTTPError(url, 429, "slow down", {"Retry-After": "2"}, None)
            return 200, {}, {"ok": True}
        self.assertEqual(apiclient.call_with_429("http://x", sleep=sleeps.append, fetch=fetch)[2], {"ok": True})
        self.assertEqual(sleeps, [2.0, 2.0])

    def test_404_not_retried(self):
        n = []

        def fetch(url):
            n.append(1); raise urllib.error.HTTPError(url, 404, "nf", {}, None)
        with self.assertRaises(urllib.error.HTTPError):
            apiclient.call_with_429("http://x", sleep=lambda s: None, fetch=fetch)
        self.assertEqual(len(n), 1)

    def test_idempotent_post(self):
        seen, lock = {}, threading.Lock(); state = {"drop_first": True}

        class H(Quiet):
            def do_POST(self):
                key = self.headers["Idempotency-Key"]; body = self.rfile.read(int(self.headers["Content-Length"]))
                with lock:
                    if key not in seen:
                        seen[key] = {"id": len(seen) + 1, "body": json.loads(body)}
                    resp = seen[key]; drop = state["drop_first"]; state["drop_first"] = False
                if drop:                    # the server did the work but the response is lost
                    time.sleep(3); return
                out = json.dumps(resp).encode()
                self.send_response(201); self.send_header("Content-Length", str(len(out))); self.end_headers(); self.wfile.write(out)
        srv, base = serve(H)
        try:
            status, body = apiclient.post_idempotent(base + "/payments", {"amount": 50}, sleep=lambda s: None)
        finally:
            srv.shutdown()
        self.assertEqual((status, body["id"]), (201, 1)); self.assertEqual(len(seen), 1)


# ---------------- L11 ----------------
class TestPatterns(unittest.TestCase):
    def test_first_duplicate(self):
        self.assertEqual(patterns.first_duplicate([3, 1, 4, 1, 3]), 1); self.assertIsNone(patterns.first_duplicate([]))

    def test_top_k(self):
        self.assertEqual(patterns.top_k({"a": 5, "b": 9, "c": 1, "d": 7}, 2), [("b", 9), ("d", 7)])

    def test_merge_intervals(self):
        self.assertEqual(patterns.merge_intervals([[5, 8], [1, 3], [2, 4], [8, 9], [11, 12]]), [[1, 4], [5, 9], [11, 12]])

    def test_deploy_order(self):
        o = patterns.deploy_order({"api": ["db", "cache"], "web": ["api"], "cache": [], "db": []})
        self.assertEqual(o, ["cache", "db", "api", "web"])
        with self.assertRaises(ValueError) as e:
            patterns.deploy_order({"a": ["b"], "b": ["c"], "c": ["a"], "d": []})
        self.assertIn("['a', 'b', 'c']", str(e.exception))

    def test_max_in_window(self):
        self.assertEqual(patterns.max_in_window([0, 1, 2, 10, 11, 12, 13], 5), 4)
        self.assertEqual(patterns.max_in_window([], 5), 0)


class TestReconcile(unittest.TestCase):
    def site(self, **kw):
        w = {'name': 'shop', 'namespace': 'web', 'replicas': 2, 'generation': 1}
        w.update(kw)
        return w

    def test_first_pass_adds_finalizer_and_creates_children(self):
        w, actual = self.site(), {}
        verbs = [a[0] for a in reconcile.plan(w, actual)]
        self.assertEqual(verbs, ['add-finalizer', 'create', 'create', 'create'])

    def test_idempotent(self):
        w, actual = self.site(), {}
        reconcile.apply(reconcile.plan(w, actual), w, actual)
        self.assertEqual(reconcile.plan(w, actual), [])

    def test_server_defaults_do_not_cause_updates(self):
        w, actual = self.site(), {}
        reconcile.apply(reconcile.plan(w, actual), w, actual)
        actual[('Deployment', 'web', 'shop')]['progressDeadlineSeconds'] = 600   # defaulted by the API server
        self.assertEqual(reconcile.plan(w, actual), [])

    def test_drift_is_repaired(self):
        w, actual = self.site(), {}
        reconcile.apply(reconcile.plan(w, actual), w, actual)
        actual[('Deployment', 'web', 'shop')]['replicas'] = 5
        del actual[('Service', 'web', 'shop')]
        plan = reconcile.plan(w, actual)
        self.assertEqual(sorted((a[0], a[1][0]) for a in plan), [('create', 'Service'), ('update', 'Deployment')])
        reconcile.apply(plan, w, actual)
        self.assertEqual(actual[('Deployment', 'web', 'shop')]['replicas'], 2)

    def test_spec_change_updates_owned_object(self):
        w, actual = self.site(), {}
        reconcile.apply(reconcile.plan(w, actual), w, actual)
        w['replicas'] = 3
        self.assertEqual([(a[0], a[1][0]) for a in reconcile.plan(w, actual)], [('update', 'Deployment')])

    def test_deletion_cleans_external_state_then_removes_finalizer(self):
        w, actual = self.site(), {}
        reconcile.apply(reconcile.plan(w, actual), w, actual)
        w['deletionTimestamp'] = '2026-12-05T00:00:00Z'
        plan = reconcile.plan(w, actual)
        self.assertEqual([a[0] for a in plan], ['delete', 'remove-finalizer'])
        reconcile.apply(plan, w, actual)
        self.assertNotIn(('ConfigMap', 'registry', 'web-shop'), actual)
        self.assertEqual(w['finalizers'], [])
        self.assertEqual(reconcile.plan(w, actual), [])   # nothing left to do: the API server deletes the object

    def test_status_ready_only_when_caught_up(self):
        w = self.site(generation=3)
        s = reconcile.status(w, {'readyReplicas': 2, 'observedGeneration': 4, 'generation': 5})
        self.assertEqual(s['conditions'][0]['status'], 'False')
        s = reconcile.status(w, {'readyReplicas': 2, 'observedGeneration': 5, 'generation': 5})
        self.assertEqual((s['conditions'][0]['status'], s['observedGeneration']), ('True', 3))


# ---------------- L12 ----------------
def stat(user, idle, iowait=0):
    return f"cpu  {user} 0 0 {idle} {iowait} 0 0 0 500 0\ncpu0 1 1 1 1 1 1 1 1 0 0\n"


def mem(total, free, available):
    return f"MemTotal: {total} kB\nMemFree: {free} kB\nMemAvailable: {available} kB\n"


class TestLatencyAnomaly(unittest.TestCase):
    def steady(self, d, n=60):
        return [d.observe(100 + (i % 5)) for i in range(n)]

    def test_steady_traffic_is_quiet(self):
        self.assertFalse(any(self.steady(reliability.LatencyAnomaly())))

    def test_one_spike_is_not_an_alert_three_are(self):
        d = reliability.LatencyAnomaly()
        self.steady(d)
        self.assertEqual([d.observe(x) for x in (900, 101, 900, 900, 900)], [False, False, False, False, True])

    def test_incident_does_not_become_the_baseline(self):
        d = reliability.LatencyAnomaly()
        self.steady(d)
        self.assertTrue(all([d.observe(900) for _ in range(100)][2:]))
        self.assertLess(d.limit(), 200)

    def test_a_lasting_change_is_learned(self):
        d = reliability.LatencyAnomaly(relearn=50)
        self.steady(d)
        out = [d.observe(300) for _ in range(60)]
        self.assertTrue(out[40])
        self.assertFalse(out[-1])

    def test_mean_and_stddev_would_miss_it(self):
        # Ten slow samples among the last sixty move mean + 3 sd above the slow value itself.
        import statistics as st
        window = [100 + (i % 5) for i in range(50)] + [400] * 10
        self.assertGreater(st.mean(window) + 3 * st.pstdev(window), 400)
        d = reliability.LatencyAnomaly()
        self.assertTrue([d.observe(x) for x in window][-1])

    def test_flat_baseline_uses_the_floor(self):
        d = reliability.LatencyAnomaly(floor=5)
        for _ in range(30):
            d.observe(100)
        self.assertFalse(any(d.observe(104) for _ in range(10)))


class TestHostMonitor(unittest.TestCase):
    def test_cpu_times(self):
        self.assertEqual(reliability.cpu_times(stat(300, 600, 100)), (300, 1000))

    def test_memory_uses_available_not_free(self):
        self.assertEqual(reliability.memory_used_percent(mem(1000, 50, 600)), 40.0)

    def test_cpu_needs_two_reads_and_alert_is_sustained(self):
        reads = iter([stat(0, 0), stat(95, 5), stat(190, 10), stat(285, 15), stat(300, 100)])
        m = reliability.HostMonitor(lambda p: next(reads) if p == "/proc/stat" else mem(1000, 10, 800))
        first, alerts = m.tick()
        self.assertNotIn("cpu", first)
        seen = [m.tick() for _ in range(4)]
        self.assertEqual([round(v["cpu"]) for v, _ in seen], [95, 95, 95, 15])
        self.assertEqual([a for _, a in seen], [[], [], ["cpu"], []])

    def test_idle_counters_that_do_not_move(self):
        m = reliability.HostMonitor(lambda p: stat(5, 5) if p == "/proc/stat" else mem(1000, 10, 800))
        m.tick()
        self.assertNotIn("cpu", m.tick()[0])


class TestWorkerMonitor(unittest.TestCase):
    def test_changes_only_after_fall_and_rise(self):
        down = set()
        m = reliability.WorkerMonitor(["a", "b"], lambda w, t: w not in down, rise=2, fall=3)
        down.add("b")
        self.assertEqual([m.round() for _ in range(4)], [[], [], [("b", "down")], []])
        down.clear()
        self.assertEqual([m.round() for _ in range(2)], [[], [("b", "up")]])

    def test_a_probe_that_raises_is_a_failure(self):
        def probe(w, t):
            raise TimeoutError
        m = reliability.WorkerMonitor(["a"], probe, fall=1)
        self.assertEqual(m.round(), [("a", "down")])

    def test_probes_run_at_the_same_time(self):
        gate = threading.Barrier(8, timeout=10)     # opens only if all 8 probes are running at once
        m = reliability.WorkerMonitor(range(8), lambda w, t: gate.wait() >= 0)
        self.assertEqual(m.round(), [])


class TestFindFailedWorkers(unittest.TestCase):
    def beats(self, **over):
        b = {r: {"beat": 99.0, "since": 50.0, "step": 70, "waiting": True} for r in range(8)}
        for r, v in over.items():
            b[int(r[1:])].update(v)
        return b

    def ask(self, b, now=100.0):
        return reliability.find_failed_workers(b, 8, now)

    def test_frozen_process_is_silent(self):
        self.assertEqual(self.ask(self.beats(r3={"beat": 50.0, "waiting": False})), ("silent", [3]))

    def test_stuck_worker_with_a_fresh_heartbeat(self):
        self.assertEqual(self.ask(self.beats(r3={"waiting": False})), ("not in the collective", [3]))

    def test_a_worker_one_step_behind(self):
        self.assertEqual(self.ask(self.beats(r5={"step": 69})), ("not in the collective", [5]))

    def test_everyone_waiting_is_not_a_worker(self):
        self.assertEqual(self.ask(self.beats()), ("all waiting", []))

    def test_recent_movement_means_progress(self):
        self.assertEqual(self.ask(self.beats(r3={"waiting": False, "since": 95.0})), ("progressing", []))

    def test_missing_worker(self):
        b = self.beats()
        del b[6]
        self.assertEqual(self.ask(b), ("never reported", [6]))


class TestRecoveryController(unittest.TestCase):
    CK = [(20, "c20"), (40, "c40"), (60, "c60")]

    def test_restart_from_the_newest_valid_checkpoint(self):
        c = reliability.RecoveryController(lambda n: n != "c60")
        r = c.on_exit("app", 70, self.CK, "oom")
        self.assertEqual((r["action"], r["from_step"], r["rejected"], r["lost_steps"]), ("restart", 40, ["c60"], 30))

    def test_no_checkpoint_starts_again(self):
        r = reliability.RecoveryController(lambda n: True).on_exit("infra", 70, [], node="n1")
        self.assertEqual((r["from_step"], r["checkpoint"], r["lost_steps"], r["exclude"]), (0, None, 70, ["n1"]))

    def test_the_same_error_at_the_same_step_is_a_bug(self):
        c = reliability.RecoveryController(lambda n: True)
        self.assertEqual(c.on_exit("app", 70, self.CK, "ValueError")["action"], "restart")
        r = c.on_exit("app", 70, self.CK, "ValueError")
        self.assertEqual(r["action"], "stop")
        self.assertIn("step 70", r["why"])

    def test_infrastructure_failures_do_not_use_the_budget(self):
        c = reliability.RecoveryController(lambda n: True, max_restarts=1)
        for i in range(5):
            self.assertEqual(c.on_exit("infra", 70, self.CK, node=f"n{i}")["action"], "restart")
        self.assertEqual(c.on_exit("app", 70, self.CK, "x")["action"], "restart")
        self.assertEqual(c.on_exit("app", 65, self.CK, "y")["action"], "stop")

    def test_backoff_grows_and_progress_resets_it(self):
        c = reliability.RecoveryController(lambda n: True, base=10, cap=30)
        self.assertEqual([c.on_exit("infra", 70, self.CK)["delay"] for _ in range(4)], [10, 20, 30, 30])
        self.assertEqual(c.on_exit("infra", 90, self.CK)["delay"], 10)

    def test_done_and_cancelled_stop(self):
        c = reliability.RecoveryController(lambda n: True)
        self.assertEqual([c.on_exit(k, 120, self.CK)["action"] for k in ("done", "cancelled")], ["stop", "stop"])


if __name__ == "__main__":
    unittest.main()
