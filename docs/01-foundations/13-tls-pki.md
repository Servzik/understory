# A13 TLS, PKI and mutual TLS

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A11](11-tcp.md). [B2](../02-life-of-a-request/02-tcp-tls-http.md#tls) covers TLS on
the browser's request path; this chapter goes into certificates, validation, private PKI and mTLS.

**Progress**

- [ ] I can say what each handshake message proves, and why TLS 1.3 needs one round trip
- [ ] I can validate a certificate chain by hand and name the four checks a client makes
- [ ] I ran the lab, did at least two break-it exercises, and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check without looking

## Why this exists

TLS answers two questions for every connection: *am I talking to who I think I am*, and *can anyone
else read or change this*. The second is solved by mathematics and rarely fails. The first depends on
certificates, which are issued, chained, named, dated, revoked, rotated and trusted by people and
automation, and that is where almost every TLS incident comes from: an expired certificate, a missing
intermediate, the wrong name, a client that does not trust a private CA, a rotation that the
application never picked up. With public certificate lifetimes falling to 200 days in 2026 and 47 days
by 2029, certificate handling is now an automation problem, and mutual TLS inside platforms makes every
service a certificate consumer.

## Mental model

A certificate is a signed statement: "this public key belongs to the name `shop.example.com`, signed,
the Example Intermediate CA". The intermediate's own certificate is signed by a root CA that the client
already trusts, because it was shipped in the operating system or browser. Verifying a server means
walking that chain of signatures from the server's certificate up to a root you already trust, checking
names and dates on the way, and then confirming that the server actually holds the private key for the
certificate it showed (anyone can copy a certificate; only the owner can sign with its key).

Where the analogy of "an ID card signed by an authority" breaks: the authority's signature only binds
the key to the name. It says nothing about whether the owner is honest, and it stays valid until it
expires even if the key is stolen, unless revocation reaches the client, which in practice it often
does not.

The lab's network and PKI (every example below comes from it):

```text
  client 10.5.0.1 ──veth── server 10.5.0.2        Lab Root CA  (self-signed, trusted by the client)
                                                     └─ Lab Intermediate CA  (CA:true, pathlen:0)
                                                          ├─ shop.lab.test   (serverAuth, SAN shop.lab.test)
                                                          ├─ other.lab.test  (second name, for SNI)
                                                          ├─ shop.lab.test   (expired: valid only in January 2024)
                                                          └─ alice           (clientAuth, for mTLS)
```

## How it actually works

### The handshake: what each piece proves

The TLS 1.3 flow is in [B2](../02-life-of-a-request/02-tcp-tls-http.md#tls-13-handshake). In short:
the client sends supported versions, cipher suites, a **key share** (its half of an ephemeral
Diffie-Hellman exchange), the server name (**SNI**) and the application protocols it speaks
(**ALPN**). The server answers with its key share, and from then on everything is encrypted:
**EncryptedExtensions** (including the chosen ALPN protocol), its certificate chain, a **CertificateVerify** signature over the handshake transcript made with the
certificate's private key, and a **Finished** message (a keyed hash of the whole handshake).

| Piece | Proves |
|---|---|
| Ephemeral key exchange | A fresh shared secret only these two parties know; **forward secrecy**, because a later theft of the certificate key cannot decrypt recorded traffic |
| Certificate chain | A CA vouches that this public key belongs to this name |
| CertificateVerify | The server holds the private key for that certificate (a copied certificate is useless without it) |
| Finished | Nobody altered the handshake: a keyed hash of every message, including the versions and ciphers offered. With the signed transcript in CertificateVerify and a fixed marker the server puts in its random value when it falls back to TLS 1.2, this defeats downgrade attacks |

**Which key share?** Classic X25519 (what the lab's OpenSSL 3.0 sends), or, by default in current
browsers, OpenSSL 3.5 and Go 1.24 and later, the hybrid post-quantum group **X25519MLKEM768**. Its key
share is over a kilobyte. Measured: OpenSSL 3.5.7 talking to itself negotiated
`X25519MLKEM768` by default with a 1,533-byte ClientHello, against 517 bytes from curl 7.87 with
OpenSSL 3.0. On a 1,500-byte MTU path (1,460-byte TCP segments) that is two packets, which has broken middleboxes that expect the
whole ClientHello in one.

**Why TLS 1.3 needs one round trip and TLS 1.2 two.** In TLS 1.3 the client guesses the key-exchange
group and sends its key share in the first message, so the server can derive keys and send everything
at once. TLS 1.2 first agreed the parameters, then exchanged keys. (Two refinements interviewers probe:
TLS 1.2 **False Start**, RFC 7918, let a client send data with its Finished, and TLS 1.2 resumption is
abbreviated, so both reached one round trip to first data in the right conditions.) Measured in the lab on a 100 ms
round-trip path, timed inside the client library from "TCP connected" to "handshake complete":

```text
TLSv1.3 handshake: 0.105 s    TLSv1.2 handshake: 0.207 s
```

If the server does not support the client's guessed group, it sends a HelloRetryRequest and TLS 1.3
also takes two round trips.

**Measuring it with curl.** `time_appconnect` counts from the start of the transfer, so it includes
the TCP handshake: the TLS part is `time_appconnect - time_connect`. Even then, curl 7.87 (the lab
image's) reported one round trip more than the wire for both versions: a capture showed the client's
Finished and its HTTP request leaving one round trip after the ClientHello, while curl's "handshake
complete" time coincided with the server's next data arriving. curl 8.14 with OpenSSL 3.5 (the
[A14](14-http.md) lab image) reported 0.107 s, one round trip. Check a tool's timer against a capture once.

### What the client checks

From the lab's good case (real output):

```text
certificates the server sent:
   0 s:CN = shop.lab.test
   1 s:CN = Lab Intermediate CA
Verify return code: 0 (ok)
```

1. **Build a chain** from the server's certificate to a trusted root, using the certificates the server
   sent plus any the client already has. Each certificate's issuer must match the next one's subject,
   and the key identifiers (authority and subject key IDs) help pick the right issuer when several
   share a name. Every certificate above the leaf must say `CA:true`, and a `pathlen` limit
   (`pathlen:0` on the lab's intermediate) caps how many CAs may sit below it.
2. **Verify every signature** in the chain.
3. **Check the name.** The hostname must match a **Subject Alternative Name** (SAN) entry; browsers and Go
   ignore the old Common Name field, while some OpenSSL-based clients (curl, Python) still fall back to
   it when the certificate has no DNS SAN, so never rely on it (RFC 9525 forbids the fallback). An IP
   address must match an IP-address SAN entry, not a DNS one. Wildcards cover exactly one label (`*.example.com` matches
   `a.example.com`, not `example.com` or `a.b.example.com`).
4. **Check dates and purpose.** Every certificate must be within its validity period (so the client's
   clock matters), and the leaf's extended key usage must allow the purpose: `serverAuth` for servers,
   `clientAuth` for clients.

Then revocation, which is the weak part (below). The lab's failures, one per check:

| Break | Error (curl 7.87 with OpenSSL 3.0.8, from the lab) |
|---|---|
| Server sends only its leaf, not the intermediate | `SSL certificate problem: unable to get local issuer certificate` |
| Same server, client already holds the intermediate | Succeeds: the "it works in my browser" trap |
| Hostname not in the SAN | `no alternative certificate subject name matches target host name 'wrong.lab.test'` |
| Certificate expired (chain otherwise valid) | `SSL certificate problem: certificate has expired` |

**The missing intermediate deserves its own paragraph.** It is the most common TLS misconfiguration on
the internet. Browsers often succeed anyway: Chrome, Safari and Windows (and .NET on Windows) fetch the missing
intermediate from the issuer URL in the certificate (AIA fetching), and Firefox ships every publicly
disclosed intermediate in advance (so it cannot fill in a *private* CA's intermediate). `curl`, Java,
Go, Python and most Linux API clients fail. The lab shows both behaviours from one server. The fix is on the server: send the leaf
followed by its intermediates (a "full chain" file), never the root, which the client must already have.

### SNI and ALPN

One IP address and port often serve many names. The server chooses which certificate to present from
the **SNI** in the ClientHello. The lab's server on one port presented `shop.lab.test` or
`other.lab.test` depending on SNI, and its default (`shop.lab.test`) to a client that sent none. Clients
that connect by IP address, raw TCP health checks, very old clients and `openssl s_client -noservername`
get the default, which is the usual cause of "certificate does not match" reports from monitoring that
the browser never shows. (`s_client` itself sends SNI by default since OpenSSL 1.1.1, taken from the
`-connect` host name.)
SNI is visible on the wire, which is how layer-4 proxies route TLS without decrypting it and how
network observers learn which site you visit; Encrypted Client Hello (ECH, RFC 9849) hides it.

**ALPN** lists the application protocols (`h2`, `http/1.1`) and the server picks one inside the
handshake. A proxy that terminates TLS without offering `h2` silently downgrades gRPC to HTTP/1.1,
which breaks it.

### Resumption and 0-RTT

After a full TLS 1.3 handshake the server sends **session tickets**. A client that presents a ticket on
a later connection skips the certificate exchange and signature. In the lab:

```text
second connection: Reused, TLSv1.3, Cipher is TLS_AES_256_GCM_SHA384
```

A detail that matters: in TLS 1.3 the tickets arrive **after** the handshake completes (an OpenSSL
server sends two `NewSessionTicket` messages by default once the client's Finished arrives). A client
that connects and immediately closes never receives them, and so can never resume; the lab keeps its
first `s_client` open for a second for exactly this reason. Load balancers in front of many
servers must share the ticket-encryption keys (and rotate them), or resumption only works when a client
lands on the same server.

**0-RTT** lets a resuming client send data in its first flight. That data can be replayed by an
attacker and is not forward-secret against theft of the ticket key, so it must only carry idempotent
requests ([B2](../02-life-of-a-request/02-tcp-tls-http.md#resumption-and-0-rtt)).

### Revocation, and why it is weak

A certificate stays cryptographically valid until it expires, even if its key was stolen. Revocation
tries to fix that. **CRLs** are signed lists of revoked serial numbers, which grew large. **OCSP** asks
the CA about one certificate at a time, which was slow, leaked browsing to the CA, and was usually
"soft-fail" (if the CA is unreachable, accept the certificate), so an attacker who can block OCSP
defeats it. **OCSP stapling** has the server attach a recent signed OCSP answer (and the Must-Staple certificate
flag made it mandatory, though few clients enforced it). The industry has moved away: the CA/Browser
Forum made OCSP optional and CRLs mandatory for public CAs in 2024 (ballot SC-063), Let's Encrypt turned its OCSP service off in 2025, Chrome relies on its own curated lists
(CRLSets) and Firefox on compressed lists of all revocations (CRLite). The direction is **short
lifetimes**: the CA/Browser Forum's ballot SC-081 limits public certificates to 200 days from March
2026, 100 days from March 2027 and 47 days from March 2029, so a stolen key is useful for less time and
manual renewal stops being viable.

**Certificate Transparency** complements this: browsers require proof that a certificate was logged
in public append-only logs (signed certificate timestamps), so CAs log a precertificate before issuing.
The web runs on CT version 1 (RFC 6962). Domain owners monitor the logs to discover
certificates issued for their names that they did not request.

### Mutual TLS

In mTLS the server also asks for a certificate (`CertificateRequest`), and the client sends its chain
and a CertificateVerify, proving it holds the key. The server then knows the client's identity from its
certificate, which is how service meshes authenticate workloads without passwords or tokens.

The lab's server required client certificates signed by the lab root (real output, OpenSSL error
codes trimmed to `...`):

```text
no client certificate:             curl: (56) OpenSSL SSL_read: ... tlsv13 alert certificate required
alice's leaf certificate only:     curl: (56) OpenSSL SSL_read: ... tlsv1 alert unknown ca
alice's certificate plus intermediate: tls=TLSv1.3 client_cert_cn=alice
```

Two lessons in three lines:

- **In TLS 1.3 the rejection arrives after the client thinks the handshake succeeded.** The client
  sends its Finished, considers the connection open, writes its request, and only then receives the
  server's alert, so the error surfaces on the first *read* (`SSL_read`, curl error 56) rather than as
  a handshake failure (curl error 35). Logs that only look for handshake errors miss mTLS rejections.
- **The client must send its chain too.** The server trusted only the root; Alice's certificate was
  signed by the intermediate, so the server could not build a chain until the client sent the
  intermediate along with its leaf. It is the client-side mirror of the missing-intermediate problem.
  The other fix is server-side: include the intermediate in the server's client-CA bundle. Note that
  `unknown ca` also appears when the client's CA is not trusted at all, so it names the symptom, not
  which of the two causes it is.

**Identity, not just encryption.** An mTLS certificate is only useful if the server checks *which*
client it is, not merely that the CA signed it. Any service with a certificate from the shared CA would
otherwise be accepted everywhere. Service meshes encode workload identity in the SAN as a URI (SPIFFE
IDs such as `spiffe://cluster.local/ns/shop/sa/cart`) and authorise on it.

### Private PKI

Inside a company you run your own CA for internal names, service-to-service mTLS and devices.
The standard shape is the lab's: a **root** kept offline (it signs only intermediates, rarely), one or
more **intermediates** that issue leaf certificates and can be rotated or revoked without touching every
client's trust store, and **short-lived leaves** (hours to days) issued automatically. Tools: cert-manager
in Kubernetes, HashiCorp Vault's PKI engine, AWS Private CA, SPIRE for workload identity, and service
meshes' built-in CAs.

Public CAs are no longer an option for client certificates: Chrome's root program requires public
hierarchies dedicated to server authentication, and Let's Encrypt stopped putting `clientAuth` in its
default certificates in February 2026. mTLS between services needs a private CA.

The hard part is **trust distribution**: every client must trust the private root. Containers built
from minimal images, Java (with its own `cacerts` store), Python's `certifi` bundle and Node.js each
read different trust stores, so "the CA is installed on the host" often does not reach the application.

## Hands-on

```bash
bash labs/03-networking-fundamentals/run-a13.sh        # needs only Docker; 12 checks
```

Commands to know:

```bash
openssl s_client -connect host:443 -servername host -showcerts </dev/null        # chain the server sends
openssl s_client -connect host:443 -servername host -brief </dev/null            # version, cipher, verify result
openssl x509 -in cert.pem -noout -subject -issuer -dates -ext subjectAltName,extendedKeyUsage
openssl verify -CAfile root.pem -untrusted intermediates.pem leaf.pem            # validate a chain offline
curl -v --cacert root.pem https://host/                                         # verify against a private root
curl --cert client-chain.pem --key client.key https://host/                     # mTLS client
echo | openssl s_client -connect host:443 -servername host 2>/dev/null | openssl x509 -noout -enddate   # expiry
```

Break-it exercises (predict first; details on the [lab page](../labs/networking-fundamentals.md)):

1. Issue a leaf with `extendedKeyUsage = clientAuth` only and serve it. What does curl say?
2. Put the **root** in the server's chain file as well. Does anything break? What does it cost?
3. Put the intermediate *before* the leaf in the server's chain file. What do `curl` and
   `openssl s_client` report?
4. Issue a wildcard `*.lab.test` and try `a.lab.test`, `lab.test` and `a.b.lab.test`.

### More a senior engineer is expected to know

- **Cipher suites in TLS 1.3** are only five AEAD suites (AES-GCM, ChaCha20-Poly1305, AES-CCM), and the
  suite no longer chooses the key exchange or signature algorithm; those are separate negotiations.
- **ECDSA or RSA keys.** ECDSA keys are smaller and signing is cheaper for the server; RSA verification
  is cheaper for clients. Servers can hold both and present whichever the client supports.
- **ACME challenges.** HTTP-01 (a file on port 80), DNS-01 (a TXT record; the only one that can issue
  wildcards and works for hosts not reachable from the internet), TLS-ALPN-01 (on port 443).
- **Name constraints** on a CA certificate limit which names it may issue for: useful when you must trust
  a partner's or a subsidiary's CA without letting it vouch for your domains.
- **Cross-signing and path building.** One certificate can chain to two roots. When the old IdenTrust
  root behind Let's Encrypt (DST Root CA X3) expired on 30 September 2021, OpenSSL 1.0.2 clients chose
  the expired path and failed, while old Android, which does not check root expiry, kept working.
- **CA distrust.** Browsers do remove CAs: Chrome stopped trusting new Entrust certificates in November
  2024 after compliance failures. Inventory which CAs you depend on.
- **Rotation in Kubernetes.** cert-manager renews before expiry and updates the Secret; a mounted Secret
  is updated in the pod after a delay, but the process must reload it, and a `subPath` mount is never
  updated.

## How it breaks and how to debug it

Debug in this order: **what the server sends** (`openssl s_client -showcerts -servername`), **what the
client trusts** (which trust store the application really reads), **name and dates**
(`openssl x509 -noout -ext subjectAltName -dates`), **protocol agreement** (versions, ALPN, client
certificates).

| Symptom | Mechanism | Evidence | Fix | Prevention |
|---|---|---|---|---|
| Works in browsers, fails from curl, Java, Go | Server omits the intermediate | `s_client -showcerts` shows one certificate | Serve the full chain | Chain check in deployment tests |
| Everything fails on one day | Certificate expired | `openssl x509 -enddate` | Renew and reload | Automated renewal; alert at 30 and 7 days; monitor what is served, not what is on disk |
| Renewed certificate, still expired in use | The process never reloaded the file | Served `-enddate` differs from the file on disk | Reload or restart | Watch files or reload on renewal |
| Fails only from monitoring or old clients | No SNI, so the default certificate is served | `s_client -noservername` (or a connection by IP) shows another name | Send SNI; make the default certificate sensible | Include SNI in health checks |
| `certificate verify failed` from one application only | It uses a different trust store (Java `cacerts`, `certifi`, minimal container image) | Same URL works with `curl` | Add the private root to that store | Standard base images with the corporate root |
| Clients fail after a CA rotation | Clients never received the new root or intermediate | Chain builds to an untrusted root | Distribute trust before switching issuance | Overlap old and new roots |
| mTLS errors appear as read errors, not handshake errors | TLS 1.3 sends the server's rejection after the client's Finished | `alert certificate required` or `unknown ca` on read | Fix the client certificate or chain | Log alerts on both sides |
| mTLS rejects a valid client certificate | Client omits its intermediate, or the server does not trust its CA | `alert unknown ca` (same alert for both) | Send the chain from the client, or put the intermediate in the server's client-CA bundle | Issue chain files to clients |
| Clock skew breaks TLS on some hosts | Certificate "not yet valid" or "expired" by local time | Compare `date` with the certificate dates | Fix NTP | Monitor clock offset |
| gRPC fails through a proxy | ALPN did not negotiate `h2` | `s_client -alpn h2` shows no ALPN | Enable HTTP/2 on the proxy listener | Protocol tests through every proxy |

## Trade-offs and alternatives

- **Where to terminate TLS.** At the edge only: simpler, cheaper, the network inside sees plaintext.
  Re-encrypt to backends: protects internal hops at some CPU cost. End-to-end mTLS: strongest, and the
  operational load of a PKI. Default: terminate at the edge and the cluster gateway and re-encrypt
  between them; add mTLS inside when a requirement (compliance, zero trust, multi-tenant networks)
  justifies it.
- **Public or private CA for internal services.** Public certificates are trusted everywhere but reveal
  internal names in Certificate Transparency logs and have external rate limits. A private CA keeps names
  private and allows short lifetimes, at the cost of distributing trust. Public CAs no longer issue
  client-authentication certificates, so mTLS needs a private CA anyway. Default: private CA for
  internal names and mTLS, public certificates for anything a browser or partner reaches.
- **Certificate lifetime.** Short lifetimes limit the damage of a stolen key and force automation;
  long ones fail rarely but catastrophically (the renewal process is forgotten). Default: automate, and
  choose days for internal leaves, the CA/Browser Forum maximum for public ones.
- **mTLS or tokens for service identity.** mTLS authenticates the connection; tokens (JWTs) authenticate
  the request and carry claims across hops. Meshes give mTLS for free; many platforms use both.

## Production concerns

- **Expiry monitoring** of what is actually served (scrape endpoints), not just what is stored.
- **Automation**: ACME for public certificates, cert-manager or Vault for private, with renewal well
  before expiry and a tested reload path.
- **Key protection**: private keys in KMS or HSMs for CAs; never in images or repositories.
- **Cipher and version policy**: TLS 1.2 minimum, 1.3 preferred; disable legacy ciphers; check with an
  external scanner.
- **Performance**: handshakes cost a round trip and CPU (ECDSA certificates are cheaper to sign with
  than RSA); connection reuse and resumption avoid most of both.

## Common misconceptions

- **"TLS encrypts with the certificate's key."** The certificate key signs; traffic keys come from the
  ephemeral key exchange.
- **"If it works in the browser the chain is fine."** Browsers fill in missing public intermediates.
- **"Revocation protects us if a key leaks."** Revocation checking is soft-fail or list-based; short
  lifetimes are the real control.
- **"mTLS means the client is authorised."** It means the client is authenticated; authorisation must
  check the identity in the certificate.
- **"The Common Name is the hostname."** Browsers check only the SAN; some libraries fall back to CN,
  so a CN-only certificate works in one client and fails in the next.
- **"TLS 1.3 handshake failures show up as handshake errors."** Client-certificate rejections arrive
  after the client's handshake has finished.
- **"Put the root in the chain file to be safe."** Clients must already have the root; sending it only
  adds bytes.

## Interview section

### Say it out loud (about 60 seconds)

> TLS gives confidentiality, integrity and server authentication. In TLS 1.3 the client sends its key
> share, SNI and ALPN in the first message; the server replies with its key share, and then, encrypted,
> its certificate chain, a signature over the handshake proving it holds the certificate's key, and a
> Finished hash, so it takes one round trip, two in TLS 1.2. The key exchange is ephemeral, which gives
> forward secrecy. The client builds the chain to a root it already trusts, checks every signature, that
> the hostname is in the SAN, the dates, and the key usage. The classic failures are a missing
> intermediate, which browsers paper over and API clients do not, expiry, the wrong name, and a client
> that does not trust a private CA. Revocation is weak in practice, so lifetimes are shrinking to 47 days
> by 2029. With mutual TLS the client proves its identity the same way, and in TLS 1.3 a rejection only
> surfaces on the client's first read.

### Fundamental

**Q1. What does the CertificateVerify message prove, and why is the certificate alone not enough?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the difference between a credential and possession of its key.

**Strong answer.** A certificate is public; anyone can copy it and present it. CertificateVerify is a
signature over the handshake so far, made with the certificate's private key, so it proves the server
holds that key for this specific handshake. Without it, an attacker could replay a stolen certificate.
The Finished message then proves the handshake was not tampered with.

**Follow-ups.** *What gives forward secrecy?* The ephemeral key exchange: traffic keys are not derived
from the certificate key. *Is the certificate encrypted in TLS 1.3?* Yes, everything after ServerHello is.

**Weak answer:** "The certificate proves who the server is."

</details>

**Q2. A service works in Chrome but fails from `curl` with "unable to get local issuer certificate".
What is wrong?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the most common chain error.

**Strong answer.** The server is sending its leaf certificate without the intermediate. Chrome can still
build the chain by fetching the issuer from the URL in the certificate (Firefox ships known public
intermediates in advance); curl and most API clients do neither. `openssl s_client -showcerts -servername` will show a single
certificate. The fix is to configure the server with the full chain: leaf followed by intermediates,
without the root.

**Follow-ups.** *Why not include the root?* Clients must already trust it; sending it adds bytes and
proves nothing. *Could it be something else?* A private CA the client does not trust gives the same
error; check whether the issuer is a public CA.

**Weak answer:** "Use `curl -k`."

</details>

### Senior

**Q3. You are rolling out mTLS between services. What goes wrong first, and how do you roll it out
safely?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** operational experience of mTLS.

**Strong answer.** The first failures are usually trust and chains: clients that do not send their
intermediate (rejected with "unknown CA"), services whose trust store does not contain the internal
root (Java and minimal images especially), and certificates that expire because rotation was not
automated or the process did not reload them. They are harder to see than server-side TLS errors
because in TLS 1.3 the server's rejection arrives after the client's handshake completes, so it appears
as a read error. I would roll out in a permissive mode first (accept both plaintext and mTLS and measure
which clients present certificates), automate issuance and rotation with short lifetimes, monitor
certificate expiry and handshake alerts on both sides, then enforce per service. And authorise on the
identity in the certificate, not just on "signed by our CA".

**Follow-ups.** *Can we use public certificates for the client side?* No longer: public CAs are
dropping `clientAuth`, so it is a private CA. *How short should internal certificates live?* Hours to days, if issuance and reload are
automated and reliable. *What if the CA is down?* Leaves must outlive a plausible CA outage, which bounds
how short you can go.

**Weak answer:** "Generate certificates and configure the servers."

</details>

**Q4. Public certificate lifetimes are dropping to 47 days. What does that change for an infrastructure
team?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning an industry change into concrete work.

**Strong answer.** Manual renewal stops being viable: with renewal at about two-thirds of life, 47-day
certificates renew every month. So every public certificate needs an automated path: ACME (Let's
Encrypt or a commercial ACME CA) or a cloud certificate manager that renews and deploys, and every
consumer needs to reload without human action. I would inventory every certificate from Certificate
Transparency logs and endpoint scans, find the manual ones (appliances, partner integrations, pinned
certificates in mobile apps), and give each an automated owner. Monitoring moves from "expires in 30
days" alerts to "renewal failed" alerts. The domain-validation reuse period also shrinks, to 10 days by
2029, so DNS or HTTP challenge automation must be reliable. Let's Encrypt itself is moving from 90-day
to 45-day certificates by 2028, and ACME Renewal Information (ARI, RFC 9773) lets the CA tell clients
when to renew instead of a fixed cron interval.

**Follow-ups.** *What about certificate pinning?* Pin to a CA or public key that survives rotation, or
avoid pinning. *Why is the industry doing this?* Revocation does not work well; short lifetimes limit
the damage of compromised keys. *Which ACME challenge for a wildcard?* DNS-01; HTTP-01 and TLS-ALPN-01
cannot prove control of a whole domain.

</details>

### Staff

**Q5. Design the PKI for internal service-to-service mTLS across 50 Kubernetes clusters and some VMs.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** trust architecture, failure domains and operations.

**Strong answer.** An offline root that only signs intermediates, kept in an HSM-backed CA with a
documented ceremony. One intermediate per environment or region, so a compromise or rotation is scoped
and clients only need the root. Leaf certificates issued automatically and short-lived (hours), with
identity encoded as a URI SAN (SPIFFE-style: trust domain, namespace, service account), issued by
SPIRE, the mesh CA, cert-manager or Vault depending on the platform, with VMs using the same identity
scheme through an agent. Trust distribution is part of the design: every base image and language
runtime gets the root, and rotation overlaps old and new roots for longer than any client's update
cycle. Authorisation policy uses the SPIFFE IDs. Failure analysis: if an intermediate CA is unavailable,
existing leaves keep working until they expire, so leaf lifetime must exceed the CA's recovery time;
if the root key is compromised, everything must be re-rooted, so it stays offline. Observability:
expiry of every served certificate, issuance failures, and handshake alerts.

**Follow-ups.** *Why not one intermediate for everything?* A single compromise or mis-issuance affects
everything, and rotation is all-or-nothing. *How do you federate trust with a partner?* A separate trust
domain and explicit federation (SPIFFE bundles), not a shared root.

**Weak answer:** "Use a mesh; it handles certificates."

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Handshake (measured, 100 ms RTT) | TLS 1.3 0.105 s (1 RTT); TLS 1.2 0.207 s (2 RTT); HelloRetryRequest adds 1 |
| Client checks | chain to a trusted root, signatures, hostname in SAN, dates, key usage (EKU) |
| Chain to send | leaf + intermediates, not the root |
| Classic errors | `unable to get local issuer certificate` (missing intermediate or untrusted CA); `no alternative certificate subject name`; `certificate has expired` |
| SNI | picks the certificate; no SNI → default certificate; ECH (RFC 9849) hides it |
| Resumption | TLS 1.3 tickets arrive after the handshake; 0-RTT data is replayable |
| mTLS rejections in 1.3 | arrive on the client's first read (`alert certificate required`, `unknown ca`) |
| Revocation | CRLs required, OCSP optional (Let's Encrypt OCSP off since 2025); browsers: CRLSets, CRLite |
| Public client certs | gone: public CAs drop `clientAuth` (Let's Encrypt from Feb 2026); mTLS needs a private CA |
| Key share | X25519, or hybrid X25519MLKEM768 by default in current browsers and OpenSSL 3.5 (bigger ClientHello) |
| Public cert max lifetime | 200 days (Mar 2026), 100 (Mar 2027), 47 (Mar 2029) |
| TLS 1.3 RFC | RFC 9846 (2026), obsoletes RFC 8446 |

```bash
openssl s_client -connect H:443 -servername H </dev/null | openssl x509 -noout -dates -ext subjectAltName
openssl verify -CAfile root.pem -untrusted int.pem leaf.pem ; curl --cacert root.pem --cert chain.pem --key k.pem https://H/
```

## Self-check

<details markdown="1"><summary>1. Why can a server's certificate work in a browser and fail in a Go client?</summary>

The server omits its intermediate. Browsers fill it in (Chrome and Safari fetch it from the issuer
URL; Firefox ships public intermediates in advance); Go, curl, Java and Python do not.

</details>

<details markdown="1"><summary>2. Name the four checks a client makes after building a chain.</summary>

Signatures on every certificate; the hostname is in the leaf's SAN; every certificate is within its
validity period; the key usage allows the purpose (`serverAuth`), and CAs are marked `CA:true` within
their path length.

</details>

<details markdown="1"><summary>3. In the lab, why did the mTLS rejection appear as a read error?</summary>

In TLS 1.3 the client finishes its side of the handshake before the server has checked the client
certificate; the server's alert arrives afterwards, when the client reads.

</details>

<details markdown="1"><summary>4. Why does the lab keep its first `s_client` open for a second before testing resumption?</summary>

TLS 1.3 session tickets are sent after the handshake; a client that closes at once never receives
them and has nothing to resume with.

</details>

<details markdown="1"><summary>5. What is forward secrecy, and what provides it?</summary>

Recorded traffic cannot be decrypted later even if the server's certificate key is stolen, because the
traffic keys come from an ephemeral key exchange that is discarded after the connection.

</details>

<details markdown="1"><summary>6. Why are certificate lifetimes being shortened instead of fixing revocation?</summary>

Revocation checking is slow, leaks privacy and fails open in practice; short lifetimes limit how long a
compromised key can be abused without relying on clients checking revocation.

</details>

## Sources

- RFC 9846, The Transport Layer Security (TLS) Protocol Version 1.3. <https://www.rfc-editor.org/rfc/rfc9846.html>
- RFC 5280, Internet X.509 Public Key Infrastructure Certificate and CRL Profile. <https://www.rfc-editor.org/rfc/rfc5280>
- RFC 6125 and RFC 9525, service identity verification in TLS (names, SAN, wildcards). <https://www.rfc-editor.org/rfc/rfc9525>
- RFC 9849, TLS Encrypted Client Hello. <https://www.rfc-editor.org/rfc/rfc9849.html>
- RFC 7301, TLS Application-Layer Protocol Negotiation. <https://www.rfc-editor.org/rfc/rfc7301>
- RFC 6962, Certificate Transparency. <https://www.rfc-editor.org/rfc/rfc6962>
- RFC 7918, TLS False Start. <https://www.rfc-editor.org/rfc/rfc7918>
- RFC 9773, ACME Renewal Information. <https://www.rfc-editor.org/rfc/rfc9773>
- RFC 8555, Automatic Certificate Management Environment (ACME). <https://www.rfc-editor.org/rfc/rfc8555>
- CA/Browser Forum ballot SC-081v3. <https://cabforum.org/2025/04/11/ballot-sc081v3-introduce-schedule-of-reducing-validity-and-data-reuse-periods/>
- Let's Encrypt, Ending OCSP support. <https://letsencrypt.org/2024/12/05/ending-ocsp/>
- Let's Encrypt, Ending TLS client authentication certificate support. <https://letsencrypt.org/2025/05/14/ending-tls-client-authentication/>
- Let's Encrypt, Decreasing certificate lifetimes to 45 days. <https://letsencrypt.org/2025/12/02/from-90-to-45>
- Mozilla, Intermediate CA preloading. <https://wiki.mozilla.org/Security/CryptoEngineering/Intermediate_Preloading>
- SPIFFE specification (workload identity). <https://spiffe.io/docs/latest/spiffe-about/overview/>
- OpenSSL documentation: `s_client`, `x509`, `verify`, `ca`. <https://docs.openssl.org/3.0/man1/>
