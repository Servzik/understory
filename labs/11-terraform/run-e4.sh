#!/usr/bin/env bash
# E4 lab: testing, policy and the OpenTofu split, measured. Same setup as run-e1.sh (Terraform 1.17.1 in
# the pinned image, the Docker socket mounted, no cloud), plus OpenTofu 1.13.9 and conftest 0.71.1 from
# their official images, and Checkov from the handbook's .venv.
# Sections: fmt and validate; terraform test with a mocked provider; terraform test against real Docker,
# including a teardown that fails; conditions and check blocks in a normal plan; policy on the plan JSON
# (conftest and Checkov, static scan versus plan scan); OpenTofu on the same configuration, tests and
# state; OpenTofu state encryption and .tofu files. Needs Docker, and Python 3 for JSON.
# Removes what it creates (KEEP=1 keeps the containers and volumes; the work folder is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
IMG=hashicorp/terraform:1.17.1; TOFU=ghcr.io/opentofu/opentofu:1.13.9; CONFTEST=openpolicyagent/conftest:v0.71.1; BB=busybox:1.37
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
CKV=("$PY" "$(winpath "$HERE/../../.venv/Scripts/checkov")"); [ -f "$HERE/../../.venv/Scripts/checkov" ] || CKV=("$PY" -m checkov.main)
OUT="$HERE/out/e4-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
PASS_PHRASE=e4-lab-passphrase-not-a-secret
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
# tf DIR ARGS... / to DIR ARGS...: terraform or tofu with the work folder at /work, run in /work/DIR
tf() { local d=$1; shift
  docker run --rm -v "$(winpath "$OUT"):/work" -w "/work/$d" -v /var/run/docker.sock:/var/run/docker.sock \
    -v e1-plugin-cache:/plugins -e TF_PLUGIN_CACHE_DIR=/plugins -e TF_IN_AUTOMATION=1 -e CHECKPOINT_DISABLE=1 ${TF_ENV:-} \
    $IMG "$@" -no-color; }
to() { local d=$1; shift
  docker run --rm -v "$(winpath "$OUT"):/work" -w "/work/$d" -v /var/run/docker.sock:/var/run/docker.sock \
    -v opentofu-plugin-cache:/plugins -e TF_PLUGIN_CACHE_DIR=/plugins -e TF_IN_AUTOMATION=1 -e TF_VAR_passphrase=$PASS_PHRASE ${TF_ENV:-} \
    $TOFU "$@" -no-color; }
ms() { echo $(( $(date +%s%N) / 1000000 )); }
names() { docker ps -a --filter name=^e4- --format '{{.Names}}' | sort | tr '\n' ' '; docker volume ls -q --filter name=^e4- | sort | tr '\n' ' '; }
cleanup() {
  if [ "${KEEP:-0}" != 1 ]; then
    docker rm -f $(docker ps -aq --filter label=e4=lab) $(docker ps -aq --filter name=^e4-) >/dev/null 2>&1
    docker volume rm $(docker volume ls -q --filter label=e4=lab) $(docker volume ls -q --filter name=^e4-) >/dev/null 2>&1
  fi; true; }

section "0. Setup: one configuration, four test files, two policies"
[ -n "$(docker ps -aq --filter name=^e4-)$(docker volume ls -q --filter name=^e4-)" ] && { bad "e4 containers or volumes exist; remove them and run again"; exit 1; }
trap cleanup EXIT
for i in $IMG $TOFU $CONFTEST $BB; do docker pull -q $i >/dev/null || { bad "cannot pull $i"; exit 1; }; done
docker volume create opentofu-plugin-cache >/dev/null
mkdir -p "$OUT/app/tests" "$OUT/policy/rego" "$OUT/policy/checkov"
cat > "$OUT/app/main.tf" <<'EOF'
terraform {
  required_providers {
    docker = { source = "kreuzwerker/docker", version = "4.7.0" }
  }
}

provider "docker" {
  host = var.docker_host
}

variable "docker_host" {
  type    = string
  default = "unix:///var/run/docker.sock"
}

variable "name" {
  type = string
  validation {
    condition     = can(regex("^e4-[a-z0-9-]+$", var.name))
    error_message = "The name must start with e4- and use lowercase letters, digits and dashes."
  }
}

variable "env" {
  type    = string
  default = "dev"
  validation {
    condition     = contains(["dev", "prod"], var.env)
    error_message = "env must be dev or prod."
  }
}

variable "privileged" {
  type    = bool
  default = false
}

variable "check_network" {
  type    = string
  default = "bridge"
}

resource "docker_volume" "data" {
  name = "${var.name}-data"
  labels {
    label = "e4"
    value = "lab"
  }
}

resource "docker_container" "app" {
  name       = var.name
  image      = "busybox:1.37"
  command    = ["sleep", "3600"]
  privileged = var.privileged
  labels {
    label = "e4"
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
  lifecycle {
    precondition {
      condition     = !(var.env == "prod" && var.privileged)
      error_message = "Privileged containers are not allowed in prod."
    }
    postcondition {
      condition     = self.network_data[0].network_name == "bridge"
      error_message = "The container is not on the bridge network."
    }
  }
}

check "network_is_bridge" {
  data "docker_network" "target" {
    name = var.check_network
  }
  assert {
    condition     = data.docker_network.target.driver == "bridge"
    error_message = "The target network is not a bridge network."
  }
}

output "container_id" {
  value = docker_container.app.id
}
EOF
MOCK='mock_provider "docker" {
  mock_data "docker_network" {
    defaults = {
      driver = "bridge"
    }
  }
}

variables {
  name = "e4-unit"
}'
{ echo "$MOCK"; cat <<'EOF'

run "plan_sets_names" {
  command = plan
  assert {
    condition     = docker_container.app.name == "e4-unit"
    error_message = "wrong container name"
  }
  assert {
    condition     = docker_volume.data.name == "e4-unit-data"
    error_message = "wrong volume name"
  }
}

run "bad_name_rejected" {
  command = plan
  variables {
    name = "web-1"
  }
  expect_failures = [var.name]
}

run "prod_privileged_rejected" {
  command = plan
  variables {
    env        = "prod"
    privileged = true
  }
  expect_failures = [docker_container.app]
}

run "mock_apply" {
  command = apply
  override_resource {
    target = docker_container.app
    values = {
      network_data = [{ network_name = "bridge" }]
    }
  }
  assert {
    condition     = length(docker_container.app.id) == 8
    error_message = "the mocked id is not 8 characters"
  }
}
EOF
} > "$OUT/app/tests/unit.tftest.hcl"
{ echo "$MOCK"; cat <<'EOF'

run "wrong_on_purpose" {
  command = plan
  assert {
    condition     = docker_container.app.image == "busybox:1.36"
    error_message = "image is not busybox:1.36"
  }
}

run "after_assertion_failure" {
  command = plan
  assert {
    condition     = docker_container.app.image == "busybox:1.37"
    error_message = "image is not busybox:1.37"
  }
}

run "unknown_at_plan" {
  command = plan
  assert {
    condition     = length(docker_container.app.id) == 64
    error_message = "id is not 64 characters"
  }
}

run "after_error" {
  command = plan
  assert {
    condition     = docker_container.app.image == "busybox:1.37"
    error_message = "image is not busybox:1.37"
  }
}
EOF
} > "$OUT/app/tests/failing.tftest.hcl"
cat > "$OUT/app/tests/nomockdata.tftest.hcl" <<'EOF'
mock_provider "docker" {}

