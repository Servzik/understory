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

## Part H2: driver, CUDA and the container toolkit (`run-h2.sh`)

**Status: tested.** 11/11 checks on runs 1 and 2 on 2026-12-05. An earlier run failed one check because the script
grepped too few lines of the CDI spec for hook names; fixed.

```bash
bash labs/24-gpu/run-h2.sh   # about 2 minutes once the images are pulled
```

Extra images, pinned by digest in the script: `nvidia/cuda` 11.8.0, 12.9.1 and 13.5.0 base images (0.3 to 0.8 GB
each), `python:3.14.10-slim` and `alpine:3.22`.

What it does:

1. Prints the runtimes and CDI devices the Docker engine offers, and reads the CDI spec for `nvidia.com/gpu` from
   `/run/cdi`, `/etc/cdi` or `/var/run/cdi`: device nodes, mounts, hooks, environment.
2. Starts the PyTorch image eight ways:
   - no flag;
   - `--gpus all`;
   - the CDI device;
   - `--runtime nvidia`;
   - two with an impossible `NVIDIA_REQUIRE_CUDA`;
   - two asking for the `utility` capability only.

   For each it records device nodes, driver mounts, `NVIDIA_VISIBLE_DEVICES`, `nvidia-smi` and `torch.cuda`.
3. Counts the CUDA runtime and driver libraries inside the image, and where `libcuda.so.1` and `nvidia-smi` resolve
   with a GPU.
4. Copies `libcudart` out of three CUDA base images and runs each in a plain Python container with `h2_cuda.py`:
   driver and runtime versions, device count, a 1 MiB allocation; once more without a GPU.
5. Loads three hand-written PTX modules through `libcuda` (older ISA, impossible ISA, newer architecture), and tries
   the forward-compatibility `libcuda` shipped in the CUDA 13.5 image.

Results go to `out/h2-<time>/`: `results.txt`, `checks.txt`, the CDI spec and the copied libraries.

Break it:

1. Rerun step 2 with `--runtime nvidia -e NVIDIA_VISIBLE_DEVICES=nvidia.com/gpu=all`.
2. On a Linux host with the NVIDIA Container Toolkit, run the script and compare the CDI spec: one device node per GPU
   plus `/dev/nvidiactl` and `/dev/nvidia-uvm`, libraries from the host's library directory.
3. Set `LD_LIBRARY_PATH` to the copied compat folder before running `h2_cuda.py runtime` and explain the result.

What you should now be able to explain: what a GPU container's image contains and what the host injects, the two
injection paths and what each does with `NVIDIA_*` variables, and the CUDA compatibility rules with the error each
mismatch produces.


## Part H8: what a GPU-hour costs (`run-h8.sh`)

**Status: tested.** 5/5 checks on runs 1 and 2 on 2026-12-05. The first attempt failed when the AWS pricing page
reset the connection; the fetch now retries with a pause.

```bash
bash labs/24-gpu/run-h8.sh   # internet only, no GPU, no cloud account; about 30 seconds
```

What it does:

1. Fetches public prices: the Azure Retail Prices API for `Standard_ND96isr_H100_v5` in `eastus`, the AWS Capacity
   Blocks for ML pricing page, and the AWS Spot Instance Advisor data.
2. Runs `h8_cost.py`: per-GPU-hour prices and discounts; an upper bound on decode tokens per second and the cost per
   million tokens for an 8B and a 70B model at several batch sizes (bandwidth roofline, H1); and spot break-even
   interruption rates for several checkpoint intervals and job sizes.

Results go to `out/h8-<timestamp>/`: the fetched files, `prices.json` and `report.txt`. Every number after the fetch
is computed, not measured, and the prices are those of the day the script runs.

## Part H9: training I/O and all-reduce traffic (`run-h9.sh`)

**Status: tested.** 8/8 checks on runs 1 and 2 on 2026-12-05.

```bash
bash labs/24-gpu/run-h9.sh   # NVIDIA GPU, Docker with --gpus, the PyTorch image; about 3 minutes
```

What it does, with `h9_train.py` in the PyTorch image (`--shm-size=8g`, which DataLoader workers need):

1. **Data starvation.** A small CNN training step at batch 64, first on a batch already on the GPU, then fed by a
   Dataset that spends CPU time per sample, with `num_workers` 0, 1, 2, 4, 8 and 16 and with `pin_memory`.
