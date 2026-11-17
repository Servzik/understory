# Image for the A16 VPN and firewall lab: WireGuard tools (the kernel module comes from the host),
# nftables, conntrack, iproute2, ping, tcpdump, curl and Python. Built locally by run-a16.sh.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      wireguard-tools nftables conntrack iproute2 iputils-ping tcpdump curl python3 procps \
 && rm -rf /var/lib/apt/lists/*
