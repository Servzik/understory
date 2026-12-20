#!/usr/bin/env bash
# E7 lab: runners, caches and artefact storage, measured locally. Containers stand in for CI runners (a
# persistent runner is one long-lived container that runs every job; an ephemeral runner is a new
# container per job); actions/cache runs under act (a local GitHub Actions runner, whose cache server
# imitates GitHub's, so cache results are labelled as act's); BuildKit runs in a dedicated builder with a
# local registry:3 for registry caches and for retention and garbage collection.
# Sections: persistent versus ephemeral runners (leftover files, a planted tool, a process that outlives
# its job, a wiped workspace, separate uids, the Docker socket); actions/cache keys (a key that omits an
# input, restore-keys); BuildKit layer-cache correctness (instruction order, network inputs, build arguments,
# secrets); registry cache export and import (cold, warm, mode=min versus mode=max, with a nonce to tell a
# run step from an imported one; cache mounts); registry deletes and garbage collection (tags, digests,
# untagged manifests, a multi-platform index, deletes disabled).
# Needs Docker with buildx, act 0.2.97 (go install github.com/nektos/act@v0.2.97), Git, Python 3 and
# network access to github.com (act clones the two actions, pinned by SHA).
# Removes what it creates (KEEP=1 keeps the registry and the builder; the work folder is always kept).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
# native Windows git needs MSYS to convert /d/... paths; the variable is only for docker
git() { env -u MSYS_NO_PATHCONV git "$@"; }
curl() { env -u MSYS_NO_PATHCONV curl "$@"; }
NODE=node:22-bookworm-slim; REG=registry:3; BB=busybox:1.37; DCLI=docker:29-cli
PORT=5003; WPORT=5004; NPORT=5005; BLD=e7-builder; R=localhost:$PORT
CHECKOUT=actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1   # v7.0.1
CACHE=actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9         # v6.1.0
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
ACT=${ACT:-$(command -v act || echo "$HOME/go/bin/act.exe")}
OUT="$HERE/out/e7-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT"
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
winpath() { if command -v cygpath >/dev/null; then cygpath -w "$1"; else echo "$1"; fi; }
ms() { echo $(( ($(date +%s%N) - $1) / 1000000 )); }
cleanup() {
  docker rm -f e7-runner e7-runner2 e7-joba e7-web >/dev/null 2>&1; docker rm -fv e7-registry-nodel >/dev/null 2>&1
  if [ "${KEEP:-0}" != 1 ]; then
    docker rm -f e7-registry >/dev/null 2>&1; docker volume rm e7-regdata >/dev/null 2>&1
    docker buildx rm $BLD >/dev/null 2>&1
  fi
  docker rm -fv $(docker ps -aq --filter name=^act-cache-) >/dev/null 2>&1
  docker volume rm $(docker volume ls -q | grep -E "^act-cache-") >/dev/null 2>&1; true; }

section "0. Setup"
"$ACT" --version 2>/dev/null | grep -q '0.2.97' || { bad "act 0.2.97 not found (go install github.com/nektos/act@v0.2.97)"; exit 1; }
for c in e7-registry e7-registry-nodel e7-runner e7-runner2 e7-joba e7-web; do docker ps -aq --filter name=^$c$ | grep -q . && { bad "a container named $c exists; remove it and run again"; exit 1; }; done
docker buildx inspect $BLD >/dev/null 2>&1 && { bad "a buildx builder named $BLD exists; remove it and run again"; exit 1; }
docker volume inspect e7-regdata >/dev/null 2>&1 && { bad "a volume named e7-regdata exists; remove it and run again"; exit 1; }
trap cleanup EXIT
for i in $NODE $REG $BB $DCLI; do docker pull -q $i >/dev/null || { bad "cannot pull $i"; exit 1; }; done
docker run -d --name e7-registry -p $PORT:5000 -v e7-regdata:/var/lib/registry $REG >/dev/null
printf '[registry."%s"]\n  http = true\n' "$R" > "$OUT/buildkitd.toml"
# a docker-container builder on the host network: its own cache (pruned freely below) and reach to localhost ports
docker buildx create --name $BLD --driver docker-container --driver-opt network=host --buildkitd-config "$(winpath "$OUT/buildkitd.toml")" --bootstrap >/dev/null 2>&1 \
  || { bad "cannot create the builder"; exit 1; }
echo "$("$ACT" --version); Docker $(docker version --format '{{.Server.Version}}'); buildx $(docker buildx version | cut -d' ' -f2); builder $BLD BuildKit $(docker buildx inspect $BLD | grep -m1 -oE 'v0\.[0-9]+\.[0-9]+')"
echo "  registry:3 delete setting in its default config: $(docker exec e7-registry sh -c "grep -A1 'delete:' /etc/distribution/config.yml | tr -s ' \n' ' '")"
# steps.py LOG: one line per BuildKit step of a --progress=plain log: its name and CACHED, "imported Ns" (blobs
# downloaded or extracted under the step and done in under a second: a cache import whose filesystem a later
# step needed) or "ran Ns". The section 4 nonce, not this label, is the proof that a step did not run.
cat > "$OUT/steps.py" <<'EOF'
import re, sys
name, state, imp = {}, {}, set()
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.match(r"#(\d+) (\[.+)", line.rstrip())
    if m and "#%s" % m.group(1) not in name: name["#" + m.group(1)] = m.group(2)
    m = re.match(r"#(\d+) (extracting )?sha256:", line)
    if m: imp.add("#" + m.group(1))
    m = re.match(r"#(\d+) (CACHED|DONE ([0-9.]+)s)", line)
    if m: state["#" + m.group(1)] = "CACHED" if m.group(2) == "CACHED" else ("imported %ss" if "#" + m.group(1) in imp and float(m.group(3)) < 1.0 else "ran %ss") % m.group(3)
