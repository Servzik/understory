#!/usr/bin/env bash
# Supply-chain lab, static part: everything that needs no Kubernetes cluster and no Docker.
#
#   Part 1  Checkov finds misconfigurations in Terraform, Kubernetes YAML and a Dockerfile,
#           plus two custom policies, justified skips, a baseline and SARIF output.
#   Part 2  Kyverno CLI: admission policies tested against good and bad pods (kyverno test).
#   Part 3  Build an image with `go build` + `crane append` into a local registry,
#           generate SBOMs with Syft, scan with Grype, suppress one finding with OpenVEX.
#   Part 4  Sign by digest and attach an SBOM attestation with Cosign (key pair, no
#           transparency log), verify, and show the unsigned, wrong-key and moved-tag failures.
#   Part 5  Kyverno CLI evaluates an ImageValidatingPolicy against the real registry.
#
# Needs on PATH: python (with checkov), kyverno, crane, go, syft, grype, cosign, curl.
# Runs on Linux, macOS, WSL2 and Git Bash on Windows. Output goes to out/.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
OUT=out
REG=localhost:5000
IMG=$REG/shop/cart
export COSIGN_PASSWORD="${COSIGN_PASSWORD:-lab-only-password}"
export NO_COLOR=1 PYTHONIOENCODING=utf-8
# Git Bash on Windows rewrites Unix-looking arguments (/usr/local/bin/cart) into Windows paths
# (C:/Program Files/Git/usr/local/bin/cart) before calling .exe tools. That once produced an image
# whose entrypoint and file path were both wrong, yet it was scanned, signed and admitted without
# complaint. Every path this script passes to a tool is relative, so turning rewriting off is safe.
export MSYS_NO_PATHCONV=1

# Prefer repo-local tool copies if present (the authoring machine stages them in .bin/).
[ -d "$HERE/../../.bin" ] && PATH="$HERE/../../.bin:$PATH"
if [ -x "$HERE/../../.venv/bin/python" ]; then PY="$HERE/../../.venv/bin/python"
elif [ -x "$HERE/../../.venv/Scripts/python.exe" ]; then PY="$HERE/../../.venv/Scripts/python.exe"
else PY=python3; fi

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing tool: $1" >&2; exit 1; }; }
for t in kyverno crane go syft grype cosign curl; do need "$t"; done
"$PY" -m checkov.main --version >/dev/null || { echo "checkov not importable by $PY" >&2; exit 1; }

banner() { printf '\n========== %s ==========\n' "$*"; }
# Registry and CDN fetches occasionally reset mid-transfer (seen on the authoring machine's IPv6
# path to Docker Hub's CDN). Retry network-bound steps a few times before giving up.
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retrying ($i): $1" >&2; sleep 3; done; return 1; }
expect_fail() { if "$@"; then echo "UNEXPECTED SUCCESS: $*" >&2; exit 1; else echo "(failed as expected, exit $?)"; fi; }
mkdir -p "$OUT"

banner "Part 1: Checkov"
checkov() { "$PY" -m checkov.main "$@"; }
expect_fail checkov -d iac/terraform --framework terraform --compact --quiet
expect_fail checkov -f iac/k8s/deployment.yaml --framework kubernetes --compact --quiet
expect_fail checkov -f iac/docker/Dockerfile --framework dockerfile --compact --quiet
echo "--- custom policies (YAML for hostPath, Python for secrets in ARG) ---"
expect_fail checkov -f iac/k8s/deployment.yaml --framework kubernetes --external-checks-dir iac/checkov-custom -c CKV2_SHOP_1 --compact --quiet
expect_fail checkov -f iac/docker/Dockerfile --framework dockerfile --external-checks-dir iac/checkov-custom -c CKV_SHOP_2 --compact --quiet
echo "--- justified inline skips ---"
checkov -d iac/terraform-skip --framework terraform -c CKV_AWS_144,CKV2_AWS_62 --compact
echo "--- baseline: accept today's findings, fail only on new ones ---"
rm -rf "$OUT/tf-baseline" && cp -r iac/terraform "$OUT/tf-baseline"
checkov -d "$OUT/tf-baseline" --framework terraform --create-baseline --quiet --compact >/dev/null || true
checkov -d "$OUT/tf-baseline" --framework terraform --baseline "$OUT/tf-baseline/.checkov.baseline" --compact --quiet
printf '\nresource "aws_s3_bucket" "logs" {\n  bucket = "shop-logs"\n}\n' >> "$OUT/tf-baseline/main.tf"
expect_fail checkov -d "$OUT/tf-baseline" --framework terraform --baseline "$OUT/tf-baseline/.checkov.baseline" --compact --quiet
echo "--- SARIF for code-scanning UIs ---"
checkov -d iac/terraform --framework terraform -o sarif --output-file-path "$OUT/sarif" --quiet >/dev/null || true
ls "$OUT/sarif"

