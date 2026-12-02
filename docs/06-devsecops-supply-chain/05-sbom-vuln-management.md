# F5 SBOMs and vulnerability management: Syft, Grype, Trivy, VEX

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [F8](08-signed-image-admission.md) section 3 (what an SBOM is, SPDX and CycloneDX,
how Grype matches, EPSS and risk, a first gate, OpenVEX with Grype).

**Progress**

- [ ] I can say what an SBOM lists and give two concrete things it missed in a lab
- [ ] I can explain, with examples, why two scanners report different findings for one image
- [ ] I know why an SBOM from one tool can scan badly in another
- [ ] I can write a scanning gate that a team will not switch off
- [ ] I can write a VEX statement that two scanners both honour

## Why this exists

F8 used Syft and Grype as one link in a chain. Interviews push further: *what does an SBOM not tell
you, why do two scanners disagree, and how do you set a policy that does not block every build?*
This chapter answers with measurements on three images, two of them built for the purpose: an old
Python base with `requests` 2.19.1 installed by pip, and the same code copied in without its packaging
metadata. Lab: `labs/06-supply-chain/run-f5.sh`; Syft 1.55.0, Grype 0.121.3 (database built
2026-12-01), Trivy 0.76.2 pinned by digest; 2026-12-02, two runs with the same results.

## Mental model

```text
 image -> cataloguer (Syft, or Trivy's own) -> packages with identities (purl, CPE, source package)
       -> matcher (Grype or Trivy) + vulnerability data (distro trackers, language advisories, NVD)
       -> findings -> filters (fixed only, severity, VEX, ignore rules) -> gate (exit code)
 every arrow loses or adds something:
   cataloguer   only sees what left metadata behind (package DBs, dist-info, Go/Rust build info, known binaries)
   identity     the purl qualifiers decide which data a matcher can use
   matcher      which sources it trusts, whose severity it reports, whether it matches binaries by CPE
   VEX          applies only when its identifiers equal the scanner's identifiers
```

## How it actually works

### What the SBOM saw, and what it did not (measured)

| Image | Syft packages | Python packages listed | `requests` findings (Grype / Trivy) |
|---|---|---|---|
| `f5-pip`: `pip install requests==2.19.1` | 116 (93 deb, 15 binary, 8 python) | certifi, chardet, idna, pip, requests, setuptools, urllib3, wheel | 5 / 5 |
| `f5-vendored`: same install with `--target`, `*.dist-info` deleted | 111 (93 deb, 15 binary, 3 python) | pip, setuptools, wheel | **0 / 0** |

In both images `python -c "import requests"` printed `2.19.1`: the code was there and ran. With its
`dist-info` metadata gone, neither Syft nor Trivy listed it, so five `requests` CVEs and twelve
`urllib3` CVEs disappeared from both scanners' reports. This is the general rule from F8 made concrete:
**an SBOM lists what left metadata behind**, not what is in the image. Vendored code, copied
binaries and hand-built libraries need their own inventory, or a build that records them.

The same SBOM in three formats from one Syft run:

| Format | What it held for `f5-pip` |
|---|---|
| Syft JSON | 116 packages |
| CycloneDX 1.7 | 101 libraries, 15 applications, 1 operating system, plus 377 file components |
| SPDX 2.3 | 117 packages (the 116 plus the image itself) and 1,158 file entries |

Each package carried a purl (`pkg:pypi/requests@2.19.1`) and a CPE
(`cpe:2.3:a:python:requests:2.19.1:...`). The purl is what precise matching uses; the CPE is the NVD's
naming scheme and a common source of loose matches.

### Two scanners, one image (measured)

Counting unique (vulnerability, package) pairs:

| Image | Grype | Trivy | Both | Only Grype | Only Trivy | Same pair, different severity |
|---|---|---|---|---|---|---|
| `f5-pip` (Debian 10.6, Python 3.9.0) | 505 | 296 | 286 | 219 | 10 | 24 |
| `f5-vendored` | 486 | 277 | 267 | 219 | 10 | 24 |
| `alpine:3.14.0` (end of life) | 144 | 48 | 48 | 96 | 0 | 0 |

Where the differences came from, from the scanners' own match details:

