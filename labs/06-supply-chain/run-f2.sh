#!/usr/bin/env bash
# F2 lab: what a static IaC scan can and cannot see, and how gates and suppressions behave.
#
#   Part 1  Checkov on eleven ways to open SSH (port 22) to 0.0.0.0/0, from a literal to a public module
#   Part 2  The same cases as a Terraform plan JSON (offline AWS provider), for the ones the source scan missed
#   Part 3  Severity gates: --hard-fail-on HIGH when built-in checks carry no severity
#   Part 4  Suppressions: a skip without a reason, and a CI lint that refuses it
#   Part 5  Trivy config (pinned by digest) on the same cases and on F8's inputs
#   Part 6  Conftest: the hostPath rule in Rego, with unit tests (conftest verify)
#
# Needs: the repo .venv with Checkov 3.4.5, Docker, terraform (Part 2; skipped if missing), internet
# (module downloads, the Trivy checks bundle, the AWS provider). About 6 minutes. Output: out/f2*.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export NO_COLOR=1 PYTHONIOENCODING=utf-8 MSYS_NO_PATHCONV=1
if [ -x ../../.venv/bin/python ]; then PY=../../.venv/bin/python
elif [ -x ../../.venv/Scripts/python.exe ]; then PY=../../.venv/Scripts/python.exe
else PY=python3; fi
TRIVY=aquasec/trivy@sha256:8f6bb947dbc528902e11f2f5be52f7b519f6a39d5d148f41166f2040499768fb       # 0.76.2
CONFTEST=openpolicyagent/conftest@sha256:0e77cdf7c1fcde035f3c579e4aaa6664ee2a8be5777eaa9af9f520cdd02280c0  # v0.71.1
AWS_PROVIDER=6.74.0
C=f2/cases
SRC="$(pwd -W 2>/dev/null || pwd)"   # Docker Desktop on Windows needs a Windows path for bind mounts
banner() { printf '\n========== %s ==========\n' "$*"; }
probe() { "$PY" f2/probe.py "$@"; }
mkdir -p out

banner "Part 1: Checkov on the source (HCL)"
"$PY" -m checkov.main --version
probe caught "01 literal 0.0.0.0/0"            $C/01-literal
probe caught "02 variable default"             $C/02-var-default
probe caught "03 terraform.tfvars"             $C/03-tfvars
probe missed "04 prod.tfvars, no flag"         $C/04-var-file
probe caught "04 prod.tfvars, --var-file"      $C/04-var-file --var-file $C/04-var-file/prod.tfvars
probe missed "05 only in TF_VAR, unset"        $C/05-env-only
# Checkov strips TF_VAR_ and looks the rest up by exact name. Python on Windows upper-cases every environment variable
# name, so there the lookup fails and the value is missed; on Linux and macOS, and so in most CI, it is caught.
case "$(uname -s)" in MINGW*|MSYS*) env05=missed ;; *) env05=caught ;; esac
TF_VAR_ssh_cidr=0.0.0.0/0 probe $env05 "05 TF_VAR_ssh_cidr set" $C/05-env-only
probe caught "06 local module"                 $C/06-local-module
probe caught "07 conditional local"            $C/07-conditional
probe missed "08 dynamic block"                $C/08-dynamic
probe caught "09 separate ingress-rule res."   $C/09-separate-rule
probe missed "10 registry module, no download" $C/10-registry-module
echo "--- 10 with --download-external-modules: a failed download is only a log warning ---"
rm -rf out/f2-modules
ok=""
for i in $(seq 1 25); do
  line=$(probe missed "10 registry module, download #$i" $C/10-registry-module \
           --download-external-modules true --external-modules-download-path ../../../out/f2-modules) \
    || { echo "$line"; exit 1; }
  echo "$line"
  case "$line" in *"resources 0 "*) sleep 4 ;; *) ok=1; break ;; esac
done
[ -n "$ok" ] || { echo "module download failed 25 times; check the network" >&2; exit 1; }
rm -rf $C/10-registry-module/.external_modules

