#!/usr/bin/env bash
# F6 lab: Sigstore without an identity of our own. Real keyless signatures made by Sigstore's release
# pipeline are verified, taken apart and checked by hand.
#
#   Part 1  Cosign's own image: two signatures as OCI referrers; verify with right, wrong and any identity
#   Part 2  The Fulcio certificate: issuer, 10-minute validity, identity, extensions, SCT
#   Part 3  verify-blob on the release checksums: right identity, tampered file, wrong identity or issuer
#   Part 4  Offline: cached TUF metadata against an explicit trusted_root.json; what the trust root holds
#   Part 5  Rekor by hand: inclusion proof (RFC 9162), checkpoint signature, a tampered entry
#   Part 6  Rekor consistency: the log only grew since the signature was logged
#
# Needs: Docker, internet (ghcr.io, github.com, Sigstore's public services). About 3 minutes. Output: out/f6/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1 PYTHONIOENCODING=utf-8
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
COSIGN_IMG=ghcr.io/sigstore/cosign/cosign@sha256:0f06154836d2de34f887a5c273506d52ca43edaa1d9e53e6510fa78a48f69c2d  # v3.1.4
NETSHOOT=nicolaka/netshoot:v0.9
TARGET=ghcr.io/sigstore/cosign/cosign:v3.1.4
REL=https://github.com/sigstore/cosign/releases/download/v3.1.4
ID_OK=(--certificate-identity keyless@projectsigstore.iam.gserviceaccount.com --certificate-oidc-issuer https://accounts.google.com)
ID_GH=(--certificate-identity https://github.com/sigstore/cosign/.github/workflows/release.yaml@refs/tags/v3.1.4
       --certificate-oidc-issuer https://token.actions.githubusercontent.com)
O=out/f6
SRC="$(pwd -W 2>/dev/null || pwd)"
mkdir -p $O
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retrying ($i): $1" >&2; sleep 4; done; return 1; }
# Cosign runs as root here so its TUF cache lands in the named volume (the image's user 65532 has no HOME).
cosign() { docker run --rm --user 0 -e HOME=/root --network "${NET:-bridge}" -v f6-sigstore:/root/.sigstore -v "$SRC/$O:/c" "$COSIGN_IMG" "$@"; }
# expect <ok|fail> <label> <command...>: run, print the last line, check the outcome
expect() {
  local e=$1 l=$2; shift 2; local out rc
  set +e; out=$("$@" 2>&1); rc=$?; set -e
  printf '  %-44s exit %s  %s\n' "$l" "$rc" "$(echo "$out" | grep -v '^\s*$' | tail -1 | cut -c1-120)"
  if [ "$e" = ok ] && [ $rc -ne 0 ]; then fail "$l"; fi
  if [ "$e" = fail ] && [ $rc -eq 0 ]; then fail "$l"; fi
}
openssl() { docker run --rm -v "$SRC/$O:/c" "$NETSHOOT" openssl "$@"; }

banner "Part 1: Cosign's own image"
retry docker pull -q "$COSIGN_IMG" >/dev/null
cosign version 2>&1 | grep -E 'GitVersion'
docker volume rm f6-sigstore >/dev/null 2>&1 || true     # start with an empty TUF cache
retry cosign tree "$TARGET" 2>&1 | grep -E 'referrer|sha256' | sed 's/^/  /'
retry cosign download signature "$TARGET" > $O/image-sigs.jsonl
"$PY" - $O <<'EOF'
import base64, json, sys
O = sys.argv[1]
for i, line in enumerate(l for l in open(f"{O}/image-sigs.jsonl", encoding="utf-8") if l.strip()):
    b = json.loads(line); vm = b["verificationMaterial"]; t = vm["tlogEntries"][0]
    material = [k for k in vm if k not in ("tlogEntries", "timestampVerificationData")]
    print(f"  bundle {i}: {b['mediaType'].split('/')[-1]}, signed with {material[0]}, Rekor entry {t['kindVersion']['kind']} #{t['logIndex']}")
    if "certificate" in vm:
        open(f"{O}/image-cert.der", "wb").write(base64.b64decode(vm["certificate"]["rawBytes"]))
EOF
expect ok   "verify image, right identity"   retry cosign verify "$TARGET" "${ID_OK[@]}"
expect fail "verify image, GitHub workflow identity" cosign verify "$TARGET" "${ID_GH[@]}"
expect ok   "verify image, any identity (regexp .*)" retry cosign verify "$TARGET" --certificate-identity-regexp '.*' --certificate-oidc-issuer-regexp '.*'

banner "Part 2: the Fulcio certificate"
openssl x509 -inform der -in /c/image-cert.der -noout -text \
  | grep -E 'Issuer:|Not Before|Not After|email:|URI:|1\.3\.6\.1\.4\.1\.57264\.1\.(1|8):|https://|Code Signing|Signed Certificate Timestamp' \
  | sed 's/^ */  /'
"$PY" - "$(openssl x509 -inform der -in /c/image-cert.der -noout -startdate -enddate | tr '\n' ' ')" $O <<'EOF'
import datetime as d, json, re, sys
dates, O = sys.argv[1], sys.argv[2]
nb, na = (d.datetime.strptime(x, "%b %d %H:%M:%S %Y GMT").replace(tzinfo=d.timezone.utc)
          for x in re.findall(r"=(\w+ +\d+ [\d:]+ \d+ GMT)", dates))
line = [l for l in open(f"{O}/image-sigs.jsonl", encoding="utf-8") if '"certificate"' in l][0]
t = int(json.loads(line)["verificationMaterial"]["tlogEntries"][0]["integratedTime"])
at = d.datetime.fromtimestamp(t, d.timezone.utc)
print(f"  validity {na - nb}; logged at {at:%H:%M:%S}, inside the window: {nb <= at <= na}")
if not nb <= at <= na: sys.exit("UNEXPECTED: log time outside certificate validity")
EOF

banner "Part 3: verify-blob on the release checksums"
for f in cosign_checksums.txt cosign_checksums.txt.sigstore.json; do retry curl -4 -fsSL -o $O/$f $REL/$f; done
cp $O/cosign_checksums.txt $O/tampered.txt; printf ' ' >> $O/tampered.txt
VB=(verify-blob --bundle /c/cosign_checksums.txt.sigstore.json)
expect ok   "right identity"                cosign "${VB[@]}" /c/cosign_checksums.txt "${ID_OK[@]}"
expect fail "tampered file (one byte added)" cosign "${VB[@]}" /c/tampered.txt "${ID_OK[@]}"
expect fail "GitHub workflow identity"      cosign "${VB[@]}" /c/cosign_checksums.txt "${ID_GH[@]}"
expect fail "right identity, wrong issuer"  cosign "${VB[@]}" /c/cosign_checksums.txt \
  --certificate-identity keyless@projectsigstore.iam.gserviceaccount.com --certificate-oidc-issuer https://token.actions.githubusercontent.com
expect ok   "any identity (regexp .*)"      cosign "${VB[@]}" /c/cosign_checksums.txt --certificate-identity-regexp '.*' --certificate-oidc-issuer-regexp '.*'

banner "Part 4: offline verification and the trust root"
docker run --rm -v f6-sigstore:/s alpine:3.14.0 find /s -type f | sed 's/^/  TUF cache: /'
docker run --rm -v f6-sigstore:/s -v "$SRC/$O:/o" alpine:3.14.0 sh -c 'cp "$(find /s -name trusted_root.json | sed -n 1p)" /o/trusted_root.json'
NET=none expect fail "--network none, cached TUF metadata only" cosign "${VB[@]}" /c/cosign_checksums.txt "${ID_OK[@]}"
NET=none expect ok   "--network none, --trusted-root file"      cosign "${VB[@]}" /c/cosign_checksums.txt "${ID_OK[@]}" --trusted-root /c/trusted_root.json
"$PY" - $O <<'EOF'
import base64, json, sys
O = sys.argv[1]
t = json.load(open(f"{O}/trusted_root.json", encoding="utf-8"))
for k in ("certificateAuthorities", "tlogs", "ctlogs", "timestampAuthorities"):
    for x in t.get(k, []):
        vf = x.get("publicKey", {}).get("validFor") or x.get("validFor") or {}
        print(f"  {k:<22} {x.get('baseUrl') or x.get('uri'):<48} {vf.get('start', '')[:10]} -> {vf.get('end', 'open')[:10]}")
for i, log in enumerate(t["tlogs"]):
    der = base64.b64encode(base64.b64decode(log["publicKey"]["rawBytes"])).decode()
    open(f"{O}/rekor{i}.pem", "w").write("-----BEGIN PUBLIC KEY-----\n" + "\n".join(der[j:j + 64] for j in range(0, len(der), 64)) + "\n-----END PUBLIC KEY-----\n")
EOF

banner "Part 5: Rekor inclusion proof and checkpoint, by hand"
"$PY" f6/rekor_proof.py $O/cosign_checksums.txt.sigstore.json $O | sed 's/^/  /' | tee $O/proof.txt
grep -q "match: True" $O/proof.txt || fail "inclusion proof"
"$PY" f6/rekor_proof.py $O/cosign_checksums.txt.sigstore.json $O --tamper | sed -n 2p | sed 's/^/  tampered entry: /'
echo "  checkpoint signature with Rekor's key from trusted_root.json: $(openssl dgst -sha256 -verify /c/rekor0.pem -signature /c/checkpoint.sig /c/checkpoint.body)"
printf 'x' >> $O/checkpoint.body
set +e; r=$(openssl dgst -sha256 -verify /c/rekor0.pem -signature /c/checkpoint.sig /c/checkpoint.body 2>&1); set -e
echo "  same signature, one byte added to the checkpoint: $r"
case "$r" in *"Verified OK"*) fail "tampered checkpoint verified" ;; esac

banner "Part 6: Rekor consistency since the signature"
retry curl -4 -fsS https://rekor.sigstore.dev/api/v1/log -o $O/rekor-log.json
read -r OLD NEW TID < <("$PY" -c "import json,sys; b=json.load(open(sys.argv[1])); l=json.load(open(sys.argv[2]))
print(b['verificationMaterial']['tlogEntries'][0]['inclusionProof']['treeSize'], l['treeSize'], l['treeID'])" \
  $O/cosign_checksums.txt.sigstore.json $O/rekor-log.json | tr -d '\015')   # Windows Python prints CRLF
retry curl -4 -fsS "https://rekor.sigstore.dev/api/v1/log/proof?firstSize=$OLD&lastSize=$NEW&treeID=$TID" -o $O/rekor-consistency.json
"$PY" f6/rekor_consistency.py $O/cosign_checksums.txt.sigstore.json $O/rekor-log.json $O/rekor-consistency.json | sed 's/^/  /' | tee $O/consistency.txt
grep -q "prefix of the current tree): True" $O/consistency.txt || fail "consistency proof"
banner "F6 lab: all results as expected"
