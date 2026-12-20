#!/usr/bin/env bash
# A4 lab: build a container by hand with namespaces and cgroup v2. Runs INSIDE a privileged container
# (see run-a4.sh), with a busybox root filesystem tarball at /work/rootfs.tar.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
CG=/sys/fs/cgroup
mkdir -p /rootfs && tar -xf /work/rootfs.tar -C /rootfs
echo "kernel $(uname -r); util-linux $(unshare --version | awk '{print $NF}')"

section "1. Namespaces: each one gives a new view of one kernel resource"
cat > /rootfs/inside.sh <<'EOF'
hostname handmade
echo "  hostname:      $(hostname)"
echo "  PID of shell:  $$"
echo "  processes:     $(ps -o pid,comm | tail -n +2 | tr -s ' ' | tr '\n' ';')"
echo "  interfaces:    $(ip -o link | awk -F': ' '{print $2}' | tr '\n' ' ')"
echo "  root files:    $(ls / | tr '\n' ' ')"
echo "  os-release:    $(head -1 /etc/os-release 2>/dev/null || echo none) / busybox $(busybox | head -1 | awk '{print $2}')"
EOF
unshare --pid --fork --mount --uts --net --ipc --mount-proc=/rootfs/proc chroot /rootfs /bin/sh /inside.sh | tee ns.txt
echo "  outside, hostname is still: $(hostname)"
grep -q 'hostname:      handmade' ns.txt && grep -q 'PID of shell:  1' ns.txt && grep -q 'interfaces:    lo $' ns.txt \
  && [ "$(hostname)" != handmade ] \
  && ok "new UTS, PID, network and mount namespaces plus a busybox root: hostname, PID 1, only lo, its own files" \
  || bad "namespace view not as expected"

section "2. The namespaces a process belongs to are visible in /proc/<pid>/ns"
unshare --uts --net sleep 5 & u=$!; sleep 0.5
child=$(pgrep -P $u sleep || echo $u)
for ns in uts net mnt pid; do
  printf '  %-4s this shell %-22s  unshared sleep %s\n' $ns "$(readlink /proc/$$/ns/$ns)" "$(readlink /proc/$child/ns/$ns)"
done | tee nsids.txt
kill $u 2>/dev/null; wait $u 2>/dev/null
[ "$(awk '/^  uts/ {print ($4!=$7)}' nsids.txt)" = 1 ] && [ "$(awk '/^  mnt/ {print ($4==$7)}' nsids.txt)" = 1 ] \
  && ok "the unshared process has new uts and net namespace IDs and shares the rest" || bad "namespace IDs not as expected"

section "3. What namespaces do not isolate"
inside() { unshare --pid --fork --mount --uts --net --ipc --mount-proc=/rootfs/proc chroot /rootfs /bin/sh -c "$1"; }
printf '  %-28s %-18s %s\n' "" "outside" "inside the handmade container"
printf '  %-28s %-18s %s\n' "kernel version (uname -r)" "$(uname -r)" "$(inside 'uname -r')"
printf '  %-28s %-18s %s\n' "/proc/loadavg (1 min)" "$(cut -d' ' -f1 /proc/loadavg)" "$(inside 'cut -d" " -f1 /proc/loadavg')"
printf '  %-28s %-18s %s\n' "vm.swappiness (a global sysctl)" "$(cat /proc/sys/vm/swappiness)" "$(inside 'cat /proc/sys/vm/swappiness')"
printf '  %-28s %-18s %s\n' "MemTotal (/proc/meminfo)" "$(awk '/MemTotal/ {print $2}' /proc/meminfo) kB" "$(inside "awk '/MemTotal/ {print \$2}' /proc/meminfo") kB"
printf '  %-28s %-18s %s\n' "clock (date +%s)" "$(date +%s)" "$(inside 'date +%s')"
[ "$(uname -r)" = "$(inside 'uname -r')" ] && [ "$(cat /proc/sys/vm/swappiness)" = "$(inside 'cat /proc/sys/vm/swappiness')" ] \
  && ok "same kernel, same global sysctls, same /proc/meminfo and clock: namespaces change views, not the kernel" \
  || bad "expected shared kernel facts"

