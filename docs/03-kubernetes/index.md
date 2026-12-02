# Part C: Containers and Kubernetes

Chapters C1, C2, C4 to C14, C18 to C20, C23, C26 and C27 are written; the others are planned. The outline, learning objectives and the questions each
chapter must answer are in `CONTENT_PLAN.md` at the repository root. Build order and current status
are in `PROGRESS.md`.

| Id | Chapter | Priority | Status |
|---|---|---|---|
| C1 | [Container images: OCI spec, layers, overlayfs](01-container-images.md) | P0 | written |
| C2 | [Runtimes: runc, containerd, CRI, rootless](02-runtimes.md) | P0 | written |
| C3 | [Image builds, distroless and hardening](03-image-builds-hardening.md) | P1 | written |
| C4 | [API server: request path, admission, watch](04-api-server.md) | P0 | written |
| C5 | [etcd: Raft, MVCC, compaction, backup](05-etcd.md) | P0 | written |
| C6 | [Scheduler](06-scheduler.md) | P0 | written |
| C7 | [Controllers and the reconcile loop](07-controllers.md) | P0 | written |
| C8 | [Kubelet, pod lifecycle, probes, graceful shutdown](08-kubelet.md) | P0 | written |
| C9 | [Requests, limits, QoS, throttling and OOM](09-resources.md) | P0 | written |
| C10 | [Workloads and rollouts](10-workloads.md) | P0 | written |
| C11 | [Cluster networking and CNI models](11-cluster-networking.md) | P0 | written |
| C12 | [Services, kube-proxy and eBPF dataplanes](12-services.md) | P0 | written |
| C13 | [Cluster DNS and CoreDNS](13-dns.md) | P0 | written |
| C14 | [Ingress and Gateway API](14-ingress-gateway.md) | P0 | written |
| C15 | [NetworkPolicy](15-networkpolicy.md) | P1 | written |
| C16 | [Service mesh: Istio (sidecar and ambient), Linkerd](16-service-mesh.md) | P1 | written |
| C17 | [Multi-cluster networking](17-multi-cluster-networking.md) | P2 | written (documentation, no lab) |
| C18 | [Storage: CSI, PV/PVC, topology, snapshots](18-storage.md) | P0 | written |
| C19 | [RBAC, ServiceAccounts and workload identity](19-rbac-identity.md) | P0 | written |
| C20 | [Pod security and secrets](20-pod-security-secrets.md) | P0 | written |
| C21 | [Extensibility: CRDs, operators, webhooks, admission policy](21-extensibility.md) | P1 | written |
| C22 | [Autoscaling: HPA, VPA, KEDA, Cluster Autoscaler, Karpenter](22-autoscaling.md) | P1 | written |
| C23 | [Cluster operations: upgrades and node lifecycle](23-cluster-operations.md) | P0 | written |
| C24 | [Multi-tenancy and cost](24-multi-tenancy-cost.md) | P1 | written |
| C25 | [Scale limits and large clusters](25-scale-limits.md) | P1 | written |
| C26 | [Disaster recovery for clusters](26-disaster-recovery.md) | P0 | written |
| C27 | [Troubleshooting playbook](27-troubleshooting.md) | P0 | written |
