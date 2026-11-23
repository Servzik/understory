#!/usr/bin/env bash
# E8 lab: GitOps with Argo CD and Flux, measured on a one-node kind cluster with a Gitea server as the
# Git remote. Sections: pull-based reconciliation (first sync, a push picked up by polling, a push picked
# up after a refresh, as a webhook would trigger); drift and self-heal; pruning; sync waves and hooks
# (including a failing PreSync hook); an ApplicationSet with two environments and promotion of an image
# digest by a Git commit; Flux's source and kustomize controllers doing the same jobs.
# Needs Docker, kind, kubectl, Git, curl and Python 3, and network access to github.com, ghcr.io, quay.io,
# public.ecr.aws and Docker Hub (the Argo CD and Flux manifests and images).
# Removes what it creates (KEEP=1 keeps the cluster and the Git server; the work folder is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
# native Windows git and curl need MSYS to convert /d/... paths; the variable is only for docker and kubectl
git() { env -u MSYS_NO_PATHCONV git "$@"; }
curl() { env -u MSYS_NO_PATHCONV curl "$@"; }
ARGOCD=v3.6.2; FLUX=v2.10.1; GITEA=gitea/gitea:28.4.0; KIND_IMG=kindest/node:v1.37.0; BB=busybox:1.37; BB_OLD=busybox:1.36
CL=e8; GPORT=3301; GIT=e8-git; GUSER=lab; GPASS=lab-pass-$RANDOM$RANDOM
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY=python3
OUT="$HERE/out/e8-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
now() { date +%s.%N; }
since() { "$PY" -c "import sys; print('%.1f' % (float(sys.argv[2]) - float(sys.argv[1])))" "$1" "$(now)"; }
K="kubectl --context kind-$CL"
REPO="$OUT/repo"; RURL="http://$GIT:3000/$GUSER/platform.git"
push() { git -C "$REPO" add -A; git -C "$REPO" commit -qm "$1"; git -C "$REPO" push -q "http://$GUSER:$GPASS@localhost:$GPORT/$GUSER/platform.git" main 2>&1 | grep -v '^remote:' ; git -C "$REPO" rev-parse HEAD; }
app() { $K -n argocd get application "$1" -o jsonpath="$2" 2>/dev/null; }
# waitfor TIMEOUT CMD EXPECTED: poll every 0.5 s until CMD prints EXPECTED; prints the seconds taken or "timeout"
waitfor() { local to=$1 cmd=$2 exp=$3 t0; t0=$(now)
  while [ "$(eval "$cmd")" != "$exp" ]; do
    [ "$("$PY" -c "import sys; print(1 if float(sys.argv[2]) - float(sys.argv[1]) > float(sys.argv[3]) else 0)" "$t0" "$(now)" "$to")" = 1 ] && { echo timeout; return 1; }
    sleep 0.5; done; since "$t0"; }
refresh() { $K -n argocd annotate application "$1" argocd.argoproj.io/refresh=normal --overwrite >/dev/null; }
cleanup() {
  if [ "${KEEP:-0}" != 1 ]; then
    kind delete cluster --name $CL >/dev/null 2>&1
    docker rm -fv $GIT >/dev/null 2>&1
  fi; true; }

section "0. Setup"
kind get clusters 2>/dev/null | grep -qx $CL && { bad "a kind cluster named $CL exists; delete it and run again"; exit 1; }
docker ps -aq --filter name=^$GIT$ | grep -q . && { bad "the $GIT container exists; remove it and run again"; exit 1; }
trap cleanup EXIT
for i in $GITEA $KIND_IMG $BB $BB_OLD; do docker pull -q $i >/dev/null || { bad "cannot pull $i"; exit 1; }; done
curl -sfL "https://raw.githubusercontent.com/argoproj/argo-cd/$ARGOCD/manifests/install.yaml" -o "$OUT/argocd-install.yaml" || { bad "cannot download Argo CD $ARGOCD"; exit 1; }
curl -sfL "https://github.com/fluxcd/flux2/releases/download/$FLUX/install.yaml" -o "$OUT/flux-install.yaml" || { bad "cannot download Flux $FLUX"; exit 1; }
echo "  manifests: Argo CD $ARGOCD sha256 $(sha256sum "$OUT/argocd-install.yaml" | cut -c1-16), Flux $FLUX sha256 $(sha256sum "$OUT/flux-install.yaml" | cut -c1-16)"
t0=$(now); kind create cluster --name $CL --image $KIND_IMG >/dev/null 2>&1 || { bad "kind create failed"; exit 1; }; echo "  kind cluster: $(since $t0) s"
kind load docker-image $BB --name $CL >/dev/null 2>&1
# Gitea on the kind network, so pods resolve it by its container name
docker run -d --name $GIT --network kind -p $GPORT:3000 -e GITEA__security__INSTALL_LOCK=true -e GITEA__database__DB_TYPE=sqlite3 \
  -e GITEA__server__ROOT_URL=http://$GIT:3000/ -e GITEA__webhook__ALLOWED_HOST_LIST='*' $GITEA >/dev/null
