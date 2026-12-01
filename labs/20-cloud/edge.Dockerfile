# Lab image for D7 (DNS and edge analogues): BIND as an authoritative server that accepts dynamic updates (the
# "Route 53" side), Unbound as a caching resolver (what clients use), nginx with proxy_cache (a stand-in for a
# CloudFront edge cache), Python for the origin servers and the health checker, dig and nsupdate. Built by
# run-d7.sh; nothing is published.
FROM debian:trixie-slim
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
      bind9 bind9-utils dnsutils unbound nginx python3 curl procps iproute2 ca-certificates \
 && rm -rf /var/lib/apt/lists/*
