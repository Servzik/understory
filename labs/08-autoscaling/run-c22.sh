#!/usr/bin/env bash
# C22 lab: autoscaling control loops on one kind node.
#
#   Part 1  HPA without a CPU request: what the HPA reports
#   Part 2  HPA under load: the first decision against the formula, steady state and tolerance, and scale-down with
#           the default 300 s stabilisation window against a 30 s window (two identical Deployments, same load)
#   Part 3  In-place pod resize (the resize subresource): CPU without a restart, memory with RestartContainer,
#           a request the node cannot fit, and a resize through the main resource
#   Part 4  KEDA: a worker scaled on Redis list length, from zero and back to zero
#   Part 5  VPA in InPlaceOrRecreate mode on an under-requested Deployment under load
#
# Parts 3 to 5 run while Part 2 waits for its scale-down. Cluster autoscaling (Cluster Autoscaler, Karpenter) needs
# real nodes to add and is covered from documentation only.
# Needs: Docker, kind, kubectl, helm, internet (charts and images). About 25 to 30 minutes. KEEP=1 keeps cluster c22.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
mkdir -p out
export HELM_REPOSITORY_CONFIG="$PWD/out/helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/out/helm-cache"
METRICS_SERVER_CHART=3.14.0 KEDA_CHART=2.21.1 VPA_CHART=0.17.0
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
now() { date +%s; }
K="kubectl --context kind-c22"
H="helm --kube-context kind-c22"
hinstall() { # hinstall <release> <chart> <repo> <version> <namespace> [args...]: idempotent, retried
  local r=$1 c=$2 repo=$3 v=$4 ns=$5; shift 5
  $H -n "$ns" status "$r" >/dev/null 2>&1 && return 0
  for i in 1 2 3; do
    $H install "$r" "$c" --repo "$repo" --version "$v" -n "$ns" --create-namespace --wait --timeout 12m "$@" >"out/c22-helm-$r.log" 2>&1 && return 0
    $H -n "$ns" uninstall "$r" >/dev/null 2>&1 || true; sleep 10
  done
  fail "helm install $r"
}

for i in 1 2 3; do kind get clusters | grep -qx c22 && break; kind create cluster --name c22 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx c22 || fail "could not create c22"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
t=$(now)
hinstall metrics-server metrics-server https://kubernetes-sigs.github.io/metrics-server $METRICS_SERVER_CHART kube-system --set 'args={--kubelet-insecure-tls}'
hinstall keda keda https://kedacore.github.io/charts $KEDA_CHART keda
hinstall vpa vertical-pod-autoscaler https://kubernetes.github.io/autoscaler $VPA_CHART kube-system
echo "installed metrics-server (chart $METRICS_SERVER_CHART), KEDA $KEDA_CHART, VPA chart $VPA_CHART ($($K -n kube-system get deploy -l app.kubernetes.io/name=vertical-pod-autoscaler -o jsonpath='{.items[0].spec.template.spec.containers[0].image}' 2>/dev/null | sed 's/.*://')) in $(( $(now) - t )) s"
# a kept cluster (KEEP=1): start the workloads from scratch
$K delete ns hpa queue --ignore-not-found --wait=true >/dev/null
$K create ns hpa >/dev/null
$K -n hpa create configmap burn --from-file=burn.py >/dev/null
$K apply -f c22-apps.yaml -f c22-vertical.yaml -f c22-keda.yaml >/dev/null
$K -n hpa rollout status deploy/web-default deploy/web-fast deploy/nores deploy/load deploy/vpa-demo --timeout=600s >/dev/null
$K -n queue rollout status deploy/redis --timeout=600s >/dev/null
$K -n hpa wait --for=condition=Ready pod/resize --timeout=300s >/dev/null

banner "Part 1: HPA with no CPU request"
for i in $(seq 1 40); do
  [ "$($K -n hpa get hpa web-default -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}')" != "" ] && break; sleep 5
