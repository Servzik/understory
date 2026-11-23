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
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY=python3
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
echo "  $(git --version); $(kubectl version --client 2>/dev/null | head -1)"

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
echo "  merge queue: main with A, CI exit $CMA; the queue's temporary merge of B on top, CI exit $CQ, so B is rejected; main CI exit $CMQ"
} | tee "$OUT/s1.txt"
[ "$CA" = 0 ] && [ "$CB" = 0 ] && [ "$MA" = 0 ] && [ "$MB" = 0 ] && [ "$CONF" = 0 ] && [ "$CM" != 0 ] && echo "$ERR" | grep -q "price" \
  && [ "$CMA" = 0 ] && [ "$CQ" != 0 ] && [ "$CMQ" = 0 ] \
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
app_yaml() { # NAME VERSION MODE [extra spec lines]
cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: $1}
spec:
  replicas: 3
  progressDeadlineSeconds: ${PDS:-600}
  strategy: {type: RollingUpdate, rollingUpdate: {maxSurge: 1, maxUnavailable: 0}}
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
        readinessProbe: {httpGet: {path: /ready.html, port: 8080}, periodSeconds: 1, failureThreshold: 1}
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
R0=$(reply)
$K patch configmap flags --type merge -p '{"data":{"checkout":"on","checkout_env":"on"}}' >/dev/null
# when does each pod see the new file? (each pod's volume is refreshed on its own)
t0=$(now); FLIPS=""; PODS=$($K get pods -l app=shop -o jsonpath='{.items[*].metadata.name}'); left=$PODS
while [ -n "$left" ] && [ "$("$PY" -c "import sys; print(1 if float(sys.argv[2]) - float(sys.argv[1]) < 180 else 0)" "$t0" "$(now)")" = 1 ]; do
  for pd in $left; do
    if [ "$($K exec $pd -- cat /flags/checkout 2>/dev/null)" = on ]; then FLIPS="$FLIPS +$(since $t0) s;"; left=$(echo $left | tr ' ' '\n' | grep -vx "$pd" | tr '\n' ' '); fi
  done; sleep 0.5; done
[ -z "$left" ] && FILEON=$(since $t0) || FILEON=timeout
R1=$(for i in 1 2 3 4 5 6; do reply; echo; done | sort | uniq -c | tr -s ' \n' ' '); sleep 30; R2=$(reply)
t0=$(now); $K rollout restart deploy/shop >/dev/null; $K rollout status deploy/shop --timeout=120s >/dev/null; RESTART=$(since $t0); R3=$(reply)
{
echo "  before: $R0"
echo "  ConfigMap changed (both keys to on): the three pods saw the new file at$FLIPS all within $FILEON s; then six answers: $R1"
echo "  30 s later: $R2"
echo "  after kubectl rollout restart ($RESTART s): $R3"
} | tee "$OUT/s2.txt"
[ "$FILEON" != timeout ] && echo "$R1" | grep -q '6 version=v1 file-flag=on env-flag=off' && echo "$R2" | grep -q 'env-flag=off' && echo "$R3" | grep -q 'file-flag=on env-flag=on' \
  && ok "a flag read from a mounted ConfigMap file changed in running pods without a deploy; the same value as an environment variable changed only after the pods were restarted" || bad "feature flags"

section "3. Rollouts: one that stalls, one that completes while serving errors; rollback and roll-forward"
$K logs client --since=1s >/dev/null 2>&1
DEFPDS=$($K get deploy shop -o jsonpath='{.spec.progressDeadlineSeconds}'); DEFRHL=$($K get deploy shop -o jsonpath='{.spec.revisionHistoryLimit}')
# a) v2 never becomes ready; progress deadline 30 s for the test
t0=$(now); cts() { $K exec client -- date +%s; }   # the client pod's clock, so the windows match its log
TS0=$(cts); PDS=30 app_yaml shop v2 unready | $K apply -f - >/dev/null
STALL=$(waitfor 120 "$K get deploy shop -o jsonpath='{.status.conditions[?(@.type==\"Progressing\")].reason}'" ProgressDeadlineExceeded)
sleep 10; SPECV=$($K get deploy shop -o jsonpath='{.spec.template.spec.containers[0].env[0].value}'); PODS=$($K get pods -l app=shop --no-headers | awk '{print $2}' | sort | uniq -c | tr -s ' \n' ' ')
t1=$(now); $K rollout undo deploy/shop >/dev/null 2>&1; $K rollout status deploy/shop --timeout=120s >/dev/null; UNDO1=$(since $t1); TS1=$(cts)
# b) v3 becomes ready but returns 500 for the app endpoint
TS2=$(cts); t2=$(now); app_yaml shop v3 fail | $K apply -f - >/dev/null; $K rollout status deploy/shop --timeout=120s >/dev/null; DONE3=$(since $t2)
sleep 5; t3=$(now); $K rollout undo deploy/shop >/dev/null 2>&1; $K rollout status deploy/shop --timeout=120s >/dev/null; UNDO3=$(since $t3); sleep 3; TS3=$(cts)
# c) roll forward: a fixed v4
t4=$(now); app_yaml shop v4 ok | $K apply -f - >/dev/null; $K rollout status deploy/shop --timeout=120s >/dev/null; FWD=$(since $t4)
HIST=$($K rollout history deploy/shop | tail -n +3 | awk 'NF{print $1}' | tr '\n' ' ')
$K logs client > "$OUT/client.log" 2>/dev/null
"$PY" - "$(winpath "$OUT/client.log")" "$TS0" "$TS1" "$TS2" "$TS3" > "$OUT/s3-traffic.txt" <<'EOF'
import sys, re
log, a, b, c, d = sys.argv[1], *map(float, sys.argv[2:])
rows = []
for line in open(log, encoding="utf-8", errors="replace"):
    m = re.match(r"([0-9.]+) (.*)", line.strip())
    if m: rows.append((float(m.group(1)), m.group(2)))
