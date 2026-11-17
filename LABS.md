# Lab status

A lab is marked **tested** only if it was run end to end and produced the documented results.
**Partly tested** means individual commands were run but not the whole script. **Untested** means
written against documentation, CRDs and `--help` output, and never run.

Authoring machine: Windows 11 Home, no administrator rights in the session, no WSL, no Docker
(see `DECISIONS.md` D-004). Cluster labs cannot run there.

| Lab | Part | Status | Date | Environment and versions | Notes |
|---|---|---|---|---|---|
| `labs/06-supply-chain`: static part (`run-static.sh`) | Checkov, Kyverno CLI, image build, SBOM, scan, sign, attest, verify, ImageValidatingPolicy in the CLI | **Tested** | 2026-11-17 | Git Bash on Windows 11; Checkov 3.4.5 on Python 3.14.3, Kyverno CLI 1.20.0, Cosign 3.1.4, Syft 1.55.0, Grype 0.121.3 (DB schema v6), crane 0.22.1, Go 1.27.4 | Exit code 0. The OpenVEX comparison was skipped in the final scripted run because Docker Hub's CDN kept resetting connections; the same VEX statement was verified by hand on the same day (134 instead of 136 matches, 2 ignored). |
| `labs/06-supply-chain`: cluster part (`cluster/setup.sh`) | kind, registry, Kyverno 1.20 via Helm, policies in Audit then Deny, exceptions, failure exercises | Untested | | Written for kind v0.33.0, `kindest/node:v1.37.0`, Kyverno chart 3.10.0 (chart values checked by pulling the chart) | Needs Docker. Expected denial messages are marked illustrative. |
| `labs/06-supply-chain/ci/release.yaml` | Keyless signing from GitHub Actions | Untested | | cosign-installer v4.1.3 | Needs a GitHub repository. |
| `labs/02-life-of-a-request` | Trace a request hop by hop; nine break-it exercises | Untested | | Written for kind v0.33.0, `kindest/node:v1.37.0` (nftables kube-proxy), Envoy Gateway v1.10.0 (chart pulled and CRD fields checked), agnhost 2.61 (endpoints checked in source), netshoot v0.9 | Needs Docker. Two break-it exercises are observation-only by design. |

Measurements quoted in chapter B0 to B3 (`curl` timing, TLS handshake, CDN cache headers) are real
runs against `kubernetes.io` from the authoring machine on 2026-11-17, not lab output.

## To run the untested labs

Install WSL2 and Docker Desktop (needs administrator rights and a reboot), then run
`make lab-request-up` and `make lab-supply-chain-up` from a WSL2 shell, and update this table with
the date, versions and any deviations.
