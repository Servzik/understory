# A9 Kernel tuning with sysctl and resource limits

**Reading time:** 25 minutes · **Priority:** P0 · **Last verified:** 2026-11-18
**Prerequisites:** [A1](01-processes-signals.md), [A4](04-cgroups-namespaces.md), [A6](06-systemd-boot.md);
[A11](11-tcp.md) for the TCP queues and `TIME_WAIT`.

**Progress**

- [ ] I can say which limit produces "Too many open files" and where each one is set
- [ ] I can explain the accept queue, `somaxconn` and the backlog an application asks for
- [ ] I can work out when ephemeral ports or the conntrack table run out, and what to change
- [ ] I can say which sysctls are per namespace (settable per pod) and which are node-wide
- [ ] I ran the lab and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time, and passed the self-check

## Why this exists

Most kernel defaults are sensible, and most "tuning guides" copied between companies change values
nobody can justify. A few limits, though, cause real outages when traffic grows: file descriptors,
listen backlogs, ephemeral ports and the connection-tracking table. Each fails with a specific error or
counter, and each has a specific setting with a reason behind it. Interviews ask for exactly that: the
error, the limit behind it, where it is set (shell, systemd, container runtime, Kubernetes, node), and
whether raising it fixes the cause or hides it.

## Mental model

There are two kinds of knob:

- **Resource limits** (`rlimits`) are per process: the soft limit is enforced, the hard limit is the
  ceiling the process may raise its soft limit to. They are inherited by children and set by whoever
  starts the process: a shell's `ulimit`, `pam_limits` for logins, systemd's `Limit*=`, the container
  runtime.
- **sysctls** are kernel parameters in `/proc/sys`. Some are **global** to the machine (`fs.file-max`,
  most `vm.*`); many networking ones are **per network namespace** (`net.core.somaxconn`,
  `net.ipv4.ip_local_port_range`), so each container or pod has its own copy.

The tuning rule: find the error or counter first, change one value with a reason, and check whether the
limit was the problem or a symptom (a leak, an application not accepting, a connection per request).

The lab runs in a privileged container on Docker Desktop's WSL2 backend (kernel 6.18). Every sysctl it writes is
in the container's own network namespace, which is itself a demonstration of which values are
namespaced. All outputs below are from the tested run.

## How it actually works

### "Too many open files": three limits

```text
  system-wide: fs.file-max = 1618988, fs.nr_open = 1048576, file-nr (allocated, 0, max) = 600 0 1618988
  as uid 1000: soft 64, hard 256
  Max open files            64                   256                  files
  opened 61 files (plus stdin, stdout, stderr), then: [Errno 24] Too many open files: '/dev/null'
  raised soft limit to the hard limit: (256, 256)
  raising the hard limit as an unprivileged user: ValueError: not allowed to raise maximum limit
```

The process was started with `prlimit --nofile=64:256`. It opened 61 files on top of its three standard
streams and then got `EMFILE` (errno 24, "Too many open files"): the **per-process soft limit**
(`RLIMIT_NOFILE`). It could raise its own soft limit to the hard limit, but not the hard limit itself;
that needs `CAP_SYS_RESOURCE`. The three limits:

| Limit | Scope | Error when hit | Where it is set |
|---|---|---|---|
| `RLIMIT_NOFILE` soft/hard | per process | `EMFILE` "Too many open files" | `ulimit -n`, `/etc/security/limits.conf` (logins via PAM), systemd `LimitNOFILE=`, `docker run --ulimit`, the runtime default |
| `fs.nr_open` | ceiling for any process's hard limit | setting a higher limit fails | sysctl, global; kernel default 1048576, systemd 240+ hosts raise it to about 1073741816 |
| `fs.file-max` | all open files on the machine | `ENFILE` "Too many open files in system" | sysctl, global; `fs.file-nr` shows usage |

