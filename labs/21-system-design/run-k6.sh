#!/usr/bin/env bash
# K6 lab: scheduling a shared GPU cluster for prompt SD-16. Everything here is SIMULATED or COMPUTED with k6sim.py;
# no GPU or real scheduler is involved (Part H will measure with simulated GPU nodes).
# Assumptions: 16 nodes x 8 GPUs, four teams with 32 GPUs of nominal quota each in one cohort, bursty demand averaging
# 75% of the cluster, job sizes 1-32 GPUs, exponential durations (mean 2 h), best-effort FIFO; 10 seeded weeks.
#   1. The simulator against Erlang C (one team, 1-GPU jobs, quota 32, 90% busy)
#   2. Two 96-GPU gang jobs on 128 GPUs: pods placed one at a time against all-or-nothing admission
#   3. Quotas: strict, borrowing unused quota, borrowing with preemption to reclaim (30-minute checkpoints)
#   4. Preemption without checkpoints
#   5. Placement: packing small jobs onto the fullest node against spreading them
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
sim() { "$PYH" "$(winpath "$HERE/k6sim.py")" "$@" | tr -d '\r'; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round, "abs": abs}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
line() { echo "$1" | js '"GPUs allocated %d%%, wait p50 %s h, p95 %s h (worst week %s), p95 for 16+ GPU jobs %s h, %s preemptions and %s GPU-hours lost a week" % (round(100 * d["utilisation"]), d["wait_p50_h"], round(d["wait_p95_h"], 2), d["wait_p95_h_worst"], round(d["big_wait_p95_h"], 1), d["preemptions_per_week"], round(d["lost_gpu_hours_per_week"]))'; }

section "1. The simulator against Erlang C (M/M/32 at 90%, 30,000 simulated hours)"
v=$(sim validate)
echo "  P(wait): simulated $(echo "$v" | js 'round(d["simulated"]["p_wait"], 3)'), Erlang C $(echo "$v" | js 'round(d["erlang_c"]["p_wait"], 3)'); mean wait: $(echo "$v" | js 'round(d["simulated"]["mean_wait_h"], 3)') h against $(echo "$v" | js 'round(d["erlang_c"]["mean_wait_h"], 3)') h"
[ "$(echo "$v" | js 'abs(d["simulated"]["p_wait"] / d["erlang_c"]["p_wait"] - 1) < 0.05 and abs(d["simulated"]["mean_wait_h"] / d["erlang_c"]["mean_wait_h"] - 1) < 0.05')" = True ] \
  && ok "the GPU scheduler reduces to an M/M/c queue in this case and agrees with Erlang C within 5%" || bad "validation: $v"

section "2. Two 96-GPU gang jobs on 128 GPUs"
d=$(sim deadlock)
echo "  pod by pod, alternating: job A $(echo "$d" | js 'd["pod_by_pod"]["A_pods"]') of 12 pods, job B $(echo "$d" | js 'd["pod_by_pod"]["B_pods"]') of 12; GPUs held: $(echo "$d" | js 'd["pod_by_pod"]["gpus_held_idle"]'); progress: $(echo "$d" | js 'd["pod_by_pod"]["progress"]')"
echo "  all-or-nothing admission: job A $(echo "$d" | js 'd["all_or_nothing"]["A_pods"]') pods running on $(echo "$d" | js 'd["all_or_nothing"]["gpus_running"]') GPUs, $(echo "$d" | js 'd["all_or_nothing"]["gpus_free"]') free; job B $(echo "$d" | js 'd["all_or_nothing"]["B"]')"
[ "$(echo "$d" | js 'd["pod_by_pod"]["gpus_held_idle"] == 128 and d["pod_by_pod"]["A_pods"] < 12 and d["pod_by_pod"]["B_pods"] < 12')" = True ] \
  && ok "placed pod by pod the two jobs held all 128 GPUs and neither could start (deadlock); admitted all-or-nothing one ran and the other waited" || bad "deadlock: $d"

section "3. Quotas: strict, borrowing, borrowing with preemption (packed placement, 10 weeks)"
s=$(sim run strict binpack 0.5); b=$(sim run borrow binpack 0.5); p=$(sim run preempt binpack 0.5)
echo "  offered load: $(echo "$s" | js 'round(100 * d["offered_load"])')% of 128 GPUs on average, bursty"
echo "  strict quotas:             $(line "$s")"
echo "  borrowing unused quota:    $(line "$b")"
echo "  + preemption to reclaim:   $(line "$p")"
[ "$(echo "$s $b $p" | "$PYH" -c 'import json,sys; s,b,p=[json.loads(x) for x in sys.stdin.read().replace("} {","}\n{").splitlines()]; print(s["wait_p95_h"] > 5 * b["wait_p95_h"] and b["wait_p95_h"] > p["wait_p95_h"] and s["utilisation"] < b["utilisation"] and b["lost_gpu_hours_per_week"] == 0 and p["lost_gpu_hours_per_week"] > 0)' | tr -d '\r')" = True ] \
  && ok "strict quotas left GPUs idle while bursting teams queued for hours; borrowing cut the p95 wait by more than 5x; preemption cut it further at the price of restarted work" || bad "quotas"

section "4. Preemption without checkpoints"
p0=$(sim run preempt binpack 0)
echo "  checkpoints every 30 min: $(echo "$p" | js 'round(d["lost_gpu_hours_per_week"])') GPU-hours lost a week; none: $(echo "$p0" | js 'round(d["lost_gpu_hours_per_week"])') (cluster capacity $((16 * 8 * 168)) GPU-hours a week)"
[ "$(echo "$p $p0" | "$PYH" -c 'import json,sys; a,b=[json.loads(x) for x in sys.stdin.read().replace("} {","}\n{").splitlines()]; print(b["lost_gpu_hours_per_week"] > 2 * a["lost_gpu_hours_per_week"])' | tr -d '\r')" = True ] \
  && ok "without checkpoints preemption threw away more than twice the work" || bad "checkpoints"

section "5. Placement: pack small jobs, or spread them"
sp=$(sim run borrow spread 0.5)
echo "  borrowing, packed:  $(line "$b")"
echo "  borrowing, spread:  $(line "$sp")"
[ "$(echo "$b $sp" | "$PYH" -c 'import json,sys; a,b=[json.loads(x) for x in sys.stdin.read().replace("} {","}\n{").splitlines()]; print(b["big_wait_p95_h"] > 3 * a["big_wait_p95_h"])' | tr -d '\r')" = True ] \
  && ok "spreading small jobs left few whole nodes: the p95 wait of 16+ GPU jobs rose from $(echo "$b" | js 'round(d["big_wait_p95_h"], 1)') h to $(echo "$sp" | js 'round(d["big_wait_p95_h"], 1)') h at the same load" || bad "placement"

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
