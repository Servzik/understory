# H2 The software stack: driver, CUDA, container toolkit

**Reading time:** 25 minutes · **Priority:** P2 · **Last verified:** 2026-12-05
**Prerequisites:** [H1](01-gpu-fundamentals.md) (the hardware), [C2](../03-kubernetes/02-runtimes.md)
(runc, containerd and the OCI runtime spec).

**Progress**

- [ ] I can draw the layers from application to GPU and say which ship in the image and which come from the host
- [ ] I can explain how a container gets a GPU: runtime hook, CDI, device nodes, mounts
- [ ] I can state the CUDA compatibility rules and recognise each mismatch by its error
- [ ] I can say what changes on Kubernetes and on WSL

## Why this exists

Interviewers ask three things here:

- How does a container see a GPU?
- What breaks on a driver/CUDA mismatch?
- What does the runtime hook inject?

The honest answer is "the container gets nothing GPU-related from its image except the CUDA runtime; the driver's
user-space libraries and the device node are injected from the host at start". The version rules follow from that
split.

This chapter takes the stack apart on the authoring machine. Docker Desktop with WSL 2 ships the NVIDIA Container
Toolkit pieces, so the chapter reads the injection specification it uses, starts one image eight ways, runs three CUDA
runtime versions against one driver, and makes the driver refuse code it cannot compile. Lab:
`labs/24-gpu/run-h2.sh`, runs 1 and 2 on 2026-12-05.

## Mental model

```text
 shipped in the image                     application
                                          framework (PyTorch, ...)
                                          CUDA libraries (cuBLAS, cuDNN, NCCL)
                                          CUDA runtime  libcudart.so.<major>      <- "CUDA version" of the image
 ─────────────────────────────── injected at container start ────────────────────────────────
 from the host's driver                   libcuda.so.1   CUDA driver API (user mode) <- what libcudart calls
                                          libnvidia-ml.so.1, nvidia-smi   NVML, monitoring
                                          libnvidia-ptxjitcompiler        compiles PTX for this GPU
                                          device node(s)  /dev/nvidia0, /dev/nvidiactl, /dev/nvidia-uvm  (WSL: /dev/dxg)
 host kernel                              kernel-mode driver (nvidia.ko; on WSL the Windows driver behind dxgkrnl)
 hardware                                 GPU

 rule: the image's CUDA runtime must be no newer than the driver supports,
       unless minor-version or forward compatibility applies (see below)
```

## How it actually works

### The split between image and host (documentation, measured)

NVIDIA's CUDA Compatibility guide separates the CUDA Toolkit, which developers build with and which includes the
runtime (cudart) and libraries, from the NVIDIA driver, which the system must have and which must be compatible with
the toolkit the application was built with. From CUDA 13.4 the Linux driver is no longer bundled with the toolkit;
it is obtained separately.

In containers this split is physical. The lab measured it on the PyTorch image from H1:

| | Without a GPU flag | With `--gpus all` |
|---|---|---|
| `libcudart` files in the image | 1 | 1 |
| `libcuda.so*` files in the image | 0 | 0 (but `libcuda.so.1` resolves to a mount from the host) |
| Device node | none | `/dev/dxg` |
| Mounts from the driver | 0 | 143 |
| `nvidia-smi` | not found | a symlink to the host driver's copy |
| `torch.cuda.is_available()` | False | True |
| CUDA runtime with no driver | `cudaErrorInsufficientDriver`, driver version 0 | runtime 13050 on driver 13050, allocation succeeds |

The image does set `NVIDIA_VISIBLE_DEVICES=all` and `NVIDIA_DRIVER_CAPABILITIES=compute,utility` in its environment.
With the default runc runtime those variables do nothing: the plain container had no device and no driver (measured).
They are requests that only NVIDIA's runtime reads.

### Injection path 1: the runtime and its hook (documentation)

The NVIDIA Container Toolkit's architecture page describes three components:

1. **libnvidia-container and `nvidia-container-cli`**. A library and CLI that configure a Linux container to use NVIDIA
   GPUs, relying on kernel primitives so that any runtime can call them.
2. **The NVIDIA Container Runtime Hook** (`nvidia-container-runtime-hook`). It implements runc's prestart hook
   interface: runc runs it after the container is created and before it starts, with the container's `config.json`.
   The hook calls `nvidia-container-cli` with flags derived from that config, most importantly which GPUs to inject.
