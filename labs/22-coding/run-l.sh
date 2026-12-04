#!/usr/bin/env bash
# Part L lab: run every coding solution's tests. Python (unittest, standard library), Go (vet, tests, and the race
# detector in a golang container when Docker is available, since -race needs cgo and a C compiler), Bash.
# Needs bash, Python 3 and Go; Docker optional (race detector only).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done

section "Python ($("$PYH" --version 2>&1 | tr -d '\r'))"
out=$(cd py && "$PYH" -W ignore::ResourceWarning -m unittest test_all 2>&1 | tr -d '\r')
echo "$out" | tail -3 | sed 's/^/  /'
echo "$out" | grep -q '^OK$' && ok "Python: $(echo "$out" | grep -o 'Ran [0-9]* tests')" || bad "Python tests"

section "Go ($(go version 2>/dev/null | tr -d '\r'))"
if command -v go >/dev/null; then
  (cd go && test -z "$(gofmt -l .)") && ok "Go: gofmt clean" || bad "Go: gofmt: $(cd go && gofmt -l .)"
  (cd go && go vet ./... >/dev/null 2>&1) && ok "Go: go vet clean" || bad "Go: go vet"
  out=$(cd go && go test -count=1 ./... 2>&1 | tr -d '\r'); echo "$out" | sed 's/^/  /'
  echo "$out" | grep -q FAIL && bad "Go tests" || ok "Go: $(echo "$out" | grep -c '^ok') packages pass"
else
  bad "Go toolchain not found"
fi
if docker info >/dev/null 2>&1; then
  # The compiler in this image has crashed intermittently (SIGSEGV while building the standard library's
  # vendor/golang.org/x/net/idna) under -race on this machine; that is a "[build failed]", not a test failure. Retry
  # such build failures up to three times with a shared build cache; a data race or a failing test is not retried.
  docker volume create k22-gocache >/dev/null
  for attempt in 1 2 3; do
    out=$(docker run --rm -v "$(winpath "$HERE/go"):/src" -v k22-gocache:/root/.cache/go-build -w /src -e CGO_ENABLED=1           golang:1.27.4-alpine sh -c 'apk add --no-cache gcc musl-dev >/dev/null 2>&1 && go test -race -count=1 -p 1 ./...' 2>&1 | tr -d '')
    echo "$out" | grep -q 'DATA RACE\|--- FAIL' && break
    echo "$out" | grep -q 'build failed' || break
    echo "  race: attempt $attempt hit a compiler crash ([build failed]); retrying"
  done
  echo "$out" | grep '^ok\|FAIL' | sed 's/^/  race: /'
  if echo "$out" | grep -q 'FAIL'; then bad "Go race detector (after $attempt attempts)"
  else ok "Go: race detector clean on $(echo "$out" | grep -c '^ok') packages (golang:1.27.4-alpine, -p 1, attempt $attempt)"; fi
else
  echo "  (Docker not available: race detector skipped)"
fi

section "Bash ($(bash --version | head -1 | tr -d '\r'))"
out=$(bash bash/test_bash.sh 2>&1 | tr -d '\r'); echo "$out" | sed 's/^/  /'
echo "$out" | grep -q ' 0 failed$' && ok "Bash: $(echo "$out" | tail -1)" || bad "Bash tests"

section "L9: the controller-runtime reconciler (labs/12-controller/controller, fake client, no cluster)"
if docker info >/dev/null 2>&1; then
  docker volume create l9-gomod >/dev/null
  out=$(docker run --rm -v "$(winpath "$HERE/../12-controller/controller"):/src" -v l9-gomod:/go/pkg/mod -w /src \
    golang:1.27.4-alpine@sha256:70bd7ddea8b6cbe5d6943cde279d6b67feb10cc924fb9100d1d8757c1575b280 \
    sh -c 'test -z "$(gofmt -l .)" && go vet ./... && go test -count=1 -v ./...' 2>&1 | tr -d '\r')
  echo "$out" | grep -E '^(--- |ok|FAIL)' | sed 's/^/  /'
  echo "$out" | grep -q '^ok ' && ok "L9: $(echo "$out" | grep -c '^--- PASS') controller tests, gofmt and vet clean (golang:1.27.4-alpine)" || bad "L9 controller tests"
else
  echo "  (Docker not available: L9 controller tests skipped)"
fi

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
