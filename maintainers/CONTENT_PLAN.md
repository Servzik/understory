# Content plan

The complete table of contents. Every chapter follows the template in
`docs/00-start-here/chapter-template.md`.

**How to read an entry**

- **Id** is stable (`C6`, `F8`); the interview bank and flashcards refer to it.
- **Priority** sets build order: **P0** interview staples, **P1** differentiators, **P2** frontier.
- **Learn** is what you can do after the chapter. **Must answer** lists the questions the chapter is
  built around. **Lab** names the lab folder. **Bank** names the interview-bank topic file it feeds
  and the target number of entries.

Build order: all P0 chapters part by part (B, A, C, E, G, D, K, M, N, L), then P1 (F, J and the P1
chapters in C, D, E, G), then P2 (H, I). The two pilot chapters (Part B and F8) are written first.

Every chapter below is written. This is the original plan, kept for maintainers.

---

## Part A: Foundations (`docs/01-foundations/`)

#### A1 Processes, threads and signals · P0
- **Learn:** explain `fork`/`exec`/`wait`, process states, zombies and orphans, PID 1 duties, and how signals are delivered.
- **Must answer:** Why does a container need an init? What happens between `SIGTERM` and `SIGKILL`? Why can a zombie not be killed? Thread vs process in the kernel (`clone` flags)?
- **Lab:** `labs/01-linux-internals` (zombie reaping, signal handling). **Bank:** `linux.md` (25).

#### A2 CPU scheduling and load · P0
- **Learn:** read load average, run-queue length and context-switch rates; explain CFS/EEVDF weights and what "CPU pressure" means.
- **Must answer:** Why is load average not CPU usage? What is a voluntary vs involuntary context switch? How do `nice`, cgroup `cpu.weight` and `cpu.max` interact? What does PSI measure?
- **Lab:** `labs/01-linux-internals`. **Bank:** `linux.md`.

#### A3 Memory: virtual memory, page cache, OOM · P0
- **Learn:** separate RSS, PSS, working set and page cache; predict when the OOM killer fires and whom it kills.
- **Must answer:** Why is "free" memory low on a healthy box? What is overcommit? How is `oom_score` computed? Why does a container get OOM-killed while the node has free memory? What are major vs minor faults?
- **Lab:** `labs/01-linux-internals` (trigger a cgroup OOM, read `memory.events`). **Bank:** `linux.md`.

#### A4 cgroups v2 and namespaces · P0
- **Learn:** build a container by hand with `unshare` and cgroupfs; map each namespace and controller to what it isolates or limits.
- **Must answer:** What do namespaces not isolate? How does `cpu.max` throttle? What changed from cgroup v1 to v2 and why does Kubernetes care? What is `memory.high` vs `memory.max`?
- **Lab:** `labs/01-linux-internals` (container from scratch). **Bank:** `linux.md`, `containers.md`.

#### A5 Capabilities, seccomp and LSMs · P0
- **Learn:** reason about what a process may do given its capability sets, seccomp profile and AppArmor/SELinux context.
- **Must answer:** Why is `CAP_SYS_ADMIN` "the new root"? What does `no_new_privs` prevent? What does the default container seccomp profile block? How do bounding, permitted and ambient sets differ?
- **Lab:** `labs/01-linux-internals`. **Bank:** `linux.md`, `security.md`.

#### A6 systemd and the boot process · P0
- **Learn:** trace firmware to login; write and debug unit files; read the journal.
- **Must answer:** What happens between power-on and PID 1? How does systemd order and supervise units? How do you find why boot is slow or a unit flaps? How do systemd and cgroups relate?
- **Lab:** none (commands inline). **Bank:** `linux.md`.

#### A7 Filesystems and I/O · P0
- **Learn:** explain the VFS, inodes, the write path to disk, `fsync` semantics and how to find an I/O bottleneck.
- **Must answer:** Why is the disk full when `df` and `du` disagree? What does `fsync` guarantee? Buffered vs direct I/O? How to read `iostat -x` (await, util, queue depth)? Inode exhaustion?
- **Lab:** `labs/01-linux-internals`. **Bank:** `linux.md`.

#### A8 Performance tooling and eBPF basics · P0
- **Learn:** apply the USE and RED methods; use `perf`, `strace`, `ltrace`, `bpftrace`; explain how eBPF programs are verified and attached.
- **Must answer:** "The box is slow": what are your first 60 seconds? Why is `strace` dangerous in production? What can eBPF see that `strace` cannot, and what stops an eBPF program crashing the kernel?
- **Lab:** `labs/01-linux-internals`. **Bank:** `linux.md`, `troubleshooting-scenarios.md`.

#### A9 Kernel tuning with sysctl · P0
- **Learn:** tune file-descriptor limits, socket backlogs, port ranges and conntrack with a reason for each value.
- **Must answer:** Which limit produces "too many open files" and where is it set (ulimit, systemd, `fs.file-max`)? When do `somaxconn` and `tcp_max_syn_backlog` matter? Which sysctls are namespaced and settable per pod?
- **Lab:** inline. **Bank:** `linux.md`, `networking.md`.

#### A10 IP, CIDR, ARP, routing and NAT · P0
- **Learn:** subnet in your head, read a route table, follow a packet through ARP and longest-prefix match, and explain SNAT/DNAT/masquerade.
- **Must answer:** How many usable hosts in a /27? What happens when two hosts share an IP? How does a host decide between on-link and gateway? What state does NAT keep?
- **Lab:** `labs/03-networking-fundamentals` (network namespaces, veth, routing, NAT). **Bank:** `networking.md` (45).

#### A11 TCP in depth · P0
- **Learn:** explain handshake, flow control, congestion control (Reno, CUBIC, BBR), retransmission, teardown and `TIME_WAIT` from the state machine.
- **Must answer:** Why three packets to open and four to close? What limits throughput: rwnd or cwnd? What is head-of-line blocking? Why does `TIME_WAIT` exist and when does it hurt? What do keepalives really detect? MSS vs MTU?
- **Lab:** `labs/03-networking-fundamentals` (netem loss and delay, `ss -ti`). **Bank:** `networking.md`.

#### A12 UDP and DNS in depth · P0
- **Learn:** trace a resolution from stub to authoritative; reason about TTLs, negative caching, `ndots`, truncation and DNSSEC basics.
- **Must answer:** What does the recursive resolver cache and for how long? Why did my change not propagate? What is the difference between NXDOMAIN and NODATA? When does DNS use TCP? What does DNSSEC prove?
- **Lab:** `labs/03-networking-fundamentals` (`dig +trace`, local CoreDNS). **Bank:** `networking.md`.

#### A13 TLS, PKI and mTLS · P0
- **Learn:** draw the TLS 1.2 and 1.3 handshakes; validate a chain by hand; explain SNI, ALPN, resumption, revocation and mTLS.
- **Must answer:** What does each handshake message prove? Why is 1.3 one round trip? How does a client decide to trust a certificate? What breaks when an intermediate is missing? How is revocation handled now that OCSP is fading?
- **Lab:** `labs/03-networking-fundamentals` (private CA, `openssl s_client`). **Bank:** `networking.md`, `security.md`.

#### A14 HTTP/1.1, HTTP/2, HTTP/3 and QUIC · P0
- **Learn:** compare connection models, multiplexing, flow control and head-of-line blocking across versions.
- **Must answer:** Why did HTTP/2 not fix head-of-line blocking? Why does gRPC load-balance badly through an L4 balancer? What does QUIC move into user space and why? What do `GOAWAY` and `Connection: close` do during deploys?
- **Lab:** `labs/03-networking-fundamentals`. **Bank:** `networking.md`.

#### A15 Load balancing, proxies, CDNs and anycast · P0
- **Learn:** choose L4 or L7, pick a balancing algorithm, and explain health checking, connection draining and how anycast and CDNs route users.
- **Must answer:** What does an L7 proxy terminate that an L4 one does not? Why power-of-two-choices? How does a CDN decide what to cache? What happens to TCP flows when an anycast route flaps?
- **Lab:** `labs/03-networking-fundamentals` (HAProxy/Envoy locally). **Bank:** `networking.md`.

