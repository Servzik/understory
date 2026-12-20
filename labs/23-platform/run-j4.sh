#!/usr/bin/env bash
# J4 lab: noisy neighbours on a shared node. A "latency" tenant times a fixed unit of CPU work while a
# "noisy" tenant runs 8 busy loops, with and without CPU requests on the probe and limits on the noise.
# The kind node is limited to 4 CPUs in two ways, because the result depends on it:
#   quota   docker update --cpus 4           (CFS bandwidth over all host cores)
#   cpuset  docker update --cpuset-cpus 0-3  (4 dedicated cores, like a real 4-CPU node)
# Needs: Docker, kind, kubectl. About 8 minutes. KEEP=1 keeps the cluster `j4`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
K="kubectl --context kind-j4"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
mkdir -p out

probe() { # probe <name> [resources json]: run probe.py once in namespace latency, print its summary
  local n=$1 res=${2:-'{}'}
  $K -n latency delete pod "$n" --ignore-not-found >/dev/null 2>&1
  $K -n latency run "$n" --image=python:3.14.10-slim --restart=Never --overrides="{\"spec\":{\"containers\":[{\"name\":\"$n\",\"image\":\"python:3.14.10-slim\",\"command\":[\"python\",\"/p/probe.py\"],\"resources\":$res,\"volumeMounts\":[{\"name\":\"p\",\"mountPath\":\"/p\"}]}],\"volumes\":[{\"name\":\"p\",\"configMap\":{\"name\":\"probe\"}}]}}" >/dev/null
  $K -n latency wait --for=jsonpath='{.status.phase}'=Succeeded "pod/$n" --timeout=600s >/dev/null
  echo "$($K -n latency logs "$n") (probe QoS $($K -n latency get pod "$n" -o jsonpath='{.status.qosClass}'))"
}
noise() { # noise <none|besteffort|limited>
  case $1 in
    none) $K -n noisy delete deploy spin --ignore-not-found --wait=true >/dev/null ;;
    besteffort) $K apply -f j4/noisy.yaml >/dev/null; $K -n noisy set resources deploy/spin --limits=cpu=0 --requests=cpu=0 >/dev/null 2>&1 || true
                $K -n noisy patch deploy spin --type=json -p '[{"op":"replace","path":"/spec/template/spec/containers/0/resources","value":{}}]' >/dev/null ;;
    limited) $K -n noisy set resources deploy/spin --limits=cpu=200m >/dev/null ;;
  esac
  if [ "$1" != none ]; then
    $K -n noisy rollout status deploy/spin --timeout=300s >/dev/null
    # wait until only the 8 current pods exist (no terminating pods from the previous template)
    for i in $(seq 1 60); do [ "$($K -n noisy get pods --no-headers 2>/dev/null | wc -l)" -eq 8 ] && break; sleep 1; done
  fi
  sleep 5
}
median() { echo "$1" | sed -E 's/^median ([0-9]+) ms.*/\1/'; }

banner "Setup: kind cluster j4"
# cluster creation once failed with an etcd timeout while installing the CNI; retry it
for i in 1 2 3; do kind get clusters | grep -qx j4 && break; kind create cluster --config j4/kind-config.yaml --wait 180s && break; sleep 10; done
kind get clusters | grep -qx j4 || fail "could not create the cluster"
for ns in latency noisy; do $K create ns $ns --dry-run=client -o yaml | $K apply -f - >/dev/null; done
$K -n latency create configmap probe --from-file=probe.py=j4/probe.py --dry-run=client -o yaml | $K apply -f - >/dev/null
echo "host CPUs visible to Docker: $(docker info --format '{{.NCPU}}')"

ALLCPUS="0-$(( $(docker info --format '{{.NCPU}}') - 1 ))"
# cpuset first, on a fresh node: docker update cannot remove a CPU quota once set (--cpus 0 left it in place).
for mode in cpuset quota; do
  banner "Mode $mode"
  if [ $mode = quota ]; then docker update --cpuset-cpus "$ALLCPUS" --cpus 4 j4-control-plane >/dev/null
  else docker update --cpuset-cpus 0-3 j4-control-plane >/dev/null; fi
  echo "  node container: NanoCpus=$(docker inspect j4-control-plane --format '{{.HostConfig.NanoCpus}}') CpusetCpus=$(docker inspect j4-control-plane --format '{{.HostConfig.CpusetCpus}}')"
  noise none
  a=$(probe "p-$mode-1");                             echo "  1 alone:                                       $a"
  noise besteffort
  b=$(probe "p-$mode-2");                             echo "  2 noise BestEffort, probe BestEffort:          $b"
  c=$(probe "p-$mode-3" '{"requests":{"cpu":"1"}}');  echo "  3 noise BestEffort, probe requests 1 CPU:      $c"
  noise limited
  d=$(probe "p-$mode-4");                             echo "  4 noise limited to 200m per pod, probe BestEffort: $d"
  noise none
  echo "$mode $(median "$a") $(median "$b") $(median "$c") $(median "$d")" >> out/j4-medians.txt
done

banner "Summary (median ms: alone, noisy, probe with request, noise limited)"
tail -2 out/j4-medians.txt | sed 's/^/  /'
read -r _ ca cb cc cd < <(tail -2 out/j4-medians.txt | sed -n 1p)
read -r _ qa qb qc qd < <(tail -1 out/j4-medians.txt)
# Relations, not numbers: noise must slow the probe by half again; the protections must undo most of it.
[ $((cb * 2)) -gt $((ca * 3)) ] || fail "cpuset: noise did not slow the probe"
[ $((cc * 10)) -lt $((cb * 7)) ] || fail "cpuset: the CPU request did not protect the probe"
[ $((cd * 10)) -lt $((cb * 7)) ] || fail "cpuset: limiting the noise did not help"
[ $((qb * 2)) -gt $((qa * 3)) ] || fail "quota: noise did not slow the probe"
banner "J4 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name j4 >/dev/null 2>&1 && { echo "cluster j4 deleted"; break; }; sleep 5; done
fi
