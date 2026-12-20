#!/usr/bin/env bash
# G6 lab: Grafana dashboards as code against Prometheus. A generator (grafana/gen_dash.py) writes RED
# dashboards as JSON; Grafana provisions them and a Prometheus data source from files. Sections: provisioned
# dashboards, folders from the file tree, and saving a provisioned dashboard through the API; how quickly
# file changes reach Grafana when it polls, when it watches a bind mount, and when it watches the container's
# own filesystem, and what deleting a file does; the Prometheus queries one dashboard load causes (from the
# Prometheus query log) and that Grafana does not cache them; how Grafana resolves $__interval and
# $__rate_interval; dashboard counts and versions, the raw material of sprawl; the app-platform dashboard API.
# Needs Docker and Python 3. Ports are published on 127.0.0.1 only. Removes what it creates (KEEP=1 keeps
# Prometheus on :9098 and Grafana on :13001;
# the admin password is in the work folder, grafana-admin.txt). The work folder is always kept.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
PROM=prom/prometheus:v3.16.0; GRAF=grafana/grafana:13.3.1; NET=g6-net; PP=9098; GP=13001; SI=5
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"
if [ ! -x "$PY" ]; then for c in python3 python; do "$c" -c 'import sys' >/dev/null 2>&1 && { PY=$c; break; }; done; fi
OUT="$HERE/out/g6-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT/prom" "$OUT/prov/datasources" "$OUT/prov/dashboards" "$OUT/dash/poll/team-sre" "$OUT/dash/poll/team-app" "$OUT/dash/watch" "$OUT/local"
LOCK="$HERE/out/g6.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PQ="$(winpath "$HERE/promq.py")"; GQ="$(winpath "$HERE/grafq.py")"; GEN="$(winpath "$HERE/grafana/gen_dash.py")"
pq() { "$PY" "$PQ" "$PP" "$@" | tr -d '\015'; }
gq() { "$PY" "$GQ" "$GP" "$@" | tr -d '\015'; }
js() { "$PY" -c "import json,sys; d=json.loads(sys.stdin.read().split(' ',1)[1]); print($1)" | tr -d '\015'; }
qlog() { docker exec g6-prom sh -c 'wc -l < /prometheus/query.log' | tr -d ' \015'; }
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  [ "${KEEP:-0}" != 1 ] && { docker rm -fv g6-prom g6-graf >/dev/null 2>&1; docker network rm $NET >/dev/null 2>&1; }
  rm -f "$LOCK"; true
}

section "0. Setup: Prometheus $PROM scraping itself and Grafana; Grafana $GRAF provisioned from files"
if [ -f "$LOCK" ] && kill -0 "$(cat "$LOCK")" 2>/dev/null; then bad "another run-g6.sh (pid $(cat "$LOCK")) is running"; exit 1; fi
for c in g6-prom g6-graf; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; remove it and run again"; exit 1; }
echo $$ > "$LOCK"; trap cleanup EXIT
docker pull -q $PROM >/dev/null && docker pull -q $GRAF >/dev/null || { bad "cannot pull images"; exit 1; }
export GRAF_PASS="$("$PY" -c 'import secrets; print(secrets.token_urlsafe(18))' | tr -d '\015')"
echo "$GRAF_PASS" > "$OUT/grafana-admin.txt"   # a generated test password for this local lab only
cat > "$OUT/prom/prometheus.yml" <<EOF
global:
  scrape_interval: ${SI}s
  query_log_file: /prometheus/query.log
scrape_configs:
  - job_name: prometheus
    static_configs: [{targets: ["localhost:9090"]}]
  - job_name: grafana
    static_configs: [{targets: ["g6-graf:3000"]}]
EOF
cat > "$OUT/prov/datasources/prom.yml" <<EOF
apiVersion: 1
datasources:
  - name: Prometheus
    type: prometheus
    uid: prom
    url: http://g6-prom:9090
    access: proxy
    isDefault: true
    jsonData: {timeInterval: "${SI}s", httpMethod: POST}
