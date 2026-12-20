#!/usr/bin/env bash
# G13 lab: hypothesis-driven chaos experiments with Chaos Mesh 2.8.8 on kind.
#
# System: frontend (3 replicas, Python, 500 ms timeout to the backend) -> backend (3 replicas of Fortio), namespace shop.
# Steady state: measured in 5 s windows of 50 requests a second to the frontend: error ratio and p99 latency.
# Every experiment states its hypothesis, a blast radius (namespace shop, label app=backend) and, for the last one, an
# automated abort condition (a window above 5% errors deletes the fault).
#
#   0  Baseline: four windows without faults
#   E1 "Killing one backend pod keeps every window under 1% errors"           PodChaos pod-kill, mode one
#   E2 "100 ms more latency on the backend keeps errors under 1% and p99 < 500 ms"   NetworkChaos delay
#   E3 "600 ms more latency": expected to breach; the abort rule removes the fault; time to recover
#
# Needs: Docker, kind, kubectl, helm, internet. About 10 minutes. KEEP=1 keeps cluster g13.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
CHAOS=2.8.8
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
mkdir -p out
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
K="kubectl --context kind-g13"
doc() { awk -v n="$1" 'BEGIN{RS="---\n"} $0 ~ "name: "n"," {printf "%s", $0}' g13/chaos.yaml; }
# one 5 s window: "<errors %> <p99 ms> <codes>"
win() {
  $K -n shop exec deploy/load -- fortio load -quiet -json - -allow-initial-errors -qps 50 -c 8 -t 5s http://frontend:8080/ 2>/dev/null \
    | "$PY" -c "
import json, sys
d = json.load(sys.stdin); r = d['RetCodes']; t = sum(r.values())
p = {x['Percentile']: x['Value'] * 1000 for x in d['DurationHistogram']['Percentiles']}
print('%.1f %.0f %s' % (100 * (t - r.get('200', 0)) / t, p[99], ','.join('%s:%d' % kv for kv in sorted(r.items()))))" | tr -d '\r'
}
windows() { # windows <label> <n>: print and return the worst error % and worst p99
  local worst_e=0 worst_p=0 e p c
  for i in $(seq 1 "$2"); do
    read -r e p c < <(win)
    echo "    $1 window $i: errors $e%, p99 $p ms ($c)"
    worst_e=$(awk -v a="$worst_e" -v b="$e" 'BEGIN{print (b > a) ? b : a}'); worst_p=$(( p > worst_p ? p : worst_p ))
  done
  echo "$worst_e $worst_p" >out/g13-worst.txt
}

banner "Setup"
for i in 1 2 3; do kind get clusters | grep -qx g13 && break; kind create cluster --name g13 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx g13 || fail "could not create g13"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
[ -s out/chaos-mesh-$CHAOS.tgz ] || for i in 1 2 3 4 5; do curl -4 -sfL -o out/chaos-mesh-$CHAOS.tgz "https://charts.chaos-mesh.org/chaos-mesh-$CHAOS.tgz" && break; sleep 5; done
helm --kube-context kind-g13 -n chaos-mesh status chaos-mesh >/dev/null 2>&1 || \
  helm --kube-context kind-g13 install chaos-mesh out/chaos-mesh-$CHAOS.tgz -n chaos-mesh --create-namespace \
    --set chaosDaemon.runtime=containerd --set chaosDaemon.socketPath=/run/containerd/containerd.sock --set dashboard.create=false \
    --wait --timeout 10m >out/g13-helm.log 2>&1 || fail "chaos mesh install"
$K -n shop delete podchaos,networkchaos --all >/dev/null 2>&1 || true
$K create ns shop --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n shop create configmap frontend --from-file=g13/frontend.py --dry-run=client -o yaml | $K apply -f - >/dev/null
$K apply -f g13/app.yaml >/dev/null
$K -n shop rollout status deploy/backend deploy/frontend deploy/load --timeout=300s >/dev/null
echo "  Chaos Mesh $($K -n chaos-mesh get deploy chaos-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'), chaos-daemon on $($K -n chaos-mesh get ds chaos-daemon -o jsonpath='{.status.numberReady}') node(s)"
for i in 1 2 3; do win >/dev/null; done   # warm up connections and caches