curl -sf --retry 90 --retry-all-errors --retry-delay 1 -o /dev/null "http://localhost:$GPORT/api/healthz" || { bad "Gitea did not start"; exit 1; }
docker exec -u git $GIT gitea admin user create --username $GUSER --password "$GPASS" --email lab@example.invalid --admin --must-change-password=false >/dev/null 2>&1
curl -sf -u "$GUSER:$GPASS" -H 'Content-Type: application/json' -d '{"name":"platform","private":false}' "http://localhost:$GPORT/api/v1/user/repos" >/dev/null || { bad "cannot create the repository"; exit 1; }
mkdir -p "$REPO"; git -C "$REPO" init -q -b main; git -C "$REPO" config user.email lab@example.invalid; git -C "$REPO" config user.name lab; git -C "$REPO" config core.autocrlf false
t0=$(now); $K create namespace argocd >/dev/null; $K apply -n argocd --server-side -f "$(winpath "$OUT/argocd-install.yaml")" >/dev/null 2>&1 || { bad "Argo CD apply failed"; exit 1; }
for d in deploy/argocd-repo-server deploy/argocd-applicationset-controller statefulset/argocd-application-controller; do $K -n argocd rollout status $d --timeout=300s >/dev/null || { bad "Argo CD $d not ready"; exit 1; }; done
echo "  Argo CD $ARGOCD: controllers ready $(since $t0) s after apply"
t0=$(now); $K apply --server-side -f "$(winpath "$OUT/flux-install.yaml")" >/dev/null 2>&1 || { bad "Flux apply failed"; exit 1; }
for d in source-controller kustomize-controller; do $K -n flux-system rollout status deploy/$d --timeout=300s >/dev/null || { bad "Flux $d not ready"; exit 1; }; done
echo "  Flux $FLUX: source and kustomize controllers ready $(since $t0) s after apply"
echo "  Argo CD controller settings: $($K -n argocd logs statefulset/argocd-application-controller 2>/dev/null | grep -m1 -oE 'appResyncPeriod=[^,]+, appHardResyncPeriod=[^,]+, appResyncJitter=[^"]+')"
echo "  flag defaults from the binaries: $($K -n argocd exec deploy/argocd-repo-server -- argocd-repo-server --help 2>/dev/null | grep -oE -- '--revision-cache-expiration duration +Cache expiration for cached revision \(default [^)]+\)' | tr -s ' ')"
echo "    $($K -n argocd exec statefulset/argocd-application-controller -- argocd-application-controller --help 2>/dev/null | grep -E -- '--self-heal-backoff-(timeout-seconds|factor|cap-seconds)' | sed -E 's/^ *(--[a-z-]+) int +.*\(default ([0-9]+)\)/\1=\2/' | tr '\n' ' ')"

section "1. Reconciliation: first sync, a push picked up by polling, and by a refresh"
mkdir -p "$REPO/apps/web"
cat > "$REPO/apps/web/web.yaml" <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: web}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      containers:
      - {name: web, image: $BB, command: [sleep, "86400"]}
EOF
cat > "$REPO/apps/web/settings.yaml" <<'EOF'
apiVersion: v1
kind: ConfigMap
metadata: {name: web-settings}
data: {greeting: hello}
EOF
C1=$(push "web v1")
cat <<EOF | $K apply -f - >/dev/null
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: web, namespace: argocd}
spec:
  project: default
  source: {repoURL: '$RURL', targetRevision: main, path: apps/web}
  destination: {server: 'https://kubernetes.default.svc', namespace: web}
  syncPolicy:
    automated: {}
    syncOptions: [CreateNamespace=true]
