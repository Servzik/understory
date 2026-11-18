#!/usr/bin/env bash
# C2 lab: container runtimes. Follows a container from Docker and from a Kubernetes pod down to the
# shim and runc, runs runc by hand (as root and rootless), and breaks a kind node's runtime on purpose:
# restart containerd, kill the pause container, ask for a user namespace and for a runtime that is not
# there. Needs Docker, kind and kubectl. Creates the kind cluster "c2" and deletes it at the end
# (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$HERE"
command -v cygpath >/dev/null 2>&1 && SRC="$(cygpath -w "$HERE")"   # Git Bash on Windows
export MSYS_NO_PATHCONV=1
TOOL=handbook-runtimes-lab:1
CLUSTER=c2; N=c2-control-plane
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"; WSRC="$WORK"
command -v cygpath >/dev/null 2>&1 && WSRC="$(cygpath -w "$WORK")"
cleanup() {
  docker rm -f c2-sleeper >/dev/null 2>&1
  [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
node() { docker exec $N sh -c "$1"; }
cpid() { node "crictl inspect -o go-template --template '{{.info.pid}}' $1"; }

docker image inspect "$TOOL" >/dev/null 2>&1 || docker build -q -t "$TOOL" -f "$SRC/runtimes.Dockerfile" "$SRC" >/dev/null
docker image inspect busybox:1.37.0 >/dev/null 2>&1 || docker pull -q busybox:1.37.0 >/dev/null
docker version --format 'Docker {{.Server.Version}}'
docker info --format 'default runtime: {{.DefaultRuntime}}'
docker version --format '{{range .Server.Components}}{{.Name}} {{.Version}}; {{end}}'

section "1. docker run: dockerd -> containerd -> shim -> container; runc is gone"
docker run -d --name c2-sleeper busybox:1.37.0 sleep 300 >/dev/null
CPID=$(docker inspect -f '{{.State.Pid}}' c2-sleeper)
docker run --rm --privileged --pid=host -e CPID="$CPID" "$TOOL" bash -c '
  S=$(awk "/^PPid/{print \$2}" /proc/$CPID/status)
  echo "container pid $CPID runs: $(tr "\0" " " < /proc/$CPID/cmdline)"
  echo "its parent $S runs: $(tr "\0" " " < /proc/$S/cmdline | cut -c1-120)..."
  echo "the shim'"'"'s parent: pid $(awk "/^PPid/{print \$2}" /proc/$S/status)"
  ps -eo pid,ppid,comm | awk "\$3 ~ /^(dockerd|containerd)\$/ {print \"daemon: \" \$0}"
  echo "processes named runc: $(pgrep -c runc)"
  echo "shim working directory (the OCI bundle): $(readlink /proc/$S/cwd)"
  echo "bundle files: $(ls /proc/$S/cwd | tr "\n" " ")"
  echo "init.pid: $(cat /proc/$S/cwd/init.pid)"
  jq -c "{ociVersion, args: .process.args, namespaces: [.linux.namespaces[].type]}" /proc/$S/cwd/config.json
' | sed 's/^/  /' | tee "$WORK/s1.txt"
grep -q -- '-namespace moby' "$WORK/s1.txt" && grep -q "shim's parent: pid 1$" "$WORK/s1.txt" && grep -q 'processes named runc: 0' "$WORK/s1.txt" \
  && grep -q "init.pid: $CPID\$" "$WORK/s1.txt" && grep -q '"args":\["sleep","300"\]' "$WORK/s1.txt" \
  && ok "the container's parent is containerd-shim-runc-v2 (namespace moby, reparented to pid 1), no runc process remains, and the shim's directory holds the OCI bundle with config.json" \
  || bad "docker process chain"
docker rm -f c2-sleeper >/dev/null

section "2. runc alone: create, start, kill, delete"
docker create --name c2-bb busybox:1.37.0 >/dev/null
docker export -o "$WSRC/rootfs.tar" c2-bb; docker rm c2-bb >/dev/null
docker run --rm --privileged -v "$SRC:/lab:ro" -v "$WSRC:/w:ro" "$TOOL" bash /lab/c2-runc.sh | sed 's/^/  /' | tee "$WORK/s2.txt"
P2=$(grep -o '"status":"created","pid":[0-9]*' "$WORK/s2.txt" | grep -o '[0-9]*$')
NS2=$(grep -o 'net:\[[0-9]*\]' "$WORK/s2.txt" | sort -u | wc -l)
[ "$NS2" = 2 ] && grep -q "pid $P2 runs: runc init" "$WORK/s2.txt" && grep -q '"status":"running","pid":'"$P2" "$WORK/s2.txt" \
  && grep -q "pid $P2 runs: sleep 300" "$WORK/s2.txt" && grep -q 'processes named runc: 0' "$WORK/s2.txt" \
  && grep -q '"status":"stopped"' "$WORK/s2.txt" && [ "$(grep -c '^  ID ' "$WORK/s2.txt")" = 2 ] && [ "$(grep -c 'demo  ' "$WORK/s2.txt")" = 1 ] \
  && ok "runc create left pid $P2 as 'runc init' in new namespaces; runc start made the same pid exec sleep; runc exited; kill and delete removed it" \
  || bad "runc lifecycle"

section "3. Rootless: runc as uid 1000, root inside a user namespace"
docker run --rm --privileged -v "$SRC:/lab:ro" -v "$WSRC:/w:ro" "$TOOL" bash /lab/c2-rootless.sh 2>&1 | sed 's/^/  /' | tee "$WORK/s3.txt"
grep -q 'runc runs as: uid=1000' "$WORK/s3.txt" && grep -q 'id: uid=0(root)' "$WORK/s3.txt" && grep -q 'uid_map: 0 1000 1' "$WORK/s3.txt" \
  && grep -q '1 1000 1000 .*/srv/share/made-inside' "$WORK/s3.txt" && grep -q 'write refused' "$WORK/s3.txt" \
  && grep -q '65534 *65534.*secret.txt' "$WORK/s3.txt" && ! grep -q '"network"' "$WORK/s3.txt" \
  && ok "uid 0 inside was uid 1000 outside (uid_map 0 1000 1); its file was owned by 1000; a root-owned file showed as 65534 and could not be written; the rootless spec has no network namespace" \
  || bad "rootless container"

section "4. A kind pod: one shim per pod, the pause container holds the shared namespaces"
if ! kind get clusters 2>/dev/null | grep -qx $CLUSTER; then
  kind create cluster --config "$SRC/c2-kind.yaml" --wait 120s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
fi
kubectl config use-context kind-$CLUSTER >/dev/null
node 'crictl version | tr "\n" " "; echo; echo "runc: $(runc --version | head -1)"' | sed 's/^/  /'
kubectl apply -f "$SRC/c2-pod.yaml" >/dev/null
kubectl wait --for=condition=Ready pod/two --timeout=120s >/dev/null
SB=$(node "crictl pods --name '^two\$' --state ready -q")
CA=$(node "crictl ps --pod $SB --name '^a\$' -q"); CB=$(node "crictl ps --pod $SB --name '^b\$' -q")
PP=$(node "crictl inspectp -o go-template --template '{{.info.pid}}' $SB"); PA=$(cpid $CA); PB=$(cpid $CB)
node "crictl pods --name '^two\$'; crictl ps --pod $SB" | sed 's/^/  /'
node "
  for p in $PP $PA $PB; do
    printf '%-5s %-6s ppid=%s ' \$p \$(cat /proc/\$p/comm) \$(awk '/^PPid/{print \$2}' /proc/\$p/status)
    for n in net ipc uts pid mnt; do printf '%s ' \$(readlink /proc/\$p/ns/\$n); done; echo
  done
  echo \"shim: \$(tr '\0' ' ' < /proc/\$(awk '/^PPid/{print \$2}' /proc/$PP/status)/cmdline | cut -c1-110)...\"
" | sed 's/^/  /' | tee "$WORK/s4.txt"
# container a's full id, then its bundle's config.json (the node keeps one bundle per container)
FA=$(node "crictl inspect -o go-template --template '{{.status.id}}' $CA")
node "jq -c '[.linux.namespaces[] | .type + (if .path then \"=\" + .path else \"\" end)]' /run/containerd/io.containerd.runtime.v2.task/k8s.io/$FA/config.json" | sed 's/^/  a config.json: /' | tee -a "$WORK/s4.txt"
FB=$(node "crictl inspect -o go-template --template '{{.status.id}}' $CB")
echo "  CRI calls for this pod in containerd's log:"
node 'journalctl -u containerd --no-pager -o cat' > "$WORK/cd.log"
grep -E "returns sandbox id .\"$SB|CreateContainer within sandbox .\"$SB|StartContainer for .\"($FA|$FB)" "$WORK/cd.log" \
  | sed -E 's/^time="[^T]*T([0-9:.]{12})[0-9]*Z" level=[a-z]+ msg=/\1 /' | cut -c1-120 | sed 's/^/    /' | tee "$WORK/s4cri.txt"
SHIM=$(awk -v p=$PP '$1==p {sub("ppid=","",$3); print $3}' "$WORK/s4.txt")
nets=$(awk '{print $4}' "$WORK/s4.txt" | head -3 | sort -u | wc -l); pids=$(awk '{print $7}' "$WORK/s4.txt" | head -3 | sort -u | wc -l)
same() { awk -v f=$1 '{print $f}' "$WORK/s4.txt" | head -3 | sort -u | wc -l; }
[ "$(same 3)" = 1 ] && [ "$nets" = 1 ] && [ "$(same 5)" = 1 ] && [ "$(same 6)" = 1 ] && [ "$pids" = 3 ] && [ "$(same 8)" = 3 ] \
  && grep -q -- "-id ${SB:0:40}" "$WORK/s4.txt" \
  && grep -q "^  $PP *pause" "$WORK/s4.txt" && grep -q "network=/proc/$PP/ns/net" "$WORK/s4.txt" \
  && [ "$(grep -c RunPodSandbox "$WORK/s4cri.txt")" -ge 1 ] && [ "$(grep -c 'CreateContainer within' "$WORK/s4cri.txt")" -ge 2 ] && [ "$(grep -c 'StartContainer for' "$WORK/s4cri.txt")" -ge 2 ] \
  && ok "pause ($PP) and both containers are children of one shim ($SHIM); they share net, ipc and uts but not pid or mnt; a's config.json joins /proc/$PP/ns/net; the CRI calls were RunPodSandbox, then CreateContainer and StartContainer per container" \
  || bad "pod sandbox layout"

section "5. Restart containerd: the containers keep running"
C0=$(node 'pgrep -x containerd')
node 'systemctl restart containerd'
for i in $(seq 1 30); do node 'crictl info >/dev/null 2>&1' && break; sleep 1; done
C1=$(node 'pgrep -x containerd')
PA1=$(cpid $CA); PB1=$(cpid $CB)
R5=$(kubectl get pod two -o jsonpath='{range .status.containerStatuses[*]}{.restartCount}{end}')
echo "  containerd pid $C0 -> $C1; container a pid $PA -> $PA1, b pid $PB -> $PB1; restart counts: $R5; a still runs: $(node "cat /proc/$PA/comm")"
[ "$C0" != "$C1" ] && [ "$PA" = "$PA1" ] && [ "$PB" = "$PB1" ] && [ "$R5" = 00 ] \
  && ok "containerd was replaced (pid $C0 -> $C1) and both container processes were untouched: the shim, not containerd, is their parent" \
  || bad "containerd restart"

section "6. Kill the pause process: the whole sandbox is rebuilt"
IP0=$(kubectl get pod two -o jsonpath='{.status.podIP}')
node "kill -9 $PP"
t=0; SB2=""
for i in $(seq 1 60); do
  SB2=$(node "crictl pods --name '^two\$' --state ready -q"); [ -n "$SB2" ] && [ "$SB2" != "$SB" ] && { t=$i; break; }; sleep 1
done
kubectl wait --for=condition=Ready pod/two --timeout=60s >/dev/null
IP1=$(kubectl get pod two -o jsonpath='{.status.podIP}')
R6=$(kubectl get pod two -o jsonpath='{range .status.containerStatuses[*]}{.name}={.restartCount} {end}')
EV=$(kubectl get events --field-selector involvedObject.name=two,reason=SandboxChanged -o jsonpath='{.items[0].message}')
echo "  sandbox ${SB:0:13} -> ${SB2:0:13} after about ${t} s; pod IP $IP0 -> $IP1; restarts: $R6"
echo "  event SandboxChanged: $EV"
node "crictl pods --name '^two\$'" | sed 's/^/  /'
[ -n "$SB2" ] && [ "$SB2" != "$SB" ] && [ "$R6" = "a=1 b=1 " ] && [ -n "$EV" ] \
  && ok "killing pause ($PP) made the kubelet create a new sandbox (attempt 1) and restart both containers; the pod IP went $IP0 -> $IP1" \
  || bad "pause kill"

section "7. hostUsers: false: root in the pod is an unprivileged UID on the node"
kubectl get --raw /metrics | grep '^kubernetes_feature_enabled{name="UserNamespacesSupport"' | sed 's/^/  API server: /' | tee "$WORK/s7.txt"
kubectl apply -f "$SRC/c2-userns-pod.yaml" >/dev/null
kubectl wait --for=condition=Ready pod/userns --timeout=120s >/dev/null
IN=$(kubectl exec userns -- sh -c 'echo "$(id -u) $(cat /proc/self/uid_map)"' | tr -s ' ')
echo "  inside: uid and uid_map: $IN"
SU=$(node "crictl pods --name '^userns\$' --state ready -q"); CU=$(node "crictl ps --pod $SU -q"); PU=$(cpid $CU)
node "echo \"on the node: pid $PU \$(grep ^Uid /proc/$PU/status | tr -s '\t' ' '); user ns \$(readlink /proc/$PU/ns/user), node's \$(readlink /proc/1/ns/user)\"" | sed 's/^/  /' | tee -a "$WORK/s7.txt"
HU=$(echo "$IN" | awk '{print $3}')
[ "$(echo "$IN" | awk '{print $1, $2, $4}')" = "0 0 65536" ] && [ "$HU" -ge 65536 ] && grep -q "Uid: $HU $HU" "$WORK/s7.txt" \
  && [ "$(grep -o 'user:\[[0-9]*\]' "$WORK/s7.txt" | sort -u | wc -l)" = 2 ] && grep -q 'UserNamespacesSupport",stage=""} 1' "$WORK/s7.txt" \
  && ok "uid 0 in the pod is uid $HU on the node, through a 65536-ID mapping in its own user namespace; the feature is GA (empty stage)" \
  || bad "user namespace pod"

section "8. A RuntimeClass whose handler the node lacks"
for i in $(seq 1 30); do
  M=$(kubectl get events --field-selector involvedObject.name=wrong-runtime,reason=FailedCreatePodSandBox -o jsonpath='{.items[0].message}' 2>/dev/null)
  [ -n "$M" ] && break; sleep 1
done
echo "  pod phase: $(kubectl get pod wrong-runtime -o jsonpath='{.status.phase}'), reason: $(kubectl get pod wrong-runtime -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}')"
echo "  event: ${M:0:60}...${M: -50}"
echo "$M" | grep -q 'no runtime for "does-not-exist" is configured' \
  && ok "the pod was scheduled but stuck creating its sandbox: containerd has no runtime for handler \"does-not-exist\"" \
  || bad "missing runtime handler"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
