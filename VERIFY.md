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
| V-010 | Whether Kyverno's `ImageValidatingPolicy` honours `--allowInsecureRegistry` for a plain-HTTP registry inside a cluster. | The flag exists in v1.20.0 source; IVP is documented to ignore some global registry flags. The CLI did verify against `localhost:5000` over HTTP. | Lab 06 cluster part |
| V-011 | That an image with only a signed attestation passing `cosign verify --key` and Kyverno `verifyImageSignatures` is intended behaviour. | Observed twice with Cosign 3.1.4 and Kyverno 1.20.0 on 2026-11-17; no documentation found either way. The chapter presents it as observed behaviour and designs around it. | F8 |
| V-012 | Why Grype 0.121.3 applied an OpenVEX statement to a registry scan but not to a scan of the saved CycloneDX SBOM of the same image. | Tried three product identifier forms; none matched for the SBOM input. Possibly by design (product identity comes from the image source). | F8, lab 06 |
| V-013 | The exact text of Kyverno admission denials for `ValidatingPolicy` and `ImageValidatingPolicy` in a live cluster. | Only the docs example for ValidatingPolicy and the CLI output were seen. Lab README marks these illustrative. | F8, lab 06 |
| V-014 | That signatures pushed through one registry hostname (`localhost:5001`) verify when the in-cluster image reference uses another (`kind-registry:5000`). | Expected because signatures bind the digest, not the hostname; not run. | Lab 06 cluster part |
| V-015 | Current major versions of `actions/checkout` and `anchore/sbom-action`. | Not checked. | `labs/06-supply-chain/ci/release.yaml` |
| V-016 | The Envoy Gateway data-plane Service labels `gateway.envoyproxy.io/owning-gateway-name` / `-namespace`. | Set by the controller, not the chart; `env.sh` falls back to a name match. | Lab 02 |

## Confirmed and closed

| Claim | How it was confirmed |
|---|---|
| The Kyverno 1.20 CLI verifies Cosign v3 signatures and attestations against a live registry with an `ImageValidatingPolicy`. | Ran `kyverno apply` against `localhost:5000` on 2026-11-17: signed passed, unsigned, wrong-key and missing-attestation cases failed with specific messages. |
| Grype `--fail-on` sets exit code 2. | Ran on 2026-11-17. |
| Cosign v3 falls back to the OCI referrers tag schema (`sha256-<digest>` tag holding an index of bundles) on a registry without the referrers API. | Observed against `crane registry serve` on 2026-11-17. |
| Kyverno ValidatingPolicy autogen covers Deployments by default. | `kyverno apply` rejected the lab Deployment on 2026-11-17. |
