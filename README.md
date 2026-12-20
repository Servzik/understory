# Understory

**A free field guide to infrastructure interviews**, for senior and staff DevOps, SRE, platform, network and
AI-infrastructure roles.

In a forest, the understory is the layer of growth between the canopy and the forest floor, mostly out of sight from
above. Infrastructure is the understory of software: rarely seen by its users, and relied on by everything they do.

Chapters go from first principles to production failure modes. Around them are labs that run on your own computer, an
interview bank of over 1,000 questions, 2,324 flashcards and a cheat sheet for every part.

## Read it

**<https://servzik.github.io/understory/>**

No account, no advertising and no tracking. Your
progress stays in your browser.

To read it offline:

```bash
git clone https://github.com/Servzik/understory.git
cd understory
make venv     # once: creates .venv and installs MkDocs
make serve    # then open http://127.0.0.1:8000
```

On Windows without `make`, after the same `git clone` and `cd`:

```powershell
py -3 -m venv .venv
.venv\Scripts\python -m pip install -r requirements.txt
.venv\Scripts\python -m mkdocs serve
```

## Run the labs

The labs run in containers on your own computer. None needs a cloud account.

```bash
bash tools/doctor.sh                        # what is installed, and which labs you are ready for
bash labs/01-linux-internals/run-a1.sh      # a first lab; needs only Docker
```

[The setup guide](docs/00-start-here/setup.md) covers Windows, Linux and macOS, and what to do when something fails.

Some labs start privileged containers or run deliberately insecure configurations to show what goes wrong. Use a computer
you are free to experiment on, never a production host.

## What is in this repository

| Path | What it is |
|---|---|
| `docs/` | The handbook: one folder per part, plus the interview bank |
| `labs/` | One folder per lab: scripts, manifests and a README with the steps |
| `flashcards/` | CSV files for Anki, one per part |
| `cheatsheets/` | One sheet per part for the night before |
| `MOCK_INTERVIEW.md` | Prompts that make an AI assistant interview you |
| `LABS.md` | Which labs were run, when, and with which versions |
| `VERSIONS.md` | Tool versions, and the status of fast-moving features |
| `VERIFY.md` | Claims that could not be confirmed |
| `DECISIONS.md` | Choices made while building this, with reasons |
| `tools/` | The computer check, link checker, flashcard checker and site hook |
| `maintainers/` | The original content plan and build log |

## How far to trust it

It was written with an AI assistant, Claude, and checked against primary sources and by running the labs. It can still be
wrong.

- Output shown as real came from a real run on the stated date. Output from documentation is labelled "(illustrative)".
- A lab is only marked as tested in `LABS.md` if it was run.
- Version-sensitive facts carry a "Last verified" date and a source.
- The behavioural part has templates only. No experience is invented for you.

Found a mistake? [CONTRIBUTING.md](CONTRIBUTING.md) says how to report or fix it.

## Licence

- **Code**, meaning everything in `labs/` and `tools/` except their Markdown files, and the code samples in the
  handbook: [MIT](LICENSE).
- **Text**, meaning the handbook, the lab instructions, the interview bank, the flashcards and the cheat sheets:
  [Creative Commons Attribution 4.0](LICENSE-CONTENT). Share and adapt it, also commercially, as long as you credit
  Understory and link to this repository.
- A file that carries its own notice, such as `labs/06-kubernetes-networking/c13-nodelocaldns.yaml` from the Kubernetes
  project, stays under that notice.
