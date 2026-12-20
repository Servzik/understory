#!/usr/bin/env bash
# E10 lab: release safety, measured with plain Git and a one-node kind cluster. Sections: a merge that
# passes on each branch and breaks main (semantic merge skew), and what a merge queue does about it; feature
# flags as a mounted ConfigMap file versus an environment variable; Deployment rollouts that stall (a version
# that never becomes ready) and that complete while serving errors, with rollback by `kubectl rollout undo`
# and roll-forward; revision history; DORA metrics computed from a Git history, and how they are gamed.
# Needs Docker, kind, kubectl, Git and Python 3. Removes what it creates (KEEP=1 keeps the cluster; the work
# folder is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
git() { env -u MSYS_NO_PATHCONV git "$@"; }
KIND_IMG=kindest/node:v1.37.0; BB=busybox:1.37; CL=e10
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/e10-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
now() { date +%s.%N; }
since() { "$PY" -c "import sys; print('%.1f' % (float(sys.argv[2]) - float(sys.argv[1])))" "$1" "$(now)"; }
waitfor() { local to=$1 cmd=$2 exp=$3 t0; t0=$(now)
  while [ "$(eval "$cmd")" != "$exp" ]; do
    [ "$("$PY" -c "import sys; print(1 if float(sys.argv[2]) - float(sys.argv[1]) > float(sys.argv[3]) else 0)" "$t0" "$(now)" "$to")" = 1 ] && { echo timeout; return 1; }
    sleep 0.5; done; since "$t0"; }
K="kubectl --context kind-$CL"
cleanup() { [ "${KEEP:-0}" != 1 ] && kind delete cluster --name $CL >/dev/null 2>&1; true; }

section "0. Setup"
kind get clusters 2>/dev/null | grep -qx $CL && { bad "a kind cluster named $CL exists; delete it and run again"; exit 1; }
for i in $KIND_IMG $BB; do docker pull -q $i >/dev/null || { bad "cannot pull $i"; exit 1; }; done
trap cleanup EXIT
t0=$(now); kind create cluster --name $CL --image $KIND_IMG >/dev/null 2>&1 || { bad "kind create failed"; exit 1; }; echo "  kind cluster: $(since $t0) s"
kind load docker-image $BB --name $CL >/dev/null 2>&1
echo "  $(git --version); kubectl $(kubectl version --client -o json 2>/dev/null | grep -m1 gitVersion | cut -d'"' -f4); server $($K version -o json 2>/dev/null | grep gitVersion | tail -1 | cut -d'"' -f4)"

section "1. Merge skew: each branch green, main red after both merge"
R="$OUT/repo"; mkdir -p "$R"; git -C "$R" init -q -b main; git -C "$R" config user.email lab@example.invalid; git -C "$R" config user.name lab; git -C "$R" config core.autocrlf false
cat > "$R/pricing.py" <<'EOF'
def price(amount, vat=0.2):
    return round(amount * (1 + vat), 2)
EOF
cat > "$R/test_pricing.py" <<'EOF'
import pricing
assert pricing.price(10) == 12.0
print("pricing ok")
EOF
cat > "$R/ci.sh" <<'EOF'
#!/bin/sh
# the "CI": run every test_*.py file; exit non-zero on the first failure
for t in test_*.py; do python "$t" || exit 1; done
EOF
git -C "$R" add -A; git -C "$R" commit -qm "pricing"
ci() { ( cd "$R" && PATH="$(dirname "$PY"):$PATH" sh ci.sh >"$OUT/ci-$1.txt" 2>&1 ); echo $?; }
# branch A: rename price() to gross_price() and update every caller that exists on main
git -C "$R" checkout -q -b rename
sed -i 's/def price(/def gross_price(/' "$R/pricing.py"; sed -i 's/pricing.price(/pricing.gross_price(/' "$R/test_pricing.py"
git -C "$R" commit -qam "rename price to gross_price"; CA=$(ci branch-a)
# branch B, cut from the same main: a new feature that calls price()
git -C "$R" checkout -q main; git -C "$R" checkout -q -b invoice
cat > "$R/invoice.py" <<'EOF'
import pricing
def total(lines):
    return sum(pricing.price(x) for x in lines)
