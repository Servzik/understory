# Progress

**Current phase:** Phase 2 pilot complete. **Stopped for feedback** on tone, depth and format, as the
brief requires. Nothing in Phase 3 starts until the reply is "continue" or a list of corrections.

**Next exact step on "continue":** apply any corrections to both pilots, then start Phase 3 with
Part A (Foundations), chapter A10 (IP, CIDR, ARP, routing and NAT) and A11 (TCP in depth), because
Part B already references them; research with parallel subagents, draft, run the networking lab in
Git Bash where possible, review with a fresh sceptical-reviewer subagent, then write interview
entries and flashcards.

## Done

| Phase | Item | Notes |
|---|---|---|
| 0 | Environment check | Windows 11, no admin, no WSL, no Docker. Installed (user scope): Git, kubectl, helm, kind, Go, Terraform, make, Syft, Grype, Cosign, Kyverno CLI, crane, Python venv with MkDocs and Checkov. See `DECISIONS.md` D-004. |
| 1 | Scaffold | MkDocs Material site, Makefile, `tools/tasks.ps1`, link and flashcard checkers, part index generator |
| 1 | `CONTENT_PLAN.md` | 14 parts, about 165 chapters with objectives, must-answer questions, labs and bank targets, P0/P1/P2 |
| 1 | Tracking files | `DECISIONS.md`, `VERSIONS.md`, `VERIFY.md`, `LABS.md` |
| 2 | Pilot (a): Part B, The Life of a Request | 10 pages, lab (untested), 14 bank entries + 6 in chapter, 6 troubleshooting scenarios, 40 flashcards, cheat sheet |
| 2 | Pilot (b): F8 Signed-image admission | Chapter, lab (static part **tested** end to end; cluster part untested), CI workflow, 12 bank entries + 6 in chapter, 37 flashcards, cheat sheet |
| 2 | `MOCK_INTERVIEW.md` | Five prompt types; answer keys exist for the pilot topics only |
| 2 | Build | `mkdocs build --strict` passes; link check clean (47 files) |

## Counts so far

| | Done | Target |
|---|---|---|
| Chapters written | 11 pages (Part B: 10, F8: 1) | about 165 |
| Interview entries (full format) | 38 | 600+ |
| Troubleshooting scenarios | 6 | 40 |
| Flashcards | 77 | about 1,500 |
| Labs tested / written | 1 partial tested / 2 written | 18 |

## In progress

Nothing. Waiting for pilot feedback.

## Known weak spots in the pilots (read critically)

- Part B lab and the F8 cluster lab are **untested**: no Docker on the authoring machine.
- Expected admission-denial text in the F8 cluster lab is illustrative (`VERIFY.md` V-013).
- Part B uses a few kernel defaults from documentation rather than measurement (`VERIFY.md` V-003, V-005).
- The F8 chapter is long (about 55 minutes). Splitting it into F1 to F7 sub-chapters is planned in
  Phase 3, with F8 kept as the end-to-end walkthrough.
