# Image for the A15 load-balancing lab: HAProxy, nginx, curl, socat (HAProxy runtime API), Python
# (backends and load generator), iproute2, iptables and tcpdump. Built locally by run-a15.sh.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      haproxy nginx curl socat python3 iproute2 iptables tcpdump procps ca-certificates \
 && rm -rf /var/lib/apt/lists/*
