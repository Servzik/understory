#!/usr/bin/env bash
# Supply-chain lab, cluster part: a kind cluster, a TLS registry on the kind network (certificate from
# a lab-only CA), Kyverno 1.20 (chart 3.10.0) trusting that CA, the lab policies in Audit mode, and
# the signed image. Run ../run-static.sh first: this script reuses its keys, SBOM and image.
#
# Why TLS and not plain HTTP: tested on 2026-11-17, Kyverno 1.20.0's --allowInsecureRegistry let it
# resolve tags to digests over HTTP but its image verifier still fetched signature manifests over
# HTTPS ("server gave HTTP response to HTTPS client"), so every image was denied with
# "no signatures found". A registry with a trusted certificate avoids the problem, and is what you
# would run in production anyway.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LAB="$(dirname "$HERE")"
OUT="$LAB/out"
CLUSTER=sc
REG_NAME=kind-registry
REG_HOST_PORT=5001
KYVERNO_CHART=3.10.0

[ -d "$LAB/../../.bin" ] && PATH="$LAB/../../.bin:$PATH"
if [ -x "$LAB/../../.venv/bin/python" ]; then PY="$LAB/../../.venv/bin/python"
elif [ -x "$LAB/../../.venv/Scripts/python.exe" ]; then PY="$LAB/../../.venv/Scripts/python.exe"
else PY=python3; fi
need() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1" >&2; exit 1; }; }
for t in docker kind kubectl helm crane cosign; do need "$t"; done
# Git Bash on Windows rewrites Unix-looking arguments for docker.exe; turn that off for docker calls.
dk() { MSYS_NO_PATHCONV=1 docker "$@"; }
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retrying ($i): $1" >&2; sleep 5; done; return 1; }
[ -f "$OUT/cosign.key" ] && [ -f "$OUT/sbom.cdx.json" ] || { echo "run ../run-static.sh first" >&2; exit 1; }
export COSIGN_PASSWORD="${COSIGN_PASSWORD:-lab-only-password}"

hostpath() { if command -v cygpath >/dev/null 2>&1; then cygpath -w "$1"; else printf '%s' "$1"; fi; }
CERTS="$OUT/registry-certs"

