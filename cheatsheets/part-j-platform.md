# Part J cheat sheet: platform engineering

Sections are added as each Part J chapter is written. Written so far: J1 to J8 (Part J complete).

## J1 Platform as a product

| | |
|---|---|
| Platform | curated capabilities + self-service interfaces + docs and templates |
| Attributes (CNCF) | product, UX, docs, self-service, low cognitive load, optional and composable, secure by default |
| Start | research users; thinnest viable platform; one golden path |
| Measures | adoption and retention, time to first deploy, lead time, satisfaction, cost per service |
| Adoption | mandate outcomes, attract usage; retire old paths with dates and help |

## J2 Backstage and golden paths

| | |
|---|---|
| Backstage | catalogue, templates (`/create`), TechDocs, plugins; a framework you run |
| Golden path | Dockerfile, manifests, CI, `catalog-info.yaml`, docs + pipeline, signing, dashboards, support |
| Test it | generate, run every guardrail, build, run (lab: 0 failures; drifted copy 5 of 7 failing) |
| Drift | versioned templates, upgrade PRs, shared bases, scorecards |

## J3 Platform APIs

| | |
|---|---|
| Expose | intent and needed knobs; hide mechanism; documented escape hatch |
| CRD validation | enum, ranges, required, default; CEL `self == oldSelf`, `self >= oldSelf`, cross-field |
| Unknown fields | kubectl strict rejects; server prunes silently |
| Versioning | additive + defaults; `None` conversion drops renamed fields; watch `storedVersions` |
| RBAC | grant the API, not StatefulSets and Secrets |

## J4 Multi-tenancy

| | |
|---|---|
| Models | namespace · node pools · virtual control plane · cluster per tenant |
| Noise (lab) | BestEffort neighbour ~3x latency; request fixes it on dedicated cores, not under a parent quota; limits fix both |
| Plan | default requests, limits, priority, pools, APF, node isolation for I/O |

## J5 Guardrails

| | |
|---|---|
| Placement | PR + admission/account + runtime |
| Feedback | Checkov 15-21 s, Kyverno CLI ~3 s, webhook ~1 ms, VAP ~0.01 ms |
| Rollout | paved road complies → audit → warn → burn down → enforce |
| Exceptions | narrow, owned, reasoned, expiring, reviewed, counted |

## J6 DORA and SPACE

| | |
|---|---|
| DORA 5 | lead time · deploy frequency · failed deployment recovery · change fail rate · rework rate |
| SPACE | satisfaction · performance · activity · communication · efficiency and flow (3+ together) |
| Gaming | split deploys inflates frequency and deflates fail rate; tension between metrics exposes it |
| Never | rankings, individual activity, single-metric targets |

## J7 Cost allocation

| | |
|---|---|
| Rule | max(request, usage); idle and overhead as platform lines |
| Lab | by requests: BestEffort pays $0; by usage: over-requester pays $0; by max: idle 4% |
| Inputs | real capacity and billed prices (node reported 32 CPUs, had 4) |
| Rollout | showback, unit cost per service, monthly reconciliation, then chargeback |

## J8 Build vs buy

| | |
|---|---|
| TCO | people + licences + infrastructure + exit, 3 years |
| Model (assumptions) | buy $632k, self-host $772k, build $1.2M; with exit, buy $832k |
| Decides it | seat count, seat price, real operating effort, exit cost |
| Build when | differentiating, nothing fits, scale |
