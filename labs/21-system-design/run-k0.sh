#!/usr/bin/env bash
# K0 lab: the estimation helper (estimate.py) checked against arithmetic that others published, so that later Part K
# chapters can use it with some trust. Everything here is computed; nothing is measured.
#   1. Google's SRE workbook, chapter 12 (NALSD): query-log volume, disks for its IOPS, machines to hold it in RAM.
#   2. The handbook's own worked example in A18: rate from daily users, cores, servers, a zone loss, Little's law.
#   3. D10's static-stability sizing: a load of 4 instances across 3 AZs.
# Needs bash and Python 3. No Docker.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d, "round": round}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
[ -n "$PYH" ] || { echo "  FAIL: needs Python 3 (python3, python or the repository .venv)"; exit 1; }
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
est() { "$PYH" "$(winpath "$HERE/estimate.py")" "$@" | tr -d '\r'; }

section "1. NALSD (Google SRE workbook, chapter 12): 500,000 queries a second, 2 KB log entries"
s=$(est storage 5e5 2000); d=$(est devices 5e5 200); m=$(est devices 100e12 64e9)
echo "  query log a day: $(echo "$s" | js 'round(d["tb_per_day"], 2)') TB      (published: 86.4 TB/day)"
echo "  disks at 200 IOPS each, one write per entry: $(echo "$d" | js 'd["devices"]')      (published: 2,500 disks)"
echo "  machines of 64 GB to hold 100 TB in RAM: $(echo "$m" | js 'd["devices"]') ($(echo "$m" | js 'round(d["exact"], 1)') exactly)      (published: 1,563 machines)"
[ "$(echo "$s" | js 'round(d["tb_per_day"], 2)')" = 86.4 ] && [ "$(echo "$d" | js 'd["devices"]')" = 2500 ] && [ "$(echo "$m" | js 'd["devices"]')" = 1563 ] \
  && ok "the helper reproduces the three published NALSD figures (86.4 TB a day, 2,500 disks, 1,563 machines)" \
  || bad "NALSD figures: $s $d $m"

section "2. A18's worked example: 10 million daily users, 20 requests each, 50 ms of CPU, 8-core servers"
r=$(est rate 2e8 3); v=$(est servers 7000 0.05 8 0.6 3); f=$(est inflight 7000 0.1)
echo "  average $(echo "$r" | js 'round(d["average_per_s"])') a second, peak at 3x $(echo "$r" | js 'round(d["peak_per_s"])')      (A18: about 2,300 and about 7,000)"
echo "  at 7,000 a second: $(echo "$v" | js 'round(d["cores_busy"])') cores busy, $(echo "$v" | js 'round(d["cores_at_target"])') at 60%, $(echo "$v" | js 'd["servers"]') servers; to lose one of 3 zones: $(echo "$v" | js 'd["servers_to_lose_one_az"]') ($(echo "$v" | js 'd["per_az"]') per zone)      (A18: 350, about 580, about 73, about 110)"
echo "  in flight at 0.1 s: $(echo "$f" | js 'round(d["in_flight"])')      (A18: 700)"
[ "$(echo "$r" | js 'round(d["average_per_s"], -2)')" = 2300.0 ] && [ "$(echo "$v" | js 'round(d["cores_busy"])')" = 350 ] && [ "$(echo "$v" | js 'd["servers"]')" = 73 ] \
   && [ "$(echo "$v" | js '108 <= d["servers_to_lose_one_az"] <= 111')" = True ] && [ "$(echo "$f" | js 'round(d["in_flight"])')" = 700 ] \
  && ok "the helper reproduces A18's steps (2,300 a second, 350 cores, 73 servers, about 110 to lose a zone, 700 in flight); per-zone rounding gives $(echo "$v" | js 'd["servers_to_lose_one_az"]')" \
  || bad "A18 figures: $r $v $f"

section "3. D10: a load needing 4 instances across 3 AZs, sized to lose one"
z=$(est servers 4 1 1 1.0 3)
echo "  $(echo "$z" | js 'd["per_az"]') per AZ, $(echo "$z" | js 'd["servers_to_lose_one_az"]') in all      (D10: 2 per AZ, 6)"
[ "$(echo "$z" | js 'd["servers_to_lose_one_az"]')" = 6 ] && ok "the helper's zone-loss sizing matches D10's (6 instances)" || bad "D10 sizing: $z"

echo; echo "$pass passed, $fail failed"
[ $fail -eq 0 ]
