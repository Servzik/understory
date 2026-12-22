<p align="center">
  <a href="https://servzik.github.io/understory/"><img src=".github/assets/banner.svg" alt="Understory: a free field guide to infrastructure interviews" width="100%"></a>
</p>

<p align="center">
  <a href="https://github.com/Servzik/understory/actions/workflows/deploy.yml"><img src="https://github.com/Servzik/understory/actions/workflows/deploy.yml/badge.svg?branch=main" alt="Deploy status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/code-MIT-4f6f5c" alt="Code licence: MIT"></a>
  <a href="LICENSE-CONTENT"><img src="https://img.shields.io/badge/text-CC%20BY%204.0-4f6f5c" alt="Text licence: CC BY 4.0"></a>
  <a href="CONTRIBUTING.md"><img src="https://img.shields.io/badge/corrections-welcome-a8743c" alt="Corrections are welcome"></a>
</p>

<h3 align="center"><a href="https://servzik.github.io/understory/">Read it online: servzik.github.io/understory</a></h3>

<p align="center">No account, no advertising and no tracking. Your progress stays in your browser.</p>

Understory prepares you for senior and staff DevOps, SRE, platform, network and AI-infrastructure interviews. It goes from
first principles to production failure modes, so that you can answer questions you have never seen, not recite answers.

In a forest, the understory is the layer of growth between the canopy and the forest floor, mostly out of sight from
above. Infrastructure is the understory of software: rarely seen by its users, and relied on by everything they do.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/assets/site-dark.png">
  <img src=".github/assets/site-light.png" alt="The first page of Part B, The Life of a Request: a progress checklist, then why the topic matters, with the chapter list on the left">
</picture>

## What you get

