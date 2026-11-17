# Lab: trace one request hop by hop

**Status: tested** on 2026-11-17 (Docker Desktop 29.9.3 with WSL2, kind v0.33.0, `kindest/node:v1.37.0`
with kube-proxy in nftables mode, Envoy Gateway v1.10.0, agnhost 2.61, netshoot v0.9; driven from Git
Bash on Windows 11). Setup, steps 1 to 8 and break-it exercises 1, 2, 3, 5, 7 and 8 were run and the
outputs below are real. Exercises 4, 6 and 9 were not run separately; see `LABS.md`.
**Time:** 2 to 3 hours including the break-it exercises. **Teaches:** Part B, the Life of a Request.

## Goal

Send one HTTPS request from a client outside a local Kubernetes cluster to an application pod and
observe it at every hop: name resolution, TCP, TLS, the node's entry point, the gateway proxy, the
Service translation, the pod's network namespace and the listening socket. Then break the path and
diagnose each break from its symptoms.

## What runs where

```text
 lor-client container  --->  node running Envoy : NodePort  --->  Envoy pod (Gateway)  --->  cart pod
 (stands in for the          (nftables DNAT,                      (TLS terminated,           (agnhost netexec
  browser and the cloud       conntrack)                           HTTPRoute matched)         on :8080)
  load balancer)
```

The client is a `nicolaka/netshoot` container on the same Docker network as the kind nodes, so it
reaches node IPs the way a cloud load balancer with instance targets would. There is no public DNS for
`shop.example.test`; the client pins the name to a node IP with `curl --resolve`, which is exactly the
technique you would use to aim at one hop in production.

## Prerequisites

| Tool | Version tested | Check |
|---|---|---|
| Docker (Linux, macOS, WSL2, or Docker Desktop on Windows) | 29.9.3 | `docker info` |
| kind | v0.33.0 | `kind version` |
| kubectl | v1.37 | `kubectl version --client` |
| helm | v4.3 | `helm version` |

About 4 GB of free memory and internet access to pull images.

**On Windows with Git Bash:** Git Bash rewrites arguments that look like Unix paths (`/ca.crt`,
`/etc/resolv.conf`) before passing them to `docker.exe` and `kubectl.exe`. The setup script handles
this, and `out/env` sets `MSYS_NO_PATHCONV=1` for the interactive steps. Running from a WSL2 Linux
shell avoids the issue entirely.

## Setup

```bash
make lab-request-up          # or: bash labs/02-life-of-a-request/setup.sh
source labs/02-life-of-a-request/out/env
```

`out/env` defines `$GW_NODE_IP` (the node running the Envoy pod), `$GW_NODEPORT`, `$WORKER1_IP`,
`$WORKER2_IP`, `$CART_CLUSTERIP`, `$HOST`, and two shell functions: `client <cmd>` runs a command in
the client container, and `nodeshell <node>` opens a privileged shell on a node (host network and
host PID namespace, with `tcpdump`, `conntrack` and `nsenter`).

Why `$GW_NODE_IP` matters: Envoy Gateway creates its data-plane Service with
`externalTrafficPolicy: Local`. Only the node that runs an Envoy pod answers on the NodePort; the
other node drops the connection and curl times out. That is the behaviour from chapter B4, and you
will see it in exercise 7.

## Steps

### 1. The client: one request, timed

```bash
client curl -sv --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$GW_NODE_IP" "https://$HOST:$GW_NODEPORT/hostname"
```

Real output (trimmed):

```text
* Connected to shop.example.test (172.18.0.2) port 32124 (#0)
* ALPN: offers h2
* ALPN: offers http/1.1
* SSL connection using TLSv1.3 / TLS_AES_256_GCM_SHA384
* ALPN: server accepted h2
< HTTP/2 200
cart-7dfb4d49c6-mf67v
```

Run it five times. The pod name changes: Envoy balances each request across the three pods.

Break the time down (timers are cumulative from the start):

