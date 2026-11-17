# B1 Client and DNS

**Reading time:** 16 minutes · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B0 overview](index.md)

## Why this exists

Before a single packet leaves the machine, the browser makes four or five decisions that can answer
the request outright or change where it goes. Then a name has to become an address, and the system
that does that (DNS) is a globally distributed cache with no invalidation. Most "it works for me but
not for the customer" incidents start here.

## Before the network: what the browser checks

You press Enter on `https://shop.example.com/cart`. In order:

1. **URL parsing.** The browser splits scheme, host, port and path. A host with non-ASCII characters
   is converted to its ASCII form (Punycode). No port means 443 for `https`.
2. **HSTS.** If you had typed `http://`, the browser checks its HSTS list. HSTS (HTTP Strict Transport
   Security) is a promise the site made earlier, with the `Strict-Transport-Security` response header,
   that it must only be reached over HTTPS for `max-age` seconds. If the host is on the list, or on
   the preload list compiled into the browser, the browser rewrites the URL to `https://` itself.
   No plain-text request is ever sent, which is the point: a network attacker has nothing to
   intercept and downgrade.
3. **Service worker.** If the site registered a service worker (a script the browser runs as a
   programmable proxy for that origin), it sees the request first and may answer it from its own
   cache. The network is never touched.
4. **HTTP cache.** The browser looks for a stored response. If one is fresh (within `max-age`), it
   is used with no network traffic. If it is stale but has a validator (`ETag` or `Last-Modified`),
   the browser will send a conditional request and may get `304 Not Modified` with no body.
5. **Connection pool.** If there is already an open HTTP/2 or HTTP/3 connection to this origin, the
   request becomes a new stream on it: no DNS, no TCP handshake, no TLS handshake. Browsers will even
   reuse an HTTP/2 connection for a different hostname if the certificate covers it and it resolves
   to the same IP (connection coalescing).

Only if all of those miss does the browser need an address.

!!! note "Why this matters when debugging"
    "I changed the DNS record and some users still hit the old server" is often not DNS at all. A
    pooled connection stays attached to the old IP for as long as both ends keep it open. DNS only
    influences where *new* connections go.

## Refresher (skip if comfortable): record types

| Record | Holds | Note |
|---|---|---|
| A / AAAA | IPv4 / IPv6 address | A name can have several; clients pick |
| CNAME | Another name to look up instead | Cannot coexist with other records at the same name, so it is not allowed at a zone apex |
| NS | The authoritative servers for a zone | Delegation |
| SOA | Zone metadata | Its values set the negative-cache TTL |
| HTTPS / SVCB | Connection hints: supported protocols, addresses, ECH keys | RFC 9460 |
| TXT, MX, SRV, PTR | Text, mail, service location, reverse lookup | |

## How resolution actually works

```mermaid
sequenceDiagram
    autonumber
    participant App as Browser
    participant OS as OS stub resolver
    participant Rec as Recursive resolver
    participant Root as Root server
    participant TLD as .com server
    participant Auth as example.com authoritative

    App->>App: Browser DNS cache?
    App->>OS: getaddrinfo("shop.example.com")
    OS->>OS: /etc/hosts, then local cache
    OS->>Rec: A? and AAAA? (UDP 53, or DoT/DoH)
    Rec->>Rec: Cache hit? If so, answer now
    Rec->>Root: shop.example.com A?
    Root-->>Rec: Referral: ask the .com servers
    Rec->>TLD: shop.example.com A?
    TLD-->>Rec: Referral: ask ns1.example.com
    Rec->>Auth: shop.example.com A?
    Auth-->>Rec: CNAME shop.edge-cdn.net, TTL 300
    Rec->>Rec: Resolve the CNAME target the same way
    Rec-->>OS: Final A/AAAA records with TTLs
    OS-->>App: Address list
```

**Step by step, with the state at each layer:**

**The application and the OS.** The browser has its own short-lived DNS cache. On a miss it calls the
operating system (`getaddrinfo`). On Linux, `/etc/nsswitch.conf` decides the order of sources; the
usual line is `hosts: files dns`, which means `/etc/hosts` first, then DNS. The part of the OS that
sends DNS queries is called the **stub resolver**: it does not walk the DNS tree itself, it just
forwards the question to a recursive resolver listed in `/etc/resolv.conf` and waits.

Three `resolv.conf` settings matter in production:

