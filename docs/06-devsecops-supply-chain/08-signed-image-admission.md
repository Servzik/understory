# F8 Signed-image admission end to end

**Reading time:** 55 minutes · **Priority:** P1 (flagship) · **Last verified:** 2026-11-17
**Prerequisites:** C1 container images (digests and manifests), C4 admission in the API server.
Helpful: [B2](../02-life-of-a-request/02-tcp-tls-http.md#how-the-client-decides-to-trust-the-certificate) on certificate validation.

**Progress**

- [ ] I can draw the chain from commit to admitted pod and name the control at each step
- [ ] I can explain what a keyless signature proves, and what it does not, without notes
- [ ] I ran the static lab and at least two break-it exercises
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check without looking

## Why this exists

A cluster runs whatever image a pod spec names. Nothing in Kubernetes asks where that image came
from, who built it, from which source, or whether it is the same bytes that passed review. Real
attacks have used every gap in that chain: a build system that inserted a backdoor into signed
releases (SolarWinds, 2020), a CI script modified to exfiltrate secrets (Codecov, 2021), public
packages named like private ones (dependency confusion, 2021), a backdoor hidden in release tarballs
of a compression library (xz-utils, 2024), and GitHub Action tags repointed to malicious code
(tj-actions in 2025, trivy-action in 2026). The secure supply chain is a set of controls that each
close one gap, joined so that the cluster can check, at the moment of admission, that an image is
exactly what a trusted process produced.

## Mental model

Think of a pharmacy. Medicine is made in a factory, sealed, labelled with a list of ingredients,
and stamped by an inspector. The pharmacy only shelves boxes whose seal is intact and whose stamp
comes from an inspector it trusts. It does not test the medicine itself; it trusts the process and
checks the evidence that the process ran.

| Pharmacy | Supply chain |
|---|---|
| Recipe review | Policy as code on the source: Checkov on Terraform, Kubernetes YAML, Dockerfiles |
| Ingredient list | SBOM (Syft) |
| Recall notices checked against the list | Vulnerability scan of the SBOM (Grype) |
| Tamper-evident seal over the exact box | Signature over the image **digest** |
| Inspector's stamp, with the inspector's name | Keyless signature: a certificate naming the CI workflow that signed |
| Public register of every stamp issued | Transparency log (Rekor) |
| Pharmacy checks seal and stamp before shelving | Admission policy (Kyverno ImageValidatingPolicy) |

Where the analogy breaks, and this is the important part: a stamp says *who* sealed the box, not
that the contents are good. A signature proves identity and integrity. It proves nothing about
whether the code is safe, whether the build machine was clean, or whether the inspector was tricked.
Each of those needs its own evidence (provenance, reproducible builds, review), and the policy has
to ask for it explicitly.

```mermaid
flowchart LR
    Dev[Commit] --> PR[Pull request<br/>Checkov, kyverno test]
    PR --> CI[CI build<br/>OIDC identity]
    CI --> IMG[Image pushed<br/>by digest]
    CI --> SBOM[Syft SBOM]
    SBOM --> SCAN[Grype scan<br/>+ VEX]
    CI --> SIG[cosign sign + attest<br/>Fulcio cert, Rekor entry]
    IMG --> REG[(Registry)]
    SIG --> REG
    REG --> ADM[Kyverno admission<br/>tag to digest, verify signer,<br/>verify SBOM attestation]
    ADM -->|admitted| POD[Pod]
    ADM -->|denied| X[Error to kubectl / GitOps]
```

## The threat model: attack, control, and what each control does not stop

Interviewers often open here: "how would you secure our supply chain?" A strong answer starts from
attacks, not tools.

| Attack | Example | Control that stops it | What that control does not stop |
|---|---|---|---|
| Misconfigured infrastructure ships | Public bucket, SSH open to the world | Checkov or another IaC scanner in the pull request | Misconfiguration created by hand in the console; anything the rules do not know |
| Dangerous workload spec reaches the cluster | Privileged pod, `hostPath: /` | Admission policy (Kyverno, Gatekeeper, ValidatingAdmissionPolicy) | A user with rights to change or exempt the policy |
| Known-vulnerable dependency | An old OpenSSL in the base image | SBOM plus scanner, with a gating policy | Unknown vulnerabilities; vulnerabilities in packages the SBOM missed |
| Image replaced in the registry, or tag moved | Attacker with registry write access pushes over `:1.0.0` | Sign by digest; admit only verified digests | An attacker who can also produce a valid signature |
| Image built outside the official pipeline | A developer pushes from a laptop | Keyless signature pinned to the CI workflow identity | A malicious change merged into that workflow |
| Stolen signing key | Long-lived key in a CI secret leaks | Keyless signing (no long-lived key exists) plus the transparency log for detection | Theft of the CI's OIDC token during a job |
| Compromised build step | Malicious action modifies the artefact before signing | Hardened, isolated builder and signed provenance (SLSA Build L3), pinning actions by commit SHA | A compromised builder platform itself |
| Malicious dependency by name | Dependency confusion, typosquatting | Private registries with scoped names, lock files, allowlists | A legitimate maintainer turning malicious (xz-utils) |
| Compromised upstream release | A backdoored tarball from a trusted project | Building from source, reviewing diffs, reproducible builds | Not fully stoppable; reduced by minimising dependencies |

The pattern to say out loud: each control moves trust to a smaller, better-protected place. Signing
moves trust from "the registry" to "whoever can sign". Keyless moves it from "whoever holds the
key" to "whatever can run as this CI workflow". Provenance and a hardened builder move it to "this
build platform". There is always a root you trust; the work is making it small and auditable.

## How it actually works

### 1. Policy as code on infrastructure: Checkov

**What it does.** Checkov reads infrastructure code without running it and evaluates rules against
the parsed result. It supports Terraform (HCL and plan JSON), Kubernetes manifests, Helm and
Kustomize output, Dockerfiles, CloudFormation and others.

**How it works inside.**

1. **Parse.** Each framework has a parser. Terraform HCL is parsed into blocks; variables and locals
   are resolved where Checkov can evaluate them statically; modules are loaded.
2. **Build a graph.** Resources become nodes with their attributes; references between them
   (a bucket and its public-access-block resource) become edges.
3. **Run checks.** There are two kinds. *Attribute checks* (mostly Python) look at one resource:
   "this security group has an ingress rule from `0.0.0.0/0` to port 22". *Graph checks* (YAML) can
   also ask about connections: "every S3 bucket is connected to a public-access block". The `CKV2_`
   prefix marks graph checks.
4. **Report** in text, JSON, JUnit, SARIF and other formats, with an exit code of 1 if any check
   failed and was not skipped or soft-failed.

**A detail the lab uncovered.** For Kubernetes, Checkov extracts the pod template of each workload
(Deployment, StatefulSet, DaemonSet, Job, CronJob) into a synthetic `Pod` resource, here named
`Pod.shop.cart.app-cart`, so that pod-level checks are written once. A custom YAML policy that targets
`Deployment` with the path `spec.template.spec.volumes` therefore matches nothing and passes
silently. Targeting `Pod` with `spec.volumes.*.hostPath.path` works:

```yaml
metadata:
  id: "CKV2_SHOP_1"
  name: "Workloads must not mount hostPath volumes"
  category: "KUBERNETES"
  severity: "HIGH"
definition:
  cond_type: "attribute"
  resource_types: ["Pod"]
  attribute: "spec.volumes.*.hostPath.path"
  operator: "not_exists"
```

This is the general lesson for any policy engine: **test that a new rule fails on a bad example
before you trust that it passes on good ones.** A rule that never fires looks exactly like a
codebase with no problems.

**Real results from the lab** (Checkov 3.4.5, ran on 2026-11-17):

| Input | Failed | Passed | Notable |
|---|---|---|---|
| Terraform: bucket, security group, ECR repository | 13 | 9 | `CKV_AWS_24` SSH from `0.0.0.0/0`; `CKV_AWS_51` mutable ECR tags; also `CKV_AWS_144` cross-region replication and `CKV2_AWS_62` event notifications |
| Kubernetes Deployment | 20 | 69 | `CKV_K8S_16` privileged; `CKV_K8S_19` host network; `CKV_K8S_14` `latest` tag; **no built-in finding for `hostPath: /`** |
| Dockerfile | 3 | 26 | `CKV_DOCKER_7` latest base; `CKV_DOCKER_3` no user; **no finding for `ARG API_TOKEN`** |

Two of the thirteen Terraform findings (cross-region replication, event notifications) are rules a
reasonable team declines for a build-artefact bucket. Two real risks were missed entirely. That
single table is the honest summary of static scanning: useful, noisy, and incomplete.

**Managing noise without teaching people to ignore the tool.**

| Mechanism | Use it for | Lab command |
|---|---|---|
| Inline skip with a reason | A rule that does not apply to this resource, by decision | `#checkov:skip=CKV_AWS_144:Build artefacts are reproducible; ADR-0042` |
| Kubernetes annotation skip | The same in YAML | `checkov.io/skip1: CKV_K8S_43=reason` |
| Baseline | Adopting the tool on an existing codebase: fail only on *new* findings | `--create-baseline`, then `--baseline .checkov.baseline` |
| Select or skip checks | Org-wide decisions about which rules are in force | `-c` / `--skip-check` |
| Soft or hard fail by severity | Block only on high-severity findings | `--soft-fail-on`, `--hard-fail-on` |
| SARIF output | Showing findings inline in the pull request | `-o sarif --output-file-path out/` |

Skips show up in the report with their reason (`SKIPPED ... Suppress comment: ...`), so they are
reviewable. A skip without a reason should fail code review. The baseline run in the lab shows the
adoption path: the old 13 findings pass, and a newly added bucket fails with 7.

**Custom Python checks** are classes registered from a directory passed with
`--external-checks-dir`. The lab's check for secrets in `ARG` is about twenty lines. In Checkov 3.4.5
the directory needed an `__init__.py`; without one the check was not loaded and nothing said so.

**Where Checkov sits among the alternatives.**

| Tool | Rules written in | Sees | Strength | Weakness |
|---|---|---|---|---|
| Checkov | Python, YAML | Source files, Terraform plan JSON | Large rule library, graph checks, many frameworks | Noise; static view of values |
| Trivy (config scanning, formerly tfsec) | Rego, built-in | Source files | One tool for images and IaC | Smaller custom-rule story than Checkov; its 2026 release compromise is a reminder that scanners are also supply-chain risks |
| Conftest with OPA | Rego | Any structured data | Fully general; same language as Gatekeeper | You write everything yourself |
| Terraform Sentinel / HCP policies | Sentinel | The real plan inside HCP Terraform | Sees resolved values; enforced at apply | Tied to HCP Terraform |

**Static scanning's limits.** It cannot see values that only exist at apply time unless you scan the
plan, it cannot see changes made outside code, and it cannot see runtime behaviour. Scan the plan
for accuracy, scan the source for fast feedback, and still enforce at admission and in the cloud
account (SCPs, AWS Config) because code is not the only way in.

### 2. Admission control with Kyverno

**Architecture.** Kyverno runs as four controllers in the `kyverno` namespace:

| Controller | Job | Replicas for HA |
|---|---|---|
| Admission controller | Serves the admission webhooks; validates and mutates on create and update | 3 (the HA guide's minimum; another docs page says 2, see `VERIFY.md`) |
| Background controller | Applies generate and mutate-existing rules to resources already in the cluster | 2, leader-elected |
| Reports controller | Writes PolicyReport objects from admission and background scans | 2, leader-elected |
| Cleanup controller | Runs DeletingPolicy (scheduled deletion) | 2, leader-elected |

The admission controller registers webhook configurations with the API server and keeps them in step
with the installed policies. For the CEL policy types the webhook names follow the type, for example
`vpol.validate.kyverno.svc-fail` for validating policies and `ivpol.mutate.kyverno.svc` /
`ivpol.validate.kyverno.svc` for image policies; the `-fail` and `-ignore` suffixes correspond to the
policy's failure policy.

**Where it sits in the request path.** The API server authenticates and authorises the request, runs
mutating admission (Kyverno's mutating webhooks are called here), validates the schema, runs
validating admission (Kyverno's validating webhooks), and only then writes to etcd. A denial is
returned to the client as an error; nothing is stored.

**The policy types changed in 2026, and this matters.** Kyverno's original `ClusterPolicy` and
`Policy` kinds, written in YAML with JMESPath expressions, were deprecated in v1.19. **Kyverno
v1.20.0 (12 November 2026) no longer executes them.** Their APIs still exist so you can read and
delete old objects, but they are not enforced. A Helm upgrade to 1.20 is blocked if legacy policies
exist unless you set `upgrade.acknowledgeLegacyPoliciesNotEnforced=true`, and that setting does not
bring enforcement back. The current types, all `policies.kyverno.io/v1` and written in CEL, are:

| Kind (and namespaced variant) | Replaces | Does |
|---|---|---|
| `ValidatingPolicy` | `validate` rules | Allow or deny, or audit |
| `MutatingPolicy` | `mutate` rules | Change the object |
| `GeneratingPolicy` | `generate` rules | Create related objects |
| `DeletingPolicy` | `CleanupPolicy` | Delete matching objects on a schedule |
| `ImageValidatingPolicy` | `verifyImages` rules | Verify signatures and attestations |
| `PolicyException` (`policies.kyverno.io/v1`) | `kyverno.io/v2` PolicyException | Exempt specific resources from specific policies |

The CEL types deliberately mirror Kubernetes' own `ValidatingAdmissionPolicy`: the same
`matchConstraints`, `matchConditions`, `variables` and `validations` with `expression` and
`message`. Most interviewers and most existing clusters still know the old form, so expect migration
questions.

**A real policy.** From the lab, `policies/pod-security.yaml`, abridged:

```yaml
apiVersion: policies.kyverno.io/v1
kind: ValidatingPolicy
metadata:
  name: pod-security
spec:
  validationActions: [Deny]
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE, UPDATE]
        resources: [pods]
  variables:
    - name: containers
      expression: >-
        object.spec.containers
        + (has(object.spec.initContainers) ? object.spec.initContainers : [])
        + (has(object.spec.ephemeralContainers) ? object.spec.ephemeralContainers : [])
  validations:
    - expression: >-
        variables.containers.all(c,
          !has(c.securityContext) || !has(c.securityContext.privileged) || c.securityContext.privileged == false)
      message: Privileged containers are not allowed.
    - expression: >-
        !has(object.spec.volumes) || object.spec.volumes.all(v, !has(v.hostPath))
      message: hostPath volumes are not allowed.
```

Three things to notice. The policy matches **pods**, yet it also rejected the lab's Deployment: Kyverno
automatically generates the equivalent rule for pod controllers (autogen), so a bad Deployment is
refused when it is applied, not later when its ReplicaSet fails to create pods. Init and ephemeral
containers are included, because a policy that checks only `containers` is bypassed by putting the
privileged container in `initContainers`. And `has()` guards every optional field, because CEL fails
on missing fields rather than treating them as empty.

**Observed behaviour worth knowing.** Validations are evaluated in order and a denial reports the
first one that fails. The lab's `bad-host` pod has both `hostNetwork: true` and a `hostPath` volume;
the message names only the host network. Users then fix one problem per attempt. Put independent
concerns in separate policies if that matters to you.

**Testing policies like code.** `kyverno test` runs a directory containing `kyverno-test.yaml`:

```yaml
apiVersion: cli.kyverno.io/v1alpha1
kind: Test
metadata:
  name: shop-admission-policies
policies: [pod-security.yaml, workload-hygiene.yaml, image-hygiene.yaml]
resources: [resources/pods.yaml]
results:
  - isValidatingPolicy: true
    policy: pod-security
    kind: Pod
    resources: [shop/bad-privileged, shop/bad-host, shop/bad-root-caps]
    result: fail
```

The lab's suite has 18 expectations (ran on 2026-11-17: `Test Summary: 18 tests passed and 0 tests
failed`). Run it in CI on every policy change, and include bad examples for every rule so that a rule
that stops firing fails the build. Note that the 1.20 CLI rejects legacy `ClusterPolicy` manifests
outright, so pipelines that test old policies break on upgrade.

**Rolling a policy out without an outage.**

1. Write it with `validationActions: [Audit]`. Violations are recorded in PolicyReports; nothing is
   blocked.
2. Read the reports (`kubectl get policyreports -A`) for a period that covers your release cycle.
   Fix offenders or agree exceptions with their owners.
3. Switch to `[Deny]` for new namespaces first, then everywhere. Keep `kyverno test` in CI.
4. `[Warn]` is a useful middle step: the request is allowed and `kubectl` prints a warning, which
   teaches users before it blocks them.

**Exceptions.** `PolicyException` exempts specific resources from specific policies, matched with
CEL. Exceptions are disabled by default; enable them and restrict where they may be created
(`features.policyExceptions.enabled=true`, `features.policyExceptions.namespace=kyverno`), because
whoever can create an exception can switch a policy off for themselves. Treat exceptions like
firewall rules: narrow match, an owner, a ticket and an expiry, reviewed regularly.

**Failure policy: what happens when Kyverno is down.** Every webhook has a `failurePolicy`. With
`Fail` (Kyverno's default) the API server rejects requests it cannot get an answer for: if Kyverno
is down, no pod in a matched namespace can be created, including replacement pods for a crashed
deployment. With `Ignore` requests are admitted unchecked. The default webhook timeout is 10 seconds
(1 to 30 allowed); every admission waits up to that long when Kyverno is slow.

The danger is a deadlock. If the Kyverno pods themselves need admission to start, and admission
needs Kyverno, the cluster cannot heal. Kyverno avoids this by default by excluding `kube-system`
and its own namespace from its webhooks with a `namespaceSelector` on the immutable
`kubernetes.io/metadata.name` label (an `objectSelector` on ordinary labels would be spoofable).
Do not remove those exclusions. If you are locked out anyway, the recovery is to delete Kyverno's
`ValidatingWebhookConfiguration` and `MutatingWebhookConfiguration` objects, which the API server
stops calling at once; Kyverno recreates them when it is healthy.

**What the lab measured** (Kyverno 1.20.0 on kind, 2026-11-17). Three results change how you should
describe Kyverno's failure behaviour in an interview:

| Situation | What happened | Why |
|---|---|---|
| Admission controller **unreachable** (Service pointed at nothing, webhooks still registered) | Every pod in `shop` rejected, signed or not: `failed calling webhook "ivpol.mutate.kyverno.svc-fail" ... connect: connection refused`. Pods in `kube-system` and `kyverno` still admitted. | `failurePolicy: Fail` plus the default namespace exclusions, exactly as designed |
| Admission controller **scaled to zero** (graceful shutdown) | An **unsigned** image was admitted | On shutdown the controller deleted its own resource webhook configurations (only the cleanup controller's remained); it recreated them when it started again |
| **Registry stopped**, previously verified digest | Admitted instantly | Verified images are cached: `--imageVerifyCacheEnabled` defaults to true, `--imageVerifyCacheTTLDuration` to 60 minutes |

So "fail closed" describes an *ungraceful* failure: a crash, a hung process, a network partition.
A *graceful* stop of every admission replica, during a botched upgrade or a mistaken scale-down,
opened the door in this test. The defence is the same either way: never let all replicas stop at
once (three replicas, a PodDisruptionBudget, a priority class), alert when Kyverno's webhook
configurations disappear, and keep background scans and PolicyReports on so that anything admitted
in a gap is reported afterwards.

A defensible default: **security policies fail closed, run with three admission replicas spread
across zones with a PodDisruptionBudget, and exclude system namespaces; hygiene policies (labels,
best-practice checks) can fail open.** It flips to fail-open for everything in a cluster whose
availability matters more than any single control, with detective controls (background scans,
reports, alerts) covering the gap.

### 3. SBOMs and vulnerability scanning: Syft, Grype and VEX

**What an SBOM is.** A software bill of materials lists the components inside an artefact: name,
version, type, a package URL (purl) that identifies it unambiguously, often licences and file
hashes. Syft produces one by inspecting the image's layers: package-manager databases (dpkg, apk,
rpm), language lock files and metadata, and build information embedded in binaries (Go and Rust
record their module versions).

| | SPDX | CycloneDX |
|---|---|---|
| Origin | Linux Foundation, licence compliance | OWASP, security use |
| Strength | Licences, legal provenance; ISO standard | Vulnerability data, VEX, services |
| Syft default version (v1.57) | 2.3 | 1.7 |

From the lab's image, Syft found 7 packages: Debian base packages from the distroless base, the Go
standard library at go1.27.4, and the service's own module. The module's version is derived from
the Git commit the binary was built from, which Go embeds at build time. That is the first lesson of
SBOMs: their quality depends entirely on what the build left behind. A binary with stripped or
missing build information is invisible.

**What an SBOM does not tell you.** Whether a vulnerable function is reachable. Anything copied into
the image without a package manager (a vendored `.so`, a curl-piped binary). Whether the SBOM itself
is honest: an unsigned SBOM is a claim anyone can write, which is why it is attached as a *signed
attestation*.

**How a scanner matches.** Grype takes each package's identity and version, looks it up in a local
database of vulnerability records from distribution security trackers and language advisories, and
compares version ranges. Most false positives come from that comparison:

- The distribution backported a fix without changing the upstream version. Distro-specific data
  handles this when the scanner knows the distro; scanning by upstream version alone gets it wrong.
- The package is present but the vulnerable code is not used.
- The binary lacks the detail needed for precise matching. The lab saw Grype's own warning: the Go
  binary was built with `-ldflags '-s -w'`, which strips symbols, so "go vulnerability matching
  falls back to module granularity and may report false positives".

**Real triage numbers** from the end-of-life `alpine:3.14.0` image (Grype 0.121.3, ran on
2026-11-17): 136 matches (12 critical, 70 high, 46 medium, 8 low), of which only **48 have a fixed
version**. Grype also warned that the distro is end-of-life so its data "may be incomplete or
outdated". Two of the rows:

```text
NAME          INSTALLED  FIXED IN    TYPE  VULNERABILITY   SEVERITY  EPSS          RISK
libcrypto1.1  1.1.1k-r0  1.1.1l-r0   apk   CVE-2021-3711   Critical  87.8% (99th)  82.5
libcrypto1.1  1.1.1k-r0  1.1.1n-r0   apk   CVE-2022-0778   High      73.2% (99th)  54.9
```

EPSS is the estimated probability of exploitation in the next 30 days, with its percentile; RISK is
Grype's combined score, and a `(kev)` marker appears for entries in CISA's Known Exploited
Vulnerabilities catalogue. Sort by risk, not by count.

**A gate that does not block every build.** `--fail-on high` exits with code 2 if any high or
critical finding exists. On a real codebase that blocks almost everything, so teams turn it off.
Gates that survive:

- Fail on critical or KEV-listed vulnerabilities **with a fix available** (`--only-fixed` reduced the
  lab image from 136 to 48 matches). You cannot act on a vulnerability with no fix except by
  changing the dependency, which is a separate decision.
- Fail only on **new** findings compared with the deployed version; track the rest as debt with an
  owner.
- Rebuild on a schedule, not only on code changes, because new CVEs arrive for old images daily.
  The fix for most base-image findings is a rebuild on a patched base.

**VEX: recording a decision.** VEX (Vulnerability Exploitability eXchange) is a machine-readable
statement that a product is, or is not, affected by a vulnerability, with a justification. OpenVEX
(v0.2.0) uses four statuses: `not_affected`, `affected`, `fixed`, `under_investigation`.
`not_affected` requires a justification such as `vulnerable_code_not_in_execute_path` or an impact
statement. The lab's statement marks CVE-2021-3711 as not affected for the Alpine image, and Grype
then moved both matching rows to "ignored" with the reason `vex-status: not_affected` (134 matches
instead of 136).

Lessons from making it work: the statement's product must name the image the way the scanner
identifies it. In Grype 0.121.3 the statement applied when the product was the image's repository
digest (`index.docker.io/library/alpine@sha256:adab...`) and the scan was of the image in the
registry; a `pkg:oci/...` purl form did not match, and the same statement did not apply to a scan
of the saved SBOM file. VEX is the right mechanism, but test that it is actually suppressing what you
think. Also sign VEX documents, or anyone can suppress findings.

### 4. Signing: Sigstore, Cosign and what "keyless" means

**The problem with keys.** Signing with a long-lived key pair works, and the lab does it. But the
private key must live somewhere the CI can use it: a secret, a KMS. Anyone who extracts it can sign
anything, forever, and nobody can tell which signatures were legitimate. Rotation means re-signing
or trusting several keys. Most teams who try key-based signing at scale end up with keys in too many
places.

**Keyless signing replaces the long-lived key with an identity.** The steps, as Cosign performs them
in a GitHub Actions job:

```mermaid
sequenceDiagram
    autonumber
    participant CI as CI job (cosign)
    participant IdP as GitHub OIDC issuer
    participant F as Fulcio (CA)
    participant R as Rekor (transparency log)
    participant Reg as Registry
    CI->>CI: Generate an ephemeral key pair in memory
    CI->>IdP: Request an OIDC token (needs id-token: write)
    IdP-->>CI: Signed JWT: repo, workflow, ref, commit, runner, audience sigstore
    CI->>F: Public key + token + proof of key possession
    F->>F: Verify token signature and claims
    F-->>CI: X.509 certificate valid for 10 minutes. SAN = workflow identity, extensions = repo, ref, SHA...
    CI->>CI: Sign the image digest with the ephemeral private key
    CI->>R: Upload signature + certificate
    R-->>CI: Inclusion proof and timestamp
    CI->>Reg: Store the bundle (signature, cert, log proof) attached to the digest
    CI->>CI: Discard the private key
```

What each piece contributes:

| Component | Role | Trust it adds |
|---|---|---|
| OIDC issuer | Says who the caller is: for GitHub, `https://token.actions.githubusercontent.com` | The CI platform vouches for which workflow, repository, ref and commit is running |
| **Fulcio** | Certificate authority that issues a certificate binding the ephemeral public key to that identity | The key belonged to that identity, at that moment |
| **Rekor** | Append-only, publicly auditable log of signing events | The signing happened, at a provable time, and cannot be hidden |
| **TUF** | Distributes and rotates Sigstore's trust root (Fulcio roots, Rekor and CT log keys, timestamp authorities, and in Cosign v3 the signing configuration with service URLs) | Clients get the right roots without hard-coding them |
| **Cosign** | The client: signs, attaches, verifies | |

**Why a ten-minute certificate still verifies months later.** The verifier does not ask "is the
certificate valid now?" It asks "was the signature made while the certificate was valid?" That needs
a trustworthy signing time. With Rekor v1 (still the default on the public instance) the log's
signed entry timestamp provides it; with Rekor v2 the log no longer returns signed timestamps and the
time comes from an RFC 3161 timestamp authority instead. Either way: the certificate chains to
Fulcio's root, the signing time falls inside the certificate's ten-minute window, and the signature
matches the digest. The private key no longer exists, so it cannot be stolen.

**What a keyless signature proves, precisely.** Something able to obtain an OIDC token for *this
identity* from *this issuer* signed *this digest* at *this time*. With GitHub Actions, the identity
is the workflow file at a ref, such as
`https://github.com/shop-example/cart/.github/workflows/release.yaml@refs/tags/v1.4.2`, and the
certificate's extensions carry the repository, commit SHA, trigger and runner environment.

**What it does not prove.** That the code is safe. That the workflow was not modified in a merged
pull request to do something else. That a step before signing did not tamper with the artefact.
That the runner was not compromised. Those need branch protection and review on the workflow, pinned
actions, isolated builders, and signed provenance.

**The identity must be pinned narrowly.** Verification takes an identity and an issuer, exactly or
by regular expression:

```bash
cosign verify ghcr.io/shop-example/cart@sha256:... \
  --certificate-identity 'https://github.com/shop-example/cart/.github/workflows/release.yaml@refs/tags/v1.4.2' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

A pattern such as `https://github.com/shop-example/.*` accepts any workflow in any repository of the
organisation, including one triggered by a pull request that an outside contributor can edit, or a
new repository created by any member. Pin the repository, the workflow file and the ref pattern, and
always pin the issuer: identities are only unique per issuer.

**The reusable-workflow twist, from a real verification.** Kyverno's own release images carry SLSA
provenance. Asking Cosign to verify it with a deliberately wrong identity printed the identity that
is really in the certificate (ran on 2026-11-17):

```text
Error: no matching attestations: none of the expected identities matched what was in the certificate,
got subjects [https://github.com/slsa-framework/slsa-github-generator/.github/workflows/generator_container_slsa3.yml@refs/tags/v2.1.0]
with issuer https://token.actions.githubusercontent.com
```

The signer is the SLSA project's **reusable workflow**, not Kyverno's release workflow. That is how a
trusted builder works on GitHub: the reusable workflow is the builder, and the calling repository
appears in the certificate's extensions. So pinning the subject alone would accept *any repository's*
images built with that generator. The repository must be pinned too, and the lab shows both outcomes:

```bash
cosign verify-attestation ghcr.io/kyverno/kyverno@sha256:9de49c54... --type slsaprovenance02 \
  --certificate-identity https://github.com/slsa-framework/slsa-github-generator/.github/workflows/generator_container_slsa3.yml@refs/tags/v2.1.0 \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  --certificate-github-workflow-repository kyverno/kyverno           # verifies
#   ... --certificate-github-workflow-repository attacker/kyverno    # fails:
# Error: no matching attestations: expected GitHub Workflow Repository not found in certificate
```

The decoded provenance names the source: `git+https://github.com/kyverno/kyverno@refs/tags/v1.20.0`
at commit `f666af06...`, entry point `.github/workflows/release.yaml`.

**Sign the digest, not the tag.** A tag is a movable pointer. A signature is over the manifest
digest. The lab moved tag `1.0.0` to an unsigned image: `cosign verify` by tag then failed with
`no signatures found`, while the original digest still verified. Sign by digest in CI (take the
digest from the push output, not by resolving the tag later, which races with anyone else pushing)
and deploy by digest, or let admission rewrite tags to digests.

**What changed in Cosign v3** (current: v3.1.4). Three changes break old tutorials:

1. **Bundles by default.** Signatures are stored as Sigstore protobuf bundles
   (`application/vnd.dev.sigstore.bundle.v0.3+json`) holding the signature, certificate and log
   proof together, which also makes offline verification straightforward.
2. **OCI 1.1 referrers.** Bundles are attached to the image through the registry's referrers API.
   On a registry without that API, Cosign uses the referrers *tag schema* fallback: an index stored
   under a tag named `sha256-<digest>`. The lab registry has no referrers API, and that tag is
   exactly what appeared. The older v2 layout used separate `sha256-<digest>.sig` and `.att` tags,
   which is what Kyverno's 1.20.0 image still uses for its provenance.
3. **Service configuration from TUF.** Fulcio, Rekor and timestamp URLs come from a signing
   configuration distributed through TUF. The old `--tlog-upload=false` is refused when a signing
   configuration is in use; the lab instead signs with a configuration that lists no log
   (`cosign signing-config create` with no services), and verifies with `--insecure-ignore-tlog`.

**An observed v3 behaviour that changes how you write policy.** In v3, an image signature is itself
a DSSE envelope with predicate type `https://sigstore.dev/cosign/sign/v1`, stored the same way as
attestations. In the lab, an image that was **never `cosign sign`-ed but had an SBOM attestation
signed by the trusted key passed `cosign verify --key`**, and also passed Kyverno's
`verifyImageSignatures` (Cosign 3.1.4 and Kyverno 1.20.0, ran on 2026-11-17). The verify output
listed the attestation, with type `https://cyclonedx.org/bom`, as the matching "signature".

Whether or not that is intended, the design implication is clear: *a signature check means "this
identity made some signed statement about this digest".* If one identity is allowed to sign any kind
of statement about any image (a shared scanner identity that attests scan results for everything,
for instance), then a signature check against that identity proves less than you think. Use separate
identities for separate claims, and make admission policies check the specific attestation types
they rely on.

**Air-gapped verification.** Everything needed is in the bundle plus a trusted root file:
`cosign verify --trusted-root trusted_root.json --bundle ...` or `--local-image` for an image saved
with `cosign save`. Refresh the trusted root through TUF on the connected side, because roots and log
keys rotate.

### 5. Attestations, provenance and SLSA

An **attestation** is a signed statement about an artefact: an in-toto *Statement* (`_type`,
`subject` naming the artefact by digest, `predicateType`, and `predicate`), wrapped in a DSSE
envelope and signed. The lab attached the SBOM as one:

```text
payloadType=application/vnd.in-toto+json
_type=https://in-toto.io/Statement/v0.1  predicateType=https://cyclonedx.org/bom
subject=localhost:5000/shop/cart@sha256:4fb58779dc54...  predicate.bomFormat=CycloneDX
```

(Cosign 3.1.4 still wrote statement version v0.1 for `cosign attest`; the current in-toto version is
`https://in-toto.io/Statement/v1`.)

**Provenance** is an attestation about how the artefact was built: the builder, the source, the
parameters. **SLSA** (v1.2, approved November 2025) defines levels for how trustworthy that is.

| Build level | Requirement in one line | What it defends against |
|---|---|---|
| L0 | Nothing | |
| L1 | Provenance exists | Mistakes; lets you find what was built from what |
| L2 | Provenance is signed and generated by a hosted build platform | Tampering after the build |
| L3 | The build platform is hardened: builds isolated from each other, signing material out of reach of the build steps | Tampering during the build by a compromised step |

SLSA v1.2 also added a **Source track** (L1 version control to L4 two-party review). GitHub's own
artifact attestations claim Build L2 by default and L3 when built with reusable workflows, which is
exactly the generator pattern above. Provenance lets a verifier ask "was this built by our builder,
from our repository, at a tag, from a commit on the protected branch?" It does not tell you the
source code is good. **Reproducible builds**, where two independent builds produce the same digest,
are the strongest answer to "was the builder honest?", and the hardest to achieve because timestamps,
file ordering, paths and toolchain versions all leak into outputs.

### 6. Admission: Kyverno ImageValidatingPolicy

**What happens when a pod is created** with an image policy installed:

1. **Mutating webhook** (`ivpol.mutate`): for images matching the policy's `matchImageReferences`,
   Kyverno resolves a tag to its digest and rewrites the pod spec to `image@sha256:...`
   (`validationConfigurations.mutateDigest`, default true). From then on the pod runs exactly the
   digest that was verified, even if the tag moves later.
2. **Validating webhook** (`ivpol.validate`): Kyverno fetches signatures and attestations for each
   matching image from the registry, verifies them against the configured attestors, and evaluates
   the CEL validations. `verifyDigest` (default true) rejects images that are not referenced by
   digest, and `required` (default true) rejects matching images that have no verification at all.
3. Denied: the API server returns the message. Admitted: the pod is stored.

The lab's production-shaped policy (`cluster/verify-images-keyless.yaml`):

```yaml
apiVersion: policies.kyverno.io/v1
kind: ImageValidatingPolicy
metadata:
  name: verify-shop-images-keyless
spec:
  validationActions: [Audit]          # Deny after a clean audit period
  failurePolicy: Fail
  webhookConfiguration:
    timeoutSeconds: 15
  matchConstraints:
    resourceRules:
      - apiGroups: [""]
        apiVersions: [v1]
        operations: [CREATE, UPDATE]
        resources: [pods]
  matchImageReferences:
    - glob: "ghcr.io/shop-example/*"
  attestors:
    - name: release
      cosign:
        keyless:
          identities:
            - issuer: https://token.actions.githubusercontent.com
              subjectRegExp: '^https://github\.com/shop-example/cart/\.github/workflows/release\.yaml@refs/tags/v[0-9]+\.[0-9]+\.[0-9]+$'
        ctlog:
          url: https://rekor.sigstore.dev
  attestations:
    - name: sbom
      intoto:
        type: https://cyclonedx.org/bom
  validations:
    - expression: >-
        images.containers.map(image, verifyImageSignatures(image, [attestors.release])).all(e, e > 0)
      message: Images must be signed by the cart release workflow on a version tag.
    - expression: >-
        images.containers.map(image, verifyAttestationSignatures(image, attestations.sbom, [attestors.release])).all(e, e > 0)
      message: Images must carry an SBOM attestation from the cart release workflow.
```

The regular expression is anchored at both ends and escapes its dots. An unanchored pattern matches
substrings, so `release.yaml@refs/tags/v1` inside a longer, attacker-controlled path would pass.

**Real results from the Kyverno 1.20.0 CLI** against the lab registry, with the key-based version of
this policy (ran on 2026-11-17). The CLI genuinely fetches and verifies Cosign v3 bundles:

| Pod image | Result |
|---|---|
| Signed digest with SBOM attestation | pass |
| Unsigned digest | `failed to verify cosign signatures: no signatures found` |
| Signed digest, verified with the wrong key | `accepted signatures do not match threshold, Found: 0, Expected 1` |
| Signed digest, no SBOM attestation | `required predicate type https://cyclonedx.org/bom not found, found [https://sigstore.dev/cosign/sign/v1]` |
| By tag | `image localhost:5000/shop/cart:1.0.0 does not have a digest` (the CLI does not run the mutating step) |

**For comparison, the legacy form** that most clusters and blog posts still use (Kyverno 1.19 and
earlier only; **not executed by 1.20**):

```yaml
apiVersion: kyverno.io/v1
kind: ClusterPolicy
metadata:
  name: check-image-keyless
spec:
  rules:
    - name: check-image-keyless
      match:
        any:
          - resources:
              kinds: [Pod]
      verifyImages:
        - imageReferences: ["ghcr.io/shop-example/*"]
          failureAction: Enforce
          attestors:
            - entries:
                - keyless:
                    subject: "https://github.com/shop-example/cart/.github/workflows/release.yaml@refs/tags/*"
                    issuer: "https://token.actions.githubusercontent.com"
                    rekor:
                      url: https://rekor.sigstore.dev
```

**Real denials from the cluster lab** (Kyverno 1.20.0, 2026-11-17). Policies that fail are reported
together, each with its first failing message, separated by `; `:

```text
Error from server: admission webhook "vpol.validate.kyverno.svc-fail" denied the request: Policy pod-security
failed: Containers must set runAsNonRoot to true, in the pod or the container securityContext.; Policy
workload-hygiene failed: Every container needs CPU and memory requests and a memory limit.; Policy
image-hygiene failed: Images must come from an approved registry (ghcr.io/shop-example/,
kind-registry:5000/shop/). Rejected: docker.io/library/nginx:latest

Error from server: admission webhook "ivpol.validate.kyverno.svc-fail" denied the request: Policy
verify-cart-key failed: Image must be signed by the shop release key.; verification details: image
"kind-registry:5000/shop/cart@sha256:ee1d4d4f...", attestor "labkey": failed to verify cosign signatures:
no signatures found
```

A pod created by tag was stored as `kind-registry:5000/shop/cart:1.0.0@sha256:360facef...`: the
mutating webhook pinned the digest it verified. After the tag was moved to an unsigned image, a new
pod by the same tag was denied.

**A misleading denial, and how it was diagnosed.** The first cluster run used a plain-HTTP registry
and Kyverno's `--allowInsecureRegistry` flag. Tags still resolved to digests, but **every** image,
including the correctly signed one, was denied with `no signatures found`. The denial message
pointed at the image. The admission controller's log pointed at the cause:
`skipping referrer: cannot fetch referrer manifest ... http: server gave HTTP response to HTTPS client`.
Kyverno 1.20.0's image verifier fetched signature manifests over HTTPS even with the insecure flag
set, and reported the skipped signatures as missing. Serving the registry over TLS with a lab CA,
given to Kyverno through the chart's `global.caCertificates.data`, fixed it. The general lesson:
when verification fails in the cluster only, read the controller's logs before you touch the
signature.

**Registry access.** Kyverno needs read access to every registry it verifies: network egress from
its namespace, and credentials. The ImageValidatingPolicy takes credentials in `spec.credentials`
(secrets in the Kyverno namespace, or cloud credential providers); per the Kyverno docs it does not
read the pod's `imagePullSecrets`. A registry outage therefore becomes an admission outage for
matching images under `failurePolicy: Fail`.

## Hands-on

The lab is [labs/06-supply-chain](../labs/supply-chain.md). Both parts were run end to end on
2026-11-17: the static part needs no Docker, the cluster part runs Kyverno 1.20 on kind.

```bash
make lab-supply-chain-static        # Checkov, kyverno test, build, SBOM, scan, sign, attest, verify, IVP
make lab-supply-chain-up            # kind + TLS registry + Kyverno 1.20, policies in Audit
```

## How it breaks and how to debug it

| Symptom | Hypotheses, most likely first | Check | Fix |
|---|---|---|---|
| Every deploy denied right after enabling image verification | Images referenced by tag in manifests and `verifyDigest` with no mutation; identity regexp wrong; issuer missing | The denial message; `cosign verify` locally with the same identity | Fix the identity; let the mutating webhook resolve digests, or deploy by digest |
| `cosign verify` works on a laptop, fails in the cluster | Kyverno cannot reach the registry or Rekor (egress policy, proxy); no registry credentials; private CA; different trust root | Kyverno admission controller logs; test egress from the `kyverno` namespace | Allow egress; configure `spec.credentials`; supply the trusted root |
| Denials mention a timeout or "context deadline exceeded" | Registry or Rekor slow; too many images per pod; timeout too low | Webhook latency metrics; Kyverno logs | Raise `timeoutSeconds` (max 30); reduce lookups; mirror the registry nearer |
| No pods can be created anywhere after an upgrade or node failure | Kyverno down with `failurePolicy: Fail` and no namespace exclusions | `kubectl -n kyverno get pods`; webhook configurations | Restore exclusions; three replicas; in an emergency delete the webhook configurations |
| Unverified images were admitted during a maintenance window | All admission replicas stopped gracefully and removed their webhook configurations (observed in the lab) | Audit log for webhook configuration deletes; PolicyReports for the period | PDB and replicas so they never all stop; alert on webhook configuration changes |
| Every image denied with `no signatures found`, including signed ones | Kyverno cannot fetch the signature manifests (TLS mismatch, credentials, egress) and reports them as missing | Admission controller logs: look for `skipping referrer` | Fix registry trust or access; do not re-sign until the logs say the signature is really absent |
| Policies apparently "not working" after upgrading to Kyverno 1.20 | Legacy `ClusterPolicy` objects are no longer executed | `kubectl get clusterpolicies` vs `kubectl get validatingpolicies,imagevalidatingpolicies` | Migrate to the CEL types before upgrading |
| A custom IaC rule never fires | Wrong resource type or path; check not loaded | Run it against a known-bad fixture | Keep bad fixtures for every rule in CI |
| Scanner floods every build | Gating on severity alone | Count findings with and without `--only-fixed` | Gate on fixable criticals or KEV; track the rest |
| Signed image rejected after mirroring to another registry | Policy's `matchImageReferences` or credentials do not cover the mirror; signatures not copied | `crane ls` the mirror for the signature tag or referrers | Copy signatures with the image (`cosign copy` is deprecated in v3; use a tool that copies referrers) |

The general method: **reproduce the cluster's check outside the cluster.** Run `cosign verify` (or
`kyverno apply`) with exactly the identity, issuer, key and registry the policy uses, from a machine
with the same network path. If it passes outside and fails inside, the difference is network,
credentials or trust root. If it fails outside too, it is the signature or the policy.

## Trade-offs and alternatives

**Kyverno vs Gatekeeper vs built-in admission policy.**

| | Kyverno 1.20 | OPA Gatekeeper 3.23 | ValidatingAdmissionPolicy / MutatingAdmissionPolicy |
|---|---|---|---|
| Language | CEL (Kubernetes-native) | Rego | CEL |
| Runs | Webhook in Kyverno pods | Webhook in Gatekeeper pods | Inside the API server: no webhook to fail |
| Validate / mutate / generate / delete | All four | Validate; mutate in a separate API | Validate (GA 1.30), mutate (GA 1.36) |
| Image signature verification | Built in (ImageValidatingPolicy) | Via external data providers | No |
| Reports on existing resources | PolicyReports via background scan | Audit | No background scan |
| Testing | `kyverno test` | `gator` | `kubectl` dry-run; Kyverno CLI can test VAPs |
| Failure mode | Webhook availability | Webhook availability | None beyond the API server |

A defensible default for a new platform: **use ValidatingAdmissionPolicy for simple, stable checks**
(it cannot be down), and **Kyverno for what needs a webhook**: image verification, generation,
reporting, exceptions. Choose Gatekeeper if the organisation already writes Rego for other systems
(Conftest in CI, OPA in services) and values one policy language everywhere. Kyverno can also
generate ValidatingAdmissionPolicies from its own policies (on by default in 1.20), which narrows
the gap.

**Key-based vs keyless signing.**

| | Key pair (KMS or file) | Keyless (Fulcio + OIDC) |
|---|---|---|
| Secret to protect | Yes, forever | None long-lived |
| What the verifier trusts | Whoever holds the key | A specific CI identity |
| Works offline and air-gapped | Easily | With bundles and a trusted root |
| Revocation story | Rotate and re-sign | Certificates expire in minutes; the log reveals misuse |
| Public transparency log | Optional | Public instance logs your identity and digests publicly |
| Typical fit | Air-gapped or regulated environments, private registries | Cloud CI, open source, most companies |

Default to keyless from CI with narrowly pinned identities. It flips to keys in a KMS when you must
verify without internet access and cannot distribute a trusted root, or when publishing repository
and workflow names to a public log is unacceptable; a private Sigstore deployment is the middle path.

**Where to put the gate.** CI checks give fast feedback but can be skipped. Admission checks cannot
be skipped by a pipeline but give slow, late feedback. Do both: the same policies run in CI with
`kyverno test` and `kyverno apply`, and enforced at admission.

**What the industry is moving towards.** CEL policy types aligned with Kubernetes' own admission
policies; signatures and attestations as OCI referrers; GitHub and GitLab issuing attestations
natively; SLSA provenance by default from hosted builders; Rekor v2 with timestamp authorities.

## Production concerns

- **Scale.** Each matching image costs registry lookups and signature verification at admission. A
  rollout of 500 pods means 500 admissions, though they share images. Watch webhook latency, and
  remember that every request waits up to the timeout when the registry is slow.
- **Availability.** Three admission replicas, spread across zones, with a PodDisruptionBudget; a
  priority class so they are not evicted first; system namespaces excluded.
- **Security of the policy system.** Whoever can edit policies or create PolicyExceptions controls
  enforcement. Restrict those permissions as tightly as cluster-admin and audit changes. Policies
  belong in Git with review, delivered by GitOps.
- **Upgrades.** Kyverno supports one Kubernetes range per release (1.20: Kubernetes 1.34 to 1.37) and
  releases every few months. Run `kyverno test` with the new CLI before upgrading the controller, and
  read the upgrade notes: 1.20 stopped enforcing legacy policies.
- **Observability.** Alert on admission errors and latency, on PolicyReport failures in audit mode,
  and on any change to webhook configurations. A sudden drop in denials can mean a policy stopped
  working.
- **Cost.** Mostly engineering time: triaging scanner output and maintaining exceptions. Budget for it
  or the controls decay.
- **A verified image can still be broken.** While building the lab, a Windows shell silently rewrote
  the image's entrypoint path. The resulting image had an SBOM, a clean scan, a valid signature and
  an SBOM attestation, was admitted by every policy, and then failed to start
  (`exec: "C:/Program Files/Git/usr/local/bin/cart": no such file or directory`). The supply chain
  proves who built which bytes; tests and a canary prove the bytes work.
- **Supply chain of the supply-chain tools.** Pin CI actions by commit SHA, verify the signatures of
  the tools you download, and watch their advisories. In March 2026 attackers published a malicious
  Trivy release and repointed most `trivy-action` tags (CVE-2026-33634).

## Common misconceptions

- **"A signed image is a safe image."** A signature proves who signed which digest. Nothing more.
- **"Keyless means there are no keys."** There is a key; it lives for seconds, certified by an
  identity.
- **"Signing the tag is fine because we never overwrite tags."** Registries allow it, and an attacker
  with write access will. Sign and admit digests.
- **"An SBOM proves there are no vulnerabilities."** It lists what was found. Missing information is
  silently missing.
- **"A regex like `https://github.com/myorg/.*` pins the identity."** It trusts every workflow in the
  organisation.
- **"Failing closed is always more secure."** It is more secure until it takes the cluster down; then
  someone disables the webhook.
- **"`verifyImages` in a ClusterPolicy is how Kyverno verifies images."** It was, until Kyverno 1.20
  stopped executing ClusterPolicy.
- **"Checkov passing means the infrastructure is secure."** The lab's Checkov run missed a
  `hostPath: /` mount and a secret build argument.

## Interview section

### Say it out loud (about 60 seconds)

> I treat the supply chain as a series of trust handoffs and put a check at each. In the pull
> request, policy as code: Checkov on Terraform and manifests, and the same admission policies
> tested with `kyverno test`. In CI, the image is built, Syft produces an SBOM, Grype scans it and
> fails on fixable critical issues. Then Cosign signs the image by digest, keyless: the job gets an
> OIDC token, Fulcio issues a ten-minute certificate naming the workflow, the signature goes into
> Rekor, and the SBOM goes on as a signed attestation. In the cluster, a Kyverno image policy
> resolves tags to digests and admits only images signed by that exact workflow identity, on a
> release tag, with an SBOM attestation. What that proves is who built which bytes, not that the
> code is safe, so I also protect the workflow itself, pin actions by SHA, and roll policies out in
> audit before enforcing them, with system namespaces excluded so the cluster cannot lock itself out.

### Fundamental

**Q1. What does a keyless Cosign signature prove?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** precision about trust, not tool names.

**Strong answer.** That an entity able to get an OIDC token for a specific identity from a specific
issuer signed a specific image digest at a specific time. Fulcio checked the token and issued a
short-lived certificate binding an ephemeral key to that identity; the signature is in a
transparency log with a trustworthy timestamp, so it verifies after the certificate expires. It does
not prove the code is safe, that the workflow was not altered by a merged change, or that a build
step did not tamper with the artefact before signing.

**Follow-ups.**

1. *Why does it verify after the certificate has expired?* The verifier checks that the signing time,
   from the log or a timestamp authority, fell inside the certificate's validity window.
2. *What two things must a verifier pin?* The identity and the issuer.
3. *What if Fulcio were compromised?* It could issue certificates for any identity; Certificate
   Transparency and Rekor make that visible, and monitors watch for unexpected certificates for
   your identities.

**Weak answer:** "It proves the image is trusted."
**A senior answer adds:** what it does not prove, and how to close those gaps.

</details>

**Q2. Why sign and deploy by digest rather than by tag?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** understanding of content addressing.

**Strong answer.** A tag is a mutable pointer; anyone with push rights can move it. A digest is the
hash of the manifest, so it identifies exact content. A signature is over the digest, so verifying by
tag only proves that whatever the tag points to *right now* is signed. Admission should resolve the
tag once, verify that digest, and run exactly that digest, which is what Kyverno's digest mutation
does. In the lab, moving `1.0.0` to an unsigned image made verification by tag fail while the
original digest still verified.

**Follow-ups.**

1. *How do you get the digest in CI safely?* From the push output. Resolving the tag afterwards races
   with other pushes.
2. *What about multi-architecture images?* Sign the index digest; Cosign can also sign each platform
   manifest with `--recursive`.

**Weak answer:** "Tags can change" with no link to what the signature covers.

</details>

### Senior

**Q3. `cosign verify` succeeds on your laptop but Kyverno denies the same image in the cluster.
Walk me through it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** a debugging method that separates signature problems from environment problems.

**Strong answer.** First, read the denial message: it usually says whether signatures were not found,
did not match the identity, or could not be fetched. Then reproduce the policy exactly outside the
cluster: same identity string or regexp, same issuer, same image reference including registry
hostname. If that fails, the policy or the signature is wrong: typical causes are an unanchored or
wrong identity, a different issuer, or a key mismatch. If it passes, the difference is environmental:
Kyverno cannot reach the registry or Rekor from its namespace (egress policy, proxy), it has no
registry credentials (the image policy does not use the pod's `imagePullSecrets`), the image was
mirrored without its signatures, or a private registry uses a CA Kyverno does not trust. Kyverno's
admission controller logs and webhook timeout errors distinguish those.

**Follow-ups.**

1. *It times out only at peak.* Registry or log latency under load against a 10-second default
   timeout: raise it, mirror closer, check rate limits.
2. *It works for public images, fails for private ones.* Credentials: configure `spec.credentials`.
3. *It fails only for one registry mirror.* Signatures and attestations are separate artefacts and
   were not copied.

**Weak answer:** "Restart Kyverno."
**A senior answer adds:** reproducing the exact check outside the cluster as the dividing test.

</details>

**Q4. You are about to upgrade Kyverno from 1.18 to 1.20. What could go wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** whether you track breaking changes in tools you operate.

**Strong answer.** The big one: 1.20 no longer executes `ClusterPolicy`, `Policy`, `CleanupPolicy` or
the old `kyverno.io` PolicyException. If our policies are in the old form, they silently stop being
enforced. The Helm upgrade is blocked if legacy policies exist unless we set an acknowledgement
value, and that does not restore enforcement. So the plan is: inventory legacy policies, migrate them
to ValidatingPolicy, MutatingPolicy, GeneratingPolicy, DeletingPolicy and ImageValidatingPolicy
using the field mapping in the migration guide, run them in Audit next to the old ones on 1.19 and
compare reports, update CI to the 1.20 CLI (which rejects legacy manifests), then upgrade. Also check
the supported Kubernetes range (1.34 to 1.37) and the changed defaults in the chart.

**Follow-ups.**

1. *How do you prove the migrated policy is equivalent?* The same `kyverno test` fixtures must give
   the same results, and Audit reports must match over a period of real traffic.
2. *What if we cannot migrate in time?* Stay on 1.19, which still executes both, within its support
   window.

**Weak answer:** "Read the changelog and upgrade in staging" with no specific risk.

</details>

### Staff

**Q5. Design image provenance enforcement for 200 clusters and 400 services without causing an
outage.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** rollout strategy, blast radius, organisational adoption, failure design.

**Strong answer.** Make it easy before making it mandatory. First, a shared, reusable CI workflow that
builds, generates the SBOM, signs and attests keyless; teams adopt it by calling one workflow, and the
policy pins that reusable workflow plus each service's repository. Second, policies delivered by
GitOps to every cluster, in Audit, with PolicyReports aggregated centrally so we can see per service
how many running images would fail. Third, work the long tail with owners: third-party images get
mirrored into a registry we control and signed by an import pipeline, with their own identity.
Fourth, enforce in waves: new namespaces first, then by team, then by cluster tier, starting with
non-production. Fifth, failure design: image policies fail closed, run three admission replicas,
exclude system namespaces, and have a documented and tested break-glass procedure. Finally, keep it
honest: the signature proves the pipeline ran, so the pipeline itself needs branch protection,
pinned actions and review on the workflow file.

**Follow-ups.**

1. *A team needs an emergency fix and their pipeline is broken.* A PolicyException with an owner,
   ticket and expiry, created through a reviewed process, plus an alert.
2. *How do you measure progress?* Share of running pods with verified images, by cluster and team;
   number and age of exceptions.
3. *What about images pulled by operators and Helm charts?* Same import-and-sign pipeline; vendor
   signatures verified at import.

**Weak answer:** "Turn on enforcement in all clusters."
**A staff answer adds:** central reusable workflow, audit-first with measurement, import pipeline for
third parties, staged enforcement, and break-glass.

</details>

**Q6. One identity signs SBOM attestations for every image the scanner touches. Is that a problem
for your signature policy?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** whether you understand what a verifier really checks, beyond the happy path.

**Strong answer.** It can be. A signature check verifies that the trusted identity signed something
about this digest. In the lab with Cosign 3.1.4, an image that had only an SBOM attestation, and was
never signed, passed `cosign verify` and Kyverno's `verifyImageSignatures`, because in v3 both
signatures and attestations are DSSE bundles. So if the scanner's identity is also trusted as a
release signer, any image the scanner processed would look "signed". The fix is separation: the
release workflow is the only identity trusted for release signatures, the scanner has its own
identity trusted only for scan attestations, and policies require the specific attestation types
they rely on, each pinned to the identity allowed to make that claim.

**Follow-ups.**

1. *How would you test your policy for this?* Keep fixtures: an image with only an attestation, an
   image signed by a different trusted identity, and assert the policy result for each.
2. *Is this a Cosign bug?* Treat it as observed behaviour to design around; the robust policy does
   not depend on the answer.

**Weak answer:** "No, signatures and attestations are different things."
**A staff answer adds:** least privilege for signing identities, per-claim policies, and fixtures
that test negative cases.

</details>

More entries are in the [interview bank](../interview-bank/supply-chain.md).

## One-screen cheat sheet

**Commands (verified with the versions in `VERSIONS.md`)**

```bash
# Checkov
checkov -d iac/ --framework terraform --compact
checkov -f deploy.yaml --framework kubernetes --external-checks-dir policies/ -c CKV2_SHOP_1
checkov -d iac/ --create-baseline ; checkov -d iac/ --baseline iac/.checkov.baseline
checkov -d iac/ -o sarif --output-file-path out/
#checkov:skip=CKV_AWS_144:reason          (Terraform)   checkov.io/skip1: CKV_K8S_43=reason   (K8s annotation)

# Kyverno CLI
kyverno test policies/
kyverno apply policy.yaml -r resources.yaml

# SBOM and scan
syft registry:IMAGE -o cyclonedx-json=sbom.cdx.json -o spdx-json=sbom.spdx.json
grype sbom:sbom.cdx.json --fail-on high          # exit code 2 on findings at or above high
grype IMAGE --only-fixed --vex statement.openvex.json

# Cosign v3
cosign sign --yes IMAGE@sha256:...                # keyless in CI (id-token: write)
cosign attest --yes --type cyclonedx --predicate sbom.cdx.json IMAGE@sha256:...
cosign verify IMAGE@sha256:... --certificate-identity URI --certificate-oidc-issuer URL
cosign verify-attestation IMAGE@sha256:... --type cyclonedx --certificate-identity ... --certificate-oidc-issuer ...
cosign verify ... --certificate-github-workflow-repository owner/repo     # needed with reusable workflows
cosign signing-config create --out cfg.json      # no services: sign without a transparency log (labs only)
```

**Facts**

| Fact | Value |
|---|---|
| Fulcio certificate lifetime | 10 minutes |
| GitHub Actions issuer | `https://token.actions.githubusercontent.com` |
| GitHub Actions identity | `https://github.com/OWNER/REPO/.github/workflows/FILE@REF` |
| Workflow permissions for keyless | `id-token: write` (plus `packages: write` to push) |
| Cosign v3 storage | Sigstore bundle v0.3 as an OCI 1.1 referrer; fallback tag `sha256-<digest>` |
| Cosign v3 signature payload type | `https://sigstore.dev/cosign/sign/v1` (a DSSE statement) |
| in-toto statement type | `https://in-toto.io/Statement/v1` (Cosign 3.1.4 `attest` still writes v0.1) |
| SLSA provenance predicate | `https://slsa.dev/provenance/v1` |
| SLSA | v1.2: Build L0 to L3, Source L1 to L4 |
| OpenVEX statuses | `not_affected`, `affected`, `fixed`, `under_investigation` |
| Kyverno 1.20 policy API | `policies.kyverno.io/v1`; ClusterPolicy not executed |
| Kyverno webhook defaults | `failurePolicy: Fail`, timeout 10 s (max 30), excludes `kube-system` and `kyverno` |
| ValidatingAdmissionPolicy / MutatingAdmissionPolicy | GA in Kubernetes 1.30 / 1.36 |

## Self-check

<details markdown="1"><summary>1. Name three attacks a keyless signature check at admission does not stop.</summary>

A malicious change merged into the release workflow; a compromised build step that alters the
artefact before signing; a vulnerable or malicious dependency built in legitimately. (Also: a stolen
OIDC token used during a job.)

</details>

<details markdown="1"><summary>2. Why did the lab's custom Checkov rule for hostPath first pass on a Deployment that clearly mounts the host's root?</summary>

Checkov evaluates a workload's pod template as a synthetic `Pod` resource. The rule targeted
`Deployment` with `spec.template.spec.volumes`, which matched nothing, so it passed silently. The fix
targets `Pod` and `spec.volumes`. Lesson: test every rule against a known-bad fixture.

</details>

<details markdown="1"><summary>3. What does <code>failurePolicy: Fail</code> mean for Kyverno, and how does Kyverno avoid locking up the cluster?</summary>

If the webhook cannot answer, the API server rejects the request. Kyverno excludes `kube-system`
and its own namespace from its webhooks by default, using a `namespaceSelector` on the immutable
`kubernetes.io/metadata.name` label, so it and the control-plane components can always restart.

</details>

<details markdown="1"><summary>4. What breaks when you upgrade to Kyverno 1.20 with only ClusterPolicy objects installed?</summary>

They are no longer executed, so nothing is enforced. The Helm upgrade is blocked unless the legacy
acknowledgement value is set, which does not restore enforcement. Migrate to the CEL types first.

</details>

<details markdown="1"><summary>5. Grype reports 136 findings on an image. Describe a gate that teams will not turn off.</summary>

Fail on critical or known-exploited vulnerabilities that have a fix available, and on new findings
compared with the deployed version; track the rest with owners; rebuild images on a schedule. In the
lab, `--only-fixed` reduced 136 findings to 48.

</details>

<details markdown="1"><summary>6. Why is <code>https://github.com/myorg/.*</code> a dangerous identity pattern?</summary>

It accepts any workflow in any repository of the organisation, including pull-request workflows an
outsider can modify and new repositories any member can create. Pin repository, workflow file and
ref, anchor the regexp, and pin the issuer.

</details>

<details markdown="1"><summary>7. When verifying an image built with a reusable workflow, what must you pin besides the certificate identity, and why?</summary>

The calling repository (for Cosign, `--certificate-github-workflow-repository`). The certificate's
subject is the reusable workflow, which many repositories can call; the repository is in the
certificate's extensions.

</details>

<details markdown="1"><summary>8. What is a VEX statement and what must you check after adding one?</summary>

A machine-readable statement that a product is or is not affected by a vulnerability, with a
justification. Check that the scanner actually applied it: the product identifier must match how the
scanner names the artefact, and in the lab it applied to a registry scan but not to an SBOM-file scan.

</details>

## Sources

Primary sources, checked 2026-11-16 and 2026-11-17.

- Kyverno documentation: policy types overview. <https://kyverno.io/docs/policy-types/overview/>
- Kyverno: ImageValidatingPolicy. <https://kyverno.io/docs/policy-types/image-validating-policy/>
- Kyverno: migration to CEL policies. <https://kyverno.io/docs/guides/migration-to-cel/>
- Kyverno: upgrading (1.20 changes). <https://kyverno.io/docs/installation/upgrading/>
- Kyverno: high availability. <https://kyverno.io/docs/guides/high-availability/>
- Kyverno: policy exceptions. <https://kyverno.io/docs/guides/exceptions/>
- Kyverno: troubleshooting (webhook configurations). <https://kyverno.io/docs/guides/troubleshooting/>
- Kyverno CLI reference. <https://kyverno.io/docs/kyverno-cli/reference/kyverno_apply/>
- Kyverno v1.20.0 release and CRDs. <https://github.com/kyverno/kyverno/releases/tag/v1.20.0>
- Kyverno 1.19 documentation, legacy verifyImages (Sigstore). <https://release-1-19-0.kyverno.io/docs/policy-types/cluster-policy/verify-images/sigstore/>
- Kubernetes: ValidatingAdmissionPolicy. <https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/>
- Kubernetes: MutatingAdmissionPolicy. <https://kubernetes.io/docs/reference/access-authn-authz/mutating-admission-policy/>
- OPA Gatekeeper releases. <https://github.com/open-policy-agent/gatekeeper/releases>
- Sigstore: Fulcio overview. <https://docs.sigstore.dev/certificate_authority/overview/>
- Sigstore: OIDC in Fulcio. <https://docs.sigstore.dev/certificate_authority/oidc-in-fulcio/>
- Fulcio certificate extension OIDs. <https://github.com/sigstore/fulcio/blob/main/docs/oid-info.md>
- Sigstore blog: Cosign 3.0. <https://blog.sigstore.dev/cosign-3-0-available/>
- Sigstore blog: Rekor v2 GA. <https://blog.sigstore.dev/rekor-v2-ga/>
- Sigstore: timestamps in verification. <https://docs.sigstore.dev/cosign/verifying/timestamps/>
- Cosign releases and command reference. <https://github.com/sigstore/cosign/releases>
- sigstore/cosign-installer. <https://github.com/sigstore/cosign-installer>
- GitHub: artifact attestations. <https://docs.github.com/en/actions/concepts/security/artifact-attestations>
- SLSA v1.2 specification. <https://slsa.dev/spec/v1.2/>
- in-toto attestation Statement v1. <https://github.com/in-toto/attestation/blob/main/spec/v1/statement.md>
- OpenVEX specification. <https://github.com/openvex/spec/blob/main/OPENVEX-SPEC.md>
- Syft documentation (formats, sources). <https://oss.anchore.com/docs/guides/sbom/formats/>
- Grype documentation (CLI, filtering, database). <https://oss.anchore.com/docs/reference/grype/cli/>
- Checkov documentation: custom policies. <https://www.checkov.io/3.Custom%20Policies/Custom%20Policies%20Overview.html>
- OCI distribution specification (referrers API and tag schema fallback). <https://github.com/opencontainers/distribution-spec/blob/main/spec.md>
- CISA: SolarWinds advisory AA20-352A. <https://www.cisa.gov/news-events/cybersecurity-advisories/aa20-352a>
- Codecov security update. <https://about.codecov.io/security-update/>
- xz-utils backdoor report (CVE-2024-3094). <https://www.openwall.com/lists/oss-security/2024/03/29/4>
- tj-actions/changed-files advisory (CVE-2025-30066). <https://github.com/advisories/GHSA-mrrh-fwg8-r2c3>
- Trivy advisory (CVE-2026-33634). <https://github.com/aquasecurity/trivy/security/advisories/GHSA-69fq-xp46-6x23>
