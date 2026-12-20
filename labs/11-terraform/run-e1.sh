#!/usr/bin/env bash
# E1 lab: Terraform core, measured. Terraform runs from the pinned hashicorp/terraform image, with the
# Docker socket mounted so the Docker provider can create real containers and networks on this machine.
# Sections: init and the lock file, the provider plugin protocol, the dependency graph, "known after
# apply", plan's three inputs (configuration, state, real world) and drift, parallelism, count versus
# for_each, replacement order, and stale saved plans. Needs Docker, and Python 3 for reading plan JSON
# and logs (the handbook's .venv is used when present). Destroys what it creates (KEEP=1 keeps the work
# folder's state and resources).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
IMG=hashicorp/terraform:1.17.1
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/e1-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
# tf DIR ARGS...: terraform in DIR (a folder under $OUT), as a fresh container each time.
# CHECKPOINT_DISABLE=1 stops Terraform's version check over the network, which would add to timings.
tf() { local d=$1; shift
  docker run --rm -v "$(winpath "$OUT/$d"):/work" -w /work -v /var/run/docker.sock:/var/run/docker.sock \
    -v e1-plugin-cache:/plugins -e TF_PLUGIN_CACHE_DIR=/plugins -e TF_IN_AUTOMATION=1 -e CHECKPOINT_DISABLE=1 ${TF_ENV:-} \
    $IMG "$@" -no-color; }
ms() { echo $(( $(date +%s%N) / 1000000 )); }
cleanup() {
  if [ "${KEEP:-0}" != 1 ]; then
    for d in stack keys replace par par20 chain; do [ -f "$OUT/$d/terraform.tfstate" ] && tf $d destroy -auto-approve >/dev/null 2>&1; done
    docker rm -f $(docker ps -aq --filter label=e1=lab) >/dev/null 2>&1
    docker network rm $(docker network ls -q --filter label=e1=lab) >/dev/null 2>&1
  fi; true; }
trap cleanup EXIT
for d in stack keys replace; do mkdir -p "$OUT/$d"; cp "$HERE/e1-$d/main.tf" "$OUT/$d/"; done

section "0. Versions"
docker pull -q $IMG >/dev/null
echo "  image $IMG, digest $(docker image inspect $IMG --format '{{index .RepoDigests 0}}' | cut -d@ -f2 | cut -c1-19)..."
V=$(tf stack version -json | tr -d ' \n')
echo "  terraform $(echo "$V" | grep -o '"terraform_version":"[^"]*' | cut -d'"' -f4) on $(echo "$V" | grep -o '"platform":"[^"]*' | cut -d'"' -f4)"
[[ "$V" == *'"terraform_version":"1.17.1"'* ]] && ok "Terraform 1.17.1 (linux_amd64 in the container)" || bad "terraform version"

