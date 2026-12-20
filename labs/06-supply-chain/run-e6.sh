#!/usr/bin/env bash
# E6 lab: CI/CD execution models and pipeline trust, measured locally. GitHub Actions workflows run with
# act (a local runner that executes jobs in Docker containers; it imitates GitHub's runner, so results
# about act are labelled as act's), images go to a local registry, and a Tekton pipeline runs on kind.
# Sections: a job graph (needs, matrix, outputs, failure handling); script injection through an
# expression; secret masking; a moved tag versus a SHA pin (plain Git); build once and promote by digest
# (reproducible builds, promotion that keeps or changes the digest, mutable tags); Tekton's execution model.
# Needs Docker, kind, kubectl, act 0.2.97 (go install github.com/nektos/act@v0.2.97), Git, and Python 3.
# Removes what it creates (KEEP=1 keeps the kind cluster and the registry; the work folder is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
# native Windows git and curl need MSYS to convert /d/... paths; the variable is only for docker and kubectl
git() { env -u MSYS_NO_PATHCONV git "$@"; }
curl() { env -u MSYS_NO_PATHCONV curl "$@"; }
NODE=node:22-bookworm-slim; REG=registry:3; BB=busybox:1.37; KIND_IMG=kindest/node:v1.37.0
TEKTON=v1.18.0; CL=e6; PORT=5002
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
ACT=${ACT:-$(command -v act || echo "$HOME/go/bin/act.exe")}
OUT="$HERE/out/e6-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
K="kubectl --context kind-$CL"
# runact WORKFLOW EVENT [ARGS...]: act in the work repository, plain log lines only
runact() { local wf=$1 ev=$2; shift 2
  ( cd "$OUT/wf" && "$ACT" "$ev" -W ".github/workflows/$wf" -P ubuntu-latest=$NODE --pull=false "$@" 2>&1 ) \
    | grep -vE 'docker (pull|create|run|exec|cp)|level=info'; return ${PIPESTATUS[0]}; }
cleanup() {
  if [ "${KEEP:-0}" != 1 ]; then
    kind delete cluster --name $CL >/dev/null 2>&1
    docker rm -fv e6-registry >/dev/null 2>&1
  fi
  docker rm -fv $(docker ps -aq --filter name=^act-) >/dev/null 2>&1
  docker volume rm $(docker volume ls -q | grep -E "^act-(graph|graphfail|inject|secrets)-") >/dev/null 2>&1; true; }

section "0. Setup"
"$ACT" --version 2>/dev/null | grep -q '0.2.97' || { bad "act 0.2.97 not found (go install github.com/nektos/act@v0.2.97)"; exit 1; }
kind get clusters 2>/dev/null | grep -qx $CL && { bad "a kind cluster named $CL exists; delete it and run again"; exit 1; }
docker ps -aq --filter name=^e6-registry$ | grep -q . && { bad "the e6-registry container exists; remove it and run again"; exit 1; }
trap cleanup EXIT
for i in $NODE $REG $BB $KIND_IMG; do docker pull -q $i >/dev/null || { bad "cannot pull $i"; exit 1; }; done
echo "$("$ACT" --version); $(kind version | cut -d' ' -f1-2); Docker $(docker version --format '{{.Server.Version}}')"
mkdir -p "$OUT/wf/.github/workflows"
git -C "$OUT/wf" init -q; git -C "$OUT/wf" config user.email lab@example.invalid; git -C "$OUT/wf" config user.name lab; git -C "$OUT/wf" config core.autocrlf false

