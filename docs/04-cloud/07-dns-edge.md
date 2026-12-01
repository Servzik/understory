# D7 DNS and edge: Route 53, CloudFront, WAF

**Reading time:** 40 minutes · **Priority:** P0 · **Last verified:** 2026-12-01
**Prerequisites:** [A12](../01-foundations/12-udp-dns.md) (DNS resolution, TTLs and negative caching, measured), [D6](06-load-balancers.md)
(load balancers as origins); [A14](../01-foundations/14-http.md) (HTTP caching headers).

**Progress**

- [ ] I can explain alias against CNAME records and choose a Route 53 routing policy
- [ ] I can estimate how long DNS failover really takes, and what dominates it
- [ ] I can design CloudFront cache behaviours and cache keys, and choose between invalidation and versioned names
- [ ] I can protect an origin so that only CloudFront reaches it, and place WAF and Shield
- [ ] I ran the lab and can explain every PASS line, and I passed the self-check

## Why this exists

The edge is where a service meets the internet: DNS decides where users go, CloudFront serves them from caches near
them, WAF filters what reaches the origin. The classic failures are DNS failover that "took ten minutes" because of a
TTL nobody lowered, a cache hit ratio near zero because a tracking parameter is part of the cache key, a deployment
that users don't see for a day because the default TTL is 24 hours, and an origin that attackers reach directly around
CloudFront and WAF (practice). Interviewers ask "alias or CNAME?", "how fast is DNS failover really?", "how do you
invalidate safely?" and "how do you protect the origin?". The lab has no AWS account (`DECISIONS.md` D-016): it plans
Route 53, CloudFront and WAF with the real AWS provider, measures DNS failover end to end and edge caching with BIND,
Unbound and nginx as labelled analogues, and computes Route 53's failover windows and invalidation paths from the
documented rules.

## Mental model

```text
 Route 53 hosted zone  records; alias records point at AWS resources (and other records) by name, work at the
                       zone apex, are free to query for AWS targets, and take the target's TTL; CNAME cannot be at
                       the apex
 routing policies      simple, weighted (canary), latency, failover (with health checks), geolocation,
                       geoproximity and others
 health checks         checkers worldwide every 30 s (or 10 s, extra charge); unhealthy after the failure threshold
                       (default 3) when 18% or fewer report healthy; then DNS answers change
 failover time         detection (interval x threshold) + resolver caches (up to the TTL) + clients that cache
 CloudFront            edge caches; cache behaviours by path; cache key = what a cache policy includes (domain,
                       path, chosen query strings, headers, cookies); TTLs (default 24 h without a policy)
 invalidation          paths (a * wildcard counts as one); 1,000 free per month per account; versioned names avoid it
 origin protection     S3: origin access control; load balancers: a secret header or VPC-level controls
 WAF                   web ACLs (for CloudFront in us-east-1): managed rule groups, rate-based rules; Shield
                       Standard is automatic, Shield Advanced is paid
```

## How it actually works

### The lab

The lab script ([lab page](../labs/cloud.md), `run-d7.sh` in `labs/20-cloud`) plans `tf/edge` with Terraform 1.17.1 and
the AWS provider 6.74.0 and reads the plans with `d7.py`, which also holds the failover model and the invalidation
counts. The analogues run in one container built from `edge.Dockerfile` (Debian trixie with BIND 9.20, Unbound 1.26 and
nginx 1.26): `net/d7-failover.sh` and `net/d7-cache.sh`. Figures are from runs 2 and 3 (5 checks, all passed in each);
the lab page lists what the earlier runs taught.

### Alias records, CNAMEs and routing policies (documentation, planned)

A **CNAME** says "this name is another name"; DNS does not allow it at the zone apex (`example.com` itself), and
Route 53 charges for CNAME queries. An **alias** record is Route 53's extension: it points an A or AAAA record at an
AWS resource (a load balancer, a CloudFront distribution, an API Gateway, an S3 website, a VPC endpoint, another record
in the zone) and Route 53 answers with the resource's current addresses. Aliases work at the apex, queries to AWS
targets are free, and you cannot set their TTL: Route 53 uses the target's (or the target record's).

