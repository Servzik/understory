#!/usr/bin/env bash
# D2 lab: connecting VPCs without an AWS account (DECISIONS.md D-016). What can be computed or measured honestly:
#   1. Connecting N VPCs, computed from AWS's documented quotas: a full peering mesh against one transit gateway.
#   2. Peering meshes planned with the AWS provider (hashicorp/aws 6.74.0) and dummy credentials: the resource and
#      route counts against the formula, and two overlapping VPCs peered, which plan accepts and AWS rejects.
#   3. A transit gateway in AWS's "isolated VPCs with shared services" pattern, and PrivateLink between two VPCs
#      with the same CIDR plus gateway and interface endpoints, both planned the same way.
#   4. to 6. Linux analogues in network namespaces (net/d2-net.sh): peering is not transitive; transit gateway route
#      tables (association and propagation) as policy routing; PrivateLink reaching a service across overlapping
#      CIDRs through an endpoint and a load balancer that each rewrite the source.
# Needs Docker, bash and Python 3. Images: hashicorp/terraform:1.17.1, nicolaka/netshoot:v0.9. The AWS provider is
# cached in the Docker volume d1-tfcache, shared with run-d1.sh and kept between runs (tf/conn has its lock file,
# without which Terraform skips the cache). No host ports.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; NS=nicolaka/netshoot:v0.9; CACHE=d1-tfcache
OUT="$HERE/out/d2-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d2.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d2.py")" "$@" | tr -d '\r'; }
CONT="d2-tf d2-net"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d2-tf -v "$(winpath "$OUT/conn"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
# plan NAME VARS...: plan into NAME.tfplan, keep the exit code and the JSON
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d2.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d2.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
trap cleanup EXIT
for img in $TF $NS; do docker image inspect $img >/dev/null 2>&1 || docker pull -q $img >/dev/null || { bad "cannot pull $img"; exit 1; }; done
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/conn" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r'); $(docker run --rm $NS sh -c 'iptables --version' | tr -d '\r')"

section "1. Connecting N VPCs (computed from documented quotas)"
c=$(py compute); echo "$c" > "$OUT/compute.json"
echo "$c" | js '"\n".join("  %4d VPCs: mesh %6d peerings, %3d per VPC (default quota %s, maximum %s), %3d routes per VPC route table; transit gateway %d attachments (%s), 1 route per VPC route table, %d propagated routes; attachment-hours at the example rate about $%.0f a month" % (r["n"], r["mesh_connections"], r["peerings_per_vpc"], "fits" if r["mesh_fits_default"] else "exceeded", "fits" if r["mesh_fits_max"] else "exceeded", r["mesh_routes_per_vpc_rt"], r["tgw_attachments"], "fits" if r["tgw_fits"] else "exceeded", r["tgw_propagated_routes"], r["tgw_attach_hours_month_usd"]) for r in d["rows"])'
echo "  10 TB a month through a transit gateway at the example's \$$(echo "$c" | js 'd["gb_example"]') per GB: \$$(echo "$c" | js 'd["tb10_processed_usd"]')"
cc=$(echo "$c" | js '(lambda r: r[100]["mesh_connections"] == 4950 and r[51]["mesh_fits_default"] and not r[52]["mesh_fits_default"] and r[126]["mesh_fits_max"] and not r[127]["mesh_fits_max"] and r[200]["mesh_connections"] == 19900 and r[200]["tgw_fits"])({x["n"]: x for x in d["rows"]})')
[ "$cc" = True ] \
  && ok "a full mesh fits the default peering quota up to 51 VPCs and the maximum (125 per VPC) up to 126; 200 VPCs would need 19,900 peerings and 199 per VPC, so only a hub (200 of 5,000 attachments) connects them; 100 VPCs give the whitepaper's 4,950" \
  || bad "computed mesh and hub limits: $cc"

section "2. Peering meshes planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan mesh4 mode=mesh n=4; plan mesh10 mode=mesh n=10; plan overlap4 mode=mesh n=4 overlap=true
mfail=""
for n in 4 10; do
  pc=$(sum mesh$n 'd["creates"].get("aws_vpc_peering_connection", 0)'); rt=$(sum mesh$n 'd["route_targets"].get("peering", 0)')
  echo "  mesh of $n: exit code $(cat "$OUT/plan-mesh$n.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-mesh$n.log"): $pc peering connections (formula $((n*(n-1)/2))), $rt routes (formula $((n*(n-1))))"
  [ "$(cat "$OUT/plan-mesh$n.rc")" = 2 ] && [ "$pc" = $((n*(n-1)/2)) ] && [ "$rt" = $((n*(n-1))) ] || mfail="$mfail mesh$n"
