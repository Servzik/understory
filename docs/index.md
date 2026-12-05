![Understory logo: a forest canopy, a sprout beneath it and roots that form a small network](assets/understory.svg){ width="110" align=right }

# Understory

**A field guide to infrastructure interviews**, for senior and staff DevOps, SRE, platform, network and
AI-infrastructure roles.

In a forest, the understory is the layer of growth between the canopy and the forest floor, mostly out of sight from
above. Infrastructure is the understory of software: rarely seen by its users, and relied on by everything they do.

It is a handbook, lab set and interview bank, built to make you understand systems well enough to answer questions
you have never seen, not to recite answers.

<div id="grove-resume"></div>

## What is here

| Area | Where | What you get |
|---|---|---|
| Chapters | Parts A to N in the left navigation | Each concept explained as: why it exists, how it works inside, how it breaks, when not to use it |
| Labs | [Labs](labs/index.md) and the `labs/` folder | Reproducible exercises on a laptop, each with "break it" faults to diagnose |
| Interview bank | [Interview bank](interview-bank/index.md) | Questions with what is being tested, a spoken answer, a deep answer, follow-ups, weak vs strong answers |
| Flashcards | `flashcards/` | One Anki-importable CSV per part |
| Cheat sheets | `cheatsheets/` | One printable night-before sheet per part |
| Mock interviews | `MOCK_INTERVIEW.md` | Prompts to have Claude interview you using the handbook as the answer key |

## Where to start

1. Read [How to study with this handbook](00-start-here/how-to-use.md). It takes five minutes.
2. Read the flagship chapter, [The Life of a Request](02-life-of-a-request/index.md). Most senior
   infrastructure interviews are some slice of that path.
3. Follow the order in `CONTENT_PLAN.md`: P0 chapters first, then P1, then P2.

## What is finished

The handbook is being built in phases. Finished so far:

- [Part B: The Life of a Request](02-life-of-a-request/index.md) (pilot chapter)
- [F8: Signed-image admission end to end](06-devsecops-supply-chain/08-signed-image-admission.md) (pilot chapter)

Also finished for those two topics: their [interview-bank](interview-bank/index.md) entries,
[labs](labs/index.md), flashcards and cheat sheets. Everything else is outlined in `CONTENT_PLAN.md`
and tracked in `PROGRESS.md`.

## How far to trust it

- Version-sensitive facts were checked against primary sources on the date shown at the top of each
  chapter, and the versions are listed in `VERSIONS.md`.
- Commands and output are real where the page says they were run. Output taken from documentation is
  labelled "(illustrative)".
- `LABS.md` says which labs were actually executed and which are untested.
- `VERIFY.md` lists claims that could not be confirmed. Read those sceptically.