EOF
FIRST=$(waitfor 120 "app web '{.status.sync.status}/{.status.health.status}/{.status.sync.revision}'" "Synced/Healthy/$C1")
sed -i 's/replicas: 2/replicas: 3/' "$REPO/apps/web/web.yaml"; C2=$(push "web replicas 3")
POLL=$(waitfor 600 "app web '{.status.sync.revision}'" "$C2")
sed -i 's/replicas: 3/replicas: 4/' "$REPO/apps/web/web.yaml"; C3=$(push "web replicas 4")
t0=$(now); refresh web; REFR=$(waitfor 60 "app web '{.status.sync.revision}'" "$C3"); REPL=$(waitfor 60 "$K -n web get deploy web -o jsonpath='{.status.readyReplicas}'" 4)
{
echo "  Application created: Synced and Healthy at ${C1:0:7} after $FIRST s"
echo "  push (replicas 3), nothing else: synced revision ${C2:0:7} after $POLL s (polling)"
echo "  push (replicas 4), then the refresh annotation a webhook would set: synced after $REFR s; 4 replicas ready after $REPL s"
echo "  live replicas: $($K -n web get deploy web -o jsonpath='{.spec.replicas}'); operation: $(app web '{.status.operationState.operation.initiatedBy.automated} {.status.operationState.phase}')"
} | tee "$OUT/s1.txt"
[ "$FIRST" != timeout ] && [ "$POLL" != timeout ] && [ "$REFR" != timeout ] \
  && [ "$("$PY" -c "import sys; print(1 if float(sys.argv[1]) > 5 * float(sys.argv[2]) else 0)" "$POLL" "$REFR")" = 1 ] && grep -q 'live replicas: 4; operation: true Succeeded' "$OUT/s1.txt" \
  && ok "Argo CD pulled from Git: the first sync and a refreshed push took seconds, a push with no refresh waited for the polling cycle; the sync was automated" || bad "reconciliation"

section "2. Drift: a manual change, with and without selfHeal"
$K -n web scale deploy web --replicas=6 >/dev/null
OOS=$(waitfor 60 "app web '{.status.sync.status}'" OutOfSync)
sleep 20; NOHEAL=$($K -n web get deploy web -o jsonpath='{.spec.replicas}')
$K -n argocd patch application web --type merge -p '{"spec":{"syncPolicy":{"automated":{"selfHeal":true}}}}' >/dev/null
HEAL1=$(waitfor 120 "$K -n web get deploy web -o jsonpath='{.spec.replicas}'" 4)
t0=$(now); $K -n web scale deploy web --replicas=7 >/dev/null; HEAL2=$(waitfor 120 "$K -n web get deploy web -o jsonpath='{.spec.replicas}'" 4)
# a field Git does not set: an annotation added by hand
$K -n web annotate deploy web lab/hand-added=yes >/dev/null; sleep 15
HAND=$($K -n web get deploy web -o jsonpath='{.metadata.annotations.lab/hand-added}'); HANDSYNC=$(app web '{.status.sync.status}')
{
echo "  scaled to 6 by hand: OutOfSync after $OOS s; 20 s later, without selfHeal, still $NOHEAL replicas"
echo "  selfHeal enabled: back to 4 after $HEAL1 s; scaled to 7 again: back to 4 after $HEAL2 s"
echo "  an annotation Git does not set, added by hand: still there after 15 s ($HAND), app $HANDSYNC"
echo "  application events: $($K -n argocd get events --field-selector involvedObject.name=web -o jsonpath='{range .items[*]}{.reason}{" "}{end}' | tr ' ' '\n' | sort | uniq -c | tr -s ' \n' ' ')"
} | tee "$OUT/s2.txt"
[ "$OOS" != timeout ] && [ "$NOHEAL" = 6 ] && [ "$HEAL1" != timeout ] && [ "$HEAL2" != timeout ] && [ "$HAND" = yes ] && [ "$HANDSYNC" = Synced ] \
  && ok "a manual scale made the app OutOfSync but stayed until selfHeal was on, then was reverted within seconds; an annotation Git does not mention was neither drift nor reverted" || bad "drift"

