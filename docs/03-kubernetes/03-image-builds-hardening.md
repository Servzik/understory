# C3 Image builds, distroless and hardening

**Reading time:** 25 minutes · **Priority:** P1 · **Last verified:** 2026-12-02
**Prerequisites:** [C1](01-container-images.md) (layers, digests), [C2](02-runtimes.md);
[E7](../05-iac-cicd-gitops/07-runners-caching-artefacts.md) (BuildKit cache keys, cache mounts, build secrets, registry caches: measured there).

**Progress**

- [ ] I can choose a runtime base image and say what each choice costs
- [ ] I can write a multi-stage build whose cache survives unrelated changes
- [ ] I can harden an image and its pod: non-root, read-only root, no capabilities
- [ ] I can debug a distroless pod with ephemeral containers, inside Pod Security limits

## Why this exists

Every service image is a choice of base, build steps and runtime settings, and interviews probe all three:
*what invalidates the build cache? what do you lose with distroless, and how do you debug it?* E7 measured
BuildKit's cache keys, cache mounts and build secrets. This chapter measures the rest: one Go service on five
bases, build-context caching, hardening, and debugging a distroless pod on kind. Lab:
`labs/04-containers/run-c3.sh`, 2026-12-02, runs 5 and 6 (earlier runs exposed lab bugs, fixed).

## Mental model

```text
 multi-stage   build stage (compilers, caches) -> runtime stage (only the binary and what it needs)
 base choice   scratch < distroless < alpine < debian/ubuntu: fewer packages = fewer CVEs, fewer tools to debug with
 cache         each step's key = its instruction + the content it reads; COPY . reads everything in the context
 hardening     image: non-root USER, no shell needed · pod: runAsNonRoot, readOnlyRootFilesystem, drop ALL, seccomp
 debugging     no shell inside? attach an ephemeral container that shares the pod's process namespace
```

## How it actually works

### Five bases for one binary (measured)

The same statically linked Go binary (built with `-trimpath`, F7) was copied onto five runtime bases, as
user 65532, and inspected with Syft 1.55.0 and Grype 0.121.3 (database of 2026-12-01; counts change daily):

| Base | Size | Packages | Known vulnerabilities | Shell | Read-only root, no capabilities |
|---|---|---|---|---|---|
| `scratch` | 8.4 MB | 2 (Go modules) | 0 | no | ran |
| `distroless/static-debian12:nonroot` | 14.5 MB | 7 | 0 | no | ran |
| `alpine:3.22` | 21.1 MB | 18 | 35 (1 critical, 21 high) | yes | ran |
| `debian:12-slim` | 121.9 MB | 94 | 255 (2 critical, 55 high) | yes | ran |
| `ubuntu:24.04` | 125.8 MB | 100 | 92 (6 high) | yes | ran |

The binary was identical in all five; every vulnerability came from the base. For a static binary, scratch
and distroless carry nothing to patch. What you give up with fewer packages: a shell and tools for debugging,
CA certificates and time-zone data on scratch (the distroless image's SBOM listed `ca-certificates`, `tzdata`,
`base-files`, `netbase` and `media-types`; measured), and package
managers for installing things at runtime, which hardened images should not do anyway. Distroless publishes
`debug` tags with a BusyBox shell for when you need one temporarily.

### Build context and the cache (measured)

BuildKit keys each step on its instruction and the content it reads (E7). Two Dockerfiles built the same
service; then only `README.md` changed:

| Dockerfile | `go build` step after the README changed |
|---|---|
| `COPY . .` then build | **rerun** (5 to 8 seconds) |
| `COPY app/go.mod app/main.go ./` then build | cached |
| `COPY . .` with `README.md` in `.dockerignore` | cached |

`COPY . .` makes every file in the context part of the cache key of every later step. Copy what the step needs
(dependency manifests first, then sources), and keep `.dockerignore` strict, which also shrinks the context sent
to the builder. A lab detail that matters in CI: the cache is keyed on **content**, so returning a file to an
earlier content hit the cache from an earlier build; that is a feature, and a trap for timing tests.

