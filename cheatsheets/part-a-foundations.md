# Night before: Foundations (Part A)

Sections are added as each Part A chapter is written. Written so far: all of Part A, A1 to A19.

## A10 IP, CIDR, ARP, routing and NAT

**The 60-second version.** Longest-prefix route lookup → on-link or via gateway → ARP for the next
hop's MAC → send. IPs stay, MACs change, TTL drops per router. Forwarding needs `ip_forward=1`; strict
`rp_filter` drops asymmetric replies. SNAT on the way out, conntrack reverses replies, so replies must
come back through the same device. DNAT publishes inside services; kube-proxy implements a ClusterIP as DNAT to one of several backends.

| | |
|---|---|
| Usable hosts | 2^(32-p) - 2 up to /30; /31 = 2; /32 = 1; AWS reserves 5 per subnet |
| Block sizes | /27 = 32, /26 = 64, /25 = 128, /22 = 1024 |
| Private | 10/8, 172.16/12, 192.168/16; CGNAT 100.64/10; link-local 169.254/16 |
| Docs ranges | 192.0.2/24, 198.51.100/24, 203.0.113/24 |
| ARP | request broadcast, reply unicast; STALE still used, re-probed by unicast to the old MAC |
| Local ARP failure | ping shows `From <own IP> ... Destination Host Unreachable` |
| Neighbour cap | `gc_thresh3` = 1024 → "neighbour table overflow" |
| rp_filter | 0 off, 1 strict, 2 loose; max(all, iface); kernel default 0, systemd sets 2; prove with log_martians |
| NAT hooks | DNAT PREROUTING + OUTPUT (local); SNAT POSTROUTING; first packet only; `conntrack -D` after changes |
| NAT costs | state (table full drops), same return path, hidden client, inbound rules, hairpin; ~64k ports per destination |

```text
ip route get IP     ip neigh     ip -s link     traceroute -n IP     tracepath IP
tcpdump -eni IF arp     arping -D -I IF IP     iptables -t nat -S     conntrack -L
```

Debug order: route → neighbour → filter → translation → return path.

## A11 TCP in depth

**The 60-second version.** Handshake agrees sequence numbers and options (MSS, window scale, SACK,
timestamps). Full accept queue → SYNs dropped → whole-second delays or timeouts. Loss: fast retransmit
or a backing-off timer. Two windows: receive (receiver) and congestion (network; starts at 10 segments,
doubles per RTT). New connections are slow, reused ones fast. The first closer holds TIME_WAIT for
60 s, which exhausts ports. Default keepalive needs over two hours.

| | |
|---|---|
| Measured (100 ms RTT) | 200 KB: 0.60 s new (0.50 s with a 1 MB receive buffer), 0.20 s reused; cwnd 10→20→40→80 |
| SYN retries, Linux 6.5+ | 1, 1, 1, 1, 1, 2, 4... s (6 retries + 4 linear); connect gives up at ~131 s. Older kernels: 1, 2, 4, 8 |
| Min RTO; established give-up | 200 ms; ≥ 924.6 s modelled (`tcp_retries2` = 15); `TCP_USER_TIMEOUT` per socket |
| Listen backlog | min(backlog, somaxconn 4096) bounds SYN and accept queues; full accept queue drops SYNs; `TcpExtListenOverflows` |
| CLOSE_WAIT | application bug: not closing |
| TIME_WAIT | first closer; 60 s; `tcp_tw_reuse=1` for outgoing after `tcp_tw_reuse_delay` (1000 ms) |
| Throughput ceiling | window / RTT (1 Gbit/s × 100 ms ≈ 12.5 MB in flight) |
| Nagle / delayed ACK | +1 RTT on split writes (`TCP_NODELAY`); delayed ACK 40-200 ms (`TCP_QUICKACK`) |
| Keepalive defaults | 7200 / 75 / 9 = 7875 s |