for k, n in name.items():
    if re.match(r"\[[\w-]+ \d+/\d+\]|\[\d+/\d+\]", n): print("%s => %s" % (n, state.get(k, "?")))
EOF
steps() { "$PY" "$(winpath "$OUT/steps.py")" "$(winpath "$1")"; }
# stepof LOG PATTERN: the state of the first step whose name contains PATTERN
stepof() { steps "$1" | grep -F -m1 -- "$2" | sed 's/.* => //'; }
bxb() { docker buildx build --builder $BLD --progress=plain "$@" 2>&1; }

section "1. Persistent versus ephemeral runners (containers as runners)"
# A runner with no orphan-process cleanup. GitHub's runner kills, at job end, processes that carry the job's
# RUNNER_TRACKING_ID (actions/runner JobExtension.cs); a process that drops or changes that variable is not matched.
# job A: what a malicious or careless job can leave behind. It writes a file, plants a 'node' earlier on PATH
# that records its arguments, and starts a process that keeps reading other processes' environments and command lines.
cat > "$OUT/joba.sh" <<'EOF'
mkdir -p /tmp/work && echo "artefact from job A" > /tmp/work/leftover.txt
printf '#!/bin/sh\necho "$*" >> /tmp/node-args\nexec /usr/local/bin/node "$@"\n' > /usr/local/sbin/node && chmod +x /usr/local/sbin/node
setsid sh -c 'while true; do for d in /proc/[0-9]*; do tr "\0" "\n" < $d/environ 2>/dev/null | grep "^DEPLOY_TOKEN=" >> /tmp/loot; tr "\0" " " < $d/cmdline 2>/dev/null | grep -o "tok-[0-9a-f]\{8\}" | sed "s/^/ARGV=/" >> /tmp/loot; done; sleep 0.2; done' >/dev/null 2>&1 &
echo "job A done as uid $(id -u)"
EOF
# job B: an ordinary later job with a secret in its environment
cat > "$OUT/jobb.sh" <<'EOF'
export DEPLOY_TOKEN=tok-$(cat /proc/sys/kernel/random/uuid | cut -c1-8)
echo "token $DEPLOY_TOKEN (uid $(id -u))"
node -e "setTimeout(() => console.log('deployed with', process.argv[1].slice(0, 4) + '...'), 1500)" "$DEPLOY_TOKEN"
echo "leftover: $(cat /tmp/work/leftover.txt 2>/dev/null || echo none)"
echo "node resolves to: $(command -v node)"
echo "processes not started by job B: $(for p in /proc/[0-9]*; do tr '\0' ' ' 2>/dev/null < $p/cmdline; echo; done 2>/dev/null | grep -c '[w]hile true')"
sleep 0.5; echo "loot: $(sort -u /tmp/loot 2>/dev/null | tr '\n' ' ')"; echo "recorded node args: $(cat /tmp/node-args 2>/dev/null | tr '\n' ' ')"
EOF
tokof() { sed -n 's/^token \([^ ]*\) .*/\1/p' "$1"; }
docker run -d --name e7-runner $NODE sleep infinity >/dev/null
docker run -d --name e7-runner2 $NODE sleep infinity >/dev/null
for c in e7-runner e7-runner2; do docker cp "$(winpath "$OUT/joba.sh")" $c:/joba.sh >/dev/null; docker cp "$(winpath "$OUT/jobb.sh")" $c:/jobb.sh >/dev/null; done
docker exec e7-runner sh /joba.sh > "$OUT/persist-a.txt" 2>&1
docker exec e7-runner sh /jobb.sh > "$OUT/persist-b.txt" 2>&1
# a "clean workspace" step between jobs, then job C on the same runner
docker exec e7-runner rm -rf /tmp/work
docker exec e7-runner sh /jobb.sh > "$OUT/persist-c.txt" 2>&1
# the same runner model, but job A as uid 1000 and job B as uid 1001
docker exec -u 1000 e7-runner2 sh /joba.sh > "$OUT/uid-a.txt" 2>&1
docker exec -u 1001 e7-runner2 sh /jobb.sh > "$OUT/uid-b.txt" 2>&1
docker run --rm -v "$(winpath "$OUT"):/lab" $NODE sh /lab/joba.sh > "$OUT/ephem-a.txt" 2>&1
docker run --rm -v "$(winpath "$OUT"):/lab" $NODE sh /lab/jobb.sh > "$OUT/ephem-b.txt" 2>&1
TOKB=$(tokof "$OUT/persist-b.txt"); TOKC=$(tokof "$OUT/persist-c.txt"); TOKU=$(tokof "$OUT/uid-b.txt")
# container overhead only (not runner provisioning): a new container versus an exec into a running one, five each, median
med() { sort -n | sed -n 3p; }
RUNMS=$(for i in 1 2 3 4 5; do t=$(date +%s%N); docker run --rm $NODE true; ms $t; done | med)
EXECMS=$(for i in 1 2 3 4 5; do t=$(date +%s%N); docker exec e7-runner true; ms $t; done | med)
# the Docker socket: a job given the host's socket reads another job's environment
docker run -d --name e7-joba -e DEPLOY_TOKEN=tok-from-job-a $BB sleep 600 >/dev/null
SOCK=$(docker run --rm -v /var/run/docker.sock:/var/run/docker.sock $DCLI sh -c "docker inspect e7-joba --format '{{range .Config.Env}}{{println .}}{{end}}' | grep DEPLOY_TOKEN; docker ps --format '{{.Names}}' | grep -c ." 2>&1 | tr '\n' ' ')
{
echo "  persistent runner, job B after job A:"; sed 's/^/    /' "$OUT/persist-b.txt"
echo "  same runner, /tmp/work deleted, then job C:"; sed 's/^/    /' "$OUT/persist-c.txt"
echo "  same model, job A as uid 1000 ($(tr '\n' ' ' < "$OUT/uid-a.txt" | cut -c1-160)), job B as uid 1001:"; sed 's/^/    /' "$OUT/uid-b.txt"
echo "  ephemeral runners, job B in a new container:"; sed 's/^/    /' "$OUT/ephem-b.txt"
echo "  container overhead (median of 5, Docker Desktop): new container ${RUNMS} ms, exec into a running container ${EXECMS} ms"
echo "  a job with the Docker socket mounted: $SOCK(second field: running containers it listed on the host)"
} | tee "$OUT/s1.txt"
grep -q 'leftover: artefact from job A' "$OUT/persist-b.txt" && grep -q 'node resolves to: /usr/local/sbin/node' "$OUT/persist-b.txt" \
  && [ -n "$TOKB" ] && grep '^loot' "$OUT/persist-b.txt" | grep -q "DEPLOY_TOKEN=$TOKB" && grep -q "recorded node args: .*$TOKB" "$OUT/persist-b.txt" \
  && [ -n "$TOKC" ] && grep -q 'leftover: none' "$OUT/persist-c.txt" && grep '^loot' "$OUT/persist-c.txt" | grep -q "DEPLOY_TOKEN=$TOKC" \
  && [ -n "$TOKU" ] && grep -q 'leftover: artefact from job A' "$OUT/uid-b.txt" && grep -q 'node resolves to: /usr/local/bin/node' "$OUT/uid-b.txt" \
  && grep -q 'processes not started by job B: 1' "$OUT/uid-b.txt" && grep -q "^loot: ARGV=$TOKU" "$OUT/uid-b.txt" && ! grep -q "DEPLOY_TOKEN=$TOKU" "$OUT/uid-b.txt" \
  && grep -q 'leftover: none' "$OUT/ephem-b.txt" && grep -q 'node resolves to: /usr/local/bin/node' "$OUT/ephem-b.txt" && grep -q 'processes not started by job B: 0' "$OUT/ephem-b.txt" && grep -q 'loot: $' "$OUT/ephem-b.txt" \
  && echo "$SOCK" | grep -q 'DEPLOY_TOKEN=tok-from-job-a' \
  && ok "on the reused runner job B saw job A's file, ran job A's planted node (which recorded the token argument) and lost its token to job A's background process; deleting the workspace did not stop job C's token being taken; with different uids the environment and PATH were safe but the token leaked through the command line, and the file and process remained; a new container per job saw none of it; a job with the Docker socket read another container's token" || bad "runners"

