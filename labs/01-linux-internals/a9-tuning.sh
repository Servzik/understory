#!/usr/bin/env bash
# A9 lab: limits and sysctls. Runs INSIDE a privileged container (see run-a9.sh). Every sysctl it writes
# is namespaced (net.*, in the container's own network namespace), so nothing outside the container changes.
set -u
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
uname -r; python3 --version
cd /tmp

section "1. Too many open files: the per-process limit"
echo "  system-wide: fs.file-max = $(sysctl -n fs.file-max), fs.nr_open = $(sysctl -n fs.nr_open), file-nr (allocated, 0, max) = $(cat /proc/sys/fs/file-nr | tr '\t' ' ')"
echo "  this shell: soft $(ulimit -Sn), hard $(ulimit -Hn)"
cat > fds.py <<'EOF'
import os, resource, sys
soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
print(f"  as uid {os.getuid()}: soft {soft}, hard {hard}")
print("  " + [l for l in open(f"/proc/{os.getpid()}/limits") if l.startswith("Max open files")][0].strip())
files = []
try:
    while True:
        files.append(open("/dev/null"))
except OSError as e:
    print(f"  opened {len(files)} files (plus stdin, stdout, stderr), then: {e}")
for f in files:
    f.close()
resource.setrlimit(resource.RLIMIT_NOFILE, (hard, hard))
print(f"  raised soft limit to the hard limit: {resource.getrlimit(resource.RLIMIT_NOFILE)}")
try:
    resource.setrlimit(resource.RLIMIT_NOFILE, (hard * 2, hard * 2))
    print("  raised the hard limit too")
except (ValueError, OSError) as e:
    print(f"  raising the hard limit as an unprivileged user: {type(e).__name__}: {e}")
EOF
prlimit --nofile=64:256 setpriv --reuid 1000 --regid 1000 --clear-groups python3 fds.py | tee fd.txt
grep -q 'Too many open files' fd.txt && grep -q 'opened 61 files' fd.txt && grep -q 'not allowed' fd.txt && grep -q 'to the hard limit: (256, 256)' fd.txt \
  && ok "EMFILE at the soft limit of 64; the soft limit could be raised to the hard limit, the hard limit not" \
  || bad "file-descriptor limit behaviour not as expected"

section "2. The listen backlog: a full accept queue drops new connections"
cat > backlog.py <<'EOF'
import socket, subprocess, sys, time
backlog, clients = int(sys.argv[1]), int(sys.argv[2])
srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 9000)); srv.listen(backlog)          # never calls accept()
ss = subprocess.run(["ss", "-ltnH", "sport = :9000"], capture_output=True, text=True).stdout.split()
print(f"  listen({backlog}): ss shows Recv-Q {ss[1]} (waiting to be accepted), Send-Q {ss[2]} (the backlog in use)")
socks, done, timed_out = [], 0, 0
for i in range(clients):
    c = socket.socket(); c.settimeout(1.5)
    try:
        c.connect(("127.0.0.1", 9000)); done += 1
    except socket.timeout:
        timed_out += 1
    socks.append(c)
ss = subprocess.run(["ss", "-ltnH", "sport = :9000"], capture_output=True, text=True).stdout.split()
print(f"  {clients} clients: {done} connected, {timed_out} timed out; ss now shows Recv-Q {ss[1]}, Send-Q {ss[2]}")
EOF
nstat -n >/dev/null
python3 backlog.py 8 14 | tee bl.txt
nstat -az TcpExtListenOverflows TcpExtListenDrops | awk 'NR>1 {print "  nstat: " $1 " " $2}' | tee bl2.txt
ov=$(awk '/ListenOverflows/ {print $3}' bl2.txt)
grep -q 'Recv-Q 9, Send-Q 8' bl.txt && grep -q '9 connected, 5 timed out' bl.txt && [ "${ov:-0}" -gt 0 ] \
  && ok "with backlog 8 the queue held 9 connections; the rest timed out and ListenOverflows rose" \
  || bad "backlog behaviour not as expected (overflows ${ov:-none})"

section "3. somaxconn silently caps the backlog an application asks for"
echo "  net.core.somaxconn = $(sysctl -n net.core.somaxconn), net.ipv4.tcp_max_syn_backlog = $(sysctl -n net.ipv4.tcp_max_syn_backlog), net.ipv4.tcp_syncookies = $(sysctl -n net.ipv4.tcp_syncookies)" | tee cap.txt
sysctl -qw net.core.somaxconn=16
python3 backlog.py 4096 0 | tee -a cap.txt
sysctl -qw net.core.somaxconn=4096
grep -q 'net.core.somaxconn = 4096,' cap.txt && grep -q 'listen(4096): ss shows Recv-Q 0 (waiting to be accepted), Send-Q 16 ' cap.txt \
  && ok "the application asked for 4096 and got 16: the backlog is min(listen argument, somaxconn)" \
  || bad "somaxconn cap not as expected"

