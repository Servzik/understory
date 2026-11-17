#!/usr/bin/env bash
# A2 lab: CPU scheduling, limits and load. Starts containers with different CPU settings and measures
# them. Needs only Docker; uses the image from linux.Dockerfile.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
IMG=handbook-linux-lab:1
docker image inspect "$IMG" >/dev/null 2>&1 || docker build -t "$IMG" -f "$SRC/linux.Dockerfile" "$SRC"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
run() { docker run --rm -v "$SRC:/lab:ro" "$@"; }
echo "Docker $(docker version --format '{{.Server.Version}}'), CPUs visible to containers: $(run "$IMG" nproc)"

section "1. CPU limits (CFS quota): a 5 ms task while 3 other processes spin"
echo "  --cpus 4 (enough for all four):"
run --cpus 4 "$IMG" python3 /lab/cpu_tools.py latency 3 6 | tee l4
echo "  --cpus 1 (four runnable processes share one CPU's worth of quota per 100 ms):"
run --cpus 1 "$IMG" python3 /lab/cpu_tools.py latency 3 6 | tee l1
p99_4=$(grep -o 'p99 *[0-9.]*' l4 | awk '{print $2}'); p99_1=$(grep -o 'p99 *[0-9.]*' l1 | awk '{print $2}')
thr_1=$(grep -o 'throttled [0-9]*' l1 | head -1 | awk '{print $2}')
awk -v a="$p99_4" -v b="$p99_1" -v t="$thr_1" 'BEGIN{exit !(b > 5*a && t > 10)}' \
  && ok "the quota made the same 5 ms task's p99 go from $p99_4 ms to $p99_1 ms, with $thr_1 throttled periods" \
  || bad "throttling effect not as expected ($p99_4 vs $p99_1 ms, throttled $thr_1)"

section "2. CPU weight: two containers competing for one CPU, started at the same moment"
for w in 1024 512; do
  docker run -d --name "a2-w$w" --cpuset-cpus 0 --cpu-shares $w -v "$SRC:/lab:ro" "$IMG" sleep 60 >/dev/null
done
for w in 1024 512; do docker exec "a2-w$w" sh -c 'python3 /lab/cpu_tools.py burn 6 > /tmp/out' & done
wait
for w in 1024 512; do
  wt=$(docker exec a2-w$w cat /sys/fs/cgroup/cpu.weight)
  echo "  --cpu-shares $w (cgroup v2 cpu.weight $wt): $(docker exec a2-w$w cat /tmp/out) CPU-seconds in 6 s"
  eval "c_$w=$(docker exec a2-w$w cat /tmp/out)"; eval "wt_$w=$wt"
done
docker rm -f a2-w1024 a2-w512 >/dev/null
awk -v a="$c_1024" -v b="$c_512" -v x="$wt_1024" -v y="$wt_512" 'BEGIN{r=a/b; e=x/y; exit !(r>0.85*e && r<1.15*e)}' \
  && ok "CPU split $(awk -v a="$c_1024" -v b="$c_512" 'BEGIN{printf "%.2f", a/b}'):1 matched the weight ratio $wt_1024:$wt_512 ($(awk -v x="$wt_1024" -v y="$wt_512" 'BEGIN{printf "%.2f", x/y}'):1)" \
  || bad "CPU split did not follow the weights ($c_1024 vs $c_512; weights $wt_1024 vs $wt_512)"

section "3. nice inside one container: two spinners on one CPU"
run --cpuset-cpus 1 "$IMG" python3 /lab/cpu_tools.py nice 6 | tee nice.txt
n10=$(grep -o 'nice 10: [0-9.]* CPU-s ([0-9]*%' nice.txt | grep -o '([0-9]*' | tr -d '(')
[ "${n10:-100}" -le 15 ] && ok "nice 10 received about $n10% of the CPU against nice 0 (weights 1024 vs 110)" \
  || bad "nice split not as expected ($n10%)"

section "4. Context switches: voluntary (waiting) vs involuntary (preempted), three processes on one CPU"
run --cpuset-cpus 2 "$IMG" python3 /lab/cpu_tools.py ctxsw 4 | tee cs.txt
sv=$(awk '/sleeper/ {print $4}' cs.txt); si=$(awk '/sleeper/ {print $6}' cs.txt); ai=$(awk '/spinner A/ {print $6}' cs.txt); av=$(awk '/spinner A/ {print $4}' cs.txt)
[ "$sv" -gt "$si" ] && [ "$ai" -gt "$av" ] \
  && ok "the sleeper switched out voluntarily ($sv); the spinners were preempted ($ai involuntary)" \
  || bad "context-switch pattern not as expected"

section "5. Load average is not per container"
before=$(run "$IMG" cut -d' ' -f1-4 /proc/loadavg)
docker run -d --name a2-load --cpus 32 -v "$SRC:/lab:ro" "$IMG" python3 -c '
import multiprocessing as mp, time
def spin():
    end = time.time() + 40
    while time.time() < end: pass
[mp.Process(target=spin).start() for _ in range(8)]' >/dev/null
sleep 30
inside=$(docker exec a2-load cut -d' ' -f1-4 /proc/loadavg); other=$(run "$IMG" cut -d' ' -f1-4 /proc/loadavg)
running=$(run "$IMG" awk '/procs_running/ {print $2}' /proc/stat)
docker rm -f a2-load >/dev/null
echo "  /proc/loadavg before:                         $before"
echo "  after 30 s of 8 spinners, inside that container: $inside"
echo "  at the same moment, in an idle other container: $other"
echo "  runnable tasks right now (procs_running):     $running"
l_in=$(echo "$inside" | cut -d' ' -f1); l_other=$(echo "$other" | cut -d' ' -f1); l_before=$(echo "$before" | cut -d' ' -f1)
awk -v a="$l_in" -v b="$l_other" -v c="$l_before" 'BEGIN{exit !(a-c > 1 && (a-b)<0.5 && (b-a)<0.5)}' \
  && ok "the 1-minute load rose by about $(awk -v a="$l_in" -v c="$l_before" 'BEGIN{printf "%.1f", a-c}') in 30 s, and every container saw the same host-wide value" \
  || bad "load average behaviour not as expected"

section "Result"
echo "passed: $pass  failed: $fail"
rm -f l4 l1 nice.txt cs.txt
[ "$fail" = 0 ]
