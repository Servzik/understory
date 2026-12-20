#!/usr/bin/env bash
# C9 lab: requests, limits, QoS, throttling and OOM. On a one-node kind cluster: how requests and limits
# become cgroup v2 files for each QoS class with the kubelet's default configuration, then with MemoryQoS
# settings added (memoryThrottlingFactor 0.9, memoryReservationPolicy TieredReservation); CPU throttling
# of a bursty workload far below its limit on average; an OOM kill caused by a child process (the whole
# container, because of memory.oom.group); in-place resize of CPU and memory; and the kubelet's
# singleProcessOOMKill option as a control. The kubelet's config file inside the node is edited and the
# kubelet restarted twice; a rerun on a kept cluster restores the original file first.
# Needs Docker, kind and kubectl, and about four idle CPUs for the throttling comparison. Creates the kind
# cluster "c9" and deletes it at the end (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c9; NS=c9; N=c9-control-plane; BB=busybox:1.37
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
k() { kubectl -n $NS "$@"; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 0.5; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
idle='trap "exit 0" TERM; while :; do sleep 1; done'
# pod NAME RESOURCES-YAML [extra container fields]
pod() { k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: $NS}
spec:
  terminationGracePeriodSeconds: 1
  containers:
  - name: main
    image: $BB
    command: [sh, -c, '$idle']
    resources: $2
${3:-}
EOF
}
cpid() { local c; c=$(k get pod "$1" -o jsonpath='{.status.containerStatuses[0].containerID}' | sed 's#containerd://##')
  docker exec $N crictl inspect -o go-template --template '{{.info.pid}}' "$c"; }
ccg() { docker exec $N cat /proc/"$(cpid "$1")"/cgroup | sed 's/^0:://'; }       # container cgroup path
cgf() { docker exec $N cat "/sys/fs/cgroup$1/$2"; }
KP=/kubelet.slice/kubelet-kubepods.slice
restart_kubelet() { docker exec $N systemctl restart kubelet; sleep 5; kubectl wait --for=condition=Ready node/$N --timeout=120s >/dev/null; }
# Linear map the kubelet uses for pod and QoS slices: milliCPU -> shares -> weight
lin() { awk -v m="$1" 'BEGIN{s=int(m*1024/1000); if (s<2) s=2; printf "%d", 1+int((s-2)*9999/262142)}'; }
three_pods() {
  pod guaranteed '{requests: {cpu: 500m, memory: 128Mi}, limits: {cpu: 500m, memory: 128Mi}}'
  pod burstable  '{requests: {cpu: 250m, memory: 64Mi}, limits: {cpu: "1", memory: 256Mi}}'
  pod besteffort '{}'
  k wait --for=condition=Ready pod guaranteed burstable besteffort --timeout=180s >/dev/null
}
mem_row() { local C P; C=$(ccg $1); P=$(dirname "$C")
  printf '  %-10s container memory.max=%s memory.high=%s memory.min=%s memory.low=%s | pod memory.min=%s memory.low=%s\n' $1 \
    "$(cgf "$C" memory.max)" "$(cgf "$C" memory.high)" "$(cgf "$C" memory.min)" "$(cgf "$C" memory.low)" "$(cgf "$P" memory.min)" "$(cgf "$P" memory.low)"; }

if ! kind get clusters 2>/dev/null | grep -qx $CLUSTER; then
  kind create cluster --config c9-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
fi
kubectl config use-context kind-$CLUSTER >/dev/null
kubectl wait --for=condition=Ready nodes --all --timeout=180s >/dev/null
# A kept cluster from an earlier run: restore the kubelet's original config and start from an empty namespace.
if docker exec $N test -f /root/kubelet-config.orig; then
  docker exec $N cp /root/kubelet-config.orig /var/lib/kubelet/config.yaml; restart_kubelet
else docker exec $N cp /var/lib/kubelet/config.yaml /root/kubelet-config.orig; fi
kubectl delete ns $NS --wait=true >/dev/null 2>&1; kubectl create ns $NS >/dev/null

