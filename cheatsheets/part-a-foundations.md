# Night before: Foundations (Part A)

Sections are added as each Part A chapter is written. Written so far: A10, A11, A12.

## A10 IP, CIDR, ARP, routing and NAT

**The 60-second version.** Longest-prefix route lookup → on-link or via gateway → ARP for the next
hop's MAC → send. IPs stay, MACs change, TTL drops per router. Forwarding needs `ip_forward=1`; strict
`rp_filter` drops asymmetric replies. SNAT on the way out, conntrack reverses replies, so replies must
come back through the same device. DNAT publishes inside services; kube-proxy implements a ClusterIP as DNAT to one of several backends.

| | |
|---|---|
| Usable hosts | 2^(32-p) - 2 up to /30; /31 = 2; /32 = 1; AWS reserves 5 per subnet |
| Block sizes | /27 = 32, /26 = 64, /25 = 128, /22 = 1024 |
| Private | 10/8, 172.16/12, 192.168/16; CGNAT 100.64/10; link-local 169.254/16 |
| Docs ranges | 192.0.2/24, 198.51.100/24, 203.0.113/24 |
| ARP | request broadcast, reply unicast; STALE still used, re-probed by unicast to the old MAC |
| Local ARP failure | ping shows `From <own IP> ... Destination Host Unreachable` |
| Neighbour cap | `gc_thresh3` = 1024 → "neighbour table overflow" |
| rp_filter | 0 off, 1 strict, 2 loose; max(all, iface); kernel default 0, systemd sets 2; prove with log_martians |
| NAT hooks | DNAT PREROUTING + OUTPUT (local); SNAT POSTROUTING; first packet only; `conntrack -D` after changes |
| NAT costs | state (table full drops), same return path, hidden client, inbound rules, hairpin; ~64k ports per destination |

```text
ip route get IP     ip neigh     ip -s link     traceroute -n IP     tracepath IP
tcpdump -eni IF arp     arping -D -I IF IP     iptables -t nat -S     conntrack -L
```

Debug order: route → neighbour → filter → translation → return path.

## A11 TCP in depth

**The 60-second version.** Handshake agrees sequence numbers and options (MSS, window scale, SACK,
timestamps). Full accept queue → SYNs dropped → whole-second delays or timeouts. Loss: fast retransmit
or a backing-off timer. Two windows: receive (receiver) and congestion (network; starts at 10 segments,
doubles per RTT). New connections are slow, reused ones fast. The first closer holds TIME_WAIT for
60 s, which exhausts ports. Default keepalive needs over two hours.

| | |
|---|---|
| Measured (100 ms RTT) | 200 KB: 0.60 s new (0.50 s with a 1 MB receive buffer), 0.20 s reused; cwnd 10→20→40→80 |
| SYN retries, Linux 6.5+ | 1, 1, 1, 1, 1, 2, 4... s (6 retries + 4 linear); connect gives up at ~131 s. Older kernels: 1, 2, 4, 8 |
| Min RTO; established give-up | 200 ms; ≥ 924.6 s modelled (`tcp_retries2` = 15); `TCP_USER_TIMEOUT` per socket |
| Listen backlog | min(backlog, somaxconn 4096) bounds SYN and accept queues; full accept queue drops SYNs; `TcpExtListenOverflows` |
| CLOSE_WAIT | application bug: not closing |
| TIME_WAIT | first closer; 60 s; `tcp_tw_reuse=1` for outgoing after `tcp_tw_reuse_delay` (1000 ms) |
| Throughput ceiling | window / RTT (1 Gbit/s × 100 ms ≈ 12.5 MB in flight) |
| Nagle / delayed ACK | +1 RTT on split writes (`TCP_NODELAY`); delayed ACK 40-200 ms (`TCP_QUICKACK`) |
| Keepalive defaults | 7200 / 75 / 9 = 7875 s |

```text
ss -tan state time-wait     ss -tan state close-wait     ss -ltn     ss -tin dst IP
nstat -az TcpRetransSegs TcpExtListenOverflows
```

## A12 UDP and DNS in depth

**The 60-second version.** A cached database with no invalidation: stub (resolv.conf, search, ndots) →
recursive resolver (walks root → TLD → authoritative, caches answers and NXDOMAINs) → authoritative.
Changes wait for TTLs. UDP means the client retries: glibc 5 s per silent server. Big answers set `tc`
and need TCP 53. `aa` = from the source; `ra` = resolver. DNSSEC fails as SERVFAIL (`+cd` to check).

| | |
|---|---|
| Measured cache | TTL 60 → 57 after 3 s; NXDOMAIN kept 20.4 s (SOA negative TTL 20) |
| Negative TTL | min(SOA TTL, SOA minimum) |
| Dead first server (measured) | silent 5.0 s; unowned address on subnet 3.1 s (ARP); refused 0 s; `timeout:1` 1.0 s; no memory between lookups |
| ndots | `ndots:5` → 3 queries for `www.lab.test`; `ndots:1` → 1; in glibc names that do not resolve walk the list anyway (musl does not) |
| UDP size | ~1232 bytes (glibc stub: 512 unless `edns0`); `tc` → TCP; allow TCP 53; dropped fragments time out |
| NODATA vs NXDOMAIN | NOERROR + 0 answers vs name does not exist |
| musl | all servers in parallel, first reply wins (even NXDOMAIN); TCP fallback from 1.2.4 |
| Encrypted | DoT 853, DoH 443 |

```text
dig name   dig @auth name +norecurse   dig +trace name   dig name +cd   getent ahosts name   tcpdump port 53
```

## A13 TLS, PKI and mutual TLS

**The 60-second version.** Ephemeral key exchange gives secret keys and forward secrecy; the
certificate chain says the key belongs to the name; CertificateVerify proves the server holds the key;
Finished proves nobody altered the handshake. Clients check chain, signatures, SAN, dates, EKU. Most
incidents are expiry, missing intermediate, wrong name, untrusted private CA, or a process that never
reloaded.

| | |
|---|---|
| Handshake (measured, 100 ms RTT) | TLS 1.3 0.105 s (1 RTT); TLS 1.2 0.207 s (2 RTT); HelloRetryRequest adds 1 |
| Chain to serve | leaf + intermediates, not the root |
| Missing intermediate | curl/Java/Go/Python fail (`unable to get local issuer certificate`); Chrome/Safari fetch it, Firefox preloads public ones |
| Name | SAN (browsers ignore CN); `*.x.com` matches one label; IPs need an IP SAN |
| No SNI | default certificate is served |
| Resumption | 1.3 tickets arrive after the handshake; 0-RTT data is replayable |
| mTLS rejection in 1.3 | on the client's first read: curl 56, `certificate required` / `unknown ca` |
| Revocation | soft-fail OCSP, CRLs, browser lists; short lifetimes are the real control |
| mTLS CA | private: public CAs no longer issue `clientAuth` |
| curl timing | TLS time = `time_appconnect - time_connect` |

```text
openssl s_client -connect H:443 -servername H -showcerts </dev/null
openssl x509 -noout -subject -issuer -dates -ext subjectAltName,extendedKeyUsage -in cert.pem
openssl verify -CAfile root.pem -untrusted int.pem leaf.pem
curl --cacert root.pem --cert client-chain.pem --key client.key https://H/
```
