#!/usr/bin/env bash
# D3 lab: IAM without an AWS account (DECISIONS.md D-016). What can be computed or measured honestly:
#   1. IAM planned with the AWS provider (hashicorp/aws 6.74.0) and dummy credentials: aws_iam_policy_document renders
#      the policies offline, so the plan holds the exact JSON; five variants of the CI role's GitHub trust condition,
#      two of which IAM refuses at create time and plan accepts.
#   2. An evaluator of AWS's DOCUMENTED evaluation logic (d3.py), checked against cases whose outcomes AWS's
#      documentation states, and against deliberately wrong variants that must each fail a case (computed).
#   3. The confused deputy: the third-party role's trust policy from the plan, evaluated with and without the
#      external ID (computed with the same evaluator).
#   4. OIDC federation as an analogue: GitHub-style ID tokens signed RS256 with a key made here, verified the way AWS
#      documents AssumeRoleWithWebIdentity, against each planned trust policy; signatures cross-checked with openssl.
# Needs Docker, bash and Python 3. Images: hashicorp/terraform:1.17.1, nicolaka/netshoot:v0.9 (for openssl). The AWS
# provider comes from the Docker volume d1-tfcache, shared with run-d1.sh and run-d2.sh (tf/iam has its lock file).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; NS=nicolaka/netshoot:v0.9; CACHE=d1-tfcache
OUT="$HERE/out/d3-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d3.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d3.py")" "$@" | tr -d '\r'; }
CONT="d3-tf d3-ssl"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d3-tf -v "$(winpath "$OUT/iam"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d3.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d3.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
trap cleanup EXIT
for img in $TF $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/iam" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r'); $(docker run --rm $NS openssl version | tr -d '\r')"

