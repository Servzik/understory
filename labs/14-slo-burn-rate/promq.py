"""Small HTTP helper for the G3 and G4 labs (standard library only).

  promq.py PORT q EXPR [TIME]          instant query: one line per series "labels value", EMPTY, or ERROR: msg;
                                       then NOTE: lines for PromQL warnings and infos
  promq.py PORT nhb EXPR               native histogram: populated buckets and median bucket width ratio
  promq.py PORT v EXPR [TIME]          first value only (or EMPTY / ERROR: msg)
  promq.py PORT samples EXPR           raw samples of a range-vector selector: "ts value" lines
  promq.py PORT mem                    force a GC through pprof, then print heap_inuse rss head_series head_chunks
  promq.py PORT wait EXPR OP VAL SECS  poll every 0.5 s until EXPR's first value OP VAL; print seconds or TIMEOUT
  promq.py PORT ready SECS             poll /-/ready; print seconds until HTTP 200, or TIMEOUT
  promq.py - get URL | put URL BODY | post URL [BODY] | delete URL
"""
import json, sys, time, urllib.error, urllib.parse, urllib.request


def http(method, url, body=None, timeout=30):
    req = urllib.request.Request(url, data=body.encode() if body is not None else None, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()
    except Exception as e:  # connection refused while restarting, timeouts
        return 0, str(e)


def query(port, expr, t=None):
    params = {"query": expr}
    if t is not None:
        params["time"] = t
    code, body = http("GET", "http://localhost:%s/api/v1/query?%s" % (port, urllib.parse.urlencode(params)))
    try:
        d = json.loads(body)
    except ValueError:
        return "ERROR", body.strip()[:300]
    if d.get("status") != "success":
        return "ERROR", d.get("error", body)[:300]
    ANN[:] = d.get("warnings", []) + d.get("infos", [])
    return d["data"]["resultType"], d["data"]["result"]


ANN = []  # PromQL warnings and infos of the last query


def fmt_labels(m):
    return "{" + ",".join('%s="%s"' % (k, v) for k, v in sorted(m.items())) + "}"


def first(port, expr, t=None):
    kind, res = query(port, expr, t)
    if kind == "ERROR":
        return "ERROR: " + res
    if kind == "scalar":
        return res[1]
    if not res:
        return "EMPTY"
    r = res[0]
    if "value" in r:
        return r["value"][1]
    if "histogram" in r:
        return "histogram"
    return "EMPTY"


def main():
    port, cmd, args = sys.argv[1], sys.argv[2], sys.argv[3:]
    if cmd == "q":
        kind, res = query(port, args[0], args[1] if len(args) > 1 else None)
        if kind == "ERROR":
            print("ERROR: " + res)
        elif kind == "scalar":
            print(res[1])
        elif not res:
            print("EMPTY")
        else:
            for r in res:
                if "value" in r:
                    print(fmt_labels(r["metric"]), r["value"][1])
                elif "histogram" in r:
                    h = r["histogram"][1]
                    print(fmt_labels(r["metric"]), "native histogram count=%s buckets=%d" % (h["count"], len(h.get("buckets", []))))
                else:
                    print(fmt_labels(r["metric"]), "%d samples" % len(r.get("values", [])))
        for a in ANN:
            print("NOTE: " + a[:200])
    elif cmd == "nhb":  # native histogram: number of populated buckets and median upper/lower bound ratio
        kind, res = query(port, args[0])
        h = res[0]["histogram"][1]
        ratios = sorted(float(b[2]) / float(b[1]) for b in h["buckets"] if float(b[1]) > 0)
        print("%d %.4f" % (len(h["buckets"]), ratios[len(ratios) // 2]))
    elif cmd == "v":
        print(first(port, args[0], args[1] if len(args) > 1 else None))
    elif cmd == "samples":
        kind, res = query(port, args[0])
        if kind == "ERROR" or not res:
            print("EMPTY" if kind != "ERROR" else "ERROR: " + res)
        else:
            for ts, v in res[0].get("values", []):
                print("%.3f %s" % (float(ts), v))
    elif cmd == "mem":
        for _ in range(2):  # two forced GCs, so memory freed by finalisers in the first is released too
            http("GET", "http://localhost:%s/debug/pprof/heap?gc=1" % port, timeout=60)
        _, body = http("GET", "http://localhost:%s/metrics" % port)
        want = ["go_memstats_heap_inuse_bytes", "process_resident_memory_bytes",
                "prometheus_tsdb_head_series", "prometheus_tsdb_head_chunks"]
        vals = {}
        for line in body.splitlines():
            parts = line.split(" ")
            if len(parts) >= 2 and parts[0] in want:
                vals[parts[0]] = float(parts[1])
        print(" ".join("%d" % vals.get(k, -1) for k in want))
    elif cmd == "wait":
        expr, op, val, secs = args[0], args[1], float(args[2]), float(args[3])
        t0 = time.time()
        while time.time() - t0 < secs:
            v = first(port, expr)
            try:
                x = float(v)
                if (op == ">=" and x >= val) or (op == "==" and x == val) or (op == "<=" and x <= val):
                    print("%.1f" % (time.time() - t0))
                    return
            except ValueError:
                if op == "empty" and v == "EMPTY":
                    print("%.1f" % (time.time() - t0))
                    return
            time.sleep(0.5)
        print("TIMEOUT")
    elif cmd == "ready":
        secs, t0 = float(args[0]), time.time()
        while time.time() - t0 < secs:
            code, _ = http("GET", "http://localhost:%s/-/ready" % port, timeout=2)
            if code == 200:
                print("%.1f" % (time.time() - t0))
                return
            time.sleep(0.2)
        print("TIMEOUT")
    elif cmd == "get":
        print(http("GET", args[0])[1])
    elif cmd == "put":
        code, body = http("PUT", args[0], args[1])
        print(code, body.strip())
    elif cmd == "post":
        code, body = http("POST", args[0], args[1] if len(args) > 1 else "")
        print(code, body.strip())
    elif cmd == "delete":
        code, body = http("DELETE", args[0])
        print(code, body.strip())


if __name__ == "__main__":
    main()