def window(lo, hi):
    w = [r for r in rows if lo <= r[0] <= hi]
    err = [r for r in w if "500" in r[1] or "error" in r[1]]
    vers = sorted({v for _, t in w for v in re.findall(r"version=(v\d)", t)})
    return w, err, vers
w, err, vers = window(a, b)
print("    stalled rollout and its undo: %d requests, %d errors, versions answering %s" % (len(w), len(err), vers))
w, err, vers = window(c, d)
first = err[0][0] - c if err else -1; last = err[-1][0] - c if err else -1
print("    bad-but-ready rollout and its undo: %d requests, %d errors (first at +%.0f s, last at +%.0f s after the apply, 1 s resolution), versions answering %s" % (len(w), len(err), first, last, vers))
EOF
# d) no revision history: undo has nothing to go back to
app_yaml nohist v1 ok | sed 's/  replicas: 3/  replicas: 1\n  revisionHistoryLimit: 0/' | $K apply -f - >/dev/null; $K rollout status deploy/nohist --timeout=120s >/dev/null
app_yaml nohist v2 ok | sed 's/  replicas: 3/  replicas: 1\n  revisionHistoryLimit: 0/' | $K apply -f - >/dev/null; $K rollout status deploy/nohist --timeout=120s >/dev/null
NOHIST=$($K rollout undo deploy/nohist 2>&1 | grep -v '^Warning' | head -1); NORS=$($K get rs -l app=nohist --no-headers | wc -l)
{
echo "  defaults on a Deployment that sets neither: progressDeadlineSeconds $DEFPDS, revisionHistoryLimit $DEFRHL"
echo "  a) v2 never ready (maxUnavailable 0, maxSurge 1, deadline 30 s): Progressing=False/ProgressDeadlineExceeded after $STALL s; 10 s later the spec still says $SPECV (no automatic rollback); pods READY column: $PODS"
echo "     kubectl rollout undo: back to a complete rollout in $UNDO1 s"
echo "  b) v3 ready but failing: rollout complete in $DONE3 s; undo after 5 s, complete in $UNDO3 s"
echo "  c) roll forward to a fixed v4: complete in $FWD s; revisions kept: $HIST"
cat "$OUT/s3-traffic.txt"
echo "  d) revisionHistoryLimit 0: ReplicaSets left $NORS; kubectl rollout undo: $NOHIST"
} | tee "$OUT/s3.txt"
[ "$DEFPDS" = 600 ] && [ "$DEFRHL" = 10 ] && [ "$STALL" != timeout ] && [ "$SPECV" = v2 ] && grep -q 'stalled rollout and its undo: [0-9]* requests, 0 errors' "$OUT/s3.txt" \
  && grep -qE 'bad-but-ready rollout and its undo: [0-9]+ requests, [1-9][0-9]* errors' "$OUT/s3.txt" && grep -q "v4" <<< "$($K exec client -- wget -qO- http://shop/cgi-bin/app 2>&1)" \
  && [ "$NORS" = 1 ] && echo "$NOHIST" | grep -qi 'no rollout history\|no.*revision' \
  && ok "a version that never became ready stalled the rollout with no errors served (maxUnavailable 0) and was not rolled back automatically; a version that passed readiness but failed requests completed and served errors until rollout undo; revision history is what undo needs" || bad "rollouts"

