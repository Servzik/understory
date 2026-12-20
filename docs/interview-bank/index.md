# Interview bank

Questions grouped by topic. Each file is tagged by track and level so you can filter with search.

## Entry format

Every entry has the same parts, in this order:

1. **The question**, in the words an interviewer would use.
2. **Tags:** track (SRE, DevOps, Platform, Network, AI-infra, Security), level (fundamental, senior,
   staff), topic.
3. **What is really being tested.**
4. **Strong spoken answer** (60 to 120 seconds when read aloud).
5. **Deep answer** with the internals.
6. **Follow-up chain:** three to five follow-ups, each with an answer.
7. **Weak answer and red flags** against **what a senior or staff answer adds**.
8. **Chapter** that teaches it.

Answers are in collapsed blocks. Answer aloud first, then open them.

## Topic files

| File | Entries | Status |
|---|---|---|
| [Linux](linux.md) | 28, plus 45 in chapters A1 to A9 | in progress |
| [Containers](containers.md) | 8, plus 13 in chapters C1 to C3 | in progress |
| [Kubernetes internals](kubernetes-internals.md) | 17, plus 34 in chapters C4 to C9 and C21 | in progress |
| [Kubernetes workloads](kubernetes-workloads.md) | 4, plus 5 in chapter C10 | in progress |
| [Kubernetes networking](kubernetes-networking.md) | 10, plus 28 in chapters C11 to C15 and C17 | in progress |
| [Service mesh](service-mesh.md) | 12, plus 6 in chapter C16 | complete for C16 |
| [Autoscaling](autoscaling.md) | 10, plus 5 in chapter C22 | complete for C22 |
| [Kubernetes storage](kubernetes-storage.md) | 2, plus 5 in chapter C18 | in progress |
| [Kubernetes security](kubernetes-security.md) | 5, plus 10 in chapters C19 and C20 | in progress |
| [Kubernetes operations](kubernetes-operations.md) | 13, plus 18 in chapters C23 to C26 | in progress |
| [Networking fundamentals](networking.md) | 40, plus 46 in chapters A10 to A18 | in progress |
| [Life of a request](life-of-a-request.md) | 14, plus 6 in chapter B9 | pilot |
| [Supply chain and signed-image admission](supply-chain.md) | 27, plus 22 in chapters F1 and F5 to F8 | in progress |
| [Policy as code](policy-as-code.md) | 15, plus 13 in chapters F2 to F4 | in progress |
| [Terraform and IaC](terraform-iac.md) | 16, plus 24 in chapters E1 to E5 | complete for E1 to E5 |
| [CI/CD](cicd.md) | 10, plus 10 in chapters E6 and E7 | in progress |
| [GitOps](gitops.md) | 4, plus 5 in chapter E8 | in progress |
| [Release engineering](release-engineering.md) | 10, plus 14 in chapters E9 to E11 | complete for E9 to E11 |
| [Database reliability](database-reliability.md) | 11, plus 5 in chapter G16 | in progress |
| [Cloud (AWS, with GCP and Azure equivalents)](cloud-aws.md) | 48, plus 54 in chapters D1 to D10 and D12 | complete for Part D |
| [FinOps and cloud cost](finops.md) | 8, plus 4 in chapter D11 | complete for D11 |
| [GPU infrastructure](gpu-infrastructure.md) | 52, plus 61 in chapters H1 to H10 and H19 to H21 | in progress |
| [Batch scheduling](batch-scheduling.md) | 11, plus 7 in chapters H11 and H12 | in progress |
| [LLM serving and AI platforms](llm-serving.md) | 19, plus 14 in chapters H13 to H16 | in progress |
| [LLM and GPU observability](llm-observability.md) | 24, plus 8 in chapters H17 and H18 | complete |
| [Network engineering](network-engineering.md) | 56, plus 44 in chapters I1 to I11 | complete for Part I |
| [Security](security.md) | 12 (with chapters D3, F9 and F10), plus 9 in chapters F9 and F10 | in progress |
| [Platform engineering](platform.md) | 14 (one from C24), plus 26 in chapters J1 to J8 | complete for Part J |
| [SRE and SLOs](sre-slo.md) | 4, plus 10 in chapters G1 and G2 | in progress |
| [Prometheus](prometheus.md) | 11, plus 14 in chapters G3 to G5 | complete for G3 to G5 |
| [Observability](observability.md) | 12, plus 19 in chapters G6 to G9 | in progress |
| [Incident management](incident-management.md) | 9, plus 10 in chapters G10 and G11 | in progress |
| [Capacity and performance](capacity-performance.md) | 6, plus 5 in chapter G12 | in progress |
| [Reliability patterns](reliability-patterns.md) | 19, plus 19 in chapters G13 to G15 and A19 | in progress |
| [Troubleshooting scenarios](troubleshooting-scenarios.md) | 20, plus 5 in chapter C27 | in progress |
| [System design prompts](system-design.md) | 32 prompts, plus 63 questions in chapters K0 to K12 | complete for Part K |
| [Behavioural prompts](behavioural.md) | 40 prompts (structures, not answers) | complete for Part M |
| [Coding and scripting](coding.md) | 38 problems with tested solutions, 7 concept questions; L9 has 12 tests in its chapter | complete for L1 to L12 |

Total so far: 1047 full-format entries, 20 scenarios, 32 design prompts, 40 behavioural prompts and 45 coding entries. The target for the finished handbook is in
`CONTENT_PLAN.md`.

The remaining topic files and their target sizes are listed in `CONTENT_PLAN.md`. They are written
alongside the chapters that feed them.

## Levels

| Level | The interviewer expects |
|---|---|
| Fundamental | A correct, clear explanation of the mechanism. |
| Senior | The mechanism, its failure modes, how you would debug it, and a trade-off you have lived with. |
| Staff | All of that, plus how the choice plays out across teams, scale and time: migration, cost, blast radius, what you would standardise and what you would leave alone. |
