#!/usr/bin/env bash
# D5 lab: EKS without an AWS account (DECISIONS.md D-016). What can be computed or measured honestly:
#   1. An EKS cluster planned with the AWS provider (hashicorp/aws 6.74.0) and dummy credentials, with a managed node
#      group and the core add-ons, and again in Auto Mode; what plan checks (Auto Mode's three switches together) and
#      what it does not (a Kubernetes version that does not exist).
#   2. A model of the VPC CNI's warm-pool settings, checked against every row of the example tables in the CNI's own
#      documentation (computed).
#   3. Subnet exhaustion: how many m5.large nodes and pods fit in a /24 and a /20 under three settings (computed with the
#      model).
#   4. Upgrade arithmetic: node rollouts from 1.33 (extended support) to 1.37 under EKS's two documented readings.
# Needs Docker, bash and Python 3. Image: hashicorp/terraform:1.17.1. The AWS provider comes from the Docker volume
# d1-tfcache, shared with the other Part D labs (tf/eks has its lock file). No host ports, no network namespaces.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
TF=hashicorp/terraform:1.17.1; CACHE=d1-tfcache
OUT="$HERE/out/d5-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
LOCK="$HERE/out/d5.lock"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
JS='import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1], {"d": d}))'
PYH=""; for p in python3 python "$HERE/../../.venv/Scripts/python.exe" "$HERE/../../.venv/bin/python"; do "$p" -c 'import sys; assert sys.version_info[0] == 3' >/dev/null 2>&1 && { PYH=$p; break; }; done
js() { "$PYH" -c "$JS" "$1" | tr -d '\r'; }
py() { "$PYH" "$(winpath "$HERE/d5.py")" "$@" | tr -d '\r'; }
CONT="d5-tf"
cleanup() {
  [ "$(cat "$LOCK" 2>/dev/null)" = "$$" ] || return 0
  docker rm -f $CONT >/dev/null 2>&1; rm -f "$LOCK"; true
}
tf() { docker run --rm --name d5-tf -v "$(winpath "$OUT/eks"):/work" -w /work -v $CACHE:/cache \
         -e TF_PLUGIN_CACHE_DIR=/cache -e TF_IN_AUTOMATION=1 $TF "$@" 2>&1 | tr -d '\r'; }
plan() { local n=$1; shift; local v=(); for a in "$@"; do v+=(-var "$a"); done
         tf plan -input=false -no-color -detailed-exitcode "${v[@]}" -out=$n.tfplan > "$OUT/plan-$n.log"; echo $? > "$OUT/plan-$n.rc"
         if [ "$(cat "$OUT/plan-$n.rc")" = 2 ]; then tf show -json $n.tfplan > "$OUT/plan-$n.json"; py plan "$(winpath "$OUT/plan-$n.json")" > "$OUT/plan-$n.sum"; fi; }
sum() { js "$2" < "$OUT/plan-$1.sum"; }

section "0. Setup"
docker info >/dev/null 2>&1 || { bad "Docker is not reachable; start Docker and run again"; exit 1; }
[ -n "$PYH" ] || { bad "needs Python 3 on the host (python3, python or the repository .venv)"; exit 1; }
if [ -f "$LOCK" ]; then
  op=$(cat "$LOCK"); kill -0 "$op" 2>/dev/null && { bad "another run-d5.sh (pid $op) holds $LOCK"; exit 1; }
  rm -f "$LOCK"
fi
( set -C; echo $$ > "$LOCK" ) 2>/dev/null || { bad "another run-d5.sh took the lock"; exit 1; }
for c in $CONT; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; rm -f "$LOCK"; exit 1; }; done
trap cleanup EXIT
docker image inspect $TF >/dev/null 2>&1 || docker pull -q $TF >/dev/null || { bad "cannot pull $TF"; exit 1; }
docker volume create $CACHE >/dev/null
cp -r "$HERE/tf/eks" "$OUT/"
echo "  $(docker run --rm $TF version | head -1 | tr -d '\r')"

