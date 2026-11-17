# Lab status

A lab is marked **tested** only if it was run end to end and produced the documented results.
**Partly tested** means some steps were run and the rest are marked in the lab. **Untested** means
written against documentation, CRDs and `--help` output, and never run.

Authoring machine: Windows 11 Home with Docker Desktop 29.9.3 (WSL2 backend, 16 GB to Docker),
labs driven from Git Bash. Docker was installed on 2026-11-17; before that, only the static lab
could run (see `DECISIONS.md` D-004).

| Lab | Status | Date | Environment and versions | Notes |
|---|---|---|---|---|
| `labs/01-linux-internals` (A1 `run-a1.sh`, A2 `run-a2.sh`, A3 `run-a3.sh`, A4 `run-a4.sh`, A5 `run-a5.sh`, A6 `run-a6.sh`, A7 `run-a7.sh`, A8 `run-a8.sh`, A9 `run-a9.sh`) | **Tested**: A1 8/8, A2 5/5, A3 7/7, A4 7/7, A5 4/4, A6 6/6, A7 7/7, A8 8/8 and A9 7/7 checks pass (A9 writes only namespaced sysctls inside its container) (A8 runs bpftrace 0.23.2 and perf 6.12 privileged; hardware counters unavailable in the VM) (A7 uses loop devices on Docker Desktop's host-cached virtual disk) (A6 runs systemd 257 as PID 1 in a privileged container) (A5: no AppArmor or SELinux on this kernel, so LSMs are not measured) (A4 runs one privileged container and pulls `busybox:1.37.0`) (6 inside one container, 2 measuring `docker stop -t 10` and zombie reaping with different PID 1 programs). Plain `docker stop` without `-t` killed after about 3.5 s on Docker 29.9.3 (V-026) | 2026-11-18 | Docker Desktop 29.9.3, local Debian 13 image (procps-ng 4.0.4, strace 6.13, tini 0.19.0) | Runs unprivileged containers (`SYS_PTRACE` for strace); touches nothing on the host. |
| `labs/03-networking-fundamentals` (A10 `run-a10.sh`, A11 `run-a11.sh`, A12 `run-a12.sh`, A13 `run-a13.sh`, A14 `run-a14.sh`, A15 `run-a15.sh`, A16 `run-a16.sh`, A17 `run-a17.sh`, A18 `run-a18.sh`) | **Tested**: A10 11/11, A11 14/14, A12 15/15, A13 12/12, A14 7/7, A15 9/9, A16 7/7, A17 9/9 and A18 7/7 checks pass (A18 sections 1 to 6 are simulations) (A16 needs the WireGuard module in the host kernel, present in Docker Desktop's WSL2 kernel) (A15 uses a third local Debian image with HAProxy 3.0.11) (A14 uses a second local Debian image with nginx 1.26 and curl 8.14 with HTTP/3) (A12 uses a locally built Debian image with BIND 9.20 and Unbound 1.26); A10's interactive setup and break-it 1 and 2 also run. The first A11 run had three false passes (an HTTP/1.0 server hid connection reuse, a keepalive server closed early, TIME_WAIT landed on the server); all fixed and re-run. A reviewer then caught that the cwnd sample was taken on the receiver and that the 200 KB timing was partly receive-window limited; the lab now samples the sender and measures both buffer sizes | 2026-11-17 | Docker Desktop 29.9.3, WSL2 kernel 6.18.58, `nicolaka/netshoot:v0.9` (iptables 1.8.9 legacy) | Runs in one privileged container with network namespaces; touches nothing on the host. |
| `labs/02-life-of-a-request` | **Tested** (setup, steps 1 to 8, break-it 1, 2, 3, 5, 7, 8). Break-it 4 and 6 not run separately; 9 is observation only. | 2026-11-17 | kind v0.33.0, `kindest/node:v1.37.0` (kube-proxy nftables), Envoy Gateway v1.10.0, agnhost 2.61, netshoot v0.9 | Changes made because of the run: target the node that runs Envoy (its Service uses `externalTrafficPolicy: Local`); read nftables with kube-proxy's own `nft` (netshoot's segfaulted); break-it 1 redesigned around a slow consumer because the naive rollout test showed **no errors** in a small cluster (Envoy stats confirmed why); Git Bash path rewriting disabled for docker and kubectl calls. |
| `labs/06-supply-chain`, static part (`run-static.sh`) | **Tested** | 2026-11-17 | Checkov 3.4.5 on Python 3.14.3, Kyverno CLI 1.20.0, Cosign 3.1.4, Syft 1.55.0, Grype 0.121.3, crane 0.22.1, Go 1.27.4 | Exit code 0. The VEX comparison is skipped automatically when Docker Hub resets connections (frequent on this network) and was verified by hand. A Git Bash path-rewriting bug produced an image with a broken entrypoint that nevertheless passed every check; fixed with `MSYS_NO_PATHCONV=1` and kept as a lesson in F8. |
| `labs/06-supply-chain`, cluster part (`cluster/setup.sh`) | **Tested** (setup, steps 1 to 4, break-it 1, 2, 3). Break-it 4 is a thought exercise; 5 reproduces the failure seen on the first run. | 2026-11-17 | kind v0.33.0, `kindest/node:v1.37.0`, `registry:3` with TLS from a lab CA, Kyverno 1.20.0 (chart 3.10.0) | The first version used a plain-HTTP registry and failed (every image denied, see F8); rewritten to use TLS. |
| `labs/06-supply-chain/ci/release.yaml` | Untested | | cosign-installer v4.1.3 | Needs a GitHub repository. |

Measurements quoted in chapters B0 to B3 (`curl` timing, TLS handshake, CDN cache headers) are real
runs against `kubernetes.io` from the authoring machine on 2026-11-17, not lab output.

## Running the labs on Windows

Use WSL2 (Ubuntu) if you can: the scripts are written for Linux. From Git Bash they also work, because
the scripts turn off Git Bash's rewriting of Unix-looking paths for `docker` and `kubectl`; after
`source out/env` or `out/cluster-env`, also `export MSYS_NO_PATHCONV=1` before running the lab steps.
