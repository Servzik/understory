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

| File | Entries |
|---|---|
| [Linux](linux.md) | 28, plus 45 in chapters A1 to A9 |
| [Containers](containers.md) | 8, plus 13 in chapters C1 to C3 |
| [Kubernetes internals](kubernetes-internals.md) | 17, plus 34 in chapters C4 to C9 and C21 |
| [Kubernetes workloads](kubernetes-workloads.md) | 4, plus 5 in chapter C10 |
| [Kubernetes networking](kubernetes-networking.md) | 10, plus 28 in chapters C11 to C15 and C17 |
| [Service mesh](service-mesh.md) | 12, plus 6 in chapter C16 |
| [Autoscaling](autoscaling.md) | 10, plus 5 in chapter C22 |
| [Kubernetes storage](kubernetes-storage.md) | 2, plus 5 in chapter C18 |
| [Kubernetes security](kubernetes-security.md) | 5, plus 10 in chapters C19 and C20 |
| [Kubernetes operations](kubernetes-operations.md) | 13, plus 18 in chapters C23 to C26 |
| [Networking fundamentals](networking.md) | 40, plus 46 in chapters A10 to A18 |
| [Life of a request](life-of-a-request.md) | 14, plus 6 in chapter B9 |
| [Supply chain and signed-image admission](supply-chain.md) | 27, plus 22 in chapters F1 and F5 to F8 |
| [Policy as code](policy-as-code.md) | 15, plus 13 in chapters F2 to F4 |
| [Terraform and IaC](terraform-iac.md) | 16, plus 24 in chapters E1 to E5 |
| [CI/CD](cicd.md) | 10, plus 10 in chapters E6 and E7 |
| [GitOps](gitops.md) | 4, plus 5 in chapter E8 |
| [Release engineering](release-engineering.md) | 10, plus 14 in chapters E9 to E11 |
| [Database reliability](database-reliability.md) | 11, plus 5 in chapter G16 |
| [Cloud (AWS, with GCP and Azure equivalents)](cloud-aws.md) | 48, plus 54 in chapters D1 to D10 and D12 |
| [FinOps and cloud cost](finops.md) | 8, plus 4 in chapter D11 |
| [GPU infrastructure](gpu-infrastructure.md) | 52, plus 61 in chapters H1 to H10 and H19 to H21 |
| [Batch scheduling](batch-scheduling.md) | 11, plus 7 in chapters H11 and H12 |
| [LLM serving and AI platforms](llm-serving.md) | 19, plus 14 in chapters H13 to H16 |
| [LLM and GPU observability](llm-observability.md) | 24, plus 8 in chapters H17 and H18 |
| [Network engineering](network-engineering.md) | 56, plus 44 in chapters I1 to I11 |
| [Security](security.md) | 12 (with chapters D3, F9 and F10), plus 9 in chapters F9 and F10 |
| [Platform engineering](platform.md) | 14 (one from C24), plus 26 in chapters J1 to J8 |
| [SRE and SLOs](sre-slo.md) | 4, plus 10 in chapters G1 and G2 |
| [Prometheus](prometheus.md) | 11, plus 14 in chapters G3 to G5 |
| [Observability](observability.md) | 12, plus 19 in chapters G6 to G9 |
| [Incident management](incident-management.md) | 9, plus 10 in chapters G10 and G11 |
| [Capacity and performance](capacity-performance.md) | 6, plus 5 in chapter G12 |
| [Reliability patterns](reliability-patterns.md) | 19, plus 19 in chapters G13 to G15 and A19 |
| [Troubleshooting scenarios](troubleshooting-scenarios.md) | 20, plus 5 in chapter C27 |
| [System design prompts](system-design.md) | 32 prompts, plus 63 questions in chapters K0 to K12 |
| [Behavioural prompts](behavioural.md) | 40 prompts (structures, not answers) |
| [Coding and scripting](coding.md) | 38 problems with tested solutions, 7 concept questions; L9 has 12 tests in its chapter |

In total: 1047 full-format entries, 20 scenarios, 32 design prompts, 40 behavioural prompts and 45 coding entries, plus
the questions inside the chapters.

## Levels

| Level | The interviewer expects |
|---|---|
| Fundamental | A correct, clear explanation of the mechanism. |
| Senior | The mechanism, its failure modes, how you would debug it, and a trade-off you have lived with. |
| Staff | All of that, plus how the choice plays out across teams, scale and time: migration, cost, blast radius, what you would standardise and what you would leave alone. |
