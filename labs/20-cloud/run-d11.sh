#!/usr/bin/env bash
# D11 lab: cost optimisation without an AWS account (DECISIONS.md D-016). Everything is COMPUTED from AWS's published
# prices (d11-prices.json, a snapshot built by d11_prices.py from AWS's own price files) and an ASSUMED reference
# platform (constants at the top of d11.py). Nothing runs on AWS.
#
#   run-d11.sh            checks and prints the model from the committed snapshot (seconds)
#   run-d11.sh --refresh  first downloads the sources again (about 400 MB, mostly the Savings Plans file) into
#                         out/d11-src and rebuilds the snapshot
# Needs bash and Python 3 (curl for --refresh).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
[ -n "$PYH" ] || { echo "no Python 3"; exit 1; }
js() { "$PYH" -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))' "$1" | tr -d '\r'; }

if [ "${1:-}" = "--refresh" ]; then
  section "0. Refresh the price snapshot from AWS's files"
  S=out/d11-src; mkdir -p "$S"
  get() { for i in 1 2 3 4 5; do curl -4 -sfL --compressed -o "$S/$1" "$2" && return 0; sleep 5; done; echo "download failed: $2"; exit 1; }
  get od-ohio.json "https://b0.p.awsstatic.com/pricing/2.0/meteredUnitMaps/ec2/USD/current/ec2-ondemand-without-sec-sel/US%20East%20(Ohio)/Linux/index.json"
  get sp-index.json https://pricing.us-east-1.amazonaws.com/savingsPlan/v1.0/aws/AWSComputeSavingsPlan/current/region_index.json
  SPU=$(grep -A1 '"regionCode" : "us-east-2"' "$S/sp-index.json" | grep -o '/savingsPlan[^"]*')
  get sp-us-east-2.json "https://pricing.us-east-1.amazonaws.com$SPU"
  for o in AWSDataTransfer AmazonEKS AmazonCloudWatch; do get "$o-us-east-2.json" "https://pricing.us-east-1.amazonaws.com/offers/v1.0/aws/$o/current/us-east-2/index.json"; done
  get spot-advisor.json https://spot-bid-advisor.s3.amazonaws.com/spot-advisor-data.json
  "$PYH" "$(winpath "$HERE/d11_prices.py")" "$(winpath "$HERE/$S")" > d11-prices.json && ok "snapshot rebuilt ($(wc -c < d11-prices.json) bytes)" || bad "snapshot rebuild"
fi

section "1. The price snapshot"
P=$(cat d11-prices.json)
echo "$P" | js '"\n".join("  %-14s published %s" % (k, v["published"]) for k, v in sorted(d["sources"].items()))'
[ "$(echo "$P" | js 'len(d["ec2_ondemand_hour"])')" -ge 5 ] && ok "on-demand prices for $(echo "$P" | js 'len(d["ec2_ondemand_hour"])') instance types" || bad "on-demand prices"
[ "$(echo "$P" | js 'len(d["savings_plans_hour"]["m7i.xlarge"])')" = 12 ] && ok "12 Savings Plan rates for m7i.xlarge (2 plan types x 2 terms x 3 payment options)" || bad "Savings Plan rates"

section "2. The bill and the optimisations (computed)"
"$PYH" "$(winpath "$HERE/d11.py")" report "$(winpath "$HERE/d11-prices.json")" | tr -d '\r' | tee out/d11-report.txt
R=$("$PYH" "$(winpath "$HERE/d11.py")" json "$(winpath "$HERE/d11-prices.json")" | tr -d '\r')

section "3. Checks"
[ "$(echo "$R" | js 'all(s["saved"] > 0 for s in d["steps"])')" = True ] && ok "every optimisation step lowers the bill" || bad "a step did not save"
[ "$(echo "$R" | js 'round(d["total_after"] / d["total_before"], 2) < 0.7')" = True ] && ok "total falls by more than 30% under these assumptions" || bad "total"
[ "$(echo "$R" | js 'min(d["commitments"], key=lambda k: d["commitments"][k]["rate"])')" = "EC2InstanceSavingsPlans 3y All Upfront" ] \
  && ok "cheapest commitment: EC2 Instance Savings Plan, 3 years, all upfront (least flexible)" || bad "commitment ordering"
[ "$(echo "$R" | js 'all(abs(v["discount_pct"] + v["breakeven_use_pct"] - 100) < 1e-9 for v in d["commitments"].values())')" = True ] \
  && ok "break-even usage = plan rate / on-demand rate for every plan" || bad "break-even"
[ "$(echo "$R" | js 'sum(1 for v in d["spot_pool"].values() if v["interruption"] == "<5%")')" -ge 2 ] \
  && ok "Spot pool has at least two types in the lowest interruption band" || bad "Spot pool"
[ "$(echo "$R" | js 'd["spot_all"]["m7i.large"]["interruption"]')" = ">20%" ] \
  && ok "the most obvious type (m7i.large) is in the highest interruption band: savings alone are not the choice" || bad "Spot advisor band"
[ "$(echo "$R" | js 'max(d["steps"], key=lambda s: s["saved"])["name"]')" != "Compute Savings Plan, 1 year, no upfront" ] \
  && ok "the commitment was not the biggest saving; it was: $(echo "$R" | js 'max(d["steps"], key=lambda s: s["saved"])["name"]')" || bad "largest step"

section "Summary"
echo "  $pass passed, $fail failed"
[ "$fail" = 0 ]
