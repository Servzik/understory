#!/usr/bin/env bash
# F10 lab: runtime security on kind, on Docker Desktop's WSL2 kernel (6.18, BTF present).
#
#   Part 1  Falco 0.45.2 (modern eBPF): which default rules fire for five attacker actions; nothing is blocked
#   Part 2  Tetragon 1.8.0: a namespaced TracingPolicy kills reads of /etc/shadow in one namespace only
#   Part 3  Admission against runtime: Pod Security "restricted" admits a pod that can still run a dropped
#           binary; a read-only root filesystem stops it
#   Part 4  Responding to a compromised pod: quarantine with a NetworkPolicy, keep it for evidence
#   Part 5  CIS benchmark checks with kube-bench v0.17.0
#
# Needs: Docker, kind, kubectl, helm, internet. About 8 minutes. KEEP=1 keeps the cluster `f10`.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
FALCO_CHART=9.2.2 TETRAGON_CHART=1.8.0
M=f10/manifests
O=out/f10
K="kubectl --context kind-f10"
mkdir -p $O
export HELM_REPOSITORY_CONFIG="$PWD/$O/helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/$O/helm-cache"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
retry() { local i; for i in 1 2 3 4 5; do "$@" && return 0; echo "retrying ($i): $1" >&2; sleep 5; done; return 1; }
hinstall() { # hinstall <release> <namespace> <chart> <repo> <version> [helm args...]
  local rel=$1 ns=$2 chart=$3 repo=$4 ver=$5; shift 5
  helm --kube-context kind-f10 -n "$ns" status "$rel" >/dev/null 2>&1 && return 0
  retry helm --kube-context kind-f10 install "$rel" "$chart" --repo "$repo" --version "$ver" -n "$ns" --create-namespace "$@" >"$O/helm-$rel.log" 2>&1
}
falco_since() { $K -n falco logs ds/falco -c falco --since="$1" 2>&1 | grep -E '^[0-9]{2}:[0-9]{2}:' || true; }
# run_in <ns> <pod> <shell command>: last line of output; never fails the script (some commands are meant to fail)
run_in() { { $K -n "$1" exec "$2" -- sh -c "$3" 2>&1 || true; } | grep -v 'command terminated' | tail -1; }

banner "Setup: kind cluster f10, Falco chart $FALCO_CHART, Tetragon chart $TETRAGON_CHART"
kind get clusters | grep -qx f10 || kind create cluster --config f10/kind-config.yaml --wait 180s
docker exec f10-control-plane uname -r | sed 's/^/kernel /'
docker exec f10-control-plane sh -c 'test -e /sys/kernel/btf/vmlinux && echo "BTF present"'
hinstall falco falco falco https://falcosecurity.github.io/charts $FALCO_CHART \
  --set driver.kind=modern_ebpf --set falcosidekick.enabled=false --set collectors.kubernetes.enabled=false
hinstall tetragon kube-system tetragon https://helm.cilium.io $TETRAGON_CHART
$K -n falco rollout status ds/falco --timeout=600s >/dev/null
$K -n kube-system rollout status ds/tetragon --timeout=600s >/dev/null
$K -n falco logs ds/falco -c falco 2>&1 | grep -m1 -E 'Opening .syscall. source' | sed 's/^.*: /Falco: /'
$K create namespace shop >/dev/null 2>&1 || true
$K create namespace other >/dev/null 2>&1 || true
for ns in shop other; do $K -n $ns run web --image=nicolaka/netshoot:v0.9 --labels=app=web -- sleep infinity >/dev/null 2>&1 || true; done
$K -n shop run peer --image=nicolaka/netshoot:v0.9 --labels=app=peer -- \
  sh -c 'while true; do echo -e "HTTP/1.1 200 OK\r\n\r\nok" | nc -l -p 8080 >/dev/null 2>&1; done' >/dev/null 2>&1 || true
for p in shop/web other/web shop/peer; do $K -n "${p%/*}" wait --for=condition=Ready "pod/${p#*/}" --timeout=400s >/dev/null; done

banner "Part 1: Falco detects, and blocks nothing"
sleep 5
run_in shop web 'cat /etc/shadow > /dev/null; echo "cat /etc/shadow: exit $?"'
run_in shop web 'cp /bin/busybox /tmp/echo && /tmp/echo dropped binary ran; echo "dropped binary: exit $?"'
run_in shop web 'curl -sk -m 3 -o /dev/null https://kubernetes.default.svc/version; echo "API server from a pod: exit $?"'
run_in shop web 'find / -maxdepth 3 -name id_rsa 2>/dev/null; echo "search for private keys: exit $?"'
run_in shop web 'timeout 2 nc -e /bin/sh 127.0.0.1 9 2>/dev/null; echo "nc -e: done"'
sleep 8
falco_since 60s | sed -E 's/ \| .*//' | sed 's/^/  Falco /' | tee $O/falco1.txt
for r in "Sensitive file opened" "not part of base image" "K8s API Server" "private keys or passwords" "Netcat"; do
  grep -q "$r" $O/falco1.txt || fail "Falco did not report: $r"
