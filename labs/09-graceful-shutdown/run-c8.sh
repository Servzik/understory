#!/usr/bin/env bash
# C8 lab: the kubelet. On a two-node kind cluster (all test pods on the worker): what `kubectl delete pod`
# does step by step (deletion deadline, preStop, SIGTERM, SIGKILL, endpoint conditions), a preStop hook
# longer than the grace period, PID 1 and signals, the three probes, native sidecars and their start and
# stop order, static pods, the kubelet's configuration and heartbeats, a node going NotReady when its
# kubelet stops, and an eviction for exceeding an ephemeral-storage limit.
# Containers log events with the node's /proc/uptime (busybox `date` has no sub-second format) into a
# hostPath directory, /tmp/c8 on the worker, so the timeline survives the pod.
# Needs Docker, kind and kubectl. Creates the kind cluster "c8" and deletes it at the end
# (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c8; NS=c8; W=c8-worker; BB=busybox:1.37
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
k() { kubectl -n $NS "$@"; }
up() { docker exec $W cut -d' ' -f1 /proc/uptime; }                 # the worker's clock, as the pods see it
nlog() { docker exec $W cat /tmp/c8/$1 2>/dev/null; }
at() { nlog "$1" | awk -v e="$2" '$2==e {print $1; exit}'; }           # uptime of event $2 in log $1
dt() { awk -v a="$1" -v b="$2" 'BEGIN{ if (a=="" || b=="") print "?"; else printf "%.2f", b-a }'; }
now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN{printf "%.1f", b-a}'; }
# wait_for SECONDS CMD...: run CMD until it succeeds or SECONDS pass (no unbounded loops)
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 0.3; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
ev() { k get events --field-selector "involvedObject.name=$1" -o custom-columns='REASON:.reason,COUNT:.count,MESSAGE:.message' --no-headers 2>/dev/null; }
# A pod on the worker whose shell logs start and SIGTERM, ignores SIGTERM (so the kill is visible), and
# optionally has a preStop hook that logs and sleeps. $1 name, $2 grace seconds, $3 preStop sleep seconds.
logged_pod() { cat <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS, labels: {app: $1}}
spec:
  nodeSelector: {kubernetes.io/hostname: $W}
  terminationGracePeriodSeconds: $2
  volumes: [{name: log, hostPath: {path: /tmp/c8, type: DirectoryOrCreate}}]
  containers:
  - name: main
    image: $BB
    volumeMounts: [{name: log, mountPath: /log}]
    command:
    - sh
    - -c
    - |
      log() { read u _ < /proc/uptime; echo "\$u \$1" >> /log/$1; }
      trap 'log SIGTERM' TERM
      log start
      while :; do sleep 0.2; done
    lifecycle:
      preStop:
        exec:
          command:
          - sh
          - -c
          - |
            log() { read u _ < /proc/uptime; echo "\$u \$1" >> /log/$1; }
            log preStop-start; sleep $3; log preStop-end
EOF
}

if ! kind get clusters 2>/dev/null | grep -qx $CLUSTER; then
  kind create cluster --config c8-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
fi
kubectl config use-context kind-$CLUSTER >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
kubectl create ns $NS >/dev/null 2>&1
docker exec $W sh -c 'rm -rf /tmp/c8; mkdir -p /tmp/c8'

