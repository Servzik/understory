#!/usr/bin/env bash
# H4 lab: Dynamic Resource Allocation (resource.k8s.io/v1) on Kubernetes v1.37, scheduler side. The devices of a
# made-up driver are published by hand as ResourceSlices (h4-devices.yaml) on KWOK nodes, so the scheduler's
# allocation is real while no kubelet prepares anything. One real kind worker shows what happens on a node without
# the driver.
#
#   Part 1   The API: kinds and versions; the published devices
#   Part 2   CEL selector on capacity: "a whole GPU with at least 80Gi"
#   Part 3   Two devices on the same NUMA node (matchAttribute); a third pair does not exist
#   Part 4   One ResourceClaim shared by two pods
#   Part 5   Prioritized list: one large device, else two small
#   Part 6   Admin access: refused outside a labelled namespace, then allocated on an in-use device
#   Part 7   Extended resource backed by DRA: limits {handbook.example/gpu: 2}, and the deviceclass.resource.kubernetes.io/ form
#   Part 8   Partitionable device: whole or two halves of one shared counter
#   Part 9   Consumable capacity: memory shares of one device
#   Part 10  Preemption: device plugin resource against DRA device
#   Part 11  A CEL selector that reads a missing attribute
#   Part 12  A real node with a claim and no driver
#   Part 13  Device taints: NoSchedule keeps new claims off a device, NoExecute evicts the pods using it
#   Part 14  The Kubernetes example DRA driver on the real node: ResourceSlice, prepare, CDI, unprepare, kubelet metrics
#
# Needs: Docker, kind, kubectl, internet (KWOK v0.8.0 manifests, the example driver and alpine images). About 5 minutes.
# Writes out/h4-<timestamp>/. KEEP=1 keeps the cluster h4.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
KWOK=v0.8.0
PY="$HERE/../../.venv/Scripts/python.exe"; [ -x "$PY" ] || PY="$HERE/../../.venv/bin/python"; [ -x "$PY" ] || PY=python3
OUT="out/h4-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$OUT" out/kwok
exec > >(tee "$OUT/run.log") 2>&1
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
note() { echo "$1=$2" >>"$OUT/facts.txt"; echo "  $1: $2"; }
ms() { date +%s%3N; }

for f in kwok.yaml stage-fast.yaml; do
  [ -s "out/kwok/$f" ] || for i in 1 2 3 4 5 6; do curl -4 -sfL -o "out/kwok/$f" "https://github.com/kubernetes-sigs/kwok/releases/download/$KWOK/$f" && break; sleep 5; done
  [ -s "out/kwok/$f" ] || fail "download $f"
done
for i in 1 2 3; do
  kind get clusters | grep -qx h4 && break
  printf 'kind: Cluster\napiVersion: kind.x-k8s.io/v1alpha4\nnodes: [{role: control-plane}, {role: worker}]\n' \
    | kind create cluster --name h4 --config - --image kindest/node:v1.37.0 --wait 0s >/dev/null 2>&1 && break
  sleep 10
done
kind get clusters | grep -qx h4 || fail "could not create h4"
K="kubectl --context kind-h4"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
$K apply --server-side -f out/kwok/kwok.yaml >/dev/null
$K apply --server-side -f out/kwok/stage-fast.yaml >/dev/null
$K -n kube-system rollout status deploy/kwok-controller --timeout=300s >/dev/null
for n in dra-0 dra-1 dra-2 dra-3 dra-4 dp-0; do
  extra=""; [ $n = dp-0 ] && extra=", nvidia.com/gpu: \"1\""
  cat <<EOF
---
apiVersion: v1
kind: Node
metadata:
  name: $n
  annotations: {node.alpha.kubernetes.io/ttl: "0", kwok.x-k8s.io/node: fake}
  labels: {kubernetes.io/hostname: $n, kubernetes.io/os: linux, type: kwok}
spec:
  taints: [{effect: NoSchedule, key: kwok.x-k8s.io/node, value: fake}]
status:
  allocatable: {cpu: "32", memory: 256Gi, pods: "110"$extra}
  capacity: {cpu: "32", memory: 256Gi, pods: "110"$extra}
