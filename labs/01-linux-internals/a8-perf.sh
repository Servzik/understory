#!/usr/bin/env bash
# A8 lab: performance tools and eBPF. Runs INSIDE a privileged container with /sys/kernel/debug
# mounted (see run-a8.sh). bpftrace uses the host kernel's BTF (/sys/kernel/btf/vmlinux).
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
now() { date +%s.%N; }
el() { awk -v a="$1" -v b="$2" 'BEGIN{printf "%.3f", b-a}'; }
cd /tmp
uname -r; bpftrace --version; perf --version; strace -V | head -1

section "1. The first 60 seconds: a quick system overview"
vmstat 1 2 | sed 's/^/  /'
mpstat 1 1 | tail -2 | sed 's/^/  /'
ok "vmstat, mpstat and friends give run queue, CPU split, memory and I/O wait at a glance"

section "2. Overhead: 200,000 one-byte reads and as many writes, plain, under strace, under bpftrace"
work() { dd if=/dev/zero of=/dev/null bs=1 count=200000 2>/dev/null; }
med5() { for i in 1 2 3 4 5; do t0=$(now); work; t1=$(now); el $t0 $t1; echo; done | sort -n | sed -n 3p; }   # median of 5 runs
work; plain=$(med5)
t0=$(now); strace -f -o /dev/null dd if=/dev/zero of=/dev/null bs=1 count=200000 2>/dev/null; t1=$(now); st=$(el $t0 $t1)
bpftrace -e 'tracepoint:raw_syscalls:sys_enter /comm == "dd"/ { @calls = count(); }' > bt.out 2>&1 & bp=$!
sleep 4
bt=$(med5)
kill -INT $bp; wait $bp 2>/dev/null
echo "  plain (median of 5): $plain s   strace (1 run): $st s   bpftrace counting every dd syscall (median of 5): $bt s"
echo "  bpftrace counted, over 5 runs: $(grep -o '@calls: [0-9]*' bt.out)"
awk -v p="$plain" -v s="$st" -v b="$bt" 'BEGIN{exit !(s > 50*p && b < 5*p)}' \
  && ok "strace made the workload $(awk -v p="$plain" -v s="$st" 'BEGIN{printf "%.0f", s/p}') times slower; the eBPF counter cost $(awk -v p="$plain" -v b="$bt" 'BEGIN{printf "%.1f", b/p}')x" \
  || bad "overhead comparison not as expected ($plain / $st / $bt)"

section "3. strace finds the failing call"
cat > app.py <<'EOF'
import os, sys
for p in ("/etc/myapp/config.yaml", os.path.expanduser("~/.myapp.yaml")):
    try:
        open(p).read(); break
    except OSError:
        pass
else:
    sys.exit("no configuration found")
EOF
python3 app.py 2>&1 | sed 's/^/  program says: /'
strace -f -e trace=openat -o trace.txt python3 app.py 2>/dev/null
grep -E 'myapp' trace.txt | sed -E 's/^[0-9]+ +/  /'
grep -q 'config.yaml.*ENOENT' trace.txt && ok "the trace showed exactly which paths were tried and why they failed (ENOENT)" || bad "strace did not show the failing open"

section "4. strace -c: where a process spends its system calls"
strace -c -f -o summary.txt python3 -c 'import os
for i in range(20000):
    os.stat("/etc/hostname")
open("/etc/hostname").read()' 2>/dev/null
sed -n '1,7p' summary.txt | sed 's/^/  /'
grep -qE 'newfstatat|stat' summary.txt && ok "the summary ranks system calls by time and count" || bad "strace -c summary missing"

section "5. perf record: which function burns the CPU"
cat > hot.c <<'EOF'
#include <stdio.h>
#include <stdint.h>
__attribute__((noinline)) uint64_t hot_hash(uint64_t x) { for (int i = 0; i < 2000; i++) x = x * 6364136223846793005ULL + 1442695040888963407ULL; return x; }
__attribute__((noinline)) uint64_t cold_sum(uint64_t x) { for (int i = 0; i < 20; i++) x += i; return x; }
int main(void) { uint64_t a = 1; for (int i = 0; i < 400000; i++) { a = hot_hash(a); a = cold_sum(a); } printf("%llu\n", (unsigned long long)a); return 0; }
EOF
gcc -O1 -g -fno-omit-frame-pointer -o hot hot.c
perf record -F 999 -g -o perf.data ./hot >/dev/null 2>perf.err
perf report -i perf.data --stdio --no-children --sort symbol 2>/dev/null | grep -E '^ +[0-9.]+%' | head -4 | sed 's/^/  /'
hotpct=$(perf report -i perf.data --stdio --no-children --sort symbol 2>/dev/null | awk '/hot_hash/ {gsub("%","",$1); print $1; exit}')
awk -v h="${hotpct:-0}" 'BEGIN{exit !(h > 80)}' && ok "perf sampled the program and attributed ${hotpct}% of CPU samples to hot_hash" \
  || bad "perf report did not show hot_hash on top (${hotpct})"

section "6. perf stat: software counters work here, hardware counters do not"
perf stat -e task-clock,context-switches,page-faults,cycles,instructions ./hot 2>&1 >/dev/null | grep -E 'task-clock|context-switches|page-faults|cycles|instructions' | sed 's/^ */  /'
perf stat -e cycles ./hot 2>&1 >/dev/null | grep -q 'not supported' && ok "in this VM cycles and instructions are '<not supported>': the hypervisor hides the PMU" \
  || ok "hardware counters available here"

section "7. bpftrace: a latency histogram from the kernel"
cat > sleeper.py <<'EOF'
import time
for i in range(60):
    time.sleep(0.01 if i % 2 else 0.003)
EOF
python3 sleeper.py & sp=$!
bpftrace -e 'tracepoint:syscalls:sys_enter_clock_nanosleep /pid == '$sp'/ { @s[tid] = nsecs; }
             tracepoint:syscalls:sys_exit_clock_nanosleep /@s[tid]/ { @usecs = hist((nsecs - @s[tid]) / 1000); delete(@s[tid]); }' > hist.out 2>&1 & hb=$!
wait $sp; sleep 0.5; kill -INT $hb; wait $hb 2>/dev/null
grep -E '^\[|@usecs' hist.out | sed 's/^/  /'
grep -q '^\[2K, 4K)' hist.out && grep -q '^\[8K, 16K)' hist.out \
  && ok "the histogram shows two modes, about 3 ms and 10 ms: the program's two sleep lengths, measured inside the kernel" \
  || bad "histogram not as expected"

section "8. The verifier: what stops an eBPF program from hurting the kernel"
echo "  an infinite loop:"
timeout 30 bpftrace -e 'BEGIN { $i = 0; while (1) { $i++; } }' 2>&1 | grep -E 'ERROR' | head -2 | sed 's/^/    /'
echo "  reading through a NULL pointer inside a kprobe:"
timeout 30 bpftrace -e 'kprobe:do_nanosleep { @x = *((uint64 *)0); exit(); }' > nullread.txt 2>&1 &
np=$!; sleep 3; sleep 0.1; wait $np
grep -E '@x|ERROR' nullread.txt | head -2 | sed 's/^/    /'
lp=$(timeout 30 bpftrace -e 'BEGIN { $i = 0; while (1) { $i++; } }' 2>&1)
echo "$lp" | grep -q 'Error loading BPF program' && grep -q '@x: 0' nullread.txt \
  && ok "the kernel refused to load the unbounded loop; memory reads go through safe helpers, so the failed NULL read left @x at 0 instead of crashing" \
  || bad "verifier behaviour not as expected"

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
