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
