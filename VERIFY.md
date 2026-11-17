# Claims to double-check

Things that could not be confirmed from a primary source or by running them. Each entry says where the
claim is used. Entries are removed when confirmed and the chapter's "Last verified" date is updated.

## Open

| # | Claim | Why it is uncertain | Used in |
|---|---|---|---|
| V-001 | The storage version of the Kyverno `policies.kyverno.io` CRDs in v1.20 is `v1`. | The upgrade docs say storage moves to `v1` in 1.20, but the CRD files at the `v1.20.0` tag still mark `v1beta1` as the storage version. The chart installs CRDs from a separate `kyverno-api` dependency that was not inspected. | F4 |
| V-002 | Kyverno docs disagree on the minimum admission-controller replica count for HA (installation page: 2 or more; HA guide: 3). | Two official pages conflict. The handbook recommends 3 and explains why. | F4 |
| V-003 | The Linux kernel versions that fixed the conntrack DNS race (first fix in 4.19, second in 5.0). | Taken from comments on kubernetes/kubernetes#56903 and the commit pages, not from a kernel changelog. | B2, B8 |
| V-004 | `169.254.20.10` as the NodeLocal DNSCache address. | The Kubernetes page recommends the link-local range; the specific address is a convention from the sample manifest. | B2 |
| V-005 | Default value of `net.ipv4.tcp_mtu_probing`. | The kernel sysctl page lists the values 0/1/2 without stating the default. Commonly 0. | B3, B8 |
| V-006 | The release in which `nftables` becomes the default kube-proxy mode. | Docs say only "a future version". | B6 |
| V-007 | Gateway API channel of TCPRoute and UDPRoute. | v1.6.0 release notes say GA; the API overview page still says experimental. The handbook follows the release notes. | B5 |
| V-008 | Whether the current public-good Sigstore signing config lists a Rekor v2 shard by default. | Blog says v1 remains default "for the foreseeable future"; not checked against the live TUF target. | F6 |
| V-009 | Release year of items shown on GitHub with day and month only (cosign-installer v4.1.3, Syft v1.57.1, Trivy v0.76.2, Gateway API v1.7.0). | Year inferred as 2026. | VERSIONS.md |
| V-011 | That an image with only a signed attestation passing `cosign verify --key` and Kyverno `verifyImageSignatures` is intended behaviour. | Observed twice with Cosign 3.1.4 and Kyverno 1.20.0 on 2026-11-17; no documentation found either way. The chapter presents it as observed behaviour and designs around it. | F8 |
| V-012 | Why Grype 0.121.3 applied an OpenVEX statement to a registry scan but not to a scan of the saved CycloneDX SBOM of the same image. | Tried three product identifier forms; none matched for the SBOM input. Possibly by design (product identity comes from the image source). | F8, lab 06 |
| V-017 | Whether Kyverno removing its resource webhook configurations on graceful shutdown is intended and configurable. | Observed once on 2026-11-17 by scaling the admission controller to zero; not found in the docs reviewed. | F8, lab 06 cluster part |
| V-018 | systemd's default sysctl files set `rp_filter` to 2 (loose). | From the A10 reviewer; the kernel docs only say "some distributions enable it in startup scripts". | A10 |
| V-019 | `net.ipv4.tcp_syn_linear_timeouts` arrived in Linux 6.5. | The A11 reviewer cites commit ccce324dabfe (May 2023); not checked against a release changelog. The behaviour itself was measured on 6.18. | A11, B2 |
| V-020 | The second round trip of the warm 200 KB transfer in the A11 lab is TCP pacing spreading the window over the RTT. | Plausible from how Linux paces without an fq qdisc; not measured separately. | A11 |
| V-026 | Why a plain `docker stop` (no `-t`) killed a SIGTERM-ignoring container after about 3.5 s on Docker 29.9.3 (Docker Desktop), when the documentation describes a 10 s default. | Observed twice; `docker stop -t 10` waited 10.4 s; the container's `StopTimeout` was unset. Docker Engine 29.7 added a `default-stop-timeout` daemon option; no such setting was found in this machine's Docker Desktop files. Not traced further. | A1 |
| V-024 | Why nginx 1.26.3's HTTP/3 delivered 30 x 10 KB faster than HTTP/2 (0.42 vs 0.83 to 0.93 s) but 30 x 100 KB slower without loss (2.1 to 2.5 vs 1.3 to 1.7 s), and stayed at 2.4 to 2.9 s with 2% loss. | Observed in the A14 lab; not isolated (candidates: nginx 1.26's NewReno QUIC congestion control, changed in 1.27.5, and `http3_stream_buffer_size`; curl's experimental OpenSSL-QUIC HTTP/3 backend). The chapter says only what was measured. | A14 |
| V-023 | Why curl 7.87's `time_appconnect` reported one round trip more than the wire for both TLS 1.2 and 1.3 in the A13 lab. | Re-checked 2026-11-17 with a capture: the client's Finished and request left 1 RTT after the ClientHello, yet curl 7.87 gave `appconnect - connect` = 0.205 s (1.3) and 0.31 s (1.2), once even appconnect > ttfb. curl 8.14.1 with OpenSSL 3.5.7 gave 0.107 s. Probably a curl 7.87 timestamping quirk; not traced to a commit. | A13 |
| V-021 | Linux's `tcp_slow_start_after_idle` halves cwnd per idle RTO down to the initial window. | From the reviewer and `tcp_cwnd_restart` as remembered; the kernel docs only say the window is timed out. | A11, B2 |
| V-015 | Current major versions of `actions/checkout` and `anchore/sbom-action`. | Not checked. | `labs/06-supply-chain/ci/release.yaml` |