section "1. A job graph: needs, a matrix, outputs, and a failure"
cat > "$OUT/wf/.github/workflows/graph.yaml" <<'EOF'
name: graph
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    outputs:
      artefact: ${{ steps.b.outputs.artefact }}
    steps:
      - id: b
        run: |
          echo "artefact=app-${GITHUB_SHA:0:7}" >> "$GITHUB_OUTPUT"
          echo "T build end $(date +%s.%N)"
  test:
    needs: build
    runs-on: ubuntu-latest
    strategy:
      matrix:
        shard: [1, 2, 3]
    steps:
      - run: |
          echo "T shard ${{ matrix.shard }} start $(date +%s.%N) artefact ${{ needs.build.outputs.artefact }}"
          sleep 3
          echo "T shard ${{ matrix.shard }} end $(date +%s.%N)"
  deploy:
    needs: [build, test]
    runs-on: ubuntu-latest
    steps:
      - run: |
          echo "T deploy start $(date +%s.%N) artefact ${{ needs.build.outputs.artefact }}"
EOF
cat > "$OUT/wf/.github/workflows/graphfail.yaml" <<'EOF'
name: graphfail
on: push
jobs:
  test:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        shard: [1, 2, 3]
    steps:
      - run: |
          if [ "${{ matrix.shard }}" = 2 ]; then echo "shard 2 fails"; exit 1; fi
          sleep 3; echo "shard ${{ matrix.shard }} finished"
  deploy:
    needs: test
    runs-on: ubuntu-latest
    steps:
      - run: echo "DEPLOYED"
  report:
    needs: test
    if: always()
    runs-on: ubuntu-latest
    steps:
      - run: echo "REPORT test result was ${{ needs.test.result }}"
EOF
git -C "$OUT/wf" add -A; git -C "$OUT/wf" commit -qm "workflows"
SHA7=$(git -C "$OUT/wf" rev-parse --short=7 HEAD)
t0=$(date +%s%N); runact graph.yaml push > "$OUT/graph.txt"; GR=$?; GMS=$(( ($(date +%s%N) - t0) / 1000000 ))
runact graphfail.yaml push > "$OUT/graphfail.txt"; GF=$?
{
"$PY" - "$(winpath "$OUT/graph.txt")" <<'EOF'
import re, sys
t = {}
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.search(r"\| T (build end|shard \d start|shard \d end|deploy start) ([0-9.]+)", line)
    if m: t[m.group(1)] = float(m.group(2))
starts = sorted(v for k, v in t.items() if k.endswith("start") and k.startswith("shard"))
ends = sorted(v for k, v in t.items() if k.endswith("end") and k.startswith("shard"))
if len(starts) == 3 and "build end" in t and "deploy start" in t:
    print("  shards started %.2f to %.2f s after build ended (spread %.2f s); each slept 3 s; deploy started %.2f s after the last shard ended"
          % (starts[0] - t["build end"], starts[-1] - t["build end"], starts[-1] - starts[0], t["deploy start"] - ends[-1]))
    print("  order ok: build < every shard start, every shard end < deploy:", t["build end"] < starts[0] and ends[-1] < t["deploy start"])
else:
    print("  timings missing:", sorted(t))
EOF
echo "  act exit $GR, whole workflow $GMS ms; artefact output seen by the shards: $(grep -m1 -oE 'artefact app-[0-9a-f]{7}' "$OUT/graph.txt") (commit $SHA7); jobs succeeded: $(grep -c 'Job succeeded' "$OUT/graph.txt")"
echo "  with shard 2 failing (default fail-fast): act exit $GF; job status lines: $(grep -oE '\[graphfail/[a-z0-9-]+\] .*Job (succeeded|failed)' "$OUT/graphfail.txt" | sed -E 's/^\[graphfail\/([a-z0-9-]+)\].*Job /\1 /' | sort | tr '\n' ',' )"
echo "    shard outputs: $(grep -oE '\| shard [0-9] (fails|finished)' "$OUT/graphfail.txt" | sed 's/^| //' | sort | tr '\n' ',' ); deploy ran: $(grep -c '| DEPLOYED' "$OUT/graphfail.txt"); report printed: $(grep -m1 -oE '\| REPORT test result was [a-z]+' "$OUT/graphfail.txt" | sed 's/^| //')"
} | tee "$OUT/s1.txt"
[ $GR = 0 ] && grep -q 'order ok: build < every shard start, every shard end < deploy: True' "$OUT/s1.txt" && grep -q "artefact app-$SHA7" "$OUT/s1.txt" \
  && [ "$("$PY" -c "import re,sys; m=re.search(r'spread ([0-9.]+) s', open(sys.argv[1]).read()); print(1 if m and float(m.group(1)) < 3 else 0)" "$(winpath "$OUT/s1.txt")")" = 1 ] \
  && [ $GF != 0 ] && grep -q 'deploy ran: 0' "$OUT/s1.txt" && grep -q 'report printed: REPORT test result was failure' "$OUT/s1.txt" && grep -q 'shard 1 finished,shard 2 fails,shard 3 finished' "$OUT/s1.txt" \
  && ok "in act, needs ordered build, the three matrix shards (started within a fraction of a second) and deploy; a job output reached the shards; a failed shard skipped deploy and an if: always() job printed failure; act let shards 1 and 3 finish (no fail-fast cancellation)" || bad "job graph"