```bash
client curl -s -o /dev/null --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$GW_NODE_IP" \
  -w 'dns=%{time_namelookup} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} total=%{time_total} http=%{http_version}\n' \
  "https://$HOST:$GW_NODEPORT/hostname"
```

```text
dns=0.000016 tcp=0.000121 tls=0.003316 ttfb=0.004075 total=0.004126 http=2
```

TCP took 0.1 ms and TLS 3 ms, almost all of it CPU for the key exchange and signature. Compare the
internet measurement in chapter B0, where the same three round trips cost 30 to 66 ms each. A local
lab teaches round-trip *counts*, not real-world timings.

### 2. DNS inside the cluster

```bash
kubectl -n shop run dns --rm -i --restart=Never --image=nicolaka/netshoot:v0.9 -- \
  sh -c 'cat /etc/resolv.conf; dig +short cart.shop.svc.cluster.local; dig +search +showsearch example.com'
```

Real output (trimmed):

```text
search shop.svc.cluster.local svc.cluster.local cluster.local
nameserver 10.96.0.10
options ndots:5
10.96.170.233
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 50371
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 12880
;; ->>HEADER<<- opcode: QUERY, status: NXDOMAIN, id: 58464
;; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 25851
example.com.		30	IN	A	104.20.23.154
```

Three NXDOMAIN answers, one per search domain, before the real answer: the `ndots:5` behaviour from
chapter B6, number 5. The TTL of 30 is CoreDNS's `cache 30` capping the answer.

### 3. TLS: what the client was shown

```bash
client sh -c "openssl s_client -connect $GW_NODE_IP:$GW_NODEPORT -servername $HOST -alpn h2,http/1.1 -CAfile /ca.crt -brief </dev/null"
client sh -c "openssl s_client -connect $GW_NODE_IP:$GW_NODEPORT -CAfile /ca.crt -brief </dev/null"
```

With SNI: `Protocol version: TLSv1.3`, `Peer certificate: CN = shop.example.test`,
`Verification: OK`, `Server Temp Key: X25519`. Without SNI: `write:errno=104`, a connection reset.
The Gateway's listener only has a certificate for `shop.example.test`, so Envoy has no filter chain
for a ClientHello without a server name and closes the connection. This is the "client sends no SNI"
failure from chapter B2.

### 4. Node entry: the NodePort and conntrack

kube-proxy's nftables rules are easiest to read with kube-proxy's own `nft` binary. (The `nft` in
netshoot v0.9 crashed with a segmentation fault on this table.)

```bash
KP=$(kubectl -n kube-system get pod -l k8s-app=kube-proxy --field-selector spec.nodeName=$GW_NODE -o name)
kubectl -n kube-system exec "$KP" -- nft list map ip kube-proxy service-nodeports
```

```text
elements = { tcp . 32124 : goto external-PUTSA5EW-envoy-gateway-system/envoy-gateway-system-public-a15a5b64/tcp/https-443,
             tcp . 30080 : goto external-UNCCPFCP-shop/cart-nodeport/tcp/http }
```

Send a request (step 1), then look at the connection-tracking entry on that node:

```bash
nodeshell "$GW_NODE"
conntrack -L -p tcp --dport <the NodePort>        # inside the node shell
```

```text
tcp 6 80 TIME_WAIT src=172.18.0.5 dst=172.18.0.2 sport=48420 dport=32124 src=10.244.2.4 dst=172.18.0.5 sport=10443 dport=48420 [ASSURED]
```

Read it left to right. Original direction: the client `172.18.0.5` to the node `172.18.0.2:32124`.
Reply direction: from the Envoy pod `10.244.2.4:10443` **to `172.18.0.5`**, the real client. The
destination was rewritten (DNAT to the pod) and the source was **not**, because the Envoy Service
uses `externalTrafficPolicy: Local`. With `Cluster` the reply would be addressed to the node instead,
which you will see in exercise 7.

### 5. The gateway proxy

```bash
kubectl -n envoy-gateway-system logs "deploy/$GW_SVC" -c envoy --tail=1
```

