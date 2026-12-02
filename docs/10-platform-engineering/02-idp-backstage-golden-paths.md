# J2 Internal developer platforms: Backstage and golden paths

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [J1](01-platform-as-a-product.md); [F2](../06-devsecops-supply-chain/02-policy-as-code-iac.md) and
[F8](../06-devsecops-supply-chain/08-signed-image-admission.md) (the guardrails the golden path is tested against).

**Progress**

- [ ] I can explain Backstage's catalogue, software templates, TechDocs and plugins, and what each is for
- [ ] I can design a golden path and list what it includes
- [ ] I can show that a golden path meets the guardrails by construction, and what drift does
- [ ] I can say when Backstage is the wrong answer

## Why this exists

An internal developer platform (IDP) is the set of interfaces through which developers use the platform:
a portal, templates, APIs, CLIs and docs. Its most valuable piece is usually the **golden path** (or
paved road): an opinionated, supported way to create and run a service that is already compliant,
observable and deployable. This chapter describes Backstage, the most common portal, from its
documentation, and measures a golden path in a lab: a template whose output passes the guardrails from
Part F with no manual work, and a copy edited the way services drift. Lab: `labs/23-platform/run-j2.sh`.

## Mental model

```text
 golden path  = template (code, Dockerfile, manifests, CI, catalog entry, docs) + the platform it runs on
 portal       = where people find it: catalogue (what exists, who owns it), templates (create), docs, plugins
 guardrails   = checks every service must pass (policy as code, admission); the golden path passes them by default
 drift        = hand edits after generation; guardrails catch it, the paved road makes it unnecessary
```

## How it actually works

### Backstage in four parts (documentation)

Backstage's documentation describes it as a framework for building developer portals, powered by a
centralised software catalogue; it is a CNCF Incubation project.

| Part | What it does |
|---|---|
| Software Catalog | Tracks ownership and metadata for all software (services, websites, libraries, pipelines), from `catalog-info.yaml` files registered with the catalogue |
| Software Templates (scaffolder) | Load a code skeleton, fill in variables, and publish the result, for example to a new repository; found under `/create` |
| TechDocs | Docs-like-code: Markdown next to the code, rendered in the portal |
| Plugins | Integrate CI, Kubernetes, monitoring, cost and other tools into the entity pages |

The catalogue's descriptor format sets the rules the lab checks: `apiVersion` and `kind` are required;
`metadata.name` is 1 to 63 characters of `[a-zA-Z0-9]` separated by `-`, `_` or `.` (the default rule set);
a `Component` requires `spec.type`, `spec.lifecycle` and `spec.owner`. The docs note that the catalogue
accepts any type and lifecycle values, so the organisation must define the taxonomy.

### What a golden path includes (practice, and what the lab template contains)

`labs/23-platform/golden/template/` renders nine files from three inputs (name, team, port):

| File | What the path decides for the team |
|---|---|
| `Dockerfile` | Build image and runtime base pinned by digest; `-trimpath` build (F7); non-root `USER 65532`; distroless runtime |
| `src/main.go`, `go.mod` | A service with `/healthz` that the probes use |
| `k8s/deployment.yaml` | Restricted security context, read-only root, all capabilities dropped, requests and limits, probes, own ServiceAccount without a mounted token, Service, NetworkPolicy |
| `.github/workflows/ci.yaml` | Least-privilege token, third-party action pinned by commit SHA (E6) |
| `catalog-info.yaml` | Owner, system, lifecycle: the service is discoverable from day one |
| `docs/index.md`, `mkdocs.yml` | TechDocs skeleton for the runbook |

Beyond the files, a real golden path includes the pieces the template only points at: the release
pipeline that pins the image digest and signs it (F8), default dashboards and alerts (G-part), an SLO
starter (G1), and a support channel. One decision is visible in the manifest: the template cannot know
the image digest, so it carries a **justified skip** for Checkov's digest check, with a reason that F2's
lint accepts.

