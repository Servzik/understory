# Lab: Kubernetes networking

**Status: tested.** Part C11 (`run-c11.sh`, 6 checks) ran end to end on 2026-11-18 and passed every check
on its second run (the first failed two checks on a pod gateway address the script had hard-coded) and
again on a third run after review fixes that tightened several checks and added measurements.
It uses three kind clusters in turn, all `kindest/node:v1.37.0` on Docker Desktop 29.9.3: `c11` with
kind's default CNI (kindnet `v20260820-69b56db7`), `c11-cilium` with Cilium 1.20.4 installed by Helm in
VXLAN tunnel mode, and `c11-ipam` with a /28 pod range per node. Part C12 (`run-c12.sh`, 6 checks; two
more clusters, `c12` with kube-proxy and `c12-kpr` with Cilium's kube-proxy replacement) is described
below and passed 6/6 on its fifth run (after script fixes and review fixes). Part C13 (`run-c13.sh`, 5
checks; one cluster `c13`) passed 5/5 on its third and fifth runs (the fifth after review fixes). Part C14 (`run-c14.sh`, 7
checks; one cluster `c14`) passed 7/7 on its eighth run, after review fixes that added checks and a TLS
section (runs 2 to 4 passed the earlier six checks).
**Time:** about 12 (C11), 13 (C12) 7 (C13) and about 3 (C14, images cached) minutes to run (much of it Cilium image pulls), 45 minutes each
to read and try the break-it exercises.
**Teaches:** C11, C12, C13, C14.

## Prerequisites

Docker, `kind`, `kubectl`, `helm` (with access to `https://helm.cilium.io` and the Cilium images on
`quay.io`), and Python 3 for one address check (the handbook's `.venv` is used when present). Packet
captures run `nicolaka/netshoot:v0.9` in a node container's network namespace with
`docker run --net container:NODE`. The script deletes its clusters at the end; set `KEEP_CLUSTER=1` to
keep them.

## Part C11: the pod network

```bash
bash labs/06-kubernetes-networking/run-c11.sh
```

Files: `c11-kind.yaml` (three nodes, kindnet); `c11-cilium-kind.yaml` (three nodes, `disableDefaultCNI`);
`c11-ipam-kind.yaml` (one node, `podSubnet 10.250.0.0/24` and the controller manager's
`node-cidr-mask-size` set to 28). Results (two runs):

| Section | Measured |
|---|---|
| 1. Network model | p2's listener saw p1's own pod IP (no NAT); a node pinged a pod on another node; each pod IP inside its node's podCIDR (/24s of `10.244.0.0/16`) |
| 2. What the plugin set up | `10-kindnet.conflist`: `ptp` (host-local IPAM) then `portmap`; `/opt/cni/bin`: host-local, loopback, portmap, ptp; pod `eth0` a veth with a /24 address, default via the node range's `.1`; node `/32` route to the veth; one host-local lease file per IP holding the pod sandbox ID (equal to `crictl pods -q`) and `eth0`; kindnet's masquerade rules in nftables (3 lines, none in iptables); a deny-all-ingress NetworkPolicy on p2 blocked p1 (kindnet enforces policies) |
| 3. CNI by hand | `ptp` with `CNI_COMMAND=ADD` in a new netns: exit 0, result JSON (veth, `10.244.2.3/24`, gateway, routes), node /32 route, reachable from a pod on another node; `DEL`: address, route and lease gone |
| 4. Native routing | route per other node's podCIDR via its node IP; traceroute gateway → other node → pod; tcpdump on the node: pod IPs, no outer header; MTU 1500, DF ping 1472 ok, 1473 "message too long, mtu=1500" |
| 5. Overlay | before a CNI all nodes `NotReady` ("cni plugin not initialized"); Cilium Ready about 2 minutes after install; `cilium_vxlan` `dstport 8472`; routes `dev cilium_host ... mtu 1450`; tcpdump (`-T vxlan`): UDP node → node 8472 with the pod packet inside, `vni` one per pod plus 6 and 4 for Cilium's own traffic; DF ping 1422 ok, 1423 "mtu=1450" |
| 6. IPAM exhaustion | podCIDR `10.250.0.0/28`, allocatable pods 110; range `10.250.0.1-10.250.0.14`; 13 leases; of 20 pause pods 10 Running, 10 `ContainerCreating` with "no IP addresses available in range set"; 29 of 110 pods bound to the node |

Lessons kept in the script: kind does not give the first worker the first pod range, so the pod gateway
is derived from the node's podCIDR; review fixes made the NotReady check look for `NetworkPluginNotReady`
on every node, dropped a check that could not fail, compared the lease with the sandbox ID, and replaced
a fixed wait with a poll.

Break it further: a smaller node MTU under the overlay; delete a node route on kindnet; free addresses in
the /28 cluster; run the hand-made ADD twice.

## Part C12: Services and their dataplanes

```bash
bash labs/06-kubernetes-networking/run-c12.sh
```

Files: `c12-kind.yaml` (three nodes, kindnet, kube-proxy); `c12-kpr-kind.yaml` (three nodes, no default
CNI, `kubeProxyMode: none`); `c12-app.yaml` (agnhost `netexec` behind ClusterIP and NodePort Services, a
netshoot client on `c12-worker`). The script switches kube-proxy to nftables by editing its ConfigMap
and restarting the DaemonSet, and runs `conntrack` from a privileged netshoot container in a node's
network namespace. Results:

| Section | Measured |
|---|---|
| 1. iptables mode | kube-proxy 1.37.0, mode `iptables`; `KUBE-SERVICES` → `KUBE-SVC-` (probability 0.33333333349, 0.5, rest) → `KUBE-SEP-` DNAT; 300 connections 109/96/95 (similar in later runs); conntrack entry with ClusterIP and pod; inside the client pod the SYN goes to the ClusterIP |
| 2. Endpoint removed | a keep-alive connection's pod relabelled out; after the node's rules dropped it, the old connection got 8 more responses in 8 s from that pod; 60 new connections avoided it |
| 3. NodePort | 20 requests per path from an outside container: `Cluster` via the worker 6 × its pod gateway `10.244.1.1` and 14 × its node IP, via the control plane 20 × its node IP; `Local` 20 × the client's own address, the control plane none; no `healthCheckNodePort` on a NodePort Service |
| 4. Policies | `internalTrafficPolicy: Local` 30 of 30 to the client's node; without affinity 30 connections over 3 pods, `ClientIP` affinity 30 to one (`recent --rcheck --seconds 10800`); a Service with no endpoints: filter-table `REJECT`, curl fails in 0 ms |
| 5. 1,000 Services | routable after 49 to 51 s, EndpointSlices written at about 21 a second; iptables 15,114 nat lines, full resync 0.46 to 0.82 s; nftables 5,664 lines, 1,006 map elements, full resync 0.13 to 0.16 s, iptables rules removed |
| 6. Cilium KPR | no kube-proxy, no kube-proxy rules or table; `cilium-dbg service list` shows the frontend and backends; the SYN leaves the client pod addressed to a backend pod |

Lessons kept in the script: an assertion's regex must match the printed line exactly (a missing colon
failed one run); the no-endpoints REJECT lives in the filter table; with `externalTrafficPolicy:
Cluster` the address a pod sees depends on which endpoint the ladder picked, so the check sends 20
requests and accepts either node address; the affinity check first proves the spread without affinity and
waits for the `recent` rules.

Break it further: delete the pod under the keep-alive connection; `Local` with one replica; a selector
that matches nothing; Services added one at a time in nftables mode.

## Part C13: cluster DNS and CoreDNS

```bash
bash labs/06-kubernetes-networking/run-c13.sh
```

Files: `c13-kind.yaml` (three nodes); `c13-records.yaml` (a Deployment behind a ClusterIP Service with a
named port and a headless Service, a two-replica StatefulSet with its headless Service, an ExternalName
Service); `c13-nodelocaldns.yaml` (the upstream NodeLocal DNSCache manifest from the v1.37.0 tag,
unmodified; the script fills in its placeholders with `sed`). The script adds CoreDNS's `log` plugin to
the Corefile and runs one CoreDNS replica while counting queries. Results (five runs):

| Section | Measured |
|---|---|
| 0. Setup | CoreDNS v1.14.6, 2 replicas, `kube-dns` 10.96.0.10; kubeadm's Corefile (`kubernetes ... pods insecure, ttl 30`, `forward . /etc/resolv.conf`, `cache 30` with `cluster.local` disabled, `loop`, `reload`, `loadbalance`) |
| 1. dnsPolicy | ClusterFirst: three search domains, 10.96.0.10, `ndots:5`; `dnsConfig` ndots 1 merged; Default and hostNetwork+ClusterFirst: the node's file; None: only `dnsConfig`; ClusterFirstWithHostNet: cluster settings |
| 2. Queries (glibc getaddrinfo) | `example.com` 8; `example.com.` 2; `web.c13.svc.cluster.local` 8; with trailing dot 2; `web` 2; `example.com` with ndots 1: 2 |
| 3. Records | ClusterIP A (TTL 30); headless: every pod IP; `db-0.db...`; SRV to the Service or to each StatefulSet pod; ExternalName CNAME; dashed-IP pod record; a PTR per Service; NXDOMAIN; forwarded TTL 30 then 25 (upstream 99 or 110) |
| 4. No CoreDNS pods | lookups fail in 0 to 1 ms (REJECT), dig "no servers could be reached" |
| 5. NodeLocal DNSCache | node-cache 1.26.8 binds 169.254.20.10 and 10.96.0.10 on `nodelocaldns`; 16 NOTRACK rules 60 to 61 s after the DaemonSet was ready; first lookup reached CoreDNS over TCP from the node, 0 from the pod; repeat after 2 s 0 queries, after 8 s one AAAA query (5 s negative TTL); CoreDNS gone: cached name resolved in about 1 to 6 s, uncached SERVFAIL, cached name failed after 40 s |

Lessons kept in the script: `kubectl logs -l` shows only 10 lines per pod unless `--tail=-1`; the node
cache's upstream connection comes from the node's pod-network gateway address when CoreDNS runs on the
same node, so queries are matched by name, not by the node's IP; NodeLocal's raw-table rules appear about
a minute after its pods are ready, so the script waits for them; `wait_for` must end with `return 0`,
because an `until` loop that ran its body returns the body's last status (the failed timeout test).

Break it further: `single-request`; an unreachable CoreDNS upstream; `publishNotReadyAddresses`; a
selector that matches nothing.

## Part C14: Ingress and Gateway API

```bash
bash labs/06-kubernetes-networking/run-c14.sh
```

Files: `c14-kind.yaml` (two nodes); `c14-apps.yaml` (namespaces `infra`, `app` labelled
`gateway-access=true`, `other` unlabelled; echo backends `v1`, `v2`, `other/legacy`); `c14-gateway.yaml`
(GatewayClass `eg`, Gateway `infra/shared` with a namespace selector, routes for matching, weights and
mirrors of the Ingresses); `c14-refused.yaml` (routes the Gateway should refuse); `c14-ingress.yaml`
(Ingresses for ingress-nginx, also ingress2gateway's input); `c14-tls.yaml` (an HTTPS route and an
HTTP-to-HTTPS redirect); `c14-ingress-nginx.yaml` (the retired
controller's last release, v1.15.1, unmodified bare-metal manifest). Also needs `helm` (the Envoy Gateway
chart v1.10.0 is pulled from Docker Hub into `out/`, with retries) and Go, to build ingress2gateway v1.2.0
into `out/bin` unless it is on `PATH`, and `openssl` for a test certificate. Results (runs 2 to 8):

| Section | Measured |
|---|---|
| 0. Install and status | Envoy Gateway v1.10.0 with Gateway API CRDs v1.6.1 experimental; Gateway `Programmed=False AddressNotAssigned` with a pending LoadBalancer Service, `Programmed=True` with a ClusterIP proxy Service (EnvoyProxy via `parametersRef`) |
| 1. Attachment | unlabelled namespace `NotAllowedByListeners`, wrong hostname `NoMatchingListenerHostname`, both 404; `attachedRoutes` 8 = the Accepted routes (two with broken backends); labelling attached it, first 200 after 0 to 1 s |
| 2. Matching | Exact beat an earlier PathPrefix; header match beat plain prefix; `/apifoo` and `/API/x` 404; prefix rewrite; 80/20 weights gave 198 to 204 of 1,000 |
| 3. References | cross-namespace `RefNotPermitted` 500 until a ReferenceGrant; missing Service `BackendNotFound` 500; no endpoints 503 |
| 4. ingress-nginx vs Gateway | regex as case-insensitive prefix; `use-regex` turned another Ingress's Exact path into `~* ^/Header`; trailing-slash 301; matched normalised, forwarded raw paths (access log: upstream `app-v1-8080`, upstream status 307 from the backend) |
| 5. ingress2gateway | `(?i)/path.*` regexes, explicit 301 rule, CORS filter, warnings (body size, normalisation, default TLS); replay: 2 of 13 differ (normalisation); CORS preflight `*` became an echo of any origin with credentials |
| 6. TLS | listener certificate in another namespace `RefNotPermitted` (listener `Programmed=False`, Gateway still `Programmed=True`) until a ReferenceGrant; then HTTPS 200 over HTTP/2 with `CN=secure.example.com`; HTTP redirected with 301 |

Lessons kept in the script: the Envoy Gateway chart download from Docker Hub was reset mid-transfer more
than once, so the script retries `helm pull`; Go on Windows needs `GOBIN` as a Windows path (`cygpath -w`)
when `MSYS_NO_PATHCONV=1` is set; the ingress-nginx admission webhook can refuse objects for a few seconds
after the controller is ready, so the script retries the apply; native `openssl` and `kubectl` on Windows
cannot use `/tmp` paths from `mktemp` with `MSYS_NO_PATHCONV=1`, so the script passes `cygpath -w` paths.

Break it further: a second listener with `from: Same`; an invalid third backend in a weighted rule; two
routes claiming the same host and path; deleting the ReferenceGrant; a CORS filter with one real origin.

## Teardown

Nothing to do: the script deletes its clusters (unless `KEEP_CLUSTER=1`; then
`kind delete cluster --name c11`, `c11-cilium`, `c11-ipam`, `c12`, `c12-kpr`, `c13` and `c14`).

## What you should now be able to explain

- What the network model requires, and what a CNI plugin does on ADD and DEL.
- How packets cross nodes with native routing and with an overlay, and what each does to the MTU.
- Why a node can run out of pod addresses while the scheduler still places pods.
- How a ClusterIP connection is translated and kept, which client address a pod sees, and why iptables mode scales worse than nftables or eBPF.
- How many queries one lookup costs, what each dnsPolicy gives a pod, and what NodeLocal DNSCache changes.
- Who owns each Gateway API resource, what each status condition means, and what changes when moving off ingress-nginx.

## Part C15: NetworkPolicy on kindnet and Cilium (`run-c15.sh`)

**Status: tested.** runs 5 and 6 (earlier runs exposed test races, fixed) passed on 2026-12-02.

```bash
bash labs/06-kubernetes-networking/run-c15.sh   # about 12 minutes; KEEP=1 keeps c15 and c15-cilium
```

Cluster `c15` (kindnet): default deny in both directions (`c15-policies.yaml`), DNS and app allows, and two
policies that do nothing useful (`c15-mistakes.yaml`). An established connection is tested on kindnet and on cluster
`c15-cilium` (Cilium 1.20.4, one operator replica because the default two cannot be scheduled on one node). Then
CiliumNetworkPolicies (`c15-cilium-policies.yaml`): an L7 HTTP rule, FQDN egress and an explicit deny.

## Part C16: Istio sidecar and ambient mode (`run-c16.sh`)

**Status: tested.** Runs 2 to 4 passed on 2026-12-02.

```bash
bash labs/06-kubernetes-networking/run-c16.sh   # about 8 minutes; KEEP=1 keeps c16
```

Cluster `c16` with Istio 1.32.0 (`istioctl install --set profile=ambient`; istioctl is downloaded to `out/istio/` and
checked against the release's `.sha256`). The same Fortio 1.69.5 server and client in namespaces `plain`, `sidecar`
and `ambient` (`c16-apps.yaml`): latency at 500 requests per second, proxy memory, the redirect rules and listeners
inside each pod's network namespace, STRICT mTLS, and ambient authorisation (`c16-policies.yaml`): HTTP rules bound
by selector without a waypoint, a waypoint with `targetRefs`, the bypass by pod IP and the policy that closes it.
Gateway API v1.6.1 CRDs are installed for the waypoint, as Istio's waypoint docs specify.
