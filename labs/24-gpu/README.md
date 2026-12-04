# Lab 24: a real GPU

Part H's measurements on real hardware. The authoring machine has one NVIDIA GeForce RTX 4070 Laptop GPU (8 GB
GDDR6, PCIe Gen 4 x8), reached from Docker Desktop's WSL 2 backend with `docker run --gpus all` (`DECISIONS.md`
D-017). One consumer GPU cannot show multi-GPU links, NVSwitch, MIG or data-centre clocks; those stay documentation,
and Kubernetes GPU scheduling is simulated in `labs/16-simulated-gpu` (H3 to H7). Read every number here as a
measurement of this card, useful for its ratios, not as a benchmark of any other GPU.

## Prerequisites

- An NVIDIA GPU with at least 6 GiB of memory and a driver that supports CUDA 13.4 (the authoring machine: driver
  621.47 on Windows 11).
- Docker with GPU support: Docker Desktop with the WSL 2 backend on Windows, or the NVIDIA Container Toolkit on Linux.
  Check with `docker run --rm --gpus all <image> nvidia-smi`.
- The image `pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime`, pinned by digest in the scripts (about 9.8 GB on disk).
- bash and Python 3 on the host (standard library only, to read the results).

## Part H1: the roofline of one GPU (`run-h1.sh`)

**Status: tested.** 10/10 checks on runs 1 and 2 of the final script on 2026-12-05. An earlier version failed one
check, because it bounded decoding by copy bandwidth, which is lower than read bandwidth. It now uses the
theoretical bandwidth.

```bash
bash labs/24-gpu/run-h1.sh   # about 1 minute once the image is pulled
```

What it does:

1. Prints what the driver reports from inside the container: `nvidia-smi --query-gpu=...` (name, driver, memory,
   PCIe generation and width, current and maximum, clocks, power limit, temperature) and `nvidia-smi topo -m`. On WSL
   that one prints that it is not supported and exits 3; the script records that.
2. Runs `h1_bench.py` in the PyTorch image:
   - the theoretical memory bandwidth from the CUDA device attributes;
   - copy and read bandwidth of device memory;
   - pinned host-to-device and device-to-host copies over PCIe;
   - FP16 and FP32 matrix multiplies;
   - `x @ W` for an 8192 x 8192 FP16 `W` at batch 1 to 1024;
   - a decode simulation: 24 such layers (3 GiB) applied in sequence at batch 1 to 256.
3. Checks ten relations:
   - copy bandwidth is 50 to 100% of theoretical;
   - PCIe is below a fifth of device memory bandwidth;
   - FP16 matmul is more than twice FP32;
   - batch 1 reaches under 5% of the matmul rate but streams weights at 80% or more of read bandwidth;
   - batch 8 costs under 1.5x batch 1;
   - batch 1024 reaches over 10x the TFLOPS of batch 1;
   - the knee of the sweep is within 2x of the ops:byte ratio;
   - decoding at batch 1 runs at 60 to 100% of the bandwidth bound;
   - batch 64 gives over 20x the tokens per second of batch 1.

Results go to `out/h1-<time>.json` and `out/h1-<time>-checks.txt`.

Break it:

1. Make `W` 2048 x 2048 (8 MiB, smaller than the 32 MiB L2 cache) and rerun the sweep at batch 1. The "bandwidth"
   now exceeds the DRAM's theoretical peak. Why?
2. Copy from pageable instead of pinned host memory (drop `.pin_memory()`) and compare PCIe throughput.
3. Turn on TF32 (`torch.backends.cuda.matmul.allow_tf32 = True`) and rerun the FP32 matmul. PyTorch's default here
   was `allow_tf32 False`, precision `highest`.

Clean up: `rm -rf labs/24-gpu/out`. The image stays until `docker image rm` removes it.

What you should now be able to explain: why decoding is bound by memory bandwidth, why batching is nearly free up
to the ops:byte ratio, why spec-sheet TFLOPS are not reached, and how far PCIe is from device memory.
