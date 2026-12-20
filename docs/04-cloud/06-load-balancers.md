# D6 Load balancers: ALB, NLB, GWLB

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-12-01
**Prerequisites:** [D1](01-vpc-design.md) (subnets, security groups, NACLs and ephemeral ports), [D5](05-eks.md)
(IP targets for pods); [A11](../01-foundations/11-tcp.md) (TCP connections, resets); [G14](../07-observability-sre/14-reliability-patterns.md)
(timeouts and retries).

**Progress**

- [ ] I can choose between an ALB, an NLB and a GWLB, and between instance, IP, Lambda and ALB targets
- [ ] I can explain what makes an ALB return 502, 503 and 504, and fail open
- [ ] I can say how a target learns the client's address behind each load balancer
- [ ] I can set health checks, deregistration delay, slow start and cross-zone load balancing deliberately
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Every request into an AWS service passes a load balancer, and its settings decide what users see when something
behind it is slow, dying or being replaced: a 502 during every deployment, a 504 at exactly 60 seconds, a client
address that is always the load balancer's, one target in a small AZ taking three times its share (practice).
Interviewers ask "ALB or NLB?", "instance or IP targets?", "why 502 against 503 against 504?" and "how does client IP
preservation work?". The lab has no AWS account (`DECISIONS.md` D-016): it plans all three load balancer types with
the real AWS provider and checks which documented constraints plan enforces; it reproduces the mechanisms behind the
status codes, client addresses and draining with HAProxy on a private Docker network, as a labelled analogue whose
results are compared with AWS's documentation; and it computes cross-zone shares from the documented rule.

## Mental model

```text
 ALB   layer 7 (HTTP, HTTPS, gRPC, WebSockets): listeners, rules (host, path, header), target groups of instance,
       ip or lambda targets; terminates connections, adds X-Forwarded-For/-Proto/-Port; idle timeout 60 s by default;
       cross-zone always on at the load balancer (can be turned off per target group); in at least two AZs
 NLB   layer 4 (TCP, UDP, TLS, QUIC): instance, ip or alb targets; client IP preservation (default on except ip
       targets with TCP or TLS) or PROXY protocol v2; TCP idle timeout 350 s; cross-zone off by default
 GWLB  layer 3: transparent bump-in-the-wire to appliance fleets (firewalls, IDS) over GENEVE on port 6081, flow
       stickiness by 5-tuple; reached through Gateway Load Balancer endpoints (D2)
 target group   health checks, deregistration delay (300 s default, 0-3600), slow start (ALB), algorithm (round
                robin, least outstanding requests, weighted random), stickiness, cross-zone
 ALB 502  the target reset or closed the connection, answered garbage, or was deregistered mid-request
 ALB 503  no registered targets (all unhealthy is NOT a 503: the load balancer fails open)
 ALB 504  no connection within 10 s, or no response within the idle timeout
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d6.sh` in `labs/20-cloud`) plans `tf/lb` with Terraform 1.17.1 and
the AWS provider 6.74.0 (`d6.py` reads the plans and does the cross-zone arithmetic), then runs HAProxy 3.2.9 in front
of three Python backends (`net/d6-backend.py`, `net/d6-haproxy.cfg`) on an internal Docker network. HAProxy is not an
ALB: each analogue result below sits next to what AWS documents. Figures are from runs 4 and 5 (6 checks, all passed in
each); the lab page lists what the earlier runs taught.

### Choosing a load balancer and a target type (documentation, planned)

An **ALB** works at the request level: it terminates the client's connection, routes by host, path or header to target
groups, and opens its own connections to targets. Targets can be instances, IP addresses (as for EKS pods, D5) or
Lambda functions. An **NLB** works at the connection level for TCP, UDP, TLS and QUIC, with instance, IP or ALB targets
(an ALB behind an NLB gives static addresses in front of layer-7 routing). A **GWLB** forwards packets to a fleet of
appliances over GENEVE on port 6081, with flow stickiness by 5-tuple by default, so that firewalls see both directions
of a flow.