banner "Part 2: Kyverno policy tests"
kyverno version | sed -n 1p
kyverno test policies
expect_fail kyverno apply policies/pod-security.yaml policies/workload-hygiene.yaml policies/image-hygiene.yaml -r policies/resources/pods.yaml

banner "Part 3: build, SBOM, scan"
if ! curl -fsS "http://$REG/v2/" >/dev/null 2>&1; then
  echo "starting a local registry on $REG (crane registry serve)"
  mkdir -p "$OUT/registry"
  crane registry serve --address "$REG" --disk "$OUT/registry" >"$OUT/registry.log" 2>&1 &
  echo $! > "$OUT/registry.pid"
  for _ in $(seq 1 20); do curl -fsS "http://$REG/v2/" >/dev/null 2>&1 && break; sleep 0.5; done
fi
(cd app && GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -ldflags '-s -w' -o "../$OUT/cart" .)
"$PY" tools/make_layer.py "$OUT/cart" /usr/local/bin/cart "$OUT/cart-layer.tar"
BASE_DIGEST=$(retry crane digest --platform linux/amd64 gcr.io/distroless/static-debian12:nonroot)
retry crane append --platform linux/amd64 -b "gcr.io/distroless/static-debian12@$BASE_DIGEST" \
  -f "$OUT/cart-layer.tar" -t "$IMG:build-tmp" >/dev/null
crane mutate --insecure "$IMG:build-tmp" --entrypoint /usr/local/bin/cart --user 65532:65532 -t "$IMG:1.0.0" >/dev/null
DIGEST=$(crane digest --insecure "$IMG:1.0.0")
REF="$IMG@$DIGEST"
echo "built $REF"
SYFT_REGISTRY_INSECURE_USE_HTTP=true syft "registry:$IMG:1.0.0" -q \
  -o table -o cyclonedx-json="$OUT/sbom.cdx.json" -o spdx-json="$OUT/sbom.spdx.json"
# The vulnerability database changes every day, so the gate's answer does too: new Go releases fix standard-library
# problems that this pinned build then has. Show the verdict instead of stopping the lab.
set +e; grype "sbom:$OUT/sbom.cdx.json" --fail-on high; echo "grype --fail-on high exit code for our image: $? (0 = passes the gate, 2 = blocked)"; set -e
echo "--- an end-of-life image, to see real findings ---"
retry syft registry:docker.io/library/alpine:3.14.0 --platform linux/amd64 -q -o cyclonedx-json="$OUT/alpine.cdx.json"
# sed rather than head: head closes the pipe early, grype then fails, and pipefail aborts the script.
grype "sbom:$OUT/alpine.cdx.json" 2>/dev/null | sed -n '1,8p'
set +e; grype "sbom:$OUT/alpine.cdx.json" --fail-on high >/dev/null 2>&1; echo "grype --fail-on high exit code: $?"; set -e
echo "--- OpenVEX: CVE-2021-3711 is not_affected ---"
# VEX products are matched against the scanned image's identity, so these scans use the registry
# reference rather than the SBOM. Docker Hub fetches occasionally fail; retry up to three times.
scan_json() { # scan_json <out-file> [extra grype args...]
  local out=$1; shift
  for _ in 1 2 3; do
    grype registry:docker.io/library/alpine:3.14.0 --platform linux/amd64 -o json --file "$out" "$@" >/dev/null 2>&1 || true
    [ -s "$out" ] && return 0
    sleep 3
  done
  echo "grype could not scan alpine:3.14.0 after 3 attempts" >&2; return 1
}
# Note: in Grype 0.121.3 the VEX statement applied to a registry scan of the image but not to a
# scan of the saved SBOM file (VERIFY.md V-012), which is why this step needs the registry.
if scan_json "$OUT/alpine-novex.json" && scan_json "$OUT/alpine-vex.json" --vex vex/alpine-3.14.0.openvex.json; then
"$PY" - "$OUT/alpine-novex.json" "$OUT/alpine-vex.json" <<'EOF'
import json, sys
for label, path in zip(("without VEX", "with VEX"), sys.argv[1:]):
    d = json.load(open(path, encoding="utf-8"))
    hits = [m for m in d["matches"] if m["vulnerability"]["id"] == "CVE-2021-3711"]
    ign = [m for m in d.get("ignoredMatches", []) if m["vulnerability"]["id"] == "CVE-2021-3711"]
    print(f"{label}: {len(d['matches'])} matches, CVE-2021-3711 reported {len(hits)}x, ignored {len(ign)}x")