section "1. init and the dependency lock file"
tf stack init -input=false > "$OUT/init.txt" 2>&1
grep -E 'Installed|Using previously' "$OUT/init.txt" | sed 's/^/  /'
hashes() { "$PY" - "$(winpath "$OUT/stack/.terraform.lock.hcl")" <<'PY'
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
for m in re.finditer(r'provider "([^"]+)" \{\s*version\s*=\s*"([^"]+)"(.*?)\n\}', s, re.S):
    body = m.group(3)
    print(f"{m.group(1).split('/',1)[1]} {m.group(2)}: h1={body.count('\"h1:')} zh={body.count('\"zh:')}")
PY
}
hashes | sed 's/^/  lock: /' | tee "$OUT/s1a.txt"
echo "  the configuration requires $(tf stack providers 2>/dev/null | grep -c 'provider\[') providers; installed under .terraform/providers: $(docker run --rm -v "$(winpath "$OUT/stack"):/w" --entrypoint sh $IMG -c 'find /w/.terraform/providers -mindepth 4 -maxdepth 4 | sed "s|/w/.terraform/providers/||"' | tr '\n' ' ')"
tf stack providers lock -platform=linux_amd64 -platform=windows_amd64 -platform=darwin_arm64 > "$OUT/lock.txt" 2>&1
hashes | sed 's/^/  after providers lock for 3 platforms: /' | tee "$OUT/s1b.txt"
# tamper: replace random's hashes with a wrong one, then init again (without the plugin cache)
cp "$OUT/stack/.terraform.lock.hcl" "$OUT/lock.good"
"$PY" - "$(winpath "$OUT/stack/.terraform.lock.hcl")" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p, encoding="utf-8").read()
s = re.sub(r'(provider "registry.terraform.io/hashicorp/random" \{.*?hashes = \[)(.*?)(\])', lambda m: m.group(1) + '\n    "h1:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",\n  ' + m.group(3), s, flags=re.S)
open(p, "w", encoding="utf-8", newline="\n").write(s)
PY
TF_ENV="-e TF_PLUGIN_CACHE_DIR=" tf stack init -input=false > "$OUT/tamper.txt" 2>&1; TRC=$?
grep -E 'Error|checksum|does not match|match any' "$OUT/tamper.txt" | head -3 | cut -c1-220 | sed 's/^/  tampered lock: /'
cp "$OUT/lock.good" "$OUT/stack/.terraform.lock.hcl"; tf stack init -input=false > "$OUT/restore.txt" 2>&1; RRC=$?
echo "  tampered init exit $TRC; after restoring the lock file, init exit $RRC" | tee "$OUT/s1c.txt"
[ "$(grep -c ': h1=1 zh=1[0-9]' "$OUT/s1a.txt")" = 3 ] && [ "$(grep -c ': h1=3 zh=1[0-9]' "$OUT/s1b.txt")" = 3 ] \
  && [ "$(grep -o 'zh=[0-9]*' "$OUT/s1a.txt")" = "$(grep -o 'zh=[0-9]*' "$OUT/s1b.txt")" ] && [ $TRC -ne 0 ] && grep -q "doesn't match any of the" "$OUT/tamper.txt" && grep -q "checksums previously recorded in the dependency lock file" "$OUT/tamper.txt" && [ $RRC = 0 ] \
  && ok "the lock file pinned each provider with one h1 hash (the installed package) and the zh hashes of every release zip; providers lock added an h1 per platform; a wrong recorded hash made init fail, the restored file worked" || bad "lock file"

section "2. The provider plugin protocol"
TF_ENV="-e TF_LOG=DEBUG" tf stack plan -input=false > "$OUT/plan-debug.txt" 2>&1
"$PY" - "$(winpath "$OUT/plan-debug.txt")" <<'PY' | tee "$OUT/s2.txt"
import re, sys
starts, proto, phase, phases, pending, overlaps, rpcs = {}, {}, "before the validate graph", {}, None, 0, {}
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    if "Building and walking validate graph" in line: phase = "validate"
    if "Building and walking plan graph" in line: phase = "plan"
    m = re.search(r"provider: starting plugin: path=\S*/(terraform-provider-[a-z]+)", line)
    if m:
        p = m.group(1)
        if pending: overlaps += 1
        pending = p; starts[p] = starts.get(p, 0) + 1
        phases.setdefault(p, []).append(phase); continue
    m = re.search(r"provider: using plugin: version=(\d+)", line)
    if m and pending:
        proto.setdefault(pending, set()).add(m.group(1)); pending = None; continue
    m = re.search(r"provider\.(terraform-provider-[a-z]+)[^:]*: .*tf_rpc=([A-Za-z]+)", line)
    if m:
        rpcs.setdefault(m.group(1), set()).add(m.group(2))
for p in sorted(starts):
    print(f"  {p}: {starts[p]} processes started during one plan ({', '.join(phases[p])}); protocol version {','.join(sorted(proto.get(p, [])))}")
print(f"  starts that overlapped another start's handshake: {overlaps}")
for p in sorted(rpcs):
    print(f"  {p} logged RPCs: {', '.join(sorted(rpcs[p]))}")
PY
echo "  a start line: $(grep -m1 'provider: starting plugin' "$OUT/plan-debug.txt" | sed 's/^[^[]*//' | cut -c1-150)"
echo "  the handshake: $(grep -m1 'plugin address: address=' "$OUT/plan-debug.txt" | sed 's/^[^[]*//; s/ timestamp=.*//' | cut -c1-150); $(grep -m1 'configuring client automatic mTLS' "$OUT/plan-debug.txt" | sed 's/^[^[]*//' | cut -c1-80)"
echo "  a provider warning: $(grep -m1 'produced an invalid plan' "$OUT/plan-debug.txt" | sed 's/^[^[]*//' | cut -c1-200)"
grep -q 'terraform-provider-docker: [2-9] processes .*protocol version 6$' "$OUT/s2.txt" && grep -q 'terraform-provider-local: [2-9] processes .*protocol version 5$' "$OUT/s2.txt" \
  && grep -q 'terraform-provider-random: [2-9] processes .*protocol version 5$' "$OUT/s2.txt" && grep -q 'overlapped another start.s handshake: 0' "$OUT/s2.txt" && grep -q 'network=unix' "$OUT/plan-debug.txt" \
  && ok "each provider ran as a separate process, started more than once in one plan, over a Unix socket: docker on protocol 6, local and random on 5" || bad "plugin protocol"

