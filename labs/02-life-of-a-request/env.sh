#!/usr/bin/env bash
# Print shell variables the lab steps use. setup.sh writes them to out/env.
set -euo pipefail

# Envoy Gateway names its data-plane Service envoy-<gateway namespace>-<gateway name>-<hash>
# and labels it with the owning Gateway. Try the label first, then the name.
SVC=$(kubectl -n envoy-gateway-system get svc \
  -l gateway.envoyproxy.io/owning-gateway-name=public,gateway.envoyproxy.io/owning-gateway-namespace=gateway-system \
  -o name 2>/dev/null | head -1)
if [ -z "$SVC" ]; then
  SVC=$(kubectl -n envoy-gateway-system get svc -o name | grep 'envoy-gateway-system-public' | head -1)
fi
GW_NODEPORT=$(kubectl -n envoy-gateway-system get "$SVC" -o jsonpath='{.spec.ports[?(@.port==443)].nodePort}')
WORKER1_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' lor-worker)
WORKER2_IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' lor-worker2)
CART_CLUSTERIP=$(kubectl -n shop get svc cart -o jsonpath='{.spec.clusterIP}')

cat <<EOF
export GW_SVC=${SVC#service/}
export GW_NODEPORT=$GW_NODEPORT
export WORKER1_IP=$WORKER1_IP
export WORKER2_IP=$WORKER2_IP
export CART_CLUSTERIP=$CART_CLUSTERIP
export HOST=shop.example.test
client() { docker exec lor-client "\$@"; }
nodeshell() { kubectl debug "node/\$1" -it --profile=sysadmin --image=nicolaka/netshoot:v0.9 -- bash; }
EOF