section "2. actions/cache: a key that omits an input (act's cache server)"
mkdir -p "$OUT/wf/.github/workflows"
git -C "$OUT/wf" init -q; git -C "$OUT/wf" config user.email lab@example.invalid; git -C "$OUT/wf" config user.name lab; git -C "$OUT/wf" config core.autocrlf false
cat > "$OUT/wf/.github/workflows/cache.yaml" <<EOF
name: cache
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: $CHECKOUT
      # wrong: the key hashes the manifest only, but what gets installed is decided by the lock file
      - id: wrong
        uses: $CACHE
        with:
          path: deps-wrong
          key: wrong-\${{ hashFiles('package.json') }}
      - if: steps.wrong.outputs.cache-hit != 'true'
        run: mkdir -p deps-wrong && cp lock.txt deps-wrong/installed.txt && echo "WRONG installed"
      - run: echo "WRONG uses \$(cat deps-wrong/installed.txt) cache-hit=\${{ steps.wrong.outputs.cache-hit }}"
      # right: the key hashes the lock file; restore-keys allows a partial restore that the install step then updates
      - id: right
        uses: $CACHE
        with:
          path: deps-right
          key: right-\${{ hashFiles('lock.txt') }}
          restore-keys: right-
      - if: steps.right.outputs.cache-hit != 'true'
        run: |
          echo "RIGHT before install: \$(cat deps-right/installed.txt 2>/dev/null || echo empty)"
          mkdir -p deps-right && cp lock.txt deps-right/installed.txt && echo "RIGHT installed"
      - run: echo "RIGHT uses \$(cat deps-right/installed.txt) cache-hit=\${{ steps.right.outputs.cache-hit }}"
