# Progress

**Current phase:** Phase 3 (build); Part A complete, Part C in progress (C1, C2 done). Pilot feedback: "proceed" (2026-11-17), no
corrections requested.

**Next exact step:** C4 (API server: request path, admission, watch). Plan: new lab folder
`labs/05-kubernetes-internals` on a kind cluster (raw watch with `kubectl get --raw` and resourceVersion,
an audit policy and log, a mutating and a validating admission step, API Priority and Fairness metrics and
a 429, server-side apply conflicts), write `docs/03-kubernetes/04-api-server.md`, new bank
`kubernetes-internals.md`, wire (nav, Part C index, lab README, `docs/labs/`, LABS.md, bank index,
`part-c-kubernetes` flashcards and cheat sheet), review, commit. Then C5 to C10 in order (C3 is P1).
Docker Desktop must be running (start `C:\Program Files\Docker\Docker\Docker Desktop.exe` if
`docker info` fails).

## Done

| Phase | Item | Notes |
|---|---|---|
| 0 | Environment check | Docker Desktop 29.9.3 + WSL2 installed by the user on 2026-11-17; Git, kubectl, helm, kind, Go, Terraform, make, Syft, Grype, Cosign, Kyverno CLI, crane, Python venv with MkDocs and Checkov |
| 1 | Scaffold, `CONTENT_PLAN.md`, tracking files | |
| 2 | Pilot (a): Part B, The Life of a Request | 10 pages; lab **tested** on kind; measured shutdown race and real nftables rules folded into B4 and B6 |
| 2 | Pilot (b): F8 Signed-image admission | Chapter; static and cluster labs **tested**; findings on Kyverno failure modes folded in |
| 2 | Site fixes | Includes resolve from any directory; `.claude/launch.json` serves the site in the app's browser pane |
| 3 | A10 IP, CIDR, ARP, routing and NAT | Chapter, namespace lab **tested** (11/11), 6 bank entries + 5 in chapter, 29 flashcards, cheat sheet section; sceptical-reviewer findings (16) applied |
| 3 | A11 TCP in depth | Chapter, lab **tested** (14/14), 5 bank entries + 6 in chapter, 19 flashcards, cheat sheet section; reviewer findings (17) applied. Measurements corrected B2: Linux 6.5+ retries SYNs 1 s apart five times before doubling, a full accept queue drops new SYNs, and a fresh 200 KB transfer was partly receive-window limited |
| 3 | A12 UDP and DNS in depth | Chapter, lab **tested** (15/15; BIND, Unbound, glibc in a local Debian image), 4 bank entries + 5 in chapter, 21 flashcards, cheat sheet section. Measured three "dead nameserver" behaviours: silent 5.0 s, unknown address on the subnet 3.1 s, ICMP refusal 0 s. Reviewer findings (15) applied, including corrections to B1 and B6 (`single-request-reopen` does not serialise queries) |
| 3 | A13 TLS, PKI and mutual TLS | Chapter, lab **tested** (12/12; private root, intermediate, leaves, Python TLS servers), 4 bank entries + 5 in chapter, 24 flashcards, cheat sheet section. Reviewer findings (15) applied: s_client sends SNI by default, CN fallback differs by client, Firefox preloads intermediates instead of AIA fetching, public CAs dropping `clientAuth`. Measured: OpenSSL 3.5 defaults to X25519MLKEM768 (1,533-byte ClientHello); curl 7.87's `time_appconnect` is one round trip late (V-023) |
| 3 | C2 Runtimes: runc, containerd, CRI, rootless | Chapter, C2 part of `labs/04-containers` **tested** (8/8, three full runs; one-node kind 1.37.0 with containerd 2.3.4 and runc 1.4.3, Debian runc 1.1.15 by hand): Docker container's parent is the shim (namespace `moby`, reparented to PID 1), no runc process, bundle in the shim's cwd; `runc create` leaves `runc init` waiting, `start` execs in the same PID; rootless `uid_map 0 1000 1`, root-owned file 65534 and not writable; pause + 2 containers under one shim sharing net/ipc/uts; containerd restart left container PIDs unchanged; killing pause rebuilt the sandbox in about 3 s with a new IP; `hostUsers: false` mapped root to a high UID (GA, empty feature stage); missing RuntimeClass handler fails at sandbox creation. 3 bank entries + 5 in chapter, 27 flashcards. Reviewer findings (15) applied: a kernel exploit from a rootless container still gives host root, Kata plugs in as its own shim, why create/start are split (exec.fifo, CNI runs before runc), pause has `oom_score_adj` -998, 3 s is the whole rebuild not PLEG, November 2025 runc CVEs, user-namespace requirements (Linux 6.3, containerd 2.0, CRI-O 1.25, `idsPerPod`), cgroup driver mismatch, tighter lab assertions. My draft's `stage="BETA"` line was a guess the rerun disproved: never write expected output before the run |
| 3 | C1 Container images: OCI spec, layers, overlayfs | Chapter, new lab `labs/04-containers` **tested** (6/6; Docker 29.9.3 containerd image store, `registry:3`): busybox index of 9 platform images + 8 attestations, every blob hash equal to its name, layer digest vs diff_id; 20 MiB deleted in a later step kept the image at 23.2 MB (vs 2.2 MB) with a `.wh.big.bin` whiteout; a moved tag with the old digest still pullable; overlay copy-up of a whole 10 MiB file for a 2-byte append, 0:0 whiteouts, opaque xattr; container root = image layers + Docker's init layer. New `containers.md` bank (3) + 5 in chapter, new Part C flashcards (20) and cheat sheet. Reviewer findings (16) applied: 9 platforms not 8, `skopeo copy --all --preserve-digests`, copy-up on open-for-write and metadata change, `--squash` and multi-stage caveats, pull-policy drift |
| 3 | A9 Kernel tuning with sysctl and limits | Chapter, lab **tested** (7/7; namespaced sysctls only, inside a privileged container, plus `docker run --sysctl/--ulimit` checks): EMFILE after 61 files at a soft limit of 64, hard limit not raisable; `listen(8)` queue held 9, `ListenOverflows` 23; `listen(4096)` capped to 16 by `somaxconn`; 10-port range exhausted per destination; `tcp_tw_reuse` 0 vs 2 with ports in `TIME_WAIT`; conntrack max read-only in the namespace, `conntrack -C` lagged expiry until a listing; Docker accepted namespaced sysctls and refused `fs.file-max`. 3 bank entries + 5 in chapter, 25 flashcards. Reviewer findings (15) applied: conntrack max is a global value checked per namespace count, Kubernetes safe sysctls now include tcp_rmem/wmem (1.32) and two more (1.37), kube-proxy flag names, Docker 29/containerd 2.x containers get 1024:524288 on systemd hosts. Part A complete |
| 3 | A8 Performance tooling and eBPF | Chapter, lab **tested** (8/8; bpftrace 0.23.2 with BTF, perf 6.12, strace 6.13 in a privileged container): `dd bs=1` (about 400,000 system calls) 0.035 s plain, 20.7 s under strace (591×), 0.043 s while bpftrace counted every call; strace found `ENOENT` config paths; `perf record` put 99.8% of samples in one function; hardware counters `<not supported>` in the VM; a bimodal sleep histogram from the kernel; the verifier rejected `while (1)` and a NULL read failed safely. 3 bank entries + 5 in chapter, 23 flashcards. Reviewer findings (16) applied: about 400,000 calls not 200,000, `-e trace=` filters still stop every call without `--seccomp-bpf`, the Netflix list includes `top` and not PSI, no histogram map type, the NULL read's helper fails and zero-fills, and the lab now checks `@x: 0` |
| 3 | A7 Filesystems and I/O | Chapter, lab **tested** (7/7; loop-mounted ext4 in direct-I/O mode, fio, iostat): deleted-but-open file (du 1 MiB, df 201 MiB), inode exhaustion at 1% space, reserved blocks, hard links, fsync 4.3 ms per call, dd modes, queue depth 1 vs 32 with Little's law holding (0.95 and 31.4 in flight) and `%util` 91% at one request. 3 bank entries + 5 in chapter, 18 flashcards. Reviewer findings (12) applied; the first run's buffered loop device was re-measured with `--direct-io=on` |
| 3 | A6 systemd and the boot process | Chapter, lab **tested** (6/6; systemd 257 as PID 1 in a privileged container): a service's own cgroup, `Requires=` without `After=` started an app 2 s early, start limit refused the 3rd restart (Result stayed exit-code), `MemoryMax=` became `memory.max` and ended in `oom-kill`, SIGKILL after `TimeoutStopSec=3`, trusted journal fields. 3 bank entries + 5 in chapter, 17 flashcards. Reviewer findings (13) applied, notably the packaged kubelet unit restarting forever and the real stop sequence |
| 3 | A5 Capabilities, seccomp and LSMs | Chapter, lab **tested** (4/4): default container root has 14 of 41 capabilities, user 1000 none effective; `NET_ADMIN`/`CHOWN`/`SYS_ADMIN` effects; setuid `id` gave euid 0 except with `no-new-privileges`; default seccomp blocked `unshare --user`; custom profiles gave EPERM and SIGSYS (159). LSMs explained, not measured (none on this kernel). 3 bank entries + 5 in chapter, 19 flashcards. Reviewer findings (14) applied |
| 3 | A4 cgroups v2 and namespaces | Chapter, lab **tested** (7/7): a container built by hand with `unshare` and a busybox root; kernel version, meminfo, loadavg, swappiness and clock identical inside and out; `EBUSY` from the no-internal-processes rule; `pids.max`, `cpu.max` (0.61 s CPU in 3 s); `memory.max` OOM vs `memory.high` with no swap unfinished after 60 s. 3 bank entries + 5 in chapter, 18 flashcards. Reviewer findings (14) applied |
| 3 | A3 Memory: virtual memory, page cache, OOM | Chapter, lab **tested** (7/7): 1 GiB reserved cost 9 MB RSS until touched; first disk read 1 major fault but 15 ms vs 1 ms; RSS 110 MB vs PSS 55 MB for a shared file; 512 MiB read under a 128 MiB limit with no OOM; anonymous memory over the limit gave 137/OOMKilled; `oom_score_adj` 1000 flipped the victim. 3 bank entries + 5 in chapter, 20 flashcards, cheat sheet. Reviewer findings (19) applied: scaled `oom_score_adj`, decoded `oom_score`, fault-around, tmpfs not reclaimable, MemoryQoS defaults in 1.37, `file_dirty` |
| 3 | A2 CPU scheduling and load | Chapter, lab **tested** (5/5): CFS quota throttled a container in 59 of 59 periods and turned a 5 ms task into 50 to 62 ms; `--cpu-shares` 1024/512 became weights 100/59 and split one CPU 1.68:1; nice 10 got 10%; load average is host-wide in containers. 3 bank entries + 5 in chapter, 20 flashcards, cheat sheet. Reviewer findings (15) applied: PSI avg10 lags (use `total`), the lab container sat at its limit, `SCHED_IDLE` is not strict, JVM cgroup v2 versions, runtime-dependent shares-to-weight formula |
| 3 | A1 Processes, threads and signals | Chapter, lab **tested** (8/8; `labs/01-linux-internals`, local Debian image with tini and strace), new Linux interview bank (4 entries) + 5 in chapter, 19 flashcards, cheat sheet section. Measured: `docker stop -t 10` on `sleep` as PID 1 took 10.4 s (137), 0.5 s under tini (143); Python as PID 1 left 20 zombies, tini 0. Reviewer findings (14) applied: subreapers only within the PID namespace, shell-form `CMD` often execs, `D` state keeps signals pending, precise PID 1 signal rule. V-026 open (plain `docker stop` killed after 3.5 s) |
| 3 | A18 Numbers: capacity, queueing, percentiles | Chapter, lab **tested** (7/7; six seeded simulations plus a real single-worker HTTP server), 4 bank entries + 5 in chapter, 22 flashcards, cheat sheet section. Real server matched an M/D/1 simulation of the same arrivals (p99 48.9 vs 47.5 ms); other sequences of 2,000 requests gave 73 to 161 ms. Reviewer findings (15) applied: M/M/1 percentiles scale together, pooling mechanism, Kingman, overload and load shedding, series availability wording, open-model load tools. Part A networking (A10 to A18) complete |
| 3 | A17 Packet capture with tcpdump and Wireshark | Chapter, lab **tested** (9/9; tcpdump 4.99.5, tshark 4.4.19), 4 bank entries + 5 in chapter, 16 flashcards, cheat sheet section. Measured: handshake 40.5 ms at the client vs 0.039 ms at the server; TLS 1.3 shows only SNI and ALPN; SSLKEYLOGFILE decryption of HTTP/2; server TSO/GSO gives 113 packets of up to 34,752 bytes per MB (727 x 1,448 with offloads off); a receiver's capture labelled 17 + 3 of the sender's 32 retransmissions. Reviewer findings (17) applied |
| 3 | A16 VPNs and firewalls | Chapter, lab **tested** (7/7; WireGuard from the host kernel, nftables 1.1.3, conntrack), 4 bank entries + 5 in chapter, 23 flashcards, cheat sheet section. Measured: WireGuard handshake 148 + 92 bytes, 128-byte data packets, outer packets without DF; PMTUD black hole on a routed path (0 bytes in 5 s) fixed by MSS clamping; drop 3.0 s vs reject 0.02 s; an open connection survived deletion of its allow rule. Reviewer findings (20) applied: a missing AllowedIPs range breaks both directions, `accept` ends only its own base chain, IPv6 and Docker traps |
| 3 | A15 Load balancing, proxies, CDNs and anycast | Chapter, lab **tested** (9/9; HAProxy 3.0.11 and nginx in a local Debian image), 4 bank entries + 5 in chapter, 23 flashcards, cheat sheet section. Reviewer findings (14 + 5 missing topics) applied; the health-check probe was redesigned after the reviewer showed the first one was serial: in the detection window 11 of 33 requests got 503 after 3 s with default retries, 0 with `option redispatch` |
| 3 | A14 HTTP/1.1, HTTP/2, HTTP/3 and QUIC | Chapter, lab **tested** (7/7 plus a recorded loss section; local Debian image with nginx 1.26.3 HTTP/3 and curl 8.14.1 HTTP/3), 4 bank entries + 5 in chapter, 24 flashcards, cheat sheet section. Measured: first byte 0.20 / 0.30 / 0.20 s for h1 plain / h2+TLS / h3; one HTTP/2 connection under 2% loss 5.9 to 22.6 s vs 0.8 to 3.1 s for six HTTP/1.1 connections; nginx HTTP/3 slower than HTTP/2 without loss (V-024). Reviewer findings (19) applied: CUBIC cuts to 0.7x, SETTINGS window semantics, HPACK frame vs block length, curl experimental OpenSSL QUIC, gRPC pick_first, GOAWAY two-step, hop-by-hop headers |

