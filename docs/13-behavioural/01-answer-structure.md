# M1 Answer structure: STAR and what improves on it

**Reading time:** 20 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** none. Part M's companion pages: [M2](02-story-bank-template.md) (story bank),
[M3](03-senior-staff-story-types.md) (story types).

!!! warning "Templates only"
    This handbook does not invent experience. Every structure and example here is a shape to fill with your own,
    true stories. Placeholders in square brackets are for you to replace; no example is a model answer to memorise.

**Progress**

- [ ] I can tell a story in context, decision, trade-off, result and learning, in about two minutes
- [ ] I know what the interviewer is trying to score, and put that signal early
- [ ] I can answer the follow-ups ("what else did you consider?", "what would you do differently?")
- [ ] I recorded myself telling two stories and cut each to under three minutes

## Why this exists

Behavioural interviews ask about the past because, in Amazon's words on its SDE II preparation page, past behaviour is
an indicator of future success. That page says each interviewer typically asks two or three such questions, wants the
"what", the "how" and the "why" of your decisions, and advises using the STAR method and including metrics or data
where applicable. Most engineers have the experience and lose the signal in the telling. They give too much context,
describe what the team did rather than what they did, skip why they chose one option over another, or end without a
result. A structure fixes most of that.

## Mental model

```text
 STAR            Situation (brief context) -> Task (what you had to achieve) -> Action (what YOU did, and why)
                 -> Result (outcome, with numbers if you have them)
 STAR + R        add Reflection: what you learned, what you would do differently (Tech Interview Handbook
                 suggests this as a signal of seniority and growth)
 this handbook   Context -> Decision -> Trade-off -> Result -> Learning: the same skeleton, with the decision and the
                 options you rejected made explicit, because that is where senior signal lives
 time            about 2 minutes for the first telling; the interviewer's follow-ups take the rest
```

## How it actually works

### What the interviewer is scoring (documentation, practice)

Companies score behavioural answers against their own values. Amazon names its Leadership Principles and says the
behavioural questions are built on them. The Tech Interview Handbook, from a former Meta engineering manager, lists
values commonly assessed:

- motivation;
- being proactive;
- working in unstructured situations;
- perseverance;
- conflict resolution;
- empathy;
- growth;
- communication.

It also says interviewers judge seniority by whether the scope of a story fits a junior, senior or staff engineer.
So each answer carries two signals: the value (for example, ownership) and the level (the scope you handled). Find out
the company's values before the interview and map your stories to them ([M2](02-story-bank-template.md)).

### The skeleton, with what each part must contain

```text
 Context (15-20 s)     where, what system or team, what was at stake; one number for scale if you have it
 Task / goal (10 s)    what you were responsible for, or what you chose to take on
 Decision (60 s)       what you did, in first person; the options you considered; why you chose this one
 Trade-off (15 s)      what it cost or risked, and how you managed that
 Result (15 s)         what changed, measured if you can; and what did not work
 Learning (10 s)       what you would do differently, or what you now do by default
```

The Tech Interview Handbook says the Action part matters most, because the actions are the repeatable behaviours the
interview is named after. Its guidance for senior candidates adds that you should show the reasoning behind your
actions, not only list them, or you sound like an executor rather than someone who decides.

### A filled-in shape (template, not a story)

> **Context.** At [company], I worked on [system], which [what it does] for [scale]. [What went wrong or what was
> needed, in one sentence.]
> **Task.** I was [role]; I took on [the specific goal].
> **Decision.** I considered [option A] and [option B]. I chose [B] because [reason tied to a constraint]. I
> [first concrete action], then [second], and I [how you brought others along].
> **Trade-off.** It meant [cost or risk]; I handled that by [mitigation].
> **Result.** [What changed, with a number you can defend], and [what was still not solved].
> **Learning.** Next time I would [specific change]; since then I [habit it created].

Every bracket must be true and checkable by you, for example against a postmortem, a ticket, a dashboard or your own
notes. If you do not have a number, say what you observed instead. Do not estimate one into existence.

### First person, and the "we" problem (practice)

Interviewers hire you, not your team. Say "I" for what you did and "we" for what the team did, and keep the two
apart. The Tech Interview Handbook's senior page lists passive framings as red flags, for example being assigned a
ticket rather than taking initiative, and gives the opposite pattern: take the decision and drive through ambiguity.

### Follow-ups you should expect (practice)

