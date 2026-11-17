# Tool image for the containers labs: Python (to read OCI JSON and hash blobs), tar, attr tools.
# Built locally by run-c1.sh.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 attr procps \
 && rm -rf /var/lib/apt/lists/*