done
[ -z "$mfail" ] && ok "the planned meshes matched the formulas: n(n-1)/2 peering connections and n(n-1) routes (one per peer in each VPC's route table)" || bad "mesh plans:$mfail"
orc=$(cat "$OUT/plan-overlap4.rc"); ov=$(sum overlap4 '"; ".join(d["overlapping_peerings"])'); on=$(sum overlap4 'len(d["overlapping_peerings"])')
echo "  VPC 3 reuses VPC 0's 10.1.0.0/16: exit code $orc, $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-overlap4.log"); overlapping peered pairs found in the plan JSON: $ov"
[ "$orc" = 2 ] && [ "$on" = 1 ] \
  && ok "terraform plan accepted a peering between two VPCs with the same CIDR (exit code 2, changes planned); AWS documents that such a peering cannot be created, so only apply (or a check like this one) finds it" \
  || bad "overlap plan: exit $orc, overlapping pairs $on"

section "3. A transit gateway hub and PrivateLink, planned"
plan tgw10 mode=tgw n=10; plan pl mode=privatelink
g=$(sum tgw10 'd["creates"]'); echo "  transit gateway, 10 VPCs: exit code $(cat "$OUT/plan-tgw10.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-tgw10.log"): $g"
echo "  against the mesh of 10: $(sum mesh10 'd["total"]') resources and $(sum mesh10 'd["route_targets"].get("peering", 0)') VPC routes; the hub: $(sum tgw10 'd["total"]') resources and $(sum tgw10 'd["route_targets"].get("transit_gateway", 0)') VPC routes"
gc=$(sum tgw10 '(lambda c: (c.get("aws_ec2_transit_gateway"), c.get("aws_ec2_transit_gateway_vpc_attachment"), c.get("aws_ec2_transit_gateway_route_table"), c.get("aws_ec2_transit_gateway_route_table_association"), c.get("aws_ec2_transit_gateway_route_table_propagation"), d["route_targets"].get("transit_gateway"), c.get("aws_subnet")) == (1, 10, 2, 10, 11, 10, 20))(d["creates"])')
[ "$(cat "$OUT/plan-tgw10.rc")" = 2 ] && [ "$gc" = True ] \
  && ok "the hub for 10 VPCs planned 1 transit gateway, 10 attachments (each in a subnet per AZ, 20 subnets), 2 route tables, 10 associations (one per attachment) and 11 propagations (each VPC into the shared table, the shared VPC into the spokes table too), and 1 route per VPC instead of 9" \
  || bad "transit gateway plan: $g"
p=$(cat "$OUT/plan-pl.sum")
echo "  PrivateLink: exit code $(cat "$OUT/plan-pl.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-pl.log"): $(echo "$p" | js 'd["creates"]'); endpoints $(echo "$p" | js 'd["endpoints"]'), endpoint network interfaces $(echo "$p" | js 'd["interface_enis"]'); VPC CIDRs $(echo "$p" | js '", ".join(d["vpc_cidrs"])')"
pc=$(echo "$p" | js 'd["endpoints"] == {"Interface": 5, "Gateway": 1} and d["interface_enis"] == 10 and d["creates"].get("aws_vpc_endpoint_service") == 1 and d["creates"].get("aws_lb") == 1 and len(set(d["vpc_cidrs"])) == 1')
[ "$(cat "$OUT/plan-pl.rc")" = 2 ] && [ "$pc" = True ] \
  && ok "PrivateLink planned between two VPCs with the same CIDR (no route between them is needed): a Network Load Balancer and endpoint service on the provider side; on the consumer side 5 interface endpoints over 2 subnets (10 network interfaces, each billed per AZ-hour) and a gateway endpoint for S3 (route tables only, no interfaces)" \
  || bad "PrivateLink plan: $p"

section "4 to 6. Linux analogues: peering, transit gateway route tables, PrivateLink"
docker run --rm --name d2-net --privileged -v "$(winpath "$HERE/net"):/net:ro" $NS bash /net/d2-net.sh > "$OUT/net.log" 2>&1
grep -v "^INNER" "$OUT/net.log" | sed -n '/==========/,$p' | grep -v "^$" | grep -v "==========" || true
inner=$(grep "^INNER" "$OUT/net.log" | tr -d '\r')
read _ ip ifl <<< "$inner"
[ -n "$inner" ] || { bad "the namespace script did not finish; see $OUT/net.log"; ip=0; ifl=0; }
pass=$((pass + ${ip:-0})); fail=$((fail + ${ifl:-0}))

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
