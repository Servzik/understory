#!/usr/bin/env bash
# C15 lab: NetworkPolicy on kindnet and on Cilium.
#
#   Part 1  kindnet: default deny in both directions, then DNS and app allows
#   Part 2  Two policies that do nothing useful: a namespace label that does not exist, an "egress lockdown"
#           that only isolates ingress
#   Part 3  An established connection when policy stops allowing it: kindnet against Cilium
#   Part 4  Cilium beyond the API: L7 HTTP rules, FQDN egress, an explicit deny that beats an allow
#
# Needs: Docker, kind, kubectl, helm, internet (images, the Cilium chart, example.com/.org). About 12 minutes.
# KEEP=1 keeps the clusters c15 and c15-cilium.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$HERE"
export MSYS_NO_PATHCONV=1
CILIUM=1.20.4
mkdir -p out
export HELM_REPOSITORY_CONFIG="$PWD/out/c15-helm-repos.yaml" HELM_REPOSITORY_CACHE="$PWD/out/c15-helm-cache"
banner() { printf '\n========== %s ==========\n' "$*"; }
fail() { echo "UNEXPECTED: $*" >&2; exit 1; }
cluster() { # cluster <name> <config>
  for i in 1 2 3; do kind get clusters | grep -qx "$1" && return 0; kind create cluster --config "$2" --wait 0s >/dev/null 2>&1 && return 0; sleep 10; done
  fail "could not create $1"
}
apps() { # apps <kubectl>
  $1 apply -f c15-apps.yaml >/dev/null
  $1 -n c15 wait --for=condition=Ready pod/web pod/client --timeout=600s >/dev/null
  $1 -n other wait --for=condition=Ready pod/client --timeout=600s >/dev/null
}
code() { # code <kubectl> <ns> <url>: HTTP status and curl exit code from that namespace's client
  $1 -n "$2" exec client -- sh -c "curl -s -m 4 -o /dev/null -w '%{http_code}' '$3'; echo \" (exit \$?)\""
}
established() { # established <kubectl>: lines received before and 15 s after port 9000 leaves the allow
  local K=$1 n1 n2
  # start the stream, and restart it until lines arrive (the first connection can race policy programming)
  for try in 1 2 3 4 5; do
    $K -n c15 exec client -- sh -c 'nohup sh -c "i=0; while true; do i=\$((i+1)); echo line-\$i; sleep 1; done | nc web 9000" >/dev/null 2>&1 &'
    sleep 6; n1=$($K -n c15 logs web -c lines | wc -l)
    [ "$n1" -ge 3 ] && break
  done
  [ "$n1" -ge 3 ] || fail "the stream to web:9000 never started"
  $K -n c15 patch netpol web-from-c15 --type=json -p '[{"op":"replace","path":"/spec/ingress/0/ports","value":[{"port":8080}]}]' >/dev/null
  sleep 15; n2=$($K -n c15 logs web -c lines | wc -l)
  local nw; nw=$($K -n c15 exec client -- sh -c 'echo probe | nc -w 3 web 9000 >/dev/null 2>&1; echo $?')
  echo "$n1 $n2 $nw"
}

banner "Part 1: kindnet, default deny and allows"
cluster c15 c15-kind.yaml
K="kubectl --context kind-c15"
$K wait --for=condition=Ready node --all --timeout=300s >/dev/null
apps "$K"
WEBIP=$($K -n c15 get pod web -o jsonpath='{.status.podIP}')
# the Service can answer "connection refused" for a few seconds after the pod turns Ready (endpoints not yet
# programmed; seen in one run), so wait for a 200 before testing policies
for i in $(seq 1 30); do base=$(code "$K" c15 http://web.c15:8080/hostname); case "$base" in 200*) break ;; esac; sleep 2; done
case "$base" in 200*) ;; *) fail "baseline request failed: $base" ;; esac
echo "  no policy:    c15->web $(code "$K" c15 http://web.c15:8080/hostname)  other->web $(code "$K" other http://web.c15:8080/hostname)  c15->internet $(code "$K" c15 http://example.com/)"
awk 'BEGIN{RS="---\n"} NR==1' c15-policies.yaml | $K apply -f - >/dev/null; sleep 4
d1=$(code "$K" c15 http://web.c15:8080/hostname); d2=$(code "$K" c15 "http://$WEBIP:8080/hostname")
echo "  deny only:    c15->web by name $d1  by pod IP $d2"
$K apply -f c15-policies.yaml >/dev/null; sleep 4
a1=$(code "$K" c15 http://web.c15:8080/hostname); a2=$(code "$K" c15 http://example.com/); a3=$(code "$K" other http://web.c15:8080/hostname)
echo "  with allows:  c15->web $a1  c15->internet $a2  other->web $a3"
case "$d1$d2" in *200*) fail "deny-all allowed traffic" ;; esac
case "$a1" in 200*) ;; *) fail "allowed path blocked" ;; esac
case "$a2$a3" in *200*) fail "a path that should be blocked worked" ;; esac

