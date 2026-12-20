#!/usr/bin/env bash
# Build the DNS lab image (once) and run the A12 lab in a throwaway privileged container.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
IMAGE=handbook-dns-lab:1
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  MSYS_NO_PATHCONV=1 docker build -t "$IMAGE" -f "$SRC/dns.Dockerfile" "$SRC"
fi
MSYS_NO_PATHCONV=1 docker run --rm --privileged -v "$SRC:/lab:ro" "$IMAGE" bash /lab/a12-dns.sh