section "1. What kubectl delete pod does: deadline, preStop, SIGTERM, SIGKILL"
logged_pod term 10 3 > out/term.yaml
k apply -f out/term.yaml >/dev/null
k expose pod term --port=80 >/dev/null
k wait --for=condition=Ready pod/term --timeout=180s >/dev/null; sleep 2
(k get pod term -w -o jsonpath='{.metadata.deletionTimestamp} {.status.containerStatuses[0].state.terminated.exitCode} {.status.containerStatuses[0].state.terminated.finishedAt}{"\n"}' > "$WORK/w1.txt" 2>&1 &)
sleep 1; D=$(up); k delete pod term --wait=false >/dev/null; sleep 1.5
EPC=$(k get endpointslice -l kubernetes.io/service-name=term -o jsonpath='{.items[0].endpoints[0].conditions}')
DTS=$(k get pod term -o jsonpath='{.metadata.deletionTimestamp}'); DGP=$(k get pod term -o jsonpath='{.metadata.deletionGracePeriodSeconds}')
k wait --for=delete pod/term --timeout=60s >/dev/null; E=$(up)
echo "  delete sent at uptime $D; 1.5 s later, while in preStop: deletionTimestamp $DTS (deletionGracePeriodSeconds $DGP); endpoint conditions $EPC" | tee "$WORK/s1.txt"
nlog term | sed 's/^/    /'
FIN=$(awk 'NF==3 {f=$3} END{print f}' "$WORK/w1.txt"); EXIT=$(awk 'NF==3 {x=$2} END{print x}' "$WORK/w1.txt")
echo "  preStop started +$(dt $D $(at term preStop-start)) s, ended +$(dt $D $(at term preStop-end)) s, SIGTERM +$(dt $D $(at term SIGTERM)) s; exit code $EXIT, finishedAt $FIN; pod gone from the API by +$(dt $D $E) s" | tee -a "$WORK/s1.txt"
ev term | grep -E 'Killing' | sed 's/^/    /' | tee "$WORK/s1e.txt"
awk -v a="$(at term preStop-start)" -v b="$(at term SIGTERM)" -v e="$(at term preStop-end)" 'BEGIN{exit !(b>=e && b-a>=2.9 && b-a<3.6)}' \
  && [ "$EXIT" = 137 ] && [ "$DGP" = 10 ] \
  && awk -v a="$(date -d "$FIN" +%s)" -v b="$(date -d "$DTS" +%s)" 'BEGIN{d=a-b; if (d<0) d=-d; exit !(d<=1)}' \
  && echo "$EPC" | grep -q '"ready":false' && echo "$EPC" | grep -q '"terminating":true' && grep -q 'Stopping container main' "$WORK/s1e.txt" \
  && ok "deletionTimestamp was request + 10 s and the container was SIGKILLed within a second of it (exit 137; both timestamps have 1 s resolution); SIGTERM came only after the 3 s preStop; 1.5 s after the delete the endpoint was ready=false, serving=true, terminating=true" \
  || bad "termination timeline"

section "2. A preStop hook longer than the grace period"
logged_pod long 5 15 > out/long.yaml
k apply -f out/long.yaml >/dev/null; k wait --for=condition=Ready pod/long --timeout=60s >/dev/null; sleep 1
D=$(up); k delete pod long --wait=false >/dev/null; k wait --for=delete pod/long --timeout=60s >/dev/null; E=$(up)
nlog long | sed 's/^/    /'
echo "  grace 5 s, preStop sleeps 15 s: SIGTERM at +$(dt $D $(at long SIGTERM)) s, pod gone by +$(dt $D $E) s; preStop-end logged: $(nlog long | grep -c preStop-end)" | tee "$WORK/s2.txt"
ev long | grep -E 'Killing|FailedPreStopHook' | sed 's/^/    /' | tee "$WORK/s2e.txt"
S=$(dt $D "$(at long SIGTERM)"); G=$(dt $D $E)
awk -v s="$S" -v g="$G" 'BEGIN{exit !(s>=4.5 && s<6 && g>=6.5 && g<9)}' && grep -q 'preStop-end logged: 0' "$WORK/s2.txt" && grep -q FailedPreStopHook "$WORK/s2e.txt" \
  && ok "the grace period covers the preStop hook: at the 5 s deadline the kubelet sent SIGTERM while the hook was still running (the hook then failed, FailedPreStopHook), and the pod was gone about 2.5 to 3 s later, consistent with the kubelet's 2 s minimum between stop signal and SIGKILL (pod deletion time includes API latency)" \
  || bad "preStop past the deadline"