banner "Part 2: policies that do nothing useful"
$K apply -f c15-mistakes.yaml >/dev/null; sleep 4
m1=$(code "$K" other http://web.c15:8080/hostname)
echo "  allow from namespaceSelector name=other: other->web $m1 (namespace labels: $($K get ns other -o jsonpath='{.metadata.labels}'))"
m2=$(code "$K" other http://example.com/)
echo "  'lockdown' with only ingress rules: other client ->internet $m2, stored policyTypes $($K -n other get netpol lockdown-client -o jsonpath='{.spec.policyTypes}')"
case "$m1" in 200*) fail "wrong label matched" ;; esac
case "$m2" in 200*) ;; *) fail "ingress-only lockdown blocked egress" ;; esac

banner "Part 3: an established connection when the allow is removed"
read -r k1 k2 kn < <(established "$K")
echo "  kindnet: lines before $k1, 15 s after removing port 9000: $k2; new connection exit $kn"

cluster c15-cilium c15-cilium-kind.yaml
C="kubectl --context kind-c15-cilium"
if ! helm --kube-context kind-c15-cilium -n kube-system status cilium >/dev/null 2>&1; then
  # one operator replica: the chart's default of two cannot be scheduled on a single node, and helm --wait would hang
  for i in 1 2 3; do
    helm --kube-context kind-c15-cilium install cilium cilium --repo https://helm.cilium.io --version $CILIUM -n kube-system \
      --set ipam.mode=kubernetes --set routingMode=tunnel --set tunnelProtocol=vxlan --set image.pullPolicy=IfNotPresent \
      --set operator.replicas=1 --wait --timeout 8m >out/c15-cilium-helm.log 2>&1 && break
    helm --kube-context kind-c15-cilium -n kube-system uninstall cilium >/dev/null 2>&1 || true
    [ $i = 3 ] && fail "cilium install"; sleep 5
  done
fi
$C wait --for=condition=Ready node --all --timeout=300s >/dev/null
apps "$C"
for i in $(seq 1 30); do case "$(code "$C" c15 http://web.c15:8080/hostname)" in 200*) break ;; esac; sleep 2; done
$C apply -f c15-policies.yaml >/dev/null; sleep 6
read -r c1 c2 cn < <(established "$C")
echo "  Cilium $CILIUM: lines before $c1, 15 s after removing port 9000: $c2; new connection exit $cn"
[ "$k1" -ge 3 ] && [ "$c1" -ge 3 ] || fail "a stream did not start"
[ "$k2" -gt "$k1" ] || fail "kindnet cut the established connection"
[ "$c2" -le $((c1 + 1)) ] || fail "Cilium kept the established connection"

banner "Part 4: Cilium policies beyond the NetworkPolicy API"
$C -n c15 delete netpol --all >/dev/null
csplit -s -z -f out/cnp- c15-cilium-policies.yaml '/^---$/' '{*}'
$C apply -f out/cnp-00 -f out/cnp-01 >/dev/null; sleep 10
l1=$(code "$C" c15 http://web.c15:8080/hostname); l2=$(code "$C" c15 'http://web.c15:8080/echo?msg=x'); l3=$(code "$C" other http://web.c15:8080/hostname)
echo "  L7 rule (GET /hostname only): c15 GET /hostname $l1  c15 GET /echo $l2  other GET /hostname $l3"
f1=$(code "$C" c15 http://example.com/); f2=$(code "$C" c15 http://example.org/)
echo "  FQDN egress (example.com only): example.com $f1  example.org $f2"
$C apply -f out/cnp-02 >/dev/null; sleep 10
x1=$(code "$C" other http://web.c15:8080/hostname); x2=$(code "$C" c15 http://web.c15:8080/hostname)
echo "  plus ingressDeny for namespace other: other $x1  c15 $x2"
case "$l1|$l2|$l3|$f1|$f2|$x1|$x2" in
  200*"|403"*"|200"*"|200"*"|000"*"|000"*"|200"*) ;;
  *) fail "Cilium policy results differ from expected" ;;
esac
banner "C15 lab: all results as expected"
if [ "${KEEP:-0}" != 1 ]; then
  for c in c15 c15-cilium; do for i in 1 2 3; do kind delete cluster --name $c >/dev/null 2>&1 && { echo "cluster $c deleted"; break; }; sleep 5; done; done
fi
