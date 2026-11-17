# Lab image for A12 (DNS): BIND as the authoritative server, Unbound as the recursive resolver,
# dig for queries, and Debian's glibc so that stub-resolver behaviour (timeouts, search domains)
# matches most Linux servers. Built by run-a12.sh; nothing is published.
FROM debian:trixie-slim
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bind9 unbound dnsutils iproute2 iptables tcpdump procps python3 ca-certificates \
 && rm -rf /var/lib/apt/lists/*