done
echo "  web-default (200m request): $($K -n hpa get hpa web-default --no-headers | awk '{print $3, $4}')"
echo "  nores (no request):         $($K -n hpa get hpa nores --no-headers | awk '{print $3, $4}')"
echo "    $($K -n hpa get hpa nores -o jsonpath='{range .status.conditions[?(@.type=="ScalingActive")]}ScalingActive={.status} {.reason}: {.message}{end}' | sed -E 's/Pod nores-[a-z0-9-]+/Pod nores-.../')"
$K -n hpa get hpa nores -o jsonpath='{.status.conditions[?(@.type=="ScalingActive")].reason}' | grep -q FailedGetResourceMetric || fail "HPA without requests did not report FailedGetResourceMetric"

banner "Part 2: HPA under load (runs in the background while Parts 3 to 5 run)"
LOAD=150
T0=$(now)
for s in web-default web-fast; do $K -n hpa exec deploy/load -- fortio load -qps 25 -c 8 -t ${LOAD}s -quiet "http://$s:8080/" >"out/c22-load-$s.txt" 2>&1 & done
rm -f out/c22-stop
( while [ ! -f out/c22-stop ]; do
    echo "$(( $(now) - T0 )) $($K -n hpa get hpa web-default -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization} {.status.desiredReplicas} {.status.currentReplicas}') $($K -n hpa get hpa web-fast -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization} {.status.desiredReplicas} {.status.currentReplicas}')"
    sleep 5
  done ) >out/c22-hpa.log 2>/dev/null &
SAMPLER=$!
echo "  25 requests/s x 20 ms CPU (about 0.5 CPU) to each of web-default and web-fast for ${LOAD} s; sampling every 5 s"

banner "Part 3: in-place pod resize"
st() { $K -n hpa get pod resize -o jsonpath="{.status.containerStatuses[0].resources.$1} restarts={.status.containerStatuses[0].restartCount}"; }
cg() { $K -n hpa exec resize -- cat "/sys/fs/cgroup/$1"; }
echo "  start: cpu $(st limits.cpu), cgroup cpu.max '$(cg cpu.max)'; memory $(st limits.memory), memory.max $(cg memory.max)"
t=$(date +%s%3N)
$K -n hpa patch pod resize --subresource resize -p '{"spec":{"containers":[{"name":"web","resources":{"requests":{"cpu":"300m"},"limits":{"cpu":"600m"}}}]}}' >/dev/null
until [ "$($K -n hpa get pod resize -o jsonpath='{.status.containerStatuses[0].resources.limits.cpu}')" = 600m ]; do sleep 0.5; done
echo "  cpu limit 200m -> 600m (NotRequired): applied after $(( $(date +%s%3N) - t )) ms; $(st limits.cpu), cgroup cpu.max '$(cg cpu.max)'"
CPU_ST=$(st limits.cpu)
t=$(date +%s%3N)
$K -n hpa patch pod resize --subresource resize -p '{"spec":{"containers":[{"name":"web","resources":{"requests":{"memory":"96Mi"},"limits":{"memory":"192Mi"}}}]}}' >/dev/null
for i in $(seq 1 240); do [ "$($K -n hpa get pod resize -o jsonpath='{.status.containerStatuses[0].resources.limits.memory}')" = 192Mi ] && break; sleep 0.5; done
for i in $(seq 1 60); do $K -n hpa exec resize -- true >/dev/null 2>&1 && break; sleep 1; done
echo "  memory limit 128Mi -> 192Mi (RestartContainer): applied after $(( $(date +%s%3N) - t )) ms; $(st limits.memory), memory.max $(cg memory.max)"
echo "  events: $($K -n hpa get events --field-selector involvedObject.name=resize -o jsonpath='{range .items[*]}{.reason}: {.message}{"\n"}{end}' | grep -E 'Killing|ResizeStarted' | sed -E 's/\{.*//' | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
big=$($K -n hpa patch pod resize --subresource resize -p '{"spec":{"containers":[{"name":"web","resources":{"requests":{"cpu":"500"},"limits":{"cpu":"500"}}}]}}' 2>&1 | tail -1 || true)
main=$($K -n hpa patch pod resize -p '{"spec":{"containers":[{"name":"web","resources":{"requests":{"cpu":"200m"}}}]}}' 2>&1 | sed -n 1p | cut -c1-150 || true)
echo "  request 500 CPUs on a 32-CPU node: $big"
echo "  same change through the main pod resource: $main ..."
case "$CPU_ST" in *restarts=0) ;; *) fail "CPU resize restarted the container" ;; esac
case "$(st limits.memory)" in *restarts=1) ;; *) fail "memory resize with RestartContainer did not restart exactly once" ;; esac
case "$big" in *"enough allocatable"*) ;; *) fail "oversized resize was not refused" ;; esac
case "$main" in *Forbidden*) ;; *) fail "resize through the main resource was not refused" ;; esac