section "1. An EKS cluster planned with the AWS provider, no account"
tf init -input=false -no-color > "$OUT/init.log" || { bad "terraform init failed"; tail -5 "$OUT/init.log"; exit 1; }
echo "  provider: $(grep -o 'Installed hashicorp/aws v[0-9.]*.*\|Using hashicorp/aws v[0-9.]* from the shared cache directory' "$OUT/init.log" | head -1)"
plan managed mode=managed; plan auto mode=auto; plan partial mode=auto auto_partial=true; plan badver k8s_version=1.99
for n in managed auto; do
  echo "  $n: exit code $(cat "$OUT/plan-$n.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-$n.log"): $(sum $n 'd["creates"]')"
  echo "    add-ons $(sum $n '", ".join(d["addons"]) or "none"'); cluster $(sum $n 'd["cluster"]')"
done
echo "  VPC CNI configuration in the plan: $(sum managed 'd["cni_config"]')"
mc=$(sum managed '(d["creates"].get("aws_eks_node_group"), len(d["addons"]), d["creates"].get("aws_eks_access_entry"), d["creates"].get("aws_eks_pod_identity_association"), d["cluster"]["authentication_mode"], d["cni_config"]["env"]["ENABLE_PREFIX_DELEGATION"])')
ac=$(sum auto '(d["creates"].get("aws_eks_node_group", 0), len(d["addons"]), d["cluster"]["compute"], d["cluster"]["storage"], d["cluster"]["elb"], d["cluster"]["bootstrap_self_managed_addons"])')
[ "$(cat "$OUT/plan-managed.rc")" = 2 ] && [ "$(cat "$OUT/plan-auto.rc")" = 2 ] && [ "$mc" = "(1, 4, 1, 1, 'API', 'true')" ] && [ "$ac" = "(0, 0, True, True, True, False)" ] \
  && ok "planned both ways with no account: managed mode with a node group, 4 add-ons (the VPC CNI configured for prefix delegation), an access entry and a Pod Identity association; Auto Mode with compute, block storage and load balancing on, no node group and no add-ons" \
  || bad "EKS plans: managed $mc, auto $ac"
pe=$(grep -o 'compute_config.enabled, kubernetes_network_config.elastic_load_balancing.enabled, and storage_config.block_storage.enabled must all be set to either true or false' "$OUT/plan-partial.log" | head -1)
echo "  Auto Mode with block storage off: exit code $(cat "$OUT/plan-partial.rc"): ${pe:-no such error}"
echo "  Kubernetes version 1.99: exit code $(cat "$OUT/plan-badver.rc"), $(grep -o 'Plan: [0-9]* to add' "$OUT/plan-badver.log")"
[ "$(cat "$OUT/plan-partial.rc")" = 1 ] && [ -n "$pe" ] && [ "$(cat "$OUT/plan-badver.rc")" = 2 ] \
  && ok "the provider refused an inconsistent Auto Mode setup at plan time (exit code 1), but planned a cluster on Kubernetes 1.99, a version that does not exist (exit code 2): plan checks the provider's own rules, not what EKS supports" \
  || bad "plan checks: partial exit $(cat "$OUT/plan-partial.rc"), version exit $(cat "$OUT/plan-badver.rc")"