## Confirmed and closed

| Claim | How it was confirmed |
|---|---|
| The A18 real server's p99 at 87% busy matches M/D/1 queueing (was V-025). | Re-run with the simulation fed the same arrival times: real 48.9 ms, simulated 47.5 ms; other random sequences give 73 to 161 ms, so the earlier gap was sampling variance, not the load generator. |
| The doubled absolute query in the A12 lab came from glibc retrying a SERVFAIL. | Re-run on 2026-11-17 with answer codes captured: the SERVFAIL name was asked twice, a real NXDOMAIN name once (was V-022). |
| Kyverno 1.20.0 `--allowInsecureRegistry` does not let the ImageValidatingPolicy verifier fetch signatures from a plain-HTTP registry (it resolves tags but fetches referrer manifests over HTTPS). | Cluster lab run on 2026-11-17; controller log `server gave HTTP response to HTTPS client`. (Was V-010.) |
| Real admission denial text for ValidatingPolicy and ImageValidatingPolicy. | Captured in the cluster lab on 2026-11-17; quoted in F8. (Was V-013.) |
| Signatures pushed through one registry hostname verify under another hostname for the same registry. | Signed via `localhost:5001`, verified by Kyverno as `kind-registry:5000` on 2026-11-17. (Was V-014.) |
| Envoy Gateway data-plane Service labels `gateway.envoyproxy.io/owning-gateway-name` / `-namespace`, and `externalTrafficPolicy: Local` by default. | Observed on 2026-11-17. (Was V-016.) |
| Kyverno caches image verification results for 60 minutes by default. | `--imageVerifyCacheTTLDuration` default `60*time.Minute` in v1.20.0 source; a previously verified digest was admitted with the registry stopped. |
| The Kyverno 1.20 CLI verifies Cosign v3 signatures and attestations against a live registry with an `ImageValidatingPolicy`. | Ran `kyverno apply` against `localhost:5000` on 2026-11-17: signed passed, unsigned, wrong-key and missing-attestation cases failed with specific messages. |
| Grype `--fail-on` sets exit code 2. | Ran on 2026-11-17. |
| Cosign v3 falls back to the OCI referrers tag schema (`sha256-<digest>` tag holding an index of bundles) on a registry without the referrers API. | Observed against `crane registry serve` on 2026-11-17. |
| Kyverno ValidatingPolicy autogen covers Deployments by default. | `kyverno apply` rejected the lab Deployment on 2026-11-17. |
