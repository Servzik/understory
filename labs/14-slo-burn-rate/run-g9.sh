#!/usr/bin/env bash
# G9 lab: eBPF auto-instrumentation with OpenTelemetry eBPF Instrumentation (OBI) v1.0.0, in Docker.
# The application (g9/app.py) has no telemetry code: HTTP on 8080, HTTPS on 8443, /ok, /fail (500), /items/<id>.
#
#   1  Discovery: which processes OBI attaches to (it runs privileged in the host PID namespace)
#   2  Accuracy: OBI's http_server_request_duration_seconds_count against Fortio's request counts, for HTTP 200,
#      HTTP 500 and HTTPS (OBI reads TLS traffic through user-space probes, without decryption keys)
#   3  Routes: 300 distinct /items/<id> paths; how many http_route values OBI produces
#   4  Overhead: latency at 200 requests a second with OBI running and stopped, twice each
# Needs: Docker, bash, openssl. About 6 minutes. KEEP=1 keeps the containers and network g9.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
wp() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
PYI=python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
OBI=otel/ebpf-instrument:v1.0.0@sha256:a68d70e934260f72540f157ccf4fb4adfa38f11de060d7d905696dad6a3fca02
FORTIO=fortio/fortio:1.69.5 CURL=curlimages/curl:8.17.0
mkdir -p out/g9tls
# removal is retried: without --init, an OBI container once left a zombie process that blocked the first kill
cleanup() {
  for i in 1 2 3 4 5; do docker rm -f g9-app g9-obi g9-load >/dev/null 2>&1 || true; [ -z "$(docker ps -aq --filter name=g9-)" ] && break; sleep 3; done
  for i in 1 2 3; do docker network rm g9 >/dev/null 2>&1 || true; docker network inspect g9 >/dev/null 2>&1 || break; sleep 3; done
}
metrics() { docker run --rm --network g9 $CURL -s http://obi:9400/metrics | grep -E '^http_server_request_duration_seconds_count\{' | grep 'job="python3.14"' || true; }
count() { # count <status> <scheme>: OBI's request count for the app
  # a status code not seen yet has no series: an empty match is a count of 0, not an error
  metrics | { grep "http_response_status_code=\"$1\"" || true; } | { grep "url_scheme=\"$2\"" || true; } | awk '{s+=$NF} END{printf "%d", s}'
}
fortio() { docker exec g9-load fortio load -quiet -json - -allow-initial-errors -c 1 "$@" 2>/dev/null; }
sent() { "$PY" -c "import json,sys; d=json.load(sys.stdin); print(sum(d['RetCodes'].values()))" | tr -d '\r'; }
obi_start() {
  docker run -d --init --name g9-obi --network g9 --network-alias obi --privileged --pid=host \
    -e OTEL_EBPF_OPEN_PORT=8080,8443 -e OTEL_EBPF_PROMETHEUS_PORT=9400 $OBI >/dev/null
  for i in $(seq 1 60); do docker logs g9-obi 2>&1 | grep -q 'cmd=/usr/local/bin/python' && break; sleep 2; done
  sleep 5
}

banner "1. Discovery"
cleanup
[ -s out/g9tls/tls.crt ] || openssl req -x509 -newkey rsa:2048 -nodes -keyout out/g9tls/tls.key -out out/g9tls/tls.crt -days 2 -subj "/CN=app" >/dev/null 2>&1
docker network create g9 >/dev/null
docker run -d --name g9-app --network g9 --network-alias app -v "$(wp "$HERE/g9"):/app:ro" -v "$(wp "$HERE/out/g9tls"):/tls:ro" $PYI python -u /app/app.py >/dev/null
docker run -d --name g9-load --network g9 $FORTIO server -http-port 9999 >/dev/null
sleep 3
obi_start
echo "  OBI attached to: $(docker logs g9-obi 2>&1 | grep 'instrumenting process' | grep -oE 'cmd=[^ ]+' | sort | uniq -c | awk '{printf "%s x%s; ", $2, $1}')"
echo "  (every process on the Docker VM that listens on 8080 or 8443 is a candidate, the app's or not)"

banner "2. Accuracy against Fortio's counts"
o0=$(count 200 http); f0=$(count 500 http); t0=$(count 200 https)
n1=$(fortio -qps 50 -t 10s http://app:8080/ok | sent)
n2=$(fortio -qps 20 -t 10s http://app:8080/fail | sent)
n3=$(fortio -qps 20 -t 10s -k https://app:8443/ok | sent)
sleep 10
o1=$(count 200 http); f1=$(count 500 http); t1=$(count 200 https)
# Fortio sends one warm-up request per connection before measuring (-c 1: one), which the server also sees
echo "  HTTP 200:  Fortio $n1 (+1 warm-up), OBI $(( o1 - o0 ))"
echo "  HTTP 500:  Fortio $n2 (+1 warm-up), OBI $(( f1 - f0 ))"
echo "  HTTPS 200: Fortio $n3 (+1 warm-up), OBI $(( t1 - t0 ))  (TLS terminated by Python's ssl module; no keys given to OBI)"
echo "  one series as OBI labels it: $(metrics | grep 'url_scheme="https"' | sed -n 1p | sed -E 's/^http_server_request_duration_seconds_count//; s/,instance="[^"]*"//' | cut -c1-220)"
[ $(( o1 - o0 )) -eq $(( n1 + 1 )) ] || fail "HTTP 200 count"
[ $(( f1 - f0 )) -eq $(( n2 + 1 )) ] || fail "HTTP 500 count"
[ $(( t1 - t0 )) -eq $(( n3 + 1 )) ] || fail "HTTPS count"

banner "3. Routes: 300 distinct /items/<id> paths"
# the Fortio image has no shell, so the 300 requests come from Python in the app's own container (over localhost)
docker exec g9-app python -c "import urllib.request
for i in range(300): urllib.request.urlopen('http://127.0.0.1:8080/items/%d' % (100001 + i)).read()"
sleep 10
ROUTES=$(metrics | grep -oE 'http_route="[^"]*"' | sort -u)
echo "  distinct http_route values for the app now: $(echo "$ROUTES" | wc -l): $(echo "$ROUTES" | sed 's/http_route=//' | tr '\n' ' ')"
[ "$(echo "$ROUTES" | wc -l)" -lt 20 ] || fail "routes were not collapsed"

banner "4. Overhead at 200 requests a second"
lat() { fortio -qps 200 -t 20s http://app:8080/ok | "$PY" -c "
import json,sys; d=json.load(sys.stdin); p={x['Percentile']:x['Value']*1000 for x in d['DurationHistogram']['Percentiles']}
print('%.2f %.2f' % (p[50], p[99]))" | tr -d '\r'; }
res=""
for round in 1 2; do
  read -r a50 a99 < <(lat); res="$res on:$a50/$a99"
  for i in 1 2 3; do docker rm -f g9-obi >/dev/null 2>&1 && break; sleep 3; done; sleep 3
  read -r b50 b99 < <(lat); res="$res off:$b50/$b99"
  [ $round = 1 ] && obi_start
done
echo "  p50/p99 ms, alternating with OBI running (on) and removed (off):$res"
obi_start
fortio -qps 200 -t 10s http://app:8080/ok >/dev/null
echo "  OBI container after 10 s at 200 qps: $(docker stats --no-stream --format '{{.MemUsage}} memory, {{.CPUPerc}} CPU' g9-obi)"

banner "G9 lab: all results as expected"
[ "${KEEP:-0}" = 1 ] || { cleanup; echo "containers and network removed"; }
