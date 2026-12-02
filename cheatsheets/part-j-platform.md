# Part J cheat sheet: platform engineering

Sections are added as each Part J chapter is written. Written so far: J1, J2.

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
