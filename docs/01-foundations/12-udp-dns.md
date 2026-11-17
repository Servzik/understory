# A12 UDP and DNS in depth

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-11-17
**Prerequisites:** [A10](10-ip-routing-nat.md), [A11](11-tcp.md). [B1](../02-life-of-a-request/01-client-and-dns.md)
covers the resolution path for a browser request; this chapter goes underneath it.

**Progress**

- [ ] I can explain every flag in a `dig` header and what `aa`, `tc` and `ra` tell me about where an answer came from
- [ ] I can say how long a cached answer, and a cached "does not exist", will be served after a change
- [ ] I ran the lab, did at least two break-it exercises, and can explain every PASS line
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check without looking

## Why this exists

Almost every connection starts with a name lookup, and DNS is the one dependency every service shares.
When it is slow, everything is slow by its timeout; when it is wrong, traffic goes to the wrong place
for at least its TTL; when it is down, everything that has not cached an answer is down. DNS runs
mostly over UDP, which has none of TCP's handshakes, retransmissions or congestion control, so the
DNS client libraries supply their own timeouts and retries, and those defaults (five seconds, search
lists, `ndots`) are behind a large share of "mysterious" latency in containers and Kubernetes.

## Mental model

DNS is a distributed, read-mostly database with **no invalidation**. Owners publish records on
authoritative servers. Everyone else reads them through caches, and every answer carries a TTL that
says how long a cache may keep it. A change is therefore never pushed: each cache keeps the old copy
until its TTL runs out. A "does not exist" answer is cached too.

There are three roles, and one machine can play several:

| Role | Does | Example |
|---|---|---|
| **Stub resolver** | Asks one question, follows the local configuration (`/etc/resolv.conf`), waits | glibc or musl inside every process |
| **Recursive resolver** | Walks the hierarchy on the stub's behalf and caches everything it learns | Unbound, BIND, CoreDNS forwarding, 1.1.1.1, the VPC resolver |
| **Authoritative server** | Answers for zones it owns; does not recurse | BIND, NSD, Route 53, Cloud DNS |

Where the analogy of "a database with caches" breaks: the caches are not yours. Resolvers at ISPs,
inside partners' networks and inside every client process keep your data for as long as they choose
within your TTL (and some ignore it).

The lab's network (every example below comes from it):

```text
  client 10.3.0.10 ─┐                 resolver = Unbound 1.26 (recursive, caching), sends lab.test queries to auth
  resolver 10.3.0.2 ├─ bridge         auth     = BIND 9.20 (authoritative for lab.test, recursion off)
  auth 10.3.0.53 ───┘                 client   = glibc 2.41 stub resolver
```

## How it actually works

### UDP: what DNS is built on

UDP adds just two things to IP: port numbers and a checksum. There is no connection, no ordering, no
retransmission and no congestion control. A datagram arrives whole or not at all. That suits DNS: one
small question, one small answer, and the client retries if nothing comes back. The consequences
carry through the rest of this chapter:

- **The client owns reliability.** Retries and timeouts are set by the stub resolver's configuration,
  not by a kernel protocol. glibc's defaults are 5 seconds and 2 attempts.
- **Size is fragile.** An IPv4 datagram larger than the path MTU is fragmented (by the sender, or by a
  router if fragmentation is allowed; IPv6 routers never fragment), and fragments are often dropped by
  firewalls or abused to inject forged data. A dropped fragment does not produce a truncation flag; the
  client just times out. Modern DNS avoids fragments by keeping UDP answers to about 1232 bytes (the
  figure agreed at DNS Flag Day 2020, and what BIND advertised in the lab: `udp: 1232`) and falling back
  to TCP for anything larger. glibc's stub resolver does not use EDNS at all unless `options edns0` is
  set, so by default it accepts only 512-byte UDP answers; anything bigger (about 30 A records) is
  truncated and retried over TCP.
- **The source address is not verified.** With no handshake, an attacker can send queries with a
  victim's address as the source, and the answers go to the victim. A small query that produces a large
  answer is an **amplification** attack; open resolvers on the internet are the classic reflector.
  Defences: no open resolvers, response rate limiting on authoritative servers, minimal answers to
  `ANY` queries (RFC 8482), and network operators filtering spoofed sources (BCP 38).
- **Answers can be forged.** An off-path attacker who guesses the query's 16-bit ID and source port can
  slip in a fake answer first and poison a cache. Resolvers randomise both (and some randomise the
  letter case of the name, "0x20"), and DNSSEC makes forgery detectable.