- "What else did you consider?" Name the rejected options and why.
- "What would you do differently?" One concrete change, without blaming others.
- "How did you measure that?" The source of your number.
- "What did your manager or the other team think?" The disagreement and how it resolved.
- "What was the hardest part?" Usually people or ambiguity, not the technology.

### Length and the interviewer's lead (practice)

Aim for about two minutes, then stop and let the interviewer steer. The Tech Interview Handbook's senior guidance
warns against verbosity and advises preparing stories in modules, so you can expand the part the interviewer probes.

## Hands-on

1. Pick two real situations from the last two years (use [M2](02-story-bank-template.md)'s inventory).
2. Write each in the six-part skeleton, one line per part, from your own records.
3. Record yourself telling each aloud. Time it.
4. Score it: was the decision explicit? Were rejected options named? Is every number one you can source? Did "I" and
   "we" stay apart?
5. Cut to under three minutes and record again.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Two minutes of context, rushed ending | No structure | Context in 20 seconds; start the decision by 30 |
| "We decided..." throughout | Team story, not yours | Separate your actions; say "I" for them |
| No result, or "it went well" | Result not prepared | A measured or observed outcome, and what did not work |
| Interviewer asks "why?" repeatedly | Actions without reasoning | Options considered and the reason for the choice |
| A number the interviewer doubts | Estimated, not sourced | Use only numbers you can back; otherwise describe |
| Story about blame | Reflection aimed at others | Own your part; what you would change |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Strict STAR | Easy to follow | Can hide the decision and the trade-off |
| Context-decision-trade-off-result-learning | Puts the senior signal first | Needs practice to keep short |
| Memorised script | Fluent | Sounds rehearsed; breaks on follow-ups |
| Bullet notes, practised aloud | Natural, adaptable | Takes several practice runs |

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Behavioural rounds are soft and unprepared for." | They are scored against stated values and level; Amazon publishes its principles. |
| "More detail shows more experience." | Detail without a decision is noise; keep context short. |
| "I should have a perfect story." | Failure stories with honest learning are asked for directly. |
| "An invented or embellished number helps." | Interviewers probe numbers; use only what you can source. |

## Interview section

### Say it out loud (about 60 seconds)

> I answer behavioural questions in five beats: context in a sentence or two, the goal I owned, the decision I made
> with the options I rejected and why, what it cost and how I handled that, and the result with a number I can back.
> Then I say what I would do differently. I keep "I" for my actions and "we" for the team's, and I stop after about two
> minutes so the interviewer can dig where they want.

### Practice prompts (structure, not answers)

1. "Tell me about a time you made a decision with incomplete information." Signal: judgement and bias for action.
   Lead with the decision deadline and what you did not know.
2. "Tell me about a mistake you made." Signal: ownership and learning. Lead with your part, not the circumstances.
3. "Tell me about your most impactful project." Signal: scope. Lead with the problem's size and your role.

## One-screen cheat sheet

| | |
|---|---|
| Skeleton | context (20 s) -> goal -> decision + options rejected (60 s) -> trade-off -> result -> learning |
| Signals | the company's values + your level (scope) |
| Rules | "I" for your actions; numbers you can source; stop at ~2 min |
| Follow-ups | alternatives, what you'd change, how measured, disagreement, hardest part |

## Self-check

1. What two signals does every behavioural answer carry?
2. Which part of the answer carries the most signal, and why?
3. What do you say when you have no number for the result?
4. What is the "we" problem?

<details markdown="1"><summary>Answers</summary>

1. A value (for example ownership) and a level (the scope of the situation).
2. The actions and the decision behind them: they are the repeatable behaviour being hired.
3. What you observed, stated as an observation; never an estimate presented as a measurement.
4. Describing the team's work so the interviewer cannot tell what you did.

</details>

## Sources

- Amazon Jobs: SDE II interview prep (behavioural interview, Leadership Principles, STAR, metrics where applicable).
  <https://www.amazon.jobs/content/en/how-we-hire/sde-ii-interview-prep>
- Amazon Jobs: Leadership Principles. <https://www.amazon.jobs/content/en/our-workplace/leadership-principles>
- Tech Interview Handbook: behavioural interview preparation (STAR and STAR(R), key stories); behavioural interview
  rubrics (values assessed, seniority by scope); behavioural preparation for senior candidates (framings, verbosity,
  modular stories). <https://www.techinterviewhandbook.org/behavioral-interview/>,
  <https://www.techinterviewhandbook.org/behavioral-interview-rubrics/>,
  <https://www.techinterviewhandbook.org/behavioral-interview-senior-candidates/>
