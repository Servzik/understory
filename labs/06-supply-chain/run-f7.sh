#!/usr/bin/env bash
# F7 lab: provenance a verifier can use, and builds that come out bit-for-bit the same.
#
#   Part 1  A real SLSA v1 provenance (npm package sigstore@5.0.1): the in-toto statement, the subject
#           digest against the tarball, the certificate's claims against the provenance's claims
#   Part 2  Verifying it: type, identity, commit, ref, repository and trigger pins; a tampered tarball
#   Part 3  Reproducible Go builds: same source in two directories, with and without -trimpath
#   Part 4  Reproducible images: BuildKit with and without SOURCE_DATE_EPOCH and rewrite-timestamp
#
# Needs: Docker (with buildx), internet (npm registry, Sigstore TUF). About 2 minutes. Output: out/f7/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1 PYTHONIOENCODING=utf-8
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
COSIGN_IMG=ghcr.io/sigstore/cosign/cosign@sha256:0f06154836d2de34f887a5c273506d52ca43edaa1d9e53e6510fa78a48f69c2d  # v3.1.4
GO_IMG=golang:1.27.4-alpine
PKG=sigstore VER=5.0.1
WF=https://github.com/sigstore/sigstore-js/.github/workflows/release.yml
O=out/f7
SRC="$(pwd -W 2>/dev/null || pwd)"
mkdir -p $O/repro
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retrying ($i): $1" >&2; sleep 4; done; return 1; }
cosign() { docker run --rm --user 0 -e HOME=/root -v f6-sigstore:/root/.sigstore -v "$SRC/$O:/c" "$COSIGN_IMG" "$@"; }
expect() {
  local e=$1 l=$2; shift 2; local out rc
  set +e; out=$("$@" 2>&1); rc=$?; set -e
  printf '  %-46s exit %s  %s\n' "$l" "$rc" "$(echo "$out" | grep -v '^\s*$' | tail -1 | cut -c1-110)"
  if [ "$e" = ok ] && [ $rc -ne 0 ]; then fail "$l"; fi
  if [ "$e" = fail ] && [ $rc -eq 0 ]; then fail "$l"; fi
}

banner "Part 1: a real SLSA provenance ($PKG@$VER on npm)"
retry curl -4 -fsS "https://registry.npmjs.org/-/npm/v1/attestations/$PKG@$VER" -o $O/attestations.json
retry curl -4 -fsSL "https://registry.npmjs.org/$PKG/-/$PKG-$VER.tgz" -o $O/$PKG-$VER.tgz
"$PY" f7/provenance.py $O/attestations.json $O/$PKG-$VER.tgz $O | sed 's/^/  /' | tee $O/provenance.txt
grep -q "subject digest matches the tarball: True" $O/provenance.txt || fail "subject digest"
docker run --rm -v "$SRC/$O:/c:ro" nicolaka/netshoot:v0.9 openssl x509 -inform der -in /c/cert-slsa.der -noout -text \
  | grep -E 'Not Before|Not After|URI:' | sed 's/^ */  certificate /'

