# M4 Resume positioning for a job switch

**Reading time:** 15 minutes · **Priority:** P0 · **Last verified:** 2026-12-02
**Prerequisites:** [M2](02-story-bank-template.md) (your story bank is the raw material).

!!! warning "Templates only"
    The formats here are shapes for your own achievements. Write only what you did and can show; a resume line
    becomes an interview question, and every claim on it will be probed.

**Progress**

- [ ] Every bullet on my resume is an achievement with an outcome, not a duty
- [ ] Every number on it has a source I could explain in an interview
- [ ] The top third of the first page matches the role I am applying for
- [ ] Each bullet maps to a story in my bank

## Why this exists

A resume gets a few seconds from a recruiter and then becomes the interviewers' question list. For a switch, from
operations to SRE, from DevOps to platform, from one industry to another, the resume has to translate your work into
the vocabulary of the new role without inflating it. The Tech Interview Handbook's resume guide recommends bullets
that state an accomplishment, the action, and a quantified outcome.

## Mental model

```text
 bullet       [accomplishment] : [action] that resulted in [quantifiable outcome]   (TIH's format)
 positioning  the role's vocabulary for work you really did: e.g. "on-call" -> "incident response with SLOs"
              only if you really used SLOs
 evidence     every bullet -> a story card (M2) -> a source
 order        most relevant first; the top third of page one decides whether the rest is read (practice)
```

## How it actually works

### Bullets that show outcomes (template)

```text
 duty (weak)     "Responsible for Kubernetes clusters."
 outcome shape   "[Achieved what] by [what you did], [measured result with its source]."
 filled from     your M2 card: Decision -> action; Result -> outcome; Facts to check -> the number's source
```

If a result has no number, state the observable change ("removed the weekly manual failover") rather than inventing
a percentage.

### Translating for the new role (practice)

List the target role's core skills from several real job postings. For each, find a true story in your bank that
shows it, and use the role's words for that work. Where you have a gap, do not paper over it. Build evidence, for
example this handbook's labs (each LABS.md row says what was actually run) or a project you can show, and describe it
as what it is: a lab, a side project, a course.

### Structure (practice)

- A two-line summary that names the target role and your strongest relevant evidence.
- Experience in reverse order, with the most relevant bullets first in each role.
- Skills grouped by area, only those you could be interviewed on.
- One to two pages; anything older or irrelevant compressed.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Interviewers ask about a line you cannot discuss | Inflated or vague claim | Only what you did; tie each line to a story |
| Recruiter screens out for the new role | Old role's vocabulary | Translate true work into the target role's terms |
| Long list of tools | Skills listed without evidence | Keep tools you could be interviewed on, shown in bullets |
| Numbers you cannot source | Estimated or remembered | Remove, or describe the change instead |

## Common misconceptions

| Misconception | Reality |
|---|---|
| "More keywords, more interviews." | Keywords you cannot defend become failed interview questions. |
| "Side projects don't count." | Labelled honestly, they show skills a current job does not. |
| "A bigger number reads better." | Only a number you can source survives the interview. |

## One-screen cheat sheet

| | |
|---|---|
| Bullet | accomplishment : action -> quantified outcome (sourced) |
| Switch | target role's words for true work; gaps filled with real, labelled evidence |
| Check | every line -> a story card -> a source |

## Self-check

1. What turns a duty into an achievement bullet?
2. How do you show a skill your current job does not use?
3. What do you do with a number you cannot source?

<details markdown="1"><summary>Answers</summary>

1. An action and its outcome, measured or observed, in place of a responsibility.
2. Build real evidence (a lab, a project) and describe it as exactly that.
3. Remove it, or describe the observable change instead.

</details>

## Sources

- Tech Interview Handbook: writing your software engineer resume (achievement format with quantified outcomes).
  <https://www.techinterviewhandbook.org/resume/>
