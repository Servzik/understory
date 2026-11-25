#!/usr/bin/env bash
# G11 lab: an incident drill with a scripted fault, a real page and a scripted responder, and a timeline, impact
# figures and a postmortem draft built from four records (the service's change log and errors, a client that records
# every request, Prometheus, and the receiver's notifications).
# A checkout service (incident/app.py) takes RATE requests a second from a client (incident/client.py); Prometheus
# v3.16.0 evaluates a fast burn-rate page (1 m and 10 s windows, SLO 99%); Alertmanager v0.35.0 sends it to the
# G10 receiver (alerting/hook.py). incident/drill.py injects the fault, waits for the page, acknowledges after ACK
# seconds, and follows the runbook: roll back a recent deploy, verify; turn off non-critical features, verify (each
# verification waits up to VERIFY seconds). Scenario A: a bad deploy. Scenario B: a harmless deploy, then a failing
# dependency 40 s later. Scenario C: the same fault as B, with a responder who first reads the most recent error
# message for READ seconds.
# What is designed and what is measured: A's rollback must work and B's cannot (the faults are built that way), and
# C's error message names the dependency; the costs of B's wrong step and of C's reading follow from VERIFY, READ and
# the error rate. Measured: detection (windows filling, group_wait), verification latency, impact in two records.
# Parameters (environment): RATE (20), ACK (20), VERIFY (20), READ (10). Needs Docker, curl and Python 3. Ports on
# 127.0.0.1 only. Removes what it creates (KEEP=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; AM=prom/alertmanager:v0.35.0; PYI=python:3.14.10-slim; NET=g11-net
PP=9096; AP=19094; HP=19002; APPP=18091; CP=19101
RATE=${RATE:-20}; ACK=${ACK:-20}; VERIFY=${VERIFY:-20}; READ=${READ:-10}
if command -v cygpath >/dev/null && [ -x "$HERE/../../.venv/Scripts/python.exe" ]; then PY="$HERE/../../.venv/Scripts/python.exe"
else PY=""; for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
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
[ -n "$PY" ] || { bad "Python 3 is needed"; exit 1; }
command -v curl >/dev/null || { bad "curl is needed"; exit 1; }
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-g11.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g11.sh took the lock"; exit 1; }
# leftovers are reported, never removed: only a run that created them may remove them
for c in $ALL; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it (docker rm -fv $c) and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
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
runc() { docker run -d "$@" >/dev/null || { bad "cannot start container ${2:-?} (a port in use? run-g4.sh also uses $PP)"; exit 1; }; }
runc --name g11-app --network $NET -p 127.0.0.1:$APPP:8080 -v "$(winpath "$HERE/incident"):/app:ro" $PYI python /app/app.py
runc --name g11-hook --network $NET -p 127.0.0.1:$HP:9000 -v "$(winpath "$HERE/alerting"):/app:ro" $PYI python /app/hook.py
runc --name g11-am --network $NET -p 127.0.0.1:$AP:9093 -v "$(winpath "$OUT/cfg"):/cfg:ro" $AM \
  --config.file=/cfg/alertmanager.yml --cluster.listen-address=
