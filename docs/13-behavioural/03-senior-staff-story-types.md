# M3 Senior and staff story types

**Reading time:** 25 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [M1](01-answer-structure.md), [M2](02-story-bank-template.md).

!!! warning "Templates only"
    Each story type below gives what the question tests, a structure, and what a senior or staff version adds. None
    is an answer. Fill them from your own story bank ([M2](02-story-bank-template.md)); if you have no story of a
    type, say so and offer the closest true one.

**Progress**

- [ ] For each of the seven types, I have a story from my bank and know which part to lead with
- [ ] I can say what separates a senior version of each from a staff version
- [ ] I can tell the failure story without blaming anyone

## Why this exists

Senior and staff behavioural rounds ask a small number of recurring types of question. The Tech Interview Handbook's
guidance for senior candidates warns about three things:

- stories told from one perspective only, technical or product, missing people leadership;
- actions listed without the reasoning that chose them;
- framings that signal low ownership.

Will Larson's StaffEng describes four staff archetypes: Tech Lead, Architect, Solver and Right Hand. Each operates at a
scope beyond one person's work. This page lists the types, what each tests, and the difference in scope between a
senior and a staff answer.

## Mental model

```text
 senior     owns a team-sized problem end to end; decides within a team; delivers; grows people nearby
 staff      shapes direction across teams; makes others effective; picks the problems; handles organisational
            ambiguity (StaffEng: Tech Lead, Architect, Solver, Right Hand)
 every type the same skeleton (M1); the level shows in scope, in whose decisions changed, and in how far the
            effect reached
```

## How it actually works

For each type: what is tested, a structure, and what lifts it from senior to staff. All are templates.

### 1. Incident leadership

- **Tests**: calm under pressure, mitigation before diagnosis, communication, follow-through.
- **Structure**: how you were alerted; first mitigation and how you verified it; what did not work; how you
  coordinated and communicated; the follow-up you owned. G11 has the same template for its drill
  ([G11](../07-observability-sre/11-incident-command-postmortems.md#behavioural-tell-me-about-an-incident-you-handled-a-template-not-an-answer)).
- **Senior**: you ran the response and fixed the cause.
- **Staff**: you changed how incidents are run, or removed a class of incident across teams.

### 2. Influence without authority

- **Tests**: persuasion through evidence, building agreement, handling resistance.
- **Structure**: whose behaviour had to change; why they did not want to; the evidence or prototype you used; how you
  dealt with objections; what changed.
- **Senior**: you got another team to adopt something.
- **Staff**: you set a direction several teams followed without a mandate; how you made it their idea too.

### 3. Migration or large change

- **Tests**: planning under uncertainty, sequencing, risk management, finishing.
- **Structure**: why the change; how you made it reversible ([K7](../11-system-design/07-zero-downtime-migration.md)'s
  expand-migrate-contract); how you decided order; what went wrong and how you noticed; how you finished (the
  contract step).
- **Senior**: you led the migration of your area.
- **Staff**: you designed the programme others executed, and decided what not to migrate.

### 4. Cost or reliability win

- **Tests**: finding leverage, measuring before and after, business sense.
- **Structure**: how you found the problem (data); options and why this one; the measured before and after, sourced;
  what it cost to do.
- **Senior**: a measured improvement in your service.
- **Staff**: a change of approach that moved a metric across the organisation, with others doing much of the work.

### 5. Disagreement

- **Tests**: respectful challenge, data over opinion, committing once decided. Amazon's "Have Backbone; Disagree and
  Commit" principle states the expectation directly.
- **Structure**: the decision; your position and evidence; how you raised it; the outcome; how you committed if you
  lost, or brought the other side along if you won.
- **Senior**: a technical disagreement with a peer or manager.
- **Staff**: a disagreement about direction with leaders, resolved in a way that kept trust.

### 6. Mentoring and growing others

- **Tests**: making others effective, delegation, feedback.
- **Structure**: who, what they needed, what you did (not what you told them), how you knew it worked, what they did
  next without you.
- **Senior**: you grew one or two engineers.
- **Staff**: you grew the people who grow others, or changed how a group learns.

### 7. Failure

- **Tests**: ownership, honesty, learning. Amazon's guidance asks for examples where you "failed and grew".
- **Structure**: what you decided and why it seemed right; what happened; when you noticed and what you did; what you
  changed afterwards in yourself or in a process.
- **Senior and staff**: the failure is real and yours; the learning changed later behaviour, not just a lesson
  stated.

### Framings that hurt at senior level (documentation)

The Tech Interview Handbook's senior page lists problematic framings: passive ownership ("the manager assigned me"),
noticing problems without driving solutions, letting ambiguity persist through meetings rather than deciding, and
one-way communication. Re-read your cards for these.

## Hands-on

1. For each of the seven types, write the name of the story you would use and the part you would open with.
2. For two of them, write a senior version and a staff version of the result line, from your real story. If you
   cannot honestly write the staff version, that is useful to know before the interview.
3. Practise the failure story until you can tell it without a word of blame.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Staff interview scored senior | Stories end at your own team | Lead with the cross-team effect and others' changed decisions |
| "And then what?" after every story | No follow-through | End with what changed later, and who carried it on |
| A disagreement story that sounds like a complaint | Focus on the other person | Focus on evidence, how you raised it, and committing |
| Mentoring story about advice given | Telling, not enabling | What the person did afterwards on their own |

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Staff stories are senior stories with bigger numbers." | They differ in scope and in whose decisions changed. |
| "Admitting failure looks weak." | Amazon asks for failure and growth examples explicitly. |
| "Winning the disagreement is the point." | Respectful challenge and committing after the decision are the point. |

## One-screen cheat sheet

| Type | Tests | Staff adds |
|---|---|---|
| Incident | calm, mitigate first, communicate | changed how incidents run |
| Influence | evidence, agreement | direction across teams without mandate |
| Migration | sequencing, reversibility, finishing | designed the programme; what not to do |
| Cost/reliability | leverage, measurement | org-wide change through others |
| Disagreement | challenge, commit | direction with leaders, trust kept |
| Mentoring | others effective | grew people who grow others |
| Failure | ownership, learning | learning that changed later behaviour |

## Self-check

1. What are StaffEng's four staff archetypes?
2. Name two framings that signal low ownership.
3. What makes a mentoring story strong?

<details markdown="1"><summary>Answers</summary>

1. Tech Lead, Architect, Solver, Right Hand.
2. Passive ownership ("I was assigned"), and noticing problems without driving a solution (also: letting ambiguity
   persist, one-way communication).
3. What the person did afterwards without you, not the advice you gave.

</details>

## Sources

- Tech Interview Handbook: behavioural preparation for senior candidates (pitfalls, problematic framings).
  <https://www.techinterviewhandbook.org/behavioral-interview-senior-candidates/>
- StaffEng: Staff archetypes (Tech Lead, Architect, Solver, Right Hand). <https://staffeng.com/guides/staff-archetypes/>
- Amazon Jobs: Leadership Principles (Have Backbone; Disagree and Commit); SDE II interview prep (succeeded, failed
  and grown). <https://www.amazon.jobs/content/en/our-workplace/leadership-principles>,
  <https://www.amazon.jobs/content/en/how-we-hire/sde-ii-interview-prep>