#### A16 VPNs and firewalls · P0
- **Learn:** explain IPsec (IKE, ESP, tunnel vs transport) and WireGuard; read netfilter hooks and a stateful ruleset.
- **Must answer:** Why is WireGuard simpler than IPsec? What is the MTU cost of a tunnel? Stateful vs stateless filtering? Where do `iptables` tables and chains sit on the packet path?
- **Lab:** `labs/03-networking-fundamentals`. **Bank:** `networking.md`.

#### A17 Packet capture with tcpdump and Wireshark · P0
- **Learn:** capture the right packets at the right interface and read handshakes, retransmits, resets and zero windows.
- **Must answer:** Where do you capture when NAT is involved? Which filter finds only SYNs or RSTs? How do you tell client-side from server-side latency in a trace? How do you decrypt TLS in a lab?
- **Lab:** `labs/03-networking-fundamentals`. **Bank:** `networking.md`, `troubleshooting-scenarios.md`.

#### A18 Numbers: capacity maths, latency, queueing, percentiles · P0
- **Learn:** estimate QPS, storage, bandwidth and cost quickly; apply Little's Law and utilisation-latency curves; reason about percentiles.
- **Must answer:** Why does latency explode above about 80% utilisation? Why can you not average percentiles? What is the p99 of a request that fans out to 100 backends? How many nines does a serial dependency chain give?
- **Lab:** none (worked exercises). **Bank:** `numbers.md` (20).

#### A19 Distributed systems for SREs · P1 (added 2026-12-20)
- **Learn:** explain failure detection, quorum, leases, fencing tokens, idempotent retries and backpressure as one subject.
- **Must answer:** How can two workers hold one lock? How long should a queue be? What may have happened when a write timed out?
- **Lab:** `labs/26-distributed-systems`. **Bank:** `reliability-patterns.md`.

---

## Part B: The Life of a Request (`docs/02-life-of-a-request/`) · P0 · flagship · pilot

One connected chapter in ten pages. Every hop gets: what it does, the state it holds, how it fails,
how to observe it, and the exact command.

#### B0 Overview: the whole path on one page
- **Learn:** draw the full path from Enter key to application `accept()` and back, naming every component that holds state.
- **Must answer:** What are the hops? Which ones terminate TCP or TLS? Where does the client IP get lost? Where are the timeouts?
- **Bank:** `life-of-a-request.md` (45).

#### B1 Client and DNS
- **Learn:** URL parsing, HSTS, HTTP cache, service worker, connection pool; stub resolver to authoritative; Happy Eyeballs.
- **Must answer:** What can answer the request before any packet leaves the machine? Who caches the DNS answer and for how long? How do geo and latency routing know where I am (ECS)? What does the HTTPS record add?

#### B2 TCP, TLS and HTTP
- **Learn:** SYN and accept queues, initial window, slow start; TLS 1.2 vs 1.3, SNI, ALPN, resumption, 0-RTT; HTTP versions on the wire.
- **Must answer:** How many round trips before the first byte of response? What fills the accept queue and what does the client see? What is replayable in 0-RTT? Where does head-of-line blocking live in each HTTP version?

#### B3 Edge and cloud load balancer
- **Learn:** anycast, CDN cache keys, WAF and DDoS layers; L4 vs L7 balancers, target types, health checks, cross-zone, idle timeouts, draining, client-IP preservation.
- **Must answer:** What does the edge terminate? Instance vs IP targets: what changes in the packet path? What does PROXY protocol carry that `X-Forwarded-For` cannot?

#### B4 Cluster entry and the Service layer
- **Learn:** NodePort/LoadBalancer, Gateway API or ingress proxy, upstream connection reuse; ClusterIP, kube-proxy in iptables/IPVS/nftables, eBPF replacement, DNAT, conntrack, EndpointSlices, `externalTrafficPolicy`, affinity.
- **Must answer:** Why does an ingress proxy usually bypass the ClusterIP? What exactly is a ClusterIP? What happens to live connections when an endpoint is removed? Why does `externalTrafficPolicy: Local` preserve the client IP?

#### B5 Pod network and the container
- **Learn:** CNI, veth, bridge vs routed vs overlay vs ENI, MTU, NetworkPolicy enforcement, mesh sidecar and ambient paths, the listening socket and accept queue, readiness; the return path and SNAT.
- **Must answer:** How does a packet get from the node into the pod's namespace? What does an overlay cost? Where is NetworkPolicy enforced? How does the reply find its way back, and when is routing asymmetric?

#### B6 Failure and timing catalogue
- **Learn:** diagnose the classic failures from symptoms: idle-timeout 502/504, keepalive reuse races, graceful-shutdown races, readiness vs liveness, `ndots:5`, conntrack and port exhaustion, MTU black holes, cold starts.
- **Must answer:** For each: what is the mechanism, what does the client see, how do you prove it, how do you fix it?
- **Bank:** `troubleshooting-scenarios.md`.

#### B7 AWS variant
- **Learn:** the same path through Route 53, CloudFront, ALB/NLB, AWS Load Balancer Controller and the VPC CNI.
- **Must answer:** What differs when pods have VPC IPs? Which timeouts and defaults matter on ALB and NLB? How do readiness gates fix the deploy race?

#### B8 Egress: a pod calls the internet
- **Learn:** pod to external service: DNS, SNAT at the node, NAT gateway, port allocation, egress policy.
- **Must answer:** What source IP does the outside world see? What exhausts first under load? How do you give a pod a stable egress IP?

#### B9 Interview section, cheat sheet and self-check
- **Learn:** deliver the 60-second, 5-minute and 20-minute versions of the answer.
- **Lab:** `labs/02-life-of-a-request` (trace one request hop by hop on kind; nine break-it exercises).

---

## Part C: Containers and Kubernetes (`docs/03-kubernetes/`)

#### C1 Container images: OCI spec, layers, overlayfs · P0
- **Learn:** describe an image as manifest, config and layer blobs addressed by digest; explain overlayfs lower/upper/merged and copy-on-write.
- **Must answer:** What is a digest and why sign it rather than a tag? What is in an image index? Why does deleting a file in a later layer not shrink the image?
- **Lab:** `labs/04-containers` (unpack an image by hand). **Bank:** `containers.md` (25).

#### C2 Runtimes: runc, containerd, CRI, rootless · P0
- **Learn:** trace `kubectl run` to `runc create`; explain shims, the CRI, sandbox (pause) containers, user namespaces and rootless mode.
- **Must answer:** What does the pause container hold? Why did dockershim go away? What does a sandboxed runtime (gVisor, Kata) trade? What does rootless still not protect against?
- **Lab:** `labs/04-containers`. **Bank:** `containers.md`.

#### C3 Image builds, distroless and hardening · P1
- **Learn:** write cache-efficient multi-stage builds; choose base images; harden with non-root, read-only root and minimal contents.
- **Must answer:** What invalidates the build cache? How do BuildKit cache mounts and secrets work? What do you lose with distroless and how do you debug it (ephemeral containers)?
- **Lab:** `labs/04-containers`. **Bank:** `containers.md`.

#### C4 API server: request path, admission, watch · P0
- **Learn:** follow a request through authentication, authorisation, mutating admission, schema validation, validating admission and etcd; explain watches, resourceVersion, informers and API Priority and Fairness.
- **Must answer:** In what order do admission plugins run and why? How does a watch survive a disconnect? What makes the API server slow, and what does a 429 mean? What is server-side apply?
- **Lab:** `labs/05-kubernetes-internals` (raw watch, audit log). **Bank:** `kubernetes-internals.md` (60).

#### C5 etcd: Raft, MVCC, compaction, backup · P0
- **Learn:** explain leader election and log replication, quorum maths, revisions, compaction and defragmentation, and restore.
- **Must answer:** Why odd member counts? What happens when quorum is lost? Why does the database stay large after deleting objects? What does "etcdserver: mvcc: database space exceeded" need? How fast must the disk be?
- **Lab:** `labs/05-kubernetes-internals` (inspect keys, snapshot, restore). **Bank:** `kubernetes-internals.md`.