section "3. Pruning: a resource removed from Git"
T3=$(date -u +%Y-%m-%dT%H:%M:%SZ)
git -C "$REPO" rm -q apps/web/settings.yaml; C4=$(push "remove settings")
refresh web; waitfor 60 "app web '{.status.sync.revision}'" "$C4" >/dev/null; sleep 60
CM1=$($K -n web get cm web-settings -o name 2>/dev/null || echo gone); ST1=$(app web '{.status.sync.status}')
PRN=$(app web '{range .status.resources[*]}{.kind}/{.name}={.status}{.requiresPruning}{" "}{end}')
# what the controller did for this app in that minute (selfHeal is still on from section 2)
$K -n argocd logs statefulset/argocd-application-controller --since=70s 2>/dev/null | grep '"application":"web"' > "$OUT/s3-controller.log"
ATT=$(grep -c 'Initiated automated sync to' "$OUT/s3-controller.log"); SKIP=$(grep -oE 'Skipping auto-sync[^"]*|[Ss]elf-heal[^"]*' "$OUT/s3-controller.log" | sed -E 's/[0-9]+(\.[0-9]+)?(ms|s)/N\2/g' | sort | uniq -c | sort -rn | head -2 | tr -s ' \n' ' ')
$K -n argocd patch application web --type merge -p '{"spec":{"syncPolicy":{"automated":{"prune":true}}}}' >/dev/null
GONE=$(waitfor 30 "$K -n web get cm web-settings -o name 2>/dev/null || echo gone" gone)
if [ "$GONE" = timeout ]; then
  # an explicit sync operation with prune, as `argocd app sync --prune` sends
  $K -n argocd patch application web --type merge -p '{"operation":{"initiatedBy":{"username":"lab"},"sync":{"prune":true}}}' >/dev/null
  GONE2=$(waitfor 60 "$K -n web get cm web-settings -o name 2>/dev/null || echo gone" gone)
else GONE2=-; fi
{
echo "  ConfigMap removed from Git (${C4:0:7}), prune off, 60 s later: $CM1 still in the cluster, app $ST1; resources: $PRN"
echo "    controller in that minute: $ATT automated sync attempts; most frequent message: $SKIP"
echo "  prune: true added to the automated policy: ConfigMap deleted within 30 s? $GONE; after an explicit sync with prune: $GONE2 s; app $(app web '{.status.sync.status}')"
} | tee "$OUT/s3.txt"
[ "$CM1" = configmap/web-settings ] && [ "$ST1" = OutOfSync ] && echo "$PRN" | grep -q 'ConfigMap/web-settings=OutOfSynctrue' && { [ "$GONE" != timeout ] || [ "$GONE2" != timeout ]; } \
  && ok "with prune off a resource deleted from Git stayed in the cluster (OutOfSync, requires pruning); it was deleted only by a sync with prune" || bad "prune"

section "4. Sync waves and hooks"
mkdir -p "$REPO/apps/ordered"
cat > "$REPO/apps/ordered/all.yaml" <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: migrate
  annotations: {argocd.argoproj.io/hook: PreSync, argocd.argoproj.io/hook-delete-policy: BeforeHookCreation}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers: [{name: m, image: $BB, command: [sh, -c, "sleep 3; echo migrated"]}]
---
apiVersion: v1
kind: ConfigMap
metadata: {name: config, annotations: {argocd.argoproj.io/sync-wave: "-1"}}
data: {version: "1"}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: api, annotations: {argocd.argoproj.io/sync-wave: "0"}}
spec:
  replicas: 1
  selector: {matchLabels: {app: api}}
  template:
    metadata: {labels: {app: api}}
    spec:
      containers: [{name: api, image: $BB, command: [sleep, "86400"]}]
---
apiVersion: v1
kind: Service
metadata: {name: api, annotations: {argocd.argoproj.io/sync-wave: "1"}}
spec: {selector: {app: api}, ports: [{port: 80}]}
---
apiVersion: batch/v1
kind: Job
metadata:
  name: smoke
  annotations: {argocd.argoproj.io/hook: PostSync, argocd.argoproj.io/hook-delete-policy: BeforeHookCreation}
spec:
  backoffLimit: 0
  template:
    spec:
      restartPolicy: Never
      containers: [{name: s, image: $BB, command: [sh, -c, "echo smoke ok"]}]
