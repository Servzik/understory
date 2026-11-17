# B8 Egress: a pod calls the internet

**Reading time:** 10 minutes · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B4](04-cluster-entry-and-services.md), [B5](05-pod-network-and-container.md)

## Why this exists

Services call other people's APIs: payment providers, object storage, identity providers. That
traffic runs the request path in reverse and meets a different set of limits. A pod's address means
nothing outside the cluster, so it has to be translated, usually twice, and every pod behind the same
translator shares one pool of ports. Egress is also the path you most need to restrict, since it is
how stolen data leaves.

## The path out

A pod in a private subnet calls `https://api.partner.example`.

```mermaid
sequenceDiagram
    autonumber
    participant P as Pod 10.244.2.15
    participant D as Cluster DNS
    participant N as Node 192.168.1.11
    participant G as NAT gateway 203.0.113.5
    participant X as api.partner.example
    P->>D: Resolve name (search path first, see ndots)
    D-->>P: 198.51.100.7
    P->>N: SYN src=10.244.2.15:41000 dst=198.51.100.7:443
    Note right of N: Destination is outside the cluster:<br/>masquerade. conntrack entry #1
    N->>G: SYN src=192.168.1.11:52311
    Note right of G: SNAT to the public address.<br/>Translation entry #2
    G->>X: SYN src=203.0.113.5:18822
    X-->>G: SYN-ACK
    G-->>N: reverse translation #2
    N-->>P: reverse translation #1
```

Step by step:

