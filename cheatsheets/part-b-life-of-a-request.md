# Night before: Life of a Request

Print this. Read it once. Do not learn anything new tonight.

## The path (say it in 60 seconds)

Browser checks (HSTS, cache, service worker, pooled connection) → DNS (stub → recursive → root/TLD/
authoritative, TTL caching, ECS) → TCP (1 RTT) → TLS 1.3 (1 RTT, SNI picks cert, ALPN picks h2) →
edge (anycast, DDoS, WAF, cache) → cloud LB (L4 forwards flows / L7 terminates and balances requests)
→ node (NodePort + SNAT) or pod IP directly → gateway proxy (TLS, host/path routing, pod IPs) →
Service NAT (ClusterIP DNAT, conntrack) → CNI (veth, routes or overlay, NetworkPolicy, mesh) →
socket, accept queue, app → back the same way, each NAT reversed where it was applied.

## Three questions at every hop

1. Does it terminate the connection? (two connections, two timeouts)
2. What state does it hold, and what happens when it is full or stale?
3. What does it do to addresses? (and is the client IP lost here?)

## Numbers

| | |
|---|---|
| First byte, new TLS 1.3 connection | 3 RTT + DNS (TLS 1.2: 4, HTTP/3: 2) |
| Initial cwnd | 10 segments ≈ 14.6 KB |
| SYN retransmit | first after 1 s; Linux now 1,1,1,1,1,2,4 s (older 1,2,4,8) |
| TIME_WAIT | 60 s; 28,232 ports → ~470 new conns/s per destination |
| somaxconn | 4096 |
| glibc resolver | timeout 5 s, 2 attempts; pod ndots:5 |
| Grace period / probes | 30 s; period 10 s, timeout 1 s, threshold 3 |
| VXLAN | 50 bytes → MTU 1450 |
| ALB / NLB / NAT idle | 60 s / 350 s / 350 s; ALB deregistration 300 s |
| NAT gateway | 55,000 conns per destination per IP |
| kube-proxy conntrack | 32768 per core, min 131072, established 24 h |
| NodePort range | 30000-32767 |

## The failures (mechanism in one line)

| Failure | Mechanism | Fix |
|---|---|---|
| 502s at low traffic | Receiver closed idle connection the sender reused | Receiver keep-alive > sender idle timeout |
| 502/503 on deploy | Termination and endpoint removal run in parallel | preStop sleep, SIGTERM handling, grace period, readiness gates |
| Restart cascade | Liveness checks a dependency or is too tight | Liveness = process only; readiness = can serve now |
| Slow external DNS | ndots:5 search-path expansion (8 queries) | Trailing dot, ndots:2, connection reuse, NodeLocal DNSCache |
| +5 s DNS | Dropped UDP query (conntrack race) → resolver timeout | NodeLocal DNSCache |
| Random timeouts, one node | conntrack table full | Raise limit, reduce churn, alert on ratio |
| EADDRNOTAVAIL | Source ports exhausted (TIME_WAIT, shared SNAT IP) | Connection reuse |
| Large requests hang | MTU black hole (ICMP filtered) | Correct MTU, allow ICMP 3/4, MSS clamp |
| p99 spike after deploy | Cold connections, pools, JIT, caches | Warm before Ready, slow start, small surges |

## Rules

- A proxy's status code describes the next hop: 502 invalid/closed, 503 nowhere to send, 504 too slow.
- Refused = something answered. Hang = drop.
- Services balance connections, not requests.
- kube-proxy writes rules; it is not in the data path.
- NAT replies must return through the translator.
- `X-Forwarded-For`: trust only entries your proxies appended, from the right.

## Commands

```text
curl -w 'dns=%{time_namelookup} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer}'
curl --resolve host:443:IP          dig +trace / @auth +norecurse        openssl s_client -servername
ss -ltn ; nstat -az TcpExtListenOverflows        ss -ti dst IP
kubectl get endpointslices -l kubernetes.io/service-name=X
nft list table ip kube-proxy ; iptables-save -t nat        conntrack -L -d IP ; conntrack -S
nsenter -t PID -n ss -ltnp        tcpdump -ni any 'tcp[tcpflags] & (tcp-syn|tcp-rst) != 0'
ping -M do -s 1472 IP ; tracepath IP
```
