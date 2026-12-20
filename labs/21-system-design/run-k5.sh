#!/usr/bin/env bash
# K5 lab: responding to a compromised dependency, measured.
#   1. SBOMs (Syft) for six images already used by the handbook's labs, and the time each takes
#   2. "zlib is compromised": which images hold it? One package name against every name it goes by, checked against
#      each image's own package manager (dpkg-query, apk) as a control; and a Go module found inside binaries
#   3. Blocking the affected image at admission (kind, Kubernetes 1.37): a ValidatingAdmissionPolicy that denies one
#      digest, tested with server-side dry runs; the same image by tag; then a second policy requiring digests
# Needs Docker, kind, kubectl, syft, bash and Python 3. Uses local images only (no pulls for the SBOMs).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=k5; CTX=kind-k5
OUT="$HERE/out/k5-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/sbom"
IMAGES="busybox:1.37 postgres:18.7 haproxy:3.2.9 prom/prometheus:v3.16.0 nicolaka/netshoot:v0.9 grafana/loki:3.7.10"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round, "sorted": sorted, "len": len}))'
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
sb() { "$PYH" "$(winpath "$HERE/k5sbom.py")" "$@" "" 2>/dev/null | tr -d '\r'; }
sbq() { local c=$1; shift; "$PYH" "$(winpath "$HERE/k5sbom.py")" "$c" "$(winpath "$OUT/sbom")" "$@" | tr -d '\r'; }
now() { "$PYH" -c 'import time; print(time.time())'; }
K() { kubectl --context $CTX "$@"; }
one() { tr '\n' ' ' | sed 's/  */ /g; s/ $//'; }
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; true; }

section "1. SBOMs for six images"
[ -n "$PYH" ] || { bad "needs Python 3"; exit 1; }
command -v syft >/dev/null || { bad "needs syft on PATH"; exit 1; }
for i in $IMAGES; do docker image inspect $i >/dev/null 2>&1 || docker pull -q $i >/dev/null || { bad "cannot get $i"; exit 1; }; done
echo "  $(syft version 2>/dev/null | grep -m1 '^Version' | tr -s ' ')"
total=0
for i in $IMAGES; do
  f="$OUT/sbom/$(echo $i | tr '/:' '__').json"; t0=$(now)
  syft "docker:$i" -q -o syft-json="$(winpath "$f")" 2>/dev/null
  dt=$("$PYH" -c "print(round($(now) - $t0, 1))"); total=$("$PYH" -c "print(round($total + $dt, 1))")
  echo "  $i: $(sbq summary | js "d['result']['$(echo $i | tr '/:' '__')']") packages in $dt s"
done
n=$(sbq summary | js 'len(d["result"])')
[ "$n" = 6 ] && ok "six SBOMs generated in $total s in all" || bad "SBOMs: $n"

section "2. Which images hold zlib, and which golang.org/x/net?"
one_name=$(sbq find zlib1g); all_names=$(sbq findany zlib)
echo "  search for the Debian name zlib1g: $(echo "$one_name" | js 'sorted(d["result"])')"
echo "  search for anything named or with a purl containing zlib: $(echo "$all_names" | js 'sorted(d["result"])') ($(echo "$all_names" | js 'd["seconds"]') s over stored SBOMs)"
echo "$all_names" | js '"\n".join("    %s: %s" % (k, "; ".join("%s %s %s" % tuple(x) for x in v)) for k, v in sorted(d["result"].items()))'
# control: the images' own package managers
cp=$(docker run --rm --entrypoint dpkg-query postgres:18.7 -W -f='${Version}' zlib1g 2>/dev/null | tr -d '\r')
ch=$(docker run --rm --entrypoint dpkg-query haproxy:3.2.9 -W -f='${Version}' zlib1g 2>/dev/null | tr -d '\r')
cn=$(docker run --rm --entrypoint apk nicolaka/netshoot:v0.9 info -v 2>/dev/null | tr -d '\r' | grep '^zlib-[0-9]' | sed 's/^zlib-//')
echo "  control from the images' package managers: postgres zlib1g $cp, haproxy zlib1g $ch, netshoot apk zlib $cn"
sv=$(echo "$all_names" | js '{k: [x[1] for x in v if x[0] in ("zlib1g", "zlib")] for k, v in d["result"].items()}')
gx=$(sbq find golang.org/x/net)
echo "  golang.org/x/net inside binaries: $(echo "$gx" | js '"; ".join("%s %s" % (k, ",".join(sorted({x[1] for x in v}))) for k, v in sorted(d["result"].items()))')"
[ "$(echo "$one_name" | js 'len(d["result"])')" = 2 ] && [ "$(echo "$all_names" | js 'len([k for k, v in d["result"].items() if any(x[0] in ("zlib1g", "zlib") for x in v)])')" = 3 ] \
   && echo "$sv" | grep -q "$cp" && echo "$sv" | grep -q "$ch" && echo "$sv" | grep -q "$cn" && [ -n "$cp" ] && [ -n "$cn" ] \
   && [ "$(echo "$gx" | js 'len(d["result"])')" -ge 2 ] \
  && ok "the Debian name found 2 images, but zlib ships under another name in the Alpine-based one: searching every name found 3, and each SBOM version matched the image's own package manager; a Go module turned up inside the binaries of $(echo "$gx" | js 'len(d["result"])') images, where an OS package manager would not list it" \
  || bad "inventory: one=$one_name cp=$cp ch=$ch cn=$cn"