section "3. PID 1 and SIGTERM"
for v in shell sleep trap shared; do
  SHARE=false
  case $v in
    shell)  CMD="[sh, -c, 'sleep 3600; :']";;
    sleep)  CMD='[sleep, "3600"]';;
    trap)   CMD="[sh, -c, 'trap \"exit 0\" TERM; while :; do sleep 0.2; done']";;
    shared) CMD='[sleep, "3600"]'; SHARE=true;;      # control: pause is PID 1, sleep is not
  esac
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: pid1-$v, namespace: $NS, labels: {group: pid1}}
spec:
  nodeSelector: {kubernetes.io/hostname: $W}
  terminationGracePeriodSeconds: 6
  shareProcessNamespace: $SHARE
  containers: [{name: main, image: $BB, command: $CMD}]
EOF
done
k wait --for=condition=Ready pod -l group=pid1 --timeout=60s >/dev/null; sleep 1
: > "$WORK/s3.txt"
for v in shell sleep trap shared; do
  P1=$(k exec pid1-$v -- cat /proc/1/cmdline | tr '\0' ' ')
  (k get pod pid1-$v -w -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}{"\n"}' > "$WORK/x-$v.txt" 2>&1 &)
  sleep 1; T0=$(now); k delete pod pid1-$v >/dev/null; T=$(since $T0); X=$(grep -o '^[0-9][0-9]*' "$WORK/x-$v.txt" | tail -1)
  echo "  $v: PID 1 is '$P1'; delete took $T s, exit code $X" | tee -a "$WORK/s3.txt"
done
grep -q "shell: .* exit code 137" "$WORK/s3.txt" && grep -q "sleep: PID 1 is 'sleep 3600 '.* exit code 137" "$WORK/s3.txt" && grep -q "trap: .* exit code 0" "$WORK/s3.txt" \
  && awk '/^  (shell|sleep):/ {for(i=1;i<=NF;i++) if($i=="took") t=$(i+1); if (t<5.5) bad=1} /^  trap:/ {for(i=1;i<=NF;i++) if($i=="took") t=$(i+1); if (t>3) bad=1} END{exit bad}' "$WORK/s3.txt" \
  && grep -q "shared: PID 1 is '/pause '.* exit code 143" "$WORK/s3.txt" \
  && awk '/^  shared:/ {for(i=1;i<=NF;i++) if($i=="took") t=$(i+1); if (t>3) bad=1} END{exit bad}' "$WORK/s3.txt" \
  && ok "a shell and a plain sleep as PID 1 ignored SIGTERM (no handler, so the signal is dropped for a namespace's init) and were SIGKILLed at the 6 s deadline; a shell that traps TERM exited at once with 0; the same sleep with pause as PID 1 died of SIGTERM at once (143)" \
  || bad "PID 1"

section "4. Probes: liveness, startup, readiness"
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: live-timeout, namespace: $NS}
spec:
  nodeSelector: {kubernetes.io/hostname: $W}
  terminationGracePeriodSeconds: 1
  containers:
  - name: main
    image: $BB
    command: [sh, -c, 'trap "exit 0" TERM; while :; do sleep 0.2; done']
    livenessProbe: {exec: {command: [sleep, "2"]}, timeoutSeconds: 1, periodSeconds: 3, failureThreshold: 3}
---
apiVersion: v1
kind: Pod
metadata: {name: slow-liveness-only, namespace: $NS}
spec:
  nodeSelector: {kubernetes.io/hostname: $W}
  terminationGracePeriodSeconds: 1
  containers:
  - name: main
    image: $BB
    command: [sh, -c, 'trap "exit 0" TERM; sleep 20; touch /tmp/up; while :; do sleep 0.2; done']
    livenessProbe: {exec: {command: [test, -f, /tmp/up]}, periodSeconds: 3, failureThreshold: 3}
