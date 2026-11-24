"""Jaeger and Collector helper for the G7 lab (standard library only).

  traceq.py send PORT RUN N                 send N requests to the frontend (n = 1..N); print ok, failed and
                                            connection-retry counts
  traceq.py one PORT RUN N                  send one request; print the response's traceparent chain
  traceq.py stats JPORT RUN                 group the run's spans (all three services) by trace ID; print JSON stats
  traceq.py metric MPORT NAME [K=V ...]     sum a Prometheus-format metric (from a Collector's /metrics)
"""
import collections, json, re, sys, time, urllib.error, urllib.parse, urllib.request


def get(url, timeout=60):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()
    except (urllib.error.URLError, OSError) as e:  # connection refused or timed out
        return 0, str(e)


def traces(jport, service, run):
    """All spans of the run that the Jaeger v3 API returns for traces touching SERVICE, as
    (trace_id, span_id, parent_span_id, service, attributes, is_error) tuples. Jaeger 2.x serves /api/v3
    (OTLP JSON); the parameter names are the current camelCase ones (snake_case aliases are deprecated)."""
    now = time.time()
    fmt = lambda t: time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(t))
    q = urllib.parse.urlencode({"query.serviceName": service, "query.startTimeMin": fmt(now - 3600),
                                "query.startTimeMax": fmt(now + 300), "query.attributes": json.dumps({"lab.run": run}),
                                "query.searchDepth": 5000})
    code, body = get("http://127.0.0.1:%s/api/v3/traces?%s" % (jport, q))
    if code != 200:
        # an empty search answers 404 in some versions; anything else is a real failure
        if code != 404:
            sys.stderr.write("jaeger query for %s failed: HTTP %s %s\n" % (service, code, body[:200]))
        return []
    out, dec, i = [], json.JSONDecoder(), 0
    while i < len(body):
        while i < len(body) and body[i].isspace():
            i += 1
        if i >= len(body):
            break
        obj, i = dec.raw_decode(body, i)
        for rs in obj.get("result", {}).get("resourceSpans", []):
            svc = next((x["value"].get("stringValue") for x in rs["resource"]["attributes"] if x["key"] == "service.name"), "?")
            for ss in rs.get("scopeSpans", []):
                for sp in ss.get("spans", []):
                    attrs = {x["key"]: list(x["value"].values())[0] for x in sp.get("attributes", [])}
                    err = sp.get("status", {}).get("code") in (2, "STATUS_CODE_ERROR")
                    out.append((sp["traceId"], sp["spanId"], sp.get("parentSpanId", ""), svc, attrs, err))
    return out


def main():
    cmd, a = sys.argv[1], sys.argv[2:]
    if cmd == "send":
        port, run, n = a[0], a[1], int(a[2]); okc = bad = retried = 0
        for i in range(1, n + 1):
            for attempt in range(3):  # retry only when no HTTP response came back at all (code 0)
                code, _ = get("http://127.0.0.1:%s/checkout?n=%d&run=%s" % (port, i, run), timeout=30)
                if code != 0:
                    break
                retried += 1; time.sleep(1)
            okc += code == 200; bad += code != 200
        print(okc, bad, retried)
    elif cmd == "one":
        port, run, n = a
        code, body = get("http://127.0.0.1:%s/checkout?n=%s&run=%s" % (port, n, run))
        for hop in json.loads(body)["chain"]:
            print("  %-9s received traceparent %-55s its span's trace ID %s" % (hop["service"], hop["received_traceparent"] or "(none)", hop["trace_id"]))
    elif cmd == "stats":
        jport, run = a
        spans = {}
        for svc in ("frontend", "checkout", "payment"):
            for tid, sid, parent, s_svc, attrs, err in traces(jport, svc, run):
                spans[sid] = (tid, parent, s_svc, attrs, err)
        by = collections.defaultdict(list)
        for tid, parent, svc, attrs, err in spans.values():
            by[tid].append((parent, svc, attrs, err))
        st = collections.Counter()
        for tid, ss in by.items():
            svcs = {svc for _, svc, _, _ in ss}
            err = any(e for _, _, _, e in ss)
            nvals = {int(x["lab.n"]) for _, _, x, _ in ss if "lab.n" in x}
            slow = any(n % 100 == 7 for n in nvals)
            roots = sum(1 for p, _, _, _ in ss if not p)
            # a complete trace: one root span and all six spans (seven with the failed card attempt)
            complete = svcs == {"frontend", "checkout", "payment"} and roots == 1 and len(ss) == (7 if err else 6)
            st["traces"] += 1; st["spans"] += len(ss); st["complete"] += complete
            st["error_traces"] += err; st["complete_error_traces"] += err and complete
            st["slow_traces"] += slow; st["complete_slow_traces"] += slow and complete
            st["payment_only"] += svcs == {"payment"}
            st["frontend_checkout_only"] += svcs == {"frontend", "checkout"}
            st["no_root"] += roots == 0
        print(json.dumps(dict(st), sort_keys=True))
    elif cmd == "metric":
        mport, name, want = a[0], a[1], dict(x.split("=", 1) for x in a[2:])
        code, body = get("http://127.0.0.1:%s/metrics" % mport)
        tot = 0.0
        for line in body.splitlines():
            if not line.startswith(name + "{"):
                continue
            labels = dict(re.findall(r'([A-Za-z_][A-Za-z0-9_]*)="((?:[^"\\]|\\.)*)"', line[len(name):line.rindex("}") + 1]))
            if all(labels.get(k) == v for k, v in want.items()):
                tot += float(line.rsplit(" ", 1)[1])
        print("%.0f" % tot)


if __name__ == "__main__":
    main()
