#!/usr/bin/env bash
# G1 and G2 lab: SLOs, error budgets and burn-rate alerting on a real Prometheus TSDB filled with seven days
# of synthetic request counters (one sample a minute, 10 requests a second, SLO 99.9%), generated with three
# random seeds, so hours and days of alert behaviour can be evaluated in seconds with range queries.
# Sections: error-budget arithmetic (computed); request-based versus time-based budgets (computed) and latency
# SLIs from histogram buckets (measured); burn-rate expressions against incidents of different speeds, a
# one-minute blip, a gap in the data and a low-traffic service (measured with range queries, which give each
# expression's value at each minute but exercise no alert state and no Alertmanager); a cross-check of the
# range-query method against promtool's rule engine; unit-testing an alert rule with promtool.
# Needs Docker and Python 3. Removes what it creates (KEEP=1 keeps Prometheus on localhost:9093; the work
# folder, with the generated data, rules and tests, is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; C=g1-prom; PORT=9093
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/g1-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
cleanup() { [ "${KEEP:-0}" != 1 ] && docker rm -fv $C >/dev/null 2>&1; true; }
pyw() { "$PY" "$@"; }

section "0. Setup: seven days of synthetic counters, three seeds, backfilled into a Prometheus TSDB"
docker ps -aq --filter name=^$C$ | grep -q . && { bad "a container named $C exists; remove it and run again"; exit 1; }
docker pull -q $PROM >/dev/null || { bad "cannot pull $PROM"; exit 1; }
trap cleanup EXIT
# the data ends at the start of the current hour; backfilling the last few hours is unsafe on a running
# Prometheus (its head block), but here Prometheus starts only after the backfill
END=$(( $(date +%s) / 3600 * 3600 )); START=$(( END - 7 * 86400 )); INC=$(( START + 4 * 86400 ))
echo "$START $INC $END" > "$OUT/times.txt"
cat > "$OUT/gen.py" <<'EOF'
import math, random, sys, os
out, start, inc, end = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
H, D, M = 3600, 86400, 60
# scenario: (requests per minute, background error ratio, [(start offset s, duration s, error ratio)])
SCEN = {
  "baseline":   (600, 0.0005, []),
  "outage":     (600, 0.0005, [(0, 10 * M, 1.0)]),     # 100% errors for 10 minutes (burn 1000x)
  "fast":       (600, 0.0005, [(0, 2 * H, 0.02)]),      # 2% for 2 hours (burn 20x)
  "medium":     (600, 0.0005, [(0, 12 * H, 0.007)]),    # 0.7% for 12 hours (burn 7x)
  "slow":       (600, 0.0005, [(0, 2 * D, 0.002)]),     # 0.2% for 2 days (burn 2x)
  "blip":       (600, 0.0005, [(0, M, 1.0)]),           # one minute of 100% errors
  "gap":        (600, 0.0005, []),                      # no samples for 30 minutes from the incident time
  "lowtraffic": (10 / 60, 0.0, []),                     # about 10 requests an hour; one failed request at inc + 10 min
}
def poisson(lam):
    if lam > 30: return max(0, int(round(random.gauss(lam, math.sqrt(lam)))))
    L, k, p = math.exp(-lam), 0, 1.0
    while True:
        p *= random.random()
        if p <= L: return k
        k += 1
