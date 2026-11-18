# Client image for the C5 etcd lab: the etcd release's own etcd, etcdctl and etcdutl binaries
# (the official image has no shell) on Debian with curl, so loops, pipes and metric scrapes can run
# next to the cluster. Built locally by run-c5.sh.
FROM quay.io/coreos/etcd:v3.6.16 AS etcd
FROM debian:trixie-slim
RUN apt-get update && apt-get install -y --no-install-recommends curl && rm -rf /var/lib/apt/lists/*
COPY --from=etcd /usr/local/bin/etcd /usr/local/bin/etcdctl /usr/local/bin/etcdutl /usr/local/bin/