```text
ss -tan state time-wait     ss -tan state close-wait     ss -ltn     ss -tin dst IP
nstat -az TcpRetransSegs TcpExtListenOverflows
```

## A12 UDP and DNS in depth

**The 60-second version.** A cached database with no invalidation: stub (resolv.conf, search, ndots) →
recursive resolver (walks root → TLD → authoritative, caches answers and NXDOMAINs) → authoritative.
Changes wait for TTLs. UDP means the client retries: glibc 5 s per silent server. Big answers set `tc`
and need TCP 53. `aa` = from the source; `ra` = resolver. DNSSEC fails as SERVFAIL (`+cd` to check).

| | |
|---|---|
| Measured cache | TTL 60 → 57 after 3 s; NXDOMAIN kept 20.4 s (SOA negative TTL 20) |
| Negative TTL | min(SOA TTL, SOA minimum) |
| Dead first server (measured) | silent 5.0 s; unowned address on subnet 3.1 s (ARP); refused 0 s; `timeout:1` 1.0 s; no memory between lookups |
| ndots | `ndots:5` → 3 queries for `www.lab.test`; `ndots:1` → 1; in glibc names that do not resolve walk the list anyway (musl does not) |
| UDP size | ~1232 bytes (glibc stub: 512 unless `edns0`); `tc` → TCP; allow TCP 53; dropped fragments time out |
| NODATA vs NXDOMAIN | NOERROR + 0 answers vs name does not exist |
| musl | all servers in parallel, first reply wins (even NXDOMAIN); TCP fallback from 1.2.4 |
| Encrypted | DoT 853, DoH 443 |

```text
dig name   dig @auth name +norecurse   dig +trace name   dig name +cd   getent ahosts name   tcpdump port 53
```

## A13 TLS, PKI and mutual TLS

**The 60-second version.** Ephemeral key exchange gives secret keys and forward secrecy; the
certificate chain says the key belongs to the name; CertificateVerify proves the server holds the key;
Finished proves nobody altered the handshake. Clients check chain, signatures, SAN, dates, EKU. Most
incidents are expiry, missing intermediate, wrong name, untrusted private CA, or a process that never
reloaded.

| | |
|---|---|
| Handshake (measured, 100 ms RTT) | TLS 1.3 0.105 s (1 RTT); TLS 1.2 0.207 s (2 RTT); HelloRetryRequest adds 1 |
| Chain to serve | leaf + intermediates, not the root |
| Missing intermediate | curl/Java/Go/Python fail (`unable to get local issuer certificate`); Chrome/Safari fetch it, Firefox preloads public ones |
| Name | SAN (browsers ignore CN); `*.x.com` matches one label; IPs need an IP SAN |
| No SNI | default certificate is served |
| Resumption | 1.3 tickets arrive after the handshake; 0-RTT data is replayable |
| mTLS rejection in 1.3 | on the client's first read: curl 56, `certificate required` / `unknown ca` |
| Revocation | soft-fail OCSP, CRLs, browser lists; short lifetimes are the real control |
| mTLS CA | private: public CAs no longer issue `clientAuth` |
| curl timing | TLS time = `time_appconnect - time_connect` |

```text
openssl s_client -connect H:443 -servername H -showcerts </dev/null
openssl x509 -noout -subject -issuer -dates -ext subjectAltName,extendedKeyUsage -in cert.pem
openssl verify -CAfile root.pem -untrusted int.pem leaf.pem
curl --cacert root.pem --cert client-chain.pem --key client.key https://H/
```

## A14 HTTP/1.1, HTTP/2, HTTP/3 and QUIC

**The 60-second version.** Same semantics, different transport. HTTP/1.1: one request at a time per
TCP connection. HTTP/2: many streams on one TCP connection, HPACK, flow control; a loss stalls every
stream. HTTP/3: QUIC over UDP, independent streams, one combined handshake, connection IDs. Reuse
connections; line up idle timeouts; balance HTTP/2 per request.

