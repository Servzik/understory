# Image for the A9 kernel-tuning lab: nftables and conntrack (to make the kernel track connections),
# iproute2 (ss, nstat), procps (sysctl), util-linux (prlimit, setpriv) and Python. Built by run-a9.sh.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends nftables conntrack iproute2 procps python3 \
 && rm -rf /var/lib/apt/lists/*
