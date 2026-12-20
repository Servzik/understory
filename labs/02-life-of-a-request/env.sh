#!/usr/bin/env bash
# Print shell variables the lab steps use. setup.sh writes them to out/env.
set -euo pipefail

# Envoy Gateway names its data-plane Service envoy-<gateway namespace>-<gateway name>-<hash>
# and labels it with the owning Gateway. Try the label first, then the name.
SVC=$(kubectl -n envoy-gateway-system get svc \
  -l gateway.envoyproxy.io/owning-gateway-name=public,gateway.envoyproxy.io/owning-gateway-namespace=gateway-system \
  -o name 2>/dev/null | sed -n 1p)
if [ -z "$SVC" ]; then
  SVC=$(kubectl -n envoy-gateway-system get svc -o name | grep 'envoy-gateway-system-public' | sed -n 1p)
fi
GW_NODEPORT=$(kubectl -n envoy-gateway-system get "$SVC" -o jsonpath='{.spec.ports[?(@.port==443)].nodePort}')
WORKER1_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' lor-worker)
WORKER2_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' lor-worker2)
# Envoy Gateway creates its Service with externalTrafficPolicy: Local, so only the node running the
# Envoy pod answers on the NodePort (the other node silently drops). Aim the client at that node.
GW_NODE=$(kubectl -n envoy-gateway-system get pods \
  -l gateway.envoyproxy.io/owning-gateway-name=public -o jsonpath='{.items[0].spec.nodeName}')
GW_NODE_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$GW_NODE")
CART_CLUSTERIP=$(kubectl -n shop get svc cart -o jsonpath='{.spec.clusterIP}')

cat <<EOF
# Git Bash on Windows: stop it rewriting /etc/..., /ca.crt etc. in arguments to kubectl and docker.
# Harmless on Linux and macOS. The lab steps only use relative paths, so nothing else is affected.
export MSYS_NO_PATHCONV=1
export GW_SVC=${SVC#service/}
export GW_NODEPORT=$GW_NODEPORT
export GW_NODE=$GW_NODE
export GW_NODE_IP=$GW_NODE_IP
export WORKER1_IP=$WORKER1_IP
export WORKER2_IP=$WORKER2_IP
export CART_CLUSTERIP=$CART_CLUSTERIP
export HOST=shop.example.test
client() { MSYS_NO_PATHCONV=1 docker exec lor-client "\$@"; }
nodeshell() { kubectl debug "node/\$1" -it --profile=sysadmin --image=nicolaka/netshoot:v0.9 -- bash; }
EOF