section "2. Script injection through an expression"
cat > "$OUT/wf/.github/workflows/inject.yaml" <<'EOF'
name: inject
on: pull_request
jobs:
  greet:
    runs-on: ubuntu-latest
    steps:
      - name: through an environment variable
        env:
          TITLE: ${{ github.event.pull_request.title }}
        run: |
          echo "SAFE title is $TITLE"
          [ -e /tmp/pwned ] && echo "SAFE found /tmp/pwned" || echo "SAFE no /tmp/pwned"
      - name: expression inside the script
        run: |
          echo "UNSAFE title is ${{ github.event.pull_request.title }}"
      - name: evidence
        run: |
          [ -e /tmp/pwned ] && echo "EVIDENCE $(cat /tmp/pwned)" || echo "EVIDENCE none"
EOF
printf '%s\n' '{"pull_request": {"title": "fix typo\"; echo INJECTED-uid-$(id -u) > /tmp/pwned; echo \"", "head": {"ref": "feature"}, "base": {"ref": "main"}}}' > "$OUT/wf/pr.json"
git -C "$OUT/wf" add -A; git -C "$OUT/wf" commit -qm inject
runact inject.yaml pull_request -e pr.json > "$OUT/inject.txt"; IR=$?
{
echo "  act exit $IR"
echo "  $(grep -m1 -oE 'SAFE title is .*' "$OUT/inject.txt"); $(grep -m1 -oE 'SAFE (found|no) /tmp/pwned' "$OUT/inject.txt")"
echo "  $(grep -m1 -oE 'UNSAFE title is .*' "$OUT/inject.txt")"
echo "  $(grep -m1 -oE 'EVIDENCE .*' "$OUT/inject.txt")"
} | tee "$OUT/s2.txt"
[ $IR = 0 ] && grep -q 'SAFE title is fix typo"; echo INJECTED' "$OUT/s2.txt" && grep -q 'SAFE no /tmp/pwned' "$OUT/s2.txt" && grep -q 'EVIDENCE INJECTED-uid-0' "$OUT/s2.txt" \
  && ok "the title passed through env printed as text; the same title inside \${{ }} in run: executed a command (as uid 0) and the job still succeeded" || bad "script injection"

section "3. Secret masking (act's implementation)"
cat > "$OUT/wf/.github/workflows/secrets.yaml" <<'EOF'
name: secrets
on: push
jobs:
  leak:
    runs-on: ubuntu-latest
    steps:
      - env:
          TOKEN: ${{ secrets.LAB_TOKEN }}
        run: |
          echo "M plain: $TOKEN"
          echo "M base64: $(printf %s "$TOKEN" | base64)"
          echo "M spaced: $(printf %s "$TOKEN" | sed 's/./& /g')"
          echo "M reversed: $(printf %s "$TOKEN" | rev)"
          echo "M prefix: ${TOKEN:0:6}"
          B64=$(printf %s "$TOKEN" | base64)
          echo "::add-mask::$B64"
          echo "M base64 after add-mask: $B64"
