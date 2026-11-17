# Image for the A8 lab: bpftrace (with the host kernel's BTF), perf, strace, sysstat, gcc and Python.
# Run privileged with /sys/kernel/debug mounted (see run-a8.sh).
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends bpftrace linux-perf strace sysstat procps gcc libc6-dev python3 \
 && rm -rf /var/lib/apt/lists/*