section "0. The kubelet's settings and feature stages"
kubectl get --raw /api/v1/nodes/$N/proxy/configz > "$WORK/configz.json"
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
CZ="$WORK/configz.json"; command -v cygpath >/dev/null && CZ=$(cygpath -w "$CZ")
"$PY" - "$CZ" <<'EOF' | tee "$WORK/s0.txt"
import json, sys
c = json.load(open(sys.argv[1]))["kubeletconfig"]
keys = ["cpuManagerPolicy", "cpuCFSQuota", "cpuCFSQuotaPeriod", "memoryThrottlingFactor", "memoryReservationPolicy",
        "memorySwap", "failSwapOn", "oomScoreAdj", "singleProcessOOMKill", "enforceNodeAllocatable"]
print("  " + "; ".join(f"{k}={c.get(k, '(not set)')}" for k in keys))
EOF
kubectl get --raw /api/v1/nodes/$N/proxy/metrics | grep -E '^kubernetes_feature_enabled\{name="(InPlacePodVerticalScaling|MemoryQoS|PodLevelResources|KubeletPSI|NodeSwap|CustomCPUCFSQuotaPeriod)"' | sed 's/^/  /' | tee -a "$WORK/s0.txt"
ACPU=$(kubectl get node $N -o jsonpath='{.status.allocatable.cpu}'); ALLOC=$(( $(kubectl get node $N -o jsonpath='{.status.allocatable.memory}' | tr -d 'Ki') * 1024 ))
echo "  node allocatable: cpu $ACPU, memory $ALLOC; kubepods cgroup: cpu.weight=$(cgf $KP cpu.weight) (linear map of allocatable: $(lin $((ACPU*1000)))), memory.max=$(cgf $KP memory.max)" | tee -a "$WORK/s0.txt"
grep -q 'memoryThrottlingFactor=(not set); memoryReservationPolicy=None' "$WORK/s0.txt" && grep -q "kubepods cgroup: cpu.weight=$(lin $((ACPU*1000))) " "$WORK/s0.txt" \
  && ok "kind's kubelet leaves memoryThrottlingFactor unset and memoryReservationPolicy None; the kubepods cgroup carries the node's allocatable CPU as its weight and a memory ceiling near allocatable" \
  || bad "kubelet settings"

section "1. Requests and limits become cgroup files (default kubelet configuration)"
three_pods
for q in guaranteed burstable besteffort; do
  C=$(ccg $q); P=$(dirname "$C")
  printf '  %-10s qos=%-10s slice=%-38s pod cpu.weight=%-3s container cpu.weight=%-3s cpu.max="%s" oom_score_adj=%s\n' \
    $q "$(k get pod $q -o jsonpath='{.status.qosClass}')" "$(basename "$(dirname "$P")")" "$(cgf "$P" cpu.weight)" "$(cgf "$C" cpu.weight)" \
    "$(cgf "$C" cpu.max)" "$(docker exec $N cat /proc/$(cpid $q)/oom_score_adj)"
done | tee "$WORK/s1.txt"
for q in guaranteed burstable besteffort; do mem_row $q; done | tee "$WORK/s1m.txt"
BMC=$(kubectl get pods -A -o jsonpath='{range .items[?(@.status.qosClass=="Burstable")]}{range .spec.containers[*]}{.resources.requests.cpu}{"\n"}{end}{end}' \
  | awk '/m$/ {s+=substr($0,1,length($0)-1)} /^[0-9.]+$/ {s+=$0*1000} END{print s}')