| | |
|---|---|
| First byte (100 ms RTT) | h1 plain 0.20 s; h1/h2 + TLS 1.3 0.30 s; h3 0.20 s; reused 0.10 s |
| 30 × 10 KB | h1 serial 3.25 s; h1 ×6 0.73–0.94 s; h2 0.82–0.93 s; h3 0.42 s |
| 3 MB, 2% loss | h1 ×6 0.8 to 3.1 s; h2 one connection 5.9 to 22.6 s; h3 2.4 to 2.9 s (nginx 1.26 artefact likely) |
| HPACK | header block 38 → 13 bytes on the repeat |
| nginx h2 SETTINGS | 128 concurrent streams |
| h2c | prior knowledge only; `Upgrade: h2c` ignored |
| HTTP/3 discovery | `Alt-Svc` or DNS HTTPS record; falls back to TCP silently |
| Idle timeouts | sender < receiver on every hop |
| 502 / 504 / 499 | upstream failed / too slow / client gave up |

```text
curl -w 'v=%{http_version} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} new=%{num_connects}\n'
curl --http3-only -sI https://H/    curl -sI https://H/ | grep -i alt-svc    nghttp -nv https://H/
```

## A15 Load balancing, proxies, CDNs and anycast

**The 60-second version.** L4 picks per connection; L7 per request. Least connections or two random
choices beat round robin when cost varies. Health checks limit failures to about `inter × fall`;
retries cover only idempotent requests. Consistent hashing moves only the removed server's keys.
Pass the client address with `X-Forwarded-For` (trust from the right) or the PROXY protocol.

| | |
|---|---|
| Slow backend, 600 requests | round robin 200 to it, p95 0.31 s; least connections 7, p95 0.03 s; random(2) 54 to 81, p95 unchanged |
| Health check 1 s × 2 | down after 1.1 to 1.7 s; window: 11/33 got 503 after 3 s (retries to same server), 0 with `option redispatch` |
| nginx defaults | `max_fails=1 fail_timeout=10s`; retries GET, never a sent POST (502) |
| Hashing, remove 1 of 3 | consistent 0 of 207 others moved; map-based 101 of 201 |
| Kept-alive connection | L4: 60/0/0; L7: 20/20/20 |
| PROXY v1 | `PROXY TCP4 src dst sport dport` |
| CDN | `s-maxage`, `private` (no shared cache) vs `no-store` (none), `stale-while-revalidate`, cache key + `Vary` (CDN-specific), origin shield |
| Global | anycast (BGP, fast failover) vs DNS GSLB (per resolver, TTL-bound) |

## A16 VPNs and firewalls

**The 60-second version.** A tunnel wraps private packets in encrypted public ones; WireGuard's allowed
IPs route outbound and filter inbound. Tunnels shrink the MTU (WireGuard 1420); PMTUD needs ICMP
frag-needed, and blocking it makes big transfers hang; clamp the MSS. Stateful firewalls accept
established traffic first, so rule changes do not cut open connections.

| | |
|---|---|
| WireGuard on the wire | UDP; handshake 148 + 92 bytes; data padded to 16 (capped at MTU) + 32 bytes; outer without DF |
| Overheads | WireGuard 60/80, VXLAN 50, GRE 24, IPsec ESP ~50 to 73 |
| Black hole (measured, routed path) | ICMP allowed 2.5 ms; dropped: 0 bytes in 5 s; MSS 1360: fixed |
| PMTUD ICMP | v4 type 3 code 4; v6 type 2 |
| Drop vs reject | 3.0 s timeout vs 0.02 s refused |
| Rule deleted | open connection 16/16 still answered; `conntrack -D` to cut |
| IPsec | IKE UDP 500, NAT-T UDP 4500, ESP proto 50 |
| AWS | SG stateful allow-only; NACL stateless, ephemeral 1024-65535 |
| NetworkPolicy | default allow until selected; CNI enforces; allow DNS on egress |
| Traps | IPv6 rules and ICMPv6 ND; Docker ports bypass INPUT; `accept` ends only its own base chain |

