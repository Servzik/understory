#!/usr/bin/env bash
# E3 lab: modules, environments and state size, measured. Same setup as run-e1.sh (Terraform 1.17.1 in
# the pinned image, the Docker socket mounted, no cloud). A local Git repository holds a module with two
# tagged versions, so module sourcing, pinning and promotion can be seen offline.
# Sections: a module from Git and what init records, input validation, promotion through per-environment
# directories, workspaces, how plan time grows with state size, and wiring between states
# (terraform_remote_state versus a data source). Needs Docker, and Python 3 for JSON (the handbook's
# .venv is used when present). Removes what it creates (KEEP=1 keeps the containers, volumes and network; the work folder, with its states, is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
IMG=hashicorp/terraform:1.17.1; BB=busybox:1.37
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/e3-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
# tf DIR ARGS...: terraform with the whole work folder mounted at /work, run in /work/DIR
tf() { local d=$1; shift
  docker run --rm -v "$(winpath "$OUT"):/work" -w "/work/$d" -v /var/run/docker.sock:/var/run/docker.sock \
    -v e1-plugin-cache:/plugins -e TF_PLUGIN_CACHE_DIR=/plugins -e TF_IN_AUTOMATION=1 -e CHECKPOINT_DISABLE=1 ${TF_ENV:-} \
    $IMG "$@" -no-color; }
sh_in() { docker run --rm -v "$(winpath "$OUT"):/work" -w /work --entrypoint sh $IMG -c "$1"; }
ms() { echo $(( $(date +%s%N) / 1000000 )); }
cid() { docker ps -aq --no-trunc --filter "name=^$1$"; }
cleanup() {
  if [ "${KEEP:-0}" != 1 ]; then
    docker rm -f $(docker ps -aq --filter label=e3=lab) $(docker ps -aq --filter name=^e3-) >/dev/null 2>&1
    docker volume rm $(docker volume ls -q --filter label=e3=lab) >/dev/null 2>&1
    docker network rm $(docker network ls -q --filter label=e3=lab) >/dev/null 2>&1
  fi; true; }
PROV='terraform {
  required_providers {
    docker = { source = "kreuzwerker/docker", version = "4.7.0" }
  }
}'
PROVCFG='provider "docker" {
  host = "unix:///var/run/docker.sock"
}'

section "0. Setup: a module in a local Git repository, tagged v1.0.0 and v1.1.0"
[ -n "$(docker ps -aq --filter name=^e3-)$(docker volume ls -q --filter label=e3=lab)" ] && { bad "e3 containers or volumes exist; remove them and run again"; exit 1; }
trap cleanup EXIT
docker pull -q $BB >/dev/null; docker pull -q $IMG >/dev/null
mkdir -p "$OUT/modrepo"
{ echo "$PROV"; cat <<'EOF'
variable "name" {
  type        = string
  description = "Container name; must start with e3-"
  validation {
    condition     = can(regex("^e3-[a-z0-9-]+$", var.name))
    error_message = "The name must start with e3- and use lowercase letters, digits and dashes."
  }
}
variable "env" {
  type = string
}
resource "docker_volume" "data" {
  name = "${var.name}-data"
  labels {
    label = "e3"
    value = "lab"
  }
}
resource "docker_container" "app" {
  name    = var.name
  image   = "busybox:1.37"
  command = ["sleep", "3600"]
  labels {
    label = "e3"
    value = "lab"
  }
  labels {
    label = "env"
    value = var.env
  }
  volumes {
    volume_name    = docker_volume.data.name
    container_path = "/data"
  }
}
output "container_id" {
  value = docker_container.app.id
}
EOF
} > "$OUT/modrepo/main.tf"
G='git -c user.name=lab -c user.email=lab@example.invalid -c init.defaultBranch=main'
sh_in "cd modrepo && $G init -q && $G add main.tf && $G commit -qm 'app module 1.0.0' && $G tag v1.0.0" >/dev/null
# v1.1.0 adds a label: a small change, but container labels force replacement
"$PY" - "$(winpath "$OUT/modrepo/main.tf")" <<'PY'
import sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
s = s.replace('''  labels {
    label = "env"
    value = var.env
  }''', '''  labels {
    label = "env"
    value = var.env
  }
  labels {
    label = "module_version"
    value = "1.1.0"
  }''', 1)
