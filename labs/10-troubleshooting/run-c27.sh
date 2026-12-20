#!/usr/bin/env bash
# C27 lab: a troubleshooting playbook, measured. On a two-node kind cluster, break one thing at a time,
# record what the first commands show (status, events, logs, endpoints, node conditions), check the
# signature, fix it, and check the fix. Scenarios: Pending (CPU, PVC), ImagePullBackOff,
# CrashLoopBackOff, a missing binary, a failing init container, OOMKilled, CreateContainerConfigError,
# a Service with no endpoints (selector typo), a failing readiness probe during a rollout, DNS down, a
# NotReady node, pods held by a finalizer, a webhook outage, and a namespace stuck on an unavailable
# APIService. Needs Docker, kind and kubectl. Deletes the cluster at the end (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c27; CTX=kind-c27; NS=ts; WK=c27-worker; CP=c27-control-plane
BB=busybox:1.37; CURL=curlimages/curl:8.17.0; ECHO=registry.k8s.io/gateway-api/conformance/echo-basic:v0.1.0
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
K() { kubectl --context $CTX "$@"; }
k() { kubectl --context $CTX -n $NS "$@"; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 1; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
# need WHAT SECONDS CHECK...: wait, and count a timeout as a failure
need() { local what=$1; shift; wait_for "$@" || bad "timed out waiting for: $what"; }
# status NAME: the STATUS column of kubectl get pod
status() { k get pod "$1" --no-headers 2>/dev/null | awk '{print $3}'; }
cstate() { k get pod "$1" -o jsonpath="{.status.${2:-containerStatuses}[0].state}" 2>/dev/null | grep -oE '"(waiting|running|terminated)":\{[^}]*' | sed -E 's/^"([a-z]+)".*"reason":"([^"]*)".*/\1:\2/; s/^"([a-z]+)".*/\1/'; }
restarts() { k get pod "$1" -o jsonpath="{.status.${2:-containerStatuses}[0].restartCount}" 2>/dev/null; }
# events NAME [N]: the object's last N events (reason, message), oldest first by creation time
events() { k get events --field-selector involvedObject.name="$1" --sort-by=.metadata.creationTimestamp -o custom-columns=R:.reason,M:.message --no-headers 2>/dev/null | tail -${2:-2} | tr -s ' ' | sed 's/^/      /'; }
apply() { k apply -f - >/dev/null; }
pod() { # pod NAME SPEC_YAML_LINES (a 1 s grace period so deletions are quick; section 11 also uses the default)
  printf 'apiVersion: v1\nkind: Pod\nmetadata: {name: %s, namespace: %s}\nspec:\n  terminationGracePeriodSeconds: 1\n%s\n' "$1" "$NS" "$2" | apply; }

section "0. Cluster"
kind get clusters 2>/dev/null | grep -qx $CLUSTER && { bad "cluster $CLUSTER exists; delete it and run again"; exit 1; }
trap cleanup EXIT
kind create cluster --config c27-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
K create ns $NS >/dev/null
VER=$(K version -o json | tr -d ' \n' | grep -o '"serverVersion":{[^}]*' | grep -o '"gitVersion":"[^"]*' | cut -d'"' -f4)
echo "  Kubernetes $VER; nodes: $(K get nodes -o jsonpath='{range .items[*]}{.metadata.name}({.status.allocatable.cpu} CPU) {end}')"
[ "$VER" = v1.37.0 ] && ok "server is v1.37.0" || bad "server version $VER"

section "1. Pending: more CPU than any node has"
pod big "  containers: [{name: c, image: $BB, command: [sleep, '3600'], resources: {requests: {cpu: '64'}}}]"
sleep 5
{
echo "  kubectl get pod big: $(status big)"
echo "  PodScheduled condition: $(k get pod big -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].reason}: {.status.conditions[?(@.type=="PodScheduled")].message}')"
echo "  kubectl describe node $WK, Allocated resources: $(K describe node $WK | grep -A6 'Allocated resources' | grep -E '^\s+cpu' | tr -s ' ')"
} | tee "$WORK/s1.txt"
k delete pod big --wait=true >/dev/null 2>&1; pod big "  containers: [{name: c, image: $BB, command: [sleep, '3600'], resources: {requests: {cpu: '100m'}}}]"
k wait --for=condition=Ready pod/big --timeout=120s >/dev/null && echo "  fixed: request 100m, pod $(status big)" | tee -a "$WORK/s1.txt"
grep -qE 'get pod big: Pending' "$WORK/s1.txt" && grep -qE 'Unschedulable: 0/2 nodes are available: .*1 Insufficient cpu' "$WORK/s1.txt" && grep -q 'fixed: request 100m, pod Running' "$WORK/s1.txt" \
  && ok "Pending with 'Insufficient cpu' in the PodScheduled condition; a sane request scheduled" || bad "pending cpu"

section "2. Pending: a PVC that never binds"
printf 'apiVersion: v1\nkind: PersistentVolumeClaim\nmetadata: {name: data, namespace: %s}\nspec: {storageClassName: fast-ssd, accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}\n' $NS | apply
pod usespvc "  containers: [{name: c, image: $BB, command: [sleep, '3600'], volumeMounts: [{name: d, mountPath: /d}]}]
  volumes: [{name: d, persistentVolumeClaim: {claimName: data}}]"
sleep 6
{
echo "  kubectl get pod usespvc: $(status usespvc); PodScheduled: $(k get pod usespvc -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}')"
echo "  kubectl get pvc data: $(k get pvc data -o jsonpath='{.status.phase}') (class $(k get pvc data -o jsonpath='{.spec.storageClassName}'))"
echo "  events of pvc data:"; events data
echo "  kubectl get storageclass: $(K get sc -o jsonpath='{range .items[*]}{.metadata.name} {end}')"
} | tee "$WORK/s2.txt"
# storageClassName is immutable: recreate the PVC, and the pod that uses it
k delete pod usespvc --wait=true >/dev/null 2>&1; k delete pvc data --wait=true >/dev/null
printf 'apiVersion: v1\nkind: PersistentVolumeClaim\nmetadata: {name: data, namespace: %s}\nspec: {storageClassName: standard, accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}\n' $NS | apply
pod usespvc "  containers: [{name: c, image: $BB, command: [sleep, '3600'], volumeMounts: [{name: d, mountPath: /d}]}]
  volumes: [{name: d, persistentVolumeClaim: {claimName: data}}]"
k wait --for=condition=Ready pod/usespvc --timeout=120s >/dev/null && echo "  fixed: PVC and pod recreated with storageClassName standard; pod $(status usespvc), pvc $(k get pvc data -o jsonpath='{.status.phase}')" | tee -a "$WORK/s2.txt"
grep -q 'get pod usespvc: Pending' "$WORK/s2.txt" && grep -q 'get pvc data: Pending (class fast-ssd)' "$WORK/s2.txt" && grep -q 'storageclass.storage.k8s.io "fast-ssd" not found' "$WORK/s2.txt" \
  && grep -q 'pod Running, pvc Bound' "$WORK/s2.txt" \
  && ok "a PVC naming a missing StorageClass stayed Pending with 'storageclass ... not found'; its pod could not schedule; the right class fixed both" || bad "pending pvc"

section "3. ImagePullBackOff"
pod badimage "  containers: [{name: c, image: busybox:1.37-doesnotexist, command: [sleep, '3600']}]"
pulled() { case "$(status badimage)" in ErrImagePull|ImagePullBackOff) true;; *) false;; esac; }; need "ErrImagePull" 90 pulled
sleep 10
{
echo "  kubectl get pod badimage: $(status badimage) (container state $(cstate badimage))"
echo "  events of pod badimage:"; events badimage 8 | cut -c1-420
} | tee "$WORK/s3.txt"
k delete pod badimage --wait=true >/dev/null 2>&1
grep -qE 'get pod badimage: (ErrImagePull|ImagePullBackOff)' "$WORK/s3.txt" && grep -q 'Failed to pull image "busybox:1.37-doesnotexist"' "$WORK/s3.txt" && grep -qE ': not found$' "$WORK/s3.txt" \
  && grep -q 'Back-off pulling image' "$WORK/s3.txt" \
  && ok "a missing tag showed ErrImagePull then ImagePullBackOff, and the event named the image and 'not found'" || bad "image pull"