## A17 Packet capture

**The 60-second version.** A capture is a copy at one point; choose the point for the question and
compare both ends to split network from application time. Filter in the kernel (BPF), keep headers
only, use ring buffers. Host captures show offload-merged packets and miss losses upstream. TLS 1.3
shows only the ClientHello; decrypt your own clients with `SSLKEYLOGFILE`.

| | |
|---|---|
| Flags | `[S]` `[S.]` `[.]` `[P.]` `[F.]` `[R.]` |
| New connections | SYN without ACK (filter below) |
| Capture point (measured) | handshake 40.5 ms at client, 0.039 ms at server; incoming tap is before the firewall |
| TLS 1.3, no keys | SNI + ALPN only |
| Retransmissions | count at the sender: kernel 32, receiver's capture 17 + 3 out-of-order |
| Offloads | server TSO/GSO: 1 MB in 113 packets up to 34,752 bytes (727 × 1,448 with offloads off) |
| Snap 96 / ring | 102 KB vs 5.3 MB; `-C 1 -W 3` |

```text
tcpdump -i any -nn -s 96 -w f.pcap 'host H and port P'    tshark -r f.pcap -q -z expert    -o tls.keylog_file:keys.log
tcpdump -nn 'tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn'   # new connections
```

## A18 Numbers: capacity, queueing, percentiles

**The 60-second version.** In flight = rate × latency. Latency ∝ 1 / (1 − utilisation): plan 50 to 70%
at peak. Percentiles do not average; aggregate histograms. Fan-out turns a backend's p99 into the user's
median. Closed-loop load tests hide stalls. Serial availability multiplies.

| | |
|---|---|
| Little's law | L = λW (simulated 4.06 vs 4.07) |
| M/M/1 (simulated, S = 10 ms) | mean 20 / 33 / 51 / 106 / 196 ms at 50 / 70 / 80 / 90 / 95%; p99 150 → 947 ms from 70 to 95% |
| Real server (5 ms work) | 49% busy p99 24.0 ms; 87% busy p99 48.9 ms (same-arrival simulation 47.5; other runs 73 to 161) |
| Pooling at 90% | 1 server p99 486 ms; 8 servers 73 ms |
| Percentiles | averaged 65 ms vs true 116 ms |
| Fan-out | 1 − 0.99^N: 10% / 39% / 63% at 10 / 50 / 100 |
| Coordinated omission | closed loop p99 2 ms vs open loop 930 ms |
| Availability | 99.9% = 43.2 min / 30 d; series multiply (independent failures) |
| Kingman | wait ≈ S · ρ/(1−ρ) · (ca² + cs²)/2 |
| Conversions | 1M/day ≈ 12/s; 1 Gbit/s ≈ 125 MB/s |

## A1 Processes, threads and signals

**The 60-second version.** fork copies, exec replaces (same PID), wait collects. Zombies are dead and
only the parent's `wait()` removes them; orphans go to PID 1, which must reap. PID 1 gets no default
signal actions, so without a handler it ignores SIGTERM. Exit code = 128 + signal.

| | |
|---|---|
| Zombie | `Z`; `kill -9` does nothing; parent's `wait()` reaps |
| docker stop -t 10 (measured) | sleep as PID 1 10.4 s / 137; `--init` 0.5 s / 143; handler 0.5 s / 0; `sh -c` 10.5 s / 137 |
| Zombies (measured) | python PID 1: 20; tini: 0 |
| Exit codes | 143 TERM, 137 KILL, 130 INT |
| Uncatchable | SIGKILL, SIGSTOP |
| Threads | same TGID; `/proc/PID/task`; count in `pids.max` |
| Grace | Kubernetes 30 s default incl. `preStop` |