### Hardening the image and the pod (measured)

All five images ran with `--read-only --cap-drop ALL --security-opt no-new-privileges` as user 65532, because
the service writes nothing and needs no capability. The pod spec used on kind is the same in Kubernetes terms:
`runAsNonRoot: true`, `runAsUser: 65532`, `seccompProfile: RuntimeDefault`, `allowPrivilegeEscalation: false`,
`readOnlyRootFilesystem: true`, `capabilities.drop: [ALL]`, which is what Pod Security "restricted" requires
(C20) plus a read-only root. A service that needs to write gets an `emptyDir` for exactly that path.

### Debugging a distroless pod (measured)

| Attempt | Result |
|---|---|
| `kubectl exec app -- sh` | `exec: "sh": executable file not found in $PATH` |
| `kubectl debug app --image=busybox --target=app` (default profile) | Ran as UID 65532 (inherited from the pod), saw the `app` process, reached `/healthz` on localhost; `/proc/1/root/app`: **Permission denied** |
| Same with `--profile=sysadmin` | `privileged: true`, still UID 65532, still **Permission denied** |
| `--custom` with `runAsUser: 0` | UID 0, read `/proc/1/root/app`; writing there failed: the app's root is read-only |
| Remove an ephemeral container (patch) | **Forbidden**: pod updates cannot change ephemeral containers; they stay until the pod is deleted |

With `--target`, the debug container shares the target's process namespace: `ps`, `/proc/1/...`, the network
and the app's files through `/proc/<pid>/root`. The profiles changed capabilities (default added `SYS_PTRACE`,
sysadmin set `privileged`), but the pod's `runAsUser` still applied, and capabilities granted to a non-root user
did not let it into another process's root. Only an explicit `runAsUser: 0` did.

In a namespace enforcing Pod Security "restricted":

| Debug container | Result |
|---|---|
| `--profile=general` | Refused: `allowPrivilegeEscalation != false` |
| `--profile=sysadmin` | Refused: `privileged` |
| `--profile=restricted` | **Created** |
| `--profile=restricted` with `runAsUser: 0` | Refused: `runAsNonRoot != true` |

The Kubernetes debugging documentation advises matching the profile to the namespace's policy. The practical
consequence: in a restricted namespace you can observe a distroless process (its network, its open files, its
behaviour) but not read its files as root, so plan debugging before the incident: good logs and metrics, a
debug image you trust, and a break-glass procedure for the rare case that needs more.

## Hands-on

```bash
bash labs/04-containers/run-c3.sh      # about 6 minutes; Docker, syft, grype, kind; KEEP=1 keeps c3
```

Exercises:

1. Add a `RUN --mount=type=cache,target=/root/.cache/go-build` to the build stage (E7) and time a source change.
2. Build the same service with `distroless/static-debian12:debug-nonroot` and use its shell. What did you add?
3. Add an `emptyDir` at `/tmp` and make the service write a file there with a read-only root.

## How it breaks

| Symptom | Cause | Fix |
|---|---|---|
| Every commit rebuilds dependencies | `COPY . .` before the dependency step | Copy manifests first; strict `.dockerignore` |
| Scanner reports hundreds of CVEs in a Go service | Full distribution base | Distroless or scratch for static binaries |
| HTTPS fails from a scratch image | No CA certificates | Distroless static, or copy certificates in |
| Cannot debug in production | No shell; restricted namespace | Ephemeral containers with `--profile=restricted`; logs and metrics; break-glass |
| App crashes with a read-only root | Writes to a path in the image | `emptyDir` for that path |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| scratch | Smallest, nothing to patch | No certificates, users or tools |
| distroless | Tiny, certificates and tz data, non-root user | No shell; debug through ephemeral containers |
| alpine | Small, has a shell and apk | musl libc differences; still dozens of findings here |
| debian/ubuntu slim | Familiar, glibc, tools | Large, many packages to patch |

