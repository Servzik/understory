#!/usr/bin/env bash
# J2 lab: a golden path that passes the guardrails by construction.
#
#   Part 1  Generate a service from the template (golden/new_service.py)
#   Part 2  Run the organisation's guardrails on it: Checkov (Kubernetes, Dockerfile, GitHub Actions,
#           secrets), F8's Kyverno policies, the Backstage catalog descriptor rules, F2's skip-reason lint
#   Part 3  Hand-edit a copy the way services drift, and run the same guardrails
#   Part 4  Build and run the generated service with a read-only root filesystem
#
# Needs: the repo .venv (Checkov 3.4.5), the repo .bin (Kyverno CLI 1.20.0) or kyverno on PATH, Docker.
# About 2 minutes. Output: out/.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1 NO_COLOR=1 PYTHONIOENCODING=utf-8
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
KYVERNO=kyverno
for k in ../../.bin/kyverno ../../.bin/kyverno.exe; do [ -x "$k" ] && KYVERNO=$k; done
POL=../06-supply-chain/policies
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
mkdir -p out

guardrails() { # guardrails <dir>: print one line per guardrail; return the number that failed
  local d=$1 bad=0 r
  for fw in kubernetes dockerfile github_actions secrets; do
    r=$("$PY" -m checkov.main -d "$d" --framework $fw -o json 2>/dev/null | "$PY" -c "
import json, sys
t = sys.stdin.read().strip()
d = json.loads(t) if t else {}
d = d[0] if isinstance(d, list) else d
s = d.get('summary', d)
f = sorted({c['check_id'] for c in d.get('results', {}).get('failed_checks', [])})
print(f\"passed {s.get('passed', 0)}, failed {s.get('failed', 0)}, skipped {s.get('skipped', 0)}\" + (f'  {f}' if f else ''))")
    printf '  %-28s %s\n' "Checkov $fw" "$r"
    case "$r" in *"failed 0,"*) ;; *) bad=$((bad + 1)) ;; esac
  done
  r=$("$KYVERNO" apply $POL/pod-security.yaml $POL/workload-hygiene.yaml $POL/image-hygiene.yaml -r "$d/k8s/deployment.yaml" 2>&1 \
      | grep -E '^pass:|failed:$' | sed -E 's#policy (.*) -> resource .* failed:#\1 failed;#' | tr '\n' ' ')
  printf '  %-28s %s\n' "Kyverno (F8 policies)" "$r"
  case "$r" in *"fail: 0,"*) ;; *) bad=$((bad + 1)) ;; esac
  r=$("$PY" golden/check_catalog.py "$d/catalog-info.yaml" || true)
  printf '  %-28s %s\n' "Backstage catalog entity" "${r#catalog entity: }"
  case "$r" in *": ok") ;; *) bad=$((bad + 1)) ;; esac
  r=$(bash ../06-supply-chain/f2/lint-skips.sh "$d" 2>&1 | tail -1)
  printf '  %-28s %s\n' "Skip reasons (F2 lint)" "$r"
  case "$r" in "every suppression has a reason") ;; *) bad=$((bad + 1)) ;; esac
  return $bad
}

banner "Part 1: generate a service from the golden path"
rm -rf out/cart out/cart-edited
"$PY" golden/new_service.py out/cart --name cart --team payments --port 8080
(cd out/cart && find . -type f | sort | sed 's#^\./#  #')

banner "Part 2: guardrails on the generated service"
set +e; guardrails out/cart; n=$?; set -e
[ $n -eq 0 ] || fail "$n guardrails failed on the golden path output"

banner "Part 3: the same service after typical hand edits"
cp -r out/cart out/cart-edited
(cd out/cart-edited
  sed -i 's#ghcr.io/shop-example/cart:0.1.0#ghcr.io/shop-example/cart:latest#' k8s/deployment.yaml
  sed -i '/resources:/,/limits:/d' k8s/deployment.yaml
  sed -i '/^          securityContext:/,/capabilities:/d' k8s/deployment.yaml
  sed -i '/^USER /d; s#^FROM golang:1.27.4-alpine@sha256:[0-9a-f]* AS build#FROM golang:latest AS build#' Dockerfile
  sed -i 's#actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 \# v7.0.1#actions/checkout@v7#; s#contents: read#write-all#' .github/workflows/ci.yaml
  sed -i 's/^  owner: payments/  owner:/; s/^  name: cart$/  name: Cart Service!/' catalog-info.yaml)
echo "  edits: image :latest; resources and container securityContext removed; Dockerfile USER removed and"
echo "         base golang:latest; checkout pinned by tag v7; permissions write-all; catalog name and owner broken"
set +e; guardrails out/cart-edited; n=$?; set -e
echo "  guardrails failing: $n of 7"
[ $n -ge 4 ] || fail "too few guardrails caught the edits"

banner "Part 4: build and run the generated service"
t0=$(date +%s)
docker build --load -q -t golden-cart:lab out/cart >/dev/null
echo "  built in $(( $(date +%s) - t0 )) s, image $(docker image inspect golden-cart:lab --format '{{.Size}}') bytes"
docker rm -f golden-cart >/dev/null 2>&1 || true
docker run -d --name golden-cart --read-only --cap-drop ALL -p 127.0.0.1:18080:8080 golden-cart:lab >/dev/null
for i in $(seq 1 20); do curl -fsS http://127.0.0.1:18080/healthz >/dev/null 2>&1 && break; sleep 0.5; done
echo "  /healthz: $(curl -fsS http://127.0.0.1:18080/healthz); user $(docker inspect golden-cart --format '{{.Config.User}}'); read-only root"
docker rm -f golden-cart >/dev/null
banner "J2 lab: all results as expected"