section "1. IAM planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan main; plan env "gh_sub=repo:octo-org/octo-repo:environment:production"; plan org "gh_sub=repo:octo-org/*"
plan star "gh_sub=*"; plan nosub gh_no_sub=true
echo "  default: exit code $(cat "$OUT/plan-main.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-main.log"): $(sum main 'd["creates"]')"
echo "  policy documents in the plan JSON: $(sum main '", ".join(d["policies"])')"
for n in main env org star nosub; do
  echo "  $n: exit code $(cat "$OUT/plan-$n.rc"); subject condition $(sum $n '", ".join(d["gh_subjects"]) or "none"'); IAM's create-time rule: $(sum $n 'd["gh_sub_problem"] or "satisfied"')"
done
mc=$(sum main 'd["total"] == 6 and len(d["policies"]) == 5')
[ "$(cat "$OUT/plan-main.rc")" = 2 ] && [ "$mc" = True ] \
  && ok "the AWS provider planned 6 IAM and Organizations resources with no account, and the plan JSON carried all 5 policy documents, rendered offline by aws_iam_policy_document" \
  || bad "IAM plan: exit $(cat "$OUT/plan-main.rc"), $(sum main 'd["creates"]')"
pr=""; for n in main env org star nosub; do pr="$pr$(cat "$OUT/plan-$n.rc")"; done
[ "$pr" = 22222 ] && [ "$(sum star 'd["gh_sub_problem"] is not None')" = True ] && [ "$(sum nosub 'd["gh_sub_problem"] is not None')" = True ] && [ "$(sum main 'd["gh_sub_problem"] is None')" = True ] \
  && ok "plan accepted all five trust policies (exit code 2), including a subject of only '*' and no subject condition, which AWS documents IAM refuses when the policy is created; only a check over the plan JSON flagged them" \
  || bad "trust policy variants: exit codes $pr"

section "2. AWS's documented evaluation logic, as a model (computed)"
c=$(py cases); echo "$c" > "$OUT/cases.json"
echo "$c" | js '"\n".join("  %-28s expected %-5s got %-5s (%s)" % (x["id"], x["expected"], x["got"], x["reason"]) for x in d["cases"])'
echo "  wrong variants and the documented cases that catch them:"
echo "$c" | js '"\n".join("    %-24s %s" % (k, ", ".join(v) or "NOT CAUGHT") for k, v in d["mutants"].items())'
cm=$(echo "$c" | js 'd["matching"] == d["total"] and all(d["mutants"].values())')
[ "$cm" = True ] \
  && ok "the model agreed with all $(echo "$c" | js 'd["total"]') documented outcomes (explicit and implicit deny, cross-account, SCP levels, boundaries, resource-policy principals, session policies, external ID, condition keys), and each of $(echo "$c" | js 'len(d["mutants"])') deliberately wrong variants failed at least one" \
  || bad "evaluator: $(echo "$c" | js 'd["matching"]') of $(echo "$c" | js 'd["total"]'); uncaught mutants $(echo "$c" | js '[k for k, v in d["mutants"].items() if not v]')"

section "3. The confused deputy: the planned third-party role (computed)"
v=$(py vendor "$(winpath "$OUT/plan-main.json")"); echo "$v" > "$OUT/vendor.json"
echo "$v" | js '"\n".join("  %-55s %s (%s)" % (x["caller"], x["decision"], x["why"]) for x in d["results"])'
[ "$(echo "$v" | js '[x["decision"] for x in d["results"]]')" = "['Allow', 'Deny', 'Deny', 'Deny']" ] \
  && ok "with sts:ExternalId required, the vendor could assume the role only with the ID it issued to this customer: not with another customer's, not without one, and no other account could at all" \
  || bad "external ID: $(echo "$v" | js '[x["decision"] for x in d["results"]]')"

section "4. OIDC federation: tokens, signatures and trust conditions (analogue)"
for n in main env org nosub; do
  mkdir -p "$OUT/oidc-$n"; py oidc "$(winpath "$OUT/plan-$n.json")" "$(winpath "$OUT/oidc-$n")" > "$OUT/oidc-$n.json"
done
o=$(cat "$OUT/oidc-main.json")
echo "  key: RSA $(echo "$o" | js 'd["key_bits"]') bits, made in $(echo "$o" | js 'd["keygen_s"]') s; tokens checked like AssumeRoleWithWebIdentity (signature with the JWKS, issuer, audience, expiry, then the trust policy)"
echo "$o" | js '"\n".join("  %-52s %-11s %s" % (x["token"], x["outcome"], x["why"]) for x in d["results"][5:])'
docker run --rm --name d3-ssl -v "$(winpath "$OUT/oidc-main"):/k:ro" $NS sh -c \
  'openssl dgst -sha256 -verify /k/public.pem -signature /k/signature.bin /k/signing-input.txt 2>/dev/null; openssl dgst -sha256 -verify /k/public.pem -signature /k/forged-signature.bin /k/forged-input.txt 2>/dev/null; openssl dgst -sha256 -verify /k/public.pem -signature /k/forged-signature.bin /k/pr-input.txt 2>/dev/null' > "$OUT/openssl.log" 2>&1
s1=$(sed -n 1p "$OUT/openssl.log" | tr -d '\r'); s2=$(sed -n 2p "$OUT/openssl.log" | tr -d '\r'); s3=$(sed -n 3p "$OUT/openssl.log" | tr -d '\r')
echo "  openssl: the main token's signature over its claims \"$s1\"; the pull-request signature over the edited claims \"$s2\", over its own claims \"$s3\""
tv=$(echo "$o" | js '[x["outcome"] for x in d["results"][5:]]')
[ "$tv" = "['rejected', 'rejected', 'rejected']" ] && [ "$s1" = "Verified OK" ] && [ "$s2" = "Verification failure" ] && [ "$s3" = "Verified OK" ] \
  && ok "an edited subject broke the signature, a wrong audience and an expired token were refused before any policy ran, and openssl agreed with the Python RS256 code on both signatures" \
  || bad "token checks: $tv; openssl '$s1' / '$s2' / '$s3'"
echo "  which tokens got credentials, by trust condition on token.actions.githubusercontent.com:sub:"
printf '    %-42s' "token"; for n in main env org nosub; do printf '%-10s' $n; done; echo
for i in 0 1 2 3 4; do
  printf '    %-42s' "$(echo "$o" | js "d['results'][$i]['token']")"
  for n in main env org nosub; do printf '%-10s' "$(js "'yes' if d['results'][$i]['outcome'] == 'credentials' else 'no'" < "$OUT/oidc-$n.json")"; done; echo
done
echo "    (main: $(sum main '", ".join(d["gh_subjects"])'); env: $(sum env '", ".join(d["gh_subjects"])'); org: $(sum org '", ".join(d["gh_subjects"])'); nosub: audience only)"
m=""; for n in main env org nosub; do m="$m $(js '"".join("1" if x["outcome"] == "credentials" else "0" for x in d["results"][:5])' < "$OUT/oidc-$n.json")"; done
echo "$m" > "$OUT/oidc-matrix.txt"
[ "$m" = " 10000 00100 11110 11111" ] \
  && ok "a branch condition let only the push to main in, not a pull request, not the same branch in a job with an environment (its subject names the environment instead); the environment condition let only that job in; the organization wildcard let every repository in the organization in; and with no subject condition a token from another organization got credentials too" \
  || bad "OIDC matrix (main env org nosub):$m"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