EOF
cat > "$OUT/prov/dashboards/providers.yml" <<'EOF'
apiVersion: 1
providers:
  - name: poll                      # more than 10 s: Grafana polls the path
    type: file
    updateIntervalSeconds: 15
    allowUiUpdates: false
    disableDeletion: false
    options: {path: /dash/poll, foldersFromFilesStructure: true}
  - name: watch-bind                # 10 s or less: Grafana relies on filesystem events (a bind mount here)
    type: file
    folder: Watched bind mount
    updateIntervalSeconds: 5
    options: {path: /dash/watch}
  - name: watch-local               # the same, on the container's own filesystem
    type: file
    folder: Watched container fs
    updateIntervalSeconds: 5
    options: {path: /var/lib/grafana/dash-local}
EOF
gen() { "$PY" "$GEN" "$(winpath "$1")" "$2" "$3" ${4:-} | tr -d '\015' | sed 's/^/  generated /'; }
gen "$OUT/dash/poll/team-sre/red-prometheus.json" red-sre "RED: Prometheus API (SRE)" "red generated sre"
gen "$OUT/dash/poll/team-app/red-prometheus.json" red-app "RED: Prometheus API (app team copy)" "red generated app"
gen "$OUT/dash/watch/red-watch.json" red-watch "RED: watched bind mount"
gen "$OUT/local/red-local.json" red-local "RED: watched container fs"
docker network create $NET >/dev/null
docker run -d --name g6-prom --network $NET -p 127.0.0.1:$PP:9090 -v "$(winpath "$OUT/prom"):/cfg:ro" $PROM --config.file=/cfg/prometheus.yml >/dev/null
printf 'GF_SECURITY_ADMIN_PASSWORD=%s\n' "$GRAF_PASS" > "$OUT/grafana.env"
docker create --name g6-graf --network $NET -p 127.0.0.1:$GP:3000 --env-file "$(winpath "$OUT/grafana.env")" -e GF_ANALYTICS_REPORTING_ENABLED=false \
  -e GF_ANALYTICS_CHECK_FOR_UPDATES=false -e GF_NEWS_NEWS_FEED_ENABLED=false \
  -v "$(winpath "$OUT/prov"):/etc/grafana/provisioning:ro" -v "$(winpath "$OUT/dash"):/dash" $GRAF >/dev/null
docker cp "$(winpath "$OUT/local")/." g6-graf:/var/lib/grafana/dash-local >/dev/null
docker start g6-graf >/dev/null
pq ready 60 >/dev/null
t0=$(date +%s); until [ "$(gq get /api/health | head -1 | cut -d' ' -f1)" = 200 ]; do sleep 1; [ $(( $(date +%s) - t0 )) -gt 120 ] && break; done
echo "  Grafana healthy after $(( $(date +%s) - t0 )) s: $(gq get /api/health | js 'd["version"]')"