section "4. DORA metrics from a Git history, and how they are gamed"
D="$OUT/dora"; mkdir -p "$D"; git -C "$D" init -q -b main; git -C "$D" config user.email lab@example.invalid; git -C "$D" config user.name lab; git -C "$D" config core.autocrlf false
# a synthetic history: 12 changes over 6 days; each change is a first commit, a merge some hours later, a deploy
# later still (an annotated tag deploy-N with the deploy time); changes 4 and 9 caused failures restored after 3 h and 1 h
"$PY" - "$(winpath "$D")" <<'EOF' > "$OUT/dora-plan.txt"
import sys
base = 1764000000  # a fixed epoch (2025-11-24), so every run computes the same numbers
for i in range(12):
    first = base + i * 12 * 3600; merged = first + (2 + i % 3) * 3600; deployed = merged + 3600
    print(i + 1, first, merged, deployed, 3 * 3600 if i + 1 == 4 else 3600 if i + 1 == 9 else 0)
EOF
while read -r n first merged deployed restore; do
  echo "change $n" > "$D/c$n.txt"; git -C "$D" add -A
  GIT_AUTHOR_DATE="@$first" GIT_COMMITTER_DATE="@$first" git -C "$D" commit -qm "change $n: first commit"
  echo "change $n reviewed" >> "$D/c$n.txt"
  GIT_AUTHOR_DATE="@$merged" GIT_COMMITTER_DATE="@$merged" git -C "$D" commit -qam "change $n: merged"
  GIT_COMMITTER_DATE="@$deployed" git -C "$D" tag -a "deploy-$n" -m "deployed; failed=$([ "$restore" != 0 ] && echo yes || echo no) restore_s=$restore"
done < <(tr -d '\015' < "$OUT/dora-plan.txt")
git -C "$D" for-each-ref --format='%(refname:short) %(taggerdate:unix) %(contents:subject)' refs/tags > "$OUT/dora-tags.txt"
git -C "$D" log --reverse --format='%ct %s' > "$OUT/dora-log.txt"
"$PY" - "$(winpath "$OUT/dora-tags.txt")" "$(winpath "$OUT/dora-log.txt")" <<'EOF' | tee "$OUT/s4.txt"
import sys, re, statistics as st
tags = {}
for line in open(sys.argv[1]):
    name, t, subj = line.split(" ", 2); n = int(name.split("-")[1])
    tags[n] = (int(t), "failed=yes" in subj, int(re.search(r"restore_s=(\d+)", subj).group(1)))
first, merged = {}, {}
for line in open(sys.argv[2]):
    t, s = line.split(" ", 1); m = re.match(r"change (\d+): (first commit|merged)", s)
    (first if m.group(2) == "first commit" else merged)[int(m.group(1))] = int(t)
days = (max(v[0] for v in tags.values()) - min(v[0] for v in tags.values())) / 86400
def report(label, deploys, lead, fails, restores):
    print("  %-52s deploys/day %.1f | lead time median %.1f h | change fail rate %2.0f%% | recovery median %.1f h"
          % (label, deploys / days, st.median(lead) / 3600, 100.0 * fails / deploys, st.median(restores) / 3600 if restores else 0))
lead = [tags[n][0] - first[n] for n in tags]
fails = [n for n in tags if tags[n][1]]; rest = [tags[n][2] for n in fails]
print("  history: %d changes, %d deploy tags over %.1f days; failed deploys %s" % (len(first), len(tags), days, fails))
report("honest (commit to deploy, every failure counted)", len(tags), lead, len(fails), rest)
report("gamed: each deploy split into 3 (2 no-op redeploys)", 3 * len(tags), lead, len(fails), rest)
report("gamed: lead time from merge instead of first commit", len(tags), [tags[n][0] - merged[n] for n in tags], len(fails), rest)
report("gamed: failure 4 relabelled 'not a deploy failure'", len(tags), lead, len(fails) - 1, [r for n, r in zip(fails, rest) if n != 4])
EOF
grep -q 'honest .*deploys/day 2.1 | lead time median 4.0 h | change fail rate 17% | recovery median 2.0 h' "$OUT/s4.txt" \
  && grep -q 'split into 3 .*deploys/day 6.4 .*change fail rate  6%' "$OUT/s4.txt" && grep -q 'from merge .*lead time median 1.0 h' "$OUT/s4.txt" \
  && grep -q "relabelled .*change fail rate  8% | recovery median 1.0 h" "$OUT/s4.txt" \
  && ok "the same history gave honest DORA figures from Git timestamps and deploy tags; splitting deploys tripled frequency and cut the failure rate, measuring from merge cut lead time to a quarter, and relabelling one failure halved recovery time" || bad "DORA"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
