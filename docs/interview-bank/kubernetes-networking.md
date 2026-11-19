# Kubernetes networking

Questions on the pod network, CNI plugins, Services, kube-proxy and eBPF dataplanes, cluster DNS,
ingress and network policy. Each entry has a spoken answer, a follow-up chain and the weak answer to
avoid. Entries are added with each chapter.

---

### KN-01 A pod is stuck in ContainerCreating with "no IP addresses available in range set". Explain and fix.

`SRE, Platform · senior · CNI, IPAM`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Where pod IPs come from, and the difference between the scheduler's
view of a node and the network plugin's.

**Strong spoken answer.** The pod was scheduled, the kubelet asked the runtime for a sandbox, and the
CNI plugin's IPAM step had no free address in the node's range. With per-node ranges (host-local IPAM
on `spec.podCIDR`), each node has a fixed block: a /24 gives about 250 usable addresses, a /28 only 13
once the gateway takes one. The scheduler does not know about IP addresses; it only checks the node's
`pods` allocatable (110 by default), so it keeps placing pods that the network cannot serve. In a lab, a
/28 per node gave 13 leases; of 20 new pods, 10 ran and 10 stayed in `ContainerCreating` with exactly
that message. Other causes: leaked leases after crashes (lease files that no running container owns),
cloud CNIs where the node's ENI or subnet has no free secondary IPs, or a cluster CIDR so small that
new nodes get no range at all. Fixes: set `maxPods` to fit the range, use larger per-node blocks or
prefix delegation, enlarge or add subnets and pod CIDRs, clean leaked leases.

**Follow-up chain.**

1. *How many nodes can a /16 cluster CIDR serve with /24 per node?* 256.
2. *Why does the AWS VPC CNI limit pods per node?* Secondary IPs per ENI and ENIs per instance type,
   unless prefix delegation is used.
3. *How would you notice before users do?* Alert on `FailedCreatePodSandBox` events and on IP pool or
   subnet utilisation.

**Weak answer and red flags.** "Increase maxPods." That makes it worse.