2. **Checkpoints.** A model and Adam state of 3 GiB: a blocking `torch.save`, then a copy to CPU memory followed by a
   background write while training steps continue.
3. **All-reduce traffic.** 2, 4 and 8 processes with the gloo backend all-reduce 64 MiB five times, and the loopback
   interface's transmit counter is compared with the ring formula 2(n−1)/n × size per rank.
4. Young's checkpoint interval for several job MTBFs, computed from the measured costs.

The all-reduce part runs on CPU: one GPU cannot show NCCL between GPUs. The traffic pattern is the same one NCCL's
ring algorithm creates; the speeds are not.

## Part H10: throttling, stragglers and a safe drain (`run-h10.sh`)

**Status: tested.** 11/11 checks on runs 1 and 2 of the final script on 2026-12-05. A first version failed two checks
because the training workers were bare pods, which `kubectl drain` refuses to evict without `--force`; they are now a
StatefulSet.

```bash
bash labs/24-gpu/run-h10.sh   # NVIDIA GPU, Docker, kind; about 5 minutes
KEEP=1 bash labs/24-gpu/run-h10.sh
```

What it does:

1. Reads the ECC and remapped-row fields, then runs H5's full-GPU kernel (`labs/16-simulated-gpu/h5_share.py`) for
   about a minute while `nvidia-smi` samples clocks, power, temperature and every clock event (throttle) reason every
   500 ms.
2. Runs `h10_straggler.py`: 8 gloo processes with 40 ms of compute per step and an all-reduce, first with no slow
   rank, then with rank 5 at 80 ms; reports per-rank compute, step and wait times.
3. On a kind cluster with two KWOK GPU nodes: a 4-worker StatefulSet on `gpu-a` under a PodDisruptionBudget with
   `maxUnavailable: 0`; cordons the node, starts a new GPU pod, tries a drain, relaxes the budget, drains again.

The lab GPU is a GeForce card under WSL 2: no ECC, no kernel log, so Xids and ECC events cannot be produced here.

## Part H13: training and inference sharing one GPU (`run-h13.sh`)

**Status: tested.** 5/5 checks on runs 1 and 2 of the final script on 2026-12-05. A first version measured only
batch-1 inference and expected sharing to hurt it; it did not (its tail latency was slightly lower when shared), so
the script now measures a light and a heavy inference load.

```bash
bash labs/24-gpu/run-h13.sh   # NVIDIA GPU, Docker with --gpus, the PyTorch image; about 3 minutes
```

`h13_mix.py` runs a training-like loop (back-to-back FP16 8192×8192 matrix products) and an inference-like service
(16 FP16 2048×2048 layers at a fixed 100 requests per second). The script measures training alone, then light (batch 1)
and heavy (batch 512) inference, each alone and then sharing the GPU with training, started at the same moment.

## Part H14: an LLM serving engine on the lab GPU (`run-h14.sh`)

**Status: tested.** 7/7 checks on runs 1 and 2 of the final script on 2026-12-05. The first run (which also downloaded
the weights) produced every measurement, then stopped before its checks because a `grep` with no match ended the
script; the greps are now allowed to find nothing.

```bash
bash labs/24-gpu/run-h14.sh   # NVIDIA GPU with 8 GB, Docker; about 1 minute after the first run
```

Needs about 10 GB (compressed) for the `vllm/vllm-openai` v0.34.0 image, pinned by digest, and about 1 GB for the
weights of `Qwen/Qwen2.5-0.5B-Instruct` (Apache-2.0), pinned to a Hugging Face revision and cached in the Docker volume
`hf-cache`. The server listens on 127.0.0.1:18000 only.

What it does:

1. Starts vLLM's OpenAI-compatible server with `--max-model-len 4096 --gpu-memory-utilization 0.6`, waits for
   `/health`, and saves the start-up log lines about weights, KV cache, CUDA graphs and engine initialisation.
2. Runs `h14_client.py`: lists models, asks a chat question, streams 128 tokens (time to first token, time per output
   token), sends 1, 8 and 32 concurrent requests that each generate exactly 128 tokens, and lists the metric names on
   `/metrics`.
3. Reads GPU memory while serving, then removes the container.

## Part H15: inference performance with vLLM (`run-h15.sh`)

**Status: tested.** 9/9 checks on runs 1 and 2 of the final script on 2026-12-05. Development runs changed three
things: rates up to 32 requests per second did not reach the GPU's prefill capacity (now 8 to 256), a memory share
of 0.25 left no room for any KV-cache block after CUDA graphs (now 0.33), and a check that expected a two-fold
latency spread under preemption was replaced by the preemption count itself.

