# Image for the A17 packet-capture lab: tcpdump, tshark (Wireshark's command-line tool), nginx with
# HTTP/2, curl, openssl, iproute2 and Python. Built locally by run-a17.sh.
FROM debian:trixie-slim
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      tcpdump tshark nginx curl openssl ca-certificates iproute2 iptables iputils-ping ethtool python3 procps \
 && rm -rf /var/lib/apt/lists/*