section "4. CrashLoopBackOff"
T0=$(date +%s)
pod crasher "  containers: [{name: c, image: $BB, command: [sh, -c, 'echo config file /etc/app.conf missing >&2; exit 3']}]"
# wait for restarts, not for the word: one-second polling can miss the waiting state for minutes (run 9)
crashloop() { [ "$(restarts crasher)" -ge 4 ] 2>/dev/null; }; need "4 restarts" 300 crashloop
TCLB=$(( $(date +%s) - T0 )); echo "  restarts 4 after $TCLB s; STATUS then $(status crasher)"
# 60 samples, one second apart plus the calls' time: STATUS column, container state, and whether logs --previous and plain logs work
S0=$(date +%s)
for i in $(seq 60); do st="$(status crasher) $(cstate crasher)"
  pv=$(k logs crasher --previous 2>&1 | tail -1); cu=$(k logs crasher 2>&1 | tail -1)
  echo "$st prev=$([[ $pv == "config file"* ]] && echo ok || echo fail) cur=$([[ $cu == "config file"* ]] && echo ok || echo fail)"; sleep 1; done > "$WORK/s4-samples.txt"
SW=$(( $(date +%s) - S0 ))
{
echo "  60 samples over $SW s (STATUS, state, logs --previous, logs): $(sort "$WORK/s4-samples.txt" | uniq -c | awk '{printf "%s x%s; ", $2" "$3" "$4" "$5, $1}')"
echo "  restarts $(restarts crasher) after $(( $(date +%s) - T0 )) s; last state: $(k get pod crasher -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason} exit {.status.containerStatuses[0].lastState.terminated.exitCode}')"
echo "  the message, from whichever of logs / logs --previous worked: $( (k logs crasher 2>/dev/null; k logs crasher --previous 2>/dev/null) | grep -m1 'config file')"
echo "  events of pod crasher:"; events crasher 2
} | tee "$WORK/s4.txt"
k delete pod crasher --wait=true >/dev/null 2>&1
grep -qE 'restarts ([3-9]|[1-9][0-9]) after' "$WORK/s4.txt" && grep -q 'last state: Error exit 3' "$WORK/s4.txt" && grep -q 'worked: config file /etc/app.conf missing' "$WORK/s4.txt" && grep -q 'Back-off restarting failed container' "$WORK/s4.txt" \
  && ! grep -qE 'terminated:Error prev=[a-z]+ cur=fail' "$WORK/s4-samples.txt" && ! grep -qE 'waiting:CrashLoopBackOff prev=fail' "$WORK/s4-samples.txt" \
  && ok "a crash loop: exit 3 in lastState, the message from the logs; plain logs worked whenever the state was terminated, --previous whenever it was waiting (CrashLoopBackOff)" || bad "crashloop"