section "3. The dependency graph"
tf stack graph > "$OUT/graph.dot" 2>&1
"$PY" - "$(winpath "$OUT/graph.dot")" "$(winpath "$OUT/plan-debug.txt")" <<'PY' | tee "$OUT/s3.txt"
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
edges = sorted(set(re.findall(r'"([^"]+)"\s*->\s*"([^"]+)"', s)))
print(f"  terraform graph: {len(edges)} edges")
for a, b in edges:
    print(f"    {a} -> {b}")
refs = {}
for line in open(sys.argv[2], encoding="utf-8", errors="replace"):
    m = re.search(r'ReferenceTransformer: "((?:docker|local|random)_[a-z_]+\.[a-z_]+)" references: \[([^\]]*)\]', line)
    if m:
        # the same transformer runs for each graph Terraform builds; keep each distinct resource target once
        refs.setdefault(m.group(1), set()).update(x for x in m.group(2).split() if x != "(expand)")
refs = {k: sorted(v) for k, v in refs.items()}
n = sum(len(v) for v in refs.values())
print(f"  references in the configuration (the plan's ReferenceTransformer log): {n}")
for k in sorted(refs):
    if refs[k]: print(f"    {k} -> {', '.join(refs[k])}")
PY
grep -q 'terraform graph: 4 edges' "$OUT/s3.txt" && grep -q 'ReferenceTransformer log): 6' "$OUT/s3.txt" \
  && grep -q 'docker_container.web -> docker_image.busybox, docker_network.net, random_pet.suffix' "$OUT/s3.txt" && grep -q 'local_file.inventory -> docker_container.web, docker_network.net' "$OUT/s3.txt" \
  && ok "6 references became 4 drawn edges: terraform graph leaves out the two already implied through another path (container to pet via network, file to network via container)" || bad "graph"

section "4. Known after apply"
TF_ENV="-e TF_LOG=DEBUG -e TF_LOG_PATH=/work/plan-out-debug.txt" tf stack plan -input=false -out=tfplan > "$OUT/plan.txt" 2>&1
tf stack show -json tfplan > "$OUT/plan.json" 2>/dev/null
echo "  plan: $(grep -E '^Plan:' "$OUT/plan.txt"); '(known after apply)' lines: $(grep -c 'known after apply' "$OUT/plan.txt")" | tee "$OUT/s4.txt"
"$PY" - "$(winpath "$OUT/plan.json")" <<'PY' | tee -a "$OUT/s4.txt"
import json, sys
p = json.load(open(sys.argv[1], encoding="utf-8"))
for rc in p["resource_changes"]:
    unk = sorted(k for k, v in (rc["change"].get("after_unknown") or {}).items() if v is True)
    print(f"  {rc['address']}: {len(unk)} top-level attributes unknown: {', '.join(unk[:8])}{' ...' if len(unk) > 8 else ''}")
inv = next(rc for rc in p["resource_changes"] if rc["address"] == "local_file.inventory")
print("  inventory content known at plan time:", "content" in (inv["change"].get("after") or {}))
PY
echo "  provider log lines 'marking computed attribute that is null in the config as unknown': $(grep -c 'marking computed attribute that is null in the config as unknown' "$OUT/stack/plan-out-debug.txt")" | tee -a "$OUT/s4.txt"
grep -qE "'\(known after apply\)' lines: [1-9]" "$OUT/s4.txt" && grep -qE 'random_pet.suffix: 1 top-level attributes unknown: id$' "$OUT/s4.txt" && grep -q 'local_file.inventory: .*unknown: content' "$OUT/s4.txt" \
  && grep -q 'inventory content known at plan time: False' "$OUT/s4.txt" && grep -qE "as unknown': [1-9]" "$OUT/s4.txt" \
  && ok "unknown at plan time: values decided at create time (the pet's id, the container's id), optional computed attributes left unset, and everything computed from unknowns (the file's content)" || bad "known after apply"

