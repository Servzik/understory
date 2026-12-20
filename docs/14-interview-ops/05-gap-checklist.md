# N5 Self-assessment gap checklist

**Reading time:** 10 minutes, then an hour to fill in · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** none.

**Progress**

- [ ] I rated every area below from 0 to 3, honestly
- [ ] I tested my ratings with each chapter's self-check, not from memory of reading it
- [ ] I turned the gaps into my [N4](04-study-plan.md) plan

## Why this exists

People overrate what they have read and underrate what they have done (practice). A gap checklist turns "I think I
know Kubernetes" into specific, testable statements. Every chapter in this handbook opens with a **Progress** list of
what you should be able to do and ends with a **Self-check**. Together they hold several hundred testable statements.
This page gives a rating scale and the areas to rate. The chapters' own lists are the detailed checklist.

## Mental model

```text
 0   never met it
 1   recognise the words; could not explain the mechanism
 2   can explain the mechanism and its common failures; answered the chapter's self-check without looking
 3   can explain at staff level: trade-offs, when the default flips; ran the lab and broke it on purpose
 rule  rate from evidence (self-check results, a recorded answer), not from having read the chapter
```

## How it actually works

### Rate each area (template)

| Area | Chapters | Rating (0-3) | Evidence |
|---|---|---|---|
| Linux processes, CPU, memory, cgroups | A1 to A5 | | |
| Linux I/O, performance, tuning | A6 to A9 | | |
| IP, TCP, UDP and DNS, TLS, HTTP | A10 to A14 | | |
| Load balancing, VPN and firewalls, packet capture, numbers | A15 to A18 | | |
| Distributed systems: failure detection, leases, fencing, backpressure | A19 | | |
| The life of a request | Part B | | |
| Containers and images | C1, C2 | | |
| Kubernetes control plane and scheduling | C4 to C9 | | |
| Workloads and graceful shutdown | C10, C8 | | |
| Kubernetes networking | C11 to C14 | | |
| Storage, RBAC, pod security | C18 to C20 | | |
| Cluster operations, DR, troubleshooting | C23, C26, C27 | | |
| Terraform and IaC | E1 to E4 | | |
| CI/CD, runners, GitOps, releases, migrations | E6 to E8, E10, E11 | | |
| Supply chain | F8 | | |
| SLOs, alerting, Prometheus, PromQL | G1 to G4 | | |
| Dashboards, tracing, logging | G6 to G8 | | |
| On-call, incidents, capacity, reliability patterns, DR, databases | G10 to G12, G14 to G16 | | |
| AWS networking, IAM, accounts | D1 to D4 | | |
| EKS, load balancers, DNS and edge | D5 to D7 | | |
| Storage, databases, resilience | D8 to D10 | | |
| System design method and designs | K0 to K10 | | |
| Distributed training: hangs, recovery, SLOs, the two AI-infrastructure designs | H19 to H21, K11, K12 | | |
| Coding and scripting | Part L | | |
| Behavioural story bank | M1 to M6 | | |

### Turn gaps into a plan (practice)

Sort by the role's weight ([N4](04-study-plan.md)) and your rating. Areas rated 0 or 1 that the role weighs heavily
come first. For each, list the chapter, its lab, and a date for the self-check retest.

## Self-check

1. What is the evidence for a rating of 2?
2. Why rate from evidence rather than memory?

<details markdown="1"><summary>Answers</summary>

1. Explaining the mechanism and failures, and answering the chapter's self-check without looking.
2. Reading feels like knowing; recall under questioning is what interviews test.

</details>

## Sources

- Handbook: each chapter's Progress and Self-check sections; the part indexes; [N4](04-study-plan.md).
