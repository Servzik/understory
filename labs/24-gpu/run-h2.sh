#!/usr/bin/env bash
# H2 lab: how a container sees a GPU, and what breaks between driver and CUDA versions.
# On the authoring machine (Windows 11, Docker Desktop with WSL 2) Docker Desktop provides the NVIDIA Container
# Toolkit pieces itself: a CDI specification and an "nvidia" runtime. The script reads them, starts the same image
# eight ways, splits what the image ships from what the host injects, runs three CUDA runtime versions against one
# driver, and makes the driver refuse PTX it cannot compile. On a Linux host with the toolkit installed the device
# nodes and paths differ (/dev/nvidia*, /usr/lib/x86_64-linux-gnu); the checks print what they find.
# Needs Docker with GPU support and an NVIDIA GPU. About 2 minutes after the images are pulled (about 11 GB, mostly
# the PyTorch image that H1 already uses).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
TORCH=pytorch/pytorch:2.15.0-cuda13.4-cudnn9-runtime@sha256:5f6c9c16762d03d5ca9ea48395a7a46e5ce318e0d6cc4c980d3a336e400c4a05
PY=python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
ALP=alpine:3.22
declare -A CUDA=(
  [11.8]=nvidia/cuda:11.8.0-base-ubuntu22.04@sha256:f895871972c1c91eb6a896eee68468f40289395a1e58c492e1be7929d0f8703b
  [12.9]=nvidia/cuda:12.9.1-base-ubuntu24.04@sha256:29e5e3425e2e0f5a4e97c9fb4695ba4887cd78210a43cf94c3bcafc6ab01c5e6
  [13.5]=nvidia/cuda:13.5.0-base-ubuntu24.04@sha256:8c30b31b13a97ee353c21e666b227dea44f4331d38a221f257de70fc04b437d0
)
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info >= (3, 8)' >/dev/null 2>&1 && { PYH=$p; break; }; done
TS=$(date +%Y%m%d-%H%M%S)
O=out/h2-$TS
mkdir -p "$O/libs" "$O/compat"
LAB=$(winpath "$HERE")
RES=$O/results.txt
: > "$RES"
put() { printf '%s=%s\n' "$1" "$2" >> "$RES"; }

echo "== 1. what the engine offers"
docker info 2>/dev/null | tr -d '\r' | grep -A3 -i "^ Runtimes\|Discovered Devices\|CDI spec" | tee "$O/docker-info.txt" | sed 's/^/  /'
put runtimes "$(docker info --format '{{range $k, $v := .Runtimes}}{{$k}} {{end}}' | tr -d '\r')"
put cdi_devices "$(grep -o 'cdi: [^ ]*' "$O/docker-info.txt" | cut -d' ' -f2 | tr '\n' ' ')"

echo "== 2. the CDI specification for nvidia.com/gpu"
for d in /run/cdi /etc/cdi /var/run/cdi; do
  docker run --rm -v "$d:/x:ro" $ALP sh -c 'cat /x/nvidia*.yaml /x/nvidia*.json 2>/dev/null' > "$O/cdi-spec.yaml" || true
  [ -s "$O/cdi-spec.yaml" ] && { put cdi_dir "$d"; break; }
done
if [ -s "$O/cdi-spec.yaml" ]; then
  put cdi_device_nodes "$(grep -A0 '^\s*- path: /dev' "$O/cdi-spec.yaml" | sed 's/.*path: //' | tr '\n' ' ')"
  put cdi_mounts "$(grep -c 'hostPath:' "$O/cdi-spec.yaml" || true)"
  put cdi_hooks "$(grep -A5 'hookName:' "$O/cdi-spec.yaml" | grep -o 'create-symlinks\|update-ldcache\|enable-cuda-compat\|disable-device-node-modification\|chmod' | tr '\n' ' ')"
  put cdi_env "$(sed -n '/^containerEdits:/,/^[a-z]/p' "$O/cdi-spec.yaml" | grep -o 'NVIDIA_[A-Z_]*=[a-z]*' | sed -n 1p)"
  sed -n '1,45p' "$O/cdi-spec.yaml" | sed 's/^/  /'
  echo "  ... ($(wc -l < "$O/cdi-spec.yaml") lines in all)"
fi