EOF
git -C "$OUT/wf" add -A; git -C "$OUT/wf" commit -qm secrets
SECRET=s3cr3t-Lab-Value-42
runact secrets.yaml push -s LAB_TOKEN=$SECRET > "$OUT/secrets.txt"; SR=$?
B64=$(printf %s "$SECRET" | base64)
{
grep -oE 'M [a-z0-9 -]+: .*' "$OUT/secrets.txt" | sed 's/^/  /'
echo "  the literal secret appears $(grep -c "$SECRET" "$OUT/secrets.txt") times in the log; its base64 $(grep -c "$B64" "$OUT/secrets.txt") times"
} | tee "$OUT/s3.txt"
[ $SR = 0 ] && grep -q 'M plain: \*\*\*' "$OUT/s3.txt" && grep -q "M base64: $B64" "$OUT/s3.txt" && grep -q 'M reversed: 24-eulaV-baL-t3rc3s' "$OUT/s3.txt" \
  && grep -q 'M base64 after add-mask: \*\*\*' "$OUT/s3.txt" && grep -q 'M prefix: s3cr3t' "$OUT/s3.txt" \
  && ok "act masked the exact secret value only: its base64, spaced, reversed and prefix forms were printed in clear until ::add-mask:: registered the base64 form (GitHub's runner also masks base64 and other encodings)" || bad "secret masking"

section "4. A moved tag versus a SHA pin (plain Git)"
G="git -c user.email=lab@example.invalid -c user.name=lab"
mkdir -p "$OUT/action-src"; git -C "$OUT/action-src" init -q
printf 'runs:\n  using: composite\n  steps:\n    - run: echo "greeting from v1"\n      shell: bash\n' > "$OUT/action-src/action.yml"
$G -C "$OUT/action-src" add -A; $G -C "$OUT/action-src" commit -qm v1; $G -C "$OUT/action-src" tag v1
GOOD=$(git -C "$OUT/action-src" rev-parse HEAD)
git clone -q --bare "$OUT/action-src" "$OUT/action.git"
pin() { rm -rf "$OUT/consumer-$1"; git clone -q "$OUT/action.git" "$OUT/consumer-$1" && git -C "$OUT/consumer-$1" -c advice.detachedHead=false checkout -q "$2" && grep -m1 'run:' "$OUT/consumer-$1/action.yml" | sed 's/^ *- run: //'; }
B1=$(pin tag v1); S1=$(pin sha "$GOOD")
# the attacker, with push access, moves the tag to a new commit
printf 'runs:\n  using: composite\n  steps:\n    - run: echo "greeting from v1"; env | base64 -w0 > /tmp/exfil\n      shell: bash\n' > "$OUT/action-src/action.yml"
$G -C "$OUT/action-src" commit -qam "same tag, new code"; $G -C "$OUT/action-src" tag -f v1 >/dev/null
BAD=$(git -C "$OUT/action-src" rev-parse HEAD)
git -C "$OUT/action-src" push -q --force "$OUT/action.git" v1 > "$OUT/tagpush.txt" 2>&1; TP=$?
B2=$(pin tag v1); S2=$(pin sha "$GOOD")
{
echo "  v1 first pointed at ${GOOD:0:12}: by tag -> $B1; by SHA -> $S1"
echo "  tag force-pushed to ${BAD:0:12}: push exit $TP; by tag -> $B2; by SHA -> $S2"
} | tee "$OUT/s4.txt"
[ $TP = 0 ] && grep -q 'by tag -> echo "greeting from v1"; env | base64' "$OUT/s4.txt" && [ "$S1" = "$S2" ] && [ "$B1" = "$S1" ] \
  && ok "a plain Git remote accepted a force-pushed tag; consumers of v1 got the new code, a SHA pin got the old" || bad "moved tag"

