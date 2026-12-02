# N1 How interview loops are structured

**Reading time:** 15 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** none.

**Progress**

- [ ] I can list the rounds an infrastructure loop usually has and what each scores
- [ ] I know which handbook parts prepare each round
- [ ] I asked the recruiter for my loop's actual format

## Why this exists

Loops differ by company and role, but most are built from the same rounds. Knowing which rounds you face, what each
scores and how long it lasts tells you where to spend preparation time. The cheapest source is the recruiter: ask for
the format, the number of rounds, and whether there is a troubleshooting or system design round (practice).

## Mental model

```text
 screen        recruiter call; online assessment or a technical phone screen (coding or Linux/networking basics)
 loop          4-6 rounds, often in one day:
   coding           a scripting or algorithm problem (Part L)
   system design    infrastructure design, 45-60 min (Part K)
   deep technical   one area in depth: Kubernetes, networking, Linux, cloud, observability (Parts A-G)
   troubleshooting  "the site is slow, go" (troubleshooting bank, B6, C27)
   behavioural      past behaviour against values (Part M)
 decision      a debrief or hiring committee reads the interviewers' written feedback (practice)
```

## How it actually works

### What employers publish (documentation)

Amazon's SDE II preparation page is one public example. It describes:

- **An online assessment**: 90 minutes for two coding questions, followed by 20 minutes of system design scenarios
  and a short multiple-choice work-style survey based on its Leadership Principles.
- **A loop of four 55-minute interviews** covering technical and non-technical competencies, with interviewers each
  assigned principles to assess.
- **Questions per interviewer**: typically two or three behavioural questions each.

The Tech Interview Handbook lists the formats you may meet, from early to late stage: quizzes, online coding
assessments, take-home assignments (rarer, more common at small companies), and phone or video screens on a shared
editor, often without running the code.

### Infrastructure rounds and where this handbook prepares them

| Round | What is scored (practice) | Prepare with |
|---|---|---|
| Coding / scripting | correct working code, clarity, tests, edge cases | Part L, `coding.md` |
| System design | navigation, numbers, design, failure analysis, trade-offs ([K0](../11-system-design/00-method-and-rubric.md)) | Part K, `system-design.md` |
| Deep technical | mechanisms, depth of "why", failure modes | Parts A to G and their banks |
| Troubleshooting | order of checks, hypotheses, mitigation first | `troubleshooting-scenarios.md`, B6, C27 |
| Behavioural | values and level from past behaviour ([M1](../13-behavioural/01-answer-structure.md)) | Part M, `behavioural.md` |

### Questions to ask the recruiter (template)

- How many rounds, how long, and what does each cover?
- Is the coding round algorithmic, scripting, or practical (for example parsing logs)? Which languages?
- Is there a system design round, and is it infrastructure or product design?
- Is there a troubleshooting or on-call round?
- What level is the role, and what does the next level up look like?

## Common misconceptions

| Misconception | Reality |
|---|---|
| "All loops are the same." | Ask; formats differ by company and role. |
| "Infrastructure roles skip coding." | Many include scripting or coding; prepare Part L. |
| "One bad round sinks the loop." | Feedback is read together (practice); keep going. |

## One-screen cheat sheet

| | |
|---|---|
| Rounds | screen -> coding, system design, deep technical, troubleshooting, behavioural |
| Amazon (published) | online assessment 90 min coding + 20 min design scenarios + survey; loop of four 55-min interviews |
| First step | ask the recruiter for the exact format |

## Self-check

1. Which handbook parts prepare a deep technical round?
2. What three things should you ask the recruiter first?

<details markdown="1"><summary>Answers</summary>

1. Parts A to G (Linux, networking, Kubernetes, cloud, IaC and CI/CD, supply chain, observability and SRE) and their
   banks.
2. The rounds and their length, the kind of coding round, and whether there is system design or troubleshooting.

</details>

## Sources

- Amazon Jobs: SDE II interview prep (online assessment, loop of four 55-minute interviews, behavioural questions).
  <https://www.amazon.jobs/content/en/how-we-hire/sde-ii-interview-prep>
- Tech Interview Handbook: software engineering interview guide (interview formats).
  <https://www.techinterviewhandbook.org/software-engineering-interview-guide/>
