"""Loki and Elasticsearch helper for the G8 lab (standard library only).

  logq.py gen OUT.jsonl N SEED             write N JSON log lines (timestamps over the last 50 minutes); print a needle
  logq.py loki-push LPORT FILE [LABEL]     push FILE to Loki with labels service and level (plus LABEL taken from each
                                           line's field of that name); print lines in accepted and in rejected
                                           requests, and the first error
  logq.py es-bulk EPORT TARGET FILE OP     bulk-load FILE into Elasticsearch with action OP (index for a plain index,
                                           create for a data stream); @timestamp as an ISO date; print loaded, errors,
                                           first error
  logq.py loki-q LPORT metric|log QUERY    a metric query (instant) or a log query (last hour); print the result and
                                           Loki's statistics: bytes and lines processed, splits, shards, execution time
  logq.py es-q EPORT TARGET JSON           _search with request_cache=false; print hits and "took"
  logq.py loki-seq LPORT RUN               read the run's lines ("run=RUN seq=N") back from Loki; print distinct seq,
                                           duplicates and the missing ranges of 1..600
"""
import json, random, re, sys, time, urllib.error, urllib.parse, urllib.request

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


def es_bulk(port, target, path, op):
    ok = bad = 0; first_err = ""
    buf = []
    def flush():
        nonlocal ok, bad, first_err
        if not buf:
            return
        code, body = http("POST", "http://127.0.0.1:%s/%s/_bulk" % (port, target), "".join(buf), "application/x-ndjson")
        if code != 200:
            bad += len(buf) // 2; first_err = first_err or ("HTTP %s: %s" % (code, body[:300]))
        else:
            for it in json.loads(body)["items"]:
                r = it[op]
                if r.get("error"):
                    bad += 1; first_err = first_err or json.dumps(r["error"])[:300]
                else:
                    ok += 1
        buf.clear()
    for rec, raw in lines(path):
        rec["@timestamp"] = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(rec["ts"])) + (".%03dZ" % int(rec["ts"] % 1 * 1000))
        del rec["ts"]
        buf.append('{"%s":{}}\n' % op); buf.append(json.dumps(rec) + "\n")
        if len(buf) >= 4000:
            flush()
    flush()
    print(ok, bad, first_err or "-")


def loki_q(port, mode, query):
    now = time.time()
    if mode == "metric":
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
    print("%s | bytes processed %s | lines processed %s | splits %s | shards %s | exec %.3f s" % (
        val, summ.get("totalBytesProcessed"), summ.get("totalLinesProcessed"), summ.get("splits"),
        summ.get("shards"), summ.get("execTime", 0)))


def es_q(port, target, body):
    code, out = http("POST", "http://127.0.0.1:%s/%s/_search?request_cache=false" % (port, target), body)
    if code != 200:
        print("ERROR HTTP %s %s" % (code, out[:300])); return
    d = json.loads(out)
    print("%s | took %d ms" % (d["hits"]["total"]["value"], d["took"]))


def loki_seq(port, run):
    now = time.time()
    q = '{service_name="writer"} |= "run=%s "' % run
    url = "http://127.0.0.1:%s/loki/api/v1/query_range?%s" % (port, urllib.parse.urlencode(
        {"query": q, "start": int((now - 3600) * 1e9), "end": int(now * 1e9), "limit": 5000, "direction": "forward"}))
    code, body = http("GET", url)
    if code != 200:
        print("ERROR HTTP %s %s" % (code, body.strip()[:200])); return
    seqs = [int(m.group(1)) for s in json.loads(body)["data"]["result"] for _, l in s["values"]
            for m in [re.search(r"seq=(\d+)", l)] if m]
    got = set(seqs)
    missing = [i for i in range(1, 601) if i not in got]
    ranges, start = [], None
    for i, x in enumerate(missing):
        if start is None:
            start = x
        if i + 1 == len(missing) or missing[i + 1] != x + 1:
            ranges.append("%d-%d" % (start, x) if start != x else str(x)); start = None
    print("%d %d %d %s" % (len(seqs), len(got), len(seqs) - len(got), ",".join(ranges) or "none"))


if __name__ == "__main__":
    c, a = sys.argv[1], sys.argv[2:]
    {"gen": lambda: gen(a[0], int(a[1]), int(a[2])), "loki-push": lambda: loki_push(a[0], a[1], a[2] if len(a) > 2 else None),
     "es-bulk": lambda: es_bulk(a[0], a[1], a[2], a[3]), "loki-q": lambda: loki_q(a[0], a[1], a[2]),
     "es-q": lambda: es_q(a[0], a[1], a[2]), "loki-seq": lambda: loki_seq(a[0], a[1])}[c]()
