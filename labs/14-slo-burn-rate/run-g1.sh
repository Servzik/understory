#!/usr/bin/env bash
# G1 and G2 lab: SLOs, error budgets and burn-rate alerting, measured on a real Prometheus TSDB filled with
# seven days of synthetic request counters (one sample a minute, 10 requests a second, SLO 99.9%), so hours
# and days of alert behaviour can be evaluated in seconds. Sections: error-budget arithmetic; request-based
# versus time-based budget for the same outage; latency SLIs from histogram buckets; burn-rate alerts
# (single threshold, single window, the multi-window multi-burn-rate set) against incidents of different
# speeds: detection time, budget spent before the page, time to clear, false pages; a low-traffic service;
# unit-testing an alert rule with promtool.
# Needs Docker and Python 3. Removes what it creates (KEEP=1 keeps Prometheus on localhost:9093; the work
# folder, with the generated data and rules, is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; C=g1-prom; PORT=9093
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/g1-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
cleanup() { [ "${KEEP:-0}" != 1 ] && docker rm -fv $C >/dev/null 2>&1; true; }

section "0. Setup: seven days of synthetic counters, backfilled into a Prometheus TSDB"
docker ps -aq --filter name=^$C$ | grep -q . && { bad "a container named $C exists; remove it and run again"; exit 1; }
docker pull -q $PROM >/dev/null || { bad "cannot pull $PROM"; exit 1; }
trap cleanup EXIT
END=$(( $(date +%s) / 3600 * 3600 )); START=$(( END - 7 * 86400 )); INC=$(( START + 4 * 86400 ))
echo "$START $INC $END" > "$OUT/times.txt"
"$PY" - "$(winpath "$OUT")" "$START" "$INC" "$END" <<'EOF'
import math, random, sys, os
out, start, inc, end = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
random.seed(42)
def poisson(lam):
    if lam > 30: return max(0, int(round(random.gauss(lam, math.sqrt(lam)))))
    L, k, p = math.exp(-lam), 0, 1.0
    while True:
        p *= random.random()
        if p <= L: return k
        k += 1
# scenario: (requests per minute, background error ratio, [(start offset s, duration s, error ratio)])
H, D, M = 3600, 86400, 60
scen = {
  "baseline": (600, 0.0005, []),
  "outage":   (600, 0.0005, [(0, 10 * M, 1.0)]),          # 100% errors for 10 minutes (burn 1000x)
  "fast":     (600, 0.0005, [(0, 2 * H, 0.02)]),           # 2% for 2 hours (burn 20x)
  "medium":   (600, 0.0005, [(0, 12 * H, 0.007)]),         # 0.7% for 12 hours (burn 7x)
  "slow":     (600, 0.0005, [(0, 2 * D, 0.002)]),          # 0.2% for 2 days (burn 2x)
  "lowtraffic": (10 / 60, 0.0, [(0, H, None)]),            # 10 requests an hour; one failed request at the incident
}
lines = ["# TYPE http_requests counter"]
truth = []
for name, (rpm, bg, incs) in scen.items():
    ok_c = err_c = 0.0
    rows_ok, rows_err = [], []
    inc_err = 0
    for t in range(start, end + 1, 60):
        n = poisson(rpm); ratio = bg
        for off, dur, r in incs:
            if inc + off <= t < inc + off + dur and r is not None: ratio = r
        e = n if ratio >= 1.0 else poisson(n * ratio) if n else 0
        if name == "lowtraffic" and t == inc + 600: e = max(e, 1); n = max(n, e)
        e = min(e, n)
        if any(inc + off <= t < inc + off + dur for off, dur, _ in incs): inc_err += e
        ok_c += n - e; err_c += e
        rows_ok.append('http_requests_total{scenario="%s",code="200"} %d %d' % (name, ok_c, t))
        rows_err.append('http_requests_total{scenario="%s",code="500"} %d %d' % (name, err_c, t))
    lines += rows_ok + rows_err
    truth.append("%s rpm=%.3f background=%.4f incident_errors=%d total_requests=%d" % (name, rpm, bg, inc_err, ok_c + err_c))