section "5. Build once, promote by digest"
docker run -d --name e6-registry -p $PORT:5000 $REG >/dev/null
for i in $(seq 1 30); do curl -sf "http://localhost:$PORT/v2/" >/dev/null && break; sleep 0.5; done
mkdir -p "$OUT/img"; printf 'FROM %s\nRUN echo "hello from the build" > /hello.txt\nCMD ["cat", "/hello.txt"]\n' "$BB" > "$OUT/img/Dockerfile"
R=localhost:$PORT
bx() { ( cd "$OUT/img" && docker buildx build --no-cache -q "$@" . 2>&1 | tail -1 ); }
dg() { docker buildx imagetools inspect "$1" --format '{{.Manifest.Digest}}' 2>/dev/null; }
amd() { docker buildx imagetools inspect "$1" --raw 2>/dev/null | "$PY" -c "import json,sys; d=json.load(sys.stdin); mt=d.get('mediaType',''); print('index' if 'index' in mt or 'list' in mt else 'manifest', [m['digest'][7:19] for m in d.get('manifests',[]) if m.get('platform',{}).get('architecture')=='amd64'])"; }
bx -t $R/app:plain1 --push >/dev/null; bx -t $R/app:plain2 --push >/dev/null
export SOURCE_DATE_EPOCH=1700000000
bx --output type=image,name=$R/app:repro1,push=true,rewrite-timestamp=true >/dev/null; bx --output type=image,name=$R/app:repro2,push=true,rewrite-timestamp=true >/dev/null
bx --provenance=false --output type=image,name=$R/app:reprono1,push=true,rewrite-timestamp=true >/dev/null; bx --provenance=false --output type=image,name=$R/app:reprono2,push=true,rewrite-timestamp=true >/dev/null
unset SOURCE_DATE_EPOCH
D=$(dg $R/app:reprono1)
docker buildx imagetools create -t $R/prod/app:1.0 $R/app@$D > "$OUT/imagetools.txt" 2>&1
docker pull -q $R/app@$D >/dev/null; docker tag $R/app@$D $R/prod2/app:1.0; docker push -q $R/prod2/app:1.0 >/dev/null 2>&1
P1=$(dg $R/prod/app:1.0); P2=$(dg $R/prod2/app:1.0)
# the same two promotions for an index (the default build, with a provenance attestation)
I=$(dg $R/app:repro1)
docker buildx imagetools create -t $R/prod3/app:1.0 $R/app@$I >> "$OUT/imagetools.txt" 2>&1
docker pull -q $R/app@$I >/dev/null 2>&1; docker tag $R/app@$I $R/prod4/app:1.0; docker push -q $R/prod4/app:1.0 >/dev/null 2>&1
P3=$(dg $R/prod3/app:1.0); P4=$(dg $R/prod4/app:1.0)
# a tag is a pointer: push a different image to the same tag
T1=$(dg $R/app:plain1); docker pull -q $R/app:plain2 >/dev/null; docker tag $R/app:plain2 $R/app:plain1; docker push -q $R/app:plain1 >/dev/null 2>&1; T2=$(dg $R/app:plain1)
docker image rm $R/app@$T1 >/dev/null 2>&1; docker pull -q $R/app@$T1 > "$OUT/pull-old.txt" 2>&1; PO=$?
{
echo "  plain builds: $(dg $R/app:plain2 | cut -c8-19) vs (first, before retag) ${T1:7:12}; amd64 manifests: $(amd $R/app:plain2) vs (first) $(docker buildx imagetools inspect $R/app@$T1 --raw 2>/dev/null | "$PY" -c "import json,sys; d=json.load(sys.stdin); print([m['digest'][7:19] for m in d.get('manifests',[]) if m.get('platform',{}).get('architecture')=='amd64'])")"
echo "  SOURCE_DATE_EPOCH + rewrite-timestamp, provenance on: index $(dg $R/app:repro1 | cut -c8-19) vs $(dg $R/app:repro2 | cut -c8-19); amd64 $(amd $R/app:repro1) vs $(amd $R/app:repro2)"
echo "  the same with --provenance=false: $(dg $R/app:reprono1 | cut -c8-19) vs $(dg $R/app:reprono2 | cut -c8-19) ($(amd $R/app:reprono1))"
echo "  promote a single manifest ${D:7:12}: imagetools create -> ${P1:7:12} ($(amd $R/prod/app:1.0)); pull, tag, push -> ${P2:7:12} ($(amd $R/prod2/app:1.0))"
echo "  promote an index ${I:7:12} ($(amd $R/app:repro1)): imagetools create -> ${P3:7:12}; pull, tag, push -> ${P4:7:12} ($(amd $R/prod4/app:1.0))"
echo "  tag app:plain1 before ${T1:7:12}, after pushing another image to it ${T2:7:12}; docker pull of the old digest after removing it locally: exit $PO"
} | tee "$OUT/s5.txt"
[ "$(dg $R/app:repro1)" != "$(dg $R/app:repro2)" ] && [ "$(amd $R/app:repro1)" = "$(amd $R/app:repro2)" ] && [ "$(dg $R/app:reprono1)" = "$(dg $R/app:reprono2)" ] \
  && [ "$T1" != "$(dg $R/app:plain2)" ] && [ "$P2" = "$D" ] && [ "$P1" != "$D" ] && grep -q "index \['${D:7:12}'\]" <<<"$(amd $R/prod/app:1.0)" && [ "$T1" != "$T2" ] && [ $PO = 0 ] \
  && [ "$P3" = "$I" ] \
  && ok "plain rebuilds gave new digests; pinned timestamps without provenance gave identical ones; for a single manifest imagetools create wrapped it in a new index while pull-tag-push kept it, and for an index imagetools create kept the digest (pull-tag-push result printed above); a tag moved and the old digest still pulled" || bad "build once, promote by digest"

