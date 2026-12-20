#!/usr/bin/env bash
# K3 lab: sizing a CI runner fleet for prompt SD-07 (1,000 engineers). Everything here is SIMULATED or COMPUTED from
# stated assumptions with k3sim.py; nothing is measured on a real CI system (E6 and E7 measured the mechanics).
# Assumptions: 12,000 jobs a day (1,000 engineers x 4 pipelines x 3 jobs), an hourly working-day profile, exponential
# job times with a mean of 8 minutes, one FIFO queue, 20 simulated days per policy.
#   1. The simulator against the Erlang C formula (M/M/c), so its numbers can be trusted for the rest
#   2. Static pools: sized by Erlang C for the peak hour, with more margin, and for the daily average
#   3. Autoscaled ephemeral runners (ARC's documented rule: minRunners + assigned jobs), a 2-minute start: from zero,
#      with a warm pool in working hours, and with a warm pool all day
# Needs bash and Python 3. No Docker.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
[ -n "$PYH" ] || { echo "  FAIL: needs Python 3"; exit 1; }
sim() { "$PYH" "$(winpath "$HERE/k3sim.py")" "$@" | tr -d '\r'; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round, "abs": abs}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
line() { echo "$1" | js '"p50 %s min, p95 %s min (worst day %s), p99 worst day %s, waited %d%%, %s runner-hours a day (%d%% busy)" % (d["wait_p50_min"], d["wait_p95_min_median_day"], d["wait_p95_min_worst_day"], d["wait_p99_min_worst_day"], round(100 * d["waited_share"]), d["runner_hours"], round(100 * d["busy_share"]))'; }

section "1. The simulator against Erlang C (10 runners, 8 erlangs, 300,000 jobs)"
v=$(sim validate)
echo "  P(wait): simulated $(echo "$v" | js 'round(d["simulated"]["p_wait"], 3)'), Erlang C $(echo "$v" | js 'round(d["erlang_c"]["p_wait"], 3)'); mean wait: simulated $(echo "$v" | js 'round(d["simulated"]["mean_wait_min"], 2)') min, Erlang C $(echo "$v" | js 'round(d["erlang_c"]["mean_wait_min"], 2)') min"
[ "$(echo "$v" | js 'abs(d["simulated"]["p_wait"] / d["erlang_c"]["p_wait"] - 1) < 0.05 and abs(d["simulated"]["mean_wait_min"] / d["erlang_c"]["mean_wait_min"] - 1) < 0.05')" = True ] \
  && ok "the simulator agrees with Erlang C within 5% on the probability of waiting and the mean wait" \
  || bad "validation: $v"

section "2. Static pools (simulated, 20 days)"
d175=$(sim day static 175); d190=$(sim day static 190); d77=$(sim day static 77)
echo "  load: peak $(echo "$d175" | js 'd["peak_jobs_per_min"]') jobs a minute = $(echo "$d175" | js 'd["peak_erlangs"]') erlangs (runners busy on average); daily average $(echo "$d175" | js 'd["average_erlangs"]') erlangs"
echo "  Erlang C sizing (computed): P(wait > 1 min) <= 5% at the peak needs $(sim size 161.8 8 1 0.05 | js 'd["servers"]') runners; at the daily average $(sim size 66.7 8 1 0.05 | js 'd["servers"]')"
echo "  175 runners (Erlang-sized, 92% busy at peak): $(line "$d175")"
echo "  190 runners (85% busy at peak):               $(line "$d190")"
echo "   77 runners (sized for the average):          $(line "$d77")"
[ "$(echo "$d77" | js 'd["wait_p50_min"] > 60')" = True ] && [ "$(echo "$d190" | js 'd["wait_p95_min_worst_day"] <= 1')" = True ] \
   && [ "$(echo "$d175" | js 'd["wait_p95_min_worst_day"] > 1 and d["wait_p95_min_median_day"] <= 1')" = True ] \
  && ok "a pool sized for the average queued for hours; the Erlang-sized pool met its target on a typical day but not on the worst of 20 (at 92% busy an ordinary surge builds a backlog); 15 more runners kept p95 at zero on every day (worst-day p99 $(echo "$d190" | js 'd["wait_p99_min_worst_day"]') min), at $(echo "$d190" | js 'round(d["runner_hours"])') runner-hours for $(echo "$d190" | js 'round(d["job_hours"])') hours of jobs" \
  || bad "static pools"

section "3. Autoscaled ephemeral runners, 2-minute start (simulated, 20 days)"
a0=$(sim day autoscale 0 2 1000); aw=$(sim day autoscale 50 2 1000 scheduled); aa=$(sim day autoscale 50 2 1000)
echo "  from zero (minRunners 0):              $(line "$a0")"
echo "  warm pool 50 in working hours (08-18): $(line "$aw")"
echo "    of which waited: $(echo "$aw" | js 'round(100 * d["waited_share_working_hours"], 1)')% of jobs in working hours, $(echo "$aw" | js 'round(100 * d["waited_share_outside"], 1)')% outside them"
echo "  warm pool 50 all day:                  $(line "$aa")"
[ "$(echo "$a0" | js 'd["waited_share"] > 0.99 and abs(d["wait_p50_min"] - 2) < 0.05')" = True ] \
   && [ "$(echo "$aw $a0" | "$PYH" -c 'import json,sys; a,b=[json.loads(x) for x in sys.stdin.read().replace("} {","}\n{").splitlines()]; print(a["waited_share"] < 0.2 and a["runner_hours"] < 1.1 * b["runner_hours"])' | tr -d '\r')" = True ] \
   && [ "$(echo "$aa" | js 'd["waited_share"] < 0.1')" = True ] \
   && [ "$(echo "$aw" | js 'd["waited_share_working_hours"] < 0.1 and d["waited_share_outside"] > 0.99')" = True ] \
  && ok "scaling from zero made every job wait the 2-minute start; a warm pool in working hours started $(echo "$aw" | js 'round(100 * (1 - d["waited_share"]))')% of jobs at once for $(echo "$aw $a0" | "$PYH" -c 'import json,sys; a,b=[json.loads(x) for x in sys.stdin.read().replace("} {","}\n{").splitlines()]; print(round(100 * (a["runner_hours"] / b["runner_hours"] - 1)))' | tr -d '\r')% more runner-hours (in working hours $(echo "$aw" | js 'round(100 * d["waited_share_working_hours"], 1)')% of jobs waited, outside them all did); either uses under half the runner-hours of a static pool that never queues" \
  || bad "autoscaling"

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
