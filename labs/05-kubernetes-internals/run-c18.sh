#!/usr/bin/env bash
# C18 lab: storage. On a three-node kind cluster (two workers in zones zone-a and zone-b): kind's
# local-path provisioner (WaitForFirstConsumer, node-pinned volumes, reclaim Delete and Retain), and the
# CSI hostpath driver (kubernetes-csi/csi-driver-host-path v1.19.0) with the snapshot controller and CRDs
# (kubernetes-csi/external-snapshotter v8.7.0): provisioning, attach and mount, ReadWriteOncePod,
# online expansion, snapshots, restore and clone; what fails while the CSI driver is down; and a
# StatefulSet whose node goes away.
# Needs Docker, kind, kubectl, git and curl. The driver's manifests are cloned into out/ at their release
# tags and applied with kubectl (the repository's deploy script is not run). Deletes the cluster at the
# end (KEEP_CLUSTER=1 keeps it).
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"; mkdir -p out
export MSYS_NO_PATHCONV=1
CLUSTER=c18; CTX=kind-c18; NS=s; BB=busybox:1.37
HOSTPATH_TAG=v1.19.0; SNAPSHOTTER_TAG=v8.7.0
pass=0; fail=0
ok()  { echo "  PASS: $*"; pass=$((pass+1)); }
bad() { echo "  FAIL: $*"; fail=$((fail+1)); }
section() { printf '\n========== %s ==========\n' "$*"; }
WORK="$(mktemp -d)"
cleanup() { [ "${KEEP_CLUSTER:-0}" = 1 ] || kind delete cluster --name $CLUSTER >/dev/null 2>&1; rm -rf "$WORK"; }
trap cleanup EXIT
K() { kubectl --context $CTX "$@"; }
k() { kubectl --context $CTX -n $NS "$@"; }
wait_for() { local t=$1 s; shift; s=$(date +%s); until "$@"; do sleep 1; [ $(( $(date +%s) - s )) -ge "$t" ] && return 1; done; return 0; }
ev() { k get events --field-selector involvedObject.name=$1 --sort-by=.lastTimestamp -o custom-columns=R:.reason,M:.message --no-headers 2>/dev/null; }
phase() { k get "$1" "$2" -o jsonpath='{.status.phase}' 2>/dev/null; }
is_phase() { [ "$(phase "$1" "$2")" = "$3" ]; }
# pod NAME NODE|- CLAIM [command]: a busybox pod mounting CLAIM at /data, optionally pinned to NODE.
pod() {
  local sel=""; [ "$2" != - ] && sel="nodeSelector: {kubernetes.io/hostname: $2}"
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Pod
metadata: {name: $1}
spec:
  $sel
  terminationGracePeriodSeconds: 1
  containers: [{name: c, image: $BB, command: [sh, -c, "${4:-echo hello-from-$1 >> /data/log; sleep 3600}"], volumeMounts: [{name: v, mountPath: /data}]}]
  volumes: [{name: v, persistentVolumeClaim: {claimName: $3}}]
EOF
}
# pvc NAME CLASS MODE [SIZE] [extra spec lines]
pvc() {
  k apply -f - >/dev/null <<EOF
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: $1}
spec:
  storageClassName: $2
  accessModes: [$3]
  resources: {requests: {storage: ${4:-1Gi}}}
${5:-}
EOF
}
ready() { k wait --for=condition=Ready pod/$1 --timeout=${2:-120}s >/dev/null 2>&1; }
pending_msg() { k get pod $1 -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}'; }

