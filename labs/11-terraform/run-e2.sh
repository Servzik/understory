#!/usr/bin/env bash
# E2 lab: Terraform state, measured. Same setup as run-e1.sh: Terraform 1.17.1 from the pinned image,
# the Docker socket mounted, no cloud account. A PostgreSQL container serves as a remote backend (the
# "pg" backend), so locking, workspaces and a killed apply can be seen against real remote state.
# Sections: the state file, local locking, the pg backend and its lock, a killed or interrupted apply,
# secrets in state, moved blocks (rename, count to for_each), removed blocks, import blocks with
# generated configuration, state rm and recovery, and lost or corrupted state. Needs Docker, and
# Python 3 for reading JSON (the handbook's .venv is used when present). Removes what it creates
# (KEEP=1 keeps the PostgreSQL container, the containers and the work folder's state).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
IMG=hashicorp/terraform:1.17.1; PG=postgres:17; BB=busybox:1.37; NET=e2-net; PGC=e2-pg
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/e2-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
PGURL="postgres://tf:tf@$PGC/tfstate?sslmode=disable"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
# tf DIR ARGS...: terraform in DIR under $OUT; TFN names the container, TF_ENV adds docker run options
tf() { local d=$1; shift
  docker run --rm ${TFN:+--name $TFN} --network $NET -v "$(winpath "$OUT/$d"):/work" -w /work -v /var/run/docker.sock:/var/run/docker.sock \
    -v e1-plugin-cache:/plugins -e TF_PLUGIN_CACHE_DIR=/plugins -e TF_IN_AUTOMATION=1 -e CHECKPOINT_DISABLE=1 \
    -e PG_CONN_STR="$PGURL" ${TF_ENV:-} $IMG "$@" -no-color; }
ms() { echo $(( $(date +%s%N) / 1000000 )); }
psql() { docker exec $PGC psql -U tf -d tfstate -At "$@"; }
cid() { docker ps -aq --no-trunc --filter "name=^$1$"; }
running() { docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo absent; }
sr() { "$PY" -c "import json,sys; s=json.load(open(sys.argv[1])); print('serial', s['serial'], 'instances', sum(len(r['instances']) for r in s['resources']))" "$(winpath "$1")" 2>/dev/null || echo "no state"; }
cleanup() {
  if [ "${KEEP:-0}" != 1 ]; then
    docker rm -f $(docker ps -aq --filter label=e2=lab) $PGC >/dev/null 2>&1
    docker rm -f $(docker ps -aq --filter name=^e2-) >/dev/null 2>&1
    docker network rm $NET >/dev/null 2>&1
  fi; true; }
COMMON='terraform {
  required_providers {
    docker = { source = "kreuzwerker/docker", version = "4.7.0" }
    random = { source = "hashicorp/random", version = "3.9.1" }
  }
}
provider "docker" {
  host = "unix:///var/run/docker.sock"
}'
# box NAME RESOURCE_NAME [extra lines]: a busybox container resource
box() { printf 'resource "docker_container" "%s" {\n  name    = "%s"\n  image   = "%s"\n  command = ["sleep", "3600"]\n  labels {\n    label = "e2"\n    value = "lab"\n  }\n%s}\n' "$2" "$1" "$BB" "${3:-}"; }