section "1. Dashboards and folders from files; saving a provisioned dashboard"
for i in $(seq 1 60); do n=$(gq get '/api/search?type=dash-db' | js 'len(d)'); [ "$n" = 4 ] && break; sleep 1; done
echo "  dashboards found by /api/search: $n"
gq get '/api/search?type=dash-db' | js '"\n".join("    %-42s folder: %s" % (x["title"], x.get("folderTitle", "General")) for x in d)'
prov=$(gq get /api/dashboards/uid/red-sre | js 'd["meta"].get("provisioned")'); pext=$(gq get /api/dashboards/uid/red-sre | js 'd["meta"].get("provisionedExternalId")')
echo "  red-sre: meta.provisioned=$prov, provisionedExternalId=$pext"
body=$(gq get /api/dashboards/uid/red-sre | js 'json.dumps({"dashboard": dict(d["dashboard"], title="Edited through the API"), "overwrite": True})')
sv=$(gq post /api/dashboards/db "$body"); echo "  saving it through POST /api/dashboards/db: HTTP ${sv%% *}: ${sv#* }" | cut -c1-200
title_after=$(gq get /api/dashboards/uid/red-sre | js 'd["dashboard"]["title"]')
fold=$(gq get '/api/folders' | js '",".join(sorted(x["title"] for x in d))')
echo "  title after the attempt: $title_after; folders: $fold"
[ "$n" = 4 ] && [ "$prov" = True ] && [ "${sv%% *}" != 200 ] && [ "$title_after" = "RED: Prometheus API (SRE)" ] && echo "$fold" | grep -q team-app && echo "$fold" | grep -q team-sre \
  && ok "four generated dashboards were provisioned, folders team-sre and team-app came from the directory tree, and saving a provisioned dashboard through the API was refused" \
  || bad "provisioning: n=$n prov=$prov save=${sv%% *} title=$title_after folders=$fold"

section "2. How file changes reach Grafana: polling, watching a bind mount, watching the container's filesystem"
sed -i 's/"title": "RED: Prometheus API (SRE)"/"title": "RED SRE v2"/' "$OUT/dash/poll/team-sre/red-prometheus.json"
sed -i 's/"title": "RED: watched bind mount"/"title": "RED watch v2"/' "$OUT/dash/watch/red-watch.json"
docker exec -u 0 g6-graf sed -i 's/"title": "RED: watched container fs"/"title": "RED local v2"/' /var/lib/grafana/dash-local/red-local.json
wb=$(gq wait red-watch "RED watch v2" 60)
tp=$(gq wait red-sre "RED SRE v2" 30); wl=$(gq wait red-local "RED local v2" 10)
echo "  polling provider (updateIntervalSeconds 15), file edited on the host: $( [ "$tp" = TIMEOUT ] && echo 'not seen' || echo "seen by the end of the wait" )"
echo "  watching provider (5 s), file edited on the host through the bind mount: $( [ "$wb" = TIMEOUT ] && echo 'not seen in 60 s' || echo "seen after $wb s" )"
echo "  watching provider (5 s), file edited inside the container: $( [ "$wl" = TIMEOUT ] && echo 'not seen' || echo "seen (checked after the 60 s wait)" )"
rl=""
if [ "$wb" = TIMEOUT ]; then
  rr=$(gq post /api/admin/provisioning/dashboards/reload '{}'); rl=$(gq wait red-watch "RED watch v2" 30)
  echo "  then POST /api/admin/provisioning/dashboards/reload (HTTP ${rr%% *}): the bind-mount edit appeared after $rl s"
fi
wlog=$(docker logs g6-graf 2>&1 | grep -c 'error watching folder')
echo "  Grafana log lines 'error watching folder' (a failed watcher would fall back to polling every 30 s): $wlog"
# timed separately, one at a time
sed -i 's/"title": "RED SRE v2"/"title": "RED SRE v3"/' "$OUT/dash/poll/team-sre/red-prometheus.json"; tp3=$(gq wait red-sre "RED SRE v3" 60)
docker exec -u 0 g6-graf sed -i 's/"title": "RED local v2"/"title": "RED local v3"/' /var/lib/grafana/dash-local/red-local.json; wl3=$(gq wait red-local "RED local v3" 60)
echo "  timed one at a time: polling provider $tp3 s; container-fs watch $wl3 s"
rm -f "$OUT/dash/poll/team-app/red-prometheus.json"; del=$(gq wait red-app __GONE__ 60)
echo "  file of red-app deleted (disableDeletion: false): dashboard gone after $del s"
echo "$tp3 $wb $wl3 $del $rl $wlog" > "$OUT/watch.txt"
[ "$tp3" != TIMEOUT ] && [ "$wl3" != TIMEOUT ] && [ "$del" != TIMEOUT ] && { [ "$wb" != TIMEOUT ] || [ "$rl" != TIMEOUT ]; } \
  && ok "polling picked up a host edit after $tp3 s and a deletion after $del s; watching the container's own filesystem took $wl3 s (the watcher reloads 5 s after the last event); watching through the bind mount: $( [ "$wb" = TIMEOUT ] && echo "never seen in 60 s on this Docker Desktop host, without a watcher error, until the reload API ($rl s)" || echo "$wb s" )" \
  || bad "change detection: poll=$tp3 bind=$wb local=$wl3 delete=$del"