1. **Binaries outside a package manager.** The official Python image builds Python from source.
   Syft identified the `python` 3.9.0 and `openssl` 1.1.1d binaries, and Grype matched them against
   NVD by CPE: 142 of Grype's extra matches. Trivy's documentation says it does not support
   self-compiled packages or binaries, only vendor packages. Neither answer is wrong: one gives more
   coverage with more noise, the other fewer findings from more precise data.
2. **NVD CPE matches on distro packages.** On the Alpine image, all 96 Grype-only pairs were OpenSSL
   and BusyBox findings matched through NVD CPEs, with fix state `unknown`. Trivy reported exactly the
   48 findings with a fix, the ones in Alpine's own advisory data.
3. **Debian packages matched through their source package.** Grype also had 67 matches labelled
   `exact-indirect-match` and 11 `exact-direct-match` on Debian packages that Trivy did not report,
   both from Debian data. The lab did not establish why; treat it as unexplained.
4. **Whose severity.** For `CVE-2019-19923` in `libsqlite3-0`, Grype reported `Negligible` from
   Debian's data; Trivy reported `HIGH` with `SeveritySource: nvd`, its JSON listing ratings from NVD,
   Oracle, Photon, Red Hat and Ubuntu but not Debian. Trivy's docs say it prefers the vendor's severity
   and falls back to others when the vendor has none. Twenty-four pairs differed this way.

So "why do two scanners disagree?" has concrete answers: which artefacts they catalogue, which data
sources they trust for which package type, whether they fall back to CPE matching, and whose severity
they report. The overlap was close to complete for packages both tools understood: `requests` and
`urllib3` had identical CVE lists in both.

### One scanner, two SBOMs (measured)

Grype was given two CycloneDX SBOMs of `f5-pip`, one written by Syft and one by Trivy:

| SBOM written by | Grype matches | Debian packages matched | `libssl1.1` purl |
|---|---|---|---|
| Syft | 535 | 59 | `pkg:deb/debian/libssl1.1@1.1.1d-0%2Bdeb10u3?arch=amd64&distro=debian-10.6&upstream=openssl` |
| Trivy | **82** | **11** | the same, without `upstream=openssl` |

Debian publishes fixes per *source* package (`openssl`), not per binary package (`libssl1.1`). Syft's
purl carries the source name in the `upstream` qualifier; Trivy keeps it in its own property
(`aquasecurity:trivy:SrcName`), which Grype did not use. Both SBOMs were valid CycloneDX, and one
scanned at a sixth of the other. **SBOM interchange is lossy:** when you consume a supplier's SBOM,
check what your scanner can do with it, or rescan the artefact yourself.

### Gates teams keep (measured and practice)

On `f5-pip`:

| Filter | Grype | Trivy |
|---|---|---|
| All findings | 535 matches | 296 |
| With a fix available | 370 | 224 |
| Critical | 38 | 26 |
| Critical with a fix | 36 | 24 |
| Gate exit code, critical with a fix | `--fail-on critical --only-fixed`: 2 | `--severity CRITICAL --ignore-unfixed --exit-code 1`: 1 |

Even the narrowest common gate failed this image, which is the honest result for a five-year-old
base: the remedy is a rebuild on a current base image, not a tuned threshold. Gates that survive
contact with teams (practice, building on F8):

- **Fail on new findings** relative to what is deployed, and track the existing ones as debt with an
  owner and a date.
- **Fail on critical, fixable, or known-exploited** findings only; send the rest to dashboards.
- **Pick one scanner for the gate** and keep its version and database fresh (Grype refused to run
  with a database older than 5 days until `grype db update`, measured); disagreements between
  scanners are expected and are not a reason to fail a build.
- **Rebuild on a schedule.** New CVEs arrive for unchanged images every day.
- **Suppress with VEX**, signed and reviewed, not with scanner-specific ignore files nobody reads.

### VEX that both scanners honour (measured)

The F8 statement says `CVE-2021-3711` does not affect `alpine:3.14.0`'s OpenSSL packages. Grype
honoured it when the product was the image's repository digest and the scan was of the registry image
(F8). Under Trivy:

