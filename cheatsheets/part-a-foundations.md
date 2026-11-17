# Night before: Foundations (Part A)

Sections are added as each Part A chapter is written. Written so far: A10.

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
