#!/usr/bin/env bash
# D1 lab: VPC design without an AWS account (DECISIONS.md D-015). What can be computed or measured honestly:
#   1. A CIDR plan computed by Terraform's cidrsubnets() and cidrsubnet(), checked with Python's ipaddress:
#      overlaps, AWS's reserved addresses, and the space that argument order wastes on alignment; IPv6 /64s.
#   2. A three-AZ VPC planned with the AWS provider (hashicorp/aws 6.74.0) and dummy credentials: what one NAT
#      gateway per AZ adds against one shared; a broken design (an overlapping, an out-of-range and a too-small
#      subnet) that terraform plan accepts; and a malformed CIDR that the provider rejects at plan time.
#   3. EKS pod addressing computed from documented limits: max pods per instance type, nodes per /19 with secondary
#      IPs and with /28 prefixes, and a simulated fragmented subnet.
#   4. and 5. Linux analogues in network namespaces: stateless against stateful filtering (network ACLs against
#      security groups), and source NAT running out of ports per destination (net/d1-net.sh).
# Needs Docker, bash and Python 3. Images: hashicorp/terraform:1.17.1, nicolaka/netshoot:v0.9. The AWS provider
# (about 700 MB unpacked) is cached in the Docker volume d1-tfcache, which is kept between runs; the cache is only
# used because tf/vpc has a lock file (.terraform.lock.hcl). No host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; NS=nicolaka/netshoot:v0.9; CACHE=d1-tfcache
OUT="$HERE/out/d1-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d1.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d1.py")" "$@" | tr -d '\r'; }
CONT="d1-tf d1-net"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; rm -f "$LOCK"; true
}
# terraform in a container, in a copy of a configuration under the work folder; plugin cache in a volume
tf() { local dir=$1; shift; docker run --rm --name d1-tf -v "$(winpath "$OUT/$dir"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d1.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d1.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
trap cleanup EXIT
for img in $TF $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/cidr" "$HERE/tf/vpc" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r'); $(docker run --rm $NS sh -c 'iptables --version' | tr -d '\r')"

section "1. A CIDR plan from Terraform's functions"
tf cidr init -input=false -no-color > "$OUT/cidr-init.log"
tf cidr apply -input=false -no-color -auto-approve > "$OUT/cidr-apply.log" || { bad "terraform apply of the outputs failed"; tail -5 "$OUT/cidr-apply.log"; exit 1; }
tf cidr output -json > "$OUT/cidr.json"
c1=$(py cidr "$(winpath "$OUT/cidr.json")" 10.20.0.0/16); echo "$c1" > "$OUT/cidr-check.json"
for k in small_first large_first; do
  echo "  $k: $(echo "$c1" | js '", ".join(d["'$k'"]["subnets"])')"
  echo "    overlaps $(echo "$c1" | js 'len(d["'$k'"]["overlaps"])'), outside the VPC $(echo "$c1" | js 'len(d["'$k'"]["outside"])'), skipped for alignment $(echo "$c1" | js 'd["'$k'"]["skipped_for_alignment"]') addresses ($(echo "$c1" | js '", ".join(d["'$k'"]["gaps"]) or "none"')), free after the last subnet $(echo "$c1" | js 'd["'$k'"]["free_after_last"]')"
done
echo "  usable addresses (size minus AWS's 5 reserved): /19 $(echo "$c1" | js 'd["large_first"]["usable"]["10.20.0.0/19"]'), /24 $(echo "$c1" | js 'd["large_first"]["usable"]["10.20.96.0/24"]')"
echo "  IPv6: $(echo "$c1" | js '", ".join(d["ipv6"]["subnets"][:3])'), ... all /64: $(echo "$c1" | js 'd["ipv6"]["all_64"]'), inside the /56: $(echo "$c1" | js 'd["ipv6"]["inside"]'), /64s available in a /56: $(echo "$c1" | js 'd["ipv6"]["possible_64s_in_56"]')"
sk=$(echo "$c1" | js 'd["small_first"]["skipped_for_alignment"]'); sl=$(echo "$c1" | js 'd["large_first"]["skipped_for_alignment"]')
ov=$(echo "$c1" | js 'len(d["small_first"]["overlaps"]) + len(d["large_first"]["overlaps"]) + len(d["small_first"]["outside"]) + len(d["large_first"]["outside"])')
echo "$sk $sl $ov" > "$OUT/cidr.txt"
[ "$ov" = 0 ] && [ "$sk" -gt 0 ] && [ "$sl" = 0 ] && [ "$(echo "$c1" | js 'd["ipv6"]["all_64"] and d["ipv6"]["inside"]')" = True ] \
  && ok "both orders gave non-overlapping subnets inside the VPC, but small subnets first skipped $sk addresses to align the /19s, and largest first skipped none" \
  || bad "CIDR plan: overlaps/outside $ov, skipped small-first $sk, large-first $sl"

section "2. A three-AZ VPC planned with the AWS provider, no account"
tf vpc init -input=false -no-color > "$OUT/vpc-init.log" || { bad "terraform init failed"; tail -5 "$OUT/vpc-init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/vpc-init.log" | head -1)"
for v in "per-az nat_per_az=true" "single nat_per_az=false" "bad bad=true" "malformed malformed=10.20.40.5/24"; do
  set -- $v
  tf vpc plan -input=false -no-color -detailed-exitcode -var "$2" -out=$1.tfplan > "$OUT/plan-$1.log"; echo $? > "$OUT/plan-$1.rc"
  [ "$1" = malformed ] || tf vpc show -json $1.tfplan > "$OUT/plan-$1.json"
done
pa=$(py plan "$(winpath "$OUT/plan-per-az.json")" 10.20.0.0/16); pb=$(py plan "$(winpath "$OUT/plan-single.json")" 10.20.0.0/16); pc=$(py plan "$(winpath "$OUT/plan-bad.json")" 10.20.0.0/16)
echo "  one NAT gateway per AZ: $(grep -o 'Plan: .*' "$OUT/plan-per-az.log"); $pa"
echo "  one shared NAT gateway: $(grep -o 'Plan: .*' "$OUT/plan-single.log"); $pb"
echo "  broken design: exit code $(cat "$OUT/plan-bad.rc") ($(grep -o 'Plan: .*' "$OUT/plan-bad.log")); $pc"
mrc=$(cat "$OUT/plan-malformed.rc"); mmsg=$(grep -o '"10.20.40.5/24" is not a valid IPv4 CIDR block[^"]*' "$OUT/plan-malformed.log" | head -1)
echo "  malformed CIDR (10.20.40.5/24): exit code $mrc: $mmsg"
na=$(echo "$pa" | js 'd["creates"].get("aws_nat_gateway", 0)'); nb=$(echo "$pb" | js 'd["creates"].get("aws_nat_gateway", 0)')
ea=$(echo "$pa" | js 'd["creates"].get("aws_eip", 0)'); ra=$(echo "$pa" | js 'd["creates"].get("aws_route_table", 0)'); rb=$(echo "$pb" | js 'd["creates"].get("aws_route_table", 0)')
rc=$(cat "$OUT/plan-bad.rc"); bo=$(echo "$pc" | js 'len(d["overlaps"])'); bx=$(echo "$pc" | js 'len(d["outside"])'); bs=$(echo "$pc" | js 'len(d["bad_size"])')
echo "$na $nb $ea $ra $rb $(echo "$pa" | js 'd["total"]') $(echo "$pb" | js 'd["total"]') $rc $bo $bx" > "$OUT/plan.txt"
[ "$(cat "$OUT/plan-per-az.rc")" = 2 ] && [ "$na" = 3 ] && [ "$nb" = 1 ] && [ "$ea" = 3 ] && [ "$ra" = 5 ] && [ "$rb" = 3 ] \
  && ok "the AWS provider planned the VPC with no account: one NAT gateway per AZ meant 3 NAT gateways, 3 Elastic IPs and 5 route tables against 1, 1 and 3 when shared" \
  || bad "VPC plan: NAT $na/$nb, EIP $ea, route tables $ra/$rb, exit $(cat "$OUT/plan-per-az.rc")"
[ "$rc" = 2 ] && [ "$bo" -ge 1 ] && [ "$bx" -ge 1 ] && [ "$bs" -ge 1 ] && [ "$mrc" = 1 ] && [ -n "$mmsg" ] \
  && ok "terraform plan rejected a malformed CIDR (exit code 1) but accepted a subnet overlapping another, one outside the VPC and a /29 (exit code 2, changes planned): it checks CIDR syntax, not size, overlap or containment, which the EC2 API checks at apply time, or a check of your own like this one" \
  || bad "broken design: exit $rc, overlaps $bo, outside $bx, too small $bs; malformed exit $mrc"

section "3. EKS pod addresses (computed from documented limits)"
e=$(py eks); echo "$e" > "$OUT/eks.json"
echo "  max pods = ENIs x (IPs per ENI - 1) + 2: $(echo "$e" | js '"; ".join("%s %d x (%d - 1) + 2 = %d, published %d" % (t, v["enis"], v["ips_per_eni"], v["computed"], v["published"]) for t, v in d["formula"].items())')"
echo "  a /19 ($(echo "$e" | js 'd["secondary_ip_mode"]["usable"]') usable): secondary-IP mode, nodes if each fills every slot: $(echo "$e" | js '", ".join("%s %d" % kv for kv in d["secondary_ip_mode"]["nodes_at_max"].items())')"
echo "  prefix mode: 110 pods need $(echo "$e" | js 'd["prefix_mode"]["prefixes_per_node_for_110_pods"]') /28 prefixes; $(echo "$e" | js 'd["prefix_mode"]["usable_28s"]') usable /28s in the /19, so at most $(echo "$e" | js 'd["prefix_mode"]["nodes"]') such nodes"
echo "  fragmented /19 (simulated, seeded uniform scatter): $(echo "$e" | js '"; ".join("%s used: %d addresses free, %d whole /28s (expected %.1f), %d nodes by prefix" % (k, v["free_addresses"], v["whole_28s"], v["expected_whole_28s"], v["nodes_by_prefix"]) for k, v in d["fragmented"].items())')"
# the simulation is checked against its own expectation: with uniform scatter, a /28 stays whole with probability (1 - share) ^ 16
fm=$(echo "$e" | js 'all(v["match"] for v in d["formula"].values())'); fr=$(echo "$e" | js '0.5 <= d["fragmented"]["10%"]["whole_28s"] / d["fragmented"]["10%"]["expected_whole_28s"] <= 2 and d["fragmented"]["25%"]["whole_28s"] <= 3 * d["fragmented"]["25%"]["expected_whole_28s"] + 5')
[ "$fm" = True ] && [ "$fr" = True ] \
  && ok "the documented formula reproduced every published max-pods value checked; in the simulation (uniform scatter) whole /28s matched their expectation, almost none left at a quarter of the addresses in use" \
  || bad "EKS: formula matches $fm, fragmentation $fr"

section "4 and 5. Linux analogues: stateless and stateful filtering, source NAT ports"
docker run --rm --name d1-net --privileged -v "$(winpath "$HERE/net"):/net:ro" $NS bash /net/d1-net.sh > "$OUT/net.log" 2>&1
grep -v "^INNER" "$OUT/net.log" | sed -n '/==========/,$p' | grep -v "^$" | grep -v "==========" || true
inner=$(grep "^INNER" "$OUT/net.log" | tr -d '\r')
read _ ip ifl <<< "$inner"
[ -n "$inner" ] || { bad "the namespace script did not finish; see $OUT/net.log"; ip=0; ifl=0; }
pass=$((pass + ${ip:-0})); fail=$((fail + ${ifl:-0}))

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