lines = ["# TYPE http_requests counter"]; truth = []
for seed in (1, 2, 3):
    random.seed(seed)
    for name, (rpm, bg, incs) in SCEN.items():
        ok_c = err_c = 0; rows_ok, rows_err = [], []; inc_err = 0
        # each sample at time t + 60 holds the counts up to the end of minute [t, t + 60)
        for t in range(start, end, 60):
            n = poisson(rpm); ratio = bg; inside = False
            for off, dur, r in incs:
                if inc + off <= t < inc + off + dur: ratio, inside = r, True
            e = n if ratio >= 1.0 else (poisson(n * ratio) if n else 0)
            if name == "lowtraffic" and t == inc + 600: n = max(n, 1); e = 1
            e = min(e, n)
            if inside: inc_err += e
            ok_c += n - e; err_c += e
            ts = t + 60
            if name == "gap" and inc <= ts < inc + 30 * M: continue
            rows_ok.append('http_requests_total{scenario="%s",seed="%d",code="200"} %d %d' % (name, seed, ok_c, ts))
            rows_err.append('http_requests_total{scenario="%s",seed="%d",code="500"} %d %d' % (name, seed, err_c, ts))
        lines += rows_ok + rows_err
        truth.append("seed=%d %s rpm=%.3f background=%.4f incident_errors=%d total_requests=%d" % (seed, name, rpm, bg, inc_err, ok_c + err_c))
lines.append("# EOF")
open(os.path.join(out, "data.om"), "w", newline="\n").write("\n".join(lines) + "\n")
open(os.path.join(out, "truth.txt"), "w").write("\n".join(truth) + "\n")
EOF
pyw "$(winpath "$OUT/gen.py")" "$(winpath "$OUT")" "$START" "$INC" "$END"
mkdir -p "$OUT/tsdb"
t0=$(date +%s)
docker run --rm --user "$(id -u):$(id -g)" -v "$(winpath "$OUT"):/w" --entrypoint promtool $PROM tsdb create-blocks-from openmetrics /w/data.om /w/tsdb > "$OUT/backfill.txt" 2>&1 || { bad "backfill failed"; cat "$OUT/backfill.txt"; exit 1; }
docker run -d --name $C -p $PORT:9090 --user "$(id -u):$(id -g)" -v "$(winpath "$OUT"):/w" $PROM --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/w/tsdb >/dev/null
until curl -sf "http://localhost:$PORT/-/ready" >/dev/null 2>&1; do sleep 0.5; done
echo "  $(docker run --rm --entrypoint promtool $PROM --version | head -1 | cut -d'(' -f1); data $(du -h "$OUT/data.om" | cut -f1), $(grep -c '^http' "$OUT/data.om") samples; blocks: $(ls "$OUT/tsdb" | grep -c '^01'); generate and backfill $(( $(date +%s) - t0 )) s"
grep 'seed=1 ' "$OUT/truth.txt" | sed 's/^/  truth: /'
cat > "$OUT/q.py" <<'EOF'
import json, sys, urllib.parse, urllib.request
BASE = "http://localhost:%s/api/v1/" % sys.argv[1]
def get(path, **params):
    with urllib.request.urlopen(BASE + path + "?" + urllib.parse.urlencode(params), timeout=120) as r:
        return json.load(r)["data"]
def instant(expr, t): return get("query", query=expr, time=t)["result"]
def rng(expr, a, b, step=60): return get("query_range", query=expr, start=a, end=b, step=step)["result"]
EOF

section "1. Error-budget arithmetic (computed)"
pyw - <<'EOF' | tee "$OUT/s1.txt"
print("  %-8s %-24s %-14s %-30s %s" % ("SLO", "budget per 30 days", "per 7 days", "failed requests, 10 rps, 30 d", "highest possible burn"))
for slo in (0.99, 0.995, 0.999, 0.9995, 0.9999, 0.99999):
    m = (1 - slo) * 30 * 24 * 60
    print("  %-8s %-24s %-14s %-30s %.0fx (a full outage spends 30 days of budget in %s)" % ("%g%%" % (slo * 100), "%.2f min (%.2f h)" % (m, m / 60), "%.2f min" % ((1 - slo) * 7 * 24 * 60),
          "{:,.0f}".format((1 - slo) * 10 * 86400 * 30), 1 / (1 - slo), "%.0f s" % (m * 60) if m < 1 else "%.1f min" % m))