The usual trap is that the limit you raised is not the one the process got. `limits.conf` applies only to
sessions that go through PAM, not to systemd services; a service gets its unit's `LimitNOFILE=` (systemd
240 and later default to a soft limit of 1024 and a hard limit of 524288, so programs that need more must
raise the soft limit themselves or the unit must set it). The soft default stays at 1024 because programs
using `select()` break on descriptors above 1023. Containers inherit the limit of the daemon that starts them, unless
`--ulimit` or the daemon's `default-ulimits` says otherwise: 1048576 for both here, because Docker Desktop's
VM does not run the daemon under systemd's defaults. On an ordinary systemd host, Docker 29 (with
containerd 2.1) and containerd 2.x under Kubernetes give containers systemd's default, **1024 soft and
524288 hard**, a common surprise for software moved onto newer nodes. Always check the running process:

```bash
grep 'open files' /proc/<pid>/limits        # what it really has
ls /proc/<pid>/fd | wc -l                   # how many it uses
prlimit --pid <pid> --nofile=65536:65536    # change a running process (as root)
```

A count that grows steadily is a **descriptor leak** (sockets not closed, files opened per request); a
higher limit only delays the failure.

### The listen backlog and somaxconn

```text
  listen(8): ss shows Recv-Q 0 (waiting to be accepted), Send-Q 8 (the backlog in use)
  14 clients: 9 connected, 5 timed out; ss now shows Recv-Q 9, Send-Q 8
  nstat: TcpExtListenOverflows 23
  nstat: TcpExtListenDrops 23
  then, after sysctl -w net.core.somaxconn=16:
  listen(4096): ss shows Recv-Q 0 (waiting to be accepted), Send-Q 16 (the backlog in use)
```

