#!/usr/bin/env bash
# A6 lab: systemd as a supervisor. Runs INSIDE a container whose PID 1 is systemd (see run-a6.sh).
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
U=/etc/systemd/system
systemctl --version | head -1
echo "system state: $(systemctl is-system-running)"

section "1. Boot: what systemd started and how long it took"
systemd-analyze | head -1 | sed 's/^/  /'
systemd-analyze blame --no-pager | head -4 | sed 's/^/  /'

section "2. A service is a supervised process in its own cgroup"
cat > $U/demo-web.service <<'EOF'
[Unit]
Description=Demo web server
[Service]
ExecStart=/usr/bin/python3 -m http.server 8080
EOF
systemctl daemon-reload; systemctl start demo-web; sleep 1
pid=$(systemctl show -p MainPID --value demo-web)
cgline=$(cat /proc/$pid/cgroup)
echo "  MainPID $pid; its cgroup: $cgline"
echo "  ActiveState=$(systemctl show -p ActiveState --value demo-web) SubState=$(systemctl show -p SubState --value demo-web)"
kill -9 $pid; sleep 1
echo "  after kill -9 of the main process: ActiveState=$(systemctl show -p ActiveState --value demo-web) Result=$(systemctl show -p Result --value demo-web) (no Restart= set)"
[ "$cgline" = "0::/system.slice/demo-web.service" ] && [ "$(systemctl show -p Result --value demo-web)" = signal ] && ok "the service ran in /system.slice/demo-web.service; killed, it stayed down (Result=signal) because Restart= was not set" \
  || bad "service lifecycle not as expected"

section "3. Requires= without After= does not order: both start together"
cat > $U/slow-dep.service <<'EOF'
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'sleep 2; date +%%s.%%N > /tmp/dep-done'
EOF
for mode in unordered ordered; do
  extra=""; [ $mode = ordered ] && extra="After=slow-dep.service"
  cat > $U/app-$mode.service <<EOF
[Unit]
Requires=slow-dep.service
$extra
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'date +%%s.%%N > /tmp/app-$mode-start'
EOF
done
systemctl daemon-reload
for mode in unordered ordered; do
  systemctl stop slow-dep app-$mode 2>/dev/null; rm -f /tmp/dep-done /tmp/app-$mode-start
  systemctl start app-$mode; sleep 3     # the unordered app may return before its dependency finishes
  d=$(cat /tmp/dep-done); a=$(cat /tmp/app-$mode-start)
  printf '  %-9s app started %+.2f s relative to the dependency finishing\n' $mode "$(awk -v a="$a" -v d="$d" 'BEGIN{print a-d}')"
  eval "rel_$mode=$(awk -v a="$a" -v d="$d" 'BEGIN{print a-d}')"
done
awk -v u="$rel_unordered" -v o="$rel_ordered" 'BEGIN{exit !(u < -1.5 && o >= 0)}' \
  && ok "without After= the app started about 2 s before its dependency finished; with After= it waited" \
  || bad "ordering not as expected"

section "4. Restart= and start limits: a service that crashes at once"
cat > $U/crashy.service <<'EOF'
[Unit]
StartLimitIntervalSec=20
StartLimitBurst=3
[Service]
ExecStart=/bin/sh -c 'echo starting; exit 1'
Restart=on-failure
RestartSec=200ms
EOF
systemctl daemon-reload; systemctl start crashy; sleep 3
echo "  ActiveState=$(systemctl show -p ActiveState --value crashy) Result=$(systemctl show -p Result --value crashy) NRestarts=$(systemctl show -p NRestarts --value crashy)"
journalctl -u crashy --no-pager -o cat | grep -E 'starting|Start request repeated|Failed with result' | tail -4 | sed 's/^/  journal: /'
echo "  starts logged: $(journalctl -u crashy --no-pager -o cat | grep -c '^starting')"
journalctl -u crashy --no-pager -o cat | grep -q 'Start request repeated too quickly' && [ "$(systemctl show -p NRestarts --value crashy)" = 3 ] \
  && ok "after the burst limit systemd stopped restarting ('Start request repeated too quickly'); the unit stays failed until reset-failed" \
  || bad "start limit not as expected"

section "5. Resource limits are cgroup settings: MemoryMax= and the OOM killer"
cat > $U/hungry.service <<'EOF'
[Service]
ExecStart=/usr/bin/python3 -c "import time; time.sleep(2); b = bytearray(128 * 1024 * 1024)"
MemoryMax=32M
MemorySwapMax=0
EOF
systemctl daemon-reload; systemctl start hungry; sleep 1
echo "  unit MemoryMax=$(systemctl show -p MemoryMax --value hungry); the running unit's cgroup memory.max: $(cat /sys/fs/cgroup/system.slice/hungry.service/memory.max) memory.swap.max: $(cat /sys/fs/cgroup/system.slice/hungry.service/memory.swap.max)"
sleep 3
echo "  Result=$(systemctl show -p Result --value hungry) ExecMainStatus=$(systemctl show -p ExecMainStatus --value hungry)"
[ "$(systemctl show -p Result --value hungry)" = oom-kill ] \
  && ok "MemoryMax=32M became memory.max for the unit's cgroup; the allocation ended in Result=oom-kill" \
  || bad "MemoryMax result not as expected"

section "6. Stopping: SIGTERM, then SIGKILL after TimeoutStopSec"
cat > $U/stubborn.service <<'EOF'
[Service]
ExecStart=/usr/bin/python3 -c "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(3600)"
TimeoutStopSec=3
EOF
systemctl daemon-reload; systemctl start stubborn; sleep 1
t0=$(date +%s.%N); systemctl stop stubborn; t1=$(date +%s.%N)
echo "  stop took $(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}') s; Result=$(systemctl show -p Result --value stubborn)"
journalctl -u stubborn --no-pager -o cat | grep -iE 'timed out|kill' | tail -2 | sed 's/^/  journal: /'
awk -v a="$t0" -v b="$t1" 'BEGIN{exit !(b-a > 2.8 && b-a < 5)}' && [ "$(systemctl show -p Result --value stubborn)" = timeout ] \
  && ok "the process ignored SIGTERM; systemd sent SIGKILL after TimeoutStopSec=3 (Result=timeout)" \
  || bad "stop escalation not as expected"

section "7. The journal keeps each service's output with metadata"
journalctl -u demo-web --no-pager -o short-precise | tail -2 | sed 's/^/  /'
echo "  fields of one entry: $(journalctl -u crashy -n 1 -o json --no-pager | python3 -c 'import json,sys; d=json.loads(sys.stdin.readline()); print(sorted(k for k in d if k in ("_PID","_SYSTEMD_UNIT","_SYSTEMD_CGROUP","PRIORITY","MESSAGE","_COMM")))')"
journalctl -u crashy -n 1 -o json --no-pager | grep -q '_SYSTEMD_UNIT' && ok "journal entries carry trusted fields set by journald (unit, cgroup, PID, command) next to the message and priority" \
  || bad "journal fields not as expected"

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