EOF
cat > "$R/test_invoice.py" <<'EOF'
import invoice
assert invoice.total([10, 5]) == 18.0
print("invoice ok")
EOF
git -C "$R" add -A; git -C "$R" commit -qm "invoice total"; CB=$(ci branch-b)
# without a queue: merge A, then merge B (each tested only against the main it branched from)
git -C "$R" checkout -q main; git -C "$R" merge -q --no-ff -m "merge rename" rename; MA=$?
git -C "$R" merge -q --no-ff -m "merge invoice" invoice; MB=$?; CONF=$(git -C "$R" diff --name-only --diff-filter=U | wc -l)
CM=$(ci main-after-both); ERR=$(grep -m1 -oE "AttributeError: .*" "$OUT/ci-main-after-both.txt")
# with a queue: test main-with-A plus B before B lands; B is rejected and main stays green
git -C "$R" reset -q --hard HEAD~1; CMA=$(ci main-with-a)
git -C "$R" checkout -q -b queue-tmp; git -C "$R" merge -q --no-ff -m "queue: invoice on top of main" invoice; CQ=$(ci queue)
git -C "$R" checkout -q main; git -C "$R" branch -q -D queue-tmp; CMQ=$(ci main-after-queue)
{
echo "  branch A (rename) CI exit $CA; branch B (new caller of price) CI exit $CB; both cut from the same main"
echo "  merged A then B: git merge exit $MA and $MB, $CONF conflicted files; main CI exit $CM: $ERR"
echo "  merge queue, simulated with one temporary branch: main with A, CI exit $CMA; B merged on top of it, CI exit $CQ, so B is rejected and main is left as it was"
} | tee "$OUT/s1.txt"
[ "$CA" = 0 ] && [ "$CB" = 0 ] && [ "$MA" = 0 ] && [ "$MB" = 0 ] && [ "$CONF" = 0 ] && [ "$CM" != 0 ] && echo "$ERR" | grep -q "price" \
  && [ "$CMA" = 0 ] && [ "$CQ" != 0 ] \
  && ok "two branches that each passed CI merged without a conflict and broke main; testing the merge result before merging (a merge queue) rejected the second branch and kept main green" || bad "merge skew"

section "2. Feature flags: a mounted ConfigMap file versus an environment variable"
# the app: busybox httpd with a CGI script from a ConfigMap; MODE=fail returns 500, MODE=unready hides /ready.html
cat <<'EOF' | $K apply -f - >/dev/null
apiVersion: v1
kind: ConfigMap
metadata: {name: app-code}
data:
  app: |
    #!/bin/sh
    if [ "$MODE" = fail ]; then printf 'HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\n\r\nversion=%s error\n' "$VERSION"; exit 0; fi
    printf 'Content-Type: text/plain\r\n\r\nversion=%s file-flag=%s env-flag=%s\n' "$VERSION" "$(cat /flags/checkout 2>/dev/null)" "$CHECKOUT_ENV"
---
apiVersion: v1
kind: ConfigMap
metadata: {name: flags}
data: {checkout: "off", checkout_env: "off"}
EOF
app_yaml() { # NAME VERSION MODE; optional PDS (progress deadline), MU (maxUnavailable), PROBE (readiness path)
cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1}
spec:
  replicas: 3
$([ -n "${PDS:-}" ] && echo "  progressDeadlineSeconds: $PDS")
  strategy: {type: RollingUpdate, rollingUpdate: {maxSurge: 1, maxUnavailable: ${MU:-0}}}
  selector: {matchLabels: {app: $1}}
  template:
    metadata: {labels: {app: $1}}
    spec:
      containers:
      - name: web
        image: $BB
        command: [sh, -c, 'mkdir -p /www/cgi-bin && cp /code/app /www/cgi-bin/app && chmod +x /www/cgi-bin/app && if [ "\$MODE" != unready ]; then echo ok > /www/ready.html; fi && exec httpd -f -p 8080 -h /www']
        env:
        - {name: VERSION, value: "$2"}
        - {name: MODE, value: "$3"}
        - {name: CHECKOUT_ENV, valueFrom: {configMapKeyRef: {name: flags, key: checkout_env}}}
        readinessProbe: {httpGet: {path: ${PROBE:-/ready.html}, port: 8080}, periodSeconds: 1, failureThreshold: 1}
        volumeMounts: [{name: code, mountPath: /code}, {name: flags, mountPath: /flags}]
      volumes: [{name: code, configMap: {name: app-code}}, {name: flags, configMap: {name: flags}}]