```text
ps -eo pid,ppid,stat,comm --forest    grep -E 'SigCgt|SigIgn' /proc/1/status    docker run --init    CMD ["app"]
```

## A2 CPU scheduling and load

**The 60-second version.** Weights (nice, `cpu.weight`, requests) split contended CPU; quotas
(`cpu.max`, limits) cap it per 100 ms period and throttle bursts. Load average = runnable + `D`,
host-wide and slow. Prefer throttling counters and PSI.

| | |
|---|---|
| nice | 0 = 1024, 10 = 110: 90% / 10% on one CPU |
| cpu.weight | default 100; shares 1024 → 100, 512 → 59 (runc 1.3.2+); split 1.68:1 |
| Throttling (measured) | `--cpus 1`, 3 busy + task: 5 ms task p50 49.7, p99 62.1 ms, 59/59 periods throttled |
| Evidence | `cpu.stat` `nr_throttled`, `throttled_usec`; `cpu.pressure` |
| Load average | runnable + D; host-wide in containers |
| Context switches | voluntary = waiting; involuntary = preempted |
| Kubernetes | request → weight; limit → `cpu.max`; static CPU manager → exclusive cores |

```text
cat /sys/fs/cgroup/{cpu.max,cpu.weight,cpu.stat,cpu.pressure}    vmstat 1    pidstat -w 1    mpstat -P ALL 1
```

## A3 Memory

**The 60-second version.** Pages are allocated on first touch (overcommit). Page cache is reclaimable
and counts against limits; anonymous memory over `memory.max` gets the OOM killer (137, `OOMKilled`).
Victim = largest badness + `oom_score_adj`. RSS double-counts shared pages; use PSS and working set.
`free` in a container shows the host.

| | |
|---|---|
| Overcommit (measured) | 1 GiB mapped: RSS 9 MB; touched: 1 GiB, one minor fault per page |
| Faults | first disk read: 1 major, 15 ms (readahead); second 1 ms |
| RSS vs PSS | shared 100 MiB file: 110 MB vs 55 MB |
| Cache under limit | 512 MiB read under 128 MiB: about 700 `max` events, no OOM |
| OOM | anonymous over `memory.max` → 137, `OOMKilled` |
| Victim | memory + `oom_score_adj` × limit / 1000; adj 1000 flipped the victim |
| Read in containers | `memory.max`, `memory.current`, `memory.stat`, `memory.events`, `memory.pressure` |

```text
cat /sys/fs/cgroup/memory.{max,current,events}    grep -E 'Rss|Pss' /proc/PID/smaps_rollup    dmesg | grep -i 'out of memory'
```

## A4 cgroups v2 and namespaces

**The 60-second version.** Container = namespaces (view) + cgroups (limits) + root filesystem + security
profile, on the host kernel. Namespaces do not isolate the kernel or global `/proc` figures. cgroup v2 is
one tree, processes only in leaves. `memory.max` kills; `memory.high` throttles (and can stall).

| | |
|---|---|
| Namespaces | mnt, uts, ipc, pid, net, user, cgroup, time |
| Not isolated (measured) | `uname -r`, `/proc/meminfo`, `/proc/loadavg`, `vm.swappiness`, clock |
| No internal processes | `subtree_control` write → `EBUSY` until processes move to a leaf |
| Measured limits | `pids.max` 20 → Cannot fork; `cpu.max 20000 100000` → 20%; `memory.max` 64M → OOM, 137; `memory.high` 64M, no swap → unfinished after 60 s |
| v2 extras | `memory.high/low/min`, PSI, writeback accounting, delegation |
| Kubernetes | cgroup v2 required by default (1.35+), driver over CRI, `podPidsLimit`, `RuntimeClass` sandboxes, `hostUsers: false` (GA 1.36) |