section "5. Apply, then a plan with nothing to do"
T0=$(ms); tf stack apply -input=false tfplan > "$OUT/apply.txt" 2>&1; TA=$(( $(ms) - T0 ))
echo "  $(grep -E '^Apply complete' "$OUT/apply.txt") in $TA ms wall time" | tee "$OUT/s5.txt"
grep -E 'Creation complete after' "$OUT/apply.txt" | sed -E 's/ \[id=.*//; s/^/    /' | tee -a "$OUT/s5.txt"
NAME=$(tf stack output -raw container_name 2>/dev/null)
T0=$(ms); tf stack plan -input=false -detailed-exitcode > "$OUT/noop.txt" 2>&1; NRC=$?; TN=$(( $(ms) - T0 ))
echo "  second plan: exit $NRC, '$(grep -m1 -oE 'No changes\.[^.]*' "$OUT/noop.txt")' in $TN ms wall time" | tee -a "$OUT/s5.txt"
cl() { grep -n "^$1: Creation complete" "$OUT/apply.txt" | head -1 | cut -d: -f1; }
P=$(cl random_pet.suffix); N=$(cl docker_network.net); I=$(cl docker_image.busybox); C=$(cl docker_container.web); F=$(cl local_file.inventory)
grep -q 'Apply complete! Resources: 5 added' "$OUT/apply.txt" && [ $NRC = 0 ] && [ -n "$P$N$I$C$F" ] && [ "$P" -lt "$N" ] && [ "$N" -lt "$C" ] && [ "$I" -lt "$C" ] && [ "$C" -lt "$F" ] \
  && ok "apply created 5 resources, each completing after what it depends on; the next plan found no changes (exit 0 with -detailed-exitcode)" || bad "apply"

section "6. What plan compares: configuration, state, and the real world"
docker rm -f "$NAME" >/dev/null
GONE=$(docker ps -aq --filter "name=^${NAME}$" | wc -l)
tf stack plan -input=false -refresh=false -detailed-exitcode > "$OUT/norefresh.txt" 2>&1; R1=$?
tf stack plan -input=false -detailed-exitcode > "$OUT/refresh.txt" 2>&1; R2=$?
tf stack plan -input=false -refresh-only -detailed-exitcode > "$OUT/refreshonly.txt" 2>&1; R3=$?
{
echo "  container removed with docker rm, outside Terraform (containers left with that name: $GONE)"
echo "  plan -refresh=false: exit $R1, $(grep -m1 -oE 'No changes\.|^Plan:.*' "$OUT/norefresh.txt")"
echo "  plan: exit $R2, '$(grep -m1 -E 'has been deleted' "$OUT/refresh.txt" | sed 's/^ *//')'; $(grep -E '^Plan:' "$OUT/refresh.txt"); changes reported outside Terraform: $(grep -E '^  # .* has (been deleted|changed)' "$OUT/refresh.txt" | sed 's/^  # //' | tr '\n' ';')"
echo "  plan -refresh-only: exit $R3, '$(grep -m1 -E 'Objects have changed outside' "$OUT/refreshonly.txt" | sed 's/^ *//')'; reported: $(grep -E '^  # .* has (been deleted|changed)' "$OUT/refreshonly.txt" | sed 's/^  # //' | tr '\n' ';')"
} | tee "$OUT/s6.txt"
tf stack apply -input=false -auto-approve > "$OUT/repair.txt" 2>&1
echo "  apply repaired it: $(grep -E '^Apply complete' "$OUT/repair.txt"); container running: $(docker ps --filter "name=^${NAME}$" --format '{{.Status}}')" | tee -a "$OUT/s6.txt"
echo "changed by hand" > "$OUT/stack/inventory.txt"
tf stack plan -input=false -detailed-exitcode > "$OUT/filedrift.txt" 2>&1; R4=$?
echo "  inventory.txt edited by hand; plan: exit $R4, $(grep -E '^Plan:|No changes' "$OUT/filedrift.txt" | head -1); $(grep -m1 -E '^  # local_file' "$OUT/filedrift.txt" | sed 's/^ *//')" | tee -a "$OUT/s6.txt"
tf stack apply -input=false -auto-approve >/dev/null 2>&1
[ "$GONE" = 0 ] && [ $R1 = 0 ] && [ $R2 = 2 ] && [ $R3 = 2 ] && [ $R4 = 2 ] && grep -q 'docker_container.web has been deleted' "$OUT/refresh.txt" \
  && grep -q 'Objects have changed outside of Terraform' "$OUT/refreshonly.txt" && grep -q 'repaired it: Apply complete! Resources: 2 added, 0 changed, 1 destroyed' "$OUT/s6.txt" && grep -q 'container running: Up' "$OUT/s6.txt" \
  && grep -q '# local_file.inventory will be created' "$OUT/filedrift.txt" \
  && ok "with -refresh=false plan saw no change (configuration matched state); the normal plan refreshed, found the container deleted and planned to recreate it; -refresh-only reported the drift alone; a hand-edited file was planned as a create" || bad "drift"