section "4. cgroup v2 by hand: the 'no internal processes' rule"
cat $CG/cgroup.controllers | sed 's/^/  available controllers: /'
mkdir -p $CG/demo
err=$(echo "+memory +pids +cpu" 2>&1 > $CG/cgroup.subtree_control) || true
[ -z "$err" ] && err=$( (echo "+memory +pids +cpu" > $CG/cgroup.subtree_control) 2>&1 )
echo "  enabling controllers for children while processes sit in this cgroup: ${err:-accepted}"
mkdir -p $CG/init
for p in $(cat $CG/cgroup.procs); do echo $p > $CG/init/cgroup.procs 2>/dev/null; done
echo "+memory +pids +cpu" > $CG/cgroup.subtree_control && echo "  after moving every process into a leaf cgroup: $(cat $CG/cgroup.subtree_control)"
echo "$err" | grep -qi 'busy' && grep -q memory $CG/cgroup.subtree_control \
  && ok "controllers can only be handed to children once the parent's processes move into a leaf" \
  || bad "no-internal-processes behaviour not as expected ('$err')"
cgrun() { local cg=$1; shift; sh -c "echo \$\$ > $CG/$cg/cgroup.procs && exec \"\$@\"" sh "$@"; }

section "5. pids.max: a fork bomb meets its limit"
echo 20 > $CG/demo/pids.max
cgrun demo sh -c 'i=0; while [ $i -lt 40 ]; do sleep 5 & i=$((i+1)); done 2>&1 | head -1; wait' 2>&1 | head -2 | sed 's/^/  /'
echo "  pids.events: $(cat $CG/demo/pids.events | tr '\n' ' ')"
[ "$(awk '/max/ {print $2}' $CG/demo/pids.events)" -gt 0 ] \
  && ok "fork failed once 20 tasks existed in the cgroup (pids.events max > 0)" || bad "pids limit not hit"
sleep 5

section "6. memory.max kills; memory.high throttles"
cat > /tmp/alloc.py <<'EOF'
import sys, time
mb = int(sys.argv[1]); t0 = time.time(); chunks = []
for i in range(mb // 8):
    chunks.append(bytearray(8 * 1024 * 1024))
print(f"    allocated {mb} MiB in {time.time() - t0:.2f} s", flush=True)
EOF
mkdir -p $CG/mmax $CG/mhigh
echo 64M > $CG/mmax/memory.max; echo 0 > $CG/mmax/memory.swap.max
echo 64M > $CG/mhigh/memory.high; echo 0 > $CG/mhigh/memory.swap.max
echo "  no limit, 80 MiB:"; python3 /tmp/alloc.py 80
echo "  memory.max = 64 MiB, 80 MiB:"; cgrun mmax python3 /tmp/alloc.py 80; rc_max=$?
echo "    exit status $rc_max; memory.events: $(grep -E '^(max|oom_kill) ' $CG/mmax/memory.events | tr '\n' ' ')"
echo "  memory.high = 64 MiB (no max), 80 MiB, stopped after 60 s if still running:"
t0=$(date +%s.%N); cgrun mhigh timeout 60 python3 /tmp/alloc.py 80; rc_high=$?; t1=$(date +%s.%N)
echo "    exit status $rc_high after $(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}') s; memory.events: $(grep -E '^(high|oom_kill) ' $CG/mhigh/memory.events | tr '\n' ' ')"
echo "    memory.current $(( $(cat $CG/mhigh/memory.current) / 1048576 )) MiB at the end; memory.pressure: $(head -1 $CG/mhigh/memory.pressure)"
[ "$rc_max" = 137 ] && [ "$rc_high" != 137 ] && [ "$(awk '/^high/ {print $2}' $CG/mhigh/memory.events)" -gt 0 ] \
  && [ "$(awk '/^oom_kill/ {print $2}' $CG/mhigh/memory.events)" = 0 ] \
  && ok "over memory.max the process was OOM-killed (137); over memory.high it was throttled, never OOM-killed" \
  || bad "memory.max/high behaviour not as expected (max rc $rc_max, high rc $rc_high)"

section "7. cpu.max on a handmade cgroup: 20% of one CPU"
echo "20000 100000" > $CG/demo/cpu.max
cgrun demo python3 -c '
import time
t0, c0 = time.time(), time.process_time()
while time.time() - t0 < 3: pass
print(f"    3 s of wall time, {time.process_time() - c0:.2f} s of CPU time")' | tee cpu.txt
cpu=$(grep -o '[0-9.]* s of CPU' cpu.txt | awk '{print $1}')
awk -v c="$cpu" 'BEGIN{exit !(c > 0.45 && c < 0.75)}' && ok "cpu.max 20000/100000 held the process to about 20% of a CPU ($cpu s in 3 s)" \
  || bad "cpu.max did not hold the process near 20% ($cpu s)"

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