echo "  burstable slice cpu.weight=$(cgf $KP/kubelet-kubepods-burstable.slice cpu.weight); CPU requests of all Burstable pods on the node: ${BMC}m -> linear map $(lin "$BMC")" | tee -a "$WORK/s1.txt"
CAP=$(( $(kubectl get node $N -o jsonpath='{.status.capacity.memory}' | tr -d 'Ki') * 1024 ))
EXP_ADJ=$(( 1000 - (1000 * 67108864) / CAP ))
row() { grep "^  $1 " "$WORK/s1.txt"; }
row guaranteed | grep -q 'qos=Guaranteed .*pod cpu.weight=20 .*container cpu.weight=59 .*cpu.max="50000 100000" oom_score_adj=-997' \
  && row burstable | grep -q "qos=Burstable .*kubelet-kubepods-burstable.slice .*pod cpu.weight=10 .*container cpu.weight=35 .*cpu.max=\"100000 100000\" oom_score_adj=$EXP_ADJ" \
  && row besteffort | grep -q 'qos=BestEffort .*kubelet-kubepods-besteffort.slice .*pod cpu.weight=1 .*container cpu.weight=1 .*cpu.max="max 100000" oom_score_adj=1000' \
  && grep -q "burstable slice cpu.weight=$(lin "$BMC");" "$WORK/s1.txt" \
  && [ "$(grep -c 'memory.high=max memory.min=0 memory.low=0 | pod memory.min=0 memory.low=0' "$WORK/s1m.txt")" = 3 ] \
  && grep -q '^  guaranteed container memory.max=134217728 ' "$WORK/s1m.txt" && grep -q '^  burstable  container memory.max=268435456 ' "$WORK/s1m.txt" && grep -q '^  besteffort container memory.max=max ' "$WORK/s1m.txt" \
  && ok "CPU request -> cpu.weight (pod and QoS slices: the kubelet's linear map, 500m -> 20, burstable slice = sum of Burstable requests; container: runc's map, 500m -> 59); CPU limit -> cpu.max; memory limit -> memory.max; oom_score_adj -997 / $EXP_ADJ / 1000; and with the default configuration no memory.high, memory.min or memory.low anywhere" \
  || bad "cgroup mapping"
k delete pod guaranteed burstable besteffort --now >/dev/null 2>&1

section "1b. MemoryQoS settings: memoryThrottlingFactor 0.9, memoryReservationPolicy TieredReservation"
docker exec $N sh -c 'printf "memoryThrottlingFactor: 0.9\nmemoryReservationPolicy: TieredReservation\n" >> /var/lib/kubelet/config.yaml'; restart_kubelet
echo "  kubelet /configz: $(kubectl get --raw /api/v1/nodes/$N/proxy/configz | grep -o '"memoryThrottlingFactor":[0-9.]*\|"memoryReservationPolicy":"[A-Za-z]*"' | tr '\n' ' ')"
three_pods
for q in guaranteed burstable besteffort; do mem_row $q; done | tee "$WORK/s1b.txt"
ALLOCQ=$(cgf $KP memory.max)
EXP_HIGH=$(( ( (67108864 + 9 * (268435456 - 67108864) / 10) / 4096 ) * 4096 )); EXP_BE=$(( (9 * ALLOCQ / 10 / 4096) * 4096 ))
echo "  expected: Burstable memory.high = request + 0.9*(limit - request), page-aligned = $EXP_HIGH; BestEffort memory.high = 0.9 * kubepods memory.max ($ALLOCQ) = $EXP_BE" | tee -a "$WORK/s1b.txt"
echo "  QoS slices: kubepods memory.min=$(cgf $KP memory.min) memory.low=$(cgf $KP memory.low); burstable slice memory.low=$(cgf $KP/kubelet-kubepods-burstable.slice memory.low)" | tee -a "$WORK/s1b.txt"
grep -q '^  guaranteed container memory.max=134217728 memory.high=max memory.min=134217728 memory.low=0 | pod memory.min=134217728 memory.low=0' "$WORK/s1b.txt" \
  && grep -q "^  burstable  container memory.max=268435456 memory.high=$EXP_HIGH memory.min=0 memory.low=67108864 | pod memory.min=0 memory.low=67108864" "$WORK/s1b.txt" \
  && grep -q "^  besteffort container memory.max=max memory.high=$EXP_BE memory.min=0 memory.low=0 | pod memory.min=0 memory.low=0" "$WORK/s1b.txt" \
  && ok "the throttling factor added memory.high (Burstable: request + 0.9*(limit - request); BestEffort: 0.9 of the kubepods ceiling; Guaranteed: none), and TieredReservation turned memory requests into memory.min for Guaranteed and memory.low for Burstable" \
  || bad "MemoryQoS"
k delete pod guaranteed burstable besteffort --now >/dev/null 2>&1