(The "then, after" line is a label added here; the other lines are the lab's output.) For a listening socket, `ss -lnt` shows the accept queue's current length in `Recv-Q` and its limit in
`Send-Q`. The server never called `accept()`: the queue filled at 9 (Linux admits one more than the
backlog), the other five clients timed out, and the kernel counted each dropped attempt in
`TcpExtListenOverflows` and `TcpExtListenDrops` ([A11](11-tcp.md#the-server-side-two-queues) explains
the two queues and why the SYNs were dropped). The second test shows the cap: the application asked for
4096 and got 16, because the effective backlog is **min(listen argument, `net.core.somaxconn`)**, with
no warning.

So two things must both be large enough: the sysctl (default 4096 since Linux 5.4, 128 before) and the
backlog the application passes. nginx passes 511 on Linux unless `listen ... backlog=` says otherwise;
Java's `ServerSocket` defaults to 50. The half-open (SYN) queue is also capped by the backlog.
`net.ipv4.tcp_max_syn_backlog` (1024 here) matters only when SYN cookies (`tcp_syncookies=1` here) are
off: then the kernel starts dropping SYNs from peers it has not seen before once the half-open queue
reaches three quarters of this value. A full accept queue usually means the
application is not accepting fast enough; a bigger backlog absorbs bursts but does not fix a stuck
event loop.

### Ephemeral ports

```text
  net.ipv4.ip_local_port_range = 40000 40009
  to 127.0.0.1:9100: 10 connections, then: [Errno 99] Cannot assign requested address
  to 127.0.0.2:9100 (another destination): 10 more, reusing ports [40000, 40001, 40002]...
```

With the range cut to 10 ports, 10 connections to one destination fit, then `EADDRNOTAVAIL` (glibc's
text; musl-based images such as Alpine print "Address not available", as in [A11](11-tcp.md)). A different
destination reused the same ports, because a connection is identified by its four-tuple (source and
destination address and port): the limit is ports **per destination**. The default range 32768 to 60999
gives 28,232 ports. This bites a proxy, a NAT gateway or a service that opens many connections to one
upstream address (one database, one load balancer IP). Fixes, best first: reuse connections (pools,
HTTP keep-alive); add destination addresses; widen the range (`1024 65535` is common, with
`net.ipv4.ip_local_reserved_ports` protecting ports that services listen on); and for clients that must
`bind()` before `connect()`, set `IP_BIND_ADDRESS_NO_PORT` so the port is chosen per destination.

```text
  tcp_tw_reuse=0: 10 sockets in TIME_WAIT; a new connection: [Errno 99] Cannot assign requested address
  tcp_tw_reuse=2: 10 sockets in TIME_WAIT; a new connection: connected from port 41002
```

Closed connections hold their port too: the side that closes first keeps the connection in `TIME_WAIT`
for 60 seconds, a fixed value (`tcp_fin_timeout` is a different timer, for `FIN_WAIT_2`). With all 10
ports in `TIME_WAIT`, a new connection failed when `tcp_tw_reuse=0`; with the default `2` (reuse for
loopback only) it took one over. `tcp_tw_reuse=1` allows reuse for all outgoing connections when TCP
timestamps make it safe ([A11](11-tcp.md#closing-time_wait-and-source-ports) measured it). It never helps
a server's listening port, and `tcp_tw_recycle`, which broke clients behind NAT, was removed in Linux 4.12.

### Connection tracking

```text
  nf_conntrack_max = 262144, buckets = 262144, udp timeout = 30 s, tcp established timeout = 432000 s
  changing nf_conntrack_max inside the container: sysctl: setting key "net.netfilter.nf_conntrack_max": Operation not permitted
  after 200 UDP flows: conntrack -C 200, conntrack -L lists 200
  7 s later, with a 5 s UDP timeout: conntrack -C 200, conntrack -L lists 0, conntrack -C after the listing 0
```

When NAT or stateful firewall rules are in use (Docker, kube-proxy in iptables or nftables mode), the
kernel keeps an entry for every flow ([A16](16-vpn-firewalls.md)). Each of the 200 UDP "flows" (one
packet to each of 200 ports) made an entry. The timeouts are per namespace: with the UDP timeout set to
5 s, the entries had expired 7 s later. In this run the count (`conntrack -C`, which reads this
namespace's `nf_conntrack_count`) still said 200, though, until a listing, which skips and removes expired
entries, brought it to 0. Expired entries are freed by a garbage collector that runs every 1 to 60 seconds
depending on load, and by lookups and listings that meet them, so the count can lag behind what is really
live; how long depends on timing.

The maximum's *value* is global: only the initial network namespace may write it (elsewhere the file is
read-only, mode 0444, which `sysctl` reports as "Operation not permitted"). It is enforced against each
namespace's own count, so every namespace can reach it independently, while all of them share one hash
table and the kernel's memory. When a namespace's table is full, its new flows are dropped and the kernel
logs "nf_conntrack: table full, dropping packet" (or "table full in netns N, dropping packet" for other
namespaces); `conntrack -S` shows `drop` and `early_drop` rising (in the lab both stayed 0, the table was
nowhere near full). It is typical on busy NAT nodes, and in Kubernetes on nodes with many short UDP
flows (DNS). The default TCP established timeout of 432,000 s (5 days) keeps dead connections in the table;
kube-proxy lowers it to 24 hours and sizes the table at 32,768 entries per CPU (minimum 131,072) by
default, through its `--conntrack-tcp-timeout-established`, `--conntrack-max-per-core` and
`--conntrack-min` flags (`conntrack.tcpEstablishedTimeout`, `conntrack.maxPerCore` and `conntrack.min` in
its configuration file).
Each entry costs about 300 bytes of kernel memory, so a million entries is roughly 300 MB.

### Which sysctls a container or pod may set

```text
  default container: nofile soft 1048576, hard 1048576; somaxconn 4096
  --sysctl net.core.somaxconn=1024 --sysctl net.ipv4.ip_local_port_range: somaxconn 1024, port range 20000 50000
  --sysctl fs.file-max=100000: invalid argument "fs.file-max=100000" for "--sysctl" flag: sysctl 'fs.file-max=100000' is not allowed
  --ulimit nofile=4096:8192: soft 4096, hard 8192
```

Docker accepted namespaced sysctls per container and refused a global one. Kubernetes adds a second
filter. Pods set sysctls in `spec.securityContext.sysctls`; the kubelet allows a **safe** set by default
(namespaced and isolated between pods): `kernel.shm_rmid_forced`, `net.ipv4.ip_local_port_range`,
`net.ipv4.tcp_syncookies`, `net.ipv4.ping_group_range`, `net.ipv4.ip_unprivileged_port_start`,
`net.ipv4.ip_local_reserved_ports`, the keepalive and FIN timers `net.ipv4.tcp_keepalive_time`,
`tcp_keepalive_intvl`, `tcp_keepalive_probes` and `tcp_fin_timeout`, the socket buffer bounds
`net.ipv4.tcp_rmem` and `tcp_wmem` (since Kubernetes 1.32), and `net.ipv4.tcp_slow_start_after_idle` and
`tcp_notsent_lowat` (since 1.37). Every other sysctl, including namespaced ones such as
`net.core.somaxconn`, is **unsafe** until it has been vetted and added to that list: the node must allow them with the kubelet's `--allowed-unsafe-sysctls`
(or `allowedUnsafeSysctls` in its configuration), or the pod is rejected with `SysctlForbidden`.
Global sysctls (`fs.file-max`, `vm.max_map_count`) and others Kubernetes offers no pod field for
(`fs.inotify.*`, which are per user namespace, and `kernel.pid_max`, per PID namespace since Linux 6.14)
are set on the node: in its image, by a configuration tool, or by a privileged DaemonSet. Kubernetes has no pod
field for `ulimit`; pods inherit the container runtime's limit (1024:524288 with containerd 2.x on
a systemd host).

### Other values worth knowing, each with its reason

| sysctl | Default (typical) | Why change it |
|---|---|---|
| `vm.max_map_count` | 65530 | Elasticsearch and OpenSearch require at least 262144 memory mappings |
| `fs.inotify.max_user_instances`, `max_user_watches` | 128; scaled with memory | Many file-watching processes per node (kind clusters, log agents): too few instances gives "Too many open files", too few watches "No space left on device" |
| `net.core.netdev_max_backlog` | 1000 | Packets dropped on receive at high packet rates (`/proc/net/softnet_stat` second column) |
| `net.ipv4.tcp_rmem`, `tcp_wmem`, `net.core.rmem_max` | bounds for autotuning, e.g. `tcp_rmem` = 4096 131072 6291456 | Long fat networks need windows of bandwidth × RTT ([A11](11-tcp.md)); `tcp_rmem`/`tcp_wmem` settable per pod since 1.32 |
| `vm.swappiness` | 60 | Lower on database hosts; irrelevant without swap ([A3](03-memory.md)) |
| `kernel.pid_max` | 32768 (or 1024 per CPU if larger); systemd 243+ sets 4194304 on 64-bit | Thread-heavy nodes; per PID namespace since 6.14; see also the cgroup `pids.max` ([A4](04-cgroups-namespaces.md)) |

Settings persist in `/etc/sysctl.d/*.conf`, applied at boot by `systemd-sysctl` and by `sysctl --system`.
A value set with `sysctl -w` is lost at reboot, and a value set in a namespace is lost with it.

## Hands-on

```bash
bash labs/01-linux-internals/run-a9.sh      # about 1.5 minutes (one 61 s wait for TIME_WAIT)
```

Commands to know:

```bash
grep 'open files' /proc/<pid>/limits; ls /proc/<pid>/fd | wc -l; cat /proc/sys/fs/file-nr
systemctl show <unit> -p LimitNOFILE; prlimit --pid <pid> --nofile=65536:65536
ss -lnt                                   # listening sockets: Recv-Q queued, Send-Q backlog
nstat -az TcpExtListenOverflows TcpExtListenDrops
ss -tan state time-wait | wc -l; sysctl net.ipv4.ip_local_port_range net.ipv4.tcp_tw_reuse
conntrack -C; sysctl net.netfilter.nf_conntrack_max; conntrack -S; dmesg | grep conntrack
sysctl -a 2>/dev/null | grep <name>; sysctl --system   # reapply /etc/sysctl.d
```

Break-it exercises (predict first; details on the [lab page](../labs/linux-internals.md)):

1. Run the descriptor test with `prlimit --nofile=64:64`. Can the process raise anything?
2. Set `net.ipv4.tcp_abort_on_overflow=1` before the backlog test. What do the extra clients see?
3. Open connections to 127.0.0.1, 127.0.0.2 and 127.0.0.3 with the 10-port range. How many in total?
4. Run `conntrack -C` every second after the 200 UDP flows without listing. When does it drop?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| `EMFILE` "Too many open files" | Process soft limit | `/proc/<pid>/limits`, fd count | Raise `LimitNOFILE=` or the runtime default; look for a leak first |
| `ENFILE` "... in system" | `fs.file-max` | `/proc/sys/fs/file-nr` near max | Raise `fs.file-max`; find the process holding them |
| Raised `limits.conf`, service still at 1024 | systemd services ignore PAM limits | `systemctl show -p LimitNOFILE` | Set it in the unit (drop-in) |
| Connects time out in bursts, no errors on the server | Accept queue full, SYNs dropped | `ListenOverflows` rising, `Recv-Q` at `Send-Q` | Fix slow `accept()`; raise backlog and `somaxconn` together |
| Backlog raised in the app, `Send-Q` unchanged | Capped by `somaxconn` | `ss -lnt` | Raise `net.core.somaxconn` (per namespace) |
| `EADDRNOTAVAIL` "Cannot assign requested address" | Ephemeral ports to one destination used up | Many `TIME_WAIT` or `ESTAB` to one address | Connection reuse, wider range, more destinations |
| Random new connections dropped on a NAT node | conntrack table full | "table full, dropping packet", `conntrack -S` drops | Raise `nf_conntrack_max`, lower timeouts, avoid NAT for heavy flows |
| Pod rejected with `SysctlForbidden` | Unsafe sysctl not allowed on the node | Pod status | Allow it in the kubelet, or use a safe sysctl |
| Elasticsearch fails its bootstrap checks | `vm.max_map_count` too low | Startup log | Set it on the node |

## Trade-offs and alternatives

- **Raise the limit or fix the use.** Higher descriptor, port and conntrack limits cost little memory and
  buy time; leaks, connection-per-request clients and stuck event loops still fail later. Default: raise
  limits to sensible, documented values *and* alert on usage relative to them.
- **Wide port range or fewer connections.** A wider range is one line; connection pooling removes the
  problem and the handshake cost. Default: pool, and widen the range on proxies and NAT nodes.
- **Node-wide or per-pod tuning.** Node-wide sysctls through the node image are reproducible and apply to
  everything; per-pod sysctls let one workload differ without affecting others, but unsafe ones need node
  configuration anyway. Default: node image for global values, pod sysctls for namespaced exceptions.

## Production concerns

- **Every non-default value documented** with its reason, the metric that justified it and the date; an
  undocumented `sysctl.conf` from a blog post is a liability.
- **Usage alerts**: file descriptors per process against their limit, `ListenOverflows`, `TIME_WAIT` and
  ephemeral-port use toward hot destinations, `nf_conntrack_count` against `nf_conntrack_max`
  (node_exporter exposes `node_nf_conntrack_entries` and `node_nf_conntrack_entries_limit`).
- **Node images and Kubernetes**: global sysctls in the node image, the kubelet's unsafe-sysctl allowlist
  reviewed like any privilege, and kube-proxy's conntrack settings checked on busy nodes.

## Common misconceptions

- **"I set ulimit, so the service has it."** Services get systemd's `LimitNOFILE=`; containers inherit the
  daemon's limit, often 1024 soft on current systemd hosts.
- **"A bigger backlog in the application is enough."** It is capped by `somaxconn` without a warning.
- **"Ports run out at 65,535 connections."** Ephemeral ports run out per destination, at 28,232 by default.
- **"`tcp_fin_timeout` shortens `TIME_WAIT`."** `TIME_WAIT` is fixed at 60 s; that sysctl is for `FIN_WAIT_2`.
- **"Changing nf_conntrack_max in a container is possible."** Only the initial namespace can set it; the
  value then applies to each namespace's own count, and all share one table's memory.
- **"Tuning makes servers faster."** Most of these values prevent failures at scale; they do not speed
  anything up below the limit.

## Interview section

### Say it out loud (about 60 seconds)

> First I find which limit failed. "Too many open files" is EMFILE, the per-process soft limit on file
> descriptors; it is set by whoever starts the process: systemd's LimitNOFILE for services, not
> limits.conf, and the runtime default for containers. ENFILE is the system-wide fs.file-max. In a lab a
> process with a soft limit of 64 failed after 61 files and could raise its soft limit only to the hard
> limit. For connections: the accept queue is the minimum of the application's backlog and somaxconn,
> and when it fills, new SYNs are dropped and ListenOverflows rises. Ephemeral ports run out per
> destination, 28,232 by default, and TIME_WAIT holds them 60 seconds. The conntrack table limit is
> global and drops new flows when full. Most networking sysctls are per namespace, so pods can set the
> safe ones; global ones belong to the node.

### Fundamental

**Q1. A service logs "Too many open files". Walk me through it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** knowing which limit, where it is set, and leak versus limit.

**Strong answer.** That is `EMFILE`: the process hit its soft `RLIMIT_NOFILE`. I check the running
process, not my shell: `grep 'open files' /proc/<pid>/limits` and `ls /proc/<pid>/fd | wc -l`, and `lsof`
to see what the descriptors are. If the count climbs steadily, it is a leak (sockets or files not closed)
and a higher limit only delays it. If the load is real, I raise the limit where the process gets it: a
systemd service's `LimitNOFILE=` in a drop-in (limits.conf does not apply to services); for containers,
`--ulimit` or the runtime's own limit, which is 1024 soft with Docker 29 or containerd 2.x on a systemd
host. In an emergency `prlimit --pid` changes a running process.
If the message is "Too many open files in system", that is `ENFILE` and `fs.file-max`.

**Follow-ups.** *Why is the default soft limit still 1024?* `select()` cannot handle descriptors above 1023.
*Upper bound for the hard limit?* `fs.nr_open`.

**Weak answer:** "Set `ulimit -n unlimited` in the shell."

</details>

**Q2. What does `net.core.somaxconn` do, and when does it matter?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the accept queue and the silent cap.

**Strong answer.** It caps the backlog of every listening socket in the network namespace: the effective
accept queue is the minimum of what the application passes to `listen()` and `somaxconn`. In a lab an
application asked for 4096 with `somaxconn` at 16 and got 16, with no warning; `ss -lnt` shows the limit in
`Send-Q`. It matters when the application cannot accept as fast as connections arrive in bursts: the
queue fills, new SYNs are dropped, clients retry after a second, and `TcpExtListenOverflows` rises. The
default is 4096 since Linux 5.4 (128 before), so on older kernels it was a common bottleneck. But a full
queue usually means the application is slow to accept, and that is the real fix.

**Follow-ups.** *And `tcp_max_syn_backlog`?* With SYN cookies off, it makes the kernel drop SYNs from
unknown peers as the half-open queue nears it; the queue is still capped by the backlog. *Is
somaxconn per pod?* Per network namespace, but Kubernetes treats it as unsafe; the node must allow it.

**Weak answer:** "It's the maximum number of connections."

</details>

### Senior

**Q3. A proxy starts failing with "Cannot assign requested address". What is happening and what do you do?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** ephemeral ports per destination, and fixes in the right order.

**Strong answer.** That is `EADDRNOTAVAIL` on `connect()`: no free local port for that destination. A
connection is a four-tuple, so the limit is per destination address and port, 28,232 ports with the
default range. In a lab with a 10-port range, 10 connections to one address fit and the 11th failed, while
another destination reused the same ports. Closed connections also hold ports in `TIME_WAIT` for 60 s
on the side that closes first, so a proxy opening a connection per request to one upstream runs out
at a few hundred new connections per second. I check `ss -tan` counts by state and destination. Fixes:
keep-alive and connection pools first; more upstream addresses; a wider `ip_local_port_range` with
reserved ports protected; `tcp_tw_reuse=1` for outgoing connections with timestamps.

**Follow-ups.** *Why not `tcp_tw_recycle`?* Removed in 4.12; it broke clients behind NAT. *Does
`tcp_fin_timeout` help?* No, that is `FIN_WAIT_2`.

**Weak answer:** "Raise the open files limit."

</details>

**Q4. Which sysctls can a pod set, and how would you set the others?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** namespaced versus global, and Kubernetes' safe/unsafe split.

**Strong answer.** Only namespaced sysctls can differ per pod, because they live in the pod's own network
or IPC namespace. Kubernetes allows a safe list by default in `securityContext.sysctls`: the port range,
`tcp_syncookies`, `ping_group_range`, `ip_unprivileged_port_start`, reserved ports, the TCP keepalive
timers, `tcp_fin_timeout`, `tcp_rmem` and `tcp_wmem` (1.32), `tcp_slow_start_after_idle` and
`tcp_notsent_lowat` (1.37), and `kernel.shm_rmid_forced`. Other namespaced ones, like `somaxconn`, are
unsafe: the kubelet must list them in `allowedUnsafeSysctls`, or the pod fails with `SysctlForbidden`, and
I would restrict which pods may use them. Global ones such as `vm.max_map_count`, `fs.file-max` or
`fs.inotify.max_user_instances` can only be set on the node: in the node image, by configuration
management or a privileged DaemonSet. Docker shows the same split: in a lab it accepted `somaxconn` per
container and refused `fs.file-max`.

**Follow-ups.** *Why is somaxconn unsafe?* It is not on the vetted list; Kubernetes adds a sysctl only
after showing it is isolated between pods and cannot let a pod use resources beyond its limits. *ulimit per pod?* No field; the runtime default applies.

**Weak answer:** "Run the pod privileged and call sysctl."

</details>

### Staff

**Q5. A Kubernetes node intermittently drops new connections at peak. How do you investigate, and what would you tune?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** working across layers to the limiting resource, with evidence.

**Strong answer.** Drops of *new* connections point at per-flow state, so I check in order. Conntrack:
`dmesg` for "nf_conntrack: table full", `conntrack -S` for `drop` and `early_drop`, and
`node_nf_conntrack_entries` against the limit; nodes with many short UDP flows (DNS) or NAT fill it.
Accept queues: `nstat` `ListenOverflows` in the node and in pods' namespaces. Ephemeral ports: SNAT to a
single destination (an external API through one node IP or a cloud NAT gateway, which has its own
per-destination port limits). Then descriptors on proxies. Fixes follow the cause: raise
`nf_conntrack_max` with kube-proxy's per-core setting and shorter timeouts, NodeLocal DNSCache to cut UDP
flows, connection reuse to the external API or more egress addresses, accept-loop fixes. Every change goes
into the node image with its reason and an alert on usage relative to the new limit.

**Follow-ups.** *Why can the conntrack count mislead?* Expired entries are freed by a periodic collector
or when met by a lookup; in one lab run the count stayed at 200 after every entry had expired, until a
listing removed them. *Cost of a
bigger table?* About 300 bytes per entry.

**Weak answer:** "Add nodes."

</details>

More entries: [interview bank, Linux](../interview-bank/linux.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| EMFILE vs ENFILE | per-process `RLIMIT_NOFILE` vs system `fs.file-max`; `fs.nr_open` caps hard limits |
| Where nofile is set | shell `ulimit`, PAM `limits.conf` (logins only), systemd `LimitNOFILE=` (default 1024:524288), containers inherit the daemon's (1048576 on Docker Desktop, 1024:524288 with Docker 29/containerd 2.x under systemd), `--ulimit` |
| Soft vs hard (measured) | soft 64: EMFILE after 61 files; soft raised to hard; hard not raisable without `CAP_SYS_RESOURCE` |
| Accept queue (measured) | min(backlog, `somaxconn`): asked 4096, got 16; holds backlog + 1; `ListenOverflows` |
| somaxconn default | 4096 since 5.4 (128 before); nginx 511; Java 50 |
| Ephemeral ports | 32768–60999 = 28,232 per destination; `EADDRNOTAVAIL`; TIME_WAIT 60 s fixed |
| tcp_tw_reuse | 0 off, 1 outgoing with timestamps, 2 loopback only (default) |
| conntrack (measured) | max value global, read-only in a namespace, enforced per namespace count; timeouts per namespace; count lagged expiry in this run |
| conntrack defaults | TCP established 432,000 s; kube-proxy 24 h, 32,768 per core, min 131,072 |
| Pods | safe sysctls in `securityContext.sysctls` (incl. `tcp_rmem`/`tcp_wmem` 1.32+); unsafe need kubelet allowlist; global only on the node |

## Self-check

<details markdown="1"><summary>1. Why did the process stop at 61 files with a limit of 64?</summary>

Descriptors 0, 1 and 2 (stdin, stdout, stderr) were already open.

</details>

<details markdown="1"><summary>2. Why did raising the hard limit fail?</summary>

Raising a hard limit needs `CAP_SYS_RESOURCE`; an unprivileged process may only lower it or raise its soft
limit up to it.

</details>

<details markdown="1"><summary>3. The application called listen(4096) and ss shows Send-Q 16. Why?</summary>

`net.core.somaxconn` was 16, and the backlog is the smaller of the two.

</details>

<details markdown="1"><summary>4. Why could the second destination reuse ports the first had exhausted?</summary>

A connection is identified by the four-tuple; the same source port with a different destination is a
different connection.

</details>

<details markdown="1"><summary>5. Why did sysctl refuse to change nf_conntrack_max in the container?</summary>

Its value is global to the machine; only the initial network namespace can change it (the file is
read-only, mode 0444, elsewhere). Each namespace's own count is checked against it.

</details>

<details markdown="1"><summary>6. Why did conntrack -C still show 200 after the entries expired?</summary>

Expired entries are freed lazily, by a garbage collector that runs every 1 to 60 s or when a lookup or
listing meets them; the count includes them until then (in this run, until the listing).

</details>

## Sources

- `getrlimit(2)`, `prlimit(1)`, `proc_sys_fs(5)` (file-max, nr_open). <https://man7.org/linux/man-pages/man2/getrlimit.2.html>
- systemd `systemd.exec(5)` (`LimitNOFILE=`) and the systemd 240 release notes on the default limits. <https://www.freedesktop.org/software/systemd/man/latest/systemd.exec.html>
- Linux kernel documentation: `ip-sysctl` (somaxconn, ip_local_port_range, tcp_tw_reuse, tcp_max_syn_backlog). <https://docs.kernel.org/networking/ip-sysctl.html>
- Linux kernel documentation: netfilter conntrack sysctls. <https://docs.kernel.org/networking/nf_conntrack-sysctl.html>
- Kubernetes, Using sysctls in a Kubernetes Cluster. <https://kubernetes.io/docs/tasks/administer-cluster/sysctl-cluster/>
- Docker Engine 29 release notes (containerd using systemd's default `LimitNOFILE` for containers). <https://docs.docker.com/engine/release-notes/29/>
- Kubernetes, kube-proxy configuration (conntrack settings). <https://kubernetes.io/docs/reference/config-api/kube-proxy-config.v1alpha1/>
- Docker, `docker run --sysctl` and `--ulimit`. <https://docs.docker.com/reference/cli/docker/container/run/>
- nginx `listen` directive (`backlog`). <https://nginx.org/en/docs/http/ngx_http_core_module.html#listen>
- Elasticsearch, virtual memory (`vm.max_map_count`). <https://www.elastic.co/guide/en/elasticsearch/reference/current/vm-max-map-count.html>
