#!/usr/bin/env bash
# C26 lab: disaster recovery for a cluster. On a two-node kind cluster (one control-plane node): build
# some state (a namespace with a Deployment, a ConfigMap, a Secret, a PVC with data on local-path), take
# an etcd snapshot, change and then destroy things, restore the snapshot onto the control plane (static
# pods stopped, etcdutl snapshot restore with --bump-revision, data directory swapped) and measure what
# came back and what did not: objects, the PV's data, pods, resourceVersions, tokens minted after the
# snapshot, and the downtime. Then rebuild instead: a second cluster from the same manifests ("Git"),
# showing what a rebuild loses and that the old cluster's credentials do not work there.
# Needs Docker, kind and kubectl. Deletes both clusters at the end (KEEP_CLUSTER=1 keeps them).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c26; CTX=kind-c26; CP=c26-control-plane; WK=c26-worker; NS=app; BB=busybox:1.37
CLUSTER2=c26b; CTX2=kind-c26b
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
K() { kubectl --context $CTX "$@"; }
k() { kubectl --context $CTX -n $NS "$@"; }
K2() { kubectl --context $CTX2 "$@"; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 1; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
win() { cygpath -w "$1" 2>/dev/null || echo "$1"; }
printf 'apiVersion: v1\nkind: Config\n' > out/empty.kubeconfig
T() { local srv=$1 t=$2; shift 2; kubectl --kubeconfig out/empty.kubeconfig --server "$srv" --insecure-skip-tls-verify --token "$t" "$@"; }
whoami_t() { local o; o=$(T "$1" "$2" auth whoami 2>&1); case "$o" in *Unauthorized*) echo rejected;; *system:serviceaccount*) echo accepted;; *) echo "error: $(echo "$o" | tail -1 | cut -c1-80)";; esac; }
# etcdctl/etcdutl inside the etcd container (it has no shell).
EC() { docker exec $CP sh -c "crictl exec \$(crictl ps -q --name etcd | head -1) $*"; }
ETCDCTL="etcdctl --endpoints=https://127.0.0.1:2379 --cacert=/etc/kubernetes/pki/etcd/ca.crt --cert=/etc/kubernetes/pki/etcd/server.crt --key=/etc/kubernetes/pki/etcd/server.key"
api_ok() { K get --raw /readyz --request-timeout=3s >/dev/null 2>&1; }
api_down() { ! api_ok; }
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || { kind delete cluster --name $CLUSTER >/dev/null 2>&1; kind delete cluster --name $CLUSTER2 >/dev/null 2>&1; }; rm -rf "$WORK"; }

RUN0=$(date +%s)
section "0. Clusters"
for c in $CLUSTER $CLUSTER2; do kind get clusters 2>/dev/null | grep -qx $c && { bad "cluster $c exists from an earlier run; delete it and run again"; exit 1; }; done
trap cleanup EXIT
kind create cluster --config c26-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
SRV=$(kubectl config view -o jsonpath="{.clusters[?(@.name==\"$CTX\")].cluster.server}")
echo "  Kubernetes $(K version -o json | tr -d ' \n' | grep -o '"serverVersion":{[^}]*' | grep -o '"gitVersion":"[^"]*' | cut -d'"' -f4); etcd $(EC etcdutl version | head -1 | awk '{print $3}'); etcd flags: $(docker exec $CP grep -oE -- '--(name|initial-cluster|initial-advertise-peer-urls|data-dir)=[^ ]*' /etc/kubernetes/manifests/etcd.yaml | tr '\n' ' ')" | tee "$WORK/s0.txt"

section "1. State, and the snapshot"
mkdir -p "$WORK/git"
cat > "$WORK/git/app.yaml" <<EOF
apiVersion: v1
kind: Namespace
metadata: {name: $NS}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: settings, namespace: $NS}
data: {mode: "v1"}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: $NS}
spec:
  replicas: 2
  selector: {matchLabels: {app: web}}
  template:
    metadata: {labels: {app: web}}
    spec:
      terminationGracePeriodSeconds: 1
      containers: [{name: c, image: $BB, command: [sleep, "3600"], env: [{name: PASSWORD, valueFrom: {secretKeyRef: {name: db, key: password}}}]}]
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data, namespace: $NS}
spec: {storageClassName: standard, accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: writer, namespace: $NS}
spec:
  replicas: 1
  selector: {matchLabels: {app: writer}}
  template:
    metadata: {labels: {app: writer}}
    spec:
      terminationGracePeriodSeconds: 1
      containers: [{name: c, image: $BB, command: [sleep, "3600"], volumeMounts: [{name: d, mountPath: /data}]}]
      volumes: [{name: d, persistentVolumeClaim: {claimName: data}}]
