#!/usr/bin/env bash
# G10 lab: what Alertmanager does with alerts, measured at a webhook that records every notification.
# Prometheus v3.16.0 evaluates rules every 2 s against the G3 exporter (whose series and flag the script switches);
# Alertmanager v0.35.0 (one instance, clustering off) routes to a small receiver (alerting/hook.py), which also
# keeps the lab's clock and drives the flapping stimulus from inside the Docker network.
# Sections: routing (amtool); grouping (50 instance alerts, by alertname and service versus by instance); the timers
# (group_wait, group_interval, repeat_interval); inhibition (a page suppresses its tickets); a silence; a flapping
# condition with no `for`, with `for: 10s` and with `keep_firing_for: 30s`, against Prometheus's own record; a dead
# man's switch (an always-firing Watchdog) and what happens to it when Prometheus stops; and a load report per alert
# from the notification log, checked against Alertmanager's own notification counter.
# Needs Docker, curl and Python 3, and the G3 exporter image (run run-g3.sh once). Ports on 127.0.0.1 only. Removes
# what it creates (KEEP=1 keeps it; Prometheus is stopped by section 6). The work folder is always kept.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; AM=prom/alertmanager:v0.35.0; EXPIMG=g3-exporter:lab; PYI=python:3.14.10-slim; NET=g10-net
PP=9099; AP=19093; EXP=18083; HP=19000
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"
if [ ! -x "$PY" ]; then for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g10-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/cfg"
LOCK="$HERE/out/g10.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PQ="$(winpath "$HERE/promq.py")"; NPY="$(winpath "$HERE/alerting/notes.py")"
pq() { "$PY" "$PQ" "$PP" "$@" | tr -d '\015'; }
px() { "$PY" "$PQ" - "$@" | tr -d '\015'; }
ex() { curl -sf "http://127.0.0.1:$EXP/$1" >/dev/null || echo "  (exporter request $1 failed)"; }
hnow() { curl -sf "http://127.0.0.1:$HP/now"; }       # the receiver's clock: all windows use it
NOTES="$OUT/notifications.jsonl"
fetchnotes() { curl -sf "http://127.0.0.1:$HP/notes" > "$NOTES" || echo "  (could not read the receiver)"; }
nt() { fetchnotes; "$PY" "$NPY" "$1" "$(winpath "$NOTES")" "${@:2}" | tr -d '\015'; }
ALL="g10-prom g10-am g10-exp g10-hook"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  if [ "${KEEP:-0}" != 1 ]; then docker rm -fv $ALL >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1
  else echo "  kept: $ALL (g10-prom stopped by section 6); remove with: docker rm -fv $ALL; docker network rm $NET"; fi
  rm -f "$LOCK"; true
}
amcfg() {  # $1 group_by list for the default route
  cat > "$OUT/cfg/alertmanager.yml" <<EOF
route:
  receiver: ticket
  group_by: [$1]
  group_wait: 5s
  group_interval: 10s
  repeat_interval: 1m
  routes:
    - matchers: ['alertname="Watchdog"']
      receiver: deadman
      group_wait: 1s
      group_interval: 5s
      repeat_interval: 10s
    - matchers: ['service="flap"']
      receiver: flap
      group_by: [alertname]
    - matchers: ['severity="page"']
      receiver: page
inhibit_rules:
  - source_matchers: ['severity="page"']
    target_matchers: ['severity="ticket"']
    equal: [service]
receivers:
  - {name: ticket, webhook_configs: [{url: "http://g10-hook:9000/ticket"}]}
  - {name: page, webhook_configs: [{url: "http://g10-hook:9000/page"}]}
  - {name: flap, webhook_configs: [{url: "http://g10-hook:9000/flap"}]}
  - {name: deadman, webhook_configs: [{url: "http://g10-hook:9000/deadman"}]}
EOF
}
amreload() {
  curl -sf -X POST "http://127.0.0.1:$AP/-/reload" >/dev/null || echo "  (Alertmanager reload request failed)"
  sleep 2
  curl -sf "http://127.0.0.1:$AP/metrics" | grep -q '^alertmanager_config_last_reload_successful 1' \
    || echo "  (Alertmanager reports the last reload as failed)"
}
# alerts in Alertmanager for an alertname: count, states, inhibited, silenced
nalerts() { px get "http://localhost:$AP/api/v2/alerts?filter=alertname%3D%22$1%22" | "$PY" -c 'import json,sys,collections
d=json.load(sys.stdin); c=collections.Counter(a["status"]["state"] for a in d)
print(len(d), dict(c), sum(1 for a in d if a["status"].get("inhibitedBy")), sum(1 for a in d if a["status"].get("silencedBy")))' | tr -d '\015'; }
waitfor() {  # $1 seconds max, then a command (or function) that succeeds when ready
  local n=$1; shift
  for i in $(seq 1 "$n"); do "$@" && return 0; sleep 1; done; return 1
}
urlok() { curl -sf "$1" >/dev/null; }
hasnote() { [ "$(nt count "$1" "$2" firing "$3" | cut -d' ' -f1)" != 0 ]; }   # $1 path, $2 alertname, $3 since

section "0. Setup: Prometheus $PROM (rules every 2 s), Alertmanager $AM, a webhook receiver; routing"
command -v curl >/dev/null || { bad "curl is needed"; exit 1; }
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-g10.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g10.sh took the lock"; exit 1; }
# leftovers are reported, never removed: only a run that created them may remove them
for c in $ALL; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it (docker rm -fv $c) and run again"; rm -f "$LOCK"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; rm -f "$LOCK"; exit 1; }
trap cleanup EXIT
docker image inspect $EXPIMG >/dev/null 2>&1 || { bad "exporter image $EXPIMG missing; run run-g3.sh first"; exit 1; }
for img in $PROM $AM $PYI; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
cat > "$OUT/cfg/prometheus.yml" <<EOF
global: {scrape_interval: 2s, evaluation_interval: 2s}
rule_files: [/cfg/rules.yml]
alerting:
  alertmanagers: [{static_configs: [{targets: ["g10-am:9093"]}]}]
scrape_configs:
  - job_name: demo
    static_configs: [{targets: ["g10-exp:8080"]}]
EOF
cat > "$OUT/cfg/rules.yml" <<'EOF'
groups:
  - name: lab
    rules:
      - alert: Watchdog                       # always firing: its silence means the alerting path is broken
        expr: vector(1)
        labels: {severity: none}
      - alert: InstanceProblem                # one alert per instance (50 when the exporter exposes 50 series)
        expr: demo_series{id=~"g0-[0-4]?[0-9]"} >= 0
        labels: {severity: ticket, service: demo}
      - alert: ServiceDown                    # the symptom for the whole service
        expr: count(demo_series) > 100
        labels: {severity: page, service: demo}
      - alert: Flappy
        expr: demo_flag == 1
        labels: {severity: page, service: flap}
      - alert: FlappyFor
        expr: demo_flag == 1
        for: 10s
        labels: {severity: page, service: flap}
      - alert: FlappyKeep
        expr: demo_flag == 1
        keep_firing_for: 30s
        labels: {severity: page, service: flap}
EOF
amcfg "alertname, service"
docker network create $NET >/dev/null || { bad "cannot create network $NET"; exit 1; }
runc() { docker run -d "$@" >/dev/null || { bad "cannot start container ${2:-?} (a port in use?)"; exit 1; }; }
runc --name g10-exp --network $NET -p 127.0.0.1:$EXP:8080 $EXPIMG
runc --name g10-hook --network $NET -p 127.0.0.1:$HP:9000 -v "$(winpath "$HERE/alerting"):/app:ro" $PYI python /app/hook.py
runc --name g10-am --network $NET -p 127.0.0.1:$AP:9093 -v "$(winpath "$OUT/cfg"):/cfg:ro" $AM \
  --config.file=/cfg/alertmanager.yml --cluster.listen-address=
runc --name g10-prom --network $NET -p 127.0.0.1:$PP:9090 -v "$(winpath "$OUT/cfg"):/cfg:ro" $PROM --config.file=/cfg/prometheus.yml
[ "$(pq ready 60)" != TIMEOUT ] || { bad "Prometheus not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$AP/-/ready" || { bad "Alertmanager not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$HP/now" || { bad "receiver not ready"; exit 1; }
waitfor 30 urlok "http://127.0.0.1:$EXP/metrics" || { bad "exporter not ready"; exit 1; }
echo "  Prometheus, Alertmanager (one instance, clustering off; group_wait 5s, group_interval 10s, repeat_interval 1m), receiver running"
waitfor 40 hasnote /deadman Watchdog 0 || bad "no Watchdog notification within 40 s"
read _ wd1 <<< "$(nt first /deadman Watchdog 0)"
echo "  Watchdog: first notification $wd1 s after the alert's startsAt (group_wait 1s on its route)"
rt() { docker exec g10-am amtool config routes test --config.file=/cfg/alertmanager.yml "$@" 2>&1 | tr -d '\015' | tail -1; }
cc=$(docker exec g10-am amtool check-config /cfg/alertmanager.yml 2>&1 | tr -d '\015' | grep -c SUCCESS)
r_page=$(rt alertname=ServiceDown severity=page service=demo); r_ticket=$(rt alertname=InstanceProblem severity=ticket service=demo)
r_flap=$(rt alertname=Flappy severity=page service=flap); r_wd=$(rt alertname=Watchdog severity=none)
echo "  amtool check-config: $([ "$cc" -ge 1 ] && echo SUCCESS || echo failed); amtool config routes test: ServiceDown -> $r_page; InstanceProblem -> $r_ticket; Flappy (severity=page, service=flap) -> $r_flap; Watchdog -> $r_wd"
[ "$cc" -ge 1 ] && [ "$r_page" = page ] && [ "$r_ticket" = ticket ] && [ "$r_flap" = flap ] && [ "$r_wd" = deadman ] \
  && ok "the routing tree sends each alert to the first matching child route: Flappy carries severity=page but went to flap, because the service=flap route comes first" \
  || bad "routing: check-config $cc, page $r_page ticket $r_ticket flap $r_flap watchdog $r_wd"

section "1. Grouping: 50 instance alerts"
ts=$(hnow); ex "set?n=50&gen=0"; sleep 25
read g1n g1a <<< "$(nt count /ticket InstanceProblem firing $ts)"; read f1s f1a <<< "$(nt first /ticket InstanceProblem $ts)"
echo "  group_by [alertname, service]: $g1n notification(s) carrying $g1a firing alerts in 25 s; the first $f1a s after the alerts' startsAt ($f1s s after the script switched the series on)"
tr=$(hnow); ex "set?n=0&gen=0"; sleep 20
read r1n r1a <<< "$(nt count /ticket InstanceProblem resolved $tr)"
echo "  after the series went away: $r1n notification(s) with $r1a resolved alerts"
amcfg "alertname, id"; amreload
ts2=$(hnow); ex "set?n=50&gen=0"; sleep 25
read g2n g2a <<< "$(nt count /ticket InstanceProblem firing $ts2)"
echo "  group_by [alertname, id] (one group per instance): $g2n notifications carrying $g2a firing alerts in 25 s"
ex "set?n=0&gen=0"; sleep 20
[ "$g1n" = 1 ] && [ "$g1a" = 50 ] && [ "$g2n" = 50 ] && [ "$g2a" = 50 ] && [ "$r1n" = 1 ] && [ "$r1a" = 50 ] \
  && ok "50 alerts became 1 notification when grouped by alertname and service, and 50 notifications when grouped by instance; resolution came as one notification too" \
  || bad "grouping: grouped $g1n/$g1a, per instance $g2n/$g2a, resolved $r1n/$r1a"

section "2. The timers: group_wait, group_interval, repeat_interval"
amcfg "alertname, service"; amreload
t2=$(hnow); ex "set?n=10&gen=0"
waitfor 30 hasnote /ticket InstanceProblem $t2 || echo "  (no first notification within 30 s)"
ex "set?n=50&gen=0"; sleep 100
tout=$(nt timers /ticket InstanceProblem $t2); times=${tout%%;*}; counts=${tout##*;}
read f1 f2 f3 _ <<< "$times"; read c1 c2 c3 _ <<< "$counts"
echo "  10 alerts, 40 more right after the first notification; notifications at (s after the first alerts' startsAt): $times; firing alerts in each: $counts"
ex "set?n=0&gen=0"; sleep 20
awk -v a="${f1:-0}" -v b="${f2:-0}" -v c="${f3:-0}" 'BEGIN{d=b-a; e=c-b; exit !(a >= 4 && a <= 7 && ((d >= 9 && d <= 11) || (d >= 19 && d <= 21)) && e >= 55 && e <= 75)}' \
  && [ "$c1" = 10 ] && [ "$c2" = 50 ] && [ "$c3" = 50 ] \
  && ok "the first notification waited group_wait ($f1 s, 10 alerts); the added alerts waited for a group_interval tick ($f2 s, all 50); with nothing new the group was sent again $(awk -v b="$f2" -v c="$f3" 'BEGIN{printf "%.0f", c-b}') s later: repeat_interval (60 s) counts from the logged send and is checked only at group_interval ticks, so the repeat comes at the tick on or just after 60 s (60 or 70 s)" \
  || bad "timers: times $times counts $counts"

section "3. Inhibition: the service-level page suppresses the instance tickets"
t3=$(hnow); ex "set?n=150&gen=0"; sleep 30
read pn pa <<< "$(nt count /page ServiceDown firing $t3)"; read tn ta <<< "$(nt count /ticket InstanceProblem firing $t3)"
inh=$(nalerts InstanceProblem)
echo "  150 series: ServiceDown page notifications $pn; InstanceProblem ticket notifications $tn; Alertmanager's view of InstanceProblem (alerts, states, inhibited, silenced): $inh"
ex "set?n=0&gen=0"; sleep 20
[ "$pn" -ge 1 ] && [ "$tn" = 0 ] && echo "$inh" | grep -q "^50 {'suppressed': 50} 50 0$" \
  && ok "while ServiceDown paged, the 50 InstanceProblem alerts were held as suppressed with inhibitedBy set (and none silenced), and no ticket was sent" \
  || bad "inhibition: page $pn ticket $tn view $inh"

section "4. A silence"
end=$(date -u -d '+10 min' +%Y-%m-%dT%H:%M:%SZ); start=$(date -u -d '-1 min' +%Y-%m-%dT%H:%M:%SZ)
sbody="{\"matchers\":[{\"name\":\"alertname\",\"value\":\"InstanceProblem\",\"isRegex\":false,\"isEqual\":true}],\"startsAt\":\"$start\",\"endsAt\":\"$end\",\"createdBy\":\"lab\",\"comment\":\"planned maintenance\"}"
sresp=$(curl -s -X POST "http://127.0.0.1:$AP/api/v2/silences" -H 'Content-Type: application/json' -d "$sbody")
sid=$(echo "$sresp" | "$PY" -c 'import json,sys
try: print(json.load(sys.stdin).get("silenceID", "?"))
except ValueError: print("?")' | tr -d '\015')
[ "$sid" = "?" ] && echo "  silence not created: $sresp" | cut -c1-200
t4=$(hnow); ex "set?n=50&gen=0"; sleep 25
read sn sa <<< "$(nt count /ticket InstanceProblem firing $t4)"; sil=$(nalerts InstanceProblem)
echo "  silence $sid for alertname=InstanceProblem; 50 alerts: ticket notifications $sn; Alertmanager's view: $sil"
ex "set?n=0&gen=0"; sleep 25                      # let the alerts resolve before the silence goes
read sr _ <<< "$(nt count /ticket InstanceProblem any $t4)"
curl -s -X DELETE "http://127.0.0.1:$AP/api/v2/silence/$sid" >/dev/null
[ "$sn" = 0 ] && [ "$sr" = 0 ] && echo "$sil" | grep -q "^50 {'suppressed': 50} 0 50$" \
  && ok "the silence held all 50 alerts as suppressed with silencedBy set (none inhibited) and sent nothing, firing or resolved" \
  || bad "silence: firing notifications $sn, any $sr, view $sil"

section "5. A flapping condition: no for, for: 10s, keep_firing_for: 30s"
t5=$(hnow); curl -sf "http://127.0.0.1:$HP/flap?url=http://g10-exp:8080&on=6&off=6&n=5" >/dev/null || bad "could not start the stimulus"
sleep 105; t5e=$(hnow)
echo "  stimulus (from the receiver container, on the Docker network): flag on 6 s, off 6 s, five times"
for a in Flappy FlappyFor FlappyKeep; do
  read fn fa <<< "$(nt count /flap $a firing $t5)"; read rn ra <<< "$(nt count /flap $a resolved $t5)"
  read pe plen <<< "$("$PY" "$NPY" prom "http://127.0.0.1:$PP" $a "${t5%.*}" "${t5e%.*}" | tr -d '\015')"
  echo "  $a: Prometheus fired it $pe time(s) (lengths in s: $plen); Alertmanager sent $fn firing and $rn resolved notification(s)"
  echo "$a $fn $rn $pe" >> "$OUT/flap.txt"
done
read _ ff fr fe <<< "$(grep '^Flappy ' "$OUT/flap.txt")"; read _ pf pr pe2 <<< "$(grep '^FlappyFor ' "$OUT/flap.txt")"; read _ kf kr ke <<< "$(grep '^FlappyKeep ' "$OUT/flap.txt")"
[ "$fe" = 5 ] && [ "$ff" -ge 1 ] && [ "$pe2" = 0 ] && [ "$pf" = 0 ] && [ "$ke" = 1 ] && [ "$kf" -ge 1 ] && [ "$kf" -le 2 ] && [ "$kr" = 1 ] \
  && ok "Prometheus fired the plain rule 5 times and Alertmanager turned that into $ff firing and $fr resolved notifications; for: 10s never fired; keep_firing_for: 30s fired once and resolved once ($kf firing notifications)" \
  || bad "flapping: Flappy prom $fe am $ff/$fr; FlappyFor prom $pe2 am $pf/$pr; FlappyKeep prom $ke am $kf/$kr"

section "6. Dead man's switch: Prometheus stops"
tw=$(hnow); sleep 30
read wn _ <<< "$(nt count /deadman Watchdog firing $tw)"
echo "  Watchdog notifications in 30 s while Prometheus runs: $wn (repeat_interval 10s and group_interval 5s on that route)"
fetchnotes; wgaps=$("$PY" -c 'import json,sys
t=[r["t"] for r in (json.loads(l) for l in open(sys.argv[1]) if l.strip()) if r["path"]=="/deadman"]
print(" ".join("%.0f" % (b-a) for a,b in zip(t,t[1:])))' "$(winpath "$NOTES")" | tr -d '\015')
echo "  gaps between Watchdog notifications so far (s): $wgaps"
ts6=$(hnow); docker stop -t 5 g10-prom >/dev/null; echo "  Prometheus stopped"
for i in $(seq 1 40); do sleep 10; read rn _ <<< "$(nt count /deadman Watchdog resolved $ts6)"; [ "$rn" -ge 1 ] && break; done
read nf lastt rest endrel <<< "$(nt deadman $ts6)"
echo "  after the stop: $nf more firing Watchdog notifications, the last $lastt s after; the resolved notification $rest s after; the alert's endsAt $endrel s after the stop (so the last send from Prometheus was $(awk -v e="${endrel:-0}" 'BEGIN{printf "%.0f", 240-e}') s before it: endsAt = last send + 4 x max(2s, 1m))"
[ "$nf" -ge 3 ] && [ "$rest" != none ] && awk -v e="${endrel:-0}" -v r="${rest:-0}" 'BEGIN{exit !(e >= 175 && e <= 245 && r - e >= 0 && r - e <= 10)}' \
  && ok "Alertmanager kept the Watchdog firing for $endrel s after Prometheus stopped, until the end time Prometheus had given it, and resolved it $rest s after: a dead man's switch must alert on missing notifications, from outside" \
  || bad "dead man's switch: $nf $lastt $rest $endrel"

section "7. Measuring the load: a report per alert from the notification log"
sleep 10; fetchnotes
"$PY" "$NPY" load "$(winpath "$NOTES")" | tr -d '\015' > "$OUT/load.txt"
echo "  receiver   alert            notifications  episodes  resolved  resolved<60s  median s"
grep '^row ' "$OUT/load.txt" | while read _ p n c e r sh m; do printf '  %-10s %-16s %13s %9s %9s %13s %9s\n' "$p" "$n" "$c" "$e" "$r" "$sh" "$m"; done
total=$(grep '^total ' "$OUT/load.txt" | cut -d' ' -f2)
amn=$(curl -sf "http://127.0.0.1:$AP/metrics" | awk '/^alertmanager_notifications_total\{/ && /integration="webhook"/ {s+=$NF} END {print s+0}')
amf=$(curl -sf "http://127.0.0.1:$AP/metrics" | awk '/^alertmanager_notifications_failed_total\{/ && /integration="webhook"/ {s+=$NF} END {print s+0}')
echo "  notifications recorded by the receiver: $total; Alertmanager's alertmanager_notifications_total{integration=\"webhook\"}: $amn (failed: $amf)"
[ -n "$total" ] && [ "$total" = "$amn" ] && [ "$amf" = 0 ] \
  && ok "the receiver's $total notifications match Alertmanager's own counter, with no failed sends: the report counts every notification that went out" \
  || bad "load report: receiver $total, Alertmanager $amn, failed $amf"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
