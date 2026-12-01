# K5 Design: a secure software supply chain

**Reading time:** 35 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](00-method-and-rubric.md) (the method); [F8](../06-devsecops-supply-chain/08-signed-image-admission.md)
(SBOMs, signing, attestations, admission, measured); [E6](../05-iac-cicd-gitops/06-cicd-architecture.md) (pipeline
attacks, OIDC, promote by digest); [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md) (runner isolation);
[K3](03-cicd-platform.md) (the CI platform).

**Progress**

- [ ] I can run prompt SD-13 ("only reviewed, CI-built images run in production") in 45 minutes
- [ ] I can name the threats at each step from commit to running pod, and the control for each
- [ ] I can explain SLSA's build levels and what each one stops
- [ ] I can run the response to a compromised dependency, and say where an SBOM search misses
- [ ] I ran the lab and can explain every PASS line

## Why this exists

An attacker who cannot break into production can try to get production to run their code. They can steal a
developer's credentials, poison a dependency, tamper with the build, replace an image in the registry, or deploy around
the pipeline. Each step from commit to running pod is a place to insert something. A supply-chain design binds what
runs to how it was built and from what. When a dependency turns out to be malicious, it must also answer "where is it?"
within minutes. F8 built and measured the controls: SBOMs, signing, attestations, admission. This chapter works prompt
SD-13 of the [design bank](../interview-bank/system-design.md) through K0's structure. The lab measures the incident
side: finding a compromised package across images from their SBOMs, and blocking an image at admission.

## Mental model

```text
 source     protected branches, reviews, signed commits (practice), code owners on CI files
 deps       pinned versions and lock files, a proxy registry, review of new dependencies
 build      isolated, ephemeral runners; short-lived OIDC identity; no secrets for untrusted code (K3, E7)
 provenance signed statement of what built the artefact, from which source, with which inputs (SLSA)
 artefact   addressed by digest; signed (keyless: identity of the CI workflow); SBOM and scan results attached
 deploy     promote the same digest; admission verifies signer, source and attestations; requires digests
 respond    SBOMs searchable; rebuild everything quickly; block bad digests; rotate what the build could read
```

## How it actually works

### The lab

`labs/21-system-design/run-k5.sh` has three sections:

- **Inventory.** It generates Syft 1.55.0 SBOMs for six images the handbook's labs already use (busybox, postgres,
  haproxy, Prometheus, netshoot, Loki).
- **Search.** `k5sbom.py` asks which images hold a "compromised" library, and checks the answer against each image's
  own package manager.
- **Block.** On a kind cluster (Kubernetes 1.37), it blocks one image digest with a ValidatingAdmissionPolicy, tested
  with server-side dry runs. Those run admission without starting a pod.

Figures are from runs 2 and 3 (3 checks, all passed in each). Run 4 passed after a wording change.

### Clarify (minutes 0-5)

- **Threats in scope**: stolen developer credentials, a malicious dependency, build tampering, registry tampering,
  deploys that bypass CI, insiders?
- **What runs where**: how many clusters and registries, and do third-party images run?
- **Existing CI**: hosted or self-hosted; does it support OIDC identities?
- **Compliance targets**: SLSA level, SBOM requirements from customers or regulators?
- **Exceptions**: who may deploy an emergency fix, and how is it recorded?

### Numbers (minutes 5-10, measured and computed)

```text
images built a day           hundreds to thousands (assumption: 1,000 engineers, K3)
SBOM generation (Syft)       2.6-11.3 s per image here; 1 to 470 packages each (measured, 6 images)
search over stored SBOMs     0.16-0.19 s for all six (measured)
admission                    a ValidatingAdmissionPolicy is CEL in the API server: no webhook call (C4, F8)
response target              "which running images contain X?" in minutes, not days (practice)
```

The asymmetry is the point. Generating SBOMs takes seconds per image, so it belongs in the build, where it runs once
per artefact. Searching stored SBOMs takes well under a second. An organisation that generates SBOMs only when an
incident starts pays the generation time for every image it runs, at the worst moment.

### Interface (minutes 10-15)

- **For developers**: nothing new if the paved road does it. The pipeline template builds, generates the SBOM, scans,
  signs, attests and pushes by digest.