EOF
done | $K apply -f - >/dev/null
for i in $(seq 1 60); do [ "$($K get nodes -l type=kwok --no-headers 2>/dev/null | grep -cw Ready)" -ge 6 ] && break; sleep 1; done
$K apply -f h4-devices.yaml >/dev/null
$K create ns dra --dry-run=client -o yaml | $K apply -f - >/dev/null
cat <<EOF | $K apply -f - >/dev/null
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: {name: h4-low}
value: 100
---
apiVersion: scheduling.k8s.io/v1
kind: PriorityClass
metadata: {name: h4-high}
value: 100000
EOF

N=dra
# pod <name> <resourceClaims entry, or "" > [priorityClass] [limits yaml] [namespace]: a KWOK pod (fake image, fake node)
pod() {
  local claims="" res="" pc=""
  [ -n "$2" ] && { claims="resourceClaims: [$2]"; res="claims: [{name: gpu}]"; }
  [ -n "${3:-}" ] && pc="priorityClassName: $3"
  [ -n "${4:-}" ] && res="${res:+$res, }limits: $4"
  cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: $1, namespace: ${5:-$N}}
spec:
  $pc
  terminationGracePeriodSeconds: 0
  nodeSelector: {type: kwok}
  tolerations: [{key: kwok.x-k8s.io/node, operator: Exists, effect: NoSchedule}]
  $claims
  containers: [{name: c, image: fake-image, resources: {$res}}]
EOF
}
# template <name> <requests yaml> [namespace]
template() {
  cat <<EOF | $K apply -f - >/dev/null
apiVersion: resource.k8s.io/v1
kind: ResourceClaimTemplate
metadata: {name: $1, namespace: ${3:-$N}}
spec:
  spec:
    devices:
$2
EOF
}
phase() { $K -n "${2:-$N}" get pod "$1" -o jsonpath='{.status.phase}/{.spec.nodeName}' 2>/dev/null; }
schedmsg() { $K -n "${2:-$N}" get pod "$1" -o jsonpath='{.status.conditions[?(@.type=="PodScheduled")].message}' 2>/dev/null; }
claimof() { $K -n "${2:-$N}" get pod "$1" -o jsonpath='{.status.resourceClaimStatuses[0].resourceClaimName}' 2>/dev/null; }
alloc() { # alloc <claim> [ns]: request:pool/device for each result
  $K -n "${2:-$N}" get resourceclaim "$1" -o jsonpath='{range .status.allocation.devices.results[*]}{.request}:{.pool}/{.device} {end}' 2>/dev/null; }
podalloc() { alloc "$(claimof "$1" "${2:-}")" "${2:-}"; }
waitrun() { local p; for i in $(seq 1 "${2:-30}"); do p=$(phase "$1" "${3:-}"); [ "${p%%/*}" = Running ] && return 0; sleep 1; done; return 1; }
settle() { sleep "${1:-6}"; }
clean() { $K -n "${1:-$N}" delete pods --all --grace-period=0 --force >/dev/null 2>&1 || true
  $K -n "${1:-$N}" delete resourceclaims,resourceclaimtemplates --all --wait=true >/dev/null 2>&1 || true
  for i in $(seq 1 30); do [ "$($K -n "${1:-$N}" get resourceclaims --no-headers 2>/dev/null | wc -l)" -eq 0 ] && break; sleep 1; done; }

banner "Part 1: the API and the published devices"
note p1_api_resources "$($K api-resources --api-group=resource.k8s.io --no-headers | awk '{print $NF"("$(NF-2)")"}' | tr '\n' ' ')"
note p1_api_versions "$($K api-versions | grep '^resource.k8s.io/' | tr '\n' ' ')"
$K get resourceslices -o wide >"$OUT/resourceslices.txt"; sed 's/^/  | /' "$OUT/resourceslices.txt"
note p1_device_count "$($K get resourceslices -o json | "$PY" -c 'import json,sys; print(sum(len(i["spec"].get("devices") or []) for i in json.load(sys.stdin)["items"]))')"
note p1_deviceclasses "$($K get deviceclasses -o jsonpath='{range .items[*]}{.metadata.name}{" "}{end}')"

banner "Part 2: a CEL selector on capacity"
template t-80 '      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.handbook.example
            selectors:
              - cel:
                  expression: device.attributes["gpu.handbook.example"].model in ["small", "large"] && device.capacity["gpu.handbook.example"].memory.compareTo(quantity("80Gi")) >= 0'