---
apiVersion: v1
kind: Pod
metadata: {name: slow-startup-probe, namespace: $NS}
spec:
  nodeSelector: {kubernetes.io/hostname: $W}
  terminationGracePeriodSeconds: 1
  containers:
  - name: main
    image: $BB
    command: [sh, -c, 'trap "exit 0" TERM; sleep 20; touch /tmp/up; while :; do sleep 0.2; done']
    startupProbe: {exec: {command: [test, -f, /tmp/up]}, periodSeconds: 3, failureThreshold: 20}
    livenessProbe: {exec: {command: [test, -f, /tmp/up]}, periodSeconds: 3, failureThreshold: 3}
---
apiVersion: v1
kind: Pod
metadata: {name: ready, namespace: $NS, labels: {app: ready}}
spec:
  nodeSelector: {kubernetes.io/hostname: $W}
  terminationGracePeriodSeconds: 1
  containers:
  - name: main
    image: $BB
    command: [sh, -c, 'trap "exit 0" TERM; touch /tmp/ready; while :; do sleep 0.2; done']
    readinessProbe: {exec: {command: [test, -f, /tmp/ready]}, periodSeconds: 2, failureThreshold: 1}
EOF
k expose pod ready --port=80 >/dev/null
sleep 60
k get pods live-timeout slow-liveness-only slow-startup-probe ready -o custom-columns='NAME:.metadata.name,READY:.status.containerStatuses[0].ready,RESTARTS:.status.containerStatuses[0].restartCount,LAST_EXIT:.status.containerStatuses[0].lastState.terminated.exitCode' | sed 's/^/  /' | tee "$WORK/s4.txt"
for p in live-timeout slow-liveness-only slow-startup-probe; do echo "  $p:"; ev $p | grep -E 'Unhealthy|Killing' | sed 's/^/    /'; done | tee "$WORK/s4e.txt"
E1=$(k get endpointslice -l kubernetes.io/service-name=ready -o jsonpath='{.items[0].endpoints[0].conditions}')
k exec ready -- rm /tmp/ready; sleep 6
E2=$(k get endpointslice -l kubernetes.io/service-name=ready -o jsonpath='{.items[0].endpoints[0].conditions}')
echo "  ready: endpoint $E1; after removing /tmp/ready: pod ready=$(k get pod ready -o jsonpath='{.status.containerStatuses[0].ready}') restarts=$(k get pod ready -o jsonpath='{.status.containerStatuses[0].restartCount}'), endpoint $E2" | tee "$WORK/s4r.txt"
R() { awk -v n="$1" '$1==n {print $3}' "$WORK/s4.txt"; }
[ "$(R live-timeout)" -ge 2 ] && [ "$(R slow-liveness-only)" -ge 1 ] && [ "$(R slow-startup-probe)" = 0 ] && [ "$(R ready)" = 0 ] \
  && grep -q 'command timed out: "sleep 2" timed out after 1s' "$WORK/s4e.txt" && grep -q 'failed liveness probe, will be restarted' "$WORK/s4e.txt" \
  && echo "$E1" | grep -q '"ready":true' && grep -q 'ready=false restarts=0, endpoint {"ready":false' "$WORK/s4r.txt" \
  && ok "a liveness probe slower than its 1 s timeout restarted a healthy container $(R live-timeout) times in 60 s; liveness alone restarted a 20 s starter $(R slow-liveness-only) times, a startup probe 0; a failing readiness probe removed the pod from the endpoints without a restart" \
  || bad "probes"
k delete pod live-timeout slow-liveness-only slow-startup-probe ready --now >/dev/null 2>&1

