# F6 Sigstore in depth: Fulcio, Rekor, Cosign, TUF

**Reading time:** 30 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [F8](08-signed-image-admission.md) section 4 (the keyless flow, what each component
contributes, why a short-lived certificate verifies later, Cosign v3 bundles and referrers).

**Progress**

- [ ] I can read a Fulcio certificate and say which identity it binds, for how long, and how it was logged
- [ ] I can explain why a ten-minute certificate verifies months later, with the timestamps to prove it
- [ ] I can say what Rekor proves, to whom, and check an inclusion and a consistency proof
- [ ] I can verify a bundle offline, and say what offline verification needs
- [ ] I can say what happens if Fulcio, Rekor or the OIDC provider is compromised

## Why this exists

F8 described keyless signing from the documentation and used Cosign with a key pair, because a lab
without an internet identity cannot obtain a Fulcio certificate. This chapter takes the other route:
it verifies **real keyless signatures** made by Sigstore's own release pipeline and takes them apart,
checking every claim it can by hand. Lab: `labs/06-supply-chain/run-f6.sh`, Cosign 3.1.4 (container
image pinned by digest) against `ghcr.io/sigstore/cosign/cosign:v3.1.4` and that release's checksums
file; 2026-12-02, runs 2 and 3 passed (run 1 stopped on a script bug in the last part).

## Mental model

```text
 sign:    OIDC token (who) -> Fulcio: 10-minute cert for an ephemeral key (+ SCT from Fulcio's CT log)
          -> sign digest -> Rekor: entry + signed checkpoint (+ RFC 3161 timestamp) -> bundle
 bundle:  signature or DSSE envelope · certificate (or key hint) · Rekor entry, inclusion proof, checkpoint · timestamps
 verify:  trusted root (from TUF) -> cert chains to Fulcio · identity and issuer match policy · signature
          matches artefact · Rekor proof checks against a signed checkpoint · log time inside cert validity
 monitor: Rekor consistency (log only grows) · Fulcio CT log (certificates issued to my identity)
```

## How it actually works

### Two signatures on one image (measured)