EOF
C5=$(push "ordered app")
cat <<EOF | $K apply -f - >/dev/null
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: ordered, namespace: argocd}
spec:
  project: default
  source: {repoURL: '$RURL', targetRevision: main, path: apps/ordered}
  destination: {server: 'https://kubernetes.default.svc', namespace: ordered}
  syncPolicy:
    automated: {}
    syncOptions: [CreateNamespace=true]
EOF
W1=$(waitfor 180 "app ordered '{.status.operationState.phase}/{.status.sync.revision}'" "Succeeded/$C5")
$K -n argocd get application ordered -o json > "$OUT/ordered-1.json"
for o in job/migrate configmap/config deploy/api service/api job/smoke; do echo "$o $($K -n ordered get $o -o jsonpath='{.metadata.creationTimestamp}' 2>/dev/null)"; done > "$OUT/ordered-created.txt"
# a failing PreSync hook: the new image must not roll out
sed -i 's/sleep 3; echo migrated/echo migration failed; exit 1/; s/version: "1"/version: "2"/' "$REPO/apps/ordered/all.yaml"
sed -i "0,/image: $BB, command: \[sleep/s//image: $BB_OLD, command: [sleep/" "$REPO/apps/ordered/all.yaml"
C6=$(push "failing migration")
hookfailed() { app ordered '{.status.operationState.operation.sync.revision}/{.status.operationState.syncResult.resources[?(@.hookPhase=="Failed")].name}'; }
refresh ordered; W2=$(waitfor 180 hookfailed "$C6/migrate")
# watch for a minute: does the failed operation end, or is it retried?
sleep 60
$K -n argocd get application ordered -o json > "$OUT/ordered-2.json"
{
"$PY" - "$(winpath "$OUT/ordered-1.json")" "$(winpath "$OUT/ordered-2.json")" "$(winpath "$OUT/ordered-created.txt")" <<'EOF'
import json, sys
for i, f in enumerate(sys.argv[1:3], 1):
    a = json.load(open(f)); op = a["status"]["operationState"]
    res = op.get("syncResult", {}).get("resources", [])
    print("    sync %d: phase %s; retryCount %s; message: %s" % (i, op["phase"], op.get("retryCount", 0), op.get("message", "")[:110]))
    if i == 2: print("      spec.syncPolicy as stored: %s" % json.dumps(a["spec"].get("syncPolicy", {}), separators=(",", ":")))
    print("      results in order: %s" % ", ".join("%s/%s %s%s" % (r["kind"], r["name"], r.get("syncPhase", ""), (" " + r.get("hookPhase", "")) if r.get("hookType") else (" " + r.get("status", ""))) for r in res))
print("    created (to the second): %s" % "; ".join(l.strip() for l in open(sys.argv[3])))
EOF
echo "    after the failed hook: api image $($K -n ordered get deploy api -o jsonpath='{.spec.template.spec.containers[0].image}'), config version $($K -n ordered get cm config -o jsonpath='{.data.version}'); migrate log: $($K -n ordered logs job/migrate 2>/dev/null | head -1)"
} | tee "$OUT/s4.txt"
echo "  first sync $W1 s, failed hook seen $W2 s after the refresh (then 60 s of watching)" | tee -a "$OUT/s4.txt"
[ "$W1" != timeout ] && [ "$W2" != timeout ] && grep -q 'sync 1: phase Succeeded' "$OUT/s4.txt" && grep -qE 'sync 2: phase (Failed|Running)' "$OUT/s4.txt" && grep -q 'Job/migrate PreSync Failed' "$OUT/s4.txt" \
  && grep -q "results in order: Namespace/ordered PreSync Synced, Job/migrate PreSync Succeeded, ConfigMap/config Sync Synced, Deployment/api Sync Synced, Service/api Sync Synced, Job/smoke PostSync Succeeded" "$OUT/s4.txt" \
  && grep -q "api image $BB, config version 1" "$OUT/s4.txt" \
  && ok "the PreSync hook ran first, then waves -1, 0 and 1, then the PostSync hook; a failing PreSync hook stopped the sync before wave -1, so neither the new image nor the new ConfigMap was applied" || bad "waves and hooks"

