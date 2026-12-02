# M2 Story bank template

**Reading time:** 15 minutes, plus a few hours to fill it in · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [M1](01-answer-structure.md) (answer structure).

!!! warning "Templates only: nothing here is a story"
    The tables and cards below are empty forms. Fill them only with things that happened to you, checked against
    your own records: tickets, postmortems, design documents, performance reviews, commit history. If you have no
    story for a row, leave it empty and say so in the interview, or use a smaller true example. Do not invent or
    borrow experience.

**Progress**

- [ ] I listed 8-12 candidate situations from my own work
- [ ] I picked 5 core stories and wrote each as a card
- [ ] I mapped every story to the target company's values and to the question types in [M3](03-senior-staff-story-types.md)
- [ ] Every number on every card has a source I could show

## Why this exists

The Tech Interview Handbook's advice is that drilling individual questions is not the best preparation. Instead,
collect three to five projects with high impact, complexity and personal involvement, and build each into a story
that can answer many questions. One migration story can answer "ambiguity", "conflict", "a hard technical decision"
and "a failure", depending on which part you lead with. A story bank is that collection, written down, sourced, and
mapped to the questions you will be asked.

## Mental model

```text
 inventory      8-12 real situations, one line each, from your records
 core stories   the best 5: high impact, complexity, your involvement (TIH's criteria)
 cards          each in the M1 skeleton, with sources for every fact
 map            stories x company values x question types: every common question has at least one story
 practise       aloud, timed, with follow-ups
```

## How it actually works

### Step 1: inventory (template)

Go through your last two to four years: projects, incidents, launches, migrations, reviews, disagreements, things
that failed. One line each.

| # | When | Situation (one line) | Your role | Source you can check | Candidate for |
|---|---|---|---|---|---|
| 1 | [year, quarter] | [what happened] | [what you did, in a phrase] | [ticket, doc, review] | [question types] |
| 2 | | | | | |
| ... | | | | | |
| 12 | | | | | |

Where to look (practice): performance reviews and self-reviews, postmortems you wrote or led, design documents,
your largest pull requests, incident timelines, on-call handovers, messages where someone thanked or challenged you.

### Step 2: pick the core five (template)

Score each line from 1 to 3 on impact, complexity and how much of it was yours. Keep the five highest, and make sure
the five between them include at least one failure, one disagreement and one piece of work that influenced people
beyond your own team.

| Story | Impact (1-3) | Complexity (1-3) | Mine (1-3) | Failure? | Conflict? | Cross-team? |
|---|---|---|---|---|---|---|
| [short name] | | | | | | |

### Step 3: one card per story (template)

```text
 Title          [short name you will recognise under pressure]
 One-line pitch [the situation and outcome in one sentence]
 Context        [where, what system, scale (sourced), why it mattered]
 My goal        [what I owned or took on]
 Decision       [what I did; options I rejected; why]
 Trade-off      [what it cost or risked; how I managed it]
 Result         [what changed; number and its source; what was not solved]
 Learning       [what I'd change; what I now do by default]
 People         [who disagreed; how it resolved; who I helped]
 Facts to check [each number and date, with where it comes from]
 Leads with     [which part to open with for which question type]
```

### Step 4: map to values and questions (template)

Get the company's published values (Amazon publishes its Leadership Principles; many companies publish values or
engineering principles). Fill a grid:

| Question type ([M3](03-senior-staff-story-types.md)) | Company value it maps to | Story | Part to lead with |
|---|---|---|---|
| Incident leadership | [value] | [story] | [decision under pressure] |
| Influence without authority | | | |
| Migration or large change | | | |
| Cost or reliability win | | | |
| Disagreement | | | |
| Mentoring | | | |
| Failure | | | |
| Ambiguity | | | |

Every row should have a story. A story may fill several rows if it leads with a different part each time.

### Step 5: practise (practice)

Tell each card aloud, timed, then answer three follow-ups per card ([M1](01-answer-structure.md)). Ask someone to
interrupt you. The Tech Interview Handbook recommends noting bullet points and practising them aloud rather than
memorising scripts, so the answers come out naturally.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Blank under pressure | No bank; improvising | Five cards, practised aloud |
| Same story for every question, told the same way | No mapping | Lead with the part the question asks about |
| A number you cannot defend | Not sourced | Remove it or replace with an observation |
| No failure story | Avoiding it | A real, small failure with honest learning beats none |
| Stories from long ago only | Recent work not reviewed | Inventory the last two years first |

## Common misconceptions

| Misconception | Reality |
|---|---|
| "I need a different story for every question." | Three to five well-built stories cover most questions (TIH). |
| "Small stories are worthless." | A small true story told well beats a large vague one. |
| "Polishing a story means improving the facts." | Polish the structure; never the facts. |

## One-screen cheat sheet

| | |
|---|---|
| Inventory | 8-12 situations, each with a checkable source |
| Core five | impact x complexity x yours; include failure, conflict, cross-team |
| Card | title, pitch, context, goal, decision, trade-off, result, learning, people, facts to check |
| Map | question types x company values x story x part to lead with |

## Self-check

1. Where do you look for stories you have forgotten?
2. What three kinds of story must the core five include?
3. What goes in "facts to check"?

<details markdown="1"><summary>Answers</summary>

1. Reviews and self-reviews, postmortems, design documents, large pull requests, incident timelines, handovers.
2. A failure, a disagreement, and work that influenced people beyond your team.
3. Every number and date in the story, with the record it comes from.

</details>

## Sources

- Tech Interview Handbook: behavioural interview preparation (organise key stories: 3-5 projects with high impact,
  complexity and involvement; practise bullet points aloud). <https://www.techinterviewhandbook.org/behavioral-interview/>
- Amazon Jobs: Leadership Principles. <https://www.amazon.jobs/content/en/our-workplace/leadership-principles>