3. **The NVIDIA Container Runtime** (`nvidia-container-runtime`). Since 2019, a thin wrapper around the host's runc. It
   adds the hook to the OCI spec and calls runc. From v1.12.0 it also edits the spec directly for devices and mounts
   the CLI does not handle.

In this path the container's environment drives the injection. NVIDIA's documentation for Docker lists:

| Variable | Meaning |
|---|---|
| `NVIDIA_VISIBLE_DEVICES` | Which GPUs: indexes, UUIDs, or `all` (the default in base CUDA images); `none` for no GPU but the driver's capabilities; `void`, empty or unset to behave like runc |
| `NVIDIA_DRIVER_CAPABILITIES` | Which driver libraries and binaries: `compute` (CUDA, OpenCL), `utility` (nvidia-smi, NVML), `video`, `graphics`, `display`, `compat32`, or `all`; default `utility,compute` |
| `NVIDIA_REQUIRE_*` | Constraints on `cuda`, `driver`, `arch`, `brand`; spaces mean OR, commas mean AND |
| `NVIDIA_DISABLE_REQUIRE` | Turns all those constraints off |

The official CUDA images set `NVIDIA_REQUIRE_CUDA`. If the driver is too old for the image's CUDA version, the
container does not start (NVIDIA's documentation). The lab's CUDA 11.8 image requires
`cuda>=11.8 brand=tesla,driver>=470,driver<471 ...`, and the 13.5 image requires `cuda>=13.5` with similar brand and
driver ranges.

### Injection path 2: the Container Device Interface (documentation, measured)

CDI is an open specification for container runtimes. It describes, per device, what access to that device means:

- device nodes to create;
- mounts;
- hooks to run;
- environment variables to set.

Engines that support CDI apply it themselves. NVIDIA's toolkit generates the spec with `nvidia-ctk cdi generate`. From
v1.18.0 a systemd service, `nvidia-cdi-refresh`, regenerates `/var/run/cdi/nvidia.yaml` when the toolkit or driver is
installed or upgraded and at boot. It does not handle driver removal or MIG reconfiguration, and those need a manual
regeneration. Devices are then requested by name, for example `--device nvidia.com/gpu=all` or `nvidia.com/gpu=0`.

Which engines apply the spec themselves, per the CDI project's README:

- Docker supports CDI from 25.0.0 and has it on by default from 28.2.0.
- Podman supports it with no configuration.
- CRI-O enables it by default.
- containerd needs `enable_cdi` in its CRI plugin settings.

For engines without CDI support, the NVIDIA runtime has a `cdi` mode. It applies the requested CDI devices itself
instead of adding the hook, and it switches to that mode automatically when devices are requested by CDI name.

The authoring machine's Docker engine (Docker Desktop 29.10.1, WSL 2) offers:

- the runtimes `io.containerd.runc.v2`, `nvidia` and `runc`, with `runc` the default;
- the CDI devices `docker.com/gpu=webgpu` and `nvidia.com/gpu=all`;
- the spec in `/run/cdi/nvidia.yaml`, 1,181 lines.

The spec's shape:

```yaml
cdiVersion: 0.3.0
kind: nvidia.com/gpu
devices:
    - name: all
      containerEdits:
        deviceNodes:
            - path: /dev/dxg          # WSL's paravirtualised GPU device
containerEdits:
    env:
        - NVIDIA_VISIBLE_DEVICES=void # so a legacy hook, if present, injects nothing more
    hooks:
        - hookName: createContainer   # nvidia-cdi-hook create-symlinks: /usr/bin/nvidia-smi -> the driver's copy
        - hookName: createContainer   # nvidia-cdi-hook update-ldcache: add the driver folders to ld.so.cache
    mounts:                           # 143 read-only bind mounts from the Windows driver store
        - hostPath: /usr/lib/wsl/lib/libdxcore.so
        - hostPath: /usr/lib/wsl/drivers/nvaci.inf_amd64_<hash>/libcuda.so.1.1
        # ...
```

The 143 mounts are 113 Windows DLLs, 21 Linux shared libraries (among them `libcuda.so.1.1`, `libnvidia-ml.so.1` and
`libnvidia-ptxjitcompiler.so.1`), 8 GSP firmware files and `nvidia-smi`. All of them come from the Windows driver's
folder, which WSL exposes over 9p (counted from the spec; the mount type is from `/proc/mounts`). This spec has one
device, `all`. It was generated for WSL, which has one paravirtualised device node, not one per GPU.

### Measured: eight ways to start the same image

| Variant | Device | Driver mounts | `NVIDIA_VISIBLE_DEVICES` inside | CUDA works |
|---|---|---|---|---|
| A: no flag | none | 0 | `all` (from the image) | no |
| B: `--gpus all` | `/dev/dxg` | 143 | `void` | yes |
| C: `--device nvidia.com/gpu=all` (CDI) | `/dev/dxg` | 143 | `void` | yes |
| D: `--runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all` | `/dev/dxg` | 143 | `void` | yes |
| E: D plus `NVIDIA_REQUIRE_CUDA=cuda>=99.0` | `/dev/dxg` | 143 | `void` | yes, started |
| F: B plus `NVIDIA_REQUIRE_CUDA=cuda>=99.0` | `/dev/dxg` | 143 | `void` | yes, started |
| G: D with `NVIDIA_DRIVER_CAPABILITIES=utility` | `/dev/dxg` | 143 | `void` | yes |
| H: `--gpus all,capabilities=utility` | `/dev/dxg` | 143 | `void` | yes |

B, C and D produced identical containers, and every one carried the spec's `NVIDIA_VISIBLE_DEVICES=void`. On this
engine `--gpus` and the `nvidia` runtime both ended up applying the CDI spec. That is inferred from the identical
results; the engine's internals were not inspected.

Two documented legacy-mode behaviours did not happen on this path:

- An impossible `NVIDIA_REQUIRE_CUDA` did not stop the container.
- `utility` alone still brought `libcuda`.

The CDI spec has no requirement checks and no per-capability devices. If you rely on `NVIDIA_REQUIRE_CUDA` to refuse
bad combinations at start, know which injection path your nodes use. With CDI the failure moves to the first CUDA
call.

### CUDA compatibility rules (documentation)

The CUDA Compatibility guide gives three cases, for an application that relies only on the CUDA runtime:

| Driver (`libcuda.so`) compared with the image's CUDA runtime | Compatibility | Requirement |
|---|---|---|
| Newer | Backward compatibility | None |
| Older, same major version | Minor version compatibility (CUDA 11 and later) | Needs SASS for the GPU (no PTX JIT); some features limited |
| Older, earlier major version | Forward compatibility | The `cuda-compat-<major>-<minor>` package; data-centre GPUs, some NGC-ready RTX, Jetson only |

Minimum drivers for minor version compatibility, from the same guide:

| CUDA | Minimum driver |
|---|---|
| 13.x | 580 or newer |
| 12.x | 525 to below 580 |
| 11.x | 450 to below 525 |

Newer drivers support older releases through backward compatibility.

The forward-compatibility package installs a newer user-mode driver (`libcuda.so`, the PTX JIT compiler and others)
under `/usr/local/cuda-X.Y/compat`. For example, `cuda-compat-13-5` is built from the 620 driver. The package does not
configure the system to find those libraries; `LD_LIBRARY_PATH` does that. NVIDIA's FAQ says the official CUDA images
include the compatible upgrade libraries.

### Measured: three runtimes, one driver, and what the driver refuses

The driver: `nvidia-smi` in the container prints `NVIDIA-SMI 620.85.01`, `KMD Version: 621.47` and
`CUDA UMD Version: 13.5`. The man page deprecates the older "Driver Version" and "CUDA Version" labels in favour of
these.

| Test (from `h2_cuda.py`, in a plain Python container with `--gpus all`) | Result |
|---|---|
| `libcudart.so.11.8.89` (from the CUDA 11.8 image) | runtime 11080 on driver 13050: device found, allocation succeeds |
| `libcudart.so.12.9.79` (CUDA 12.9 image) | runtime 12090 on driver 13050: succeeds |
| `libcudart.so.13.5.37` (CUDA 13.5 image) | runtime 13050 on driver 13050: succeeds |
| `libcudart.so.13.5.37` without `--gpus` | driver version 0, `cudaErrorInsufficientDriver` |
| PTX ISA 8.0 for `sm_80`, loaded on this `sm_89` GPU | `CUDA_SUCCESS`: the driver JIT-compiles older PTX for a newer GPU |
| PTX ISA 99.9 | `CUDA_ERROR_UNSUPPORTED_PTX_VERSION`: PTX from a toolkit newer than the driver |
| PTX for `sm_90` on an `sm_89` GPU | `CUDA_ERROR_INVALID_PTX` |
| The 13.5 image's forward-compatibility `libcuda.so.1` (620.70.06), loaded instead of the injected one | `cuInit` returns `CUDA_ERROR_NO_DEVICE` |

What the results show:

- **Backward compatibility held** across three major versions.
- **A missing driver and an old driver give the same runtime error.** If a container reports an insufficient
  driver, first check that the GPU was injected at all.
- **PTX from a newer toolkit fails at module load.** That is why minor version compatibility needs SASS: it is the
  failure an application hits when it ships only PTX built with a newer toolkit than the driver.
- **The compatibility `libcuda` cannot drive this GPU.** It is the bare-metal Linux user-mode driver, and this GPU is
  a GeForce card under WSL, outside the supported list. That it fails for want of `/dev/nvidia*` is inferred.

NVIDIA's WSL guide says the Windows driver is the only driver to install. It is stubbed into WSL as `libcuda.so`, and
installing a Linux driver inside WSL would overwrite the mapped one.

### On Kubernetes (preview of H3)

The same two layers appear on a GPU node:

1. **Allocation.** The kubelet asks the NVIDIA device plugin which GPUs to give a pod that requests `nvidia.com/gpu`.
2. **Injection.** The plugin's answer reaches the container runtime as device names (CDI) or as environment and
   mounts, and the toolkit injects the device nodes and driver libraries.

The GPU Operator automates the rest: the driver (a driver container by default; `driver.enabled=false` for
pre-installed drivers), the toolkit, the device plugin, node labelling (GPU Feature Discovery) and DCGM monitoring. H3 measures the allocation half on simulated nodes.

## Hands-on

```bash
bash labs/24-gpu/run-h2.sh   # NVIDIA GPU, Docker with --gpus; about 2 minutes after pulling ~11 GB of images
```

Exercises:

1. Request the GPU with `--runtime nvidia -e NVIDIA_VISIBLE_DEVICES=nvidia.com/gpu=all`, the CDI name through the
   runtime. Does anything change?
2. Run `ldd` on the PyTorch image's `libcudart` inside a GPU container. Which libraries come from the image, and which
   from `/usr/lib/wsl`?
3. On a Linux host with the toolkit, compare `nvidia-ctk cdi generate` output with this WSL spec: device nodes per
   GPU, library paths, and the hooks.

## How it breaks

| Symptom | Cause | Check or fix |
|---|---|---|
| `cudaErrorInsufficientDriver` / "CUDA driver version is insufficient" | Driver older than the runtime, or no driver injected at all | `nvidia-smi` in the container; `ls /dev/nvidia* /dev/dxg`; then compare versions |
| Works with `--gpus`, not on Kubernetes | Runtime not configured for the NVIDIA toolkit, or no CDI spec on the node | Runtime class and containerd config (H3); `nvidia-ctk cdi list` |
| `CUDA_ERROR_UNSUPPORTED_PTX_VERSION` | PTX from a newer toolkit than the driver | Ship SASS for the target GPUs, or upgrade the driver |
| Kernel launch fails on a new GPU | Binary has neither SASS for this architecture (a cubin for X.y runs only on X.z, z ≥ y) nor PTX to JIT | Rebuild with the GPU's architecture in the targets |
| Container starts but CUDA fails although the image declares `NVIDIA_REQUIRE_CUDA` | The requirement is only checked on the legacy hook path | Check versions in a readiness probe or startup script |
| GPUs disappear after a driver upgrade or MIG change | Stale CDI spec (the refresh service does not cover removal or MIG) | Regenerate the spec |
| `nvidia-smi` works, CUDA fails | Only `utility` injected (legacy path), or a library mismatch | `NVIDIA_DRIVER_CAPABILITIES=compute,utility` |
| Image baked with driver libraries | Libraries disagree with the host's kernel driver | Never ship `libcuda`; let the toolkit inject it |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Legacy hook (env-driven) | Requirement checks, capability filtering, works with old setups | Device lists travel in an environment variable (the device plugin's default `envvar` strategy; it also offers volume-mounts and CDI strategies, H3) |
| CDI | Engine-neutral, declarative, explicit device names; rootless-friendly | Spec must be regenerated on driver or MIG changes |
| Driver on the host | Simple, one driver | Node image rebuilds for driver upgrades |
| Driver as a container (GPU Operator) | Driver upgrades through Kubernetes | Another moving part at node start (H3) |
| Forward-compat package | New CUDA on an old data-centre driver | Data-centre GPUs only; another library to manage |