section "4b. A command that does not exist"
pod nocmd "  containers: [{name: c, image: $BB, command: [/bin/does-not-exist]}]"
started() { [ "$(restarts nocmd)" -ge 1 ] 2>/dev/null; }; need "a restart of nocmd" 90 started
{
echo "  kubectl get pod nocmd: $(status nocmd), restarts $(restarts nocmd)"
echo "  lastState: $(k get pod nocmd -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason} exit {.status.containerStatuses[0].lastState.terminated.exitCode}')"
echo "  lastState message: $(k get pod nocmd -o jsonpath='{.status.containerStatuses[0].lastState.terminated.message}' | cut -c1-260)"
echo "  kubectl logs nocmd: '$(k logs nocmd 2>&1 | tail -1 | cut -c1-160)'"
} | tee "$WORK/s4b.txt"
k delete pod nocmd --wait=true >/dev/null 2>&1
grep -q 'lastState: StartError exit 128' "$WORK/s4b.txt" && grep -q 'exec: "/bin/does-not-exist": stat /bin/does-not-exist: no such file or directory' "$WORK/s4b.txt" \
  && ok "a missing binary failed at container start: StartError, exit 128, the runtime's message in lastState, nothing in the logs" || bad "missing command"

section "4c. A failing init container"
pod initfail "  initContainers: [{name: wait-db, image: $BB, command: [sh, -c, 'echo cannot reach db:5432 >&2; exit 1']}]
  containers: [{name: c, image: $BB, command: [sleep, '3600']}]"
initr() { [ "$(restarts initfail initContainerStatuses)" -ge 2 ] 2>/dev/null; }; need "init restarts" 120 initr
{
echo "  kubectl get pod initfail: $(k get pod initfail --no-headers | awk '{print $2" "$3}') (READY, STATUS); init restarts $(restarts initfail initContainerStatuses); app container state $(cstate initfail)"
echo "  kubectl logs initfail -c wait-db (or --previous): $( (k logs initfail -c wait-db 2>/dev/null; k logs initfail -c wait-db --previous 2>/dev/null) | grep -m1 'cannot reach')"
echo "  kubectl logs initfail (the app container): $(k logs initfail 2>&1 | tail -1 | cut -c1-140)"
} | tee "$WORK/s4c.txt"
k delete pod initfail --wait=true >/dev/null 2>&1
grep -qE 'get pod initfail: 0/1 Init:(Error|CrashLoopBackOff)' "$WORK/s4c.txt" && grep -q 'or --previous): cannot reach db:5432' "$WORK/s4c.txt" && grep -q 'app container state waiting:PodInitializing' "$WORK/s4c.txt" \
  && ok "a failing init container showed Init:Error or Init:CrashLoopBackOff, the app container waited in PodInitializing, and only logs -c wait-db had the reason" || bad "init container"

