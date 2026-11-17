#!/usr/bin/env bash
# Life-of-a-request lab: create the cluster, install Envoy Gateway, deploy the app,
# issue a lab-only TLS certificate and start a client container.
# Idempotent: re-running skips what already exists.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$HERE/out"
CLUSTER=lor
CLIENT=lor-client
NETSHOOT=nicolaka/netshoot:v0.9
EG_VERSION=v1.10.0

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1" >&2; exit 1; }; }
# Git Bash on Windows rewrites arguments that look like Unix paths (/out, /ca.crt) before calling
# docker.exe. Turn that off for docker calls and give docker a Windows path for bind mounts.
dk() { MSYS_NO_PATHCONV=1 docker "$@"; }
hostpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
# Registry CDN downloads occasionally reset mid-transfer; retry network-bound steps.
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retrying ($i): $1" >&2; sleep 5; done; return 1; }
need docker; need kind; need kubectl; need helm
docker info >/dev/null 2>&1 || { echo "Docker is not running" >&2; exit 1; }
mkdir -p "$OUT"

echo "==> cluster"
if ! kind get clusters | grep -qx "$CLUSTER"; then
  kind create cluster --config "$HERE/kind-config.yaml" --wait 120s
fi
kubectl config use-context "kind-$CLUSTER" >/dev/null

echo "==> Envoy Gateway $EG_VERSION (installs the Gateway API CRDs too)"
if ! helm -n envoy-gateway-system status eg >/dev/null 2>&1; then
  retry helm install eg oci://docker.io/envoyproxy/gateway-helm --version "$EG_VERSION" \
    -n envoy-gateway-system --create-namespace
fi
kubectl -n envoy-gateway-system wait --for=condition=Available deploy/envoy-gateway --timeout=180s

echo "==> lab CA and certificate for shop.example.test"
if [ ! -f "$OUT/shop.crt" ]; then
  # openssl runs inside the netshoot image so the host needs no openssl.
  dk run --rm -v "$(hostpath "$OUT"):/out" "$NETSHOOT" sh -c '
    set -e
    cd /out
    openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj "/CN=Lab CA" \
      -keyout ca.key -out ca.crt
    openssl req -newkey rsa:2048 -nodes -subj "/CN=shop.example.test" \
      -keyout shop.key -out shop.csr
    printf "subjectAltName=DNS:shop.example.test\n" > san.ext
    openssl x509 -req -in shop.csr -CA ca.crt -CAkey ca.key -CAcreateserial \
      -days 7 -extfile san.ext -out shop.crt
    chmod 644 /out/*'
fi

echo "==> app and gateway"
kubectl apply -f "$HERE/manifests/app.yaml"
kubectl apply -f "$HERE/manifests/gateway.yaml"
kubectl -n gateway-system create secret tls shop-tls \
  --cert="$OUT/shop.crt" --key="$OUT/shop.key" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n shop rollout status deploy/cart --timeout=180s
kubectl -n gateway-system wait --for=condition=Programmed gateway/public --timeout=180s

echo "==> client container on the kind Docker network"
if ! docker ps --format '{{.Names}}' | grep -qx "$CLIENT"; then
  docker rm -f "$CLIENT" >/dev/null 2>&1 || true
  dk run -d --name "$CLIENT" --network kind "$NETSHOOT" sleep infinity >/dev/null
fi
dk cp "$(hostpath "$OUT/ca.crt")" "$CLIENT:/ca.crt"

"$HERE/env.sh" > "$OUT/env"
echo
echo "Ready. Load the lab variables with:   source $OUT/env"
cat "$OUT/env"