```text
lsns    ls -l /proc/PID/ns    nsenter -t PID -n CMD    cat /proc/PID/cgroup    stat -fc %T /sys/fs/cgroup
```

## A5 Capabilities, seccomp and LSMs

**The 60-second version.** Root = about 40 capabilities; default container root has 14. Non-root has none
effective. `no_new_privs` stops setuid escalation. seccomp filters system calls (default profile blocks
about 50). LSMs (AppArmor, SELinux) add mandatory access control.

| | |
|---|---|
| Default caps (measured) | root 14 (`a80425fb`); user 1000: 0 effective, 14 bounding; drop ALL: 0; privileged: 41 |
| EPERM causes | missing capability, seccomp ERRNO rule; EACCES with correct modes: LSM |
| no_new_privs (measured) | setuid `id`: euid 0 without, stays 1000 with |
| seccomp (measured) | default (about 44 calls disabled) blocks `unshare --user`; ERRNO → EPERM; KILL → exit 159 |
| Ports | `ip_unprivileged_port_start` = 0 in Docker containers (not host network) and containerd 2.0+ |
| Kubernetes | PSA `restricted`: `runAsNonRoot`, drop ALL, `allowPrivilegeEscalation: false`, `RuntimeDefault`; read-only root as extra |

```text
grep -E 'Cap|Seccomp|NoNewPrivs' /proc/PID/status    capsh --decode=MASK    cat /sys/kernel/security/lsm    ausearch -m avc
```

## A6 systemd and the boot process

**The 60-second version.** Firmware → boot loader → kernel + initramfs → root → systemd → default target.
Each service runs in its own cgroup. Dependencies (`Requires`) are not ordering (`After`). Restarts stop at
the start limit. Stop = SIGTERM, then SIGKILL after `TimeoutStopSec`.

| | |
|---|---|
| Ordering (measured) | `Requires=` alone: app started 2 s before its dependency finished; with `After=`: 0.04 s after |
| Start limit (measured) | burst 3 in 20 s: 3 starts, then "Start request repeated too quickly" (Result stayed exit-code); kubelet unit disables the limit |
| `MemoryMax=` (measured) | 32M, 128 MiB allocation: `Result=oom-kill` |
| Stop (measured) | SIGTERM ignored, `TimeoutStopSec=3`: SIGKILL after 3.0 s, `Result=timeout` |
| Network | order after `network-online.target` for connectivity |
| Journal | persistent with `/var/log/journal` or `Storage=persistent`; synced every 5 min |

```text
systemctl status U    journalctl -u U -b    systemd-analyze critical-chain    systemctl edit U    systemctl reset-failed U
```

## A7 Filesystems and I/O

**The 60-second version.** Inodes are files, names point to them; space is freed only with no names and
no open descriptors. ENOSPC can be inodes or reserved blocks. `write()` reaches the page cache; `fsync`
reaches stable storage, at a price. In `iostat`, trust await and queue size, not `%util`.

| | |
|---|---|
| Deleted but open (measured) | du 1 MiB vs df 201 MiB; `lsof +L1`; truncate via `/proc/PID/fd/N` |
| Inodes (measured) | 128/128 used at 1% space: ENOSPC; `df -i` |
| Reserved | 5% for root |
| Write path (measured) | 200 MiB buffered 0.06 s; fsync 4.3 ms each; O_DIRECT still needs fsync |
| Durable new file | fsync file, rename, fsync directory |
| iostat | await includes queue; aqu-sz = IOPS × await; %util 91% at one request in flight, 100% at 40× IOPS |

```text
df -h; df -i    lsof +L1    stat F    grep -E '^(Dirty|Writeback):' /proc/meminfo    iostat -x 1    fio ...
```

## A8 Performance tooling and eBPF

**The 60-second version.** Method first: USE per resource, RED per service, then the first-60-seconds
counters. strace stops the process at every system call (591× slower for a syscall-heavy `dd` in the lab); eBPF aggregates in the
kernel (within noise). perf samples where CPU goes, if symbols and frame pointers exist. The verifier refuses
programs it cannot prove safe.

