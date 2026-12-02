# Lab: platform engineering (Part J)

**Status: tested** part by part; see each part below and `LABS.md` at the repository root for dates, runs
and tool versions. **Teaches:** Part J.

## Part J2: a golden path that passes the guardrails (`run-j2.sh`)

**Status: tested.** Runs 3 and 4 of the final script passed on 2026-12-02 with identical results (runs 1
and 2 also passed; run 2 printed a build-cache warning, so `--load` was added to the image build).

```bash
bash labs/23-platform/run-j2.sh
python labs/23-platform/golden/new_service.py out/billing --name billing --team payments
```

`golden/new_service.py` renders `golden/template/` (Dockerfile, Go source, Kubernetes manifests, GitHub
Actions workflow, Backstage `catalog-info.yaml`, TechDocs skeleton) from a name, a team and a port. The
script then runs the guardrails from Part F on the result: Checkov 3.4.5 (Kubernetes, Dockerfile, GitHub
Actions, secrets), F8's Kyverno policies with the Kyverno CLI 1.20.0 (taken from the repository's `.bin`
if present), the Backstage descriptor rules (`golden/check_catalog.py`) and F2's skip-reason lint. It
repeats them on a copy edited the way services drift, and finally builds and runs the generated service
with a read-only root filesystem.

Needs: the repository's `.venv` with Checkov, a Kyverno 1.20 CLI, Docker. About 1 minute. Output: `out/`.

## Part J3: a platform API as a CRD (`run-j3.sh`)

**Status: tested.** Runs 2 and 3 passed on 2026-12-02 with identical results (run 1 gave the same results
but failed to delete the cluster; teardown now retries).

```bash
bash labs/23-platform/run-j3.sh          # KEEP=1 keeps the cluster j3
```

Installs the `Database` CRD (`j3/crd.yaml`) on kind cluster `j3`, with no controller, and checks what the
API server alone enforces: schema enums, ranges, required fields and defaults; cross-field and transition
CEL rules; unknown fields with and without strict validation; a deprecated `v1alpha1` with a renamed field
and conversion strategy `None`; and RBAC that grants the Database API but not StatefulSets or Secrets.

## Part J4: noisy neighbours on a shared node (`run-j4.sh`)

**Status: tested.** Runs 3 and 4 passed on 2026-12-02 with consistent results. Earlier runs found three
problems, all fixed: `docker update --cpus 0` did not remove a CPU quota (cpuset mode now runs first on a
fresh node); the noisy pods' `sh` ignored SIGTERM and lingered for 30 seconds (grace period now 1 second);
and a probe of under a second hid the slowdown (it now measures for 12 seconds and drops the first 2).

```bash
bash labs/23-platform/run-j4.sh          # about 10 minutes; KEEP=1 keeps the cluster j4
```

Tenant `latency` runs `j4/probe.py`; tenant `noisy` runs 8 busy loops (`j4/noisy.yaml`). Four scenarios
(alone; noise BestEffort; probe requesting 1 CPU; noise limited to 200m per pod) are measured with the kind
node limited to 4 CPUs as a cpuset and then as a CPU quota.

## Part J6: DORA metrics from a deployment log (`j6/dora.py`)

**Status: computed.** `j6/events.csv` is a **synthetic** log (14 deployments of one service over four weeks,
invented for the lab). The script computes DORA's five metrics from it and then applies two common "gaming"
changes (splitting deployments, relabelling automatic rollbacks) to show how the numbers move.

```bash
python labs/23-platform/j6/dora.py labs/23-platform/j6/events.csv
```

## Part J7: showback on a shared node (`run-j7.sh`)

**Status: tested** (inputs measured, costs computed with assumed prices). Runs 1 and 2 on 2026-12-02 agreed
within a cent.

```bash
bash labs/23-platform/run-j7.sh          # about 4 minutes; KEEP=1 keeps the cluster j7
```

Kind cluster `j7`, pinned to 4 cores, with metrics-server (chart 3.14.0). Three tenants (`j7/tenants.yaml`):
`reserve` requests 2 CPUs and idles, `tight` requests what it uses, `burst` is BestEffort and uses 2 CPUs.
`j7/showback.py` allocates the node's cost by requests, by usage and by `max(request, usage)` (the OpenCost
rule) with assumed prices, and shows the idle remainder.

## Part J8: build vs buy (`j8/tco.py`)

**Status: computed.** Every input is an assumption written at the top of the script (a developer portal for 400
engineers, three years). It prints the three-year cost of building, buying (with and without leaving) and
self-hosting open source, then varies one input at a time to show which assumption changes the cheapest option.

```bash
python labs/23-platform/j8/tco.py
```
