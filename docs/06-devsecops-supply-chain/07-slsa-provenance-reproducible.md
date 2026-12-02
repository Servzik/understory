# F7 SLSA, in-toto, provenance and reproducible builds

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [F6](06-sigstore-in-depth.md) (bundles, certificates, identity pins);
[F8](08-signed-image-admission.md) section 5 (attestations and SLSA in brief); [E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md)
(runner isolation and cache poisoning, measured).

**Progress**

- [ ] I can read an in-toto statement and a SLSA v1 provenance predicate field by field
- [ ] I can say what provenance lets a verifier decide, and what it cannot prove
- [ ] I can say what SLSA Build L3 requires that L2 does not
- [ ] I can make a Go binary and a container image build reproducibly, and say what breaks it

## Why this exists

A signature says *who* signed; provenance says *how and from what* the artefact was built, so a
verifier can decide "this came from our repository, at this commit, by our release workflow, on a
hosted builder" before deploying it. Reproducible builds go one step further: anyone can rebuild the
source and get the same bytes, so the build platform need not be trusted blindly. This chapter reads a
real SLSA provenance attestation from npm, verifies it with Cosign, and measures what makes Go binaries
and container images reproducible. Lab: `labs/06-supply-chain/run-f7.sh`, 2026-12-02, two runs.

## Mental model

```text
 in-toto statement   _type · subject[name, digest] · predicateType · predicate     (inside a DSSE envelope, signed)
 SLSA provenance v1  buildDefinition: buildType · externalParameters (what the user chose: workflow, ref)
                                      internalParameters (platform facts) · resolvedDependencies (source + commit)
                     runDetails: builder.id (who ran it) · metadata.invocationId (which run)
 verifier decides    subject digest = artefact? · signed by expected identity? · source/ref/commit/builder as expected?
 Build levels        L1 provenance exists · L2 hosted platform, signed provenance · L3 isolated builds, provenance
                     the tenant cannot forge, signing secrets out of the build steps' reach
 reproducible        same source + same toolchain + no paths/times/randomness = same bytes = independent check
```

## How it actually works

### A real provenance, field by field (measured)

npm's registry publishes attestations for packages built with provenance. For `sigstore@5.0.1`
(`registry.npmjs.org/-/npm/v1/attestations/sigstore@5.0.1`) it returned two:

| Attestation | Signed with | Statement |
|---|---|---|
| npm publish attestation (`.../specs/publish/v0.1`) | the registry's key (bundle carries a key hint) | in-toto Statement v0.1 |
| SLSA provenance v1 (`https://slsa.dev/provenance/v1`) | **keyless**, Fulcio certificate | in-toto Statement v1 |

Both subjects were `pkg:npm/sigstore@5.0.1` with a SHA-512 digest **equal to the downloaded tarball's**.
The SLSA predicate:

| Field | Value |
|---|---|
| `buildType` | `https://slsa-framework.github.io/github-actions-buildtypes/workflow/v1` |
| `externalParameters.workflow` | `https://github.com/sigstore/sigstore-js`, `.github/workflows/release.yml`, `refs/heads/main` |
| `internalParameters.github.event_name` | `push` |
| `resolvedDependencies` | `git+https://github.com/sigstore/sigstore-js@refs/heads/main`, commit `4576519f...` |
| `runDetails.builder.id` | `https://github.com/actions/runner/github-hosted` |
| `runDetails.metadata.invocationId` | the Actions run URL, attempt 1 |

The certificate (valid 10 minutes, 2026-11-05 00:18:04 to 00:28:04 UTC) had the SAN
`https://github.com/sigstore/sigstore-js/.github/workflows/release.yml@refs/heads/main` and Fulcio
extensions carrying the same commit, ref, repository, trigger and run URL, from GitHub's OIDC token.

