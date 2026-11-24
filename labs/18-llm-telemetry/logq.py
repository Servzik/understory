"""Loki and Elasticsearch helper for the G8 lab (standard library only).

  logq.py gen OUT.jsonl N SEED          write N JSON log lines (timestamps over the last 50 minutes); print a needle
  logq.py loki-push LPORT FILE [LABEL]  push FILE to Loki with labels service and level (plus LABEL taken from each
                                        line's field of that name, if given); print accepted and rejected lines and
                                        the first error
  logq.py es-bulk EPORT INDEX FILE      bulk-index FILE into Elasticsearch; print indexed docs, errors, first error
  logq.py loki-q LPORT QUERY            instant metric query, or a log query for the last hour; print the result
                                        size and Loki's own statistics (bytes processed, execution time)
  logq.py es-q EPORT INDEX JSON         _count or _search body; print hits and "took"
"""
import json, random, sys, time, urllib.error, urllib.parse, urllib.request

SERVICES = ["checkout", "payment", "catalog", "search", "auth"]
LEVELS = [("info", 0.86), ("warn", 0.08), ("error", 0.05), ("debug", 0.01)]
PATHS = ["/api/cart", "/api/pay", "/api/items", "/api/search", "/api/login", "/api/orders/{id}"]


def http(method, url, body=None, ctype="application/json", timeout=120):
    data = body if isinstance(body, bytes) or body is None else body.encode()
    req = urllib.request.Request(url, data=data, method=method, headers={"Content-Type": ctype})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()
    except (urllib.error.URLError, OSError) as e:
        return 0, str(e)


def gen(out, n, seed):
    rnd = random.Random(seed)
    now = time.time(); start = now - 3000
    needle_i = n // 2
    with open(out, "w", newline="\n") as f:
        for i in range(n):
            lvl = rnd.choices([l for l, _ in LEVELS], [w for _, w in LEVELS])[0]
            svc = rnd.choice(SERVICES)
            status = 500 if lvl == "error" else rnd.choice([200, 200, 200, 201, 204, 404])
            rec = {"ts": start + 3000.0 * i / n, "service": svc, "level": lvl, "method": rnd.choice(["GET", "POST"]),
                   "path": rnd.choice(PATHS), "status": status, "duration_ms": round(rnd.lognormvariate(3, 0.8), 1),
                   "user_id": "u%05d" % rnd.randrange(10000), "order_id": "ord-%08d" % (i * 7919 % 10 ** 8),
                   "trace_id": "%032x" % rnd.getrandbits(128),
                   "msg": "%s %s finished with %d" % (svc, rnd.choice(["request", "call", "job"]), status)}
            f.write(json.dumps(rec) + "\n")
            if i == needle_i:
                needle = rec["order_id"]
    print(needle)


def lines(path):
    with open(path) as f:
        for l in f:
            yield json.loads(l), l.rstrip("\n")


def loki_push(port, path, extra=None):
    ok = bad = 0; first_err = ""
    batch = {}
    def flush():
        nonlocal ok, bad, first_err
        if not batch:
            return
        streams = [{"stream": dict(k), "values": v} for k, v in batch.items()]
        code, body = http("POST", "http://127.0.0.1:%s/loki/api/v1/push" % port, json.dumps({"streams": streams}))
        n = sum(len(v) for v in batch.values())
        if code == 204:
            ok += n
        else:
            bad += n
            first_err = first_err or ("HTTP %s: %s" % (code, body.strip()[:300]))
        batch.clear()
    count = 0
    for rec, raw in lines(path):
        labels = [("service", rec["service"]), ("level", rec["level"])]
        if extra:
            labels.append((extra, str(rec[extra])))
        batch.setdefault(tuple(labels), []).append([str(int(rec["ts"] * 1e9)), raw])
        count += 1
        if count % 2000 == 0:
            flush()
    flush()
    print(ok, bad, first_err or "-")


def es_bulk(port, index, path):
    ok = bad = 0; first_err = ""
    buf = []
    def flush():
        nonlocal ok, bad, first_err
        if not buf:
            return
        code, body = http("POST", "http://127.0.0.1:%s/%s/_bulk" % (port, index), "".join(buf), "application/x-ndjson")
        if code != 200:
            bad += len(buf) // 2; first_err = first_err or ("HTTP %s: %s" % (code, body[:300]))
        else:
            for it in json.loads(body)["items"]:
                r = it["index"]
                if r.get("error"):
                    bad += 1; first_err = first_err or json.dumps(r["error"])[:300]
                else:
                    ok += 1
        buf.clear()
    for rec, raw in lines(path):
        rec["@timestamp"] = int(rec.pop("ts") * 1000)
        buf.append('{"index":{}}\n'); buf.append(json.dumps(rec) + "\n")
        if len(buf) >= 4000:
            flush()
    flush()
    print(ok, bad, first_err or "-")


def loki_q(port, query):
    now = time.time()
    if query.lstrip().startswith(("sum", "count", "rate")):
        url = "http://127.0.0.1:%s/loki/api/v1/query?%s" % (port, urllib.parse.urlencode({"query": query, "time": now}))
    else:
        url = "http://127.0.0.1:%s/loki/api/v1/query_range?%s" % (port, urllib.parse.urlencode(
            {"query": query, "start": int((now - 3600) * 1e9), "end": int(now * 1e9), "limit": 5000}))
    code, body = http("GET", url)
    if code != 200:
        print("ERROR HTTP %s %s" % (code, body.strip()[:300])); return
    d = json.loads(body)["data"]
    summ = d.get("stats", {}).get("summary", {})
    if d["resultType"] == "vector":
        val = d["result"][0]["value"][1] if d["result"] else "EMPTY"
    else:
        val = "%d lines" % sum(len(s["values"]) for s in d["result"])
    print("%s | bytes processed %s | exec %.3f s" % (val, summ.get("totalBytesProcessed"), summ.get("execTime", 0)))


def es_q(port, index, body):
    q = json.loads(body)
    ep = "_count" if "count" in q.pop("_endpoint", "search") else "_search"
    code, out = http("POST", "http://127.0.0.1:%s/%s/%s" % (port, index, ep), json.dumps(q))
    if code != 200:
        print("ERROR HTTP %s %s" % (code, out[:300])); return
    d = json.loads(out)
    if ep == "_count":
        print("%d | took n/a" % d["count"])
    else:
        print("%s | took %d ms" % (d["hits"]["total"]["value"], d["took"]))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"gen": lambda: gen(a[0], int(a[1]), int(a[2])), "loki-push": lambda: loki_push(a[0], a[1], a[2] if len(a) > 2 else None),
     "es-bulk": lambda: es_bulk(a[0], a[1], a[2]), "loki-q": lambda: loki_q(a[0], a[1]),
     "es-q": lambda: es_q(a[0], a[1], a[2])}[c]()
