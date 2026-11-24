#!/usr/bin/env bash
# G10 lab: what Alertmanager does with alerts, measured at a webhook that records every notification.
# Prometheus v3.16.0 evaluates rules every 2 s against the G3 exporter (whose series and flag the script switches);
# Alertmanager v0.35.0 routes to a small receiver (alerting/hook.py).
# Sections: grouping (50 instance alerts, grouped by alertname and service versus by instance); the timers
# (group_wait, group_interval, repeat_interval); inhibition (a page suppresses its tickets); a silence; a flapping
# condition with no `for`, with `for: 10s` and with `keep_firing_for: 30s`; a dead man's switch (an always-firing
# Watchdog) and what happens to it when Prometheus stops; and a load report per alert from the notification log,
# checked against Alertmanager's own notification counter.
# Needs Docker and Python 3, and the G3 exporter image (run run-g3.sh once). Ports on 127.0.0.1 only. Removes what
# it creates (KEEP=1 keeps it). The work folder, with every notification in notifications.jsonl, is always kept.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; AM=prom/alertmanager:v0.35.0; EXPIMG=g3-exporter:lab; PYI=python:3.14.10-slim; NET=g10-net
PP=9099; AP=19093; EXP=18083; HP=19000
PY="$HERE/../../.venv/Scripts/python.exe"
if [ ! -x "$PY" ]; then for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g10-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/cfg"
LOCK="$HERE/out/g10.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PQ="$(winpath "$HERE/promq.py")"
pq() { "$PY" "$PQ" "$PP" "$@" | tr -d '\015'; }
px() { "$PY" "$PQ" - "$@" | tr -d '\015'; }
ex() { px get "http://localhost:$EXP/$1" >/dev/null; }
ALL="g10-prom g10-am g10-exp g10-hook"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  [ "${KEEP:-0}" != 1 ] && { docker rm -fv $ALL >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; }
  rm -f "$LOCK"; true
}
NOTES="$OUT/notifications.jsonl"
fetchnotes() { curl -s "http://127.0.0.1:$HP/notes" > "$NOTES"; }
# count notifications: $1 path (/ticket, /page, /flap, /deadman), $2 alertname, $3 status (firing|resolved|any), $4 since (epoch s)
ncount() { fetchnotes; "$PY" - "$(winpath "$NOTES")" "$@" <<'EOF' | tr -d '\015'
import json, sys
f, path, name, status, since = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], float(sys.argv[5])
n = alerts = 0
try:
    rows = [json.loads(l) for l in open(f) if l.strip()]
except FileNotFoundError:
    rows = []
for r in rows:
    if r["t"] < since or r["path"] != path:
        continue
    mine = [a for a in r["alerts"] if a["name"] == name and (status == "any" or a["status"] == status)]
    if mine:
        n += 1; alerts += len(mine)