Routing policies decide which answer a query gets: **weighted** (a canary takes 10%), **latency** (the Region with the
lowest measured latency for the user), **failover** (primary while its health check passes, secondary otherwise),
plus geolocation, geoproximity and AZ-affinity among those the alias page lists.

The lab planned a hosted zone with an alias at the apex, failover records with an HTTPS health check every 10 seconds,
weighted and latency records, a CloudFront distribution and a WAF web ACL in us-east-1: 14 resources. Plan caught three
mistakes and missed one:

```text
CNAME at the zone apex: exit code 2, apex planned as {'type': 'CNAME', ...}
alias record with a TTL: exit code 1 (Conflicting configuration arguments)
health check every 20 s: exit code 1: expected request_interval to be one of [10 30], got 20
WAF rate limit 5: exit code 1: expected ... limit to be in the range (10 - 2000000000), got 5
```

### How fast DNS failover really is (documentation, measured analogue, computed)

Failover has three stages. **Detection**: Route 53's health checkers, spread around the world and not coordinated,
check every 30 seconds (or 10, at extra charge); each needs the failure threshold's consecutive failures (default 3),
and Route 53 calls the endpoint unhealthy when 18% or fewer report it healthy. **The answer changes**: queries now get
the secondary. **Caches drain**: resolvers that cached the old answer keep it until its TTL runs out, and some clients
cache too. AWS's own TTL guidance: longer TTLs mean fewer queries and lower bills but slower changes; lower the TTL
before a planned change.

The analogue built the same chain: BIND authoritative and accepting updates, a health checker probing the primary
and rewriting the record after 3 consecutive failures, Unbound caching for clients, and a client asking every 0.2 s:

```text
probe every 1s, 3 failures, TTL 5s:  record switched 2.1-2.2s after the failure, the client saw it at 3.4s
probe every 1s, 3 failures, TTL 20s: record switched 2.1-2.2s after the failure, the client saw it at 18.2-19.0s
probe every 2s, 3 failures, TTL 10s: record switched 5.1s after the failure, the client saw it at 8.2s
                                     (runs 2 and 3)
```

Each landed inside a simple model: detection between (threshold - 1) and threshold intervals, then up to one TTL more.
With TTL 20 the cache, not the health check, decided how long clients kept going to the dead primary. Applied to
Route 53's settings (computed; ignores the 18% aggregation and client-side caching):

```text
standard checks, default threshold, TTL 60  detect 60-90 s; clients switched 60-150 s after the failure
fast checks                                 detect 20-30 s; clients switched 20-90 s after the failure
fast checks, threshold 1                    detect  0-10 s; clients switched  0-70 s after the failure
standard checks, TTL 300                    detect 60-90 s; clients switched 60-390 s after the failure
```

So "how fast is DNS failover?": a minute or two with defaults, never faster than the TTL allows, and slower for clients
that ignore TTLs. For faster or connection-level failover, put the switch below DNS: a load balancer's health checks
(D6) or anycast addresses (practice).

### CloudFront: cache keys, TTLs, invalidation (documentation, measured analogue, computed)

The **cache key** decides whether a request is a hit: by default the distribution's domain and the path; a **cache
policy** adds chosen query strings, headers and cookies. AWS's advice is to include only what changes the response,
because every extra value makes duplicate copies. The analogue, nginx with three cache keys and 400 requests to 10
pages, each with one of 25 tracking values and one of 5 languages that changed nothing in the response:

```text
path only: 10 origin requests (hit ratio 97%); path and query string: 200 (50%); and Accept-Language: 347 (13%)
```

**TTLs**: without a cache policy CloudFront's default TTL is 24 hours; cache policies set minimum, default and maximum
TTLs, which interact with the origin's `Cache-Control`. Until a TTL runs out, a changed origin file is not seen: the
analogue served the old copy for 5.2 to 6.0 seconds with a 5-second TTL. Two ways to show new content sooner:

- **Invalidation**: remove paths from edge caches. The first 1,000 paths a month per account are free; a path with `*`
  counts as one however many files it removes.