pod sel-80 '{name: gpu, resourceClaimTemplateName: t-80}'
waitrun sel-80 || true
note p2_pod "$(phase sel-80)"
note p2_claim_name "$(claimof sel-80)"
note p2_alloc "$(podalloc sel-80)"
note p2_claim_owner "$($K -n $N get resourceclaim "$(claimof sel-80)" -o jsonpath='{.metadata.ownerReferences[0].kind}/{.metadata.ownerReferences[0].name}')"
note p2_reserved_for "$($K -n $N get resourceclaim "$(claimof sel-80)" -o jsonpath='{range .status.reservedFor[*]}{.resource}/{.name} {end}')"
note p2_alloc_node "$($K -n $N get resourceclaim "$(claimof sel-80)" -o jsonpath='{.status.allocation.nodeSelector.nodeSelectorTerms[0].matchFields[0].values[0]}')"
$K -n $N get resourceclaims >"$OUT/p2-claims.txt"; sed 's/^/  | /' "$OUT/p2-claims.txt"
GEN=$(claimof sel-80)
$K -n $N delete pod sel-80 --grace-period=0 --force >/dev/null 2>&1
for i in $(seq 1 30); do $K -n $N get resourceclaim "$GEN" >/dev/null 2>&1 || break; sleep 1; done
note p2_claim_after_pod_deleted "$($K -n $N get resourceclaim "$GEN" --no-headers 2>&1 | sed -n 1p)"
clean

banner "Part 3: two devices on one NUMA node"
template t-pair '      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.handbook.example
            count: 2
            selectors:
              - cel:
                  expression: device.attributes["gpu.handbook.example"].model == "small"
      constraints:
        - matchAttribute: resource.kubernetes.io/numaNode'
for p in pair-a pair-b pair-c; do pod $p '{name: gpu, resourceClaimTemplateName: t-pair}'; settle 3; done
settle 5
for p in pair-a pair-b pair-c; do note "p3_${p}" "$(phase $p) $(podalloc $p)"; done
note p3_pair_c_sched "$(schedmsg pair-c)"
note p3_numa "$($K get resourceslice dra-0-gpus -o jsonpath='{range .spec.devices[*]}{.name}={.attributes.resource\.kubernetes\.io/numaNode.int} {end}')"
clean

banner "Part 4: one claim, two pods"
cat <<EOF | $K apply -f - >/dev/null
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: shared-large, namespace: $N}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.handbook.example
          selectors: [{cel: {expression: 'device.attributes["gpu.handbook.example"].model == "large"'}}]
EOF
note p4_claim_before_pods "$(alloc shared-large)<none>"
pod share-a '{name: gpu, resourceClaimName: shared-large}'
pod share-b '{name: gpu, resourceClaimName: shared-large}'
waitrun share-a; waitrun share-b || true
note p4_share_a "$(phase share-a)"
note p4_share_b "$(phase share-b)"
note p4_alloc "$(alloc shared-large)"
note p4_reserved_for "$($K -n $N get resourceclaim shared-large -o jsonpath='{range .status.reservedFor[*]}{.name} {end}')"

banner "Part 5: a prioritized list"
template t-prio '      requests:
        - name: gpu
          firstAvailable:
            - name: large
              deviceClassName: gpu.handbook.example
              selectors:
                - cel:
                    expression: device.attributes["gpu.handbook.example"].model == "large"
            - name: two-small
              deviceClassName: gpu.handbook.example
              count: 2
              selectors:
                - cel:
                    expression: device.attributes["gpu.handbook.example"].model == "small"'
pod prio-1 '{name: gpu, resourceClaimTemplateName: t-prio}'; waitrun prio-1 || true
pod prio-2 '{name: gpu, resourceClaimTemplateName: t-prio}'; waitrun prio-2 || true
pod prio-3 '{name: gpu, resourceClaimTemplateName: t-prio}'; waitrun prio-3 || true
pod prio-4 '{name: gpu, resourceClaimTemplateName: t-prio}'; settle 6
for p in prio-1 prio-2 prio-3 prio-4; do note "p5_$p" "$(phase $p) $(podalloc $p)"; done
note p5_prio_4_sched "$(schedmsg prio-4)"

banner "Part 6: admin access"
$K create ns dra-admin --dry-run=client -o yaml | $K apply -f - >/dev/null
$K label ns dra-admin resource.kubernetes.io/admin-access- >/dev/null 2>&1 || true
$K -n dra-admin delete resourceclaims --all >/dev/null 2>&1 || true
ADMIN='apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: inspect-large, namespace: dra-admin}
spec:
  devices:
    requests:
      - name: gpu
        exactly:
          deviceClassName: gpu.handbook.example
          allocationMode: All
          adminAccess: true
          selectors: [{cel: {expression: '"'"'device.attributes["gpu.handbook.example"].model == "large"'"'"'}}]'
