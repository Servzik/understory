# Lab: trace one request hop by hop

**Status:** untested. Written against the documented behaviour of the versions below and checked
against each tool's `--help` and the Envoy Gateway CRDs, but not yet run end to end. `LABS.md` in the
repository root is updated when it is. **Time:** 2 to 3 hours including the break-it exercises.
**Teaches:** Part B, the Life of a Request.

## Goal

Send one HTTPS request from a client outside a local Kubernetes cluster to an application pod and
observe it at every hop: name resolution, TCP, TLS, the node's entry point, the gateway proxy, the
Service translation, the pod's network namespace and the listening socket. Then break the path nine
ways and diagnose each break from its symptoms.

## What runs where

```text
 lor-client container  --->  lor-worker node : NodePort  --->  Envoy pod (Gateway)  --->  cart pod
 (stands in for the          (nftables DNAT,                    (TLS terminated,            (agnhost netexec
  browser and the cloud       conntrack)                         HTTPRoute matched)          on :8080)
  load balancer)
```

The client is a `nicolaka/netshoot` container attached to the same Docker network as the kind
nodes, so it reaches node IPs the way a cloud load balancer with instance targets would. There is no
public DNS for `shop.example.test`; the client pins the name to a node IP with `curl --resolve`,
which is exactly the technique you would use to aim at one hop in production.

## Prerequisites

| Tool | Version written for | Check |
|---|---|---|
| Docker (Linux, macOS, or WSL2 on Windows) | any current | `docker info` |
| kind | v0.33.0 | `kind version` |
| kubectl | v1.37 | `kubectl version --client` |
| helm | v4 | `helm version` |

About 4 GB of free memory. Internet access to pull images. Images used: `kindest/node:v1.37.0`,
`registry.k8s.io/e2e-test-images/agnhost:2.61`, `nicolaka/netshoot:v0.9`, Envoy Gateway v1.10.0.

## Setup

```bash
make lab-request-up          # or: bash labs/02-life-of-a-request/setup.sh
source labs/02-life-of-a-request/out/env
```

`out/env` defines `$GW_NODEPORT`, `$WORKER1_IP`, `$WORKER2_IP`, `$CART_CLUSTERIP`, `$HOST`, and two
shell functions: `client <cmd>` runs a command in the client container, and `nodeshell <node>` opens
a privileged debugging shell on a node (host network and host PID namespace, with `tcpdump`,
`conntrack`, `nft` and `nsenter` available).

## Steps

### 1. The client: one request, timed

```bash
client curl -sv --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$WORKER1_IP" \
  "https://$HOST:$GW_NODEPORT/hostname"
```

Expected: a TLS 1.3 handshake, `ALPN: server accepted h2` (or `http/1.1`), `HTTP/2 200`, and a body
that is a pod name such as `cart-6c9f8d7b5d-2xk4q`. Run it five times; the pod name changes because
each new connection may land on a different pod.

Now break the time down. The timers are cumulative from the start of the command:

```bash
client curl -s -o /dev/null --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$WORKER1_IP" \
  -w 'dns=%{time_namelookup} tcp=%{time_connect} tls=%{time_appconnect} ttfb=%{time_starttransfer} total=%{time_total}\n' \
  "https://$HOST:$GW_NODEPORT/hostname"
```

Expected: `dns` near zero (the name is pinned), `tcp` well under a millisecond on a local bridge, and
`tls` a few milliseconds of mostly CPU. Compare with the internet measurement in chapter B0: the
round trips are the same in number and tiny in cost here, which is why lab latency teaches you about
round-trip *counts*, not real-world timings.

### 2. DNS inside the cluster

```bash
kubectl -n shop run dns --rm -it --restart=Never --image=nicolaka/netshoot:v0.9 -- bash
# inside the pod:
cat /etc/resolv.conf                       # search path and ndots:5
dig +short cart.shop.svc.cluster.local     # the ClusterIP
dig +search +showsearch cart               # watch the search path expand a short name
dig +search +showsearch example.com        # an external name walks the whole search path first
exit
```

Expected: `+showsearch` prints an NXDOMAIN for each search-domain attempt before the final answer
for `example.com`. Count them. That is the `ndots:5` behaviour from chapter B6, number 5.

### 3. TLS: what the client was shown

```bash
client sh -c "openssl s_client -connect $WORKER1_IP:$GW_NODEPORT -servername $HOST -alpn h2,http/1.1 -CAfile /ca.crt -brief </dev/null"
client sh -c "openssl s_client -connect $WORKER1_IP:$GW_NODEPORT -CAfile /ca.crt -brief </dev/null"
```