done

banner "Part 2: Tetragon enforces in one namespace"
$K apply -f $M/kill-shadow-read.yaml >/dev/null
sleep 10
r1=$(run_in shop web 'cat /etc/shadow > /dev/null; echo "exit $?"'); echo "  shop  (policy applies): cat /etc/shadow -> $r1"
r2=$(run_in other web 'cat /etc/shadow > /dev/null; echo "exit $?"'); echo "  other (no policy):      cat /etc/shadow -> $r2"
r3=$(run_in shop web 'cat /etc/hostname > /dev/null; echo "exit $?"'); echo "  shop, another file:     cat /etc/hostname -> $r3"
case "$r1" in *137*|*Killed*) ;; *) fail "read not killed in shop" ;; esac
[ "$r2" = "exit 0" ] || fail "read blocked in other"
sleep 5
echo "  Falco still reports the open (the kill happens at the read check, after open):"
falco_since 25s | sed -E 's/ \| .*//' | grep 'Sensitive file' | sed 's/^/    /' | tail -2

banner "Part 3: admission admits, runtime decides"
$K apply -f $M/locked.yaml >/dev/null
$K -n locked wait --for=condition=Ready pod/writable pod/readonly --timeout=400s >/dev/null
set +e
priv=$($K -n locked run priv --image=busybox:1.37 --overrides='{"spec":{"containers":[{"name":"priv","image":"busybox:1.37","command":["sleep","1"],"securityContext":{"privileged":true}}]}}' 2>&1 | tail -1)
set -e
echo "  privileged pod in restricted namespace: $(echo "$priv" | cut -c1-120)"
case "$priv" in *forbidden*) ;; *) fail "privileged pod admitted" ;; esac
w=$(run_in locked writable 'cp /bin/busybox /tmp/echo && /tmp/echo dropped binary ran')
r=$(run_in locked readonly 'cp /bin/busybox /tmp/echo && /tmp/echo dropped binary ran')
echo "  restricted pod, writable root fs:  $w"
echo "  restricted pod, read-only root fs: $r"
[ "$w" = "dropped binary ran" ] || fail "writable pod did not run the binary"
case "$r" in *Read-only*) ;; *) fail "read-only pod allowed the write" ;; esac
sleep 6
falco_since 20s | grep 'not part of base image' | grep -o -E '^[0-9:.]+: [A-Za-z]+ [^|]*|k8s_pod_name=[a-z]+' | paste - - | sed 's/^/  Falco /'

banner "Part 4: quarantine a compromised pod"
PEER=$($K -n shop get pod peer -o jsonpath='{.status.podIP}')
probe() {
  $K -n shop exec web -- sh -c "a=\$(curl -s -m 3 -o /dev/null -w '%{http_code}' http://$PEER:8080/); \
    b=\$(curl -sk -m 3 -o /dev/null -w '%{http_code}' https://kubernetes.default.svc/version); echo \"peer HTTP \$a, API server HTTP \$b\"" 2>&1 | tail -1
}
before=$(probe); echo "  before: $before"
$K apply -f $M/quarantine.yaml >/dev/null
$K -n shop label pod web quarantine=true --overwrite >/dev/null
sleep 5
after=$(probe); echo "  after label quarantine=true: $after"
case "$after" in *"peer HTTP 000, API server HTTP 000"*) ;; *) fail "quarantine did not cut traffic" ;; esac
echo "  pod phase $($K -n shop get pod web -o jsonpath='{.status.phase}'); kubectl exec still works: $(run_in shop web 'echo yes')"

banner "Part 5: CIS checks with kube-bench"
$K delete job kube-bench --ignore-not-found >/dev/null
$K apply -f $M/kube-bench-job.yaml >/dev/null
$K wait --for=condition=complete job/kube-bench --timeout=600s >/dev/null
$K logs job/kube-bench > $O/kube-bench.txt
grep -E '^== Summary (master|etcd|controlplane|node|policies|total) ==' -A3 $O/kube-bench.txt | grep -E 'Summary|PASS|FAIL|WARN' \
  | paste - - - - | sed 's/^/  /'
echo "  failures:"; grep -E '^\[FAIL\]' $O/kube-bench.txt | sed -E 's/ \(Automated\)//; s/^/    /'

banner "F10 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then kind delete cluster --name f10 >/dev/null 2>&1 && echo "cluster f10 deleted"; fi