note p6_unlabelled "$(echo "$ADMIN" | $K apply -f - 2>&1 | tr '\n' ' ')"
$K label ns dra-admin resource.kubernetes.io/admin-access=true --overwrite >/dev/null
note p6_labelled "$(echo "$ADMIN" | $K apply -f - 2>&1 | tr '\n' ' ')"
pod inspector '{name: gpu, resourceClaimName: inspect-large}' "" "" dra-admin
waitrun inspector 30 dra-admin || true
note p6_inspector "$(phase inspector dra-admin)"
note p6_alloc "$(alloc inspect-large dra-admin)"
note p6_alloc_admin_flags "$($K -n dra-admin get resourceclaim inspect-large -o jsonpath='{range .status.allocation.devices.results[*]}{.adminAccess} {end}')"
note p6_large_in_use_by "$(alloc shared-large) + prio-1: $(podalloc prio-1)"
clean dra-admin; clean

banner "Part 7: an extended resource backed by DRA"
pod ext-2 "" "" "{handbook.example/gpu: 2}"
waitrun ext-2 || true
note p7_ext_2 "$(phase ext-2)"
note p7_ext_2_claim "$($K -n $N get pod ext-2 -o jsonpath='{.status.extendedResourceClaimStatus}')"
EXTCLAIM=$($K -n $N get pod ext-2 -o jsonpath='{.status.extendedResourceClaimStatus.resourceClaimName}')
note p7_ext_2_alloc "$(alloc "$EXTCLAIM")"
note p7_ext_2_requests "$($K -n $N get resourceclaim "$EXTCLAIM" -o jsonpath='{range .spec.devices.requests[*]}{.name}:{.exactly.deviceClassName}x{.exactly.count} {end}')"
pod ext-class "" "" "{deviceclass.resource.kubernetes.io/gpu.handbook.example: 1}"
waitrun ext-class || true
note p7_ext_class "$(phase ext-class)"
EXTCLAIM2=$($K -n $N get pod ext-class -o jsonpath='{.status.extendedResourceClaimStatus.resourceClaimName}')
note p7_ext_class_alloc "$(alloc "$EXTCLAIM2")"
note p7_node_allocatable_has_ext "$($K get node dra-0 -o jsonpath='{.status.allocatable}')"
clean