| VEX product and package identifiers | Trivy scan of | `CVE-2021-3711` rows |
|---|---|---|
| F8 file: repository-digest product, Syft package purls | registry | 2 (not applied) |
| `pkg:oci/alpine@sha256:...` product, Syft package purls (`distro=alpine-3.14.0`) | registry | 2 (not applied) |
| `pkg:oci` product, Trivy package purls (`distro=3.14.0`) | saved tar | 2 (not applied) |
| `pkg:oci` product, Trivy package purls | registry | **0 (applied)** |
| One file listing both product forms and both purl forms | registry | **0**; Grype: 0 reported, 2 ignored |

Trivy's documentation says it needs purls as identifiers and applies a statement when they match the
purls it found. The two tools write the same Alpine package differently (`distro=3.14.0` against
`distro=alpine-3.14.0`), and Trivy did not apply the statement to a scan of a saved tar, where it had
no repository digest. A VEX document meant for more than one scanner must list each tool's identifiers,
and every statement needs a test that shows the finding actually disappearing.

## Hands-on

```bash
bash labs/06-supply-chain/run-f5.sh     # about 6 minutes; Docker, syft and grype on PATH
```

The script builds the two images, writes the SBOMs, scans everything with both tools, compares them
(`f5/compare.py`), scans both SBOMs with Grype, prints the gate counts and runs the VEX matrix. It
asserts relations (the vendored code is missing, Trivy's SBOM scans worse, which VEX forms apply), not
counts, because the databases change daily.

Exercises:

1. Put the deleted `dist-info` back for `requests` only and rescan. Which tools find it again?
2. Use `syft --select-catalogers` to turn off the binary cataloguer and rescan `f5-pip` with Grype.
   How many of the 219 Grype-only pairs remain?
3. Write a VEX statement for one `urllib3` CVE in `f5-pip` and make both scanners apply it.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Known-vulnerable library not reported | Vendored or copied without metadata | Inventory vendored code; record it at build time; ban unmanaged copies |
| Supplier SBOM shows few vulnerabilities | Identifiers your scanner cannot use (missing `upstream`, distro) | Rescan the artefact; check purl qualifiers |
| Two dashboards, two numbers | Different scanners, data and severities | One scanner for gating; explain the other as advisory |
| VEX statement has no effect | Product or package purl not in the scanner's form; scanning a tar | Match the scanner's identifiers; scan the registry image; test each statement |
| Scanner gate blocks everything | Old base image; gate on all severities | Rebuild on a current base; gate on new, critical, fixable or KEV |
| Scanner refuses to run | Stale database | Update the database in CI; cache it with a freshness check |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Grype with Syft SBOMs | Binary detection, source-package matching, EPSS and risk | More findings, more CPE noise |
| Trivy | Vendor data first, fewer false positives on OS packages | Did not report self-compiled binaries |
| Scan the SBOM, not the image | Fast rescans when new CVEs appear | Only as good as the SBOM and its identifiers |
| Two scanners | Wider coverage | Two sets of numbers, two suppression formats |

## Production and senior notes

- **Generate the SBOM at build time, attach it as a signed attestation (F8), and rescan it daily.**
  Store it with the artefact digest so an incident can answer "where do we run version X?" in minutes
  (K5).
- **Measure coverage, not only findings:** count packages per image type; a sudden drop means a
  cataloguer stopped seeing something.
- **Own the identifiers.** Purl qualifiers decide matching and VEX; standardise on one producer.
- **Severity is a claim with a source.** Record which source your gate uses.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The SBOM lists everything in the image." | It lists what left metadata; vendored `requests` vanished (measured). |
| "Any CycloneDX SBOM scans the same." | Grype found 535 matches on Syft's and 82 on Trivy's SBOM of one image (measured). |
| "If scanners disagree, one is wrong." | They catalogue different things and trust different data and severities. |
| "VEX is a standard, so it works everywhere." | The same statement applied in one scanner and not the other until both identifier forms were listed (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> An SBOM lists what left metadata: in a lab, `requests` installed by pip was listed with five CVEs,
> and the same code vendored without its dist-info was invisible to Syft, Grype and Trivy. Scanners
> disagree for concrete reasons: Grype matched self-compiled Python and OpenSSL binaries against NVD by
> CPE and Trivy does not support those; Trivy reported vendor-fixed Alpine findings only; severities
> came from Debian in one and NVD in the other. Even SBOMs interchange badly: Grype found a sixth as many
> matches on Trivy's SBOM because the source-package qualifier was missing. So I gate with one scanner
> on new or critical fixable findings, rebuild on schedule, and suppress with signed VEX tested in each
> scanner I run.

### Fundamental

**Q1. What does an SBOM tell you, and what not?** Components with identities and versions, as found
from package databases, language metadata and build information. Not vendored or copied code without
metadata, not reachability, not runtime behaviour, and not whether the SBOM is honest unless signed.

**Q2. What is VEX?** A statement that a product is or is not affected by a vulnerability, with a status
and a justification, which scanners can use to suppress findings.

### Senior

**Q3. Why do Grype and Trivy give different results for one image?** Different cataloguers (binaries),
different data sources and fallbacks (NVD CPE matching), different severity sources, different handling
of unfixed findings. Show the match type before calling either a false positive.

**Q4. How do you set a scanning policy that does not block every build?** Gate on new findings or on
critical fixable or KEV findings; everything else to dashboards with owners; rebuild bases on a
schedule; one scanner for the gate; signed VEX for decisions.

### Staff

**Q5. Your company receives SBOMs from 200 suppliers. What do you do with them?** Ingest and index
them by artefact digest; check identifier quality (purl qualifiers, distro, source packages) and
rescan artefacts where quality is poor; match continuously against new advisories; require VEX in a
format your scanners honour, with tests; track coverage per supplier; feed incidents (K5's "where do we
run X") from the same index.

## One-screen cheat sheet

| | |
|---|---|
| SBOM | `syft IMG -o cyclonedx-json=f.cdx.json -o spdx-json=f.spdx.json` |
| Scan | `grype IMG` or `grype sbom:f.cdx.json`; `trivy image IMG` |
| Fresh DB | `grype db update` (Grype refused a 2-week-old database) |
| Narrow gates | `grype --fail-on critical --only-fixed`; `trivy --severity CRITICAL --ignore-unfixed --exit-code 1` |
| Blind spot | code without metadata (vendored, copied, self-built) |
| Disagreement | binaries by CPE; NVD fallbacks; vendor vs NVD severity |
| SBOM interchange | Grype needs `upstream=` on Debian purls (Trivy's SBOM lacked it) |
| VEX | Trivy: `pkg:oci` product, Trivy purls, registry scan; Grype: repository digest product, Syft purls |

## Self-check

1. A scanner reports nothing for a library you know is vulnerable. Name two causes.
2. Why can the same CVE be "Negligible" in one report and "HIGH" in another?
3. Your VEX file works in Grype but not Trivy. What do you check?

<details markdown="1"><summary>Answers</summary>

1. The library has no packaging metadata (vendored or copied), so the SBOM does not list it; or the
   scanner cannot use the identifiers it was given (an SBOM from another tool without the qualifiers it
   needs).
2. The tools took severity from different sources: Grype from Debian's tracker, Trivy from NVD when
   the distribution gave none.
3. The product must be a `pkg:oci` purl, the package purls must be in Trivy's form (`distro=3.14.0`
   for Alpine), and the scan must be of the registry image, not a saved tar.

</details>

## Sources

- Trivy docs: Vulnerability scanning (data sources, vendor severity, unsupported self-compiled
  binaries). <https://trivy.dev/latest/docs/scanner/vulnerability/>; VEX files (purls, OpenVEX
  subcomponents). <https://trivy.dev/latest/docs/supply-chain/vex/file/>; SBOM.
  <https://trivy.dev/latest/docs/supply-chain/sbom/>
- Grype README (matching, VEX, database). <https://github.com/anchore/grype>
- Syft README (catalogers, output formats). <https://github.com/anchore/syft>
- OpenVEX specification. <https://github.com/openvex/spec>
- Handbook: [F8](08-signed-image-admission.md) section 3, [K5](../11-system-design/05-supply-chain.md).
- Handbook lab: `labs/06-supply-chain/run-f5.sh` (Syft 1.55.0, Grype 0.121.3, Trivy 0.76.2; 2026-12-02).
