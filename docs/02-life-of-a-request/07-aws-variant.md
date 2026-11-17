# B7 AWS variant

**Reading time:** 14 minutes · **Priority:** P0 · **Last verified:** 2026-11-16
**Prerequisites:** [B3](03-edge-and-load-balancer.md), [B4](04-cluster-entry-and-services.md), [B5](05-pod-network-and-container.md)

## Why this exists

Most interviewers who ask about the request path run on a cloud, and most of those on AWS. The
generic path maps onto named AWS services with specific defaults, and the defaults are where the
incidents are. This page is the same journey with real names and numbers, plus the one structural
difference that changes the design: on EKS with the VPC CNI, pods have real VPC addresses.

## The path

```mermaid
flowchart LR
    U[Browser] -->|DNS| R53[Route 53<br/>alias record]
    U -->|TLS| CF[CloudFront edge<br/>WAF, cache]
    CF -->|origin connection| ALB[ALB<br/>public subnets, one node per AZ]
    ALB -->|"target type ip: pod IP"| GWP[Gateway or app pod<br/>VPC IP from an ENI]
    GWP --> APP[App pod]
    LBC[AWS Load Balancer Controller] -. "creates ALB, registers pod IPs" .-> ALB
    CNI[VPC CNI] -. "assigns VPC IPs to pods" .-> GWP
```

| Generic hop | AWS service | What to know |
|---|---|---|
| Authoritative DNS | **Route 53** | **Alias** records point at AWS resources (CloudFront, ALB) and are allowed at the zone apex. Routing policies: simple, weighted, latency, failover, geolocation and others. Health checks run every 30 s (or 10 s) with a failure threshold of 3. |
| Edge | **CloudFront** with **AWS WAF** and **Shield** | Steers users to an edge location with DNS by default. Toward the origin its defaults are a 30 s response timeout and a 5 s keep-alive. |
| Anycast entry (optional) | **Global Accelerator** | Static anycast IPs that carry traffic over the AWS backbone to regional endpoints; used for non-HTTP traffic or fast regional failover. |
| L7 load balancer | **Application Load Balancer** | 60 s idle timeout; cross-zone on; health checks every 30 s by default; adds `X-Forwarded-For`. |
| L4 load balancer | **Network Load Balancer** | 350 s TCP idle timeout; cross-zone off by default; static IP per zone; can preserve client IP or send PROXY protocol v2. |
| Cluster entry controller | **AWS Load Balancer Controller** | Watches Ingress, Service and Gateway API resources; creates ALBs and NLBs; registers targets. |
| Pod network | **Amazon VPC CNI** | Pods get VPC IP addresses. No overlay. |
| Service layer | kube-proxy | Unchanged from [B4](04-cluster-entry-and-services.md). |

## What is structurally different: pods are VPC citizens

The VPC CNI gives each pod an IP address from the VPC subnet, attached to the node as a secondary
address on one of its elastic network interfaces (ENIs). There is no encapsulation. Three
consequences follow.

**1. The load balancer can target pods directly.** With `target-type: ip` the controller registers pod
IPs in the ALB's target group. The request goes from an ALB node straight to the pod: no NodePort, no
Service NAT, no SNAT, and the ALB health-checks the pod itself. The controller's default is
`instance` (NodePort), so set `ip` deliberately. With the Ingress API:

```yaml
metadata:
  annotations:
    alb.ingress.kubernetes.io/scheme: internet-facing
    alb.ingress.kubernetes.io/target-type: ip
    alb.ingress.kubernetes.io/healthcheck-path: /healthz
```

The controller has supported Gateway API as GA since v3.0: `HTTPRoute` and `GRPCRoute` map to an ALB,
`TCPRoute`, `UDPRoute` and `TLSRoute` to an NLB.

**2. Pod density and subnet size are tied to ENI limits.** Each instance type allows a fixed number of
ENIs and a fixed number of addresses per ENI. In the default mode:

> max pods = ENIs × (IPs per ENI − 1) + 2

An `m5.large` has 3 ENIs with 10 addresses each: 3 × 9 + 2 = **29 pods**. The "minus one" is each
ENI's own primary address; the "plus two" are host-network pods that need no pod IP.