echo "==> lab CA and a certificate for $REG_NAME (also valid for localhost)"
if [ ! -f "$CERTS/registry.crt" ]; then
  mkdir -p "$CERTS"
  retry dk run --rm -v "$(hostpath "$CERTS"):/c" nicolaka/netshoot:v0.9 sh -c '
    set -e; cd /c
    openssl req -x509 -newkey rsa:2048 -nodes -days 7 -subj "/CN=Supply-chain lab CA" -keyout ca.key -out ca.crt
    openssl req -newkey rsa:2048 -nodes -subj "/CN=kind-registry" -keyout registry.key -out registry.csr
    printf "subjectAltName=DNS:kind-registry,DNS:localhost,IP:127.0.0.1\n" > san.ext
    openssl x509 -req -in registry.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 7 -extfile san.ext -out registry.crt
    chmod 644 /c/*'
fi

echo "==> registry container $REG_NAME (TLS, host port $REG_HOST_PORT)"
if ! dk inspect "$REG_NAME" >/dev/null 2>&1; then
  retry dk run -d --restart=always --name "$REG_NAME" -p "127.0.0.1:$REG_HOST_PORT:5000" \
    -v "$(hostpath "$CERTS"):/certs:ro" \
    -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/registry.crt -e REGISTRY_HTTP_TLS_KEY=/certs/registry.key \
    registry:3
fi

echo "==> cluster"
kind get clusters | grep -qx "$CLUSTER" || kind create cluster --config "$HERE/kind-config.yaml" --wait 120s
kubectl config use-context "kind-$CLUSTER" >/dev/null
dk network connect kind "$REG_NAME" 2>/dev/null || true
for node in $(kind get nodes --name "$CLUSTER"); do
  dk exec "$node" mkdir -p "/etc/containerd/certs.d/$REG_NAME:5000"
  dk cp "$(hostpath "$CERTS/ca.crt")" "$node:/etc/containerd/certs.d/$REG_NAME:5000/ca.crt"
  printf 'server = "https://%s:5000"\n\n[host."https://%s:5000"]\n  capabilities = ["pull", "resolve"]\n  ca = "/etc/containerd/certs.d/%s:5000/ca.crt"\n' \
    "$REG_NAME" "$REG_NAME" "$REG_NAME" | dk exec -i "$node" tee "/etc/containerd/certs.d/$REG_NAME:5000/hosts.toml" >/dev/null
done

echo "==> push, sign and attest the image (pushed via localhost:$REG_HOST_PORT, pulled in-cluster as $REG_NAME:5000)"
# The same registry is reached under two names. Signatures are stored in the repository and bound
# to the image digest, so a signature pushed through one name verifies under the other.
curl -fsS http://localhost:5000/v2/ >/dev/null || { echo "start the static lab registry first (run ../run-static.sh)" >&2; exit 1; }
# crane copy moves the image only. Signatures are separate artefacts, so the image is re-signed below.
crane copy --insecure localhost:5000/shop/cart:1.0.0 "localhost:$REG_HOST_PORT/shop/cart:1.0.0"
DIGEST=$(crane digest --insecure "localhost:$REG_HOST_PORT/shop/cart:1.0.0")
SC="$LAB/signing/no-tlog-signing-config.json"
# --allow-insecure-registry: the host does not trust the lab CA; inside the cluster it is trusted.
cosign sign --key "$OUT/cosign.key" --signing-config "$SC" --allow-insecure-registry --yes "localhost:$REG_HOST_PORT/shop/cart@$DIGEST"
cosign attest --key "$OUT/cosign.key" --signing-config "$SC" --allow-insecure-registry --yes \
  --type cyclonedx --predicate "$OUT/sbom.cdx.json" "localhost:$REG_HOST_PORT/shop/cart@$DIGEST"
crane mutate --insecure "localhost:$REG_HOST_PORT/shop/cart:1.0.0" -l lab.example/unsigned=true \
  -t "localhost:$REG_HOST_PORT/shop/cart:unsigned" >/dev/null

echo "==> Kyverno $KYVERNO_CHART"
if ! helm -n kyverno status kyverno >/dev/null 2>&1; then
  retry helm install kyverno kyverno --repo https://kyverno.github.io/kyverno/ --version "$KYVERNO_CHART" \
    -n kyverno --create-namespace \
    --set admissionController.replicas=1 \
    --set features.policyExceptions.enabled=true \
    --set features.policyExceptions.namespace=kyverno \
    --set-file global.caCertificates.data="$(command -v cygpath >/dev/null 2>&1 && cygpath -m "$CERTS/ca.crt" || echo "$CERTS/ca.crt")"
    # (helm parses backslashes in --set-file paths as escapes, so Windows gets the D:/... form)
fi
kubectl -n kyverno rollout status deploy/kyverno-admission-controller --timeout=300s

echo "==> policies (Audit first)"
"$PY" - "$OUT/cosign.pub" "$REG_NAME:5000" "$LAB/policies/templates/verify-images-key.yaml.tpl" "$OUT/cluster-verify-images-key.yaml" <<'EOF'
import sys
pub, reg, tpl, out = sys.argv[1:]
key = "\n".join("            " + l for l in open(pub, encoding="utf-8").read().strip().splitlines())
open(out, "w", encoding="utf-8", newline="\n").write(
    open(tpl, encoding="utf-8").read().replace("@@PUBKEY@@", key).replace("@@REGISTRY@@", reg))
EOF
kubectl create namespace shop --dry-run=client -o yaml | kubectl apply -f -
kubectl create namespace ops --dry-run=client -o yaml | kubectl apply -f -
# Kyverno validates policies through its own webhook. Right after install the Deployment can report
# available a moment before that webhook accepts connections ("failed calling webhook ...
# connection refused", seen in the tested run), so retry the first applies.
apply_audit() { sed 's/validationActions: \[Deny\]/validationActions: [Audit]/' "$1" | kubectl apply -f -; }
for f in "$LAB/policies/pod-security.yaml" "$LAB/policies/workload-hygiene.yaml" \
         "$LAB/policies/image-hygiene.yaml" "$OUT/cluster-verify-images-key.yaml"; do
  retry apply_audit "$f"
done

cat > "$OUT/cluster-env" <<EOF
export SIGNED=$REG_NAME:5000/shop/cart@$DIGEST
export UNSIGNED=$REG_NAME:5000/shop/cart@$(crane digest --insecure "localhost:$REG_HOST_PORT/shop/cart:unsigned")
export BYTAG=$REG_NAME:5000/shop/cart:1.0.0
EOF
echo
echo "Ready. source $OUT/cluster-env, then follow the cluster steps in the lab README."
cat "$OUT/cluster-env"
