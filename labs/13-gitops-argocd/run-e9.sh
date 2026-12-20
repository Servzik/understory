#!/usr/bin/env bash
# E9 lab: progressive delivery with Argo Rollouts v1.10.2 on kind, gated by an analysis that measures the new
# version's error rate with a Job (e9/check.py: 200 requests, fail above 2%). Users are played by Fortio sending 20
# requests a second through the main Service during each change.
#
#   A  canary, good version (v2): setWeight 20 -> analysis -> setWeight 60 -> pause 10 s -> 100%
#   B  canary, bad version (v3, 30% errors): the analysis fails, the Rollout aborts
#   C  blue/green, bad version: pre-promotion analysis against the preview Service fails; active never switches
#   D  blue/green, good version: analysis passes, active switches to the new ReplicaSet
#
# Needs: Docker, kind, kubectl, internet (images, the Argo Rollouts manifest). About 6 minutes. KEEP=1 keeps e9.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
ROLLOUTS=v1.10.2
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
mkdir -p out
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
K="kubectl --context kind-e9"
for i in 1 2 3; do kind get clusters | grep -qx e9 && break; kind create cluster --name e9 --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break; sleep 10; done
kind get clusters | grep -qx e9 || fail "could not create e9"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
[ -s out/argo-rollouts-$ROLLOUTS-install.yaml ] || for i in 1 2 3 4 5; do curl -4 -sfL -o out/argo-rollouts-$ROLLOUTS-install.yaml https://github.com/argoproj/argo-rollouts/releases/download/$ROLLOUTS/install.yaml && break; sleep 5; done
$K create ns argo-rollouts --dry-run=client -o yaml | $K apply -f - >/dev/null
# server-side: the CRDs are too large for client-side apply's last-applied annotation
$K apply --server-side -n argo-rollouts -f out/argo-rollouts-$ROLLOUTS-install.yaml >/dev/null
$K -n argo-rollouts rollout status deploy/argo-rollouts --timeout=300s >/dev/null
$K delete ns e9 --ignore-not-found --wait=true >/dev/null
$K create ns e9 >/dev/null
$K -n e9 create configmap e9-app --from-file=e9/flaky.py --from-file=e9/check.py >/dev/null
$K apply -f e9/rollouts.yaml >/dev/null
for r in web bg; do for i in $(seq 1 100); do [ "$($K -n e9 get rollout $r -o jsonpath='{.status.phase}')" = Healthy ] && break; sleep 3; done; done
$K -n e9 rollout status deploy/users --timeout=300s >/dev/null

setv() { $K -n e9 patch rollout "$1" --type=json -p "[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/env\",\"value\":[{\"name\":\"VERSION\",\"value\":\"$2\"},{\"name\":\"ERROR_RATE\",\"value\":\"$3\"}]}]" >/dev/null; }
phase() { $K -n e9 get rollout "$1" -o jsonpath='{.status.phase}'; }
users() { $K -n e9 exec deploy/users -- fortio load -qps 20 -t "$2" -json - -quiet "$1" >"$3" 2>/dev/null; }
codes() { "$PY" -c "import json,sys; r=json.load(open(sys.argv[1]))['RetCodes']; t=sum(r.values()); print('%d requests, %d errors (%.1f%%)' % (t, t - r.get('200', 0), 100 * (t - r.get('200', 0)) / t))" "$1" | tr -d '\r'; }
lastrun() { $K -n e9 get analysisrun --sort-by=.metadata.creationTimestamp -o jsonpath='{.items[-1:].status.phase}'; }
joblog() { $K -n e9 logs "$($K -n e9 get pods -l job-name --sort-by=.metadata.creationTimestamp -o name | tail -1)" 2>/dev/null | tail -1 | tr -d '\r'; }
change() { # change <rollout> <version> <error-rate> <user-url> <seconds of user load>: prints time to the final phase
  local t0 p
  users "$4" "$5s" "out/e9-users-$1-$2.json" & local U=$!
  t0=$(date +%s); setv "$1" "$2" "$3"; sleep 3
  for i in $(seq 1 100); do p=$(phase "$1"); case "$p" in Healthy|Degraded) break ;; esac; sleep 1; done
  local t1=$(( $(date +%s) - t0 ))
  wait $U   # the user load must finish before its results are read
  echo "$p $t1" >out/e9-result.txt
}

banner "A: canary, good version"
change web v2 0 http://web.e9:8080/ 60; read -r pa ta <out/e9-result.txt
echo "  web -> v2: $pa after $ta s; analysis $(lastrun): $(joblog)"
echo "  users through Service web: $(codes out/e9-users-web-v2.json)"

banner "B: canary, bad version (30% errors)"
change web v3 0.3 http://web.e9:8080/ 40; read -r pb tb <out/e9-result.txt
echo "  web -> v3: $pb after $tb s; analysis $(lastrun): $(joblog)"
echo "  $($K -n e9 get rollout web -o jsonpath='{.status.message}' | cut -c1-160)"
echo "  ReplicaSets after the abort (desired/ready): $($K -n e9 get rs -l app=web --sort-by=.metadata.creationTimestamp -o jsonpath='{range .items[*]}{.metadata.labels.rollouts-pod-template-hash}={.spec.replicas}/{.status.readyReplicas} {end}')"
echo "  users through Service web: $(codes out/e9-users-web-v3.json)"
echo "  Service web now answers: $($K -n e9 exec deploy/users -- fortio curl http://web.e9:8080/ 2>/dev/null | tail -1 | tr -d '\r')"

banner "C: blue/green, bad version"
change bg v3 0.3 http://bg-active.e9:8080/ 40; read -r pc tc <out/e9-result.txt
echo "  bg -> v3: $pc after $tc s; pre-promotion analysis $(lastrun): $(joblog)"
echo "  users through bg-active: $(codes out/e9-users-bg-v3.json); bg-active answers: $($K -n e9 exec deploy/users -- fortio curl http://bg-active.e9:8080/ 2>/dev/null | tail -1 | tr -d '\r')"

banner "D: blue/green, good version"
change bg v2 0 http://bg-active.e9:8080/ 45; read -r pd td <out/e9-result.txt
echo "  bg -> v2: $pd after $td s; pre-promotion analysis $(lastrun): $(joblog)"
echo "  users through bg-active: $(codes out/e9-users-bg-v2.json); bg-active answers: $($K -n e9 exec deploy/users -- fortio curl http://bg-active.e9:8080/ 2>/dev/null | tail -1 | tr -d '\r')"
echo "  ReplicaSets (desired/ready): $($K -n e9 get rs -l app=bg --sort-by=.metadata.creationTimestamp -o jsonpath='{range .items[*]}{.metadata.labels.rollouts-pod-template-hash}={.spec.replicas}/{.status.readyReplicas} {end}') (the old one is kept for scaleDownDelaySeconds, 30 s by default)"

[ "$pa" = Healthy ] || fail "good canary did not complete"
[ "$pb" = Degraded ] || fail "bad canary was not aborted"
case "$(codes out/e9-users-web-v3.json)" in *"(0.0%)"*) fail "expected some users to see the canary's errors" ;; esac
[ "$pc" = Degraded ] || fail "bad blue/green was promoted"
case "$(codes out/e9-users-bg-v3.json)" in *" 0 errors"*) ;; *) fail "users saw errors from an unpromoted blue/green version" ;; esac
[ "$pd" = Healthy ] || fail "good blue/green was not promoted"

banner "E9 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name e9 >/dev/null 2>&1 && { echo "cluster e9 deleted"; break; }; sleep 5; done
fi