Expected: the first succeeds with `Verification: OK` and `CN=shop.example.test`. The second omits
SNI. Note what the gateway does when it cannot tell which certificate you want: Envoy has no
listener filter chain for a missing server name, so the handshake fails. This is the "client sends
no SNI" failure from chapter B2.

### 4. Node entry: the NodePort and conntrack

```bash
nodeshell lor-worker
# inside the node shell:
nft list table ip kube-proxy | grep -n "$GW_NODEPORT"   # paste the number if the variable is not set here
nft list chain ip kube-proxy nodeports 2>/dev/null || nft list table ip kube-proxy | less
conntrack -L -p tcp --dport "$GW_NODEPORT" 2>/dev/null | head
```

Run the request from step 1 again in another terminal while watching
`conntrack -E -p tcp --dport <nodeport>` in the node shell. Expected: a `[NEW]` event whose reply
direction shows an Envoy pod IP, then `[UPDATE]` events as the connection moves through states. The
reply tuple is how you see where the DNAT sent the connection.

Questions to answer from what you see: which chain did the packet traverse? Was the source rewritten
(look at the reply tuple's destination)? Why? (Answer: `externalTrafficPolicy: Cluster` on the Envoy
Service, chapter B4.)

### 5. The gateway proxy

```bash
kubectl -n envoy-gateway-system get pods -o wide
kubectl -n envoy-gateway-system logs "deploy/${GW_SVC}" -c envoy --tail=5
```

Expected: one JSON or text access-log line per request with the upstream host chosen (a cart pod IP
and port 8080), the response code and durations. If the deployment name differs from the Service
name, find it with `kubectl -n envoy-gateway-system get deploy`.

Note the upstream address: it is a **pod IP**, not the ClusterIP. Envoy read the EndpointSlices and
balanced per request itself.

### 6. The Service layer

```bash
kubectl -n shop get endpointslices -l kubernetes.io/service-name=cart -o yaml | grep -E 'addresses|ready|serving|terminating'
kubectl -n shop run probe --rm -it --restart=Never --image=nicolaka/netshoot:v0.9 -- \
  sh -c 'for i in 1 2 3 4 5 6; do curl -s http://cart.shop:8080/hostname; echo; done'
```

Then, in a node shell on whichever node the `probe` pod ran:

```bash
nft list table ip kube-proxy | grep -A3 "$CART_CLUSTERIP"
conntrack -L -d "$CART_CLUSTERIP" 2>/dev/null
```

Expected: the ClusterIP appears in the `service-ips` verdict map, pointing at a per-Service chain
that picks one of three endpoints. The conntrack entries show the original destination
`$CART_CLUSTERIP:8080` and a reply source that is a pod IP.

### 7. Into the pod's network namespace

```bash
kubectl -n shop get pods -o wide                 # pick a pod and note its node
nodeshell lor-worker                             # the node that runs it
# inside the node shell (it shares the node's PID namespace, so pod processes are visible):
PID=$(pgrep -f 'agnhost netexec' | head -1)
nsenter -t "$PID" -n ip addr                     # eth0@ifNN: NN is the host-side veth's index
nsenter -t "$PID" -n ss -ltn                     # the listening socket: *:8080, Recv-Q and Send-Q
ip -o link | grep "^NN:"                         # replace NN; this is the host end of the veth
tcpdump -ni <host-veth> 'tcp port 8080' -c 20    # then send a request from step 1
```

Expected: the pod's `eth0` has the pod IP; `ss -ltn` shows `LISTEN 0 4096 *:8080` (the accept queue
limit is the last of those numbers); the capture shows the SYN from the Envoy pod's IP.

### 8. What the application saw

```bash
client curl -s --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$WORKER1_IP" "https://$HOST:$GW_NODEPORT/clientip"; echo
client curl -s --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$WORKER1_IP" "https://$HOST:$GW_NODEPORT/header?key=X-Forwarded-For"; echo
docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' lor-client
```

Expected: `/clientip` shows an **Envoy pod IP**, because Envoy opened its own connection.
`X-Forwarded-For` shows the address Envoy received the connection from. Compare it with the client
container's IP. If they differ, the node SNATed the connection on the way to Envoy (step 4), and
the real client address was lost before any HTTP header could carry it. That is the whole of the
client-IP problem in one experiment.

## Break-it exercises