The lab planned one of each with dummy credentials (an ALB with an IP target group, round robin and slow start; an
NLB with client IP preservation and PROXY protocol v2 and cross-zone on; a GWLB with a GENEVE target group): 9
resources. Then it tried four documented constraints:

```text
deregistration delay 4000 s: exit code 1: expected deregistration_delay to be at between (0) and (3600), got 4000
ALB in one subnet: exit code 2 (subnets planned: 1)          AWS: at least two Availability Zone subnets
least outstanding requests with slow start: exit code 2       AWS: the algorithm cannot be used with slow start
slow start on the NLB's TCP target group: exit code 2         not among an NLB target group's attributes
```

The provider checks ranges it knows; the rest reaches AWS's API, or a review.

### 502, 503 and 504 (documentation, measured analogue)

AWS's troubleshooting page for ALBs lists the causes:

- **502 Bad Gateway**: the target reset the connection or closed it while a request was outstanding (check that the
  target's keep-alive timeout is longer than the load balancer's idle timeout), the response was malformed or its
  headers exceeded 32 K, the deregistration delay ran out during a request, a TLS handshake to the target failed, or a
  Lambda target failed.
- **503 Service Unavailable**: the target groups have no registered targets (or none in use).
- **504 Gateway Timeout**: no connection to the target within 10 seconds, no response within the idle timeout, a
  network ACL blocking the return path on ephemeral ports (D1), or a `Content-Length` larger than the body.

And the case that surprises people: when **every** target fails its health checks, an ALB **fails open** and sends
requests to all of them; an NLB does the same, and also fails open with an empty target group. A 503 is not the
symptom of "all targets unhealthy".

The analogue, HAProxy with a 3-second server timeout in front of three backends:

```text
/ok: 200; target slower than the 3 s server timeout: 504 after 3.0 s; target resets the connection: 502;
malformed response: 502
every target failing its health check: 503 (an ALB fails open instead); no target in service: 503
```

The mechanisms match AWS's list for 502 and 504; the difference is the failing-open rule. A 504 that always arrives
after the same number of seconds is a timeout setting, not a slow database: on an ALB, the idle timeout (60 seconds by
default).

### What the target sees as the client (documentation, measured analogue)

An ALB is a proxy: targets see connections from the load balancer's addresses, and the client's address arrives in
`X-Forwarded-For` (appended by default; the attribute can also preserve or remove it), with `X-Forwarded-Proto` and
`X-Forwarded-Port`. An NLB can preserve the client's address on the packet itself: client IP preservation is on by
default for instance targets and for UDP, TCP_UDP, QUIC and TCP_QUIC, and off by default for IP targets with TCP or TLS,
where targets see the NLB's private address unless PROXY protocol v2 carries the client's in a header the target must
parse. The same holds for PrivateLink services behind an NLB (D2).

```text
client 172.19.0.6, load balancer 172.19.0.5          (addresses from one run)
HTTP (like an ALB):          b2 peer=172.19.0.5 xff=172.19.0.6
TCP, no PROXY protocol:      b1 peer=172.19.0.5
TCP with PROXY protocol v2:  b1 peer=172.19.0.5 proxied-client=172.19.0.6
```

Two production consequences (practice): security groups on targets behind an NLB with preservation on must allow the
clients' addresses, not the load balancer's; and a target that expects a PROXY header breaks if the header stops
coming, and the other way round.

### Health checks, draining and slow start (documentation, measured analogue)

Health checks decide which targets get new requests: a path, an interval, a timeout, and thresholds of consecutive
results. **Deregistration** (scale-in, deployment, a node drain in EKS) puts a target into *draining*: no new requests,
in-flight requests may finish, for the **deregistration delay** (300 seconds by default, 0 to 3600); a request still
running when it ends is cut, and an ALB answers 502 for it. **Slow start** ramps new targets' share up over a set
period (ALB, not with least outstanding requests or weighted random). An NLB also sends TCP resets for client
connections to a target that becomes unhealthy, unless it is failing open.