section "5. OOMKilled"
pod hog "  containers: [{name: c, image: $BB, command: [sh, -c, 'head -c 104857600 /dev/zero | tail > /dev/null; sleep 3600'], resources: {limits: {memory: 32Mi}}}]"
oom() { [ "$(k get pod hog -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason}')" != "" ]; }; need "an OOM kill" 90 oom
for i in $(seq 20); do echo "$(status hog)"; sleep 1; done > "$WORK/s5-samples.txt"
{
echo "  20 STATUS samples, one a second after the first kill: $(sort "$WORK/s5-samples.txt" | uniq -c | awk '{printf "%s x%s; ", $2, $1}')"
echo "  restarts $(restarts hog); lastState: $(k get pod hog -o jsonpath='{.status.containerStatuses[0].lastState.terminated.reason} exit {.status.containerStatuses[0].lastState.terminated.exitCode}'); limit $(k get pod hog -o jsonpath='{.spec.containers[0].resources.limits.memory}')"
} | tee "$WORK/s5.txt"
k delete pod hog --wait=true >/dev/null 2>&1
grep -q 'lastState: OOMKilled exit 137; limit 32Mi' "$WORK/s5.txt" \
  && ok "OOMKilled, exit 137, against a 32Mi limit, recorded in lastState; STATUS samples above" || bad "oomkilled"

section "6. CreateContainerConfigError"
pod noconfig "  containers: [{name: c, image: $BB, command: [sleep, '3600'], env: [{name: DB_URL, valueFrom: {configMapKeyRef: {name: app-config, key: db_url}}}]}]"
cce() { [ "$(status noconfig)" = CreateContainerConfigError ]; }; need "CreateContainerConfigError" 60 cce
UID1=$(k get pod noconfig -o jsonpath='{.metadata.uid}')
{
echo "  kubectl get pod noconfig: $(status noconfig)"
echo "  events of pod noconfig:"; events noconfig 1
} | tee "$WORK/s6.txt"
k create configmap app-config --from-literal=db_url=postgres://db:5432/app >/dev/null
fixed6() { [ "$(status noconfig)" = Running ]; }; need "noconfig Running" 90 fixed6
UID2=$(k get pod noconfig -o jsonpath='{.metadata.uid}')
echo "  fixed: created ConfigMap app-config; pod $(status noconfig); uid $([ "$UID1" = "$UID2" ] && echo unchanged || echo changed)" | tee -a "$WORK/s6.txt"
grep -q 'get pod noconfig: CreateContainerConfigError' "$WORK/s6.txt" && grep -q 'configmap "app-config" not found' "$WORK/s6.txt" && grep -q 'fixed: created ConfigMap app-config; pod Running; uid unchanged' "$WORK/s6.txt" \
  && ok "a missing ConfigMap gave CreateContainerConfigError naming it; creating it let the kubelet start the same pod (same UID)" || bad "config error"

section "7. A Service with no endpoints (selector typo)"
apply <<EOF
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: $NS}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      containers:
        - name: echo
          image: $ECHO
          env: [{name: POD_NAME, valueFrom: {fieldRef: {fieldPath: metadata.name}}}, {name: NAMESPACE, valueFrom: {fieldRef: {fieldPath: metadata.namespace}}}]
          ports: [{containerPort: 3000}]
          readinessProbe: {httpGet: {path: /, port: 3000}, periodSeconds: 2}