| Section | What it is |
|---|---|
| **[Chapters](https://servzik.github.io/understory/)** | Fourteen parts. Each topic: why it exists, how it works inside, how it breaks, and when not to use it |
| **[Labs](https://servzik.github.io/understory/labs/)** | Exercises in containers on your own computer, with faults to inject and diagnose |
| **[Interview bank](https://servzik.github.io/understory/interview-bank/)** | Over 1,000 questions: a spoken answer, a deep answer, follow-ups, and weak against strong answers |
| **[Flashcards](https://servzik.github.io/understory/flashcards/)** | 2,324 cards for Anki, one file per part |
| **[Cheat sheets](https://servzik.github.io/understory/cheatsheets/)** | One sheet per part, for the night before |
| **[Mock interviews](https://servzik.github.io/understory/mock-interview-prompts/)** | Prompts that make an AI assistant interview you, with the handbook as the answer key |

## What it covers

| Part | Topics |
|---|---|
| **A** [Foundations](https://servzik.github.io/understory/01-foundations/) | Linux, networking, queueing and distributed systems |
| **B** [The Life of a Request](https://servzik.github.io/understory/02-life-of-a-request/) | One request from the browser to a pod and back, hop by hop. **Start here** |
| **C** [Containers and Kubernetes](https://servzik.github.io/understory/03-kubernetes/) | From a container image to running and upgrading clusters |
| **D** [Cloud](https://servzik.github.io/understory/04-cloud/) | AWS in depth, with the GCP and Azure equivalents |
| **E** [IaC, CI/CD and GitOps](https://servzik.github.io/understory/05-iac-cicd-gitops/) | Terraform, pipelines, safe releases and database migrations |
| **F** [Supply chain security](https://servzik.github.io/understory/06-devsecops-supply-chain/) | Securing the path from a commit to a running image |
| **G** [Observability and SRE](https://servzik.github.io/understory/07-observability-sre/) | SLOs, metrics, logs, traces, incidents, capacity and recovery |
| **H** [AI and GPU infrastructure](https://servzik.github.io/understory/08-ai-gpu-infra/) | GPUs, scheduling, distributed training and serving models |
| **I** [Network engineering](https://servzik.github.io/understory/09-network-engineering/) | Data-centre routing, fabrics, overlays and automation |
| **J** [Platform engineering](https://servzik.github.io/understory/10-platform-engineering/) | Building an internal platform that teams choose to use |
| **K** [System design](https://servzik.github.io/understory/11-system-design/) | A method, a scoring rubric and worked designs |
| **L** [Coding rounds](https://servzik.github.io/understory/12-coding-rounds/) | Coding and scripting problems with tested solutions |
| **M** [Behavioural](https://servzik.github.io/understory/13-behavioural/) | Templates to fill with your own experience |
| **N** [Interview operations](https://servzik.github.io/understory/14-interview-ops/) | How loops work, study plans, and a gap checklist |

## Run the labs

<p>
  <img src="https://img.shields.io/badge/Linux-22362b?logo=linux&logoColor=white" alt="Linux">
  <img src="https://img.shields.io/badge/Docker-22362b?logo=docker&logoColor=white" alt="Docker">
  <img src="https://img.shields.io/badge/containerd-22362b?logo=containerd&logoColor=white" alt="containerd">
  <img src="https://img.shields.io/badge/Kubernetes-22362b?logo=kubernetes&logoColor=white" alt="Kubernetes">
  <img src="https://img.shields.io/badge/Helm-22362b?logo=helm&logoColor=white" alt="Helm">
  <img src="https://img.shields.io/badge/Cilium-22362b?logo=cilium&logoColor=white" alt="Cilium">
  <img src="https://img.shields.io/badge/Terraform-22362b?logo=terraform&logoColor=white" alt="Terraform">
  <img src="https://img.shields.io/badge/Argo%20CD-22362b?logo=argo&logoColor=white" alt="Argo CD">
  <img src="https://img.shields.io/badge/Prometheus-22362b?logo=prometheus&logoColor=white" alt="Prometheus">
  <img src="https://img.shields.io/badge/Grafana-22362b?logo=grafana&logoColor=white" alt="Grafana">
  <img src="https://img.shields.io/badge/OpenTelemetry-22362b?logo=opentelemetry&logoColor=white" alt="OpenTelemetry">
  <img src="https://img.shields.io/badge/PostgreSQL-22362b?logo=postgresql&logoColor=white" alt="PostgreSQL">
  <img src="https://img.shields.io/badge/NVIDIA-22362b?logo=nvidia&logoColor=white" alt="NVIDIA">
  <img src="https://img.shields.io/badge/PyTorch-22362b?logo=pytorch&logoColor=white" alt="PyTorch">
  <img src="https://img.shields.io/badge/Go-22362b?logo=go&logoColor=white" alt="Go">
  <img src="https://img.shields.io/badge/Python-22362b?logo=python&logoColor=white" alt="Python">
  <img src="https://img.shields.io/badge/Bash-22362b?logo=gnubash&logoColor=white" alt="Bash">
</p>

The labs run in containers on your own computer. They cost nothing, and none needs a cloud account. A few need an NVIDIA
GPU.

```bash
git clone https://github.com/Servzik/understory.git
cd understory
bash tools/doctor.sh                        # what is installed, and which labs you are ready for
bash labs/01-linux-internals/run-a1.sh      # a first lab; needs only Docker
```

[The setup guide](docs/00-start-here/setup.md) covers Windows, Linux and macOS, and what to do when something fails.
[Lab status](LABS.md) says which labs were run, when and on what. macOS and ARM computers are untested.

> [!WARNING]
> Some labs start privileged containers or run deliberately insecure configurations to show what goes wrong. Use a
> computer you are free to experiment on, never a production host.

## Read it offline

In the cloned folder, with Python 3.10 or later:

```bash
make venv     # once: creates .venv and installs MkDocs
make serve    # then open http://127.0.0.1:8000
```

<details>
<summary>On Windows without <code>make</code></summary>

```powershell
py -3 -m venv .venv
.venv\Scripts\python -m pip install -r requirements.txt
.venv\Scripts\python -m mkdocs serve
```

</details>

## How far to trust it

It was written with an AI assistant, Claude, and checked against primary sources and by running the labs. It can still be
wrong.

- Output shown as real came from a real run on the stated date. Output from documentation is labelled "(illustrative)".
- A lab is only marked as tested in [`LABS.md`](LABS.md) if it was run.
- Version-sensitive facts carry a "Last verified" date and a source.
- Claims that could not be confirmed are listed in [`VERIFY.md`](VERIFY.md).
- The behavioural part has templates only. No experience is invented for you.

## Contributing

Found a mistake, or a lab that fails on your computer? [Open an issue](https://github.com/Servzik/understory/issues/new/choose),
or read [CONTRIBUTING.md](CONTRIBUTING.md) to fix it yourself.

<details>
<summary>What is in this repository</summary>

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

</details>

## Licence

- **Code**, meaning everything in `labs/` and `tools/` except their Markdown files, and the code samples in the
  handbook: [MIT](LICENSE).
- **Text**, meaning the handbook, the lab instructions, the interview bank, the flashcards and the cheat sheets:
  [Creative Commons Attribution 4.0](LICENSE-CONTENT). Share and adapt it, also commercially, as long as you credit
  Understory and link to this repository.
- A file that carries its own notice, such as `labs/06-kubernetes-networking/c13-nodelocaldns.yaml` from the Kubernetes
  project, stays under that notice.

Product names and logos belong to their owners. Understory is not affiliated with any company or project named here.