```bash
bash labs/24-gpu/run-h15.sh   # as H14; about 8 minutes
```

Same image, model and weight cache as H14. `h15_bench.py` is the load generator: open-loop Poisson arrivals at a
fixed rate, or a burst of N requests at once, each a streamed completion; it reports time-to-first-token and
total-time percentiles, generated tokens per second, and vLLM's queue-time and preemption counters over the run.

What it does:

1. **A.** Default server (`--max-model-len 4096 --gpu-memory-utilization 0.6`): reconciles vLLM's KV-cache token
   count with the model's configuration, then sends 1,175-token prompts for 64 output tokens at 8, 64, 128 and 256
   requests per second for 15 seconds each, and a burst of 32 short requests.
2. **B.** Small KV cache (`--max-model-len 2048 --gpu-memory-utilization 0.33`): 64 requests at once, each about 830
   prompt tokens and 1,000 output tokens.
3. **C.** FP8 weights (`--quantization fp8`): weight memory, KV-cache tokens, the 32-request burst, and one chat
   question.
4. **D.** Sizing for Qwen2.5-7B and 72B from their published configurations (computed).

## Part H19: distributed training basics (`run-h19.sh`)

**Status: tested.** 12/12 checks on runs 1 and 2 of the final script on 2026-12-20.

```bash
bash labs/24-gpu/run-h19.sh   # Docker and the PyTorch image; no GPU; about 1 minute
```

CPU processes with the gloo backend, started by `torchrun --standalone`. The programming model is that of a GPU job;
the speeds are not.

1. `h19_ddp.py`, pass or fail: what `torchrun` puts in each worker's environment; DDP's averaged gradient against one
   process with the whole batch; two sub-groups; `DistributedSampler` with and without `set_epoch`; a rank with fewer
   batches (the others time out, then `join()` fixes it); two ranks calling different collectives, with and without
   `TORCH_DISTRIBUTED_DEBUG=DETAIL`.
2. Step time with and without gradient synchronisation at 1, 2, 4 and 8 workers, run alone because it is timed.

## Part H20: one worker stops (`run-h20.sh`)

**Status: tested.** 17/17 checks on runs 1 and 2 of the final script on 2026-12-20. An earlier version passed 15/17 and
then 17/17: two checks included the time Python needs to start, which was about 20 seconds longer while the laptop was
busy. The script now measures "new workers exist" and "training again" separately.

```bash
bash labs/24-gpu/run-h20.sh   # Docker and the PyTorch image; no GPU; about 7 minutes
```

Eight workers train a small model and save a checkpoint every 20 steps. `h20_drill.py` runs one drill: it starts
`h20_train.py` under `torchrun` with a fault, optionally watches the heartbeats and kills the worker it names, and prints
the timeline. A step is 50 ms of mostly padding, and the process group timeout is 15 seconds.

1. Timed drills, one at a time: no fault, SIGKILL, SIGSTOP, SIGSTOP with `--shutdown-timeout 5`, SIGSTOP with the
   watchdog, a blocked training thread with the watchdog.
2. Pass-or-fail drills, three at a time: restore with and without the optimiser state, with a warm-up pass, and without
   a checkpoint; a worker killed while saving, with and without atomic writing; a damaged checkpoint; a bug that comes
   back on every attempt; and `h20_store.py`, ten restarts with each of three store settings.

The scripts set `TORCH_DISABLE_SHARE_RDZV_TCP_STORE=1` for the drills, because with PyTorch 2.15.0's defaults no restart
formed its process group here (0 of 10 in both runs).

## Part H21: training SLOs and LoRA (`run-h21.sh`)

**Status: tested.** 9/9 checks on runs 1 and 2 of the final script on 2026-12-20. The first version simulated 64 nodes,
far too few for its jobs, so its queue times meant nothing; it now has 448.

```bash
bash labs/24-gpu/run-h21.sh   # Docker and the PyTorch image; no GPU; about 2 minutes
```

1. `h21_slo.py`: 30 simulated days of jobs (seeded), and the service levels computed from them.
2. `h21_lora.py`: a small transformer learns one task and is adapted to a second, with full fine-tuning and with LoRA
   written out in ten lines; trainable parameters, checkpoint sizes, step time, loss, and merging (measured on the CPU).