Real access-log line (trimmed):

```text
{"downstream_remote_address":"172.18.0.5:59418","protocol":"HTTP/2","requested_server_name":"shop.example.test",
 "response_code":200,"route_name":"httproute/shop/cart/rule/0/match/0/shop_example_test",
 "upstream_cluster":"httproute/shop/cart/rule/0","upstream_host":"10.244.2.3:8080", ...}
```

The upstream is a **pod IP**, not the ClusterIP: Envoy read the EndpointSlices and chose the pod
itself. The downstream address is the real client, preserved by the `Local` policy.

### 6. The Service layer

```bash
kubectl -n shop get endpointslices -l kubernetes.io/service-name=cart -o yaml | grep -E 'addresses|ready|serving|terminating'
kubectl -n kube-system exec "$KP" -- nft list map ip kube-proxy service-ips | grep "$CART_CLUSTERIP"
kubectl -n kube-system exec "$KP" -- nft list chain ip kube-proxy 'service-242WI43H-shop/cart/tcp/http'   # name from the line above
```

```text
10.96.170.233 . tcp . 8080 : goto service-242WI43H-shop/cart/tcp/http,
chain service-242WI43H-shop/cart/tcp/http {
        meta l4proto tcp dnat ip to numgen random mod 3 map { 0 : 10.244.1.4 . 8080, 1 : 10.244.2.2 . 8080, 2 : 10.244.2.3 . 8080 }
}
```

One map lookup finds the Service; one rule picks an endpoint at random and rewrites the destination.
Compare with the iptables illustration in chapter B4, which needs one rule per endpoint and a linear
walk of `KUBE-SERVICES`.

Then, in a node shell, call the ClusterIP from the node and read the translations:

```bash
for i in 1 2 3; do curl -s http://<CART_CLUSTERIP>:8080/hostname; echo; done
conntrack -L -d <CART_CLUSTERIP>
```

```text
tcp 6 119 TIME_WAIT src=172.18.0.2 dst=10.96.170.233 sport=32782 dport=8080 src=10.244.2.2 dst=10.244.2.1 sport=8080 dport=34527 [ASSURED]
tcp 6 119 TIME_WAIT src=172.18.0.2 dst=10.96.170.233 sport=32804 dport=8080 src=10.244.1.4 dst=172.18.0.2 sport=8080 dport=61190 [ASSURED]
```

