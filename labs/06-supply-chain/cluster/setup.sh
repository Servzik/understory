#!/usr/bin/env bash
# Supply-chain lab, cluster part: a kind cluster, a plain-HTTP registry on the kind network,
# Kyverno 1.20 (chart 3.10.0) with the lab policies in Audit mode, and the signed image.
# Run ../run-static.sh first: this script reuses its keys, SBOM and image.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB="$(dirname "$HERE")"
OUT="$LAB/out"
CLUSTER=sc
REG_NAME=kind-registry
REG_HOST_PORT=5001
KYVERNO_CHART=3.10.0

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1" >&2; exit 1; }; }
for t in docker kind kubectl helm crane cosign; do need "$t"; done
[ -f "$OUT/cosign.key" ] && [ -f "$OUT/sbom.cdx.json" ] || { echo "run ../run-static.sh first" >&2; exit 1; }
export COSIGN_PASSWORD="${COSIGN_PASSWORD:-lab-only-password}"

echo "==> registry container $REG_NAME (host port $REG_HOST_PORT)"
if ! docker inspect "$REG_NAME" >/dev/null 2>&1; then
  docker run -d --restart=always --name "$REG_NAME" -p "127.0.0.1:$REG_HOST_PORT:5000" registry:3
fi

echo "==> cluster"
kind get clusters | grep -qx "$CLUSTER" || kind create cluster --config "$HERE/kind-config.yaml" --wait 120s
kubectl config use-context "kind-$CLUSTER" >/dev/null
docker network connect kind "$REG_NAME" 2>/dev/null || true
for node in $(kind get nodes --name "$CLUSTER"); do
  docker exec "$node" mkdir -p "/etc/containerd/certs.d/$REG_NAME:5000"
  printf '[host."http://%s:5000"]\n  capabilities = ["pull", "resolve"]\n' "$REG_NAME" |
    docker exec -i "$node" tee "/etc/containerd/certs.d/$REG_NAME:5000/hosts.toml" >/dev/null
done

echo "==> push, sign and attest the image (pushed via localhost:$REG_HOST_PORT, pulled in-cluster as $REG_NAME:5000)"
# The same registry is reached under two names. Signatures are stored in the repository and bound
# to the image digest, so a signature pushed through one name verifies under the other.
curl -fsS http://localhost:5000/v2/ >/dev/null || { echo "start the static lab registry first (run ../run-static.sh)" >&2; exit 1; }
# crane copy moves the image only. Signatures are separate artefacts, so the image is re-signed below.
crane copy --insecure localhost:5000/shop/cart:1.0.0 "localhost:$REG_HOST_PORT/shop/cart:1.0.0"
DIGEST=$(crane digest --insecure "localhost:$REG_HOST_PORT/shop/cart:1.0.0")
SC="$LAB/signing/no-tlog-signing-config.json"
cosign sign --key "$OUT/cosign.key" --signing-config "$SC" --allow-http-registry --yes "localhost:$REG_HOST_PORT/shop/cart@$DIGEST"
cosign attest --key "$OUT/cosign.key" --signing-config "$SC" --allow-http-registry --yes \
  --type cyclonedx --predicate "$OUT/sbom.cdx.json" "localhost:$REG_HOST_PORT/shop/cart@$DIGEST"
crane mutate --insecure "localhost:$REG_HOST_PORT/shop/cart:1.0.0" -l lab.example/unsigned=true \
  -t "localhost:$REG_HOST_PORT/shop/cart:unsigned" >/dev/null

echo "==> Kyverno $KYVERNO_CHART"
if ! helm -n kyverno status kyverno >/dev/null 2>&1; then
  helm install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version "$KYVERNO_CHART" \
    -n kyverno --create-namespace \
    --set admissionController.replicas=1 \
    --set features.policyExceptions.enabled=true \
    --set features.policyExceptions.namespace=kyverno \
    --set admissionController.container.extraArgs.allowInsecureRegistry=true
fi
kubectl -n kyverno rollout status deploy/kyverno-admission-controller --timeout=300s

echo "==> policies (Audit first)"
python3 - "$OUT/cosign.pub" "$REG_NAME:5000" "$LAB/policies/templates/verify-images-key.yaml.tpl" "$OUT/cluster-verify-images-key.yaml" <<'EOF'
import sys
pub, reg, tpl, out = sys.argv[1:]
key = "\n".join("            " + l for l in open(pub).read().strip().splitlines())
open(out, "w").write(open(tpl).read().replace("@@PUBKEY@@", key).replace("@@REGISTRY@@", reg))
EOF
kubectl create namespace shop --dry-run=client -o yaml | kubectl apply -f -
kubectl create namespace ops --dry-run=client -o yaml | kubectl apply -f -
for f in "$LAB/policies/pod-security.yaml" "$LAB/policies/workload-hygiene.yaml" \
         "$LAB/policies/image-hygiene.yaml" "$OUT/cluster-verify-images-key.yaml"; do
  sed 's/validationActions: \[Deny\]/validationActions: [Audit]/' "$f" | kubectl apply -f -
done

cat > "$OUT/cluster-env" <<EOF
export SIGNED=$REG_NAME:5000/shop/cart@$DIGEST
export UNSIGNED=$REG_NAME:5000/shop/cart@$(crane digest --insecure "localhost:$REG_HOST_PORT/shop/cart:unsigned")
export BYTAG=$REG_NAME:5000/shop/cart:1.0.0
EOF
echo
echo "Ready. source $OUT/cluster-env, then follow the cluster steps in the lab README."
cat "$OUT/cluster-env"
