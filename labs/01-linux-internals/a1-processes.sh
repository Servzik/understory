#!/usr/bin/env bash
# A1 lab, part 1: processes, threads and signals inside one container (see run-a1.sh).
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
st() { ps -o stat= -p "$1" 2>/dev/null | tr -d ' '; }
cd /tmp

section "1. exec replaces the program but keeps the process (same PID)"
sh -c 'echo "  shell PID before exec: $$"; exec sleep 3' &
p=$!; sleep 0.5
echo "  after exec: $(ps -o pid=,comm= -p $p)"
[ "$(ps -o comm= -p $p)" = sleep ] && ok "PID $p now runs sleep: exec loaded a new program into the same process" \
  || bad "exec did not keep the PID"
kill $p 2>/dev/null; wait $p 2>/dev/null

section "2. Process states: running/sleeping (S), stopped (T)"
sleep 30 & p=$!; sleep 0.3
s1=$(st $p); kill -STOP $p; sleep 0.3; s2=$(st $p); kill -CONT $p; sleep 0.3; s3=$(st $p)
echo "  sleep: $s1 -> after SIGSTOP: $s2 -> after SIGCONT: $s3"
[ "${s2:0:1}" = T ] && [ "${s3:0:1}" = S ] && ok "SIGSTOP stopped the process (T); SIGCONT resumed it (S)" \
  || bad "unexpected states $s1 $s2 $s3"
kill $p; wait $p 2>/dev/null

section "3. A zombie: the child has exited, the parent has not called wait()"
cat > zombie.c <<'EOF'
#include <stdio.h>
#include <unistd.h>
#include <sys/wait.h>
int main(void) {
    pid_t c = fork();
    if (c == 0) { _exit(7); }                       /* child exits at once with status 7 */
    printf("%d\n", c); fflush(stdout);
    sleep(4);                                       /* parent: no wait() yet, so the child is a zombie */
    int st; waitpid(c, &st, 0);                     /* now reap it */
    printf("reaped %d exit=%d\n", c, WEXITSTATUS(st)); fflush(stdout);
    sleep(2);
    return 0;
}
EOF
gcc -O2 -o zombie zombie.c
./zombie > z.out & parent=$!; sleep 1
child=$(head -1 z.out)
echo "  parent $parent, child $child: $(ps -o pid=,ppid=,stat=,comm= -p $child)"
kill -9 $child 2>/dev/null; sleep 0.3
echo "  after kill -9 on the zombie: $(ps -o pid=,stat=,comm= -p $child)"
zst=$(st $child)
sleep 4
echo "  $(sed -n 2p z.out); child now: '$(ps -o pid=,stat= -p $child)'"
wait $parent
[ "${zst:0:1}" = Z ] && ! ps -p $child >/dev/null \
  && ok "the zombie ignored SIGKILL (it is already dead); only the parent's wait() removed it, with exit status 7" \
  || bad "zombie behaviour not as expected"

section "4. Orphans are re-parented to PID 1 (or the nearest subreaper)"
sh -c 'sleep 3 & echo $!' > orphan.pid & sleep 0.5
o=$(cat orphan.pid)
echo "  orphan $o: ppid now $(ps -o ppid= -p $o | tr -d ' ') ($(ps -o comm= -p $(ps -o ppid= -p $o)))"
[ "$(ps -o ppid= -p $o | tr -d ' ')" = 1 ] && ok "when its parent exited, the orphan's parent became PID 1" \
  || bad "orphan was not re-parented to PID 1"

section "5. Threads are tasks that share one process (thread group)"
python3 - <<'EOF' &
import threading, time
ts = [threading.Thread(target=time.sleep, args=(3,)) for _ in range(4)]
[t.start() for t in ts]; [t.join() for t in ts]
EOF
p=$!; sleep 0.5
echo "  python PID $p: tasks in /proc/$p/task: $(ls /proc/$p/task | wc -l); ps -L lines: $(ps -L -o lwp= -p $p | wc -l)"
echo "  TGID of each task: $(for t in /proc/$p/task/*; do awk '/^Tgid/ {printf "%s ", $2}' $t/status; done)"
n=$(ls /proc/$p/task | wc -l); wait $p
strace -f -e trace=clone,clone3 -o trace.txt python3 -c 'import threading,os; t=threading.Thread(target=lambda: None); t.start(); t.join(); os.waitpid(os.fork() or 0, 0) if False else None' 2>/dev/null
strace -f -e trace=clone,clone3 -o trace2.txt python3 -c 'import os; pid=os.fork(); os._exit(0) if pid==0 else os.waitpid(pid,0)' 2>/dev/null
echo "  thread creation: $(grep -oE 'flags=[A-Z_|]+' trace.txt | head -1)"
echo "  fork():          $(grep -oE 'flags=[A-Z_|]+' trace2.txt | head -1)"
[ "$n" = 5 ] && grep -q CLONE_THREAD trace.txt && ! grep -q CLONE_THREAD trace2.txt \
  && ok "4 threads + main = 5 tasks with one TGID; threads are clone() with CLONE_VM|CLONE_THREAD, fork is clone() without" \
  || bad "thread checks failed (tasks $n)"

section "6. Signals: handlers, ignoring SIGTERM, SIGKILL cannot be caught, exit codes"
cat > sig.py <<'EOF'
import signal, sys, time
mode = sys.argv[1]
if mode == "graceful":
    def h(n, f):
        print("    got SIGTERM, cleaning up"); sys.exit(0)
    signal.signal(signal.SIGTERM, h)
elif mode == "ignore":
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
elif mode == "catchkill":
    try:
        signal.signal(signal.SIGKILL, lambda *a: None)
    except Exception as e:
        print(f"    signal(SIGKILL, handler): {type(e).__name__}: {e}"); sys.exit(0)
time.sleep(30)
EOF
for m in graceful default ignore; do
  [ $m = default ] && arg=none || arg=$m
  python3 sig.py $arg & p=$!; sleep 0.5
  kill -TERM $p; sleep 0.5
  if kill -0 $p 2>/dev/null; then kill -KILL $p; wait $p; rc=$?; echo "  $m: still alive after SIGTERM, killed with SIGKILL, exit status $rc"
  else wait $p; rc=$?; echo "  $m: exited after SIGTERM, exit status $rc"; fi
  eval "rc_$m=$rc"
done
python3 sig.py catchkill
[ "$rc_graceful" = 0 ] && [ "$rc_default" = 143 ] && [ "$rc_ignore" = 137 ] \
  && ok "handler: 0; default action: 143 (128+15); ignored SIGTERM needed SIGKILL: 137 (128+9)" \
  || bad "exit statuses $rc_graceful $rc_default $rc_ignore"

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
