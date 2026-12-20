# Part C: Containers and Kubernetes

From a container image to running and upgrading clusters.

Priorities: **P0** comes up in most loops, so read those first; **P1** sets a candidate apart; **P2** is depth for specialist roles.

| Id | Chapter | Priority |
|---|---|---|
| C1 | [Container images: OCI spec, layers, overlayfs](01-container-images.md) | P0 |
| C2 | [Runtimes: runc, containerd, CRI, rootless](02-runtimes.md) | P0 |
| C3 | [Image builds, distroless and hardening](03-image-builds-hardening.md) | P1 |
| C4 | [API server: request path, admission, watch](04-api-server.md) | P0 |
| C5 | [etcd: Raft, MVCC, compaction, backup](05-etcd.md) | P0 |
| C6 | [Scheduler](06-scheduler.md) | P0 |
| C7 | [Controllers and the reconcile loop](07-controllers.md) | P0 |
| C8 | [Kubelet, pod lifecycle, probes, graceful shutdown](08-kubelet.md) | P0 |
| C9 | [Requests, limits, QoS, throttling and OOM](09-resources.md) | P0 |
| C10 | [Workloads and rollouts](10-workloads.md) | P0 |
| C11 | [Cluster networking and CNI models](11-cluster-networking.md) | P0 |
| C12 | [Services, kube-proxy and eBPF dataplanes](12-services.md) | P0 |
| C13 | [Cluster DNS and CoreDNS](13-dns.md) | P0 |
| C14 | [Ingress and Gateway API](14-ingress-gateway.md) | P0 |
| C15 | [NetworkPolicy](15-networkpolicy.md) | P1 |
| C16 | [Service mesh: Istio (sidecar and ambient), Linkerd](16-service-mesh.md) | P1 |
| C17 | [Multi-cluster networking](17-multi-cluster-networking.md) (no lab) | P2 |
| C18 | [Storage: CSI, PV/PVC, topology, snapshots](18-storage.md) | P0 |
| C19 | [RBAC, ServiceAccounts and workload identity](19-rbac-identity.md) | P0 |
| C20 | [Pod security and secrets](20-pod-security-secrets.md) | P0 |
| C21 | [Extensibility: CRDs, operators, webhooks, admission policy](21-extensibility.md) | P1 |
| C22 | [Autoscaling: HPA, VPA, KEDA, Cluster Autoscaler, Karpenter](22-autoscaling.md) | P1 |
| C23 | [Cluster operations: upgrades and node lifecycle](23-cluster-operations.md) | P0 |
| C24 | [Multi-tenancy and cost](24-multi-tenancy-cost.md) | P1 |
| C25 | [Scale limits and large clusters](25-scale-limits.md) | P1 |
| C26 | [Disaster recovery for clusters](26-disaster-recovery.md) | P0 |
| C27 | [Troubleshooting playbook](27-troubleshooting.md) | P0 |