lines.append("# EOF")
open(os.path.join(out, "data.om"), "w", newline="\n").write("\n".join(lines) + "\n")
open(os.path.join(out, "truth.txt"), "w").write("\n".join(truth) + "\n")
EOF
mkdir -p "$OUT/tsdb"
docker run --rm -v "$(winpath "$OUT"):/w" --entrypoint promtool $PROM tsdb create-blocks-from openmetrics /w/data.om /w/tsdb > "$OUT/backfill.txt" 2>&1 || { bad "backfill failed"; cat "$OUT/backfill.txt"; exit 1; }
docker run -d --name $C -p $PORT:9090 -v "$(winpath "$OUT"):/w" $PROM --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/w/tsdb --query.lookback-delta=5m >/dev/null
until curl -sf "http://localhost:$PORT/-/ready" >/dev/null 2>&1; do sleep 0.5; done
echo "  $(docker run --rm --entrypoint promtool $PROM --version | head -1); data $(du -h "$OUT/data.om" | cut -f1), $(grep -c '^http' "$OUT/data.om") samples; blocks: $(ls "$OUT/tsdb" | grep -c '^01')"
sed 's/^/  truth: /' "$OUT/truth.txt"
# q.py: instant and range queries against the Prometheus HTTP API
cat > "$OUT/q.py" <<'EOF'
import json, sys, urllib.parse, urllib.request
BASE = "http://localhost:%s/api/v1/" % sys.argv[1]
def get(path, **params):
    with urllib.request.urlopen(BASE + path + "?" + urllib.parse.urlencode(params), timeout=60) as r:
        return json.load(r)["data"]
def instant(expr, t): return get("query", query=expr, time=t)["result"]
def rng(expr, a, b, step=60): return get("query_range", query=expr, start=a, end=b, step=step)["result"]
EOF

section "1. Error-budget arithmetic (computed)"
"$PY" - <<'EOF' | tee "$OUT/s1.txt"
print("  %-8s %-26s %-22s %-26s" % ("SLO", "budget per 30 days", "per 7 days", "failed requests at 10 rps, 30 days"))
for slo in (0.99, 0.995, 0.999, 0.9995, 0.9999):
    m = (1 - slo) * 30 * 24 * 60
    print("  %-8s %-26s %-22s %-26s" % ("%.2f%%" % (slo * 100), "%.1f min (%.2f h)" % (m, m / 60), "%.1f min" % ((1 - slo) * 7 * 24 * 60), "{:,.0f}".format((1 - slo) * 10 * 86400 * 30)))
print("  burn rate b spends the 30-day budget in 30/b days: 1x 30 days, 2x 15 days, 6x 5 days, 14.4x 50 h, 1000x 43 min")
EOF
grep -qE '99.90% +43.2 min \(0.72 h\)' "$OUT/s1.txt" && grep -qE '99.99% +4.3 min' "$OUT/s1.txt" && ok "99.9% over 30 days is a 43.2-minute (0.1%) budget; 99.99% is 4.3 minutes" || bad "budget arithmetic"

section "2. Request-based versus time-based budget, and latency SLIs from histogram buckets"
# the same 10-minute total outage at a quiet hour (60 rps) and a peak hour (600 rps), against 30 days of 200 rps
"$PY" - <<'EOF' | tee "$OUT/s2.txt"
month_requests = 200 * 86400 * 30; budget = 0.001 * month_requests
for label, rps in (("quiet hour, 60 rps", 60), ("peak hour, 600 rps", 600)):
    failed = rps * 600
    print("  10-minute outage at %-19s %8d failed requests = %5.1f%% of a request-based budget (%d); %4.1f%% of a 43.2-minute time-based budget"
          % (label + ":", failed, 100 * failed / budget, budget, 100 * 10 / 43.2))
