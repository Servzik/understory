#!/usr/bin/env bash
# A5 lab: capabilities, no_new_privs and seccomp, measured with ordinary containers. Needs only Docker.
# (AppArmor and SELinux are not available in Docker Desktop's WSL2 kernel, so LSMs are not measured.)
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
run() { docker run --rm "$@" 2>&1; }
WORK="$(mktemp -d)"; WSRC="$WORK"; command -v cygpath >/dev/null 2>&1 && WSRC="$(cygpath -w "$WORK")"
echo "Docker security options: $(docker info --format '{{json .SecurityOptions}}')"

section "1. Capability sets in different containers"
CAPS='for s in Prm Eff Bnd Amb; do v=$(awk "/^Cap$s/ {print \$2}" /proc/self/status); n=$(capsh --decode=$v | cut -d= -f2 | tr , "\n" | grep -c cap_); printf "Cap%s=%s (%s) " $s $v $n; done; echo "Seccomp=$(awk "/^Seccomp:/ {print \$2}" /proc/self/status) filters=$(awk "/^Seccomp_filters/ {print \$2}" /proc/self/status) NoNewPrivs=$(awk "/^NoNewPrivs/ {print \$2}" /proc/self/status)"'
for opts in "default|" "--cap-drop ALL|--cap-drop ALL" "--user 1000|--user 1000" "--privileged|--privileged" "seccomp off|--security-opt seccomp=unconfined"; do
  label=${opts%%|*}; args=${opts#*|}
  printf '  %-15s %s\n' "$label" "$(run $args "$IMG" sh -c "$CAPS")"
done | tee caps.txt
echo "  (one seccomp filter remains in every container: inherited from Docker Desktop's environment; the VM's PID 1 has none)"
echo "  default set: $(run "$IMG" sh -c 'capsh --decode=$(awk "/^CapEff/ {print \$2}" /proc/self/status) | cut -d= -f2')"
grep -q '^  default .*CapEff=00000000a80425fb (14)' caps.txt && grep -q '^  --user 1000 .*CapEff=0000000000000000 (0).*CapBnd=00000000a80425fb (14)' caps.txt \
  && grep -q '^  --privileged .*CapEff=000001ffffffffff (41).*filters=1' caps.txt && grep -q '^  default .*filters=2' caps.txt \
  && ok "root in a default container has 14 capabilities; a non-root user has none effective (14 bounding); --privileged has all 41 and drops Docker's seccomp filter" \
  || bad "capability sets not as expected"

section "2. What a missing capability looks like"
printf '  create a network interface, default:        %s\n' "$(run "$IMG" ip link add dummy0 type dummy | head -1)"
printf '  create a network interface, +NET_ADMIN:     %s\n' "$(run --cap-add NET_ADMIN "$IMG" sh -c 'ip link add dummy0 type dummy && ip -o link show dummy0 | cut -d: -f2' | head -1)"
printf '  chown a file, default:                      %s\n' "$(run "$IMG" sh -c 'touch /f && chown 1000 /f && stat -c "owner now %u" /f')"
printf '  chown a file, --cap-drop CHOWN:             %s\n' "$(run --cap-drop CHOWN "$IMG" sh -c 'touch /f && chown 1000 /f' | head -1)"
printf '  mount a tmpfs, default:                     %s\n' "$(run "$IMG" sh -c 'mkdir /m && mount -t tmpfs none /m && echo mounted' | head -1)"
printf '  mount a tmpfs, +SYS_ADMIN:                  %s\n' "$(run --cap-add SYS_ADMIN "$IMG" sh -c 'mkdir /m && mount -t tmpfs none /m && echo mounted' | head -1)"
printf '  bind port 80 as user 1000, default:         %s\n' "$(run --user 1000 "$IMG" python3 -c 'import socket; s=socket.socket(); s.bind(("0.0.0.0",80)); print("bound")' | tail -1)"
printf '  ...and net.ipv4.ip_unprivileged_port_start: %s\n' "$(run "$IMG" cat /proc/sys/net/ipv4/ip_unprivileged_port_start)"
r1=$(run "$IMG" ip link add dummy0 type dummy); r2=$(run --cap-drop CHOWN "$IMG" sh -c 'touch /f && chown 1000 /f'); r3=$(run --cap-add SYS_ADMIN "$IMG" sh -c 'mkdir /m && mount -t tmpfs none /m && echo mounted')
echo "$r1" | grep -qi 'not permitted' && echo "$r2" | grep -qi 'not permitted' && echo "$r3" | grep -q mounted \
  && ok "missing NET_ADMIN or CHOWN gave 'Operation not permitted'; adding SYS_ADMIN allowed mount" \
  || bad "capability effects not as expected"

section "3. no_new_privs: a setuid-root program run by user 1000"
SUID='cp /usr/bin/id /tmp/suid-id && chmod 4755 /tmp/suid-id && setpriv --reuid 1000 --regid 1000 --clear-groups /tmp/suid-id'
printf '  default:                         %s\n' "$(run "$IMG" sh -c "$SUID")" | tee nnp.txt
printf '  --security-opt no-new-privileges: %s\n' "$(run --security-opt no-new-privileges "$IMG" sh -c "$SUID")" | tee -a nnp.txt
grep -q '^  default: .*euid=0' nnp.txt && ! grep -q 'no-new-privileges: .*euid=0' nnp.txt \
  && ok "the setuid bit raised user 1000 to euid 0, except with no_new_privs, where exec could not gain privileges" \
  || bad "no_new_privs behaviour not as expected"

section "4. seccomp: the default profile, and custom profiles"
printf '  unshare --user (create a user namespace), default seccomp:    %s\n' "$(run "$IMG" unshare --user --map-root-user id | head -1)"
printf '  unshare --user, --security-opt seccomp=unconfined:          %s\n' "$(run --security-opt seccomp=unconfined "$IMG" unshare --user --map-root-user id | head -1)"
cat > "$WORK/deny-mkdir.json" <<'EOF'
{"defaultAction": "SCMP_ACT_ALLOW",
 "syscalls": [{"names": ["mkdir", "mkdirat"], "action": "SCMP_ACT_ERRNO"}]}
EOF
cat > "$WORK/kill-uname.json" <<'EOF'
{"defaultAction": "SCMP_ACT_ALLOW",
 "syscalls": [{"names": ["uname"], "action": "SCMP_ACT_KILL_PROCESS"}]}
EOF
printf '  mkdir under a profile that denies mkdir (ERRNO):             %s\n' "$(run --security-opt seccomp="$WSRC/deny-mkdir.json" "$IMG" mkdir /x | head -1)"
run --security-opt seccomp="$WSRC/kill-uname.json" "$IMG" sh -c 'uname -r; echo "uname exit status $?"' | sed 's/^/  uname under a profile that kills on uname (KILL_PROCESS):     /'
u1=$(run "$IMG" unshare --user --map-root-user id); u2=$(run --security-opt seccomp=unconfined "$IMG" unshare --user --map-root-user id)
m1=$(run --security-opt seccomp="$WSRC/deny-mkdir.json" "$IMG" mkdir /x); k1=$(run --security-opt seccomp="$WSRC/kill-uname.json" "$IMG" sh -c 'uname -r; echo "status $?"')
echo "$u1" | grep -qi 'not permitted' && echo "$u2" | grep -q 'uid=0' && echo "$m1" | grep -qi 'not permitted' && echo "$k1" | grep -q 'status 159' \
  && ok "the default profile blocked creating a user namespace; a custom profile turned mkdir into EPERM and uname into SIGSYS (exit 159)" \
  || bad "seccomp behaviour not as expected"

section "Result"
echo "passed: $pass  failed: $fail"
rm -rf "$WORK" caps.txt nnp.txt
[ "$fail" = 0 ]