---
apiVersion: v1
kind: Service
metadata: {name: web, namespace: $NS}
spec: {selector: {app: wbe}, ports: [{port: 80, targetPort: 3000}]}
EOF
k rollout status deploy/web --timeout=180s >/dev/null
pod client "  containers: [{name: c, image: $CURL, command: [sleep, '3600']}]"; k wait --for=condition=Ready pod/client --timeout=120s >/dev/null
curlw() { k exec client -- curl -s -o /dev/null -m ${1:-5} -w '%{http_code} after %{time_total}s' http://web/ 2>/dev/null; echo " (exit $?)"; }
{
echo "  curl http://web/ from a pod: $(curlw)"
echo "  kubectl get endpointslices -l kubernetes.io/service-name=web: $(k get endpointslices -l kubernetes.io/service-name=web --no-headers | wc -l) slice(s), endpoints '$(k get endpointslices -l kubernetes.io/service-name=web -o jsonpath='{.items[*].endpoints}')'"
echo "  Service selector $(k get svc web -o jsonpath='{.spec.selector}') vs pod labels $(k get pods -l app=web -o jsonpath='{.items[0].metadata.labels}')"
} | tee "$WORK/s7.txt"
k patch svc web -p '{"spec":{"selector":{"app":"web"}}}' >/dev/null; sleep 3
echo "  fixed: selector app=web; curl: $(curlw)" | tee -a "$WORK/s7.txt"
grep -qE "curl http://web/ from a pod: 000 after 0\.00[0-9]+s \(exit 7\)" "$WORK/s7.txt" && grep -qE "1 slice\(s\), endpoints '(null)?'" "$WORK/s7.txt" && grep -q 'Service selector {"app":"wbe"}' "$WORK/s7.txt" && grep -qE 'fixed: selector app=web; curl: 200' "$WORK/s7.txt" \
  && ok "a selector typo left the Service's one EndpointSlice empty: curl failed in under 10 ms (connection refused, exit 7), and fixing the selector gave 200" || bad "no endpoints"

section "8. Pods Running but not Ready (readiness probe) during a rollout"
OLD=$(k get pods -l app=web -o jsonpath='{.items[*].metadata.name}')
k patch deploy web --type json -p '[{"op":"add","path":"/spec/progressDeadlineSeconds","value":30},{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/port","value":3999}]' >/dev/null
notready() { [ "$(k get pods -l app=web --no-headers | grep -c '1/1')" = 2 ] && [ "$(k get pods -l app=web --no-headers | grep -c '0/1')" = 1 ]; }; need "one unready new pod" 60 notready
NEW=$(k get pods -l app=web --no-headers | awk '$2=="0/1" {print $1; exit}')
deadline() { [ "$(k get deploy web -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}')" = ProgressDeadlineExceeded ]; }; need "ProgressDeadlineExceeded" 90 deadline
for i in $(seq 30); do k exec client -- curl -s -m 5 http://web/ 2>/dev/null | grep -oE '"pod": *"[^"]*"' | grep -oE 'web-[a-z0-9-]+'; done > "$WORK/s8-pods.txt"
{
echo "  kubectl get pods -l app=web: $(k get pods -l app=web --no-headers | awk '{print $2"/"$3}' | tr '\n' ' ')"
echo "  Progressing condition: $(k get deploy web -o jsonpath='{.status.conditions[?(@.type=="Progressing")].reason}: {.status.conditions[?(@.type=="Progressing")].message}')"
echo "  events of the new pod:"; events "$NEW" 1
echo "  EndpointSlice ready: $(k get endpointslices -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{" "}{end}')"
echo "  30 requests through the Service: $(wc -l < "$WORK/s8-pods.txt") answered, by $(sort "$WORK/s8-pods.txt" | uniq -c | awk '{printf "%s x%s ", ($2=="'"$NEW"'" ? "NEW" : "old"), $1}'); new pod served $(grep -cx "$NEW" "$WORK/s8-pods.txt")"
} | tee "$WORK/s8.txt"
k rollout undo deploy/web >/dev/null 2>&1; k rollout status deploy/web --timeout=120s >/dev/null
two() { [ "$(k get pods -l app=web --no-headers | wc -l)" = 2 ]; }; need "two web pods" 90 two
echo "  fixed: rollout undo; $(k get pods -l app=web --no-headers | awk '{print $2}' | tr '\n' ' ')" | tee -a "$WORK/s8.txt"
OLDSERVED=1; for p in $(sort -u "$WORK/s8-pods.txt"); do [[ " $OLD " == *" $p "* ]] || OLDSERVED=0; done
grep -q '0/1/Running' "$WORK/s8.txt" && grep -q 'Readiness probe failed: Get "http://.*:3999/": dial tcp .*: connect: connection refused' "$WORK/s8.txt" \
  && grep -q 'Progressing condition: ProgressDeadlineExceeded' "$WORK/s8.txt" && grep -q '30 requests through the Service: 30 answered' "$WORK/s8.txt" && grep -q 'new pod served 0' "$WORK/s8.txt" \
  && [ "$OLDSERVED" = 1 ] && grep -q 'fixed: rollout undo; 1/1 1/1' "$WORK/s8.txt" \
  && ok "a bad readiness probe left the new pod Running 0/1 ('Readiness probe failed'), the Deployment hit ProgressDeadlineExceeded after 30 s, all 30 requests went to the old pods, and undo fixed it" || bad "readiness"

section "9. DNS down"
K -n kube-system scale deploy coredns --replicas=0 >/dev/null; K -n kube-system wait --for=delete pod -l k8s-app=kube-dns --timeout=120s >/dev/null; sleep 2
CIP=$(k get svc web -o jsonpath='{.spec.clusterIP}')
{
echo "  nslookup web from busybox (first): $(k run dnsprobe --image=$BB --restart=Never --rm -i --quiet -- nslookup -timeout=2 web 2>&1 | grep -iE 'timed out|refused|reached|NXDOMAIN|can.t' | head -1)"
echo "  curl -m 5 http://web/ (a name): $(curlw)"
echo "  curl -m 60 http://web/: $(curlw 60)"
echo "  the curl image: $(k exec client -- sh -c 'grep -E "^(ID|VERSION_ID)=" /etc/os-release' 2>/dev/null | tr '\n' ' ')"
echo "  curl the ClusterIP $CIP directly: $(k exec client -- curl -s -o /dev/null -m 5 -w '%{http_code}' http://$CIP/ 2>&1)"
echo "  kubectl -n kube-system get pods -l k8s-app=kube-dns: $(K -n kube-system get pods -l k8s-app=kube-dns --no-headers 2>&1 | head -1); endpoints of kube-dns: '$(K -n kube-system get endpointslices -l kubernetes.io/service-name=kube-dns -o jsonpath='{.items[*].endpoints}')'"
} | tee "$WORK/s9.txt"
K -n kube-system scale deploy coredns --replicas=2 >/dev/null; K -n kube-system rollout status deploy/coredns --timeout=120s >/dev/null
echo "  fixed: CoreDNS scaled back; curl: $(curlw)" | tee -a "$WORK/s9.txt"
grep -qE 'curl -m 5 http://web/ \(a name\): 000 .*\(exit (6|28)\)' "$WORK/s9.txt" && grep -qE 'curl -m 60 http://web/: 000 .*\(exit 6\)' "$WORK/s9.txt" && grep -q 'directly: 200' "$WORK/s9.txt" && grep -q 'No resources found' "$WORK/s9.txt" && grep -q 'fixed: CoreDNS scaled back; curl: 200' "$WORK/s9.txt" \
  && ok "with CoreDNS at zero, the by-name request failed to resolve (curl exit 6 with -m 60) while the ClusterIP answered 200, pointing at DNS rather than the app" || bad "dns"

section "10. A NotReady node"
pod cpclient "  nodeName: $CP
  tolerations: [{operator: Exists}]
  containers: [{name: c, image: $CURL, command: [sleep, '3600']}]"
k wait --for=condition=Ready pod/cpclient --timeout=120s >/dev/null
cpcurl() { k exec cpclient -- curl -s -o /dev/null -m 5 -w '%{http_code} after %{time_total}s' http://$CIP/ 2>/dev/null; echo " (exit $?)"; }
echo "  before: web pods on $(k get pods -l app=web -o jsonpath='{range .items[*]}{.spec.nodeName} {end}'); curl from the control-plane node to the ClusterIP: $(cpcurl)" | tee "$WORK/s10.txt"
docker exec $WK systemctl stop kubelet; T0=$(date +%s)
nr() { [ "$(K get node $WK -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = Unknown ]; }; need "NotReady" 120 nr; TNR=$(( $(date +%s) - T0 ))
unready_eps() { [ "$(k get endpointslices -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{" "}{end}' | grep -c true)" = 0 ]; }
need "web endpoints not ready" 60 unready_eps; TEP=$(( $(date +%s) - T0 ))
FIRST=$(cpcurl)
refused() { [[ "$(cpcurl)" == *"(exit 7)" ]]; }; need "the Service refusing" 60 refused; TRF=$(( $(date +%s) - T0 ))
{
echo "  kubectl get nodes: $(K get nodes --no-headers | awk '{print $1"="$2}' | tr '\n' ' ') ($TNR s after the kubelet stopped)"
echo "  Ready condition: $(K get node $WK -o jsonpath='{.status.conditions[?(@.type=="Ready")].reason}: {.status.conditions[?(@.type=="Ready")].message}'); taints $(K get node $WK -o jsonpath='{range .spec.taints[*]}{.key}:{.effect} {end}')"
echo "  pods on it (name=READY/STATUS): $(k get pods --field-selector spec.nodeName=$WK --no-headers | awk '{print $1"="$2"/"$3}' | tr '\n' ' ')"
echo "  web pods' Ready condition: $(k get pods -l app=web -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status} {end}'); EndpointSlice ready: $(k get endpointslices -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready} {end}')(all false $TEP s after the stop)"
echo "  curl from the control-plane node to the ClusterIP: right after the slice changed $FIRST; refused from $TRF s after the stop: $(cpcurl)"
echo "  on the node: $(docker exec $WK systemctl is-active kubelet); containers still running there: $(docker exec $WK crictl ps --name echo -q 2>/dev/null | wc -l) echo; journal has: $(docker exec $WK sh -c 'journalctl -u kubelet --no-pager | grep -o "Stopped kubelet.*" | tail -1')"
} | tee -a "$WORK/s10.txt"
docker exec $WK systemctl start kubelet; T1=$(date +%s); ready() { [ "$(K get node $WK -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = True ]; }; need "Ready" 120 ready; TR=$(( $(date +%s) - T1 ))
untainted() { [ -z "$(K get node $WK -o jsonpath='{.spec.taints[*].key}')" ]; }; need "taints removed" 60 untainted
ready_eps() { [ "$(k get endpointslices -l kubernetes.io/service-name=web -o jsonpath='{range .items[*].endpoints[*]}{.conditions.ready}{" "}{end}' | grep -o true | wc -l)" = 2 ]; }; need "web endpoints ready" 60 ready_eps
echo "  fixed: kubelet started; node $(K get nodes $WK --no-headers | awk '{print $2}') after $TR s, taints '$(K get node $WK -o jsonpath='{.spec.taints[*].key}')'; curl to the ClusterIP: $(cpcurl)" | tee -a "$WORK/s10.txt"
grep -qE "$WK=NotReady" "$WORK/s10.txt" && grep -q 'NodeStatusUnknown: Kubelet stopped posting node status' "$WORK/s10.txt" && grep -q 'node.kubernetes.io/unreachable:NoExecute' "$WORK/s10.txt" \
  && grep -qE 'on the node: inactive; containers still running there: 2 echo' "$WORK/s10.txt" && grep -qE "fixed: kubelet started; node Ready after [0-9]+ s, taints ''; curl to the ClusterIP: 200" "$WORK/s10.txt" \
  && grep -qE "before: web pods on $WK $WK ?; curl from the control-plane node to the ClusterIP: 200" "$WORK/s10.txt" \
  && grep -qE "web-[a-z0-9-]+=1/1/Running" "$WORK/s10.txt" \
  && grep -qE "Ready condition: False False ?; EndpointSlice ready: false false ?\(all false" "$WORK/s10.txt" \
  && grep -qE "^  curl from the control-plane node to the ClusterIP: right after .*; refused from [0-9]+ s after the stop: 000 .*\(exit 7\)" "$WORK/s10.txt" \
  && ok "a stopped kubelet made the node NotReady after $TNR s (NodeStatusUnknown, unreachable taints); its pods still showed 1/1 Running and their containers ran, but their Ready condition went False, they left the EndpointSlice and the Service refused connections; starting the kubelet cleared all of it" || bad "notready"

section "11. Pods held by a finalizer"
pod stuck "  containers: [{name: c, image: $BB, command: [sleep, '3600']}]"
printf 'apiVersion: v1\nkind: Pod\nmetadata: {name: stuck30, namespace: %s}\nspec:\n  containers: [{name: c, image: %s, command: [sleep, "3600"]}]\n' $NS $BB | apply
k wait --for=condition=Ready pod/stuck pod/stuck30 --timeout=60s >/dev/null
k patch pod stuck --type merge -p '{"metadata":{"finalizers":["example.com/cleanup"]}}' >/dev/null
k patch pod stuck30 --type merge -p '{"metadata":{"finalizers":["example.com/cleanup"]}}' >/dev/null
k delete pod stuck stuck30 --wait=false >/dev/null; T0=$(date +%s); sleep 8
line() { echo "STATUS $(status $1), phase $(k get pod $1 -o jsonpath='{.status.phase}'), container $(cstate $1)"; }
{
echo "  grace 1 s, 8 s after delete: $(line stuck); deletionTimestamp $(k get pod stuck -o jsonpath='{.metadata.deletionTimestamp}'); finalizers $(k get pod stuck -o jsonpath='{.metadata.finalizers}')"
echo "  grace 30 s (default), 8 s after delete: $(line stuck30)"
} | tee "$WORK/s11.txt"
failed30() { [ "$(k get pod stuck30 -o jsonpath='{.status.phase}')" = Failed ]; }; need "stuck30 Failed" 60 failed30
echo "  grace 30 s, $(( $(date +%s) - T0 )) s after delete: $(line stuck30); exit $(k get pod stuck30 -o jsonpath='{.status.containerStatuses[0].state.terminated.exitCode}')" | tee -a "$WORK/s11.txt"
k patch pod stuck --type json -p '[{"op":"remove","path":"/metadata/finalizers"}]' >/dev/null; k patch pod stuck30 --type json -p '[{"op":"remove","path":"/metadata/finalizers"}]' >/dev/null; sleep 3
echo "  fixed: finalizers removed; pods $(k get pod stuck stuck30 --no-headers 2>/dev/null | wc -l) left" | tee -a "$WORK/s11.txt"
grep -q 'grace 1 s, 8 s after delete: STATUS Error, phase Failed, container terminated:Error; deletionTimestamp 20' "$WORK/s11.txt" && grep -q 'finalizers \["example.com/cleanup"\]' "$WORK/s11.txt" \
  && grep -q 'grace 30 s (default), 8 s after delete: STATUS Terminating, phase Running, container running' "$WORK/s11.txt" \
  && grep -qE 'grace 30 s, [0-9]+ s after delete: STATUS Error, phase Failed, container terminated:Error; exit 137' "$WORK/s11.txt" \
  && grep -q 'fixed: finalizers removed; pods 0 left' "$WORK/s11.txt" \
  && ok "deleted pods held by a finalizer stayed in the API: Terminating while the container ran out its grace period, then Error with phase Failed; removing the finalizer let the deletion finish" || bad "finalizer"

section "12. A webhook outage"
K apply -f - >/dev/null <<EOF
apiVersion: admissionregistration.k8s.io/v1
kind: ValidatingWebhookConfiguration
metadata: {name: c27-policy}
webhooks:
  - name: policy.example.com
    clientConfig: {service: {name: policy, namespace: $NS, path: /validate}}
    rules: [{apiGroups: [""], apiVersions: [v1], operations: [CREATE, UPDATE], resources: [configmaps]}]
    namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: $NS}}
    failurePolicy: Fail
    sideEffects: None
    admissionReviewVersions: [v1]
    timeoutSeconds: 5
EOF
sleep 2
T0=$(date +%s%N); OUT=$(k create configmap blocked --from-literal=x=1 2>&1); TW=$(( ($(date +%s%N) - T0) / 1000000 ))
{
echo "  kubectl create configmap in $NS: $(echo "$OUT" | cut -c1-260) (after $TW ms, kubectl wall time)"
echo "  the same in default (outside the namespaceSelector): $(K -n default create configmap notblocked --from-literal=x=1 2>&1)"
echo "  kubectl get validatingwebhookconfigurations: $(K get validatingwebhookconfigurations -o jsonpath='{range .items[*]}{.metadata.name}(failurePolicy={.webhooks[0].failurePolicy}) {end}')"
} | tee "$WORK/s12.txt"
K patch validatingwebhookconfiguration c27-policy --type json -p '[{"op":"replace","path":"/webhooks/0/failurePolicy","value":"Ignore"}]' >/dev/null; sleep 2
echo "  with failurePolicy Ignore: $(k create configmap allowed --from-literal=x=1 2>&1)" | tee -a "$WORK/s12.txt"
K delete validatingwebhookconfiguration c27-policy >/dev/null
grep -q 'failed calling webhook "policy.example.com"' "$WORK/s12.txt" && grep -q 'service "policy" not found' "$WORK/s12.txt" \
  && grep -q 'configmap/notblocked created' "$WORK/s12.txt" && grep -q 'with failurePolicy Ignore: configmap/allowed created' "$WORK/s12.txt" \
  && ok "a webhook whose service is missing blocked every matching write with 'failed calling webhook ... not found' under failurePolicy Fail, only inside its namespaceSelector; Ignore let writes through" || bad "webhook"

section "13. A namespace stuck Terminating (an unavailable APIService)"
K create ns doomed >/dev/null; K -n doomed create configmap x --from-literal=a=1 >/dev/null
K apply -f - >/dev/null <<EOF
apiVersion: apiregistration.k8s.io/v1
kind: APIService
metadata: {name: v1beta1.c27.example.com}
spec: {group: c27.example.com, version: v1beta1, service: {name: nothing, namespace: $NS}, groupPriorityMinimum: 1000, versionPriority: 15, insecureSkipTLSVerify: true}
EOF
unavail() { [ "$(K get apiservice v1beta1.c27.example.com -o jsonpath='{.status.conditions[?(@.type=="Available")].status}')" = False ]; }; need "APIService unavailable" 60 unavail
K delete ns doomed --wait=false >/dev/null 2>&1; TD0=$(date +%s)
dfail() { [ "$(K get ns doomed -o jsonpath='{.status.conditions[?(@.type=="NamespaceDeletionDiscoveryFailure")].status}' 2>/dev/null)" = True ]; }; need "NamespaceDeletionDiscoveryFailure" 90 dfail
sleep 10
{
echo "  kubectl get ns doomed: $(K get ns doomed --no-headers 2>/dev/null | awk '{print $2}') $(( $(date +%s) - TD0 )) s after the delete"
echo "  condition: $(K get ns doomed -o jsonpath='{.status.conditions[?(@.type=="NamespaceDeletionDiscoveryFailure")].reason}: {.status.conditions[?(@.type=="NamespaceDeletionDiscoveryFailure")].message}' | cut -c1-300)"
echo "  kubectl get apiservice v1beta1.c27.example.com: Available=$(K get apiservice v1beta1.c27.example.com -o jsonpath='{.status.conditions[?(@.type=="Available")].status} ({.status.conditions[?(@.type=="Available")].reason})')"
echo "  the ConfigMap inside: $(K -n doomed get configmap x --no-headers 2>&1 | awk '{print $1}')"
} | tee "$WORK/s13.txt"
K delete apiservice v1beta1.c27.example.com >/dev/null 2>&1
TD1=$(date +%s); gone() { ! K get ns doomed >/dev/null 2>&1; }; need "namespace doomed gone" 180 gone
echo "  fixed: APIService deleted; $(( $(date +%s) - TD1 )) s later namespace doomed $(K get ns doomed >/dev/null 2>&1 && echo still-there || echo gone)" | tee -a "$WORK/s13.txt"
grep -qE 'kubectl get ns doomed: Terminating [0-9]+ s after the delete' "$WORK/s13.txt" && grep -q 'c27.example.com/v1beta1' "$WORK/s13.txt" && grep -q 'Available=False (ServiceNotFound)' "$WORK/s13.txt" \
  && grep -qE 'fixed: APIService deleted; [0-9]+ s later namespace doomed gone' "$WORK/s13.txt" \
  && ok "an unavailable APIService left a deleted namespace Terminating with NamespaceDeletionDiscoveryFailure naming the group; deleting the APIService let it finish" || bad "namespace"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