---
apiVersion: v1
kind: Service
metadata: {name: $1}
spec: {selector: {app: $1}, ports: [{port: 80, targetPort: 8080}]}
EOF
}
app_yaml shop v1 ok | $K apply -f - >/dev/null
$K rollout status deploy/shop --timeout=120s >/dev/null || { bad "shop did not start"; exit 1; }
# a client pod that requests the app every 0.2 s and logs a timestamp with each answer
cat <<'EOF' | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: client}
spec:
  containers:
  - name: c
    image: busybox:1.37
    command: [sh, -c, 'while true; do r=$(wget -T 2 -qO- http://$TARGET/cgi-bin/app 2>&1 | tr "\n" " "); echo "$(date +%s) $r"; sleep 0.2; done']
    env: [{name: TARGET, value: shop}]
EOF
$K wait --for=condition=Ready pod/client --timeout=60s >/dev/null
reply() { $K exec client -- wget -T 2 -qO- http://shop/cgi-bin/app 2>&1 | tr -d '\r\n'; }
R0=$(reply); TF0=$($K exec client -- date +%s)
$K patch configmap flags --type merge -p '{"data":{"checkout":"on","checkout_env":"on"}}' >/dev/null
# when does each pod see the new file? (each pod's volume is refreshed on its own)
t0=$(now); FLIPS=""; PODS=$($K get pods -l app=shop -o jsonpath='{.items[*].metadata.name}'); left=$PODS
while [ -n "$left" ] && [ "$("$PY" -c "import sys; print(1 if float(sys.argv[2]) - float(sys.argv[1]) < 180 else 0)" "$t0" "$(now)")" = 1 ]; do
  for pd in $left; do
    if [ "$($K exec $pd -- cat /flags/checkout 2>/dev/null)" = on ]; then FLIPS="$FLIPS +$(since $t0) s;"; left=$(echo $left | tr ' ' '\n' | grep -vx "$pd" | tr '\n' ' '); fi
  done; sleep 0.5; done
[ -z "$left" ] && FILEON=$(since $t0) || FILEON=timeout
# the same change seen through the Service: the last answer that still said off
MIXED=$($K logs client 2>/dev/null | "$PY" -c "import sys; t0=float(sys.argv[1]); r=[float(l.split()[0]) for l in sys.stdin if l.split() and l.split()[0].isdigit() and float(l.split()[0])>=t0 and 'file-flag=off' in l]; print('+%.0f s' % (max(r)-t0) if r else 'none')" "$TF0")
R1=$(for i in 1 2 3 4 5 6; do reply; echo; done | sort | uniq -c | tr -s ' \n' ' '); sleep 30; R2=$(reply)
t0=$(now); $K rollout restart deploy/shop >/dev/null; $K rollout status deploy/shop --timeout=120s >/dev/null; RESTART=$(since $t0); R3=$(reply)
{
echo "  before: $R0"
echo "  ConfigMap changed (both keys to on): the three pods saw the new file at$FLIPS (each pod read with kubectl exec in turn, so a time can be late by one round of reads); the last file-flag=off answer through the Service came at $MIXED; then six answers: $R1"
echo "  30 s later: $R2"
echo "  after kubectl rollout restart ($RESTART s): $R3"
} | tee "$OUT/s2.txt"
[ "$FILEON" != timeout ] && echo "$R1" | grep -q '6 version=v1 file-flag=on env-flag=off' && echo "$R2" | grep -q 'env-flag=off' && echo "$R3" | grep -q 'file-flag=on env-flag=on' \
  && ok "a flag read from a mounted ConfigMap file changed in running pods without a deploy; the same value as an environment variable changed only after the pods were restarted" || bad "feature flags"

section "3. Rollouts: one that stalls, one that completes while serving errors; rollback and roll-forward"
cts() { $K exec client -- date +%s; }   # the client pod's clock, so the windows match its log
# defaults: a Deployment that sets neither field
app_yaml defaults v1 ok | sed 's/  replicas: 3/  replicas: 1/; /  strategy: /d' | $K apply -f - >/dev/null
DEFPDS=$($K get deploy defaults -o jsonpath='{.spec.progressDeadlineSeconds}'); DEFRHL=$($K get deploy defaults -o jsonpath='{.spec.revisionHistoryLimit}')
DEFSTRAT=$($K get deploy defaults -o jsonpath='{.spec.strategy.rollingUpdate.maxSurge}/{.spec.strategy.rollingUpdate.maxUnavailable}'); $K delete deploy defaults --wait=false >/dev/null; $K delete svc defaults >/dev/null
rsmap() { $K get rs -l app=shop -o jsonpath='{range .items[*]}{.metadata.annotations.deployment\.kubernetes\.io/revision}={.spec.template.spec.containers[0].env[0].value} {end}' | tr ' ' '\n' | sort -n | tr '\n' ' '; }
# a) v2 never becomes ready; maxUnavailable 0; progress deadline 30 s for the test
TA0=$(cts); PDS=30 app_yaml shop v2 unready | $K apply -f - >/dev/null
STALL=$(waitfor 120 "$K get deploy shop -o jsonpath='{.status.conditions[?(@.type==\"Progressing\")].reason}'" ProgressDeadlineExceeded)
RSMSG=$($K rollout status deploy/shop --timeout=5s 2>&1 | tail -1); RSRC=$?; RSRC=$($K rollout status deploy/shop --timeout=5s >/dev/null 2>&1; echo $?)
sleep 10; SPECV=$($K get deploy shop -o jsonpath='{.spec.template.spec.containers[0].env[0].value}'); PODSA=$($K get pods -l app=shop --no-headers | awk '{print $2}' | sort | uniq -c | tr -s ' \n' ' ')
t1=$(now); $K rollout undo deploy/shop >/dev/null 2>&1; $K rollout status deploy/shop --timeout=120s >/dev/null; UNDO1=$(since $t1); TA1=$(cts)
# a2) the same with maxUnavailable 1: one old pod goes as the rollout starts
TA2=$(cts); PDS=30 MU=1 app_yaml shop v2 unready | $K apply -f - >/dev/null
waitfor 120 "$K get deploy shop -o jsonpath='{.status.conditions[?(@.type==\"Progressing\")].reason}'" ProgressDeadlineExceeded >/dev/null
PODSA2=$($K get pods -l app=shop --no-headers | awk '{print $2}' | sort | uniq -c | tr -s ' \n' ' '); READYA2=$($K get deploy shop -o jsonpath='{.status.readyReplicas}')
$K rollout undo deploy/shop >/dev/null 2>&1; $K rollout status deploy/shop --timeout=120s >/dev/null; TA3=$(cts)
# b) v3 becomes ready (the probe checks a static file) but the app returns 500; rolled back after a fixed 5 s wait
TB0=$(cts); t2=$(now); app_yaml shop v3 fail | $K apply -f - >/dev/null; $K rollout status deploy/shop --timeout=120s >/dev/null; DONE3=$(since $t2)
sleep 5; t3=$(now); $K rollout undo deploy/shop >/dev/null 2>&1; $K rollout status deploy/shop --timeout=120s >/dev/null; UNDO3=$(since $t3); sleep 3; TB1=$(cts)
# b2) the same broken v3 with the readiness probe on the app endpoint itself
TC0=$(cts); PDS=30 PROBE=/cgi-bin/app app_yaml shop v3 fail | $K apply -f - >/dev/null
waitfor 120 "$K get deploy shop -o jsonpath='{.status.conditions[?(@.type==\"Progressing\")].reason}'" ProgressDeadlineExceeded >/dev/null; B2STATE=$($K get deploy shop -o jsonpath='{.status.readyReplicas}/{.status.updatedReplicas}')
$K rollout undo deploy/shop >/dev/null 2>&1; $K rollout status deploy/shop --timeout=120s >/dev/null; TC1=$(cts)
# c) roll forward from the broken state: v3 again, then a fixed v4 applied over it after the same 5 s
TD0=$(cts); app_yaml shop v3 fail | $K apply -f - >/dev/null; $K rollout status deploy/shop --timeout=120s >/dev/null
sleep 5; t4=$(now); app_yaml shop v4 ok | $K apply -f - >/dev/null; $K rollout status deploy/shop --timeout=120s >/dev/null; FWD=$(since $t4); sleep 3; TD1=$(cts)
HIST=$($K rollout history deploy/shop | tail -n +3 | awk 'NF{print $1}' | tr '\n' ' '); RSMAP=$(rsmap)
$K logs client > "$OUT/client.log" 2>/dev/null
"$PY" - "$(winpath "$OUT/client.log")" "$TA0" "$TA1" "$TA2" "$TA3" "$TB0" "$TB1" "$TC0" "$TC1" "$TD0" "$TD1" > "$OUT/s3-traffic.txt" <<'EOF'
import sys, re
log = sys.argv[1]; t = list(map(float, sys.argv[2:]))
rows = []
for line in open(log, encoding="utf-8", errors="replace"):
    m = re.match(r"([0-9.]+) (.*)", line.strip())
    if m: rows.append((float(m.group(1)), m.group(2)))
def window(label, lo, hi):
    w = [r for r in rows if lo <= r[0] <= hi]
    # an error is any answer that is not a normal reply (500s, refused or timed-out connections alike)
    err = [r for r in w if not re.search(r"version=v\d file-flag=", r[1])]
    vers = sorted({v for _, x in w for v in re.findall(r"version=(v\d) file-flag", x)})
    span = "first at +%.0f s, last at +%.0f s" % (err[0][0] - lo, err[-1][0] - lo) if err else "none"
    kinds = sorted({re.sub(r"[0-9.]+", "N", x)[:60] for _, x in err})
    print("    %s: %d requests, %d errors (%s; 1 s resolution), versions in successful answers %s%s" % (label, len(w), len(err), span, vers, (", error kinds %s" % kinds) if err else ""))
window("a) stalled, maxUnavailable 0, and its undo", t[0], t[1])
window("a2) stalled, maxUnavailable 1, and its undo", t[2], t[3])
window("b) ready-but-failing (probe on a static file) and its undo", t[4], t[5])
window("b2) the same version, probe on the app endpoint, and its undo", t[6], t[7])
window("c) ready-but-failing, then roll forward to v4", t[8], t[9])
EOF
# d) no revision history: undo has nothing to go back to
app_yaml nohist v1 ok | sed 's/  replicas: 3/  replicas: 1\n  revisionHistoryLimit: 0/' | $K apply -f - >/dev/null; $K rollout status deploy/nohist --timeout=120s >/dev/null
app_yaml nohist v2 ok | sed 's/  replicas: 3/  replicas: 1\n  revisionHistoryLimit: 0/' | $K apply -f - >/dev/null; $K rollout status deploy/nohist --timeout=120s >/dev/null
NOHIST=$($K rollout undo deploy/nohist 2>&1 | grep -v '^Warning' | head -1); NORS=$($K get rs -l app=nohist --no-headers | wc -l)
{
echo "  defaults on a Deployment that sets none of them: progressDeadlineSeconds $DEFPDS, revisionHistoryLimit $DEFRHL, maxSurge/maxUnavailable $DEFSTRAT"
echo "  a) v2 never ready (maxSurge 1, maxUnavailable 0, deadline 30 s): Progressing=False/ProgressDeadlineExceeded after $STALL s; kubectl rollout status exit $RSRC ($RSMSG)"
echo "     10 s later the spec still says $SPECV (no automatic rollback); pods READY column: $PODSA; kubectl rollout undo complete in $UNDO1 s"
echo "  a2) the same with maxUnavailable 1: pods READY column $PODSA2, ready replicas $READYA2"
echo "  b) v3 ready but failing: rollout complete in $DONE3 s; undo after a fixed 5 s wait, complete in $UNDO3 s"
echo "  b2) v3 with the probe on /cgi-bin/app: ready/updated $B2STATE at the deadline (stalled)"
echo "  c) v3 again, then v4 applied over it after 5 s: v4 complete in $FWD s"
echo "  revisions kept: $HIST; ReplicaSets revision=version: $RSMAP"
cat "$OUT/s3-traffic.txt"
echo "  d) revisionHistoryLimit 0: ReplicaSets left $NORS; kubectl rollout undo: $NOHIST"
} | tee "$OUT/s3.txt"
[ "$DEFPDS" = 600 ] && [ "$DEFRHL" = 10 ] && [ "$STALL" != timeout ] && [ "$SPECV" = v2 ] && [ "$RSRC" != 0 ] \
  && grep -q 'a) stalled, maxUnavailable 0, and its undo: [0-9]* requests, 0 errors' "$OUT/s3.txt" && grep -q 'a2) stalled, maxUnavailable 1, and its undo: [0-9]* requests, 0 errors' "$OUT/s3.txt" && [ "$READYA2" = 2 ] \
  && grep -qE 'b\) ready-but-failing .*: [0-9]+ requests, [1-9][0-9]* errors' "$OUT/s3.txt" && grep -q 'b2) the same version, probe on the app endpoint, and its undo: [0-9]* requests, 0 errors' "$OUT/s3.txt" \
  && grep -qE 'c\) ready-but-failing, then roll forward to v4: [0-9]+ requests, [1-9][0-9]* errors' "$OUT/s3.txt" && grep -q "v4" <<< "$($K exec client -- wget -qO- http://shop/cgi-bin/app 2>&1)" \
  && [ "$NORS" = 1 ] && echo "$NOHIST" | grep -qi 'no rollout history' \
  && ok "readiness kept a never-ready version out of traffic (0 errors with maxUnavailable 0 or 1; 1 left only 2 pods serving) and nothing rolled it back; a version whose probe checked a static file completed and failed requests until undo or roll-forward, and the same version with the probe on the app endpoint stalled with 0 errors; undo needs revision history" || bad "rollouts"

section "4. DORA metrics from a synthetic Git history, and how they are gamed"
D="$OUT/dora"; mkdir -p "$D"; git -C "$D" init -q -b main; git -C "$D" config user.email lab@example.invalid; git -C "$D" config user.name lab; git -C "$D" config core.autocrlf false
# a synthetic history: 12 changes, one every 12 h; each is a first commit, a merge 2 to 4 h later and a planned
# deploy 1 h after the merge (an annotated tag deploy-N). Deploys 4 and 9 fail; each is fixed by an unplanned
# deploy (tag fix-N) 3 h and 1 h later. Every metric below is computed from the commit and tag timestamps.
"$PY" - <<'EOF' > "$OUT/dora-plan.txt"
base = 1764000000  # a fixed epoch (2025-11-24), so every run computes the same numbers
for i in range(12):
    first = base + i * 12 * 3600; merged = first + (2 + i % 3) * 3600; deployed = merged + 3600
    fix = deployed + (3 * 3600 if i + 1 == 4 else 3600 if i + 1 == 9 else 0)
    print(i + 1, first, merged, deployed, fix)
EOF
while read -r n first merged deployed fix; do
  echo "change $n" > "$D/c$n.txt"; git -C "$D" add -A
  GIT_AUTHOR_DATE="@$first" GIT_COMMITTER_DATE="@$first" git -C "$D" commit -qm "change $n: first commit"
  echo "change $n reviewed" >> "$D/c$n.txt"
  GIT_AUTHOR_DATE="@$merged" GIT_COMMITTER_DATE="@$merged" git -C "$D" commit -qam "change $n: merged"
  GIT_COMMITTER_DATE="@$deployed" git -C "$D" tag -a "deploy-$n" -m "planned deploy of change $n; failed=$([ "$fix" != "$deployed" ] && echo yes || echo no)"
  if [ "$fix" != "$deployed" ]; then
    echo "change $n hotfix" >> "$D/c$n.txt"
    GIT_AUTHOR_DATE="@$fix" GIT_COMMITTER_DATE="@$fix" git -C "$D" commit -qam "change $n: hotfix"
    GIT_COMMITTER_DATE="@$fix" git -C "$D" tag -a "fix-$n" -m "unplanned deploy restoring change $n"
  fi
done < <(tr -d '\015' < "$OUT/dora-plan.txt")
git -C "$D" for-each-ref --format='%(refname:short) %(taggerdate:unix) %(contents:subject)' refs/tags > "$OUT/dora-tags.txt"
git -C "$D" log --reverse --format='%ct %s' > "$OUT/dora-log.txt"
"$PY" - "$(winpath "$OUT/dora-tags.txt")" "$(winpath "$OUT/dora-log.txt")" <<'EOF' | tee "$OUT/s4.txt"
import sys, re, statistics as st
planned, fixes = {}, {}
for line in open(sys.argv[1]):
    name, t, subj = line.split(" ", 2); kind, n = name.split("-"); n = int(n)
    if kind == "deploy": planned[n] = (int(t), "failed=yes" in subj)
    else: fixes[n] = int(t)
first, merged = {}, {}
for line in open(sys.argv[2]):
    t, s = line.split(" ", 1); m = re.match(r"change (\d+): (first commit|merged)", s)
    if m: (first if m.group(2) == "first commit" else merged)[int(m.group(1))] = int(t)
times = [v[0] for v in planned.values()] + list(fixes.values())
days = (max(times) - min(times)) / 86400
print("  history: %d changes; %d planned deploys and %d unplanned (fix) deploys; first to last deploy %.1f days; failed planned deploys %s"
      % (len(first), len(planned), len(fixes), days, sorted(n for n in planned if planned[n][1])))
def report(label, deploys, lead, failed, unplanned, recov):
    print("  %-44s %.1f deploys/day | lead median %.1f h | change fail %2.0f%% | rework %2.0f%% | recovery mean %.1f h"
          % (label, deploys / days, st.median(lead) / 3600, 100.0 * failed / deploys, 100.0 * unplanned / deploys, st.mean(recov) / 3600))
failed = [n for n in planned if planned[n][1]]
lead = [planned[n][0] - first[n] for n in planned]
recov = [fixes[n] - planned[n][0] for n in failed]
total = len(planned) + len(fixes)
report("honest (computed from the tags)", total, lead, len(failed), len(fixes), recov)
# the gaming rows below are worked arithmetic on the same history, not new deploys
report("each planned deploy counted three times", 3 * len(planned) + len(fixes), lead, len(failed), len(fixes), recov)
report("lead time from merge, not first commit", total, [planned[n][0] - merged[n] for n in planned], len(failed), len(fixes), recov)
report("failure 4 relabelled 'not a change failure'", total, lead, len(failed) - 1, len(fixes), [r for n, r in zip(failed, recov) if n != 4])
EOF
grep -q 'honest (computed from the tags) .* 2.5 deploys/day | lead median 4.0 h | change fail 14% | rework 14% | recovery mean 2.0 h' "$OUT/s4.txt" \
  && grep -q 'counted three times .* 6.8 deploys/day .*change fail  5% | rework  5%' "$OUT/s4.txt" && grep -q 'from merge, not first commit .*lead median 1.0 h' "$OUT/s4.txt" \
  && grep -q "relabelled .*change fail  7% | rework 14% | recovery mean 1.0 h" "$OUT/s4.txt" \
  && ok "the synthetic history gave DORA figures computed from commit and tag times (including rework rate from the unplanned fix deploys); counting deploys three times, measuring from merge and relabelling a failure each improved a metric with no change in the work, and rework rate still showed the relabelled failure's fix" || bad "DORA"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