open(p, "w", encoding="utf-8", newline="\n").write(s)
PY
sh_in "cd modrepo && $G commit -qam 'app module 1.1.0: a version label' && $G tag v1.1.0 && $G tag -l | tr '\n' ' '; echo" | sed 's/^/  module repository tags: /' | tee "$OUT/s0.txt"
grep -q 'v1.0.0 v1.1.0' "$OUT/s0.txt" && ok "a module repository with tags v1.0.0 and v1.1.0" || bad "module repository"

envdir() { # envdir NAME REF
  mkdir -p "$OUT/envs/$1"
  { echo "$PROV"; echo "$PROVCFG"; printf 'module "app" {\n  source = "git::file:///work/modrepo?ref=%s"\n  name   = "e3-app-%s"\n  env    = "%s"\n}\noutput "app_id" {\n  value = module.app.container_id\n}\n' "$2" "$1" "$1"; } > "$OUT/envs/$1/main.tf"; }

section "1. A module from Git: what init downloads and records"
envdir dev v1.0.0; envdir prod v1.0.0
tf envs/dev init -input=false > "$OUT/dev-init.txt" 2>&1; IR=$?
echo "  init: exit $IR, '$(grep -m1 -E 'Downloading' "$OUT/dev-init.txt" | sed 's/^ *//' | cut -c1-120)'" | tee "$OUT/s1.txt"
"$PY" -c "import json,sys; m=json.load(open(sys.argv[1]))['Modules']; [print('  modules.json:', x.get('Key') or '(root)', '|', x.get('Source'), '|', x.get('Dir')) for x in m]" "$(winpath "$OUT/envs/dev/.terraform/modules/modules.json")" | tee -a "$OUT/s1.txt"
echo "  downloaded into .terraform/modules/app: $(ls -a "$OUT/envs/dev/.terraform/modules/app" | grep -vE '^\.$|^\.\.$' | tr '\n' ' ')" | tee -a "$OUT/s1.txt"
tf envs/dev apply -input=false -auto-approve > "$OUT/dev-apply.txt" 2>&1
echo "  apply: $(grep -m1 -oE 'Apply complete.*' "$OUT/dev-apply.txt"); state: $(tf envs/dev state list | tr '\n' ' ')" | tee -a "$OUT/s1.txt"
tf envs/prod init -input=false >/dev/null 2>&1; tf envs/prod apply -input=false -auto-approve > "$OUT/prod-apply.txt" 2>&1
echo "  prod (its own directory and state): $(grep -m1 -oE 'Apply complete.*' "$OUT/prod-apply.txt"); state files: $(cd "$OUT" && ls envs/*/terraform.tfstate | tr '\n' ' ')" | tee -a "$OUT/s1.txt"
[ $IR = 0 ] && grep -q 'modules.json: app | git::file:///work/modrepo?ref=v1.0.0 | .terraform/modules/app' "$OUT/s1.txt" \
  && grep -q 'state: module.app.docker_container.app module.app.docker_volume.data' "$OUT/s1.txt" && grep -q 'envs/dev/terraform.tfstate envs/prod/terraform.tfstate' "$OUT/s1.txt" \
  && ok "init cloned the module at ref v1.0.0 into .terraform/modules and recorded it in modules.json; its resources were addressed module.app.*; dev and prod had separate states" || bad "module from Git"

section "2. Input validation"
mkdir -p "$OUT/badname"; { echo "$PROV"; echo "$PROVCFG"; printf 'module "app" {\n  source = "git::file:///work/modrepo?ref=v1.0.0"\n  name   = "MyApp"\n  env    = "dev"\n}\n'; } > "$OUT/badname/main.tf"
tf badname init -input=false >/dev/null 2>&1; tf badname plan -input=false > "$OUT/badname-plan.txt" 2>&1; VR=$?
echo "  plan with name = \"MyApp\": exit $VR, $(grep -m1 -E 'Error: ' "$OUT/badname-plan.txt" | sed 's/^ *//'), '$(grep -m1 -oE 'The name must start with e3-[^.]*\.' "$OUT/badname-plan.txt")'" | tee "$OUT/s2.txt"
[ $VR = 1 ] && grep -q 'Invalid value for variable' "$OUT/s2.txt" && grep -q 'The name must start with e3-' "$OUT/s2.txt" \
  && ok "the module's validation block rejected a bad input at plan time with its own message" || bad "validation"

