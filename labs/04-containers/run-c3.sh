#!/usr/bin/env bash
# C3 lab: base images, hardening, build-context caching, and debugging distroless.
#
#   Part 1  One Go service on five runtime bases: size, packages (Syft), known vulnerabilities (Grype),
#           whether a shell exists, and whether it runs with a read-only root and no capabilities
#   Part 2  Build context: does an unrelated file change rerun the build step? COPY . vs narrow COPY vs .dockerignore
#   Part 3  Debugging the distroless pod on kind: kubectl exec, kubectl debug --target, debug profiles,
#           a root debug container, Pod Security "restricted", and removing an ephemeral container
#
# Needs: Docker (buildx), syft and grype on PATH, kind, kubectl, internet. About 6 minutes.
# KEEP=1 keeps the cluster `c3`. Vulnerability counts change as the database updates.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
K="kubectl --context kind-c3"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
retry() { local i; for i in 1 2 3 4; do "$@" && return 0; sleep 4; done; return 1; }
mkdir -p out

banner "Part 1: five bases for one binary"
grype db update >/dev/null 2>&1 || true
printf '  %-20s %8s %26s %62s %6s %s\n' image size packages "known vulnerabilities (Grype)" shell "hardened run"
for b in scratch gcr.io/distroless/static-debian12:nonroot alpine:3.22 debian:12-slim ubuntu:24.04; do
  [ "$b" = scratch ] || retry docker pull -q "$b" >/dev/null
  t=c3-$(echo "$b" | sed 's#gcr.io/distroless/static-debian12:nonroot#distroless#; s#[:./]#-#g')
  docker build --load -q -f c3/Dockerfile.base --build-arg BASE="$b" -t "$t:lab" c3 >/dev/null
  docker save -o "out/$t.tar" "$t:lab"
  size=$(docker image inspect "$t:lab" --format '{{.Size}}' | awk '{printf "%.1fMB", $1/1e6}')
  pk=$(syft "docker-archive:out/$t.tar" -q -o json 2>/dev/null | "$PY" -c "import json,sys; print(len(json.load(sys.stdin)['artifacts']))")
  vu=$(grype "docker-archive:out/$t.tar" -q -o json 2>/dev/null | "$PY" -c "
import collections, json, sys
m = json.load(sys.stdin)['matches']; c = collections.Counter(x['vulnerability']['severity'] for x in m)
print(f\"{len(m)} ({', '.join(f'{k} {c[k]}' for k in ('Critical', 'High', 'Medium', 'Low', 'Negligible', 'Unknown') if c[k]) or 'none'})\")")
  sh=$(docker run --rm --entrypoint sh "$t:lab" -c 'echo yes' 2>/dev/null || echo no)
  docker rm -f c3t >/dev/null 2>&1 || true
  docker run -d --name c3t --read-only --cap-drop ALL --security-opt no-new-privileges -p 127.0.0.1:18081:8080 "$t:lab" >/dev/null
  hz=fail; for i in $(seq 1 20); do hz=$(curl -s -m 2 http://127.0.0.1:18081/healthz || true); [ "$hz" = ok ] && break; sleep 0.5; done
  docker rm -f c3t >/dev/null
  printf '  %-20s %8s %26s %62s %6s %s\n' "$t" "$size" "$pk" "$vu" "$sh" "/healthz $hz"
  [ "$hz" = ok ] || fail "$t did not run hardened"
done

banner "Part 2: build context and the cache"
rm -rf out/ctx && mkdir -p out/ctx && cp -r c3/app out/ctx/ && cp c3/Dockerfile.copyall c3/Dockerfile.narrow out/ctx/
echo "readme $(date +%s%N) a" > out/ctx/README.md   # unique content: the cache is keyed on content, not time
r() { bash c3/build-step.sh "out/ctx/Dockerfile.$1" out/ctx "c3-ctx-$1:lab"; }
r copyall >/dev/null; r narrow >/dev/null
echo "readme $(date +%s%N) b" > out/ctx/README.md
a=$(r copyall); b=$(r narrow)
echo "  COPY . .             README changed -> go build $a"
echo "  COPY only the sources README changed -> go build $b"
printf 'README.md\n' > out/ctx/.dockerignore; r copyall >/dev/null; echo "readme $(date +%s%N) c" > out/ctx/README.md
c=$(r copyall)
echo "  COPY . . with README.md in .dockerignore, README changed -> go build $c"
case "$a" in DONE*) ;; *) fail "copy-all build was cached" ;; esac
[ "$b" = CACHED ] && [ "$c" = CACHED ] || fail "narrow or ignored build was not cached"

