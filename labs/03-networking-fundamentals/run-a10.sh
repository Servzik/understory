#!/usr/bin/env bash
# Run the A10 namespace lab inside a throwaway privileged container. Needs only Docker.
# The container is removed afterwards; your machine's network is not touched.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
MSYS_NO_PATHCONV=1 docker run --rm --privileged -v "$SRC:/lab:ro" nicolaka/netshoot:v0.9 bash /lab/a10-routing-nat.sh