#### C6 Scheduler · P0
- **Learn:** explain the scheduling cycle (queue, filter, score, reserve, bind), affinity, taints, topology spread, priority and preemption.
- **Must answer:** Why is my pod Pending? How does preemption choose victims? What is the difference between `requiredDuringScheduling` and `preferred`? Why does topology spread not rebalance?
- **Lab:** `labs/05-kubernetes-internals` (read scheduler decisions). **Bank:** `kubernetes-internals.md`.

#### C7 Controllers and the reconcile loop · P0
- **Learn:** describe level-triggered reconciliation, informers and work queues, owner references and garbage collection, leader election.
- **Must answer:** Why level-triggered rather than edge-triggered? What happens if a controller misses an event? How does a Deployment become pods, step by step? What are finalizers and how do they get stuck?
- **Lab:** `labs/05-kubernetes-internals`. **Bank:** `kubernetes-internals.md`.

#### C8 Kubelet, pod lifecycle, probes, graceful shutdown · P0
- **Learn:** explain the sync loop, PLEG, static pods, init and sidecar containers, the three probes, termination sequence and node pressure eviction.
- **Must answer:** What exactly happens on `kubectl delete pod`? Why can a liveness probe cause an outage? When does a node go NotReady and what follows? How do native sidecars change start and stop order?
- **Lab:** `labs/09-graceful-shutdown`. **Bank:** `kubernetes-internals.md`, `troubleshooting-scenarios.md`.

#### C9 Requests, limits, QoS, throttling and OOM · P0
- **Learn:** map requests and limits to cgroup settings; predict throttling and OOM behaviour; set sane defaults.
- **Must answer:** Why is a pod throttled at 30% average CPU? Should you set CPU limits? How is QoS class derived and how does it affect eviction and `oom_score_adj`? What does in-place resize change?
- **Lab:** `labs/05-kubernetes-internals` (observe `cpu.stat` throttling). **Bank:** `kubernetes-internals.md`.

#### C10 Workloads and rollouts · P0
- **Learn:** choose between Deployment, StatefulSet, DaemonSet and Job; tune `maxSurge`/`maxUnavailable`; use PodDisruptionBudgets correctly.
- **Must answer:** What guarantees does a StatefulSet give and not give? How does a rollout get stuck? What does a PDB protect against and what does it not? How do Jobs handle retries and indexed completion?
- **Lab:** `labs/09-graceful-shutdown`. **Bank:** `kubernetes-workloads.md` (30).

#### C11 Cluster networking and CNI models · P0
- **Learn:** state the Kubernetes network model; compare bridge, routed (BGP), overlay (VXLAN, Geneve) and cloud-native (ENI) designs.
- **Must answer:** What must a CNI plugin do on ADD? Overlay vs native routing trade-offs? How does IPAM run out? What does the MTU have to be?
- **Lab:** `labs/06-kubernetes-networking`. **Bank:** `kubernetes-networking.md` (50).

#### C12 Services, kube-proxy and eBPF dataplanes · P0
- **Learn:** explain Service types, EndpointSlices, kube-proxy in iptables, IPVS and nftables modes, and Cilium's socket-level load balancing.
- **Must answer:** Why iptables, why it stopped scaling, what nftables and eBPF change? What happens to existing connections when endpoints change? What fails at 5,000 Services?
- **Lab:** `labs/06-kubernetes-networking`. **Bank:** `kubernetes-networking.md`.

#### C13 Cluster DNS and CoreDNS · P0
- **Learn:** follow a pod's lookup through `resolv.conf`, search domains, CoreDNS plugins and upstream; tune and scale it.
- **Must answer:** Why `ndots:5`? Why five-second DNS delays? How does NodeLocal DNSCache help? How do headless Services and StatefulSet names resolve?
- **Lab:** `labs/06-kubernetes-networking`. **Bank:** `kubernetes-networking.md`.

#### C14 Ingress and Gateway API · P0
- **Learn:** explain the Ingress model and its limits; model GatewayClass, Gateway and Routes; plan a migration off ingress-nginx.
- **Must answer:** Why was Gateway API created? Who owns which resource? How does cross-namespace routing stay safe (ReferenceGrant)? What does ingress-nginx retirement mean for an existing estate?
- **Lab:** `labs/06-kubernetes-networking`. **Bank:** `kubernetes-networking.md`.

#### C15 NetworkPolicy · P1
- **Learn:** write default-deny and allow rules; know what the API cannot express; compare with Cilium and AdminNetworkPolicy.
- **Must answer:** Is policy enforced on new connections or packets? Why does my policy do nothing? How do you allow DNS? How do you roll out default-deny safely?
- **Lab:** `labs/07-networkpolicy-cilium`. **Bank:** `kubernetes-networking.md`, `security.md`.

#### C16 Service mesh: Istio (sidecar and ambient), Linkerd · P1
- **Learn:** explain the data path in sidecar and ambient modes, mTLS identity, xDS, and what a mesh costs.
- **Must answer:** Do you need a mesh? Why did p99 double after enabling it? How does traffic get redirected into the proxy? What does ambient remove and what does it keep?
- **Lab:** `labs/07-networkpolicy-cilium` (optional mesh section). **Bank:** `service-mesh.md` (25).

#### C17 Multi-cluster networking · P2
- **Learn:** compare flat networks, gateways, Cilium ClusterMesh, Istio multi-cluster and the MCS API.
- **Must answer:** How do Services resolve across clusters? What fails when one cluster is down? How do identities federate?
- **Lab:** none. **Bank:** `kubernetes-networking.md`.

#### C18 Storage: CSI, PV/PVC, topology, snapshots · P0
- **Learn:** follow provision, attach, mount; explain binding modes, access modes, reclaim, expansion, snapshots and performance pitfalls.
- **Must answer:** Why is my pod stuck ContainerCreating with a volume? Why `WaitForFirstConsumer`? What happens to a StatefulSet volume when a zone fails? RWO vs RWOP vs RWX?
- **Lab:** `labs/05-kubernetes-internals`. **Bank:** `kubernetes-storage.md` (20).

#### C19 RBAC, ServiceAccounts and workload identity · P0
- **Learn:** evaluate RBAC by hand; explain bound ServiceAccount tokens and token projection; map IRSA, EKS Pod Identity and GKE Workload Identity.
- **Must answer:** How does a pod get cloud credentials without a secret? What can escalate privileges in RBAC (`bind`, `escalate`, `impersonate`, pod create)? What is in the projected token?
- **Lab:** `labs/05-kubernetes-internals`. **Bank:** `kubernetes-security.md` (35).

#### C20 Pod security and secrets · P0
- **Learn:** apply Pod Security Standards; explain what a Secret is and is not; enable encryption at rest and external secret stores.
- **Must answer:** What can a privileged pod do to the node? Are Secrets encrypted? How do you rotate a secret without a restart? Baseline vs Restricted?
- **Lab:** shares `labs/06-supply-chain` policies. **Bank:** `kubernetes-security.md`.

#### C21 Extensibility: CRDs, operators, webhooks, admission policy · P1
- **Learn:** design a CRD and controller; choose between webhook, ValidatingAdmissionPolicy and MutatingAdmissionPolicy.
- **Must answer:** What makes a good operator? How do conversion webhooks work? What happens to the cluster when a webhook is down? When is CEL enough?
- **Lab:** `labs/12-controller` (controller-runtime). **Bank:** `kubernetes-internals.md`.

#### C22 Autoscaling: HPA, VPA, KEDA, Cluster Autoscaler, Karpenter · P1
- **Learn:** explain each control loop, its inputs and delays; combine them safely.
- **Must answer:** Why did HPA not scale? HPA formula and stabilisation? Karpenter vs Cluster Autoscaler, and when the default flips? How do you scale on queue depth?
- **Lab:** `labs/08-autoscaling`. **Bank:** `autoscaling.md` (25).

#### C23 Cluster operations: upgrades and node lifecycle · P0
- **Learn:** plan a version upgrade within skew policy; drain and replace nodes; handle API deprecations.
- **Must answer:** In what order do you upgrade components? What blocks a drain? How do you upgrade with zero downtime and how do you roll back?
- **Lab:** inline kind upgrade. **Bank:** `kubernetes-operations.md` (30).