EOF
# latency: a histogram with buckets 0.1, 0.25, 0.5, 1 s, where 20% of requests take 0.3 to 0.45 s; SLI threshold 300 ms
cat > "$OUT/latency.om" <<EOF
# TYPE req_seconds histogram
EOF
"$PY" - "$(winpath "$OUT/latency.om")" "$START" <<'EOF'
import sys, random
random.seed(7); f, start = sys.argv[1], int(sys.argv[2])
b = [0.1, 0.25, 0.5, 1.0]; cnt = [0] * 4; total = 0; s = 0.0; out = []
for i in range(0, 120):
    t = start + i * 60
    for _ in range(600):
        v = random.uniform(0.02, 0.2) if random.random() < 0.8 else random.uniform(0.3, 0.45)
        total += 1; s += v
        for j, le in enumerate(b):
            if v <= le: cnt[j] += 1
    for j, le in enumerate(b): out.append('req_seconds_bucket{le="%s"} %d %d' % (le, cnt[j], t))
    out.append('req_seconds_bucket{le="+Inf"} %d %d' % (total, t)); out.append('req_seconds_count %d %d' % (total, t)); out.append('req_seconds_sum %.3f %d' % (s, t))
open(f, "a", newline="\n").write("\n".join(out) + "\n# EOF\n")
EOF
docker run --rm -v "$(winpath "$OUT"):/w" --entrypoint promtool $PROM tsdb create-blocks-from openmetrics /w/latency.om /w/tsdb >> "$OUT/backfill.txt" 2>&1
docker restart $C >/dev/null; until curl -sf "http://localhost:$PORT/-/ready" >/dev/null 2>&1; do sleep 0.5; done
"$PY" - "$PORT" "$(winpath "$OUT/q.py")" "$START" <<'EOF' | tee -a "$OUT/s2.txt"
import sys, runpy
g = runpy.run_path(sys.argv[2]); g_sys = sys.argv; sys.argv = ["q", g_sys[1]]; g = runpy.run_path(g_sys[2]); t = int(g_sys[3]) + 3600
def v(e):
    r = g["instant"](e, t); return float(r[0]["value"][1]) if r else float("nan")
print("  true share of requests under 300 ms in the generated data: 80%% (20%% take 300 to 450 ms)")
print("  good/total with le=\"0.25\": %.3f; with le=\"0.5\": %.3f" % (v('sum(rate(req_seconds_bucket{le="0.25"}[30m])) / sum(rate(req_seconds_count[30m]))'), v('sum(rate(req_seconds_bucket{le="0.5"}[30m])) / sum(rate(req_seconds_count[30m]))')))
print("  histogram_quantile(0.8) = %.3f s; histogram_quantile(0.9) = %.3f s; histogram_quantile(0.99) = %.3f s (true 0.99 quantile about 0.44 s)"
      % (v('histogram_quantile(0.8, sum by (le) (rate(req_seconds_bucket[30m])))'), v('histogram_quantile(0.9, sum by (le) (rate(req_seconds_bucket[30m])))'), v('histogram_quantile(0.99, sum by (le) (rate(req_seconds_bucket[30m])))')))
EOF
grep -qE 'le="0.25": 0\.(79|80)' "$OUT/s2.txt" && grep -q 'le="0.5": 1.000' "$OUT/s2.txt" \
  && ok "the same outage spent 10 times more request budget at peak than at a quiet hour; a 300 ms latency SLI read 80% or 100% good depending on which bucket boundary stood in for 300 ms" || bad "SLI shapes"