section "5. Native sidecars: start and stop order, and a Job"
k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: side, namespace: $NS}
spec:
  nodeSelector: {kubernetes.io/hostname: $W}
  terminationGracePeriodSeconds: 20
  volumes: [{name: log, hostPath: {path: /tmp/c8, type: DirectoryOrCreate}}]
  initContainers:
  - name: init
    image: $BB
    volumeMounts: [{name: log, mountPath: /log}]
    command: [sh, -c, 'read u _ </proc/uptime; echo "\$u init-ran" >> /log/side; sleep 1']
  - name: proxy
    image: $BB
    restartPolicy: Always
    volumeMounts: [{name: log, mountPath: /log}]
    command:
    - sh
    - -c
    - |
      log() { read u _ < /proc/uptime; echo "\$u proxy-\$1" >> /log/side; }
      trap 'log SIGTERM; sleep 2; log exit; exit 0' TERM
      log start
      sleep 3; touch /tmp/started
      while :; do sleep 0.2; done
    startupProbe: {exec: {command: [test, -f, /tmp/started]}, periodSeconds: 1, failureThreshold: 30}
    lifecycle:
      preStop:
        exec:
          command: [sh, -c, 'read u _ </proc/uptime; echo "\$u proxy-preStop" >> /log/side; sleep 1']
  containers:
  - name: app
    image: $BB
    volumeMounts: [{name: log, mountPath: /log}]
    command:
    - sh
    - -c
    - |
      log() { read u _ < /proc/uptime; echo "\$u app-\$1" >> /log/side; }
      trap 'log SIGTERM; sleep 3; log exit; exit 0' TERM
      log start
      while :; do sleep 0.2; done
EOF
k wait --for=condition=Ready pod/side --timeout=90s >/dev/null; sleep 1
k get pod side -o jsonpath='{range .status.initContainerStatuses[*]}  {.name}: started={.started} ready={.ready} state={.state}{"\n"}{end}' | cut -c1-120 | tee "$WORK/s5s.txt"
D=$(up); k delete pod side >/dev/null
echo "  delete at $D"; nlog side | sed 's/^/    /' | tee "$WORK/s5.txt"
k apply -f - >/dev/null <<EOF
apiVersion: batch/v1
kind: Job
metadata: {name: withside, namespace: $NS}
spec:
  template:
    spec:
      nodeSelector: {kubernetes.io/hostname: $W}
      restartPolicy: Never
      initContainers:
      - {name: proxy, image: $BB, restartPolicy: Always, command: [sh, -c, 'trap "exit 0" TERM; while :; do sleep 0.2; done']}
      containers:
      - {name: work, image: $BB, command: [sh, -c, 'sleep 3']}
EOF
k wait --for=condition=complete job/withside --timeout=90s >/dev/null
echo "  Job with a sidecar: $(k get job withside -o jsonpath='{.status.succeeded}') succeeded; pod $(k get pods -l job-name=withside -o jsonpath='{.items[0].status.phase}'), sidecar exit $(k get pods -l job-name=withside -o jsonpath='{.items[0].status.initContainerStatuses[0].state.terminated.exitCode}')" | tee "$WORK/s5j.txt"
o() { at side "$1"; }
awk -v i="$(o init-ran)" -v ps="$(o proxy-start)" -v as="$(o app-start)" -v at="$(o app-SIGTERM)" -v ax="$(o app-exit)" -v pt="$(o proxy-SIGTERM)" -v px="$(o proxy-exit)" -v pp="$(o proxy-preStop)" \
  'BEGIN{exit !(i<ps && as-ps>=2.9 && at<pt && ax<=pt && pt<px && pp<ax && pp-at<1.5)}' && grep -q 'proxy: started=true ready=true state={"running"' "$WORK/s5s.txt" \
  && grep -q '1 succeeded; pod Succeeded, sidecar exit 0' "$WORK/s5j.txt" \
  && ok "init ran first; the app started only after the sidecar's startup probe passed (3 s); on delete the sidecar's preStop ran at once, alongside the app's SIGTERM, but its own SIGTERM waited until the app had exited; a Job finished although its sidecar never exits by itself" \
  || bad "sidecars"

section "6. Static pods"
docker exec -i $W sh -c 'cat > /root/static-web.yaml' <<EOF
apiVersion: v1
kind: Pod
metadata: {name: static-web, namespace: $NS, labels: {app: static}}
spec:
  containers: [{name: main, image: registry.k8s.io/pause:3.10}]