runc --name g11-prom --network $NET -p 127.0.0.1:$PP:9090 -v "$(winpath "$OUT/cfg"):/cfg:ro" $PROM --config.file=/cfg/prometheus.yml
waitfor 30 urlok "http://127.0.0.1:$APPP/now" || { bad "service not ready"; exit 1; }
runc --name g11-client --network $NET -p 127.0.0.1:$CP:9100 -e RATE=$RATE -v "$(winpath "$HERE/incident"):/app:ro" $PYI python /app/client.py
[ "$(pq ready 60)" != TIMEOUT ] || { bad "Prometheus not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$AP/-/ready" || { bad "Alertmanager not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$HP/now" || { bad "receiver not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$CP/now" || { bad "client not ready"; exit 1; }
echo "  service, client ($RATE requests per second), Prometheus (scrape and rules every 2 s), Alertmanager (one instance), receiver running"
echo "  parameters: ACK=$ACK s, VERIFY=$VERIFY s, READ=$READ s"
sleep 75   # let the 1 m window fill with healthy traffic
t0=$(curl -sf "http://127.0.0.1:$HP/now")
steady=$(curl -sf "http://127.0.0.1:$CP/results?since=$(awk -v t="$t0" 'BEGIN{printf "%.3f", t-60}')&until=$t0")
r1m=$(pq v 'sli:errors:ratio_rate1m'); rps=$(pq v 'sum(rate(http_requests_total[1m]))')
echo "  steady state over the last 60 s: client $steady; Prometheus error ratio (1 m) $r1m, request rate $rps per second"
sfail=$(echo "$steady" | "$PY" -c 'import json,sys; d=json.load(sys.stdin); print(d["failed"], d["total"])' | tr -d '\015')
read sf st <<< "$sfail"
[ "$sf" = 0 ] && [ "$r1m" = 0 ] && awk -v r="$rps" -v t="$st" -v R="$RATE" 'BEGIN{exit !(r >= 0.9*R && r <= 1.1*R && t >= 54*R && t <= 61*R)}' \
  && ok "steady state: $st requests in 60 s, none failed; Prometheus agrees (error ratio 0, $rps requests per second)" \
  || bad "steady state: client $steady, ratio $r1m, rate $rps"

run_drill() {
  section "$1"
  "$PY" "$DRILL" "$2" "$(winpath "$OUT")" "http://127.0.0.1:$PP" "http://127.0.0.1:$AP" "http://127.0.0.1:$HP" \
    "http://127.0.0.1:$APPP" "http://127.0.0.1:$CP" "$ACK" "$VERIFY" "$READ" | tr -d '\015'
}
restore() {  # back to the healthy state; the next drill waits until no page is active and the 1 m ratio is 0
  curl -sf "http://127.0.0.1:$APPP/admin/deploy?version=v1" >/dev/null; curl -sf "http://127.0.0.1:$APPP/admin/dependency?fail=0" >/dev/null
  curl -sf "http://127.0.0.1:$APPP/admin/feature?on=1" >/dev/null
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
clean=$(J A 'd["clean_start"]')$(J B 'd["clean_start"]')$(J C 'd["clean_start"]')
# detection: the alert fires when the 1 m window crosses the threshold, about 60 s x 0.144 / e after the fault
# (computed), plus up to a scrape and an evaluation; the page follows after group_wait (5 s)
det() { J "$1" '"%.1f %.1f %.1f" % (d["t_firing"] - d["t_fault"], 60 * 0.144 / '"$2"', d["t_page"] - d["t_firing"])'; }
read fa ca pa <<< "$(det A 0.3333)"; read fb cb pb <<< "$(det B 0.5)"; read fc cc pc <<< "$(det C 0.5)"
[ "$clean" = TrueTrueTrue ] && awk -v fa="$fa" -v ca="$ca" -v pa="$pa" -v fb="$fb" -v cb="$cb" -v pb="$pb" -v fc="$fc" -v pc="$pc" \
  'BEGIN{exit !(fa >= ca && fa <= ca + 6 && fb >= cb && fb <= cb + 6 && fc >= cb && fc <= cb + 6 && pa >= 4.5 && pa <= 6.5 && pb >= 4.5 && pb <= 6.5 && pc >= 4.5 && pc <= 6.5)}' \
  && ok "detection (measured): the alert fired $fa s after the fault in A and $fb and $fc s in B and C, each within 6 s after the computed time the 1 m window crosses the threshold ($ca and $cb s); firing to page took $pa, $pb and $pc s (group_wait 5 s)" \
  || bad "detection: clean $clean; A $fa (computed $ca, page +$pa); B $fb (computed $cb, +$pb); C $fc (+$pc)"
a_ok=$(J A '[s["step"] for s in d["steps"]] == ["rollback"] and d["steps"][0]["verified"]')
a_stop=$(J A '"%.1f" % (d["client"]["last_fail"] - d["steps"][0]["t"])'); a_ver=$(J A '"%.1f" % (d["steps"][0]["t_verify"] - d["steps"][0]["t"])')
[ "$a_ok" = True ] && awk -v x="$a_stop" 'BEGIN{exit !(x >= -1 && x <= 1.5)}' \
  && ok "A (designed: the fault is the deploy): the rollback stopped the failures (last failed request $a_stop s after it); measured: the 10 s ratio confirmed it $a_ver s after the rollback" \
  || bad "A: steps $(J A 'd["steps"]') last fail minus rollback $a_stop"
imp=$(J A 'abs(d["client"]["failed"] - d["prom_raw_diff"]) <= 3')$(J B 'abs(d["client"]["failed"] - d["prom_raw_diff"]) <= 3')$(J C 'abs(d["client"]["failed"] - d["prom_raw_diff"]) <= 3')
[ "$imp" = TrueTrueTrue ] \
  && ok "impact (measured): the client's failed requests and Prometheus's counter difference agree in all three scenarios (A $(J A 'd["client"]["failed"]')/$(J A '"%.0f" % d["prom_raw_diff"]'), B $(J B 'd["client"]["failed"]')/$(J B '"%.0f" % d["prom_raw_diff"]'), C $(J C 'd["client"]["failed"]')/$(J C '"%.0f" % d["prom_raw_diff"]')); increase() gave $(J A '"%.0f" % d["prom_increase"]'), $(J B '"%.0f" % d["prom_increase"]') and $(J C '"%.0f" % d["prom_increase"]') (extrapolated)" \
  || bad "impact: A $(J A 'd["client"]["failed"], d["prom_raw_diff"]') B $(J B 'd["client"]["failed"], d["prom_raw_diff"]') C $(J C 'd["client"]["failed"], d["prom_raw_diff"]')"
b_ok=$(J B '[s["step"] for s in d["steps"]] == ["rollback", "feature off"] and not d["steps"][0]["verified"] and d["steps"][1]["verified"]')
b_cost=$(curl -sf "http://127.0.0.1:$CP/results?since=$(J B '"%.3f" % d["steps"][0]["t"]')&until=$(J B '"%.3f" % d["steps"][1]["t"]')" | "$PY" -c 'import json,sys; print(json.load(sys.stdin)["failed"])' | tr -d '\015')
b_exp=$(J B '"%.0f" % ((d["steps"][1]["t"] - d["steps"][0]["t"]) * d["rate"] * 0.5)')
[ "$b_ok" = True ] && awk -v c="${b_cost:-0}" -v e="$b_exp" 'BEGIN{exit !(c > 0 && c >= 0.85*e && c <= 1.15*e)}' \
  && ok "B (designed: the deploy is not the cause): the rollback did not move the 10 s ratio within VERIFY=$VERIFY s and the feature flag did; the wrong step cost $b_cost failed requests, as computed from the time it took and the error rate ($b_exp)" \
  || bad "B: steps $(J B 'd["steps"]') cost $b_cost expected $b_exp"
c_ok=$(J C '[s["step"] for s in d["steps"]] == ["feature off"] and d["steps"][0]["verified"]')
bf=$(J B 'd["client"]["failed"]'); cf=$(J C 'd["client"]["failed"]')
bm=$(J B '"%.1f" % (d["t_mitigated"] - d["t_page"])'); cm=$(J C '"%.1f" % (d["t_mitigated"] - d["t_page"])')
[ "$c_ok" = True ] && awk -v bm="$bm" -v cm="$cm" -v V="$VERIFY" -v R="$READ" 'BEGIN{d = bm - cm; e = V - R; exit !(d >= e - 4 && d <= e + 4)}' \
  && ok "C (designed: the message names the dependency): after READ=$READ s the responder went straight to the flag; page to mitigation $cm s against $bm s in B, a difference of VERIFY minus READ ($VERIFY - $READ s) as computed; failed requests $cf against $bf" \
  || bad "C: steps $(J C 'd["steps"]'); page to mitigation B $bm C $cm; failed B $bf C $cf"
echo "  postmortem drafts: $OUT/postmortem-A.md, $OUT/postmortem-B.md, $OUT/postmortem-C.md"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