### The golden path meets the guardrails by construction (measured)

The generated service and a copy edited the way services drift (image `:latest`; resources and the
container security context removed; Dockerfile `USER` removed and base `golang:latest`; the checkout
action pinned by tag `v7`; workflow permissions `write-all`; catalogue name and owner broken), checked
with Checkov 3.4.5, Kyverno CLI 1.20.0 with F8's policies, the catalogue rules and F2's skip lint:

| Guardrail | Golden path output | Hand-edited copy |
|---|---|---|
| Checkov, Kubernetes | 91 passed, 0 failed, 1 skipped (digest, with reason) | **10 failed**: requests and limits (4), `:latest`, privilege escalation, read-only root, NET_RAW, capabilities, container security context |
| Checkov, Dockerfile | 26 passed | **2 failed**: no `USER`, `latest` base |
| Checkov, GitHub Actions | 16 passed | **1 failed**: `write-all` permissions |
| Checkov, secrets | nothing found | nothing found |
| Kyverno (F8 policies) | 3 of 3 passed | **2 failed**: workload hygiene, image hygiene |
| Backstage catalogue rules | ok | **failed**: invalid name, owner missing |
| Skip reasons (F2 lint) | every suppression has a reason | same |

The generated service also built (8 seconds without cache) and ran with a read-only root filesystem
as UID 65532, answering on `/healthz`.

Two findings matter beyond the counts:

1. **No team had to know any of these rules.** The template encoded them; the checks only confirmed
   it. That is the difference between a guardrail (checks) and a paved road (defaults that pass).
2. **Guardrails have gaps.** Replacing the SHA-pinned action with `actions/checkout@v7` failed no
   Checkov check here, although E6 measured why tag pinning is a supply-chain risk. Kyverno's pod-security
   policy also still passed after the container security context was removed, because the pod-level
   `runAsNonRoot` remained. The golden path is what keeps such gaps from being exercised; the checks alone
   would not.

### Keeping services on the path (practice)

Templates generate once; services then drift. Practices that keep them on the road:

- **Versioned templates** with a changelog, and a way to see which version each service came from (an
  annotation in `catalog-info.yaml`).
- **Upgrades as pull requests**: the platform opens PRs that move services to the new template version,
  rather than asking teams to diff by hand.
- **Shared building blocks** instead of copied files where possible (a base Helm chart or Kustomize base,
  reusable CI workflows), so a fix lands everywhere.
- **Scorecards** in the portal from the same guardrails, so drift is visible before it blocks a deploy.

### When Backstage is the wrong answer (practice)

Backstage is a framework you assemble and run (it is a TypeScript application with plugins), not a product
you switch on. It is the wrong first step when there are few services (a README and a template repository
do the job), when no team will own the portal as a product, when the catalogue would be filled by hand and
go stale, or when the real bottleneck is missing self-service capabilities behind the portal. Alternatives
range from a template repository plus a CLI, to hosted portals, to the catalogue alone. Start with the
golden path; add the portal when discovery is the problem.

## Hands-on

```bash
bash labs/23-platform/run-j2.sh       # about 1 minute; repo .venv (Checkov), Kyverno CLI, Docker
python labs/23-platform/golden/new_service.py /tmp/billing --name billing --team payments
```

Exercises:

1. Add a guardrail that catches `uses:` lines not pinned to a 40-character SHA (a grep or a Checkov
   custom check) and confirm it fails the edited copy.
2. Add a `backstage.io/template-version` annotation and write the script that lists services by template
   version.