## Production and senior notes

- **Pin the driver per node pool and test the image matrix against it.** Backward compatibility makes "newest
  driver" the safe default; minor version compatibility within a major version is the fallback.
- **Ship SASS for every GPU architecture you run.** PTX-only builds break on older drivers (measured
  `CUDA_ERROR_UNSUPPORTED_PTX_VERSION`), and PTX is compiled by the driver at load time (Best Practices Guide).
- **Make injection observable.** A startup log line with `nvidia-smi --query-gpu=name,driver_version` and the
  framework's CUDA version turns a 2 a.m. "insufficient driver" into a one-line diagnosis.
- **Know your injection path.** The same `NVIDIA_REQUIRE_CUDA` behaved differently here than the legacy documentation
  describes.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "The CUDA image contains the driver." | It contains the runtime. `libcuda` is injected from the host: 0 copies in the image, measured. |
| "Setting `NVIDIA_VISIBLE_DEVICES` gives a container a GPU." | Only through NVIDIA's runtime; with runc it did nothing, measured. |
| "CUDA version must equal driver version." | Newer drivers run older runtimes: 11.8, 12.9 and 13.5 all ran on a 13.5 driver, measured. |
| "`NVIDIA_REQUIRE_CUDA` always protects you." | Not on the CDI path used here: `cuda>=99.0` started fine, measured. |
| "nvidia-smi's CUDA Version is the installed toolkit." | It is the newest CUDA the driver supports (now "CUDA UMD Version"); the toolkit is whatever the image ships. |