EOF
T0=$(now); docker exec $W cp /root/static-web.yaml /etc/kubernetes/manifests/static-web.yaml
wait_for 60 k get pod static-web-$W >/dev/null 2>&1; T1=$(since $T0)
k wait --for=condition=Ready pod/static-web-$W --timeout=60s >/dev/null
echo "  manifest written (fileCheckFrequency is 20 s, but the file source also watches the directory): mirror pod static-web-$W in the API after $T1 s; owner $(k get pod static-web-$W -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}'), source $(k get pod static-web-$W -o jsonpath='{.metadata.annotations.kubernetes\.io/config\.source}'), mirror annotation $(k get pod static-web-$W -o jsonpath='{.metadata.annotations.kubernetes\.io/config\.mirror}' | cut -c1-12)..." | tee "$WORK/s6.txt"
U1=$(k get pod static-web-$W -o jsonpath='{.metadata.uid}'); C1=$(docker exec $W crictl ps -q --label io.kubernetes.pod.name=static-web-$W)
k delete pod static-web-$W >/dev/null; sleep 4
U2=$(k get pod static-web-$W -o jsonpath='{.metadata.uid}'); C2=$(docker exec $W crictl ps -q --label io.kubernetes.pod.name=static-web-$W)
echo "  kubectl delete of the mirror pod: uid ${U1:0:8} -> ${U2:0:8}; container ${C1:0:12} -> ${C2:0:12}" | tee -a "$WORK/s6.txt"
T0=$(now); docker exec $W rm /etc/kubernetes/manifests/static-web.yaml; gone_static() { ! k get pod static-web-$W >/dev/null 2>&1; }; wait_for 60 gone_static
echo "  manifest removed: mirror pod gone after $(since $T0) s; containers left $(docker exec $W crictl ps -q --label io.kubernetes.pod.name=static-web-$W | wc -l)" | tee -a "$WORK/s6.txt"
grep -q 'owner Node/c8-worker, source file, mirror annotation [0-9a-f]' "$WORK/s6.txt" && [ -n "$U1" ] && [ "$U1" != "$U2" ] && [ -n "$C1" ] && [ "$C1" = "$C2" ] && grep -q 'containers left 0' "$WORK/s6.txt" \
  && ok "the kubelet ran a pod from a file and published a mirror pod owned by the Node; deleting the mirror only replaced the API object (same container); removing the file stopped the pod" \
  || bad "static pods"

section "7. The kubelet's configuration and heartbeats"
kubectl get --raw /api/v1/nodes/$W/proxy/configz > "$WORK/configz.json"
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
CZ="$WORK/configz.json"; command -v cygpath >/dev/null && CZ=$(cygpath -w "$CZ")
"$PY" - "$CZ" <<'EOF' | tee "$WORK/s7.txt"
import json, sys
c = json.load(open(sys.argv[1]))["kubeletconfig"]
for k in ["staticPodPath", "fileCheckFrequency", "syncFrequency", "nodeStatusUpdateFrequency", "nodeStatusReportFrequency",
          "nodeLeaseDurationSeconds", "evictionHard", "evictionPressureTransitionPeriod", "shutdownGracePeriod",
          "imageGCHighThresholdPercent", "maxPods", "cgroupDriver"]:
    print(f"  {k}: {c.get(k)}")
