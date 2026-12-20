#!/usr/bin/env bash
# C16 lab: a service mesh (Istio 1.32.0) in sidecar and ambient mode, against no mesh.
#
#   Part 1  One kind cluster, Istio's ambient profile (istiod, istio-cni, ztunnel); the same Fortio server and client
#           in three namespaces: plain (no mesh), sidecar (injection), ambient (ztunnel)
#   Part 2  Latency at 500 requests per second, and the memory each mode costs
#   Part 3  How traffic is captured: iptables rules inside the pod's network namespace, and who listens there
#   Part 4  STRICT mTLS: a client outside the mesh is refused
#   Part 5  Ambient L7 policy: what ztunnel does with HTTP rules, a waypoint, and the bypass by pod IP
#
# Needs: Docker, kind, kubectl, internet (istioctl release, images, Gateway API CRDs). About 8 minutes.
# KEEP=1 keeps cluster c16. Latency numbers are from one laptop node; the script asserts orderings, not values.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
ISTIO=1.32.0
GWAPI=v1.6.1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
mkdir -p out/istio
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
fetch() { for i in 1 2 3 4 5 6; do curl -4 -sfL -o "$2" "$1" && return 0; sleep 5; done; fail "download $1"; }
doc() { awk -v n="$1" 'BEGIN{RS="---\n"} $0 ~ "name: "n"," {printf "%s", $0}' c16-policies.yaml; }

# istioctl for this platform, checked against the release's .sha256 file
case "$(uname -s)" in
  MINGW*|MSYS*) PKG=istioctl-$ISTIO-win-amd64.zip; BIN=out/istio/istioctl.exe ;;
  Linux) PKG=istioctl-$ISTIO-linux-amd64.tar.gz; BIN=out/istio/istioctl ;;
  Darwin) PKG=istioctl-$ISTIO-osx-arm64.tar.gz; [ "$(uname -m)" = arm64 ] || PKG=istioctl-$ISTIO-osx.tar.gz; BIN=out/istio/istioctl ;;
  *) fail "unsupported platform $(uname -s)" ;;
esac
if ! { [ -x "$BIN" ] && "$BIN" version --remote=false 2>/dev/null | tr -d '\015' | grep -qx "client version: $ISTIO"; }; then
  REL=https://github.com/istio/istio/releases/download/$ISTIO
  fetch "$REL/$PKG" "out/istio/$PKG"; fetch "$REL/$PKG.sha256" "out/istio/$PKG.sha256"
  (cd out/istio && sha256sum -c "$PKG.sha256" >/dev/null) || fail "istioctl checksum"
  case "$PKG" in *.zip) unzip -o -q "out/istio/$PKG" -d out/istio ;; *) tar -xzf "out/istio/$PKG" -C out/istio ;; esac
fi
I="$BIN --context kind-c16"

banner "Part 1: cluster, Istio $ISTIO (ambient profile), three namespaces"
for i in 1 2 3; do kind get clusters | grep -qx c16 && break; kind create cluster --config c16-kind.yaml --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx c16 || fail "could not create c16"
K="kubectl --context kind-c16"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
for i in 1 2 3; do $I install --set profile=ambient --skip-confirmation >out/c16-istio-install.log 2>&1 && break; [ $i = 3 ] && fail "istio install"; sleep 10; done
echo "  istio-system pods: $($K -n istio-system get pods -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' | sed -E 's/-[a-z0-9]{5}( |$)/ /g; s/-[a-f0-9]{8,10} / /g')"
$K apply -f c16-apps.yaml >/dev/null
# a kept cluster (KEEP=1) still has the last run's policies and waypoint: start from none
$K -n ambient delete authorizationpolicy,peerauthentication --all >/dev/null 2>&1 || true
$K -n sidecar delete peerauthentication --all >/dev/null 2>&1 || true
$K -n ambient delete gateway waypoint >/dev/null 2>&1 || true
$K label ns ambient istio.io/use-waypoint- >/dev/null 2>&1 || true
for n in plain sidecar ambient; do $K -n $n rollout status deploy/server deploy/client --timeout=600s >/dev/null; done
for n in plain sidecar ambient; do
  echo "  $n: server pod init containers (restartPolicy): [$($K -n $n get pod -l app=server -o jsonpath='{range .items[0].spec.initContainers[*]}{.name}({.restartPolicy}) {end}')] containers: [$($K -n $n get pod -l app=server -o jsonpath='{.items[0].spec.containers[*].name}')]"
done
# Istio injects the proxy as a Kubernetes native sidecar: an init container with restartPolicy Always
$K -n sidecar get pod -l app=server -o jsonpath='{range .items[0].spec.initContainers[*]}{.name}={.restartPolicy} {end}' | grep -q 'istio-proxy=Always' || fail "no native sidecar injected"
$K -n ambient get pod -l app=server -o jsonpath='{.items[0].spec.initContainers[*].name} {.items[0].spec.containers[*].name}' | grep -q istio-proxy && fail "sidecar in ambient namespace"