section "3. The queries one dashboard load causes"
sleep $(( 3 * SI ))
NOW=$(date +%s); FROM=$(( NOW - 3600 ))
gpr() { gq get /metrics | awk '/^grafana_plugin_request_total\{/ && /plugin_id="prometheus"/ && /endpoint="queryData"/ {s+=$NF} END{printf "%d", s}'; }
plv() { gq get /metrics | awk '/^grafana_plugin_request_total\{/ && /plugin_id="prometheus"/ && /endpoint="callResource"/ {s+=$NF} END{printf "%d", s}'; }
lab() { pq v 'sum(prometheus_http_requests_total{job="prometheus",handler=~"/api/v1/label.*|/api/v1/series"})' | cut -d. -f1; }
g0=$(gpr); v0=$(plv); lb0=$(lab)
l0=$(qlog); r=$(gq load "$(winpath "$OUT/dash/poll/team-sre/red-prometheus.json")" $FROM $NOW 5000); l1=$(qlog)
g1=$(gpr); v1=$(plv)
read np nt secs errs <<< "$r"
echo "  one load of the RED dashboard (last hour, $np panels, $nt queries, $errs failed requests): $(( l1 - l0 )) query log entries in Prometheus, $secs s"
echo "  Grafana's own counter grafana_plugin_request_total{plugin_id=\"prometheus\"}: queryData +$(( g1 - g0 )) (one per panel request), callResource +$(( v1 - v0 )) (the variable's label-values request)"
r2=$(gq load "$(winpath "$OUT/dash/poll/team-sre/red-prometheus.json")" $FROM $NOW 5000); l2=$(qlog)
echo "  the same load again, identical from and to (the best case for any cache): $(( l2 - l1 )) more entries"
sleep $(( 2 * SI )); lb1=$(lab)
echo "  label and series API requests seen by Prometheus over both loads (not in the query log): $(( lb1 - lb0 ))"
docker exec g6-prom sh -c "tail -n $(( l2 - l0 )) /prometheus/query.log" > "$OUT/qlog-load.txt"
"$PY" - "$(winpath "$OUT/qlog-load.txt")" <<'EOF' | tr -d '\015'
import json, sys
rows = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
t = [r["stats"]["timings"]["execTotalTime"] for r in rows]
s = [r["stats"]["samples"]["totalQueryableSamples"] for r in rows]
print("  per query: execution %.1f to %.1f ms, %d to %d samples queried; step %s" % (min(t) * 1e3, max(t) * 1e3, min(s), max(s), sorted(set(r["params"]["step"] for r in rows))))
EOF
echo "  computed: viewers x queries x refreshes; 10 viewers on this dashboard with a 30 s refresh = $(( 10 * nt * 120 )) Prometheus queries an hour; with 5 s refresh $(( 10 * nt * 720 ))"
[ $(( l1 - l0 )) = "$nt" ] && [ $(( l2 - l1 )) = "$nt" ] && [ "$errs" = 0 ] && [ $(( g1 - g0 )) = "$np" ] && [ $(( lb1 - lb0 )) -ge 2 ] \
  && ok "each load sent one Prometheus range query per panel target ($nt) from $np panel requests, plus the variable's label request; the identical second load sent all $nt again: the OSS backend forwarded every request" \
  || bad "query load: $(( l1 - l0 )) / $(( l2 - l1 )) for $nt targets, errors $errs, plugin +$(( g1 - g0 )), labels +$(( lb1 - lb0 ))"

