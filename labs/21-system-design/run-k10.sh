#!/usr/bin/env bash
# K10 lab: Alertmanager high availability, measured. One Prometheus fires an alert that never stops (repeat every
# 10 s) at three setups of two Alertmanagers each (k10/prometheus.yml), and a webhook receiver counts notifications:
#   a. clustered, Prometheus sends to both (as the Alertmanager README says)
#   b. clustering off, Prometheus sends to both
#   c. clustered, Prometheus sends to only one (as if through a load balancer)
# 60 s with all members up, then one member of a and of c is stopped, then 60 s more.
# Needs Docker, bash and Python 3. Images: prom/prometheus:v3.16.0, prom/alertmanager:v0.35.0, nicolaka/netshoot:v0.9.
# A bridge network k10-net (not --internal: Alertmanager's clustering needs a default route to pick its advertise
# address); no host ports. Everything is removed at the end.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; AM=prom/alertmanager:v0.35.0; NS=nicolaka/netshoot:v0.9; NET=k10-net
CONT="k10-recv k10-prom k10-am1 k10-am2 k10-am3 k10-am4 k10-am5 k10-am6"
OUT="$HERE/out/k10-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
now() { "$PYH" -c 'import time; print(time.time())'; }
cleanup() { docker rm -f $CONT >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; true; }
am() {   # NAME CONFIG [extra flags]
  local n=$1 c=$2; shift 2
  docker run -d --name $n --network $NET -v "$(winpath "$HERE/k10/$c"):/etc/am.yml:ro" $AM --config.file=/etc/am.yml "$@" >/dev/null
}
peers() { docker exec k10-recv curl -s -m 2 "http://$1:9093/api/v2/status" | tr -d '\r' | "$PYH" -c 'import json,sys; d=json.load(sys.stdin); c=d.get("cluster",{}); print(c.get("status"), len(c.get("peers") or []))' 2>/dev/null; }

section "0. Prometheus, three Alertmanager pairs, a webhook receiver"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
trap cleanup EXIT
for img in $PROM $AM $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker network create $NET >/dev/null
docker run -d --name k10-recv --network $NET -v "$(winpath "$HERE/k10"):/k10:ro" $NS python3 /k10/receiver.py 8080 /tmp/notifications.log >/dev/null
am k10-am1 am-a.yml --cluster.listen-address=0.0.0.0:9094
am k10-am2 am-a.yml --cluster.listen-address=0.0.0.0:9094 --cluster.peer=k10-am1:9094
am k10-am3 am-b.yml --cluster.listen-address=
am k10-am4 am-b.yml --cluster.listen-address=
am k10-am5 am-c.yml --cluster.listen-address=0.0.0.0:9094
am k10-am6 am-c.yml --cluster.listen-address=0.0.0.0:9094 --cluster.peer=k10-am5:9094
docker run -d --name k10-prom --network $NET -v "$(winpath "$HERE/k10/prometheus.yml"):/etc/prometheus/prometheus.yml:ro" \
  -v "$(winpath "$HERE/k10/rules.yml"):/etc/prometheus/rules.yml:ro" $PROM --config.file=/etc/prometheus/prometheus.yml >/dev/null
for i in $(seq 1 60); do [ "$(peers k10-am1)" = "ready 2" ] && [ "$(peers k10-am5)" = "ready 2" ] && break; sleep 1; done
echo "  $(docker exec k10-am1 alertmanager --version 2>&1 | head -1 | tr -d '\r')"
echo "  cluster status (status, peers): am1 $(peers k10-am1), am2 $(peers k10-am2), am3 $(peers k10-am3), am5 $(peers k10-am5), am6 $(peers k10-am6)"
declare -A NAME
for c in k10-am1 k10-am2 k10-am3 k10-am4 k10-am5 k10-am6; do NAME[$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $c)]=${c#k10-}; done
echo "${!NAME[@]}" > "$OUT/ips.txt"; for k in "${!NAME[@]}"; do echo "$k ${NAME[$k]}" >> "$OUT/ipmap.txt"; done
sleep 30                                             # first notifications and steady repeats

section "1. 60 s with every Alertmanager up, then 60 s with am1 and am5 stopped"
t0=$(now); sleep 60; t1=$(now)
docker stop -t 1 k10-am1 k10-am5 >/dev/null
sleep 60; t2=$(now)
docker exec k10-recv cat /tmp/notifications.log | tr -d '\r' > "$OUT/notifications.log"
"$PYH" - "$(winpath "$OUT/notifications.log")" "$(winpath "$OUT/ipmap.txt")" "$t0" "$t1" "$t2" > "$OUT/summary.json" <<'PY'
import json, sys
logf, mapf, t0, t1, t2 = sys.argv[1], sys.argv[2], *map(float, sys.argv[3:6])
names = dict(l.split() for l in open(mapf) if l.strip())
rows = [json.loads(l) for l in open(logf) if l.strip()]
out = {}
for setup in "abc":
    for label, lo, hi in (("all_up", t0, t1), ("one_stopped", t1, t2)):
        xs = [r for r in rows if r["path"] == "/" + setup and lo <= r["t"] < hi and r["status"] == "firing"]
        by = {}
        for r in xs:
            n = names.get(r["from"], r["from"]); by[n] = by.get(n, 0) + 1
        out["%s_%s" % (setup, label)] = {"notifications": len(xs), "by_sender": by}
print(json.dumps(out))
PY
S=$(cat "$OUT/summary.json")
"$PYH" - "$S" <<'PY'
import json, sys
d = json.loads(sys.argv[1])
for setup, desc in (("a", "a. clustered, both listed       "), ("b", "b. not clustered, both listed   "), ("c", "c. clustered, one listed (LB)  ")):
    print("  %s all up: %2d notifications %s | am1/am5 stopped: %2d %s" % (desc, d[setup + "_all_up"]["notifications"], d[setup + "_all_up"]["by_sender"],
          d[setup + "_one_stopped"]["notifications"], d[setup + "_one_stopped"]["by_sender"]))
PY
"$PYH" - "$S" > "$OUT/verdict.json" <<'PY'
import json, sys
d = json.loads(sys.argv[1]); n = lambda k: d[k]["notifications"]
print(json.dumps({
  "a deduplicated (4-8 in 60 s at a 10 s repeat)": 4 <= n("a_all_up") <= 8,
  "a kept notifying after losing a member": 4 <= n("a_one_stopped") <= 8,
  "b sent duplicates (about twice a)": n("b_all_up") >= 1.7 * n("a_all_up"),
  "c notified while its listed member was up": 4 <= n("c_all_up") <= 8,
  "c went silent when its listed member stopped": n("c_one_stopped") == 0,
}))
PY
V=$(cat "$OUT/verdict.json"); echo "  checks: $V"
[ "$(echo "$V" | "$PYH" -c 'import json,sys; print(all(json.load(sys.stdin).values()))' | tr -d '\r')" = True ] \
  && ok "a clustered pair that Prometheus sends to in full sent each repeat once and carried on after losing a member; without clustering every notification came twice; with Prometheus sending to one member only, stopping it silenced the alert although its clustered peer was running" \
  || bad "alertmanager HA: $S"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
