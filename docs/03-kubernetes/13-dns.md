# C13 Cluster DNS and CoreDNS

**Reading time:** 25 minutes · **Priority:** P0 · **Last verified:** 2026-11-19
**Prerequisites:** [A12](../01-foundations/12-udp-dns.md) (resolvers, search lists and `ndots`, measured with
glibc outside Kubernetes), [B6](../02-life-of-a-request/06-failures-and-timing.md#5-ndots5-and-dns-storms)
(`ndots:5` storms and the five-second delay), [C12](12-services.md) (Services and kube-proxy).

**Progress**

- [ ] I can read a pod's `/etc/resolv.conf` and say what each `dnsPolicy` produces
- [ ] I can count the queries one lookup sends, and cut them
- [ ] I can name the records CoreDNS serves for Services, headless Services and StatefulSet pods
- [ ] I can explain what happens when CoreDNS is down, and what NodeLocal DNSCache changes
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Every connection a pod makes by name starts with DNS, so cluster DNS is both on the critical path and a
shared dependency of every workload. Its defaults (three search domains and `ndots:5`) multiply queries,
its failure modes surprise people (fast failures, slow failures, partial answers from caches), and its
records are the contract for headless Services and StatefulSets. Interviewers ask "why ndots 5?" and
"what happens when CoreDNS dies?" because the answers show whether you have looked at the queries.

## Mental model

```text
pod ──/etc/resolv.conf (written by the kubelet from dnsPolicy)──▶ nameserver 10.96.0.10 (Service kube-dns)
   │  search <ns>.svc.cluster.local svc.cluster.local cluster.local; options ndots:5
   ▼
kube-proxy DNAT (C12)  ──▶  a CoreDNS pod
                             kubernetes plugin: answers cluster.local from its watch of Services and EndpointSlices
                             forward plugin: everything else to the node's resolver
                             cache, loop, health, ready, reload, prometheus, errors (log when enabled)
   with NodeLocal DNSCache: the same 10.96.0.10 is answered by a cache on the node (hostNetwork DaemonSet);
   on a miss it asks CoreDNS over TCP for cluster names and the node's own resolvers for everything else
```

## How it actually works

### The cluster's DNS setup (measured)

kind 1.37 runs CoreDNS v1.14.6, two replicas, behind the Service `kube-dns` at `10.96.0.10`; the kubelet's
configuration has `clusterDNS: [10.96.0.10]` and `clusterDomain: cluster.local`. The Corefile kubeadm
installed:

```text
.:53 {
    errors
    health { lameduck 5s }
    ready
    kubernetes cluster.local in-addr.arpa ip6.arpa {
       pods insecure
       fallthrough in-addr.arpa ip6.arpa
       ttl 30
    }
    prometheus :9153
    forward . /etc/resolv.conf { max_concurrent 1000 }
    cache 30 {
       disable success cluster.local
       disable denial cluster.local
    }
    loop
    reload
    loadbalance
}
```

What each line does: `kubernetes` answers `cluster.local` (and reverse lookups for cluster ranges) from
its own watch of the API, `pods insecure` answers dashed-IP pod names without checking that the pod exists,
`ttl 30` sets the TTL of those answers (kubeadm's choice; the plugin's default is 5 s); `forward` sends other names to the resolvers in the CoreDNS pod's
`/etc/resolv.conf` (the node's, here Docker's `192.168.65.254`); `cache 30` caches forwarded answers for
up to 30 s, but this Corefile disables caching for `cluster.local` (kubeadm's template does so without a
stated reason; presumably because the `kubernetes` plugin already answers from memory); `health` (with a 5 s lame-duck delay on shutdown) and `ready` feed the pod's probes;
`loop` stops CoreDNS if it detects it is forwarding to itself; `reload` picks up ConfigMap changes (the
lab's `log` addition took effect without a restart); `loadbalance` shuffles the order of A records.

### What each dnsPolicy writes (measured)

| Pod | `dnsPolicy` | `/etc/resolv.conf` |
|---|---|---|
| ordinary pod | `ClusterFirst` (the default) | `search c13.svc.cluster.local svc.cluster.local cluster.local`, `nameserver 10.96.0.10`, `options ndots:5` |
| with `dnsConfig` option `ndots: "1"` | `ClusterFirst` | the same, `options ndots:1` (dnsConfig merges) |
| `dnsPolicy: Default` | `Default` | the node's: `nameserver 192.168.65.254`, `options ndots:0` |
| `dnsPolicy: None` + `dnsConfig` | `None` | only what `dnsConfig` lists: `search example.internal`, `nameserver 192.0.2.53`, `options timeout:1` |
| `hostNetwork: true` | `ClusterFirst` | the node's (cluster DNS is not used for host-network pods unless asked) |
| `hostNetwork: true` | `ClusterFirstWithHostNet` | the cluster settings |

`Default` is not the default: it means "the node's DNS". DaemonSets on the host network that need Service
names must use `ClusterFirstWithHostNet`. With `ClusterFirst` the kubelet also appends the node's own search
domains (on clouds, for example `REGION.compute.internal`), so four to six search domains, and 10 to 14
queries per external lookup, are common in production; kind's nodes have none. `dnsConfig` is bounded: at
most three nameservers in total (the kubelet drops extras with a warning) and at most 32 search domains,
2048 characters together.

### The queries behind one lookup (measured)

With CoreDNS's `log` plugin on and one replica, the lab counted what one `getaddrinfo()` call in a glibc
pod (Debian trixie, glibc 2.41, via `getent ahosts`, which asks for both address families) really sent:

| Name looked up | Queries | What was asked |
|---|---|---|
| `example.com` | 8 | `example.com.c13.svc.cluster.local`, `.svc.cluster.local`, `.cluster.local`, then `example.com`, each A and AAAA |
| `example.com.` (trailing dot) | 2 | `example.com` A and AAAA |
| `web.c13.svc.cluster.local` (a Service's full name, no dot) | 8 | the same three suffixes appended first: 4 dots is fewer than 5 |
| `web.c13.svc.cluster.local.` | 2 | the name itself |
| `web` (short name, same namespace) | 2 | `web.c13.svc.cluster.local`, matched by the first search domain |
| `example.com` from a pod with `ndots:1` | 2 | the name itself, first |

**Why `ndots:5`?** So that partial names are tried against the cluster's search domains before the
outside world. `web.other-namespace.svc` has only two dots, so three would cover Service names; the five
covers SRV names such as `_http._tcp.web.other-namespace.svc` (four dots), which must also be searched
first. The cost lands on external names: every lookup of an internet host sends six failing queries first
(more with node search domains). Callers that set `AI_ADDRCONFIG` on an IPv4-only pod send A queries only,
so half as many (A12). Cuts: a trailing dot on names you build in config
(`api.example.com.`), `dnsConfig` with a lower `ndots` for pods that mostly call outside, fully qualified
internal names with the trailing dot, and connection reuse so lookups are rare. `ndots` only orders the
attempts in glibc (a name that fails as written still walks the search list), but musl never searches a
name with at least `ndots` dots, so under `ndots:1` a musl client cannot resolve `web.other-namespace`; the
pure Go resolver reads `resolv.conf` itself, and JVMs cache answers (30 s by default without a security
manager), so measure the client you run. Each failed query is cheap but not free: B6 shows the
load it puts on CoreDNS, and the conntrack race that turns parallel A and AAAA queries into five-second
delays on some kernels.

### The records (measured)

| Name | Answer |
|---|---|
| `web.c13.svc.cluster.local` | A, the ClusterIP (`10.96.129.179`), TTL 30 |
| `web-headless.c13.svc.cluster.local` | A for every ready pod behind the headless Service |
| `db-0.db.c13.svc.cluster.local` | A, the StatefulSet pod's own IP (pod name + headless Service `serviceName`) |
| `_http._tcp.web.c13.svc.cluster.local` | SRV `0 100 80 web.c13.svc.cluster.local.`: named port, target the Service |
| `_pg._tcp.db.c13.svc.cluster.local` | SRV to `db-0.db...` and `db-1.db...`: for a headless Service, one target per pod |
| `docs.c13.svc.cluster.local` (ExternalName) | CNAME `kubernetes.io.` (then its A records, fetched upstream) |
| `10-244-1-5.c13.pod.cluster.local` | A `10.244.1.5`, the dashed-IP pod record (`pods insecure`) |
| PTR for a pod IP | one name per Service selecting it: `10-244-1-5.web-headless...` and `10-244-1-5.web...` |
| `nosuch.c13.svc.cluster.local` | NXDOMAIN |
| `example.com` | forwarded and cached: TTL 30, then 25 five seconds later (28 then 23 in an earlier run); the node's resolver asked directly gave 99 and 110 in two runs, so the 30 is CoreDNS's `cache 30` cap |

A headless Service has no virtual IP, so clients get the pod list and choose (gRPC client-side balancing,
databases with their own discovery). StatefulSet pod names exist as long as the pod has an address in the
headless Service's EndpointSlice, so they resolve only while the pod is ready, unless the Service sets
`publishNotReadyAddresses: true` (what clustered databases bootstrapping their peers need). Dashed-IP pod
records are different: with `pods insecure` they answer for any IP. A PTR name such as
`10-244-1-5.web.c13.svc.cluster.local` for a ClusterIP Service does not resolve forward; endpoint names
exist only under headless Services.

### CoreDNS with no pods (measured)

With CoreDNS scaled to zero, the `kube-dns` Service had no endpoints, so kube-proxy's filter-table rule
`REJECT --reject-with icmp-port-unreachable` answered every DNS packet: a lookup failed in **0 to 1 ms**
(glibc exit code 2, `dig` "no servers could be reached"). Running applications kept their open connections; every
new connection by name failed at once. A **timeout** (glibc's default five seconds per attempt) needs
CoreDNS pods that exist but do not answer: overloaded, stuck, or with their upstream hanging, or packets
dropped on the way. Both are outages; the fast failure at least shows up quickly in error rates.

### NodeLocal DNSCache (measured)

NodeLocal DNSCache runs a CoreDNS-based cache (`k8s-dns-node-cache:1.26.8`) on every node as a
hostNetwork DaemonSet. In this setup (kube-proxy in iptables mode) it binds a link-local address
`169.254.20.10` **and the kube-dns IP `10.96.0.10`** on a dummy interface `nodelocaldns`, and adds
`NOTRACK` rules in the raw table so queries to those addresses skip conntrack and kube-proxy's DNAT and
reach the local cache. Pods keep `nameserver 10.96.0.10` and need no change. (With kube-proxy in IPVS mode
the cache cannot take over the Service IP, so the kubelet's `clusterDNS` is changed to the link-local
address instead.) The lab installed the upstream manifest from the v1.37.0 tag; the raw-table rules
appeared 60 to 61 s after the DaemonSet was ready, and until then queries still went to CoreDNS directly:
node-cache sets up only the interface at start and adds its iptables rules on the first tick of its
periodic check (`-syncinterval`, 60 s by default; sooner if it is given a CoreDNS pid file).
(kubernetes-sigs/node-local-dns, `cmd/node-cache/app/cache_app.go`.)

- **First lookup**: CoreDNS logged the A and AAAA queries arriving over **TCP from the node** (its IP, or
  its pod-network gateway address when CoreDNS runs on the same node), none from the pod: the cache
  forwards cluster names upstream with `force_tcp`, which also sidesteps the UDP conntrack race.
- **External names** do not reach CoreDNS at all: the cache's `.:53` block forwards them to the node's
  resolvers (or the `upstreamNameservers` of the `kube-dns` ConfigMap) over UDP. The lab looked up
  `example.org.` through the cache and CoreDNS saw 0 queries for it. So CoreDNS's `forward` settings and
  stub domains in its Corefile are bypassed; stub domains must also go into the node cache's configuration
  or the `kube-dns` ConfigMap.
- **Repeat**: a lookup 2 s later sent CoreDNS **0 queries**; the node answered from its cache (positive
  answers up to 30 s, negative answers 5 s in its `cluster.local` block). A lookup 8 s after the first
  sent **one AAAA query and no A query**: the empty AAAA answer had expired from the 5 s negative cache
  while the A answer was still cached. (A run that repeated after about 6 s saw the same single query.)
- **CoreDNS gone**: a name looked up just before still resolved, but slowly (1,005 and 1,006 ms in two runs, about
  6,010 ms in three others). The A answer was in the cache; the empty AAAA answer (the `kubernetes` plugin
  answers NOERROR with no data for a Service without IPv6) is kept only 5 s (`denial 9984 5`), so that
  half missed, and the cache's `forward` kept trying the dead upstream before answering; the exact delay
  depends on its retry and health-check timing, which the lab did not trace. A name not in the cache got
  SERVFAIL at once; 40 s later the cached name failed too. node-cache's Corefile has no `serve_stale`, so
  answers die at their TTL; CoreDNS's `cache` plugin can serve stale answers if outage tolerance matters.
  A node cache buys seconds, not a substitute for a healthy CoreDNS.

What it buys in production: far fewer queries to CoreDNS, no conntrack entries for pods' DNS queries
(the cache's own TCP connections to CoreDNS and UDP queries upstream are still tracked, but they are few),
no insert race for pods, lower latency for hits, and DNS that keeps working briefly
when CoreDNS is disrupted. Costs: one more DaemonSet on every node, more moving parts in the DNS path,
and a cache that can serve answers up to its TTL after a Service changes.

### Scaling and tuning CoreDNS

- **Replicas**: run at least two, spread across nodes and zones, with a PodDisruptionBudget; size by
  queries per second (`coredns_dns_requests_total`) and latency (`coredns_dns_request_duration_seconds`).
  The cluster-proportional autoscaler is a common way to scale replicas with nodes.
- **Upstream**: `forward` concurrency (`max_concurrent 1000` here) and upstream health decide external
  lookup reliability; SERVFAIL rates (`coredns_dns_responses_total` by `rcode`) and
  `coredns_proxy_request_duration_seconds{proxy_name="forward"}` (by upstream and rcode),
  `coredns_proxy_healthcheck_failures_total` and `coredns_forward_healthcheck_broken_total` show upstream
  trouble.
- **Cache**: `coredns_cache_hits_total`, `coredns_cache_misses_total`, `coredns_cache_requests_total`;
  longer cache times reduce load but slow down changes.
- **Stub domains**: extra server blocks in the Corefile (for example `corp.internal:53 { forward . 10.0.0.53 }`)
  send a company domain to its own resolvers (with NodeLocal DNSCache, add them to its configuration too).

## Hands-on

```bash
bash labs/06-kubernetes-networking/run-c13.sh                  # about 7 minutes; one three-node kind cluster
KEEP_CLUSTER=1 bash labs/06-kubernetes-networking/run-c13.sh   # keep cluster c13 to explore
```

Commands to know:

```bash
kubectl exec POD -- cat /etc/resolv.conf
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}'
kubectl exec POD -- getent ahosts NAME                 # the libc's own lookup (search list, A and AAAA)
dig +search NAME; dig NAME.; dig SRV _PORT._tcp.SVC.NS.svc.cluster.local
kubectl -n kube-system logs -l k8s-app=kube-dns --tail=-1   # with the log plugin; --tail=-1 or you see 10 lines per pod
kubectl -n kube-system scale deploy coredns --replicas=N
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-networking.md) lists the files):

1. Add `options single-request` to a pod's `dnsConfig`. How many queries does `example.com` cost now, and
   in what order?
2. Make CoreDNS's upstream unreachable (a `forward` to `192.0.2.1`). What do internal and external
   lookups do, and how long do they take?
3. Delete `db-1`. Does `db-1.db.c13.svc.cluster.local` resolve while it restarts? Set
   `publishNotReadyAddresses` and repeat.
4. Change `web`'s selector so it matches no pod. What does its name resolve to?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Every external call slow, CoreDNS busy | `ndots:5` search expansion, 8 queries per lookup | CoreDNS log or NXDOMAIN rate | Trailing dots, lower `ndots`, NodeLocal DNSCache, connection reuse |
| Intermittent 5 s delays | Lost UDP replies, conntrack insert race for parallel A/AAAA (B6) | Client-side latency spikes of 5 s | NodeLocal DNSCache, `options single-request` (glibc; `single-request-reopen` only softens it), TCP |
| All lookups fail instantly | No ready CoreDNS endpoints (REJECT) | `kubectl get endpointslice -l kubernetes.io/service-name=kube-dns` | Fix CoreDNS (crash loop, scheduling, `loop` detection) |
| All lookups time out | CoreDNS overloaded or stuck, or upstream hanging | CoreDNS CPU, `coredns_dns_request_duration_seconds`, forward errors | More replicas, fix the upstream, NodeLocal |
| External names fail, internal work | Upstream resolver broken or unreachable from CoreDNS | SERVFAIL rate; `forward` errors in CoreDNS logs | Fix the node resolvers or `forward` target |
| hostNetwork pod cannot resolve Services | `ClusterFirst` on host network uses the node's DNS | Its resolv.conf | `dnsPolicy: ClusterFirstWithHostNet` |
| StatefulSet peer names missing at start-up | Pod records only for ready pods | `dig` the pod name during start | `publishNotReadyAddresses: true` on the governing Service |
| CoreDNS crash-loops with "Loop detected" | `forward` points back at itself (node resolv.conf with 127.0.0.53) | CoreDNS log | Point the kubelet's `resolvConf` at the real resolvers |

## Trade-offs and alternatives

- **`ndots:5` or lower.** Short names everywhere versus fewer wasted queries for external names. Lower it
  per workload, not cluster-wide, unless you control how every client names Services.
- **NodeLocal DNSCache.** Lower CoreDNS load and latency, no DNS conntrack, short outage tolerance; one
  more DaemonSet and a slightly staler view.
- **Cache sizes and TTLs.** Longer is cheaper and slower to reflect changes; `ttl 30` is a
  compromise (kubeadm's; the plugin's default is 5 s).
- **Client-side caching.** Application or runtime caches (the JVM, nscd, a sidecar cache) cut queries but
  can pin stale endpoints; Go's resolver caches nothing; know your runtime's behaviour.

## Production concerns

- **CoreDNS is a tier-0 dependency**: replicas across zones, a PDB, priority class, resource requests and
  limits that leave headroom, alerts on SERVFAIL rate, latency and pod restarts.
- **Measure query volume** by client and by response code; most of it is often NXDOMAIN from search
  expansion.
- **Upgrades**: CoreDNS and Corefile changes ride on cluster upgrades; diff the Corefile (this kubeadm
  version disables caching for `cluster.local`).
- **Egress and firewalls**: CoreDNS must reach its upstreams on UDP and TCP 53.

## Common misconceptions

- **"`dnsPolicy: Default` is the default."** `ClusterFirst` is; `Default` means the node's DNS.
- **"A full Service name is resolved in one query."** Measured: without a trailing dot it cost 8.
- **"If CoreDNS is down, lookups time out."** Measured: with no endpoints they fail at once.
- **"NodeLocal DNSCache keeps DNS working when CoreDNS is down."** Measured: only for cached names, only
  until their TTL, and with delays for the half not cached.
- **"With NodeLocal DNSCache, CoreDNS handles external names."** Measured: they go from the node to its
  resolvers; CoreDNS saw none.
- **"Pods need a different nameserver for NodeLocal DNSCache."** Measured: in iptables mode they keep the
  kube-dns IP; the node answers it.

## Interview section

### Say it out loud (about 60 seconds)

> The kubelet writes each pod's resolv.conf from its dnsPolicy: with ClusterFirst, the kube-dns Service IP,
> three search domains and ndots:5. ndots:5 makes short Service names work everywhere, but any name with
> fewer than five dots is tried against the search domains first: in a lab, one getaddrinfo of example.com
> cost eight queries, A and AAAA for each of four names, and so did a Service's full name without a
> trailing dot; a trailing dot or ndots:1 made it two. CoreDNS answers cluster names from its watch of the
> API and forwards the rest. With no CoreDNS pods, lookups failed in zero milliseconds because the Service
> had no endpoints and kube-proxy rejected the packets. NodeLocal DNSCache answers the same IP on every node
> from a cache, talks to CoreDNS over TCP and skips conntrack; it kept a cached name working for a while
> after CoreDNS was gone; external names go from the node cache straight to the node's resolvers.

### Fundamental

**Q1. What is in a pod's /etc/resolv.conf, and where does it come from?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** dnsPolicy and the kubelet's role.

**Strong answer.** The kubelet writes it from the pod's `dnsPolicy` and `dnsConfig` and its own
`clusterDNS` and `clusterDomain` settings. With the default `ClusterFirst`: `nameserver` the kube-dns
Service IP, `search <namespace>.svc.cluster.local svc.cluster.local cluster.local`, `options ndots:5`.
`dnsConfig` merges extra nameservers, searches and options (the lab set `ndots:1` that way). `Default`
copies the node's resolver configuration; `None` uses only `dnsConfig`; host-network pods get the node's
settings unless they use `ClusterFirstWithHostNet`. Measured on kind: exactly those files, with
`10.96.0.10` as the cluster nameserver.

**Follow-ups.** *Can a pod in another namespace reach `web` by short name?* Only as `web.<namespace>`.

**Weak answer:** "Kubernetes sets the node's DNS server inside the container."

</details>

**Q2. How do headless Services and StatefulSet pod names resolve?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the record contract.

**Strong answer.** A normal Service name resolves to its ClusterIP. A headless Service
(`clusterIP: None`) resolves to an A record per ready endpoint, so the client sees every pod. A
StatefulSet with a governing headless Service gives each pod a stable name,
`pod-name.service.namespace.svc.cluster.local`, pointing at that pod's IP, and SRV records for named ports
list one target per pod. In a lab, `db-0.db.c13.svc.cluster.local` returned db-0's IP and
`_pg._tcp.db...` listed db-0 and db-1. StatefulSet hostname records exist only while the pod is ready, unless the
Service sets `publishNotReadyAddresses`.

**Follow-ups.** *ExternalName?* A CNAME, no proxying. *Reverse lookups?* PTR records per Service the pod
belongs to.

**Weak answer:** "StatefulSet pods get fixed IP addresses."

</details>

### Senior

**Q3. Why `ndots:5`, what does it cost, and what would you change?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** query expansion with numbers, and safe mitigations.

**Strong answer.** A name with fewer dots than `ndots` is tried with each search domain before as-is.
Five makes even SRV names like `_http._tcp.svc.ns.svc` (four dots) go through the search list first; plain
`svc.ns.svc` would need only three. The cost: for external names, three failing searches before the real query, doubled by A and
AAAA. Measured with glibc: 8 queries for `example.com`, 8 for a Service's full name without a trailing
dot, 2 with a trailing dot or `ndots:1`, 2 for a short Service name. Changes: write external hostnames
with a trailing dot in configuration, set `dnsConfig` `ndots: "2"` or `"1"` on workloads that mostly call
out, reuse connections, and add NodeLocal DNSCache to absorb the rest. I would not lower it cluster-wide: with glibc a
lower value only reorders attempts (a wasted upstream query for `svc.ns`, and the small risk of a real
top-level-domain match), but musl clients stop searching names with enough dots, so `svc.ns` breaks for them.

**Follow-ups.** *Does musl behave the same?* It also walks the search list; measure it. *Go?* The pure
Go resolver reads `resolv.conf` too.

**Weak answer:** "ndots is a performance setting, set it to 0."

</details>

**Q4. CoreDNS went down for two minutes. What did applications see, and what would have helped?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** failure modes and NodeLocal DNSCache with evidence.

**Strong answer.** It depends on how it was down. If no CoreDNS pods were ready, the kube-dns Service had
no endpoints and kube-proxy rejected DNS packets: lookups failed instantly, as in a lab (0 to 1 ms, "no servers
could be reached"). If the pods existed but did not answer, lookups timed out after five seconds per
attempt. Either way existing connections lived on, and every new connection by name failed, so the impact
followed how much each app looks names up. NodeLocal DNSCache would have answered names cached on each
node: in the lab a name looked up just before stayed resolvable for the rest of its 30 s TTL (slowly, 1 to 6 s,
because its empty AAAA half is cached only 5 s and the cache then waits on the dead upstream), uncached
names got SERVFAIL, and after the TTL the cached name failed too. So: more replicas across zones, a PDB, priority, alerts, and a node cache for
smoothing, plus application-level caching and retries.

**Follow-ups.** *Why did it go down?* Common causes: OOM, the `loop` plugin, a bad Corefile, all replicas on
one drained node.

**Weak answer:** "Nothing happens, DNS is cached."

</details>

### Staff

**Q5. Design DNS for a 2,000-node cluster that serves both internal and heavy external traffic.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** capacity, failure isolation and client behaviour.

**Strong answer.** NodeLocal DNSCache on every node, so most queries never leave the node, pods' DNS skips
conntrack, CoreDNS sees TCP from caches rather than UDP from every pod for cluster names, and external
names go from each node to the upstream resolvers directly (so those must be sized and allowed from every
node, and stub domains configured in the node cache as well). CoreDNS scaled with the
cluster (proportional autoscaler), spread across zones, with a PDB, priority class and generous resources,
and its own upstream resolvers that are highly available and reachable over UDP and TCP. Corefile reviewed
on every upgrade: cache settings, stub domains for internal zones, `forward` limits. Client hygiene through
platform defaults: trailing dots for external hostnames in shared libraries and configs, `ndots` lowered by
admission policy for egress-heavy namespaces, connection reuse. Monitoring by rcode and client: NXDOMAIN
share (search expansion), SERVFAIL (upstream), latency percentiles, cache hit ratios on nodes and in
CoreDNS. Game days that scale CoreDNS to zero and break its upstream, measuring application impact.

**Follow-ups.** *Why TCP from the node cache?* It avoids the UDP conntrack race and works through lossy
paths. *What about IPv6?* AAAA queries double the work unless the network is IPv4-only and clients are
told so.

**Weak answer:** "Add more CoreDNS replicas until it is fast."

</details>

More entries: [interview bank, Kubernetes networking](../interview-bank/kubernetes-networking.md).

## One-screen cheat sheet

| Fact | Value |
|---|---|
| resolv.conf (measured) | `nameserver 10.96.0.10`, `search NS.svc.cluster.local svc.cluster.local cluster.local`, `ndots:5` |
| dnsPolicy (measured) | ClusterFirst (default); Default = node's DNS; None = dnsConfig only; hostNetwork needs ClusterFirstWithHostNet |
| Query count (measured, glibc) | external name 8; Service full name without dot 8; with trailing dot 2; ndots:1 2; short Service name 2 |
| Records (measured) | Service → ClusterIP, TTL 30; headless → pod IPs; `db-0.db.NS.svc` → pod; SRV per named port; ExternalName → CNAME; `a-b-c-d.NS.pod` |
| Corefile (kubeadm 1.37) | kubernetes (`pods insecure`, `ttl 30`), forward to the node's resolvers, `cache 30` but not for `cluster.local`, loop, reload, loadbalance |
| CoreDNS down (measured) | no endpoints → REJECT → lookups fail in 0 to 1 ms |
| NodeLocal (measured) | binds 169.254.20.10 and the kube-dns IP on each node; NOTRACK after about 60 s; cluster names to CoreDNS over TCP, external names to the node's resolvers; repeat within 5 s 0 queries, after 5 s the AAAA half again; cached names survive CoreDNS for their TTL |
| Metrics | `coredns_dns_requests_total`, `coredns_dns_responses_total{rcode}`, `coredns_dns_request_duration_seconds`, `coredns_cache_hits_total`, `coredns_proxy_request_duration_seconds` |

## Self-check

<details markdown="1"><summary>1. Why did web.c13.svc.cluster.local cost eight queries?</summary>

It has four dots, fewer than `ndots:5`, so the three search domains were tried first, each with A and AAAA,
before the name itself.

</details>

<details markdown="1"><summary>2. Why did lookups fail in 0 ms with CoreDNS at zero replicas?</summary>

The kube-dns Service had no endpoints, so kube-proxy's REJECT rule answered with ICMP port unreachable.

</details>

<details markdown="1"><summary>3. Which pods ignore cluster DNS by default?</summary>

Pods with `dnsPolicy: Default`, and host-network pods with `ClusterFirst`; the latter need
`ClusterFirstWithHostNet`.

</details>

<details markdown="1"><summary>4. With NodeLocal DNSCache, why did CoreDNS see queries from the node over TCP?</summary>

The node cache forwards cluster names to CoreDNS (through its `kube-dns-upstream` Service) with
`force_tcp`; the pod's UDP query never left the node.

</details>

<details markdown="1"><summary>5. Why did a cached name resolve slowly once CoreDNS was gone?</summary>

The A answer was cached for 30 s, but the empty AAAA answer only for 5 s; that half missed, and the node
cache waited on the dead upstream before answering it.

</details>

## Sources

- Kubernetes documentation: DNS for Services and Pods (records, dnsPolicy, dnsConfig). <https://kubernetes.io/docs/concepts/services-networking/dns-pod-service/>
- Kubernetes documentation: customizing DNS service; debugging DNS resolution. <https://kubernetes.io/docs/tasks/administer-cluster/dns-custom-nameservers/>, <https://kubernetes.io/docs/tasks/administer-cluster/dns-debugging-resolution/>
- Kubernetes documentation: using NodeLocal DNSCache. <https://kubernetes.io/docs/tasks/administer-cluster/nodelocaldns/>
- Kubernetes DNS-based service discovery specification. <https://github.com/kubernetes/dns/blob/master/docs/specification.md>
- CoreDNS plugins: kubernetes, forward, cache, loop, health, ready, reload, log. <https://coredns.io/plugins/>
- NodeLocal DNSCache manifest (v1.37.0); node-cache source (iptables setup on the periodic tick). <https://github.com/kubernetes/kubernetes/tree/v1.37.0/cluster/addons/dns/nodelocaldns>, <https://github.com/kubernetes-sigs/node-local-dns>
- CoreDNS forward plugin (metrics, health checks). <https://coredns.io/plugins/forward/>
- `resolv.conf(5)` (search, ndots, options). <https://man7.org/linux/man-pages/man5/resolv.conf.5.html>
