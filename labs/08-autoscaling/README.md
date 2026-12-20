# Lab: autoscaling (C22)

**Status: tested** (see `LABS.md` at the repository root for dates, runs and versions).
**Teaches:** chapter C22 (`docs/03-kubernetes/22-autoscaling.md`).

## Part C22: HPA, in-place resize, KEDA and VPA on one kind node (`run-c22.sh`)

**Status: tested.** Runs 2 and 3 passed on fresh clusters on 2026-12-02 (run 1 measured every part, then failed in its final analysis on a gawk built-in name, `load`, used as a variable).

```bash
bash labs/08-autoscaling/run-c22.sh   # about 25 to 30 minutes; KEEP=1 keeps cluster c22
```

| File | What it is |
|---|---|
| `burn.py` | Standard-library HTTP server that burns about `BURN_MS` (20) ms of CPU per request |
| `c22-apps.yaml` | `web-default` and `web-fast` (identical, 200m CPU request) with HPAs at 50% that differ only in the scale-down window (300 s default against 30 s); `nores` without a request; a Fortio load pod |
| `c22-vertical.yaml` | `vpa-demo` (requests 50m, uses about 0.5 CPU) under a VPA in `InPlaceOrRecreate` mode; pod `resize` for the resize subresource |
| `c22-keda.yaml` | Redis 8.12, a worker that pops one job per second, and a KEDA `ScaledObject` (5 jobs per replica, from 0, cooldown 30 s) |

The script installs metrics-server (chart 3.14.0, `--kubelet-insecure-tls` for kind), KEDA 2.21.1 and the
Vertical Pod Autoscaler chart 0.17.0 (VPA 1.8.1) with a private Helm configuration under `out/`. Installing them
on a fresh node took about 12 minutes, mostly image pulls. The HPA load runs in the background while the resize,
KEDA and VPA parts run; the script then waits for the default HPA's five-minute scale-down. Node autoscaling
(Cluster Autoscaler, Karpenter) is not part of the lab: a kind node cannot add nodes.

Needs: Docker, kind, kubectl, helm, internet.