- **Versioned names** (`app.3f2a.js`): new content, new URL, no invalidation; AWS recommends versioning for files that
  change often. In the analogue a new file name was fresh at once, and `?v=2` too, but only where the query string is
  in the cache key: with a path-only key, `?v=2` returned the old copy.

Invalidation paths for 20 deploys a month of 200 changed files each (computed): 4,000 paths (3,000 over the free 1,000)
invalidating each file, 20 with one `/*` per deploy, none with versioned names.

### Origin protection, WAF and Shield (documentation, planned)

A CDN in front of an origin only helps if users cannot go around it. For S3 origins, **origin access control** (OAC)
signs CloudFront's requests and the bucket policy allows only that distribution; AWS recommends OAC over the older
origin access identity (OAI), as it supports all Regions, SSE-KMS and dynamic requests. For an Application Load Balancer, AWS documents two steps: CloudFront adds a custom header whose name and value must stay secret, and the load balancer forwards only requests that carry it; optionally, its security group allows only CloudFront's AWS-managed prefix list, and an internal load balancer in private subnets can be reached through CloudFront VPC origins. The lab planned an
OAC for the S3 origin and a custom header on the ALB origin.

**WAF** web ACLs hold rules evaluated in priority order: AWS managed rule groups (such as the core rule set and known
bad inputs), rate-based rules that block a source over a limit, and your own. For CloudFront the web ACL lives in
us-east-1 with scope `CLOUDFRONT`. A rate-based rule counts matching requests per aggregation key (a client address, for example) over an evaluation window of 1, 2, 5 (the default) or 10 minutes; the lowest limit is 10, which plan enforced, and AWS applies the limit near, not exactly at, the number set. **Shield Standard** protects every AWS customer against common volumetric
attacks such as UDP reflection and SYN floods at no extra cost; **Shield Advanced** adds detection, mitigation and
response support for a fee.

## Hands-on

```bash
bash labs/20-cloud/run-d7.sh          # about 3 minutes; builds handbook-edge-lab:1 once (Debian packages)
docker volume rm d1-tfcache           # when Part D's labs are done
docker image rm handbook-edge-lab:1   # when done with the analogues
```

What the lab used:

```text
terraform   aws_route53_zone, _record (alias, failover, weighted, latency), _health_check; aws_cloudfront_distribution,
            _cache_policy, _origin_access_control; aws_wafv2_web_acl (managed rule group, rate-based rule) through a
            us-east-1 provider alias; five plans
dns         BIND 9.20 (authoritative, allow-update), nsupdate (the failover switch), Unbound 1.26 (a cache with
            local-zone "test." nodefault), dig
cache       nginx 1.26 proxy_cache with three proxy_cache_key settings; a Python origin counting requests
python      the failover model, invalidation counts (d7.py)
```

Break-it exercises (predict first):

1. Run the failover analogue with TTL 60. When does the client switch?
2. Add `prefetch: yes` to Unbound's configuration. Does it change what the client sees after the switch?
3. Remove the tracking parameter from the requests. Which cache keys now give the same hit ratio?
4. Raise the origin's `max-age` to 300 in section 5. How long does the old copy stay?
5. Compute failover time for fast checks, threshold 2, TTL 30.

## How it breaks and how to debug it

| Symptom | Mechanism | Evidence | Fix |
|---|---|---|---|
| Failover "took ten minutes" | Long TTL; clients caching DNS themselves | `dig` shows the remaining TTL | Lower TTLs ahead of time; fail over below DNS (load balancer) |
| Failover never happened | Health check monitors the wrong thing, or the primary record lacks it | Health check status history | Check what matters; attach it to the primary record |
| Cannot create the apex record | CNAME at the apex | Route 53 error | Alias record |
| Cache hit ratio near zero | Cache key includes values that do not change the response (tracking query strings, headers, cookies) | Cache statistics by URL | Cache policy with only the needed values |
| Users see old content after deploy | TTL (24 h default) | `Age` and cache headers | Versioned names; invalidate what is not versioned |
| Invalidation bill | Thousands of paths a month | Billing | Wildcards or versioned names |
| Origin reachable directly, WAF bypassed | Origin accepts any client | Requests without CloudFront headers in origin logs | OAC for S3; secret header and restricted security groups for load balancers |
| Legitimate users blocked | Managed rules or rate limit too strict for real traffic | WAF sampled requests | Count mode first, then scope down or exclude rules (practice) |