section "3. Blocking the affected image at admission"
command -v kind >/dev/null && command -v kubectl >/dev/null || { bad "needs kind and kubectl"; exit 1; }
trap cleanup EXIT
kind get clusters 2>/dev/null | grep -qx $CLUSTER || kind create cluster --name $CLUSTER --image kindest/node:v1.37.0 --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
DG=$(docker image inspect busybox:1.37 --format '{{range .RepoDigests}}{{println .}}{{end}}' | tr -d '\r' | grep -m1 '^busybox@' | sed 's/.*@//')
OTHER=$(docker image inspect haproxy:3.2.9 --format '{{range .RepoDigests}}{{println .}}{{end}}' | tr -d '\r' | grep -m1 '^haproxy@' | sed 's/.*@//')
echo "  busybox:1.37 digest (stands for the compromised image): $DG"
K create ns k5 >/dev/null 2>&1; K label ns k5 k5=test --overwrite >/dev/null
cat > "$OUT/blocked.yaml" <<EOF
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: blocked-digests}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [pods]}]
  validations:
    - expression: "object.spec.containers.all(c, !c.image.endsWith('@$DG'))"
      message: image digest is on the blocked list (compromised dependency)
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: blocked-digests}
spec:
  policyName: blocked-digests
  validationActions: [Deny]
  matchResources: {namespaceSelector: {matchLabels: {k5: test}}}
EOF
cat > "$OUT/require.yaml" <<'EOF'
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicy
metadata: {name: require-digests}
spec:
  failurePolicy: Fail
  matchConstraints:
    resourceRules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [pods]}]
  validations:
    - expression: "object.spec.containers.all(c, c.image.contains('@sha256:'))"
      message: images must be referenced by digest
---
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingAdmissionPolicyBinding
metadata: {name: require-digests}
spec:
  policyName: require-digests
  validationActions: [Deny]
  matchResources: {namespaceSelector: {matchLabels: {k5: test}}}
EOF
K apply -f "$(winpath "$OUT/blocked.yaml")" >/dev/null; sleep 3
try() { K -n k5 run "p$RANDOM" --image="$1" --restart=Never --dry-run=server -o name 2>&1 | one | cut -c1-200; }
b1=$(try "busybox@$DG"); b2=$(try "busybox:1.37"); b3=$(try "haproxy@$OTHER")
echo "  blocked digest only: busybox@digest -> $b1"
echo "                       busybox:1.37 (the same image by tag) -> $b2"
echo "                       haproxy@digest (another image) -> $b3"
K apply -f "$(winpath "$OUT/require.yaml")" >/dev/null; sleep 3
b4=$(try "busybox:1.37"); b5=$(try "haproxy@$OTHER")
echo "  plus require digests: busybox:1.37 -> $b4"
echo "                        haproxy@digest -> $b5"
echo "$b1" | grep -q "blocked list" && echo "$b2" | grep -q "^pod/" && echo "$b3" | grep -q "^pod/" && echo "$b4" | grep -q "referenced by digest" && echo "$b5" | grep -q "^pod/" \
  && ok "a digest denylist refused the compromised image by digest but admitted the same image by tag; requiring digests closed that path while other images by digest still passed" \
  || bad "admission: $b1 | $b2 | $b3 | $b4 | $b5"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