banner "0. Baseline (steady state)"
windows baseline 4; read -r BE BP <out/g13-worst.txt
echo "  steady state: worst window $BE% errors, p99 up to $BP ms"
[ "$(awk -v e="$BE" 'BEGIN{print (e <= 1)}')" = 1 ] || fail "no steady state to experiment on"

banner "E1: kill one backend pod (hypothesis: every window under 1% errors)"
P0=$($K -n shop get pods -l app=backend -o jsonpath='{.items[*].metadata.name}')
doc kill-one-backend | $K apply -f - >/dev/null
windows E1 6; read -r E1E E1P <out/g13-worst.txt
P1=$($K -n shop get pods -l app=backend -o jsonpath='{.items[*].metadata.name}')
echo "  backend pods before: $P0"
echo "  backend pods after:  $P1"
$K -n shop delete podchaos kill-one-backend >/dev/null
echo "  result: worst window $E1E% errors, p99 $E1P ms -> hypothesis $( [ "$(awk -v e="$E1E" 'BEGIN{print (e <= 1)}')" = 1 ] && echo HELD || echo DISPROVED)"
[ "$P0" != "$P1" ] || fail "no pod was killed"

banner "E2: +100 ms on the backend (hypothesis: under 1% errors and p99 < 500 ms)"
doc backend-delay-100ms | $K apply -f - >/dev/null; sleep 3
windows E2 5; read -r E2E E2P <out/g13-worst.txt
$K -n shop delete networkchaos backend-delay-100ms >/dev/null
echo "  result: worst window $E2E% errors, p99 $E2P ms (baseline up to $BP ms) -> hypothesis $( [ "$(awk -v e="$E2E" -v p="$E2P" 'BEGIN{print (e <= 1 && p < 500)}')" = 1 ] && echo HELD || echo DISPROVED)"
[ "$(awk -v e="$E2E" -v p="$E2P" 'BEGIN{print (e <= 1 && p < 500)}')" = 1 ] || fail "100 ms delay broke the steady state"
[ "$E2P" -ge $(( BP + 80 )) ] || fail "the delay did not show in p99 ($BP -> $E2P ms)"
sleep 5

banner "E3: +600 ms on the backend, with an abort condition (a window above 5% errors removes the fault)"
T0=$(date +%s); doc backend-delay-600ms | $K apply -f - >/dev/null; sleep 3
ABORT=""; CLEAN=0; RECOVER=""
for i in $(seq 1 16); do
  read -r e p c < <(win)
  echo "    E3 window $i (+$(( $(date +%s) - T0 ))s): errors $e%, p99 $p ms ($c)"
  if [ -z "$ABORT" ] && [ "$(awk -v e="$e" 'BEGIN{print (e > 5)}')" = 1 ]; then
    $K -n shop delete networkchaos backend-delay-600ms --wait=true >/dev/null; ABORT=$(( $(date +%s) - T0 ))
    echo "    ABORT at +${ABORT}s: steady state breached, fault deleted"
  elif [ -n "$ABORT" ]; then
    if [ "$(awk -v e="$e" 'BEGIN{print (e <= 1)}')" = 1 ]; then CLEAN=$((CLEAN + 1)); else CLEAN=0; fi
    [ "$CLEAN" -ge 2 ] && { RECOVER=$(( $(date +%s) - T0 - ABORT )); break; }
  fi
done
echo "  result: breach detected and aborted at +${ABORT:-never}s; two clean windows ${RECOVER:-never} s after the abort"
[ -n "$ABORT" ] || fail "600 ms delay did not breach the steady state"
[ -n "$RECOVER" ] && [ "$RECOVER" -le 40 ] || fail "steady state did not return after the abort"

banner "G13 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name g13 >/dev/null 2>&1 && { echo "cluster g13 deleted"; break; }; sleep 5; done
fi