section "4. \$__interval and \$__rate_interval as Grafana resolves them (data source scrape interval ${SI} s)"
echo "  rows 1 to 4: the intervalMs a 1,000-point panel sends from the browser (range / 1,000, rounded, then never below the"
echo "  data source's scrape interval, 5 s); row 5: an API caller passing a raw 300 ms (as a panel Min interval below the scrape"
echo "  interval would); row 6: the same with a per-query Min step of 5s; row 7: an unrounded intervalMs, as a script might"
E='sum(rate(prometheus_http_requests_total{job="prometheus"}[$__interval]))'; F='sum(rate(prometheus_http_requests_total{job="prometheus"}[$__rate_interval]))'
: > "$OUT/intervals.txt"
for spec in "300 5000 -" "3600 5000 -" "86400 60000 -" "604800 600000 -" "300 300 -" "300 300 5s" "86400 86400 -"; do
  read range ims ivl <<< "$spec"; [ "$ivl" = - ] && ivl=""
  a=$(gq dsquery $(( NOW - range )) $NOW $ims "$E" $ivl); b=$(gq dsquery $(( NOW - range )) $NOW $ims "$F" $ivl)
  ra=$(echo "$a" | grep -o 'total{job="prometheus"}\[[^]]*\]' | sed 's/.*\[//; s/\]//'); rb=$(echo "$b" | grep -o 'total{job="prometheus"}\[[^]]*\]' | sed 's/.*\[//; s/\]//')
  st=$(echo "$a" | grep -o 'Step: [^ |;]*' | cut -d' ' -f2); pa=$(echo "$a" | grep -o 'points [0-9]*' | cut -d' ' -f2); pb=$(echo "$b" | grep -o 'points [0-9]*' | cut -d' ' -f2)
  eb=$(echo "$b" | grep -o 'error .*' | cut -c1-110)
  printf '  range %-7s intervalMs %-7s query min step %-3s -> step %-6s $__interval [%s] (%s points)  $__rate_interval [%s] (%s points) %s\n' \
    "${range}s" "$ims" "${ivl:--}" "$st" "$ra" "$pa" "$rb" "$pb" "$eb"
  echo "$range $ims ${ivl:--} $st $ra $pa $rb $pb ${eb:+ERR}" >> "$OUT/intervals.txt"
done
echo "  (points on the 24-hour and 7-day rows reflect the few minutes of data this Prometheus has)"
read -r _ _ _ st1 ra1 pa1 rb1 pb1 _ <<< "$(sed -n 1p "$OUT/intervals.txt")"
read -r _ _ _ st5 ra5 pa5 rb5 pb5 _ <<< "$(sed -n 5p "$OUT/intervals.txt")"
read -r _ _ _ st3 ra3 pa3 rb3 pb3 _ <<< "$(sed -n 3p "$OUT/intervals.txt")"
last=$(sed -n 7p "$OUT/intervals.txt")
[ "$ra1" = 5s ] && [ "$pa1" = 0 ] && [ "$rb1" = 20s ] && [ "${pb1:-0}" -gt 0 ] && [ "$ra5" = 200ms ] && [ "$pa5" = 0 ] && [ "$rb3" = 1m5s ] && echo "$last" | grep -q ERR \
  && ok "for a 5-minute panel as the browser sends it, \$__interval resolved to 5s, one sample per left-open window, and rate() returned no points; \$__rate_interval resolved to 20s (4 x scrape interval) and returned data, and to 1m5s (step + scrape interval) on 24 hours; a raw 300 ms gave [200ms]; an unrounded intervalMs produced a range Prometheus rejected" \
  || bad "intervals: $(tr '\n' ';' < "$OUT/intervals.txt")"