print("  14.4x is reachable only if 1/(1 - SLO) > 14.4, i.e. SLO above %.2f%%" % (100 * (1 - 1 / 14.4)))
EOF
grep -qE '99.9% +43.20 min \(0.72 h\)' "$OUT/s1.txt" && grep -qE '99.99% +4.32 min' "$OUT/s1.txt" && grep -q 'in 26 s' "$OUT/s1.txt" && grep -q 'above 93.06%' "$OUT/s1.txt" \
  && ok "99.9% over 30 days is a 43.2-minute budget, 99.99% 4.3 minutes; at 99.999% a full outage spends it in 26 s; below 93.06% a 14.4x burn is impossible" || bad "budget arithmetic"

section "2. Request-based versus time-based budgets (computed), and latency SLIs from histogram buckets (measured)"
pyw - <<'EOF' | tee "$OUT/s2.txt"
month_requests = 200 * 86400 * 30; budget = 0.001 * month_requests
for label, rps in (("quiet hour, 60 rps", 60), ("peak hour, 600 rps", 600)):
    failed = rps * 600
    print("  computed: a 10-minute outage at %-19s %8d failed requests = %5.1f%% of a request-based budget (%d); %4.1f%% of a 43.2-minute time-based budget"
          % (label + ":", failed, 100 * failed / budget, budget, 100 * 10 / 43.2))
EOF
# latency histogram: 75% of requests 20-200 ms, 5% 260-290 ms, 20% 300-450 ms; buckets 0.1, 0.25, 0.5, 1 s; SLI threshold 300 ms
cat > "$OUT/latgen.py" <<'EOF'
import sys, random
random.seed(7); f, start = sys.argv[1], int(sys.argv[2])
b = [0.1, 0.25, 0.5, 1.0]; cnt = [0] * 4; total = 0; s = 0.0; out = ["# TYPE req_seconds histogram"]; window = []
for i in range(0, 120):
    t = start + (i + 1) * 60
    for _ in range(600):
        u = random.random()
        v = random.uniform(0.02, 0.2) if u < 0.75 else random.uniform(0.26, 0.29) if u < 0.80 else random.uniform(0.3, 0.45)
        total += 1; s += v
        if 30 <= i < 60: window.append(v)
        for j, le in enumerate(b):
            if v <= le: cnt[j] += 1
    for j, le in enumerate(b): out.append('req_seconds_bucket{le="%s"} %d %d' % (le, cnt[j], t))
    out.append('req_seconds_bucket{le="+Inf"} %d %d' % (total, t)); out.append('req_seconds_count %d %d' % (total, t)); out.append('req_seconds_sum %.3f %d' % (s, t))
open(f, "w", newline="\n").write("\n".join(out) + "\n# EOF\n")
w = sorted(window); q = lambda p: w[int(p * len(w)) - 1]
print("computed from the generated values in the queried 30 minutes: share under 300 ms %.3f; p80 %.3f s, p90 %.3f s, p99 %.3f s" % (sum(1 for v in w if v < 0.3) / len(w), q(0.8), q(0.9), q(0.99)))
EOF
pyw "$(winpath "$OUT/latgen.py")" "$(winpath "$OUT/latency.om")" "$START" | sed 's/^/  /' | tee -a "$OUT/s2.txt"
docker run --rm --user "$(id -u):$(id -g)" -v "$(winpath "$OUT"):/w" --entrypoint promtool $PROM tsdb create-blocks-from openmetrics /w/latency.om /w/tsdb >> "$OUT/backfill.txt" 2>&1
docker restart $C >/dev/null; until curl -sf "http://localhost:$PORT/-/ready" >/dev/null 2>&1; do sleep 0.5; done
pyw - "$PORT" "$(winpath "$OUT/q.py")" "$START" <<'EOF' | tee -a "$OUT/s2.txt"
import sys, runpy
port, qpath, start = sys.argv[1], sys.argv[2], int(sys.argv[3]); sys.argv = ["q", port]; g = runpy.run_path(qpath); t = start + 3600
def v(e):
    try:
        r = g["instant"](e, t); return "%.3f" % float(r[0]["value"][1]) if r else "empty"
    except Exception as ex: return "error: %s" % str(ex)[:80]