EOF
K apply -f "$(win "$WORK/git/app.yaml")" >/dev/null
k create secret generic db --from-literal=password=only-in-the-cluster >/dev/null   # not in "Git"
k rollout status deploy/web --timeout=180s >/dev/null; k rollout status deploy/writer --timeout=180s >/dev/null
k create sa tester >/dev/null; SA_UID_BEFORE=$(k get sa tester -o jsonpath='{.metadata.uid}')
k exec deploy/writer -- sh -c 'echo v1-written-before-snapshot > /data/v'
RV_BEFORE=$(k get cm settings -o jsonpath='{.metadata.resourceVersion}')
k get pods -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort > "$WORK/uids.txt"
T0=$(date +%s%N)
EC $ETCDCTL snapshot save /var/lib/etcd/c26-snapshot.db > "$WORK/save.txt" 2>&1
TSNAP=$(( ($(date +%s%N) - T0) / 1000000 ))
docker exec $CP tar -czf /root/pki-backup.tgz -C /etc/kubernetes pki
SNAPREV=$(EC etcdutl snapshot status /var/lib/etcd/c26-snapshot.db -w json | grep -o '"revision":[0-9]*' | cut -d: -f2)
{
echo "  before the snapshot: namespace $NS with Deployments web (2) and writer, ConfigMap settings mode=$(k get cm settings -o jsonpath='{.data.mode}') (resourceVersion $RV_BEFORE), Secret db, PVC data with '$(k exec deploy/writer -- cat /data/v)'"
echo "  etcdctl snapshot save: '$(grep -o 'Snapshot saved at .*' "$WORK/save.txt")' in $TSNAP ms; etcdutl snapshot status: $(EC etcdutl snapshot status /var/lib/etcd/c26-snapshot.db -w json | tr -d '"{}' | tr ',' ' ')"
echo "  what the snapshot is: one file of $(docker exec $CP stat -c %s /var/lib/etcd/c26-snapshot.db) bytes; the control plane's certificates and keys (/etc/kubernetes/pki, $(docker exec $CP sh -c 'find /etc/kubernetes/pki -type f | wc -l') files) were saved separately"
} | tee "$WORK/s1.txt"
grep -q 'Snapshot saved at /var/lib/etcd/c26-snapshot.db' "$WORK/s1.txt" && grep -qE 'revision:[0-9]+ totalKey:[0-9]+' "$WORK/s1.txt" && grep -q "PVC data with 'v1-written-before-snapshot'" "$WORK/s1.txt" \
  && ok "the cluster's state was saved with one etcdctl call into a single file; the PKI needed a separate copy" \
  || bad "snapshot"

section "2. After the snapshot: changes, then the disaster"
k scale deploy web --replicas=4 >/dev/null
k patch cm settings -p '{"data":{"mode":"v2-after-snapshot"}}' >/dev/null
K create ns after-snapshot >/dev/null; K -n after-snapshot create configmap note --from-literal=x=1 >/dev/null
k create secret generic anchor --from-literal=x=1 >/dev/null
TOK_UNBOUND=$(k create token tester --duration 2h); TOK_BOUND=$(k create token tester --duration 2h --bound-object-kind Secret --bound-object-name anchor)
k exec deploy/writer -- sh -c 'echo v2-written-after-snapshot > /data/v'
PV=$(k get pvc data -o jsonpath='{.spec.volumeName}')
echo "  after the snapshot: web scaled to 4, settings mode=$(k get cm settings -o jsonpath='{.data.mode}'), new namespace after-snapshot (ConfigMap note), Secret anchor, two tokens for ServiceAccount tester (one bound to anchor), PVC data now '$(k exec deploy/writer -- cat /data/v)'" | tee "$WORK/s2.txt"
T0=$(date +%s); K delete ns $NS --wait=true --timeout=180s >/dev/null
echo "  disaster: namespace $NS deleted in $(( $(date +%s) - T0 )) s; PV $PV $(K get pv $PV >/dev/null 2>&1 && echo still exists || echo gone); its directory on $WK: $(docker exec $WK sh -c "ls -d /var/local-path-provisioner/${PV}_${NS}_data 2>&1" | sed 's/.*No such file.*/deleted/')" | tee -a "$WORK/s2.txt"
RV_MAX=$(K -n default create configmap last-write-before-restore --from-literal=x=1 -o jsonpath='{.metadata.resourceVersion}')
echo "  last write before the restore: resourceVersion $RV_MAX"  | tee -a "$WORK/s2.txt"
echo "  tokens before the restore (ServiceAccount tester went with its namespace): unbound $(whoami_t "$SRV" "$TOK_UNBOUND"), bound to anchor $(whoami_t "$SRV" "$TOK_BOUND")" | tee -a "$WORK/s2.txt"