section "3. Burn-rate alerts against incidents of different speeds (SLO 99.9%)"
"$PY" - "$PORT" "$(winpath "$OUT/q.py")" "$START" "$INC" "$END" <<'EOF' | tee "$OUT/s3.txt"
import sys, runpy
port, qpath, start, inc, end = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
sys.argv = ["q", port]; g = runpy.run_path(qpath)
def ratio(w): return ('(sum by (scenario) (rate(http_requests_total{code="500"}[%s])) / sum by (scenario) (rate(http_requests_total[%s])))' % (w, w))
def burn(w): return "(%s / 0.001)" % ratio(w)
RULES = {
  "naive: 5m error ratio above 0.1%": "%s > 1" % burn("5m"),
  "single window: 1h burn above 14.4": "%s > 14.4" % burn("1h"),
  "two windows: 1h and 5m burn above 14.4": "%s > 14.4 and %s > 14.4" % (burn("1h"), burn("5m")),
  "page (1h and 5m above 14.4, or 6h and 30m above 6)": "(%s > 14.4 and %s > 14.4) or (%s > 6 and %s > 6)" % (burn("1h"), burn("5m"), burn("6h"), burn("30m")),
  "ticket (1d and 2h above 3, or 3d and 6h above 1)": "(%s > 3 and %s > 3) or (%s > 1 and %s > 1)" % (burn("1d"), burn("2h"), burn("3d"), burn("6h")),
}
DUR = {"outage": 600, "fast": 7200, "medium": 43200, "slow": 172800, "lowtraffic": 3600}
budget = 0.001 * 600 * 60 * 24 * 30
def series(expr, a, b):
    out = {}
    for s in g["rng"](expr, a, b):
        out[s["metric"].get("scenario", "?")] = [int(float(x[0])) for x in s["values"]]
    return out
# errors (incident and background) from the incident's start to a time t
def errs_at(sc, t):
    r = g["instant"]('sum(http_requests_total{scenario="%s",code="500"})' % sc, t)
    return float(r[0]["value"][1]) if r else 0.0