print("  measured: good/total with le=\"0.25\": %s; with le=\"0.5\": %s; histogram_fraction(0, 0.3): %s" % (v('sum(rate(req_seconds_bucket{le="0.25"}[30m])) / sum(rate(req_seconds_count[30m]))'),
      v('sum(rate(req_seconds_bucket{le="0.5"}[30m])) / sum(rate(req_seconds_count[30m]))'), v('histogram_fraction(0, 0.3, sum by (le) (rate(req_seconds_bucket[30m])))')))
print("  measured: histogram_quantile 0.8 = %s s, 0.9 = %s s, 0.99 = %s s" % tuple(v('histogram_quantile(%s, sum by (le) (rate(req_seconds_bucket[30m])))' % p) for p in ("0.8", "0.9", "0.99")))
EOF
grep -qE 'le="0.25": 0\.7[4-6][0-9]' "$OUT/s2.txt" && grep -q 'le="0.5": 1.000' "$OUT/s2.txt" && grep -qE 'share under 300 ms 0\.(79|80)' "$OUT/s2.txt" \
  && ok "with no bucket at 300 ms, the 250 ms bucket under-read the true 80% share (about 75%) and the 500 ms bucket over-read it (100%)" || bad "latency SLI"

section "3. Burn-rate expressions over seven days, three seeds (SLO 99.9%)"
cat > "$OUT/burn.py" <<'EOF'
import sys, runpy, statistics as st
port, qpath, start, inc, end = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
sys.argv = ["q", port]; g = runpy.run_path(qpath)
BY = "scenario, seed"
def burn(w): return '((sum by (%s) (rate(http_requests_total{code="500"}[%s])) / sum by (%s) (rate(http_requests_total[%s]))) / 0.001)' % (BY, w, BY, w)
RULES = [
  ("naive 5m: 5m error ratio above 0.1%", "%s > 1" % burn("5m")),
  ("naive 1h: 1h error ratio above 0.1%", "%s > 1" % burn("1h")),
  ("single window: 1h burn above 14.4", "%s > 14.4" % burn("1h")),
  ("two windows: 1h and 5m above 14.4", "%s > 14.4 and %s > 14.4" % (burn("1h"), burn("5m"))),
  ("page: (1h and 5m above 14.4) or (6h and 30m above 6)", "(%s > 14.4 and %s > 14.4) or (%s > 6 and %s > 6)" % (burn("1h"), burn("5m"), burn("6h"), burn("30m"))),
  ("ticket: (1d and 2h above 3) or (3d and 6h above 1)", "(%s > 3 and %s > 3) or (%s > 1 and %s > 1)" % (burn("1d"), burn("2h"), burn("3d"), burn("6h"))),
]
DUR = {"outage": 600, "fast": 7200, "medium": 43200, "slow": 172800, "blip": 60}
budget = 0.001 * 600 * 60 * 24 * 30
def errs(sc, seed, t):
    r = g["instant"]('sum(http_requests_total{scenario="%s",seed="%s",code="500"})' % (sc, seed), t)
    return float(r[0]["value"][1]) if r else 0.0
def episodes(ts):
    eps = []
    for t in ts:
        if eps and t - eps[-1][1] <= 60: eps[-1][1] = t
        else: eps.append([t, t])
    return eps
def rngs(vals, fmt="%.0f"):
    if not vals: return "-"
    a, b = fmt % min(vals), fmt % max(vals)
    return a if a == b else "%s to %s" % (a, b)