section "2. Throttled at a quarter of the limit"
pod unlimited '{requests: {cpu: 100m}}'
pod limited   '{requests: {cpu: 100m}, limits: {cpu: "1"}}'
k wait --for=condition=Ready pod unlimited limited --timeout=60s >/dev/null
# Calibrate the busy loop on this machine so that one loop is about 0.1 s of CPU.
CAL=$(k exec unlimited -- sh -c 'read a _ </proc/uptime; i=0; while [ $i -lt 1000000 ]; do i=$((i+1)); done; read b _ </proc/uptime; echo "$a $b"')
ITER=$(echo "$CAL" | awk '{d=$2-$1; if (d<0.05) d=0.05; printf "%d", 1000000*0.1/d}')
echo "  calibration: 1,000,000 iterations in $(echo "$CAL" | awk '{printf "%.2f", $2-$1}') s; using $ITER per loop (about 0.1 s)"
# Ten bursts, 2 s apart, of four parallel busy loops.
BURSTS='burst() { for w in 1 2 3 4; do (i=0; while [ $i -lt '$ITER' ]; do i=$((i+1)); done) & done; wait; }
read t0 _ </proc/uptime
for n in 1 2 3 4 5 6 7 8 9 10; do read a _ </proc/uptime; burst; read b _ </proc/uptime; echo "$a $b"; sleep 2; done > /tmp/b
read t1 _ </proc/uptime
awk -v t0=$t0 -v t1=$t1 "{d=\$2-\$1; s+=d; if (d>m) m=d} END {printf \"bursts=%d mean=%.2f max=%.2f elapsed=%.1f\", NR, s/NR, m, t1-t0}" /tmp/b'
for v in unlimited limited; do
  C=$(ccg $v); U0=$(cgf "$C" cpu.stat | awk '$1=="usage_usec"{print $2}'); PS0=$(cgf "$C" cpu.pressure | awk -F'total=' '/^some/{print $2}')
  R=$(k exec $v -- sh -c "$BURSTS")
  ST=$(cgf "$C" cpu.stat); U1=$(echo "$ST" | awk '$1=="usage_usec"{print $2}'); PS1=$(cgf "$C" cpu.pressure | awk -F'total=' '/^some/{print $2}')
  EL=$(echo "$R" | sed 's/.*elapsed=//')
  printf '  %-9s cpu.max="%s" %s; usage %.2f s = %.0f%% of one CPU on average; nr_periods=%s nr_throttled=%s throttled=%.2f s nr_bursts=%s; cpu.pressure some +%.2f s\n' \
    $v "$(cgf "$C" cpu.max)" "$R" "$(awk -v a=$U0 -v b=$U1 'BEGIN{print (b-a)/1e6}')" "$(awk -v a=$U0 -v b=$U1 -v e=$EL 'BEGIN{print 100*(b-a)/1e6/e}')" \
    "$(echo "$ST" | awk '$1=="nr_periods"{print $2}')" "$(echo "$ST" | awk '$1=="nr_throttled"{print $2}')" "$(echo "$ST" | awk '$1=="throttled_usec"{print $2/1e6}')" \
    "$(echo "$ST" | awk '$1=="nr_bursts"{print $2}')" "$(awk -v a=$PS0 -v b=$PS1 'BEGIN{print (b-a)/1e6}')"
done | tee "$WORK/s2.txt"
M() { grep "^  $1 " "$WORK/s2.txt" | sed 's/.* mean=\([0-9.]*\).*/\1/'; }
T() { grep "^  $1 " "$WORK/s2.txt" | sed 's/.*nr_throttled=\([0-9]*\).*/\1/'; }
A() { grep "^  $1 " "$WORK/s2.txt" | sed 's/.*= \([0-9]*\)% of one CPU.*/\1/'; }
awk -v u="$(M unlimited)" -v l="$(M limited)" 'BEGIN{exit !(u >= 0.07 && l >= 3*u)}' && [ "$(T unlimited)" = 0 ] && [ "$(T limited)" -gt 10 ] && [ "$(A limited)" -lt 50 ] \
  && ok "with a 1-CPU limit the same 4-thread burst took $(M limited) s instead of $(M unlimited) s, throttled in $(T limited) periods while using $(A limited)% of the limit on average; with no limit, 0 throttled periods" \
  || bad "throttling"
k delete pod unlimited limited --now >/dev/null 2>&1

section "3. OOM: a child process takes the whole container"
cat > out/c9-oom.yaml <<EOF
apiVersion: v1
kind: Pod
metadata: {name: NAME, namespace: $NS}
spec:
  terminationGracePeriodSeconds: 1
  restartPolicy: Never
  containers:
  - name: main
    image: $BB
    resources: {requests: {memory: 64Mi}, limits: {memory: 64Mi}}
    command:
    - sh
    - -c
    - |
      echo shell-start
      sh -c 'x=\$(head -c 100000000 /dev/zero | tr "\\0" a); echo got \${#x}'
      echo child-exit-\$?
      sleep 3600