Three connections landed on three different pods. The reply tuple shows each real backend. Traffic
from the node to a ClusterIP is also masqueraded: for a local pod the reply goes to `10.244.2.1` (the
node's address on its pod network) and the source port changed from 32782 to 34527.

### 7. Into the pod's network namespace

```bash
nodeshell "$GW_NODE"
# inside the node shell (it shares the node's PID namespace, so pod processes are visible):
PID=$(pgrep -f 'agnhost netexec' | head -1)
nsenter -t "$PID" -n ip -br addr
nsenter -t "$PID" -n ss -ltn
nsenter -t "$PID" -n ip route
ip route | grep 10.244
```

```text
eth0@if3   UP   10.244.2.2/24
LISTEN 0 4096 *:8080 *:*
default via 10.244.2.1 dev eth0
10.244.0.0/24 via 172.18.0.4 dev eth0           <- on the node: other nodes' pod ranges via their IPs
10.244.1.0/24 via 172.18.0.3 dev eth0
10.244.2.2 dev vethd97afca5 scope host          <- one /32 route per local pod veth
```

`eth0@if3`: the other end of the pod's veth is interface 3 on the node. kindnet is a routed design:
no bridge, no overlay, a `/32` per pod and a route per remote node (chapter B5). The listening socket
accepts on all addresses with an accept-queue limit of 4096.

### 8. What the application saw

```bash
client curl -s --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$GW_NODE_IP" "https://$HOST:$GW_NODEPORT/clientip"; echo
client curl -s --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$GW_NODE_IP" "https://$HOST:$GW_NODEPORT/header?key=X-Forwarded-For"; echo
```

```text
10.244.2.4:51766      <- the Envoy pod: the app's TCP peer is the proxy
172.18.0.5            <- X-Forwarded-For: the real client, added by Envoy
```

Two connections, two "client" addresses. The real client survives only because the node did not
SNAT (step 4) and Envoy wrote it into a header.

## Break-it exercises

For each: predict the symptom, run it, collect evidence with the commands above, then fix it.
`kubectl apply -f labs/02-life-of-a-request/manifests/app.yaml` restores the app.

Several exercises use a "consumer" pod inside the cluster:

```bash
kubectl -n shop run stale --image=nicolaka/netshoot:v0.9 --restart=Never -- sleep infinity
```

### 1. The shutdown race (chapter B6, number 3)

**First, try the naive version.** Run load through the gateway during a rollout:

```bash
load() { client sh -c "for i in \$(seq 1 ${1:-600}); do curl -s -o /dev/null -w '%{http_code}\n' --max-time 2 --cacert /ca.crt --resolve $HOST:$GW_NODEPORT:$GW_NODE_IP https://$HOST:$GW_NODEPORT/hostname; sleep 0.05; done | sort | uniq -c"; }
load 700 & sleep 2; kubectl -n shop rollout restart deploy/cart; wait
```

In the tested run this gave `700 200` twice, and 45,000 requests at 16-way concurrency also had
**no errors**. Envoy's statistics showed why: zero upstream connection failures, zero retries, zero
connections closed with a request in flight. In a small local cluster the endpoint update reaches the
in-cluster proxy before the kubelet sends `SIGTERM`, so Envoy never sends to a dying pod.

That is the lesson: the race exists when **some consumer learns about the removal slowly**. In
production that consumer is a cloud load balancer with IP targets (seconds to deregister), kube-proxy
in a large cluster, or a client-side balancer with a stale list.

**Now make a slow consumer and measure.** The `stale` pod plays a load balancer that never heard
about the removal: it keeps calling one pod's IP every 100 ms while that pod is deleted.

```bash
T=$(kubectl -n shop get pod -l app=cart -o jsonpath='{.items[0].metadata.name}')
IP=$(kubectl -n shop get pod "$T" -o jsonpath='{.status.podIP}')
kubectl -n shop exec stale -- sh -c "end=\$((\$(date +%s)+20)); while [ \$(date +%s) -lt \$end ]; do echo \"\$(date +%s.%N | cut -c1-14) \$(curl -s -o /dev/null -w %{http_code} --max-time 1 http://$IP:8080/hostname)\"; sleep 0.1; done" > out/timeline.txt &
sleep 3; docker exec lor-control-plane date +%s.%N; kubectl -n shop delete pod "$T" --wait=false; wait
```

Compare the printed deletion time with the timeline. Then add the fix and repeat:

```bash
kubectl -n shop patch deploy cart --type=json -p='[{"op":"add","path":"/spec/template/spec/containers/0/lifecycle","value":{"preStop":{"sleep":{"seconds":5}}}}]'
kubectl -n shop rollout status deploy/cart
```

Tested results (two runs each):

| Pod spec | Last successful response after the delete | First failure after the delete |
|---|---|---|
| No `preStop` | none | +0.5 s and +1.3 s |
| `preStop` sleep 5 s | +4.4 s and +4.2 s | +4.4 s and +5.2 s |

Without the fix, any consumer more than about half a second behind sends traffic to a pod that has
gone. With the fix, the pod keeps serving while consumers catch up. Explain why the application's
own `SIGTERM` handling and `terminationGracePeriodSeconds` still matter once the sleep ends.

### 2. No endpoints (503)

```bash
kubectl -n shop patch svc cart -p '{"spec":{"selector":{"app":"kart"}}}'
client curl -s -o /dev/null -w '%{http_code}\n' --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$GW_NODE_IP" "https://$HOST:$GW_NODEPORT/hostname"
kubectl -n shop get endpointslices -l kubernetes.io/service-name=cart -o jsonpath='{.items[*].endpoints}'
```

Tested: `503`, and the EndpointSlice's endpoint list is empty. Restore the selector: `200` again.

### 3. Bound to localhost

```bash
kubectl -n shop create deploy local-only --image=python:3.13-slim -- python -m http.server 8080 --bind 127.0.0.1
kubectl -n shop expose deploy local-only --port 8080
kubectl -n shop exec stale -- curl -sS --max-time 3 http://local-only.shop:8080/ -o /dev/null
kubectl -n shop exec deploy/local-only -- python -c "import urllib.request;print(urllib.request.urlopen('http://127.0.0.1:8080/').status)"
```

Tested: `Failed to connect ... after 0 ms: Couldn't connect to server` through the Service (a reset
came back at once: refused, not dropped), and `200` from inside the pod. Explain why `kubectl
port-forward` would also have worked. Clean up with `kubectl -n shop delete deploy,svc local-only`.

### 4. A readiness probe on the wrong port (not run in the tested pass)

```bash
kubectl -n shop patch deploy cart --type=json -p='[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/port","value":9999}]'
kubectl -n shop get pods -w
```

Predict: new pods never become Ready, the rollout stalls, and the old pods keep serving because
`maxUnavailable` protects them. Then explain what the same mistake on the liveness probe would do.

### 5. Default-deny egress kills DNS

kind's default CNI enforces NetworkPolicy (since kind v0.24).

```bash
printf 'apiVersion: networking.k8s.io/v1\nkind: NetworkPolicy\nmetadata: {name: deny-egress, namespace: shop}\nspec:\n  podSelector: {}\n  policyTypes: [Egress]\n' | kubectl apply -f -
kubectl -n shop exec stale -- sh -c 'S=$(date +%s); nslookup -timeout=2 cart; echo "after $(( $(date +%s)-S ))s"; curl -s --max-time 3 http://cart:8080/hostname || echo "curl exit $?"'
```

Tested: the lookup failed after **6 seconds** and curl exited with 28 (timeout). Nothing was refused;
packets were dropped. Fix by allowing DNS to the `kube-dns` pods and the in-namespace traffic:

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-dns-and-shop, namespace: shop}
spec:
  podSelector: {}
  policyTypes: [Egress]
  egress:
    - to:
        - namespaceSelector: {matchLabels: {kubernetes.io/metadata.name: kube-system}}
          podSelector: {matchLabels: {k8s-app: kube-dns}}
      ports: [{protocol: UDP, port: 53}, {protocol: TCP, port: 53}]
    - to:
        - podSelector: {}
