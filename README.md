# Understory

**A field guide to infrastructure interviews**, for senior and staff DevOps, SRE, platform, network and
AI-infrastructure roles.

In a forest, the understory is the layer of growth between the canopy and the forest floor, mostly out of sight from
above. Infrastructure is the understory of software: rarely seen by its users, and relied on by everything they do.

A study system for senior and staff-level infrastructure interviews: chapters that go from first
principles to production failure modes, runnable labs, an interview bank, flashcards and cheat sheets.

## Quick start

```bash
make venv     # once: create .venv and install MkDocs
make serve    # browse at http://127.0.0.1:8000
make build    # strict build: any broken link fails
make check    # build + link check + flashcard validation
```

No `make` on Windows? Use the PowerShell equivalents:

```powershell
powershell -File tools\tasks.ps1 venv
powershell -File tools\tasks.ps1 serve
```

Everything is plain Markdown under `docs/`, so you can also read it in any editor.

## Layout

| Path | What it is |
|---|---|
| `docs/` | The handbook. One folder per part, plus `interview-bank/`, `labs/` pages and `glossary.md` |
| `labs/` | One folder per lab: scripts, manifests and a README with the steps |
| `flashcards/` | Anki CSVs, one per part (import with comma separator, three fields: front, back, tags) |
| `cheatsheets/` | One printable night-before sheet per part |
| `tools/` | Link checker, flashcard validator, index generator, Windows task runner |
| `CONTENT_PLAN.md` | Full table of contents, objectives and priorities |
| `PROGRESS.md` | What is done, what is in progress, and the exact next step |
| `DECISIONS.md` | Choices made while building, with reasons |
| `VERSIONS.md` | Tool versions documented and the status of fast-moving features |
| `VERIFY.md` | Claims that could not be confirmed |
| `LABS.md` | Which labs were actually run, when, and with which versions |
| `MOCK_INTERVIEW.md` | Prompts for having Claude interview you from the handbook |

## How to study

Read `docs/00-start-here/how-to-use.md`. In short: draw the mental model from memory, do the lab
including the "break it" exercises, say the 60-second answer aloud, then pass the self-check without
looking.

## Honesty rules this repo follows

- Output shown as real was produced by a real run on the stated date. Output from documentation is
  labelled "(illustrative)".
- A lab is only marked as working in `LABS.md` if it was run.
- Version-sensitive facts carry a "Last verified" date and a source.
- Story templates in the behavioural part are templates. No experience is invented for you.
