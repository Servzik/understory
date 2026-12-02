# N2 Senior and staff expectations

**Reading time:** 10 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [K0](../11-system-design/00-method-and-rubric.md) (the design rubric),
[M3](../13-behavioural/03-senior-staff-story-types.md) (story types).

**Progress**

- [ ] I can say, for each round, what a senior answer does and what a staff answer adds
- [ ] I know which level I am targeting and have evidence for it

## Why this exists

The same question is scored differently at senior and staff level. Candidates who prepare the right answers at the
wrong level are down-levelled or rejected (practice). This page gathers the differences the handbook draws in K0, M3
and the interview sections of each chapter, round by round.

## Mental model

```text
 senior    owns a problem end to end within a team; deep, correct, delivers; leads deep dives when asked
 staff     chooses which problems matter; shapes direction across teams; cuts complexity; decides and says
           what would change the decision; makes others effective (StaffEng: Tech Lead, Architect, Solver,
           Right Hand)
```

## How it actually works

| Round | Senior | Staff adds |
|---|---|---|
| System design | complete working design, scaled step by step; deep dives when probed | finds the crux early, cuts complexity, decides, covers operating the system (K0, citing Hello Interview's staff guidance) |
| Deep technical | correct mechanisms, three levels of "why", failure modes | trade-offs across the organisation; when the default flips; how to change it safely at scale |
| Troubleshooting | ordered hypotheses, mitigation first | improving detection and process so the class of incident stops |
| Coding | working, tested, clear code | judgement on scope: what to leave out, how it would run in production |
| Behavioural | stories at team scope | stories where other teams' decisions changed (M3) |

Each chapter's interview section has fundamental, senior and staff questions; use them to check your level per
topic.

## Self-check

1. What does a staff system design answer do in the first ten minutes that a senior one may not?
2. Where in the handbook do you find staff-level questions for a topic?

<details markdown="1"><summary>Answers</summary>

1. Finds the crux and says what not to build; uses numbers to reject designs.
2. In the "Staff" part of each chapter's interview section.

</details>

## Sources

- Handbook: [K0](../11-system-design/00-method-and-rubric.md) (rubric, Hello Interview's levels and staff guidance),
  [M3](../13-behavioural/03-senior-staff-story-types.md) (story types; StaffEng archetypes).
- StaffEng: Staff archetypes. <https://staffeng.com/guides/staff-archetypes/>