| Setting | Default (glibc) | Effect |
|---|---|---|
| `nameserver` | up to 3 | Tried in order. The second is only tried after the first times out or returns an error. |
| `options timeout:n attempts:n` | 5 seconds, 2 attempts | A first nameserver that is reachable but silent costs 5 seconds per lookup; one that returns an error (ICMP unreachable, failed ARP) costs 0 to 3 seconds (measured in [A12](../01-foundations/12-udp-dns.md#the-stub-resolver-where-most-of-the-latency-is)). This is where "exactly 5 seconds slower" comes from. |
| `search` and `options ndots:n` | `ndots:1` | A name with fewer dots than `ndots` is tried with each search domain appended first. Kubernetes sets `ndots:5`; see [B6](06-failures-and-timing.md#5-ndots5-and-dns-storms). |

**The recursive resolver.** This is the server that does the work: your ISP's, your company's, a
public one such as `1.1.1.1` or `8.8.8.8`, or the cloud provider's resolver (in an AWS VPC, the
address at the base of the VPC range plus two). It answers from cache if it can. Otherwise it resolves **iteratively**: it asks a root server,
which does not know the answer but refers it to the servers for `.com`; those refer it to the servers
for `example.com`; those give the answer. The resolver caches every referral and answer along the
way, so in practice it almost never talks to a root server. Roots and TLD referrals have TTLs of a
day or two.

**The authoritative server.** It holds the zone. It answers with records and a **TTL** (time to live,
in seconds) that tells every cache how long the answer may be reused.

**CNAME chains.** If the answer is a CNAME, the resolver starts again with the target name. A typical
SaaS or CDN setup has two or three links (`shop.example.com` to `shop.edge-cdn.net` to a regional
name to addresses). Each link has its own TTL; the chain is only as fresh as its longest-lived cached
link, and each uncached link costs another upstream round trip.

**Why the apex is special.** A CNAME may not coexist with other records, and the zone apex
(`example.com` itself) must have SOA and NS records. So you cannot CNAME the apex to a load balancer's
hostname. Providers work around this with a server-side trick: Route 53 **alias** records, Cloudflare
CNAME flattening and similar features resolve the target inside the provider and return plain A/AAAA
records.

### Caching and TTL: why changes are slow

There is no "DNS propagation" in the sense of something being pushed. Nothing is pushed. Each cache
simply keeps its copy until the TTL it received runs out. So after you change a record:

- Resolvers that never cached it see the new value at once.
- Resolvers that cached it one second before the change serve the old value for the full TTL.
- Some clients hold answers longer than the TTL. Long-lived processes that resolve once at start-up,
  and connection pools that never reconnect, are the usual culprits.

**Negative caching.** A "no such name" answer (NXDOMAIN) is cached too. Its lifetime is the smaller of
the SOA record's TTL and the SOA `MINIMUM` field (RFC 2308). If someone looks up a name a minute
before you create it, they may be told it does not exist for that long afterwards. NXDOMAIN (the name
does not exist) differs from NODATA (the name exists, but has no record of the type asked for);
both are cached.

### Transport: UDP, then TCP, and encrypted DNS

Queries go over UDP port 53 by default because a question and an answer fit in one packet each.
Answers larger than the size the client advertised (with the EDNS0 extension) are sent truncated with
the `TC` flag set, and the client retries over TCP port 53. A firewall that allows UDP 53 but blocks
TCP 53 therefore produces failures only for large answers, which is a classic intermittent fault.
DNS over TLS (port 853) and DNS over HTTPS encrypt the hop between stub and recursive.

### How the answer depends on who is asking

Authoritative servers for large sites do not return the same answer to everyone.

- **Geo and latency routing.** The server picks the closest or fastest region for the asker. But it
  sees the address of the **recursive resolver**, not of the user. A user in Mumbai using a resolver
  in Frankfurt may be sent to a European region.
- **EDNS Client Subnet (ECS, RFC 7871).** To fix that, a resolver can include a truncated form of the
  client's address (commonly a /24 for IPv4) in its query. The authoritative server answers for that
  subnet, and the resolver caches the answer per subnet. Not every public resolver sends ECS;
  some omit it on privacy grounds, and for their users geo routing falls back to the
  resolver's location. Anycast (covered in [B3](03-edge-and-load-balancer.md)) avoids the problem by
  not depending on DNS for proximity at all.
- **Health-based answers.** The server withdraws addresses whose health checks fail. Failover time is
  detection time plus TTL plus however long clients keep old connections.

### HTTPS records and Happy Eyeballs

Modern browsers send three questions at once: A, AAAA and HTTPS.

The **HTTPS record** (RFC 9460) lets a site publish connection hints in DNS: which protocols it
supports (`alpn="h3,h2"`), address hints, and keys for Encrypted Client Hello. With it, a browser can
start with HTTP/3 on the very first visit instead of discovering it later from an `Alt-Svc` header.

**Happy Eyeballs** (version 2, RFC 8305) is how a client avoids waiting on broken IPv6. It asks for
AAAA and A in parallel. If the A answer arrives first it waits a short "resolution delay"
(recommended 50 ms) for the AAAA. It then tries the first address, and if that connection is not
established within the "connection attempt delay" (recommended 250 ms) it starts the next address
family in parallel and uses whichever connects first. Version 3, which adds HTTPS-record and QUIC
handling, is still an IETF draft.

## Hands-on

Resolve as the OS does (honours `/etc/hosts` and the search path), then as DNS only:

```bash
getent hosts shop.example.com        # what applications get from getaddrinfo
dig +short shop.example.com          # DNS only, default resolver
dig shop.example.com                 # full answer: status, flags, TTLs, which server answered
dig +trace shop.example.com          # walk root -> TLD -> authoritative yourself
dig @ns1.example.com shop.example.com +norecurse   # ask the authoritative directly, bypassing caches
dig +subnet=203.0.113.0/24 @8.8.8.8 shop.example.com   # see the answer a client in that subnet gets
dig example.com HTTPS                # HTTPS record, if published
resolvectl query shop.example.com    # on systemd-resolved hosts: shows the source and whether cached
```

What to read in `dig` output: the `status` (NOERROR, NXDOMAIN, SERVFAIL), the `flags` (`aa` means the
answer came from an authoritative server, not a cache; `tc` means truncated), the TTL column (run it
twice: a falling TTL means you are reading a cache), and the `SERVER` line at the bottom.

A real lookup from `curl -v` shows the address list the client will try (ran on 2026-11-17):

```console
$ curl -sv -o /dev/null https://kubernetes.io/
* Host kubernetes.io:443 was resolved.
* IPv6: (none)
* IPv4: 15.197.167.90, 3.33.186.135
*   Trying 15.197.167.90:443...
```

Two A records and no AAAA: the client tries them in order and the second is a fallback.

## How it breaks and how to debug it

| Symptom | Likely mechanism | Evidence | Fix |
|---|---|---|---|
| Change made, some users see old target | Cached answer not yet expired, or pooled connections | `dig` at several resolvers shows old value with falling TTL | Wait out the TTL; lower TTL a day *before* planned changes; make clients reconnect |
| New name "does not exist" for a few minutes | Negative caching of an earlier NXDOMAIN | `dig` shows NXDOMAIN with SOA in the authority section | Create records before anything looks them up; keep SOA minimum modest |
| Lookups take exactly 5 s, then succeed | First nameserver reachable but silent; stub waits `timeout` then tries the next | `dig @first-nameserver` hangs | Fix or remove the dead resolver; `options timeout:1 attempts:2 rotate` |
| Fails only for some names, usually big ones | Truncated UDP answer and TCP 53 blocked | `dig +notcp` shows `tc` flag; `dig +tcp` times out | Allow TCP 53 |
| SERVFAIL for one domain everywhere | DNSSEC validation failure or broken delegation | `dig +cd` (checking disabled) succeeds; `dig +trace` stops at a referral | Fix DS/DNSKEY mismatch or NS records |
| Users sent to a distant region | Resolver far from user and no ECS | `dig +subnet=` gives a different answer | Use anycast for proximity, or accept and measure |
| Failover "took 20 minutes" with TTL 60 | Health-check detection time plus clients ignoring TTL plus live connections | Compare record change time with traffic shift | Do not rely on DNS alone for fast failover |

The debugging method is always the same: ask the authoritative server directly (is the source of truth
right?), then ask the recursive resolver the client uses (is a cache stale?), then ask the client's OS
(is `/etc/hosts`, the search path or a local cache interfering?).

## Trade-offs

**Short vs long TTL.** A short TTL (30 to 60 seconds) lets you move traffic quickly and costs more
queries, more resolver latency on cache misses, and more exposure when your DNS provider has an
outage, because caches empty quickly. A long TTL (an hour or more) is the opposite. A defensible
default: 300 seconds for names in front of load balancers, 60 seconds for names you fail over by DNS,
hours or days for NS records. Lower the TTL a full old-TTL period before a planned migration.

**DNS-based steering vs anycast.** DNS steering is flexible (weights, geography, health) but slow and
approximate, because you control neither the caches nor the resolver's location. Anycast is fast and
exact about network proximity but gives you no per-user control. Large edges use both: anycast to
reach the nearest point of presence, DNS to choose between products or regions.

## Common misconceptions

- **"DNS propagates."** Caches expire. Nothing is pushed.
- **"The browser asks the root servers."** The recursive resolver does, rarely, and caches the result.
- **"A TTL of 60 means failover in 60 seconds."** Add health-check detection, clients that hold
  answers longer, and connections that are already open.
- **"Round-robin DNS is load balancing."** Clients and resolvers reorder and cache answers. It
  spreads load roughly and does nothing about a dead address.
- **"HSTS is a redirect."** With HSTS the browser never sends the HTTP request. A server-side 301 from
  HTTP to HTTPS still exposes the first request.

## Sources

- RFC 1034 and RFC 1035, Domain names: concepts and implementation. <https://www.rfc-editor.org/rfc/rfc1035>
- RFC 2308, Negative Caching of DNS Queries. <https://datatracker.ietf.org/doc/html/rfc2308>
- RFC 7871, Client Subnet in DNS Queries. <https://datatracker.ietf.org/doc/html/rfc7871>
- RFC 8305, Happy Eyeballs Version 2. <https://www.rfc-editor.org/rfc/rfc8305.html>
- RFC 9460, Service Binding and Parameter Specification via the DNS (SVCB and HTTPS records). <https://datatracker.ietf.org/doc/html/rfc9460>
- RFC 6797, HTTP Strict Transport Security. <https://www.rfc-editor.org/rfc/rfc6797>
- `resolv.conf(5)` manual page. <https://man7.org/linux/man-pages/man5/resolv.conf.5.html>
- Happy Eyeballs v3 draft status. <https://datatracker.ietf.org/doc/draft-ietf-happy-happyeyeballs-v3/>
