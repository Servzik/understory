#!/usr/bin/env bash
# G11 lab: an incident drill with a scripted fault, a real page and a scripted responder, and a timeline, impact
# figures and a postmortem draft built from four independent records (the service's change log and errors, a client
# that records every request, Prometheus, and the receiver's notifications).
# A checkout service (incident/app.py) takes 20 requests a second from a client (incident/client.py); Prometheus
# v3.16.0 evaluates a fast burn-rate page (1 m and 10 s windows, SLO 99%); Alertmanager v0.35.0 sends it to the
# G10 receiver (alerting/hook.py). incident/drill.py injects the fault, waits for the page, acknowledges after a
# fixed delay, and follows the runbook: roll back a recent deploy, verify; turn off non-critical features, verify.
# Scenario A: a bad deploy. Scenario B: a harmless deploy, then a failing dependency 40 s later. Scenario C: the
# same fault as B, with a responder who reads the most recent error message before choosing a step.
# Needs Docker, curl and Python 3. Ports on 127.0.0.1 only. Removes what it creates (KEEP=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; AM=prom/alertmanager:v0.35.0; PYI=python:3.14.10-slim; NET=g11-net
PP=9096; AP=19094; HP=19002; APPP=18091; CP=19101; ACK=${ACK:-20}
PY="$HERE/../../.venv/Scripts/python.exe"
if [ ! -x "$PY" ]; then for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g11-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/cfg"
LOCK="$HERE/out/g11.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PQ="$(winpath "$HERE/promq.py")"; DRILL="$(winpath "$HERE/incident/drill.py")"
pq() { "$PY" "$PQ" "$PP" "$@" | tr -d '\015'; }
urlok() { curl -sf "$1" >/dev/null; }
waitfor() { local n=$1; shift; for i in $(seq 1 "$n"); do "$@" && return 0; sleep 1; done; return 1; }
ALL="g11-prom g11-am g11-hook g11-app g11-client"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  if [ "${KEEP:-0}" != 1 ]; then docker rm -fv $ALL >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1
  else echo "  kept: $ALL; remove with: docker rm -fv $ALL; docker network rm $NET"; fi
  rm -f "$LOCK"; true
}
J() { "$PY" -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2], {"d": d}))' "$(winpath "$OUT/drill-$1.json")" "$2" | tr -d '\015'; }