#### C24 Multi-tenancy and cost · P1
- **Learn:** compare namespace, virtual-cluster and cluster-per-tenant models; apply quotas, limits, priority and cost allocation.
- **Must answer:** What isolation does a namespace not give? When do you need separate clusters? How do you attribute shared cost?
- **Lab:** none. **Bank:** `kubernetes-operations.md`, `platform.md`.

#### C25 Scale limits and large clusters · P1
- **Learn:** know the documented limits and what actually breaks first (etcd, API server, kube-proxy, IPAM, DNS).
- **Must answer:** What limits a cluster to 5,000 nodes? What do you tune at 1,000 nodes? When do you shard into more clusters?
- **Lab:** KWOK-based scale experiment in `labs/05-kubernetes-internals`. **Bank:** `kubernetes-operations.md`.

#### C26 Disaster recovery for clusters · P0
- **Learn:** restore etcd, rebuild from GitOps, back up volumes (Velero), and choose a recovery strategy by RPO/RTO.
- **Must answer:** What does an etcd snapshot not contain? Restore or rebuild? How do you test DR?
- **Lab:** `labs/05-kubernetes-internals`. **Bank:** `kubernetes-operations.md`.

#### C27 Troubleshooting playbook · P0
- **Learn:** a hypothesis tree and commands for Pending, CrashLoopBackOff, ImagePullBackOff, OOMKilled, NotReady, DNS latency, 502/503/504, stuck Terminating, slow API server, etcd problems, webhook outages.
- **Must answer:** For each symptom: the first three commands, the common root causes in order of likelihood, and the fix.
- **Lab:** `labs/10-troubleshooting` (broken-cluster scenarios). **Bank:** `troubleshooting-scenarios.md` (40).

---

## Part D: Cloud (`docs/04-cloud/`) · AWS primary, GCP and Azure equivalents in tables

#### D1 VPC design: subnets, routing, NAT, IPv6 · P0
- **Learn:** design a VPC CIDR plan; explain route tables, internet and NAT gateways, security groups vs NACLs.
- **Must answer:** What makes a subnet public? How do you size CIDRs for EKS? Stateful vs stateless filtering in AWS? What does a NAT gateway cost and limit?
- **Lab:** `labs/11-terraform-localstack`. **Bank:** `cloud-aws.md` (60).

#### D2 Connectivity: peering, Transit Gateway, PrivateLink, endpoints · P0
- **Learn:** choose between peering, TGW, PrivateLink, gateway and interface endpoints, VPN and Direct Connect.
- **Must answer:** Why is peering not transitive? When PrivateLink instead of peering? How do you connect 200 VPCs? How do overlapping CIDRs get handled?
- **Bank:** `cloud-aws.md`.

#### D3 IAM: policy evaluation, roles, STS, federation · P0
- **Learn:** evaluate a request across identity, resource, boundary, session and SCP policies; explain AssumeRole and OIDC federation.
- **Must answer:** Explicit deny vs implicit deny? How does cross-account access work? What is the confused-deputy problem? How does a CI job get AWS credentials without a secret?
- **Lab:** `labs/11-terraform-localstack`. **Bank:** `cloud-aws.md`, `security.md`.

#### D4 Multi-account strategy · P0
- **Learn:** design an organisation with OUs, SCPs, centralised logging, networking and identity.
- **Must answer:** Why many accounts? What belongs in an SCP vs an IAM policy? How do you vend accounts safely?
- **Bank:** `cloud-aws.md`.

#### D5 EKS specifics · P0
- **Learn:** explain the managed control plane, VPC CNI and ENIs, IP exhaustion and prefix delegation, node groups, access entries, add-ons, Karpenter on EKS.
- **Must answer:** Why do pods run out of IPs? How is max-pods computed? Managed node groups vs Karpenter vs Auto Mode? How do you upgrade EKS?
- **Bank:** `cloud-aws.md`, `kubernetes-operations.md`.

#### D6 Load balancers: ALB, NLB, GWLB · P0
- **Learn:** pick a load balancer and target type; set health checks, timeouts, cross-zone and draining correctly.
- **Must answer:** ALB vs NLB? Instance vs IP targets? Why 502 vs 503 vs 504 from an ALB? How does client IP preservation work?
- **Bank:** `cloud-aws.md`.

#### D7 DNS and edge: Route 53, CloudFront, WAF · P0
- **Learn:** use routing policies and health checks; design CloudFront behaviours and cache keys; place WAF and Shield.
- **Must answer:** Alias vs CNAME? How fast is DNS failover really? How do you invalidate safely? Origin protection?
- **Bank:** `cloud-aws.md`.

#### D8 Storage behaviour: S3, EBS, EFS · P0
- **Learn:** explain S3 consistency, durability and request-rate scaling; EBS volume types and limits; EFS modes.
- **Must answer:** What does eleven nines mean and not mean? Why is my EBS volume slow (burst, instance limits)? When EFS over EBS?
- **Bank:** `cloud-aws.md`.

#### D9 Databases: RDS and Aurora reliability · P0
- **Learn:** explain Multi-AZ failover, read replicas, Aurora storage, backups and point-in-time recovery, connection management.
- **Must answer:** What happens during an RDS failover and how long? Aurora vs RDS replication? How do you upgrade a major version with minimal downtime?
- **Bank:** `cloud-aws.md`, `database-reliability.md`.

#### D10 Resilience: multi-AZ, multi-region, quotas · P0
- **Learn:** apply static stability, control-plane vs data-plane thinking, cell-based design and quota management.
- **Must answer:** What fails when an AZ fails? Why avoid control-plane dependencies in recovery? Active-active vs active-passive cost and complexity?
- **Bank:** `cloud-aws.md`, `system-design.md`.

#### D11 Cost optimisation and FinOps · P1
- **Learn:** find the big cost drivers; use commitments, Spot and rightsizing; build unit economics.
- **Must answer:** Where does the money go in a typical EKS bill? How do you cut data-transfer cost? Savings Plans vs Reserved Instances vs Spot?
- **Bank:** `finops.md` (15).

#### D12 GCP and Azure equivalents · P1
- **Learn:** translate every AWS concept in Part D to GCP and Azure, noting real behavioural differences.
- **Must answer:** Global VPC in GCP vs regional in AWS? Azure identity model differences? GKE and AKS networking modes?
- **Bank:** `cloud-aws.md`.

---

## Part E: IaC, CI/CD, GitOps, Release Engineering (`docs/05-iac-cicd-gitops/`)

#### E1 Terraform core: graph, plan, apply, providers · P0
- **Learn:** explain how Terraform builds a dependency graph, refreshes, diffs and applies; how providers and the lock file work.
- **Must answer:** What does `plan` actually compare? Why "known after apply"? How do `count` and `for_each` differ in state? What is the provider protocol?
- **Lab:** `labs/11-terraform` (no-cloud providers; see `DECISIONS.md` D-015). **Bank:** `terraform-iac.md` (50).

#### E2 State: backends, locking, drift, import, refactoring · P0
- **Learn:** operate state safely: remote backends, locking, `import` and `moved` and `removed` blocks, state surgery, drift detection.
- **Must answer:** What happens with two concurrent applies? How do you recover a corrupted or lost state? How do you rename a resource without destroying it? What secrets end up in state?
- **Lab:** `labs/11-terraform`. **Bank:** `terraform-iac.md`.

#### E3 Modules, environments and blast radius · P0
- **Learn:** design module boundaries, environment layout, monorepo vs polyrepo, Terragrunt or stacks, and state splitting.
- **Must answer:** How big should a state be? Workspaces vs directories? How do you promote a change through environments? How do you version modules?
- **Bank:** `terraform-iac.md`.

#### E4 Testing, policy and the OpenTofu split · P0
- **Learn:** use `validate`, `terraform test`, plan-time policy and integration tests; explain the licence change and what differs in OpenTofu.
- **Must answer:** What can you test without applying? Where does policy as code fit? Terraform or OpenTofu for a new platform?
- **Bank:** `terraform-iac.md`.

#### E5 Alternatives: Crossplane, Pulumi, Ansible · P1
- **Learn:** compare reconciliation-based (Crossplane), general-purpose-language (Pulumi) and procedural (Ansible) approaches.
- **Must answer:** Terraform vs Crossplane: which default and when it flips? What is configuration drift under each model? Where does Ansible still fit?
- **Bank:** `terraform-iac.md`.

