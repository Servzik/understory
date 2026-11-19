# C14 Ingress and Gateway API

**Reading time:** 30 minutes · **Priority:** P0 · **Last verified:** 2026-11-19
**Prerequisites:** [B4](../02-life-of-a-request/04-cluster-entry-and-services.md#the-entry-proxy-gateway-api-and-ingress)
(the entry proxy and the Gateway API roles, in brief), [C12](12-services.md) (Services), [A14](../01-foundations/14-http.md)
and [A15](../01-foundations/15-load-balancing.md) (HTTP and reverse proxies).

**Progress**

- [ ] I can explain what Ingress models, what it leaves to annotations, and why that became a problem
- [ ] I can name the Gateway API resources, who owns each, and read their status conditions
- [ ] I can explain how a shared Gateway stays safe across namespaces (`allowedRoutes`, ReferenceGrant)
- [ ] I can plan a migration off ingress-nginx, including the behaviours that change silently
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

Almost every HTTP request into a cluster passes through one shared reverse proxy, configured from
Kubernetes objects. For years that object was `Ingress`, and the most used controller was the community
`ingress-nginx`. Ingress models only hosts, paths and TLS; everything else (rewrites, timeouts, canaries,
CORS, authentication) went into controller-specific annotations, some of which put text into the
generated NGINX configuration. The result was configuration that did not port between controllers, one
object mixing the platform team's and the application team's concerns, and a large attack surface. In
March 2025 the Kubernetes project disclosed CVE-2025-1974 (CVSS 9.8): ingress-nginx's validating
admission webhook accepted requests from anything on the pod network, and together with
configuration-injection flaws in annotation handling (CVE-2025-24514, CVE-2025-1097, CVE-2025-1098,
rated lower) that allowed taking over the cluster without credentials; the mitigation offered until
upgrading was to turn the webhook off. The project was then retired: best-effort maintenance ended in
March 2026, its last releases came out on 2026-03-19 (controller v1.15.1) and the repository is archived.
Gateway API is the replacement the Kubernetes project points to. Interviewers ask about it because
almost every estate has a migration to plan, and the migration breaks in ways a manifest diff does not
show.

## Mental model

```text
 infrastructure provider        GatewayClass eg        controllerName: gateway.envoyproxy.io/gatewayclass-controller
                                     │  (parametersRef: implementation settings, e.g. EnvoyProxy)
 platform / cluster team        Gateway infra/shared   listeners: port, protocol, hostname, TLS certificates,
                                     │                 allowedRoutes (which namespaces, which route kinds)
                                     ▼ parentRefs (the route asks; the listener decides)
 application teams              HTTPRoute app/match    hostnames, rules: matches → filters → backendRefs (+ weights)
                                     │
                                     ▼ backendRefs (same namespace, or another one if a ReferenceGrant there allows it)
                                Service → endpoints    Envoy Gateway sends to pod IPs from EndpointSlices by default

 status flows back up: GatewayClass Accepted; Gateway Accepted, Programmed, per-listener conditions and
 attachedRoutes; each route's status.parents[]: Accepted, ResolvedRefs (with a reason and a message)
```

Ingress, for comparison, is one object (`host`, `path`, `pathType`, `backend`, `tls`) plus an
`IngressClass`; everything else is annotations that only one controller understands.

## How it actually works

### The setup (measured)

The lab runs two controllers side by side on one kind cluster (Kubernetes 1.37.0), with the same echo
backends behind both:

- **Envoy Gateway v1.10.0** from its Helm chart, which also installs the Gateway API CRDs: bundle
  **v1.6.1, experimental channel**. Served versions: `v1` for GatewayClass, Gateway, HTTPRoute,
  GRPCRoute, ReferenceGrant, ListenerSet, TLSRoute, TCPRoute, UDPRoute and BackendTLSPolicy, with older
  `v1beta1`/`v1alpha*` versions still served for some. By default Envoy Gateway runs one Envoy
  Deployment and Service per Gateway (Envoy `distroless-v1.40.2`), and routes to endpoint (pod)
  addresses: its `EnvoyProxy` setting `routingType` is `Endpoint` by default, `Service` sends to the
  ClusterIP instead. Routing to pods bypasses kube-proxy, so Service `sessionAffinity` does not apply
  and the proxy's own endpoint updates decide when a terminating pod stops getting requests (B4).
- **ingress-nginx v1.15.1**, the retired project's last release, from its unmodified bare-metal manifest
  (IngressClass `nginx`, controller `k8s.io/ingress-nginx`).

Gateway API has two release channels. **Standard** holds the stable resources and fields; **experimental**
adds fields and resources still being designed, with weaker compatibility promises. A cluster has one
copy of each CRD, so whoever installs the CRDs (often an implementation's chart, as here) chooses the
channel for every implementation in the cluster. Check the annotations
`gateway.networking.k8s.io/bundle-version` and `gateway.networking.k8s.io/channel` on the CRDs before
upgrading anything.

### Status: Accepted is not Programmed (measured)

The GatewayClass was `Accepted=True`. The Gateway was `Accepted=True` but **`Programmed=False`, reason
`AddressNotAssigned`** ("No addresses have been assigned to the Gateway"): Envoy Gateway had created a
`LoadBalancer` Service for the proxy, and kind has no load balancer, so the Service had no external IP.
Pointing the class's `parametersRef` at an `EnvoyProxy` object that asks for a `ClusterIP` Service fixed
it: `Programmed=True` ("Address assigned to the Gateway, 1/1 envoy replicas available"), and the
Gateway's `status.addresses` was the Service's ClusterIP. A class's `parametersRef` applies to every
Gateway of that class; a Gateway can carry its own in `spec.infrastructure.parametersRef` (the CRD
leaves merging the two to the implementation). `Accepted` means the controller took the object and found
it valid; `Programmed` means the controller has generated the configuration for the data plane and
expects it to be ready soon. It is not a promise that clients can reach it, so keep synthetic probes as
well. Alerting on `Programmed=False` still catches a cloud load balancer that never arrived.

### Which routes a listener admits (measured)

The Gateway `infra/shared` had one listener: HTTP on port 80, hostname `*.example.com`,
`allowedRoutes.namespaces.from: Selector` with the label `gateway-access: "true"`. Namespace `app` had the
label; `other` did not.

| Route | Status in `status.parents[0]` | Request |
|---|---|---|
| `app/match` | `Accepted=True`, `ResolvedRefs=True` | served |
| `other/outsider` | `Accepted=False`, `NotAllowedByListeners`: "No listeners included by this parent ref allowed this attachment." | 404 |
| `app/wronghost` (hostname `app.example.org`) | `Accepted=False`, `NoMatchingListenerHostname`: "There were no hostname intersections between the HTTPRoute and this parent ref's Listener(s)." | 404 |

The listener's `attachedRoutes` was 8: the six routes from `c14-gateway.yaml` plus `crossns` and
`missing`, whose backends are broken (next section); the two refused routes were not counted. It counts
attachment, not health. Labelling namespace `other` attached the route; the first 200 came 0 or 1 s
after the label in each run (whole-second clock, 1 s polling), and `attachedRoutes` became 9. This is the safety model's first half: **a route asks to
attach (`parentRefs`), the Gateway owner decides who may**. `from` can be `Same` (the default),
`All` or `Selector`; `allowedRoutes.kinds` can also restrict route types. A route that is not admitted
gets no traffic and says why in its own status, which the application team can read without access to the
Gateway's namespace.

### Matching and precedence (measured)

The installed CRD's own documentation gives the precedence rule, which implementations must follow
across all rules of all routes attached to a listener, continuing on ties: an `Exact` path match first;
then the `PathPrefix` with the most characters; then a method match; then the most header matches; then
the most query-parameter matches. Remaining ties go to the oldest route, then the route first in
alphabetical `namespace/name` order, then the first matching rule in list order. The precedence of
`RegularExpression` matches is implementation-specific, and so is their syntax (support level
"Implementation-specific", where `Exact` and `PathPrefix` are "Core"). With no matching rule the answer
must be 404.

The lab's route `app/match` listed its rules in the "wrong" order on purpose: `PathPrefix /api` first,
then `Exact /api/health`, then `PathPrefix /api` with the header `x-canary: yes`, then a rewrite.

| Request | Result |
|---|---|
| `/api/x` | 200 from v1 (the prefix rule) |
| `/api/health` | 200 from **v2**: the Exact rule won although it was listed second |
| `/api/x` with `x-canary: yes` | **v2**: a header match beat the same prefix without one |
| `/apifoo` | 404: `PathPrefix /api` matches whole path segments, not characters |
| `/API/x` | 404: matching is case-sensitive |
| `/old/thing` | 200, and the backend saw **`/new/thing`** (`URLRewrite` with `ReplacePrefixMatch: /new`) |

A rule with two backends weighted 80 and 20 sent v2 **198 to 204 of 1,000** requests over eight runs. Weights are relative (they need not add to 100), and a weight of 0 sends nothing; this is how
canaries and blue-green switches are written without annotations.

### Backends in other namespaces, and broken backends (measured)

The second half of the safety model: a route may point at a Service in another namespace only if that
namespace says so.

| Situation | Route status | Request |
|---|---|---|
| `backendRef` to `other/legacy`, no grant | `Accepted=True`, `ResolvedRefs=False`, `RefNotPermitted`: "Backend ref to Service other/legacy not permitted by any ReferenceGrant." | **500** |
| ReferenceGrant in `other`: from HTTPRoutes in `app`, to Service `legacy` | `ResolvedRefs=True` | 200, served by `other/legacy` |
| `backendRef` to a Service that does not exist | `Accepted=True`, `ResolvedRefs=False`, `BackendNotFound` | **500** |
| `other/legacy` scaled to 0 (Service exists, no ready endpoints) | `ResolvedRefs=True` | **503** |

The grant lives in the **target** namespace, so the owner of the Service decides, not the author of the
route. Name the target (`to: [{group: "", kind: Service, name: legacy}]`); leaving out `name` grants
every Service in the namespace. The 500 and 503 are what the spec asks for: invalid backends MUST get
500 for their share of the traffic (the CRD's example, not measured here: with two equally weighted
backends and one invalid, half the requests fail), and a Service with no ready endpoints SHOULD get 503. A route that is `Accepted` can
still be broken; read `ResolvedRefs` too.

### What ingress-nginx did that the Gateway does not (measured)

The Kubernetes blog listed ingress-nginx behaviours that surprise people during migration (February
2026). The lab sent the same thirteen requests to ingress-nginx (Ingresses in `c14-ingress.yaml`) and to
hand-written Gateway routes for the same hosts and paths (the "mirror" routes in `c14-gateway.yaml`):

| Request | ingress-nginx | Gateway |
|---|---|---|
| `regex.example.com/ABC` (path `/[A-Z]{3}`, `use-regex: "true"`) | 200, v1 | 200, v1 |
| `regex.example.com/abc` | **200, v1** | 404 |
| `regex.example.com/abcdef` | **200, v1** | 404 |
| `regex.example.com/ab` | 404 | 404 |
| `shared.example.com/v12` (path `/v[0-9]+`, `use-regex` on Ingress `versions`) | 200, v1 | 200, v1 |
| `shared.example.com/Header` (Exact `/Header` on a *different* Ingress, `exact`) | 200, v2 | 200, v2 |
| `shared.example.com/headers` | **200, v2** | 404 |
| `shared.example.com/HEADER` | **200, v2** | 404 |
| `slash.example.com/my-path/` (Exact `/my-path/`) | 200, v1 | 200, v1 |
| `slash.example.com/my-path` | **301** to `/my-path/` | 404 |
| `plain.example.com/api/x` (Prefix `/api`) | 200, v1, path `/api/x` | 200, v1, path `/api/x` |
| `plain.example.com/static/../api/x` | 307 from v1, see below | 200, v1, path **`/api/x`** |
| `plain.example.com//api/x` | 200, v1, path **`//api/x`** | 200, v1, path `/api/x` |

What happened:

- **Regex paths are case-insensitive prefixes.** ingress-nginx wrote the location `~* "^/[A-Z]{3}"`
  (`~*` is NGINX's case-insensitive regex, `^` anchors only the start), so `/abc` and `/abcdef` matched.
  Envoy Gateway matched the regex against the whole path (`/ABC` matched, `/abcdef` did not) and
  case-sensitively (`/abc` did not). The CRD leaves regex semantics to each implementation, so this is
  Envoy Gateway's behaviour, measured, not a rule for every Gateway.
- **`use-regex` on one Ingress changed another Ingress's Exact path.** The generated locations for
  `shared.example.com` were `~* "^/v[0-9]+"`, `~* "^/Header"` and `~* "^/"`: the Exact path `/Header`
  from Ingress `exact`, which has no annotation, became a case-insensitive prefix regex, because another
  Ingress on the same host asked for regex. `/headers` and `/HEADER` reached v2.
- **A missing trailing slash redirected.** With only Exact `/my-path/` defined, ingress-nginx answered
  `/my-path` with a 301 to `/my-path/`; the Gateway returned 404.
- **Paths were matched normalised but forwarded as sent.** ingress-nginx's access log for
  `/static/../api/x` shows the upstream `[app-v1-8080]`, a pod address on port 3000 and upstream status
  307: it routed by the normalised path to the `/api` backend and passed the original path on. The echo
  backend answers `/static/../api/x` with `307 Location .../api/x` when asked directly, so the 307 the
  client saw came from the backend. ingress-nginx also forwarded `//api/x` unchanged. Envoy Gateway normalised both and the backend saw `/api/x`. A backend that does
  its own path-based authorisation sees a different path from the one the proxy routed on, so this is a
  security difference as well as a functional one.

Not measured here, from the same post: `rewrite-target` also implies `use-regex` for the whole host,
and the details of path normalisation differ between Gateway implementations.

### Converting with ingress2gateway (measured)

`ingress2gateway` (SIG Network; 1.0 in March 2026) reads Ingresses from files or a cluster and prints
Gateway API objects, with warnings for what it cannot carry. The lab built v1.2.0 and ran
`ingress2gateway print --input-file c14-ingress.yaml --providers=ingress-nginx`. It produced one Gateway
(class `nginx`, one listener per host) and four HTTPRoutes, and:

- translated the regex paths into **`RegularExpression (?i)/[A-Z]{3}.*`**, `(?i)/Header.*` and
  `(?i)/v[0-9]+.*`, reproducing ingress-nginx's case-insensitive prefix behaviour, including the Exact
  path that `use-regex` had changed, with an INFO notice "Using case-insensitive regex path matches. You
  may want to change this.";
- added an explicit rule: `Exact /my-path` → `RequestRedirect` `ReplaceFullPath: /my-path/`, `statusCode: 301`;
- turned `enable-cors` into a `CORS` filter with ingress-nginx's default lists (origins `*`, credentials
  `true`);
- warned that `proxy-body-size` could not be applied, that Gateway API cannot configure URL
  normalisation, and, for every host, that ingress-nginx served HTTPS with its self-signed default
  certificate, which would not be translated: the converted hosts "will not be accessible via HTTPS".
  In production, where Ingresses carry `tls` sections, the HTTPS listeners and certificates are the
  part of the migration to plan first.

The lab attached the converted routes to its Gateway (under `i2g-` hostnames) and replayed the thirteen
requests, comparing status, backend, the path the backend saw and the redirect target: **11 answered the
same as ingress-nginx, 2 differently**, both from path normalisation (`/static/../api/x` and `//api/x`).
Note the contrast with the hand-written routes, which gave 404 for four of the requests: the converter
keeps the old behaviour on purpose. Then a CORS preflight (`OPTIONS`, `Origin: https://web.test`):

| | Status | `Access-Control-Allow-Origin` | `Access-Control-Allow-Credentials` |
|---|---|---|---|
| ingress-nginx, `enable-cors: "true"` | 204 | `*` | `true` |
| converted route on Envoy Gateway | 200 | **`https://web.test`** (echoed) | `true` |

Browsers refuse a credentialed response with `Access-Control-Allow-Origin: *` (the Fetch standard), so
under ingress-nginx no origin could pass a credentialed preflight or read a credentialed response.
The installed CRD's text for `allowOrigins` says that with `*` and credentials the gateway must not
return `*` and must echo the request's origin instead, so after the conversion **every** origin can. The replay of plain requests showed no difference; the preflight did. Review converted CORS
filters by hand and list the real origins.

### Ingress in one paragraph, and what Gateway API adds

Ingress gives you `rules[].host`, `paths[]` with `pathType` (`Exact`, `Prefix`, or
`ImplementationSpecific`, which means "whatever the controller does"), a default backend, and `tls`
with a Secret per host list, in the same namespace as the Ingress. `ingressClassName` picks the
controller. Gateway API adds, as typed fields with defined semantics: header, query and method matching;
weighted backends; redirects, rewrites and header modification; mirroring; timeouts and retries
(according to its release notes, Gateway API v1.7.0, October 2026, moved retries to the standard
channel; the lab ran v1.6.1); CORS (support level Extended in the lab's CRDs); TLS on listeners, with
certificate references across namespaces only by ReferenceGrant; gRPC, TLS, TCP and UDP routes
(served as `v1` in the lab's experimental bundle); status that says why something is not working;
cross-namespace rules that both sides must agree to; and a conformance suite whose reports each
implementation publishes per version (see the project's implementations list). What it still leaves to implementations: regex syntax and precedence,
path normalisation, body size limits, and anything in implementation-specific policy objects (Envoy
Gateway's `EnvoyProxy`, `ClientTrafficPolicy`, `BackendTrafficPolicy`, `SecurityPolicy`, and other
implementations' equivalents).

### TLS, certificates and ListenerSet (measured, partly)

A listener's `tls.mode` is `Terminate` (the default; needs `certificateRefs`, a Secret of type
`kubernetes.io/tls` has Core support) or `Passthrough` (the Gateway sees only the ClientHello and routes
on SNI with a TLSRoute; `certificateRefs` ignored). The lab added an HTTPS listener to `infra/shared`
whose certificate Secret lives in namespace `app`:

| Step | Listener `https` status | HTTPS request to `secure.example.com` |
|---|---|---|
| `certificateRefs` to Secret `app/secure-cert`, no grant | `ResolvedRefs=False`, `RefNotPermitted` ("... not permitted by any ReferenceGrant."); `Programmed=False`, `Invalid`; the Gateway as a whole stayed `Programmed=True` | no response |
| ReferenceGrant in `app`: from Gateways in `infra`, to Secret `secure-cert` | `ResolvedRefs=True`, `Programmed=True` | 200 over HTTP/2 from v1, certificate `CN=secure.example.com` |
| plain HTTP to the same host | (the `http` listener) | 301 to `https://secure.example.com/x` |

Routes choose listeners with `parentRefs[].sectionName`; a route without it attaches to every listener
that admits it, which is why both listeners counted 14 routes at the end of the run. The HTTP-to-HTTPS
redirect is a route on the `http` listener with a `RequestRedirect` filter (`scheme: https`, 301) and
no backends.

Who owns certificates is a design choice, not a fixed rule: they can sit in the Gateway's namespace
(platform-owned), or in application namespaces with ReferenceGrants (as in the lab). **ListenerSet**
(served as `v1` in the lab's bundle, not exercised) goes further: an app team defines listeners,
hostnames and certificates in its own namespace and attaches them to a Gateway whose
`spec.allowedListeners` allows it (`None` by default, or `Same`, `Selector`, `All`). cert-manager can
issue listener certificates from annotations on a Gateway once its Gateway API support is enabled (not
exercised here). Talking TLS to the backend is a separate object, **BackendTLSPolicy**: `targetRefs` to
a Service and `validation` with `hostname` and either `caCertificateRefs` or `wellKnownCACertificates`;
it is where ingress-nginx's `backend-protocol: HTTPS` annotation goes.

### Policies, and what migration also has to cover

Features without a portable field attach as **policies** with `targetRefs` to a Gateway, listener,
route or Service. Envoy Gateway's CRDs in the lab: `ClientTrafficPolicy` (client-side connection, TLS
and header settings), `BackendTrafficPolicy` (load balancing, retries, timeouts, rate limits,
circuit breaking), `SecurityPolicy` (authentication and authorisation, CORS), `EnvoyExtensionPolicy`,
`EnvoyPatchPolicy`, `HTTPRouteFilter`, `Backend` and `EnvoyProxy`. Annotation features usually land
there, which makes them implementation-specific again: check them against the implementation you
choose.

Items a migration also has to cover, beyond what the lab measured:

- **Default backends.** Ingress `spec.defaultBackend` and ingress-nginx's catch-all location (the lab's
  generated config ended with `~* "^/"`, going to its default 404 backend) have no implicit equivalent; a
  Gateway answers 404 for unmatched requests unless you add a catch-all route.
- **Ingresses without a class.** An IngressClass annotated `ingressclass.kubernetes.io/is-default-class:
  "true"` claims Ingresses that set no `ingressClassName`; inventory those, or they are missed.
- **Client addresses.** Check how the new proxy sets `X-Forwarded-For` and which upstream proxies it
  trusts; ingress-nginx settings such as `use-forwarded-headers` do not carry over.
- **TLS** (above), **timeouts, body sizes, rate limits and authentication** (policies), and anything in
  snippets (never converted).

### Choosing an implementation

The choices fall into groups: Envoy-based (Envoy Gateway, Istio, kgateway, Contour), NGINX-based (NGINX
Gateway Fabric, from F5, a different project from the retired community controller), Cilium's built-in
Gateway API, HAProxy and Traefik, and cloud-managed gateways that provision a cloud load balancer per
Gateway (GKE Gateway, the AWS Load Balancer Controller, Azure Application Gateway for Containers). Ask:
which conformance profiles and Extended features it passes (the project publishes reports per
implementation and version), which Gateway API version and channel it needs, whether it deploys one
proxy per Gateway or shares one, how it handles the features you use today in annotations, and who will
run it. A cloud-managed gateway removes the proxy from your cluster but makes each Gateway a cloud
resource with its own provisioning time, quotas and price.

## Hands-on

```bash
bash labs/06-kubernetes-networking/run-c14.sh                  # about 3 minutes with images cached; one two-node kind cluster
KEEP_CLUSTER=1 bash labs/06-kubernetes-networking/run-c14.sh   # keep cluster c14 to explore
```

Commands to know:

```bash
kubectl get gatewayclass,gateway,httproute -A
kubectl get gateway NAME -n NS -o yaml          # conditions, addresses, listeners[].attachedRoutes
kubectl get httproute NAME -n NS -o jsonpath='{.status.parents[*].conditions}'
kubectl explain httproute.spec.rules.matches    # the installed CRD's own precedence rules
kubectl get crd gateways.gateway.networking.k8s.io -o jsonpath='{.metadata.annotations}'   # bundle version, channel
kubectl get pods -A -l app.kubernetes.io/name=ingress-nginx                               # do we run it?
ingress2gateway print --providers=ingress-nginx --all-namespaces > gwapi.yaml             # warnings on stderr
```

Break-it exercises (predict first; the [lab page](../labs/kubernetes-networking.md) lists the files):

1. Add a second listener on port 80 with hostname `api.example.com` and `allowedRoutes.namespaces.from:
   Same`. Which listener does `app/match` attach to, and what does `attachedRoutes` show for each?
2. Give the split rule a third backend that does not exist, weight 20. What share of requests fail, and
   with what status?
3. Create two routes in different namespaces with the same hostname and the same `PathPrefix /`. Which
   one wins, and what decides it?
4. Delete the ReferenceGrant. How quickly do requests to `legacy.example.com` fail, and with what?
5. Change the converted CORS filter's `allowOrigins` to one real origin and repeat the preflight from
   another origin.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Gateway never gets an address | `LoadBalancer` Service pending (no cloud LB, quota, wrong subnet annotations) | `Programmed=False`, `AddressNotAssigned`; Service `EXTERNAL-IP <pending>` | Fix the load balancer, or a ClusterIP/NodePort proxy Service where that is the design |
| Route exists, all requests 404 | Not admitted by any listener | Route `Accepted=False`: `NotAllowedByListeners` or `NoMatchingListenerHostname` | Namespace label or `allowedRoutes`; hostname inside the listener's |
| Route accepted, requests 500 | Invalid backend: missing Service, wrong port, cross-namespace without grant | `ResolvedRefs=False`: `BackendNotFound`, `RefNotPermitted` | Fix the reference; ReferenceGrant in the target namespace |
| Requests 503 | Backend Service has no ready endpoints | `ResolvedRefs=True`; EndpointSlice empty | Fix the pods or readiness |
| Different route answers than expected | Precedence: Exact, longest prefix, method, headers, query, then age and name | `kubectl explain httproute.spec.rules.matches`; list all routes on the hostname | Make matches specific; avoid duplicate host/path across teams |
| After migration, URLs that "worked" now 404 | ingress-nginx's case-insensitive regex prefixes, host-wide `use-regex`, trailing-slash 301 | Replay production paths against both | Explicit rules or redirects; or accept and announce the change |
| After migration, backend sees different paths | Normalisation differs (`..`, `//`) | Backend access logs before and after | Make the backend independent of it; check the implementation's settings |
| CRD upgrade breaks a controller | Channel or version mismatch between CRDs and implementations | CRD annotations; controller logs | One owner for the CRDs; upgrade them deliberately |

## Trade-offs and alternatives

| Option | Gains | Costs |
|---|---|---|
| Stay on Ingress with a maintained controller | No rewrite; tools and habits stay | Annotations stay non-portable; Ingress gets no new features |
| Gateway API, one shared Gateway | One address and certificate set, cheap, central policy | Shared blast radius; noisy neighbours; one team gates changes |
| Gateway API, a Gateway per team or per environment | Isolation, separate scaling and rollout | More addresses, certificates and proxies to run (and pay for, with cloud gateways) |
| Cloud-managed Gateway implementation | No proxy pods; provider's DDoS and WAF integration | Slower changes (cloud provisioning), provider limits, less portable policy |
| Service mesh ingress gateway (C16) | Same proxy and policy model as east-west traffic | The mesh's complexity becomes your edge's complexity |

## Production concerns

- **Ownership in RBAC.** Give application teams write access to routes in their namespaces only;
  Gateways and their certificate Secrets belong to the platform team. Without that split the role model
  is decoration.
- **Alert on status, not only on errors.** `Programmed=False` on a Gateway and `Accepted=False` or
  `ResolvedRefs=False` on routes are early signals; export them (kube-state-metrics custom resource
  state, or the implementation's own metrics).
- **CRD lifecycle.** Pick one owner for the Gateway API CRDs and one channel; several charts each trying
  to install them is a common outage.
- **Hostname conflicts.** Any team admitted to a listener can attach routes for any hostname the
  listener allows, and a more specific match wins by precedence: another team's `Exact /login` on your
  hostname takes those requests whatever the routes' ages (age decides only between equally specific
  matches). Admission policy (C21: Kyverno or ValidatingAdmissionPolicy)
  can reject duplicates.
- **Migration as a traffic change.** Run both controllers in parallel behind different addresses, replay
  real request paths (from access logs) against both, compare status codes, backends and paths, then move
  DNS or load balancer weight gradually. The lab's replay found 2 differences in 12 requests, and the CORS
  change only showed up in a separate preflight check.
- **ingress-nginx after retirement.** It still runs, but receives no fixes of any kind; its admission
  webhook was the entry point for 2025's critical CVE. Inventory it now:
  `kubectl get pods -A -l app.kubernetes.io/name=ingress-nginx`.

## Common misconceptions

- **"Gateway API is Ingress v2 with more fields."** The change is the ownership split and the
  two-sided attachment model, not only the fields.
- **"The first rule in the route wins."** Precedence is by match specificity across all routes; list
  order only breaks the last tie (measured: an Exact rule listed second won).
- **"Accepted means it works."** `Accepted=True` with `ResolvedRefs=False` returned 500 in the lab, and a
  Gateway was `Accepted` while not `Programmed`.
- **"ingress2gateway output is ready to apply."** It reproduced the matching well, but it cannot carry
  normalisation, and its CORS translation widened access to every origin.
- **"Retired means it stopped working."** Existing deployments keep running; what ended is fixes.
- **"NGINX Ingress is retired."** The retired project is the community `kubernetes/ingress-nginx`; F5's
  NGINX Ingress Controller and NGINX Gateway Fabric are separate projects.

## Interview section

### Say it out loud (about 60 seconds)

> Ingress models hosts, paths and TLS and leaves everything else to controller annotations, so configs
> do not port, one object mixes platform and app concerns, and annotation handling became an attack
> surface: ingress-nginx's 9.8 CVE combined an unauthenticated admission webhook with configuration
> injection, and the project was retired in March 2026. Gateway
> API splits it by role: a GatewayClass names the implementation, the platform team's Gateway defines
> listeners, certificates and which namespaces may attach, and app teams write HTTPRoutes that ask to
> attach. Cross-namespace backends need a ReferenceGrant in the target namespace. Status tells you why:
> in a lab a route from an unlabelled namespace was NotAllowedByListeners and got 404, a backend in
> another namespace was RefNotPermitted and got 500 until the grant existed. Matching has a defined
> precedence: an Exact rule listed second still won. Migrating off ingress-nginx is a behaviour change:
> its regex paths were case-insensitive prefixes, use-regex changed another Ingress's Exact path, and it
> forwarded unnormalised paths; ingress2gateway reproduced most of that but widened CORS to every origin.

### Fundamental

**Q1. What problems with Ingress led to Gateway API?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the design reasons, not a feature list.

**Strong answer.** Ingress only models host and path routing to a Service, plus TLS. Real edges need
rewrites, header matching, weights, timeouts, retries, CORS and authentication, so every controller
added annotations: not portable, not validated by the API server, and in ingress-nginx's case some of
them inserted raw NGINX configuration, which became an attack surface. Ingress also mixes concerns:
the listener and certificate (platform) and the routes (application) live in one object, so either app
teams can change the edge or the platform team becomes a bottleneck. Gateway API fixes both: typed
fields with defined semantics and conformance tests, and separate resources per role with an explicit
attachment handshake, plus status conditions that say why something is not working.

**Follow-ups.** *Is Ingress deprecated?* The API is frozen, not removed; the ingress-nginx project is
retired. *What does `pathType: ImplementationSpecific` mean?* Whatever the controller does, which is
the portability problem in one field.

**Weak answer:** "Gateway API is newer and supports more protocols."

</details>

**Q2. Who owns GatewayClass, Gateway, HTTPRoute and ReferenceGrant?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** the role model and how it maps to RBAC.

**Strong answer.** The infrastructure provider (the implementation, or whoever installs it) owns the
GatewayClass: it names the controller and points at implementation settings. The platform or cluster
team owns Gateways: addresses, ports, hostnames, certificates, and `allowedRoutes`, the list of
namespaces and route kinds that may attach. Application teams own routes in their own namespaces; a
route names its parent Gateway, and attaches only if a listener admits it. The owner of a namespace that
holds a backend owns the ReferenceGrant that lets routes from elsewhere use it. In RBAC terms: app teams
get write access to routes (and, where the platform allows it, ListenerSets) in their namespaces; where
certificates live is a choice: in the Gateway's namespace, or in app namespaces behind ReferenceGrants
(the lab's HTTPS listener refused a Secret in another namespace with `RefNotPermitted` until one existed).

**Follow-ups.** *Can an app team see why its route is not working?* Yes, from the route's own
`status.parents` conditions.

**Weak answer:** "The cluster admin creates everything."

</details>

### Senior

**Q3. How does a shared Gateway stay safe when many teams attach routes to it?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** both halves of the attachment model, conflicts, and evidence.

**Strong answer.** Two-sided agreement. Inbound: a listener's `allowedRoutes` says which namespaces
(`Same`, `All`, or a label `Selector`) and which kinds may attach, and its hostname limits what routes
can claim; in a lab, a route from an unlabelled namespace got `Accepted=False NotAllowedByListeners` and
404, a route for `app.example.org` on a `*.example.com` listener got `NoMatchingListenerHostname`, and
labelling the namespace attached it (first 200 within about a second). Outbound: a route may reference a Service in
another namespace only if a ReferenceGrant in that namespace allows that kind from that namespace; in
the lab the route was `ResolvedRefs=False RefNotPermitted` with 500 until the grant existed. Name the
target in the grant. Remaining risks: any admitted team can attach routes for any hostname the listener
allows, and a more specific match wins by precedence (another team's `Exact /login` on your host), so add
admission policy for hostname ownership; and one shared proxy as a blast radius, so split Gateways for
teams with different risk.

**Follow-ups.** *Who can label namespaces?* Whoever can is effectively granting Gateway access, so treat
the label as privileged (or use a ValidatingAdmissionPolicy). *TLS?* Certificates referenced across
namespaces need a ReferenceGrant in the Secret's namespace; ListenerSet lets app teams own listeners and
certificates if the Gateway's `allowedListeners` permits it.

**Weak answer:** "RBAC prevents teams from using each other's routes."

</details>

**Q4. Plan a migration off ingress-nginx for 300 Ingresses.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** treating migration as a behaviour change, with evidence and rollback.

**Strong answer.** Inventory first: which clusters run it, which annotations are used (count them;
snippets and `use-regex` and `rewrite-target` are the risky ones), which hosts are critical. Choose an
implementation by the features those annotations need and its conformance reports. Convert with
ingress2gateway, read every warning (in the lab: `proxy-body-size`, URL normalisation, TLS default
certificates: the converted hosts are not served over HTTPS until you add listeners and certificates,
so plan TLS first), and review regex, CORS, default backends and Ingresses without a class by hand. Run the new Gateway in parallel on its own address.
Replay real request paths from access logs against both and diff status, backend and path: in a lab the
converted routes matched ingress-nginx on 11 of 13 requests, the two differences were path
normalisation, and a separate CORS preflight showed the converted filter echoing any origin with
credentials where ingress-nginx had sent `*`. Then shift traffic per host by DNS or load balancer weight,
with the old controller kept for rollback, and remove it when access logs are quiet. Meanwhile the old
controller gets no security fixes, so restrict its admission webhook's network exposure.

**Follow-ups.** *What about features with no Gateway API field?* Implementation policies (Envoy
Gateway's traffic and security policies) or changes in the application. *Can you stay on Ingress?*
Yes, with a maintained Ingress controller, but you keep the annotation problem.

**Weak answer:** "Run ingress2gateway and apply the output."

</details>

### Staff

**Q5. Design the edge for a platform with 40 teams across three clusters.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**Tested:** ownership, isolation, operations and evolution at organisation scale.

**Strong answer.** One GatewayClass per implementation profile (internet-facing, internal), managed by
the platform team with the CRDs pinned to one version and channel. Gateways by risk and traffic class,
not one per team: a shared internet Gateway for most teams, separate Gateways for teams with special
needs (PCI scope, very high traffic, unusual protocols), each with its own address, certificates and
proxy scaling. Admission: namespaces get the attachment label through an onboarding process, a policy
enforces hostname ownership per team, and ReferenceGrants are reviewed like firewall rules. Operations:
dashboards and alerts on Gateway `Programmed` and route `Accepted`/`ResolvedRefs`, proxy saturation and
5xx by route, and synthetic checks per hostname. Change safety: weights for canaries, a staging Gateway
running the same implementation version, CRD and controller upgrades as planned changes. Across
clusters: identical Gateway definitions from Git, with global load balancing or DNS in front (B3), and
the same conformance level everywhere. Revisit the choice of implementation against conformance reports
yearly; the point of Gateway API is that this is possible.

**Follow-ups.** *Where do WAF and authentication live?* At the cloud edge or as implementation
policies; keep them out of app teams' routes. *Mesh?* If a mesh exists, decide whether its gateway is
the edge (C16).

**Weak answer:** "One Gateway per team so nobody shares anything."

</details>

## One-screen cheat sheet

| Fact | Value |
|---|---|
| Roles | GatewayClass (provider) → Gateway (platform: listeners, certs, `allowedRoutes`) ← Routes (app teams: `parentRefs`) → Services; ReferenceGrant in the target namespace |
| Status | GatewayClass `Accepted`; Gateway `Accepted`, `Programmed`, `listeners[].attachedRoutes`; route `parents[].conditions` `Accepted`, `ResolvedRefs` |
| Measured reasons | `AddressNotAssigned`, `NotAllowedByListeners`, `NoMatchingListenerHostname`, `RefNotPermitted` (backend or listener certificate), `BackendNotFound` |
| Measured responses | not attached 404; invalid backend 500; no ready endpoints 503 |
| Precedence (CRD text) | Exact > longest prefix > method > most headers > most query params > oldest route > `ns/name` > rule order; regex implementation-specific |
| Lab versions | Envoy Gateway v1.10.0, Gateway API CRDs v1.6.1 experimental, Envoy v1.40.2; ingress-nginx v1.15.1 (last); ingress2gateway v1.2.0 |
| ingress-nginx surprises (measured) | regex = case-insensitive prefix; `use-regex` turns Exact into `~* ^/path` host-wide; `/x` → 301 to `/x/`; matches normalised, forwards raw |
| ingress2gateway (measured) | `(?i)/path.*` regex, explicit 301 rule, CORS filter; warns: body size, normalisation, default TLS (no HTTPS after conversion); 2 of 13 replays differed; CORS `*` + credentials → origin echoed |
| TLS (measured) | listener `certificateRefs` to another namespace: `RefNotPermitted` until a ReferenceGrant (from Gateway, to Secret); HTTP→HTTPS = route on the http listener (`sectionName`) with `RequestRedirect scheme: https` |
| ingress-nginx retirement | announced 2025-11-11; maintenance ended March 2026; last release 2026-03-19; repository archived; deployments keep running |

## Self-check

<details markdown="1"><summary>1. A Gateway is Accepted but not Programmed. What do you check first?</summary>

Its address: in the lab the reason was `AddressNotAssigned` because the proxy's `LoadBalancer` Service
had no external IP.

</details>

<details markdown="1"><summary>2. A route is Accepted and every request returns 500. Why?</summary>

`ResolvedRefs=False`: its backend is missing (`BackendNotFound`) or in another namespace without a
ReferenceGrant (`RefNotPermitted`).

</details>

<details markdown="1"><summary>3. Where does a ReferenceGrant live, and why there?</summary>

In the namespace of the thing being referenced, so its owner decides who may use it.

</details>

<details markdown="1"><summary>4. Why did /headers reach the Exact /Header backend on ingress-nginx?</summary>

Another Ingress on the same host set `use-regex`, so ingress-nginx wrote every path on that host as a
case-insensitive prefix regex (`~* "^/Header"`).

</details>

<details markdown="1"><summary>5. A Gateway listener refers to a certificate Secret in another namespace. What is needed?</summary>

A ReferenceGrant in the Secret's namespace, from Gateways in the Gateway's namespace, to that Secret;
until then the listener is `ResolvedRefs=False RefNotPermitted` and does not serve HTTPS.

</details>

<details markdown="1"><summary>6. What did the CORS conversion change, and why does it matter?</summary>

ingress-nginx sent `Access-Control-Allow-Origin: *` with credentials, which browsers refuse; the
converted filter echoed the caller's origin with credentials, as the CRD text requires, so every origin
can now pass a credentialed preflight and read credentialed responses.

</details>

## Sources

- Gateway API documentation: overview, security model and ReferenceGrant, roles and personas,
  versioning and channels, conformance and implementations. <https://gateway-api.sigs.k8s.io/docs/>,
  <https://gateway-api.sigs.k8s.io/docs/concepts/security/>, <https://gateway-api.sigs.k8s.io/docs/concepts/roles-and-personas/>,
  <https://gateway-api.sigs.k8s.io/docs/concepts/versioning/>, <https://gateway-api.sigs.k8s.io/docs/implementations/list/>
- Gateway API HTTPRoute reference and guides (including migrating from Ingress). <https://gateway-api.sigs.k8s.io/reference/api-types/httproute/>, <https://gateway-api.sigs.k8s.io/guides/>
- Gateway API release notes v1.6.0 and v1.7.0. <https://github.com/kubernetes-sigs/gateway-api/releases>
- The installed CRDs' field documentation (`kubectl explain httproute.spec.rules.matches`,
  `...backendRefs`, `...filters.cors.allowOrigins`), Gateway API v1.6.1.
- Kubernetes blog: Ingress NGINX retirement (2025-11-11); statement from the Steering and Security
  Response Committees (2026-01-29); five surprising ingress-nginx behaviours (2026-02-27); Ingress2Gateway
  1.0 (2026-03-20); CVE-2025-1974 (2025-03-24). <https://kubernetes.io/blog/2025/11/11/ingress-nginx-retirement/>,
  <https://kubernetes.io/blog/2026/01/29/ingress-nginx-statement/>, <https://kubernetes.io/blog/2026/02/27/ingress-nginx-before-you-migrate/>,
  <https://kubernetes.io/blog/2026/03/20/ingress2gateway-1-0-release/>, <https://kubernetes.io/blog/2025/03/24/ingress-nginx-cve-2025-1974/>
- Kubernetes documentation: Ingress, Ingress controllers. <https://kubernetes.io/docs/concepts/services-networking/ingress/>, <https://kubernetes.io/docs/concepts/services-networking/ingress-controllers/>
- Envoy Gateway documentation (EnvoyProxy, Helm install). <https://gateway.envoyproxy.io/docs/>
- ingress2gateway. <https://github.com/kubernetes-sigs/ingress2gateway>
- ingress-nginx repository (archived; manifests and releases). <https://github.com/kubernetes/ingress-nginx>
- Fetch standard, CORS protocol (credentials and `*`). <https://fetch.spec.whatwg.org/#cors-protocol-and-credentials>