banner "Part 2: Checkov on the plan JSON"
if command -v terraform >/dev/null; then
  M=out/tf-mirror/registry.terraform.io/hashicorp/aws
  case "$(uname -s)" in
    Linux) OSARCH=linux_amd64 ;;
    Darwin) OSARCH=darwin_$(uname -m | sed s/x86_64/amd64/) ;;
    *) OSARCH=windows_amd64 ;;
  esac
  Z=$M/terraform-provider-aws_${AWS_PROVIDER}_${OSARCH}.zip
  if [ ! -s "$Z" ]; then
    # Fetched over IPv4 with resume: the authoring machine's IPv6 path resets long downloads.
    mkdir -p $M; B=https://releases.hashicorp.com/terraform-provider-aws/$AWS_PROVIDER
    curl -4 -fsS --retry 5 -o out/aws_SHA256SUMS "$B/terraform-provider-aws_${AWS_PROVIDER}_SHA256SUMS"
    for i in 1 2 3 4 5 6; do curl -4 -fsS --retry 5 -C - -o "$Z" "$B/$(basename "$Z")" && break; sleep 2; done
    want=$(grep "$(basename "$Z")" out/aws_SHA256SUMS | cut -d' ' -f1); got=$(sha256sum "$Z" | cut -d' ' -f1)
    [ "$want" = "$got" ] || { echo "provider checksum mismatch" >&2; rm -f "$Z"; exit 1; }
    echo "provider zip checksum matches SHA256SUMS (the GPG signature on SHA256SUMS is not checked here)"
  fi
  MIRROR="$(cd out/tf-mirror && (pwd -W 2>/dev/null || pwd))"
  plan_case() { # plan_case <case> [plan args...]
    local c=$1; shift; local d=out/f2-plan/$c
    rm -rf "$d"; mkdir -p "$d"; cp $C/$c/main.tf f2/provider.tf "$d/"
    # init fetches modules from the registry; retried for the same connection resets as Part 1.
    (cd "$d" && for i in 1 2 3 4 5 6 7 8; do
        terraform init -input=false -no-color -plugin-dir="$MIRROR" >init.log 2>&1 && break
        [ "$i" = 8 ] && exit 1; sleep 4
      done \
      && terraform plan -input=false -no-color -out=p.tfplan "$@" >plan.log 2>&1 \
      && terraform show -json p.tfplan >plan.json) || { tail -5 "$d"/*.log; exit 1; }
  }
  terraform version | sed -n 1p
  cp $C/04-var-file/prod.tfvars out/f2-prod.tfvars
  plan_case 04-var-file -var-file=../../f2-prod.tfvars
  probe caught "04 plan with -var-file"          out/f2-plan/04-var-file/plan.json
  TF_VAR_ssh_cidr=0.0.0.0/0 plan_case 05-env-only
  probe caught "05 plan with TF_VAR_ssh_cidr"    out/f2-plan/05-env-only/plan.json
  plan_case 08-dynamic
  probe caught "08 plan, dynamic block"          out/f2-plan/08-dynamic/plan.json
  plan_case 10-registry-module
  probe caught "10 plan, registry module"        out/f2-plan/10-registry-module/plan.json
else
  echo "terraform not found: Part 2 skipped"
fi

banner "Part 3: severity gates"
gate() { set +e; "$PY" -m checkov.main "$@" >/dev/null 2>&1; local rc=$?; set -e; echo "exit $rc  checkov $*"; }
"$PY" f2/severities.py "$PY" iac/terraform
gate -d iac/terraform --framework terraform
gate -d iac/terraform --framework terraform --hard-fail-on HIGH
gate -d iac/terraform --framework terraform --soft-fail-on LOW
gate -d iac/terraform --framework terraform --hard-fail-on HIGH,CKV_AWS_24
gate -f iac/k8s/deployment.yaml --framework kubernetes --hard-fail-on HIGH
gate -f iac/k8s/deployment.yaml --framework kubernetes --external-checks-dir iac/checkov-custom --hard-fail-on HIGH

banner "Part 4: suppressions"
probe missed "11 skip with no reason"          $C/11-skip-no-reason
if bash f2/lint-skips.sh $C/11-skip-no-reason; then echo "UNEXPECTED: lint passed" >&2; exit 1; fi
bash f2/lint-skips.sh iac/terraform-skip

banner "Part 5: Trivy config"
trivy() { docker run --rm -v "$SRC:/src:ro" -v f2-trivy-cache:/root/.cache/trivy "$@"; }
tv() { # tv <expect> <label> <case> [docker args...] [-- trivy args...]
  local e=$1 l=$2 c=$3; shift 3; local da=() ta=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do da+=("$1"); shift; done
  [ $# -gt 0 ] && shift
  ta=("$@")
  trivy "${da[@]}" "$TRIVY" config --quiet --format json "${ta[@]}" "/src/$C/$c" \
    | "$PY" f2/trivyprobe.py "$e" "$l" AWS-0107
}
trivy "$TRIVY" --version | sed -n 1p
tv caught "01 literal"                         01-literal
tv caught "02 variable default"                02-var-default
tv missed "03 terraform.tfvars"                03-tfvars
tv missed "04 prod.tfvars, no flag"            04-var-file
tv caught "04 prod.tfvars, --tf-vars"          04-var-file -- --tf-vars /src/$C/04-var-file/prod.tfvars
tv missed "05 only in TF_VAR, unset"           05-env-only
tv caught "05 TF_VAR_ssh_cidr set"             05-env-only -e TF_VAR_ssh_cidr=0.0.0.0/0
tv caught "06 local module"                    06-local-module
tv caught "07 conditional local"               07-conditional
tv caught "08 dynamic block"                   08-dynamic
tv caught "09 separate ingress-rule res."      09-separate-rule
tv caught "10 registry module (downloaded)"    10-registry-module
tv caught "11 Checkov skip comment"            11-skip-no-reason
echo "--- F8's inputs: does Trivy see what Checkov needed custom rules for? ---"
for d in iac/k8s iac/docker; do
  trivy "$TRIVY" config --quiet --format json "/src/$d" | "$PY" f2/trivyprobe.py list "$d"
done

banner "Part 6: Conftest (Rego)"
docker run --rm -v "$SRC:/project" -w /project "$CONFTEST" verify -p f2/rego --no-color
set +e
docker run --rm -v "$SRC:/project" -w /project "$CONFTEST" test -p f2/rego --no-color iac/k8s/deployment.yaml
rc=$?
set -e
[ $rc -ne 0 ] || { echo "UNEXPECTED: conftest passed the hostPath Deployment" >&2; exit 1; }
echo "(failed as expected, exit $rc)"
banner "F2 lab: all results as expected"