For each: predict the symptom before you run it, run it, collect evidence with the commands from the
steps above, then apply the fix. Undo every break before the next one (`kubectl apply -f
labs/02-life-of-a-request/manifests/app.yaml` restores the app).

A load loop used by several exercises (run it from the client container):

```bash
load() { client sh -c "for i in \$(seq 1 ${1:-600}); do curl -s -o /dev/null -w '%{http_code}\n' --max-time 2 --cacert /ca.crt --resolve $HOST:$GW_NODEPORT:$WORKER1_IP https://$HOST:$GW_NODEPORT/hostname; sleep 0.05; done | sort | uniq -c"; }
```

### 1. The shutdown race (chapter B6, number 3)

```bash
load 600 &                                   # about 30 s of traffic
kubectl -n shop rollout restart deploy/cart
wait
```

Predict: a handful of non-200 codes (`502`, `503` or `000` for a client timeout). Then fix it:

```bash
kubectl -n shop patch deploy cart --type=json -p='[
  {"op":"add","path":"/spec/template/spec/containers/0/lifecycle","value":{"preStop":{"sleep":{"seconds":5}}}},
  {"op":"replace","path":"/spec/template/spec/containers/0/args","value":["netexec","--http-port=8080","--delay-shutdown=5"]}
]'
kubectl -n shop rollout status deploy/cart
load 600 & kubectl -n shop rollout restart deploy/cart; wait
```

Expected after the fix: all 200s. Explain why both the `preStop` sleep and the application's own
shutdown delay matter, and what `terminationGracePeriodSeconds` must exceed.

### 2. No endpoints (503)

```bash
kubectl -n shop patch svc cart -p '{"spec":{"selector":{"app":"kart"}}}'
client curl -s -o /dev/null -w '%{http_code}\n' --cacert /ca.crt --resolve "$HOST:$GW_NODEPORT:$WORKER1_IP" "https://$HOST:$GW_NODEPORT/hostname"
kubectl -n shop get endpointslices -l kubernetes.io/service-name=cart
```

Predict the status code and what the EndpointSlice contains. Fix by restoring the selector.

### 3. Bound to localhost

```bash
kubectl -n shop create deploy local-only --image=python:3.13-slim -- python -m http.server 8080 --bind 127.0.0.1
kubectl -n shop expose deploy local-only --port 8080
kubectl -n shop run t --rm -it --restart=Never --image=nicolaka/netshoot:v0.9 -- curl -sv --max-time 3 http://local-only.shop:8080/
kubectl -n shop port-forward deploy/local-only 18080:8080 &  curl -s localhost:18080/ | head -3; kill %1
```

Predict: refused through the Service, works through port-forward. Explain why from where each
connection originates (chapter B5). Clean up with `kubectl -n shop delete deploy,svc local-only`.

### 4. A readiness probe on the wrong port

```bash
kubectl -n shop patch deploy cart --type=json -p='[{"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/httpGet/port","value":9999}]'
kubectl -n shop get pods -w                    # Ctrl-C after a minute
kubectl -n shop rollout status deploy/cart --timeout=60s
```

Predict: new pods never become Ready, the rollout stalls, and the old pods keep serving because
`maxUnavailable` protects them. Then explain what would have happened with the same mistake on the
liveness probe instead. Restore the manifest.

### 5. Default-deny egress kills DNS

kind's default CNI enforces NetworkPolicy (since kind v0.24).

```bash
cat <<'EOF' | kubectl apply -f -
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny-egress, namespace: shop}
spec:
  podSelector: {}
  policyTypes: [Egress]
EOF
kubectl -n shop run t --rm -it --restart=Never --image=nicolaka/netshoot:v0.9 -- sh -c 'time nslookup cart; curl -s --max-time 3 http://cart:8080/hostname || echo FAILED'
```

Predict: the lookup hangs and times out rather than failing fast. Fix by allowing DNS and the
in-namespace traffic:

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

### 6. The `ndots` storm, counted

Turn on CoreDNS query logging, generate one external lookup, and count what CoreDNS received:

```bash
kubectl -n kube-system get cm coredns -o yaml > out/coredns-backup.yaml
kubectl -n kube-system get cm coredns -o jsonpath='{.data.Corefile}' | sed 's/^\(\s*\)errors/\1errors\n\1log/' > out/Corefile
kubectl -n kube-system create cm coredns --from-file=Corefile=out/Corefile --dry-run=client -o yaml | kubectl apply -f -
sleep 40                                                       # the reload plugin picks the change up
kubectl -n shop run t --rm -it --restart=Never --image=nicolaka/netshoot:v0.9 -- curl -s -o /dev/null --max-time 5 https://example.com
kubectl -n kube-system logs -l k8s-app=kube-dns --since=1m | grep -c example.com
```

