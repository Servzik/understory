"""G11 incident drill: inject a fault, wait for the page, follow a two-step runbook with verification, then build the
timeline and impact from four records and write a postmortem draft (facts only).

  drill.py SCENARIO OUTDIR PROM AM HOOK APP CLIENT ACK VERIFY READ
    SCENARIO  A: a bad deploy (v2 fails one request in three)
              B: a harmless deploy (v1.1), then 40 s later a failing dependency (one request in two fails while the
                 recommendations feature is on): the most recent change is not the cause
              C: the same fault as B, but the responder first reads the most recent error message for READ seconds
    ACK       seconds between the page and the responder acting
    VERIFY    seconds the responder waits for a step to show in the SLI before taking the next step
    READ      seconds scenario C's responder spends reading before acting
    (ACK, VERIFY and READ are lab parameters, not measurements; the costs they cause scale with them.)

The runbook, as a responder would follow it:
  1. If a deploy happened in the 30 minutes before the page, roll it back. Verify.
  2. If the error ratio is still above the page threshold, turn off non-critical features. Verify.
  Verify = traffic flowing and the 10 s error ratio (sli:errors:ratio_rate10s) below the threshold on two polls 1 s
  apart, within VERIFY seconds. "No data" is not success.

Records: the service's change log and error messages (/events, /errors), the client's record of every request
(/results), Prometheus (raw samples with their own timestamps: the failure counter, the recording rules, ALERTS),
the receiver's notifications (/notes, with each alert's startsAt and endsAt). Prometheus's numbers derive from the
service's counter, and the page from Prometheus, so the records are not independent; the client's is. All containers
share the Docker VM's clock; the drill reads time from the receiver (/now). Before the fault it waits until no page
alert is active and the 1 m error ratio is 0. Writes OUTDIR/drill-SCENARIO.json, timeline-SCENARIO.txt and
postmortem-SCENARIO.md, and prints the timeline."""
import datetime, json, sys, time, urllib.parse, urllib.request

SC, OUT, PROM, AM, HOOK, APP, CLIENT = sys.argv[1:8]
ACK, VERIFY, READ = (float(x) for x in sys.argv[8:11])
ALERT, THR = "CheckoutBurnRateFast", 14.4 * 0.01           # page threshold on the error ratio (SLO 99%)
MONTH = 30 * 86400


def get(url, timeout=30):
    with urllib.request.urlopen(url, timeout=timeout) as r:
        return r.read().decode()


def now():
    return float(get(HOOK + "/now"))


def pq(expr, t=None):
    p = {"query": expr}
    if t is not None:
        p["time"] = "%.3f" % t
    d = json.loads(get(PROM + "/api/v1/query?" + urllib.parse.urlencode(p)))
    assert d["status"] == "success", d
    r = d["data"]["result"]
    return float(r[0]["value"][1]) if r else None


def raw(expr, start, end):
    """Raw samples of one series between start and end, with Prometheus's own timestamps."""
    d = json.loads(get(PROM + "/api/v1/query?" + urllib.parse.urlencode(
        {"query": "%s[%ds]" % (expr, int(end - start) + 1), "time": "%.3f" % end})))
    assert d["status"] == "success", d
    out = []
    for s in d["data"]["result"]:
        out += [(float(t), float(v)) for t, v in s["values"]]
    return sorted(x for x in out if x[0] >= start)


def notes():
    return [json.loads(l) for l in get(HOOK + "/notes").splitlines() if l.strip()]


def note_after(t, status):
    for r in notes():
        if r["t"] >= t and r["path"] == "/page":
            for a in r["alerts"]:
                if a["name"] == ALERT and a["status"] == status:
                    return r["t"], a
    return None, None


def wait_note(t, status, limit):
    end = time.time() + limit
    while time.time() < end:
        x, a = note_after(t, status)
        if x:
            return x, a
        time.sleep(0.5)
    return None, None


def events():
    return [json.loads(l) for l in get(APP + "/events").splitlines() if l.strip()]


def act(path):
    get(APP + path)
    return events()[-1]["t"]


def am_active():
    q = urllib.parse.urlencode({"filter": 'alertname="%s"' % ALERT})
    return sum(1 for a in json.loads(get(AM + "/api/v2/alerts?" + q)) if a["status"]["state"] == "active")


def verify(limit):
    """Traffic flowing and the 10 s error ratio below the threshold on two polls 1 s apart; returns (ok, time)."""
    end, good = time.time() + limit, 0
    while time.time() < end:
        v, rps = pq("sli:errors:ratio_rate10s"), pq("sum(rate(http_requests_total[10s]))")
        good = good + 1 if (v is not None and rps and v < THR) else 0
        if good >= 2:
            return True, now()
        time.sleep(1)
    return False, now()


def first_after(series, t0, cond):
    for t, v in series:
        if t > t0 and cond(v):
            return t
    return None