EOF
```

Then delete both policies.

### 6. The `ndots` storm, counted (not run in the tested pass; step 2 shows the behaviour)

Turn on CoreDNS query logging, make one external request, and count what CoreDNS received:

```bash
kubectl -n kube-system get cm coredns -o yaml > out/coredns-backup.yaml
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | sed 's/^\(\s*\)errors/\1errors\n\1log/' > out/Corefile
kubectl -n kube-system create cm coredns --from-file=Corefile=out/Corefile --dry-run=client -o yaml | kubectl apply -f -
sleep 40
kubectl -n shop exec stale -- curl -s -o /dev/null --max-time 5 https://example.com
kubectl -n kube-system logs -l k8s-app=kube-dns --since=1m | grep -c example.com
```

Predict the count, then repeat with `https://example.com.` (trailing dot). Restore with
`kubectl apply -f out/coredns-backup.yaml`.

### 7. `externalTrafficPolicy`: Cluster vs Local

```bash
for n in "$WORKER1_IP" "$WORKER2_IP"; do client curl -s --max-time 3 "http://$n:30080/clientip"; echo; done
kubectl -n shop patch svc cart-nodeport -p '{"spec":{"externalTrafficPolicy":"Local"}}'
kubectl -n shop scale deploy cart --replicas=1 && kubectl -n shop rollout status deploy/cart
kubectl -n shop get pods -l app=cart -o wide      # wait until only one pod is listed
for n in "$WORKER1_IP" "$WORKER2_IP"; do client curl -s --max-time 3 "http://$n:30080/clientip" || echo "timeout via $n"; echo; done
```

