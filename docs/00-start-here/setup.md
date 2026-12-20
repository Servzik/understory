# Set up your computer for the labs

You can read this whole site without installing anything. The labs run on your own computer, in containers. They cost
nothing, and none of them needs a cloud account.

## What you need

| To do this | Install | Labs it opens |
|---|---|---|
| Read | nothing | none |
| Run the container labs | Docker, Git, bash, Python 3.10 or later | Parts A, D, G, I and most of E and K |
| Run the Kubernetes labs | also `kind`, `kubectl`, `helm` | Parts B, C and J, and parts of E, F, G and H |
| Run the supply-chain and coding labs | also Go, OpenSSL, Syft, Grype, Cosign, crane, the Kyverno CLI, Checkov | Parts F and L |
| Run the GPU labs | also an NVIDIA GPU with at least 6 GB of memory | H1, H2, H8 to H10, H13 to H18 |

Start with the first two rows. Add the others when you reach a part that needs them.

**Computer:** 16 GB of memory is comfortable. With 8 GB, the single-container labs work and the larger cluster labs may
not. Allow about 40 GB of free disk if you plan to run many labs, because the images add up.

**What was tested:** the labs were written on Windows 11 with Docker Desktop and Git Bash. A selection was then run from
a fresh clone on Ubuntu 24.04 with Docker Engine; the [lab status](../about/lab-status.md) page says which. They were only
run on x86-64. macOS, and ARM machines such as Apple silicon, are untested.

## 1. Install the basics

### Windows

The smoothest route is WSL2, which gives you a real Linux to run the scripts in.