#### E6 CI/CD architecture and engines · P0
- **Learn:** design a pipeline (build once, promote artefact); compare GitHub Actions, GitLab CI, Jenkins and Tekton execution models.
- **Must answer:** What makes a pipeline trustworthy and fast? How do secrets and OIDC work in CI? How do you stop a compromised action?
- **Lab:** workflows in `labs/06-supply-chain`. **Bank:** `cicd.md` (45).

#### E7 Runners, caching and artefacts · P0
- **Learn:** run ephemeral, autoscaled runners; design caches that are correct; manage registries and retention.
- **Must answer:** Self-hosted vs hosted runners and the security trade-off? Why is my cache making builds wrong? How do you cut a 40-minute build?
- **Bank:** `cicd.md`.

#### E8 GitOps with Argo CD and Flux · P0
- **Learn:** explain pull-based reconciliation; app-of-apps, ApplicationSets, sync waves and hooks, drift and self-heal; Flux's controller model.
- **Must answer:** Push vs pull deploys? How do you handle secrets in GitOps? How do you promote between environments? Argo CD vs Flux?
- **Lab:** `labs/13-gitops-argocd`. **Bank:** `gitops.md` (30).

#### E9 Progressive delivery · P1
- **Learn:** run canary and blue/green with Argo Rollouts and metric analysis; use feature flags to decouple deploy from release.
- **Must answer:** What metric gates a canary and for how long? Canary vs blue/green vs flags? How do you canary a stateful or schema change?
- **Lab:** `labs/13-gitops-argocd`. **Bank:** `release-engineering.md` (25).

#### E10 Trunk-based development and release safety · P0
- **Learn:** explain branching strategies, merge queues, release trains, change freeze trade-offs, rollback vs roll-forward.
- **Must answer:** Why trunk-based? How do you make a deploy boring? What are the DORA metrics and how do they get gamed?
- **Bank:** `release-engineering.md`.

#### E11 Database migrations in pipelines · P0
- **Learn:** apply expand-and-contract; run online schema changes; order migrations with deploys.
- **Must answer:** How do you rename a column with zero downtime? What makes a migration lock a table? How do you roll back a migration?
- **Bank:** `release-engineering.md`, `database-reliability.md`.

---

## Part F: DevSecOps and Software Supply Chain (`docs/06-devsecops-supply-chain/`) · P1 · flagship

#### F1 The supply chain as one story: threat model and controls
- **Learn:** name the attack points from developer to cluster and the control that addresses each.
- **Must answer:** Where can an attacker get in? Which control stops which attack, and which attacks does each control not stop?
- **Bank:** `supply-chain.md` (55).

#### F2 Policy as code on IaC: Checkov and alternatives
- **Learn:** explain how Checkov parses Terraform, Kubernetes and Dockerfiles; write custom YAML and Python policies; manage baselines, skips and SARIF; compare Trivy config, Conftest/OPA and Sentinel.
- **Must answer:** What can a static scan not know? How do you manage false positives without training people to ignore the tool? Plan scan vs HCL scan?
- **Lab:** `labs/06-supply-chain` (part 1). **Bank:** `policy-as-code.md` (30).

#### F3 Admission control with Kyverno
- **Learn:** explain the architecture (webhooks, background, reports, cleanup), the CEL policy types, exceptions, audit-to-enforce rollout, CLI testing, and failure-policy design.
- **Must answer:** What happens when Kyverno is down? How does a cluster lock itself out and how do you recover? How do you migrate from `ClusterPolicy`? How do you roll out a new policy with zero breakage?
- **Lab:** `labs/06-supply-chain` (part 2). **Bank:** `policy-as-code.md`.

#### F4 Kyverno vs Gatekeeper vs ValidatingAdmissionPolicy
- **Learn:** compare by language, where evaluation runs, mutation and generation, reporting and failure modes.
- **Must answer:** Which default, and when does it flip? What can only a webhook do?
- **Bank:** `policy-as-code.md`.

#### F5 SBOMs and vulnerability management: Syft, Grype, Trivy, VEX
- **Learn:** generate and read SPDX and CycloneDX; explain how matching works and why it produces false positives; use VEX.
- **Must answer:** What does an SBOM tell you and not tell you? Why do two scanners disagree? How do you set a policy that does not block every build?
- **Lab:** `labs/06-supply-chain` (part 3). **Bank:** `supply-chain.md`.

#### F6 Sigstore in depth: Fulcio, Rekor, Cosign, TUF
- **Learn:** explain keyless signing end to end and what each component proves; bundles; offline verification.
- **Must answer:** Why does a ten-minute certificate verify months later? What does Rekor prove and to whom? What if Fulcio or the OIDC provider is compromised?
- **Lab:** `labs/06-supply-chain` (part 4). **Bank:** `supply-chain.md`.

#### F7 SLSA, in-toto, provenance and reproducible builds
- **Learn:** explain Build and Source track levels, the in-toto statement, and what provenance lets a verifier decide.
- **Must answer:** What does SLSA Build L3 require that L2 does not? What does provenance not prove? Why are reproducible builds hard?
- **Bank:** `supply-chain.md`.

#### F8 Signed-image admission end to end · pilot
- **Learn:** build the whole chain: SBOM, scan, keyless sign by digest, attest, and admit only verified images with `ImageValidatingPolicy`.
- **Must answer:** What exactly does the cluster check at admission? How does each attack fail? How do you roll this out without an outage? What can still go wrong?
- **Lab:** `labs/06-supply-chain` (parts 3 to 5). **Bank:** `supply-chain.md`, `troubleshooting-scenarios.md`.

#### F9 Secrets: Vault, External Secrets, SOPS
- **Learn:** compare dynamic secrets, sync operators and encrypted-in-Git; design rotation.
- **Must answer:** How does a pod authenticate to Vault? What is the blast radius of each model? How do you rotate without downtime?
- **Bank:** `security.md` (40).

#### F10 Runtime security and hardening: Falco, Tetragon, CIS, registries
- **Learn:** explain syscall- and eBPF-based detection and enforcement; apply CIS benchmarks; secure registries.
- **Must answer:** Detection vs enforcement? What does runtime security see that admission cannot? How do you respond to a compromised pod?
- **Bank:** `security.md`.

---

## Part G: Observability and SRE (`docs/07-observability-sre/`)

#### G1 SLIs, SLOs, SLAs and error budgets · P0
- **Learn:** choose SLIs from user journeys; set SLOs; compute and spend error budgets.
- **Must answer:** What is a good SLI? How many minutes is 99.9% over 30 days (about 43)? What do you do when the budget is gone? Why not 100%?
- **Lab:** `labs/14-slo-burn-rate`. **Bank:** `sre-slo.md` (40).

#### G2 Burn-rate alerting · P0
- **Learn:** derive multi-window, multi-burn-rate alerts and their detection times.
- **Must answer:** Why does a 14.4x burn over one hour page? Why two windows? What does this miss for low-traffic services?
- **Lab:** `labs/14-slo-burn-rate`. **Bank:** `sre-slo.md`.

#### G3 Prometheus internals · P0
- **Learn:** explain scrape, the TSDB (head, WAL, blocks, compaction), staleness, and cardinality.
- **Must answer:** What is a series and what does one cost? Why did Prometheus run out of memory? Pull vs push? What happens on restart?
- **Lab:** `labs/14-slo-burn-rate`. **Bank:** `prometheus.md` (45).

#### G4 PromQL mastery · P0
- **Learn:** write correct `rate`, aggregation, histogram-quantile, join and subquery expressions.
- **Must answer:** `rate` vs `irate` vs `increase`? Why must `rate` come before `sum`? How do histogram quantiles lie? How do native histograms help?
- **Lab:** `labs/14-slo-burn-rate`. **Bank:** `prometheus.md`.

#### G5 Scaling Prometheus: Thanos, Mimir, VictoriaMetrics · P1
- **Learn:** compare federation, remote write and sidecar models; design long-term, multi-tenant metrics.
- **Must answer:** Which architecture for 500 clusters? What does remote write lose under back-pressure? How do you control tenant cardinality?
- **Bank:** `prometheus.md`.