section "0. Cluster, provisioners and the CSI driver"
kind get clusters 2>/dev/null | grep -qx $CLUSTER || kind create cluster --config c18-kind.yaml --wait 180s >/dev/null 2>&1 || { bad "kind cluster"; exit 1; }
[ -d out/snapshotter-$SNAPSHOTTER_TAG ] || git clone -q --depth 1 --branch $SNAPSHOTTER_TAG https://github.com/kubernetes-csi/external-snapshotter out/snapshotter-$SNAPSHOTTER_TAG 2>/dev/null
[ -d out/hostpath-$HOSTPATH_TAG ] || git clone -q --depth 1 --branch $HOSTPATH_TAG https://github.com/kubernetes-csi/csi-driver-host-path out/hostpath-$HOSTPATH_TAG 2>/dev/null
K apply -k out/snapshotter-$SNAPSHOTTER_TAG/client/config/crd >/dev/null && K apply -k out/snapshotter-$SNAPSHOTTER_TAG/deploy/kubernetes/snapshot-controller >/dev/null || bad "snapshot CRDs and controller"
# deploy/kubernetes-latest is a symlink; on a checkout without symlink support it is a file holding the target.
D=out/hostpath-$HOSTPATH_TAG/deploy/kubernetes-latest; while [ -f "$D" ]; do D=out/hostpath-$HOSTPATH_TAG/deploy/$(cat "$D"); done; H=$D/hostpath
tag() { grep -o "image: .*/$1:v[0-9.]*" $H/csi-hostpath-plugin.yaml | sed 's/.*://'; }
mkdir -p out/rbac
for x in "external-provisioner csi-provisioner deploy/kubernetes/rbac.yaml" "external-attacher csi-attacher deploy/kubernetes/rbac.yaml" \
         "external-resizer csi-resizer deploy/kubernetes/rbac.yaml" "external-snapshotter csi-snapshotter deploy/kubernetes/csi-snapshotter/rbac-csi-snapshotter.yaml"; do
  set -- $x; f=out/rbac/$2-$(tag $2).yaml
  [ -s $f ] || curl -sfL -o $f https://raw.githubusercontent.com/kubernetes-csi/$1/$(tag $2)/$3 || bad "RBAC for $2"
  K apply -f $f >/dev/null || bad "apply $f"