The analogue drained b1 with a 6-second request in flight:

```text
b1 draining: new requests went to [3 b2; 3 b3]; the in-flight request ended: b1 slow done 200 6.0 s
drain period ending after 2 s: the request ended: 000 after 3.5-3.6 s, curl exit 52 (empty reply)
```

So: set the deregistration delay longer than your longest request, and shorter than you can afford to wait in every
deployment; make the application stop taking new work and finish in-flight work on SIGTERM, since the load balancer and
Kubernetes learn about a terminating pod at different moments (practice; C10).

### Cross-zone load balancing (documentation, computed)

Clients reach load balancer nodes through DNS, one node per enabled AZ, roughly equally. With cross-zone on, each
node spreads its share over all targets; with it off, only over the targets in its own AZ. AWS's worked example (2
targets in AZ A, 8 in AZ B) and the lab's rule:

```text
AWS's example: on 10% per target; off 25% per target in A, 6.25% in B      (the rule reproduced both)
targets per AZ [1, 3]:    on 25% each; off 50% and 16.7%: the lone target carries 3x
targets per AZ [3, 3, 1]: on 14.3% each; off 11.1%, 11.1%, 33.3%
targets per AZ [4, 4, 4]: on and off 8.3% each
```

ALBs always have cross-zone on at the load balancer (it can be turned off per target group); NLBs and GWLBs have it off
by default. Cross-zone off keeps traffic in its AZ (no cross-AZ data charges, AZ isolation); then keep targets
balanced across AZs, or uneven AZs overload their few targets.

## Hands-on

```bash
bash labs/20-cloud/run-d6.sh          # about 2 minutes; Docker, bash and Python 3; reuses the provider cache
docker volume rm d1-tfcache           # when Part D's labs are done
```

What the lab used:

```text
terraform   aws_lb (application, network, gateway), aws_lb_target_group (ip targets, deregistration_delay,
            slow_start, load_balancing_algorithm_type, preserve_client_ip, proxy_protocol_v2, GENEVE),
            aws_lb_listener; five plans
haproxy     3.2.9: mode http with option forwardfor and httpchk, mode tcp with and without send-proxy-v2;
            timeout server; the runtime API (set server state drain/maint/ready, shutdown sessions server, show sess)
python      backends answering /ok, /slow, /reset (SO_LINGER 0), /garbage, /healthz, and TCP with a PROXY v2 parser;
            cross-zone shares (d6.py)
```

Break-it exercises (predict first):

1. Set HAProxy's `timeout server` to 10 s and request `/slow?s=5`. What happens, and which ALB setting plays this
   part?
2. Point the PROXY-protocol frontend at the plain TCP port of the backend. What does the backend print?
3. Drain b1 with the deregistration delay longer than the request. Then shorter. Which result would an ALB report as a
   502?