EOF
else
  echo "SKIPPED the VEX comparison: Docker Hub could not be reached reliably. Re-run later."
fi

banner "Part 4: sign, attest, verify"
[ -f "$OUT/cosign.key" ] || (cd "$OUT" && cosign generate-key-pair)
SC=signing/no-tlog-signing-config.json
cosign sign --key "$OUT/cosign.key" --signing-config "$SC" --allow-http-registry --yes "$REF"
cosign attest --key "$OUT/cosign.key" --signing-config "$SC" --allow-http-registry --yes \
  --type cyclonedx --predicate "$OUT/sbom.cdx.json" "$REF"
cosign verify --key "$OUT/cosign.pub" --insecure-ignore-tlog --allow-http-registry "$REF"
cosign verify-attestation --key "$OUT/cosign.pub" --insecure-ignore-tlog --allow-http-registry --type cyclonedx "$REF" >/dev/null
echo "SBOM attestation verified"
echo "--- an unsigned image ---"
crane mutate --insecure "$IMG:1.0.0" -l lab.example/unsigned=true -t "$IMG:unsigned" >/dev/null
UNSIGNED="$IMG@$(crane digest --insecure "$IMG:unsigned")"
expect_fail cosign verify --key "$OUT/cosign.pub" --insecure-ignore-tlog --allow-http-registry "$UNSIGNED"
echo "--- the wrong key ---"
mkdir -p "$OUT/otherkey"; [ -f "$OUT/otherkey/cosign.pub" ] || (cd "$OUT/otherkey" && COSIGN_PASSWORD=x cosign generate-key-pair)
expect_fail cosign verify --key "$OUT/otherkey/cosign.pub" --insecure-ignore-tlog --allow-http-registry "$REF"
echo "--- a moved tag: 1.0.0 now points at the unsigned image ---"
crane tag --insecure "$UNSIGNED" 1.0.0
expect_fail cosign verify --key "$OUT/cosign.pub" --insecure-ignore-tlog --allow-http-registry "$IMG:1.0.0"
cosign verify --key "$OUT/cosign.pub" --insecure-ignore-tlog --allow-http-registry "$REF" >/dev/null && echo "the original digest still verifies"
crane tag --insecure "$REF" 1.0.0
echo "--- where the signature lives ---"
crane ls --insecure "$IMG"

banner "Part 5: Kyverno ImageValidatingPolicy against the registry"
"$PY" - "$OUT/cosign.pub" "$REG" policies/templates/verify-images-key.yaml.tpl "$OUT/verify-images-key.yaml" <<'EOF'
import sys
pub, reg, tpl, out = sys.argv[1:]
key = "\n".join("            " + l for l in open(pub, encoding="utf-8").read().strip().splitlines())
open(out, "w", encoding="utf-8", newline="\n").write(
    open(tpl, encoding="utf-8").read().replace("@@PUBKEY@@", key).replace("@@REGISTRY@@", reg))
EOF
cat > "$OUT/ivp-pods.yaml" <<EOF
apiVersion: v1
kind: Pod
metadata: {name: signed-with-sbom, namespace: shop}
spec:
  containers: [{name: app, image: "$REF"}]
---
apiVersion: v1
kind: Pod
metadata: {name: unsigned, namespace: shop}
spec:
  containers: [{name: app, image: "$UNSIGNED"}]
---
apiVersion: v1
kind: Pod
metadata: {name: by-tag, namespace: shop}
spec:
  containers: [{name: app, image: "$IMG:1.0.0"}]
EOF
expect_fail kyverno apply "$OUT/verify-images-key.yaml" -r "$OUT/ivp-pods.yaml"

banner "done"
echo "Static part complete. Registry data and keys are in $OUT/ (git-ignored)."
if [ -f "$OUT/registry.pid" ]; then echo "Stop the registry with: kill \$(cat $HERE/$OUT/registry.pid)"; fi
