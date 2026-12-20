#!/usr/bin/env bash
# G5 lab: remote write from one Prometheus to two long-term stores, in Docker.
#   Prometheus v3.16.0 scrapes two exporters (g5/exporter.py: tenant "big" 2,000 series, tenant "small" 200) and
#   remote-writes them to Grafana Mimir 3.2.6 (monolithic, multi-tenant, X-Scope-OrgID per remote_write; tenant
#   "small" limited to 300 series in g5/runtime.yaml) and to VictoriaMetrics v1.156.0 (single node, no limits).
#
#   1  Ingest: series per tenant and store, memory per component
#   2  Cardinality: tenant "small" grows to 500 series; what Mimir keeps, what Prometheus reports and drops
#   3  Back-pressure: Mimir is stopped for 140 s; Prometheus's queue, retries, catch-up, and whether the outage window
#      has gaps afterwards
# Needs: Docker, bash. About 6 minutes. KEEP=1 keeps the containers and network g5.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
wp() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
PYI=python:3.14.10-slim@sha256:f57c4c23b985d95deea5bc5249e2f9c8a512b4cc9d5d3fd31900cbd2f5f0a604
MIMIR=grafana/mimir:3.2.6 VM=victoriametrics/victoria-metrics:v1.156.0 PROM=prom/prometheus:v3.16.0 CURL=curlimages/curl:8.17.0
q() { docker run --rm --network g5 $CURL -sg "$@"; }
# one remote_write queue's metric from Prometheus's own /metrics (this Prometheus does not scrape itself)
rm_() { q http://prom:9090/metrics | grep -E "^prometheus_remote_storage_$1\{.*remote_name=\"$2\"" | awk '{print $NF}' | sed -n 1p; }
# newest sample appended to the WAL (global). The queue's own highest timestamp stops advancing while its queue is
# full, so lag computed from it under-reported the outage in a first run (a flat 35 s).
newest() { q http://prom:9090/metrics | grep -E '^prometheus_remote_storage_highest_timestamp_in_seconds ' | awk '{print $NF}'; }
val() { grep -oE '"value":\[[0-9.]+,"[0-9.]+"' | grep -oE '"[0-9.]+"$' | tr -d '"'; }
mimirq() { q -H "X-Scope-OrgID: $1" "http://mimir:9009/prometheus/api/v1/query${3:-}" --data-urlencode "query=$2" | val; }
vmq() { q "http://vm:8428/api/v1/query" --data-urlencode "query=$1" | val; }
mem() { docker stats --no-stream --format '{{.Name}}={{.MemUsage}}' g5-mimir g5-vm g5-prom | sed -E 's# / .*##' | tr '\n' ' '; }
cleanup() { for c in mimir vm prom exp-big exp-small; do docker rm -f g5-$c >/dev/null 2>&1 || true; done; docker network rm g5 >/dev/null 2>&1 || true; }

banner "1. Ingest"
cleanup
docker network create g5 >/dev/null
docker run -d --name g5-mimir --network g5 --network-alias mimir -v "$(wp "$HERE/g5/mimir.yaml"):/etc/mimir/mimir.yaml:ro" \
  -v "$(wp "$HERE/g5/runtime.yaml"):/etc/mimir/runtime.yaml:ro" $MIMIR -config.file=/etc/mimir/mimir.yaml >/dev/null
docker run -d --name g5-vm --network g5 --network-alias vm $VM >/dev/null
for e in big:2000 small:200; do
  docker run -d --name "g5-exp-${e%%:*}" --network g5 --network-alias "exp-${e%%:*}" -e "SERIES=${e##*:}" -v "$(wp "$HERE/g5"):/app:ro" $PYI python -u /app/exporter.py >/dev/null
done
docker run -d --name g5-prom --network g5 --network-alias prom -v "$(wp "$HERE/g5/prometheus.yml"):/etc/prometheus/prometheus.yml:ro" $PROM --config.file=/etc/prometheus/prometheus.yml >/dev/null
for i in $(seq 1 60); do [ "$(mimirq big 'count(g5_items_total)' 2>/dev/null)" = 2000 ] && break; sleep 3; done
sleep 60
echo "  Mimir: tenant big $(mimirq big 'count(g5_items_total)') series, tenant small $(mimirq small 'count(g5_items_total)'); VictoriaMetrics: $(vmq 'count(g5_items_total)') series (no tenants)"
echo "  memory after about 90 s of ingest: $(mem)"
[ "$(mimirq big 'count(g5_items_total)')" = 2000 ] || fail "Mimir big tenant series"

banner "2. Tenant small goes over its 300-series limit"
f0=$(rm_ samples_failed_total mimir-small); r0=$(rm_ samples_retried_total mimir-small)
q "http://exp-small:9100/set?series=500" >/dev/null; sleep 40
f1=$(rm_ samples_failed_total mimir-small); r1=$(rm_ samples_retried_total mimir-small)
SM=$(mimirq small 'count(g5_items_total)'); ALL=$(mimirq small 'count({__name__=~".+"})'); OLD=$(mimirq small 'count_over_time(g5_items_total{shard="0"}[30s])')
echo "  exporter now serves 500 series; Mimir keeps $SM of them ($ALL series in all for the tenant, Prometheus's up and scrape_* series included)"
echo "  an existing series still received $OLD samples in the last 30 s (expect 6 at a 5 s interval): the request is partially ingested"
echo "  Prometheus queue mimir-small: samples_failed_total $f0 -> $f1, samples_retried_total $r0 -> $r1"
echo "  Prometheus log: $(docker logs g5-prom 2>&1 | grep -m1 'non-recoverable error' | grep -oE 'msg="[^"]+".*failedSampleCount=[0-9]+' | sed -E 's/ component=remote//; s/ url=[^ ]+//' | cut -c1-140)"
echo "  Mimir log: $(docker logs g5-mimir 2>&1 | grep -m1 'per-user series limit' | grep -oE 'msg="[^"]+"|per-user series limit of [0-9]+ exceeded' | tr '\n' ' ' | cut -c1-200)"
echo "  VictoriaMetrics: $(vmq 'count(g5_items_total{job="small"})') series for job small"
[ "$ALL" -le 300 ] || fail "Mimir exceeded the tenant limit"
[ "$f1" -gt "$f0" ] && [ "$r1" = "$r0" ] || fail "expected non-retried failures for tenant small"
[ "$OLD" -ge 5 ] || fail "existing series stopped receiving samples"
[ "$(vmq 'count(g5_items_total{job="small"})')" = 500 ] || fail "VictoriaMetrics series count"
q "http://exp-small:9100/set?series=200" >/dev/null

banner "3. Mimir down for 140 s"
rb0=$(rm_ samples_retried_total mimir-big); fb0=$(rm_ samples_failed_total mimir-big)
T0=$(date +%s); docker stop g5-mimir >/dev/null
for i in 1 2 3 4; do
  sleep 30
  echo "  +$(( $(date +%s) - T0 ))s queue mimir-big: pending $(rm_ samples_pending mimir-big), retried $(rm_ samples_retried_total mimir-big), failed $(rm_ samples_failed_total mimir-big), shards $(rm_ shards mimir-big), behind by $(awk -v h="$(newest)" -v s="$(rm_ queue_highest_sent_timestamp_seconds mimir-big)" 'BEGIN{printf "%.0f", h-s}') s (queue's own view: $(awk -v h="$(rm_ queue_highest_timestamp_seconds mimir-big)" -v s="$(rm_ queue_highest_sent_timestamp_seconds mimir-big)" 'BEGIN{printf "%.0f", h-s}') s)"
done
docker start g5-mimir >/dev/null; T1=$(date +%s)
for i in $(seq 1 60); do
  sleep 2
  awk -v h="$(newest)" -v s="$(rm_ queue_highest_sent_timestamp_seconds mimir-big)" 'BEGIN{exit !(s > 0 && h - s < 10)}' && break
done
CATCH=$(( $(date +%s) - T1 ))
sleep 15
MID=$(( T0 + 70 ))
GAP=$(mimirq big 'count_over_time(g5_items_total{shard="0"}[60s])' "?time=$(( MID + 30 ))")
echo "  restarted at +$(( T1 - T0 ))s; queue caught up after ${CATCH}s; failed $fb0 -> $(rm_ samples_failed_total mimir-big), retried $rb0 -> $(rm_ samples_retried_total mimir-big)"
echo "  samples of one series in the 60 s in the middle of the outage, read from Mimir afterwards: $GAP (12 expected at a 5 s interval)"
[ "$(rm_ samples_failed_total mimir-big)" = "$fb0" ] || fail "samples failed during the outage"
[ "$GAP" = 12 ] || fail "gap in the outage window ($GAP of 12)"
[ "$CATCH" -le 90 ] || fail "queue did not catch up within 90 s"

banner "G5 lab: all results as expected"
[ "${KEEP:-0}" = 1 ] || { cleanup; echo "containers and network removed"; }
