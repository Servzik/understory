# F1 The supply chain as one story: threat model and controls

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** none; the controls are covered in depth in [F8](08-signed-image-admission.md),
[E6](../05-iac-cicd-gitops/06-cicd-architecture.md), [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md) and
[K5](../11-system-design/05-supply-chain.md).

**Progress**

- [ ] I can name the attack points from a developer's commit to a running pod
- [ ] For each, I can name the control that stops it and an attack that control does not stop
- [ ] I can say what SLSA addresses and what it explicitly does not
- [ ] I know where in this handbook each control was measured

## Why this exists

Supply-chain security is usually taught tool by tool: a scanner here, a signature there. Interviews ask the joined-up
question: where can an attacker get in between a developer's laptop and production, and which control stops which
attack? SLSA's threat model gives a shared map. Its overview says the framework's primary focus is integrity, divided
into source and build integrity, with availability secondary. This chapter walks that map, attaches a control to each
point, says what each control leaves open, and points to where the handbook measured it.

## Mental model

```text
 A producer  -> B author/review -> C source repo -> D build inputs -> E build -> F publish -> G distribute
             -> H package selection -> I use          (plus: every dependency has its own A-H; availability)
 controls    B two-person review · C protected SCM · D/E hosted, hardened builds with provenance (SLSA Build) ·
             F/G signatures and provenance checked at admission · H pinning, allowlists · I runtime hardening
 rule        every control stops some attacks and not others; the chain is only as strong as its unverified link
```

## How it actually works

### The map (documentation)

SLSA's supply chain threats page lists these points, each with a real incident. The incidents are paraphrased below.