## Interview section

### Say it out loud (about 60 seconds)

> A GPU container ships the CUDA runtime and libraries in its image, but not the driver. At start, NVIDIA's toolkit
> injects the device nodes and the driver's user-space libraries, libcuda and NVML, from the host. It does that either
> through a prestart hook that reads NVIDIA_VISIBLE_DEVICES, or declaratively through a CDI spec. On my Docker Desktop
> machine the CDI spec injected one device node and 143 read-only mounts plus two hooks, and `--gpus`, the CDI device
> and the nvidia runtime all produced the same container. The version rule is that the driver must be at least as new
> as the runtime: I ran CUDA 11.8, 12.9 and 13.5 runtimes on a 13.5 driver. Older drivers work within a major version
> if the code has SASS, and across majors only with the forward-compatibility package on data-centre GPUs. A missing
> driver and an old one both show as "insufficient driver", and PTX from a newer toolkit fails with "unsupported PTX
> version".

### Fundamental

**Q1. Which parts of the CUDA stack are in the image and which come from the host?** The image ships the
application, the framework, the CUDA libraries and the runtime (`libcudart`). The host provides the kernel driver,
the device nodes and the driver's user-space libraries (`libcuda.so.1`, NVML, the PTX JIT compiler), injected at
start.

**Q2. What does `nvidia-smi`'s CUDA version mean?** The newest CUDA version the driver supports, now labelled
"CUDA UMD Version". It says nothing about what the image contains.