section "4. Ephemeral ports: a small range runs out per destination"
sysctl -qw net.ipv4.ip_local_port_range="40000 40009"
echo "  net.ipv4.ip_local_port_range = $(sysctl -n net.ipv4.ip_local_port_range | tr '\t' ' ')"
cat > ports.py <<'EOF'
import socket, threading
srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("0.0.0.0", 9100)); srv.listen(1024)
keep = []
threading.Thread(target=lambda: [keep.append(srv.accept()) for _ in iter(int, 1)], daemon=True).start()
def fill(dst):
    socks = []
    while True:
        c = socket.socket()
        try:
            c.connect((dst, 9100)); socks.append(c)
        except OSError as e:
            return socks, e
a, ea = fill("127.0.0.1")
print(f"  to 127.0.0.1:9100: {len(a)} connections, then: {ea}")
b, eb = fill("127.0.0.2")
print(f"  to 127.0.0.2:9100 (another destination): {len(b)} more, reusing ports {sorted(s.getsockname()[1] for s in b)[:3]}...")
EOF
python3 ports.py | tee ports.txt
sysctl -qw net.ipv4.ip_local_port_range="32768 60999"
grep -q '127.0.0.1:9100: 10 connections, then: \[Errno 99\] Cannot assign requested address' ports.txt && grep -q '10 more' ports.txt \
  && ok "10 ports gave 10 connections per destination, then EADDRNOTAVAIL; another destination reused the same ports" \
  || bad "port-range behaviour not as expected"

section "5. TIME_WAIT holds ports; tcp_tw_reuse decides whether new connections may reuse them"
sysctl -qw net.ipv4.ip_local_port_range="41000 41009"
cat > tw.py <<'EOF'
import socket, subprocess, sys, threading, time
srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", 9200)); srv.listen(64)
def serve():
    while True:
        s, _ = srv.accept(); s.recv(1); time.sleep(0.2); s.close()
threading.Thread(target=serve, daemon=True).start()
for i in range(10):                       # the client closes first, so the client side keeps TIME_WAIT
    c = socket.socket(); c.connect(("127.0.0.1", 9200)); c.close()
time.sleep(4)                             # the server closes them one at a time, 0.2 s apart
tw =subprocess.run(["ss", "-tanH", "state", "time-wait", "dport = :9200"], capture_output=True, text=True).stdout.count("\n")
c = socket.socket()
try:
    c.connect(("127.0.0.1", 9200)); r = f"connected from port {c.getsockname()[1]}"
except OSError as e:
    r = str(e)
print(f"  tcp_tw_reuse={sys.argv[1]}: {tw} sockets in TIME_WAIT; a new connection: {r}")
EOF
for r in 0 2; do sysctl -qw net.ipv4.tcp_tw_reuse=$r; python3 tw.py $r; [ $r = 0 ] && sleep 61; done 2>&1 | tee tw.txt
sysctl -qw net.ipv4.ip_local_port_range="32768 60999"
grep -q 'tcp_tw_reuse=0: 10 sockets in TIME_WAIT; a new connection: \[Errno 99\]' tw.txt && grep -q 'tcp_tw_reuse=2: 10 sockets in TIME_WAIT; a new connection: connected' tw.txt \
  && ok "with all 10 ports in TIME_WAIT, tw_reuse=0 refused a new connection; tw_reuse=2 (the default, loopback only) reused one" \
  || bad "TIME_WAIT reuse not as expected"

section "6. conntrack: a namespaced table with a global limit"
nft add table inet lab; nft add chain inet lab out '{ type filter hook output priority 0; }'; nft add rule inet lab out ct state new counter
echo "  nf_conntrack_max = $(sysctl -n net.netfilter.nf_conntrack_max), buckets = $(sysctl -n net.netfilter.nf_conntrack_buckets), udp timeout = $(sysctl -n net.netfilter.nf_conntrack_udp_timeout) s, tcp established timeout = $(sysctl -n net.netfilter.nf_conntrack_tcp_timeout_established) s"
merr=$(sysctl -w net.netfilter.nf_conntrack_max=1000 2>&1)
echo "  changing nf_conntrack_max inside the container: $merr"
sysctl -qw net.netfilter.nf_conntrack_udp_timeout=5
python3 -c '
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
for p in range(20000, 20200): s.sendto(b"x", ("127.0.0.1", p))'
lst() { conntrack -L -p udp 2>/dev/null | grep -c 'dport=20'; }
c1=$(conntrack -C); l1=$(lst); sleep 7; c2=$(conntrack -C); l2=$(lst); c3=$(conntrack -C)
echo "  after 200 UDP flows: conntrack -C $c1, conntrack -L lists $l1"
echo "  7 s later, with a 5 s UDP timeout: conntrack -C $c2, conntrack -L lists $l2, conntrack -C after the listing $c3"
echo "$merr" | grep -q 'not permitted' && [ "$l1" -ge 200 ] && [ "$l2" -lt 10 ] \
  && ok "each flow made an entry, entries expired after the per-namespace timeout, and the global maximum was read-only here" \
  || bad "conntrack behaviour not as expected ($c1/$l1, $c2/$l2)"

section "Result"
echo "passed: $pass  failed: $fail"
[ "$fail" = 0 ]