echo "== 3. one image, eight ways of starting it"
PROBE='echo "dev=$(ls /dev/dxg /dev/nvidia* 2>/dev/null | tr "\n" " ")"; echo "libcuda=$(ldconfig -p | grep -c "libcuda.so.1")"; echo "mounts=$(grep -c "/usr/lib/wsl\|nvidia" /proc/self/mountinfo)"; echo "visible=$NVIDIA_VISIBLE_DEVICES"; echo "smi=$(nvidia-smi -L 2>/dev/null | sed -n 1p | cut -c1-40)"; python -c "import torch; print(\"torch=%s\" % torch.cuda.is_available())" 2>/dev/null'
while IFS='|' read -r key args; do
  out=$(docker run --rm $args $TORCH sh -c "$PROBE" 2>&1 | tr -d '\r') && rc=0 || rc=$?
  echo "  $key [$args] rc=$rc: $(echo "$out" | tr '\n' ' ')"
  echo "$out" | sed "s/^/${key}_/" >> "$RES"; put "${key}_rc" "$rc"
done <<'EOF'
A_none|
B_gpus|--gpus all
C_cdi|--device nvidia.com/gpu=all
D_runtime|--runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all
E_runtime_require|--runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all -e NVIDIA_REQUIRE_CUDA=cuda>=99.0
F_gpus_require|--gpus all -e NVIDIA_REQUIRE_CUDA=cuda>=99.0
G_runtime_utility|--runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all -e NVIDIA_DRIVER_CAPABILITIES=utility
H_gpus_utility|--gpus all,capabilities=utility
EOF
put image_env "$(docker image inspect $TORCH --format '{{range .Config.Env}}{{println .}}{{end}}' | grep '^NVIDIA_' | tr '\n' ' ')"

echo "== 4. what the image ships and what the host injects"
put image_cudart "$(docker run --rm $TORCH sh -c 'find / -xdev -name "libcudart.so*" 2>/dev/null | wc -l')"
put image_libcuda "$(docker run --rm $TORCH sh -c 'find / -xdev -name "libcuda.so*" 2>/dev/null | wc -l')"
put gpu_libcuda_path "$(docker run --rm --gpus all $TORCH sh -c 'ldconfig -p | grep "libcuda.so.1 " | sed "s/.*=> //"' | tr -d '\r')"
put gpu_smi_link "$(docker run --rm --gpus all $TORCH sh -c 'readlink /usr/bin/nvidia-smi' | tr -d '\r')"
grep '^image_\|^gpu_' "$RES" | sed 's/^/  /'

echo "== 5. three CUDA runtimes against one driver"
for v in 11.8 12.9 13.5; do
  docker run --rm -v "$LAB:/lab" "${CUDA[$v]}" sh -c 'cp /usr/local/cuda/lib64/libcudart.so.*.*.* /lab/'"$O"'/libs/'
  echo "  image $v: NVIDIA_REQUIRE_CUDA starts with $(docker image inspect "${CUDA[$v]}" --format '{{range .Config.Env}}{{println .}}{{end}}' | grep '^NVIDIA_REQUIRE_CUDA' | cut -c21-60)..."
done
docker run --rm -v "$LAB:/lab" "${CUDA[13.5]}" sh -c 'cp -L /usr/local/cuda/compat/libcuda.so.1 /lab/'"$O"'/compat/ && ls /usr/local/cuda/compat/ | grep "libcuda.so.[0-9]*\.[0-9]"' | sed 's/^/  compat package: /'
for f in "$O"/libs/libcudart.so.*; do
  j=$(docker run --rm --gpus all -v "$LAB:/lab" -w /lab $PY python h2_cuda.py runtime "/lab/$f" | tr -d '\r')
  echo "  with GPU:    $j"; put "rt_$(basename "$f")" "$j"
done
j=$(docker run --rm -v "$LAB:/lab" -w /lab $PY python h2_cuda.py runtime "/lab/$(ls "$O"/libs/libcudart.so.13.* | sed -n 1p)" | tr -d '\r')
echo "  without GPU: $j"; put rt_nogpu "$j"