section "5. ApplicationSet: two environments, promotion by commit"
DNEW=$(docker inspect $BB --format '{{index .RepoDigests 0}}' | cut -d@ -f2); DOLD=$(docker inspect $BB_OLD --format '{{index .RepoDigests 0}}' | cut -d@ -f2)
mkdir -p "$REPO/envs/base" "$REPO/envs/dev" "$REPO/envs/prod"
cat > "$REPO/envs/base/deploy.yaml" <<'EOF'
apiVersion: apps/v1
kind: Deployment
metadata: {name: shop}
spec:
  replicas: 1
  selector: {matchLabels: {app: shop}}
  template:
    metadata: {labels: {app: shop}}
    spec:
      containers: [{name: shop, image: busybox, command: [sleep, "86400"]}]
EOF
printf 'resources: [deploy.yaml]\n' > "$REPO/envs/base/kustomization.yaml"
for e in dev prod; do printf 'resources: [../base]\nimages:\n- name: busybox\n  digest: %s\n' "$DOLD" > "$REPO/envs/$e/kustomization.yaml"; done
C7=$(push "envs at the old digest")
cat <<EOF | $K apply -f - >/dev/null
apiVersion: argoproj.io/v1alpha1
kind: ApplicationSet
metadata: {name: shop, namespace: argocd}
spec:
  goTemplate: true
  generators:
  - list:
      elements: [{env: dev}, {env: prod}]
  template:
    metadata: {name: 'shop-{{.env}}'}
    spec:
      project: default
      source: {repoURL: '$RURL', targetRevision: main, path: 'envs/{{.env}}'}
      destination: {server: 'https://kubernetes.default.svc', namespace: 'shop-{{.env}}'}
      syncPolicy:
        automated: {}
        syncOptions: [CreateNamespace=true]
EOF
G1=$(waitfor 180 "app shop-prod '{.status.sync.status}/{.status.health.status}'" Synced/Healthy); waitfor 120 "app shop-dev '{.status.sync.status}/{.status.health.status}'" Synced/Healthy >/dev/null
img() { $K -n shop-$1 get deploy shop -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*@sha256:\(.\{12\}\).*/\1/'; }
I1="dev $(img dev), prod $(img prod)"
sed -i "s/$DOLD/$DNEW/" "$REPO/envs/dev/kustomization.yaml"; C8=$(push "dev: new digest"); refresh shop-dev
waitfor 120 "app shop-dev '{.status.sync.revision}'" "$C8" >/dev/null; waitfor 60 "$K -n shop-dev get deploy shop -o jsonpath='{.status.updatedReplicas}/{.status.readyReplicas}'" 1/1 >/dev/null
I2="dev $(img dev), prod $(img prod)"
sed -i "s/$DOLD/$DNEW/" "$REPO/envs/prod/kustomization.yaml"; C9=$(push "promote to prod"); refresh shop-prod
P=$(waitfor 120 "app shop-prod '{.status.sync.revision}'" "$C9")
I3="dev $(img dev), prod $(img prod)"
# the ApplicationSet owns its Applications: a hand edit to a generated Application is put back
$K -n argocd patch application shop-prod --type merge -p '{"spec":{"source":{"path":"envs/dev"}}}' >/dev/null
BACK=$(waitfor 60 "app shop-prod '{.spec.source.path}'" envs/prod)
{
echo "  generated applications: $($K -n argocd get applications -l '!no-such-label' -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}' | tr ' ' '\n' | grep shop | tr '\n' ' ')(owner: $(app shop-prod '{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}'))"
echo "  digests: old ${DOLD:7:12} (busybox:1.36), new ${DNEW:7:12} (busybox:1.37)"
echo "  start: $I1; after the dev commit: $I2; after the promotion commit ${C9:0:7}: $I3 (prod synced $P s after its refresh)"
echo "  promotion diff: $(git -C "$REPO" show --stat --format= HEAD | head -1 | tr -s ' ')"
echo "  shop-prod path edited by hand to envs/dev: put back to envs/prod after $BACK s"
} | tee "$OUT/s5.txt"
[ "$G1" != timeout ] && [ "$I1" = "dev ${DOLD:7:12}, prod ${DOLD:7:12}" ] && [ "$I2" = "dev ${DNEW:7:12}, prod ${DOLD:7:12}" ] && [ "$I3" = "dev ${DNEW:7:12}, prod ${DNEW:7:12}" ] \
  && grep -q 'owner: ApplicationSet/shop' "$OUT/s5.txt" && [ "$BACK" != timeout ] \
  && ok "one ApplicationSet generated an Application per environment; a digest change in dev's folder changed only dev, and promotion to prod was a one-file commit; a hand edit to a generated Application was reverted by the ApplicationSet controller" || bad "ApplicationSet"

section "6. Flux: the same jobs with source-controller and kustomize-controller"
mkdir -p "$REPO/flux/web"
sed 's/replicas: 4/replicas: 2/; s/replicas: 3/replicas: 2/' "$REPO/apps/web/web.yaml" > "$REPO/flux/web/web.yaml"
printf 'apiVersion: v1\nkind: ConfigMap\nmetadata: {name: fweb-settings}\ndata: {greeting: hello}\n' > "$REPO/flux/web/settings.yaml"
F1C=$(push "flux web")
$K create namespace fweb >/dev/null
cat <<EOF | $K apply -f - >/dev/null
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata: {name: platform, namespace: flux-system}
spec: {interval: 1m, url: '$RURL', ref: {branch: main}}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: fweb, namespace: flux-system}
spec:
  interval: 1m
  path: ./flux/web
  prune: true
  targetNamespace: fweb
  sourceRef: {kind: GitRepository, name: platform}