EOF
RT() { kubectl -n kube-node-lease get lease $W -o jsonpath='{.spec.renewTime}'; }
R0=$(RT); changed() { [ "$(RT)" != "$1" ]; }
wait_for 30 changed "$R0"; R1=$(RT); wait_for 30 changed "$R1"; R2=$(RT)
GAP=$(awk -v a="$(date -d "$R1" +%s.%N)" -v b="$(date -d "$R2" +%s.%N)" 'BEGIN{printf "%.1f", b-a}')
echo "  node Lease kube-node-lease/$W: duration $(kubectl -n kube-node-lease get lease $W -o jsonpath='{.spec.leaseDurationSeconds}') s, renewTime $R1 then $R2 ($GAP s apart)" | tee -a "$WORK/s7.txt"
kubectl get --raw /api/v1/nodes/$W/proxy/metrics > "$WORK/km.txt"
PI=$(awk '/^kubelet_pleg_relist_interval_seconds_sum/ {s=$2} /^kubelet_pleg_relist_interval_seconds_count/ {c=$2} END{printf "%.2f", s/c}' "$WORK/km.txt")
PD=$(awk '/^kubelet_pleg_relist_duration_seconds_sum/ {s=$2} /^kubelet_pleg_relist_duration_seconds_count/ {c=$2} END{printf "%.1f", 1000*s/c}' "$WORK/km.txt")
echo "  feature gates as this kubelet reports them (graduated gates such as SidecarContainers are no longer listed):" | tee -a "$WORK/s7.txt"
grep -E '^kubernetes_feature_enabled\{name="(SidecarContainers|EventedPLEG|ContainerStopSignals|KubeletCrashLoopBackOffMax|ReduceDefaultCrashLoopBackOffDecay|GracefulNodeShutdown|PodLifecycleSleepAction)"' "$WORK/km.txt" | sed 's/^/  kubelet /' | tee -a "$WORK/s7.txt"
echo "  PLEG: mean relist interval $PI s, mean relist duration $PD ms; $(grep -E '^kubelet_running_pods ' "$WORK/km.txt")" | tee -a "$WORK/s7.txt"
grep -q 'nodeLeaseDurationSeconds: 40' "$WORK/s7.txt" && grep -q 'staticPodPath: /etc/kubernetes/manifests' "$WORK/s7.txt" \
  && awk -v g="$GAP" 'BEGIN{exit !(g>=9 && g<=11.5)}' && awk -v p="$PI" 'BEGIN{exit !(p>=0.9 && p<=1.3)}' \
  && grep -q 'name="ContainerStopSignals"' "$WORK/s7.txt" \
  && ok "the node Lease (40 s) is renewed about every 10 s (a quarter of its duration), measured between two observed renewals; PLEG relists about once a second; the kubelet reports its feature gates' stages" \
  || bad "kubelet config and heartbeats"

