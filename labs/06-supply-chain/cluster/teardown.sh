#!/usr/bin/env bash
# Remove the supply-chain lab cluster and its registry container. Static-lab output in ../out is kept.
set -euo pipefail
kind delete cluster --name sc || true
docker rm -fv kind-registry >/dev/null 2>&1 || true
echo "Removed cluster 'sc' and container 'kind-registry'."
