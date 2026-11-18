# Tool image for the C2 runtimes lab: runc (Debian's package), jq to edit the OCI runtime spec,
# procps for ps, util-linux for nsenter and lsns. Built locally by run-c2.sh.
FROM debian:trixie-slim
RUN apt-get update \
 && apt-get install -y --no-install-recommends runc jq procps util-linux \
 && rm -rf /var/lib/apt/lists/*