| | |
|---|---|
| First 60 s | `uptime`, `dmesg -T \| tail`, `vmstat 1`, `mpstat -P ALL 1`, `pidstat 1`, `iostat -xz 1`, `free -m`, `sar -n DEV,TCP,ETCP 1`, `top`; plus `/proc/pressure/*` |
| strace (measured) | 0.035 s → 20.7 s; finds `ENOENT` on config paths; `-c` and `-e` still stop at every call unless `--seccomp-bpf` |
| perf (measured) | `record -F 999 -g`: 99.8% in one function; `<not supported>` cycles in a VM |
| eBPF hooks | kprobe/fentry, tracepoint, uprobe/USDT, perf event, XDP, tc, cgroup |
| Verifier (measured) | `while (1)` rejected; NULL read via helper fails safely, value 0; bounded loops since 5.3 |
| Privileges | `CAP_BPF` + `CAP_PERFMON` or `CAP_NET_ADMIN` (5.8+), or `CAP_SYS_ADMIN`; unprivileged off by default |

```text
strace -f -tt -T -e trace=openat,connect -p PID    perf record -F 99 -g -p PID -- sleep 30    bpftrace -e 'tracepoint:raw_syscalls:sys_enter { @[comm] = count(); }'
```

## A9 Kernel tuning with sysctl and limits

**The 60-second version.** Find the error, then the limit. EMFILE is the process's soft `RLIMIT_NOFILE`,
set by whoever starts it (systemd `LimitNOFILE=`, not `limits.conf`; containers inherit the daemon's, 1024 soft on current systemd hosts); ENFILE is
`fs.file-max`. The accept queue is min(backlog, `somaxconn`). Ports run out per destination. The conntrack
limit's value is global, checked per namespace. Networking sysctls are mostly per namespace; pods may set the safe ones.

| | |
|---|---|
| Open files (measured) | soft 64: EMFILE after 61; soft → hard allowed; hard needs `CAP_SYS_RESOURCE` |
| Accept queue (measured) | asked 4096, `somaxconn` 16 → `Send-Q 16`; full queue drops SYNs, `ListenOverflows` |
| Ports | 28,232 per destination by default; `EADDRNOTAVAIL`; `TIME_WAIT` 60 s; `tcp_tw_reuse` 0/1/2 |
| conntrack | max value global (read-only in a namespace), enforced per namespace count; timeouts per namespace; "table full, dropping packet" |
| Pods | safe: port range, syncookies, ping_group_range, unprivileged_port_start, reserved ports, keepalive timers, fin_timeout, tcp_rmem/wmem (1.32), slow_start_after_idle and notsent_lowat (1.37), shm_rmid_forced; others need `allowedUnsafeSysctls` |
| Node only (for pods) | `fs.file-max`, `vm.max_map_count` (262144 for Elasticsearch), `fs.inotify.*`, `kernel.pid_max` |

```text
grep 'open files' /proc/PID/limits    ss -lnt    nstat -az TcpExtListenOverflows    conntrack -C; conntrack -S    sysctl --system
```

## A19 Distributed systems

**The 60-second version.** You cannot see the other machine, only wait for it. Timeouts are bets, majorities stop conflicting decisions, leases
can be lost without noticing, fencing tokens stop the late writer, retries need idempotency, and queues are bounded by time.

| | |
|---|---|
| Detection (simulated) | false alarms an hour, 200 healthy workers: 3 s: 486 · 10 s: 17 · 20 s: 0 |
| Majority | 3 survives 1, 5 survives 2; no majority, no writes |
| Lease (measured) | frozen holder wakes up and overwrites; a fencing token refuses it |
| Queue (simulated) | limit below patience: 100 useful/s · above it: 10/s |
| Write timeout | may have happened: idempotency key |