variables {
  name = "e4-nomock"
}

run "check_on_generated_data" {
  command = plan
}
EOF
cat > "$OUT/app/tests/integration.tftest.hcl" <<'EOF'
variables {
  name = "e4-int"
}

run "creates_real_container" {
  command = apply
  assert {
    condition     = length(docker_container.app.id) == 64
    error_message = "id is not a 64-character Docker ID"
  }
  assert {
    condition     = docker_container.app.network_data[0].network_name == "bridge"
    error_message = "not on the bridge network"
  }
}

run "same_container_next_run" {
  command = plan
  assert {
    condition     = docker_container.app.id == run.creates_real_container.container_id
    error_message = "the container was replaced"
  }
}
EOF
cat > "$OUT/policy/rego/plan.rego" <<'EOF'
package main

import rego.v1

containers contains rc if {
	some rc in input.resource_changes
	rc.type == "docker_container"
	not "delete" in rc.change.actions
}

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "docker_container"
	rc.change.after.privileged == true
	msg := sprintf("%s: privileged containers are not allowed", [rc.address])
}

deny contains msg if {
	input.variables.env.value == "prod"
	some rc in input.resource_changes
	"delete" in rc.change.actions
	msg := sprintf("%s: the plan deletes a resource in prod", [rc.address])
}

warn contains msg if {
	some rc in containers
	not has_env_label(rc)
	msg := sprintf("%s: no env label", [rc.address])
}

has_env_label(rc) if {
	some l in rc.change.after.labels
	l.label == "env"
}
EOF
mkdir -p "$OUT/policy/tfpolicy"; cat > "$OUT/policy/tfpolicy/docker.policy.hcl" <<'EOF'
policy {
  required_providers {
    docker = {
      source  = "kreuzwerker/docker"
      version = "4.7.0"
    }
  }
}

resource_policy "docker_container" "no_privileged" {
  enforcement_level = "mandatory"
  enforce {
    condition     = attrs.privileged != true
    error_message = "docker_container must not run privileged."
  }
}
EOF
mkdir -p "$OUT/policy/naive"; cat > "$OUT/policy/naive/plan.rego" <<'EOF'
package main

import rego.v1

# skips anything being deleted, which also skips a replacement (delete then create)
deny contains msg if {
	some rc in input.resource_changes
	rc.type == "docker_container"
	not "delete" in rc.change.actions
	rc.change.after.privileged == true
	msg := sprintf("%s: privileged containers are not allowed", [rc.address])
}
EOF
mkdir -p "$OUT/policy/unknown"; cat > "$OUT/policy/unknown/plan.rego" <<'EOF'
package main

import rego.v1

# hostname is unknown at plan time for a new container
deny contains msg if {
	some rc in input.resource_changes
	rc.type == "docker_container"
	rc.change.after.hostname == "forbidden"
	msg := sprintf("%s: rule A (value present and bad) fired", [rc.address])
}

deny contains msg if {
	some rc in input.resource_changes
	rc.type == "docker_container"
	not rc.change.after.hostname
	msg := sprintf("%s: rule B (value missing) fired", [rc.address])
}
EOF
cat > "$OUT/policy/checkov/no_privileged.yaml" <<'EOF'
metadata:
  id: "CKV2_E4_1"
  name: "Docker containers must not be privileged"
  category: "GENERAL_SECURITY"
definition:
  cond_type: "attribute"
  resource_types:
    - "docker_container"
  attribute: "privileged"
  operator: "not_equals"
  value: true
EOF
tf app version | head -1; to app version | head -1; docker run --rm $CONFTEST --version | tr '\n' ' '; echo; echo "Checkov $("${CKV[@]}" --version 2>/dev/null)"
tf app init -input=false > "$OUT/init.txt" 2>&1 || { bad "terraform init"; cat "$OUT/init.txt"; exit 1; }

section "1. Without a provider or state: fmt and validate"
mkdir -p "$OUT/fmt"; printf 'resource "docker_volume" "x" {\nname="e4-x"\n  labels {\n    label = "e4"\n  value = "lab"\n  }\n}\n' > "$OUT/fmt/main.tf"
tf fmt fmt -check -diff > "$OUT/fmt.txt" 2>&1; FC=$?
tf app fmt -check > /dev/null 2>&1; FCA=$?
tf app validate > "$OUT/validate1.txt" 2>&1; V1=$?
TF_ENV="-e TF_VAR_docker_host=unix:///nonexistent.sock" tf app validate > "$OUT/validate2.txt" 2>&1; V2=$?
TF_ENV="-e TF_VAR_docker_host=unix:///nonexistent.sock" tf app plan -input=false -var name=e4-v > "$OUT/plan-badhost.txt" 2>&1; PB=$?
TF_ENV="-e TF_VAR_docker_host=unix:///nonexistent.sock" tf app apply -input=false -auto-approve -var name=e4-v > "$OUT/apply-badhost.txt" 2>&1; AB=$?
mkdir -p "$OUT/broken"; sed 's/privileged = var.privileged/privilegd = var.privileged/' "$OUT/app/main.tf" > "$OUT/broken/main.tf"; cp "$OUT/app/.terraform.lock.hcl" "$OUT/broken/"
tf broken init -input=false >/dev/null 2>&1; tf broken validate > "$OUT/validate3.txt" 2>&1; V3=$?
tf app validate -var name=web-1 > "$OUT/validate4.txt" 2>&1; V4=$?
{
echo "  fmt -check on a badly indented file: exit $FC, $(grep -c '^[-+] ' "$OUT/fmt.txt") changed lines in the diff; on the lab configuration: exit $FCA"
echo "  validate: exit $V1 ($(grep -m1 -oE 'Success!.*' "$OUT/validate1.txt")), with no value for the required variable name"
echo "  validate with the Docker host pointing at a socket that does not exist: exit $V2; plan with it: exit $PB, $(grep -m1 -E '^Plan:' "$OUT/plan-badhost.txt") and $(grep -m1 -oE '^Warning: failed to create Docker client' "$OUT/plan-badhost.txt") (from the check block's data source); apply with it: exit $AB, $(grep -m1 -oE '^Error: [^.]{0,70}' "$OUT/apply-badhost.txt")"
echo "  validate with a misspelt argument (privilegd): exit $V3, $(grep -m1 -E '^Error: ' "$OUT/validate3.txt"): $(grep -m1 -oE 'An argument named "[a-z]+" is not expected here' "$OUT/validate3.txt")"
echo "  validate -var name=web-1 (breaks the validation rule): exit $V4, $(grep -m1 -E '^Error: |Success!' "$OUT/validate4.txt")"
} | tee "$OUT/s1.txt"
[ $FC = 3 ] && [ $FCA = 0 ] && [ $V1 = 0 ] && [ $V2 = 0 ] && [ $PB = 0 ] && [ $AB = 1 ] && [ $V3 = 1 ] && grep -q 'privilegd' "$OUT/s1.txt" && [ $V4 = 0 ] \
  && ok "fmt -check exited 3 on an unformatted file; validate passed with no variable values, with a value that breaks a validation rule, and with an unreachable provider (only apply failed), and caught a misspelt argument" || bad "fmt and validate"

