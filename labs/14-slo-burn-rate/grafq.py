"""Grafana HTTP helper for the G6 lab (standard library only). The admin password comes from GRAF_PASS.

  grafq.py PORT get PATH                           print HTTP status and body
  grafq.py PORT post PATH JSON                     POST a JSON string; print status and body
  grafq.py PORT dsquery FROM TO INTERVALMS EXPR [INTERVAL]
                                                   one /api/ds/query to datasource uid "prom": print the executed
                                                   query string (Grafana's), frames and data points, or the error
  grafq.py PORT load DASH.json FROM TO INTERVALMS  one request per panel with all its targets, as the browser
                                                   sends them ($handler set to .*); print panels, targets, seconds
  grafq.py PORT wait UID TITLE SECS                poll until dashboard UID has TITLE (or is gone if TITLE is
                                                   __GONE__); print seconds or TIMEOUT
"""
import base64, json, os, sys, time, urllib.error, urllib.request

PORT = sys.argv[1]
AUTH = "Basic " + base64.b64encode(("admin:" + os.environ.get("GRAF_PASS", "admin")).encode()).decode()


def http(method, path, body=None):
    req = urllib.request.Request("http://localhost:%s%s" % (PORT, path), method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": AUTH, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()
    except Exception as e:
        return 0, str(e)


def ds_query(frm, to, interval_ms, targets, interval=None):
    qs = []
    for i, t in enumerate(targets):
        q = {"refId": t.get("refId", chr(65 + i)), "datasource": {"type": "prometheus", "uid": "prom"},
             "expr": t["expr"].replace("$handler", ".*"), "range": True, "intervalMs": interval_ms, "maxDataPoints": 1000}
        if interval:
            q["interval"] = interval
        qs.append(q)
    return http("POST", "/api/ds/query", {"from": str(int(frm) * 1000), "to": str(int(to) * 1000), "queries": qs})


def main():
    cmd, a = sys.argv[2], sys.argv[3:]
    if cmd == "get":
        code, body = http("GET", a[0]); print(code, body)
    elif cmd == "post":
        code, body = http("POST", a[0], json.loads(a[1])); print(code, body)
    elif cmd == "dsquery":
        code, body = ds_query(a[0], a[1], int(a[2]), [{"expr": a[3]}], a[4] if len(a) > 4 else None)
        try:
            r = json.loads(body)["results"]["A"]
        except Exception:
            print("ERROR", code, body[:200]); return
        frames = r.get("frames", [])
        ex = ""
        for f in frames:
            ex = f.get("schema", {}).get("meta", {}).get("executedQueryString", "") or ex
        pts = sum(len(f["data"]["values"][1]) for f in frames if len(f.get("data", {}).get("values", [])) > 1)
        print("%s | frames %d | points %d%s" % (ex.replace("\n", "; "), len(frames), pts, (" | error " + r["error"][:120]) if r.get("error") else ""))
    elif cmd == "load":
        d = json.load(open(a[0]))
        t0 = time.time(); n_t = 0; bad = 0
        for p in d["panels"]:
            code, body = ds_query(a[1], a[2], int(a[3]), p["targets"])
            n_t += len(p["targets"]); bad += code != 200
        print("%d %d %.2f %d" % (len(d["panels"]), n_t, time.time() - t0, bad))
    elif cmd == "wait":
        uid, title, secs = a[0], a[1], float(a[2]); t0 = time.time()
        while time.time() - t0 < secs:
            code, body = http("GET", "/api/dashboards/uid/" + uid)
            if title == "__GONE__" and code == 404:
                print("%.1f" % (time.time() - t0)); return
            if code == 200 and json.loads(body)["dashboard"].get("title") == title:
                print("%.1f" % (time.time() - t0)); return
            time.sleep(0.5)
        print("TIMEOUT")


if __name__ == "__main__":
    main()
