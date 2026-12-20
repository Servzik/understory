# Decisions

Choices made while building the handbook, with the reason, so they can be challenged or reversed.

## D-002 Site generator: MkDocs + Material, pinned
MkDocs 1.6.1 with mkdocs-material 9.8.1, pinned in `requirements.txt`. It is what the brief asked for,
needs no custom JavaScript, and the content stays plain Markdown. If Material stops receiving updates,
the content is portable to any other Markdown site generator because no Material-only syntax is used
apart from admonitions and Mermaid fences.

Update 2026-11-17: mkdocs-material 9.8.1 prints a notice that Material for MkDocs reaches end of
life on 5 May 2027 (critical fixes until then) and names Zensical, from the same team, as its
successor with an MkDocs compatibility mode. Nothing changes now; before May 2027, try the handbook
under Zensical with the existing `mkdocs.yml` and switch if it builds cleanly. Because the content is
plain Markdown, the switch should not touch chapter files.

Snippet includes use `base_path: [!relative $config_dir]` so the site builds and serves from any
working directory (the first version resolved includes against the current directory and failed when
started elsewhere).

Mermaid diagrams are rendered in the browser by the theme, which loads `mermaid.js` from a CDN.
Offline, diagrams show as code blocks; the text around every diagram is written so the page still makes sense.

## D-003 Collapsible answers use `<details markdown="1">`
Self-check answers and interview answers sit in `<details markdown="1"><summary>...</summary>` blocks.
The `markdown="1"` attribute makes Python-Markdown render the Markdown inside; GitHub and editors ignore
the attribute and render the block normally. This keeps one source readable in both places.

## D-004 The authoring machine could not run containers at first
Phase 0 found: Windows 11 Home, no administrator rights in the session, WSL not installed, Docker not installed.
Docker Desktop was installed on 2026-11-17, so this entry now only explains the early lab entries.

Consequences:

- Every lab that needs a cluster is written carefully and marked **untested** in `LABS.md`.
- Everything that can be run without a container runtime **is** run, and its real output is captured:
  Checkov, the Kyverno CLI (`kyverno apply`, `kyverno test`), Syft and Grype against images pulled straight
  from a registry, Cosign against a local registry served by `crane registry serve`, and `cosign verify`
  against public keyless-signed images.
- CLI binaries were installed with `winget` (user scope) or staged in `.bin/` (git-ignored), and their
  `--help` output is the reference for every flag shown.

Update 2026-11-17: Git Bash (installed with Git for Windows) runs the bash lab scripts that need no
containers, so the static supply-chain lab was run end to end as a real script, not just command by
command. Container images are assembled without Docker using `go build`, a small tarball helper and
`crane append`, and served by `crane registry serve` on `localhost:5000`.

## D-013 Labs never publish to public transparency logs
Lab signing uses a lab key pair and a Cosign signing configuration with no transparency log, so
running a lab never writes repository names, digests or keys to the public Rekor instance. The keyless
path, which does publish, is confined to the GitHub Actions workflow the reader runs in their own
repository.

## D-014 Observed tool behaviour is reported as observed
Where the labs revealed behaviour that the documentation does not describe (Checkov's synthetic Pod
resources, the attestation-only image passing `cosign verify`, Grype applying VEX to registry scans
but not SBOM scans), chapters say what was run, with versions and date, state the design implication,
and add an entry to `VERIFY.md`. They do not speculate about whether the behaviour is a bug.

## D-005 Lab scripts are bash
Lab scripts target bash on Linux, macOS or WSL2, because the tools they drive (`tcpdump`, `nsenter`,
`iptables-save`, `nft`, `conntrack`) are Linux tools that run inside the kind node container.
The Makefile calls them with `bash`. `.gitattributes` keeps every text file on LF line endings, because a script checked
out with Windows line endings fails inside a Linux container.

## D-006 Lab instructions have one source
Each lab's instructions live in `labs/<lab>/README.md`, next to its scripts. The site page under
`docs/labs/` includes that README with a snippet include, so there is one copy to maintain and it is
readable both in the repo and in the site.