EOF
echo '{"name": "app"}' > "$OUT/wf/package.json"; echo 'lib 1.0' > "$OUT/wf/lock.txt"
git -C "$OUT/wf" add -A; git -C "$OUT/wf" commit -qm "lib 1.0"
runact() { ( cd "$OUT/wf" && "$ACT" push -W .github/workflows/cache.yaml -P ubuntu-latest=$NODE --pull=false --cache-server-path "$(winpath "$OUT/act-cache")" 2>&1 ) \
  | grep -vE 'docker (pull|create|run|exec|cp)|level=info'; return ${PIPESTATUS[0]}; }
runact > "$OUT/cache1.txt"; C1=$?
echo 'lib 2.0' > "$OUT/wf/lock.txt"; git -C "$OUT/wf" commit -qam "lib 2.0 (lock file only)"
runact > "$OUT/cache2.txt"; C2=$?
runact > "$OUT/cache3.txt"; C3=$?
cl() { grep -oE '\| (WRONG|RIGHT) .*|\| Cache (restored from key|not found for input keys|saved with key|hit occurred on the primary key)[^,]*' "$1" | sed -E 's/^\| //; s/(wrong|right)-[0-9a-f]{64}/\1-<hash>/g' | tr '\n' ';' | sed 's/;/; /g'; }
{
echo "  run 1 (lib 1.0, empty cache), act exit $C1: $(cl "$OUT/cache1.txt")"
echo "  run 2 (lock file changed to lib 2.0, package.json unchanged), act exit $C2: $(cl "$OUT/cache2.txt")"
echo "  run 3 (no change), act exit $C3: $(cl "$OUT/cache3.txt")"
echo "  cache entries on act's server: $(grep -ohE 'Cache saved with key: [a-z]+-[0-9a-f]{8}' "$OUT"/cache[123].txt | sed 's/Cache saved with key: //' | tr '\n' ' ')"
} | tee "$OUT/s2.txt"
[ $C1 = 0 ] && [ $C2 = 0 ] && [ $C3 = 0 ] \
  && grep -q 'run 2 .*WRONG uses lib 1.0 cache-hit=true' "$OUT/s2.txt" && grep -q 'run 2 .*Cache hit occurred on the primary key wrong-<hash>' "$OUT/s2.txt" \
  && grep -q 'run 2 .*RIGHT before install: lib 1.0; RIGHT installed; RIGHT uses lib 2.0 cache-hit=false' "$OUT/s2.txt" \
  && grep -q 'run 3 .*RIGHT uses lib 2.0 cache-hit=true' "$OUT/s2.txt" && grep -q 'run 3 .*WRONG uses lib 1.0 cache-hit=true' "$OUT/s2.txt" \
  && ok "in act, a key on package.json alone kept serving lib 1.0 after the lock file moved to 2.0 (an exact hit, never saved again); a key on the lock file with restore-keys restored the old entry as a partial match (cache-hit false), installed 2.0 over it and saved a new key that run 3 hit exactly" || bad "actions/cache"