section "0. Setup: a checkout service, its users, Prometheus $PROM, Alertmanager $AM, a receiver"
command -v curl >/dev/null || { bad "curl is needed"; exit 1; }
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); ps -p "$op" -o args= 2>/dev/null | grep -q run-g11 && { bad "another run-g11.sh (pid $op) is running"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g11.sh took the lock"; exit 1; }
trap cleanup EXIT
for c in $ALL; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it (docker rm -fv $c) and run again"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; exit 1; }
for img in $PROM $AM $PYI; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
cat > "$OUT/cfg/prometheus.yml" <<EOF
global: {scrape_interval: 2s, evaluation_interval: 2s}
rule_files: [/cfg/rules.yml]
alerting:
  alertmanagers: [{static_configs: [{targets: ["g11-am:9093"]}]}]
scrape_configs:
  - job_name: checkout
    static_configs: [{targets: ["g11-app:8080"]}]
EOF
cat > "$OUT/cfg/rules.yml" <<'EOF'
groups:
  - name: checkout-slo                        # SLO: 99% of checkout requests succeed
    rules:
      - record: sli:errors:ratio_rate1m
        expr: (sum(rate(http_requests_total{code=~"5.."}[1m])) or vector(0)) / sum(rate(http_requests_total[1m]))
      - record: sli:errors:ratio_rate10s
        expr: (sum(rate(http_requests_total{code=~"5.."}[10s])) or vector(0)) / sum(rate(http_requests_total[10s]))
      - alert: CheckoutBurnRateFast           # G2's fast-burn page, windows shortened for the lab (1 h / 5 m -> 1 m / 10 s)
        expr: sli:errors:ratio_rate1m > (14.4 * 0.01) and sli:errors:ratio_rate10s > (14.4 * 0.01)
        labels: {severity: page, service: checkout}
        annotations:
          summary: "Checkout is burning its error budget 14.4 times too fast"
          runbook: "1. Roll back a deploy from the last 30 min, verify. 2. Turn off non-critical features, verify."
EOF
cat > "$OUT/cfg/alertmanager.yml" <<'EOF'
route:
  receiver: page
  group_by: [alertname, service]
  group_wait: 5s
  group_interval: 10s
  repeat_interval: 1m
receivers:
  - {name: page, webhook_configs: [{url: "http://g11-hook:9000/page"}]}
EOF
docker network create $NET >/dev/null || { bad "cannot create network $NET"; exit 1; }
runc() { docker run -d "$@" >/dev/null || { bad "cannot start container ${2:-?} (a port in use?)"; exit 1; }; }
runc --name g11-app --network $NET -p 127.0.0.1:$APPP:8080 -v "$(winpath "$HERE/incident"):/app:ro" $PYI python /app/app.py
runc --name g11-hook --network $NET -p 127.0.0.1:$HP:9000 -v "$(winpath "$HERE/alerting"):/app:ro" $PYI python /app/hook.py
runc --name g11-am --network $NET -p 127.0.0.1:$AP:9093 -v "$(winpath "$OUT/cfg"):/cfg:ro" $AM \
  --config.file=/cfg/alertmanager.yml --cluster.listen-address=
runc --name g11-prom --network $NET -p 127.0.0.1:$PP:9090 -v "$(winpath "$OUT/cfg"):/cfg:ro" $PROM --config.file=/cfg/prometheus.yml
waitfor 30 urlok "http://127.0.0.1:$APPP/now" || { bad "service not ready"; exit 1; }
runc --name g11-client --network $NET -p 127.0.0.1:$CP:9100 -v "$(winpath "$HERE/incident"):/app:ro" $PYI python /app/client.py
pq ready 60 >/dev/null || { bad "Prometheus not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$AP/-/ready" || { bad "Alertmanager not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$HP/now" || { bad "receiver not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$CP/now" || { bad "client not ready"; exit 1; }
echo "  service, client (20 requests per second), Prometheus (scrape and rules every 2 s), Alertmanager (one instance), receiver running"
sleep 75   # let the 1 m window fill with healthy traffic
t0=$(curl -sf "http://127.0.0.1:$HP/now")
steady=$(curl -sf "http://127.0.0.1:$CP/results?since=$(awk -v t="$t0" 'BEGIN{printf "%.3f", t-60}')&until=$t0")
r1m=$(pq v 'sli:errors:ratio_rate1m'); rps=$(pq v 'sum(rate(http_requests_total[1m]))')
echo "  steady state over the last 60 s: client $steady; Prometheus error ratio (1 m) $r1m, request rate $rps per second"

run_drill() {
  section "$1"
  "$PY" "$DRILL" "$2" "$(winpath "$OUT")" "http://127.0.0.1:$PP" "http://127.0.0.1:$AP" "http://127.0.0.1:$HP" \
    "http://127.0.0.1:$APPP" "http://127.0.0.1:$CP" "$ACK" | tr -d '\015'
}
restore() {  # back to the healthy state, then wait until the alert has resolved and the 1 m window is clean again
  curl -sf "http://127.0.0.1:$APPP/admin/deploy?version=v1" >/dev/null; curl -sf "http://127.0.0.1:$APPP/admin/dependency?fail=0" >/dev/null
  curl -sf "http://127.0.0.1:$APPP/admin/feature?on=1" >/dev/null; sleep 70
}

run_drill "1. Scenario A: a bad deploy, and a runbook that rolls it back" A
[ -f "$OUT/drill-A.json" ] || { bad "scenario A produced no result"; exit 1; }
restore
run_drill "2. Scenario B: a harmless deploy, then a failing dependency" B
[ -f "$OUT/drill-B.json" ] || { bad "scenario B produced no result"; exit 1; }
restore
run_drill "3. Scenario C: the same fault, and a responder who reads the error message first" C
[ -f "$OUT/drill-C.json" ] || { bad "scenario C produced no result"; exit 1; }

section "4. Checks"
a_ok=$(J A '[s["step"] for s in d["steps"]] == ["rollback"] and d["steps"][0]["verified"]')
a_stop=$(J A '"%.1f" % (d["client"]["last_fail"] - d["steps"][0]["t"])')
[ "$a_ok" = True ] && awk -v x="$a_stop" 'BEGIN{exit !(x >= -1 && x <= 1.5)}' \
  && ok "A: the runbook's first step (roll back the recent deploy) mitigated it, verified by the 10 s error ratio; the last failed request came $a_stop s after the rollback" \
  || bad "A: steps $(J A 'd["steps"]') last fail minus rollback $a_stop"
order=$(J A 'all(x is not None for x in (d["t_visible"], d["t_10s"], d["t_1m"], d["t_firing"], d["t_page"], d["t_resolved"])) and d["t_fault"] <= d["client"]["first_fail"] < d["t_visible"] <= d["t_10s"] <= d["t_1m"] <= d["t_firing"] < d["t_page"] < d["t_ack"] <= d["steps"][0]["t"] <= d["client"]["last_fail"] + 1 < d["t_alert_end"] + 1 and d["t_alert_end"] < d["t_resolved"]')
ttd=$(J A '"%.0f" % (d["t_page"] - d["t_fault"])'); tfire=$(J A '"%.0f" % (d["t_firing"] - d["t_fault"])'); t10=$(J A '"%.0f" % (d["t_10s"] - d["t_fault"])')
[ "$order" = True ] \
  && ok "A: the records agree on the order of events; the page came $ttd s after the fault: the 10 s window crossed the threshold after $t10 s, the 1 m window (and the alert) after $tfire s, then group_wait" \
  || bad "A: timeline order: $(cat "$OUT/timeline-A.txt" | tr '\n' '|')"
imp=$(J A 'abs(d["client"]["failed"] - d["prom_raw_diff"]) <= 3')
[ "$imp" = True ] \
  && ok "A: impact agrees across records: the client saw $(J A 'd["client"]["failed"]') failed requests, Prometheus's counter rose by $(J A '"%.0f" % d["prom_raw_diff"]') (increase() extrapolated $(J A '"%.0f" % d["prom_increase"]'))" \
  || bad "A: impact client $(J A 'd["client"]') prometheus $(J A 'd["prom_raw_diff"]')"
b_ok=$(J B '[s["step"] for s in d["steps"]] == ["rollback", "feature off"] and not d["steps"][0]["verified"] and d["steps"][1]["verified"]')
b_cost=$(curl -sf "http://127.0.0.1:$CP/results?since=$(J B 'd["steps"][0]["t"]')&until=$(J B 'd["steps"][1]["t"]')" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["failed"])' | tr -d '\015')
[ "$b_ok" = True ] && [ "${b_cost:-0}" -gt 0 ] \
  && ok "B: rolling back the most recent deploy did not help (verification failed after 20 s); turning off the feature did; $b_cost requests failed between the two steps" \
  || bad "B: steps $(J B 'd["steps"]') cost $b_cost"
c_ok=$(J C '[s["step"] for s in d["steps"]] == ["feature off"] and d["steps"][0]["verified"]')
bf=$(J B 'd["client"]["failed"]'); cf=$(J C 'd["client"]["failed"]')
bm=$(J B '"%.0f" % (d["t_mitigated"] - d["t_fault"])'); cm=$(J C '"%.0f" % (d["t_mitigated"] - d["t_fault"])')
[ "$c_ok" = True ] && [ "$cf" -lt "$bf" ]   && ok "C: reading the error message first led straight to the feature flag: mitigated $cm s after the fault with $cf failed requests, against $bm s and $bf in B"   || bad "C: steps $(J C 'd["steps"]') failed $cf versus B $bf"
echo "  postmortem drafts: $OUT/postmortem-A.md, $OUT/postmortem-B.md, $OUT/postmortem-C.md"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