section "7. Parallelism: the graph runs independent resources at once"
mkdir -p "$OUT/empty" "$OUT/par" "$OUT/par20" "$OUT/chain"
: > "$OUT/empty/main.tf"
printf 'resource "terraform_data" "job" {\n  count = 10\n  provisioner "local-exec" {\n    command = "sleep 2"\n  }\n}\n' > "$OUT/par/main.tf"
printf 'resource "terraform_data" "job" {\n  count = 20\n  provisioner "local-exec" {\n    command = "sleep 2"\n  }\n}\n' > "$OUT/par20/main.tf"
# the chain is written in reverse: job9 (which depends on job8) first, job0 last
{ for i in $(seq 9 -1 1); do echo "resource \"terraform_data\" \"job$i\" {"; echo "  depends_on = [terraform_data.job$((i-1))]"; echo "  provisioner \"local-exec\" { command = \"echo job$i \$(date +%s) >> order-$i.log; sleep 2\" }"; echo '}'; done
  echo 'resource "terraform_data" "job0" {'; echo '  provisioner "local-exec" { command = "echo job0 $(date +%s) >> order-0.log; sleep 2" }'; echo '}'; } > "$OUT/chain/main.tf"
for d in empty par par20 chain; do tf $d init -input=false >/dev/null 2>&1; done
run_apply() { local d=$1; shift; local t0; t0=$(ms); tf $d apply -input=false -auto-approve "$@" >/dev/null 2>&1; echo $(( $(ms) - t0 )); }
TB=$(run_apply empty)
TP=$(run_apply par); tf par destroy -auto-approve >/dev/null 2>&1
T20=$(run_apply par20); tf par20 destroy -auto-approve >/dev/null 2>&1
TS=$(run_apply par -parallelism=1); tf par destroy -auto-approve >/dev/null 2>&1
TC=$(run_apply chain)
CORDER=$(for i in $(seq 0 9); do cat "$OUT/chain/order-$i.log"; done | sort -k2,2n -s | awk '{print $1}' | tr '\n' ' ')
tf chain destroy -auto-approve >/dev/null 2>&1
{
echo "  apply of an empty configuration (container start and Terraform's fixed cost): $TB ms"
echo "  10 independent 2 s jobs, default parallelism: $TP ms"
echo "  20 independent 2 s jobs, default parallelism: $T20 ms"
echo "  10 independent jobs with -parallelism=1: $TS ms"
echo "  10 jobs chained by depends_on, blocks written in reverse order: $TC ms; jobs ran in the order $CORDER"
} | tee "$OUT/s7.txt"
[ $TP -lt $(( TB + 3500 )) ] && [ $T20 -ge $(( TB + 3500 )) ] && [ $T20 -lt $(( TB + 6000 )) ] && [ $TS -ge $(( TB + 19000 )) ] && [ $TC -ge $(( TB + 19000 )) ] \
  && [ "$CORDER" = "job0 job1 job2 job3 job4 job5 job6 job7 job8 job9 " ] \
  && ok "10 jobs ran at once (one 2 s wave), 20 took two waves (the default of 10), -parallelism=1 or a chain took ten; the chain ran in dependency order although its blocks were written in reverse" || bad "parallelism"

section "8. count versus for_each"
tf keys init -input=false >/dev/null 2>&1; tf keys apply -input=false -auto-approve >/dev/null 2>&1
tf keys state list | sed 's/^/  state list: /' | tee "$OUT/s8.txt"
tf keys plan -input=false '-var=names=["alpha","charlie"]' > "$OUT/keys-plan.txt" 2>&1
grep -E '^  # ' "$OUT/keys-plan.txt" | sed 's/^/  plan, without "bravo":/' | tee -a "$OUT/s8.txt"
grep -E 'forces replacement' "$OUT/keys-plan.txt" | head -1 | sed 's/^ */  marker: /' | tee -a "$OUT/s8.txt"
echo "  $(grep -E '^Plan:' "$OUT/keys-plan.txt")" | tee -a "$OUT/s8.txt"
grep -q 'local_file.by_count\[1\] must be replaced' "$OUT/s8.txt" && grep -q 'local_file.by_count\[2\] will be destroyed' "$OUT/s8.txt" && grep -q 'local_file.by_key\["bravo"\] will be destroyed' "$OUT/s8.txt" \
  && ! grep -qE '# local_file.by_key\["(alpha|charlie)"\]' "$OUT/keys-plan.txt" && grep -q 'Plan: 1 to add, 0 to change, 3 to destroy' "$OUT/s8.txt" \
  && ok "removing the middle name: count replaced index 1 (now charlie) and destroyed index 2; for_each destroyed only bravo" || bad "count vs for_each"

