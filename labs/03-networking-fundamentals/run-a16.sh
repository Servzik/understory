#!/usr/bin/env bash
# Build the VPN/firewall lab image (once) and run the A16 lab in a throwaway privileged container.
# WireGuard needs the module in the host kernel (present in Docker Desktop's WSL2 kernel and most
# Linux distributions since 5.6).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
IMAGE=handbook-vpn-lab:1
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  MSYS_NO_PATHCONV=1 docker build -t "$IMAGE" -f "$SRC/vpn.Dockerfile" "$SRC"
fi
MSYS_NO_PATHCONV=1 docker run --rm --privileged -v "$SRC:/lab:ro" "$IMAGE" bash /lab/a16-vpn-fw.sh