`cosign tree` showed two signature artefacts attached to Cosign's v3.1.4 image as OCI **referrers**
(Cosign v3's default, rather than `sha256-<digest>.sig` tags). Both were Sigstore bundles
(`application/vnd.dev.sigstore.bundle.v0.3+json`) with a DSSE envelope and a Rekor entry; one was signed
with a **key** (the bundle carries only a public-key hint), the other **keyless**, with a Fulcio
certificate. A publisher can sign with both, so verifiers using either method succeed.

### The certificate (measured)

| Field | Value in the keyless bundle |
|---|---|
| Issuer | `O=sigstore.dev, CN=sigstore-intermediate` |
| Validity | 18:09:29 to 18:19:29 UTC on 2026-10-20: **exactly ten minutes** |
| Subject | empty; the identity is in the SAN |
| SAN | `email:keyless@projectsigstore.iam.gserviceaccount.com` |
| Extended key usage | Code Signing |
| `1.3.6.1.4.1.57264.1.1` and `.1.8` | `https://accounts.google.com` (the OIDC issuer; Fulcio's OID reference calls these Issuer, deprecated, and Issuer V2) |
| `1.3.6.1.4.1.57264.1.24` | a numeric ID (Token Subject in Fulcio's reference) |
| CT precertificate SCT | present: Fulcio logged the certificate to its certificate-transparency log |

The release was signed from Google Cloud with a Google service account, not from a GitHub Actions
workflow. An identity is whatever the OIDC provider vouches for; a verifier has to know which one to
expect for each artefact.

### Why a ten-minute certificate verifies months later (measured)

The image signature was logged in Rekor at **18:09:30**, one second after the certificate's
`Not Before`. The checksums file's certificate was valid 18:00:54 to 18:10:54, and its Rekor entry's
`integratedTime` was **18:00:54**. Six weeks later, verification succeeded: the verifier does not ask
whether the certificate is valid now, but whether the signature was made, and logged, while it was.
The checksums bundle also carried `timestampVerificationData`, an RFC 3161 timestamp from Sigstore's
timestamp authority, which is the time source Rekor v2 relies on (F8).

### What verification checks (measured)

`cosign verify-blob --bundle` on the release checksums file:

| Case | Result |
|---|---|
| Right identity and issuer | `Verified OK` |
| One byte added to the file | Failed: `invalid signature when validating ASN.1 encoded signature` |
| Identity of a GitHub workflow | Failed: `no matching CertificateIdentity found ... expected SAN value` |
| Right identity, GitHub's issuer | Failed: `expected issuer value` |
| `--certificate-identity-regexp '.*'` and issuer `.*` | **`Verified OK`** |

The last line is the point. Without an identity policy, verification proves only that *someone* with
any OIDC account signed the artefact, which an attacker can do with a free account. Every admission
policy and CI check must pin the identity and the issuer (F8's `ImageValidatingPolicy` does).

### What Rekor proves, checked by hand (measured)

The checksums bundle carries a `hashedrekord` entry, an **inclusion proof** (index in the log shard
3,219,365,435 of a tree of 3,219,365,478 entries, with 24 sibling hashes) and a **checkpoint**, a note
signed by Rekor stating the tree size and root. `f6/rekor_proof.py` checks it without Cosign:

1. Leaf hash = SHA-256(`0x00` ‖ entry), interior nodes = SHA-256(`0x01` ‖ left ‖ right) (RFC 9162).
   Walking the 24 sibling hashes reproduced the proof's root, `d67ff4c1...`. **Flipping one bit in the
   entry produced a different root** (`f7d13bf9...`).
2. The checkpoint's size and root equal the proof's.
3. `openssl dgst -sha256 -verify` with Rekor's public key from the trusted root: `Verified OK`.
   **The same signature over the checkpoint with one byte added: `Verification failure`.**

So Rekor proves to anyone holding its public key that *this entry is in a log whose state Rekor
signed*. That alone does not prove Rekor shows everyone the same log. That is the job of
**consistency proofs**: `f6/rekor_consistency.py` fetched today's tree head (4,088,886,338 entries,
869,520,860 more than at signing) and a consistency proof of 32 hashes, recomputed both roots, and
confirmed the old tree is a prefix of the new one. With one bit of the old root changed, the check
failed. Monitors do this continuously; if Rekor ever served a forked log, a consistency proof between
two signed tree heads would fail. (The proof's own `rootHash` field was the root when the proof was
generated, by which time the log had grown; compare against a tree head you fetched yourself.)

### The trust root and offline verification (measured)

Cosign fetched Sigstore's trust root through TUF on first use and cached the TUF metadata
(`root.json`, `timestamp.json`, `snapshot.json`, `targets.json`) and the target `trusted_root.json`:

| Component | Entries in `trusted_root.json` |
|---|---|
| Fulcio CAs | 2: one valid 2021-03-07 to 2022-12-31, the current one from 2022-04-13 |
| Rekor logs | 2: `rekor.sigstore.dev` (ECDSA P-256 key) and `log2025-1.rekor.sigstore.dev` (Ed25519) |
| CT logs | 2: a 2021-2022 test log and the 2022 log |
| Timestamp authorities | 1: `timestamp.sigstore.dev` |

Offline, results depended on how the root was supplied:

| `--network none` and | Result |
|---|---|
| The TUF cache from the online run | **Failed**: the TUF client tried to fetch `15.root.json` (checking for a newer root, as TUF requires) |
| `--trusted-root trusted_root.json` | `Verified OK` |

Air-gapped verification therefore means distributing `trusted_root.json` (or a TUF mirror) through
your own channel and refreshing it when Sigstore rotates keys; the bundle already carries everything
else (certificate, Rekor proof, checkpoint, timestamps).

### When something is compromised (documentation)

Sigstore's security model and threat model pages say:

| Compromised | Effect | What limits it |
|---|---|---|
| An OIDC account or provider | Fulcio issues certificates for that identity; signatures verify | Certificates go to Fulcio's CT log and signatures to Rekor; the identity's owner must **monitor** them (Fulcio does not) |
| Fulcio | Certificates for any identity | CT log makes mis-issuance detectable; the trust root can rotate the CA |
| Rekor | False entries or a forked log | Signed tree heads and consistency checks by monitors; timestamps can be cross-checked with a TSA |
| The trust root | Everything | A TUF root established in a public ceremony and held by five keyholders from different organisations |

None of this makes the signed software benign; it makes signing attributable and its misuse
detectable, provided someone watches.

## Hands-on

```bash
bash labs/06-supply-chain/run-f6.sh     # about 1.5 minutes; Docker and internet
```

Exercises:

1. Look at the image's **key-based** bundle: it carries only a key hint. What would you have to obtain,
   and from whom, to verify it with `--key`? What changes in what you have to trust?
2. Change the consistency check to use the tree head from the image bundle instead. Does it still pass?
3. Rotate: delete `out/f6/trusted_root.json`, run the offline verification, and read the error.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Any image verifies | Identity regexp `.*` or no identity policy | Pin identity and issuer per artefact |
| Verification fails for a correctly signed artefact | Wrong expected identity (for example a workflow, when a service account signed) | Read the certificate's SAN and issuer, then fix the policy |
| Offline verification fails with TUF errors | TUF refresh needs the network | Ship `trusted_root.json` and use `--trusted-root` |
| Rekor proof does not match | Comparing with a root fetched at a different size | Compare with the signed checkpoint or a tree head you fetched |
| Verification works today, fails after a Sigstore key rotation | Stale distributed trust root | Refresh the distributed trust root on a schedule |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Keyless (Fulcio) | No key to steal; identity bound to CI | Depends on OIDC provider and public Sigstore; monitoring needed |
| Key-based (KMS) | Works without public services | Key management, rotation, theft risk |
| Both on one artefact | Verifiers choose | Two trust paths to maintain |
| Private Sigstore deployment | Data stays inside | Operating Fulcio, Rekor, CT log, TSA and a TUF root yourself |

## Production and senior notes

- **Policy is the security.** Cryptography proved "someone with an OIDC account"; the identity pin
  made it "our release pipeline".
- **Monitor your identities** in Rekor and the CT log, and alert on signatures you did not make.
- **Plan for offline and rotation:** mirror the trust root, test verification without network in CI.
- **Store bundles with artefacts.** A bundle verifies months later without calling any service except
  for the trust root.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Verified means our pipeline signed it." | With identity `.*` any Sigstore identity verified (measured). |
| "The certificate expired, so the signature is invalid." | Validity is checked at the logged signing time (measured: logged within one second of issuance). |
| "Rekor stops bad signatures." | It records them so they can be found; monitoring is the control. |
| "Offline verification just works with a cache." | The TUF cache alone failed offline; an explicit trusted root worked (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> Keyless signing swaps a long-lived key for an identity. The signer gets an OIDC token, Fulcio issues
> a ten-minute certificate for an ephemeral key, the signature goes into Rekor, and a bundle stores
> certificate, signature, inclusion proof, signed checkpoint and timestamps. In a lab I verified
> Sigstore's own release: the certificate lived ten minutes and the Rekor entry was within it, which is
> why it still verifies. I recomputed the Merkle root by hand and checked Rekor's checkpoint signature;
> one flipped bit broke both. The weak point is policy: with identity `.*` anything verifies. And
> offline verification needs the trusted root shipped explicitly, because TUF checks for newer roots.

### Fundamental

**Q1. What does Fulcio do?** Issues a short-lived certificate binding an ephemeral public key to the
identity in an OIDC token, and logs it to a CT log.

### Senior

**Q2. Why does a ten-minute certificate verify months later?** Verification checks that the signature
was made inside the certificate's validity, using a trusted time: Rekor's integrated time or an RFC 3161
timestamp. In the lab the log time was within a second of issuance.

**Q3. What does Rekor prove and to whom?** To anyone with Rekor's public key: that the entry is in a
log whose signed state includes it (inclusion proof plus checkpoint). Consistency proofs let monitors
check the log only grows, so a hidden entry or a forked log is detectable.

### Staff

**Q4. Your OIDC provider was compromised for a day. What do you do?** Find certificates issued to your
identities in the CT log and signatures in Rekor during the window; revoke trust in artefacts signed
then (admission policy denying those digests or a time window); rotate the provider credentials;
re-sign from a clean pipeline; and make identity monitoring permanent.

## One-screen cheat sheet

| | |
|---|---|
| Verify image | `cosign verify IMG --certificate-identity ID --certificate-oidc-issuer ISS` |
| Verify blob | `cosign verify-blob FILE --bundle FILE.sigstore.json --certificate-identity ... --certificate-oidc-issuer ...` |
| Offline | `--trusted-root trusted_root.json` (TUF cache alone failed) |
| Inspect | `cosign tree IMG`; `cosign download signature IMG`; `openssl x509 -inform der -text` |
| Certificate | 10 minutes; SAN = identity; OID `57264.1.8` = issuer; SCT = logged to CT |
| Rekor | leaf SHA-256(0x00‖entry); node SHA-256(0x01‖l‖r); checkpoint signed by Rekor key |
| Danger | `--certificate-identity-regexp '.*'` verifies anyone |

## Self-check

1. What two values must a verifier pin, and what happens if it does not?
2. How do you check, without Cosign, that a bundle's Rekor entry is really in the log?
3. Why did offline verification fail with a full TUF cache?

<details markdown="1"><summary>Answers</summary>

1. The certificate identity (SAN) and the OIDC issuer. Without them any Sigstore-signed artefact
   verifies (measured with `.*`).
2. Recompute the Merkle root from the entry and the inclusion proof's hashes, compare it with the
   checkpoint, and verify the checkpoint signature with Rekor's key from the trusted root.
3. The TUF client checks for a newer root version before trusting cached metadata, and that needs the
   network. Supply `trusted_root.json` explicitly.

</details>

## Sources

- Sigstore docs: Security model. <https://docs.sigstore.dev/about/security/>; Threat model.
  <https://docs.sigstore.dev/about/threat-model/>; Rekor overview. <https://docs.sigstore.dev/logging/overview/>;
  Verifying signatures. <https://docs.sigstore.dev/cosign/verifying/verify/>; Bundle format.
  <https://docs.sigstore.dev/about/bundle/>
- Fulcio: certificate extension OIDs. <https://github.com/sigstore/fulcio/blob/main/docs/oid-info.md>
- RFC 9162, Certificate Transparency 2.0 (Merkle inclusion and consistency proofs). <https://www.rfc-editor.org/rfc/rfc9162>
- Handbook: [F8](08-signed-image-admission.md) sections 4 and 6.
- Handbook lab: `labs/06-supply-chain/run-f6.sh` (Cosign 3.1.4; 2026-12-02).