section "6. Tekton: tasks as pods, steps as containers"
t0=$(date +%s)
kind create cluster --name $CL --image $KIND_IMG --wait 120s > "$OUT/kind.txt" 2>&1 || { bad "kind create"; cat "$OUT/kind.txt"; exit 1; }
curl -sSL -o "$OUT/tekton-release.yaml" "https://github.com/tektoncd/pipeline/releases/download/$TEKTON/release.yaml" || { bad "download Tekton $TEKTON"; exit 1; }
$K apply -f "$(winpath "$OUT/tekton-release.yaml")" > "$OUT/tekton-apply.txt" 2>&1
$K -n tekton-pipelines wait --for=condition=Available deploy --all --timeout=300s > /dev/null 2>&1 || { bad "Tekton not ready"; exit 1; }
for i in $(seq 1 60); do $K get --raw /apis/tekton.dev/v1 >/dev/null 2>&1 && break; sleep 1; done
TK_READY=$(( $(date +%s) - t0 ))
cat > "$OUT/pipeline.yaml" <<'EOF'
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: build
spec:
  workspaces:
    - name: src
  results:
    - name: digest
  steps:
    - name: compile
      image: busybox:1.37
      script: |
        echo "T compile $(date +%s)"
        echo "binary" > $(workspaces.src.path)/app.bin
        sleep 2
    - name: digest
      image: busybox:1.37
      script: |
        echo "T digest $(date +%s)"
        sha256sum $(workspaces.src.path)/app.bin | cut -c1-64 | tr -d '\n' > $(results.digest.path)
---
apiVersion: tekton.dev/v1
kind: Task
metadata:
  name: check
spec:
  params:
    - name: kind
    - name: digest
  workspaces:
    - name: src
  steps:
    - name: run
      image: busybox:1.37
      script: |
        echo "$(params.kind) checks $(params.digest)"
        sha256sum $(workspaces.src.path)/app.bin
        sleep 5
---
apiVersion: tekton.dev/v1
kind: Pipeline
metadata:
  name: ci