### Senior

**Q3. A pod fails with "CUDA driver version is insufficient for CUDA runtime version". Walk me through it.** First,
was a GPU injected at all? Look for `/dev/nvidia*` and `nvidia-smi` in the container, and check the pod's
`nvidia.com/gpu` request: a missing driver gives the same error (measured). Then compare the image's CUDA version
with the node's driver against the minor version table. Fix by moving the workload to a pool with a new enough
driver, rebuilding on an older CUDA, or, on data-centre GPUs, using the compat package.

**Q4. What does the hook inject, exactly?** Device nodes (`/dev/nvidiactl`, `/dev/nvidia-uvm`, one per GPU; on WSL
`/dev/dxg`), the driver libraries matching the requested capabilities, binaries like `nvidia-smi`, and an `ldconfig`
update so the libraries resolve. With CDI the same edits are listed in a YAML spec, here 143 mounts and two hooks.

### Staff

**Q5. Design driver and CUDA version management for a 2,000-GPU fleet with many teams.** One driver branch per node
pool, upgraded in waves behind a canary pool, with an image compatibility matrix tested in CI. Publish base images
per CUDA major version. Require SASS for every architecture in the fleet. Use CDI with regeneration hooked to driver
and MIG changes. Add startup checks that log driver and runtime versions. Keep a forward-compatibility path for teams
that need a newer CUDA before the fleet's driver moves.

## One-screen cheat sheet

