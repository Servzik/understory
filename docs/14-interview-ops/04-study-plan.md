# N4 Study plan: 8 and 12 weeks

**Reading time:** 15 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [N5](05-gap-checklist.md) (do the gap checklist first, then trim this plan to your gaps).

**Progress**

- [ ] I imported the flashcard decks into Anki and review daily
- [ ] I chose the 8- or 12-week plan and adjusted it to my role and gaps
- [ ] I scheduled one mock interview a week from week 3

## Why this exists

The handbook is large, and reading it front to back is the least effective way to prepare. This page orders it by
interview value, mixes reading with recall and practice, and uses spaced repetition so material is still there on the
day. Anki's documentation explains the two ideas: active recall (try to remember, rather than reread) and spaced
repetition (review a card just before you would forget it, with intervals growing as it gets easier). The handbook's
[flashcards](../flashcards.md) import into Anki as CSV.

## Mental model

```text
 every day       20-30 min of flashcards (active recall, spaced repetition)
 every week      chapters for the week: read, run the lab or its break-it exercises, say the 60-second answer
                 aloud, do the self-check without looking
 from week 3     one mock interview a week (N6), rotating round types
 last 2 weeks    banks and mocks only; no new topics
```

## How it actually works

### The 12-week plan (template; adjust to your role and gaps)

| Week | Focus | Chapters | Practice |
|---|---|---|---|
| 1 | Foundations: Linux | A1 to A9 | flashcards from now on; A labs |
| 2 | Foundations: networking, numbers, distributed systems | A10 to A19 | say each 60-second answer aloud |
| 3 | The life of a request | Part B | mock: deep technical (Part B) |
| 4 | Kubernetes internals | C1, C2, C4 to C10 | C labs |
| 5 | Kubernetes networking, storage, security, operations | C11 to C14, C18 to C20, C23, C26, C27 | mock: troubleshooting |
| 6 | IaC, CI/CD, GitOps, releases | E1 to E4, E6 to E8, E10, E11; F8 | mock: deep technical (E) |
| 7 | Observability and SRE | G1 to G4, G6 to G8, G10 to G12, G14 to G16 | mock: troubleshooting |
| 8 | Cloud (AWS) | D1 to D10 | mock: deep technical (D) |
| 9 | System design method and five designs | K0 to K5 | mock: system design |
| 10 | Five more designs | K6 to K10 | mock: system design |
| 11 | Coding and behavioural | Part L; M1 to M6, story bank | mock: coding; mock: behavioural |
| 12 | Review | banks, cheat sheets, weakest self-checks | two full mock loops |

### The 8-week plan (template)

| Week | Focus |
|---|---|
| 1 | A10 to A19 and Part B (networking and the request path), A1 to A5 |
| 2 | Kubernetes: C4 to C14, C27 |
| 3 | Observability and SRE: G1, G2, G10, G11, G14, G15; F8 |
| 4 | Your role's core: Platform (C, E), SRE (G), Cloud (D), DevOps (E, F) |
| 5 | System design: K0 to K5 |
| 6 | System design: K6 to K10; Part L |
| 7 | Part M story bank; behavioural bank; weakest topics from N5 |
| 8 | Mock loops, cheat sheets, flashcards only |

For roles next to large training platforms, use the four-week plan in [N7](07-ai-infrastructure-plan.md).

### Adjusting for role (practice)

| Role | Weight more | Can skim |
|---|---|---|
| SRE | G, B, K, troubleshooting bank | parts of E |
| Platform | C, E, K1 and K3, F8 | parts of G |
| DevOps | E, F, C, D | parts of K |
| Cloud | D, A10 to A17, K2 and K8 | parts of C |

## Self-check

1. What two ideas does Anki rely on?
2. When should mock interviews start, and how often?

<details markdown="1"><summary>Answers</summary>

1. Active recall and spaced repetition.
2. From week 3, about once a week, rotating round types.

</details>

## Sources

- Anki Manual: background (active recall testing, spaced repetition). <https://docs.ankiweb.net/background.html>
- Handbook: `flashcards/` (one CSV per part, Anki import), the part indexes, [N5](05-gap-checklist.md),
  [N6](06-mock-interviews.md).