banner "Part 8: a partitionable device"
part() { template "t-$1" "      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.handbook.example
            selectors: [{cel: {expression: 'device.attributes[\"gpu.handbook.example\"].model == \"partitioned\" && device.attributes[\"gpu.handbook.example\"].profile == \"$1\"'}}]"; }
part whole; part half
pod part-whole '{name: gpu, resourceClaimTemplateName: t-whole}'; waitrun part-whole || true
pod part-half-1 '{name: gpu, resourceClaimTemplateName: t-half}'; settle 6
note p8_whole "$(phase part-whole) $(podalloc part-whole)"
note p8_half_1_while_whole "$(phase part-half-1)"
note p8_half_1_sched "$(schedmsg part-half-1)"
$K -n $N delete pod part-whole --grace-period=0 --force >/dev/null 2>&1
waitrun part-half-1 60 || true
pod part-half-2 '{name: gpu, resourceClaimTemplateName: t-half}'; waitrun part-half-2 || true
pod part-whole-2 '{name: gpu, resourceClaimTemplateName: t-whole}'; settle 6
note p8_half_1 "$(phase part-half-1) $(podalloc part-half-1)"
note p8_half_2 "$(phase part-half-2) $(podalloc part-half-2)"
note p8_whole_2_while_halves "$(phase part-whole-2)"
clean

banner "Part 9: consumable capacity"
template t-32g '      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.handbook.example
            selectors:
              - cel:
                  expression: device.attributes["gpu.handbook.example"].model == "shared"
            capacity: {requests: {memory: 32Gi}}'
for p in mem-1 mem-2 mem-3; do pod $p '{name: gpu, resourceClaimTemplateName: t-32g}'; settle 4; done
settle 4
for p in mem-1 mem-2 mem-3; do
  c=$(claimof $p)
  note "p9_$p" "$(phase $p) $(alloc "$c") consumed=$($K -n $N get resourceclaim "$c" -o jsonpath='{.status.allocation.devices.results[0].consumedCapacity.memory}' 2>/dev/null) share=$($K -n $N get resourceclaim "$c" -o jsonpath='{.status.allocation.devices.results[0].shareID}' 2>/dev/null)"
done
note p9_mem_3_sched "$(schedmsg mem-3)"
clean

banner "Part 10: preemption, device plugin resource against DRA device"
pod dp-low "" h4-low "{nvidia.com/gpu: 1}"; waitrun dp-low || true
pod dp-high "" h4-high "{nvidia.com/gpu: 1}"
for i in $(seq 1 40); do [ "$(phase dp-high | cut -d/ -f1)" = Running ] && break; sleep 1; done
note p10_dp_high "$(phase dp-high)"
note p10_dp_low "$( $K -n $N get pod dp-low --no-headers 2>&1 | sed -n 1p | tr -s ' ')"
template t-solo '      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.handbook.example
            selectors:
              - cel:
                  expression: device.attributes["gpu.handbook.example"].model == "solo"'
pod dra-low '{name: gpu, resourceClaimTemplateName: t-solo}' h4-low; waitrun dra-low || true
pod dra-high '{name: gpu, resourceClaimTemplateName: t-solo}' h4-high
sleep 20
note p10_dra_high "$(phase dra-high)"
note p10_dra_high_sched "$(schedmsg dra-high)"
note p10_dra_low "$(phase dra-low)"
clean

banner "Part 11: a CEL selector that reads a missing attribute"
template t-bad '      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.handbook.example
            selectors:
              - cel:
                  expression: device.attributes["gpu.handbook.example"].vendor == "acme"'
pod bad-cel '{name: gpu, resourceClaimTemplateName: t-bad}'; settle 8
note p11_bad_cel "$(phase bad-cel)"
note p11_bad_cel_sched "$(schedmsg bad-cel)"
clean

banner "Part 12: a real node, a claim, and no driver"
template t-real '      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.handbook.example
            selectors:
              - cel:
                  expression: device.attributes["gpu.handbook.example"].model == "real"'
cat <<EOF | $K apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata: {name: real-claim, namespace: $N}
spec:
  nodeSelector: {kubernetes.io/hostname: h4-worker}
  resourceClaims: [{name: gpu, resourceClaimTemplateName: t-real}]
  containers: [{name: c, image: "alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f", command: [sleep, "3600"], resources: {claims: [{name: gpu}]}}]
EOF
sleep 30
note p12_phase "$(phase real-claim)"
note p12_container_state "$($K -n $N get pod real-claim -o jsonpath='{.status.containerStatuses[0].state}')"
note p12_alloc "$(podalloc real-claim)"
$K -n $N get events --field-selector involvedObject.name=real-claim -o custom-columns=REASON:.reason,FROM:.source.component,MESSAGE:.message --no-headers >"$OUT/p12-events.txt" || true
sed 's/^/  | /' "$OUT/p12-events.txt"
note p12_events "$(cut -c1-400 "$OUT/p12-events.txt" | tr '\n' ';' | tr -s ' ')"
clean

banner "Part 13: device taints"
template t-large '      requests:
        - name: gpu
          exactly:
            deviceClassName: gpu.handbook.example
            selectors:
              - cel:
                  expression: device.attributes["gpu.handbook.example"].model == "large"'
pod victim-0 '{name: gpu, resourceClaimTemplateName: t-large}'; waitrun victim-0 || true
VDEV=$(podalloc victim-0 | sed 's/.*dra-1\///' | tr -d ' ')
note p13_victim_device "$VDEV"
taintrule() { # taintrule <effect>
  cat <<EOF | $K apply -f - >/dev/null
apiVersion: resource.k8s.io/v1
kind: DeviceTaintRule
metadata: {name: drain-$VDEV}
spec:
  deviceSelector: {driver: gpu.handbook.example, pool: dra-1, device: $VDEV}
  taint: {key: handbook.example/maintenance, value: "true", effect: $1}
EOF
}
taintrule None
for i in $(seq 1 30); do [ -n "$($K get devicetaintrule "drain-$VDEV" -o jsonpath='{.status.conditions[0].message}')" ] && break; sleep 1; done
note p13_dry_run "$($K get devicetaintrule "drain-$VDEV" -o jsonpath='{.status.conditions[0].type}={.status.conditions[0].status}: {.status.conditions[0].message}')"
taintrule NoSchedule
sleep 3
pod newcomer-1 '{name: gpu, resourceClaimTemplateName: t-large}'; waitrun newcomer-1 || true
pod newcomer-2 '{name: gpu, resourceClaimTemplateName: t-large}'; sleep 8
note p13_noschedule_victim "$(phase victim-0)"
note p13_noschedule_newcomer_1 "$(phase newcomer-1) $(podalloc newcomer-1)"
note p13_noschedule_newcomer_2 "$(phase newcomer-2)"
$K -n $N delete pod newcomer-1 newcomer-2 --grace-period=0 --force >/dev/null 2>&1
t0=$(ms)
taintrule NoExecute
for i in $(seq 1 60); do $K -n $N get pod victim-0 >/dev/null 2>&1 || break; sleep 0.5; done
note p13_ms_noexecute_to_evicted "$(( $(ms) - t0 ))"
note p13_noexecute_victim "$($K -n $N get pod victim-0 --no-headers 2>&1 | sed -n 1p | tr -s ' ')"
$K get events -n $N --field-selector involvedObject.name=victim-0 -o custom-columns=REASON:.reason,FROM:.source.component,MESSAGE:.message --no-headers >"$OUT/p13-events.txt" 2>/dev/null || true
note p13_victim_events "$(tr -s ' ' <"$OUT/p13-events.txt" | grep -v -i 'scheduled' | cut -c1-200 | tr '\n' ';')"
note p13_rule_status "$($K get devicetaintrule "drain-$VDEV" -o jsonpath='{.status.conditions}')"
$K delete devicetaintrule "drain-$VDEV" >/dev/null
clean

banner "Part 14: the example DRA driver on the real node"
t0=$(ms)
$K apply -f h4-example-driver.yaml >/dev/null
$K -n dra-tutorial rollout status ds/dra-example-driver-kubeletplugin --timeout=300s >/dev/null
SL='{range .items[?(@.spec.driver=="gpu.example.com")]}{.metadata.name} node={.spec.nodeName} pool={.spec.pool.name} devices={.spec.devices[*].name}{end}'
for i in $(seq 1 120); do [ -n "$($K get resourceslices -o jsonpath="$SL")" ] && break; sleep 0.5; done
note p14_ms_apply_to_slice "$(( $(ms) - t0 ))"
note p14_slice "$($K get resourceslices -o jsonpath="$SL")"
note p14_device_0 "$($K get resourceslices -o jsonpath='{range .items[?(@.spec.driver=="gpu.example.com")]}{.spec.devices[0]}{end}')"
note p14_kubelet_dirs "registry: $(docker exec h4-worker ls /var/lib/kubelet/plugins_registry | tr '\n' ' ')| plugins: $(docker exec h4-worker ls /var/lib/kubelet/plugins | tr '\n' ' ')"
cat <<EOF | $K apply -f - >/dev/null
apiVersion: resource.k8s.io/v1
kind: ResourceClaim
metadata: {name: some-gpu, namespace: dra-tutorial}
spec:
  devices:
    requests:
      - name: some-gpu
        exactly:
          deviceClassName: gpu.example.com
          selectors:
            - cel:
                expression: "device.capacity['gpu.example.com'].memory.compareTo(quantity('10Gi')) >= 0"
---
apiVersion: v1
kind: Pod
metadata: {name: pod0, namespace: dra-tutorial}
spec:
  terminationGracePeriodSeconds: 1
  resourceClaims: [{name: gpu, resourceClaimName: some-gpu}]
  containers:
    - name: ctr0
      image: "alpine:3.22@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f"
      command: ["sh", "-c", "env | grep -E '^GPU_DEVICE' | sort; sleep 3600"]
      resources: {claims: [{name: gpu}]}
EOF
waitrun pod0 300 dra-tutorial || fail "pod0 did not start"
sleep 2
note p14_pod0 "$(phase pod0 dra-tutorial)"
note p14_env "$($K -n dra-tutorial logs pod0 | tr '\n' ' ')"
note p14_claim_state "$($K -n dra-tutorial get resourceclaim some-gpu --no-headers | tr -s ' ')"
note p14_alloc "$(alloc some-gpu dra-tutorial)"
note p14_cdi_files "$(docker exec h4-worker ls /var/run/cdi | tr '\n' ' ')"
docker exec h4-worker sh -c 'for f in /var/run/cdi/*; do echo "== $f"; cat "$f"; echo; done' >"$OUT/p14-cdi.txt"
note p14_cdi_env "$(grep -o 'GPU_DEVICE_[0-9A-Z_]*=[^",]*' "$OUT/p14-cdi.txt" | sort -u | tr '\n' ' ')"
note p14_cdi_kinds "$(grep -E '^(kind|cdiVersion):|^== ' "$OUT/p14-cdi.txt" | tr '\n' ' ')"
$K -n dra-tutorial delete pod pod0 --wait=true >/dev/null
for i in $(seq 1 30); do $K -n dra-tutorial get resourceclaim some-gpu --no-headers | grep -q pending && break; sleep 1; done
note p14_claim_after_delete "$($K -n dra-tutorial get resourceclaim some-gpu --no-headers | tr -s ' ')"
sleep 2
$K -n dra-tutorial logs ds/dra-example-driver-kubeletplugin >"$OUT/p14-driver.log" 2>&1 || true
note p14_driver_log "$(grep -E 'PrepareResourceClaims is called|UnprepareResourceClaims is called' "$OUT/p14-driver.log" | sed 's/^[A-Z][0-9]* [0-9:.]* *[0-9]* //' | cut -c1-120 | tr '\n' ';')"
note p14_cdi_files_after "$(docker exec h4-worker ls /var/run/cdi | tr '\n' ' ')"
$K get --raw /api/v1/nodes/h4-worker/proxy/metrics 2>/dev/null | grep -E '^dra_operations_duration_seconds_count' >"$OUT/p14-kubelet-metrics.txt" || true
note p14_kubelet_metrics "$(tr '\n' ' ' <"$OUT/p14-kubelet-metrics.txt")"

