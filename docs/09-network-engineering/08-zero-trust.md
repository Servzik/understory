# I8 Zero trust networking

**Reading time:** 30 minutes · **Priority:** P2 · **Last verified:** 2026-12-06
**Prerequisites:** [A13](../01-foundations/13-tls-pki.md) (TLS and PKI), [C16](../03-kubernetes/16-service-mesh.md)
(mesh mTLS), [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md) (policy as code).

**Progress**

- [ ] I can say what zero trust changes compared with a trusted internal network
- [ ] I can explain workload and user identity, mTLS and short-lived credentials
- [ ] I can say where policy decisions are made and enforced
- [ ] I can describe a realistic migration off a VPN

## Why this exists

The traditional model trusts a network: inside the firewall or on the VPN, you are trusted. One compromised laptop or
pod then reaches everything. Zero trust (NIST SP 800-207) removes the network as a credential: every request is
authenticated and authorised on identity and context. Interviewers ask "What does zero trust change in practice?" and
"Where does the policy decision live?" This chapter answers with a service that has two front doors, one trusting the
network and one deciding per request on the caller's certificate identity. Lab: `labs/25-network-fabric/run-i8.sh`,
runs 1 and 2 on 2026-12-06, 8/8 checks each.

## Mental model

```text
 network trust:  [ inside = trusted ]  firewall  [ outside ]      reachability is authorisation
 zero trust:     subject (user/device or workload) ──► enforcement point (proxy, sidecar, app) ──► resource
                                                          │ asks
                                                   decision point (policy: who, what, device state, context)
                 identity: short-lived credentials from an identity provider or a workload CA
                 every request authenticated, authorised, logged
```

## How it actually works

### Identity for workloads and users (documentation)

**Workloads** get cryptographic identities: X.509 certificates whose URI SAN names the workload (SPIFFE IDs such as
`spiffe://example.org/ns/shop/sa/frontend`), issued automatically by a workload CA (SPIRE, a service mesh, a cloud's
workload identity) and rotated every hour or less. Services authenticate each other with mutual TLS. **Users** get
identities from an identity provider (SSO with phishing-resistant MFA), and **devices** report posture (managed,
patched, disk encrypted) that becomes part of each decision. An identity-aware proxy (BeyondCorp-style access proxy)
puts internal web applications on the internet behind that check instead of behind a VPN.

### Policy: decision and enforcement (documentation)

NIST SP 800-207 separates the **policy decision point** (PDP: evaluates who, what, device state and context) from the
**policy enforcement point** (PEP: the proxy, sidecar, gateway or library that allows or blocks the request). The
decision lives in one place, written as code (OPA, Cedar, mesh authorization policies) and reviewed like code; the
enforcement sits as close to the resource as possible, so nothing reaches the resource without passing it. In the lab
the PEP and PDP are the same small server; in a mesh the sidecar enforces and the control plane distributes policy.

### Measured: two doors to the same data

The server offered `/orders` on port 8080 (plain HTTP, the network is the credential) and on port 8443 (mutual TLS
with a private CA; `/health` for any authenticated workload, `/orders` only for `spiffe://lab.test/frontend`):

| Caller | Port 8080 (network trust) | Port 8443 (identity) |
|---|---|---|
| Intruder on the same network, no certificate | 200: read the orders | refused during the TLS handshake |
| Intruder with a certificate from its own CA claiming the frontend identity | | refused during the TLS handshake |
| Batch workload (valid certificate, `.../batch`) | | `/health` 200, `/orders` 403 |
| Frontend workload (`.../frontend`) | | 200 |
| Intruder holding a copy of the frontend's key and certificate | | 200 |
| Frontend with a 90-second certificate, while valid / after expiry | | 200 / refused during the handshake |

Both runs gave the same results (measured). What they show:

- **Reachability stopped being authorisation.** The same intruder that read the orders over the trusted network got
  nothing from the identity door.
- **Authentication is not authorisation.** Batch proved who it was and was still denied `/orders`: decisions are per
  identity and per resource.
- **Identity is only as safe as its key.** A stolen key and certificate worked from anywhere. That is why workload
  certificates live for minutes to hours: the 90-second certificate stopped working by itself when it expired, with
  no revocation list. Device posture and context (where the request comes from, how unusual it is) limit stolen
  credentials further.
- **Logs need both layers.** The application logged every request that reached it, with identity and decision, but
  the three requests refused during the TLS handshake left no line there; the TLS terminator must log those.

### Replacing the VPN (documentation)

A typical migration: inventory applications and who uses them; put web applications behind an identity-aware proxy
with SSO and device checks; move service-to-service traffic to mTLS with workload identities (often via a mesh);
segment what remains (I9) and keep a small, well-monitored VPN for the few protocols that cannot be proxied; then
remove broad network access. Expect the work to be identity and inventory, not network engineering.

## Hands-on

```bash
bash labs/25-network-fabric/run-i8.sh     # Docker; about 3 minutes
```

Exercises:

1. Add a `/admin` path that requires the frontend identity and a header set by a "device posture" check. Where would
   that header come from in production, and why must clients not be able to set it?