## Counts so far

| | Done | Target |
|---|---|---|
| Chapters written | 31 pages (Part A complete: A1 to A18; Part B ×10, C1, C2, F8) | about 165 |
| Interview entries (full format) | 213 | 600+ |
| Troubleshooting scenarios | 6 | 40 |
| Flashcards | 511 | about 1,500 |
| Labs tested | 5 lab folders (Linux internals A1 to A9, networking A10 to A18, containers C1 and C2, life of a request, supply chain static + cluster) | 18 |

## Build order from here

Part A Linux (A1 to A9), then Part C Kubernetes (P0 chapters), then E, G, D, K, M,
N, L, then P1 (rest of F, J, P1 chapters of C/D/E/G), then P2 (H, I).

## Lessons that apply to every later chapter

- Measure before asserting. Real runs overturned three handbook claims so far (SYN retry timing, what
  a full accept queue drops, Kyverno's behaviour when stopped).
- Check that a passing test is passing for the right reason: the first A11 run had three false passes.
- Never type an output block before the run that produces it: the C2 draft's guessed feature stage was
  wrong. Print everything the chapter will quote, and assert it.
- Avoid long shell heredocs for content: write files with the editor tool, then run scripts.
- Python edit scripts must write with `newline="\n"`: on Windows `write_text` otherwise turns every line
  ending into CRLF, which breaks shell scripts (`set: -: invalid option`) and bloats diffs.
- Never background a shell *function* and then `kill`/`wait` on `$!`: it is the subshell's PID. Start
  daemons with `ip netns exec ... &` directly (ip execs the program), and never use a bare `wait`.

## Known weak spots (read critically)

- F8 is long (about 55 minutes); splitting into F1 to F7 is planned when Part F is built out.
- The GitHub Actions keyless workflow is untested (needs a repository).
- Some Part B kernel defaults are from documentation rather than measurement (`VERIFY.md` V-003, V-005).