#### G6 Grafana and dashboard design · P0
- **Learn:** build dashboards as code that answer questions (RED/USE, golden signals).
- **Must answer:** What goes on a service's first dashboard? How do you stop dashboard sprawl?
- **Bank:** `observability.md` (40).

#### G7 OpenTelemetry and tracing · P0
- **Learn:** explain context propagation, the Collector pipeline, head vs tail sampling and semantic conventions.
- **Must answer:** How does a trace cross services? Where do you sample and what do you lose? Agent vs gateway Collector?
- **Lab:** `labs/17-llm-telemetry` (shared stack). **Bank:** `observability.md`.

#### G8 Logging: Loki and ELK · P0
- **Learn:** compare index-everything and index-labels designs; build a reliable log pipeline.
- **Must answer:** Loki vs Elasticsearch cost and query trade-offs? How do you avoid losing logs when a node dies? Structured logging and cardinality?
- **Bank:** `observability.md`.

#### G9 eBPF-based observability · P1
- **Learn:** explain what kernel-level instrumentation gives (network flows, profiles, no-code RED metrics) and its limits.
- **Must answer:** What can eBPF not see (TLS payloads, app context)? What is the overhead? Where does it replace sidecars?
- **Bank:** `observability.md`.

#### G10 Alert design and on-call health · P0
- **Learn:** write actionable, symptom-based alerts; measure and fix on-call load.
- **Must answer:** What makes an alert good? How do you fix a noisy rotation? Page vs ticket?
- **Bank:** `incident-management.md` (30).

#### G11 Incident command and postmortems · P0
- **Learn:** run an incident with clear roles; write a blameless postmortem that changes something.
- **Must answer:** What does the incident commander do and not do? Mitigate or root-cause first? What makes an action item real?
- **Bank:** `incident-management.md`.

#### G12 Capacity planning and load testing · P0
- **Learn:** forecast demand, find the bottleneck resource, test with realistic open-loop load.
- **Must answer:** Open vs closed load models and coordinated omission? How much headroom? How do you find the knee?
- **Lab:** `labs/15-load-and-chaos`. **Bank:** `capacity-performance.md` (25).

#### G13 Chaos engineering · P1
- **Learn:** design a hypothesis-driven experiment with a blast radius and abort condition.
- **Must answer:** How is chaos engineering different from breaking things? What do you test first? How do you get approval?
- **Lab:** `labs/15-load-and-chaos`. **Bank:** `reliability-patterns.md`.

#### G14 Reliability patterns · P0
- **Learn:** apply timeouts, retries with jitter and budgets, circuit breakers, bulkheads, load shedding, backpressure and idempotency.
- **Must answer:** How do retries cause outages? How do you set a timeout? What is a retry budget? Metastable failures?
- **Lab:** `labs/15-load-and-chaos`. **Bank:** `reliability-patterns.md` (35).

#### G15 Disaster recovery: RPO, RTO, multi-region · P0
- **Learn:** choose backup-restore, pilot light, warm standby or active-active from RPO/RTO and cost.
- **Must answer:** What is your RPO really, given replication lag? How do you fail back? How do you prove DR works?
- **Bank:** `reliability-patterns.md`, `system-design.md`.

#### G16 Database reliability · P0
- **Learn:** explain replication modes, failover, connection pooling, backups, and safe schema change.
- **Must answer:** Sync vs async replication trade-off? What is split brain and how is it prevented? How do you size a connection pool?
- **Bank:** `database-reliability.md` (25).

---

## Part H: AI and GPU Infrastructure (`docs/08-ai-gpu-infra/`) · P2 · flagship

#### H1 GPU fundamentals
- **Learn:** explain SMs, HBM, memory bandwidth vs compute, tensor cores, PCIe vs NVLink/NVSwitch, NUMA.
- **Must answer:** Why is LLM inference often memory-bandwidth bound? What does NVLink buy? Why does topology matter?
- **Lab:** `labs/24-gpu` (a real GPU, D-017). **Bank:** `gpu-infrastructure.md` (50).

#### H2 The software stack: driver, CUDA, container toolkit
- **Learn:** layer kernel driver, user-space libraries, CUDA and the NVIDIA Container Toolkit; explain version matching.
- **Must answer:** How does a container see a GPU? What breaks on a driver/CUDA mismatch? What does the runtime hook inject?
- **Bank:** `gpu-infrastructure.md`.

#### H3 GPUs in Kubernetes: device plugins and the GPU Operator
- **Learn:** explain the device plugin API, extended resources, each GPU Operator component, RuntimeClass, labels and taints.
- **Must answer:** How does `nvidia.com/gpu: 1` become a device in the container? What does each operator pod do? Why are GPU pods Pending?
- **Lab:** `labs/16-simulated-gpu`. **Bank:** `gpu-infrastructure.md`.

#### H4 Dynamic Resource Allocation
- **Learn:** explain ResourceClaims, DeviceClasses and ResourceSlices and how DRA differs from device plugins.
- **Must answer:** What can DRA express that an integer count cannot? What is its current maturity? How do you migrate?
- **Bank:** `gpu-infrastructure.md`.

#### H5 Sharing GPUs: time-slicing, MIG, MPS, vGPU
- **Learn:** configure each and state its isolation guarantees; choose with a decision table.
- **Must answer:** What isolation does time-slicing lack? When MIG vs MPS? What do `replicas` mean for scheduling?
- **Lab:** `labs/16-simulated-gpu` (real YAML shown, labelled). **Bank:** `gpu-infrastructure.md`.

#### H6 Scheduling GPUs: bin-packing, topology, gang scheduling
- **Learn:** pack GPUs to avoid fragmentation; place by topology; admit jobs all-or-nothing.
- **Must answer:** Why does spread scoring waste GPUs? What is gang scheduling and why does the default scheduler deadlock without it?
- **Lab:** `labs/16-simulated-gpu`. **Bank:** `gpu-infrastructure.md`.

#### H7 Simulated GPU nodes
- **Learn:** build fake GPU nodes with KWOK and a mock device plugin; know what simulation cannot teach.
- **Must answer:** What is real and what is fake in this lab?
- **Lab:** `labs/16-simulated-gpu`.

#### H8 Cloud GPU infrastructure: instances, capacity, cost
- **Learn:** choose instance families for training vs inference; handle quotas, reservations and spot; compute cost per GPU-hour and per million tokens.
- **Must answer:** How do you get capacity at all? When is spot viable? What does a million tokens cost on a given GPU?
- **Bank:** `gpu-infrastructure.md`.

#### H9 Storage and networking for training
- **Learn:** design checkpointing and high-throughput data loading; explain NCCL collectives and RDMA.
- **Must answer:** Why is the GPU idle during training (data starvation)? How often to checkpoint? What traffic pattern does all-reduce create?
- **Bank:** `gpu-infrastructure.md`.

#### H10 GPU failures and node remediation
- **Learn:** recognise XID errors, ECC faults, thermal and power throttling, NCCL hangs, stragglers and driver mismatches; automate detection and remediation.
- **Must answer:** Which XIDs mean replace the card? How do you find a straggler? How do you drain a bad GPU node without killing a week-long job?
- **Bank:** `gpu-infrastructure.md`, `troubleshooting-scenarios.md`.

#### H11 Kueue in depth
- **Learn:** model ResourceFlavors, ClusterQueues, LocalQueues, cohorts, borrowing, preemption, fair sharing, admission checks and integrations.
- **Must answer:** Why is the default scheduler not enough? How does borrowing and reclaim work? How does Kueue interact with the scheduler and the autoscaler?
- **Lab:** `labs/17-kueue`. **Bank:** `batch-scheduling.md` (30).

#### H12 Kueue vs Volcano vs YuniKorn vs Run:ai; tenancy and chargeback
- **Learn:** choose a batch system with a decision framework; design quota and chargeback for an internal GPU cloud.
- **Must answer:** Which one, and when does the default flip? How do you set quotas so GPUs are neither idle nor fought over?
- **Lab:** `labs/17-kueue`. **Bank:** `batch-scheduling.md`.

#### H13 Training vs inference platform design
- **Learn:** contrast workload shapes, failure tolerance, scheduling and cost models.
- **Must answer:** Why separate pools? What is the SLO of a training platform?
- **Bank:** `llm-serving.md` (40).

