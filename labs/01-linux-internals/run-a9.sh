#!/usr/bin/env bash
# A9 lab: resource limits and sysctls. Part 1 runs inside one privileged container (its sysctl writes are
# all in the container's own network namespace); part 2 asks Docker which sysctls and limits a container
# may set. Needs only Docker.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
IMG=handbook-tuning-lab:1
docker image inspect "$IMG" >/dev/null 2>&1 || docker build -t "$IMG" -f "$SRC/tuning.Dockerfile" "$SRC"
docker run --rm --privileged -v "$SRC:/lab:ro" "$IMG" bash /lab/a9-tuning.sh
rc=$?

printf '\n========== 7. What a container may set (docker run --sysctl and --ulimit) ==========\n'
p=0; f=0
docker version --format '  Docker {{.Server.Version}}'
d=$(docker run --rm "$IMG" sh -c 'echo "soft $(ulimit -Sn), hard $(ulimit -Hn); somaxconn $(sysctl -n net.core.somaxconn)"')
echo "  default container: nofile $d"
s=$(docker run --rm --sysctl net.core.somaxconn=1024 --sysctl net.ipv4.ip_local_port_range="20000 50000" "$IMG" \
     sh -c 'echo "somaxconn $(sysctl -n net.core.somaxconn), port range $(sysctl -n net.ipv4.ip_local_port_range | tr "\t" " ")"')
echo "  --sysctl net.core.somaxconn=1024 --sysctl net.ipv4.ip_local_port_range: $s"
g=$(docker run --rm --sysctl fs.file-max=100000 "$IMG" true 2>&1 | head -1)
echo "  --sysctl fs.file-max=100000: $g"
u=$(docker run --rm --ulimit nofile=4096:8192 "$IMG" sh -c 'echo "soft $(ulimit -Sn), hard $(ulimit -Hn)"')
echo "  --ulimit nofile=4096:8192: $u"
if echo "$s" | grep -q 'somaxconn 1024, port range 20000 50000' && echo "$g" | grep -q 'not allowed' \
   && [ "$u" = "soft 4096, hard 8192" ]; then
  echo "  PASS: namespaced sysctls were accepted per container, a global one was refused, and nofile was set per container"
else
  echo "  FAIL: docker sysctl/ulimit behaviour not as expected"; rc=1
fi
exit $rc