## Production and senior notes

- **Pin bases by digest** and rebuild on a schedule (F5): the base, not your code, brings most findings.
- **Make hardening the default** in the golden path (J2), so services start non-root and read-only.
- **Keep the build stage cache-friendly** and test the build in CI without cache occasionally (F7).

## Common misconceptions

| Misconception | Reality |
|---|---|
| "Alpine is as minimal as distroless." | 18 packages and 35 findings against 7 and 0 here (measured). |
| "The sysadmin debug profile gives root." | It set privileged but kept the pod's UID 65532 (measured). |
| "Ephemeral containers can be removed after debugging." | The API forbids it; they stay until the pod goes (measured). |

## Interview section

### Say it out loud (about 60 seconds)

> Multi-stage builds: compile in one stage, ship only the binary. For a static Go binary I use distroless or
> scratch: in a lab the same binary had 0 known vulnerabilities on those and 35, 92 and 255 on Alpine, Ubuntu and
> Debian. Cache: copy dependency manifests first and keep .dockerignore strict, because with COPY . a README change
> reran the compile. Hardening: non-root, read-only root, drop all capabilities, RuntimeDefault seccomp. To debug
> distroless I use kubectl debug with --target; it inherited the pod's non-root user, and in a restricted namespace
> only the restricted profile was allowed, so observability matters more than a shell.

### Fundamental

**Q1. What invalidates the build cache?** A changed instruction or changed content read by the step, and
everything after it; `COPY . .` makes any file change invalidate later steps.

### Senior

**Q2. What do you lose with distroless and how do you debug it?** No shell or tools (and on scratch, no
certificates or users); debug with ephemeral containers sharing the process namespace, matching the namespace's
Pod Security level.

### Staff

**Q3. Set the image standard for 300 services.** Distroless or scratch for static languages, a hardened minimal
base for others, bases pinned by digest and rebuilt on schedule, non-root and read-only by default in the template,
scanning with a gate on new critical findings, and a documented debug path.

## One-screen cheat sheet

| | |
|---|---|
| Bases (measured) | scratch 2 pkgs/0 CVEs · distroless 7/0 · alpine 18/35 · ubuntu 100/92 · debian 94/255 |
| Cache | manifests first, narrow COPY, strict `.dockerignore`; keyed on content |
| Harden | USER non-root, `readOnlyRootFilesystem`, drop ALL, `RuntimeDefault`, no privilege escalation |
| Debug | `kubectl debug pod --image=busybox --target=app --profile=restricted` |
| Limits | debug inherits pod UID; root needs `--custom`; restricted PSA allows only `--profile=restricted`; cannot remove |

## Self-check

1. Why did the sysadmin profile not let the debug container read the app's files?
2. Why did a README change rerun the compile step?

<details markdown="1"><summary>Answers</summary>

1. It ran as the pod's UID 65532; capabilities granted to a non-root user did not open another process's root.
   Only an explicit `runAsUser: 0` did, and Pod Security "restricted" refuses that.
2. `COPY . .` put every file in the context into the cache key of the following steps.

</details>

## Sources

- Kubernetes docs: Debug running pods (ephemeral containers, `--target`, debugging profiles).
  <https://kubernetes.io/docs/tasks/debug/debug-application/debug-running-pod/>; Ephemeral containers.
  <https://kubernetes.io/docs/concepts/workloads/pods/ephemeral-containers/>
- Docker docs: Build cache. <https://docs.docker.com/build/cache/>; Build context and `.dockerignore`.
  <https://docs.docker.com/build/concepts/context/>
- Distroless README (contents, `nonroot` and `debug` tags). <https://github.com/GoogleContainerTools/distroless>
- Handbook lab: `labs/04-containers/run-c3.sh` (Syft 1.55.0, Grype 0.121.3, kind with Kubernetes 1.37.0, kubectl 1.36.1;
  2026-12-02).
