"""Analysis helper for the G10 lab: reads the receiver's notifications (JSON lines, see hook.py) and Prometheus.

  notes.py count   FILE PATH ALERT STATUS SINCE   notifications on PATH with ALERT in STATUS (firing|resolved|any)
                                                   after SINCE, and how many such alerts they carried: "N ALERTS"
  notes.py first   FILE PATH ALERT SINCE          first firing notification for ALERT after SINCE: seconds after
                                                   SINCE, and after the earliest startsAt among its alerts
  notes.py timers  FILE PATH ALERT SINCE          every notification for ALERT after SINCE: seconds after the
                                                   earliest startsAt in the first one, and firing alerts in each
  notes.py deadman FILE STOP                      Watchdog after STOP: firing notifications, the last one and the
                                                   resolved one (s after STOP), and the resolved alert's endsAt
  notes.py load    FILE                           per receiver and alert: notifications, episodes (distinct label
                                                   set and startsAt), resolved episodes, resolved in under 60 s,
                                                   median length (s)
  notes.py prom    PROMURL ALERT START END        Prometheus's own view: firing episodes of ALERT in the ALERTS
                                                   series between START and END (1 s steps) and their lengths

SINCE, STOP, START and END are epoch seconds from the receiver's clock (GET /now)."""
import collections, json, statistics, sys, urllib.parse, urllib.request


def rows(f):
    try:
        return [json.loads(l) for l in open(f, encoding="utf-8") if l.strip()]
    except FileNotFoundError:
        return []


def mine(r, path, name, status="any"):
    if r["path"] != path:
        return []
    return [a for a in r["alerts"] if a["name"] == name and (status == "any" or a["status"] == status)]


def main(cmd, *a):
    if cmd == "count":
        f, path, name, status, since = a
        n = alerts = 0
        for r in rows(f):
            m = mine(r, path, name, status) if r["t"] >= float(since) else []
            if m:
                n += 1; alerts += len(m)
        print(n, alerts)
    elif cmd == "first":
        f, path, name, since = a
        for r in rows(f):
            m = mine(r, path, name, "firing") if r["t"] >= float(since) else []
            if m:
                print("%.1f %.1f" % (r["t"] - float(since), r["t"] - min(x["start"] for x in m)))
                return
        print("none none")
    elif cmd == "timers":
        f, path, name, since = a
        got = [(r, mine(r, path, name)) for r in rows(f) if r["t"] >= float(since)]
        got = [(r, m) for r, m in got if m]
        if not got:
            print("none ;"); return
        t0 = min(x["start"] for x in got[0][1])
        print(" ".join("%.1f" % (r["t"] - t0) for r, _ in got), ";",
              " ".join(str(sum(1 for x in m if x["status"] == "firing")) for _, m in got))
    elif cmd == "deadman":
        f, stop = a[0], float(a[1])
        fr = [r for r in rows(f) if r["t"] >= stop and mine(r, "/deadman", "Watchdog", "firing")]
        rv = [(r, x) for r in rows(f) if r["t"] >= stop for x in mine(r, "/deadman", "Watchdog", "resolved")]
        if not rv:
            print(len(fr), "%.0f" % (max(r["t"] for r in fr) - stop) if fr else "none", "none none"); return
        r, x = rv[0]
        print(len(fr), "%.0f" % (max(r2["t"] for r2 in fr) - stop) if fr else "none",
              "%.0f" % (r["t"] - stop), "%.0f" % (x["end"] - stop))
    elif cmd == "load":
        st = collections.defaultdict(lambda: {"n": 0, "ep": set(), "dur": {}})
        for r in rows(a[0]):
            for name in {x["name"] for x in r["alerts"]}:
                st[(r["path"], name)]["n"] += 1
            for x in r["alerts"]:
                k = (r["path"], x["name"]); ep = (json.dumps(x["labels"], sort_keys=True), x["startsAt"])
                st[k]["ep"].add(ep)
                if x["status"] == "resolved" and x["start"] and x["end"]:
                    st[k]["dur"][ep] = x["end"] - x["start"]
        print("total", len(rows(a[0])))
        for (p, name), v in sorted(st.items()):
            d = sorted(v["dur"].values())
            med = statistics.median(d) if d else -1
            print("row %s %s %d %d %d %d %.0f" % (p, name, v["n"], len(v["ep"]), len(d), sum(1 for x in d if x < 60), med))
    elif cmd == "prom":
        url, name, start, end = a
        q = urllib.parse.urlencode({"query": 'ALERTS{alertname="%s",alertstate="firing"}' % name,
                                    "start": start, "end": end, "step": "1"})
        d = json.load(urllib.request.urlopen("%s/api/v1/query_range?%s" % (url, q), timeout=30))
        assert d["status"] == "success", d
        eps = []
        for s in d["data"]["result"]:
            ts = [float(t) for t, _ in s["values"]]
            run = [ts[0]]
            for t in ts[1:]:
                if t - run[-1] > 1.5:
                    eps.append(run[-1] - run[0] + 1); run = [t]
                else:
                    run.append(t)
            eps.append(run[-1] - run[0] + 1)
        print(len(eps), " ".join("%.0f" % e for e in eps) or "-")
    else:
        raise SystemExit(__doc__)


if __name__ == "__main__":
    main(*sys.argv[1:])