done
K apply -f $H/csi-hostpath-driverinfo.yaml -f $H/csi-hostpath-plugin.yaml -f $H/csi-hostpath-snapshotclass.yaml -f out/hostpath-$HOSTPATH_TAG/examples/csi-storageclass.yaml >/dev/null 2>&1 || bad "hostpath driver"
K rollout status sts/csi-hostpathplugin --timeout=300s >/dev/null || bad "hostpath plugin not ready"
# The hostpath driver keeps its volumes on the node it runs on; pin it, or a restart can move it away from them.
K patch sts csi-hostpathplugin --type merge -p '{"spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/hostname":"c18-worker2"}}}}}' >/dev/null
K rollout status sts/csi-hostpathplugin --timeout=300s >/dev/null || bad "hostpath plugin not ready after pinning"
K -n kube-system rollout status deploy/snapshot-controller --timeout=180s >/dev/null || bad "snapshot controller not ready"
K delete ns $NS --wait=true --timeout=180s >/dev/null 2>&1; K create ns $NS >/dev/null
# Kept-cluster reruns: Retained PVs from an earlier run stay Released; remove them.
for v in $(K get pv -o jsonpath='{range .items[?(@.spec.storageClassName=="local-retain")]}{.metadata.name} {end}'); do K delete pv $v --wait=false >/dev/null; done
{
echo "  Kubernetes $(K version -o json | tr -d ' \n' | grep -o '"serverVersion":{[^}]*' | grep -o '"gitVersion":"[^"]*' | sed 's/.*"//'); local-path provisioner $(K -n local-path-storage get deploy local-path-provisioner -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://')"
K get sc -o custom-columns=NAME:.metadata.name,PROVISIONER:.provisioner,RECLAIM:.reclaimPolicy,BINDING:.volumeBindingMode,EXPAND:.allowVolumeExpansion,DEFAULT:.metadata.annotations.storageclass\\.kubernetes\\.io/is-default-class | sed 's/^/    /'
echo "  CSIDriver hostpath.csi.k8s.io: attachRequired $(K get csidriver hostpath.csi.k8s.io -o jsonpath='{.spec.attachRequired}'), storageCapacity $(K get csidriver hostpath.csi.k8s.io -o jsonpath='{.spec.storageCapacity}'), podInfoOnMount $(K get csidriver hostpath.csi.k8s.io -o jsonpath='{.spec.podInfoOnMount}'), modes $(K get csidriver hostpath.csi.k8s.io -o jsonpath='{.spec.volumeLifecycleModes}'), fsGroupPolicy $(K get csidriver hostpath.csi.k8s.io -o jsonpath='{.spec.fsGroupPolicy}')"
echo "  plugin pod $(K get pod csi-hostpathplugin-0 -o jsonpath='{.spec.nodeName}: {range .spec.containers[*]}{.name}={.image} {end}' | sed 's#registry.k8s.io/sig-storage/##g')"
echo "  CSINode drivers: $(K get csinode -o jsonpath='{range .items[*]}{.metadata.name}={.spec.drivers[*].name}({.spec.drivers[*].topologyKeys}) {end}')"
echo "  snapshot controller $(K -n kube-system get deploy snapshot-controller -o jsonpath='{.spec.template.spec.containers[0].image}' | sed 's/.*://'); VolumeSnapshotClass csi-hostpath-snapclass deletionPolicy $(K get volumesnapshotclass csi-hostpath-snapclass -o jsonpath='{.deletionPolicy}')"
} | tee "$WORK/s0.txt"
DRIVER_NODE=$(K get pod csi-hostpathplugin-0 -o jsonpath='{.spec.nodeName}')
OTHER=$(K get nodes -l '!node-role.kubernetes.io/control-plane' -o jsonpath='{.items[*].metadata.name}' | tr ' ' '\n' | grep -vx "${DRIVER_NODE:-none}")
[ -n "$DRIVER_NODE" ] && [ "$(echo $OTHER | wc -w)" = 1 ] || { bad "could not tell the driver's node ('$DRIVER_NODE') from the other worker ('$OTHER')"; exit 1; }
grep -q 'standard .*rancher.io/local-path .*Delete .*WaitForFirstConsumer .*true$' "$WORK/s0.txt" && grep -q 'csi-hostpath-sc .*hostpath.csi.k8s.io .*Immediate .*true ' "$WORK/s0.txt" \
  && grep -q 'attachRequired true' "$WORK/s0.txt" && grep -q "$DRIVER_NODE=hostpath.csi.k8s.io" "$WORK/s0.txt" \
  && ok "two provisioners: local-path (default, WaitForFirstConsumer, no expansion) and the CSI hostpath driver (Immediate, expansion, attach required) registered only on $DRIVER_NODE" \
  || bad "setup"

section "1. Binding and node affinity (local-path)"
pvc lp standard ReadWriteOnce; sleep 3
echo "  claim lp before any pod: $(phase pvc lp); $(ev lp | head -1 | tr -s ' ')" | tee "$WORK/s1.txt"
pod a1 $OTHER lp; ready a1 || bad "a1 not ready"
PV=$(k get pvc lp -o jsonpath='{.spec.volumeName}')
{
echo "  after pod a1 on $OTHER: lp $(phase pvc lp), annotation volume.kubernetes.io/selected-node=$(k get pvc lp -o jsonpath='{.metadata.annotations.volume\.kubernetes\.io/selected-node}'), events: $(ev lp | awk '{print $1}' | tr '\n' ' ')"
echo "  PV $PV: nodeAffinity $(K get pv $PV -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].key}={.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}'), hostPath $(K get pv $PV -o jsonpath='{.spec.hostPath.path}') ($(K get pv $PV -o jsonpath='{.spec.hostPath.type}')), on the node: $(docker exec $OTHER cat /var/local-path-provisioner/${PV}_${NS}_lp/log)"
} | tee -a "$WORK/s1.txt"
pod a2 $DRIVER_NODE lp; sleep 5
echo "  pod a2 using lp, pinned to $DRIVER_NODE: $(phase pod a2): $(pending_msg a2)" | tee -a "$WORK/s1.txt"
pod a3 $OTHER lp; ready a3 || bad "a3 not ready"
echo "  pod a3 using lp on the same node as a1 (ReadWriteOnce): $(phase pod a3); /data/log: $(k exec a3 -- cat /data/log | tr '\n' ' ')" | tee -a "$WORK/s1.txt"
grep -q 'before any pod: Pending; WaitForFirstConsumer waiting for first consumer to be created before binding' "$WORK/s1.txt" \
  && grep -q "after pod a1 on $OTHER: lp Bound, annotation volume.kubernetes.io/selected-node=$OTHER, events: .*ExternalProvisioning .*ProvisioningSucceeded" "$WORK/s1.txt" \
  && grep -q "nodeAffinity kubernetes.io/hostname=$OTHER, hostPath /var/local-path-provisioner/" "$WORK/s1.txt" \
  && grep -q "pinned to $DRIVER_NODE: Pending: .*didn't match PersistentVolume's node affinity" "$WORK/s1.txt" \
  && grep -q 'same node as a1 (ReadWriteOnce): Running; /data/log: hello-from-a1 hello-from-a3' "$WORK/s1.txt" \
  && ok "WaitForFirstConsumer held the claim Pending until a pod existed, then the volume was made on that pod's node and pinned there by nodeAffinity; a pod on another node could not schedule; ReadWriteOnce let two pods on one node share it" \
  || bad "binding"

section "2. Access modes, sizes and resizing"
pvc rwx standard ReadWriteMany; pod x1 $OTHER rwx
rwx_failed() { ev rwx | grep -q ProvisioningFailed; }; wait_for 60 rwx_failed || bad "no ProvisioningFailed for rwx"
pvc small standard ReadWriteOnce 10Mi; pod w1 $OTHER small "dd if=/dev/zero of=/data/big bs=1M count=50 2>&1 | tail -1; sleep 3600"; ready w1 || bad "w1 not ready"; sleep 2
pvc rwop csi-hostpath-sc ReadWriteOncePod; pod r1 $DRIVER_NODE rwop; ready r1 || bad "r1 not ready"; pod r2 $DRIVER_NODE rwop; sleep 5
{
echo "  ReadWriteMany on local-path: claim $(phase pvc rwx); $(ev rwx | grep ProvisioningFailed | tail -1 | tr -s ' ')"
echo "  10Mi local-path claim, 50 MiB written: $(k logs w1); du $(k exec w1 -- du -sm /data | awk '{print $1}') MiB"
echo "  ReadWriteOncePod (CSI): r1 $(phase pod r1); r2 on the same node $(phase pod r2): $(pending_msg r2)"
echo "  resize of lp (standard, allowVolumeExpansion false): $(k patch pvc lp -p '{"spec":{"resources":{"requests":{"storage":"2Gi"}}}}' 2>&1 | tail -1)"
} | tee "$WORK/s2.txt"
grep -q 'ReadWriteMany on local-path: claim Pending; ProvisioningFailed .*only supports ReadWriteOnce and ReadWriteOncePod' "$WORK/s2.txt" \
  && grep -qE '50 MiB written: 52428800 bytes .*du 5[0-9] MiB' "$WORK/s2.txt" \
  && grep -q 'r1 Running; r2 on the same node Pending: .*PersistentVolumeClaim with ReadWriteOncePod access mode already in-use' "$WORK/s2.txt" \
  && grep -q 'resize of lp .*forbidden: only dynamically provisioned pvc can be resized and the storageclass that provisions the pvc must support resize' "$WORK/s2.txt" \
  && ok "local-path refused ReadWriteMany at provisioning and did not enforce size (50 MiB in a 10Mi claim); ReadWriteOncePod kept a second pod on the same node Pending; resizing needs allowVolumeExpansion" \
  || bad "access modes and sizes"

section "3. The CSI path: provision, attach, mount, expand"
pvc c1 csi-hostpath-sc ReadWriteOnce; bound() { is_phase pvc c1 Bound; }; wait_for 60 bound || bad "c1 not bound"
CPV=$(k get pvc c1 -o jsonpath='{.spec.volumeName}')
va() { K get volumeattachment -o jsonpath="{range .items[?(@.spec.source.persistentVolumeName==\"$1\")]}{.spec.attacher} node={.spec.nodeName} attached={.status.attached}{end}"; }
{
echo "  c1 (Immediate) with no pod: $(phase pvc c1); PV $CPV csi driver $(K get pv $CPV -o jsonpath='{.spec.csi.driver}'), volumeHandle $(K get pv $CPV -o jsonpath='{.spec.csi.volumeHandle}' | cut -c1-8)..., nodeAffinity $(K get pv $CPV -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].key}={.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}'); VolumeAttachments for it: '$(va $CPV)'"
} | tee "$WORK/s3.txt"
pod b1 $DRIVER_NODE c1; ready b1 || bad "b1 not ready"
{
echo "  with pod b1: VolumeAttachment $(va $CPV)"
echo "  mount in the pod: $(k exec b1 -- sh -c 'grep " /data " /proc/mounts' | awk '{print $2, $3}'); on the node: $(docker exec $DRIVER_NODE grep $CPV /proc/mounts | awk '{print $2}' | sed 's#/var/lib/kubelet/pods/[^/]*/#/var/lib/kubelet/pods/POD/#')"
} | tee -a "$WORK/s3.txt"
k patch pvc c1 -p '{"spec":{"resources":{"requests":{"storage":"2Gi"}}}}' >/dev/null; T0=$(date +%s)
pv2() { [ "$(K get pv $CPV -o jsonpath='{.spec.capacity.storage}')" = 2Gi ]; }; wait_for 60 pv2 || bad "PV not resized within 60 s"; T1=$(( $(date +%s) - T0 ))
FSP=$(k get pvc c1 -o jsonpath='{.status.conditions[?(@.type=="FileSystemResizePending")].message}')
cap2() { [ "$(k get pvc c1 -o jsonpath='{.status.capacity.storage}')" = 2Gi ]; }; wait_for 180 cap2 || bad "c1 capacity not 2Gi"; T2=$(( $(date +%s) - T0 ))
{
echo "  resize 1Gi -> 2Gi with b1 running: PV capacity 2Gi after $T1 s; PVC condition FileSystemResizePending: '$FSP'; PVC capacity 2Gi after $T2 s, pod $(phase pod b1) (restarts $(k get pod b1 -o jsonpath='{.status.containerStatuses[0].restartCount}'))"
echo "  events on c1: $(ev c1 | awk '{print $1}' | tr '\n' ' ')"
echo "  df in the pod: $(k exec b1 -- df -h /data | tail -1 | awk '{print $2}') (the node's filesystem)"
echo "  kubelet volume stats on $DRIVER_NODE for c1: $(K get --raw /api/v1/nodes/$DRIVER_NODE/proxy/metrics | grep -E '^kubelet_volume_stats_(capacity|used)_bytes\{' | grep 'persistentvolumeclaim="c1"' | sed 's/{.*} / /' | tr '\n' ' ')"
echo "  kubelet volume stats on $OTHER for lp (local-path, hostPath PV): $(K get --raw /api/v1/nodes/$OTHER/proxy/metrics | grep -c 'kubelet_volume_stats_capacity_bytes{.*persistentvolumeclaim="lp"') series"
} | tee -a "$WORK/s3.txt"
resize_events() { for e in ExternalExpanding Resizing FileSystemResizeRequired FileSystemResizeSuccessful; do grep -q "events on c1: .*$e" "$WORK/s3.txt" || return 1; done; }
K get volumeattachment >/dev/null 2>&1 && grep -q "c1 (Immediate) with no pod: Bound; PV .*csi driver hostpath.csi.k8s.io, .*nodeAffinity topology.hostpath.csi/node=$DRIVER_NODE; VolumeAttachments for it: ''" "$WORK/s3.txt" \
  && grep -q "with pod b1: VolumeAttachment hostpath.csi.k8s.io node=$DRIVER_NODE attached=true" "$WORK/s3.txt" \
  && grep -q 'on the node: /var/lib/kubelet/pods/POD/volumes/kubernetes.io~csi/pvc-.*/mount' "$WORK/s3.txt" \
  && grep -qE 'PVC capacity 2Gi after [0-9]+ s, pod Running \(restarts 0\)' "$WORK/s3.txt" && grep -q "FileSystemResizePending: 'Waiting for user to (re-)start a pod" "$WORK/s3.txt" \
  && grep -qE 'stats on .* for c1: kubelet_volume_stats_capacity_bytes [0-9.e+]+ kubelet_volume_stats_used_bytes' "$WORK/s3.txt" && grep -q 'for lp (local-path, hostPath PV): 0 series' "$WORK/s3.txt" \
  && resize_events \
  && ok "an Immediate claim was provisioned with no pod and pinned by CSI topology; the pod created a VolumeAttachment and a bind mount from the kubelet's pod directory; an online resize grew the PV in $T1 s and the claim in $T2 s with the pod running" \
  || bad "CSI lifecycle"

section "4. Snapshots, restore and clone"
k exec b1 -- sh -c 'echo before-snapshot >> /data/log'
k apply -f - >/dev/null <<'EOF'
apiVersion: snapshot.storage.k8s.io/v1
kind: VolumeSnapshot
metadata: {name: snap1}
spec: {volumeSnapshotClassName: csi-hostpath-snapclass, source: {persistentVolumeClaimName: c1}}
EOF
snap_ready() { [ "$(k get volumesnapshot snap1 -o jsonpath='{.status.readyToUse}')" = true ]; }; T0=$(date +%s); wait_for 120 snap_ready || bad "snapshot not ready"; TS=$(( $(date +%s) - T0 ))
k exec b1 -- sh -c 'echo after-snapshot >> /data/log'
pvc restored csi-hostpath-sc ReadWriteOnce 2Gi "  dataSource: {name: snap1, kind: VolumeSnapshot, apiGroup: snapshot.storage.k8s.io}"
pvc clone csi-hostpath-sc ReadWriteOnce 2Gi "  dataSource: {name: c1, kind: PersistentVolumeClaim}"
pvc toosmall csi-hostpath-sc ReadWriteOnce 1Gi "  dataSource: {name: snap1, kind: VolumeSnapshot, apiGroup: snapshot.storage.k8s.io}"
pod read-restored $DRIVER_NODE restored "sleep 3600"; pod read-clone $DRIVER_NODE clone "sleep 3600"; ready read-restored; ready read-clone; sleep 5
SC=$(k get volumesnapshot snap1 -o jsonpath='{.status.boundVolumeSnapshotContentName}')
{
echo "  snap1 readyToUse within $TS s of creation (1 s polling); restoreSize $(k get volumesnapshot snap1 -o jsonpath='{.status.restoreSize}'); content $SC: driver $(K get volumesnapshotcontent $SC -o jsonpath='{.spec.driver}'), deletionPolicy $(K get volumesnapshotcontent $SC -o jsonpath='{.spec.deletionPolicy}'), snapshotHandle $(K get volumesnapshotcontent $SC -o jsonpath='{.status.snapshotHandle}' | cut -c1-8)..."
echo "  restored from snap1: $(k exec read-restored -- cat /data/log | tr '\n' ' ')"
echo "  cloned from c1 later: $(k exec read-clone -- cat /data/log | tr '\n' ' ')"
echo "  restore into a 1Gi claim from a 2Gi snapshot: $(phase pvc toosmall); $(ev toosmall | grep -i fail | tail -1 | tr -s ' ' | cut -c1-200)"
} | tee "$WORK/s4.txt"
grep -qE 'snap1 readyToUse within [0-9]+ s of creation \(1 s polling\); restoreSize 2Gi; content snapcontent-.*driver hostpath.csi.k8s.io, deletionPolicy Delete' "$WORK/s4.txt" \
  && grep -q 'restored from snap1: hello-from-b1 before-snapshot $' "$WORK/s4.txt" \
  && grep -q 'cloned from c1 later: hello-from-b1 before-snapshot after-snapshot $' "$WORK/s4.txt" \
  && grep -q 'restore into a 1Gi claim from a 2Gi snapshot: Pending; ProvisioningFailed .*less than the size' "$WORK/s4.txt" \
  && ok "a VolumeSnapshot became readyToUse with a bound VolumeSnapshotContent; a claim restored from it held the data as of the snapshot, and a clone of the live claim held the later write too" \
  || bad "snapshots"

section "5. Reclaim policies"
k delete pod a1 a2 a3 --wait=true >/dev/null; k delete pvc lp --wait=false >/dev/null; T0=$(date +%s)
pv_gone() { ! K get pv $PV >/dev/null 2>&1; }; wait_for 120 pv_gone || bad "Delete-policy PV not deleted"
echo "  Delete (standard): PV $PV gone $(( $(date +%s) - T0 )) s after the claim; its directory on $OTHER: $(docker exec $OTHER sh -c "ls -d /var/local-path-provisioner/${PV}_${NS}_lp 2>&1" | sed 's/.*No such file.*/removed/')" | tee "$WORK/s5.txt"
K get sc standard -o json | sed -e 's/"name": "standard"/"name": "local-retain"/' -e 's/"reclaimPolicy": "Delete"/"reclaimPolicy": "Retain"/' -e 's/"storageclass.kubernetes.io\/is-default-class": "true"/"storageclass.kubernetes.io\/is-default-class": "false"/' \
  | grep -v '"uid"\|"resourceVersion"\|"creationTimestamp"' | K apply -f - >/dev/null
pvc keep local-retain ReadWriteOnce 10Mi; pod kw $OTHER keep "echo precious > /data/f; sleep 3600"; ready kw || bad "kw not ready"
RPV=$(k get pvc keep -o jsonpath='{.spec.volumeName}'); k delete pod kw --wait=true >/dev/null; k delete pvc keep --wait=true >/dev/null; sleep 3
pvc keep2 local-retain ReadWriteOnce 10Mi "  volumeName: $RPV"; pod kr $OTHER keep2 "cat /data/f; sleep 3600"; sleep 6
{
echo "  Retain (local-retain): after deleting the claim, PV $(K get pv $RPV -o jsonpath='{.status.phase}') with claimRef $(K get pv $RPV -o jsonpath='{.spec.claimRef.name}'); file on the node: $(docker exec $OTHER cat /var/local-path-provisioner/${RPV}_${NS}_keep/f)"
echo "  new claim keep2 naming that PV: $(phase pvc keep2); $(ev keep2 | grep FailedBinding | tail -1 | tr -s ' ')"
} | tee -a "$WORK/s5.txt"
K patch pv $RPV --type json -p '[{"op":"remove","path":"/spec/claimRef"}]' >/dev/null; echo "  PV phase right after removing claimRef: $(K get pv $RPV -o jsonpath='{.status.phase}')" | tee -a "$WORK/s5.txt"; kb() { is_phase pvc keep2 Bound; }; wait_for 60 kb; ready kr 60
echo "  after removing the PV's claimRef: PV $(K get pv $RPV -o jsonpath='{.status.phase}'), keep2 $(phase pvc keep2), pod reads: $(k logs kr)" | tee -a "$WORK/s5.txt"
grep -qE "Delete \(standard\): PV .* gone [0-9]+ s after the claim; its directory on $OTHER: removed" "$WORK/s5.txt" \
  && grep -q 'Retain (local-retain): after deleting the claim, PV Released with claimRef keep; file on the node: precious' "$WORK/s5.txt" \
  && grep -q 'naming that PV: Pending; FailedBinding .*already bound to a different claim' "$WORK/s5.txt" \
  && grep -q "after removing the PV's claimRef: PV Bound, keep2 Bound, pod reads: precious" "$WORK/s5.txt" \
  && ok "Delete removed the PV and its directory; Retain kept both, refused a new claim while the old claimRef stayed, and rebound once an administrator removed it" \
  || bad "reclaim"

section "6. The CSI driver is down"
RPVC=$(k get pvc restored -o jsonpath='{.spec.volumeName}'); k delete pod read-restored --wait=true >/dev/null
# Let the attacher detach the volume first, or its VolumeAttachment stays attached=true while the driver is down.
detached() { [ -z "$(va $RPVC)" ]; }; wait_for 120 detached || bad "restored volume still attached"
K scale sts csi-hostpathplugin --replicas=0 >/dev/null 2>&1; K wait --for=delete pod/csi-hostpathplugin-0 --timeout=120s >/dev/null; sleep 2
echo "  driver stopped; CSINode $DRIVER_NODE drivers: '$(K get csinode $DRIVER_NODE -o jsonpath='{.spec.drivers[*].name}')'" | tee "$WORK/s6.txt"
pvc c3 csi-hostpath-sc ReadWriteOnce; pod down1 $DRIVER_NODE restored "sleep 3600"; T0=$(date +%s); k delete pod read-clone --wait=false >/dev/null
attach_failed() { ev down1 | grep -q FailedAttachVolume; }; wait_for 200 attach_failed || bad "no FailedAttachVolume within 200 s"; TA=$(( $(date +%s) - T0 ))
DOWN_UID=$(k get pod read-clone -o jsonpath='{.metadata.uid}' 2>/dev/null)
CLONE_HANDLE=$(K get pv $(k get pvc clone -o jsonpath='{.spec.volumeName}') -o jsonpath='{.spec.csi.volumeHandle}')
DURING=$(k exec b1 -- sh -c 'echo during-outage >> /data/log && tail -1 /data/log' 2>&1)
{
echo "  new claim c3: $(phase pvc c3); $(ev c3 | tail -1 | tr -s ' ' | cut -c1-140)"
echo "  pod down1 on an existing claim: $(k get pod down1 -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}') after $TA s; $(ev down1 | grep FailedAttachVolume | tail -1 | tr -s ' ' | sed 's/ for volume "[^"]*"//')"
echo "  deleted pod read-clone: still present $( [ -n "$DOWN_UID" ] && echo yes || echo no), phase $(phase pod read-clone); kubelet: $(docker exec $DRIVER_NODE sh -c "journalctl -u kubelet --since '-3min' --no-pager | grep 'UnmountVolume.TearDown failed' | grep -F "$CLONE_HANDLE" | grep -o 'driver name [^ ]* not found in the list of registered CSI drivers' | tail -1")"
echo "  running pod b1 (mounted before the outage) writes and reads its volume: $DURING"
} | tee -a "$WORK/s6.txt"
K scale sts csi-hostpathplugin --replicas=1 >/dev/null 2>&1; K rollout status sts/csi-hostpathplugin --timeout=180s >/dev/null; T0=$(date +%s)
recovered() { is_phase pod down1 Running && is_phase pvc c3 Bound && ! k get pod read-clone >/dev/null 2>&1; }; wait_for 300 recovered || bad "did not recover"
echo "  driver back on $(K get pod csi-hostpathplugin-0 -o jsonpath='{.spec.nodeName}'): c3 $(phase pvc c3), down1 $(phase pod down1), read-clone $(k get pod read-clone >/dev/null 2>&1 && echo present || echo gone), $(( $(date +%s) - T0 )) s after the plugin was ready" | tee -a "$WORK/s6.txt"
grep -q "CSINode $DRIVER_NODE drivers: ''" "$WORK/s6.txt" && grep -q "new claim c3: Pending; ExternalProvisioning Waiting for a volume to be created either by the external provisioner 'hostpath.csi.k8s.io'" "$WORK/s6.txt" \
  && grep -qE 'pod down1 on an existing claim: ContainerCreating after [0-9]+ s; FailedAttachVolume AttachVolume.Attach failed : timed out waiting for external-attacher' "$WORK/s6.txt" \
  && grep -q 'deleted pod read-clone: still present yes, .*driver name hostpath.csi.k8s.io not found in the list of registered CSI drivers' "$WORK/s6.txt" \
  && grep -q "driver back on $DRIVER_NODE: c3 Bound, down1 Running, read-clone gone" "$WORK/s6.txt" && grep -q 'writes and reads its volume: during-outage$' "$WORK/s6.txt" \
  && ok "with the driver down, new claims waited for the external provisioner, a pod on an existing claim stayed ContainerCreating until the attach timed out ($TA s), a deleted pod could not unmount, and a running pod kept using its mounted volume; all recovered once the driver returned" \
  || bad "driver down"

section "7. A StatefulSet whose node goes away (local-path)"
k apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db}
spec:
  serviceName: db
  replicas: 1
  selector: {matchLabels: {app: db}}
  template:
    metadata: {labels: {app: db}}
    spec:
      terminationGracePeriodSeconds: 1
      # Preferred, not required: keeps db-0 off the driver's node, while a replacement's scheduling message stays about the PV.
      affinity: {nodeAffinity: {preferredDuringSchedulingIgnoredDuringExecution: [{weight: 100, preference: {matchExpressions: [{key: kubernetes.io/hostname, operator: In, values: [$OTHER]}]}}]}}
      containers: [{name: c, image: $BB, command: [sh, -c, "echo started-on-\$(hostname) >> /data/log; sleep 3600"], volumeMounts: [{name: data, mountPath: /data}]}]
  volumeClaimTemplates:
    - metadata: {name: data}
      spec: {storageClassName: standard, accessModes: [ReadWriteOnce], resources: {requests: {storage: 1Gi}}}
EOF
ready db-0 180 || bad "db-0 not ready"
DBN=$(k get pod db-0 -o jsonpath='{.spec.nodeName}'); [ "$DBN" = "$OTHER" ] || bad "db-0 landed on $DBN, not $OTHER"; DPV=$(k get pvc data-db-0 -o jsonpath='{.spec.volumeName}')
echo "  db-0 on $DBN (zone $(K get node $DBN -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}')), claim data-db-0 -> $DPV pinned to $(K get pv $DPV -o jsonpath='{.spec.nodeAffinity.required.nodeSelectorTerms[0].matchExpressions[0].values[0]}')" | tee "$WORK/s7.txt"
docker stop $DBN >/dev/null; T0=$(date +%s)
notready() { [ "$(K get node $DBN -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}')" = Unknown ]; }; wait_for 120 notready || bad "node did not go NotReady"
echo "  node $DBN stopped: Ready=Unknown after $(( $(date +%s) - T0 )) s; db-0 phase $(phase pod db-0), deletionTimestamp '$(k get pod db-0 -o jsonpath='{.metadata.deletionTimestamp}')'" | tee -a "$WORK/s7.txt"
k delete pod db-0 --force --grace-period=0 >/dev/null 2>&1; sleep 8
echo "  after force-deleting db-0: new db-0 $(phase pod db-0) on '$(k get pod db-0 -o jsonpath='{.spec.nodeName}')': $(pending_msg db-0)" | tee -a "$WORK/s7.txt"
docker start $DBN >/dev/null; T0=$(date +%s); ready db-0 300;
echo "  node started again: db-0 $(phase pod db-0) on $(k get pod db-0 -o jsonpath='{.spec.nodeName}') after $(( $(date +%s) - T0 )) s; /data/log: $(k exec db-0 -- cat /data/log | tr '\n' ' ')" | tee -a "$WORK/s7.txt"
grep -q "pinned to $DBN$" "$WORK/s7.txt" && grep -qE "Ready=Unknown after [0-9]+ s" "$WORK/s7.txt" \
  && grep -q "new db-0 Pending on '': .*didn't match PersistentVolume's node affinity" "$WORK/s7.txt" \
  && grep -q "db-0 Running on $DBN .*started-on-db-0 started-on-db-0" "$WORK/s7.txt" \
  && ok "a StatefulSet pod with a node-local volume could not move when its node went away (the replacement was Pending on volume node affinity) and came back with its data only when the node did" \
  || bad "node failure"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