banner "Part 2: latency (Fortio, 500 qps, 8 connections, 20 s) and memory"
lat() { # lat <ns> <tag>: prints "p50 p90 p99" in ms, and fails unless every request returned 200
  $K -n "$1" exec deploy/client -c fortio -- fortio load -qps 500 -t 20s -c 8 -json - -quiet http://server:8080/echo 2>/dev/null >"out/c16-lat-$2.json"
  "$PY" - "out/c16-lat-$2.json" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
p = {x['Percentile']: x['Value'] * 1000 for x in d['DurationHistogram']['Percentiles']}
assert list(d['RetCodes']) == ['200'], d['RetCodes']
print('%.2f %.2f %.2f' % (p[50], p[90], p[99]))
EOF
}
# warm up each path once (first connections, certificates), then measure
for n in plain sidecar ambient; do $K -n $n exec deploy/client -c fortio -- fortio load -qps 100 -t 3s -quiet http://server:8080/echo >/dev/null 2>&1 || true; done
read -r P50 P90 P99 < <(lat plain plain); echo "  plain:   p50 $P50 ms  p90 $P90  p99 $P99"
read -r S50 S90 S99 < <(lat sidecar sidecar); echo "  sidecar: p50 $S50 ms  p90 $S90  p99 $S99"
read -r A50 A90 A99 < <(lat ambient ambient); echo "  ambient: p50 $A50 ms  p90 $A90  p99 $A99"
gt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a > b)}'; }
gt "$S50" "$P50" || fail "sidecar not slower than no mesh"
gt "$S50" "$A50" || fail "ambient (L4 only) not faster than sidecar"
mem() { docker exec c16-control-plane crictl stats -o json | "$PY" -c '
import json, sys
for s in json.load(sys.stdin)["stats"]:
    a = s["attributes"]; l = a["labels"]; m = (s.get("memory") or {}).get("workingSetBytes")
    if m: print(l.get("io.kubernetes.pod.namespace"), l.get("io.kubernetes.pod.name").rsplit("-", 2)[0] if "-" in l.get("io.kubernetes.pod.name") else l.get("io.kubernetes.pod.name"), a["metadata"]["name"], round(int(m["value"]) / 2**20, 1))
'; }
mem | tr -d '\015' >out/c16-mem.txt
echo "  working set (MiB), proxies and apps:"
grep -E " (istio-proxy|discovery|install-cni|fortio) " out/c16-mem.txt | sort | sed 's/^/    /'
[ "$(grep -cE '^sidecar .* istio-proxy ' out/c16-mem.txt)" = 2 ] || fail "expected one sidecar per pod in namespace sidecar"

banner "Part 3: traffic capture inside the pod's network namespace"
podns() { # podns <ns> <cmd>: run cmd on the node inside the server pod's network namespace
  local pod; pod=$($K -n "$1" get pod -l app=server -o jsonpath='{.items[0].metadata.name}')
  docker exec c16-control-plane sh -c "cid=\$(crictl ps --pod \$(crictl pods --namespace $1 --name $pod -q) --name fortio -q | sed -n 1p); pid=\$(crictl inspect -o go-template --template '{{.info.pid}}' \$cid); nsenter -t \$pid -n $2"
}
for n in plain sidecar ambient; do
  podns $n iptables-save >"out/c16-iptables-$n.txt" 2>/dev/null || true
  podns $n "ss -ltnp" >"out/c16-listen-$n.txt"
  echo "  $n: REDIRECT rules: $(grep -oE 'REDIRECT --to-ports [0-9]+' "out/c16-iptables-$n.txt" | sort | uniq -c | awk '{printf "%s->%s ", $1, $4}')"
  echo "      listeners on 150xx: $(grep -oE ':150[0-9]{2} .*users:\(\("[a-z]+' "out/c16-listen-$n.txt" | sed -E 's/ .*\(\("/ /' | sort -u | tr '\n' ' ')"
done
grep -q 'REDIRECT' out/c16-iptables-plain.txt && fail "redirect rules without a mesh"
grep -q 'to-ports 15001' out/c16-iptables-sidecar.txt && grep -q 'to-ports 15006' out/c16-iptables-sidecar.txt || fail "sidecar capture rules"
grep -q 'uid-owner 1337' out/c16-iptables-sidecar.txt || fail "sidecar UID exemption"
grep -q 'to-ports 15001' out/c16-iptables-ambient.txt && grep -q 'to-ports 15006' out/c16-iptables-ambient.txt || fail "ambient capture rules"
grep -q '"ztunnel"' out/c16-listen-ambient.txt || fail "ztunnel not listening inside the ambient pod"
grep -q '"envoy"' out/c16-listen-sidecar.txt || fail "envoy not listening inside the sidecar pod"

banner "Part 4: STRICT mTLS"
req() { # req <from-ns> <url>: first HTTP status line or the error
  $K -n "$1" exec deploy/client -c fortio -- fortio curl -timeout 4s "$2" 2>&1 | grep -oE "HTTP/1.1 [0-9]+|connection reset by peer|EOF|i/o timeout" | sed -n 1p || true
}
for n in sidecar ambient; do doc strict | sed "s/namespace: NS/namespace: $n/" | $K apply -f - >/dev/null; done
sleep 8
m1=$(req plain http://server.sidecar:8080/echo); m2=$(req sidecar http://server.sidecar:8080/echo)
m3=$(req plain http://server.ambient:8080/echo); m4=$(req ambient http://server.ambient:8080/echo)
echo "  into sidecar: from plain '$m1', from sidecar '$m2'"
echo "  into ambient: from plain '$m3', from ambient '$m4'"
case "$m1|$m3" in *200*) fail "plain text accepted under STRICT" ;; esac
case "$m2|$m4" in "HTTP/1.1 200|HTTP/1.1 200") ;; *) fail "mesh client refused" ;; esac

banner "Part 5: ambient L7 policy, ztunnel and a waypoint"
cond() { $K -n ambient get authorizationpolicy "$1" -o jsonpath='{.status.conditions[0].message}'; }
doc allow-get | $K apply -f - >/dev/null 2>out/c16-warn-allow-get.txt; sleep 6
z1=$(req ambient http://server:8080/echo)
echo "  ALLOW methods [GET], selector, no waypoint: GET /echo '$z1'"
echo "    status: $(cond allow-get)"
$K -n ambient delete authorizationpolicy allow-get >/dev/null
doc deny-echo | $K apply -f - >/dev/null 2>out/c16-warn-deny-echo.txt; sleep 6
z2=$(req ambient http://server:8080/echo)
echo "  DENY paths [/echo], selector, no waypoint: GET /echo '$z2'"
echo "    kubectl warning: $(tr -d '\n' <out/c16-warn-deny-echo.txt)"
echo "    status: $(cond deny-echo)"
$K -n ambient delete authorizationpolicy deny-echo >/dev/null
case "$z1" in *200*) fail "ztunnel allowed traffic under an HTTP-only ALLOW" ;; esac
case "$z2" in *200*) ;; *) fail "ztunnel enforced an HTTP-only DENY" ;; esac

[ -s out/gateway-api-$GWAPI-standard.yaml ] || fetch https://github.com/kubernetes-sigs/gateway-api/releases/download/$GWAPI/standard-install.yaml out/gateway-api-$GWAPI-standard.yaml
$K apply --server-side -f out/gateway-api-$GWAPI-standard.yaml >/dev/null
$I waypoint apply -n ambient --enroll-namespace --wait >/dev/null
$K -n ambient wait --for=condition=Ready pod -l gateway.networking.k8s.io/gateway-name=waypoint --timeout=300s >/dev/null
SIP=$($K -n ambient get pod -l app=server -o jsonpath='{.items[0].status.podIP}')
for i in $(seq 1 20); do case "$(req ambient http://server:8080/echo)" in *200*) break ;; esac; sleep 2; done
doc waypoint-get-echo | $K apply -f - >/dev/null; sleep 6
w1=$(req ambient http://server:8080/echo); w2=$(req ambient http://server:8080/debug); w3=$(req ambient "http://$SIP:8080/debug")
echo "  waypoint + ALLOW GET /echo (targetRefs Service): /echo '$w1'  /debug '$w2'  /debug by pod IP '$w3'"
doc require-waypoint | $K apply -f - >/dev/null; sleep 6
r1=$(req ambient http://server:8080/echo); r2=$(req ambient "http://$SIP:8080/debug")
echo "  + require-waypoint (L4, only the waypoint's identity): /echo '$r1'  /debug by pod IP '$r2'"
case "$w1|$w2|$w3|$r1|$r2" in
  "HTTP/1.1 200|HTTP/1.1 403|HTTP/1.1 200|HTTP/1.1 200|"*) ;;
  *) fail "waypoint results differ from expected" ;;
esac
case "$r2" in *200*) fail "bypass by pod IP still open" ;; esac
read -r W50 W90 W99 < <(lat ambient waypoint); echo "  latency through the waypoint: p50 $W50 ms  p90 $W90  p99 $W99"
gt "$W50" "$A50" || fail "waypoint not slower than ztunnel only"
echo "  waypoint memory: $(mem | tr -d '\015' | awk '$2 == "waypoint" {print $4 " MiB"}')"

banner "C16 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name c16 >/dev/null 2>&1 && { echo "cluster c16 deleted"; break; }; sleep 5; done
fi
