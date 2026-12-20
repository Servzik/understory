#!/usr/bin/env bash
# Remove everything the life-of-a-request lab created.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
docker rm -f lor-client >/dev/null 2>&1 || true
kind delete cluster --name lor
rm -rf "$HERE/out"
echo "Removed cluster 'lor', the client container and $HERE/out"