EOF
pod probe '{requests: {memory: 64Mi}, limits: {memory: 64Mi}}'; k wait --for=condition=Ready pod/probe --timeout=60s >/dev/null
echo "  memory.oom.group of a running container: $(cgf "$(ccg probe)" memory.oom.group)" | tee "$WORK/s3.txt"
k delete pod probe --now >/dev/null 2>&1
G0=$(docker exec $N dmesg | grep -c 'memory.oom.group set')
sed 's/name: NAME,/name: oom-group,/' out/c9-oom.yaml | k apply -f - >/dev/null
k wait --for=jsonpath='{.status.phase}'=Failed pod/oom-group --timeout=60s >/dev/null
echo "  oom-group: phase $(k get pod oom-group -o jsonpath='{.status.phase}'), reason $(k get pod oom-group -o jsonpath='{.status.containerStatuses[0].state.terminated.reason}'), exit $(k get pod oom-group -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}'); log: $(k logs oom-group | tr '\n' ' ')" | tee -a "$WORK/s3.txt"
echo "  kernel log: $(( $(docker exec $N dmesg | grep -c 'memory.oom.group set') - G0 )) new 'memory.oom.group set' line(s): $(docker exec $N dmesg | grep 'memory.oom.group set' | tail -1 | sed 's/^\[[ 0-9.]*\] //' | cut -c1-90)" | tee -a "$WORK/s3.txt"
grep -q 'memory.oom.group of a running container: 1' "$WORK/s3.txt" && grep -q 'phase Failed, reason OOMKilled, exit 137; log: shell-start $' "$WORK/s3.txt" \
  && grep -q "kernel log: [1-9] new 'memory.oom.group set'" "$WORK/s3.txt" \
  && ok "memory.oom.group is 1, so the kernel killed every process in the container (its log says so): OOMKilled, exit 137, and the parent shell never printed its next line" \
  || bad "OOM group kill"

section "4. In-place resize"
pod resize '{requests: {cpu: 250m, memory: 64Mi}, limits: {cpu: 500m, memory: 128Mi}}' \
'    resizePolicy: [{resourceName: cpu, restartPolicy: NotRequired}, {resourceName: memory, restartPolicy: RestartContainer}]'
k wait --for=condition=Ready pod/resize --timeout=60s >/dev/null
ID0=$(k get pod resize -o jsonpath='{.status.containerStatuses[0].containerID}'); C=$(ccg resize)
echo "  before: cpu.max=\"$(cgf "$C" cpu.max)\" cpu.weight=$(cgf "$C" cpu.weight) memory.max=$(cgf "$C" memory.max)" | tee "$WORK/s4.txt"
echo "  plain update of the limits: $(k patch pod resize -p '{"spec":{"containers":[{"name":"main","resources":{"limits":{"cpu":"2"}}}]}}' 2>&1 | head -1 | cut -c1-110)" | tee -a "$WORK/s4.txt"
k patch pod resize --subresource resize -p '{"spec":{"containers":[{"name":"main","resources":{"requests":{"cpu":"500m"},"limits":{"cpu":"1"}}}]}}' >/dev/null
cpu_applied() { [ "$(k get pod resize -o jsonpath='{.status.containerStatuses[0].resources.limits.cpu}')" = 1 ]; }; wait_for 60 cpu_applied; C=$(ccg resize)
echo "  CPU resize (NotRequired): cpu.max=\"$(cgf "$C" cpu.max)\" cpu.weight=$(cgf "$C" cpu.weight); restarts $(k get pod resize -o jsonpath='{.status.containerStatuses[0].restartCount}'); same container $([ "$ID0" = "$(k get pod resize -o jsonpath='{.status.containerStatuses[0].containerID}')" ] && echo yes || echo no); generation $(k get pod resize -o jsonpath='{.metadata.generation}/{.status.observedGeneration}'); status.resources $(k get pod resize -o jsonpath='{.status.containerStatuses[0].resources.limits}')" | tee -a "$WORK/s4.txt"
k patch pod resize --subresource resize -p '{"spec":{"containers":[{"name":"main","resources":{"limits":{"memory":"256Mi"}}}]}}' >/dev/null
mem_applied() { [ "$(k get pod resize -o jsonpath='{.status.containerStatuses[0].restartCount}')" = 1 ] && [ "$(k get pod resize -o jsonpath='{.status.containerStatuses[0].resources.limits.memory}')" = 256Mi ] && [ "$(k get pod resize -o jsonpath='{.status.containerStatuses[0].ready}')" = true ]; }
wait_for 90 mem_applied; C=$(ccg resize)
echo "  memory resize (RestartContainer): memory.max=$(cgf "$C" memory.max); restarts $(k get pod resize -o jsonpath='{.status.containerStatuses[0].restartCount}')" | tee -a "$WORK/s4.txt"
echo "  resize to 64 CPUs on a 32-CPU node: $(k patch pod resize --subresource resize -p '{"spec":{"containers":[{"name":"main","resources":{"requests":{"cpu":"64"},"limits":{"cpu":"64"}}}]}}' 2>&1 | cut -c1-150)" | tee -a "$WORK/s4.txt"
k get events --field-selector involvedObject.name=resize -o custom-columns=REASON:.reason,MESSAGE:.message --no-headers | grep -E 'Resize|Killing' | cut -c1-140 | sed 's/^/    /' | tee "$WORK/s4e.txt"
grep -q 'before: cpu.max="50000 100000" cpu.weight=35 memory.max=134217728' "$WORK/s4.txt" && grep -q 'plain update of the limits: The Pod "resize" is invalid' "$WORK/s4.txt" \
  && grep -q 'CPU resize (NotRequired): cpu.max="100000 100000" cpu.weight=59; restarts 0; same container yes; generation 2/2' "$WORK/s4.txt" \
  && grep -q 'memory resize (RestartContainer): memory.max=268435456; restarts 1' "$WORK/s4.txt" \
  && grep -q "Forbidden.*node didn't have enough allocatable resources" "$WORK/s4.txt" && grep -q 'resize requires restart' "$WORK/s4e.txt" \
  && ok "a normal update cannot change resources; the resize subresource changed cpu.max and cpu.weight in the same running container, restarted it for memory as its resizePolicy asked, and a resize beyond the node's allocatable was refused with 403 Forbidden" \
  || bad "in-place resize"