| | |
|---|---|
| Image | app, framework, CUDA libs, `libcudart` (the "CUDA version") |
| Injected from host | device nodes, `libcuda.so.1`, NVML, PTX JIT, `nvidia-smi`; ldcache update |
| Legacy path | nvidia-container-runtime (runc wrapper) -> prestart hook -> nvidia-container-cli; env: VISIBLE_DEVICES, DRIVER_CAPABILITIES, REQUIRE_* |
| CDI path | `/var/run/cdi/nvidia.yaml` from `nvidia-ctk cdi generate`; `--device nvidia.com/gpu=all` |
| Lab (WSL) | `/dev/dxg` + 143 mounts + 2 hooks; `--gpus`, CDI, `--runtime nvidia` identical; REQUIRE and capabilities not applied |
| Compatibility | newer driver: always; older, same major: SASS only; older major: compat package, data-centre GPUs |
| Minimum drivers | 13.x >= 580 · 12.x >= 525 · 11.x >= 450 |
| Errors | no or old driver: `cudaErrorInsufficientDriver` · new PTX: `CUDA_ERROR_UNSUPPORTED_PTX_VERSION` |

## Self-check

1. Why did the plain container with `NVIDIA_VISIBLE_DEVICES=all` in its environment get no GPU?
2. A team ships PTX only, built with CUDA 13.5, onto nodes with a 13.0 driver. What happens?
3. Why can a stale CDI spec make GPUs vanish after a MIG reconfiguration?

<details markdown="1"><summary>Answers</summary>

1. Only NVIDIA's runtime or hook reads that variable. The default runtime was runc, which ignores it.
2. Minor version compatibility needs SASS. Loading the newer PTX fails, as the lab's ISA-99.9 module did with
   `CUDA_ERROR_UNSUPPORTED_PTX_VERSION`.
3. The spec lists the devices that existed when it was generated. The refresh service does not handle MIG changes,
   so the names and device nodes in it no longer match.

</details>

## Sources

- NVIDIA Container Toolkit: Architecture Overview (libnvidia-container, the runtime hook, the runtime).
  <https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/arch-overview.html>
- NVIDIA Container Toolkit: Support for Container Device Interface (generation, `nvidia-cdi-refresh`, cdi mode).
  <https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/cdi-support.html>
- NVIDIA Container Toolkit: Specialized Configurations with Docker (`NVIDIA_VISIBLE_DEVICES`,
  `NVIDIA_DRIVER_CAPABILITIES`, `NVIDIA_REQUIRE_*`).
  <https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/docker-specialized.html>
- NVIDIA Container Toolkit: Installation guide.
  <https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html>; releases (v1.20.2,
  2026-11-17) <https://github.com/NVIDIA/nvidia-container-toolkit/releases>
- NVIDIA: CUDA Compatibility (why, minor version compatibility, forward compatibility, FAQ).
  <https://docs.nvidia.com/deploy/cuda-compatibility/index.html>
- NVIDIA: CUDA on WSL User Guide. <https://docs.nvidia.com/cuda/wsl-user-guide/index.html>
- NVIDIA: nvidia-smi documentation (KMD Version and CUDA UMD Version).
  <https://docs.nvidia.com/deploy/nvidia-smi/index.html>
- NVIDIA: CUDA C++ Best Practices Guide (cubin and PTX compatibility, PTX JIT).
  <https://docs.nvidia.com/cuda/cuda-c-best-practices-guide/index.html>
- NVIDIA k8s-device-plugin README (`DEVICE_LIST_STRATEGY`). <https://github.com/NVIDIA/k8s-device-plugin>
- NVIDIA GPU Operator: overview and installation (`driver.enabled`).
  <https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/latest/overview.html>
- Docker Docs: GPU support in Docker Desktop for Windows. <https://docs.docker.com/desktop/features/gpu/>
- CNCF: Container Device Interface README (engine support, Docker 28.2.0 default, containerd `enable_cdi`).
  <https://github.com/cncf-tags/container-device-interface>
- CNCF: Container Device Interface specification.
  <https://github.com/cncf-tags/container-device-interface/blob/main/SPEC.md>
- Handbook lab: `labs/24-gpu/run-h2.sh` and `h2_cuda.py`, runs 1 and 2 on 2026-12-05 (Docker Desktop 29.10.1, driver
  621.47; `nvidia/cuda` 11.8.0, 12.9.1 and 13.5.0 base images, `python:3.14.10-slim` and the PyTorch image by digest).