#### H14 Model serving stacks
- **Learn:** compare vLLM, Triton, KServe, TensorRT-LLM and current Kubernetes-native LLM serving projects.
- **Must answer:** Which stack for which workload? Where does routing and the gateway sit?
- **Bank:** `llm-serving.md`.

#### H15 Inference performance: batching, KV cache, quantisation, sizing
- **Learn:** explain continuous batching, prefill vs decode, KV-cache memory maths and quantisation trade-offs.
- **Must answer:** How much GPU memory does this model need at this context length and concurrency? Why does TTFT rise under load?
- **Bank:** `llm-serving.md`.

#### H16 Inference autoscaling and cold start
- **Learn:** scale on queue depth or concurrency rather than GPU utilisation; cut model load time.
- **Must answer:** Why is GPU utilisation a bad scaling signal? How do you scale from zero? What dominates cold start?
- **Lab:** `labs/18-llm-telemetry`. **Bank:** `llm-serving.md`.

#### H17 LLM inference telemetry
- **Learn:** measure TTFT, inter-token latency, tokens per second, queue time, batch size and KV-cache use; define SLOs for streaming responses.
- **Must answer:** What is a good SLO for a streaming endpoint? Which metric tells you the server is saturated?
- **Lab:** `labs/18-llm-telemetry`. **Bank:** `llm-observability.md` (30).

#### H18 GPU and node signals: DCGM
- **Learn:** read utilisation, memory, power, temperature, clocks and XID metrics.
- **Must answer:** GPU utilisation is 100% but throughput is poor: why?
- **Lab:** `labs/18-llm-telemetry`. **Bank:** `llm-observability.md`.

#### H19 Distributed training: DDP, process groups and torchrun (added 2026-12-20)
- **Learn:** explain one training step, process groups, what `torchrun` does and does not do.
- **Must answer:** How can a job hang with every machine healthy?
- **Lab:** `labs/24-gpu`. **Bank:** `gpu-infrastructure.md`.

#### H20 One worker stops: hangs, diagnosis and checkpoint recovery (added 2026-12-20)
- **Learn:** tell crashed, frozen and stuck workers apart; write and restore checkpoints safely.
- **Must answer:** One of eight workers stopped responding and seven hang: walk through it.
- **Lab:** `labs/24-gpu`. **Bank:** `gpu-infrastructure.md`, `troubleshooting-scenarios.md`.

#### H21 Training platform SLOs, observability and LoRA fine-tuning jobs (added 2026-12-20)
- **Learn:** choose SLIs, classify failures by cause, explain what LoRA changes for the platform.
- **Must answer:** Job success fell from 97% to 88%: is it us or the users?
- **Lab:** `labs/24-gpu`. **Bank:** `gpu-infrastructure.md`, `troubleshooting-scenarios.md`.

---

## Part I: Network Engineering depth (`docs/09-network-engineering/`) · P2

#### I1 Data-centre topologies: Clos and leaf-spine
- **Learn:** size a fabric, compute oversubscription, explain why Clos replaced three-tier. **Must answer:** How many spines? What is the failure domain? **Bank:** `network-engineering.md` (50).

#### I2 BGP
- **Learn:** explain sessions, path attributes, best-path selection, communities, route reflectors, eBGP in the data centre. **Must answer:** How does a route leak happen? How do you drain a device with BGP? How does convergence work?

#### I3 OSPF, IS-IS and ECMP
- **Learn:** link-state basics, areas, SPF; ECMP hashing and its pitfalls. **Must answer:** Why BGP rather than OSPF in large fabrics? What is hash polarisation? Elephant flows?

#### I4 VXLAN, EVPN and SDN
- **Learn:** overlay encapsulation, VTEPs, EVPN control plane, controller-based networks. **Must answer:** Why EVPN over flood-and-learn? What does the overlay cost in MTU and visibility?

#### I5 Load balancer internals: Maglev and DSR
- **Learn:** consistent hashing, connection tracking, direct server return, ECMP in front of L4 balancers. **Must answer:** How do connections survive a balancer failure? Why DSR?

#### I6 DNS architecture at scale
- **Learn:** authoritative and recursive design, anycast DNS, split horizon, failure modes. **Must answer:** How do you make DNS survive a region loss? TTL strategy?

#### I7 CDN and anycast design
- **Learn:** PoP selection, cache hierarchy, anycast stability, origin shielding. **Must answer:** Anycast vs DNS-based steering? How do you drain a PoP?

#### I8 Zero trust networking
- **Learn:** identity-based access, device posture, mTLS everywhere, replacing the VPN. **Must answer:** What does zero trust change in practice? Where does the policy decision live?

#### I9 Firewall and WAF design
- **Learn:** segmentation, stateful scale limits, WAF rule tuning and bypass. **Must answer:** Where do firewalls fail at scale? How do you run a WAF without blocking customers?

#### I10 Fabrics for AI clusters: InfiniBand, RoCE, congestion control
- **Learn:** RDMA, lossless Ethernet (PFC, ECN, DCQCN), NCCL traffic patterns, rail-optimised designs. **Must answer:** InfiniBand vs RoCE? What is a PFC storm? Why are AI flows hard for ECMP?

#### I11 Network troubleshooting methodology
- **Learn:** a layered, bisecting method with the right tool at each layer. **Must answer:** "Service A cannot reach service B": walk me through it. **Bank:** `troubleshooting-scenarios.md`.

---

## Part J: Platform Engineering (`docs/10-platform-engineering/`) · P1

#### J1 Platform as a product
- **Learn:** treat developers as customers; define the platform's scope, roadmap and adoption strategy. **Must answer:** How do you know the platform is working? Mandate or attract? **Bank:** `platform.md` (40).

#### J2 Internal developer platforms: Backstage and golden paths
- **Learn:** explain the software catalogue, templates and plugins; design a golden path. **Must answer:** What does a golden path include? When is Backstage the wrong answer?

#### J3 Self-service infrastructure and platform APIs
- **Learn:** design abstractions (CRDs, modules, tickets-as-API) with the right level of leakiness. **Must answer:** How much Kubernetes should a developer see? How do you version a platform API?

#### J4 Multi-tenant cluster design
- **Learn:** tenancy model, isolation layers, quotas, network and identity boundaries. **Must answer:** Shared cluster or cluster per team? What is the noisy-neighbour plan?

#### J5 Policy and guardrails
- **Learn:** paved road with guardrails rather than gates; exceptions as a process. **Must answer:** How do you enforce without blocking delivery?

#### J6 Developer experience metrics: DORA and SPACE
- **Learn:** measure delivery and experience without creating perverse incentives. **Must answer:** Which metrics would you report to leadership and why?

#### J7 Cost showback and chargeback
- **Learn:** allocate shared cost; build unit-cost views. **Must answer:** How do you allocate idle capacity? Showback or chargeback?

#### J8 Build vs buy
- **Learn:** a decision framework with total cost of ownership. **Must answer:** When do you build? How do you exit a vendor?

---

## Part K: System design for infrastructure roles (`docs/11-system-design/`) · P0

#### K0 Method and scoring rubric
- **Learn:** a repeatable 45-minute structure: clarify, requirements and numbers, API and data, high-level design, deep dives, failure analysis, operations, trade-offs.
- **Must answer:** What does the interviewer score? What separates senior from staff answers? **Bank:** `system-design.md` (30 prompts).

Each design below has requirements, constraints, diagrams, capacity maths, failure analysis and trade-offs.

- **K1** Multi-tenant Kubernetes platform
- **K2** Multi-region active-active service
- **K3** CI/CD platform for 1,000 engineers
- **K4** Observability platform at scale
- **K5** Secure software supply chain
- **K6** GPU cloud for ML teams (P2 depth, depends on Part H)
- **K7** Zero-downtime migration (database and platform)
- **K8** Global load balancing
- **K9** Rate limiter and API gateway
- **K10** Incident-response and on-call system
- **K11** Distributed training that survives failures (added 2026-12-20)
- **K12** Fine-tuning API platform (added 2026-12-20)

---

## Part L: Coding and scripting rounds (`docs/12-coding-rounds/`) · P0