banner "Part 2: verifying the provenance"
cp $O/$PKG-$VER.tgz $O/tampered.tgz; printf 'x' >> $O/tampered.tgz
VA=(verify-blob-attestation --bundle /c/bundle-slsa.json --certificate-oidc-issuer https://token.actions.githubusercontent.com)
T=/c/$PKG-$VER.tgz
expect ok   "type slsaprovenance1, workflow identity"   cosign "${VA[@]}" --type slsaprovenance1 --certificate-identity "$WF@refs/heads/main" $T
expect fail "no --type (expects custom)"                cosign "${VA[@]}" --certificate-identity "$WF@refs/heads/main" $T
expect fail "tampered tarball"                          cosign "${VA[@]}" --type slsaprovenance1 --certificate-identity "$WF@refs/heads/main" /c/tampered.tgz
expect ok   "pin the commit from the provenance"        cosign "${VA[@]}" --type slsaprovenance1 --certificate-identity "$WF@refs/heads/main" \
  --certificate-github-workflow-sha "$(cat $O/commit.txt)" $T
expect fail "pin another commit"                        cosign "${VA[@]}" --type slsaprovenance1 --certificate-identity "$WF@refs/heads/main" \
  --certificate-github-workflow-sha 0000000000000000000000000000000000000000 $T
expect fail "expect a release tag ref"                  cosign "${VA[@]}" --type slsaprovenance1 --certificate-identity "$WF@refs/tags/v$VER" $T
expect ok   "repository and trigger, any ref"           cosign "${VA[@]}" --type slsaprovenance1 \
  --certificate-identity-regexp "^https://github.com/sigstore/sigstore-js/" \
  --certificate-github-workflow-repository sigstore/sigstore-js --certificate-github-workflow-trigger push $T

banner "Part 3: reproducible Go builds (app/, Go 1.27.4)"
gob() { # gob <directory inside the container> <go build flags>: print the binary's sha256 prefix
  docker run --rm -e CGO_ENABLED=0 -e GOOS=linux -e GOARCH=amd64 -e GOFLAGS=-buildvcs=false \
    -v "$SRC/app:/src:ro" -v "$SRC/$O/repro:/out" -v k22-gocache:/root/.cache/go-build $GO_IMG \
    sh -c "mkdir -p $1 && cp -r /src/. $1/ && cd $1 && go build $2 -o /out/bin . && sha256sum /out/bin | cut -c1-16"
}
A=$(gob /build/one "-trimpath -ldflags='-s -w'"); B=$(gob /build/one "-trimpath -ldflags='-s -w'"); C=$(gob /build/two "-trimpath -ldflags='-s -w'")
D=$(gob /build/one "-ldflags='-s -w'"); E=$(gob /build/two "-ldflags='-s -w'")
printf '  %-44s %s\n' "/build/one, -trimpath" "$A" "/build/one, -trimpath, again" "$B" "/build/two, -trimpath" "$C" \
  "/build/one, no -trimpath" "$D" "/build/two, no -trimpath" "$E"
[ "$A" = "$B" ] && [ "$A" = "$C" ] || fail "-trimpath builds differ"
[ "$D" != "$E" ] || fail "builds without -trimpath were identical"
cp $O/repro/bin f7/image/cart

banner "Part 4: reproducible images"
echo "  buildx $(docker buildx version | awk '{print $2}'), BuildKit $(docker buildx inspect | awk '/BuildKit version/ {print $NF}' | sed -n 1p)"
ob() { # ob <tag> <extra exporter options> [build args...]: print manifest, layer and created time
  local tag=$1 extra=$2; shift 2
  docker buildx build -q "$@" --output "type=oci,dest=$O/$tag.tar$extra" f7/image >/dev/null
  rm -rf $O/x-$tag; mkdir -p $O/x-$tag; tar -xf $O/$tag.tar -C $O/x-$tag
  "$PY" - $O/x-$tag <<'EOF'
import json, sys
d = sys.argv[1]
m = json.load(open(f"{d}/index.json"))["manifests"][0]["digest"].split(":")[1]
man = json.load(open(f"{d}/blobs/sha256/{m}"))
cfg = json.load(open(f"{d}/blobs/sha256/{man['config']['digest'].split(':')[1]}"))
print(f"manifest {m[:16]}  layer {man['layers'][0]['digest'][7:23]}  created {cfg.get('created')}")
EOF
}
EPOCH=1767225600   # 2026-01-01T00:00:00Z
# Layer timestamps have one-second resolution, so two builds inside the same second can match by luck. Wait between them.
gap() { sleep 2; }
row() { printf '  %-38s %s\n' "$1" "$2"; }
c1=$(ob c1 ''); c2=$(ob c2 '')
row "cached build, twice" "$c1"; row "" "$c2"
n1=$(ob n1 '' --no-cache); gap; n2=$(ob n2 '' --no-cache)
row "--no-cache, twice" "$n1"; row "" "$n2"
s1=$(ob s1 '' --no-cache --build-arg SOURCE_DATE_EPOCH=$EPOCH); gap; s2=$(ob s2 '' --no-cache --build-arg SOURCE_DATE_EPOCH=$EPOCH)
row "--no-cache, SOURCE_DATE_EPOCH" "$s1"; row "" "$s2"
r1=$(ob r1 ',rewrite-timestamp=true' --no-cache --build-arg SOURCE_DATE_EPOCH=$EPOCH)
gap
r2=$(ob r2 ',rewrite-timestamp=true' --no-cache --build-arg SOURCE_DATE_EPOCH=$EPOCH)
row "--no-cache, SOURCE_DATE_EPOCH + rewrite" "$r1"; row "" "$r2"
[ "$n1" != "$n2" ] || fail "plain no-cache builds were identical"
[ "$s1" != "$s2" ] || fail "SOURCE_DATE_EPOCH alone gave identical images"
[ "$r1" = "$r2" ] || fail "SOURCE_DATE_EPOCH + rewrite-timestamp differed"
banner "F7 lab: all results as expected"
