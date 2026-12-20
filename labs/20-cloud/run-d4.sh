#!/usr/bin/env bash
# D4 lab: a multi-account organization without an AWS account (DECISIONS.md D-016). What can be computed or measured:
#   1. An organization planned with the AWS provider (hashicorp/aws 6.74.0) and dummy credentials, in the layout of
#      AWS's multi-account whitepaper: OUs, core and team accounts, SCPs and an RCP, delegated administrators, an
#      organization trail, Identity Center permission sets and assignments; counted from `terraform show -json`.
#   2. Account vending: what each extra team adds (plans with 2 and 5 teams), and a duplicate account email, which plan
#      accepts and AWS refuses.
#   3. Guardrails along each account's OU path, evaluated with d3.py's model of AWS's documented logic, and the RCP
#      data perimeter (computed); policy sizes and attachments against AWS Organizations' quotas.
# Needs Docker, bash and Python 3. Image: hashicorp/terraform:1.17.1. The AWS provider comes from the Docker volume
# d1-tfcache, shared with run-d1.sh to run-d3.sh (tf/org has its lock file). No host ports, no network namespaces.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; CACHE=d1-tfcache
OUT="$HERE/out/d4-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d4.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d4.py")" "$@" | tr -d '\r'; }
CONT="d4-tf"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d4-tf -v "$(winpath "$OUT/org"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d4.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d4.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
trap cleanup EXIT
docker image inspect $TF >/dev/null 2>&1 || docker pull -q $TF >/dev/null || { bad "cannot pull $TF"; exit 1; }
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/org" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r')"

section "1. An organization planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan t2 'teams=["payments","search"]'
echo "  two teams: exit code $(cat "$OUT/plan-t2.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-t2.log")"
echo "$(sum t2 'd["creates"]')" | tr -d "{}'" | tr ',' '\n' | sed 's/^ */    /'
echo "  accounts by OU: $(sum t2 'd["accounts_by_ou"]')"
oc=$(sum t2 '(lambda c: (c.get("aws_organizations_organizational_unit"), c.get("aws_organizations_account"), c.get("aws_organizations_policy"), c.get("aws_organizations_policy_attachment"), c.get("aws_organizations_delegated_administrator"), c.get("aws_ssoadmin_permission_set"), c.get("aws_ssoadmin_account_assignment")))(d["creates"])')
[ "$(cat "$OUT/plan-t2.rc")" = 2 ] && [ "$oc" = "(8, 10, 7, 7, 2, 2, 10)" ] \
  && ok "planned the whitepaper's layout with no account: 8 OUs, 10 accounts, 6 SCPs and an RCP with 7 attachments, 2 delegated administrators, 2 permission sets and 10 group assignments" \
  || bad "organization plan: exit $(cat "$OUT/plan-t2.rc"), $oc"

section "2. Account vending: what a team adds, and what plan does not check"
plan t5 'teams=["payments","search","ads","maps","mail"]'; plan dup 'teams=["payments","search"]' dup_email=true
a2=$(sum t2 'd["total"]'); a5=$(sum t5 'd["total"]')
echo "  two teams: $a2 resources; five teams: $a5; per team: $(( (a5 - a2) / 3 )) ($(sum t5 'd["creates"]["aws_organizations_account"]') accounts and $(sum t5 'd["creates"]["aws_ssoadmin_account_assignment"]') assignments against $(sum t2 'd["creates"]["aws_organizations_account"]') and $(sum t2 'd["creates"]["aws_ssoadmin_account_assignment"]'))"
echo "  duplicate email: exit code $(cat "$OUT/plan-dup.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-dup.log"); duplicates found in the plan JSON: $(sum dup '", ".join(d["duplicate_emails"]) or "none"')"
[ $((a5 - a2)) = 18 ] && [ "$(cat "$OUT/plan-dup.rc")" = 2 ] && [ "$(sum dup 'len(d["duplicate_emails"])')" = 1 ] && [ "$(sum t2 'len(d["duplicate_emails"])')" = 0 ] \
  && ok "each team vended added the same 6 resources (3 accounts, 3 assignments); plan accepted two accounts with one email address (exit code 2), which only a check over the plan JSON caught" \
  || bad "vending: $a2 -> $a5; duplicate plan exit $(cat "$OUT/plan-dup.rc")"

section "3. Guardrails along the OU path, and the data perimeter (computed)"
echo "  policy sizes in characters as planned (minified), against the quota for their type: $(sum t2 '", ".join("%s %d (%d) of %d" % (k, v["chars"], v["chars_minified"], v["quota"]) for k, v in d["policy_sizes"].items())')"
echo "  policies attached per target, counting the full-access policy: SCPs $(sum t2 'd["scps_per_target"]') of $(sum t2 'd["scp_quota"]'); RCPs $(sum t2 'd["rcps_per_target"]') of $(sum t2 'd["rcp_quota"]')"
qc=$(sum t2 'd["within_size"] and max(d["scps_per_target"].values()) <= d["scp_quota"] and max(d["rcps_per_target"].values()) <= d["rcp_quota"]')
g=$(py guardrails "$(winpath "$OUT/plan-t2.json")"); echo "$g" > "$OUT/guardrails.json"
printf '    %-40s' "request (an admin role unless stated)"; echo "$g" | js '"".join("%-18s" % c for c in d["columns"])'
echo "$g" | js '"\n".join("    %-40s%s" % (r["request"], "".join("%-18s" % r["results"][c] for c in d["columns"])) for r in d["rows"])'
echo "  the RCP on S3 (a bucket in the log archive account):"
echo "$g" | js '"\n".join("    %-62s %s" % (r["case"], r["decision"]) for r in d["rcp"])'
m=$(echo "$g" | js '" ".join("".join("A" if r["results"][c] == "Allow" else "D" for c in d["columns"]) for r in d["rows"])')
r=$(echo "$g" | js '"".join("A" if r["decision"] == "Allow" else "D" for r in d["rcp"])')
echo "$m $r" > "$OUT/guardrails.txt"
[ "$qc" = True ] \
  && ok "every planned policy was within its type's size quota (the largest at $(sum t2 'd["largest_share"] * 100')% of it) and every target within its attachment quota: at most $(sum t2 'max(d["scps_per_target"].values())') of 10 SCPs and $(sum t2 'max(d["rcps_per_target"].values())') of 5 RCPs" \
  || bad "quotas: $(sum t2 'd["policy_sizes"]'), $(sum t2 'd["scps_per_target"]')"
[ "$m" = "DDDDA DDDDA AAADA AAADA DAADA ADADA AAADA DAADA" ] && [ "$r" = "ADAA" ] \
  && ok "guardrails followed the OU path: leaving the organization and stopping the trail denied in every member account (break-glass excepted), us-east-1 denied only under Workloads, large instances only in Sandbox, the root user only under Workloads, everything in Suspended, nothing in the management account; the RCP denied an outside account its bucket policy allowed, and allowed it once detached" \
  || bad "guardrails: $m; RCP $r"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