2. Shorten the frontend certificate to 30 s and rotate it every 20 s in a loop. What does the client need?
3. Move the policy from the Python dictionary into OPA (F2) and call it from the server.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| Lateral movement after one compromise | Network trust (measured: intruder read data over 8080) | Identity on every request |
| Stolen credentials keep working | Long-lived certificates or tokens | Short lifetimes (measured: 90 s expiry); binding to device |
| Outage when certificates expire | Rotation not automated | Workload CA with automatic renewal; alarms on expiry |
| Denied requests invisible | Rejected at TLS, not logged by the app (measured) | Log at the enforcement point and the TLS layer |
| Policy drift between services | Decisions coded in each service | Central decision point, policy as code |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| VPN and trusted network | Simple, works for any protocol | Broad access, lateral movement |
| Identity-aware proxy for users | Per-app access, device checks, no VPN | Web and proxied protocols first |
| mTLS with workload identity | Strong service authentication | CA, rotation, debugging TLS |
| Service mesh | Transparent mTLS and policy | Operational complexity (C16) |
| Microsegmentation by network rules | Works for legacy | Rules on addresses, not identities (I9) |

## Production and senior notes

- **Start with identity and inventory:** who and what should talk to what.
- **Short-lived, automatically rotated credentials** everywhere; alert on expiry and rotation failures.
- **Decision in one place, enforcement close to the resource**, policy as code with review and tests.
- **Log decisions with identity**, including TLS-level rejections, and feed them to detection.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Zero trust is a product." | It is an architecture: identity, policy and enforcement on every request. |
| "mTLS means authorised." | Batch had valid mTLS and was denied /orders (measured). |
| "Certificates make stolen access impossible." | A stolen key worked from the intruder (measured); short lifetimes limit it. |
| "The VPN can go on day one." | Legacy protocols and inventory take most of the migration. |

## Interview section

### Say it out loud (about 60 seconds)

> Zero trust removes the network as a credential: every request is authenticated and authorised on identity and
> context. Workloads get short-lived certificates with an identity in them and talk mTLS; users come through an
> identity-aware proxy with SSO and device checks. I built a service with two doors: on the network-trusted one an
> intruder read the data; on the mTLS one it couldn't even finish the handshake, a certificate from a foreign CA was
> refused, and a valid batch identity was still denied the orders endpoint. A stolen key did work, which is why
> certificates should live minutes or hours: a 90-second one stopped working on its own. The decision lives in one
> policy point, written as code; enforcement sits next to the resource; and rejected requests must be logged at the
> TLS layer too, because the application never sees them.

### Fundamental

**Q1. What is mutual TLS?** Both sides present certificates and verify the other's against a trusted CA, so the
server knows the client's identity.

### Senior

**Q2. What does zero trust change in practice?** Access is granted per request on identity, device and context, not
on network location; credentials are short-lived; every decision is logged.

**Q3. Where does the policy decision live?** In a policy decision point, as code; it is enforced at a proxy, sidecar
or gateway next to the resource.

### Staff

**Q4. Plan a VPN replacement for 5,000 employees and 400 services.** Inventory; SSO with phishing-resistant MFA and
device posture; identity-aware proxy for web apps; workload identity and mTLS via a mesh or SPIFFE; policy as code with
a central decision point; staged rollout by application; a small residual VPN; metrics on coverage and denied
requests.

## One-screen cheat sheet

| | |
|---|---|
| Principle | no implicit trust from network location (NIST SP 800-207) |
| Identity | workload certs with SPIFFE URI SANs; users via SSO + device posture |
| Measured | intruder: 200 on trusted network, refused at TLS on identity door |
| Authn ≠ authz | batch: /health 200, /orders 403 (measured) |
| Stolen key | worked (measured): short lifetimes (90 s cert expired on its own) |
| PDP / PEP | decision as code in one place; enforcement next to the resource |

## Self-check

1. Why did the rogue-CA certificate fail even though it claimed the frontend identity?
2. What limits the damage of a stolen workload key?
3. Why did the application's decision log not show the intruder's mTLS attempts?

<details markdown="1"><summary>Answers</summary>

1. The server verifies the client certificate's signature chain against its own CA; a name in a certificate signed
   by someone else proves nothing.
2. Short certificate lifetimes, binding to a device or workload attestation, and context-aware policy and detection.
3. They failed during the TLS handshake, before any HTTP request reached the application.

</details>

## Sources

- NIST SP 800-207, Zero Trust Architecture. <https://csrc.nist.gov/pubs/sp/800/207/final>
- SPIFFE specifications (SPIFFE ID, X.509-SVID). <https://spiffe.io/docs/latest/spiffe-about/overview/>
- Ward and Beyer, "BeyondCorp: A New Approach to Enterprise Security", ;login: 2014.
  <https://research.google/pubs/beyondcorp-a-new-approach-to-enterprise-security/>
- Handbook lab: `labs/25-network-fabric/run-i8.sh` with `zt_server.py`, runs 1 and 2 on 2026-12-06 (netshoot v0.17
  with OpenSSL 3.5.9, by digest).