banner "Checks"
"$PY" - "$OUT/facts.txt" >"$OUT/checks.txt" <<'EOF'
import re, sys
f = dict(l.rstrip('\n').split('=', 1) for l in open(sys.argv[1]) if '=' in l)
run = lambda k: f[k].startswith('Running/')
pend = lambda k: f[k].startswith('Pending/') or f[k] == 'Pending/'
pairs = {k: re.findall(r'dra-0/(gpu-\d)', f[k]) for k in ('p3_pair-a', 'p3_pair-b')}
numa = dict(x.split('=') for x in f['p3_numa'].split())
checks = [
  ('resource.k8s.io/v1 serves DeviceClass, ResourceClaim, ResourceClaimTemplate, ResourceSlice', all(k in f['p1_api_resources'] for k in ('DeviceClass', 'ResourceClaim', 'ResourceClaimTemplate', 'ResourceSlice')) and 'resource.k8s.io/v1' in f['p1_api_versions'].split()),
  ('12 devices published in 8 slices', f['p1_device_count'] == '12'),
  ('the capacity selector allocated a large 80Gi device on dra-1', run('p2_pod') and '/dra-1' in f['p2_pod'] and re.search(r'gpu:dra-1/gpu-[01]', f['p2_alloc']) is not None),
  ('the template generated a claim owned by the pod, reserved for it, allocated to its node', f['p2_claim_owner'] == 'Pod/sel-80' and f['p2_reserved_for'].strip() == 'pods/sel-80' and f['p2_alloc_node'] == 'dra-1'),
  ('the generated claim was deleted with the pod', 'NotFound' in f['p2_claim_after_pod_deleted'] or 'not found' in f['p2_claim_after_pod_deleted']),
  ('two pairs of small devices, each pair on one NUMA node', run('p3_pair-a') and run('p3_pair-b') and all(len(v) == 2 and numa[v[0]] == numa[v[1]] for v in pairs.values()) and not set(pairs['p3_pair-a']) & set(pairs['p3_pair-b'])),
  ('a third pair does not exist: Pending', pend('p3_pair-c')),
  ('a ResourceClaim is not allocated until a pod uses it', f['p4_claim_before_pods'] == '<none>'),
  ('two pods share one claim, one device, on the same node', run('p4_share_a') and run('p4_share_b') and f['p4_share_a'].split('/')[1] == f['p4_share_b'].split('/')[1] == 'dra-1' and len(f['p4_reserved_for'].split()) == 2),
  ('prioritized list: first the large device, then two small, twice', 'gpu/large:dra-1/' in f['p5_prio-1'] and f['p5_prio-2'].count('gpu/two-small:dra-0/') == 2 and f['p5_prio-3'].count('gpu/two-small:dra-0/') == 2),
  ('prioritized list: nothing left, Pending', pend('p5_prio-4')),
  ('admin access refused in an unlabelled namespace', 'admin' in f['p6_unlabelled'].lower() and ('forbidden' in f['p6_unlabelled'].lower() or 'invalid' in f['p6_unlabelled'].lower() or 'denied' in f['p6_unlabelled'].lower())),
  ('admin access allocated both large devices although both were in use', run('p6_inspector') and f['p6_alloc'].count('dra-1/') == 2 and 'true' in f['p6_alloc_admin_flags']),
  ('extended resource handbook.example/gpu: 2 got two small devices through a generated claim', run('p7_ext_2') and f['p7_ext_2_alloc'].count('dra-0/') == 2),
  ('deviceclass.resource.kubernetes.io/<class>: 1 got one device', run('p7_ext_class') and len(f['p7_ext_class_alloc'].split()) == 1),
  ('the node does not list the DRA-backed extended resource in allocatable', 'handbook.example/gpu' not in f['p7_node_allocatable_has_ext']),
  ('partitions: the whole device blocks a half', run('p8_whole') and pend('p8_half_1_while_whole')),
  ('partitions: two halves fit, and then the whole does not', run('p8_half_1') and run('p8_half_2') and pend('p8_whole_2_while_halves')),
  ('consumable capacity: two 32Gi shares of one 80Gi device, each with a share ID', run('p9_mem-1') and run('p9_mem-2') and 'consumed=32Gi' in f['p9_mem-1'] and 'share=' in f['p9_mem-1'] and not f['p9_mem-1'].endswith('share=')),
  ('consumable capacity: a third 32Gi share does not fit', pend('p9_mem-3')),
  ('device plugin resource: the high-priority pod preempted the low one', run('p10_dp_high') and ('NotFound' in f['p10_dp_low'] or 'not found' in f['p10_dp_low'] or 'Terminating' in f['p10_dp_low'])),
  ('DRA device: no preemption, the high-priority pod stays Pending and the low one keeps running', pend('p10_dra_high') and run('p10_dra_low')),
  ('a CEL selector reading a missing attribute keeps the pod Pending', pend('p11_bad_cel')),
  ('a real node without the driver: allocated, but the container never starts', f['p12_phase'].startswith('Pending/h4-worker') and 'h4-worker/real-0' in f['p12_alloc']),
  ('the kubelet reported the missing driver', 'DRA driver gpu.handbook.example is not registered' in f['p12_events']),
  ('NoSchedule taint: the running pod stays, a new claim gets the other device, a third waits', run('p13_noschedule_victim') and run('p13_noschedule_newcomer_1') and f['p13_victim_device'] not in f['p13_noschedule_newcomer_1'] and pend('p13_noschedule_newcomer_2')),
  ('None effect: a dry run that counts the pod it would evict', 'would be evicted' in f['p13_dry_run']),
  ('NoExecute taint: the pod using the device is deleted', 'NotFound' in f['p13_noexecute_victim'] or 'not found' in f['p13_noexecute_victim']),
  ('example driver: one ResourceSlice for the real node with 9 devices', 'node=h4-worker' in f['p14_slice'] and len(f['p14_slice'].split('devices=')[1].split()) == 9),
  ('example driver: the pod ran with GPU_DEVICE_<n> naming the allocated device', f['p14_pod0'] == 'Running/h4-worker' and ('=' + f['p14_alloc'].split('/')[-1].strip()) in f['p14_env']),
  ('example driver: claim allocated and reserved', 'allocated,reserved' in f['p14_claim_state']),
  ('example driver: a CDI spec on the node carries the same variables, and is removed on unprepare', f['p14_cdi_env'].split() == sorted(f['p14_env'].split()) and len(f['p14_cdi_files'].split()) == 2 and len(f['p14_cdi_files_after'].split()) == 1),
  ('example driver: prepare on start, unprepare on delete, claim back to pending', 'PrepareResourceClaims is called' in f['p14_driver_log'] and 'UnprepareResourceClaims is called' in f['p14_driver_log'] and 'pending' in f['p14_claim_after_delete']),
  ('kubelet metrics count Prepare and Unprepare operations', 'PrepareResources' in f['p14_kubelet_metrics'] and 'UnprepareResources' in f['p14_kubelet_metrics']),
]
for name, ok in checks:
    print(('PASS' if ok else 'FAIL') + '  ' + name)
print('%d/%d' % (sum(ok for _, ok in checks), len(checks)))
EOF
cat "$OUT/checks.txt"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name h4 >/dev/null 2>&1; fi
grep -q FAIL "$OUT/checks.txt" && exit 1 || exit 0