**3. You can run out of IP addresses.** This is the classic EKS failure. Nodes keep a warm pool of
unused addresses so that pods start quickly, by default a whole spare ENI's worth per node. A /24
subnet has 251 usable addresses (AWS reserves five), and a few dozen nodes can hold them all while
running few pods. New pods then stay in `ContainerCreating` with an event like "failed to assign an
IP address to container".

| Remedy | How it works | Cost |
|---|---|---|
| Bigger or additional subnets | More addresses | Needs free VPC space |
| Tune the warm pool (`WARM_IP_TARGET`, `MINIMUM_IP_TARGET`) | Nodes hoard fewer addresses | More EC2 API calls; slower pod start when the pool is empty |
| **Prefix delegation** (`ENABLE_PREFIX_DELEGATION=true`) | Each ENI slot holds a /28 prefix (16 addresses) instead of one address, raising pod density | Needs contiguous free /28 blocks; fragmented subnets fail to allocate |
| Custom networking with a secondary CIDR | Pods draw from a separate range, commonly `100.64.0.0/10` | More moving parts; pods and nodes in different subnets |
| IPv6 cluster | Effectively unlimited pod addresses | Everything on the path must support IPv6 |

## Timeouts to line up

Apply the rule from [B6](06-failures-and-timing.md#1-mismatched-idle-timeouts): each receiver must
hold idle connections longer than its sender.

| Sender | Receiver | Defaults | Verdict |
|---|---|---|---|
| CloudFront (origin keep-alive 5 s) | ALB (idle 60 s) | 5 < 60 | Safe |
| ALB (idle 60 s) | Your pod | Many servers default below 60 s | **Raise the pod's keep-alive above 60 s** |
| CloudFront (origin response timeout 30 s) | Whole origin path | Requests over 30 s fail at the edge with a 504 | Raise it, or make the work asynchronous |
| App connection pool | NLB or NAT gateway (350 s) | Idle pooled connections are silently forgotten | TCP keepalive or pool idle limit under 350 s |

Other defaults worth changing on purpose:

- **Deregistration delay: 300 s.** Scale-in and deploys wait up to five minutes per target. Set it
  just above your longest request, typically 30 to 60 s.
- **Health check: 30 s interval, 5 healthy, 2 unhealthy** on a target group you create yourself.
  The controller's annotation defaults are tighter (15 s, 2 and 2). Know which you are running.

## The deploy race on AWS

Both halves of the race from [B6](06-failures-and-timing.md#3-graceful-shutdown-and-the-endpoint-removal-race)
are longer here, because the ALB is a third party that must be told through the AWS API.

- **Pod removal.** The controller sees the pod terminating and calls the API to deregister it. The
  ALB takes some seconds to stop routing to it. Use a `preStop` sleep comfortably longer than that
  (15 s is a common starting point) and a grace period that covers it.
- **Pod addition.** A new pod can be Ready in Kubernetes long before the ALB has completed its
  healthy-threshold checks. Enable **pod readiness gates** by labelling the namespace:

    ```bash
    kubectl label namespace shop elbv2.k8s.aws/pod-readiness-gate-inject=enabled
    ```

    The controller then adds a readiness gate to new pods, and a pod only becomes Ready once its
    target is healthy in the ALB. Rolling updates wait for that. It applies to IP targets.

## Client IP on AWS

| Setup | What the pod sees as source | How to get the client |
|---|---|---|
| CloudFront, ALB, pod | An ALB node's private IP | `X-Forwarded-For` holds client, then the CloudFront edge. Trust entries from the right. |
| NLB, instance targets | Client IP (preserved by default) | Directly, if `externalTrafficPolicy: Local`; otherwise the node SNATs it away |
| NLB, IP targets, TCP | NLB's private IP (preservation off by default) | Turn on client IP preservation, or enable PROXY protocol v2 on both the target group and the proxy |

## Reading ALB errors

The ALB access log separates what the balancer returned from what the target returned. That
distinction localises a fault in one line.

| `elb_status_code` | `target_status_code` | Meaning |
|---|---|---|
| 502 | `-` | The ALB generated the 502: the target closed the connection or sent something unparseable. Think idle-timeout mismatch or a pod killed mid-request. |
| 502 | 502 | The target itself returned 502: look behind it. |
| 503 | `-` | No healthy registered targets. |
| 504 | `-` | The target did not answer within the idle timeout, or the ALB could not connect. Think slow application, security group or NetworkPolicy drop. |
| 460 | `-` | The *client* closed the connection before the idle timeout. Usually a client-side timeout shorter than the server's response time. |

Security groups are part of this path. The pod's (or node's) security group must allow the ALB's
security group on the target port. A missing rule is a silent drop, which appears as a 504 and as
unhealthy targets.

## Equivalents on GCP and Azure

| Role | AWS | GCP | Azure |
|---|---|---|---|
| Authoritative DNS with steering | Route 53 | Cloud DNS (routing policies) | Azure DNS with Traffic Manager |
| CDN and edge | CloudFront | Cloud CDN, behind the global Application Load Balancer | Front Door |
| Anycast entry | Global Accelerator | The global external load balancer is anycast by design | Front Door; cross-region Load Balancer |
| L7 load balancer | ALB (regional) | Application Load Balancer (global or regional) | Application Gateway |
| L4 load balancer | NLB | Passthrough Network Load Balancer | Azure Load Balancer |
| Direct-to-pod targets | Target type `ip` | Network endpoint groups (container-native load balancing) | Application Gateway for Containers; Azure CNI pod IPs |
| Pod networking with VPC addresses | VPC CNI (ENI secondary IPs or prefixes) | VPC-native clusters (alias IP ranges) | Azure CNI (pod subnet), or Azure CNI Overlay |
| Outbound NAT | NAT gateway | Cloud NAT | NAT Gateway |

The behavioural difference to remember: GCP's VPC and its external Application Load Balancer are
global, so one anycast IP fronts every region. AWS load balancers are regional, and global reach is
added with Route 53, CloudFront or Global Accelerator.

## How it breaks and how to debug it

| Symptom | Hypotheses, most likely first | Check |
|---|---|---|
| Pods stuck `ContainerCreating`, "failed to assign an IP address" | Subnet out of addresses; ENI limit on the instance type | Free IPs per subnet in the VPC console; `kubectl -n kube-system logs ds/aws-node` |
| Targets unhealthy, pods Ready | Security group blocks the ALB; wrong health-check path or port; NetworkPolicy | Target health reason in the console; test the path from another pod |
| 502 with `target_status_code` `-`, off-peak | Pod keep-alive below 60 s | Raise it above the ALB idle timeout |
| 502/503 during rollouts | No readiness gate; no `preStop` delay | Namespace label; pod spec |
| 504 at exactly 30 s through CloudFront | Origin response timeout | Raise the origin timeout or shorten the request |
| No Ingress address; ALB never created | Controller lacks IAM permissions; subnets not tagged for discovery | Controller logs; Ingress events |
| Uneven load across zones on an NLB | Cross-zone off with uneven targets | Enable cross-zone or balance per zone |

## Sources

- AWS, ALB attributes. <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/edit-load-balancer-attributes.html>
- AWS, ALB target group attributes and health checks. <https://docs.aws.amazon.com/elasticloadbalancing/latest/application/target-group-health-checks.html>
- AWS, Network Load Balancers. <https://docs.aws.amazon.com/elasticloadbalancing/latest/network/network-load-balancers.html>
- AWS, NLB target group attributes. <https://docs.aws.amazon.com/elasticloadbalancing/latest/network/edit-target-group-attributes.html>
- AWS, CloudFront custom origin configuration. <https://docs.aws.amazon.com/cloudfront/latest/APIReference/API_CustomOriginConfig.html>
- AWS Load Balancer Controller, Ingress annotations. <https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/ingress/annotations/>
- AWS Load Balancer Controller, Pod readiness gate. <https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/deploy/pod_readiness_gate/>
- AWS Load Balancer Controller, Gateway API. <https://kubernetes-sigs.github.io/aws-load-balancer-controller/latest/guide/gateway/gateway/>
- Amazon EKS best practices, prefix mode for Linux. <https://docs.aws.amazon.com/eks/latest/best-practices/prefix-mode-linux.html>
- Amazon EKS, choosing an instance type (max pods). <https://docs.aws.amazon.com/eks/latest/userguide/choosing-instance-type.html>
- Amazon Route 53, alias vs non-alias records. <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resource-record-sets-choosing-alias-non-alias.html>
- Amazon Route 53, health check values. <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/health-checks-creating-values.html>