4. Compute shares for targets per AZ [2, 2, 6] with cross-zone off. Which targets are overloaded?
5. Plan the NLB's IP target group without `preserve_client_ip`. What does the plan say the default is?

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Intermittent 502s under steady load | Target closes keep-alive connections before the load balancer's idle timeout | `elb_status_code` 502 with `target_status_code` "-" in access logs (practice) | Target keep-alive longer than the idle timeout |
| 502s during every deployment | Deregistration delay shorter than requests, or the app exits before finishing | 502s at rollout time | Longer delay; graceful shutdown; readiness gates (practice) |
| 504 at exactly 60 s | Requests longer than the idle timeout | Latency histogram cut at 60 s | Raise the idle timeout or make the work asynchronous |
| 504 for every request to new targets | Security group or NACL blocks the path (ephemeral ports for NACLs) | No connection established | Fix rules (D1) |
| 503 from an ALB | No registered targets in the target group | Target group empty | Register targets; check the controller (EKS) |
| Traffic still sent to "unhealthy" targets | All targets failing: fail open | Health status all unhealthy | Fix the health check or the app; fail-open is by design |
| Application logs show only the load balancer's IP | ALB: read X-Forwarded-For; NLB IP targets: preservation off by default | Logged peer addresses | XFF parsing with trusted proxies; enable preservation or PROXY protocol v2 |
| Garbage first bytes or failed handshakes on targets | PROXY protocol enabled on one side only | Target errors on new connections | Enable on both, or neither |
| One target much hotter than others | Cross-zone off with uneven targets per AZ | Per-target request counts | Balance targets per AZ, or cross-zone on |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| ALB | Layer-7 routing, TLS offload, WAF, authentication | Proxy: client IP in headers; idle timeout; per-LCU pricing (practice) |
| NLB | Static IPs per AZ, very low latency, any TCP/UDP, client IP preserved | No HTTP routing; long idle timeout semantics; cross-zone off by default |
| NLB in front of ALB | Static IPs with layer-7 routing | Two load balancers to pay for and run |
| GWLB | Transparent appliance insertion with flow stickiness | Appliances must speak GENEVE |
| IP targets | Pods directly (EKS), no node hop | Targets churn with pods; preservation defaults differ |
| Instance targets | Simple, preservation on by default | Extra hop through node ports in Kubernetes (practice) |
| Long deregistration delay | No cut requests | Slower deployments and scale-in |
| Cross-zone on | Even load across targets | Cross-AZ traffic and its charges |

## Production concerns

