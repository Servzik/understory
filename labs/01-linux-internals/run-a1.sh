#!/usr/bin/env bash
# A1 lab: processes, threads and signals. Part 1 runs a1-processes.sh inside one container (with tini
# as PID 1 so orphans are reaped). Part 2 runs containers with different PID 1 programs and measures
# what `docker stop` and zombie reaping actually do.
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

echo "########## Part 1: inside one container ##########"
docker run --rm --init --cap-add SYS_PTRACE -v "$SRC:/lab:ro" "$IMG" bash /lab/a1-processes.sh
p1=$?

echo
echo "########## Part 2: what PID 1 does to docker stop and zombies ##########"
stop_time() {  # stop_time <label> <docker run args...>: start, wait, time `docker stop` (10 s grace)
  local label=$1; shift
  local id; id=$(docker run -d "$@")
  sleep 1.5
  local pid1; pid1=$(docker exec "$id" ps -o comm= -p 1 2>/dev/null)
  local t0 t1; t0=$(date +%s.%N); docker stop -t 10 "$id" >/dev/null; t1=$(date +%s.%N)
  local rc; rc=$(docker inspect -f '{{.State.ExitCode}}' "$id")
  docker rm "$id" >/dev/null
  printf '  %-44s PID 1 = %-8s stop took %5.1f s, exit code %s\n' "$label" "$pid1" "$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')" "$rc"
  echo "$label|$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')|$rc" >> /tmp/a1-stops.$$
}
: > /tmp/a1-stops.$$
section "7. docker stop -t 10: SIGTERM to PID 1, then SIGKILL after 10 s"
id=$(docker run -d "$IMG" sleep infinity); sleep 1.5
t0=$(date +%s.%N); docker stop "$id" >/dev/null; t1=$(date +%s.%N); docker rm "$id" >/dev/null
printf '  (recorded only) plain "docker stop" with no -t on Docker %s: %.1f s before the kill
'   "$(docker version --format '{{.Server.Version}}')" "$(awk -v a="$t0" -v b="$t1" 'BEGIN{print b-a}')"
stop_time "sleep as PID 1 (no handler)"            "$IMG" sleep infinity
stop_time "sleep under --init (tini forwards)"     --init "$IMG" sleep infinity
stop_time "shell form: sh -c 'sleep infinity; :'"   "$IMG" sh -c 'sleep infinity; :'
stop_time "python with a SIGTERM handler as PID 1"  "$IMG" python3 -c 'import signal,sys,time; signal.signal(signal.SIGTERM, lambda *a: sys.exit(0)); time.sleep(3600)'
t_plain=$(awk -F'|' '/^sleep as PID 1/ {print $2}' /tmp/a1-stops.$$)
t_init=$(awk -F'|' '/^sleep under --init/ {print $2}' /tmp/a1-stops.$$)
rc_plain=$(awk -F'|' '/^sleep as PID 1/ {print $3}' /tmp/a1-stops.$$)
t_py=$(awk -F'|' '/^python with/ {print $2}' /tmp/a1-stops.$$)
awk -v a="$t_plain" -v b="$t_init" -v c="$t_py" 'BEGIN{exit !(a>9.5 && b<2 && c<2)}' && [ "$rc_plain" = 137 ] \
  && ok "PID 1 without a handler ignored SIGTERM and was SIGKILLed after 10 s (137); tini or a handler stopped it at once" \
  || bad "docker stop timings not as expected (plain $t_plain, init $t_init, python $t_py)"

section "8. Zombies pile up when PID 1 does not reap orphans"
SPAWN='import subprocess, time
for i in range(20):
    subprocess.Popen(["sh", "-c", "sleep 0.2 & exit 0"])   # each sh exits; its sleep is orphaned to PID 1
    time.sleep(0.05)
time.sleep(3600)'
for mode in plain init; do
  [ $mode = init ] && extra=--init || extra=
  id=$(docker run -d $extra "$IMG" python3 -c "$SPAWN")
  sleep 3
  z=$(docker exec "$id" ps -eo stat=,comm= | grep -c '^Z.*sleep')
  echo "  $mode: PID 1 = $(docker exec "$id" ps -o comm= -p 1), zombie 'sleep' orphans after 3 s: $z  (all zombies: $(docker exec "$id" ps -eo stat= | grep -c '^Z'))"
  eval "z_$mode=$z"
  docker rm -f "$id" >/dev/null
done
[ "$z_plain" = 20 ] && [ "$z_init" = 0 ] \
  && ok "python as PID 1 never reaped the orphans ($z_plain zombies); tini reaped them all" \
  || bad "zombie counts not as expected (plain $z_plain, init $z_init)"
rm -f /tmp/a1-stops.$$

section "Result"
echo "part 2: passed: $pass  failed: $fail"
[ "$p1" = 0 ] && [ "$fail" = 0 ]