Tested:

```text
Cluster via 172.18.0.2: 172.18.0.2:32792      <- SNAT to the node that received it
Cluster via 172.18.0.3: 10.244.1.1:38493      <- SNAT to that node's pod-network address
Local via 172.18.0.2: timeout                  <- this node has no cart pod: dropped
Local via 172.18.0.3: 172.18.0.5:44992         <- real client IP preserved
```

Two details found while testing:

- **Wait for terminating pods to go.** Immediately after scaling down, the node without a *ready*
  pod still answered, because its old pod was in its `preStop` window (`ready=false serving=true
  terminating=true`) and `Local` falls back to local endpoints that are terminating but still
  serving. Scaling to zero and testing during the window shows the same thing.
- **`healthCheckNodePort` is empty** for `type: NodePort`. It is only allocated for
  `type: LoadBalancer` with `Local`, because only a cloud load balancer uses it.

Restore `Cluster` and three replicas.

### 8. An MTU black hole

Narrow the path into the `stale` pod and hide the ICMP message that would report it:

```bash
NODE=$(kubectl -n shop get pod stale -o jsonpath='{.spec.nodeName}'); IP=$(kubectl -n shop get pod stale -o jsonpath='{.status.podIP}')
nodeshell "$NODE"
# inside the node shell (replace <IP>):
VETH=$(ip -o route get <IP> | sed -n 's/.* dev \([^ ]*\).*/\1/p')
ip link set "$VETH" mtu 1200
iptables -I OUTPUT -p icmp --icmp-type fragmentation-needed -j DROP
```

From another terminal:

```bash
kubectl -n shop exec stale -- curl -s --max-time 5 http://cart:8080/hostname; echo
kubectl -n shop exec stale -- sh -c 'curl -s --max-time 5 "http://cart:8080/echo?msg=$(head -c 6000 /dev/zero | tr "\0" x)" | wc -c'
```

Tested: the small request returned a pod name; the 6,000-byte response delivered **0 bytes** and
timed out. Remove the `iptables` rule (`-D` instead of `-I`) and repeat: `6000` bytes arrive, although
the MTU is still 1200, because path MTU discovery works once the ICMP message gets through. Restore
the MTU to 1500.

### 9. conntrack, observed (observation only)

```bash
nodeshell "$GW_NODE"
conntrack -C ; sysctl net.netfilter.nf_conntrack_max ; conntrack -S
conntrack -L -p udp --dport 53 | head
```

Observation only on purpose: kind nodes share your machine's kernel and `nf_conntrack_max` is global,
so exhausting it would affect the host. Compute instead: at the entries per DNS lookup you see and a
30-second UDP timeout, how many lookups per second would fill this table?

## Verification

```bash
kubectl -n gateway-system get gateway public -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}'   # True
kubectl -n shop get endpointslices -l kubernetes.io/service-name=cart -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} ready={.conditions.ready}{"\n"}{end}'
```

## Teardown

```bash
make lab-request-down          # or: bash labs/02-life-of-a-request/teardown.sh
```

## What you should now be able to explain

- How many TCP connections one request used, and which component terminated each.
- Why the gateway's upstream address is a pod IP and not the ClusterIP.
- How to read a conntrack entry's reply tuple, and how it shows whether SNAT happened.
- What kube-proxy's nftables rules look like, and why one map lookup replaced a linear rule walk.
- Where the client's IP is lost and the two ways it was kept here.
- Why a rollout in a small cluster may show no errors, and why a slow consumer makes the `preStop`
  delay essential.
- Why a NetworkPolicy drop looks like a timeout and a missing listener looks like a refusal.
- Why an MTU problem breaks large responses and not small ones, and why allowing ICMP fixes it.