- **For the platform**: a registry that stores signatures and attestations beside images, an inventory service over
  SBOMs, and admission policies per cluster.
- **For security**: a query, "where is package X at versions Y?", and a block list.

### High-level design (minutes 15-27)

```text
 commit (protected branch, review) -> CI on an ephemeral runner (K3) with OIDC identity
   build -> SBOM (Syft) -> scan (Grype, with VEX) -> sign (keyless: the workflow's identity) -> provenance attestation
   push by digest -> registry (image + signature + attestations)
 SBOM inventory: every SBOM indexed by image digest -> "which digests contain package X?"
 deploy: GitOps commits a digest (E6, E8)
 admission (each cluster): verify the signer identity and source repository; require digests; deny listed digests;
           optionally require a fresh vulnerability attestation
 runtime: what is running = digests from the API; joined with the inventory
```

The controls and what each stops:

| Threat | Control | Evidence in the handbook |
|---|---|---|
| Untrusted text runs in CI | Pass it through environment variables | E6 measured an injected title running |
| A moved tag changes a third-party action | Pin by commit SHA | E6 measured |
| One job steals the next job's secrets | Ephemeral runners | E7 measured |
| Long-lived cloud keys stolen from CI | OIDC, scoped to branch and environment | E6 (documentation) |
| Image replaced in the registry or deployed around CI | Keyless signature checked at admission, by digest | F8 measured |
| Build tampering | Provenance from a hosted, hardened build platform (SLSA Build L2-L3) | F8, SLSA spec |
| A known-bad image still deployable | Digest denylist plus "digests only" (lab, below) | K5 measured |