def utc(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%H:%M:%S.%f")[:-4]


# ---- a clean start ---------------------------------------------------------------------------------------------------
w0 = time.time()
while time.time() - w0 < 150 and not (am_active() == 0 and pq("sli:errors:ratio_rate1m") == 0):
    time.sleep(2)
clean = am_active() == 0 and pq("sli:errors:ratio_rate1m") == 0
err0 = {m: v["count"] for m, v in json.loads(get(APP + "/errors")).items()}   # the service's counts are cumulative

# ---- the incident ----------------------------------------------------------------------------------------------------
actions = []
if SC == "A":
    t_fault = act("/admin/deploy?version=v2"); actions.append((t_fault, "change", "deploy v2 (the fault)"))
else:
    t_dep = act("/admin/deploy?version=v1.1"); actions.append((t_dep, "change", "deploy v1.1 (harmless)"))
    time.sleep(40)
    t_fault = act("/admin/dependency?fail=1"); actions.append((t_fault, "change", "recommendations dependency starts failing (the fault)"))
t_page, _ = wait_note(t_fault, "firing", 240)
if t_page is None:
    print("no page within 240 s"); sys.exit(1)
time.sleep(ACK); t_ack = now(); actions.append((t_ack, "responder", "acknowledges the page (%.0f s after it, a lab parameter)" % ACK))
steps = []
recent = [e for e in events() if e["type"] == "deploy" and e["frm"] != e["to"] and t_ack - 1800 <= e["t"] <= t_ack]
ok = False
if SC == "C":
    time.sleep(READ)
    top = max(json.loads(get(APP + "/errors")).items(), key=lambda kv: kv[1]["last"])[0]
    actions.append((now(), "responder", "has read the most recent error message (%.0f s, a lab parameter): %s" % (READ, top)))
    if "recommendations" in top:
        recent = []                  # the message names the dependency (by the drill's design): go to step 2
if recent:
    d = recent[-1]
    t_rb = act("/admin/deploy?version=%s" % d["frm"]); actions.append((t_rb, "runbook 1", "roll back %s to %s" % (d["to"], d["frm"])))
    ok, t_v = verify(VERIFY); steps.append({"step": "rollback", "t": t_rb, "verified": ok, "t_verify": t_v})
    actions.append((t_v, "verify", "error ratio %s the threshold" % ("below" if ok else "still above")))
if not ok:
    t_ff = act("/admin/feature?on=0"); actions.append((t_ff, "runbook 2", "turn off the recommendations feature"))
    ok2, t_v2 = verify(VERIFY); steps.append({"step": "feature off", "t": t_ff, "verified": ok2, "t_verify": t_v2})
    actions.append((t_v2, "verify", "error ratio %s the threshold" % ("below" if ok2 else "still above")))
t_resolved, ra = wait_note(t_fault, "resolved", 240)
time.sleep(6); t_end = now()

# ---- the timeline from the records -----------------------------------------------------------------------------------
cl = json.loads(get(CLIENT + "/results?since=%.3f&until=%.3f" % (t_fault - 1, t_end)))
c500 = raw('http_requests_total{code="500"}', t_fault - 10, t_end)
base = next((v for t, v in reversed(c500) if t <= t_fault), None)
t_visible = first_after(c500, t_fault, lambda v: base is not None and v > base)
r10 = raw("sli:errors:ratio_rate10s", t_fault - 10, t_end); r1m = raw("sli:errors:ratio_rate1m", t_fault - 10, t_end)
t_10s = first_after(r10, t_fault, lambda v: v > THR); t_1m = first_after(r1m, t_fault, lambda v: v > THR)
fir = raw('ALERTS{alertname="%s",alertstate="firing"}' % ALERT, t_fault - 10, t_end)
t_firing = first_after(fir, t_fault, lambda v: v == 1)
t_alert_end = ra["end"] if ra else None              # the resolved alert's endsAt: when Prometheus saw it clear
raw_diff = (c500[-1][1] - base) if (c500 and base is not None) else None
inc = pq('sum(increase(http_requests_total{code="500"}[%ds]))' % int(t_end - t_fault + 4), t_end)
ev = json.loads(get(APP + "/errors"))
evidence = sorted(((m, v["count"] - err0.get(m, 0)) for m, v in ev.items() if v["count"] > err0.get(m, 0)), key=lambda x: -x[1])
mitigated = next((s["t"] for s in steps if s["verified"]), None)
win = t_end - (t_fault - 1)
rate = cl["total"] / win
budget = 0.01 * rate * MONTH                         # failed requests a 99% SLO allows in 30 days at this rate
rows = [(t_fault, "fault", [a for a in actions if a[0] == t_fault][0][2]),
        (cl["first_fail"], "client", "first failed request"),
        (t_visible, "prometheus", "first scrape that shows the new errors"),
        (t_10s, "prometheus", "10 s error ratio above %.3f (rule evaluation)" % THR),
        (t_1m, "prometheus", "1 m error ratio above %.3f (rule evaluation)" % THR),
        (t_firing, "prometheus", ALERT + " firing"), (t_page, "alertmanager", "page received")]
rows += [a for a in actions if a[0] != t_fault and a[1] != "change"]
rows += [(cl["last_fail"], "client", "last failed request"), (t_alert_end, "prometheus", ALERT + " resolved (its endsAt)"),
         (t_resolved, "alertmanager", "resolved notification received")]
if SC in ("B", "C"):
    rows.insert(0, [a for a in actions if a[2].startswith("deploy v1.1")][0])
rows = sorted((r for r in rows if r[0] is not None), key=lambda r: r[0])
res = {"scenario": SC, "clean_start": clean, "t_fault": t_fault, "t_page": t_page, "t_ack": t_ack, "t_visible": t_visible,
       "t_10s": t_10s, "t_1m": t_1m, "t_firing": t_firing, "t_alert_end": t_alert_end, "t_resolved": t_resolved,
       "steps": steps, "client": cl, "window": win, "rate": rate, "prom_raw_diff": raw_diff, "prom_increase": inc,
       "evidence": evidence, "t_mitigated": mitigated, "budget_share": cl["failed"] / budget, "ack": ACK,
       "verify": VERIFY, "read": READ}
open("%s/drill-%s.json" % (OUT, SC), "w").write(json.dumps(res, indent=1))
lines = ["%s  %+7.1f s  %-12s %s" % (utc(t), t - t_fault, who, what) for t, who, what in rows]
open("%s/timeline-%s.txt" % (OUT, SC), "w").write("\n".join(lines) + "\n")
print("    clean start (no active page, 1 m error ratio 0): %s" % clean)
for l in lines:
    print("   ", l)
d = lambda a, b: ("%.1f s" % (b - a)) if (a is not None and b is not None) else "n/a"
print("    detection: fault -> page %s (-> first scrape %s, -> 10 s ratio %s, -> 1 m ratio %s, -> firing %s; firing -> page %s)" % (
    d(t_fault, t_page), d(t_fault, t_visible), d(t_fault, t_10s), d(t_fault, t_1m), d(t_fault, t_firing), d(t_firing, t_page)))
print("    impact: %d of %d requests failed in the %.0f s from the fault to the end (client); Prometheus counter difference %s, increase() %s; %.3f%% of a 30-day 99%% budget at the measured %.1f requests per second" % (
    cl["failed"], cl["total"], win, "%.0f" % raw_diff if raw_diff is not None else "n/a", "%.0f" % inc if inc is not None else "n/a",
    100 * res["budget_share"], rate))
print("    evidence: " + "; ".join("%s (%d)" % e for e in evidence))
print("    steps: " + "; ".join("%s at %+.1f s, %s at %+.1f s" % (s["step"], s["t"] - t_fault, "verified" if s["verified"] else "not effective",
                                                              s["t_verify"] - t_fault) for s in steps))

# ---- the postmortem draft: facts from the records, the rest left to the people who were there ------------------------
md = ["# Postmortem draft: checkout errors (drill %s)" % SC, "",
      "_Generated by the G11 lab from the drill's records. Facts below are measured; every section marked TO WRITE is",
      "for the people involved, and the lab does not invent it._", "",
      "## Summary", "", "TO WRITE: one paragraph, what users saw and for how long.", "",
      "## Impact (measured)", "",
      "- %d of %d checkout requests failed in the %.0f s from the fault to recovery (the client's record)." % (cl["failed"], cl["total"], win),
      "- Prometheus counted %s failed requests in the same window (counter difference)." % ("%.0f" % raw_diff if raw_diff is not None else "n/a"),
      "- Time from the fault to the last failed request: %s." % d(t_fault, cl["last_fail"]),
      "- Error budget used: %.3f%% of a 30-day 99%% budget at the measured %.1f requests per second." % (100 * res["budget_share"], rate), "",
      "## Timeline (UTC, offsets from the fault)", "", "```text"] + lines + ["```", "",
      "## Detection (measured)", "",
      "- Fault to page: %s; fault to the alert firing %s (the 1 m window had to fill), firing to page %s (group_wait)." % (
          d(t_fault, t_page), d(t_fault, t_firing), d(t_firing, t_page)), "",
      "## Evidence kept", ""] + ["- `%s`: %d occurrences" % e for e in evidence] + ["",
      "## Response", ""] + ["- %s at %+.0f s: %s." % (s["step"], s["t"] - t_fault, "verified by the 10 s error ratio" if s["verified"]
                                                        else "the error ratio did not fall within %.0f s; next step" % VERIFY) for s in steps] + ["",
      "## Contributing factors", "", "TO WRITE: what made this possible and what made it worse, without naming a person as the cause.", "",
      "## What went well, what went badly, where we got lucky", "", "TO WRITE.", "",
      "## Action items", "",
      "| Action | Type (for example prevent, mitigate, detect) | Priority | Owner | Tracking ticket | Due |",
      "|---|---|---|---|---|---|",
      "| TO WRITE | | | | | |", ""]
open("%s/postmortem-%s.md" % (OUT, SC), "w").write("\n".join(md))