3. Change the template's base image digest and generate the upgrade as a patch for an existing service.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Portal with a stale catalogue | Entries registered by hand | Catalogue files in each repository, discovered automatically |
| New services fail policy on first deploy | Template and guardrails maintained separately | Test the template output against the guardrails in CI (as the lab does) |
| Services drift from the template | One-time generation | Versioned templates, upgrade PRs, shared bases |
| Guardrail misses a known risk | Check does not cover it (tag-pinned actions here) | Add the check; keep the default safe meanwhile |
| Backstage project stalls | No owner, plugins to maintain | Treat the portal as a product, or start without it |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Backstage | Catalogue, templates, docs, large plugin ecosystem | You build and operate a TypeScript application |
| Template repository + CLI | Cheap, fast to start | No discovery or ownership view |
| Hosted portal product | Less to run | Cost, less flexibility |
| Shared bases (Helm, Kustomize, reusable CI) | Fixes propagate | Less freedom per service |

## Production and senior notes

- **Test the golden path like code:** generate, run every guardrail, build, run, on every template change.
- **Ownership in the catalogue is the killer feature** for incidents: who owns this service, where its
  runbook is, what it depends on.
- **Measure the path**: share of services on it, template versions in use, time from template to production.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Backstage is the platform." | It is a portal over the platform's capabilities. |
| "Guardrails are enough." | The edited copy passed some checks a golden path would never have needed (measured). |
| "A template is done when generated." | Services drift; templates need versions and upgrades. |

## Interview section

### Say it out loud (about 60 seconds)

> A golden path is an opinionated, supported way to build and run a service that is already compliant.
> In a lab, a template produced a service with a pinned non-root image, restricted security context,
> requests and limits, probes, a NetworkPolicy, least-privilege CI and a Backstage catalogue entry; it
> passed every Checkov check, F8's Kyverno policies and the catalogue rules, built and ran read-only. A copy
> edited the way services drift failed five of seven guardrails, and one risky edit, pinning an action by
> tag, slipped through every check. Backstage then adds discovery: catalogue, templates, TechDocs and
> plugins, worth it when there are enough services that finding owners and docs is the problem.

### Fundamental

**Q1. What does a golden path include?** A template for code, build, manifests, CI and catalogue entry,
plus the platform behind it: pipeline, signing, observability defaults, docs and support.

### Senior

**Q2. When is Backstage the wrong answer?** Few services, no owner for the portal, a catalogue filled by
hand, or missing self-service capabilities behind it. Start with the golden path.

### Staff

**Q3. How do you keep 300 services on the golden path?** Versioned templates and shared bases, automated
upgrade PRs, scorecards from the same guardrails, measures of adoption and drift, and making the path the
fastest way to ship.

## One-screen cheat sheet

| | |
|---|---|
| Backstage | catalogue (`catalog-info.yaml`), templates (`/create`), TechDocs, plugins |
| Component entity | `apiVersion backstage.io/v1alpha1`, name rule, `spec.type`, `spec.lifecycle`, `spec.owner` required |
| Golden path | template + pipeline + defaults + docs + support |
| Lab | golden output 0 failures; edited copy failed 5 of 7 guardrails; tag-pinned action not caught |
| Drift | versioned templates, upgrade PRs, shared bases, scorecards |

## Self-check

1. Why does the template carry a skip for Checkov's digest check, and why is that acceptable?
2. Which edit in the lab slipped past every guardrail?

<details markdown="1"><summary>Answers</summary>

1. The digest does not exist until the release pipeline builds the image; the skip carries a reason and
   the pipeline pins the digest at deploy time, enforced at admission (F8).
2. Pinning `actions/checkout` by tag `v7` instead of a commit SHA.

</details>

## Sources

- Backstage docs: What is Backstage. <https://backstage.io/docs/overview/what-is-backstage>; Software
  Catalog. <https://backstage.io/docs/features/software-catalog/>; Descriptor format.
  <https://backstage.io/docs/features/software-catalog/descriptor-format>; Software Templates.
  <https://backstage.io/docs/features/software-templates/>
- CNCF platforms white paper (golden paths as templates and docs). <https://tag-app-delivery.cncf.io/whitepapers/platforms/>
- Handbook lab: `labs/23-platform/run-j2.sh` (Checkov 3.4.5, Kyverno CLI 1.20.0, Go 1.27.4, distroless static;
  2026-12-02).
