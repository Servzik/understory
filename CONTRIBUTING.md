# Contributing

Corrections are the most useful contribution. If something is wrong, out of date or did not work on your computer, please
open an issue.

## What a change needs

- **A source, or a run.** Facts link to a primary source: documentation, a specification, source code or a release note.
  Output shown as real comes from a real run, with the date and versions. Anything else is labelled "(illustrative)".
- **Your own words.** Paraphrase sources. Do not paste documentation, books or other people's interview questions.
- **No confidential questions.** Do not add questions you were asked under a non-disclosure agreement.
- **The chapter template.** New chapters follow `docs/00-start-here/chapter-template.md`.
- **British spelling** in prose. Never change the spelling of commands, flags or field names.

## Check your change

```bash
make venv     # once
make check    # strict build, links and flashcards: what CI runs
```

If you change a lab script, run it twice from a clean state and update its row in `LABS.md` with the date, the versions
and what happened, including failures. A lab may only publish ports on `127.0.0.1`, must remove what it created, and must
never touch containers, clusters or files it did not create.

## Licence

By contributing you agree that your code is published under the MIT licence and your text under Creative Commons
Attribution 4.0, as the README describes.

## Security

Some labs contain deliberately vulnerable images and configurations, because that is what they teach. If you find a
problem that could harm someone who runs a lab as written, such as a script that deletes something it did not create, say
so in the issue title.
