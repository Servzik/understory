# Versions and status of things in flux

Everything here was checked against primary sources on **2026-11-16** unless a row says otherwise.
"Installed" means the binary is on the authoring machine and its `--help` output was used to verify flags.
"Docs" means verified from official documentation or release pages only.

Re-check this file before an interview loop: several of these change every few months.

## Tool versions documented

| Tool | Version documented | How verified | Source |
|---|---|---|---|
| Kubernetes | v1.37 (released 2026-08-26); supported minors 1.37, 1.36, 1.35 | Docs | <https://kubernetes.io/releases/> |
| kubectl | v1.37.2 | Installed | `kubectl version --client` |
| kind | v0.33.0, default node image `kindest/node:v1.37.0` | Installed (CLI only; no Docker here) | <https://github.com/kubernetes-sigs/kind/releases> |
| Helm | v4.3.2 | Installed | `helm version --short` |
| Kyverno | v1.20.0 (2026-11-12), Helm chart 3.10.0; supports Kubernetes 1.34 to 1.37 | CLI installed; controller from docs | <https://github.com/kyverno/kyverno/releases/tag/v1.20.0> |
| Cosign | v3.1.4 (2026-10-20) | In the repository's `.bin` (not on PATH), as are `crane` 0.22.1 and the Kyverno CLI 1.20.0 (PATH has an older Kyverno 1.17.1); F6 runs the image `ghcr.io/sigstore/cosign/cosign:v3.1.4` by digest | <https://github.com/sigstore/cosign/releases> |
| sigstore/cosign-installer (GitHub Action) | v4.1.3 (v4 is required for Cosign v3) | Docs | <https://github.com/sigstore/cosign-installer/releases> |
| Syft | v1.55.0 installed; v1.57.1 is latest upstream | Installed | <https://github.com/anchore/syft/releases> |
| Grype | v0.121.3; vulnerability DB schema v6 | Installed | <https://github.com/anchore/grype/releases> |
| Trivy | v0.76.2 | Lab image `aquasec/trivy:0.76.2` pinned by digest `sha256:8f6bb947...` (F2) | <https://github.com/aquasecurity/trivy/releases> |
| Checkov | v3.4.5 (2026-11-12) | Installed (runs on Python 3.14 although PyPI classifiers stop at 3.13) | <https://pypi.org/project/checkov/> |
| Terraform | v1.17.1 | Installed; labs run the `hashicorp/terraform:1.17.1` image (the Windows binary's registry downloads were reset over IPv6) | `terraform version` |
| OpenTofu | v1.13.9 (2026-11-05) | Lab image `ghcr.io/opentofu/opentofu:1.13.9` (E4) | `tofu version`; <https://github.com/opentofu/opentofu/releases> |
| conftest / OPA | conftest v0.71.1, OPA 1.21.1 | Lab image `openpolicyagent/conftest:v0.71.1` (E4; by digest `sha256:0e77cdf7...` in F2) | `conftest --version` |
| act (local GitHub Actions runner) | v0.2.97 (2026-11-04) | Installed with `go install github.com/nektos/act@v0.2.97` (E6 and E7 labs) | `act --version` |
| actions/cache, actions/checkout | v6.1.0 (`55cc8345...`), v7.0.1 (`3d3c42e5...`) | Used under act, pinned by SHA (E7 lab) | `git ls-remote https://github.com/actions/cache` |
| actions/upload-artifact | v7 (README) | Docs only (E7) | <https://github.com/actions/upload-artifact> |
| BuildKit (buildx `docker-container` builder) | v0.35.1, buildx v0.38.1 (Docker Desktop's own builder: v0.34.2) | Lab builder `e7-builder` (E7) | `docker buildx inspect` |
| Argo CD | v3.6.2 (2026-11-18) | Installed on kind from the release manifest (E8 lab) | <https://github.com/argoproj/argo-cd/releases> |
| Flux | v2.10.1 (2026-11-20): source-controller v1.10.2, kustomize-controller v1.10.2, helm-controller v1.7.2 | Installed on kind from the release `install.yaml` (E8 lab) | <https://github.com/fluxcd/flux2/releases> |
| Gitea | 28.4.0 (image `gitea/gitea:28.4.0`) | Lab Git server (E8) | <https://github.com/go-gitea/gitea/releases> |
| Prometheus | v3.16.0 (2026-11-05), promtool from the same image; Alertmanager v0.35.0 (2026-11-09) with amtool from the same image | G1 to G4, G10 and G11 labs | `promtool --version` |
| Pushgateway | v1.11.4 (2026-10-08) | G3 lab | GitHub releases |
| Grafana | v13.3.1 (2026-11-10), `grafana/grafana:13.3.1` (Open Source edition) | G6 lab | `/api/health` |
| OpenTelemetry Collector Contrib | v0.165.0 (2026-11-07), `otel/opentelemetry-collector-contrib:0.165.0` | G7 lab | `otelcol-contrib components` |
| Jaeger | v2.23.0 (2026-11-05), `jaegertracing/jaeger:2.23.0` | G7 lab | GitHub releases |
| Grafana Loki | v3.7.10 (2026-11-13), `grafana/loki:3.7.10` | G8 lab | GitHub releases |
| Elasticsearch | v9.5.7 (2026-11-23), `docker.elastic.co/elasticsearch/elasticsearch:9.5.7` | G8 lab | `GET /` |
| k6 | v2.4.0 (2026-11-12), `grafana/k6:2.4.0` (the v1 line continues as 1.8.x) | G12 lab | `k6 version` |
| OpenTelemetry Python SDK | 1.45.2 (2026-10-29), with `opentelemetry-exporter-otlp-proto-http` 1.45.2, on `python:3.14.10-slim` | G7 lab | `pip list` in the image |
| client_golang | v1.25.0 (2026-10-08), built with `golang:1.27.4-alpine` | G3 and G4 exporter | `go list -m` in the build |
| PostgreSQL | 18.7 (image `postgres:18.7`), and 16.11 (`postgres:16.11`) as the old side of D9's upgrade; 19.0 image available (2026-11-20) | E11, G15, G16 and D9 labs | `select version()` |
| psycopg | 3.3.9 (`psycopg[binary]`), on `python:3.14.10-slim` | G15 and G16 lab client | `pip install` pin in `client/Dockerfile` |
| PgBouncer | 1.26.1 (2026-10-14), PGDG package `1.26.1-1.pgdg13+1` | G16 lab (`ha/Dockerfile`) | `pgbouncer --version` |
| Patroni | 4.1.5 (2026-08-12), PGDG package `4.1.5-3.pgdg13+1`, with `python3-etcd` 0.4.5-6 | G16 lab (`ha/Dockerfile`) | `patroni --version` |
| etcd | v3.7.4 (2026-11-19), `gcr.io/etcd-development/etcd:v3.7.4` | G16 lab (Patroni's store) | `etcd --version` |
| Tekton Pipelines | v1.18.0 (2026-10-29) | Installed on kind from the release manifest (E6 lab) | <https://github.com/tektoncd/pipeline/releases> |
| tfpolicy (Terraform Policy) | v0.5.0 listed on releases.hashicorp.com | Docs only; not installed (E4 measured `terraform plan -policies` without it) | <https://releases.hashicorp.com/tfpolicy/> |
| Terraform AWS provider (Part D labs) | `hashicorp/aws` 6.74.0 (2026-11-23), planned with dummy credentials, never applied | D1 to D6 labs; F2 plans it offline from a local mirror (zip checked against `SHA256SUMS`) | `terraform init` output |
| BIND, Unbound, nginx (D7 lab) | BIND 9.20.30, Unbound 1.26.2, nginx 1.26.3 from Debian trixie packages | D7 lab image `handbook-edge-lab:1` | `named -v`, `unbound -V`, `nginx -v` in the lab output |
| LocalStack, AWS CLI (D8 lab) | `localstack/localstack:4.4.0` (S3 emulation only), `amazon/aws-cli:2.27.0`; MinIO images could not be pulled on 2026-12-01 | D8 lab, as an analogue of the S3 API | lab output |
| HAProxy (D6 lab) | 3.2.9 (2025-11-21), image `haproxy:3.2.9`; 3.2.28 was the newest 3.2 release on 2026-12-01 | D6 lab, as an analogue of an ALB and an NLB; D10 lab, as an analogue of losing an AZ | `haproxy -v` |
| Terraform providers (E1 lab) | `hashicorp/random` 3.9.1, `hashicorp/local` 2.9.1, `kreuzwerker/docker` 4.7.0 | Installed by `terraform init` in the lab | `.terraform.lock.hcl` |
| LocalStack | 2026.10.8 (image of 2026-11-18) | Refuses to start without `LOCALSTACK_AUTH_TOKEN` (an account); not used | `docker run localstack/localstack` |
| crane (go-containerregistry) | v0.22.1 | Installed (built with `go install`) | `crane version` |
| Envoy Gateway Helm chart | v1.10.0 | Chart pulled; EnvoyProxy CRD fields checked | `oci://docker.io/envoyproxy/gateway-helm` |
| agnhost test image | 2.61 | Tag listed with crane; `netexec` endpoints read from source | `registry.k8s.io/e2e-test-images/agnhost` |
| OPA Gatekeeper | v3.23.1 (2026-08-27) | Lab (F4): chart 3.23.1, image `openpolicyagent/gatekeeper:v3.23.1` | <https://github.com/open-policy-agent/gatekeeper/releases> |
| Vault | 2.2.2 (image `hashicorp/vault:2.2.2`, built 2026-11-11) | F9 lab, dev mode only | `vault version` |
| External Secrets Operator | chart and app 2.15.0 | F9 lab | `helm show chart external-secrets` |
| SOPS | 3.13.3 (checksum verified against the release file) | F9 lab, in a container | `sops --version` |
| age | 1.4.0; `age-keygen` now defaults to post-quantum hybrid keys (`-pq=false` for X25519) | F9 lab | `age --version` |
| Falco | 0.45.2 (chart 9.2.2), modern eBPF probe | F10 lab | Falco startup log |
| Tetragon | 1.8.0 (chart 1.8.0) | F10 lab | `helm show chart tetragon` |
| kube-bench | v0.17.0 (image `aquasec/kube-bench:v0.17.0`, project `job.yaml`) | F10 lab | kube-bench output |
| Gateway API | v1.7.0 | Docs | <https://github.com/kubernetes-sigs/gateway-api/releases> |
| Envoy Gateway | v1.10.0 | Docs | <https://gateway.envoyproxy.io/docs/tasks/quickstart/> |
| NGINX Gateway Fabric | v2.8.1 | Docs | <https://docs.nginx.com/nginx-gateway-fabric/install/helm/> |
| Cilium | v1.20.4 | Docs | <https://docs.cilium.io/en/stable/> |
| Istio | v1.32.0 (2026-11-09) | Installed on kind with istioctl 1.32.0, ambient profile (C16 lab, 2026-12-02) | <https://istio.io/latest/docs/releases/supported-releases/> |
| Fortio | 1.69.5 (image `fortio/fortio:1.69.5`) | Run on kind as load generator and server (C16 lab) | <https://github.com/fortio/fortio/releases> |
| AWS Load Balancer Controller | v3.6.3 | Docs | <https://github.com/kubernetes-sigs/aws-load-balancer-controller/releases> |
| cloud-provider-kind | v0.12.0 | Docs | <https://github.com/kubernetes-sigs/cloud-provider-kind/releases> |
| SLSA specification | v1.2 (approved 2025-11-24) | Docs | <https://slsa.dev/spec/> |
| OpenVEX specification | v0.2.0 | Docs | <https://github.com/openvex/spec> |
| Go | go1.27.4 | Installed | `go version` |
| controller-runtime | v0.25.3 (2026-11-15), with k8s.io v0.37.0 | Built and run on kind (C21 lab) | <https://github.com/kubernetes-sigs/controller-runtime/releases> |
| KEDA | 2.21.1 (chart 2.21.1, 2026-11-16) | Installed on kind (C22 lab) | <https://github.com/kedacore/keda/releases> |
| Vertical Pod Autoscaler | 1.8.1 (chart 0.17.0, 2026-11-17) | Installed on kind (C22 lab) | <https://github.com/kubernetes/autoscaler/releases> |
| metrics-server | 0.9.0 (chart 3.14.0) | Installed on kind (C22 lab) | <https://github.com/kubernetes-sigs/metrics-server/releases> |
| vCluster | chart 0.38.0 (2026-11-17; the docs call 0.38 a limited-availability release) | Installed on kind (C24 lab) | <https://www.vcluster.com/docs> |
| KWOK | v0.8.0 (2026-06-23) | Installed on kind (C25 and H3 labs) | <https://github.com/kubernetes-sigs/kwok/releases> |
| Kubernetes device plugin API | `k8s.io/kubelet` v0.37.0 (`deviceplugin/v1beta1`), `google.golang.org/grpc` v1.85.0 | Built into the handbook's device plugin and run on kind (H3 lab) | <https://pkg.go.dev/k8s.io/kubelet/pkg/apis/deviceplugin/v1beta1> |
| Dynamic Resource Allocation | Core stable since Kubernetes v1.35, `resource.k8s.io/v1`; feature states for v1.37 in H4 | Run on kind v1.37 with KWOK and the example driver (H4 lab) | <https://kubernetes.io/docs/concepts/scheduling-eviction/dynamic-resource-allocation/> |
| dra-example-driver | v0.2.0 (the Kubernetes v1.37 tutorial's version; v0.5.0 also published) | Installed on kind by digest (H4 lab) | <https://github.com/kubernetes-sigs/dra-example-driver> |
| Workload API (PodGroup, gang scheduling) | `scheduling.k8s.io/v1beta1`, beta in Kubernetes v1.37, disabled by default (`GenericWorkload`); topology-aware workload scheduling alpha | Run on kind v1.37 with the gates on (H6 lab) | <https://kubernetes.io/docs/concepts/scheduling-eviction/gang-scheduling/> |
| Kueue | v0.21.0 (latest release on 2026-12-05), API `kueue.x-k8s.io/v1beta2` | Installed on kind from the release manifests (H11 lab) | <https://github.com/kubernetes-sigs/kueue/releases> |
| Volcano | v1.16.1 (latest release on 2026-12-05) | Installed on kind from the release-tagged installer YAML (H12 lab) | <https://github.com/volcano-sh/volcano/releases> |
| Apache YuniKorn | v1.10.0 (latest release on 2026-12-05) | Docs | <https://github.com/apache/yunikorn-k8shim/releases> |
| vLLM | v0.34.0 (latest release on 2026-12-05), image `vllm/vllm-openai` by digest | Run on the lab GPU (H14 lab) | <https://github.com/vllm-project/vllm/releases> |
| DCGM Exporter | 4.10.0 (2026-11-30) with DCGM 4.8.0, image `nvcr.io/nvidia/k8s/dcgm-exporter:4.8.0-4.10.0` by digest; Triton 3.9.0 (in the PyTorch image) | Run on the lab GPU (H18 lab) | <https://github.com/NVIDIA/dcgm-exporter/releases> |
| FRRouting | 10.6.2 (2026-08-31), image `quay.io/frrouting/frr:10.6.2` by digest; netshoot v0.17 for hosts | Run (I1 lab) | <https://github.com/FRRouting/frr/releases> |
| CoreDNS (I6) | 1.15.0 (2026-10-21), image `coredns/coredns:1.15.0` by digest | Run (I6 lab) | <https://github.com/coredns/coredns/releases> |
| OWASP CRS (I9) | 4.25.2 with ModSecurity on nginx, image `owasp/modsecurity-crs:4.25.2-nginx-alpine-202611300311-lts` by digest | Run (I9 lab) | <https://github.com/coreruleset/coreruleset/releases> |
| Gateway API Inference Extension | InferencePool v1 (stable) | Docs | <https://gateway-api-inference-extension.sigs.k8s.io/> |
| DRA Driver for NVIDIA GPUs | ComputeDomains officially supported; GPU allocation not yet (README, read 2026-12-05) | Docs | <https://github.com/kubernetes-sigs/dra-driver-nvidia-gpu> |
| NVIDIA GPU Operator | v26.7.3 (current patch release in the installation guide, read 2026-12-05) | Docs | <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/getting-started.html> |
| Argo Rollouts | v1.10.2 (2026-11-04) | Installed on kind (E9 lab) | <https://github.com/argoproj/argo-rollouts/releases> |
| Grafana Mimir | 3.2.6 (2026-11-18) | Run in Docker, monolithic (G5 lab) | <https://github.com/grafana/mimir/releases> |
| VictoriaMetrics | v1.156.0 (2026-11-09) | Run in Docker, single node (G5 lab) | <https://github.com/VictoriaMetrics/VictoriaMetrics/releases> |
| OpenTelemetry eBPF Instrumentation (OBI) | v1.0.0 (2026-10-30) | Run in Docker (G9 lab) | <https://github.com/open-telemetry/opentelemetry-ebpf-instrumentation/releases> |
| Chaos Mesh | 2.8.8 (2026-11-06) | Installed on kind (G13 lab) | <https://github.com/chaos-mesh/chaos-mesh/releases> |
| Crossplane | 2.5.0 (2026-11-24), provider-kubernetes v1.4.1 | Installed on kind (E5 lab) | <https://github.com/crossplane/crossplane/releases> |
| Pulumi | 3.277.0 (2026-11-18), pulumi-kubernetes 4.35.0 | Run in a container (E5 lab) | <https://github.com/pulumi/pulumi/releases> |
| ansible-core | 2.22.1, kubernetes.core 6.6.0 | Run in a container (E5 lab) | <https://pypi.org/project/ansible-core/> |
| Python | 3.14.3 | Installed | `py --version` |
| MkDocs / Material | mkdocs 1.6.1 / mkdocs-material 9.8.2, pymdown-extensions 14.0 (Material end of life announced for 2027-05-05; successor Zensical) | Installed | `pip list`; notice printed by `mkdocs serve` |
| Docker Desktop | 29.10.1 (WSL2 backend; updated itself from 29.9.3 on 2026-12-05, labs before then ran on 29.9.3) | Installed | `docker version` |
| NVIDIA GPU driver (Windows host) | 621.47 (GeForce RTX 4070 Laptop GPU, PCIe Gen 4 x8) | `nvidia-smi --query-gpu` inside a `--gpus all` container (H1 lab) | `nvidia-smi` |
| PyTorch (container image) | 2.15.0+cu134, CUDA runtime 13.4 (`pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime`, 2026-10-28) | Ran (H1 lab) | <https://hub.docker.com/r/pytorch/pytorch/tags> |
| CUDA base images | `nvidia/cuda` 11.8.0, 12.9.1 and 13.5.0 (`-base-ubuntu`), runtimes 11.8.89, 12.9.79, 13.5.37 | Ran (H2 lab) | <https://hub.docker.com/r/nvidia/cuda/tags> |
| NVIDIA Container Toolkit | v1.20.2 upstream (2026-11-17); Docker Desktop ships its own copy, version not inspected | Docker Desktop's CDI spec and `nvidia` runtime used (H2 lab) | <https://github.com/NVIDIA/nvidia-container-toolkit/releases> |
| Git | 2.56.0.windows.4 | Installed | `git --version` |

## Status of things in flux

| Topic | Status on 2026-11-16 | Why it matters in an interview | Source |
|---|---|---|---|
| Kyverno policy types | `ClusterPolicy`, `Policy`, `CleanupPolicy` and the old `kyverno.io` `PolicyException` were deprecated in v1.19 and are **no longer executed in v1.20**. Current types are `ValidatingPolicy`, `MutatingPolicy`, `GeneratingPolicy`, `DeletingPolicy`, `ImageValidatingPolicy` (plus `Namespaced*` variants), all `policies.kyverno.io/v1`, written in CEL. | Most blog posts and most candidates still describe `verifyImages` rules in `ClusterPolicy`. Knowing the migration, and that a Helm upgrade to 1.20 silently stops enforcing legacy policies unless you migrated, is a strong signal. | <https://kyverno.io/docs/installation/upgrading/>, <https://kyverno.io/docs/guides/migration-to-cel/> |
| Kyverno CLI and legacy policies | The 1.20 CLI rejects legacy manifests; use a pre-1.20 CLI to test old policies. | CI pipelines that pinned `kyverno test` on old policies break on upgrade. | <https://github.com/kyverno/kyverno/pull/17553> |
| ValidatingAdmissionPolicy | GA since Kubernetes 1.30 (`admissionregistration.k8s.io/v1`). | In-process CEL validation with no webhook to fail. | <https://kubernetes.io/docs/reference/access-authn-authz/validating-admission-policy/> |
| MutatingAdmissionPolicy | Stable since Kubernetes 1.36, enabled by default. | Removes the need for a mutating webhook for simple defaults. | <https://kubernetes.io/docs/reference/access-authn-authz/mutating-admission-policy/> |
| Cosign v3 | New Sigstore protobuf **bundle** format is the default; signatures are stored as OCI 1.1 **referrers** rather than `sha256-<digest>.sig` tags; service URLs come from the TUF-distributed signing config. Several v2 flags (`--tlog-upload`, `--offline`, `--private-infrastructure`, `--new-bundle-format`) are deprecated and slated for removal in v4. | Old tutorials show flags and storage layout that no longer match. | <https://blog.sigstore.dev/cosign-3-0-available/>, <https://github.com/sigstore/cosign/releases/tag/v3.0.1> |
| Rekor v2 | GA since 2025-10-10 (tile-based log, shard `log2025-1.rekor.sigstore.dev`), but the public-good instance still uses Rekor v1 by default. v2 does not return signed entry timestamps, so signing time must come from an RFC 3161 timestamp authority. | "What does the transparency log actually prove?" has a different answer under v2. | <https://blog.sigstore.dev/rekor-v2-ga/>, <https://blog.sigstore.dev/rekor-evolution/> |
| GitHub artifact attestations | `actions/attest` v4 is the recommended action; `actions/attest-build-provenance` is now a wrapper around it. GitHub claims SLSA v1.0 Build Level 2 by default; Level 3 needs reusable workflows. | Alternative to hand-rolled Cosign attestations. | <https://docs.github.com/en/actions/concepts/security/artifact-attestations> |
| SLSA | v1.2 adds an approved **Source track** (L1 to L4) alongside the Build track (L0 to L3). | Candidates often still quote the retired "SLSA 1 to 4" ladder. | <https://slsa.dev/spec/v1.2/> |
| ingress-nginx | Retirement announced 2025-11-11; best-effort maintenance ended March 2026; repository archived 2026-03-24. The project recommends Gateway API. | Do not propose ingress-nginx in a 2026 design answer without acknowledging this. | <https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/> |
| Gateway API | v1.7.0. Standard channel: GatewayClass, Gateway, HTTPRoute, GRPCRoute, TLSRoute (v1.5), BackendTLSPolicy (v1.4), ListenerSet (v1.5); release notes for v1.6 say TCPRoute and UDPRoute graduated to GA, though some doc pages still list them as experimental. `ingress2gateway` reached 1.0 on 2026-03-20. | The direction for north-south traffic. | <https://gateway-api.sigs.k8s.io/> |
| kube-proxy modes | `iptables` is still the default in 1.37; `nftables` is GA since 1.33 and will become the default in a future release; `ipvs` is deprecated since 1.35, to be disabled by default in 1.40 and removed in 1.43. | "Why did IPVS lose?" is now a fair question. | <https://kubernetes.io/docs/reference/networking/virtual-ips/> |
| Sidecar containers | GA in 1.33 (`restartPolicy: Always` init containers). | Changes shutdown ordering for mesh proxies. | <https://kubernetes.io/docs/reference/command-line-tools-reference/feature-gates/> |
| `preStop` sleep action | GA in 1.34. | Removes the need for a `sleep` binary in distroless images. | same |
| In-place pod resize | GA in 1.35. | VPA without restarts. | same |
| `trafficDistribution` | GA in 1.33; `PreferSameZone` and `PreferSameNode` GA in 1.35; `PreferClose` is a deprecated alias of `PreferSameZone`. | Zone-aware routing without topology hints. | <https://kubernetes.io/docs/reference/networking/virtual-ips/> |
| TLS 1.3 RFC | RFC 9846 (July 2026) obsoletes RFC 8446. | Cite the current RFC. | <https://www.rfc-editor.org/rfc/rfc9846.html> |
| Encrypted Client Hello | RFC 9849 (March 2026). | SNI is no longer necessarily visible on the wire. | <https://datatracker.ietf.org/doc/draft-ietf-tls-esni/> |
| OCSP | Let's Encrypt removed OCSP URLs on 2025-05-07 and turned responders off on 2025-08-06; browsers rely on CRLSets (Chrome) and CRLite (Firefox). | "OCSP stapling" is now mostly a legacy topic. | <https://letsencrypt.org/2024/12/05/ending-ocsp/> |
| Public TLS certificate lifetime | CA/Browser Forum ballot SC-081v3: maximum 200 days from 2026-03-15, 100 days from 2027-03-15, 47 days from 2029-03-15. | Certificate automation is mandatory, not optional. | <https://cabforum.org/2025/04/11/ballot-sc081v3-introduce-schedule-of-reducing-validity-and-data-reuse-periods/> |
| Happy Eyeballs | v2 is RFC 8305; v3 is still an IETF draft (`draft-ietf-happy-happyeyeballs-v3-05`). | Do not cite v3 as an RFC. | <https://datatracker.ietf.org/doc/draft-ietf-happy-happyeyeballs-v3/> |
| Istio ambient mode | GA since Istio 1.24 (2024-11-07). | Sidecar-less mesh is production-supported. | <https://istio.io/latest/blog/2024/ambient-reaches-ga/> |
| AWS Load Balancer Controller + Gateway API | GA since controller v3.0.0. | EKS ingress design answers can use Gateway API. | <https://github.com/kubernetes-sigs/aws-load-balancer-controller/releases/tag/v3.0.0> |
| Trivy supply-chain incident | CVE-2026-33634: on 2026-03-19 a malicious Trivy v0.69.4 was published and most `trivy-action` tags were force-pushed to an infostealer. | A security scanner was itself the supply-chain attack; the case for pinning actions by commit SHA. | <https://github.com/aquasecurity/trivy/security/advisories/GHSA-69fq-xp46-6x23> |

## Not yet checked (to verify when the relevant chapter is written)

Triton metric names, Karpenter version,
Prometheus 3.x and OpenTelemetry Collector versions.