banner "Part 4: KEDA, from zero on a Redis list"
w() { $K -n queue get deploy worker -o jsonpath='{.spec.replicas}'; }
for i in $(seq 1 60); do [ "$($K -n queue get scaledobject worker -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ] && break; sleep 2; done
echo "  before: worker replicas $(w), KEDA's HPA: $($K -n queue get hpa keda-hpa-worker -o jsonpath='min {.spec.minReplicas} max {.spec.maxReplicas}')"
TK=$(now)
$K -n queue exec deploy/redis -- sh -c 'for i in $(seq 1 40); do redis-cli RPUSH jobs j$i >/dev/null; done'
first=""; peak=0; empty=""; zero=""
for i in $(seq 1 60); do
  r=$(w); r=${r:-0}; len=$($K -n queue exec deploy/redis -- redis-cli LLEN jobs | tr -d '\r')
  [ -z "$first" ] && [ "$r" -gt 0 ] && first=$(( $(now) - TK ))
  [ "$r" -gt "$peak" ] && peak=$r
  [ -z "$empty" ] && [ "$len" = 0 ] && empty=$(( $(now) - TK ))
  [ -n "$empty" ] && [ "$r" = 0 ] && { zero=$(( $(now) - TK )); break; }
  echo "$(( $(now) - TK )) len=$len replicas=$r" >>out/c22-keda.log; sleep 3
done
echo "  40 jobs pushed (target 5 per replica, workers pop 1 per second): first replica after ${first:-?} s, peak $peak replicas, queue empty after ${empty:-?} s, back to 0 after ${zero:-never} s (cooldownPeriod 30 s)"
[ -n "$first" ] && [ "$first" -le 30 ] || fail "KEDA did not activate within 30 s"
[ -n "$zero" ] || fail "KEDA did not scale back to zero"
[ "$peak" -ge 2 ] || fail "KEDA never scaled beyond one replica"

banner "Part 5: VPA in InPlaceOrRecreate mode"
TV=$(now); POD0=$($K -n hpa get pod -l app=vpa-demo -o jsonpath='{.items[0].metadata.name}')
$K -n hpa exec deploy/load -- fortio load -qps 25 -c 8 -t 300s -quiet http://vpa-demo:8080/ >out/c22-load-vpa.txt 2>&1 &
echo "  vpa-demo requests cpu 50m (limit 1) and memory 32Mi (limit 256Mi); minAllowed 50m/32Mi, maxAllowed 1/256Mi; load about 0.5 CPU"
rec=""; applied=""
for i in $(seq 1 60); do
  c=$($K -n hpa get vpa vpa-demo -o jsonpath='{.status.recommendation.containerRecommendations[0].target.cpu}')
  [ -z "$rec" ] && [ -n "$c" ] && [ "$($K -n hpa get vpa vpa-demo -o jsonpath='{.status.recommendation.containerRecommendations[0].target.cpu}' | sed 's/m$//')" -gt 200 ] 2>/dev/null && rec="$(( $(now) - TV )) s: cpu $c"
  req=$($K -n hpa get pod -l app=vpa-demo -o jsonpath='{.items[0].spec.containers[0].resources.requests.cpu}')
  [ -n "$rec" ] && [ "$req" != 50m ] && { applied=$(( $(now) - TV )); break; }
  sleep 5
done
POD1=$($K -n hpa get pod -l app=vpa-demo -o jsonpath='{.items[0].metadata.name}')
echo "  first recommendation above 200m: ${rec:-none}"
echo "  applied to the pod after ${applied:-never} s; pod $( [ "$POD0" = "$POD1" ] && echo 'unchanged (same name)' || echo "replaced ($POD0 -> $POD1)"), restarts $($K -n hpa get pod "$POD1" -o jsonpath='{.status.containerStatuses[0].restartCount}')"
echo "  pod resources now: $($K -n hpa get pod "$POD1" -o jsonpath='requests {.spec.containers[0].resources.requests.cpu}/{.spec.containers[0].resources.requests.memory}, limits {.spec.containers[0].resources.limits.cpu}/{.spec.containers[0].resources.limits.memory}')"
echo "  VPA target: $($K -n hpa get vpa vpa-demo -o jsonpath='{.status.recommendation.containerRecommendations[0].target}')"
echo "  events: $($K -n hpa get events -o jsonpath='{range .items[*]}{.reason}{"\n"}{end}' | grep -E 'ResizedByVPA|EvictedByVPA' | sort | uniq -c | tr -s ' ' | tr '\n' ';')"
[ -n "$applied" ] || fail "VPA did not apply a recommendation"
[ "$POD0" = "$POD1" ] || fail "VPA recreated the pod instead of resizing it in place"

banner "Part 2 results: HPA"
# wait until the default HPA is back at 1 replica (its 300 s window), at most 12 minutes after the load started
until awk 'NF == 7 {l=$4; t=$1} END{exit !(l == 1 && t > 200)}' out/c22-hpa.log || [ $(( $(now) - T0 )) -gt 720 ]; do sleep 5; done
touch out/c22-stop; wait "$SAMPLER" 2>/dev/null || true
awk -v L=$LOAD '
  # columns: t  def_util def_desired def_current  fast_util fast_desired fast_current
  NF != 7 { next }   # a sample taken while a metric was missing
  !up && $3 > 1 { up=1; printf "  first scale-up decision at %d s: utilisation %d%% of request on 1 replica -> desired %d (formula ceil(1 x %d/50) = %d)\n", $1, $2, $3, $2, int(($2+49)/50) }
  $1 > 90 && $1 <= L { n++; du+=$2; dr=$4; fu+=$5; fr=$7 }
  $1 > L && !fend && $7 == 1 { fend=$1 }
  $1 > L && !dend && $4 == 1 { dend=$1 }
  END {
    printf "  steady state (90 s to end of load): web-default %d replicas at %d%% average, web-fast %d replicas at %d%% average\n", dr, du/n, fr, fu/n
    printf "  after the load stopped at %d s: web-fast (stabilizationWindowSeconds 30) back to 1 after %d s; web-default (default 300) after %d s\n", L, fend-L, dend-L
  }' out/c22-hpa.log | tee out/c22-hpa-summary.txt
awk 'NR==1 || $1 % 30 < 5' out/c22-hpa.log | awk '{printf "    t=%3ss  default %s%% %s/%s   fast %s%% %s/%s\n", $1, $2, $3, $4, $5, $6, $7}' | sed -n 1,30p
up=$(grep -oE 'desired [0-9]+ \(formula ceil\(1 x [0-9]+/50\) = [0-9]+' out/c22-hpa-summary.txt | awk '{print $2, $NF}')
read -r got want <<<"$up"
[ "$got" = "$want" ] || fail "first HPA decision ($got) differs from the formula ($want)"
fend=$(grep -oE 'web-fast \(stabilizationWindowSeconds 30\) back to 1 after [0-9]+' out/c22-hpa-summary.txt | awk '{print $NF}')
dend=$(grep -oE 'default 300\) after -?[0-9]+' out/c22-hpa-summary.txt | awk '{print $NF}')
[ "$fend" -le 120 ] || fail "30 s window took $fend s to scale down"
[ "$dend" -ge 280 ] || fail "default window scaled down after only $dend s"

banner "C22 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name c22 >/dev/null 2>&1 && { echo "cluster c22 deleted"; break; }; sleep 5; done
fi