section "2. terraform test with a mocked provider"
jt() { "$PY" -c "import re,sys; t=[float(x) for x in re.findall(r'<testcase [^>]*time=\"([0-9.]+)\"', open(sys.argv[1]).read())]; print('%d runs, %.3f to %.3f s each, %.2f s in total' % (len(t), min(t), max(t), sum(t)) if t else 'no times')" "$(winpath "$1")"; }
t0=$(ms); tf app test -filter=tests/unit.tftest.hcl -junit-xml=unit.xml > "$OUT/test-unit.txt" 2>&1; TU=$?; TUMS=$(( $(ms) - t0 ))
tf app test -filter=tests/failing.tftest.hcl > "$OUT/test-failing.txt" 2>&1; TFL=$?
tf app test -filter=tests/nomockdata.tftest.hcl > "$OUT/test-nomock.txt" 2>&1; TNM=$?
{
echo "  unit.tftest.hcl (mock provider, no Docker calls): exit $TU in $TUMS ms wall clock, including the Terraform container's start; $(grep -E '^  run ' "$OUT/test-unit.txt" | sed -E 's/^ +run //; s/\.\.\. / /' | tr '\n' ',' ); $(grep -m1 -E '^(Success|Failure)!' "$OUT/test-unit.txt")"
echo "    JUnit XML: $(grep -o '<testcase ' "$OUT/app/unit.xml" 2>/dev/null | wc -l) testcase elements; $(jt "$OUT/app/unit.xml")"
echo "  failing.tftest.hcl: exit $TFL; $(grep -E '^  run ' "$OUT/test-failing.txt" | sed -E 's/^ +run //; s/\.\.\. / /' | tr '\n' ',' ); $(grep -m1 -E '^(Success|Failure)!' "$OUT/test-failing.txt")"
echo "    errors: $(grep -E '^Error: ' "$OUT/test-failing.txt" | sort | uniq -c | sed -E 's/^ +//' | tr '\n' ';')"
echo "  nomockdata.tftest.hcl (mock provider without mock_data): exit $TNM; $(grep -m1 -E '^Error: ' "$OUT/test-nomock.txt"); $(grep -m1 -oE 'driver is "[^"]*"' "$OUT/test-nomock.txt")"
} | tee "$OUT/s2.txt"
[ $TU = 0 ] && grep -q 'Success! 4 passed, 0 failed' "$OUT/s2.txt" && grep -q '4 testcase elements' "$OUT/s2.txt" \
  && ok "the mocked unit tests passed (4 runs: names, a validation rule and a precondition expected to fail, a mocked apply with an 8-character generated ID)" || bad "mocked unit tests"
[ $TFL = 1 ] && grep -q '"after_assertion_failure" pass' "$OUT/s2.txt" && grep -q '"unknown_at_plan" fail' "$OUT/s2.txt" && grep -q '"after_error" skip' "$OUT/s2.txt" \
  && grep -q 'Error: Unknown condition value' "$OUT/s2.txt" && [ $TNM = 1 ] && grep -q 'Error: Check block assertion failed' "$OUT/s2.txt" \
  && grep -qE 'driver is "[a-z0-9]{8}"' "$OUT/s2.txt" \
  && ok "a failed assertion let the next run go ahead; an unknown value in a plan-only assertion was an error and skipped the rest of the file; a check block that is a warning in plan failed the test on the mock's random string" || bad "test failure modes"

section "3. terraform test against real Docker, and a teardown that fails"
( for i in $(seq 1 300); do names; echo; sleep 0.1; done ) > "$OUT/watch.txt" 2>/dev/null & WP=$!
t0=$(ms); tf app test -filter=tests/integration.tftest.hcl -junit-xml=int.xml > "$OUT/test-int.txt" 2>&1; TI=$?; TIMS=$(( $(ms) - t0 ))
kill $WP 2>/dev/null; wait $WP 2>/dev/null
SEEN=$(grep -c 'e4-int' "$OUT/watch.txt"); AFTER=$(names)
# the same file again, while an outside container holds the volume the test created
( for i in $(seq 1 300); do if docker volume inspect e4-int-data >/dev/null 2>&1; then docker run -d --name e4-blocker --label e4=lab -v e4-int-data:/x $BB sleep 300 >/dev/null; exit; fi; sleep 0.1; done ) & BP=$!
tf app test -filter=tests/integration.tftest.hcl > "$OUT/test-int2.txt" 2>&1; TI2=$?
wait $BP 2>/dev/null
LEFT=$(names); TSTATE=$(ls "$OUT/app/.terraform/test/"*.tfstate 2>/dev/null | head -1)
TSRES=$(grep -c '"type": "docker_' "$TSTATE" 2>/dev/null)
docker rm -f e4-blocker >/dev/null 2>&1
[ -n "$TSTATE" ] && tf app destroy -auto-approve -input=false -var name=e4-int -state=".terraform/test/$(basename "$TSTATE")" > "$OUT/test-recover.txt" 2>&1; TR=$?
{
echo "  integration.tftest.hcl: exit $TI in $TIMS ms wall clock (mocked file: $TUMS ms); JUnit: $(jt "$OUT/app/int.xml"); $(grep -m1 -E '^(Success|Failure)!' "$OUT/test-int.txt"); e4-int seen in $SEEN of the 0.1 s samples; e4 objects afterwards: [${AFTER% }]"
echo "  with e4-int-data held by another container: exit $TI2; $(grep -m1 -E '^(Success|Failure)!' "$OUT/test-int2.txt")"
echo "    $(grep -m1 -E '^Error: ' "$OUT/test-int2.txt")"
echo "    $(grep -m1 -oE 'need to be cleaned up manually' "$OUT/test-int2.txt"): $(grep -E '^  - ' "$OUT/test-int2.txt" | sed 's/^ *//' | tr '\n' ' ')"
echo "    left behind: [${LEFT% }]; test state saved: ${TSTATE:+.terraform/test/$(basename "$TSTATE")} ($TSRES resource)"
echo "    blocker removed, destroy -state=that file: exit $TR, $(grep -m1 -oE 'Destroy complete.*' "$OUT/test-recover.txt"); e4 objects now: [$(names)]"
} | tee "$OUT/s3.txt"
[ $TI = 0 ] && grep -q 'Success! 2 passed, 0 failed' "$OUT/test-int.txt" && [ "$SEEN" -ge 1 ] && [ -z "${AFTER// /}" ] \
  && ok "the integration test created a real container and volume, checked the real 64-character ID, and removed both" || bad "integration test"
[ $TI2 = 1 ] && grep -q 'Failure! 2 passed, 0 failed' "$OUT/test-int2.txt" && grep -q 'docker_volume.data' "$OUT/s3.txt" && grep -q 'e4-int-data' <<<"$LEFT" \
  && [ -n "$TSTATE" ] && [ "$TSRES" = 1 ] && [ $TR = 0 ] && grep -q 'Resources: 1 destroyed' "$OUT/s3.txt" \
  && ok "a failed teardown exited 1 with every assertion passed, left the volume and a state file in .terraform/test, and that file could destroy it" || bad "failed teardown"

section "4. Conditions and check blocks in a normal plan"
tf app plan -input=false -var name=e4-p -var env=prod -var privileged=true > "$OUT/plan-pre.txt" 2>&1; PP=$?
tf app plan -input=false -var name=e4-p -var check_network=host -detailed-exitcode > "$OUT/plan-host.txt" 2>&1; PH=$?
tf app plan -input=false -var name=e4-p -var check_network=e4-missing -detailed-exitcode > "$OUT/plan-missing.txt" 2>&1; PM=$?
tf app apply -input=false -auto-approve -var name=e4-app > "$OUT/apply-app.txt" 2>&1; AA=$?
tf app plan -input=false -var name=e4-app -detailed-exitcode > "$OUT/plan-nochange.txt" 2>&1; PN=$?
mkdir -p "$OUT/nocheck"; "$PY" - "$(winpath "$OUT/app/main.tf")" "$(winpath "$OUT/nocheck/main.tf")" <<'EOF'
import re, sys
s = open(sys.argv[1]).read()
open(sys.argv[2], "w", newline="\n").write(re.sub(r'check "network_is_bridge" \{.*?\n\}\n', '', s, flags=re.S))
EOF
cp "$OUT/app/.terraform.lock.hcl" "$OUT/nocheck/"; tf nocheck init -input=false >/dev/null 2>&1
tf nocheck apply -input=false -auto-approve -var name=e4-nocheck > "$OUT/apply-nocheck.txt" 2>&1; AN=$?
tf nocheck plan -input=false -var name=e4-nocheck -detailed-exitcode > "$OUT/plan-nocheck.txt" 2>&1; PNC=$?
{
echo "  prod and privileged: exit $PP, $(grep -m1 -E '^Error: ' "$OUT/plan-pre.txt"): $(grep -m1 -oE 'Privileged containers are not allowed in prod' "$OUT/plan-pre.txt")"
echo "  check against the host network: exit $PH, $(grep -m1 -E '^Plan:' "$OUT/plan-host.txt"); $(grep -m1 -E '^Warning: ' "$OUT/plan-host.txt"), $(grep -m1 -oE 'driver is "[a-z]+"' "$OUT/plan-host.txt")"
echo "  check against a network that does not exist: exit $PM, $(grep -m1 -E '^Plan:' "$OUT/plan-missing.txt"); $(grep -m1 -E '^Warning: ' "$OUT/plan-missing.txt" | cut -c1-110)"
echo "  after an apply (exit $AA), plan -detailed-exitcode with nothing changed: exit $PN, $(grep -m1 -E '^Plan:|No changes' "$OUT/plan-nochange.txt"), $(grep -c 'will be read during apply' "$OUT/plan-nochange.txt") data source read during apply ($(grep -m1 -oE 'config will be reloaded to verify a check block' "$OUT/plan-nochange.txt"))"
echo "  control, the same configuration without the check block (apply exit $AN): exit $PNC, $(grep -m1 -E '^Plan:|No changes[^.]*' "$OUT/plan-nocheck.txt")"
} | tee "$OUT/s4.txt"
[ $PP = 1 ] && grep -q 'Privileged containers are not allowed in prod' "$OUT/s4.txt" && [ $PH = 2 ] && grep -q 'Warning: Check block assertion failed' "$OUT/s4.txt" \
  && [ $PM = 2 ] && grep -q 'network e4-missing not found' "$OUT/s4.txt" && [ $AA = 0 ] && [ $PN = 2 ] && grep -q 'Plan: 0 to add, 0 to change, 0 to destroy' "$OUT/plan-nochange.txt" \
  && [ $AN = 0 ] && [ $PNC = 0 ] \
  && ok "a precondition stopped the plan; failed checks were warnings; a check block's data source made -detailed-exitcode report 2 with nothing to change, and 0 without it" || bad "conditions and checks"

section "5. Policy on the plan: conftest and Checkov"
mkdir -p "$OUT/pol"; cp "$OUT/app/main.tf" "$OUT/app/.terraform.lock.hcl" "$OUT/pol/"; tf pol init -input=false >/dev/null 2>&1
tf pol plan -input=false -var name=e4-pol -out=good.tfplan >/dev/null 2>&1; tf pol show -json good.tfplan > "$OUT/good.json" 2>/dev/null
TF_ENV="-e TF_VAR_privileged=true" tf pol plan -input=false -var name=e4-pol -out=priv.tfplan >/dev/null 2>&1; tf pol show -json priv.tfplan > "$OUT/priv.json" 2>/dev/null
# the applied e4-app root: privileged forces a replacement
TF_ENV="-e TF_VAR_privileged=true" tf app plan -input=false -var name=e4-app -out=replace.tfplan >/dev/null 2>&1; tf app show -json replace.tfplan > "$OUT/replace.json" 2>/dev/null
mkdir -p "$OUT/prod"; cp "$OUT/app/main.tf" "$OUT/app/.terraform.lock.hcl" "$OUT/prod/"; tf prod init -input=false >/dev/null 2>&1
tf prod apply -input=false -auto-approve -var name=e4-prod -var env=prod >/dev/null 2>&1
tf prod plan -destroy -input=false -var name=e4-prod -var env=prod -out=destroy.tfplan >/dev/null 2>&1; tf prod show -json destroy.tfplan > "$OUT/destroy.json" 2>/dev/null
tf pol plan -input=false -var name=e4-pol -var privileged=true -policies=../policy/tfpolicy > "$OUT/plan-tfpolicy.txt" 2>&1; TP=$?
tf pol plan -input=false -var name=e4-pol -policies=../policy/nonexistent > "$OUT/plan-tfpolicy-bad.txt" 2>&1; TPB=$?
ct() { docker run --rm -v "$(winpath "$OUT"):/work" -w /work $CONFTEST test --no-color -p policy/${2:-rego} "$1" > "$OUT/conftest-${2:-rego}-$1.txt" 2>&1; echo $?; }
CU=$(ct good.json unknown)
CG=$(ct good.json); CP=$(ct priv.json); CD=$(ct destroy.json); CR=$(ct replace.json); NP=$(ct priv.json naive); NR=$(ct replace.json naive)
RA=$("$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); print([r['change']['actions'] for r in d['resource_changes'] if r['address']=='docker_container.app'][0])" "$(winpath "$OUT/replace.json")")
# TF_VAR_: Checkov looks the name up exactly; Python on Windows upper-cases environment names, so only there it is missed.
case "$(uname -s)" in MINGW*|MSYS*) ENVRC=0 ;; *) ENVRC=1 ;; esac
( cd "$OUT"
  "${CKV[@]}" -d app --framework terraform --external-checks-dir policy/checkov -c CKV2_E4_1 --compact --quiet --skip-download > ckv-none.txt 2>&1; echo $? > ckv-none.rc
  TF_VAR_privileged=true "${CKV[@]}" -d app --framework terraform --external-checks-dir policy/checkov -c CKV2_E4_1 --compact --quiet --skip-download > ckv-static.txt 2>&1; echo $? > ckv-static.rc
  printf 'privileged = true\n' > priv.tfvars
  "${CKV[@]}" -d app --framework terraform --var-file priv.tfvars --external-checks-dir policy/checkov -c CKV2_E4_1 --compact --quiet --skip-download > ckv-varfile.txt 2>&1; echo $? > ckv-varfile.rc
  mkdir -p deftrue; sed '/variable "privileged"/,/^}/ s/default = false/default = true/' app/main.tf > deftrue/main.tf
  "${CKV[@]}" -d deftrue --framework terraform --external-checks-dir policy/checkov -c CKV2_E4_1 --compact --quiet --skip-download > ckv-deftrue.txt 2>&1; echo $? > ckv-deftrue.rc
  "${CKV[@]}" -f priv.json --framework terraform_plan --external-checks-dir policy/checkov -c CKV2_E4_1 --compact --quiet --skip-download > ckv-plan.txt 2>&1; echo $? > ckv-plan.rc
  "${CKV[@]}" -f priv.json --framework terraform_plan --skip-download -o json > ckv-builtin.json 2>/dev/null )
{
echo "  conftest, ordinary plan: exit $CG, $(grep -m1 -E 'tests?, ' "$OUT/conftest-rego-good.json.txt")"
echo "  conftest, privileged plan in a new root (privileged set by TF_VAR_privileged): exit $CP, $(grep -m1 '^FAIL' "$OUT/conftest-rego-priv.json.txt")"
echo "  conftest, destroy plan in prod: exit $CD, $(grep '^FAIL' "$OUT/conftest-rego-destroy.json.txt" | sed 's/^FAIL - destroy.json - main - //' | tr '\n' ';')"
echo "  the same privileged change to an existing container, actions $RA: policy exit $CR; a naive policy that skips deletes: new root exit $NP, replacement exit $NR ($(grep -m1 -E 'tests?, ' "$OUT/conftest-naive-replace.json.txt"))"
echo "  Checkov static scan of the directory, not told the value (as when only terraform gets -var): exit $(cat "$OUT/ckv-none.rc"), $(grep -m1 -oE 'Passed checks: [0-9]+, Failed checks: [0-9]+' "$OUT/ckv-none.txt")"
echo "    the same static scan with TF_VAR_privileged in its environment ($(uname -s)): exit $(cat "$OUT/ckv-static.rc"), $(grep -m1 -oE 'Passed checks: [0-9]+, Failed checks: [0-9]+' "$OUT/ckv-static.txt")"
echo "    the same static scan with --var-file (privileged = true): exit $(cat "$OUT/ckv-varfile.rc"), $(grep -m1 -oE 'Passed checks: [0-9]+, Failed checks: [0-9]+' "$OUT/ckv-varfile.txt"); with the default changed to true: exit $(cat "$OUT/ckv-deftrue.rc"), $(grep -m1 -oE 'Passed checks: [0-9]+, Failed checks: [0-9]+' "$OUT/ckv-deftrue.txt")"
echo "  Checkov on the privileged plan JSON: exit $(cat "$OUT/ckv-plan.rc"), $(grep -m1 -oE 'Passed checks: [0-9]+, Failed checks: [0-9]+' "$OUT/ckv-plan.txt")"
echo "  Checkov built-in checks on the plan (no custom check): $("$PY" -c "import json,sys
try: d=json.load(open(sys.argv[1]))
except Exception: print('no JSON report'); sys.exit()
d=d if isinstance(d,dict) else (d[0] if d else {}); s=d.get('summary',d); print('passed', s.get('passed'), 'failed', s.get('failed'), 'resource_count', s.get('resource_count'))" "$(winpath "$OUT/ckv-builtin.json")")"
echo "  terraform plan -policies (Terraform Policy, GA in 1.17.0) with a privileged container, no tfpolicy plugin installed: exit $TP, $(grep -m1 -E '^Error: ' "$OUT/plan-tfpolicy.txt"): $(tr -s '\n' ' ' < "$OUT/plan-tfpolicy.txt" | grep -m1 -oE 'exec: "tfpolicy-plugin": executable file not found in \$PATH'); $(grep -m1 -E '^Plan:' "$OUT/plan-tfpolicy.txt")"
echo "    -policies naming a directory that does not exist: exit $TPB, $(grep -m1 -E '^Error: ' "$OUT/plan-tfpolicy-bad.txt")"
echo "  two rules on hostname, unknown at plan (conftest exit $CU): $(grep '^FAIL' "$OUT/conftest-unknown-good.json.txt" | sed 's/^FAIL - good.json - main - //' | tr '\n' ';'); $(grep -m1 -E 'tests?, ' "$OUT/conftest-unknown-good.json.txt")"
echo "  in the plan JSON, docker_container.app: $("$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); c=[r for r in d['resource_changes'] if r['address']=='docker_container.app'][0]['change']; u=[k for k,v in c['after_unknown'].items() if v is True]; print(len(u), 'attributes unknown at plan time, id among them:', 'id' in u, '| id in after:', 'id' in c['after'])" "$(winpath "$OUT/good.json")")"
} | tee "$OUT/s5.txt"
[ "$CG" = 0 ] && [ "$CP" = 1 ] && grep -q 'privileged containers are not allowed' "$OUT/s5.txt" && [ "$CD" = 1 ] && [ "$CR" = 1 ] && [ "$NP" = 1 ] && [ "$NR" = 0 ] && grep -q "\['delete', 'create'\]" "$OUT/s5.txt" && grep -q 'docker_volume.data: the plan deletes a resource in prod' "$OUT/s5.txt" \
  && [ "$(cat "$OUT/ckv-none.rc")" = 0 ] && grep -q 'Passed checks: 1, Failed checks: 0' "$OUT/ckv-none.txt" && [ "$(cat "$OUT/ckv-static.rc")" = $ENVRC ] && [ "$(cat "$OUT/ckv-plan.rc")" = 1 ] && grep -q 'Passed checks: 0, Failed checks: 1' "$OUT/ckv-plan.txt" \
  && grep -q 'id among them: True | id in after: False' "$OUT/s5.txt" && [ "$CU" = 1 ] && grep -q 'rule B (value missing) fired' "$OUT/s5.txt" && ! grep -q 'rule A' "$OUT/s5.txt" \
  && [ "$(cat "$OUT/ckv-varfile.rc")" = 1 ] && [ "$(cat "$OUT/ckv-deftrue.rc")" = 1 ] && grep -q 'built-in checks on the plan (no custom check): passed 0 failed 0' "$OUT/s5.txt" \
  && ok "conftest denied the privileged plan, the replacement and the prod destroy, while a policy that skipped deletes passed the replacement; Checkov's static scan, when nobody gave it the value, passed what the plan scan caught; on an unknown value a present-and-bad rule stayed silent and a missing-value rule fired" || bad "policy"