section "8. The kubelet stops: NotReady, taints, pods keep running"
k run victim --image=registry.k8s.io/pause:3.10 --overrides="{\"spec\":{\"nodeSelector\":{\"kubernetes.io/hostname\":\"$W\"}}}" >/dev/null
k wait --for=condition=Ready pod/victim --timeout=60s >/dev/null
cond() { kubectl get node $W -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'; }
T0=$(now); docker exec $W systemctl stop kubelet
is_cond() { [ "$(cond)" = "$1" ]; }; wait_for 120 is_cond Unknown; TU=$(since $T0)
echo "  kubelet stopped: Ready=Unknown after $TU s ($(kubectl get node $W -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}'))" | tee "$WORK/s8.txt"
sleep 3
echo "  taints: $(kubectl get node $W -o jsonpath='{range .spec.taints[*]}{.key}:{.effect} {end}')" | tee -a "$WORK/s8.txt"
echo "  pod victim: phase $(k get pod victim -o jsonpath='{.status.phase}'), Ready $(k get pod victim -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}'), toleration for unreachable $(k get pod victim -o jsonpath='{.spec.tolerations[?(@.key=="node.kubernetes.io/unreachable")].tolerationSeconds}') s; its container on the node: $(docker exec $W crictl ps --name victim -q | wc -l) running" | tee -a "$WORK/s8.txt"
T1=$(now); docker exec $W systemctl start kubelet
wait_for 60 is_cond True; TR=$(since $T1)
no_taints() { [ -z "$(kubectl get node $W -o jsonpath='{.spec.taints}')" ]; }; wait_for 60 no_taints; TT=$(since $T1)
echo "  kubelet started: Ready=True after $TR s, taints removed after $TT s; victim restarts $(k get pod victim -o jsonpath='{.status.containerStatuses[0].restartCount}')" | tee -a "$WORK/s8.txt"
awk -v t="$TU" 'BEGIN{exit !(t>=40 && t<=62)}' && grep -q 'unreachable:NoSchedule node.kubernetes.io/unreachable:NoExecute' "$WORK/s8.txt" \
  && grep -q 'phase Running, Ready False, toleration for unreachable 300 s; its container on the node: 1 running' "$WORK/s8.txt" && grep -q 'victim restarts 0' "$WORK/s8.txt" \
  && ok "$TU s after the kubelet stopped (grace period 50 s after its last renewal), the node controller marked the node Unknown and tainted it unreachable; the pod showed not Ready but its container kept running, and nothing restarted when the kubelet returned" \
  || bad "node NotReady"
k delete pod victim --now >/dev/null 2>&1

section "9. Eviction for exceeding an ephemeral-storage limit"
for v in trap notrap; do
  if [ $v = trap ]; then C='trap "exit 0" TERM; dd if=/dev/zero of=/scratch/fill bs=1M count=40 2>/dev/null; while :; do sleep 0.2; done'
  else C='dd if=/dev/zero of=/scratch/fill bs=1M count=40 2>/dev/null; sleep 3600'; fi
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: hog-$v, namespace: $NS}
spec:
  nodeSelector: {kubernetes.io/hostname: $W}
  terminationGracePeriodSeconds: 2
  volumes: [{name: scratch, emptyDir: {}}]
  containers:
  - name: main
    image: $BB
    volumeMounts: [{name: scratch, mountPath: /scratch}]
    resources: {limits: {ephemeral-storage: 20Mi}}
    command: [sh, -c, '$C']
EOF
done
T0=$(now); until [ "$(k get events --field-selector reason=Evicted --no-headers 2>/dev/null | grep -c 'hog-')" -ge 2 ] || [ "${T0%.*}" -lt $(( $(date +%s) - 180 )) ]; do sleep 2; done
TE=$(since $T0); sleep 6
echo "  both pods write 40 MiB into an emptyDir with a 20 MiB limit; both evicted within $TE s of creation" | tee "$WORK/s9.txt"
echo "  event: $(k get events --field-selector involvedObject.name=hog-notrap,reason=Evicted -o jsonpath='{.items[0].message}')" | tee -a "$WORK/s9.txt"
for v in trap notrap; do
  echo "  hog-$v: phase=$(k get pod hog-$v -o jsonpath='{.status.phase}') reason=$(k get pod hog-$v -o jsonpath='{.status.reason}') exit=$(k get pod hog-$v -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}') conditions=[$(k get pod hog-$v -o jsonpath='{range .status.conditions[*]}{.type} {end}')]" | tee -a "$WORK/s9.txt"
done
kubectl get --raw /api/v1/nodes/$W/proxy/metrics | grep -E '^kubelet_evictions' | sed 's/^/  /' | tee -a "$WORK/s9.txt"
grep -q 'usage exceeds the total limit of containers 20Mi' "$WORK/s9.txt" && grep -q 'hog-notrap: phase=Failed reason=Evicted exit=137' "$WORK/s9.txt" \
  && grep -q 'hog-trap: phase=Succeeded reason= exit=0' "$WORK/s9.txt" && ! grep -q DisruptionTarget "$WORK/s9.txt" && grep -qE 'kubelet_evictions\{eviction_signal="ephemeralpodfs.limit"\} 2' "$WORK/s9.txt" \
  && ok "the kubelet evicted both pods for their ephemeral-storage limit (metric ephemeralpodfs.limit 2); the killed one ended Failed/Evicted, but the one that exited 0 on SIGTERM ended Succeeded with no reason; neither got a DisruptionTarget condition" \
  || bad "eviction"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