- **L1** How infrastructure coding rounds work, and how to approach them. **Bank:** `coding.md` (40).
- **L2** Bash: quoting, pipelines, `set -euo pipefail`, traps, text tools.
- **L3** Python for infrastructure: files, subprocess, HTTP, concurrency, testing.
- **L4** Go for infrastructure: goroutines, channels, context, errors, HTTP servers.
- **L5** Log parsing and text processing problems, with solutions and complexity.
- **L6** Concurrency: worker pools, fan-out/fan-in, cancellation, races.
- **L7** Rate limiter (token bucket, sliding window) and LRU cache.
- **L8** A simple scheduler; health-check and retry libraries with backoff and jitter.
- **L9** A small Kubernetes controller with controller-runtime. **Lab:** `labs/12-controller`.
- **L10** Working with APIs: pagination, retries, idempotency, rate limits.
- **L11** The data-structure and algorithm patterns that really appear: hash maps, heaps, intervals, graphs (dependency order), sliding windows.
- **L12** Reliability exercises: latency anomalies, host and worker monitors, failed ranks, checkpoint recovery (added 2026-12-20).

Every problem: statement, clarifying questions, solution in Python and Go, complexity, edge cases, tests.

---

## Part M: Behavioural and leadership (`docs/13-behavioural/`) · P0

- **M1** Answer structure: STAR and what improves on it (context, decision, trade-off, result, learning).
- **M2** Story bank template: templates only, to be filled with your own experience. Nothing is invented.
- **M3** Senior and staff story types: incident leadership, influence without authority, migrations, cost and reliability wins, disagreement, mentoring, failure.
- **M4** Resume positioning for a job switch.
- **M5** Talking about scope and impact with numbers.
- **M6** Negotiation basics.

**Bank:** `behavioural.md` (40 prompts with what is being tested and a structure, not scripted answers).

---

## Part N: Interview operations (`docs/14-interview-ops/`) · P0

- **N1** How loops are structured: phone screen, coding, system design, deep technical, troubleshooting, behavioural.
- **N2** Senior vs staff expectations.
- **N3** Handling questions you do not know; thinking aloud.
- **N4** Study plan: 8 and 12 week versions with spaced repetition.
- **N5** Self-assessment gap checklist.
- **N6** Mock interview scripts. Paired with `MOCK_INTERVIEW.md` at the repo root.
- **N7** Four-week plan for AI-infrastructure SRE roles, with a portfolio project (added 2026-12-20).

---

## Interview bank (`docs/interview-bank/`)

Each entry: question in interviewer wording; what is really being tested; a 60 to 120 second spoken answer;
a deep answer; three to five follow-ups with answers; weak answer and red flags vs what a senior or staff
answer adds; link to the teaching chapter. Tags: track (SRE, DevOps, Platform, Network, AI-infra,
Security), level (fundamental, senior, staff), topic.

| File | Target entries | Fed by |
|---|---|---|
| `linux.md` | 25 | A1 to A9 |
| `networking.md` | 45 | A10 to A17 |
| `numbers.md` | 20 | A18 |
| `life-of-a-request.md` | 45 | B |
| `containers.md` | 25 | C1 to C3 |
| `kubernetes-internals.md` | 60 | C4 to C9, C21 |
| `kubernetes-workloads.md` | 30 | C10 |
| `kubernetes-networking.md` | 50 | C11 to C15, C17 |
| `service-mesh.md` | 25 | C16 |
| `kubernetes-storage.md` | 20 | C18 |
| `kubernetes-security.md` | 35 | C19, C20 |
| `autoscaling.md` | 25 | C22 |
| `kubernetes-operations.md` | 30 | C23 to C26 |
| `cloud-aws.md` | 60 | D1 to D10, D12 |
| `finops.md` | 15 | D11 |
| `terraform-iac.md` | 50 | E1 to E5 |
| `cicd.md` | 45 | E6, E7 |
| `gitops.md` | 30 | E8 |
| `release-engineering.md` | 25 | E9 to E11 |
| `supply-chain.md` | 55 | F1, F5 to F8 |
| `policy-as-code.md` | 30 | F2 to F4 |
| `security.md` | 40 | F9, F10, A5, A13 |
| `sre-slo.md` | 40 | G1, G2 |
| `prometheus.md` | 45 | G3 to G5 |
| `observability.md` | 40 | G6 to G9 |
| `incident-management.md` | 30 | G10, G11 |
| `capacity-performance.md` | 25 | G12 |
| `reliability-patterns.md` | 35 | G13 to G15 |
| `database-reliability.md` | 25 | G16, D9, E11 |
| `gpu-infrastructure.md` | 50 | H1 to H10 |
| `batch-scheduling.md` | 30 | H11, H12 |
| `llm-serving.md` | 40 | H13 to H16 |
| `llm-observability.md` | 30 | H17, H18 |
| `network-engineering.md` | 50 | I |
| `platform.md` | 40 | J |
| `coding.md` | 40 | L |
| `behavioural.md` | 40 | M |
| `troubleshooting-scenarios.md` | 40 scenarios | B6, C27, F8, H10, I11 |
| `system-design.md` | 30 prompts | K |
| `rapid-fire.md` | 10 rounds of 20 | all |

Total target: about 1,350 entries plus scenarios, prompts and rapid-fire rounds. The definition of done
is 600 or more full-format entries; the higher target leaves room to cut weak ones.

## Labs (`labs/`)

| Folder | Lab | Needs | Feeds |
|---|---|---|---|
| `01-linux-internals` | Container from scratch, cgroup OOM, throttling, signals, bpftrace | Linux or WSL2 | A1 to A8 |
| `02-life-of-a-request` | Trace one request hop by hop; nine break-it exercises | Docker, kind | B |
| `03-networking-fundamentals` | Namespaces, routing, NAT, netem, private CA, captures | Linux or WSL2 | A10 to A17 |
| `04-containers` | Unpack an image, run with runc, rootless | Docker | C1 to C3 |
| `05-kubernetes-internals` | Watch the API, scheduler decisions, etcd inspect and restore | Docker, kind | C4 to C9, C26 |
| `06-supply-chain` | Checkov, Kyverno, Syft, Grype, Cosign, signed-image admission | Static part: none. Cluster part: Docker, kind | F2 to F8 |
| `06-kubernetes-networking` | Services, kube-proxy modes, CoreDNS, Gateway API | Docker, kind | C11 to C14 |
| `07-networkpolicy-cilium` | Default deny, Cilium, Hubble | Docker, kind | C15, C16 |
| `08-autoscaling` | HPA, KEDA | Docker, kind | C22 |
| `09-graceful-shutdown` | Deploy under load, measure dropped requests, fix | Docker, kind | C8, C10 |
| `10-troubleshooting` | Broken-cluster scenarios to diagnose | Docker, kind | C27 |
| `11-terraform-localstack` | State, locking, import, moved, drift | Docker | D1, D3, E1, E2 |
| `12-controller` | controller-runtime controller | Go, kind | C21, L9 |
| `13-gitops-argocd` | App-of-apps, sync waves, Rollouts canary | Docker, kind | E8, E9 |
| `14-slo-burn-rate` | SLO recording rules and multi-window alerts | Docker, kind | G1 to G4 |
| `15-load-and-chaos` | Open-loop load, retries storm, chaos | Docker, kind | G12 to G14 |
| `16-simulated-gpu` | The handbook's device plugin on a real GPU (Docker Desktop, WSL 2) and KWOK nodes advertising `nvidia.com/gpu` | Docker, kind | H3 to H7 |
| `24-gpu` | Roofline, PCIe and the driver stack on one real GPU (D-017) | NVIDIA GPU, Docker with `--gpus` | H1, H2 |
| `17-kueue` | Three tenants, borrowing, preemption, gang admission | Docker, kind | H11, H12 |
| `18-llm-telemetry` | Mock inference server, simulated DCGM, dashboards, scenarios | Docker, kind | H16 to H18, G7 |

## Flashcards and cheat sheets

One Anki CSV per part in `flashcards/` (`part-a.csv` to `part-n.csv`) and one printable night-before
sheet per part in `cheatsheets/`. Cards are written with the chapter, not afterwards.
