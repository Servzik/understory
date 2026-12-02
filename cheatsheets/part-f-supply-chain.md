# Night before: Supply chain and signed-image admission

## The chain (say it in 60 seconds)

PR: Checkov on IaC + `kyverno test` on policies → CI: build, Syft SBOM, Grype gate (fixable
critical/KEV) → Cosign sign **by digest**, keyless (OIDC token → Fulcio 10-minute cert naming the
workflow → Rekor) + SBOM as a signed attestation → cluster: Kyverno ImageValidatingPolicy resolves tag
to digest, admits only images signed by the exact release workflow identity with an SBOM attestation.
Proves who built which bytes, not that the code is safe. Audit before enforce. Exclude system
namespaces.

## Attack → control → what it does not stop

| Attack | Control | Gap |
|---|---|---|
| Misconfigured IaC | Checkov in PR | Console changes; unknown rules |
| Dangerous pod spec | Admission policy | Whoever can edit or exempt policy |
| Known CVE | SBOM + scan gate | Unknown vulns; undetected packages |
| Tag moved / image replaced | Sign + admit by digest | Attacker who can sign |
| Image built off-pipeline | Keyless identity pinned to workflow | Malicious change merged into the workflow |
| Stolen key | Keyless (no long-lived key) + log | Stolen OIDC token during a job |
| Tampered build step | SLSA L3 builder, pinned actions | Compromised build platform |
| Malicious upstream release | Lock files, minimal deps, review | Not fully stoppable |

## Facts

| | |
|---|---|
| Fulcio cert | 10 minutes |
| GitHub issuer | `https://token.actions.githubusercontent.com` |
| Identity | `https://github.com/OWNER/REPO/.github/workflows/FILE@REF` |
| CI permission | `id-token: write` |
| Cosign v3 | bundles, OCI 1.1 referrers (fallback tag `sha256-<digest>`), TUF signing config |
| Signature payload type (v3) | `https://sigstore.dev/cosign/sign/v1` |
| SLSA v1.2 | Build L0-L3; Source L1-L4 |
| Provenance type | `https://slsa.dev/provenance/v1` |
| OpenVEX | not_affected, affected, fixed, under_investigation |
| Kyverno 1.20 | ClusterPolicy not executed; `policies.kyverno.io/v1` CEL types |
| Kyverno webhook | failurePolicy Fail, 10 s timeout, excludes kube-system + kyverno |
| VAP / MAP | GA 1.30 / 1.36 |
| Grype `--fail-on` | exit 2 |

## Things only people who ran it know

- Checkov treats a Deployment's pod template as a synthetic `Pod`; custom rules targeting
  `Deployment` silently match nothing. Its built-ins missed `hostPath: /` and a secret `ARG`.
- A Python checks directory without `__init__.py` is silently ignored (Checkov 3.4.5).
- A Kyverno ValidatingPolicy reports only the first failing validation.
- Kyverno's own provenance is signed by the SLSA generator's reusable workflow: pin the repository too.
- Cosign 3.1.4: an attestation-only image passed `cosign verify` and Kyverno `verifyImageSignatures`.
  Separate identities per claim; check specific attestation types.
- `--tlog-upload=false` is refused in Cosign v3 with a signing config.
- 136 findings, 48 fixable, on alpine 3.14.0: gate on fixable.

## Debug order when verification fails in-cluster

1. Read the denial: not found, identity mismatch, fetch error, timeout?
2. Reproduce exactly outside the cluster with the same identity, issuer, key, registry.
3. Fails outside → signature or policy. Passes outside → egress, credentials, mirror without
   signatures, trust root, timeout.

## Commands

```text
checkov -d iac/ --compact ; --create-baseline ; --baseline FILE ; -o sarif ; --external-checks-dir DIR -c ID
kyverno test policies/ ; kyverno apply POLICY -r RESOURCES
syft registry:IMG -o cyclonedx-json=sbom.json ; grype sbom:sbom.json --fail-on high --only-fixed --vex F
cosign sign --yes IMG@sha256:... ; cosign attest --yes --type cyclonedx --predicate sbom.json IMG@sha256:...
cosign verify IMG@sha256:... --certificate-identity URI --certificate-oidc-issuer URL
cosign verify-attestation --type slsaprovenance02 ... --certificate-github-workflow-repository owner/repo
```

## F1 Threat model (SLSA's map)

| | |
|---|---|
| Points | A producer · B review · C source · D build inputs · E build · F publish · G distribute · H select · I use · deps |
| Proves | signature: who · provenance: how and from what · scan: known flaws · nothing proves benign |
| SLSA does not address | malicious producer, typosquatting, usage, availability |
| Method | for each link, what does the next link verify? |

## F2 Policy as code on IaC