| Point | Threat (SLSA's example) | What SLSA says helps |
|---|---|---|
| A Producer | a malicious producer (fake anti-spyware) | not addressed directly; SLSA does not solve malicious closed-source producers |
| B Authoring and review | a contractor pushed a malicious commit | two-person review |
| C Source management | an attacker compromised a project's git server and injected commits | a better-protected source system |
| D External build parameters | software published that was not built from its claimed sources | provenance identifying the actual sources |
| E Build process | a compromised build platform injected malicious code in every build | higher Build levels: harder to forge provenance |
| F Artifact publication | leaked credentials used to upload a malicious artifact | provenance shows it was not built as expected |
| G Distribution channel | package mirrors that could serve malicious packages | as F |
| H Package selection | typosquatting | not addressed directly |
| I Usage | default credentials | not addressed |
| Dependencies | a malicious binary published without matching source | SLSA applied recursively to dependencies |
| Availability | a package removed from a repository | not addressed directly |

### Controls, what they stop, and what they do not (documentation, earlier measurements)

| Control | Stops | Does not stop | Measured in |
|---|---|---|---|
| Protected branches, required review | B: a single insider's unreviewed change | a reviewed malicious change; a compromised reviewer | (practice) |
| Untrusted input kept out of CI scripts | injection through PR titles or branch names into the build | a malicious dependency the build runs | E6: an injected title ran as code |
| SHA-pinned third-party actions | a moved tag swapping build steps | a malicious commit at the pinned SHA | E6 measured a moved tag |
| Ephemeral, isolated runners | one job reading the next job's secrets | a malicious step inside the same job | E7: a leftover process stole a deploy token |
| Short-lived OIDC credentials | long-lived key theft from CI | misuse during the job's lifetime | E6 (documentation) |
| SBOMs and scanning | known-vulnerable packages, if found under the right name | malicious code with no CVE; code in static binaries | F8; K5: one name missed an image |
| Keyless signing by digest | F/G: an image not built by CI, a replaced tag | a malicious build signed by CI itself | F8 |
| Provenance verified at admission | D/F/G: wrong source or builder | E: a compromised builder at low Build levels | F8; SLSA levels (K5) |
| Admission requiring digests | a denylisted image reintroduced by tag | anything not on the denylist | K5: tag bypass measured |
| Runtime hardening, Pod Security | I: privilege escalation from a compromised pod | logic flaws in the application | C20 |

The pattern: signatures prove *who built it*, provenance proves *how and from what*, scanning finds *known flaws*.
None proves the code is benign. That is why review, least privilege and runtime controls stay in the chain.

### Reading the chain as an attacker (practice)

Ask, for each link: what does the next link verify about this one? If the answer is "nothing", that link is where an
attacker goes. Examples: a cluster that verifies signatures but not the signer's identity; CI that signs whatever the
job produced; a registry that accepts pushes from developer laptops.

## Hands-on

There is no separate F1 lab; the controls are measured where they are taught:

```text
labs/06-supply-chain/run-e6.sh      script injection, SHA pins, build once and promote by digest      (E6)
labs/06-supply-chain/run-e7.sh      persistent against ephemeral runners, cache keys                  (E7)
labs/06-supply-chain                Checkov, Kyverno, Syft, Grype, Cosign, signed-image admission     (F8)
labs/21-system-design/run-k5.sh     SBOM search across names, digest denylist bypassed by tag         (K5)
```

Exercise: draw your organisation's path from commit to pod and mark, for each link, which of the controls above
verifies it. Circle the links nothing verifies.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| "We sign images" yet an attacker's image ran | Admission checked a signature, not the signer identity and source | Verify identity and repository |
| A malicious package passed every scan | No CVE yet | Review of new dependencies, pinning, provenance |
| Build secrets stolen | Shared persistent runners | Ephemeral runners, scoped OIDC |
| A denylisted image is running | Pods by tag | Require digests (K5) |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Everything verified at admission | Strong, centrally enforced | Rollout effort; break-glass needed |
| Scanning only | Easy start | Misses malicious code and unscanned names |
| Review-only | Catches insider changes | Does not cover dependencies or builds |
| SLSA Build L3 | Hard to forge provenance | Requires a hardened build platform |

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Signed means safe." | Signed means a known identity built it; a compromised build is signed too. |
| "SLSA covers the whole supply chain." | Its own overview says it does not address several threats (producer, typosquatting, usage). |
| "Scanners catch malicious packages." | They match known vulnerabilities; new malicious code has no CVE. |

## Interview section

### Say it out loud (about 60 seconds)

> I walk the chain from author to runtime: review, the source system, build inputs, the build, publication,
> distribution, package selection and use, and every dependency recursively. For each link I ask what the next link
> verifies. Review stops single insiders; protected CI stops injection and secret theft; hosted builds with provenance
> let a verifier check source and builder; signatures by digest checked at admission stop images that CI did not
> build; scanning finds known flaws. None proves code is benign, and SLSA's own overview lists threats it does not
> address, so I keep least privilege and runtime controls too.

### Fundamental

**Q1. Where can an attacker get into the software supply chain?** At every link: authoring, the source system, build
inputs, the build platform, publication, distribution, package selection and usage, recursively for dependencies
(SLSA's map). Name one example and one control for each.

### Senior

**Q2. What does image signing stop, and what does it not?** It stops images not built and signed by the expected
identity from being admitted, if admission checks the identity. It does not stop a malicious build signed by that
identity, a vulnerable dependency, or a denylisted image reintroduced by tag unless digests are required.

### Staff

**Q3. Design supply-chain controls for 40 clusters and 300 repositories.** Map threats to controls; enforce at
admission (signer identity, source repository, digests, provenance); harden CI (ephemeral runners, OIDC, pins);
inventory SBOMs; measure coverage; roll out audit-first; aim for SLSA Build L3 over time; keep runtime hardening.
See [K5](../11-system-design/05-supply-chain.md).

## One-screen cheat sheet

| | |
|---|---|
| SLSA map | A producer · B review · C source · D build inputs · E build · F publish · G distribute · H select · I use · deps |
| Proves | signature: who · provenance: how and from what · scan: known flaws · nothing: benign |
| Not addressed by SLSA | malicious producer, typosquatting, usage, availability (its own overview) |

## Self-check

1. Which three SLSA threat points does provenance help with most directly?
2. Name a control that stops script injection in CI and one attack it does not stop.

<details markdown="1"><summary>Answers</summary>

1. D (external build parameters), F (publication) and G (distribution): provenance shows the artefact was not built as
   expected from the expected source.
2. Passing untrusted text through environment variables; it does not stop a malicious dependency the build runs.

</details>

## Sources

- SLSA v1.2: Supply chain threats (overview, the A to I map, examples, what SLSA addresses).
  <https://slsa.dev/spec/v1.2/threats-overview>; Threats and mitigations. <https://slsa.dev/spec/v1.2/threats>
- Handbook: [F8](08-signed-image-admission.md), [E6](../05-iac-cicd-gitops/06-cicd-architecture.md),
  [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md), [K5](../11-system-design/05-supply-chain.md),
  [C20](../03-kubernetes/20-pod-security-secrets.md).
