#!/usr/bin/env bash
# A7 lab: file systems and I/O, on small ext4 file systems in loop devices inside a privileged container.
# A throwaway Docker volume holds the images so they sit on the VM's disk. Needs only Docker.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
IMG=handbook-io-lab:1
docker image inspect "$IMG" >/dev/null 2>&1 || docker build -t "$IMG" -f "$SRC/io.Dockerfile" "$SRC"
docker volume create a7data >/dev/null
docker run --rm --privileged -v "$SRC:/lab:ro" -v a7data:/data "$IMG" bash /lab/a7-io.sh
rc=$?
docker volume rm a7data >/dev/null
exit $rc