a = inc - 3 * 86400
for name, expr in RULES:
    fired = {}
    for s in g["rng"](expr, a, end):
        fired[(s["metric"]["scenario"], s["metric"]["seed"])] = [int(float(x[0])) for x in s["values"]]
    print("  %s" % name)
    base = [len(episodes(fired.get(("baseline", sd), []))) for sd in ("1", "2", "3")]
    print("    baseline, 6 days without an incident: %s firing episodes (seeds 1, 2, 3)" % ", ".join(map(str, base)))
    for sc in ("outage", "fast", "medium", "slow", "blip"):
        det, spent, clr, refire, pre = [], [], [], [], 0
        for sd in ("1", "2", "3"):
            ts = fired.get((sc, sd), [])
            if any(inc - 3600 <= t < inc for t in ts): pre += 1; continue
            after = [t for t in ts if t >= inc]
            if not after: continue
            # the incident's alert: true evaluations from onset to 12 hours after the incident ended
            near = [t for t in after if t <= inc + DUR[sc] + 12 * 3600]; eps = episodes(near)
            det.append((near[0] - inc) / 60); spent.append(100 * (errs(sc, sd, near[0]) - errs(sc, sd, inc)) / budget)
            clr.append((near[-1] + 60 - (inc + DUR[sc])) / 60); refire.append(len(eps))
        lab = "%dm" % (DUR[sc] // 60) if DUR[sc] < 7200 else "%dh" % (DUR[sc] // 3600)
        if pre: print("    %-7s %5s: already firing before the incident in %d of 3 seeds (noise)" % (sc, lab, pre)); continue
        if not det: print("    %-7s %5s: never fired (3 of 3 seeds)" % (sc, lab)); continue
        print("    %-7s %5s: fired %s min after onset in %d of 3 seeds; incident spend by then %s%% of the 30-day budget; last true %s min after the incident ended; %s separate episodes"
              % (sc, lab, rngs(det), len(det), rngs(spent, "%.2f"), rngs(clr), rngs(refire)))
EOF
pyw "$(winpath "$OUT/burn.py")" "$PORT" "$(winpath "$OUT/q.py")" "$START" "$INC" "$END" | tee "$OUT/s3.txt"
cat > "$OUT/edge.py" <<'EOF'
import sys, runpy
port, qpath, inc = sys.argv[1], sys.argv[2], int(sys.argv[3]); sys.argv = ["q", port]; g = runpy.run_path(qpath)
BY = "scenario, seed"
def burn(w, sel=""): return '((sum by (%s) (rate(http_requests_total{code="500"%s}[%s])) / sum by (%s) (rate(http_requests_total{%s}[%s]))) / 0.001)' % (BY, sel, w, BY, sel.lstrip(","), w)
page = "(%s > 14.4 and %s > 14.4) or (%s > 6 and %s > 6)" % (burn("1h"), burn("5m"), burn("6h"), burn("30m"))
def mins(expr, sc, a, b):
    r = [s for s in g["rng"](expr, a, b) if s["metric"].get("scenario", sc) == sc and s["metric"].get("seed", "1") == "1"]
    return [(int(float(x[0])) - inc) // 60 for x in r[0]["values"]] if r else []
low = ',scenario="lowtraffic",seed="1"'
peak = g["rng"](burn("1h", low), inc, inc + 7200)
vals = [float(x[1]) for x in peak[0]["values"]] if peak else []
print("  low traffic (seed 1): 1h burn peaked at %.0fx; the page set fired for %d minutes" % (max(vals) if vals else 0, len(mins(page, "lowtraffic", inc, inc + 7200))))
guard = '(%s) and on (scenario, seed) (sum by (scenario, seed) (increase(http_requests_total{code="500"}[1h])) > 5)' % page
print("    with a minimum-count guard (more than 5 failed requests in the hour, joined on the same labels): fired for %d minutes" % len(mins(guard, "lowtraffic", inc, inc + 7200)))
bad_guard = '(%s) and sum(increase(http_requests_total{code="500"}[1h])) > 5' % page
print("    the same guard without matching labels (the left side has scenario and seed, the right side none): %d series returned anywhere in the incident window" % len(g["rng"](bad_guard, inc, inc + 7200)))
blip = mins(page, "blip", inc, inc + 7200)
print("  blip (seed 1, one minute of 100%% errors): the page set fired from minute %s to %s after onset" % ((blip[0], blip[-1]) if blip else ("-", "-")))
gap = mins(burn("5m", ',scenario="gap",seed="1"'), "gap", inc - 600, inc + 3600)
ab = mins('absent_over_time(http_requests_total{scenario="gap",seed="1"}[5m])', "gap", inc - 600, inc + 3600)
print("  gap (seed 1, no samples from onset for 30 min): the 5m burn expression returned values for %d of the 70 minutes; absent_over_time(...[5m]) returned 1 from minute %s to %s"
      % (len(gap), ab[0] if ab else "-", ab[-1] if ab else "-"))
EOF
pyw "$(winpath "$OUT/edge.py")" "$PORT" "$(winpath "$OUT/q.py")" "$INC" | tee -a "$OUT/s3.txt"
cat > "$OUT/check3.py" <<'EOF'
import re, sys
t = open(sys.argv[1]).read()
def block(name): return re.search(r"  %s[^\n]*\n((?:    [^\n]*\n)+)" % re.escape(name), t).group(1)
def line(name, sc): return re.search(r"    %s\s+\S+: ([^\n]*)" % sc, block(name)).group(1)
def first_num(s, key): m = re.search(key + r" ([0-9.]+)", s); return float(m.group(1)) if m else None
def maxv(s, key):
    m = re.search(key + r" ([0-9.]+)(?: to ([0-9.]+))?", s); return float(m.group(2) or m.group(1)) if m else None
base = lambda name: [int(x) for x in re.search(r"without an incident: ([0-9, ]+) firing", block(name)).group(1).split(", ")]
ok = min(base("naive 5m")) > 50 and max(base("page")) == 0 and max(base("ticket")) == 0 and max(base("two windows")) == 0
ok &= "fired" in line("page", "outage") and maxv(line("page", "outage"), "fired") <= 2
ok &= "in 3 of 3 seeds" in line("page", "fast") and maxv(line("page", "fast"), "fired") <= 60
ok &= "in 3 of 3 seeds" in line("page", "medium") and "never fired" in line("page", "slow") and "in 3 of 3 seeds" in line("ticket", "slow")
ok &= maxv(line("two windows", "outage"), "last true") < first_num(line("single window", "outage"), "last true") / 4
ok &= "already firing" in line("naive 5m", "fast")
low = re.search(r"1h burn peaked at (\d+)x; the page set fired for (\d+) minutes", t); guard = re.search(r"joined on the same labels\): fired for (\d+) minutes", t)
nog = re.search(r"none\): (\d+) series", t); blip = re.search(r"page set fired from minute (\d+) to (\d+)", t)
gap = re.search(r"returned values for (\d+) of the 70 minutes; absent_over_time\(...\[5m\]\) returned 1 from minute (\d+)", t)
ok &= bool(low) and int(low.group(1)) > 14.4 and int(low.group(2)) > 0 and guard and int(guard.group(1)) == 0 and nog and int(nog.group(1)) == 0
ok &= bool(blip) and bool(gap) and int(gap.group(1)) < 70
print("OK" if ok else "NO")
EOF
pyw "$(winpath "$OUT/check3.py")" "$(winpath "$OUT/s3.txt")" > "$OUT/s3-check.txt"
grep -q '^OK' "$OUT/s3-check.txt" \
  && ok "over three seeds, the naive 5m expression fired on Poisson noise many times and the multi-window rules never did; the page set caught the outage at once and the 20x and 7x burns in minutes and hours, left the 2x burn to the ticket set, and paged on a one-minute blip; the 5m window made the outage expression stop far sooner than the 1h window alone; one failed request in a quiet hour paged unless a label-matched minimum-count guard was added; a gap made the burn expression go empty while absent_over_time fired" || bad "burn-rate alerts"

section "4. Cross-check: the range-query method against promtool's rule engine"
# the outage scenario, seed 1, from 70 minutes before onset to 30 minutes after, as promtool input series
pyw - "$(winpath "$OUT/data.om")" "$INC" "$(winpath "$OUT")" <<'EOF'
import sys, os, re
f, inc, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
a, b = inc - 70 * 60, inc + 30 * 60
vals = {"200": [], "500": []}
for line in open(f):
    m = re.match(r'http_requests_total\{scenario="outage",seed="1",code="(\d+)"\} (\d+) (\d+)', line)
    if m and a <= int(m.group(3)) <= b: vals[m.group(1)].append(m.group(2))
rule = """groups:
- name: x
  rules:
  - alert: TwoWindows
    expr: (sum(rate(http_requests_total{code="500"}[1h])) / sum(rate(http_requests_total[1h]))) / 0.001 > 14.4 and (sum(rate(http_requests_total{code="500"}[5m])) / sum(rate(http_requests_total[5m]))) / 0.001 > 14.4
"""
open(os.path.join(out, "xrules.yml"), "w", newline="\n").write(rule)
for m in range(60, 90):
    for exp in ("fire", "none"):
        e = "    exp_alerts:\n    - exp_labels: {}\n" if exp == "fire" else "    exp_alerts: []\n"
        open(os.path.join(out, "x-%d-%s.yml" % (m, exp)), "w", newline="\n").write(
            "rule_files: [xrules.yml]\nevaluation_interval: 1m\ntests:\n- interval: 1m\n  input_series:\n  - series: 'http_requests_total{code=\"200\"}'\n    values: '%s'\n  - series: 'http_requests_total{code=\"500\"}'\n    values: '%s'\n  alert_rule_test:\n  - eval_time: %dm\n    alertname: TwoWindows\n%s"
            % (" ".join(vals["200"]), " ".join(vals["500"]), m, e))
print("  input samples per series (one a minute, 70 before onset to 30 after):", len(vals["200"]))
EOF
XF=none; XL=none
for m in $(seq 60 89); do
  r=$(docker run --rm --user "$(id -u):$(id -g)" -v "$(winpath "$OUT"):/w" -w /w --entrypoint promtool $PROM test rules "x-$m-fire.yml" > "$OUT/x-$m-fire.txt" 2>&1; echo $?)
  if [ "$r" = 0 ]; then [ "$XF" = none ] && XF=$m; XL=$m; fi
done
# the slice starts 70 minutes before onset, so minute 70 of the test is the onset
RQ=$(pyw - "$PORT" "$(winpath "$OUT/q.py")" "$INC" <<'EOF'
import sys, runpy
port, qpath, inc = sys.argv[1], sys.argv[2], int(sys.argv[3]); sys.argv = ["q", port]; g = runpy.run_path(qpath)
e = '(sum(rate(http_requests_total{scenario="outage",seed="1",code="500"}[1h])) / sum(rate(http_requests_total{scenario="outage",seed="1"}[1h]))) / 0.001 > 14.4 and (sum(rate(http_requests_total{scenario="outage",seed="1",code="500"}[5m])) / sum(rate(http_requests_total{scenario="outage",seed="1"}[5m]))) / 0.001 > 14.4'
r = g["rng"](e, inc - 600, inc + 1800)
ts = [(int(float(x[0])) - inc) // 60 for x in r[0]["values"]] if r else []
print("%s %s" % (ts[0], ts[-1]) if ts else "none none")
EOF
)
{
echo "  promtool rule engine on the same samples: TwoWindows firing from test minute $XF to $XL (onset at test minute 70), i.e. $([ "$XF" != none ] && echo "$((XF - 70)) to $((XL - 70))") min after onset"
echo "  range queries on the TSDB: true from $(echo $RQ | cut -d' ' -f1) to $(echo $RQ | cut -d' ' -f2) min after onset"
} | tee "$OUT/s4.txt"
[ "$XF" != none ] && [ "$((XF - 70)) $((XL - 70))" = "$RQ" ] && ok "the rule engine fired over exactly the minutes the range queries reported, so the range-query results stand for the expressions' values (alert state and notification delivery are not exercised)" || bad "cross-check"

section "5. Testing an alert rule with promtool"
cat > "$OUT/rules.yml" <<'EOF'
groups:
- name: slo
  rules:
  - record: slo:error_ratio:rate5m
    expr: sum(rate(http_requests_total{code="500"}[5m])) / sum(rate(http_requests_total[5m]))
  - record: slo:error_ratio:rate1h
    expr: sum(rate(http_requests_total{code="500"}[1h])) / sum(rate(http_requests_total[1h]))
  - alert: FastBurnNoFor
    expr: slo:error_ratio:rate1h > (14.4 * 0.001) and slo:error_ratio:rate5m > (14.4 * 0.001)
    labels: {severity: page}
  - alert: FastBurn
    expr: slo:error_ratio:rate1h > (14.4 * 0.001) and slo:error_ratio:rate5m > (14.4 * 0.001)
    for: 2m
    labels: {severity: page}
EOF
# 600 requests a minute; from minute 61 every request fails. A test expecting the alert firing passes only once it fires.
ptest() { # $1 alert, $2 minute, $3 expectation (fire|none); prints the exit code
  local exp='    exp_alerts: []'; [ "$3" = fire ] && exp=$'    exp_alerts:\n    - exp_labels: {severity: page}'
  printf 'rule_files: [rules.yml]\nevaluation_interval: 1m\ntests:\n- interval: 1m\n  input_series:\n  - series: %s\n    values: %s\n  - series: %s\n    values: %s\n  alert_rule_test:\n  - eval_time: %sm\n    alertname: %s\n%s\n' \
    "'http_requests_total{code=\"200\"}'" "'0+600x60 36000x60'" "'http_requests_total{code=\"500\"}'" "'0x60 600+600x60'" "$2" "$1" "$exp" > "$OUT/t-$1-$2-$3.yml"
  docker run --rm --user "$(id -u):$(id -g)" -v "$(winpath "$OUT"):/w" -w /w --entrypoint promtool $PROM test rules "t-$1-$2-$3.yml" > "$OUT/t-$1-$2-$3.txt" 2>&1; echo $?; }
first() { for m in $(seq 58 70); do [ "$(ptest "$1" $m fire)" = 0 ] && { echo $m; return; }; done; echo none; }
F0=$(first FastBurnNoFor); F2=$(first FastBurn)
NONE60=$(ptest FastBurnNoFor 60 none); BEFORE=$(ptest FastBurn $((F2 - 1)) none); WRONG=$(ptest FastBurn $((F2 - 1)) fire)
WRONGMSG=$(grep -m1 -oE 'FAILED' "$OUT/t-FastBurn-$((F2 - 1))-fire.txt")
{
echo "  every request fails from minute 61; FastBurnNoFor first fires at minute $F0, FastBurn (for: 2m) at minute $F2"
echo "  expecting no FastBurnNoFor at minute 60: exit $NONE60; no FastBurn at minute $((F2 - 1)): exit $BEFORE; FastBurn firing at minute $((F2 - 1)): exit $WRONG (${WRONGMSG:-no FAILED line})"
} | tee "$OUT/s5.txt"
[ "$F0" != none ] && [ "$F2" != none ] && [ $((F2 - F0)) = 2 ] && [ "$NONE60" = 0 ] && [ "$BEFORE" = 0 ] && [ "$WRONG" != 0 ] && [ "$WRONGMSG" = FAILED ] \
  && ok "promtool unit tests pinned the alert's firing minute: the same expression fired 2 minutes later with for: 2m, and a test expecting it a minute early failed with FAILED" || bad "promtool test"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