EOF
fk() { $K -n flux-system get kustomization fweb -o jsonpath="$1" 2>/dev/null; }
fready() { $K -n flux-system get $1 -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null; }
FF=$(waitfor 180 "fk '{.status.lastAppliedRevision}'" "main@sha1:$F1C")
sed -i 's/replicas: 2/replicas: 3/' "$REPO/flux/web/web.yaml"; F2C=$(push "flux replicas 3")
FP=$(waitfor 200 "fk '{.status.lastAppliedRevision}'" "main@sha1:$F2C")
sed -i 's/replicas: 3/replicas: 4/' "$REPO/flux/web/web.yaml"; F3C=$(push "flux replicas 4")
t0=$(now); $K -n flux-system annotate gitrepository platform reconcile.fluxcd.io/requestedAt="$(date +%s%N)" --overwrite >/dev/null
FR=$(waitfor 120 "fk '{.status.lastAppliedRevision}'" "main@sha1:$F3C")
$K -n fweb scale deploy web --replicas=8 >/dev/null; sleep 3; FD=$($K -n fweb get deploy web -o jsonpath='{.spec.replicas}')
$K -n flux-system annotate kustomization fweb reconcile.fluxcd.io/requestedAt="$(date +%s%N)" --overwrite >/dev/null
FH=$(waitfor 120 "$K -n fweb get deploy web -o jsonpath='{.spec.replicas}'" 4)
git -C "$REPO" rm -q flux/web/settings.yaml; F4C=$(push "flux remove settings")
$K -n flux-system annotate gitrepository platform reconcile.fluxcd.io/requestedAt="$(date +%s%N)" --overwrite >/dev/null
FPR=$(waitfor 120 "$K -n fweb get cm fweb-settings -o name 2>/dev/null || echo gone" gone)
{
echo "  GitRepository and Kustomization (interval 1m) created: applied main@${F1C:0:7} after $FF s"
echo "  push (replicas 3), nothing else: applied after $FP s; push (replicas 4) and a reconcile request on the GitRepository: applied after $FR s"
echo "  scaled to 8 by hand: 3 s later $FD replicas; reconcile request on the Kustomization: back to 4 after $FH s"
echo "  ConfigMap removed from Git (prune: true) and a reconcile request: deleted after $FPR s"
echo "  inventory entries: $(fk '{.status.inventory.entries[*].id}')"
echo "  Ready: GitRepository $(fready gitrepository/platform), Kustomization $(fready kustomization/fweb); controllers: $($K -n flux-system get deploy -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}')"
} | tee "$OUT/s6.txt"
[ "$FF" != timeout ] && [ "$FP" != timeout ] && [ "$FR" != timeout ] && [ "$FD" = 8 ] && [ "$FH" != timeout ] && [ "$FPR" != timeout ] \
  && [ "$("$PY" -c "import sys; print(1 if float(sys.argv[1]) > 3 * float(sys.argv[2]) else 0)" "$FP" "$FR")" = 1 ] \
  && ok "Flux applied from Git, picked up a push on its interval or at once on a reconcile request, reverted a manual scale when it reconciled, and pruned a resource removed from Git (prune: true)" || bad "Flux"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