print(n, alerts)
EOF
}
# seconds from $3 (epoch) to the first notification on path $1 for alertname $2 with status firing, after $3
nfirst() { fetchnotes; "$PY" - "$(winpath "$NOTES")" "$@" <<'EOF' | tr -d '\015'
import json, sys
f, path, name, since = sys.argv[1], sys.argv[2], sys.argv[3], float(sys.argv[4])
ts = sorted(r["t"] for r in (json.loads(l) for l in open(f) if l.strip())
            if r["t"] >= since and r["path"] == path and any(a["name"] == name and a["status"] == "firing" for a in r["alerts"]))
print(" ".join("%.1f" % (t - since) for t in ts) or "none")
EOF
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
amreload() { px post "http://localhost:$AP/-/reload" >/dev/null; sleep 2; }
nalerts() { px get "http://localhost:$AP/api/v2/alerts?filter=alertname%3D%22$1%22" | "$PY" -c 'import json,sys
d=json.load(sys.stdin); import collections
c=collections.Counter(a["status"]["state"] for a in d); print(len(d), dict(c), sum(1 for a in d if a["status"].get("inhibitedBy")), sum(1 for a in d if a["status"].get("silencedBy")))' | tr -d '\015'; }

section "0. Setup: Prometheus $PROM (rules every 2 s), Alertmanager $AM, a webhook receiver"
if [ -f "$LOCK" ]; then kill -0 "$(cat "$LOCK")" 2>/dev/null && { bad "another run-g10.sh (pid $(cat "$LOCK")) is running"; exit 1; }; rm -f "$LOCK"; fi
for c in $ALL; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; exit 1; }
docker image inspect $EXPIMG >/dev/null 2>&1 || { bad "exporter image $EXPIMG missing; run run-g3.sh first"; exit 1; }
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-g10.sh took the lock"; exit 1; }
trap cleanup EXIT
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
docker network create $NET >/dev/null
docker run -d --name g10-exp --network $NET -p 127.0.0.1:$EXP:8080 $EXPIMG >/dev/null
docker run -d --name g10-hook --network $NET -p 127.0.0.1:$HP:9000 -v "$(winpath "$HERE/alerting"):/app:ro" $PYI python /app/hook.py >/dev/null
docker run -d --name g10-am --network $NET -p 127.0.0.1:$AP:9093 -v "$(winpath "$OUT/cfg"):/cfg:ro" $AM --config.file=/cfg/alertmanager.yml >/dev/null
docker run -d --name g10-prom --network $NET -p 127.0.0.1:$PP:9090 -v "$(winpath "$OUT/cfg"):/cfg:ro" $PROM --config.file=/cfg/prometheus.yml >/dev/null
pq ready 60 >/dev/null; for i in $(seq 1 30); do [ "$(px get "http://localhost:$AP/-/ready" | head -c 2)" = OK ] && break; sleep 1; done
echo "  Prometheus, Alertmanager (group_wait 5s, group_interval 10s, repeat_interval 1m), receiver running"
T0=$(date +%s); sleep 8
echo "  Watchdog: first notification $(nfirst /deadman Watchdog $T0 | cut -d' ' -f1) s after start"
rt() { docker exec g10-am amtool config routes test --config.file=/cfg/alertmanager.yml "$@" 2>&1 | tr -d '\015' | tail -1; }
cc=$(docker exec g10-am amtool check-config /cfg/alertmanager.yml 2>&1 | tr -d '\015' | grep -c SUCCESS)
r_page=$(rt alertname=ServiceDown severity=page service=demo); r_ticket=$(rt alertname=InstanceProblem severity=ticket service=demo)
r_flap=$(rt alertname=Flappy severity=page service=flap); r_wd=$(rt alertname=Watchdog severity=none)
echo "  amtool check-config: $([ "$cc" -ge 1 ] && echo SUCCESS || echo failed); amtool config routes test: ServiceDown -> $r_page; InstanceProblem -> $r_ticket; Flappy (severity=page, service=flap) -> $r_flap; Watchdog -> $r_wd"
[ "$cc" -ge 1 ] && [ "$r_page" = page ] && [ "$r_ticket" = ticket ] && [ "$r_flap" = flap ] && [ "$r_wd" = deadman ] \
  && ok "the routing tree sends each alert to the first matching child route: Flappy carries severity=page but went to flap, because the service=flap route comes first" \
  || bad "routing: check-config $cc, page $r_page ticket $r_ticket flap $r_flap watchdog $r_wd"

section "1. Grouping: 50 instance alerts"
ts=$(date +%s); ex "set?n=50&gen=0"; sleep 25
read g1n g1a <<< "$(ncount /ticket InstanceProblem firing $ts)"
echo "  group_by [alertname, service]: $g1n notification(s) carrying $g1a firing alerts in 25 s; first after $(nfirst /ticket InstanceProblem $ts | cut -d' ' -f1) s"
tr=$(date +%s); ex "set?n=0&gen=0"; sleep 20
read r1n r1a <<< "$(ncount /ticket InstanceProblem resolved $tr)"
echo "  after the series went away: $r1n notification(s) with $r1a resolved alerts"
amcfg "alertname, id"; amreload
ts2=$(date +%s); ex "set?n=50&gen=0"; sleep 25
read g2n g2a <<< "$(ncount /ticket InstanceProblem firing $ts2)"
echo "  group_by [alertname, id] (one group per instance): $g2n notifications carrying $g2a firing alerts in 25 s"
ex "set?n=0&gen=0"; sleep 20
[ "$g1n" = 1 ] && [ "$g1a" = 50 ] && [ "$g2n" = 50 ] && [ "${r1a:-0}" = 50 ] \
  && ok "50 alerts became 1 notification when grouped by alertname and service, and 50 notifications when grouped by instance; resolution came as one notification too" \
  || bad "grouping: grouped $g1n/$g1a, per instance $g2n/$g2a, resolved $r1n/$r1a"

section "2. The timers: group_wait, group_interval, repeat_interval"
amcfg "alertname, service"; amreload
t2=$(date +%s); ex "set?n=10&gen=0"; sleep 9; ex "set?n=50&gen=0"; sleep 100
times=$(nfirst /ticket InstanceProblem $t2)
fetchnotes; counts=$("$PY" - "$(winpath "$NOTES")" $t2 <<'EOF' | tr -d '\015'
import json, sys
since = float(sys.argv[2])
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print(" ".join(str(sum(1 for a in r["alerts"] if a["name"] == "InstanceProblem" and a["status"] == "firing"))
               for r in rows if r["t"] >= since and r["path"] == "/ticket"))
EOF
)
echo "  10 alerts at t=0, 40 more at t=9 s; notifications at (s): $times; firing alerts in each: $counts"
ex "set?n=0&gen=0"; sleep 20
read f1 f2 f3 _ <<< "$times"; read c1 c2 c3 _ <<< "$counts"
awk -v a="$f1" -v b="$f2" -v c="$f3" 'BEGIN{exit !(a >= 5 && a < 12 && b - a >= 9 && b - a <= 12 && c - b >= 55 && c - b <= 70)}' && [ "$c1" = 10 ] && [ "$c2" = 50 ] && [ "$c3" = 50 ] \
  && ok "the first notification waited group_wait (at $f1 s, 10 alerts), the added alerts waited for the next group_interval (at $f2 s, all 50), and with nothing new the group was sent again after repeat_interval (at $f3 s)" \
  || bad "timers: times $times counts $counts"

section "3. Inhibition: the service-level page suppresses the instance tickets"
t3=$(date +%s); ex "set?n=150&gen=0"; sleep 30
read pn pa <<< "$(ncount /page ServiceDown firing $t3)"; read tn ta <<< "$(ncount /ticket InstanceProblem firing $t3)"
inh=$(nalerts InstanceProblem)
echo "  150 series: ServiceDown page notifications $pn; InstanceProblem ticket notifications $tn; Alertmanager's view of InstanceProblem (alerts, states, inhibited, silenced): $inh"
ex "set?n=0&gen=0"; sleep 20
[ "$pn" -ge 1 ] && [ "$tn" = 0 ] && echo "$inh" | grep -q "'suppressed': 50" \
  && ok "while ServiceDown paged, the 50 InstanceProblem alerts were suppressed by the inhibit rule (equal: service) and no ticket was sent" \
  || bad "inhibition: page $pn ticket $tn view $inh"

section "4. A silence"
end=$(date -u -d '+10 min' +%Y-%m-%dT%H:%M:%SZ); start=$(date -u +%Y-%m-%dT%H:%M:%SZ)
sbody="{\"matchers\":[{\"name\":\"alertname\",\"value\":\"InstanceProblem\",\"isRegex\":false,\"isEqual\":true}],\"startsAt\":\"$start\",\"endsAt\":\"$end\",\"createdBy\":\"lab\",\"comment\":\"planned maintenance\"}"
sresp=$(curl -s -X POST "http://localhost:$AP/api/v2/silences" -H 'Content-Type: application/json' -d "$sbody")
sid=$(echo "$sresp" | "$PY" -c 'import json,sys
try: print(json.load(sys.stdin).get("silenceID", "?"))
except ValueError: print("?")' | tr -d '\015')
[ "$sid" = "?" ] && echo "  silence not created: $sresp" | cut -c1-200
t4=$(date +%s); ex "set?n=50&gen=0"; sleep 25
read sn sa <<< "$(ncount /ticket InstanceProblem firing $t4)"; sil=$(nalerts InstanceProblem)
echo "  silence $sid for alertname=InstanceProblem; 50 alerts: ticket notifications $sn; Alertmanager's view: $sil"
curl -s -X DELETE "http://localhost:$AP/api/v2/silence/$sid" >/dev/null
ex "set?n=0&gen=0"; sleep 20
[ "$sn" = 0 ] && echo "$sil" | grep -q "'suppressed': 50" \
  && ok "the silence suppressed all 50 alerts: Alertmanager still held them, marked silenced, and sent nothing" \
  || bad "silence: notifications $sn view $sil"

section "5. A flapping condition: no for, for: 10s, keep_firing_for: 30s"
t5=$(date +%s)
for i in 1 2 3 4 5; do ex "flag?on=1"; sleep 6; ex "flag?on=0"; sleep 6; done
sleep 45
for a in Flappy FlappyFor FlappyKeep; do
  read fn fa <<< "$(ncount /flap $a firing $t5)"; read rn ra <<< "$(ncount /flap $a resolved $t5)"
  echo "  $a: $fn firing notification(s), $rn resolved notification(s)"
  echo "$a $fn $rn" >> "$OUT/flap.txt"
done
read _ ff fr <<< "$(grep '^Flappy ' "$OUT/flap.txt")"; read _ pf pr <<< "$(grep '^FlappyFor ' "$OUT/flap.txt")"; read _ kf kr <<< "$(grep '^FlappyKeep ' "$OUT/flap.txt")"
echo "  (the condition was true for 6 s out of every 12 s, five times, then false)"
[ "$ff" -ge 3 ] && [ "$pf" = 0 ] && [ "$kf" -ge 1 ] && [ "$kf" -le 2 ] && [ "$kr" = 1 ] \
  && ok "with no for, the flapping condition produced $ff firing and $fr resolved notifications; for: 10s never fired (the condition never held for 10 s); keep_firing_for: 30s kept one alert firing throughout and resolved once ($kf firing notifications: the alert outlived the 1 m repeat_interval)" \
  || bad "flapping: Flappy $ff/$fr FlappyFor $pf/$pr FlappyKeep $kf/$kr"

section "6. Dead man's switch: Prometheus stops"
tw=$(date +%s); sleep 30
read wn _ <<< "$(ncount /deadman Watchdog firing $tw)"
echo "  Watchdog notifications in 30 s while Prometheus runs: $wn (repeat_interval 10s on that route)"
ts6=$(date +%s); docker stop -t 5 g10-prom >/dev/null; echo "  Prometheus stopped"
for i in $(seq 1 40); do sleep 10; read rn _ <<< "$(ncount /deadman Watchdog resolved $ts6)"; [ "$rn" -ge 1 ] && break; done
fetchnotes; lastf=$("$PY" - "$(winpath "$NOTES")" $ts6 <<'EOF' | tr -d '\015'
import json, sys
since = float(sys.argv[2])
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
f = [r["t"] - since for r in rows if r["t"] >= since and r["path"] == "/deadman" and any(a["status"] == "firing" for a in r["alerts"])]
rv = [r["t"] - since for r in rows if r["t"] >= since and r["path"] == "/deadman" and any(a["status"] == "resolved" for a in r["alerts"])]
print("%d %.0f %s" % (len(f), max(f) if f else -1, ("%.0f" % min(rv)) if rv else "none"))
EOF
)
read nf lastt rest <<< "$lastf"
echo "  after the stop: $nf more firing Watchdog notifications, the last $lastt s after; the resolved notification $rest s after"
[ "$nf" -ge 3 ] && [ "$rest" != none ] && [ "${rest:-0}" -ge 60 ] \
  && ok "Alertmanager kept the Watchdog alive for $rest s after Prometheus stopped (until the alert's end time ran out), sending firing notifications all along: a dead man's switch must alert on missing notifications at its receiver, with that delay in mind" \
  || bad "dead man's switch: $lastf"

section "7. Measuring the load: a report per alert from the notification log"
sleep 10; fetchnotes
"$PY" - "$(winpath "$NOTES")" > "$OUT/load.txt" <<'EOF'
import collections, json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
st = collections.defaultdict(lambda: {"n": 0, "ep": set(), "dur": {}})
for r in rows:
    for name in {a["name"] for a in r["alerts"]}:
        st[(r["path"], name)]["n"] += 1
    for a in r["alerts"]:
        k = (r["path"], a["name"]); ep = (json.dumps(a["labels"], sort_keys=True), a["startsAt"])
        st[k]["ep"].add(ep)
        if a["status"] == "resolved" and a.get("dur") is not None:
            st[k]["dur"][ep] = a["dur"]
print("total", len(rows))
for (p, name), v in sorted(st.items()):
    d = sorted(v["dur"].values())
    med = d[len(d) // 2] if d else -1
    print("row %s %s %d %d %d %d %.0f" % (p, name, v["n"], len(v["ep"]), len(d), sum(1 for x in d if x < 60), med))
EOF
tr -d '\015' < "$OUT/load.txt" > "$OUT/load2.txt"
echo "  receiver   alert            notifications  episodes  resolved  resolved<60s  median s"
grep '^row ' "$OUT/load2.txt" | while read _ p n c e r sh m; do printf '  %-10s %-16s %13s %9s %9s %13s %9s\n' "$p" "$n" "$c" "$e" "$r" "$sh" "$m"; done
total=$(grep '^total ' "$OUT/load2.txt" | cut -d' ' -f2)
amn=$(px get "http://localhost:$AP/metrics" | awk '/^alertmanager_notifications_total\{/ && /integration="webhook"/ {s+=$NF} END {print s+0}')
amf=$(px get "http://localhost:$AP/metrics" | awk '/^alertmanager_notifications_failed_total\{/ && /integration="webhook"/ {s+=$NF} END {print s+0}')
echo "  notifications recorded by the receiver: $total; Alertmanager's alertmanager_notifications_total{integration=\"webhook\"}: $amn (failed: $amf)"
read _ _ _ fc fe fr fs _ <<< "$(grep '^row /flap Flappy ' "$OUT/load2.txt")"
[ "$total" = "$amn" ] && [ "$amf" = 0 ] && [ "${fe:-0}" -ge 3 ] && [ "$fs" = "$fr" ] \
  && ok "the receiver's $total notifications match Alertmanager's counter; the report singles out Flappy: $fe episodes, all $fs resolved in under a minute (a page nobody could act on)" \
  || bad "load report: receiver $total, Alertmanager $amn failed $amf, Flappy episodes $fe resolved $fr short $fs"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