echo "== 6. the driver refuses what it cannot compile"
j=$(docker run --rm --gpus all -v "$LAB:/lab" -w /lab $PY python h2_cuda.py ptx | tr -d '\r'); echo "  $j"; put ptx "$j"
j=$(docker run --rm --gpus all -v "$LAB:/lab" -w /lab $PY python -c "
import ctypes, json
from ctypes import byref, c_int, c_char_p
cu = ctypes.CDLL('/lab/$O/compat/libcuda.so.1'); rc = cu.cuInit(0); s = c_char_p(); cu.cuGetErrorName(rc, byref(s))
print(json.dumps({'compat_cuInit': s.value.decode()}))" | tr -d '\r'); echo "  forward-compatibility libcuda from the 13.5 image: $j"; put compat "$j"

"$PYH" - "$RES" <<'PYEOF' > "$O/checks.txt"
import json, sys
r = {}
for line in open(sys.argv[1], encoding='utf-8'):
    if '=' in line:
        k, v = line.rstrip('\n').split('=', 1); r[k] = v
def check(cond, msg): print(('PASS ' if cond else 'FAIL ') + msg)
v = lambda k: r.get(k, '')
check('nvidia' in v('runtimes') and 'nvidia.com/gpu=all' in v('cdi_devices'),
      'the engine offers an "nvidia" runtime (%s) and the CDI device nvidia.com/gpu=all (%s)' % (v('runtimes').strip(), v('cdi_devices').strip()))
check(v('cdi_device_nodes').strip() != '' and int(v('cdi_mounts') or 0) > 20 and 'update-ldcache' in v('cdi_hooks'),
      'the CDI spec (%s) injects device nodes [%s], %s read-only mounts and hooks [%s], and sets %s'
      % (v('cdi_dir'), v('cdi_device_nodes').strip(), v('cdi_mounts'), v('cdi_hooks').strip(), v('cdi_env')))
check(v('A_none_dev') == '' and v('A_none_libcuda') == '0' and v('A_none_torch') == 'False' and 'NVIDIA_VISIBLE_DEVICES=all' in v('image_env'),
      'no flag: no device, no libcuda, torch.cuda False, although the image sets %s (with runc the variables do nothing)' % v('image_env').strip())
same = [(v(k + '_dev'), v(k + '_mounts'), v(k + '_visible'), v(k + '_torch')) for k in ('B_gpus', 'C_cdi', 'D_runtime')]
check(len(set(same)) == 1 and same[0][3] == 'True' and same[0][0] != '',
      '--gpus all, --device nvidia.com/gpu=all and --runtime nvidia give the same container: device %s, %s driver mounts, NVIDIA_VISIBLE_DEVICES=%s, torch.cuda %s'
      % same[0])
check(v('E_runtime_require_torch') == 'True' and v('F_gpus_require_torch') == 'True',
      'NVIDIA_REQUIRE_CUDA=cuda>=99.0 did not stop either container (rc %s and %s): this injection path did not evaluate the requirement'
      % (v('E_runtime_require_rc'), v('F_gpus_require_rc')))
check(v('G_runtime_utility_libcuda') == '1' and v('H_gpus_utility_libcuda') == '1' and v('G_runtime_utility_mounts') == v('B_gpus_mounts'),
      'capabilities=utility still injected libcuda and all %s mounts: the spec has one device, "all", with every library' % v('B_gpus_mounts'))
check(int(v('image_cudart') or 0) > 0 and v('image_libcuda') == '0' and v('gpu_libcuda_path') != '',
      'the image ships the CUDA runtime (%s libcudart files) but no driver (%s libcuda files); the host injects libcuda.so.1 from %s'
      % (v('image_cudart'), v('image_libcuda'), v('gpu_libcuda_path').rsplit('/', 1)[0]))
rts = {k: json.loads(x) for k, x in r.items() if k.startswith('rt_libcudart')}
ok = [x for x in rts.values() if x['malloc_1mib'] == 'cudaSuccess' and x['device_count'] == 1]
check(len(rts) == 3 and len(ok) == 3 and len({x['driver_version'] for x in ok}) == 1,
      'runtimes %s all ran on the driver that reports %s (backward compatibility)'
      % (', '.join(str(x['runtime_version']) for x in sorted(ok, key=lambda x: x['runtime_version'])), ok[0]['driver_version'] if ok else '?'))
ng = json.loads(v('rt_nogpu') or '{}')
check(ng.get('device_count_rc') == 'cudaErrorInsufficientDriver' and ng.get('driver_version') == 0,
      'without the GPU flag the runtime reports %s with driver version %s: a missing driver looks like an old one'
      % (ng.get('device_count_rc'), ng.get('driver_version')))
p = json.loads(v('ptx') or '{}'); m = p.get('module_load', {})
vals = list(m.values())
check(len(vals) == 3 and vals[0] == 'CUDA_SUCCESS' and vals[1] == 'CUDA_ERROR_UNSUPPORTED_PTX_VERSION' and vals[2] != 'CUDA_SUCCESS',
      'on %s the driver JIT-compiled older PTX, refused a newer PTX ISA (%s) and refused PTX for a newer architecture (%s)'
      % (p.get('device_capability'), vals[1] if len(vals) > 1 else '?', vals[2] if len(vals) > 2 else '?'))
c = json.loads(v('compat') or '{}')
check(c.get('compat_cuInit', 'CUDA_SUCCESS') != 'CUDA_SUCCESS',
      'the forward-compatibility libcuda from the CUDA 13.5 image does not work here: cuInit -> %s' % c.get('compat_cuInit'))
PYEOF
echo; sed 's/^/  /' "$O/checks.txt"
pass=$(grep -c '^PASS' "$O/checks.txt" || true); fail=$(grep -c '^FAIL' "$O/checks.txt" || true)
echo; echo "$pass passed, $fail failed (results in $O)"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