section "2. The VPC CNI's warm pool, as a model checked against its documentation (computed)"
c=$(py cni); echo "$c" > "$OUT/cni.json"
echo "  secondary-IP mode (ENIs, secondary IPs, unused), document against model:"
echo "$c" | js '"\n".join("    %-58s %-14s %s" % (r["row"], r["doc"], r["model"]) for r in d["secondary"])'
echo "  prefix mode (attached /28 prefixes, unused IPs), document against model:"
echo "$c" | js '"\n".join("    %-58s %-9s %-9s%s" % (r["row"], r["doc"], r["model"], "" if r["doc_consistent"] else "  the document row contradicts its own Prefixes-per-ENI column") for r in d["prefix"])'
cc=$(echo "$c" | js 'd["sec_match"] == d["sec_rows"] and d["pre_match"] == d["pre_rows"] - 1 and d["pre_mismatch_all_inconsistent"] and len(d["pre_inconsistent"]) == 1')
[ "$cc" = True ] \
  && ok "the model reproduced all $(echo "$c" | js 'd["sec_rows"]') secondary-IP rows and $(echo "$c" | js 'd["pre_match"]') of $(echo "$c" | js 'd["pre_rows"]') prefix rows of the CNI's documentation; the one prefix row it does not reproduce contradicts itself (1 attached prefix, but 2 in its Prefixes-per-ENI column, which the model and the document's own MINIMUM_IP_TARGET rounding rule give)" \
  || bad "CNI model: secondary $(echo "$c" | js 'd["sec_match"]')/$(echo "$c" | js 'd["sec_rows"]'), prefix $(echo "$c" | js 'd["pre_match"]')/$(echo "$c" | js 'd["pre_rows"]')"

section "3. How many nodes before the subnet runs out (computed with the model)"
s=$(py subnet); echo "$s" > "$OUT/subnet.json"
echo "  addresses one m5.large node holds, by pods per node: $(echo "$s" | js 'd["addresses_per_node"]')"
echo "  nodes (pods) that fit: default WARM_ENI_TARGET=1 | WARM_IP_TARGET=2 with MINIMUM_IP_TARGET=pods+2 | prefixes, WARM_PREFIX_TARGET=1"
echo "$s" | js '"\n".join("    %-12s %3d pods/node: %s" % (r["subnet"], r["pods_per_node"], " | ".join("%s %d (%d)" % (k, r[k]["nodes"], r[k]["pods"]) for k in ("default", "warm-ip", "prefix") if k in r)) for r in d["rows"])'
sc=$(echo "$s" | js '(lambda rs: all(r["warm-ip"]["nodes"] >= r["default"]["nodes"] for r in rs if "default" in r) and all(r["prefix"]["nodes"] < r["default"]["nodes"] for r in rs if "default" in r) and all(r["prefix"]["pods"] > 2 * 29 * r["prefix"]["nodes"] for r in rs if r["pods_per_node"] == 110))(d["rows"])')
[ "$sc" = True ] \
  && ok "in the model, a warm-IP setting fitted as many nodes as the default or more (up to $(echo "$s" | js '"%.1f" % max(r["warm-ip"]["nodes"] / r["default"]["nodes"] for r in d["rows"] if "default" in r)')x), prefix mode fitted fewer nodes at up to 29 pods (each node holds whole /28s plus a spare), and prefix mode at 110 pods per node held more than twice the pods per node secondary-IP mode can" \
  || bad "subnet model: $(echo "$s" | js 'd["rows"]')"

section "4. Upgrading 1.33 to 1.37 under the two documented readings (computed)"
u=$(py upgrade 1.33 1.37); echo "$u" > "$OUT/upgrade.json"
echo "  kubelets up to three minors behind (skew policy; EKS's detailed considerations): $(echo "$u" | js '"; ".join(d["steps"])')"
echo "  nodes on the control plane's version before each step (EKS's step 1): $(echo "$u" | js '"; ".join(d["strict_steps"])')"
echo "  control plane upgrades $(echo "$u" | js 'd["control_plane_steps"]'); node rollouts $(echo "$u" | js 'd["node_rollouts"]') under the skew reading, $(echo "$u" | js 'd["strict_node_rollouts"]') under the strict one"
uc=$(echo "$u" | js 'd["control_plane_steps"] == 4 and d["node_rollouts"] == 2 and d["strict_node_rollouts"] == 4 and d["steps"][-1] == "nodes to 1.37"')
[ "$uc" = True ] \
  && ok "four one-minor control plane upgrades are unavoidable either way; nodes need two rollouts if kubelets may trail by three minors (to 1.36 before the control plane would leave them four behind, then to 1.37), four if they must match before every step, and EKS's update page says both" \
  || bad "upgrade plan: $u"

echo; echo "$pass passed, $fail failed  (work folder $OUT)"
[ $fail -eq 0 ]
