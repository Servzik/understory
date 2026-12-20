#!/usr/bin/env bash
# Run the A18 numbers lab (simulations plus one real server measurement) in a throwaway container.
# It reuses the A15 image, which already has Python; no privileges or network namespaces are needed.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
IMAGE=handbook-lb-lab:1
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  MSYS_NO_PATHCONV=1 docker build -t "$IMAGE" -f "$SRC/lb.Dockerfile" "$SRC"
fi
MSYS_NO_PATHCONV=1 docker run --rm -v "$SRC:/lab:ro" "$IMAGE" python3 /lab/a18-numbers.py