section "3. Restore the snapshot onto the control plane"
NAME=$(docker exec $CP grep -oE -- '--name=[^ ]*' /etc/kubernetes/manifests/etcd.yaml | cut -d= -f2)
PEER=$(docker exec $CP grep -oE -- '--initial-advertise-peer-urls=[^ ]*' /etc/kubernetes/manifests/etcd.yaml | cut -d= -f2)
T0=$(date +%s)
# Poll the API server once a second from the host throughout the restore step.
( while [ ! -f "$WORK/stop-poll" ]; do t=$(date +%s); api_ok && echo "$t ok" || echo "$t fail"; sleep 1; done > "$WORK/readyz.log" ) & POLLER=$!
# Write the restored data directory while etcd still runs (into its hostPath), then stop the static pods.
EC etcdutl snapshot restore /var/lib/etcd/c26-snapshot.db --data-dir /var/lib/etcd/restored --name $NAME --initial-cluster $NAME=$PEER --initial-advertise-peer-urls $PEER --bump-revision 1000000000 --mark-compacted > "$WORK/restore.txt" 2>&1 || { bad "etcdutl restore failed: $(tail -2 "$WORK/restore.txt")"; touch "$WORK/stop-poll"; exit 1; }
docker exec $CP sh -c 'mkdir -p /etc/kubernetes/manifests-off; mv /etc/kubernetes/manifests/kube-apiserver.yaml /etc/kubernetes/manifests/etcd.yaml /etc/kubernetes/manifests/kube-controller-manager.yaml /etc/kubernetes/manifests/kube-scheduler.yaml /etc/kubernetes/manifests-off/'
stopped() { [ -z "$(docker exec $CP crictl ps -q --name 'etcd|kube-apiserver|kube-controller-manager|kube-scheduler')" ]; }; wait_for 120 stopped || bad "static pods did not stop"
TSTOP=$(( $(date +%s) - T0 ))
docker exec $CP sh -c 'mv /var/lib/etcd/member /var/lib/etcd/member.before-restore && mv /var/lib/etcd/restored/member /var/lib/etcd/member && mv /etc/kubernetes/manifests-off/*.yaml /etc/kubernetes/manifests/'
wait_for 240 api_ok || bad "API server did not come back"; TUP=$(( $(date +%s) - T0 ))
sleep 5; wait_for 120 api_ok; touch "$WORK/stop-poll"; wait $POLLER 2>/dev/null
FIRSTF=$(awk -v s=$T0 '$2=="fail" {print $1-s; exit}' "$WORK/readyz.log"); LASTF=$(awk -v s=$T0 '$2=="fail" {l=$1-s} END {print l}' "$WORK/readyz.log")
{
echo "  etcdutl snapshot restore (--bump-revision 1000000000 --mark-compacted): $(grep -oiE 'restored snapshot|finished restoring|added member' "$WORK/restore.txt" | head -2 | tr '\n' ' ')"
echo "  control-plane static pods stopped $TSTOP s after the start; API server answering again $TUP s after the start; /readyz from the host failed from ${FIRSTF:-?} s to ${LASTF:-?} s after the start ($(grep -c fail "$WORK/readyz.log") failed polls)"
} | tee "$WORK/s3.txt"
k rollout status deploy/web --timeout=180s >/dev/null 2>&1; k rollout status deploy/writer --timeout=180s >/dev/null 2>&1
wr() { k exec deploy/writer -- true >/dev/null 2>&1; }; wait_for 120 wr || bad "writer pod not reachable after the restore"
{
echo "  namespace $NS: $(K get ns $NS -o jsonpath='{.status.phase}' 2>&1); Deployment web replicas $(k get deploy web -o jsonpath='{.spec.replicas}') ($(k get deploy web -o jsonpath='{.status.readyReplicas}') ready); ConfigMap settings mode=$(k get cm settings -o jsonpath='{.data.mode}'); Secret db $(k get secret db -o jsonpath='{.data.password}' | base64 -d)"
echo "  objects created after the snapshot: namespace after-snapshot $(K get ns after-snapshot >/dev/null 2>&1 && echo present || echo absent), Secret anchor $(k get secret anchor >/dev/null 2>&1 && echo present || echo absent)"
echo "  PVC data: $(k get pvc data -o jsonpath='{.status.phase}') to $(k get pvc data -o jsonpath='{.spec.volumeName}'); file in the volume: '$(k exec deploy/writer -- cat /data/v 2>&1)'"
echo "  pods: $(k get pods -o jsonpath='{range .items[*]}{.metadata.labels.app}:{.status.phase}/{.status.containerStatuses[0].restartCount}restarts {end}'); pod UIDs identical to before the snapshot: $( [ "$(k get pods -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort)" = "$(cat "$WORK/uids.txt")" ] && echo yes || echo no)"
WPOD=$(k get pods -l app=writer -o jsonpath='{.items[0].metadata.name}')
echo "  containers of $WPOD on $WK (crictl ps -a): $(docker exec $WK crictl ps -a --name c -o json 2>/dev/null | tr -d ' \n' | grep -o '"io.kubernetes.pod.name":"'$WPOD'"' | wc -l) ($(docker exec $WK crictl ps -a 2>/dev/null | grep -c " $WPOD" ) rows: $(docker exec $WK crictl ps -a 2>/dev/null | grep " $WPOD" | awk '{print $(NF-5)}' | tr '\n' ' '))"
echo "  the restored PV: hostPath type $(K get pv $PV -o jsonpath='{.spec.hostPath.type}'); its directory on $WK: $(docker exec $WK sh -c "ls -la /var/local-path-provisioner/${PV}_${NS}_data 2>&1 | grep -c ." ) lines in ls -la ($(docker exec $WK sh -c "ls -A /var/local-path-provisioner/${PV}_${NS}_data 2>&1 | wc -l") entries)"
echo "  ServiceAccount tester: UID before the snapshot $SA_UID_BEFORE, after the restore $(k get sa tester -o jsonpath='{.metadata.uid}')"
echo "  snapshot revision $SNAPREV; after the restore, writes start above $SNAPREV + 1000000000"
echo "  resourceVersion: settings $RV_BEFORE before the snapshot, $RV_MAX was the last write before the restore; a write after the restore got $(k patch cm settings -p '{"data":{"probe":"after-restore"}}' -o jsonpath='{.metadata.resourceVersion}')"
echo "  tokens minted after the snapshot: unbound $(whoami_t "$SRV" "$TOK_UNBOUND"), bound to Secret anchor (which the snapshot does not contain) $(whoami_t "$SRV" "$TOK_BOUND")"
} | tee -a "$WORK/s3.txt"
RVAFTER=$(grep -o 'a write after the restore got [0-9]*' "$WORK/s3.txt" | awk '{print $NF}')
grep -q "namespace $NS: Active; Deployment web replicas 2 (2 ready); ConfigMap settings mode=v1; Secret db only-in-the-cluster" "$WORK/s3.txt" \
  && grep -q 'namespace after-snapshot absent, Secret anchor absent' "$WORK/s3.txt" \
  && grep -qE "PVC data: Bound to $PV; file in the volume: '.*(No such file|can't open)" "$WORK/s3.txt" \
  && [ "${RVAFTER:-0}" -gt "$RV_MAX" ] && [ "${RVAFTER:-0}" -gt 1000000000 ] \
  && grep -q 'pod UIDs identical to before the snapshot: yes' "$WORK/s3.txt" && grep -q "ServiceAccount tester: UID before the snapshot $SA_UID_BEFORE, after the restore $SA_UID_BEFORE" "$WORK/s3.txt" \
  && grep -q 'hostPath type DirectoryOrCreate; .*(0 entries)' "$WORK/s3.txt" \
  && grep -q 'unbound accepted, bound to Secret anchor (which the snapshot does not contain) rejected' "$WORK/s3.txt" && grep -q 'tokens before the restore (ServiceAccount tester went with its namespace): unbound rejected' "$WORK/s2.txt" \
  && ok "the restore brought back the cluster as it was at the snapshot (the deleted namespace, 2 replicas, mode v1, the Secret) and dropped everything after it; the PV's data did not come back; the bumped revision kept resourceVersions moving forward; an unbound token, rejected once its ServiceAccount was deleted, worked again after the restore brought the ServiceAccount back" \
  || bad "restore"