section "3. Promoting a module version through environments"
IDDEV=$(cid e3-app-dev); IDPROD=$(cid e3-app-prod)
envdir dev v1.1.0
tf envs/dev plan -input=false > "$OUT/dev-plan-noinit.txt" 2>&1; NR=$?
echo "  dev bumped to ?ref=v1.1.0, plan before init: exit $NR, $(grep -m1 -E 'Error: ' "$OUT/dev-plan-noinit.txt" | sed 's/^ *//')" | tee "$OUT/s3.txt"
tf envs/dev init -input=false > "$OUT/dev-init2.txt" 2>&1
tf envs/dev plan -input=false > "$OUT/dev-plan.txt" 2>&1
echo "  after init, dev plan: $(grep -E '^Plan:' "$OUT/dev-plan.txt"); $(grep -E '^  # ' "$OUT/dev-plan.txt" | sed 's/^  # //' | tr '\n' ';'); $(grep -m1 'forces replacement' "$OUT/dev-plan.txt" | sed 's/^ *//')" | tee -a "$OUT/s3.txt"
tf envs/prod plan -input=false -detailed-exitcode > "$OUT/prod-plan.txt" 2>&1; PR=$?
echo "  prod plan, still on v1.0.0: exit $PR, $(grep -m1 -E '^Plan:|No changes' "$OUT/prod-plan.txt")" | tee -a "$OUT/s3.txt"
tf envs/dev apply -input=false -auto-approve > "$OUT/dev-apply2.txt" 2>&1
echo "  dev applied: $(grep -m1 -oE 'Apply complete.*' "$OUT/dev-apply2.txt"); dev container $([ "$IDDEV" = "$(cid e3-app-dev)" ] && echo kept || echo replaced), prod container $([ "$IDPROD" = "$(cid e3-app-prod)" ] && echo untouched || echo changed)" | tee -a "$OUT/s3.txt"
[ $NR = 1 ] && grep -qE 'Plan: 1 to add, 0 to change, 1 to destroy' "$OUT/s3.txt" && grep -q 'module.app.docker_container.app must be replaced' "$OUT/s3.txt" && [ $PR = 0 ] \
  && grep -q 'dev container replaced, prod container untouched' "$OUT/s3.txt" \
  && ok "changing the ref needed init first; the new module version replaced dev's container (a new label forces replacement) while prod, pinned to v1.0.0, planned no changes" || bad "promotion"

section "4. Workspaces: one configuration, one state per workspace"
mkdir -p "$OUT/ws"; { echo "$PROV"; echo "$PROVCFG"; cat <<'EOF'
resource "docker_volume" "data" {
  name = "e3-ws-${terraform.workspace}"
  labels {
    label = "e3"
    value = "lab"
  }
}
EOF
} > "$OUT/ws/main.tf"
tf ws init -input=false >/dev/null 2>&1
tf ws apply -input=false -auto-approve >/dev/null 2>&1
for w in staging prod; do tf ws workspace new $w >/dev/null 2>&1; tf ws apply -input=false -auto-approve >/dev/null 2>&1; done
{
echo "  workspace list: $(tf ws workspace list | tr -d ' *' | tr '\n' ' ')(current: $(tf ws workspace show))"
echo "  .terraform/environment: $(cat "$OUT/ws/.terraform/environment")"
echo "  state files: $(cd "$OUT/ws" && ls terraform.tfstate terraform.tfstate.d/*/terraform.tfstate 2>/dev/null | tr '\n' ' ')"
echo "  volumes: $(docker volume ls -q --filter name=e3-ws- | sort | tr '\n' ' ')"
echo "  TF_WORKSPACE=staging overrides the selection: $(TF_ENV="-e TF_WORKSPACE=staging" tf ws workspace show)"
} | tee "$OUT/s4.txt"
grep -q '(current: prod)' "$OUT/s4.txt" && grep -q 'environment: prod' "$OUT/s4.txt" && grep -q 'terraform.tfstate terraform.tfstate.d/prod/terraform.tfstate terraform.tfstate.d/staging/terraform.tfstate' "$OUT/s4.txt" \
  && grep -q 'e3-ws-default e3-ws-prod e3-ws-staging' "$OUT/s4.txt" && grep -q 'overrides the selection: staging' "$OUT/s4.txt" \
  && ok "workspaces kept one state per workspace (terraform.tfstate.d/NAME) for the same code; the current one is a file in .terraform, and TF_WORKSPACE overrides it" || bad "workspaces"