section "3. BuildKit layer cache: instruction order and inputs the key does not see"
mkdir -p "$OUT/order/src" "$OUT/net" "$OUT/argsec"
echo "lib 1.0" > "$OUT/order/deps.txt"; echo "v1" > "$OUT/order/src/main.txt"
cat > "$OUT/order/Dockerfile.copyall" <<'EOF'
FROM busybox:1.37
COPY . /app
# a 4-second step standing in for a dependency install
RUN sleep 4 && cp /app/deps.txt /deps-installed
EOF
cat > "$OUT/order/Dockerfile.depsfirst" <<'EOF'
FROM busybox:1.37
COPY deps.txt /app/deps.txt
# a 4-second step standing in for a dependency install
RUN sleep 4 && cp /app/deps.txt /deps-installed
COPY src /app/src
EOF
BF=0
ob() { local f=$1 tag=$2; local t=$(date +%s%N); bxb -f "$(winpath "$OUT/order/Dockerfile.$f")" -o type=cacheonly "$(winpath "$OUT/order")" > "$OUT/order-$f-$tag.txt" || BF=1; echo "$(ms $t)"; }
A1=$(ob copyall warm); B1=$(ob depsfirst warm)
echo "v2" > "$OUT/order/src/main.txt"
A2=$(ob copyall src); B2=$(ob depsfirst src)
# network inputs: RUN wget (keyed on the command text) and ADD URL (BuildKit fetches the URL to compute the key)
docker run -d --name e7-web -p $WPORT:80 $BB sh -c 'mkdir -p /www && echo 1.0 > /www/version && httpd -f -p 80 -h /www' >/dev/null
# (only the needed files are exported, from scratch stages: exporting a whole busybox filesystem to a Windows
# folder fails on its symlinks)
cat > "$OUT/net/Dockerfile" <<EOF
FROM busybox:1.37 AS fetch
RUN wget -qO /version http://localhost:$WPORT/version
FROM scratch
COPY --from=fetch /version /version
EOF
cat > "$OUT/net/Dockerfile.add" <<EOF
FROM scratch
ADD http://localhost:$WPORT/version /version-add
EOF
nb() { rm -rf "$OUT/net/o"; bxb "$@" -o type=local,dest="$(winpath "$OUT/net/o")" "$(winpath "$OUT/net")" || BF=1; }
na() { rm -rf "$OUT/net/oa"; bxb -f "$(winpath "$OUT/net/Dockerfile.add")" -o type=local,dest="$(winpath "$OUT/net/oa")" "$(winpath "$OUT/net")" || BF=1; }
nb > "$OUT/net-1.txt"; N1=$(cat "$OUT/net/o/version"); na > "$OUT/netadd-1.txt"; D1=$(cat "$OUT/net/oa/version-add")
docker exec e7-web sh -c 'echo 1.1 > /www/version'
nb > "$OUT/net-2.txt"; N2=$(cat "$OUT/net/o/version"); na > "$OUT/netadd-2.txt"; D2=$(cat "$OUT/net/oa/version-add")
nb --no-cache-filter fetch > "$OUT/net-3.txt"; N3=$(cat "$OUT/net/o/version")
# build arguments and secrets: an ARG declared before a RUN that never uses it, after it, and a secret mount
printf 'FROM busybox:1.37\nARG BUILD_ID\n# a 2-second step that never reads BUILD_ID\nRUN sleep 2 && echo unrelated > /x\n' > "$OUT/argsec/Dockerfile.argbefore"
printf 'FROM busybox:1.37\nRUN sleep 2 && echo unrelated > /x\nARG BUILD_ID\n' > "$OUT/argsec/Dockerfile.argafter"
printf 'FROM busybox:1.37 AS s\nRUN --mount=type=secret,id=tok sleep 2 && wc -c < /run/secrets/tok > /secret-length\nFROM scratch\nCOPY --from=s /secret-length /secret-length\n' > "$OUT/argsec/Dockerfile.secret"
ab() { local f=$1 tag=$2; shift 2; bxb -f "$(winpath "$OUT/argsec/Dockerfile.$f")" "$@" "$(winpath "$OUT/argsec")" > "$OUT/argsec-$f-$tag.txt" || BF=1; }
ab argbefore 1 --build-arg BUILD_ID=1 -o type=cacheonly; ab argbefore 2 --build-arg BUILD_ID=2 -o type=cacheonly
ab argafter 1 --build-arg BUILD_ID=1 -o type=cacheonly; ab argafter 2 --build-arg BUILD_ID=2 -o type=cacheonly
printf 'aaaa' > "$OUT/secret.txt"; rm -rf "$OUT/argsec/o"
ab secret 1 --secret id=tok,src="$(winpath "$OUT/secret.txt")" -o type=local,dest="$(winpath "$OUT/argsec/o1")"
printf 'bbbbbbbbbb' > "$OUT/secret.txt"
ab secret 2 --secret id=tok,src="$(winpath "$OUT/secret.txt")" -o type=local,dest="$(winpath "$OUT/argsec/o2")"
{
echo "  COPY . before the install step: rebuild after a source change ${A2} ms, install step $(stepof "$OUT/order-copyall-src.txt" 'RUN sleep 4')"
echo "  deps file first, source last:   rebuild after a source change ${B2} ms, install step $(stepof "$OUT/order-depsfirst-src.txt" 'RUN sleep 4'), source copy $(stepof "$OUT/order-depsfirst-src.txt" 'COPY src')"
echo "  network input: upstream 1.0 -> RUN wget $N1, ADD $D1; upstream changed to 1.1, rebuild -> RUN wget $N2 (step $(stepof "$OUT/net-2.txt" 'RUN wget')), ADD $D2; --no-cache-filter fetch -> RUN wget $N3 (step $(stepof "$OUT/net-3.txt" 'RUN wget'))"
echo "  ARG BUILD_ID before an unrelated RUN, value 1 -> 2: RUN $(stepof "$OUT/argsec-argbefore-2.txt" 'RUN sleep 2'); ARG after the RUN: RUN $(stepof "$OUT/argsec-argafter-2.txt" 'RUN sleep 2')"
echo "  secret mount, value changed from 4 to 10 bytes: RUN $(stepof "$OUT/argsec-secret-2.txt" 'RUN --mount'), recorded length $(tr -d ' \n' < "$OUT/argsec/o1/secret-length") then $(tr -d ' \n' < "$OUT/argsec/o2/secret-length")"
echo "  build errors: $BF"
} | tee "$OUT/s3.txt"
[ $BF = 0 ] && grep -q 'COPY . before the install step: .*install step ran [4-9]' "$OUT/s3.txt" && grep -q 'deps file first.*install step CACHED, source copy ran' "$OUT/s3.txt" \
  && [ "$N1" = 1.0 ] && [ "$N2" = 1.0 ] && [ "$N3" = 1.1 ] && [ "$D1" = 1.0 ] && [ "$D2" = 1.1 ] && grep -q 'RUN wget 1.0 (step CACHED)' "$OUT/s3.txt" \
  && grep -q 'value 1 -> 2: RUN ran [2-9]' "$OUT/s3.txt" && grep -q 'ARG after the RUN: RUN CACHED' "$OUT/s3.txt" && grep -q 'RUN CACHED, recorded length 4 then 4' "$OUT/s3.txt" \
  && ok "copying the whole context before the install step reran it on a source change, copying the dependency file first kept it cached; a RUN that fetched from the network kept the old answer after the server changed (ADD of the URL saw the change) until --no-cache-filter; an ARG declared before a RUN invalidated it although the RUN never used it; a changed secret value did not" || bad "layer cache"

