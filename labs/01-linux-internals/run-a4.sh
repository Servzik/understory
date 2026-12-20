#!/usr/bin/env bash
# A4 lab: a container built by hand. Exports a busybox root filesystem from Docker, then runs
# a4-container.sh in a privileged container that creates namespaces and cgroups itself.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
IMG=handbook-linux-lab:1
docker image inspect "$IMG" >/dev/null 2>&1 || docker build -t "$IMG" -f "$SRC/linux.Dockerfile" "$SRC"
WORK="$(mktemp -d)"; WSRC="$WORK"; command -v cygpath >/dev/null 2>&1 && WSRC="$(cygpath -w "$WORK")"
for i in 1 2 3; do docker pull -q busybox:1.37.0 >/dev/null && break; sleep 3; done
id=$(docker create busybox:1.37.0)
docker export "$id" -o "$WSRC/rootfs.tar"; docker rm "$id" >/dev/null
docker run --rm --privileged --cgroupns=private -v "$SRC:/lab:ro" -v "$WSRC:/work" "$IMG" bash /lab/a4-container.sh
rc=$?
rm -rf "$WORK"
exit $rc