section "9. Replacement order: destroy-then-create versus create_before_destroy"
tf replace init -input=false >/dev/null 2>&1; tf replace apply -input=false -auto-approve >/dev/null 2>&1
: > "$OUT/replace/plain.log"; : > "$OUT/replace/cbd.log"
tf replace plan -input=false -var=rev=2 > "$OUT/replace-plan.txt" 2>&1
grep -E '^-/\+ resource|^\+/- resource|^  ~ resource' "$OUT/replace-plan.txt" | sed 's/^/  plan symbol: /' | tee "$OUT/s9.txt"
grep -E '^  # terraform_data' "$OUT/replace-plan.txt" | sed 's/^  # /  plan: /' | tee -a "$OUT/s9.txt"
tf replace apply -input=false -auto-approve -var=rev=2 > "$OUT/replace-apply.txt" 2>&1
echo "  plain.log, in order: $(tr '\n' ';' < "$OUT/replace/plain.log")  cbd.log: $(tr '\n' ';' < "$OUT/replace/cbd.log")" | tee -a "$OUT/s9.txt"
grep -E 'terraform_data\.(plain|cbd)( \(deposed object [0-9a-f]+\))?: (Destroying|Creating|Destruction complete|Creation complete)' "$OUT/replace-apply.txt" | sed -E 's/ \[id=[^]]*\]//; s/^/    apply: /' | tee -a "$OUT/s9.txt"
# order from the apply output itself (line numbers), and from each resource's own log
at() { grep -nE "$1" "$OUT/replace-apply.txt" | head -1 | cut -d: -f1; }
PD=$(at 'terraform_data.plain: Destruction complete'); PC=$(at 'terraform_data.plain: Creating'); CC=$(at 'terraform_data.cbd: Creation complete'); CD=$(at 'terraform_data.cbd \(deposed object [0-9a-f]+\): Destroying')
[ -n "$PD" ] && [ -n "$PC" ] && [ -n "$CC" ] && [ -n "$CD" ] && [ "$PD" -lt "$PC" ] && [ "$CC" -lt "$CD" ] \
  && [ "$(tr '\n' ';' < "$OUT/replace/plain.log")" = "destroy plain rev=1;create plain rev=2;" ] && [ "$(tr '\n' ';' < "$OUT/replace/cbd.log")" = "create cbd rev=2;" ] \
  && grep -q '^-/+ resource "terraform_data" "plain"' "$OUT/replace-plan.txt" && grep -q '^+/- resource "terraform_data" "cbd"' "$OUT/replace-plan.txt" \
  && grep -q 'terraform_data.inplace will be updated in-place' "$OUT/replace-plan.txt" \
  && ok "triggers_replace forced replacement (input alone updated in place); default -/+ destroyed first; create_before_destroy (+/-) created first and destroyed the deposed old object, and its destroy-time provisioner did not run" || bad "replacement order"

section "10. A saved plan goes stale"
tf replace plan -input=false -var=rev=5 -out=p5 > /dev/null 2>&1
tf replace apply -input=false p5 > "$OUT/fresh.txt" 2>&1; FRC=$?
tf replace plan -input=false -var=rev=3 -out=p3 > /dev/null 2>&1
tf replace apply -input=false -auto-approve -var=rev=4 > /dev/null 2>&1
tf replace apply -input=false p3 > "$OUT/stale.txt" 2>&1; SRC=$?
{
echo "  control, a saved plan applied straight away: exit $FRC, $(grep -m1 -E '^Apply complete' "$OUT/fresh.txt")"
echo "  a plan saved before another apply changed the state: exit $SRC, $(grep -m1 -A2 -E 'Error' "$OUT/stale.txt" | tr -s ' \n' ' ' | cut -c1-240)"
} | tee "$OUT/s10.txt"
[ $FRC = 0 ] && [ $SRC -ne 0 ] && grep -q 'Saved plan is stale' "$OUT/stale.txt" && ok "a fresh saved plan applied; one made against an older state was refused ('Saved plan is stale')" || bad "stale plan"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