section "5. How plan time grows with the size of a state"
gen_td() { mkdir -p "$OUT/$1"; printf 'resource "terraform_data" "r" {\n  count = %s\n  input = count.index\n}\n' "$2" > "$OUT/$1/main.tf"; }
gen_vol() { mkdir -p "$OUT/$1"; { echo "$PROV"; echo "$PROVCFG"; printf 'resource "docker_volume" "v" {\n  count = %s\n  name  = "e3-%s-${count.index}"\n  labels {\n    label = "e3"\n    value = "lab"\n  }\n}\n' "$2" "$1"; } > "$OUT/$1/main.tf"; }
mkdir -p "$OUT/empty"; : > "$OUT/empty/main.tf"; tf empty init -input=false >/dev/null 2>&1
# median of five plans, to get above the container's start-up jitter
med5() { local t0 i; for i in 1 2 3 4 5; do t0=$(ms); tf "$@" >/dev/null 2>&1; echo $(( $(ms) - t0 )); done | sort -n | awk '{v[NR]=$1} END {printf "%d (range %d to %d)", v[3], v[1], v[5]}'; }
TE=$(med5 empty plan -input=false)
echo "  median of 5 plans, each a new container: empty configuration (container start and Terraform's fixed cost): $TE ms" | tee "$OUT/s5.txt"
for n in 10 1000 2500 5000; do gen_td td$n $n; tf td$n init -input=false >/dev/null 2>&1; tf td$n apply -input=false -auto-approve >/dev/null 2>&1
  echo "  terraform_data x$n (one count block): plan $(med5 td$n plan -input=false) ms; state $(wc -c < "$OUT/td$n/terraform.tfstate") bytes" | tee -a "$OUT/s5.txt"; done
for n in 10 500; do gen_vol vol$n $n; tf vol$n init -input=false >/dev/null 2>&1; T0=$(ms); tf vol$n apply -input=false -auto-approve >/dev/null 2>&1; TA=$(( $(ms) - T0 ))
  echo "  docker_volume x$n: apply $TA ms; plan $(med5 vol$n plan -input=false) ms; -refresh=false $(med5 vol$n plan -input=false -refresh=false) ms; -parallelism=50 $(med5 vol$n plan -input=false -parallelism=50) ms; state $(wc -c < "$OUT/vol$n/terraform.tfstate") bytes" | tee -a "$OUT/s5.txt"; done
num() { grep -oE "$1" "$OUT/s5.txt" | grep -oE '[0-9]+$' | head -1; }
TD10=$(num 'terraform_data x10 \(one count block\): plan [0-9]+'); TD5K=$(num 'terraform_data x5000 \(one count block\): plan [0-9]+')
V10=$(num 'docker_volume x10: apply [0-9]+ ms; plan [0-9]+'); V500=$(num 'docker_volume x500: apply [0-9]+ ms; plan [0-9]+'); V500N=$(num 'x500: .*-refresh=false [0-9]+')
echo "  differences: 5000 vs 10 terraform_data $(( TD5K - TD10 )) ms; 500 vs 10 volumes $(( V500 - V10 )) ms; refresh of 500 volumes $(( V500 - V500N )) ms" | tee -a "$OUT/s5.txt"
TD1K=$(num 'terraform_data x1000 \(one count block\): plan [0-9]+')
echo "  above the 10-resource plan: 1000 $(( TD1K - TD10 )) ms, 5000 $(( TD5K - TD10 )) ms, ratio $(awk -v a=$(( TD1K - TD10 )) -v b=$(( TD5K - TD10 )) 'BEGIN { if (a > 0) printf "%.1f", b / a; else print "n/a" }') for 5 times the resources" | tee -a "$OUT/s5.txt"
[ -n "$TD5K" ] && [ -n "$TD1K" ] && [ -n "$V500" ] && [ -n "$V500N" ] && [ $(( TD5K - TD10 )) -ge 3000 ] && [ $(( TD1K - TD10 )) -gt 0 ] && [ $(( TD5K - TD10 )) -ge $(( 6 * (TD1K - TD10) )) ] \
  && ok "plan time above a 10-resource plan grew more than 6 times for 5 times the resources (1,000 to 5,000 terraform_data in one count block)" || bad "state size"