**Which claims can a verifier trust?** The provenance was generated during `npm publish --provenance`
inside the workflow (npm's docs), and the workflow's own identity signed it. Fields in the predicate are therefore as trustworthy as the steps
in that workflow. The certificate's extensions came from GitHub's token, outside the workflow's control.
That is exactly the difference SLSA draws between Build L2 and L3 (below), and why a careful verifier
pins certificate fields, not only predicate fields.

### Verifying it (measured)

`cosign verify-blob-attestation --bundle ... --type slsaprovenance1` against the tarball:

| Check | Result |
|---|---|
| Workflow identity and GitHub's issuer | `Verified OK` |
| Same, without `--type` | Failed: `invalid predicate type, expected custom` |
| A tampered tarball (one byte added) | Failed: `provided artifact digests do not match digests in statement` |
| Pin the commit from the provenance (`--certificate-github-workflow-sha`) | `Verified OK` |
| Pin a different commit | Failed |
| Expect a release tag (`...@refs/tags/v5.0.1`) | **Failed**: this release was published from a push to `main` |
| Repository and trigger pinned, any ref | `Verified OK` |

The tag result is a useful surprise: a policy written as "releases come from tags" would reject this
package. Know how each source actually publishes before writing the rule.

### What provenance lets a verifier decide, and what not (documentation and measured)

It lets a verifier decide: the artefact's digest matches; it was built from this repository, ref and
commit, by this workflow, on this kind of builder, in this run; and the record was signed by an
identity the verifier expects. npm's documentation is explicit about the limit: provenance does not
guarantee a package has no malicious code; it links the package to its source and build. It also does
not prove that every dependency fetched during the build was the intended one (`resolvedDependencies`
here lists only the source repository), that the reviewed code is the code at that commit, or, below
Build L3, that the build steps did not alter the predicate.

### Build L2 against Build L3 (documentation)

From SLSA v1.2's build requirements:

| Requirement | L1 | L2 | L3 |
|---|---|---|---|
| Provenance exists | yes | yes | yes |
| Hosted build platform | | yes | yes |
| Provenance **authentic**: signed by the platform, consumers can validate it | | yes | yes |
| Provenance **unforgeable**: every field generated or verified by the platform's control plane; signing secrets not reachable from user-defined build steps | | | yes |
| **Isolated** builds: no influence between builds that overlap in time, no persistence between builds, no cache poisoning (output identical with or without the cache) | | | yes |

E7 measured two of the failures L3 exists to prevent: a leftover process on a persistent runner reading
the next job's deploy token, and cache entries one job could poison for another. VERSIONS.md records
GitHub's own claim that its artifact attestations are Build L2 by default and need reusable workflows
for L3; in SLSA's terms, presumably because a separate reusable workflow keeps provenance generation
out of the caller's steps.

### Reproducible Go builds (measured)

The lab's Go service built in a `golang:1.27.4-alpine` container, `CGO_ENABLED=0`,
`-ldflags='-s -w'`, `-buildvcs=false`:

| Build | sha256 (prefix) |
|---|---|
| `/build/one`, `-trimpath` | `296585749e855be0` |
| `/build/one`, `-trimpath`, again | `296585749e855be0` |
| `/build/two`, `-trimpath` | `296585749e855be0` |
| `/build/one`, no `-trimpath` | `2241edb204d5b2bb` |
| `/build/two`, no `-trimpath` | `8921e38346de03b8` |

Without `-trimpath`, the build directory's path is compiled into the binary, so the same source built
in two directories gave two binaries. With it, all three matched. Other things that change bytes:
the Go version (it is recorded in the binary: `go version -m` printed `go1.27.4`), VCS stamping
(`-buildvcs`, disabled here), cgo and the C toolchain, and `-ldflags -X` values such as build times.

### Reproducible images (measured)

One binary copied onto `scratch`, built with BuildKit v0.34.2 (buildx v0.38.1) and exported as OCI:

| Build | Manifests the same? | Why |
|---|---|---|
| Twice, with the build cache | yes | the cache returned the first build's layer and config; **not reproducibility** |
| Twice, `--no-cache` | no | config `created` time and file timestamps in the layer differ |
| `--no-cache`, `SOURCE_DATE_EPOCH=1767225600` | no | `created` became 2026-01-01T00:00:00Z, but the layer still differed |
| `--no-cache`, `SOURCE_DATE_EPOCH` and exporter `rewrite-timestamp=true` | **yes** | file timestamps in the layer are clamped to the epoch too |

BuildKit's reproducibility documentation matches this: `SOURCE_DATE_EPOCH` sets the `created` fields,
and file timestamps inside the image need the exporter option `rewrite-timestamp=true` (BuildKit 0.13 and
later). It also describes `compatibility-version`, which pins digest-affecting image assembly so that a
BuildKit upgrade does not change digests. Two lessons: test reproducibility without the cache, or the
cache will hide the problem; and the date in an image can be fixed while the layer bytes still differ.

### Why reproducible builds are hard (practice, from the measurements)

Every input has to be pinned: base images by digest, toolchain versions, dependency versions and
hashes, build flags, environment (paths, locale, time zone), and anything that reads the clock or
random numbers. Each language and packager has its own leaks (archive timestamps and file order, embedded
paths, generated code). The reward is that two independent builders producing the same digest is a check
that does not depend on trusting either one, which is the strongest answer to a compromised build platform.

## Hands-on

```bash
bash labs/06-supply-chain/run-f7.sh     # about 2 minutes; Docker with buildx, internet
```

Exercises:

1. Find another npm package with provenance and write the narrowest Cosign policy that verifies it.
   Which fields did you pin from the certificate and which from the predicate?
2. Remove `-buildvcs=false`, build inside a Git checkout, and run `go version -m` on the result. What
   changes between a clean and a modified working tree?
3. Add a `RUN date > /built-at` step to the Dockerfile. Can `SOURCE_DATE_EPOCH` fix it?

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Provenance verifies for an unexpected build | Policy pins only the predicate, or only the repository | Pin certificate fields: workflow, ref, commit or trigger |
| Release policy rejects a legitimate package | It was published from a branch push, not a tag | Read real provenance before writing rules |
| "Our builds are reproducible" until the cache is cleared | Cache hits returned identical bytes | Test with `--no-cache` on two machines |
| Image digest changes on every build | Timestamps in config and layers | `SOURCE_DATE_EPOCH` plus `rewrite-timestamp=true` |
| Go binary differs between CI and laptop | Paths, Go version, VCS stamping | `-trimpath`, pinned toolchain, explicit `-buildvcs` |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Provenance generated in the workflow (L2) | Easy, works today | The workflow could write anything into the predicate |
| Platform-generated provenance (reusable workflow, L3) | Tenant cannot forge fields | Restructured pipelines, less flexibility |
| Reproducible builds | Independent verification, cache-safe | Pinning everything; ongoing effort per toolchain |
| Verify provenance at admission (F8) | Unbuilt or wrongly built artefacts never run | Policy per source; rollout effort |

## Production and senior notes

- **Write policies from real provenance.** Pull the attestation for a known-good release and pin what it
  actually contains (ref, workflow, builder).
- **Prefer certificate claims over predicate claims** until your builder is L3.
- **Treat reproducibility as a test:** a nightly job that rebuilds the last release without cache and
  compares digests catches regressions early.
- **Store provenance with the artefact** (referrers or the registry's attestation API) and verify it at
  deploy time, not only in CI.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Provenance proves the package is safe." | npm's docs say it does not; it links the package to its source and build. |
| "Signed provenance means the fields are true." | Below L3, the build steps that wrote it could have written anything. |
| "Two identical builds prove reproducibility." | Two cached builds were identical; without cache they were not (measured). |
| "`SOURCE_DATE_EPOCH` makes images reproducible." | It fixed the `created` date; the layer still differed until `rewrite-timestamp` (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> Provenance is an in-toto statement whose subject is the artefact's digest and whose SLSA predicate
> records the build: workflow, ref, source commit, builder and run. I read a real one for an npm
> package: the digest matched the tarball, and Cosign verified it with the workflow identity; a tampered
> tarball or a different commit failed, and so did a "must come from a tag" rule, because that release
> came from main. Provenance does not prove the code is benign, and below Build L3 the build steps could
> have written the predicate, so I pin certificate fields. L3 adds isolated builds and provenance the
> tenant cannot forge. Reproducible builds are the independent check: `-trimpath` made Go builds
> identical across directories, and images needed SOURCE_DATE_EPOCH plus rewrite-timestamp.

### Fundamental

**Q1. What is in an in-toto statement?** A type, one or more subjects (name and digest), a predicate
type and a predicate, wrapped in a signed DSSE envelope.

### Senior

**Q2. What does SLSA Build L3 require that L2 does not?** Isolated builds (no influence between
concurrent or successive builds, no cache poisoning) and unforgeable provenance: every field generated
or verified by the platform's control plane, with signing secrets out of reach of user steps.

**Q3. What does provenance not prove?** That the source is benign, that the reviewed code is what was
built, that dependencies fetched during the build were the intended ones, and below L3 that the fields
are true.

### Staff

**Q4. Roll out provenance verification for 300 repositories.** Generate provenance on hosted builders
(reusable workflows for L3 where possible); attach it to artefacts; write per-source policies from real
provenance pinning workflow, ref and repository; verify at admission in audit first; track coverage;
add nightly reproducibility checks for the most critical artefacts.

## One-screen cheat sheet

| | |
|---|---|
| Statement | `_type`, `subject[{name, digest}]`, `predicateType`, `predicate` in a DSSE envelope |
| SLSA v1 | `buildDefinition{buildType, externalParameters, internalParameters, resolvedDependencies}`, `runDetails{builder.id, metadata.invocationId}` |
| Verify | `cosign verify-blob-attestation --bundle B --type slsaprovenance1 --certificate-identity WF@REF --certificate-oidc-issuer https://token.actions.githubusercontent.com FILE` |
| Pins | `--certificate-github-workflow-sha`, `-repository`, `-trigger`, `-ref` |
| L2 vs L3 | hosted + signed vs isolated + unforgeable |
| Go | `-trimpath`, pinned Go, explicit `-buildvcs` |
| Images | `--build-arg SOURCE_DATE_EPOCH=...` and `--output type=oci,rewrite-timestamp=true`; test `--no-cache` |

## Self-check

1. Why did "must come from a release tag" reject a genuine package?
2. Two builds give the same image digest. Why is that not yet proof of reproducibility?
3. Which provenance claims would you trust from an L2 builder, and why?

<details markdown="1"><summary>Answers</summary>

1. The package was published by a workflow triggered by a push to `main`; the certificate's ref was
   `refs/heads/main`.
2. They may have come from the build cache. Rebuild without cache, ideally on a different machine.
3. The certificate's claims (identity, ref, commit, repository, trigger), which come from the platform's
   OIDC token; predicate fields were written by the workflow and are only as trustworthy as its steps.

</details>

## Sources

- SLSA v1.2: Build track basics. <https://slsa.dev/spec/v1.2/build-track-basics>; Build requirements
  (provenance, hosted, authentic, unforgeable, isolated). <https://slsa.dev/spec/v1.2/build-requirements>;
  Build provenance format. <https://slsa.dev/spec/v1.2/build-provenance>
- in-toto attestation framework: Statement v1. <https://github.com/in-toto/attestation/blob/main/spec/v1/statement.md>
- npm docs: Generating provenance statements. <https://docs.npmjs.com/generating-provenance-statements>
- BuildKit: Build reproducibility (SOURCE_DATE_EPOCH, rewrite-timestamp, compatibility-version).
  <https://github.com/moby/buildkit/blob/master/docs/build-repro.md>; Docker docs: Reproducible builds with
  GitHub Actions. <https://docs.docker.com/build/ci/github-actions/reproducible-builds/>
- reproducible-builds.org: SOURCE_DATE_EPOCH. <https://reproducible-builds.org/docs/source-date-epoch/>
- Go command documentation (`-trimpath`, `-buildvcs`). <https://pkg.go.dev/cmd/go>
- Handbook lab: `labs/06-supply-chain/run-f7.sh` (Cosign 3.1.4, Go 1.27.4, buildx 0.38.1 with BuildKit 0.34.2; 2026-12-02).