1. In PowerShell, as administrator, run `wsl --install`, then restart
   ([Microsoft's guide](https://learn.microsoft.com/en-us/windows/wsl/install)).
2. Install [Docker Desktop](https://docs.docker.com/desktop/setup/install/windows-install/) and turn on
   [WSL integration](https://docs.docker.com/desktop/features/wsl/) for your Ubuntu distribution.
3. Open Ubuntu, and follow the Linux steps below except installing Docker.

Clone into your Linux home folder, not under `/mnt/c`, where file access is much slower.

Git Bash from [Git for Windows](https://gitforwindows.org/) also works: the scripts handle its path rewriting, and it is
what they were written with. You then need Windows builds of the tools on your `PATH`.

### Linux

1. Install [Docker Engine](https://docs.docker.com/engine/install/) from Docker's own repository. Distribution packages
   are often older, and lab C1 expects the containerd image store that new installations of current versions use.
2. Let your user run `docker` without `sudo`
   ([Docker's post-install steps](https://docs.docker.com/engine/install/linux-postinstall/)). Note what that page says:
   it gives your user root-level access to the machine.
3. Install the rest. On Ubuntu or Debian:

```bash
sudo apt-get update
sudo apt-get install -y git make curl openssl python3 python3-venv
```

### macOS (untested)

1. Install [Docker Desktop](https://docs.docker.com/desktop/setup/install/mac-install/).
2. Install a current bash and the GNU tools, because the scripts use GNU options that the macOS versions lack:

```bash
brew install bash coreutils gnu-sed grep git python
export PATH="$(brew --prefix)/opt/coreutils/libexec/gnubin:$(brew --prefix)/opt/gnu-sed/libexec/gnubin:$(brew --prefix)/opt/grep/libexec/gnubin:$PATH"
```

If a lab misbehaves, run it in a Linux virtual machine instead, and please report what you saw.

## 2. Get the handbook

Clone the repository with the address from its GitHub page (the link at the top right of this site), then go into the
folder it creates. Every command in the labs is run from there.

To read the site offline as well:

```bash
make venv     # once: creates .venv and installs MkDocs
make serve    # then open http://127.0.0.1:8000
```

On Windows without `make`, the same thing in PowerShell:

```powershell
py -3 -m venv .venv
.venv\Scripts\python -m pip install -r requirements.txt
.venv\Scripts\python -m mkdocs serve
```

## 3. Add the Kubernetes tools

Install [kind](https://kind.sigs.k8s.io/docs/user/quick-start/#installation),
[kubectl](https://kubernetes.io/docs/tasks/tools/) and [Helm](https://helm.sh/docs/intro/install/) from their own pages.
The labs were run with kind v0.33.0, kubectl v1.37 and Helm v4.3. Keep kubectl within one minor version of the
cluster, which is 1.37 in most labs.

On Linux, clusters with several nodes can run out of inotify instances, and pods then fail with "too many open files".
[kind's known issues](https://kind.sigs.k8s.io/docs/user/known-issues/) give the fix:

```bash
sudo sysctl fs.inotify.max_user_watches=524288
sudo sysctl fs.inotify.max_user_instances=512
```

## 4. Add the supply-chain and coding tools

Only Parts F and L, and a few labs in C, E, J and K, need these. Versions matter more here than elsewhere, because the
labs compare exact tool behaviour.

| Tool | Version used | Where to get it |
|---|---|---|
| Go | 1.27.4 | [go.dev/doc/install](https://go.dev/doc/install) |
| Syft | 1.55.0 | [github.com/anchore/syft](https://github.com/anchore/syft#installation) |
| Grype | 0.121.3 | [github.com/anchore/grype](https://github.com/anchore/grype#installation) |
| Cosign | 3.1.4 | [docs.sigstore.dev](https://docs.sigstore.dev/cosign/system_config/installation/) |
| crane | 0.22.1 | [go-containerregistry releases](https://github.com/google/go-containerregistry/releases) |
| Kyverno CLI | 1.20.0 | [Kyverno releases](https://github.com/kyverno/kyverno/releases/tag/v1.20.0) |
| Checkov | 3.4.5 | `make venv-labs`, which installs it into `.venv` |

## 5. Add a GPU (optional)

On Linux, install the NVIDIA driver and the
[NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html).
On Windows, a current NVIDIA driver and Docker Desktop with WSL2 are enough. The PyTorch image is about 10 GB.

No GPU? H19, H20 and H21 train on the CPU, and H4, H6, H7, H11 and H12 use simulated nodes.

## 6. Check it

```bash
bash tools/doctor.sh
```

It changes nothing. It lists what it found, what is missing, and which groups of labs you are ready for.

## 7. Run your first lab

```bash
bash labs/01-linux-internals/run-a1.sh
```

This one needs only Docker. It builds a small image, runs its checks and prints `PASS` or `FAIL` for each. A lab's page
under [Labs](../labs/index.md) explains what to look for, and its "break it" exercises are where most of the learning is.

A few rules make life easier:

- **Run one lab at a time.** Some share a download cache or a port, and some measure time, so two at once can spoil
  each other's results.
- **The first run is slow**, because it downloads images. A dropped connection can fail it; run it again.
- **Your numbers will differ.** Timings depend on your computer. Compare the shape of the result, not the digits.
- **Output goes to `out/`** inside the lab's folder, which Git ignores.

!!! warning "Use a computer you are free to experiment on"
    Some labs start privileged containers, mount the Docker socket, or run deliberately insecure configurations so that
    you can see what goes wrong. They only publish ports on your own machine. Do not run them on a production host or on
    a shared server, and never deploy the manifests as they are.

## 8. Clean up

Labs remove their containers and clusters when they finish. To keep a cluster and look around, set `KEEP=1` or
`KEEP_CLUSTER=1`; each lab's page says which. If you stop a lab part-way, look for what is left:

```bash
kind get clusters
docker ps -a
docker system df
```

Delete a cluster with `kind delete cluster --name NAME`. Images and caches stay so that the next run is quick.
`docker system prune` frees space, but it acts on everything Docker holds, not only this handbook's things, so read
what it lists before you agree.

## When something goes wrong

| You see | Likely cause | What to do |
|---|---|---|
| `Cannot connect to the Docker daemon` | Docker is not running, or your user may not use it | Start Docker Desktop, or do the Linux post-install steps |
| `toomanyrequests` while pulling | Docker Hub limits anonymous downloads to [100 every six hours](https://docs.docker.com/docker-hub/usage/pulls/) | Run `docker login` with a free account, or wait |
| `port is already allocated` | Another program uses the port | Stop it, or find it with `docker ps` |
| `$'\r': command not found` | The scripts were checked out with Windows line endings | Clone again; the repository's `.gitattributes` prevents it |
| A cluster never becomes ready | Too little memory, or the inotify limits above | Close other clusters; raise Docker's memory or the limits |
| Pods stuck in `ImagePullBackOff` | Slow or limited network | `kubectl describe pod`, then run the lab again |
| A check prints `FAIL` | A real difference on your machine, or a bug in the lab | Read the line; if it looks like our mistake, open an issue with the output |