section "4. Rebuild instead: a new cluster from the manifests in Git"
sed 's/name: c26$/name: c26b/' c26-kind.yaml > "$WORK/c26b-kind.yaml"
T0=$(date +%s)
kind create cluster --config "$(win "$WORK/c26b-kind.yaml")" --wait 180s >/dev/null 2>&1 || bad "second cluster"
K2 apply -f "$(win "$WORK/git/app.yaml")" > /dev/null
k2() { K2 -n $NS "$@"; }
k2 rollout status deploy/writer --timeout=180s >/dev/null 2>&1; TREB=$(( $(date +%s) - T0 )); sleep 10
SRV2=$(kubectl config view -o jsonpath="{.clusters[?(@.name==\"$CTX2\")].cluster.server}")
{
echo "  new cluster created, manifests applied and writer ready in $TREB s (image pulls included); writer $(k2 get deploy writer -o jsonpath='{.status.readyReplicas}') ready, PVC file: '$(k2 exec deploy/writer -- cat /data/v 2>&1)'"
echo "  web pods without the Secret that was never in Git: $(k2 get pods -l app=web -o jsonpath='{range .items[*]}{.status.containerStatuses[0].state.waiting.reason} {end}')"
kubectl config view --raw -o jsonpath="{.users[?(@.name==\"$CTX\")].user.client-certificate-data}" | base64 -d > "$WORK/old-admin.crt"
kubectl config view --raw -o jsonpath="{.users[?(@.name==\"$CTX\")].user.client-key-data}" | base64 -d > "$WORK/old-admin.key"
echo "  the old cluster's ServiceAccount token against the new cluster: $(whoami_t "$SRV2" "$TOK_UNBOUND"); the old cluster's admin client certificate: $(kubectl --kubeconfig out/empty.kubeconfig --server "$SRV2" --insecure-skip-tls-verify --client-certificate="$(win "$WORK/old-admin.crt")" --client-key="$(win "$WORK/old-admin.key")" get ns 2>&1 | tail -1 | cut -c1-120)"
echo "  CA certificates of the two clusters are the same: $( [ "$(docker exec $CP sha256sum /etc/kubernetes/pki/ca.crt | cut -c1-16)" = "$(docker exec c26b-control-plane sha256sum /etc/kubernetes/pki/ca.crt | cut -c1-16)" ] && echo yes || echo no)"
} | tee "$WORK/s4.txt"
grep -qE "writer ready in [0-9]+ s .*writer 1 ready, PVC file: '.*(No such file|can't open)" "$WORK/s4.txt" && grep -q 'web pods without the Secret that was never in Git: CreateContainerConfigError CreateContainerConfigError' "$WORK/s4.txt" \
  && grep -q "old cluster's ServiceAccount token against the new cluster: rejected; the old cluster's admin client certificate: error: You must be logged in to the server (Unauthorized)" "$WORK/s4.txt" && grep -q 'are the same: no' "$WORK/s4.txt" \
  && ok "a rebuild from Git recreated the manifests' objects with fresh, empty volumes, could not start pods needing a Secret that was not in Git, and did not accept the old cluster's tokens (new CA and signing keys)" \
  || bad "rebuild"

echo; echo "  whole run: $(( $(date +%s) - RUN0 )) s"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