section "0. Setup"
docker network inspect $NET >/dev/null 2>&1 && { bad "network $NET exists; run again after removing it"; exit 1; }
[ -n "$(docker ps -aq --filter name=^e2-)" ] && { bad "containers named e2-* exist (docker ps -a --filter name=^e2-); remove them and run again"; exit 1; }
trap cleanup EXIT
docker network create $NET >/dev/null
docker run -d --name $PGC --network $NET -e POSTGRES_USER=tf -e POSTGRES_PASSWORD=tf -e POSTGRES_DB=tfstate $PG >/dev/null
docker pull -q $BB >/dev/null; docker pull -q $IMG >/dev/null
s=$(date +%s); until docker exec $PGC pg_isready -U tf -d tfstate >/dev/null 2>&1 && psql -c 'select 1' >/dev/null 2>&1; do sleep 1; [ $(( $(date +%s) - s )) -ge 90 ] && break; done
echo "  terraform $(tf . version -json 2>/dev/null | tr -d ' \n' | grep -o '"terraform_version":"[^"]*' | cut -d'"' -f4); PostgreSQL $(psql -c 'show server_version' | cut -d' ' -f1)"
psql -c 'select 1' >/dev/null && ok "PostgreSQL ready as a state backend" || bad "postgres"

section "1. The state file"
mkdir -p "$OUT/local"; { echo "$COMMON"; box e2-local-a a; } > "$OUT/local/main.tf"
tf local init -input=false >/dev/null 2>&1; tf local apply -input=false -auto-approve >/dev/null 2>&1
stateinfo() { "$PY" - "$(winpath "$1")" <<'PY'
import json, sys
s = json.load(open(sys.argv[1], encoding="utf-8"))
r = s["resources"]
print(f"version {s['version']}, terraform_version {s['terraform_version']}, serial {s['serial']}, lineage {s['lineage'][:8]}..., {len(r)} resources ({', '.join(x['type'] + '.' + x['name'] for x in r)})")
PY
}
echo "  after the first apply: $(stateinfo "$OUT/local/terraform.tfstate")" | tee "$OUT/s1.txt"
{ echo "$COMMON"; box e2-local-a a; box e2-local-b b; } > "$OUT/local/main.tf"
tf local apply -input=false -auto-approve >/dev/null 2>&1
echo "  after adding a second container: $(stateinfo "$OUT/local/terraform.tfstate")" | tee -a "$OUT/s1.txt"
echo "  terraform.tfstate.backup: $(stateinfo "$OUT/local/terraform.tfstate.backup")" | tee -a "$OUT/s1.txt"
echo "  what state records for a container: $("$PY" -c "import json,sys; r=json.load(open(sys.argv[1]))['resources'][0]['instances'][0]; print(len(r['attributes']), 'attributes, e.g. id', r['attributes']['id'][:12], 'image', r['attributes']['image'][:19], '...; schema_version', r['schema_version'])" "$(winpath "$OUT/local/terraform.tfstate")")" | tee -a "$OUT/s1.txt"
L1=$(sed -n 1p "$OUT/s1.txt" | grep -o 'lineage [0-9a-f]*'); L2=$(sed -n 2p "$OUT/s1.txt" | grep -o 'lineage [0-9a-f]*')
S2=$(sed -n 2p "$OUT/s1.txt" | grep -o 'serial [0-9]*' | cut -d' ' -f2)
grep -q 'serial 1,.*1 resources' "$OUT/s1.txt" && [ "${S2:-0}" -ge 2 ] && grep -q 'second container: .*2 resources' "$OUT/s1.txt" && grep -q 'backup: .*serial 1,.*1 resources' "$OUT/s1.txt" && [ "$L1" = "$L2" ] \
  && ok "state is JSON with a serial that grew from 1 to $S2 with the second apply, a lineage that stayed the same, and a backup holding the previous state (serial 1)" || bad "state file"

section "2. Locking with the local backend"
mkdir -p "$OUT/llock"; printf 'resource "terraform_data" "slow" {\n  triggers_replace = var.rev\n  provisioner "local-exec" {\n    command = "sleep 15"\n  }\n}\nvariable "rev" {\n  default = "1"\n}\n' > "$OUT/llock/main.tf"
tf llock init -input=false >/dev/null 2>&1
(TFN=e2-tf-la tf llock apply -input=false -auto-approve -var rev=a > "$OUT/llock-a.txt" 2>&1 &)
sleep 6
tf llock apply -input=false -auto-approve -var rev=b > "$OUT/llock-b.txt" 2>&1; LB=$?
echo "  second apply while the first ran: exit $LB, '$(grep -m1 'Error acquiring the state lock' "$OUT/llock-b.txt")', $(grep -m1 'Error message:' "$OUT/llock-b.txt" | sed 's/^ *//')" | tee "$OUT/s2.txt"
grep -E '^  (ID|Path|Operation|Who|Version):' "$OUT/llock-b.txt" | sed 's/^ */    lock info /' | tee -a "$OUT/s2.txt"
echo "  lock file beside the state while the first apply ran: $(ls -a "$OUT/llock" | grep -c 'lock.info') .terraform.tfstate.lock.info" | tee -a "$OUT/s2.txt"
s=$(date +%s); until grep -q 'Apply complete' "$OUT/llock-a.txt" 2>/dev/null; do sleep 1; [ $(( $(date +%s) - s )) -ge 40 ] && break; done; sleep 1
# kill an apply: does the lock survive the process?
BEFORE=$(sr "$OUT/llock/terraform.tfstate")
(TFN=e2-tf-lk tf llock apply -input=false -auto-approve -var rev=c > "$OUT/llock-k.txt" 2>&1 &)
s=$(date +%s); until grep -q 'Executing' "$OUT/llock-k.txt" 2>/dev/null; do sleep 1; [ $(( $(date +%s) - s )) -ge 30 ] && break; done
KILLED=$(docker ps -q --filter name=^e2-tf-lk$ | wc -l); docker kill e2-tf-lk >/dev/null 2>&1; sleep 2
echo "  after docker kill of an apply that was still running ($KILLED), 15 s replacement under way: lock.info left: $(ls -a "$OUT/llock" | grep -c 'lock.info'); next plan: $(tf llock plan -input=false -var rev=d 2>&1 | grep -m1 -oE 'Error acquiring the state lock|^Plan:.*')" | tee -a "$OUT/s2.txt"
echo "  local state before that apply: $BEFORE; after the kill: $(sr "$OUT/llock/terraform.tfstate") (the destroy half of the replacement had been saved)" | tee -a "$OUT/s2.txt"
[ $LB = 1 ] && grep -q 'Error acquiring the state lock' "$OUT/llock-b.txt" && grep -q 'Operation: OperationTypeApply' "$OUT/llock-b.txt" && grep -q 'still running (1), 15 s replacement under way: lock.info left: 1; next plan: Plan: 1 to add' "$OUT/s2.txt" && grep -qE 'before that apply: serial 1 instances 1; after the kill: serial [2-9] instances 0' "$OUT/s2.txt" \
  && ok "the local backend refused a second apply ('Error acquiring the state lock', with the holder's lock info) even from another container on the shared folder; a killed apply left its lock.info file but no lock, and had already saved the destroy half of its replacement" || bad "local lock"

section "3. A remote backend: PostgreSQL (pg)"
mkdir -p "$OUT/pg"
{ printf 'terraform {\n  backend "pg" {}\n}\n'; printf 'resource "terraform_data" "slow" {\n  triggers_replace = var.rev\n  provisioner "local-exec" {\n    command = "sleep 20"\n  }\n}\nvariable "rev" {\n  default = "1"\n}\n'; } > "$OUT/pg/main.tf"
tf pg init -input=false > "$OUT/pg-init.txt" 2>&1
tf pg apply -input=false -auto-approve -var rev=0 >/dev/null 2>&1
T0=$(ms); tf pg plan -input=false -var rev=0 > "$OUT/pg-base.txt" 2>&1; TBASE=$(( $(ms) - T0 ))
Q_TABLES="select table_schema || '.' || table_name from information_schema.tables where table_schema = 'terraform_remote_state'"
Q_ROWS="select name || ' (' || length(data) || ' bytes)' from terraform_remote_state.states order by name"
echo "  state lives in: $(psql -c "$Q_TABLES" | tr '\n' ' '); rows: $(psql -c "$Q_ROWS" | tr '\n' ' ')" | tee "$OUT/s3.txt"
TA0=$(ms); (TFN=e2-tf-pa tf pg apply -input=false -auto-approve -var rev=a > "$OUT/pg-a.txt" 2>&1 &)
( s=$(date +%s); until grep -q 'Apply complete' "$OUT/pg-a.txt" 2>/dev/null; do sleep 0.2; [ $(( $(date +%s) - s )) -ge 90 ] && break; done; echo $(( $(date +%s%N) / 1000000 )) > "$OUT/pg-a-done.txt" ) &
sleep 6
LOCKS_BUSY=$(psql -c "select count(*) from pg_locks where locktype='advisory'")
tf pg apply -input=false -auto-approve -var rev=b > "$OUT/pg-b.txt" 2>&1; PB=$?
echo "  second apply without waiting: exit $PB, $(grep -m1 'Error message:' "$OUT/pg-b.txt" | sed 's/^ *//')" | tee -a "$OUT/s3.txt"
T0=$(ms); tf pg plan -input=false -lock-timeout=60s -var rev=a > "$OUT/pg-c.txt" 2>&1; PC=$?; TC1=$(ms); TW=$(( TC1 - T0 ))
s=$(date +%s); until [ -s "$OUT/pg-a-done.txt" ]; do sleep 1; [ $(( $(date +%s) - s )) -ge 60 ] && break; done; TAD=$(cat "$OUT/pg-a-done.txt" 2>/dev/null || echo 0)
echo "  advisory locks while the first apply ran: $LOCKS_BUSY"
echo "  a plan with no lock held: $TBASE ms in total"
echo "  a plan with -lock-timeout=60s, started $(( T0 - TA0 )) ms after the first apply: exit $PC, $TW ms in total ($(grep -m1 -oE 'No changes\.|^Plan:.*' "$OUT/pg-c.txt")); the first apply finished $(( TC1 - TAD )) ms before it; '$(grep -m1 -oE 'Acquiring state lock[^.]*' "$OUT/pg-c.txt")'" | tee -a "$OUT/s3.txt"
echo "  the first apply: $(grep -m1 -oE 'Apply complete.*' "$OUT/pg-a.txt")" | tee -a "$OUT/s3.txt"
psql -c "select count(*) from pg_locks where locktype='advisory'" > "$OUT/pg-locks-idle.txt"
echo "  advisory locks held with no Terraform running: $(cat "$OUT/pg-locks-idle.txt")" | tee -a "$OUT/s3.txt"
grep -q 'terraform_remote_state.states' "$OUT/s3.txt" && grep -q "default (" "$OUT/s3.txt" && [ $PB = 1 ] && grep -q 'Error acquiring the state lock' "$OUT/pg-b.txt" && [ $PC = 0 ] && [ $TW -ge $(( TBASE + 5000 )) ] && [ $TAD -gt 0 ] && [ $TAD -le $TC1 ] && [ "${LOCKS_BUSY:-0}" -ge 1 ] && grep -q 'No changes' "$OUT/pg-c.txt" \
  && grep -q 'the first apply: Apply complete' "$OUT/s3.txt" \
  && ok "state was a row in terraform_remote_state.states; an advisory lock was held during the apply; a second apply failed on the lock, and a plan with -lock-timeout took 5 s or more longer than an unlocked plan, finished after the first apply, and saw its result (No changes for rev=a)" || bad "pg backend"

section "4. A killed or interrupted apply"
mkdir -p "$OUT/kill"
{ cat <<'EOF'
terraform {
  backend "pg" {}
  required_providers {
    docker = { source = "kreuzwerker/docker", version = "4.7.0" }
  }
}
provider "docker" {
  host = "unix:///var/run/docker.sock"
}
EOF
  box 'e2-early-${terraform.workspace}' early
  printf 'resource "terraform_data" "slow" {\n  depends_on = [docker_container.early]\n  provisioner "local-exec" {\n    command = "sleep 60"\n  }\n}\n'; } > "$OUT/kill/main.tf"
tf kill init -input=false > "$OUT/kill-init.txt" 2>&1
killrun() { # killrun WORKSPACE SIGNAL SECONDS_INTO_THE_60_S_STEP
  local ws=$1 sig=$2 after=$3
  tf kill workspace new "$ws" >/dev/null 2>&1
  (TFN=e2-tf-k$ws TF_ENV="-e TF_WORKSPACE=$ws" tf kill apply -input=false -auto-approve > "$OUT/kill-$ws.txt" 2>&1 &)
  local s; s=$(date +%s); until grep -q 'terraform_data.slow (local-exec): Executing' "$OUT/kill-$ws.txt" 2>/dev/null; do sleep 1; [ $(( $(date +%s) - s )) -ge 60 ] && break; done
  sleep "$after"; docker kill -s "$sig" e2-tf-k$ws >/dev/null 2>&1
  s=$(date +%s); while docker ps -q --filter name=^e2-tf-k$ws$ | grep -q .; do sleep 1; [ $(( $(date +%s) - s )) -ge 90 ] && break; done
  echo "  $sig $ws, ${after} s into the step: container e2-early-$ws running: $(running e2-early-$ws); in state: $(TF_ENV="-e TF_WORKSPACE=$ws" tf kill state list 2>/dev/null | tr '\n' ' '); next plan: $(TF_ENV="-e TF_WORKSPACE=$ws" tf kill plan -input=false 2>&1 | grep -m1 -E '^Plan:|Error' )"
  echo "    terraform's output after the signal: $(grep -E 'Interrupt received|Please wait|Gracefully|Stopping operation|execution halted|provisioner error' "$OUT/kill-$ws.txt" | sed 's/^ *//' | tr '\n' ';' | cut -c1-260)"
  echo "    resources marked tainted in state: $(TF_ENV="-e TF_WORKSPACE=$ws" tf kill state pull 2>/dev/null | grep -c '"status": "tainted"')"
}
{ killrun k9 KILL 3; killrun k25 KILL 25; killrun int INT 3; } | tee "$OUT/s4.txt"
echo "  workspaces as rows: $(psql -c 'select name from terraform_remote_state.states order by name' | tr '\n' ' ')" | tee -a "$OUT/s4.txt"
K25=$(grep -oE 'KILL k25, 25 s into the step: .*in state: [^;]*' "$OUT/s4.txt" | sed 's/.*in state: //')
grep -qE 'KILL k9, 3 s into the step: container e2-early-k9 running: true; in state: ; next plan: Plan: 2 to add' "$OUT/s4.txt" \
  && grep -qE 'KILL k25, 25 s into the step: container e2-early-k25 running: true' "$OUT/s4.txt" \
  && grep -qE 'INT int, 3 s into the step: container e2-early-int running: true; in state: docker_container.early terraform_data.slow' "$OUT/s4.txt" \
  && grep -q 'Interrupt received' "$OUT/kill-int.txt" && grep -q 'Gracefully shutting down' "$OUT/kill-int.txt" && grep -qE 'tainted in state: 1$' "$OUT/s4.txt" \
  && ok "SIGKILL 3 s in left a running container that state did not know (25 s in, state held: ${K25:-nothing}); SIGINT shut down gracefully, recorded both resources and marked the interrupted one tainted" || bad "killed apply"
TF_ENV="-e TF_WORKSPACE=k9" tf kill apply -input=false -auto-approve > "$OUT/kill-k9-again.txt" 2>&1; KA=$?
echo "  applying the KILL workspace again: exit $KA, $(grep -m1 -oE 'Conflict\. The container name "[^"]+" is already in use' "$OUT/kill-k9-again.txt")" | tee -a "$OUT/s4.txt"
docker rm -f e2-early-k9 e2-early-k25 e2-early-int >/dev/null 2>&1

section "5. Secrets in state"
mkdir -p "$OUT/secrets"
cat > "$OUT/secrets/main.tf" <<'EOF'
terraform {
  required_providers {
    random = { source = "hashicorp/random", version = "3.9.1" }
  }
}
resource "random_password" "db" {
  length  = 24
  special = false
}
ephemeral "random_password" "temp" {
  length  = 24
  special = false
}
resource "terraform_data" "use" {
  provisioner "local-exec" {
    command     = "printf '%s' \"$PW\" > ephemeral-value.txt"
    environment = { PW = ephemeral.random_password.temp.result }
  }
}
output "db_password" {
  value     = random_password.db.result
  sensitive = true
}
EOF
tf secrets init -input=false >/dev/null 2>&1; tf secrets apply -input=false -auto-approve > "$OUT/secrets-apply.txt" 2>&1
DBPW=$(tf secrets output -raw db_password 2>/dev/null); EPH=$(cat "$OUT/secrets/ephemeral-value.txt")
{
echo "  apply printed: $(grep -m1 'db_password' "$OUT/secrets-apply.txt" | sed 's/^ *//')"
echo "  terraform output db_password (by name): $( [ "$(tf secrets output db_password 2>/dev/null | tr -d '"')" = "$DBPW" ] && echo "the password itself" || echo "masked")"
echo "  the password's ${#DBPW} characters appear in terraform.tfstate: $(grep -c "$DBPW" "$OUT/secrets/terraform.tfstate") lines; in 'terraform state pull': $(tf secrets state pull 2>/dev/null | grep -c "$DBPW")"
echo "  terraform show: $(tf secrets show 2>/dev/null | grep -c "$DBPW") lines with the password, $(tf secrets show 2>/dev/null | grep -c '(sensitive value)') '(sensitive value)'; terraform show -json: $(tf secrets show -json 2>/dev/null | grep -c "$DBPW") lines with it"
echo "  the ephemeral password (${#EPH} characters, used by the provisioner): in state $(grep -c "$EPH" "$OUT/secrets/terraform.tfstate") times"
tf secrets plan -input=false -out=sp >/dev/null 2>&1
echo "  a saved plan (plan -out, then show -json): the password $(tf secrets show -json sp 2>/dev/null | grep -o "$DBPW" | wc -l) times, the ephemeral password $(tf secrets show -json sp 2>/dev/null | grep -o "$EPH" | wc -l) times"
} | tee "$OUT/s5.txt"
[ ${#DBPW} = 24 ] && [ ${#EPH} = 24 ] && grep -q 'db_password = (sensitive value)' "$OUT/s5.txt" && grep -qE 'appear in terraform.tfstate: [1-9] lines; in .terraform state pull.: [1-9]' "$OUT/s5.txt" \
  && grep -q 'in state 0 times' "$OUT/s5.txt" && grep -qE 'the password [1-9][0-9]* times, the ephemeral password 0 times' "$OUT/s5.txt" \
  && ok "a sensitive output was masked in apply output but stored in plain text in the state and in a saved plan; an ephemeral value was used and written to neither" || bad "secrets"

section "6. Renaming: a plain rename versus a moved block"
mkdir -p "$OUT/mv"; { echo "$COMMON"; box e2-app web; } > "$OUT/mv/main.tf"
tf mv init -input=false >/dev/null 2>&1; tf mv apply -input=false -auto-approve >/dev/null 2>&1; ID1=$(cid e2-app)
{ echo "$COMMON"; box e2-app frontend; } > "$OUT/mv/main.tf"
tf mv plan -input=false > "$OUT/mv-plain.txt" 2>&1
echo "  renamed web to frontend, no moved block: $(grep -E '^  # ' "$OUT/mv-plain.txt" | sed 's/^  # //' | tr '\n' ';') $(grep -E '^Plan:' "$OUT/mv-plain.txt")" | tee "$OUT/s6.txt"
{ echo "$COMMON"; box e2-app frontend; printf 'moved {\n  from = docker_container.web\n  to   = docker_container.frontend\n}\n'; } > "$OUT/mv/main.tf"
tf mv plan -input=false > "$OUT/mv-moved.txt" 2>&1
echo "  with a moved block: $(grep -E '^  # ' "$OUT/mv-moved.txt" | sed 's/^  # //' | tr '\n' ';') $(grep -E '^Plan:|No changes' "$OUT/mv-moved.txt" | head -1)" | tee -a "$OUT/s6.txt"
tf mv apply -input=false -auto-approve >/dev/null 2>&1; ID2=$(cid e2-app)
echo "  after apply: state $(tf mv state list | tr '\n' ' '); container id $([ "$ID1" = "$ID2" ] && echo unchanged || echo changed)" | tee -a "$OUT/s6.txt"
grep -q 'docker_container.web will be destroyed' "$OUT/s6.txt" && grep -q 'docker_container.frontend will be created' "$OUT/s6.txt" && grep -q 'docker_container.web has moved to docker_container.frontend' "$OUT/s6.txt" \
  && grep -qE 'with a moved block: .*(Plan: 0 to add, 0 to change, 0 to destroy|No changes)' "$OUT/s6.txt" && grep -q 'container id unchanged' "$OUT/s6.txt" \
  && ok "a plain rename planned destroy and create; a moved block planned only the move, and the container kept its ID" || bad "moved"

section "7. count to for_each with moved blocks"
mkdir -p "$OUT/fe"
{ echo "$COMMON"; printf 'resource "docker_container" "svc" {\n  count   = 2\n  name    = "e2-svc-${["a", "b"][count.index]}"\n  image   = "%s"\n  command = ["sleep", "3600"]\n  labels {\n    label = "e2"\n    value = "lab"\n  }\n}\n' "$BB"; } > "$OUT/fe/main.tf"
tf fe init -input=false >/dev/null 2>&1; tf fe apply -input=false -auto-approve >/dev/null 2>&1; IA=$(cid e2-svc-a); IBB=$(cid e2-svc-b)
{ echo "$COMMON"; printf 'resource "docker_container" "svc" {\n  for_each = toset(["a", "b"])\n  name     = "e2-svc-${each.key}"\n  image    = "%s"\n  command  = ["sleep", "3600"]\n  labels {\n    label = "e2"\n    value = "lab"\n  }\n}\n' "$BB"; } > "$OUT/fe/main.tf"
tf fe plan -input=false > "$OUT/fe-plain.txt" 2>&1
echo "  for_each without moved blocks: $(grep -E '^Plan:' "$OUT/fe-plain.txt")" | tee "$OUT/s7.txt"
printf 'moved {\n  from = docker_container.svc[0]\n  to   = docker_container.svc["a"]\n}\nmoved {\n  from = docker_container.svc[1]\n  to   = docker_container.svc["b"]\n}\n' >> "$OUT/fe/main.tf"
tf fe plan -input=false > "$OUT/fe-moved.txt" 2>&1
echo "  with two moved blocks: $(grep -E '^  # ' "$OUT/fe-moved.txt" | sed 's/^  # //' | tr '\n' ';') $(grep -E '^Plan:|No changes' "$OUT/fe-moved.txt" | head -1)" | tee -a "$OUT/s7.txt"
tf fe apply -input=false -auto-approve >/dev/null 2>&1
echo "  after apply: $(tf fe state list | tr '\n' ' '); ids $([ "$IA" = "$(cid e2-svc-a)" ] && [ "$IBB" = "$(cid e2-svc-b)" ] && echo unchanged || echo changed)" | tee -a "$OUT/s7.txt"
grep -q 'without moved blocks: Plan: 2 to add, 0 to change, 2 to destroy' "$OUT/s7.txt" && grep -q 'docker_container.svc\[0\] has moved to docker_container.svc\["a"\]' "$OUT/s7.txt" && grep -q 'ids unchanged' "$OUT/s7.txt" \
  && ok "switching count to for_each planned 2 destroys and 2 creates; with a moved block per instance nothing was replaced" || bad "count to for_each"

section "8. A removed block: stop managing without destroying"
{ echo "$COMMON"; box e2-app frontend; printf 'resource "docker_container" "extra" {\n  name    = "e2-extra"\n  image   = "%s"\n  command = ["sleep", "3600"]\n  labels {\n    label = "e2"\n    value = "lab"\n  }\n}\n' "$BB"; } > "$OUT/mv/main.tf"
tf mv apply -input=false -auto-approve >/dev/null 2>&1
{ echo "$COMMON"; box e2-app frontend; printf 'removed {\n  from = docker_container.extra\n  lifecycle {\n    destroy = false\n  }\n}\n'; } > "$OUT/mv/main.tf"
tf mv plan -input=false > "$OUT/removed-plan.txt" 2>&1
echo "  plan: $(grep -E '^ +# ' "$OUT/removed-plan.txt" | sed -E 's/^ +# //' | tr '\n' ';') $(grep -E '^Plan:' "$OUT/removed-plan.txt")" | tee "$OUT/s8.txt"
tf mv apply -input=false -auto-approve >/dev/null 2>&1
echo "  after apply: state $(tf mv state list | tr '\n' ' '); container e2-extra: $(docker ps --filter name=^e2-extra$ --format '{{.Status}}')" | tee -a "$OUT/s8.txt"
grep -q 'docker_container.extra will no longer be managed by Terraform, but will not be destroyed' "$OUT/s8.txt" && grep -q 'Plan: 0 to add, 0 to change, 0 to destroy' "$OUT/s8.txt" && grep -q 'state docker_container.frontend ; container e2-extra: Up' "$OUT/s8.txt" \
  && ok "a removed block with destroy = false dropped the container from state and left it running" || bad "removed"

section "9. Import blocks and generated configuration"
mkdir -p "$OUT/imp"; echo "$COMMON" > "$OUT/imp/main.tf"
XID=$(cid e2-extra)
printf 'import {\n  to = docker_container.extra\n  id = "%s"\n}\n' "$XID" > "$OUT/imp/import.tf"
tf imp init -input=false >/dev/null 2>&1
tf imp plan -input=false -generate-config-out=generated.tf > "$OUT/imp-plan.txt" 2>&1; IRC=$?
{
echo "  plan -generate-config-out: exit $IRC; $(grep -E '^Plan:' "$OUT/imp-plan.txt"); generated.tf: $(grep -c '' "$OUT/imp/generated.tf" 2>/dev/null) lines"
grep -m2 -E 'Warning: ' "$OUT/imp-plan.txt" | sed -E 's/^ *# *//; s/^/    /'
grep -E 'forces replacement' "$OUT/imp-plan.txt" | sed -E 's/^ +/    forces replacement: /; s/ +=.*//; s/ \{.*//' | sort -u
} | tee "$OUT/s9.txt"
# do not apply that: it would destroy the container. Replace the generated file with a hand-written block.
mv "$OUT/imp/generated.tf" "$OUT/imp/generated.tf.txt"
box e2-extra extra '  lifecycle {
    ignore_changes = [env, labels]
  }
' > "$OUT/imp/extra.tf"
tf imp plan -input=false > "$OUT/imp-plan2.txt" 2>&1; IRC2=$?
echo "  a hand-written block, ignoring env and labels (which the provider did not read back on import): exit $IRC2; $(grep -E '^Plan:|No changes' "$OUT/imp-plan2.txt" | head -1); set in place: $(grep -E '^ +\+ [a-z_]+ += ' "$OUT/imp-plan2.txt" | awk '{print $2}' | tr '\n' ' ')" | tee -a "$OUT/s9.txt"
tf imp apply -input=false -auto-approve > "$OUT/imp-apply.txt" 2>&1; IAR=$?
echo "  apply: exit $IAR, $(grep -m1 -oE 'Apply complete.*' "$OUT/imp-apply.txt"); state $(tf imp state list | tr '\n' ' '); container id $([ "$XID" = "$(cid e2-extra)" ] && echo unchanged || echo changed)" | tee -a "$OUT/s9.txt"
envlab() { "$PY" -c "import json,sys; a=json.load(open(sys.argv[1]))['resources']; a=[r for r in a if r['type']=='docker_container'][0]['instances'][0]['attributes']; print('env', json.dumps(a.get('env')), 'labels', json.dumps(a.get('labels')))" "$(winpath "$1")"; }
echo "  in state: imported container $(envlab "$OUT/imp/terraform.tfstate"); a container Terraform created $(envlab "$OUT/local/terraform.tfstate")" | tee -a "$OUT/s9.txt"
grep -qE 'generate-config-out: exit 0; Plan: 1 to import, 1 to add, 0 to change, 1 to destroy' "$OUT/s9.txt" && grep -q 'forces replacement: + env' "$OUT/s9.txt" \
  && grep -qE 'imported container env null labels \[\]' "$OUT/s9.txt" && grep -qE 'Plan: 1 to import, 0 to add, [0-9]+ to change, 0 to destroy' "$OUT/s9.txt" && grep -qE 'Resources: 1 imported, 0 added, [0-9]+ changed, 0 destroyed' "$OUT/s9.txt" && grep -q 'container id unchanged' "$OUT/s9.txt" \
  && ok "the generated configuration would have replaced the imported container (env forced it); a reviewed block imported it with only provider settings filled in place, and the container kept its ID" || bad "import"

section "10. state rm, and why the next apply fails"
tf mv state rm docker_container.frontend > "$OUT/staterm.txt" 2>&1
echo "  terraform state rm: $(grep -m1 -oE 'Removed .*|Successfully removed .*' "$OUT/staterm.txt"); container e2-app still: $(docker ps --filter name=^e2-app$ --format '{{.Status}}')" | tee "$OUT/s10.txt"
tf mv plan -input=false > "$OUT/staterm-plan.txt" 2>&1
echo "  next plan: $(grep -E '^Plan:' "$OUT/staterm-plan.txt")" | tee -a "$OUT/s10.txt"
tf mv apply -input=false -auto-approve > "$OUT/staterm-apply.txt" 2>&1; SAR=$?
echo "  apply: exit $SAR, $(grep -m1 -oE 'Conflict\. The container name [^ ]+ is already in use' "$OUT/staterm-apply.txt")" | tee -a "$OUT/s10.txt"
tf mv import docker_container.frontend "$(cid e2-app)" > "$OUT/staterm-import.txt" 2>&1; SIR=$?
tf mv plan -input=false -detailed-exitcode > "$OUT/staterm-after.txt" 2>&1; SPR=$?
echo "  terraform import (CLI): exit $SIR, $(grep -m1 -oE 'Import successful!' "$OUT/staterm-import.txt"); plan afterwards: exit $SPR, $(grep -m1 -E '^Plan:|No changes' "$OUT/staterm-after.txt"); forced by: $(grep -E 'forces replacement' "$OUT/staterm-after.txt" | sed -E 's/^ +//; s/ +=.*//; s/ \{.*//' | sort -u | tr '\n' ' ')" | tee -a "$OUT/s10.txt"
grep -q 'container e2-app still: Up' "$OUT/s10.txt" && grep -q 'next plan: Plan: 1 to add' "$OUT/s10.txt" && [ $SAR = 1 ] && grep -q 'is already in use' "$OUT/s10.txt" && [ $SIR = 0 ] \
  && [ $SPR = 2 ] && grep -q 'forced by: + env + labels' "$OUT/s10.txt" \
  && ok "state rm forgot the container but left it running; the next apply tried to create it and failed on the name conflict; terraform import adopted it again, and the next plan would replace it (env, labels)" || bad "state rm"

section "11. Lost and corrupted state"
D="$OUT/local"
cp "$D/terraform.tfstate" "$OUT/good.tfstate"; mv "$D/terraform.tfstate" "$OUT/moved-away.tfstate"
tf local plan -input=false > "$OUT/lost-plan.txt" 2>&1
echo "  state file gone: plan $(grep -E '^Plan:' "$OUT/lost-plan.txt")" | tee "$OUT/s11.txt"
printf '{ "version": 4, "serial": ' > "$D/terraform.tfstate"
tf local plan -input=false > "$OUT/corrupt-plan.txt" 2>&1; CRC=$?
echo "  truncated state file: plan exit $CRC, '$(grep -m1 'Error:' "$OUT/corrupt-plan.txt" | sed 's/^ *//')', $(grep -m1 -A1 'Unsupported state file format' "$OUT/corrupt-plan.txt" | tr -s ' \n' ' ' | sed 's/^ *- //' | cut -c1-160)" | tee -a "$OUT/s11.txt"
cp "$OUT/good.tfstate" "$D/terraform.tfstate"
tf local plan -input=false -detailed-exitcode > "$OUT/restored-plan.txt" 2>&1; RPR=$?
echo "  restored from a copy: plan exit $RPR, $(grep -m1 -E '^Plan:|No changes' "$OUT/restored-plan.txt")" | tee -a "$OUT/s11.txt"
# push protections: an older serial, and a state from another lineage
cp "$D/terraform.tfstate.backup" "$D/older.tfstate"; tf local state push older.tfstate > "$OUT/push-old.txt" 2>&1; PO=$?
cp "$OUT/secrets/terraform.tfstate" "$D/other.tfstate"; tf local state push other.tfstate > "$OUT/push-other.txt" 2>&1; PL=$?
{
echo "  state push of the backup (older serial): exit $PO, $(grep -m1 -A1 -E 'Error|Failed' "$OUT/push-old.txt" | tr -s ' \n' ' ' | cut -c1-200)"
echo "  state push of another configuration's state (different lineage): exit $PL, $(grep -m1 -A1 -E 'Error|Failed' "$OUT/push-other.txt" | tr -s ' \n' ' ' | cut -c1-200)"
} | tee -a "$OUT/s11.txt"
# now restore the older state on purpose: what happens to the container created after it?
tf local state push -force older.tfstate > "$OUT/push-force.txt" 2>&1; PF=$?
tf local plan -input=false > "$OUT/older-plan.txt" 2>&1
tf local apply -input=false -auto-approve > "$OUT/older-apply.txt" 2>&1; OA=$?
{
echo "  state push -force of the backup: exit $PF, now $(sr "$D/terraform.tfstate"); plan: $(grep -E '^Plan:' "$OUT/older-plan.txt"); $(grep -m1 -E '^  # ' "$OUT/older-plan.txt" | sed 's/^  # //')"
echo "  apply: exit $OA, $(grep -m1 -oE 'Conflict\. The container name "[^"]+" is already in use' "$OUT/older-apply.txt"); container e2-local-b running: $(running e2-local-b)"
} | tee -a "$OUT/s11.txt"
cp "$OUT/good.tfstate" "$D/good.tfstate"; tf local state push -force good.tfstate >/dev/null 2>&1
tf local plan -input=false -detailed-exitcode > "$OUT/final-plan.txt" 2>&1; FPR=$?
echo "  the good copy pushed back: plan exit $FPR, $(grep -m1 -E '^Plan:|No changes' "$OUT/final-plan.txt")" | tee -a "$OUT/s11.txt"
grep -q 'state file gone: plan Plan: 2 to add' "$OUT/s11.txt" && [ $CRC = 1 ] && grep -q 'could not be parsed as JSON' "$OUT/corrupt-plan.txt" && [ $RPR = 0 ] && [ $PO -ne 0 ] && [ $PL -ne 0 ] \
  && grep -qi 'serial' "$OUT/push-old.txt" && grep -qi 'lineage' "$OUT/push-other.txt" \
  && [ $PF = 0 ] && grep -q 'plan: Plan: 1 to add, 0 to change, 0 to destroy.; docker_container.b will be created' "$OUT/s11.txt" && [ $OA = 1 ] && grep -q 'e2-local-b" is already in use' "$OUT/s11.txt" && [ $FPR = 0 ] \
  && ok "without its state Terraform planned to create everything; a truncated file stopped plan; state push refused an older serial and a foreign lineage; forcing the older state in made the container created since an orphan (apply: Conflict) until the good copy went back" || bad "lost and corrupt state"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