[ $TP = 0 ] && grep -q 'Error: Failed to connect to policy engine' "$OUT/s5.txt" && grep -q '"tfpolicy-plugin": executable file not found' "$OUT/s5.txt" && grep -q 'Plan: 2 to add' "$OUT/plan-tfpolicy.txt" && [ $TPB = 1 ] \
  && ok "terraform plan -policies printed an error when the policy plugin was missing, yet planned the privileged container and exited 0 (a bad path did exit 1)" || bad "native policy without its plugin"

section "6. OpenTofu on the same configuration, tests and state"
mkdir -p "$OUT/tofu"; cp "$OUT/app/main.tf" "$OUT/tofu/"; cp -r "$OUT/app/tests" "$OUT/tofu/"
to tofu init -input=false > "$OUT/tofu-init.txt" 2>&1; TOI=$?
t0=$(ms); to tofu test > "$OUT/tofu-test.txt" 2>&1; TOT=$?; TOMS=$(( $(ms) - t0 ))
cat > "$OUT/tofu/tests/portable.tftest.hcl" <<'EOF'
variables {
  name = "e4-port"
}

run "creates" {
  command = apply
}

run "same_container_via_variable" {
  command = plan
  variables {
    expected = run.creates.container_id
  }
  assert {
    condition     = output.container_id == var.expected
    error_message = "the container was replaced"
  }
}
EOF
to tofu test -filter=tests/portable.tftest.hcl > "$OUT/tofu-portable.txt" 2>&1; TOP=$?
{ echo "$MOCK"; cat <<'EOF'

override_resource {
  target = docker_container.app
  values = {
    network_data = [{ network_name = "bridge" }]
  }
}

run "plan_with_override" {
  command = plan
  assert {
    condition     = docker_container.app.name == "e4-unit"
    error_message = "wrong container name"
  }
}
EOF
} > "$OUT/tofu/tests/override.tftest.hcl"
to tofu test -filter=tests/override.tftest.hcl > "$OUT/tofu-override.txt" 2>&1; TOO=$?
cp "$OUT/tofu/tests/override.tftest.hcl" "$OUT/app/tests/"; tf app test -filter=tests/override.tftest.hcl > "$OUT/tf-override.txt" 2>&1; TFO=$?
mkdir -p "$OUT/rv"; printf 'terraform {\n  required_version = ">= 1.17.0"\n}\noutput "x" {\n  value = 1\n}\n' > "$OUT/rv/main.tf"
to rv init -input=false > "$OUT/rv-tofu.txt" 2>&1; RVO=$?; tf rv init -input=false > "$OUT/rv-tf.txt" 2>&1; RVT=$?
cp "$OUT/tofu/tests/portable.tftest.hcl" "$OUT/app/tests/"; tf app test -filter=tests/portable.tftest.hcl > "$OUT/tf-portable.txt" 2>&1; TFP=$?
res() { grep -E '^  run ' "$1" | sed -E 's/^ +run //; s/\.\.\. / /' | tr '\n' ',' ; }
{
echo "  tofu init: exit $TOI; $(grep -m1 -oE 'Installed kreuzwerker/docker[^)]*\)' "$OUT/tofu-init.txt"); lock file: $(grep '^provider' "$OUT/tofu/.terraform.lock.hcl"), $(grep -c '"h1:' "$OUT/tofu/.terraform.lock.hcl") h1 and $(grep -c '"zh:' "$OUT/tofu/.terraform.lock.hcl") zh hashes (Terraform's: $(grep -c '"h1:' "$OUT/app/.terraform.lock.hcl") and $(grep -c '"zh:' "$OUT/app/.terraform.lock.hcl"))"
echo "  tofu test on the four Terraform test files: exit $TOT in $TOMS ms; $(grep -m1 -E '^(Success|Failure)!' "$OUT/tofu-test.txt")"
echo "    runs: $(res "$OUT/tofu-test.txt")"
echo "    errors: $(grep -E '^Error: ' "$OUT/tofu-test.txt" | sort | uniq -c | sed -E 's/^ +//' | tr '\n' ';')"
echo "    $(grep -m1 -E 'self.network_data is' "$OUT/tofu-test.txt" | sed 's/^[ │]*//'); $(grep -E 'There is no (variable named|managed resource) "[a-z_]+"' "$OUT/tofu-test.txt" | sed 's/^[ │]*//' | sort -u | tr '\n' ' '); mock driver under tofu: $(grep -m1 -oE 'driver is "[^"]*"' "$OUT/tofu-test.txt")"
echo "  a file-level override_resource setting only network_name: tofu exit $TOO, $(grep -m1 -E '^Error: ' "$OUT/tofu-override.txt"): $(tr -s '\n' ' ' < "$OUT/tofu-override.txt" | grep -m1 -oE 'attributes [^.]* are required'); terraform exit $TFO, $(grep -m1 -E '^(Success|Failure)!' "$OUT/tf-override.txt")"
echo "  required_version = \">= 1.17.0\": tofu init exit $RVO, $(grep -m1 -E '^Error: ' "$OUT/rv-tofu.txt"); terraform init exit $RVT"
echo "  a portable file (the earlier run's output passed through variables): tofu exit $TOP, $(grep -m1 -E '^(Success|Failure)!' "$OUT/tofu-portable.txt"); terraform exit $TFP, $(grep -m1 -E '^(Success|Failure)!' "$OUT/tf-portable.txt")"
} | tee "$OUT/s6.txt"
# one state, both tools
mkdir -p "$OUT/shared"; cp "$OUT/app/main.tf" "$OUT/shared/"
tf shared init -input=false >/dev/null 2>&1; tf shared apply -input=false -auto-approve -var name=e4-shared > "$OUT/sh-tf-apply.txt" 2>&1; SA=$?
st() { "$PY" -c "import json,sys; d=json.load(open(sys.argv[1])); p=sorted({r['provider'] for r in d['resources']}); print('terraform_version', d['terraform_version'], '| serial', d['serial'], '| provider', ','.join(p))" "$(winpath "$OUT/shared/terraform.tfstate")"; }
S1=$(st)
to shared init -input=false > "$OUT/sh-to-init.txt" 2>&1; LOCK1=$(grep '^provider' "$OUT/shared/.terraform.lock.hcl")
to shared plan -input=false -var name=e4-shared -detailed-exitcode > "$OUT/sh-to-plan.txt" 2>&1; SP=$?
to shared apply -input=false -auto-approve -var name=e4-shared > "$OUT/sh-to-apply.txt" 2>&1; S2=$(st)
tf shared plan -input=false -var name=e4-shared > "$OUT/sh-tf-plan-nolock.txt" 2>&1; SPN=$?
tf shared init -input=false > "$OUT/sh-tf-init2.txt" 2>&1; LOCK2=$(grep '^provider' "$OUT/shared/.terraform.lock.hcl")
tf shared plan -input=false -var name=e4-shared > "$OUT/sh-tf-plan2.txt" 2>&1
tf shared apply -input=false -auto-approve -var name=e4-shared > "$OUT/sh-tf-apply2.txt" 2>&1; S3=$(st)
{
echo "  Terraform applies (exit $SA): $S1"
echo "    tofu init: $(grep -m1 -oE 'OpenTofu has made some changes to the provider dependency selections' "$OUT/sh-to-init.txt"); lock file now: $LOCK1"
echo "    tofu plan -detailed-exitcode on that state: exit $SP, $(grep -m1 -E '^Plan:|No changes' "$OUT/sh-to-plan.txt"); tofu apply: $(grep -m1 -oE 'Apply complete.*' "$OUT/sh-to-apply.txt") $S2"
echo "    Terraform plan without init: exit $SPN, $(grep -m1 -E '^Error: ' "$OUT/sh-tf-plan-nolock.txt"); after terraform init: $(grep -m1 -oE 'Terraform has made some changes to the provider dependency selections' "$OUT/sh-tf-init2.txt"), lock file: $LOCK2; Terraform plan on the tofu-written state: $(grep -m1 -E '^Plan:|No changes' "$OUT/sh-tf-plan2.txt")"
echo "    Terraform apply: $(grep -m1 -oE 'Apply complete.*' "$OUT/sh-tf-apply2.txt") $S3"
} | tee -a "$OUT/s6.txt"
[ $TOI = 0 ] && grep -q 'registry.opentofu.org/kreuzwerker/docker' "$OUT/s6.txt" && [ $TOT = 1 ] && grep -q 'There is no variable named "run"' "$OUT/s6.txt" \
  && grep -q 'self.network_data is empty list of object' "$OUT/s6.txt" && [ $TOP = 0 ] && [ $TFP = 0 ] && [ $TOO = 1 ] && grep -q 'Invalid mock/override field' "$OUT/s6.txt" && [ $TFO = 0 ] \
  && ok "OpenTofu installed the same provider from its own registry; Terraform's test files failed under tofu (mock values at plan time, run outputs in asserts), a portable file passed under both" || bad "OpenTofu tests"
grep -q 'registry.terraform.io/kreuzwerker/docker' <<<"$S1" && grep -q 'registry.opentofu.org' <<<"$LOCK1" && grep -q 'Plan: 0 to add, 0 to change, 0 to destroy' "$OUT/sh-to-plan.txt" && grep -q 'Inconsistent dependency lock file' "$OUT/s6.txt" \
  && grep -q 'terraform_version 1.13.9' <<<"$S2" && grep -q 'registry.opentofu.org/kreuzwerker/docker' <<<"$S2" && [ $SPN = 1 ] \
  && grep -q 'terraform_version 1.17.1' <<<"$S3" && grep -q 'registry.terraform.io/kreuzwerker/docker' <<<"$S3" \
  && grep -q 'registry.terraform.io' <<<"$LOCK2" && grep -q 'Plan: 0 to add, 0 to change, 0 to destroy' "$OUT/sh-tf-plan2.txt" \
  && ok "both tools read each other's state and planned no resource change; each rewrote the provider address and terraform_version field to its own, and each rewrote the lock file's provider entry" || bad "shared state"

section "7. OpenTofu state encryption and .tofu files"
ENC='variable "passphrase" {
  type      = string
  sensitive = true
}