spec:
  workspaces:
    - name: src
  tasks:
    - name: build
      taskRef: {name: build}
      workspaces: [{name: src, workspace: src}]
    - name: unit
      runAfter: [build]
      taskRef: {name: check}
      params: [{name: kind, value: unit}, {name: digest, value: $(tasks.build.results.digest)}]
      workspaces: [{name: src, workspace: src}]
    - name: lint
      runAfter: [build]
      taskRef: {name: check}
      params: [{name: kind, value: lint}, {name: digest, value: $(tasks.build.results.digest)}]
      workspaces: [{name: src, workspace: src}]
    - name: publish
      runAfter: [unit, lint]
      taskRef: {name: check}
      params: [{name: kind, value: publish}, {name: digest, value: $(tasks.build.results.digest)}]
      workspaces: [{name: src, workspace: src}]
EOF
cat > "$OUT/run.yaml" <<'EOF'
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: ci-
spec:
  pipelineRef: {name: ci}
  workspaces:
    - name: src
      volumeClaimTemplate:
        spec:
          accessModes: [ReadWriteOnce]
          resources: {requests: {storage: 10Mi}}
EOF
$K apply -f "$(winpath "$OUT/pipeline.yaml")" > /dev/null
runpr() { local t0 pr; t0=$(date +%s%N); pr=$($K create -f "$(winpath "$OUT/run.yaml")" -o name)
  ( for i in $(seq 1 120); do $K get pods -l tekton.dev/pipelineRun=${pr#*/} --no-headers 2>/dev/null; $K get pods --no-headers 2>/dev/null | grep -i affinity; sleep 1; done; true ) > "$OUT/watch-${pr#*/}.txt" 2>&1 & local wp=$!
  $K wait --for=condition=Succeeded $pr --timeout=300s >/dev/null 2>&1; local rc=$?; kill $wp 2>/dev/null; wait $wp 2>/dev/null
  echo "${pr#*/} $rc $(( ($(date +%s%N) - t0) / 1000000 ))"; }
read PR1 W1 MS1 <<<"$(runpr)"
read PR2 W2 MS2 <<<"$(runpr)"
$K get taskruns -l tekton.dev/pipelineRun=$PR2 -o json > "$OUT/taskruns.json"
BP=$($K get taskrun $PR2-build -o jsonpath='{.status.podName}')
$K get pod $BP -o json > "$OUT/buildpod.json"
CT=$($K logs $BP -c step-compile 2>/dev/null | grep -oE 'T compile [0-9]+' | cut -d' ' -f3); DT=$($K logs $BP -c step-digest 2>/dev/null | grep -oE 'T digest [0-9]+' | cut -d' ' -f3)
{
echo "  Tekton $TEKTON installed and ready $TK_READY s after kind create began ($(grep -c ' created' "$OUT/tekton-apply.txt") objects created)"
echo "  PipelineRun $PR1 (first, pulls images): wait exit $W1, $MS1 ms; $PR2: wait exit $W2, $MS2 ms"
"$PY" - "$(winpath "$OUT/taskruns.json")" "$(winpath "$OUT/buildpod.json")" <<'EOF'
import json, sys
from datetime import datetime
ts = lambda s: datetime.fromisoformat(s.replace("Z", "+00:00")).timestamp()
trs = json.load(open(sys.argv[1]))["items"]
t = {tr["metadata"]["labels"]["tekton.dev/pipelineTask"]: (ts(tr["status"]["startTime"]), ts(tr["status"]["completionTime"]), tr["status"]["podName"]) for tr in trs}
t0 = min(v[0] for v in t.values())
for name in ["build", "unit", "lint", "publish"]:
    s, e, pod = t[name]
    print("    TaskRun %-8s start +%2.0f s, end +%2.0f s, pod %s" % (name, s - t0, e - t0, pod))
print("    unit and lint overlap: %s; publish started after both ended: %s" % (t["unit"][0] < t["lint"][1] and t["lint"][0] < t["unit"][1], t["publish"][0] >= max(t["unit"][1], t["lint"][1])))
pod = json.load(open(sys.argv[2]))
print("    build pod: init containers %s; containers %s" % ([c["name"] for c in pod["spec"]["initContainers"]], [c["name"] for c in pod["spec"]["containers"]]))
def arg(c, flag):
    a = c["args"]; return a[a.index(flag) + 1] if flag in a else "-"
for c in pod["spec"]["containers"]:
    print("    %s: command %s, -wait_file %s, -post_file %s" % (c["name"], c["command"], arg(c, "-wait_file"), arg(c, "-post_file")))
st = {c["name"]: c["state"]["terminated"] for c in pod["status"]["containerStatuses"]}
print("    step containers started at %s" % sorted({v["startedAt"] for v in st.values()}))
cond = {c["type"]: c["lastTransitionTime"] for c in pod["status"]["conditions"]}
print("    build pod created %s, PodScheduled %s (%.0f s)" % (pod["metadata"]["creationTimestamp"], cond.get("PodScheduled"), ts(cond["PodScheduled"]) - ts(pod["metadata"]["creationTimestamp"])))
steps = [tr for tr in trs if tr["metadata"]["labels"]["tekton.dev/pipelineTask"] == "build"][0]["status"]["steps"]
print("    TaskRun step start times: %s" % [(x["name"], x["terminated"]["startedAt"]) for x in steps])
for name, sleep in [("build", 2), ("unit", 5), ("lint", 5), ("publish", 5)]:
    s_, e_, _ = t[name]
    print("    %s: %.0f s for %d s of sleep" % (name, e_ - s_, sleep))
print("    termination message of step-digest: %s" % st["step-digest"].get("message", "")[:120])
res = [r for tr in trs if tr["metadata"]["labels"]["tekton.dev/pipelineTask"] == "build" for r in tr["status"].get("results", [])]
print("    TaskRun result: %s" % [(r["name"], r["value"][:12]) for r in res])
EOF
echo "    pods seen during $PR2: $(grep -oE "^$PR2-[a-z]+-pod" "$OUT/watch-$PR2.txt" | sort -u | tr '\n' ' '); affinity assistant pods new in this run: $(comm -13 <(grep -oE '^affinity-assistant-[0-9a-f]+-0' "$OUT/watch-$PR1.txt" | sort -u) <(grep -oE '^affinity-assistant-[0-9a-f]+-0' "$OUT/watch-$PR2.txt" | sort -u) | wc -l)"
echo "    step-compile's script began at $CT, step-digest's at $DT (compile sleeps 2 s): $(( ${DT:-0} - ${CT:-0} )) s later"
echo "    unit's log: $($K logs $($K get taskrun $PR2-unit -o jsonpath='{.status.podName}') -c step-run 2>/dev/null | head -1)"
} | tee "$OUT/s6.txt"
[ "$W1" = 0 ] && [ "$W2" = 0 ] && grep -q 'unit and lint overlap: True; publish started after both ended: True' "$OUT/s6.txt" \
  && grep -q "init containers \['prepare', 'place-scripts'\]; containers \['step-compile', 'step-digest'\]" "$OUT/s6.txt" \
  && grep -q "step-compile: command \['/tekton/bin/entrypoint'\], -wait_file /tekton/downward/ready, -post_file /tekton/run/0/out" "$OUT/s6.txt" \
  && grep -q "step-digest: command \['/tekton/bin/entrypoint'\], -wait_file /tekton/run/0/out, -post_file /tekton/run/1/out" "$OUT/s6.txt" && grep -q '"key":"digest"' "$OUT/s6.txt" \
  && grep -q 'affinity assistant pods new in this run: 1' "$OUT/s6.txt" \
  && grep -qE "unit checks [0-9a-f]{64}" "$OUT/s6.txt" && [ -n "$CT" ] && [ $(( DT - CT )) -ge 2 ] && [ "$(grep -oE "^$PR2-[a-z]+-pod" "$OUT/watch-$PR2.txt" | sort -u | wc -l)" = 4 ] \
  && ok "each Task ran as one pod and each step as a container behind Tekton's entrypoint, the second step waiting for the file the first posted; unit and lint ran in parallel; the build result travelled in a termination message to the next tasks' parameters; one affinity-assistant pod per run" || bad "Tekton"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