section "5. Dashboard counts and versions: the raw material of sprawl"
sleep $(( 2 * SI ))
c0=$(pq v 'grafana_stat_totals_dashboard'); n0=$(gq get '/api/search?type=dash-db' | js 'len(d)')
echo "  grafana_stat_totals_dashboard (scraped from Grafana): $c0, while /api/search lists $n0 (one was deleted in section 2)"
for i in 1 2 3; do
  body=$("$PY" -c "import json; d=json.load(open(r'$(winpath "$OUT/dash/poll/team-sre/red-prometheus.json")')); d.update(uid='copy-$i', title='RED copy $i (ad hoc)', editable=True); print(json.dumps({'dashboard': d, 'overwrite': True}))" | tr -d '\015')
  gq post /api/dashboards/db "$body" >/dev/null
done
for v in 2 3; do
  body=$(gq get /api/dashboards/uid/copy-1 | js 'json.dumps({"dashboard": dict(d["dashboard"], title="RED copy 1 (ad hoc) edit '$v'"), "overwrite": True})'); gq post /api/dashboards/db "$body" >/dev/null
done
nver=$(gq get /api/dashboards/uid/copy-1/versions | js 'len(d.get("versions", d)) if isinstance(d, dict) else len(d)')
vlast=$(gq get /api/dashboards/uid/copy-1 | js 'd["meta"]["version"]')
t5=$(date +%s); c1=$c0; while [ $(( $(date +%s) - t5 )) -lt 60 ]; do c1=$(pq v 'grafana_stat_totals_dashboard'); awk -v a="$c0" -v b="$c1" 'BEGIN{exit !(b > a)}' && break; sleep 5; done
cw=$(( $(date +%s) - t5 ))
ntag=$(gq get '/api/search?tag=generated' | js 'len(d)'); nall=$(gq get '/api/search?type=dash-db' | js 'len(d)')
echo "  after three ad-hoc copies through the API: /api/search finds $nall dashboards, $ntag tagged generated; grafana_stat_totals_dashboard $c1 (after ${cw} s of waiting for it to change)"
echo "  copy-1 saved three times: meta.version $vlast; versions API returned $nver entries"
[ "$nall" = 6 ] && [ "$vlast" = 3 ] && [ "$c1" = "$c0" ] && [ "$c0" != "$n0" ] \
  && ok "three copies posted through the API brought /api/search to $nall dashboards (copies of the JSON keep its tags: $ntag tagged generated); every save kept a version ($vlast for three saves); grafana_stat_totals_dashboard stayed $c0 while the real count went $n0 to $nall, so it is not a live count" \
  || bad "sprawl: c0=$c0 c1=$c1 nall=$nall ntag=$ntag version=$vlast"

section "6. The app-platform dashboard API next to the classic one"
apis=$(gq get /apis/dashboard.grafana.app/ | js '", ".join(v["version"] for v in d["versions"]) + "; preferred " + d["preferredVersion"]["version"]')
echo "  GET /apis/dashboard.grafana.app/: versions $apis"
k1=$(gq get /apis/dashboard.grafana.app/v1beta1/namespaces/default/dashboards/red-sre | js 'd["kind"] + " " + d["metadata"]["name"] + ", title " + d["spec"]["title"]')
k2=$(gq get /apis/dashboard.grafana.app/v2/namespaces/default/dashboards/red-sre | js 'd["kind"] + " " + d["apiVersion"] + ", " + str(len(d["spec"].get("elements", {}))) + " elements"')
echo "  the provisioned red-sre through v1beta1: $k1"
echo "  the same dashboard through v2 (the new schema, converted on read): $k2"
echo "$k1" | grep -q '^Dashboard red-sre' && echo "$k2" | grep -q '^Dashboard dashboard.grafana.app/v2' \
  && ok "Grafana 13.3.1 served the same provisioned dashboard through the classic API, the v1beta1 resource API and the v2 schema" \
  || bad "app-platform API: $apis / $k1 / $k2"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
