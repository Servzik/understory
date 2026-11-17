#!/usr/bin/env bash
# A6 lab: systemd as PID 1 in a privileged container (private cgroup namespace), then a6-systemd.sh
# inside it. Needs only Docker.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
IMG=handbook-systemd-lab:1
docker image inspect "$IMG" >/dev/null 2>&1 || docker build -t "$IMG" -f "$SRC/systemd.Dockerfile" "$SRC"
id=$(docker run -d --privileged --cgroupns=private --tmpfs /run --tmpfs /run/lock -v "$SRC:/lab:ro" "$IMG")
for i in $(seq 1 30); do
  st=$(docker exec "$id" systemctl is-system-running 2>/dev/null); case "$st" in running|degraded) break;; esac; sleep 0.5
done
docker exec "$id" bash /lab/a6-systemd.sh
rc=$?
docker rm -f "$id" >/dev/null
exit $rc
