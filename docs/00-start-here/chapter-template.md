# Chapter template

Every chapter follows this order. Headings may be reworded to fit the topic; the order does not change.
Long chapters are split across pages, with the sections spread over them in the same order.

## Header block

```markdown
# <Id> <Title>

**Reading time:** <n> minutes · **Priority:** P0 | P1 | P2 · **Last verified:** YYYY-MM-DD
**Prerequisites:** <chapter ids or "none">

**Progress**

- [ ] I can draw the mental model from memory
- [ ] I did the lab and at least two "break it" exercises
- [ ] I said the 60-second answer aloud inside the time
- [ ] I passed the self-check without looking
```

## Sections

| # | Section | What it must contain |
|---|---|---|
| 1 | Why this exists | The problem, in two to four sentences. What was painful before this existed. |
| 2 | Mental model | An analogy to build intuition, a diagram, then the accurate description and where the analogy breaks. |
| 3 | How it actually works | Internals step by step: data structures, protocols, kernel or API objects. At least three levels of "why" on the core mechanism. |
| 4 | Hands-on | Commands you can run, with real output, or a pointer to the lab folder. |
| 5 | How it breaks and how to debug it | Symptom, hypothesis tree, commands, root cause, fix, prevention. |
| 6 | Trade-offs and alternatives | When to use it, when not to, where the industry disagrees, a defensible default and when it flips. |
| 7 | Production concerns | Scale limits, security, cost, upgrades, observability, operability. |
| 8 | Common misconceptions | Things candidates say that are wrong or half right. |
| 9 | Interview section | Questions at fundamental, senior and staff level: what is tested, strong answer, follow-ups, weak vs strong. |
| 10 | One-screen cheat sheet | Commands, numbers, key facts. |
| 11 | Self-check | Five to ten questions with answers in collapsed blocks. |
| 12 | Sources | Primary sources first. |

Topics where a spoken answer matters also get a **Say it out loud** script of about 60 seconds.

## Definition of done for a chapter

- A reader could explain the concept at a whiteboard after one reading.
- "Why it exists", "how it works inside", "how it fails" and "trade-offs" are all substantive.
- At least three levels of "why" are answered on the core mechanisms.
- Every command, field and metric name was verified, or is labelled illustrative.
- Labs were run, or are marked untested in [lab status](../about/lab-status.md).
- The interview section has fundamental, senior and staff questions with follow-ups and weak-vs-strong answers.
- No filler, no marketing language, no unexplained jargon.
- Sources are cited and "Last verified" is set.