**Chapter:** [C11](../03-kubernetes/11-cluster-networking.md#ipam-where-pod-ips-come-from).

</details>

### KN-02 Pods on the same node can talk, but pods on different nodes cannot. How do you debug it?

`SRE, Network · senior · CNI, routing`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** A layered path from pod to pod across nodes, and checks that split
hypotheses.

**Strong spoken answer.** Same-node works, so the pod's interface, address and the node's local routes
are fine; the problem is between nodes. First find out how the CNI crosses nodes: native routes or an
overlay (`ip -d link` on a node shows a `vxlan`, `geneve` or `ipip` (`tunl0`) device; `ip route` shows routes to other
nodes' pod ranges, either `via NODE_IP dev eth0` for native routing or through the tunnel device). Then
trace one packet: `traceroute` from the pod shows where it stops; `tcpdump` on both nodes' uplinks shows
whether it leaves and arrives. With native routing, check that each node has a route to every other
node's podCIDR, that the underlay or cloud route table carries the pod ranges, and that anti-spoofing
(source/destination check) is off. With an overlay, check that its encapsulation is allowed between
nodes: UDP 8472 (Flannel and Cilium VXLAN), 4789 (Calico VXLAN), 6081 (Geneve) or IP protocol 4 (Calico
IP-in-IP, the classic security-group miss), by security groups and host firewalls, and that the MTU leaves room for the
header. Also check the CNI agent on both nodes is healthy. In a lab, native routing showed the pod
addresses directly on the wire and a VXLAN overlay showed node-to-node UDP 8472 with the pod packet
inside, which is exactly what to look for.

**Follow-up chain.**

1. *Only some node pairs fail?* Usually per-zone or per-subnet firewall rules, or a node missing routes
   after it joined.
2. *Only large packets fail?* MTU, not routing.

**Weak answer and red flags.** "Restart CoreDNS" or "recreate the pods" without locating the hop.

**Chapter:** [C11](../03-kubernetes/11-cluster-networking.md#native-routing-measured).

</details>

### KN-03 A client behind a NodePort or LoadBalancer Service needs the caller's real IP, but the pod logs node addresses. Explain and fix.

`Platform · senior · Services, SNAT`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** `externalTrafficPolicy`, SNAT and the alternatives.

**Strong spoken answer.** With the default `externalTrafficPolicy: Cluster`, any node accepts the
connection, picks among all endpoints and may forward it to a pod on another node, so kube-proxy
masquerades it: the pod sees a node address. In a lab, 20 requests through a node that had a pod showed
either that node's pod-network gateway `10.244.x.1` (local pod picked) or its node IP (remote pod),
never the client. `externalTrafficPolicy: Local`
skips the SNAT, so the pod saw the client's real `172.18.0.5`, but only nodes with local endpoints serve
the port; the control plane did not answer at all. For `type: LoadBalancer`, the Service then gets a
`healthCheckNodePort` so the cloud load balancer sends only to nodes with endpoints; load is spread per
node, so spread pods evenly. Alternatives at L7: an ingress or gateway that adds `X-Forwarded-For`, or
proxy protocol from the load balancer; with load balancers that target pod IPs directly (IP mode), no
node hop happens at all.

**Follow-up chain.**

1. *Why does `Cluster` need SNAT?* Replies must return through the node that did the DNAT, or the client
   receives packets from an address it did not talk to.
2. *Does `sessionAffinity: ClientIP` still work behind `Cluster`?* Yes: it matches before kube-proxy's
   SNAT, on the real client address; but its table is per node, and an SNAT before the node (another
   proxy or load balancer) makes all clients look the same.

**Weak answer and red flags.** "Set `internalTrafficPolicy: Local`." That is for in-cluster traffic.

**Chapter:** [C12](../03-kubernetes/12-services.md#nodeport-and-the-clients-address-measured).

</details>

### KN-04 Calls to external APIs from pods are slow and CoreDNS is busy. What is going on, and what do you change?

`SRE · senior · DNS`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Search-list expansion with real numbers, and safe fixes.

**Strong spoken answer.** A pod's resolv.conf has three search domains and `ndots:5`, so any name with
fewer than five dots is first tried with each search domain. Every lookup of an external host therefore
sends six failing queries before the real ones: in a lab, one `getaddrinfo("example.com")` in a glibc pod
produced eight queries at CoreDNS (four names, A and AAAA each), and so did a Service's full name written
without a trailing dot. Most of CoreDNS's load becomes NXDOMAIN answers, latency adds up, and with UDP the
parallel A and AAAA queries can hit the conntrack race and add five-second pauses. Confirm with CoreDNS's
`log` plugin or `coredns_dns_responses_total` by rcode. Fixes, safest first: trailing dots on external
hostnames in configuration (2 queries in the lab), `dnsConfig` with `ndots: "1"` for egress-heavy workloads
(2 queries; `ndots: "2"` helps only names with two or more dots, so not `example.com`), connection reuse so
lookups are rare, and NodeLocal DNSCache, which answers repeats (including the negative answers) on the
node; then only the search-expanded `cluster.local` misses reach CoreDNS (over TCP), and external names go
from the node straight to its resolvers.

**Follow-up chain.**

1. *Why not set ndots to 1 everywhere?* With glibc, `svc.ns` is tried as-is first (a wasted upstream
   query, and a small risk of matching a real top-level domain); with musl it is not searched at all and
   breaks. Check clients before changing it globally.
2. *Does the runtime matter?* Yes: musl, Go's resolver and JVM caching all behave differently; measure the
   one you run.

**Weak answer and red flags.** "Add CoreDNS replicas" without looking at what the queries are.

**Chapter:** [C13](../03-kubernetes/13-dns.md#the-queries-behind-one-lookup-measured).

</details>

### KN-05 After moving a host from ingress-nginx to Gateway API, some URLs return 404 and one team reports a CORS finding. What happened?

`Platform · senior · Gateway API`

<details markdown="1"><summary>Answer</summary>

**What is really being tested.** Knowing that the migration changes matching behaviour, and checking
with evidence rather than reading manifests.

**Strong spoken answer.** ingress-nginx and a Gateway API implementation route the same paths
differently. Its regex paths are case-insensitive prefixes (`~* ^/path`), and `use-regex` on any
Ingress of a host turns every path of that host into one, including another team's Exact path; it also
redirects `/x` to `/x/` when only `/x/` is defined. Envoy Gateway (measured;
the spec leaves regex semantics to implementations) matches regex against the whole path,
case-sensitively, and returns 404 instead of redirecting. In a lab, `/abcdef` matched
ingress-nginx's `/[A-Z]{3}`, `/headers` reached an Exact `/Header` backend, and `/my-path` got a 301; all
three were 404 on hand-written Envoy Gateway routes (the converted routes did not 404). ingress2gateway reproduces most of this with `(?i)/path.*` regexes and an
explicit redirect rule, which is why you check what was converted by hand. The CORS finding: ingress-nginx's
`enable-cors` sent `Access-Control-Allow-Origin: *` with credentials, which browsers refuse; the converted
filter has to echo the caller's origin when it has `*` and credentials, so every origin can now pass a
credentialed preflight and read the responses. Fix by listing the real origins. Process: replay access-log paths against both
controllers before moving traffic, and diff status, backend and the path the backend saw (normalisation
differs too).

**Follow-up chain.**

1. *Should you reproduce the old behaviour?* For public URLs people depend on, yes, explicitly; otherwise
   announce the change.
2. *Why does normalisation matter?* A backend authorising by path may see a different path from the one
   the proxy routed on.

**Weak answer and red flags.** "The new controller is buggy" or "ingress2gateway output is ready to apply".

**Chapter:** [C14](../03-kubernetes/14-ingress-gateway.md#what-ingress-nginx-did-that-the-gateway-does-not-measured).

</details>