banner "Part 3: debugging distroless on kind"
for i in 1 2 3; do kind get clusters | grep -qx c3 && break; kind create cluster --config c3/kind.yaml --wait 180s && break; sleep 10; done
kind load docker-image c3-distroless:lab --name c3 >/dev/null
$K delete pod app --ignore-not-found --wait=true >/dev/null
$K apply -f c3/pod.yaml >/dev/null
$K wait --for=condition=Ready pod/app --timeout=180s >/dev/null
set +e
out=$($K exec app -- sh -c 'echo hi' 2>&1); echo "  kubectl exec sh: $(echo "$out" | grep -o 'exec: "sh": executable file not found in \$PATH' || echo "$out")"
set -e
dbg() { # dbg <ns> <name> [kubectl debug args...]: add an ephemeral busybox container targeting app
  local ns=$1 n=$2; shift 2
  { $K -n "$ns" debug app --image=busybox:1.37 --target=app --container="$n" "$@" -- sleep 3600 2>&1 || true; } | { grep -v Targeting || true; } | tail -1
}
running() { for i in $(seq 1 40); do $K -n "$1" get pod app -o jsonpath="{.status.ephemeralContainerStatuses[?(@.name==\"$2\")].state.running}" | grep -q started && return 0; sleep 2; done; return 1; }
dbg default d1 >/dev/null; running default d1
$K exec app -c d1 -- sh -c 'echo "  debug (default profile): $(id | cut -d" " -f1), sees $(ps -o pid,comm | grep -c " app$") app process, /healthz $(wget -qO- http://127.0.0.1:8080/healthz), /proc/1/root/app: $(ls /proc/1/root/app 2>&1 | sed "s/ls: //")"'
dbg default d2 --profile=sysadmin >/dev/null; running default d2
$K exec app -c d2 -- sh -c 'echo "  debug (sysadmin profile): $(id | cut -d" " -f1), /proc/1/root/app: $(ls /proc/1/root/app 2>&1 | sed "s/ls: //")"'
dbg default d3 --profile=general --custom=c3/debug-root.json >/dev/null; running default d3
$K exec app -c d3 -- sh -c 'echo "  debug (runAsUser 0 via --custom): $(id | cut -d" " -f1), /proc/1/root/app: $(ls /proc/1/root/app 2>&1), write: $(touch /proc/1/root/x 2>&1 | sed "s/touch: //")"'
echo "  ephemeral containers' security contexts: $($K get pod app -o jsonpath='{range .spec.ephemeralContainers[*]}{.name}={.securityContext} {end}')"
set +e
out=$($K patch pod app --type=json -p '[{"op":"remove","path":"/spec/ephemeralContainers/0"}]' 2>&1 | sed -n 1p)
set -e
echo "  remove an ephemeral container: $(echo "$out" | cut -c1-110)"
$K create ns locked --dry-run=client -o yaml | $K apply -f - >/dev/null
$K label ns locked pod-security.kubernetes.io/enforce=restricted --overwrite >/dev/null
sed 's/name: app, labels/name: app, namespace: locked, labels/' c3/pod.yaml | $K apply -f - >/dev/null
$K -n locked wait --for=condition=Ready pod/app --timeout=180s >/dev/null
for p in general sysadmin restricted; do
  out=$(dbg locked "l-$p" --profile=$p)
  echo "  Pod Security restricted, profile $p: $(echo "${out:-created}" | sed -E 's/Error from server \(Forbidden\): pods "app" is forbidden: //' | cut -c1-110)"
done
out=$(dbg locked l-root --profile=restricted --custom=c3/debug-root.json)
echo "  Pod Security restricted, restricted + runAsUser 0: $(echo "${out:-created}" | sed -E 's/Error from server \(Forbidden\): pods "app" is forbidden: //' | cut -c1-110)"
banner "C3 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name c3 >/dev/null 2>&1 && { echo "cluster c3 deleted"; break; }; sleep 5; done
fi
