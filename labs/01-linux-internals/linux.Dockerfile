# Image for the Part A Linux labs: process and memory tools, strace, tini, capsh, iproute2, Python and a
# C compiler for small test programs. Built locally by the run-*.sh scripts.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      procps psmisc strace tini python3 gcc libc6-dev util-linux libcap2-bin iproute2 \
 && rm -rf /var/lib/apt/lists/*