| | |
|---|---|
| Source scan | fast, no credentials; misses unnamed var files, env, unresolved expressions |
| Plan scan | `terraform show -json p > plan.json`; `checkov -f plan.json --framework terraform_plan` |
| Var files | `checkov --var-file f.tfvars`; `trivy config --tf-vars f.tfvars` |
| Modules | `--download-external-modules true`; a failed download only warns: check resource count |
| Gate | `--hard-fail-on <check IDs>`; built-in severities were `None` without the platform |
| Skips | `#checkov:skip=ID:reason`; reason optional, lint for it |
| Rego tests | `conftest verify -p policy` |

## F3 Kyverno admission control

| | |
|---|---|
| Rollout | Audit -> Warn -> Deny; `kubectl get policyreports -A`; Deny freezes existing violators |
| Exception | `policies.kyverno.io/v1`, `policyRefs`, `matchConditions`, `expiresAt`; only in the configured namespace |
| 1.20 | legacy `ClusterPolicy` refused on create, not enforced if present |
| Mutate | before validate; autogen to pod controllers |
| Generate | background controller; `synchronize`; Secrets need RBAC |
| Delete | cleanup controller; RBAC label `rbac.kyverno.io/aggregate-to-cleanup-controller` |
| Down | generated VAP enforces; webhook policies do not; running Kyverno recreates deleted webhooks |

## F4 Kyverno vs Gatekeeper vs VAP

| | VAP / MAP | Kyverno | Gatekeeper |
|---|---|---|---|
| Language | CEL | CEL | Rego or CEL |
| Engine down (lab) | nothing to go down | admitted | admitted (`Ignore`) |
| Audit existing | no | PolicyReports | constraint status (60 s, 20 listed) |
| Webhook scope | n/a | what policies match | everything |
| Cost per check (kind) | ~0.01-0.03 ms | ~1.3 ms | ~0.7-1 ms |

## F5 SBOMs, scanners, VEX

| | |
|---|---|
| Blind spot | no metadata = not in the SBOM (vendored `requests`: 0 findings in both scanners) |
| Grype > Trivy | binaries by NVD CPE; NVD fallbacks; Debian vs NVD severity |
| SBOM interchange | Debian purls need `upstream=`; Grype on Trivy's SBOM: 82 vs 535 |
| Gates | new findings; critical + fixable or KEV; one scanner; rebuild bases |
| VEX in Trivy | `pkg:oci` product, Trivy purls, registry scan; Grype: repo-digest product, Syft purls |

## F6 Sigstore in depth

| | |
|---|---|
| Cert | 10 min; SAN identity; `57264.1.8` issuer; SCT = logged to CT |
| Time | logged time inside cert window (measured 1 s after issuance) |
| Policy | pin `--certificate-identity` and `--certificate-oidc-issuer`; `.*` verifies anyone |
| Rekor | inclusion proof + signed checkpoint; consistency proof = append-only |
| Offline | `--trusted-root trusted_root.json`; TUF cache alone failed |
| Compromise | detect via CT log and Rekor monitoring; deny digests or window; rotate; re-sign |

## F7 SLSA, provenance, reproducible builds

| | |
|---|---|
| Statement | subject digest + predicateType + predicate, in DSSE |
| Verify | `cosign verify-blob-attestation --type slsaprovenance1 --certificate-identity WF@REF ...` |
| Pin | `--certificate-github-workflow-sha/-repository/-trigger` (from the token, not the predicate) |
| L3 | isolated builds; unforgeable provenance |
| Go | `-trimpath`, pinned Go, explicit `-buildvcs` |
| Image | `SOURCE_DATE_EPOCH` + `rewrite-timestamp=true`; test `--no-cache` |

## F9 Secrets: Vault, ESO, SOPS

| | |
|---|---|
| Vault auth | projected token `audience: vault`; role = SA + ns; policy = paths |
| Dynamic | lease expiry drops the user; `lease revoke -prefix`; `rotate-root` |
| ESO | Secret ~10 s, file ~1 min, env never; errors keep last value; Owner deletes Secret with ExternalSecret |
| SOPS | MAC over whole file; `updatekeys` keeps data key; `rotate` new data key; history stays readable |
| Remove access | updatekeys + rotate + change the values at the source |

## F10 Runtime security

| | |
|---|---|
| Falco | modern eBPF (BTF); 25 default rules; detects, never blocks |
| Tetragon | kprobe + `Sigkill`; namespaced; observe before enforcing |
| Admission gap | restricted pod ran a dropped binary; read-only root fs stopped it |
| Incident | contain (label + deny-all NetworkPolicy), preserve, investigate, recover |
| CIS | kube-bench Job; FAILs are flags; manual WARNs are the real work |