## Trade-offs and alternatives

| Choice | Gains | Costs |
|---|---|---|
| Short TTLs | Faster changes and failover | More queries, higher Route 53 bill, more resolver load |
| Long TTLs | Fewer queries, resilience to DNS outages | Slow changes |
| DNS failover | Works across Regions and providers | Minutes, bounded by TTLs and client behaviour |
| Load balancer or anycast failover | Seconds, below DNS | Single Region (load balancer) or extra service (practice) |
| Minimal cache keys | High hit ratio | Risk of serving one variant to everyone if a needed value is left out |
| Versioned file names | No invalidation, instant updates | Build pipeline must rename and update references |
| Invalidation | Works for fixed URLs | Cost beyond 1,000 paths; not instant everywhere (practice) |
| WAF managed rules | Broad protection quickly | False positives; per-request cost (practice) |

## Production concerns

- **Lower TTLs before planned changes**, then raise them (AWS's advice); keep failover records' TTLs short.
- **Health checks that test the user path**, with alarms on health check status.
- **Aliases for AWS targets** at the apex and everywhere they apply: free queries, automatic address changes.
- **Cache policies per behaviour**: static assets with path-only keys and long TTLs; APIs not cached or keyed on what
  matters.
- **Versioned asset names** from the build; invalidation for the few fixed URLs (HTML entry points).
- **Origins that only CloudFront can reach**: OAC for S3, secret header plus security group restrictions for load
  balancers, WAF on the distribution.
- **WAF rules in count mode first**, then block; rate-based rules sized from real traffic.

## Common misconceptions

| Misconception | Reality |
|---|---|
| "DNS failover is instant." | Detection plus TTLs: with defaults, a minute or two; in the analogue, TTL 20 meant 18-19 s. |
| "A CNAME works at the apex." | DNS forbids it; Route 53's alias does the job, and plan accepted the CNAME anyway. |
| "Alias records have their own TTL." | They use the target's; plan refused one with a TTL. |
| "Adding parameters to the cache key is harmless." | 10 origin requests became 347 in the analogue. |
| "Invalidation is the way to deploy." | Versioned names avoid it; wildcard paths count once; 1,000 free paths a month. |
| "WAF on CloudFront protects the origin." | Only if the origin cannot be reached around CloudFront. |

## Interview section

### Say it out loud (about 60 seconds)

> An alias record points at an AWS resource, works at the zone apex, is free to query and uses the target's TTL; a
> CNAME cannot sit at the apex. Failover routing switches when the health check fails: checkers every 30 or 10
> seconds, three failures by default, then resolvers keep the old answer up to the TTL, so with defaults it is a minute
> or two, and the TTL often dominates; in a lab with TTL 20, clients switched after 18 to 19 seconds although
> detection took 2. CloudFront's hit ratio lives in the cache key: only what changes the response. Ship versioned file names and
> invalidate only fixed URLs; wildcards count as one path, 1,000 free a month. Lock the origin to CloudFront with OAC
> or a secret header, and put WAF with managed and rate rules on the distribution.

### Fundamental

**Q1. Alias record or CNAME?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** DNS rules and Route 53's extension.

**Strong answer.** A CNAME maps a name to another name and cannot be used at the zone apex (DNS does not let a CNAME share a name with other records, and the apex
holds the zone's SOA and NS records); Route 53 charges for CNAME queries. An alias is a Route 53 A or AAAA record that
points at an AWS resource or another record; Route 53 answers with the resource's current addresses, it works at the
apex, queries to AWS targets are free, and the TTL is the target's. So: alias for AWS targets and the apex, CNAME for
names outside AWS. In a lab, Terraform's plan accepted a CNAME at the apex and refused an alias with a TTL.

**Follow-ups.** *Health of the target?* Aliases can evaluate the target's health. *Outside Route 53?* Some providers
offer ALIAS or ANAME records (practice).

</details>

**Q2. How fast is Route 53 failover?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Decomposing failover time instead of quoting a number.

**Strong answer.** Detection: checks every 30 seconds by default (10 for fast checks), a failure threshold of 3, so
roughly 60 to 90 seconds; then resolvers keep the old answer up to the record's TTL, then clients that cache. With
defaults and a 60-second TTL, users move within about one to two and a half minutes (computed from the documented
settings). In a lab analogue with a 1-second check, threshold 3 and TTL 20, the record switched after 2 seconds and the
client after 18 to 19: the cache dominated. To go faster: fast checks, lower thresholds and TTLs, or fail over below DNS.

**Follow-ups.** *Why 18%?* Route 53 calls an endpoint unhealthy when 18% or fewer checkers report it healthy, so a
network problem near some checkers does not trigger failover. *Clients ignoring TTL?* They extend it further.

</details>

### Senior

**Q3. How do you deploy front-end changes behind CloudFront without stale content or large invalidation bills?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Cache keys, TTLs, versioning and invalidation.

**Strong answer.** Content-hashed file names for assets, with long TTLs and path-only cache keys; the HTML entry point
gets a short TTL or an invalidation, since its URL is fixed. AWS recommends versioning for frequently updated files.
Invalidation is per path, with 1,000 free paths a month per account and a wildcard counting as one: 20 deploys of 200
changed files would be 4,000 paths, against 20 with one wildcard and none with versioning (computed). Watch the cache
key: in a lab, `?v=2` versioning failed where the query string was not part of the key.

**Follow-ups.** *Why not invalidate `/*` every time?* It empties hit ratios across the site; fine for small sites
(practice). *Default TTL?* 24 hours without a cache policy.

</details>

**Q4. How do you make sure attackers cannot bypass CloudFront and WAF to reach your origin?**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Origin protection for S3 and load balancers.

**Strong answer.** For S3: origin access control, so the bucket policy allows only signed requests from that
distribution, and Block Public Access. For an ALB: CloudFront adds a secret custom header and the ALB rejects requests
without it (or WAF on the ALB does), and the load balancer's security group allows only CloudFront's addresses through
the AWS-managed prefix list (both documented by AWS); internal load balancers can sit behind CloudFront VPC origins. WAF stays on the distribution with managed rule
groups and rate-based rules. Shield Standard is automatic; Advanced for high-risk services.

**Follow-ups.** *Rotating the header?* Two values accepted during rotation (practice). *Why not just WAF?* WAF on
CloudFront does nothing for requests that skip CloudFront.

</details>

### Staff

**Q5. Design the edge for a global consumer site with an API in two Regions.**

<details markdown="1"><summary>What is being tested, and a strong answer</summary>

**What is being tested.** Combining DNS, CDN, failover and protection.

**Strong answer.** One CloudFront distribution: static assets from S3 with OAC, versioned names and long TTLs; API
paths to the Regions' load balancers with no caching or a narrow key, a secret origin header, and WAF with managed and
rate rules. Regional routing for the API with latency records plus health checks (or failover pairs), short TTLs, and
the expectation of one to two minutes for DNS-level failover; within a Region, load balancer health checks handle
targets in seconds. Aliases everywhere for AWS targets. Measure cache hit ratio per behaviour, health check status,
WAF blocks and false positives.

**Follow-ups.** *Faster Regional failover?* Below DNS: anycast addresses or CloudFront origin failover (practice).
*DNSSEC?* Route 53 supports signing (practice).

</details>

## One-screen cheat sheet

| | |
|---|---|
| Alias | apex OK, free for AWS targets, target's TTL, tracks address changes |
| CNAME | not at the apex; queries charged |
| Policies | simple, weighted, latency, failover, geolocation, geoproximity and others |
| Health checks | every 30 s or 10 s (extra); threshold default 3; unhealthy at 18% or fewer healthy |
| Failover time (computed) | defaults with TTL 60: clients moved 60-150 s after the failure |
| Analogue | TTL 5: client 3.4 s; TTL 20: 18.2-19.0 s (detection 2.1-2.2 s) |
| Cache key | include only what changes the response; analogue 10 / 200 / 347 origin requests |
| TTL | default 24 h without a cache policy |
| Invalidation | 1,000 free paths/month/account; `*` counts once; prefer versioned names |
| Origin | OAC (S3), secret header (load balancers); WAF in us-east-1 for CloudFront |
| Plan (measured) | accepted CNAME at apex; refused alias TTL, 20 s interval, rate limit 5 |

## Self-check

1. A record has TTL 300 and fast health checks with threshold 3. Roughly how long until all resolvers send users to the
   secondary?
2. Why can an alias record at the apex point to a CloudFront distribution when a CNAME cannot?
3. Your CloudFront hit ratio is 30% for product pages. Which three things do you check first?
4. You ship `main.js` with the same name every deploy and a 24-hour TTL. What do users see, and what are your two
   options?
5. CloudFront has WAF, yet the ALB origin is being scraped directly. What is missing?

<details markdown="1"><summary>Answers</summary>

1. Detection 20-30 s, then up to 300 s of caching: up to about 5.5 minutes (computed with the lab's model).
2. Alias is Route 53's own record type, answered with addresses, so it does not break the apex's SOA and NS records;
   DNS forbids a CNAME alongside other records there.
3. Which query strings, headers and cookies are in the cache key; the TTLs (origin `Cache-Control` and the policy);
   whether responses vary in ways that need those values.
4. The old file for up to a day. Invalidate `/main.js` (or a wildcard), or ship versioned names such as
   `main.3f2a.js` and invalidate only the HTML that references them.
5. Origin protection: the ALB must reject requests without CloudFront's secret header and allow only CloudFront's
   addresses; WAF on CloudFront does not see requests that skip it.

</details>

## Sources

- Amazon Route 53 Developer Guide: choosing alias or non-alias records, routing policies (failover, latency, weighted),
  how health checks determine health (checkers, intervals, 18%, failure threshold), health check values, record values
  (TTL guidance), quotas, pricing.
  <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resource-record-sets-choosing-alias-non-alias.html>,
  <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/routing-policy-failover.html>,
  <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/routing-policy-latency.html>,
  <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/dns-failover-determining-health-of-endpoints.html>,
  <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/health-checks-creating-values.html>,
  <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/resource-record-sets-values-basic.html>,
  <https://docs.aws.amazon.com/Route53/latest/DeveloperGuide/DNSLimitations.html>, <https://aws.amazon.com/route53/pricing/>
- Amazon CloudFront Developer Guide: how CloudFront works, the cache key, cache policies, expiration (TTLs), invalidation
  and versioned names, paying for invalidation, restricting access to S3 with OAC, restricting access to Application Load Balancers (secret header,
  managed prefix list, VPC origins).
  <https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/understanding-the-cache-key.html>,
  <https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/Expiration.html>,
  <https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/Invalidation.html>,
  <https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/PayingForInvalidation.html>,
  <https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/private-content-restricting-access-to-s3.html>,
  <https://docs.aws.amazon.com/AmazonCloudFront/latest/DeveloperGuide/restrict-access-to-load-balancer.html>
- AWS WAF, Firewall Manager and Shield Advanced Developer Guide: how AWS WAF works, rate-based rule settings (evaluation window, lowest
  limit), AWS managed rule groups, Shield.
  <https://docs.aws.amazon.com/waf/latest/developerguide/how-aws-waf-works.html>,
  <https://docs.aws.amazon.com/waf/latest/developerguide/waf-rule-statement-type-rate-based-high-level-settings.html>,
  <https://docs.aws.amazon.com/waf/latest/developerguide/aws-managed-rule-groups-list.html>,
  <https://docs.aws.amazon.com/waf/latest/developerguide/shield-chapter.html>
- Lab: `labs/20-cloud/run-d7.sh`, `d7.py`, `tf/edge`, `edge.Dockerfile`, `net/d7-failover.sh`, `net/d7-cache.sh`,
  runs 2 and 3.