Predict the count before you run it. Then repeat with `https://example.com.` (trailing dot) and
compare. Restore with `kubectl apply -f out/coredns-backup.yaml`.

### 7. `externalTrafficPolicy`: Cluster vs Local

```bash
for n in "$WORKER1_IP" "$WORKER2_IP"; do client curl -s --max-time 3 "http://$n:30080/clientip"; echo; done
kubectl -n shop patch svc cart-nodeport -p '{"spec":{"externalTrafficPolicy":"Local"}}'
kubectl -n shop scale deploy cart --replicas=1 && kubectl -n shop rollout status deploy/cart
kubectl -n shop get pods -o wide
for n in "$WORKER1_IP" "$WORKER2_IP"; do client curl -s --max-time 3 "http://$n:30080/clientip" || echo "timeout via $n"; echo; done
```

Predict: with `Cluster` the pod sees a node address; with `Local` it sees the client container's
real IP, and the node without a local pod does not answer at all. Look at
`kubectl -n shop get svc cart-nodeport -o yaml` for the `healthCheckNodePort` a cloud load balancer
would use to avoid that node. Restore `Cluster` and three replicas.

### 8. An MTU black hole

Make the path into one pod narrower and hide the ICMP message that would report it:

```bash
kubectl -n shop run big --image=nicolaka/netshoot:v0.9 -- sleep infinity
kubectl -n shop get pod big -o wide                       # note its node and IP
nodeshell <that-node>
# inside the node shell:
VETH=$(ip -o route get <big-pod-ip> | sed -n 's/.* dev \([^ ]*\).*/\1/p'); echo "$VETH"
ip link set "$VETH" mtu 1200
iptables -I OUTPUT -p icmp --icmp-type fragmentation-needed -j DROP
```

From another terminal:

```bash
kubectl -n shop exec big -- curl -s --max-time 5 http://cart:8080/hostname; echo
kubectl -n shop exec big -- sh -c 'curl -s --max-time 5 "http://cart:8080/echo?msg=$(head -c 6000 /dev/zero | tr "\0" x)" | wc -c || echo HUNG'
```

Predict: the small request works and the large response hangs. Explain why the handshake succeeds
and why the server keeps retransmitting. Remove the `iptables` rule (`-D` instead of `-I`), retry,
and explain why it now works even though the MTU is still 1200. Delete the `big` pod.

### 9. conntrack, observed (observation only)

```bash
nodeshell lor-worker
# inside:
conntrack -C                     # entries in use
sysctl net.netfilter.nf_conntrack_max
conntrack -S                     # per-CPU counters; note insert_failed and drop
conntrack -L -p udp --dport 53 | head     # DNS "connections": each lookup leaves an entry for about 30 s
```

This one is observation only, on purpose. kind nodes are containers that share your machine's
kernel, and `nf_conntrack_max` is a global setting, so shrinking it to cause exhaustion would affect
your laptop rather than the lab. Instead, compute: at the measured entries per DNS lookup and a
30-second UDP timeout, how many lookups per second would fill this table?

## Verification

You have finished when you can, without notes, point at the output of each step and say which hop it
came from, what state that hop holds, and what it did to the addresses.

```bash
kubectl -n gateway-system get gateway public -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}'   # True
kubectl -n shop get endpointslices -l kubernetes.io/service-name=cart -o jsonpath='{range .items[*].endpoints[*]}{.addresses[0]} ready={.conditions.ready}{"\n"}{end}'
```

## Teardown

```bash
make lab-request-down          # or: bash labs/02-life-of-a-request/teardown.sh
```

## What you should now be able to explain

- How many TCP connections one request used here, and which component terminated each.
- Why the gateway's upstream address is a pod IP and not the ClusterIP.
- What a conntrack entry's reply tuple tells you, and why only the first packet is translated.
- Where and why the client's IP was lost, and the two ways to keep it.
- Why a rollout drops requests without a `preStop` delay, and why the delay fixes it.
- Why a NetworkPolicy drop looks like a timeout and a missing listener looks like a refusal.
- Why one external lookup turns into many DNS queries.
- Why an MTU problem breaks large responses and not small ones.
