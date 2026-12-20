# Lab: a controller-runtime operator, CRDs and webhooks (C21, L9)

**Status: tested** (see the part below and `LABS.md` at the repository root for dates, runs and versions).
**Teaches:** chapter C21 (`docs/03-kubernetes/21-extensibility.md`); the controller is also the worked example for L9.

## Part C21: CRD schema, an operator, conversion and admission webhooks (`run-c21.sh`)

**Status: tested.** Runs 4 to 7 passed on fresh clusters on 2026-12-02 (runs 6 and 7 after two output lines
were fixed). Runs 1 to 3 failed on lab bugs, recorded in the chapter: a counter incremented in a subshell, a metric
with no series before its first event, and cleanup order on a kept cluster (a down conversion webhook blocked
namespace deletion; a running controller rewrote status in Part 1).

```bash
bash labs/12-controller/run-c21.sh      # about 10 minutes; KEEP=1 keeps cluster c21
```

| File | What it is |
|---|---|
| `crd-website.yaml` | `Website` CRD: defaults, bounds, a CEL rule across fields, a CEL transition rule, status subresource, printer columns |
| `controller/main.go` | The website-controller (controller-runtime v0.25.3, k8s.io v0.37.0): Deployment and Service owned by the Website, a registry entry in another namespace cleaned up by a finalizer, status with `observedGeneration` and a `Ready` condition, leader election, metrics on `:8080` |
| `controller/Dockerfile` | Static build on `golang:1.27.4-alpine`, runtime `distroless/static-debian12:nonroot`, both pinned by digest |
| `controller.yaml` | Namespaces, least-privilege RBAC, a restricted two-replica Deployment |
| `crd-widget.yaml` | `Widget` with `v1` (`spec.count`) and `v2` (`spec.size`), conversion strategy `None` |
| `webhook/server.py` | Standard-library HTTPS server: `/convert` (Widget conversion), `/validate` (deny ConfigMaps labelled `forbidden=yes`), `/slow` (sleeps 5 s) |
| `webhook.yaml` | The webhook Deployment and Service, and a `ValidatingWebhookConfiguration` template |

The script creates kind cluster `c21` (Kubernetes 1.37.0), builds the controller image locally and loads it
with `kind load`, generates a throwaway CA and serving certificate with `openssl` into `out/` (ignored by
git), and deletes the cluster at the end unless `KEEP=1`. On a kept cluster it first restores the webhook and
the controller, so that finalizers and conversions can run during cleanup.

Needs: Docker, kind, kubectl, openssl, internet (images and Go modules).