## D-007 Kyverno content teaches the CEL policy types
Kyverno 1.20 (2026-11-12) stopped executing `ClusterPolicy`. All policies in the handbook are written as
`ValidatingPolicy`, `MutatingPolicy`, `GeneratingPolicy` and `ImageValidatingPolicy`
(`policies.kyverno.io/v1`). The legacy `verifyImages` rule is shown once, labelled legacy, because most
existing clusters and most interviewers still know that form and migration questions are likely.

## D-008 The local signing path uses a key pair, and says so
Keyless signing needs an OIDC identity from a CI system or an interactive browser login. The lab's default
local path signs with a Cosign key pair against a local registry and states exactly what that does not prove
(no Fulcio certificate, no identity binding, no transparency log entry). The keyless path is provided as a
GitHub Actions workflow for when a repository is available.

## D-009 Gateway API is the default for north-south traffic
ingress-nginx was retired in March 2026. Labs and design answers use Gateway API with a maintained
implementation. Ingress is still explained because existing clusters run it and interviewers ask about it.

## D-010 Chapter numbering
Folders follow the layout in the brief (`00-start-here` to `14-interview-ops`). Parts are lettered A to N
in prose to match the brief; chapter ids are `<part letter><number>`, for example `B3` or `F5`, and are
stable so the interview bank and flashcards can reference them.

## D-011 Research notes
Facts gathered from primary sources are recorded in `VERSIONS.md` (versions and status) and cited in the
"Sources" section of each chapter. Anything that could not be confirmed goes to `VERIFY.md` rather than
into chapter text as if it were certain.

## D-012 Spelling
British spelling in prose (the brief uses it). Identifiers, commands and field names are never altered.

## D-015 Terraform labs use no-cloud providers, in a container
The plan was LocalStack for AWS APIs. On 2026-11-21 the current LocalStack image (2026.10.8) refused to
start without `LOCALSTACK_AUTH_TOKEN`, which needs an account; creating one is the reader's choice, not
the handbook's. The Terraform labs (`labs/11-terraform`) therefore use providers that need no cloud
account: `hashicorp/random`, `hashicorp/local`, the built-in `terraform_data`, and `kreuzwerker/docker`
against the local Docker engine, which gives real objects, real drift and real unknown values. Terraform
runs from the pinned `hashicorp/terraform` image with the Docker socket mounted, because the Windows
binary's provider downloads were reset over IPv6 on the authoring machine. AWS-specific behaviour is
explained from documentation and labelled as such.

## D-016 Cloud labs plan with the real AWS provider and dummy credentials
D-015 kept the Terraform labs to providers that need no cloud account. Part D needs AWS resource types, so its labs
(`labs/20-cloud`, from D1 on, 2026-11-30) use `hashicorp/aws` with dummy credentials and the provider's `skip_*`
settings for `terraform plan` only: plans are counted and checked from `terraform show -json`, nothing is ever
applied, and no request reaches AWS. Behaviour that only the AWS API or service shows (apply-time validation,
limits, prices) is taken from AWS's documentation and labelled; network behaviour is measured on Linux as a
labelled analogue.

## D-017 Part H measures on the authoring machine's real GPU where one GPU can show it
On 2026-12-05 Docker Desktop's WSL 2 backend ran `docker run --gpus all` with the authoring machine's GeForce RTX 4070
Laptop GPU (8 GB, driver 621.47). Part H therefore measures single-GPU behaviour on it (`labs/24-gpu`): bandwidth,
compute, PCIe, batching, and later the driver and container stack. One consumer GPU cannot show multi-GPU links,
NVSwitch, MIG, data-centre clocks or a GPU node in Kubernetes. Those stay documentation, labelled, and Kubernetes GPU
scheduling is simulated (`labs/16-simulated-gpu`). Numbers from the card are reported as ratios, never as benchmarks
of other GPUs.

## D-018 Free and static, published with GitHub Pages
The handbook is a static site built by GitHub Actions and served by GitHub Pages. There is no account, no server, no
advertising and no analytics. Study progress stays in the reader's browser. Labs run on the reader's own computer.
In the deploy build, Material's privacy plugin copies the web fonts and Mermaid into the site, so reading a page
contacts only GitHub: Pages serves the site, and the theme asks GitHub's API for the star count in the header. A local
build loads the fonts and Mermaid from their usual addresses.