section "5. Control: singleProcessOOMKill"
docker exec $N sh -c 'echo "singleProcessOOMKill: true" >> /var/lib/kubelet/config.yaml'; restart_kubelet
echo "  kubelet /configz: $(kubectl get --raw /api/v1/nodes/$N/proxy/configz | grep -o '"singleProcessOOMKill":[a-z]*')" | tee "$WORK/s5.txt"
G0=$(docker exec $N dmesg | grep -c 'memory.oom.group set')
sed 's/name: NAME,/name: oom-single,/' out/c9-oom.yaml | k apply -f - >/dev/null
k wait --for=condition=Ready pod/oom-single --timeout=60s >/dev/null
C=$(ccg oom-single); killed() { cgf "$C" memory.events | grep -q '^oom_kill 1'; }; wait_for 60 killed; sleep 2
echo "  oom-single: phase $(k get pod oom-single -o jsonpath='{.status.phase}'), restarts $(k get pod oom-single -o jsonpath='{.status.containerStatuses[0].restartCount}'); memory.oom.group $(cgf "$C" memory.oom.group); memory.events $(cgf "$C" memory.events | grep oom | tr '\n' ' '); new group-kill lines in the kernel log $(( $(docker exec $N dmesg | grep -c 'memory.oom.group set') - G0 )); log: $(k logs oom-single | tr '\n' ' ')" | tee -a "$WORK/s5.txt"
grep -q '"singleProcessOOMKill":true' "$WORK/s5.txt" && grep -q 'phase Running, restarts 0; memory.oom.group 0; memory.events oom [0-9]* oom_kill 1 oom_group_kill 0 ; new group-kill lines in the kernel log 0; log: shell-start ' "$WORK/s5.txt" \
  && grep -q 'child-exit-137' "$WORK/s5.txt" && grep -q 'Killed' "$WORK/s5.txt" \
  && ok "with singleProcessOOMKill the kernel killed only the allocating child (oom_kill 1, oom_group_kill 0, no group-kill line); the parent saw exit 137 and the container kept running" \
  || bad "singleProcessOOMKill control"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