section "6. Wiring states together: terraform_remote_state versus a data source"
mkdir -p "$OUT/net" "$OUT/app-rs" "$OUT/app-ds"
{ echo "$PROVCFG"; cat <<'EOF'
terraform {
  required_providers {
    docker = { source = "kreuzwerker/docker", version = "4.7.0" }
    random = { source = "hashicorp/random", version = "3.9.1" }
  }
}
resource "docker_network" "shared" {
  name = "e3-shared"
  labels {
    label = "e3"
    value = "lab"
  }
}
resource "random_password" "token" {
  length  = 16
  special = false
}
output "network_name" {
  value = docker_network.shared.name
}
output "network_id" {
  value = docker_network.shared.id
}
output "admin_token" {
  value     = random_password.token.result
  sensitive = true
}
EOF
} > "$OUT/net/main.tf"
tf net init -input=false >/dev/null 2>&1; tf net apply -input=false -auto-approve > "$OUT/net-apply.txt" 2>&1
TOKEN=$(tf net output -raw admin_token 2>/dev/null)
{ echo "$PROV"; echo "$PROVCFG"; cat <<'EOF'
data "terraform_remote_state" "net" {
  backend = "local"
  config = {
    path = "../net/terraform.tfstate"
  }
}
resource "docker_container" "app" {
  name    = "e3-app-rs"
  image   = "busybox:1.37"
  command = ["sleep", "3600"]
  labels {
    label = "e3"
    value = "lab"
  }
  networks_advanced {
    name = data.terraform_remote_state.net.outputs.network_name
  }
}
output "what_this_state_can_read" {
  value     = data.terraform_remote_state.net.outputs.admin_token
  sensitive = true
}
EOF
} > "$OUT/app-rs/main.tf"
{ echo "$PROV"; echo "$PROVCFG"; cat <<'EOF'
data "docker_network" "shared" {
  name = "e3-shared"
}
resource "docker_container" "app" {
  name    = "e3-app-ds"
  image   = "busybox:1.37"
  command = ["sleep", "3600"]
  labels {
    label = "e3"
    value = "lab"
  }
  networks_advanced {
    name = data.docker_network.shared.name
  }
}
EOF
} > "$OUT/app-ds/main.tf"
for d in app-rs app-ds; do tf $d init -input=false >/dev/null 2>&1; tf $d apply -input=false -auto-approve > "$OUT/$d-apply.txt" 2>&1; done
{
echo "  consumer with terraform_remote_state: $(grep -m1 -oE 'Apply complete.*' "$OUT/app-rs-apply.txt"); container on network: $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' e3-app-rs 2>/dev/null)"
echo "  it could also read the producer's sensitive output: $( [ "$(tf app-rs output -raw what_this_state_can_read 2>/dev/null)" = "$TOKEN" ] && [ -n "$TOKEN" ] && echo "yes, the token itself" || echo no)"
echo "  consumer with a data source: $(grep -m1 -oE 'Apply complete.*' "$OUT/app-ds-apply.txt"); container on network: $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' e3-app-ds 2>/dev/null)"
} | tee "$OUT/s6.txt"
# the producer renames its network while the consumers' containers are attached to it
NID1=$(tf net output -raw network_id 2>/dev/null)
sed -i 's/name = "e3-shared"/name = "e3-shared-v2"/' "$OUT/net/main.tf"
tf net apply -input=false -auto-approve > "$OUT/net-apply2.txt" 2>&1; NAR=$?
tf app-rs plan -input=false > "$OUT/app-rs-plan.txt" 2>&1; RSR=$?
tf app-ds plan -input=false -detailed-exitcode > "$OUT/app-ds-plan.txt" 2>&1; DSR=$?
{
echo "  the producer renames its network (replacement) while both consumers' containers use it: apply exit $NAR, $(grep -m1 -E '^Error: ' "$OUT/net-apply2.txt")"
echo "    containers attached to e3-shared at that point: $(docker network inspect -f '{{range .Containers}}{{.Name}} {{end}}' e3-shared 2>/dev/null)"
echo "    producer state afterwards: $("$PY" -c "import json,sys; s=json.load(open(sys.argv[1])); n=[i['attributes']['name'] for r in s['resources'] if r['type']=='docker_network' for i in r['instances']]; print('network in state', n, '| output network_name =', s['outputs']['network_name']['value'], '| output network_id', 'unchanged' if s['outputs']['network_id']['value'] == sys.argv[2] else 'changed')" "$(winpath "$OUT/net/terraform.tfstate")" "$NID1"); networks that exist: $(docker network ls --format '{{.Name}}' | grep '^e3-' | tr '\n' ' ')"
echo "    terraform_remote_state consumer: exit $RSR, $(grep -m1 -E '^Plan:|Error: ' "$OUT/app-rs-plan.txt" | sed 's/^ *//'); networks_advanced name: $(grep -E '^ +[+-] name += "e3-shared' "$OUT/app-rs-plan.txt" | sed -E 's/^ +//; s/ +/ /g' | tr '\n' ' ')"
echo "    data source consumer: exit $DSR, $(grep -m1 -E '^Plan:|No changes|Error: ' "$OUT/app-ds-plan.txt" | sed 's/^ *//')"
} | tee -a "$OUT/s6.txt"
grep -q 'remote_state: Apply complete! Resources: 1 added' "$OUT/s6.txt" && grep -q 'container on network: e3-shared' "$OUT/s6.txt" && grep -q 'yes, the token itself' "$OUT/s6.txt" \
  && grep -q 'data source: Apply complete! Resources: 1 added' "$OUT/s6.txt" && [ $NAR = 1 ] && grep -q "network in state \['e3-shared'\] | output network_name = e3-shared-v2" "$OUT/s6.txt" \
  && ! grep -q 'networks that exist: .*e3-shared-v2' "$OUT/s6.txt" && [ $RSR = 0 ] && grep -q '+ name = "e3-shared-v2"' "$OUT/s6.txt" && [ $DSR = 0 ] \
  && grep -q 'output network_id unchanged' "$OUT/s6.txt" && grep -qE 'attached to e3-shared at that point: .*e3-app-(rs|ds)' "$OUT/s6.txt" \
  && ok "terraform_remote_state exposed every output, the sensitive token included; the producer could not replace a network the consumers' containers were attached to; its failed apply left the plan-time output (name) at the new value while the apply-time output (id) kept the old one, and the remote-state consumer planned to join a network that did not exist; the data-source consumer saw no change" || bad "cross-state wiring"

