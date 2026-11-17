# Glossary

Terms are defined the first time they appear in a chapter and collected here. Entries are short on
purpose; the chapter in brackets has the full explanation.

## A

**Accept queue**
:   The kernel queue of fully established TCP connections waiting for the application to call
    `accept()`. Its length is the smaller of the `listen()` backlog and `net.core.somaxconn`. (B2)

**ALPN (Application-Layer Protocol Negotiation)**
:   A TLS extension in which the client lists the application protocols it speaks (`h2`, `http/1.1`)
    and the server picks one, so HTTP/2 can be chosen without an extra round trip. (B2)

**Anycast**
:   Announcing the same IP prefix from many locations with BGP so that the network delivers each
    packet to the topologically nearest one. (B3)

**Attestation**
:   A signed statement about an artefact, for example "this SBOM describes image digest X" or "this
    image was built by workflow Y". In Sigstore it is an in-toto statement wrapped in a DSSE envelope. (F8)

## B

**Bundle (Sigstore)**
:   One JSON file holding everything needed to verify a signature offline: the signature, the
    certificate or key hint, and the transparency-log proof. Default format since Cosign v3. (F8)

## C

**CEL (Common Expression Language)**
:   A small, side-effect-free expression language used by Kubernetes admission policies and by the
    current Kyverno policy types. (F8)

**ClusterIP**
:   A virtual IP for a Service. No interface owns it; it exists only as NAT or load-balancing rules
    on every node. (B4)

**CNI (Container Network Interface)**
:   The plugin contract a container runtime calls to give a pod a network interface and an IP. (B5)

**conntrack**
:   The Linux connection-tracking table. It remembers each flow so that NAT can be reversed for
    replies and stateful filtering can work. (B4)

## D

**Digest**
:   The SHA-256 hash of an image manifest, written `sha256:...`. It identifies exact content; a tag is
    only a movable name pointing at a digest. (F8)

**DNAT (Destination NAT)**
:   Rewriting a packet's destination address, for example from a ClusterIP to a pod IP. (B4)

**DSR (Direct Server Return)**
:   A load-balancing mode in which replies go from the backend straight to the client without passing
    back through the balancer. (B3)

## E

**ECS (EDNS Client Subnet)**
:   A DNS extension in which a recursive resolver tells the authoritative server part of the client's
    address so that it can give a geographically suitable answer. (B1)

**EndpointSlice**
:   The API object that lists the pod IPs behind a Service, with `ready`, `serving` and `terminating`
    conditions per endpoint. (B4)

## F

**Fulcio**
:   Sigstore's certificate authority. It issues a ten-minute signing certificate that binds an OIDC
    identity to a public key. (F8)

## H

**Head-of-line blocking**
:   One slow or lost unit holding up everything queued behind it. It exists at the request level in
    HTTP/1.1, at the TCP level in HTTP/2, and per stream only in HTTP/3. (B2)

**HSTS (HTTP Strict Transport Security)**
:   A response header telling the browser to use HTTPS for this host for a period, without ever
    trying HTTP first. (B1)

## K

**Keyless signing**
:   Signing with a key pair that exists for seconds, certified by Fulcio against an OIDC identity,
    so there is no long-lived private key to store or leak. The identity, not the key, is what a
    verifier trusts. (F8)

## M

**MSS / MTU**
:   MTU is the largest IP packet a link carries (1500 bytes on Ethernet). MSS is the largest TCP
    payload per segment, normally MTU minus 40 bytes of IPv4 and TCP headers. (B2, B5)

**mTLS (mutual TLS)**
:   TLS in which the client also presents a certificate, so both ends are authenticated. (B5)

## N

**ndots**
:   A resolver option: a name with fewer dots than this is tried with each search domain appended
    before it is tried as written. Kubernetes sets it to 5. (B1, B6)

## O

**OIDC (OpenID Connect)**
:   An identity layer on OAuth 2.0. An issuer signs a short-lived token (a JWT) stating who or what
    the caller is. CI systems issue these to jobs. (F8)

## P

**PROXY protocol**
:   A small header a proxy prepends to a TCP connection to tell the next hop the original client
    address. Works for any protocol, unlike `X-Forwarded-For`. (B3)

**Provenance**
:   An attestation describing how an artefact was built: which builder, from which source, with which
    parameters. (F8)

## R

**Referrers (OCI 1.1)**
:   A registry API listing artefacts that point at a given digest through their `subject` field.
    Cosign v3 stores signatures and attestations this way. (F8)

**Rekor**
:   Sigstore's transparency log: an append-only, publicly auditable record of signing events. (F8)

## S

**SBOM (Software Bill of Materials)**
:   A machine-readable list of the components in an artefact. The two common formats are SPDX and
    CycloneDX. (F8)

**SNAT (Source NAT)**
:   Rewriting a packet's source address, for example from a pod IP to the node IP on the way out of
    the cluster. Masquerade is SNAT to whatever address the outgoing interface has. (B4, B8)

**SNI (Server Name Indication)**
:   A TLS extension in which the client names the host it wants, so a server with many certificates
    can choose the right one. Sent in clear text unless Encrypted Client Hello is used. (B2)

**SYN queue**
:   The kernel's record of half-open connections: a SYN was received and a SYN-ACK sent, but the final
    ACK has not arrived. (B2)

## T

**TTFB (time to first byte)**
:   Time from sending a request to receiving the first byte of the response. (B2)

**TUF (The Update Framework)**
:   A specification for distributing trusted files with signed, expiring metadata and key rotation.
    Sigstore uses it to distribute its root certificates and log keys. (F8)

## V

**veth pair**
:   Two virtual network interfaces joined like a cable: a packet sent into one comes out of the
    other. One end sits in the pod's network namespace, the other on the node. (B5)

**VEX (Vulnerability Exploitability eXchange)**
:   A machine-readable statement that a product is or is not affected by a given vulnerability, with
    a justification. Used to suppress scanner findings that do not apply. (F8)

**VXLAN**
:   An overlay encapsulation that wraps a layer-2 frame in UDP (port 4789), adding 50 bytes of
    overhead on IPv4. (B5)
