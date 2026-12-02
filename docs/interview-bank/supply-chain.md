# Interview bank: Supply chain, policy as code and signed-image admission

Twenty-seven entries here plus three worked in
[F1](../06-devsecops-supply-chain/01-threat-model.md#interview-section), five in
[F5](../06-devsecops-supply-chain/05-sbom-vuln-management.md#interview-section), four in
[F6](../06-devsecops-supply-chain/06-sigstore-in-depth.md#interview-section), four in
[F7](../06-devsecops-supply-chain/07-slsa-provenance-reproducible.md#interview-section) and six in
[F8](../06-devsecops-supply-chain/08-signed-image-admission.md#interview-section). Answer aloud before
opening each block. Tags use the format `track · level · topic`.

---

### SC-01 How would you secure our software supply chain? Where do you start?

`Security, DevOps, Platform · senior · threat model`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you start from attacks and risk, or from a list of tools.

**Strong spoken answer.** I would start by mapping how code becomes a running workload and where
someone could insert something: dependencies, the source repository, the CI system and its
third-party actions, the registry, and the cluster's admission. Then I would rank by likelihood and
impact for this company. Usually the cheapest high-value steps are pinning CI actions by commit SHA,
least-privilege CI tokens with OIDC instead of stored secrets, branch protection on the release
workflow, and admission policies against obviously dangerous pod specs. Next comes SBOM and scanning
with a gate teams can live with, then keyless signing in CI and an admission policy that only admits
images signed by the release workflow. Provenance and a hardened builder come after. I would roll
each control out in audit mode first and measure coverage.

**Follow-up chain.**

1. *Which single control gives the most for the least?* Pinning third-party actions by SHA and
   removing long-lived CI secrets, because CI compromise is the most common real path.
2. *How do you know it is working?* Coverage metrics: share of running images verified, share of
   repositories using the shared workflow, count and age of exceptions.
3. *What do you not try to solve?* A trusted maintainer going rogue upstream; you reduce exposure by
   minimising dependencies, not by signing.

**Weak answer and red flags.** "Add Snyk and sign images" with no threat model or rollout.
**What a senior answer adds.** Ordering by risk, the CI system as the highest-value target, and audit
before enforce.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#the-threat-model-attack-control-and-what-each-control-does-not-stop).

</details>

---

### SC-02 What does an SBOM tell you, and what does it not?

`Security · fundamental · SBOM`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Whether you understand SBOM quality depends on what the build left
behind.

**Strong spoken answer.** It lists the components found in an artefact, with versions and package
URLs, so that when a new CVE appears you can answer "where do we run this?" in minutes rather than
days. It does not tell you whether vulnerable code is reachable, it misses anything installed without
a package manager or metadata, and an unsigned SBOM is just a claim. So you generate it in the
pipeline from the built image, attach it as a signed attestation bound to the image digest, and treat
gaps as a build-hygiene problem.

**Follow-up chain.**

1. *SPDX or CycloneDX?* Either; CycloneDX is more common for security tooling and VEX, SPDX for
   licence compliance. Syft emits both.
2. *Generate from source or from the image?* From the image for what actually ships; from source for
   accurate direct dependencies. Many teams do both.
3. *How do you use SBOMs during an incident?* Index them centrally and query by package and version.

**Weak answer and red flags.** "It tells you what is vulnerable."
**What a senior answer adds.** Signed attestation, central indexing, and the limits.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#3-sboms-and-vulnerability-scanning-syft-grype-and-vex).

</details>

---

### SC-03 Two scanners report different vulnerabilities for the same image. Why?

`Security, SRE · senior · scanning`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowledge of how matching works.

**Strong spoken answer.** They differ in three places: what packages they detect (one may read Go
build info or Java JARs the other misses), which vulnerability sources they use (distribution
trackers, GitHub advisories, NVD) and how recently they updated, and how they compare versions,
especially for distribution packages where a fix was backported without changing the upstream
version. Scanners also differ in how they treat vulnerabilities with no fix and end-of-life distros.
I would compare the SBOMs first: if the package lists differ, it is detection; if they match, it is
data or matching.

**Follow-up chain.**

1. *Which one do you trust?* The one whose detection and data you have validated on your images,
   with distro-aware matching. Use one as the gate to keep results stable.
2. *How do you suppress a false positive properly?* A VEX statement or an ignore rule with a reason
   and an expiry, in version control.

**Weak answer and red flags.** "One of them is wrong."
**What a senior answer adds.** Splitting detection from matching using the SBOM.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#3-sboms-and-vulnerability-scanning-syft-grype-and-vex).

</details>

---

### SC-04 Explain Fulcio, Rekor and TUF in one minute each.

`Security · senior · Sigstore`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Depth on the Sigstore trust model.

**Strong spoken answer.** Fulcio is a certificate authority that exchanges a valid OIDC token for a
ten-minute X.509 certificate binding an ephemeral public key to the identity in the token, with
extra claims, such as repository and commit for GitHub Actions, as certificate extensions. Rekor is
an append-only transparency log: every signing event is recorded, which gives a trustworthy signing
time and makes misuse of an identity visible to anyone monitoring the log. TUF, The Update Framework,
distributes Sigstore's trust root: Fulcio's root certificates, the log and CT keys, timestamp
authorities, and in Cosign v3 the signing configuration with service URLs, with signed, expiring
metadata so keys can be rotated safely.

**Follow-up chain.**

1. *What changes with Rekor v2?* No signed entry timestamps; signing time comes from an RFC 3161
   timestamp authority; the public instance still defaults to v1.
2. *Why a transparency log at all, if the signature verifies?* Detection: a stolen identity's
   signatures are public, so the owner can notice them.
3. *Can you run Sigstore privately?* Yes, your own Fulcio, Rekor and TUF root; verifiers then trust
   that root.

**Weak answer and red flags.** "Rekor stores the signatures" with no mention of time or detection.
**What a senior answer adds.** Why expired certificates still verify, and the detection property.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#4-signing-sigstore-cosign-and-what-keyless-means).

</details>

---

### SC-05 Kyverno vs Gatekeeper vs ValidatingAdmissionPolicy: which would you choose?

`Platform, Security · senior · policy as code`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** A defensible default and when it flips.

**Strong spoken answer.** For simple, stable validation I would use ValidatingAdmissionPolicy,
because it runs inside the API server and cannot be unavailable on its own. For anything needing a
webhook, such as image signature verification, generating resources, mutating, reports on existing
resources and managed exceptions, I would use Kyverno; its current policy types are CEL, the same
language as the built-in policies, so the skills transfer. I would choose Gatekeeper instead if the
organisation already standardises on Rego through OPA elsewhere and wants one policy language
everywhere. Whatever I choose, policies live in Git, are tested in CI, and roll out in audit first.

**Follow-up chain.**

1. *What changed in Kyverno recently?* 1.20 stopped executing ClusterPolicy; the CEL types are the
   only enforced ones.
2. *What is the failure mode of each?* Webhooks can time out or be down; built-in policies fail only
   with the API server, but have no background scanning.
3. *Can Kyverno use the built-in engine?* It can generate ValidatingAdmissionPolicies from its own.

**Weak answer and red flags.** A preference with no reason, or not knowing VAP exists.
**What a senior answer adds.** Availability as the deciding factor, and the 1.20 change.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#trade-offs-and-alternatives).

</details>

---

### SC-06 After a Kyverno upgrade, every deployment is blocked. What do you do?

`SRE, Platform · senior · troubleshooting`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Calm incident handling and knowledge of webhook failure modes.

**Strong spoken answer.** First, restore service: if the denials are webhook failures (timeouts or
"failed calling webhook") rather than policy denials, the admission controller is unhealthy; check
its pods, and if they cannot come up, delete Kyverno's webhook configurations so the API server stops
calling them, accepting that policies are not enforced until it is fixed. If the denials are real
policy messages, find which policy: a changed default, a policy that now matches more, or new digest
or verification requirements; switch that policy to Audit to unblock. Then root-cause it, add the
case to the `kyverno test` fixtures, and make the upgrade procedure run the new CLI against all
policies before touching the controller.

**Follow-up chain.**

1. *Why might Kyverno not come back up?* Its own pods are blocked by its own webhook if the
   namespace exclusion was removed.
2. *How do you avoid this next time?* Upgrade a canary cluster first, keep three replicas and a PDB,
   test policies with the new CLI in CI.
3. *What is the opposite failure after a 1.20 upgrade?* Legacy policies silently stop enforcing.

**Weak answer and red flags.** "Roll back the Helm release" without first separating webhook
failure from policy denial.
**What a senior answer adds.** Mitigate first, the namespace-exclusion deadlock, and preventing a
repeat.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#how-it-breaks-and-how-to-debug-it).

</details>

---

### SC-07 How do you roll out a new admission policy with zero breakage?

`Platform · senior · policy rollout`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Change management for controls.

**Strong spoken answer.** Write it with a test suite that includes good and bad fixtures, run in CI.
Deploy it in Audit to every cluster through GitOps. Read the PolicyReports for long enough to cover
real deploy patterns, at least a release cycle, and fix or agree exceptions with each owner. Use Warn
for a period so users see messages without being blocked. Then enforce, starting with new namespaces
or non-production, then by team. Keep measuring denials after enforcement; a spike means something
changed, and a drop to zero can mean the policy stopped matching.

**Follow-up chain.**

1. *How long do you stay in Audit?* Until violations are at zero or excepted, and long enough to see
   rare paths such as CronJobs and incident tooling.
2. *What do you do about third-party Helm charts?* Fix with values where possible; otherwise narrow,
   expiring exceptions.

**Weak answer and red flags.** "Apply it in staging and then production."
**What a senior answer adds.** Audit with measurement, Warn, staged enforcement, and watching both
directions afterwards.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#2-admission-control-with-kyverno).

</details>

---

### SC-08 Fail open or fail closed for admission webhooks?

`Platform, Security · staff · failure design`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Explicit reasoning about availability against security.

**Strong spoken answer.** It depends on what the policy protects. Security-critical policies, such as
image verification and privileged-pod prevention, should fail closed, because failing open means an
attacker only needs to make the webhook slow. But fail-closed raises the bar on the webhook's
availability: three replicas across zones, a PodDisruptionBudget, a high priority class, system and
policy-engine namespaces excluded so the cluster can always heal, and a tested break-glass procedure.
Hygiene policies such as required labels can fail open. Where a check can move into the API server
itself, as ValidatingAdmissionPolicy, the question disappears.

**Follow-up chain.**

1. *An attacker DoSes the registry so verification times out. What happens?* With fail-closed, new
   pods in matched namespaces are rejected; running pods continue. Mirror registries and caching
   reduce the exposure.
2. *How would you detect that a fail-open webhook was bypassed?* Background scans and reports flag
   resources that would have been denied.

**Weak answer and red flags.** "Always fail closed, it's more secure."
**What a staff answer adds.** Per-policy decisions, the availability investment fail-closed demands,
and detective controls for fail-open.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#2-admission-control-with-kyverno).

</details>

---

### SC-09 What is SLSA, and what level would you aim for first?

`Security, DevOps · senior · SLSA`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing the current spec and what each level defends.

**Strong spoken answer.** SLSA is a framework of levels for supply-chain integrity. In v1.2 the Build
track goes from L0 to L3: L1 means provenance exists, L2 means it is signed and generated by a hosted
build platform, L3 means the platform is hardened so build steps cannot reach the signing material or
interfere with other builds. v1.2 also adds a Source track, up to two-party review at L4. I would aim
for Build L2 first, which on GitHub is roughly what artifact attestations give by default, and verify
provenance at admission. L3 comes with reusable workflows or a dedicated builder, and the verifier
must then pin both the builder identity and the source repository.

**Follow-up chain.**

1. *What does provenance not prove?* That the source is good; that is review and the Source track.
2. *What is the old SLSA 1 to 4 ladder?* The pre-1.0 draft; v1.0 replaced it with tracks.

**Weak answer and red flags.** Quoting the retired four-level ladder.
**What a senior answer adds.** The builder-identity versus repository distinction at verification.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#5-attestations-provenance-and-slsa).

</details>

---

### SC-10 Checkov is producing hundreds of findings and developers ignore it. Fix it.

`DevOps, Platform · senior · policy as code`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Making a control usable, which is what keeps it alive.

**Strong spoken answer.** First, adopt with a baseline so only new findings fail, which turns an
unpayable debt into a stable rule. Second, curate the rule set: decide as an organisation which
checks are in force, skip the ones that do not apply with recorded reasons, and gate on severity.
Third, put results where developers work, as SARIF annotations on the pull request. Fourth, own the
debt: a burn-down of baseline findings with owners. Finally, test the rules: custom rules get
known-bad fixtures, because a rule that silently never fires is worse than none.

**Follow-up chain.**

1. *A team skips everything.* Skips need a reason and code review; report skip counts per team.
2. *What can static scanning never catch?* Console changes, runtime state; enforce in the account and
   cluster too.

**Weak answer and red flags.** "Make it blocking."
**What a senior answer adds.** Baseline, curation, developer-facing output and rule testing.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#1-policy-as-code-on-infrastructure-checkov).

</details>

---

### SC-11 How do you verify image signatures in an air-gapped cluster?

`Security, Platform · staff · Sigstore`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Understanding what verification needs.

**Strong spoken answer.** Verification needs the signature, the certificate or key, proof of the
signing time, and a trusted root. Cosign v3 bundles carry the first three together, so you mirror
images with their bundles into the internal registry and distribute a trusted root file obtained
through TUF on the connected side. Kyverno's image policy can take a trusted root or a custom TUF
mirror. Alternatively, sign with a KMS-backed key inside the enclave. The operational work is keeping
the trusted root fresh, because roots and log keys rotate.

**Follow-up chain.**

1. *What breaks if the trusted root is stale?* New signatures made after a key rotation fail to
   verify.
2. *Keys or private Sigstore inside the enclave?* Keys for small environments; private Sigstore when
   many teams sign.

**Weak answer and red flags.** "Disable verification."
**What a staff answer adds.** Bundles plus trusted root, mirroring signatures with images, and root
rotation as an operating task.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#4-signing-sigstore-cosign-and-what-keyless-means).

</details>

---

### SC-12 A dependency in your build was compromised upstream. Which of your controls would have caught it?

`Security · staff · incident`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Honesty about control coverage.

**Strong spoken answer.** Probably none of the signing controls, because the compromised dependency
was built into our image by our legitimate pipeline, so the signature and provenance are valid.
Scanning catches it only after an advisory exists. What helps: SBOMs, so we can find every affected
image within minutes of the advisory; pinned dependencies and lock files, so we know exactly which
version we took; delayed adoption of new upstream versions; reproducible builds and diff review for
critical dependencies; and runtime detection for unexpected behaviour such as outbound connections.
I would say that plainly, then describe the incident response: query SBOMs, rebuild on a clean
version, redeploy by digest, rotate any secrets the build could reach.

**Follow-up chain.**

1. *Would SLSA L3 have helped?* It protects the build from tampering, not from malicious inputs.
2. *How fast can you rebuild everything?* That is a capability to measure before an incident.

**Weak answer and red flags.** "Our image signing would have caught it."
**What a staff answer adds.** Clarity about what each control covers, and response speed as the
real defence.

**Chapter:** [F8](../06-devsecops-supply-chain/08-signed-image-admission.md#the-threat-model-attack-control-and-what-each-control-does-not-stop).

</details>

### SC-13 A library is compromised. Your SBOM search says two images contain it. Do you trust that?

`Security, Platform · senior · SBOM`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Where SBOM searches miss.

**Strong spoken answer.** Not until I have checked how I searched. The same library goes by different names in
different ecosystems. In a lab, a search for Debian's `zlib1g` found two images, but an Alpine-based image called it
`zlib`; searching every name, or by purl across ecosystems, found three, and each SBOM version matched the image's
own package manager. Dependencies also hide inside binaries: a Go module appeared inside three images' binaries in
different versions, which no OS package list shows. Statically linked binaries can hide everything. So I search by the
upstream project across purl types or by vulnerability ID through a scanner, include binary metadata, and join the
results with the digests actually running.

**Follow-up chain.**

1. *How fast should this be?* Seconds over stored SBOMs (a fifth of a second for six in the lab); generating them at
   incident time costs seconds per image.
2. *What next?* Rebuild, redeploy by digest, block bad digests, rotate what affected builds could read.

**Weak answer and red flags.** "The SBOM says two, so two." "We'll scan the registry when it happens."

**Chapter:** [K5](../11-system-design/05-supply-chain.md#deep-dive-1-zlib-is-compromised-where-is-it-measured).

</details>

### SC-14 You added the compromised image's digest to an admission denylist. Is it blocked?

`Security, Platform · senior · admission`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Admission sees the pod spec, not the image bytes.

**Strong spoken answer.** Only for pods that name it by digest. In a lab, a ValidatingAdmissionPolicy denying the digest
refused `busybox@sha256:...` but admitted `busybox:1.37`, the same image by tag, because there was no digest in the spec
to compare. A second policy requiring digests closed the gap. Alternatives: have the admission controller resolve tags
to digests (Kyverno's `mutateDigest` in F8), or allow only digests signed by the CI identity, so anything not on the
allowlist is refused by default. Also check init and ephemeral containers, not only `containers`.

**Follow-up chain.**

1. *Allowlist or denylist?* Allowlist of signed digests normally; the denylist is an incident tool.
2. *Running pods?* Admission does not touch them; redeploy, then verify from the API which digests run.

**Weak answer and red flags.** "Yes, the digest is blocked."

**Chapter:** [K5](../11-system-design/05-supply-chain.md#deep-dive-2-blocking-a-digest-at-admission-measured).

</details>

### SC-15 Walk me through where an attacker can get into our path from commit to production, and what stops each.

`Security, Platform · senior · threat model`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** A joined-up threat model rather than a list of tools.

**Strong spoken answer.** I use SLSA's map: authoring and review, the source system, build inputs, the build, publication,
distribution, package selection, usage, and every dependency recursively. Review stops a single insider's change.
Untrusted text kept out of CI scripts and SHA-pinned actions stop pipeline injection. Ephemeral runners stop one job
stealing the next one's secrets, which a handbook lab showed happening on a persistent runner. OIDC replaces long-lived
keys. Provenance from a hosted build lets a verifier check source and builder. Signatures by digest, checked at
admission against the expected identity, stop images CI did not build. Scanning finds known flaws only. SLSA's own
overview lists threats it does not address (malicious producers, typosquatting, usage), and none of these controls
proves the code is benign, so least privilege and runtime hardening stay.

**Follow-up chain.**

1. *What does signing not stop?* A malicious build signed by CI itself.
2. *Where would you start?* The link nothing verifies today.

**Weak answer and red flags.** A list of tools with no mapping to threats. "We scan images, so we're covered."

**Chapter:** [F1](../06-devsecops-supply-chain/01-threat-model.md).

</details>

### SC-16 The scanner shows no findings for a library we know is vulnerable. How can that happen?

`Security, DevOps · senior · SBOM coverage`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that SBOMs and scanners see metadata, not code.

**Strong spoken answer.** The cataloguer lists what left metadata: package databases, language
metadata such as dist-info, build information in Go and Rust binaries, and binaries it can fingerprint.
In a handbook lab, `requests` 2.19.1 installed with pip was found with five CVEs by Syft, Grype and
Trivy; the same code copied in without its dist-info still ran but was invisible to all three. Other
causes: an SBOM from another tool whose identifiers the scanner cannot use, a stale database, or a
filter such as only-fixed. I would check the SBOM for the package first, then the scanner's match
details.

**Follow-up chain.**

1. *How do you prevent it?* Ban unmanaged copies; record vendored code at build time; track package
   counts per image as a coverage signal.

**Weak answer and red flags.** "The scanner says it's clean, so it's clean."

**Chapter:** [F5](../06-devsecops-supply-chain/05-sbom-vuln-management.md).

</details>

### SC-17 Grype reports 505 findings and Trivy 296 for the same image. Which is right?

`Security · senior · scanner disagreement`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Explaining disagreement from evidence instead of picking a favourite.

**Strong spoken answer.** Probably both, for what each claims. In the handbook's lab, most of Grype's
extra findings were self-compiled `python` and `openssl` binaries matched against NVD by CPE, which
Trivy's docs say it does not support; on an end-of-life Alpine image Grype added NVD CPE matches with no
known fix, while Trivy listed only the 48 the distro had fixed; and 24 shared findings had different
severities because Grype used Debian's rating and Trivy fell back to NVD. Where both understood the
package, such as `requests` and `urllib3`, the CVE lists were identical. I compare by match type and
data source, pick one scanner for the gate, and use the other as a second opinion.

**Follow-up chain.**

1. *Which would you gate on?* Whichever your team can triage consistently; keep its database fresh.

**Weak answer and red flags.** "Trivy is more accurate" or "more findings means better" with no evidence.

**Chapter:** [F5](../06-devsecops-supply-chain/05-sbom-vuln-management.md).

</details>

### SC-18 A supplier sends CycloneDX SBOMs. Can you just scan those?

`Security, Platform · staff · SBOM interchange`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that valid SBOMs are not equally useful.

**Strong spoken answer.** Only after checking their identifiers. In a lab, Grype scanned two valid
CycloneDX SBOMs of the same image: 535 matches from Syft's and 82 from Trivy's. Syft's Debian purls
carried `upstream=` with the source package that Debian's advisories use; Trivy kept the source name
in its own property, so Grype matched 11 Debian packages instead of 59. I would check purl qualifiers,
distro information and source packages, rescan the artefact myself where I have it, index SBOMs by
digest for incident queries, and agree a format profile with suppliers.

**Follow-up chain.**

1. *And their VEX?* Test that each statement suppresses in your scanners; identifier forms differ.

**Weak answer and red flags.** "CycloneDX is a standard, so any tool reads it the same."

**Chapter:** [F5](../06-devsecops-supply-chain/05-sbom-vuln-management.md).

</details>

### SC-19 You published a VEX statement and the finding still shows. Debug it.

`Security · senior · VEX`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing how scanners match VEX.

**Strong spoken answer.** A VEX statement applies only when its product and subcomponent identifiers
equal what the scanner computed. In the handbook's lab one OpenVEX statement for an Alpine OpenSSL CVE
worked in Grype with the image's repository digest as product and Syft-style purls; Trivy ignored it
until the product was a `pkg:oci` purl and the package purls used Trivy's `distro=3.14.0` form, and
even then not for a scan of a saved tar, only of the registry image. A single document listing both
forms worked in both. So I compare the identifiers in the scanner's own SBOM output with the VEX,
check the scan target, and keep a test per statement.

**Follow-up chain.**

1. *Who may write VEX?* Owners of the product; sign it, or anyone can suppress findings.

**Weak answer and red flags.** "Add it to the ignore file instead."

**Chapter:** [F5](../06-devsecops-supply-chain/05-sbom-vuln-management.md), [F8](../06-devsecops-supply-chain/08-signed-image-admission.md).

</details>

### SC-20 Our admission policy verifies Cosign signatures. Is that enough to stop an attacker's image?

`Security, Platform · senior · Sigstore policy`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing that keyless verification is only as strong as its identity policy.

**Strong spoken answer.** Only if it pins who signed. A keyless signature proves that someone who
obtained an OIDC token signed the digest; anyone can get one with a free account. In a handbook lab,
verifying Sigstore's own release with `--certificate-identity-regexp '.*'` passed, while the right
identity with the wrong issuer, or a plausible GitHub workflow identity, failed. So the policy must pin
the certificate identity (for GitHub, the workflow path and ref) and the issuer, per repository, and
require digests. I would read the certificate of a known-good artefact to get the exact values.

**Follow-up chain.**

1. *What if the pipeline itself is compromised?* It signs malicious images with the right identity; that is
   the provenance and build-hardening problem (F7).

**Weak answer and red flags.** "Signed images are safe."

**Chapter:** [F6](../06-devsecops-supply-chain/06-sigstore-in-depth.md), [F8](../06-devsecops-supply-chain/08-signed-image-admission.md).

</details>

### SC-21 What exactly does Rekor prove, and how would you check it without trusting Cosign?

`Security · staff · transparency logs`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Understanding transparency logs beyond "it's a ledger".

**Strong spoken answer.** Rekor proves to anyone holding its public key that an entry is in a log whose
state Rekor signed. A bundle carries the entry, an inclusion proof and a signed checkpoint. In a lab I
recomputed the Merkle root from the entry and 24 sibling hashes (leaf is SHA-256 of 0x00 plus the
entry, nodes SHA-256 of 0x01 plus both children), matched the checkpoint, and verified the checkpoint
signature with openssl and the key from the trusted root; one flipped bit broke each step. Inclusion
alone does not show Rekor gives everyone the same log; consistency proofs between signed tree heads do,
and in the lab a 32-hash proof showed the log had only grown by 870 million entries since signing.

**Follow-up chain.**

1. *Who runs consistency checks?* Monitors and auditors; verifiers should consume their alerts.

**Weak answer and red flags.** "Rekor stops bad signatures."

**Chapter:** [F6](../06-devsecops-supply-chain/06-sigstore-in-depth.md).

</details>

### SC-22 We verify signatures in an air-gapped cluster. What do we need?

`Platform, Security · senior · offline verification`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing which parts of verification need the network.

**Strong spoken answer.** The bundle is self-contained: certificate, signature, Rekor proof, signed
checkpoint and timestamps. What the verifier needs from outside is the trust root: Fulcio CA
certificates, Rekor and CT log keys and timestamp authority certificates. Cosign gets it through TUF,
and in a lab a full TUF cache was not enough offline, because the TUF client first checks for a newer
root; passing `--trusted-root trusted_root.json` verified with no network. So we mirror the trust root
into the air gap through a controlled channel, refresh it on a schedule because Sigstore rotates keys,
and test offline verification in CI.

**Follow-up chain.**

1. *And admission controllers?* Configure them with the same trust root; check how each one loads it.

**Weak answer and red flags.** "Cache the images and it works."

**Chapter:** [F6](../06-devsecops-supply-chain/06-sigstore-in-depth.md).

</details>

### SC-23 What happens if Fulcio, Rekor or the OIDC provider is compromised?

`Security · staff · threat model`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Sigstore's threat model and the role of monitoring.

**Strong spoken answer.** If the OIDC provider or an account is compromised, Fulcio issues valid
certificates for that identity and signatures verify. Sigstore's docs say every certificate goes to a
CT log and every signature to Rekor, so the compromise is detectable, but Fulcio does not watch the log:
the identity owner must monitor it. If Fulcio is compromised it can issue certificates for anyone; the
CT log makes that visible and the trust root can be updated. If Rekor misbehaves, signed tree heads and
consistency checks expose a forked or rewritten log. In every case the defence is detection plus a
response: deny the affected digests or time window at admission, rotate, and re-sign from a clean
pipeline.

**Follow-up chain.**

1. *What do you monitor concretely?* Certificates and Rekor entries for your identities that your pipelines did not make.

**Weak answer and red flags.** "Sigstore can't be compromised" or "then signing is pointless".

**Chapter:** [F6](../06-devsecops-supply-chain/06-sigstore-in-depth.md).

</details>

### SC-24 What does SLSA Build L3 require that L2 does not, and why does it matter?

`Security, Platform · senior · SLSA`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing the levels as threats, not as badges.

**Strong spoken answer.** L2 means a hosted build platform producing provenance that consumers can
authenticate. L3 adds two things from SLSA v1.2's requirements: isolated builds, so concurrent or
successive builds cannot influence each other or poison a shared cache, and unforgeable provenance,
where every field comes from the platform's control plane and signing secrets are out of reach of the
user's build steps. It matters because at L2 the steps that build the artefact can also shape what the
provenance says. A handbook lab showed both threats L3 targets on persistent runners: a leftover process
reading the next job's token, and a poisonable cache.

**Follow-up chain.**

1. *How do you get L3 on GitHub?* GitHub says reusable workflows; provenance generation is separated from the caller.

**Weak answer and red flags.** Reciting "L3 is more secure" without the two requirements.

**Chapter:** [F7](../06-devsecops-supply-chain/07-slsa-provenance-reproducible.md), [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md).

</details>

### SC-25 Walk me through a provenance attestation. What would you check before deploying?

`Security, DevOps · senior · provenance`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Reading real provenance and turning it into a policy.

**Strong spoken answer.** It is an in-toto statement in a signed DSSE envelope: a subject with the
artefact's digest, and a SLSA predicate with the build type, the external parameters (workflow,
repository, ref), the resolved source commit, the builder ID and the run. For an npm package I checked
that the subject's SHA-512 equalled the tarball, then verified with Cosign pinning the workflow identity
and GitHub's issuer. A tampered tarball and a different commit failed; a "must come from a tag" rule also
failed, because that package was released from a push to main. So I pin what real provenance shows, and
I pin certificate fields over predicate fields unless the builder is L3.

**Follow-up chain.**

1. *What does it not prove?* That the code is benign, or that build-time downloads were the intended ones.

**Weak answer and red flags.** Checking only that "an attestation exists".

**Chapter:** [F7](../06-devsecops-supply-chain/07-slsa-provenance-reproducible.md).

</details>

### SC-26 Why are reproducible builds hard, and what did it take in practice?

`DevOps, Platform · senior · reproducible builds`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Knowing concrete sources of nondeterminism.

**Strong spoken answer.** Every input must be pinned and everything that leaks the environment removed:
paths, timestamps, toolchain versions, file order, randomness. In a lab, a Go binary differed between two
build directories until `-trimpath` removed the paths; then three builds matched. A container image
differed on every no-cache build; `SOURCE_DATE_EPOCH` fixed the config's created date but not the file
timestamps in the layer, and only adding the exporter's `rewrite-timestamp=true` made two builds
identical. Cached builds looked reproducible because the cache returned the old bytes, so the test must
run without cache, ideally on another machine.

**Follow-up chain.**

1. *Why bother?* Two independent builders producing the same digest is a check that does not depend on trusting either.

**Weak answer and red flags.** "We use Docker, so builds are reproducible."

**Chapter:** [F7](../06-devsecops-supply-chain/07-slsa-provenance-reproducible.md).

</details>

### SC-27 A signed provenance says the artefact was built from commit X. Can you believe it?

`Security · staff · trust in provenance`

<details markdown="1"><summary>Answer</summary>

**What is being tested.** Separating what the platform asserts from what the build asserts.

**Strong spoken answer.** It depends on who produced the field. With GitHub Actions and Sigstore, the
certificate's extensions come from GitHub's OIDC token: repository, ref, commit, trigger, run. Those the
workflow cannot change. The predicate was written by a step in the workflow, for npm during
`npm publish --provenance`, so below Build L3 a malicious step could write anything into it. I would pin
the commit through the certificate (Cosign's `--certificate-github-workflow-sha`), which in a lab passed
for the right commit and failed for another, and require L3 provenance for critical artefacts.

**Follow-up chain.**

1. *And if commit X itself is malicious?* That is review and branch protection (F1), not provenance.

**Weak answer and red flags.** "It's signed, so it's true."

**Chapter:** [F7](../06-devsecops-supply-chain/07-slsa-provenance-reproducible.md), [F6](../06-devsecops-supply-chain/06-sigstore-in-depth.md).

</details>