# control: a rename that succeeds, with the consumers detached first
tf app-rs destroy -auto-approve >/dev/null 2>&1; tf app-ds destroy -auto-approve >/dev/null 2>&1
tf net apply -input=false -auto-approve > "$OUT/net-apply3.txt" 2>&1; NAR3=$?
tf app-rs apply -input=false -auto-approve > "$OUT/app-rs-apply3.txt" 2>&1; RSA=$?
tf app-ds apply -input=false -auto-approve > "$OUT/app-ds-apply3.txt" 2>&1; DSA=$?
{
echo "  control, consumers detached first: producer apply exit $NAR3, $(grep -m1 -oE 'Apply complete.*' "$OUT/net-apply3.txt"); networks: $(docker network ls --format '{{.Name}}' | grep '^e3-' | tr '\n' ' ')"
echo "    terraform_remote_state consumer re-applied: exit $RSA, $(grep -m1 -oE 'Apply complete.*' "$OUT/app-rs-apply3.txt"); on: $(docker inspect -f '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}' e3-app-rs 2>/dev/null)"
echo "    data source consumer re-applied (it names e3-shared): exit $DSA, $(grep -m1 -E '^Error: ' "$OUT/app-ds-apply3.txt" | cut -c1-140)"
} | tee -a "$OUT/s6.txt"
[ $NAR3 = 0 ] && [ $RSA = 0 ] && grep -q 'on: e3-shared-v2' "$OUT/s6.txt" && [ $DSA = 1 ] \
  && ok "with the consumers detached the rename succeeded; the remote-state consumer followed it to e3-shared-v2, while the data-source consumer, which names e3-shared, failed: one couples to the producer's state, the other to a name" || bad "rename control"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