- **Stateful middleboxes still track it.** Connection tracking and NAT keep UDP "connections" with
  timeouts (30 seconds for a one-off exchange on Linux). A DNS server answering tens of thousands of
  queries per second through conntrack fills the table; busy resolvers usually exempt port 53 from
  tracking (`NOTRACK` in the `raw` table). It is also the root of the Kubernetes DNS race in
  [B6](../02-life-of-a-request/06-failures-and-timing.md#10-the-five-second-dns-delay).

QUIC (A14) is the other big protocol on UDP: it rebuilds reliability and congestion control in user
space, and DNS can run over it too (DNS over QUIC, RFC 9250, UDP port 853).

### The DNS message, read through `dig`

Every query and answer has the same layout: a 12-byte header, then the question, answer, authority and
additional sections. `dig` prints the header flags, and they tell you where an answer came from. From
the lab, asking the authoritative server directly and then the resolver (real output):

```text
@10.3.0.53 (authoritative):  flags: qr aa;     ANSWER: 1   www.lab.test.  60  IN  A  192.0.2.10
@10.3.0.2  (resolver):       flags: qr rd ra;  ANSWER: 1   www.lab.test.  60  ...   then 57 three seconds later
```

| Flag | Meaning | What it tells you |
|---|---|---|
| `qr` | This is a response | |
| `aa` | Authoritative answer | The responder claims authority for the name: normally the zone's own server, but a resolver's locally configured zones answer with `aa` too (the lab's first run shows one) |
| `rd` | Recursion desired (set by the asker) | The client asked the server to do the walking |
| `ra` | Recursion available | The server is a recursive resolver |
| `tc` | Truncated | The answer did not fit; ask again over TCP |
| `ad` | Authenticated data | A validating resolver checked the DNSSEC signatures |
| `cd` | Checking disabled | The asker wants the answer even if validation fails (a debugging tool) |

And the status (`rcode`) in the header line: `NOERROR`, `NXDOMAIN` (the name does not exist),
`SERVFAIL` (the resolver could not get an answer: broken delegation, DNSSEC failure, unreachable
authoritative servers), `REFUSED` (policy: this server will not answer you). Because SERVFAIL covers so
many causes, newer resolvers can attach an **Extended DNS Error** (RFC 8914) that says which, for
example `EDE: 6 (DNSSEC Bogus)`; `dig` shows it when present. Unbound only sends them with `ede: yes`.

### Resolution: what the recursive resolver does

For a name it has not cached, a resolver starts from the most specific cached delegation it knows,
ultimately the root servers (whose addresses ship with the resolver as "root hints"), and follows
**referrals**: each server answers "I do not have that, but these name servers are responsible for
the next part", until it reaches the zone's authoritative servers. When a zone's name servers are inside
the zone itself (`ns1.lab.test` serving `lab.test`), the parent includes their addresses in the referral
(**glue records**), or the resolver could never reach them.

Two refinements matter in practice. **QNAME minimisation** (RFC 9156) makes the resolver send each
server only as much of the name as it needs (the root sees `test.`, not `api.partner.test.`), which
improves privacy and occasionally breaks badly behaved authoritative servers. And resolvers cache the
delegations as well as the answers, so after warming up they almost never talk to the root.

The lab replaces the walk with a **stub zone**: Unbound sends `lab.test` questions, without the
recursion-desired flag, straight to the authoritative BIND server. (A **forward zone** is different: it
sends the question to another *recursive* resolver, as enterprise resolvers often do for internal
domains.) One real gotcha appeared on the first run: Unbound answered every `lab.test` question itself,
with the `aa` flag and no answer, because `.test` is a special-use name (RFC 6761) and Unbound serves its
own empty zones for those by default (`localhost`, `test`, `invalid`, `onion`, `home.arpa` and some
reverse zones among them). `local-zone: "test." nodefault` fixed it. Other reserved names have their own
traps: `.local` belongs to multicast DNS (RFC 6762), which some systems try before unicast DNS.

### Caching, TTLs and why changes are slow

**Positive caching.** The resolver returned the authoritative TTL of 60 and then counted it down: 57
three seconds later, with a query time of 0 ms. When the lab changed `www` at the source, the
authoritative server answered `192.0.2.99` at once while the resolver kept serving `192.0.2.10`, and was
still serving it six seconds later. Over the same six seconds a record with a 5-second TTL did pick up
its change. Nothing was "propagating"; one cache was simply holding a copy.

**Negative caching.** The lab looked up `new.lab.test` before it existed, got `NXDOMAIN`, then created
it. The answer carried the zone's SOA record with a TTL of 20:

```text
status: NXDOMAIN
lab.test.   20   IN   SOA   ns1.lab.test. admin.lab.test. 2 3600 600 86400 20
the name existed at the source immediately, but the resolver kept answering NXDOMAIN for 20.43 s more
```

The negative TTL is the smaller of the SOA record's own TTL and its last field (RFC 2308). Keep it
modest, and create names before anything asks for them.

**NXDOMAIN versus NODATA.** Asking for an AAAA record of `www` (which exists, with only an A record)
returned `NOERROR` with zero answers: **NODATA**. Asking for `nosuch.lab.test` returned **NXDOMAIN**.
Both are cached negatively, but they mean different things: a client that treats NODATA for AAAA as
"name does not exist" breaks dual-stack lookups.

**Serving stale.** Resolvers can be configured to keep serving an expired answer for a while if the
authoritative servers stop responding (RFC 8767). It is off by default in Unbound and BIND, but large
public resolvers use it, so an authoritative outage becomes stale-but-working answers, and a record can
outlive its TTL.

**Changing DNS provider.** The delegation itself is cached: NS records at the parent zone typically have
TTLs of a day or two, so moving a domain to new authoritative servers means running both old and new,
with identical data, for at least that long. DS records for DNSSEC have the same property.

**Caches you do not control.** Besides recursive resolvers: `systemd-resolved` and `nscd` on hosts,
CoreDNS (the Corefile that Kubernetes installs sets `cache 30`, which capped the TTL to 30 seconds in the
Part B lab), the language runtime
(the JVM, for example, keeps its own cache of successful lookups, controlled by the
`networkaddress.cache.ttl` security property), and connection pools that never reconnect.

### The stub resolver: where most of the latency is

The stub resolver is a library inside each process. Its behaviour is set by `/etc/resolv.conf`, and it
differs between C libraries.

**Search domains and `ndots`.** A name with fewer dots than `ndots` is tried with each search domain
appended before it is tried as written. With Kubernetes-style settings (`search team.lab.test
lab.test`, `ndots:5`), the lab captured what the glibc client actually sent:

```text
getent ahostsv4 www.lab.test          A? www.lab.test.team.lab.test.   A? www.lab.test.lab.test.   A? www.lab.test.
with ndots:1, same name:              A? www.lab.test.
```

Three queries for one lookup, two of them guaranteed to fail; `ndots:1` made it one. Each query was only
for A because `ahostsv4` asks for IPv4; a normal `getaddrinfo` asks for A and AAAA (unless
`AI_ADDRCONFIG` drops AAAA on a host without IPv6), doubling every number.

What happens when the name does not exist was measured too, with `ndots:1` and the answer codes
captured:

```text
nope.lab.test (NXDOMAIN):        ?nope.lab.test. =NXDomain  ?nope.lab.test.team.lab.test. =NXDomain  ?nope.lab.test.lab.test. =NXDomain
api.partner.test (SERVFAIL):     ?api.partner.test. =ServFail  ?api.partner.test. =ServFail  ?...team.lab.test. =NXDomain  ?...lab.test. =NXDomain
```

So in **glibc**, a name that does not resolve walks the whole search list even when it has enough dots;
`ndots` only decides whether the absolute name goes first or last. And a SERVFAIL is retried (the
duplicated query) before glibc moves on. **musl differs here:** a name with at least `ndots` dots is
never tried with the search domains.

**Timeouts and dead servers.** glibc tries name servers in order (at most three), waits `timeout`
seconds (default 5) for each, and makes `attempts` passes (default 2). How long a dead first server
costs depends on how it is dead. Measured in the lab, with a working server second:

| First nameserver | Lookup took | Why |
|---|---|---|
| Address nobody owns on the local subnet | 3.07 s | ARP gives up after `mcast_solicit` (3) probes `retrans_time_ms` (1000 ms) apart; because glibc `connect()`s its UDP socket, the kernel's "host unreachable" reaches it at once. Off-link, a router's ICMP host-unreachable has the same effect; in a cloud VPC an unused address is usually just silent (5 s) |
| A host that silently drops DNS (firewall, overload, black-holed route) | 5.01 s | glibc waits its full timeout |
| A host that answers ICMP port unreachable | 0.00 s | The refusal comes back at once |
| A silent host, with `options timeout:1` | 1.01 s | The timeout is the whole penalty |

So "every lookup takes exactly 5 seconds" means a server that is reachable but silent. And it is every
lookup: glibc keeps no memory of which servers failed, so each new lookup starts with the dead one
again. `options timeout:1 attempts:2` and `rotate` (spread queries over servers) limit the damage, at a
price: a resolver that is merely slow (over a second) now gets duplicate queries. Removing the dead
server fixes it.

**Other glibc options worth knowing:**

- `single-request` sends the A and AAAA queries one after the other instead of in parallel, which avoids
  the conntrack race in B6 at the cost of one extra round trip per lookup.
- `single-request-reopen` keeps the two queries in parallel on one socket, and only if a reply goes
  missing does it close the socket and retry from a new one. The first loss still costs a timeout, so it
  softens the race rather than avoiding it.
- `use-vc` forces TCP.
- `edns0` lets glibc advertise a larger UDP size than 512 bytes.
- `trust-ad` passes on the resolver's `ad` flag. It is off by default because the path from the stub to
  the resolver is not authenticated, so the flag could have been forged on the way.

**musl (Alpine) is different:** it sends each query to all configured name servers in parallel and
takes the first reply, whatever it says. A dead server costs nothing, but mixing an internal resolver
with a public one gives intermittent NXDOMAIN for internal names, whenever the public one answers first.
It ignores most of the options above and never applies the search list to names with at least `ndots`
dots. It only gained TCP fallback for truncated answers in musl 1.2.4 (Alpine 3.18); before that, a
truncated answer was used as it was, so large answers came back incomplete or failed.

### Big answers: truncation and TCP

When an answer does not fit the UDP size the client advertised, the server sends what fits with the
`tc` flag set and the client retries over TCP. The lab's 2 KB TXT record:

```text
UDP only, 512-byte buffer:     flags: qr tc rd ra   (tc = truncated)
normal dig (falls back to TCP): status: NOERROR, MSG SIZE rcvd: 2061
TCP port 53 blocked from the client:  small name: 192.0.2.10    big name: no servers could be reached
```

That last pair is a classic production failure: a firewall rule or security group that allows "DNS" as
UDP 53 only works for every small answer and breaks only the large ones (many A records behind a load
balancer, long TXT records for domain verification, DNSSEC-signed answers). With glibc's default
512-byte limit it bites earlier than you would expect. TCP support is mandatory for DNS (RFC 7766), and
firewalls must allow both.

**Containers copying the host's resolver.** On hosts running systemd-resolved, `/etc/resolv.conf` points
at `127.0.0.53`, a listener on the host's loopback. A container that copies that file gets an address
that, inside its own network namespace, is nobody. Container runtimes and the kubelet detect this and use
the upstream file (`/run/systemd/resolve/resolv.conf`) instead; custom setups that copy the file by hand
break.

### DNSSEC in one section

DNSSEC proves that an answer is the one the zone owner published, unmodified. Each zone signs its
records (`RRSIG`) with its key (`DNSKEY`); the parent zone publishes a hash of that key (`DS`), signed
by the parent's key, and so on up to the root, whose key resolvers have built in. A validating
resolver checks the chain and sets the `ad` flag on success. On failure it returns `SERVFAIL`, which is
indistinguishable from an outage unless you retry with `+cd` (checking disabled): if the answer comes
back with `+cd`, validation is what failed.

What DNSSEC does not do: encrypt anything (everyone can still see the queries), protect the last hop
from resolver to stub (that is DoT or DoH), or help if the zone's own signing is broken. The common
failure is operational: an expired signature or a key rolled at the child without updating the `DS` at
the parent, which takes the whole zone offline for validating resolvers. The lab's zone is unsigned
(`domain-insecure: "lab.test"` in Unbound).

### Encrypted DNS: DoT and DoH

Classic DNS between stub and resolver is plain text on UDP 53. **DNS over TLS** (RFC 7858, TCP 853)
and **DNS over HTTPS** (RFC 8484, port 443) encrypt that hop. DoH is indistinguishable from other HTTPS
traffic, which is good for user privacy and awkward for enterprises that rely on inspecting or
redirecting DNS: browsers that use their own DoH resolver bypass internal DNS, split-horizon zones and
DNS-based filtering unless policy disables it.

## Hands-on

```bash
bash labs/03-networking-fundamentals/run-a12.sh        # builds a small lab image once; 14 checks
```

Commands to know:

```bash
dig name                         # through your configured resolver: status, flags, TTL, which server answered
dig @server name +norecurse      # ask an authoritative server directly; expect 'aa'
dig +trace name                  # do the walk yourself from the root
dig name +short ; dig -x 1.2.3.4 # just the answer ; reverse lookup
dig name +cd                     # retry with DNSSEC checking disabled (SERVFAIL diagnosis)
dig name TXT +notcp +bufsize=512 # force a small UDP answer to see truncation
getent ahosts name               # what applications get, through glibc and /etc/nsswitch.conf
resolvectl query name ; resolvectl statistics    # systemd-resolved hosts
tcpdump -ni any 'port 53'        # what the stub really sends
```

Break-it exercises (predict first; details on the [lab page](../labs/networking-fundamentals.md)):

1. Lower the zone's negative TTL from 20 to 2 and re-time section 4.
2. Put a silent server first and a working one second, then add `options rotate`. How often does a lookup
   now take 5 seconds?
3. Set `ndots:5` and look up a name with a trailing dot (`www.lab.test.`). How many queries?
4. Remove `local-zone: "test." nodefault` from the Unbound configuration and query `www.lab.test` through
   the resolver. Read the flags: who answered?

## How it breaks and how to debug it

Debug in this order: the **source of truth** (`dig @authoritative name +norecurse`: is the record
right?), the **resolver** the client uses (`dig @resolver name`: is a cache stale or is resolution
failing?), the **client** (`getent ahosts name` and `/etc/resolv.conf`: search path, `ndots`, server
order, `/etc/hosts`), the **path** (`tcpdump port 53`: are queries leaving, are answers coming back,
over UDP and TCP).

| Symptom | Mechanism | Evidence | Fix | Prevention |
|---|---|---|---|---|
| Lookups take exactly 5 s, then succeed | First nameserver reachable but silent | `dig @first` hangs; capture shows no reply | Remove or fix it; `options timeout:1 rotate` | Monitor each resolver individually |
| Lookups take about 3 s | First nameserver address unreachable with an error: nothing answers ARP for it on the local subnet, or a router returns host-unreachable | `ip neigh` shows it `FAILED`; ICMP errors in a capture | Fix the address | Configuration management |
| Internal names randomly NXDOMAIN on Alpine images | musl asks all servers at once and takes the first reply; a public resolver listed next to the internal one answers first | Capture shows two servers answering differently | List only resolvers that know the internal zones | Standard resolver config per environment |
| Large answers time out instead of falling back to TCP | Fragmented UDP answer dropped on the path; no `tc` ever arrives | Capture shows fragments leaving the server, nothing arriving | Lower the server's EDNS buffer size to 1232 | Flag Day 2020 defaults |
| Change made, some clients still get the old answer | Cached answer within its TTL; stale serving; clients that cache forever | Falling TTL from the resolver; old value from `getent` | Wait; restart long-lived clients | Lower TTL before planned changes |
| New name "does not exist" for a while | Negative caching of an earlier NXDOMAIN | SOA in the authority section, with its TTL | Wait out the negative TTL | Create names before use; modest SOA minimum |
| Only some names fail; they have big answers | TCP 53 blocked; old musl without TCP fallback | `tc` flag over UDP; TCP query times out | Allow TCP 53; newer base image | Firewall templates allow both |
| `SERVFAIL` for one domain from validating resolvers | DNSSEC chain broken: expired signatures, DS/DNSKEY mismatch | `dig +cd` succeeds where `dig` fails | Fix signing or the DS record at the parent | Monitor signature expiry |
| `SERVFAIL` everywhere for a domain | Delegation broken: wrong NS, missing glue, authoritative servers down | `dig +trace` stops at a referral | Fix NS and glue at the parent | Health checks on authoritative servers |
| External lookups slow inside containers, internal fast | `ndots:5` search expansion | Capture shows suffixed names first | Trailing dot, lower `ndots`, connection reuse | Defaults in base images or pod specs |
| Every lookup slow on a busy node | Resolver overloaded or conntrack race on parallel A/AAAA | Resolver latency; `insert_failed` | NodeLocal DNSCache; more resolver capacity | Capacity planning for DNS |
| Internal name works by `dig`, not by the application | `dig` ignores `/etc/hosts`, `nsswitch.conf` and the search path | `getent` disagrees with `dig` | Debug with `getent` | Know which tool asks which way |

## Trade-offs and alternatives

- **TTL length.** Short TTLs (30 to 60 s) allow fast moves and cost query volume, resolver latency on
  misses and more exposure to authoritative outages; long TTLs are the opposite. Default: 300 s for
  most records, 60 s for anything you fail over by DNS, hours for NS and records that never move.
  Lower it a full old-TTL in advance of planned changes.
- **One resolver or several, and which order?** Two or three diverse resolvers protect against one
  failing, but glibc's sequential behaviour means a silent first one costs every lookup 5 s. A local
  caching resolver on each host or node (systemd-resolved, NodeLocal DNSCache) removes the network round
  trip and, in Kubernetes, the conntrack race; the failure mode moves to the cache's own upstreams, and
  the cache becomes a single point of failure on each node (a NodeLocal DNSCache restart briefly breaks
  every pod's lookups on that node), so run it with care and monitor it.
- **Internal domain names.** Two defensible choices: a subdomain of a domain you own
  (`corp.example.com`), which can also get public certificates and works from anywhere, or the
  `.internal` top-level domain, which ICANN reserved for private use in 2024 and will never be delegated.
  Avoid `.local` (multicast DNS), `.test` and other special-use names (resolver defaults intercept them),
  and invented suffixes (they can become real top-level domains).
- **DoH in the enterprise.** User privacy against operational control. Most companies disable browser
  DoH on managed devices or point it at their own resolver.

## Production concerns

- **Capacity.** Resolvers are a shared dependency with fan-in from every service. Measure query rate,
  cache hit ratio, latency and `SERVFAIL` rate; plan for `ndots`-style amplification.
- **Failure domain.** An authoritative DNS outage takes every name with it once caches expire; use two
  independent providers or anycast authoritative service for critical zones, and keep TTLs long enough
  to ride out a short outage.
- **Security.** Do not run open resolvers (amplification); restrict zone transfers; restrict who can
  update records (registrar lock, change review), because DNS hijack bypasses everything else.
- **Observability.** Resolver logs (sampled), per-resolver latency from clients, and synthetic lookups of
  critical names from several networks.

## Common misconceptions

- **"DNS propagates."** Caches expire; nothing is pushed.
- **"A TTL of 60 means everyone switches in 60 seconds."** Plus negative caches, serve-stale, clients
  that ignore TTLs, and open connections.
- **"DNS is UDP only."** TCP is mandatory and needed for large answers.
- **"`ndots` only affects names without dots."** It affects every name with fewer dots than the setting,
  and a name that does not exist walks the search list regardless.
- **"DNSSEC encrypts DNS."** It authenticates. Encryption is DoT or DoH.
- **"`dig` shows what my application sees."** `dig` talks to DNS directly; applications go through
  `nsswitch.conf`, `/etc/hosts` and the search path. Use `getent`.
- **"A dead DNS server always costs 5 seconds."** It depends on how it is dead: measured 0, 3 or 5 s.

## Interview section

### Say it out loud (about 60 seconds)

> DNS is a cached, distributed database with no invalidation. A stub resolver in each process reads
> `resolv.conf`, applies the search list and `ndots`, and asks a recursive resolver, which walks from
> the root through referrals to the authoritative servers and caches every answer for its TTL, including
> negative answers for the SOA's negative TTL. So a change is never pushed; each cache holds the old copy
> until it expires. It runs over UDP, so the client handles retries: glibc waits five seconds per server,
> which is where exactly-five-second delays come from, and answers too big for UDP are truncated and
> retried over TCP, so firewalls must allow TCP 53. In `dig`, the `aa` flag means the answer came from the
> zone's own server and `ra` means a recursive resolver. DNSSEC authenticates answers and fails as
> SERVFAIL; DoT and DoH encrypt the last hop.

### Fundamental

**Q1. Walk me through what happens when a resolver with an empty cache resolves `api.example.com`.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the iterative walk and the role of each server.

**Strong answer.** The resolver asks a root server, which does not know the answer but refers it to the
`.com` servers; it asks one of them and is referred to `example.com`'s name servers, with glue addresses
if those servers are inside the zone; it asks one of those, which answers authoritatively with the record
and a TTL. The resolver caches the answer and every referral, so the next lookup in `example.com` goes
straight to its servers. With QNAME minimisation it only tells each server as much of the name as that
server needs.

**Follow-ups.** *What are glue records for?* Breaking the circularity when a zone's name servers are
named inside the zone. *How do you see the walk?* `dig +trace`.

**Weak answer:** "It asks the DNS server and gets the IP."

</details>

**Q2. What do the `aa`, `ra` and `tc` flags tell you?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** reading a DNS answer, the core debugging skill.

**Strong answer.** `aa` means the answer came from an authoritative server for the zone, not a cache;
`ra` means the server offers recursion, so it is a resolver; `tc` means the answer was truncated to fit
UDP and the client should retry over TCP. In the lab, the authoritative server answered `qr aa` and the
resolver `qr rd ra` with a TTL counting down from cache.

**Follow-ups.** *And `ad`?* The resolver validated DNSSEC. *What does SERVFAIL plus a good answer with
`+cd` mean?* DNSSEC validation is failing.

**Weak answer:** "`aa` means the answer is correct (or validated)": it only means the responder claims
authority; validation is the `ad` flag.

</details>

### Senior

**Q3. Every request from one service has an occasional extra 5 seconds of latency. Walk me through it.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** turning a precise delay into a mechanism.

**Strong answer.** Exactly 5 seconds is glibc's resolver timeout. Something is making a DNS query go
unanswered and be retried. Candidates: a first nameserver in `resolv.conf` that is reachable but silent
(every lookup that reaches it pays 5 s); a dropped UDP query, classically the conntrack race when A and
AAAA are sent in parallel from one socket through a NAT; an overloaded resolver dropping queries. I would
compare `getent` timings with and without each nameserver, capture port 53 to see the unanswered query
and its retry, and check conntrack `insert_failed` on the node. Fixes: remove or fix the bad server;
`options single-request` (A then AAAA, at the cost of a round trip) for the conntrack race; a node-local
caching resolver that avoids NAT for DNS. `options timeout:1` shrinks the penalty but makes a resolver
that is merely slow receive duplicate queries.

**Follow-ups.** *What if it is 3 seconds?* The first server's address returns an error rather than
silence: on the local subnet nothing answers ARP for it, or a router sends host-unreachable. *What if the
image is Alpine?* musl queries all servers in parallel, so a dead server does not cost 5 s, but it does
not support the `single-request` options.

**Weak answer:** "The network is slow."

</details>

**Q4. You lowered a record's TTL to 60 and changed it, but some clients used the old address for an
hour. Why?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** understanding of every cache in the path.

**Strong answer.** Lowering a TTL only takes effect once the old, longer TTL has expired in every cache:
anyone who cached the record under the old TTL keeps it for that long. So the TTL has to be lowered at
least one old TTL before the change. Beyond that: some resolvers serve stale answers or enforce a minimum
TTL, some runtimes cache in-process for their own duration, and long-lived connections never look the
name up again. I would check which: the client's resolver with `dig` (TTL counting down from the old
value?), the application's own cache, and whether the old connections were still open.

**Follow-ups.** *How do you make a cut-over safe?* Lower the TTL a full old-TTL in advance, keep the old
target serving until traffic drains, then raise the TTL. *What about negative answers?* A name queried
before it existed is cached as NXDOMAIN for the SOA's negative TTL.

**Weak answer:** "DNS takes time to propagate."

</details>

### Staff

**Q5. Design DNS for a company with 40 VPCs, Kubernetes clusters and an on-premises data centre. What
fails, and how do you make it boring?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** treating DNS as critical shared infrastructure.

**Strong answer.** I would name internal zones under a domain we own, served authoritatively from
managed private zones associated with every VPC, with forwarding rules between cloud and on-premises in
both directions through resolver endpoints, so that each environment resolves the other's names without
hairpinning through the internet. Every host and node gets a local caching resolver (systemd-resolved,
NodeLocal DNSCache), which removes the network hop and the conntrack race and cuts query volume, at the
price of one more component per node to keep healthy. In Kubernetes I would set `ndots` lower for workloads that mostly call external names
and push connection reuse. TTLs: 300 seconds by default, shorter only for records we fail over. Failure
analysis: resolver endpoints per zone and region so one zone's loss does not stop resolution; two
providers or anycast for public authoritative zones; monitoring per resolver and synthetic lookups of
critical names. And change control on records and registrar settings, because a bad DNS change is a
company-wide outage that caches then preserve.

**Follow-ups.** *What breaks first under load?* Per-interface query limits on the cloud resolver (the
AWS VPC resolver accepts 1024 packets per second per network interface), and CoreDNS CPU from `ndots`
amplification. *What are the design's own risks?* Conditional-forwarding loops between cloud and
on-premises resolvers, an on-premises outage breaking resolution of names the cloud forwards there,
split-horizon zones drifting apart, and node-local caches as a per-node single point of failure.
*How do you roll back a bad record?* You cannot recall cached answers; keep TTLs short for anything you
might need to revert quickly.

**Weak answer:** "Use Route 53."

</details>

More entries: [interview bank, networking](../interview-bank/networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Flags | `aa` authoritative, `rd` recursion desired, `ra` recursion available, `tc` truncated, `ad` validated, `cd` checking disabled |
| Rcodes | NOERROR, NXDOMAIN, SERVFAIL (Extended DNS Errors say why), REFUSED; NODATA = NOERROR, no answer, SOA in authority |
| Negative TTL | min(SOA TTL, SOA minimum field) (RFC 2308) |
| UDP size | ~1232 bytes advertised (Flag Day 2020); bigger → `tc` → TCP; TCP 53 mandatory |
| glibc | timeout 5 s, attempts 2, max 3 servers, tried in order, no memory of failures; 512-byte UDP unless `edns0`; `single-request` serialises A/AAAA; `rotate`, `use-vc` |
| musl | queries all servers in parallel; TCP fallback only from 1.2.4 |
| Dead first server (measured) | silent 5.0 s; unknown address on subnet 3.1 s; ICMP refusal 0 s |
| `ndots` | fewer dots → search list first; nonexistent names walk the list anyway |
| DNSSEC | RRSIG/DNSKEY/DS chain; failure = SERVFAIL; check with `+cd` |
| Encrypted DNS | DoT TCP 853 (RFC 7858); DoH 443 (RFC 8484) |

```bash
dig name ; dig @auth name +norecurse ; dig +trace name ; dig name +cd ; getent ahosts name ; tcpdump -ni any port 53
```

## Self-check

<details markdown="1"><summary>1. An answer has the `aa` flag and a TTL of 60. Another, for the same name, has no `aa` and a TTL of 37. Explain.</summary>

The first came from the authoritative server; the second from a cache that is counting the TTL down. If
that cache got the record directly from the source it has held it for 23 seconds; if it got it through
another cache (a forwarder chain), the record may already have been part-way through its TTL when it
arrived.

</details>

<details markdown="1"><summary>2. How long will a resolver keep answering NXDOMAIN for a name created right after someone looked it up?</summary>

For the negative TTL: the smaller of the zone's SOA record TTL and the SOA's minimum field. In the lab,
20 seconds (measured 20.4 s).

</details>

<details markdown="1"><summary>3. Why might a DNS-related failure affect only some names?</summary>

Answers too large for UDP are truncated and must be retried over TCP; if TCP 53 is blocked, or the client
library cannot fall back to TCP, only those names fail.

</details>

<details markdown="1"><summary>4. With `search a.example.com example.com` and `ndots:5`, what does looking up `api.partner.io` send?</summary>

`api.partner.io.a.example.com`, `api.partner.io.example.com`, then `api.partner.io`, each for A and AAAA:
six queries for one lookup.

</details>

<details markdown="1"><summary>5. `dig` resolves a name, but the application cannot. Give two reasons.</summary>

The application goes through glibc and `nsswitch.conf`, so `/etc/hosts`, the search path or a different
resolver order can change the result; or it uses its own resolver or cache (the JVM, a sidecar) that
`dig` bypasses.

</details>

<details markdown="1"><summary>6. A validating resolver returns SERVFAIL for a domain. What one command tells you whether DNSSEC is the cause?</summary>

`dig name +cd`: if the answer comes back with checking disabled, validation is failing.

</details>

## Sources

- RFC 768, User Datagram Protocol. <https://www.rfc-editor.org/rfc/rfc768>
- RFC 1034 and RFC 1035, Domain Names. <https://www.rfc-editor.org/rfc/rfc1035>
- RFC 2308, Negative Caching of DNS Queries. <https://www.rfc-editor.org/rfc/rfc2308>
- RFC 6891, Extension Mechanisms for DNS (EDNS(0)). <https://www.rfc-editor.org/rfc/rfc6891>
- RFC 7766, DNS Transport over TCP. <https://www.rfc-editor.org/rfc/rfc7766>
- RFC 9156, DNS Query Name Minimisation. <https://www.rfc-editor.org/rfc/rfc9156>
- RFC 8767, Serving Stale Data to Improve DNS Resiliency. <https://www.rfc-editor.org/rfc/rfc8767>
- RFC 6761, Special-Use Domain Names. <https://www.rfc-editor.org/rfc/rfc6761>
- RFC 4033, DNS Security Introduction and Requirements. <https://www.rfc-editor.org/rfc/rfc4033>
- RFC 7858, DNS over TLS. <https://www.rfc-editor.org/rfc/rfc7858>
- RFC 8484, DNS Queries over HTTPS. <https://www.rfc-editor.org/rfc/rfc8484>
- DNS Flag Day 2020 (EDNS buffer size). <https://www.dnsflagday.net/2020/>
- `resolv.conf(5)`. <https://man7.org/linux/man-pages/man5/resolv.conf.5.html>
- musl libc, functional differences from glibc. <https://wiki.musl-libc.org/functional-differences-from-glibc.html>
- Unbound documentation, `unbound.conf` (local zones). <https://unbound.docs.nlnetlabs.nl/en/latest/manpages/unbound.conf.html>