terraform {
  encryption {
    key_provider "pbkdf2" "lab" {
      passphrase = var.passphrase
    }
    method "aes_gcm" "lab" {
      keys = key_provider.pbkdf2.lab
    }
    state {
      method   = method.aes_gcm.lab
      enforced = true
    }
    plan {
      method   = method.aes_gcm.lab
      enforced = true
    }
  }
}'
mkdir -p "$OUT/enc"; cp "$OUT/app/main.tf" "$OUT/enc/"; echo "$ENC" > "$OUT/enc/encryption.tofu"
to enc init -input=false >/dev/null 2>&1; to enc apply -input=false -auto-approve -var name=e4-enc > "$OUT/enc-apply.txt" 2>&1; EA=$?
EK=$("$PY" -c "import json,sys,base64; d=json.load(open(sys.argv[1])); print('top-level keys', sorted(d), '| key provider metadata', base64.b64decode(list(d['meta'].values())[0]).decode())" "$(winpath "$OUT/enc/terraform.tfstate")")
TF_ENV="-e TF_VAR_passphrase=a-wrong-passphrase-0000" to enc plan -input=false -var name=e4-enc > "$OUT/enc-wrong.txt" 2>&1; EW=$?
tf enc init -input=false > "$OUT/enc-tf-init.txt" 2>&1; ETI=$?; tf enc plan -input=false -var name=e4-enc > "$OUT/enc-tf.txt" 2>&1; ET=$?
# migrating the shared, plaintext state
to shared init -input=false >/dev/null 2>&1; echo "$ENC" > "$OUT/shared/encryption.tofu"
to shared init -input=false > "$OUT/mig-init0.txt" 2>&1; MI0=$?
to shared plan -input=false -var name=e4-shared > "$OUT/mig-nofallback.txt" 2>&1; MN=$?
echo "$ENC" | "$PY" -c "import sys; s=sys.stdin.read(); s=s.replace('    method \"aes_gcm\"', '    method \"unencrypted\" \"migrate\" {}\n    method \"aes_gcm\"', 1); s=s.replace('''      method   = method.aes_gcm.lab
      enforced = true
    }
    plan''', '''      method = method.aes_gcm.lab
      fallback {
        method = method.unencrypted.migrate
      }
    }
    plan''', 1); sys.stdout.write(s)" > "$OUT/shared/encryption.tofu"
to shared init -input=false > "$OUT/mig-init.txt" 2>&1
to shared apply -input=false -auto-approve -var name=e4-shared > "$OUT/mig-apply.txt" 2>&1; MA=$?
# .tofu files: tofu reads x.tofu instead of x.tf; terraform ignores .tofu
mkdir -p "$OUT/ext"; printf 'output "who" {\n  value = "x.tf"\n}\n' > "$OUT/ext/x.tf"; printf 'output "who" {\n  value = "x.tofu"\n}\n' > "$OUT/ext/x.tofu"
tf ext init -input=false >/dev/null 2>&1; tf ext apply -auto-approve > "$OUT/ext-tf.txt" 2>&1; rm -rf "$OUT/ext/terraform.tfstate" "$OUT/ext/.terraform"
to ext init -input=false >/dev/null 2>&1; to ext apply -auto-approve > "$OUT/ext-to.txt" 2>&1
to tofu plan -input=false -var name=e4-x -exclude=docker_container.app > "$OUT/exclude.txt" 2>&1; EX=$?
tf app plan -input=false -var name=e4-app -exclude=docker_container.app > "$OUT/exclude-tf.txt" 2>&1; EXT=$?
{
echo "  tofu apply with encryption (exit $EA): $(grep -m1 -oE 'Apply complete.*' "$OUT/enc-apply.txt"); the container name appears $(grep -c 'e4-enc' "$OUT/enc/terraform.tfstate") times in the state file"
echo "    $EK"
echo "    wrong passphrase: exit $EW, $(grep -A3 'Error message' "$OUT/enc-wrong.txt" | tr -s ' \n' ' ' | cut -c1-230)"
echo "    Terraform on that root: init exit $ETI, $(grep -m1 -E '^Error' "$OUT/enc-tf-init.txt"); plan exit $ET, $(grep -A1 'Error message' "$OUT/enc-tf.txt" | tr -s ' \n' ' ' | cut -c1-150)"
echo "  encryption added to the shared plaintext state, no fallback: init exit $MI0, $(grep -m1 -E '^Error' "$OUT/mig-init0.txt"); plan exit $MN, $(grep -A1 'Error message' "$OUT/mig-nofallback.txt" | tr -s ' \n' ' ' | cut -c1-140)"
echo "    with an unencrypted fallback: $(grep -m1 -oE 'Warning: Unencrypted method configured' "$OUT/mig-init.txt"); apply exit $MA; state: $(head -c 12 "$OUT/shared/terraform.tfstate"), e4-shared appears $(grep -c 'e4-shared' "$OUT/shared/terraform.tfstate") times; backup: $(head -c 12 "$OUT/shared/terraform.tfstate.backup" 2>/dev/null), $(grep -c 'e4-shared' "$OUT/shared/terraform.tfstate.backup" 2>/dev/null) times"
echo "  x.tf and x.tofu side by side: Terraform output $(grep -m1 -oE 'who = "[^"]+"' "$OUT/ext-tf.txt"), tofu output $(grep -m1 -oE 'who = "[^"]+"' "$OUT/ext-to.txt")"
echo "  tofu plan -exclude=docker_container.app: exit $EX, $(grep -m1 -E '^Plan:|No changes' "$OUT/exclude.txt") ($(grep -c 'will be created' "$OUT/exclude.txt") resource to create: $(grep -oE '# [a-z_.]+ will be created' "$OUT/exclude.txt" | tr '\n' ' ')); terraform plan with the same flag: exit $EXT, $(grep -m1 -oE 'flag provided but not defined: -exclude' "$OUT/exclude-tf.txt")"
} | tee "$OUT/s7.txt"
[ $EA = 0 ] && grep -q "the container name appears 0 times" "$OUT/s7.txt" && grep -q "top-level keys \['encrypted_data', 'encryption_version', 'lineage', 'meta', 'serial'\] |" "$OUT/s7.txt" && [ $EW = 1 ] && grep -q 'message authentication failed' "$OUT/s7.txt" \
  && [ $ET = 1 ] && grep -q 'does not have a "version" attribute' "$OUT/s7.txt" \
  && ok "OpenTofu encrypted the whole state (no resources or outputs keys, the name absent; serial and lineage left); a wrong passphrase failed authentication; Terraform could not read it" || bad "state encryption"
[ $MI0 = 1 ] && [ $MN = 1 ] && grep -q 'unencrypted payload' "$OUT/s7.txt" && [ $MA = 0 ] && grep -q 'e4-shared appears 0 times; backup' "$OUT/s7.txt" \
  && grep -q 'Terraform output who = "x.tf", tofu output who = "x.tofu"' "$OUT/s7.txt" && [ $EX = 0 ] && grep -q 'Plan: 1 to add' "$OUT/exclude.txt" && grep -q 'docker_volume.data will be created' "$OUT/exclude.txt" && [ $EXT = 1 ] && grep -q 'flag provided but not defined: -exclude' "$OUT/s7.txt" \
  && ok "a plaintext state needed an unencrypted fallback to migrate; x.tofu replaced x.tf for tofu only; -exclude exists only in tofu" || bad "migration, .tofu, -exclude"

# leave nothing applied
tf app destroy -auto-approve -input=false -var name=e4-app >/dev/null 2>&1; tf nocheck destroy -auto-approve -input=false -var name=e4-nocheck >/dev/null 2>&1
tf prod destroy -auto-approve -input=false -var name=e4-prod -var env=prod >/dev/null 2>&1
to shared destroy -auto-approve -input=false -var name=e4-shared >/dev/null 2>&1; to enc destroy -auto-approve -input=false -var name=e4-enc >/dev/null 2>&1
printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