SLSA's build track describes three levels. **L1**: provenance exists, showing how the package was built; it catches
mistakes. **L2**: signed provenance generated by a hosted build platform; it prevents tampering after the build.
**L3**: a hardened build platform; forging provenance or evading verification requires exploiting a vulnerability
beyond most adversaries. That stops tampering during the build. F8 covered signing and attestations
([F8](../06-devsecops-supply-chain/08-signed-image-admission.md#5-attestations-provenance-and-slsa)).

### Deep dive 1: "zlib is compromised: where is it?" (measured)

```text
search for the Debian package name zlib1g       haproxy, postgres                          (2 images)
search for any name or purl containing zlib     haproxy (zlib1g 1:1.3.dfsg+really1.3.1-1+b1)
                                                netshoot (zlib 1.2.13-r0, pkg:apk/alpine/...)
                                                postgres (zlib1g 1:1.3.dfsg+really1.3.1-1+deb13u1)   (3 images)
control: dpkg-query / apk in each image         the same three versions
golang.org/x/net compiled into binaries          Loki v0.62.0, Prometheus v0.61.0, netshoot (three versions)
busybox                                          1 package: the static busybox binary itself
(measured, runs 2 and 3)
```

Three lessons:

- **One package has many names.** Debian calls zlib `zlib1g`, Alpine calls it `zlib`. A search on one ecosystem's name
  missed an image. Package URLs (purls) carry the ecosystem in the identifier (`pkg:deb/...`, `pkg:apk/...`), so search
  by the upstream project across purl types, or use vulnerability IDs that scanners map to each ecosystem's names.
- **Dependencies hide inside binaries.** The Go module `golang.org/x/net` sat inside three images' binaries in
  different versions. An OS package manager would not list it; Syft found it by reading the binaries.
  Statically linked binaries such as busybox show up as one package, and whatever was compiled in is invisible to
  this kind of scan (practice).
- **The SBOM matched the ground truth.** Each version agreed with the image's own package manager. That makes the
  inventory usable for a decision. Check it this way when adopting a new SBOM tool.

Then the response (practice): list the affected digests and where they run; rebuild from patched bases; redeploy by
digest; block the bad digests at admission; and, if the dependency ran in a build, rotate every credential that build
could read.

### Deep dive 2: blocking a digest at admission (measured)

```text
policy: deny the compromised digest only
  busybox@sha256:a7dbc319...        denied: "image digest is on the blocked list"
  busybox:1.37  (the same image)    ADMITTED
  haproxy@sha256:...                admitted
policy added: images must be referenced by digest
  busybox:1.37                      denied: "images must be referenced by digest"
  haproxy@sha256:...                admitted
(measured with --dry-run=server, runs 2 and 3)
```

A digest denylist on its own did not block the compromised image. Admission sees what the pod spec says, and the spec
said `busybox:1.37`, the same image by tag. Blocking by digest works only when every pod names a digest. F8's Kyverno
policy does both: it resolves tags to digests and rewrites the pod spec (`mutateDigest`), and rejects images not
referenced by digest (`verifyDigest`)
([F8](../06-devsecops-supply-chain/08-signed-image-admission.md#6-admission-kyverno-imagevalidatingpolicy)). The
stronger design is an allowlist: only digests signed by the CI identity are admitted. A compromised image is then
blocked by revoking it (no longer allowed) as well as by listing it.

### Deep dive 3: secrets across clouds (SD-15, earlier chapters)

Long-lived secrets are the supply chain's softest part. Use workload identity: OIDC federation from CI and from pods
to cloud roles ([D3](../04-cloud/03-iam.md)). Kubernetes Secrets are base64 and plain text in etcd unless encryption
at rest is on ([C20](../03-kubernetes/20-pod-security-secrets.md#secrets-are-base64-and-plain-text-in-etcd-measured)).
Prefer short-lived, dynamic credentials from a secrets manager, with audit logs and rotation.

### Failure analysis (minutes 37-42)

```text
 admission controller down    fail closed for production (a webhook) or none to fail (in-process CEL policy);
                              break-glass path, logged
 signing service down         no new deploys; running workloads unaffected
 transparency log / registry  verification fails closed; mirror and cache signatures (practice)
 compromised dependency       SBOM search (all names, binaries), rebuild, block digests, rotate secrets
 compromised CI identity      revoke trust for that identity in admission; rotate; provenance shows what it built
 false positive in scans      VEX statements, exceptions with expiry, owner sign-off
 emergency fix                still through CI, faster lane; never a manual push to production
```

### Operations (minutes 42-45)

SLIs: share of running pods with verified signatures (goal 100%), time to answer "where is X?", and time to rebuild
all images on a new base. Drills: rebuild everything once a quarter and measure it. Exceptions expire. Third-party
images are mirrored, scanned and signed by the platform before use.

## Hands-on

```bash
bash labs/21-system-design/run-k5.sh       # about 3 minutes; Docker, kind, kubectl, syft, Python 3
python3 labs/21-system-design/k5sbom.py findany labs/21-system-design/out/k5-<date>/sbom openssl
```

What the lab used:

```text
syft        1.55.0: syft docker:IMAGE -o syft-json (artifacts with name, version, purl)
packages    dpkg-query -W -f='${Version}', apk info -v (controls)
kubernetes  1.37.0 on kind: ValidatingAdmissionPolicy and Binding (CEL: c.image.endsWith('@sha256:...'),
            c.image.contains('@sha256:')), namespaceSelector; kubectl run --dry-run=server
```

Break-it exercises (predict first):

1. Search for `openssl` across the six SBOMs. Which names does it go by?
2. Run Grype on the stored SBOMs (`grype sbom:FILE`). Which image has the most critical findings, and why?
3. Change the denylist expression to `c.image.contains('$DIGEST')`. Is it safer or weaker than `endsWith`?
4. Write an allowlist policy instead: admit only the haproxy digest. What happens to everything else?
5. Add an init container with the blocked digest. Does the lab's policy catch it? Fix the expression.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| "Not affected" but an image did contain the library | Searched one ecosystem's package name | Other names in purls (zlib1g against zlib) | Search by upstream across purl types, or by vulnerability ID |
| Library not found anywhere, yet a scanner flags a binary | Compiled into a binary, or static linking | Binary metadata, or nothing | Generate SBOMs in the build, from source manifests too |
| Blocked image still running | Pods reference tags; denylist matches digests | Pod specs with tags | Require digests (or rewrite tags at admission) |
| A blocked image appears in an init container | Policy checks only `containers` | Pod spec | Check `initContainers` and `ephemeralContainers` too |
| Deploys fail everywhere after enabling admission | Signer identity or registry mismatch | Admission errors | Audit mode first; exact identity regexes |
| Incident response takes days | SBOMs generated on demand, not stored | Time to first answer | SBOM per build, indexed by digest |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Keyless signing (OIDC identity, transparency log) | No keys to manage; identity is the CI workflow | Dependence on the signing service and log |
| Key-based signing | Works offline | Key custody and rotation |
| Allowlist (only signed digests) | Unknown images cannot run | Every image must come through the pipeline |
| Denylist (block bad digests) | Simple during an incident | Bypassed by tags unless digests are required (measured) |
| In-process CEL admission (VAP) | Nothing extra to fail | Cannot fetch signatures; pair with a verifier |
| Webhook verifier (Kyverno, F8) | Verifies signatures and attestations | Another component; failure mode to choose |

Default for SD-13: keyless signing in CI with provenance, SBOM and scan attestations, an indexed SBOM inventory,
admission that requires digests and verified signer identity, and a denylist for incidents.

## Production concerns

- **Coverage**: measure the share of running pods with verified provenance; chase the rest.
- **Third-party images**: mirror, scan, sign; do not pull directly from public registries in production.
- **Speed of response**: rebuild time for every image on a new base, measured in drills.
- **Policy rollout**: audit first, then enforce per namespace, with an exception process.
- **Secrets**: OIDC everywhere; anything long-lived has an owner and a rotation date.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "An SBOM search for the package name finds every copy." | zlib went by `zlib1g` in two images and `zlib` in a third. |
| "If the OS package list is clean, the image is clean." | A Go module sat inside three images' binaries in different versions. |
| "Blocking the bad digest at admission blocks the image." | The same image by tag was admitted until digests were required. |
| "Signing proves the code is safe." | It proves who built it and from what; it does not prove the code is benign. |
| "SLSA is a scanner." | It is a set of levels for build provenance and tamper resistance. |

## Interview section

### Say it out loud (about 60 seconds)

> I bind what runs to how it was built. CI runs on ephemeral runners with OIDC identity. Each build produces an SBOM,
> a scan, a keyless signature tied to the workflow and a provenance attestation, and pushes by digest. Deploys promote
> digests through GitOps, and admission in every cluster verifies the signer and source and requires digests. For
> incidents, SBOMs are stored and indexed. In a lab, searching six images took a fifth of a second, but the Debian name
> for zlib missed the Alpine image that called it zlib, and a Go module hid inside binaries. Blocking a bad digest at
> admission let the same image through by tag until a second policy required digests. SLSA Build L2 and L3 are about
> tamper resistance of the build platform itself.

### Fundamental

**Q1. What is an SBOM for, and when do you generate it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Purpose and timing.

**Strong answer.** A list of what an artefact contains: packages, versions and identifiers (purls). Its main
operational use is answering "where is X?" when a dependency is compromised or vulnerable. Generate it at build time
and store it with the image, signed as an attestation. In a lab, generating SBOMs took 3 to 11 seconds per image, while
searching six stored ones took a fifth of a second. Search across names: zlib was `zlib1g` in Debian images and `zlib`
in an Alpine one.

**Follow-ups.** *What does it miss?* Code compiled into static binaries without build metadata. *Format?* SPDX or
CycloneDX; Syft emits both.

</details>

**Q2. What do SLSA's build levels mean?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing the framework without buzzwords.

**Strong answer.** L1: provenance exists, describing how the artefact was built, which catches mistakes. L2: the
provenance is signed and generated by a hosted build platform, which prevents tampering after the build. L3: the build
platform is hardened, so forging provenance needs a vulnerability beyond most adversaries, which addresses tampering
during the build. Consumers then verify provenance at deploy time, for example in admission.

**Follow-ups.** *How do you get L2 quickly?* Hosted CI that generates signed provenance, verified at admission.

</details>

### Senior

**Q3. A popular library you use was found to be malicious. Walk through the first hour.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Incident response for the supply chain.

**Strong answer.** Find exposure. Query stored SBOMs for the package under every ecosystem's name and inside binaries,
then join with running digests from the clusters. Check whether it ran at build time and what that build could read;
rotate those credentials. Block the affected digests at admission, and make sure pods reference digests, because in a
lab a digest denylist admitted the same image by tag. Rebuild from a fixed version, redeploy by digest, and confirm by
re-querying the inventory. Afterwards, measure time to the first answer and time to rebuild.

**Follow-ups.** *No SBOMs?* Generate them for running images now, at seconds per image, and add them to the build.

</details>

**Q4. Why is a digest denylist at admission not enough?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Admission sees the pod spec, not the bytes.

**Strong answer.** The admission policy compares strings in the pod spec. A pod that names the image by tag carries no
digest to match. I measured it: the denylist refused `busybox@sha256:...` and admitted `busybox:1.37`, the same image.
Requiring digests closed it, or the admission controller can resolve tags to digests (Kyverno's `mutateDigest`). Better
still, an allowlist of signed digests from the CI identity. Check init and ephemeral containers too.

**Follow-ups.** *Can the tag move?* Yes; that is why deploys pin digests.

</details>

### Staff

**Q5. Design a supply chain so that only reviewed, CI-built images run in production, across 40 clusters.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** End-to-end controls and their operation.

**Strong answer.** Source: protected branches and reviews, code owners on workflow files. Build: ephemeral runners,
OIDC identity, SHA-pinned actions, no secrets for untrusted code. Outputs: SBOM, scan, keyless signature tied to the
workflow and repository, provenance, all attached to the digest. Delivery: GitOps commits digests. Admission in every
cluster: verify signer identity and source repository, require digests, allow only signed digests, audit first, then
enforce. Operations: coverage SLI, an SBOM inventory joined with running digests, quarterly full rebuild drills, a
fast lane for emergency fixes that still goes through CI, and a logged break-glass path. Aim for SLSA Build L3 on the
platform over time.

**Follow-ups.** *Third-party images?* Mirror, scan, sign them internally. *Webhook down?* Fail closed for production,
with break-glass.

</details>

## One-screen cheat sheet

| | |
|---|---|
| Chain | source -> deps -> build (ephemeral, OIDC) -> SBOM, scan, sign, provenance -> digest -> admission |
| SLSA build | L1 provenance exists · L2 signed, hosted platform (after-build tampering) · L3 hardened (during-build) |
| SBOM (measured) | 3-11 s per image to generate; 0.16-0.19 s to search six; matches dpkg/apk |
| Names | zlib1g (Debian) vs zlib (Alpine): search across purl types; Go modules inside binaries |
| Admission (measured) | digest denylist admitted the same image by tag; require digests (or rewrite) closes it |
| Better | allowlist of signed digests from the CI identity; check init and ephemeral containers |

## Self-check

1. Why did searching for `zlib1g` give the wrong answer?
2. Where would a dependency hide that an OS package list does not show?
3. Why did the digest denylist admit the compromised image, and what fixed it?
4. What does SLSA Build L2 add to L1?
5. What must you rotate if a malicious dependency ran during a build?

<details markdown="1"><summary>Answers</summary>

1. It is one ecosystem's name; the Alpine-based image calls the same library `zlib`.
2. Compiled into binaries (Go modules) or statically linked; SBOM tools read build metadata where it exists.
3. The pod named the image by tag, so there was no digest to match; requiring digests (or rewriting tags to digests)
   closed it.
4. Signed provenance generated by a hosted build platform, which prevents tampering after the build.
5. Every credential and secret that build could read, and anything it could publish.

</details>

## Sources

- SLSA v1.1: security levels (build track L1 to L3). <https://slsa.dev/spec/v1.1/levels>
- Package URL specification (purl syntax and examples across ecosystems).
  <https://github.com/package-url/purl-spec>
- Kubernetes documentation: Validating Admission Policy.
  <https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/>
- Handbook: [F8](../06-devsecops-supply-chain/08-signed-image-admission.md) (Syft, Grype, VEX, Cosign keyless,
  attestations, Kyverno `mutateDigest` and `verifyDigest`), [E6](../05-iac-cicd-gitops/06-cicd-architecture.md),
  [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md), [C20](../03-kubernetes/20-pod-security-secrets.md),
  [D3](../04-cloud/03-iam.md), [K3](03-cicd-platform.md).
- Lab: `labs/21-system-design/run-k5.sh` and `k5sbom.py`; runs 2 and 3.
