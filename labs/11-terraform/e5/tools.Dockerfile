# E5 tools image: Ansible and Pulumi, both driving the kind cluster from kind's Docker network.
FROM python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
ARG PULUMI=3.277.0
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates && rm -rf /var/lib/apt/lists/*
RUN python -m venv /venv && /venv/bin/pip install --no-cache-dir ansible-core==2.22.1 kubernetes==35.0.0 \
      pulumi==${PULUMI} pulumi-kubernetes==4.35.0
RUN /venv/bin/ansible-galaxy collection install kubernetes.core:==6.6.0 -p /collections
RUN curl -fsSL -o /tmp/p.tgz https://github.com/pulumi/pulumi/releases/download/v${PULUMI}/pulumi-v${PULUMI}-linux-x64.tar.gz \
    && tar -xzf /tmp/p.tgz -C /opt && rm /tmp/p.tgz
ENV PATH=/opt/pulumi:/venv/bin:$PATH ANSIBLE_COLLECTIONS_PATH=/collections PULUMI_CONFIG_PASSPHRASE="" PULUMI_SKIP_UPDATE_CHECK=1