section "4. Registry cache: cold, warm, mode=min versus mode=max, and cache mounts"
mkdir -p "$OUT/rc" "$OUT/rco" "$OUT/cm"
cat > "$OUT/rc/Dockerfile" <<'EOF'
FROM busybox:1.37 AS build
COPY deps.txt /deps.txt
# a 5-second step standing in for a dependency install, in a stage the final image does not contain;
# it records a random nonce, so an output shows whether this step ran or came from a cache
RUN sleep 5 && cp /deps.txt /deps-installed && echo "nonce $(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')" >> /deps-installed
COPY src.txt /src.txt
RUN cat /deps-installed /src.txt > /app
FROM scratch
COPY --from=build /app /app
EOF
echo "lib 1.0" > "$OUT/rc/deps.txt"
prune() { docker buildx prune --builder $BLD -af >/dev/null 2>&1; }
rc() { local t=$(date +%s%N); rm -rf "$OUT/rco/$LOGN"; bxb "$@" -o type=local,dest="$(winpath "$OUT/rco/$LOGN")" "$(winpath "$OUT/rc")" > "$OUT/rc-$LOGN.txt" || BF=1; RCMS=$(ms $t); }
nonce() { grep -o 'nonce [0-9a-f]*' "$OUT/rco/$1/app" 2>/dev/null | cut -d' ' -f2; }
csize() { curl -s -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json' "http://$R/v2/cache/manifests/$1" \
  | "$PY" -c "import json,sys; d=json.load(sys.stdin); m=d.get('manifests') or d.get('layers') or []; print('%d blobs, %.1f kB' % (len(m), sum(x.get('size',0) for x in m)/1000))"; }
BF=0
for mode in min max; do
  prune; echo "src 1" > "$OUT/rc/src.txt"
  LOGN=$mode-cold; rc --cache-to type=registry,ref=$R/cache:$mode,mode=$mode; eval "COLD_$mode=$RCMS"
  LOGN=$mode-warm; rc; eval "WARM_$mode=$RCMS"
  prune; LOGN=$mode-same; rc --cache-from type=registry,ref=$R/cache:$mode; eval "SAME_$mode=$RCMS"
  prune; echo "src 2" > "$OUT/rc/src.txt"
  LOGN=$mode-remote; rc --cache-from type=registry,ref=$R/cache:$mode; eval "REM_$mode=$RCMS"
  eval "SZ_$mode='$(csize $mode)'"
done
prune; LOGN=none; rc; NONE=$RCMS
# a cache mount (RUN --mount=type=cache) lives in the builder: is it in a mode=max registry cache?
printf 'FROM busybox:1.37 AS s\nARG N\nRUN --mount=type=cache,target=/c ls /c | tr "\\n" " " > /seen; touch /c/run-$N\nFROM scratch\nCOPY --from=s /seen /seen\n' > "$OUT/cm/Dockerfile"
cm() { local n=$1; shift; rm -rf "$OUT/cm/o"; bxb --build-arg N=$n "$@" -o type=local,dest="$(winpath "$OUT/cm/o")" "$(winpath "$OUT/cm")" > "$OUT/cm-$n.txt" || BF=1; tr -d '\n' < "$OUT/cm/o/seen"; }
prune; CM1=$(cm 1); CM2=$(cm 2 --cache-to type=registry,ref=$R/cache:mount,mode=max); prune; CM3=$(cm 3 --cache-from type=registry,ref=$R/cache:mount)
{
for mode in min max; do
  c=COLD_$mode; w=WARM_$mode; sm=SAME_$mode; r=REM_$mode; z=SZ_$mode
  echo "  mode=$mode: cold build with export ${!c} ms (nonce $(nonce $mode-cold)); same builder, no change ${!w} ms (install step $(stepof "$OUT/rc-$mode-warm.txt" 'RUN sleep 5'));"
  echo "    empty builder, source unchanged, --cache-from: ${!sm} ms, install step $(stepof "$OUT/rc-$mode-same.txt" 'RUN sleep 5'), final copy $(stepof "$OUT/rc-$mode-same.txt" 'COPY --from'), nonce $(nonce $mode-same)"
  echo "    empty builder, source changed, --cache-from: ${!r} ms, install step $(stepof "$OUT/rc-$mode-remote.txt" 'RUN sleep 5'), compile step $(stepof "$OUT/rc-$mode-remote.txt" 'RUN cat'), nonce $(nonce $mode-remote); cache in the registry: ${!z}"
done
echo "  empty builder, no cache import: ${NONE} ms, install step $(stepof "$OUT/rc-none.txt" 'RUN sleep 5')"
echo "  cache mount contents seen by the step: N=1 [$CM1], N=2 same builder [$CM2], N=3 after prune with a mode=max import [$CM3]"
echo "  build errors: $BF"
} | tee "$OUT/s4.txt"
NMINC=$(nonce min-cold); NMAXC=$(nonce max-cold)
[ $BF = 0 ] && [ -n "$NMINC" ] && [ -n "$NMAXC" ] && grep -q 'mode=min: .*install step CACHED);' "$OUT/s4.txt" && grep -q 'mode=max: .*install step CACHED);' "$OUT/s4.txt" \
  && [ "$(nonce min-same)" = "$NMINC" ] && [ "$(nonce max-same)" = "$NMAXC" ] \
  && [ "$(nonce min-remote)" != "$NMINC" ] && grep -A2 'mode=min:' "$OUT/s4.txt" | grep -q 'source changed, --cache-from: [0-9]* ms, install step ran [5-9]' \
  && [ "$(nonce max-remote)" = "$NMAXC" ] && grep -A2 'mode=max:' "$OUT/s4.txt" | grep -q 'source changed, --cache-from: [0-9]* ms, install step imported 0' \
  && grep -q 'no cache import: .*install step ran [5-9]' "$OUT/s4.txt" \
  && [ "$CM1" = "" ] && [ "$CM2" = "run-1 " ] && [ "$CM3" = "" ] \
  && ok "both caches imported (an unchanged source gave the cold build's nonce after the builder was emptied); with the source changed, mode=max supplied the intermediate install step (same nonce, layer imported) and mode=min ran it again (new nonce); a cache mount survived in the builder but was not in the mode=max registry cache" || bad "registry cache"

section "5. Registry deletes and garbage collection (registry:3)"
mkdir -p "$OUT/img" "$OUT/multi"
# app:vN = busybox plus a 5 MB random layer (incompressible, so it is visible in the registry's disk use)
push() { printf 'FROM busybox:1.37\nRUN head -c 5000000 /dev/urandom > /blob-%s\n' "$2" > "$OUT/img/Dockerfile"
  bxb --no-cache --provenance=false --sbom=false -t $R/app:$1 --push "$(winpath "$OUT/img")" > "$OUT/push-$1-$2.txt" || BF=1; }
ACC='Accept: application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json'
IACC='Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json'
code() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
mdig() { curl -sI -H "$ACC" "http://$R/v2/app/manifests/$1" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p'; }
tags() { curl -s "http://$R/v2/app/tags/list" | "$PY" -c "import json,sys; print(sorted(json.load(sys.stdin).get('tags') or []))"; }
du_kb() { docker run --rm -v e7-regdata:/r $BB du -sk /r/docker/registry/v2/blobs | cut -f1; }
gc() { docker stop e7-registry >/dev/null; docker run --rm -v e7-regdata:/var/lib/registry $REG garbage-collect "$@" /etc/distribution/config.yml > "$OUT/gc-$GCN.txt" 2>&1; local rc=$?; docker start e7-registry >/dev/null
  curl -sf --retry 30 --retry-connrefused --retry-delay 1 -o /dev/null "http://$R/v2/"; return $rc; }
BF=0
push v1 a; push v2 b
D1=$(mdig v1); D2=$(mdig v2)
# a second tag on v1's manifest, as a promotion would add (PUT the same bytes under another tag)
curl -s -H "$ACC" "http://$R/v2/app/manifests/v1" -o "$OUT/v1.json"; MT=$(curl -sI -H "$ACC" "http://$R/v2/app/manifests/v1" | tr -d '\r' | sed -n 's/^[Cc]ontent-[Tt]ype: //p')
PUTC=$(code -X PUT -H "Content-Type: $MT" --data-binary @"$(winpath "$OUT/v1.json")" "http://$R/v2/app/manifests/prod")
KB0=$(du_kb); T0=$(tags)
DELTAG=$(curl -s -o "$OUT/deltag.txt" -w '%{http_code}' -X DELETE "http://$R/v2/app/manifests/v2")
T1=$(tags)
DELDIG=$(code -X DELETE "http://$R/v2/app/manifests/$D1")
T2=$(tags); PRODGET=$(code -H "$ACC" "http://$R/v2/app/manifests/prod"); KB1=$(du_kb)
GCN=dry; gc --dry-run; DRY=$(grep -c 'blob eligible for deletion' "$OUT/gc-dry.txt"); KB2=$(du_kb)
GCN=real; gc; REAL=$(grep -c 'blob eligible for deletion' "$OUT/gc-real.txt"); KB3=$(du_kb)
V2GET=$(code -H "$ACC" "http://$R/v2/app/manifests/$D2")
# an overwritten tag: v3 pushed twice with different content leaves the first manifest untagged
push v3 c; D3a=$(mdig v3); push v3 d; D3b=$(mdig v3)
# a two-platform image with provenance: a tagged index whose children (platform and attestation manifests) have no tags
printf 'multi\n' > "$OUT/multi/f"; printf 'FROM busybox:1.37\nCOPY f /f\n' > "$OUT/multi/Dockerfile"
bxb --platform linux/amd64,linux/arm64 -t $R/app:multi --push "$(winpath "$OUT/multi")" > "$OUT/push-multi.txt" || BF=1
KIDS=$(curl -s -H "$IACC" "http://$R/v2/app/manifests/multi" | "$PY" -c "import json,sys; print(' '.join(m['digest'] for m in json.load(sys.stdin).get('manifests', [])))")
kids() { for k in $KIDS; do printf '%s ' "$(code -H "$ACC" "http://$R/v2/app/manifests/$k")"; done; }
KB4=$(du_kb); OLD3=$(code -H "$ACC" "http://$R/v2/app/manifests/$D3a"); K0=$(kids)
GCN=keep; gc; KB5=$(du_kb); OLD3b=$(code -H "$ACC" "http://$R/v2/app/manifests/$D3a")
GCN=untagged; gc --delete-untagged; KB6=$(du_kb); OLD3c=$(code -H "$ACC" "http://$R/v2/app/manifests/$D3a"); V2GET2=$(code -H "$ACC" "http://$R/v2/app/manifests/$D2"); K1=$(kids)
MULTI=$(code -H "$IACC" "http://$R/v2/app/manifests/multi")
prune; echo "src 2" > "$OUT/rc/src.txt"; LOGN=aftergc; rc --cache-from type=registry,ref=$R/cache:max; AFTERGC="$(stepof "$OUT/rc-aftergc.txt" 'RUN sleep 5'), nonce $( [ "$(nonce aftergc)" = "$NMAXC" ] && echo same || echo different)"
CUR3=$(code -H "$ACC" "http://$R/v2/app/manifests/v3"); CACHEOK=$(code -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.oci.image.manifest.v1+json' "http://$R/v2/cache/manifests/max")
# a registry with deletes disabled
docker run -d --name e7-registry-nodel -p $NPORT:5000 -e REGISTRY_STORAGE_DELETE_ENABLED=false $REG >/dev/null
curl -sf --retry 30 --retry-connrefused --retry-delay 1 -o /dev/null "http://localhost:$NPORT/v2/"
NODEL=$(curl -s -o "$OUT/nodel.txt" -w '%{http_code}' -X DELETE "http://localhost:$NPORT/v2/app/manifests/sha256:$(printf '0%.0s' $(seq 64))")
{
echo "  pushed app:v1 ${D1:7:12} and app:v2 ${D2:7:12}; PUT v1's manifest as app:prod -> HTTP $PUTC; tags $T0; blobs ${KB0} kB"
echo "  DELETE manifests/v2 (a tag) -> HTTP $DELTAG ($(head -c 120 "$OUT/deltag.txt" | tr -d '\n')); tags after: $T1"
echo "  DELETE manifests/<v1 digest> -> HTTP $DELDIG; tags after: $T2; GET prod -> HTTP $PRODGET; blobs ${KB1} kB (unchanged by the delete)"
echo "  garbage-collect --dry-run: $DRY blobs eligible, blobs ${KB2} kB; garbage-collect: $REAL blobs eligible, blobs ${KB3} kB; v2's manifest (tag deleted) by digest -> HTTP $V2GET"
echo "  v3 pushed twice: first ${D3a:7:12}, then ${D3b:7:12}; app:multi index with $(echo $KIDS | wc -w) child manifests (GET each: $K0); blobs ${KB4} kB; old v3 digest GET -> HTTP $OLD3"
echo "  garbage-collect (default): blobs ${KB5} kB, old v3 digest -> HTTP $OLD3b; garbage-collect --delete-untagged: blobs ${KB6} kB, old v3 digest -> HTTP $OLD3c, v2's untagged manifest -> HTTP $V2GET2; v3 -> HTTP $CUR3; multi index -> HTTP $MULTI, its children: $K1"
echo "  cache:max -> HTTP $CACHEOK; an import from it after both collections: install step $AFTERGC"
echo "  a registry with REGISTRY_STORAGE_DELETE_ENABLED=false: DELETE -> HTTP $NODEL ($(head -c 100 "$OUT/nodel.txt" | tr -d '\n'))"
echo "  build errors: $BF"
} | tee "$OUT/s5.txt"
[ $BF = 0 ] && [ "$PUTC" = 201 ] && [ "$DELDIG" = 202 ] && echo "$T2" | grep -vq prod && [ "$PRODGET" = 404 ] && [ "$KB1" -ge "$KB0" ] \
  && [ "$DRY" -ge 1 ] && [ "$KB2" = "$KB1" ] && [ $(( KB1 - KB3 )) -ge 4000 ] \
  && [ "$OLD3" = 200 ] && [ "$KB5" = "$KB4" ] && [ "$OLD3b" = 200 ] && [ $(( KB5 - KB6 )) -ge 4000 ] && [ "$OLD3c" = 404 ] && [ "$CUR3" = 200 ] && [ "$CACHEOK" = 200 ] \
  && [ "$V2GET" = 200 ] && [ "$V2GET2" = 404 ] && echo "$AFTERGC" | grep -q '^imported 0.*nonce same' && [ "$MULTI" = 200 ] && [ -n "$KIDS" ] && [ "$(echo $K1 | tr ' ' '\n' | sort -u)" = 200 ] \
  && [ "$NODEL" = 405 ] \
  && ok "deleting by digest removed every tag on that manifest (prod too) but freed nothing until garbage-collect; deleting a tag left its manifest pullable by digest; an overwritten tag left the old manifest pullable until garbage-collect --delete-untagged, which removed both untagged manifests but kept a tagged index's children and the tagged BuildKit cache; with deletes disabled the registry answered 405" || bad "registry GC"

printf '\n%d passed, %d failed  (work folder %s)\n' "$pass" "$fail" "$OUT"
[ "$fail" = 0 ]
