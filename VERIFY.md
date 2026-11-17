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

## Confirmed and closed

Nothing yet.