def spent(sc, t): return errs_at(sc, t) - errs_at(sc, inc - 60)
# false alarms: in the baseline scenario over the last three days, and before each incident
for name, expr in RULES.items():
    fired = series(expr, inc - 3 * 86400 + 4 * 86400 - 4 * 86400, end)
    base = fired.get("baseline", [])
    episodes = sum(1 for i, t in enumerate(base) if i == 0 or t - base[i - 1] > 60)
    print("  %s" % name)
    print("    baseline (0.05%% background errors, no incident), %d days: %d evaluations true in %d separate episodes" % (round((end - inc + 3 * 86400) / 86400), len(base), episodes))
    for sc in ("outage", "fast", "medium", "slow"):
        ts = [t for t in fired.get(sc, []) if t >= inc]
        if not ts:
            print("    %-8s incident %6s: never fired" % (sc, "%dm" % (DUR[sc] // 60) if DUR[sc] < 7200 else "%dh" % (DUR[sc] // 3600))); continue
        det = ts[0] - inc; clear = ts[-1] - (inc + DUR[sc])
        print("    %-8s incident %6s: fired after %6.1f min, budget spent by then %5.2f%%, still firing %6.1f min after the incident ended"
              % (sc, "%dm" % (DUR[sc] // 60) if DUR[sc] < 7200 else "%dh" % (DUR[sc] // 3600), det / 60, 100 * spent(sc, ts[0]) / budget, clear / 60))
EOF
"$PY" - "$PORT" "$(winpath "$OUT/q.py")" "$INC" <<'EOF' | tee -a "$OUT/s3.txt"
import sys, runpy
port, qpath, inc = sys.argv[1], sys.argv[2], int(sys.argv[3])
sys.argv = ["q", port]; g = runpy.run_path(qpath)
e = '(sum(rate(http_requests_total{scenario="lowtraffic",code="500"}[1h])) / sum(rate(http_requests_total{scenario="lowtraffic"}[1h]))) / 0.001'
r = g["rng"](e, inc, inc + 7200)
vals = [float(x[1]) for x in r[0]["values"]] if r else []
n = g["instant"]('sum(increase(http_requests_total{scenario="lowtraffic"}[1h]))', inc + 3600)
print("  low-traffic service (about 10 requests an hour, one failed request): 1h burn rate peaked at %.0fx (page threshold 14.4x); requests in that hour %.0f" % (max(vals) if vals else 0, float(n[0]["value"][1]) if n else 0))
EOF
"$PY" - "$(winpath "$OUT/s3.txt")" <<'EOF' > "$OUT/s3-check.txt"
import re, sys
t = open(sys.argv[1]).read()
blocks = dict(re.findall(r"  (naive[^\n]*|single window[^\n]*|two windows[^\n]*|page[^\n]*|ticket[^\n]*)\n((?:    [^\n]*\n)+)", t))
def get(rule, sc):
    for k, v in blocks.items():
        if k.startswith(rule):
            m = re.search(r"%s\s+incident\s+\S+: (?:fired after\s+([0-9.]+) min.*?still firing\s+([0-9.-]+) min|never fired)" % sc, v)
            if m: return (float(m.group(1)), float(m.group(2))) if m.group(1) else None
def episodes(rule):
    for k, v in blocks.items():
        if k.startswith(rule): return int(re.search(r"in (\d+) separate episodes", v).group(1))
page_out, page_fast, page_med, page_slow = (get("page", s) for s in ("outage", "fast", "medium", "slow"))
tick_slow = get("ticket", "slow"); single_out = get("single window", "outage"); two_out = get("two windows", "outage")
ok = (episodes("naive") > 5 and episodes("page") == 0 and episodes("ticket") == 0 and page_out and page_out[0] <= 10 and page_fast and page_fast[0] <= 90
      and page_med and page_slow is None and tick_slow and single_out and two_out and two_out[1] < single_out[1] / 4)
low = re.search(r"1h burn rate peaked at (\d+)x", t)
print("OK" if ok and low and int(low.group(1)) > 14.4 else "NO")
EOF
grep -q '^OK' "$OUT/s3-check.txt" \
  && ok "the naive 5m threshold paged repeatedly on background noise and the multi-window set never did; the page set caught the 10-minute outage and the 2-hour 20x burn quickly, the 12-hour 7x burn later, and left the 2-day 2x burn to the ticket set; adding the 5m window made the outage alert clear far sooner than the 1h window alone; one failed request in a low-traffic hour exceeded the page threshold" || bad "burn-rate alerts"

section "4. Testing an alert rule with promtool"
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
# 600 requests a minute; from minute 61 every request fails. For each alert and minute, a test that expects it
# firing passes only once it fires, so the first passing minute is the firing time.
ptest() { # $1 alert, $2 minute, $3 expectation (fire|none)
  local exp='    exp_alerts: []'; [ "$3" = fire ] && exp=$'    exp_alerts:\n    - exp_labels: {severity: page}'
  printf 'rule_files: [rules.yml]\nevaluation_interval: 1m\ntests:\n- interval: 1m\n  input_series:\n  - series: %s\n    values: %s\n  - series: %s\n    values: %s\n  alert_rule_test:\n  - eval_time: %sm\n    alertname: %s\n%s\n' \
    "'http_requests_total{code=\"200\"}'" "'0+600x60 36000x60'" "'http_requests_total{code=\"500\"}'" "'0x60 600+600x60'" "$2" "$1" "$exp" > "$OUT/t-$1-$2-$3.yml"
  docker run --rm -v "$(winpath "$OUT"):/w" -w /w --entrypoint promtool $PROM test rules "t-$1-$2-$3.yml" > "$OUT/t-$1-$2-$3.txt" 2>&1; echo $?; }
first() { for m in $(seq 60 70); do [ "$(ptest "$1" $m fire)" = 0 ] && { echo $m; return; }; done; echo none; }
F0=$(first FastBurnNoFor); F2=$(first FastBurn)
BEFORE=$(ptest FastBurn $((F2 - 1)) none)
WRONG=$(ptest FastBurn $((F2 - 1)) fire)
{
echo "  every request fails from minute 61; FastBurnNoFor first fires at minute $F0, FastBurn (for: 2m) at minute $F2"
echo "  a test expecting no FastBurn at minute $((F2 - 1)): exit $BEFORE; expecting it firing there: exit $WRONG ($(grep -m1 -oE 'FAILED:?' "$OUT/t-FastBurn-$((F2 - 1))-fire.txt"))"
} | tee "$OUT/s4.txt"
[ "$F0" != none ] && [ "$F2" != none ] && [ $((F2 - F0)) = 2 ] && [ "$BEFORE" = 0 ] && [ "$WRONG" != 0 ] \
  && ok "promtool unit tests pinned the alert's firing minute: the same expression fired 2 minutes later with for: 2m, and a test expecting it a minute early failed" || bad "promtool test"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