1. **DNS.** The pod resolves the name through cluster DNS, paying the `ndots` search-path cost
   described in [B6](06-failures-and-timing.md#5-ndots5-and-dns-storms).
2. **Out of the pod.** The pod's only route is a default route through its veth to the node.
3. **Masquerade on the node.** The node sees a destination that is not a pod, Service or node
   address. A rule installed by the CNI plugin rewrites the source to the node's own IP and records
   it in conntrack. Without this the reply could not come back: the outside world has no route to
   `10.244.2.15`.
4. **The NAT gateway.** A node in a private subnet has no public address either. Its default route
   points at a NAT gateway, which rewrites the source again, to its public address, and keeps its own
   translation table.
5. **The destination** sees a connection from the NAT gateway's public IP. That address is what a
   partner must put on their allowlist.
6. **The reply** reverses both translations in order. Each device can only do so because the reply
   passes through it.

On a node in a public subnet, step 4 does not exist and the node's own public address is used.

On EKS, the VPC CNI's default is to SNAT only traffic leaving the VPC's address ranges, to the
primary IP of the node's primary interface. Setting `AWS_VPC_K8S_CNI_EXTERNALSNAT=true` turns that
off and leaves translation to the NAT gateway. You need that when peered networks or on-premises
systems must see real pod addresses.

## What runs out first

| Limit | Where | Number | Symptom |
|---|---|---|---|
| Source ports to one destination | Node (all pods on the node share the node's IP) | About 28,000 per destination IP and port | `EADDRNOTAVAIL`, connect failures |
| Simultaneous connections to one destination | NAT gateway | 55,000 per destination per gateway IP on AWS | Connect timeouts; `ErrorPortAllocation` metric above zero |
| conntrack entries | Node | `nf_conntrack_max` | Random drops for every pod on the node |
| Idle timeout | NAT gateway | 350 s on AWS; then the flow is forgotten | "Connection reset" on the first use of an idle pooled connection |
| DNS capacity | CoreDNS | Depends on replicas and cache | Slow lookups cluster-wide |

All but the last are the same fix: **reuse connections**. A service that opens a new HTTPS connection
per call to one partner API multiplies its port use, its conntrack entries, its DNS queries and its
latency (three round trips each time). One keep-alive pool removes all four problems. In an
interview, say this before reaching for bigger limits.

The mechanisms are in [B6](06-failures-and-timing.md#7-source-port-exhaustion) and
[B6](06-failures-and-timing.md#6-conntrack-table-exhaustion).

## A stable or per-tenant egress IP

Partners allowlist source addresses, and by default every workload in the cluster leaves from the
same few NAT gateway addresses.

| Need | Approach |
|---|---|
| A fixed set of addresses for the whole cluster | NAT gateways with Elastic IPs, one per zone. The simplest answer and usually enough. |
| A distinct address per namespace or workload | An **egress gateway**: selected pods' traffic is routed through dedicated gateway nodes and SNATed to an address reserved for them. Cilium and Istio both provide one. |
| Outbound traffic inspected and logged | An explicit forward proxy, or a cloud network firewall on the route out |

## Controlling egress

Unrestricted egress lets a compromised pod download tools and send data anywhere.

- **NetworkPolicy** can restrict egress by pod selector, namespace selector and IP range. The
  standard API has no notion of hostnames, and external services change addresses constantly, so
  CIDR rules are brittle.
- **DNS-aware policy** in some CNI plugins (Cilium's FQDN rules) watches the pod's DNS answers and
  allows only the addresses returned for approved names.
- **An egress proxy or firewall** allowlists by hostname using the SNI or the HTTP `CONNECT` request.
- Whatever you choose, **allow DNS first**, and roll out in audit mode using flow logs before you
  deny anything.

## Cost and resilience

- NAT gateways charge per gigabyte processed. Traffic to cloud services such as object storage and
  the container registry is often the largest share. **VPC endpoints** (gateway endpoints for S3 and
  DynamoDB, interface endpoints for most other services) keep that traffic off the NAT gateway.
- A NAT gateway lives in one availability zone. Run one per zone with per-zone route tables.
  Sharing one saves money and makes every zone depend on a single zone.
- IPv6 has no NAT. Pods with global IPv6 addresses reach the internet through an egress-only
  internet gateway, which permits outbound connections and their replies only.

## Hands-on

```bash
# What address does the outside world see? (uses a public echo service)
kubectl run egress-test --rm -it --restart=Never --image=curlimages/curl -- curl -s https://ifconfig.me

# On the node: the masquerade rule and the live translation
iptables-save -t nat | grep -i masquerade | head
conntrack -L -s 10.244.2.15 | head        # original tuple from the pod, reply tuple to the node IP

# Port pressure
ss -s                                      # socket totals
ss -tan state time-wait | wc -l
sysctl net.ipv4.ip_local_port_range
```

## How it breaks and how to debug it

| Symptom | Hypotheses, most likely first | Check |
|---|---|---|
| All external calls time out from pods; nodes are fine | Missing masquerade rule; egress NetworkPolicy; pod CIDR not allowed by a security group | Capture on the node's `eth0`: is the source the pod IP or the node IP? |
| External calls slow, internal ones fast | `ndots` search path; CoreDNS overloaded | Time a lookup with and without a trailing dot |
| Intermittent connect failures to one partner | Port exhaustion at the node or NAT gateway | `ErrorPortAllocation`; `TIME_WAIT` counts; move to connection reuse |
| "Connection reset" after quiet periods | NAT idle timeout | TCP keepalive or pool idle limit below 350 s |
| Partner rejects requests after a scale-out | New NAT gateway or node public IPs not on their allowlist | Compare the source address seen with the allowlist |
| Everything in one zone loses internet | That zone's route points to a NAT gateway in a failed zone | Route tables per subnet |

## Common misconceptions

- **"The pod's IP is what the remote side sees."** It sees the last translator's address.
- **"NAT is stateless address swapping."** It is a table of every live flow, with a size limit and
  timeouts.
- **"NetworkPolicy can allow `api.partner.example`."** Not in the standard API.
- **"Raise the port range and the problem is solved."** It moves the ceiling by a factor of two.
  Connection reuse moves it by a thousand.

## Sources

- Kubernetes, Cluster Networking. <https://kubernetes.io/docs/concepts/cluster-administration/networking/>
- Amazon EKS, SNAT for pods (external SNAT). <https://docs.aws.amazon.com/eks/latest/userguide/external-snat.html>
- AWS, NAT gateway basics. <https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateway-basics.html>
- AWS, Troubleshoot NAT gateways. <https://docs.aws.amazon.com/vpc/latest/userguide/nat-gateway-troubleshooting.html>
- AWS, NAT gateway CloudWatch metrics. <https://docs.aws.amazon.com/vpc/latest/userguide/metrics-dimensions-nat-gateway.html>
- Kubernetes, Network Policies. <https://kubernetes.io/docs/concepts/services-networking/network-policies/>
- Linux kernel IP sysctl documentation (`ip_local_port_range`). <https://docs.kernel.org/networking/ip-sysctl.html>
