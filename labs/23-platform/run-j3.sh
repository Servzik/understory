#!/usr/bin/env bash
# J3 lab: a platform API as a CustomResourceDefinition, enforced by the API server alone (no controller).
#
#   Part 1  Schema: enums, required fields, minimums, defaults; kubectl explain from the schema
#   Part 2  CEL rules: a cross-field rule, an immutable field, a field that can only grow
#   Part 3  Unknown fields: strict field validation against silent pruning
#   Part 4  Versions: a deprecated v1alpha1 with a renamed field and conversion strategy None
#   Part 5  RBAC: a developer may create Databases, not the StatefulSets behind them
#
# Needs: Docker, kind, kubectl. About 2 minutes. KEEP=1 keeps the cluster `j3`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
K="kubectl --context kind-j3"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
# try <expect ok|deny> <label> <yaml> [kubectl apply args...]
try() {
  local e=$1 l=$2 y=$3 out rc; shift 3
  set +e; out=$(printf '%s\n' "$y" | $K -n payments apply "$@" -f - 2>&1); rc=$?; set -e
  printf '  %-44s %s\n' "$l" "$(echo "$out" | grep -v '^\* <nil>' | tr '\n' ' ' | sed -E 's/The Database "[a-z0-9-]*" is invalid: //; s/Error from server \(BadRequest\): error when creating "STDIN": //' | cut -c1-150)"
  if [ "$e" = ok ] && [ $rc -ne 0 ]; then fail "$l"; fi
  if [ "$e" = deny ] && [ $rc -eq 0 ]; then fail "$l"; fi
}
db() { printf 'apiVersion: platform.example.com/%s\nkind: Database\nmetadata: {name: %s}\nspec: %s\n' "$1" "$2" "$3"; }
spec() { $K -n payments get "databases.$1.platform.example.com" "$2" -o jsonpath='{.spec}' 2>/dev/null; }

banner "Setup: kind cluster j3, the Database CRD"
kind get clusters | grep -qx j3 || kind create cluster --config j3/kind-config.yaml --wait 180s
$K apply -f j3/crd.yaml >/dev/null
$K wait --for condition=established crd/databases.platform.example.com --timeout=60s >/dev/null
$K create namespace payments --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n payments delete databases --all >/dev/null 2>&1 || true

banner "Part 1: schema"
$K explain database.spec --api-version=platform.example.com/v1 | grep -E '^  [a-zA-Z]|^    [A-Z]' | sed 's/^/  explain: /'
try ok   "engine postgres, size small" "$(db v1 orders '{engine: postgres, size: small}')"
echo "    stored with defaults: $(spec v1 orders)"
try deny "engine mongodb (not in enum)" "$(db v1 bad1 '{engine: mongodb, size: small}')"
try deny "size missing (required)"      "$(db v1 bad2 '{engine: postgres}')"
try deny "storageGB 5 (minimum 10)"     "$(db v1 bad3 '{engine: postgres, size: small, storageGB: 5}')"

banner "Part 2: CEL rules"
try deny "size large with default 20 GB" "$(db v1 bad4 '{engine: postgres, size: large}')"
try ok   "size large with 100 GB"        "$(db v1 big '{engine: postgres, size: large, storageGB: 100}')"
try deny "change engine postgres -> mysql" "$(db v1 orders '{engine: mysql, size: small}')"
try deny "shrink storage 20 -> 15"       "$(db v1 orders '{engine: postgres, size: small, storageGB: 15}')"
try ok   "grow storage 20 -> 50"         "$(db v1 orders '{engine: postgres, size: small, storageGB: 50}')"

banner "Part 3: unknown fields"
try deny "replicas: 3, kubectl's default validation" "$(db v1 loose '{engine: postgres, size: small, replicas: 3}')"
try ok   "replicas: 3, --validate=ignore"            "$(db v1 loose '{engine: postgres, size: small, replicas: 3}')" --validate=ignore
s=$(spec v1 loose); echo "    stored spec: $s"
case "$s" in *replicas*) fail "unknown field stored" ;; esac

banner "Part 4: a deprecated version with a renamed field"
set +e; out=$(db v1alpha1 legacy '{engine: postgres, sizeGB: 200}' | $K -n payments apply -f - 2>&1); set -e
echo "$out" | sed 's/^/  /'
case "$out" in *deprecated*) ;; *) fail "no deprecation warning" ;; esac
v1=$(spec v1 legacy); echo "  read as v1:       $v1"
echo "  read as v1alpha1: $(spec v1alpha1 legacy)"
case "$v1" in *'"storageGB":20'*) ;; *) fail "expected the default storage, not the requested 200" ;; esac
set +e; out=$($K -n payments label database legacy tier=gold 2>&1); rc=$?; set -e
echo "  add a label through v1: exit $rc, $(echo "$out" | sed -n 1p | sed 's/The Database "legacy" is invalid: //' | cut -c1-130)"
[ $rc -ne 0 ] || fail "label on the stuck object succeeded"
echo "  storedVersions: $($K get crd databases.platform.example.com -o jsonpath='{.status.storedVersions}')"

banner "Part 5: RBAC for the platform API"
$K -n payments create role db-requester --verb=get,list,watch,create,update,patch,delete --resource=databases.platform.example.com --dry-run=client -o yaml | $K apply -f - >/dev/null
$K -n payments create rolebinding dev-db --role=db-requester --user=dev@example.com --dry-run=client -o yaml | $K apply -f - >/dev/null
for r in databases.platform.example.com statefulsets.apps secrets; do
  echo "  dev@example.com can create $r: $($K -n payments auth can-i create $r --as=dev@example.com || true)"
done
banner "J3 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for i in 1 2 3; do kind delete cluster --name j3 >/dev/null 2>&1 && { echo "cluster j3 deleted"; break; }; sleep 5; done
fi
