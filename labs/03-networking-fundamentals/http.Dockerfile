# Image for the A14 HTTP lab: nginx with HTTP/2 and HTTP/3, curl with HTTP/3 (OpenSSL 3.5's own QUIC
# stack + nghttp3, a backend curl labels experimental), nghttp2 client tools, openssl, tcpdump and iproute2 (for namespaces and netem).
# Built locally by run-a14.sh; nothing is pulled at lab run time after the first build.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      nginx curl nghttp2-client openssl ca-certificates iproute2 iptables tcpdump procps python3 \
 && rm -rf /var/lib/apt/lists/*