- **Timeouts as a chain**: client < load balancer idle timeout < target keep-alive; the load balancer must never reuse
  a connection the target is about to close (AWS's 502 guidance; G14 for timeout budgets).
- **Health checks that mean ready**, cheap and without dependencies that would fail every target at once (then the
  load balancer fails open anyway).
- **Deregistration delay longer than the longest request**, and graceful shutdown in the application.
- **Client addresses**: trust X-Forwarded-For only from the load balancer; with NLB IP targets decide on preservation
  or PROXY protocol explicitly.
- **Access logs on** for ALB and NLB, and alarms on 5xx counts split into load-balancer and target codes.
- **Balanced AZs**: equal targets per AZ, especially with cross-zone off.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "503 means all targets are unhealthy." | An ALB fails open when all targets are unhealthy; 503 means no registered targets. |
| "A 504 means the backend crashed." | It is a timeout: no connection in 10 s or no response within the idle timeout. |
| "Deregistration waits for requests to finish." | Only for the deregistration delay; then an ALB returns 502 for what is still running. |
| "An NLB always shows the client's IP." | Not for IP targets with TCP or TLS, by default; then PROXY protocol v2 or preservation. |
| "`terraform plan` checks load balancer constraints." | It checked the delay's range, but planned an ALB in one subnet and slow start with least outstanding requests. |
| "Cross-zone off is just a cost setting." | With uneven targets per AZ it gave one target 3x the load in the lab's computation. |

## Interview section

### Say it out loud (about 60 seconds)

> ALB is layer 7: it terminates connections, routes by host and path, and passes the client in X-Forwarded-For. NLB is
> layer 4 with static addresses, keeps the client IP for instance targets and can send it in PROXY protocol v2
> otherwise. GWLB inserts appliance fleets over GENEVE. From an ALB, 502 means the target reset or closed the
> connection, sent garbage, or was deregistered mid-request; 504 means no connection in ten seconds or no answer within
> the idle timeout; 503 means no registered targets, because when all targets are unhealthy it fails open. I set the
> deregistration delay longer than the longest request, keep target keep-alive above the idle timeout, and keep
> targets balanced across AZs, because with cross-zone off a lone target in one AZ takes a whole node's share.

### Fundamental

**Q1. ALB or NLB?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Layer 7 against layer 4 and what each implies.

**Strong answer.** ALB for HTTP services that need routing by host, path or header, TLS termination, WAF, or
authentication; it is a proxy, so targets see its addresses and the client arrives in X-Forwarded-For. NLB for TCP or
UDP protocols, static addresses per AZ, very high connection rates, PrivateLink services (D2), or when the target must
see the client's address on the connection; it does not look inside HTTP. Both can target IP addresses for pods; an NLB
can also target an ALB when both are needed.

**Follow-ups.** *gRPC?* ALB supports it. *Long-lived connections?* NLB's TCP idle timeout is 350 seconds by default;
ALB's is 60 (documentation).

</details>

**Q2. Your ALB returns 502, 503 and 504 at different times. What does each tell you?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Knowing AWS's documented causes, including fail-open.

**Strong answer.** 502: the target reset or closed the connection while a request was outstanding (often keep-alive
shorter than the idle timeout), answered malformed HTTP, or was deregistered before the request finished. 503: no
registered targets in the target group. 504: no connection within 10 seconds, or no response within the idle timeout,
or a NACL blocking return traffic. Not a 503: all targets failing health checks, because the ALB fails open. In a
HAProxy analogue the same mechanisms gave the same codes, a 504 after exactly the server timeout, but HAProxy answered
503 for all-unhealthy targets where an ALB would fail open.

**Follow-ups.** *How do you tell the ALB's 5xx from the target's?* Separate metrics and access-log fields for the
load balancer's and the target's status codes (practice). *Fix for keep-alive 502s?* Target keep-alive above the idle
timeout.

</details>

### Senior

**Q3. How does a target behind each load balancer learn the client's IP address?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Proxies, preservation and PROXY protocol.

**Strong answer.** ALB: never on the connection; the client is appended to X-Forwarded-For (default), which the
application should trust only from the load balancer. NLB: client IP preservation is on by default for instance
targets and UDP-like protocols, off for IP targets with TCP or TLS, where the target sees the NLB's private address;
then PROXY protocol v2 sends the client in a header before the data, and the target must parse it. In a lab analogue,
a TCP proxy showed only its own address until PROXY protocol v2 carried the client's. With preservation on, security
groups must allow client addresses.

**Follow-ups.** *Through PrivateLink?* The service sees NLB addresses; proxy protocol gives the client and endpoint
ID (D2). *Risk?* Mismatched PROXY settings break every connection.

</details>

**Q4. Deployments cause a burst of 502s. Walk through the fix.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Draining, deregistration delay and graceful shutdown.

**Strong answer.** When a target is deregistered it drains: no new requests, in-flight ones may finish within the
deregistration delay; AWS documents a 502 for requests still running when it ends. So I check that the delay exceeds
the longest normal request, that the application stops accepting and finishes in-flight work on SIGTERM rather than
exiting at once, that its keep-alive outlives the load balancer's idle timeout, and in Kubernetes that pods are
removed from the target group before they stop serving (pod readiness gates or a preStop delay, practice). In a HAProxy
analogue, a draining target finished its 6-second request when the drain period allowed it and cut it when the period
was 2 seconds.

**Follow-ups.** *Slow start?* Ramps new targets' share on ALB (not with least outstanding requests). *Why not a huge
delay?* It slows every deployment and scale-in.

</details>

### Staff

**Q5. Design ingress for a public API with strict latency, partner allow-lists by IP, WAF, and a firewall appliance
fleet for inspection.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Combining load balancer types and their trade-offs.

**Strong answer.** Partners allow-list fixed addresses, so the edge is an NLB with static IPs per AZ (or Elastic IPs);
behind it an ALB target for HTTP routing, TLS, WAF and authentication. Inspection through a GWLB and its endpoints in
the ingress path, with appliances in their own VPC (D2), flow stickiness keeping both directions on one appliance.
Targets are IP targets for pods, balanced across AZs; timeouts chained client < ALB idle < target keep-alive;
deregistration delay above the longest request; health checks that test readiness without shared dependencies;
access logs and 5xx alarms split by source. Cross-zone deliberately: on for even load, off only with balanced AZs.

**Follow-ups.** *Latency cost of NLB plus ALB?* Measure; NLB adds little (practice). *DDoS?* Shield and CloudFront in
front (D7).

</details>

## One-screen cheat sheet

| | |
|---|---|
| ALB | L7; instance, ip, lambda targets; XFF append; idle 60 s; cross-zone on; at least 2 AZs |
| NLB | L4 TCP/UDP/TLS/QUIC; instance, ip, alb targets; preservation off for ip+TCP/TLS; PROXY v2; TCP idle 350 s; cross-zone off |
| GWLB | GENEVE 6081; 5-tuple stickiness; appliances via GWLB endpoints |
| 502 | reset/close mid-request (keep-alive < idle timeout), malformed, deregistration delay elapsed, TLS to target |
| 503 | no registered targets; all unhealthy = fail open |
| 504 | no connection in 10 s; no response within idle timeout; NACL on ephemeral ports |
| Target group | dereg delay 300 s (0-3600); slow start (ALB, not with LOR); health thresholds |
| Lab (measured, analogue) | 504 after exactly the 3 s timeout; 502 for reset and garbage; drain finished vs cut (exit 52) |
| Plan (measured) | rejected delay 4000; planned one-subnet ALB, LOR + slow start, NLB slow start |

## Self-check

1. Every request that takes longer than 60 seconds returns 504. What is the cause, and the two fixes?
2. All targets fail their health checks after a dependency outage. What does an ALB do, and why is that design useful?
3. An NLB with IP targets for pods: the application logs the NLB's address for every client. What do you change?
4. Your deregistration delay is 30 seconds and some requests take 2 minutes. What happens during a deployment?
5. Two AZs, cross-zone off, 2 targets in AZ a and 6 in AZ b. What share does each target get?

<details markdown="1"><summary>Answers</summary>

1. The ALB's idle timeout (60 seconds by default). Raise it, or move long work to an asynchronous job.
2. It fails open and routes to all targets anyway, so a broken health check or a shared dependency does not take the
   whole service offline when the targets may still serve some requests.
3. Enable client IP preservation on the target group, or PROXY protocol v2 and parse it in the application; adjust
   security groups for client addresses if preserving.
4. Requests still running when the 30 seconds end are cut; an ALB answers 502 for them (documentation).
5. AZ a's node gets 50% for 2 targets: 25% each; AZ b's 50% for 6: about 8.3% each (computed with the documented rule).

</details>

## Sources

- Elastic Load Balancing User Guide: how Elastic Load Balancing works (cross-zone, defaults, AZ nodes).
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/userguide/how-elastic-load-balancing-works.html>
- Application Load Balancers: the load balancer (subnets, idle timeout), listeners, target groups (target types),
  target group attributes (deregistration delay, routing algorithms, slow start), health checks (fail open),
  X-Forwarded headers, troubleshooting (HTTP 502, 503, 504), quotas.
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/application-load-balancers.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-target-groups.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-target-group-attributes.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/target-group-health-checks.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/x-forwarded-headers.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-troubleshooting.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/load-balancer-limits.html>
- Network Load Balancers: the load balancer (idle timeout, cross-zone), target groups (target types, client IP
  preservation defaults), target group attributes (preservation, proxy protocol), health checks (resets, fail open).
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/network/network-load-balancers.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/network/load-balancer-target-groups.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/network/edit-target-group-attributes.html>,
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/network/target-group-health-checks.html>
- Gateway Load Balancers: introduction (GENEVE, port 6081, flow stickiness).
  <https://docs.aws.amazon.com/elasticloadbalancing/latest/gateway/introduction.html>
- HAProxy 3.2 configuration and management manuals (the analogue's settings and runtime API). <https://docs.haproxy.org/3.2/configuration.html>
- Lab: `labs/20-cloud/run-d6.sh`, `d6.py`, `tf/lb`, `net/d6-backend.py`, `net/d6-haproxy.cfg`, runs 4 and 5.
