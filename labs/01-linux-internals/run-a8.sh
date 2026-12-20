#!/usr/bin/env bash
# A8 lab: performance tools and eBPF in a privileged container. Needs only Docker and a kernel with BTF
# (Docker Desktop's WSL2 kernel has it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
IMG=handbook-perf-lab:1
docker image inspect "$IMG" >/dev/null 2>&1 || docker build -t "$IMG" -f "$SRC/perf.Dockerfile" "$SRC"
docker run --rm --privileged -v /sys/kernel/debug:/sys/kernel/debug -v "$SRC:/lab:ro" "$IMG" bash /lab/a8-perf.sh
