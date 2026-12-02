# M5 Talking about scope and impact with numbers

**Reading time:** 15 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [M1](01-answer-structure.md), [M2](02-story-bank-template.md).

!!! warning "Templates only"
    Use your own numbers from your own records. This page shows which kinds of numbers carry signal and how to state
    them honestly; it never supplies the numbers.

**Progress**

- [ ] For each core story I have a scale number, a before-and-after number, and a source for each
- [ ] I can say how each number was measured, and what it does not show
- [ ] I can describe scope (people, teams, systems affected) without overstating my part

## Why this exists

Amazon's SDE II guidance says answers should include metrics or data where applicable. The Tech Interview Handbook's
behavioural rubric says interviewers judge seniority by whether a story's scope fits junior, senior or staff. Its
senior guidance gives examples of details that signal scope, such as the number of engineers coordinated and the
volume of traffic migrated. Numbers make a story checkable and show its size. Wrong or inflated numbers do the
opposite once an interviewer asks how they were measured.

## Mental model

```text
 scale         how big the thing was: requests a second, data size, users, services, engineers, teams
 change        before -> after: latency, error rate, cost, toil hours, incident count, lead time
 my share      what part of the change was mine; who else contributed
 source        where the number comes from: dashboard, postmortem, billing report, review
 limits        what the number does not show (seasonality, other changes at the same time)
```

## How it actually works

### Numbers that carry signal for infrastructure roles (practice)

- **Reliability**: SLO attainment, incidents per quarter, time to mitigate, pages per on-call shift
  ([G10](../07-observability-sre/10-alert-design-on-call.md) shows how to measure on-call load).
- **Delivery**: deploy frequency, lead time, change failure rate, recovery time (DORA's metrics,
  [K3](../11-system-design/03-cicd-platform.md)).
- **Cost**: monthly spend before and after, cost per request or per tenant.
- **Toil**: hours a week of manual work removed.
- **Scale**: what the system handled, and how many teams depended on it.

### Stating a number honestly (template)

> "[Metric] went from [before] to [after] over [period], measured from [source]. [Other factor] also changed in that
> time, so I attribute [part] to this work."

If you only observed a change, say "observed": for example, "the weekly page for this stopped".

### Scope without overstating (practice)

Say how many people or teams were involved and what your role among them was: "I led the design; four engineers from
two teams built it." The Tech Interview Handbook's senior page warns that stories which leave out people leadership
read as narrower than they were, and that overclaiming invites uncharitable readings.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| "How did you measure that?" goes badly | No source | Carry the source on the story card |
| Impact claimed for a team's work | Scope overstated | State your part and others' |
| A big percentage on a small base | Misleading framing | Give the absolute numbers too |
| Improvement that was seasonal | No control | Mention what else changed |

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Any number is better than none." | An unsourced number fails under one follow-up. |
| "Percentages sound bigger." | Interviewers ask for the base; give both. |
| "Scope means team size." | It is also how many decisions and teams your work changed. |

## One-screen cheat sheet

| | |
|---|---|
| Per story | a scale number, a before -> after, a source, a limit |
| Phrase | "[metric] from X to Y over [period], from [source]; [other factor] also changed" |
| Scope | people and teams involved, and your part among them |

## Self-check

1. What three things should accompany a before-and-after number?
2. How do you describe impact when you have no measurement?
3. How do you show scope without overstating your role?

<details markdown="1"><summary>Answers</summary>

1. The period, the source, and what else changed at the time.
2. As an observation ("the weekly page stopped"), labelled as observed.
3. Name the people and teams involved and your specific role among them.

</details>

## Sources

- Amazon Jobs: SDE II interview prep (metrics or data where applicable).
  <https://www.amazon.jobs/content/en/how-we-hire/sde-ii-interview-prep>
- Tech Interview Handbook: behavioural interview rubrics (seniority by scope); behavioural preparation for senior
  candidates (details that demonstrate scope; uncharitable interpretations).
  <https://www.techinterviewhandbook.org/behavioral-interview-rubrics/>,
  <https://www.techinterviewhandbook.org/behavioral-interview-senior-candidates/>
- DORA: software delivery performance metrics. <https://dora.dev/guides/dora-metrics-four-keys/>
